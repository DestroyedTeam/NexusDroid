import AVFoundation
import CoreMedia
import CryptoKit
import Darwin
import Foundation
import Synchronization

public enum MirroringSessionState: Equatable, Sendable {
    case idle
    case bootingGRPC
    case connecting
    case streaming(deviceName: String, width: Int, height: Int)
    case reconnecting(attempt: Int)
    case failed(String)
    case stopped
}

public struct MirroringSessionConfig: Equatable, Sendable {
    public var maxFPS: Int
    public var videoBitRate: Int
    public var enableAudio: Bool
    public var maxSize: Int // 0 = native device resolution

    public init(
        maxFPS: Int = 60,
        videoBitRate: Int = 12_000_000,
        enableAudio: Bool = true,
        maxSize: Int = 0
    ) {
        self.maxFPS = min(max(maxFPS, 15), 120)
        self.videoBitRate = min(max(videoBitRate, 1_000_000), 32_000_000)
        self.enableAudio = enableAudio
        self.maxSize = max(0, maxSize)
    }
}

/// Manages one live `scrcpy-server v5.1` mirroring session (SHA-256 verified JAR push, random 31-bit `scid`,
/// localhost-only `adb forward tcp:0`, VideoToolbox H.264 decoder, async RAW PCM audio player, and non-blocking Control socket).
public final class ScrcpySession: @unchecked Sendable {
    public typealias StateHandler = @Sendable (MirroringSessionState) -> Void
    public typealias ClipboardHandler = @Sendable (String) -> Void
    public typealias ForwardCleanupFailureHandler = @Sendable (Int, String) -> Void

    public let avdName: String
    public let serial: String
    public let paths: SDKPaths
    public let adb: ADBController
    public let config: MirroringSessionConfig
    public let videoDecoder: ScrcpyVideoDecoder
    public let audioPlayer: ScrcpyAudioPlayer

    private struct ControlQueueState: Sendable {
        var queue: [Data] = []
        var coalescedMove: Data?
        var draining = false
        static let maxQueuedMessages = 64
    }

    private struct RuntimeState: Sendable {
        var generation: UInt64 = 0
        var sessionState: MirroringSessionState = .idle
        var scid: String?
        var forwardedLocalPort: Int?
        var serverChildPID: pid_t = 0
        var videoFD: Int32 = -1
        var audioFD: Int32 = -1
        var controlFD: Int32 = -1
        var audioEnabled = false
        var deviceName = ""
        var stopping = false
        var stateHandler: StateHandler?
        var clipboardHandler: ClipboardHandler?
        var forwardFailureHandler: ForwardCleanupFailureHandler?
    }

    /// Independently owned context for blocking I/O loops (avoids strong retain cycles on `ScrcpySession`).
    private final class ReaderContext: @unchecked Sendable {
        let generation: UInt64
        weak var session: ScrcpySession?
        let videoDecoder: ScrcpyVideoDecoder
        let audioPlayer: ScrcpyAudioPlayer
        let clipboardHandler: ClipboardHandler?

        init(
            generation: UInt64,
            session: ScrcpySession,
            videoDecoder: ScrcpyVideoDecoder,
            audioPlayer: ScrcpyAudioPlayer,
            clipboardHandler: ClipboardHandler?
        ) {
            self.generation = generation
            self.session = session
            self.videoDecoder = videoDecoder
            self.audioPlayer = audioPlayer
            self.clipboardHandler = clipboardHandler
        }
    }

    private let state = Mutex(RuntimeState())
    private let controlQueueState = Mutex(ControlQueueState())
    private let ioQueue = DispatchQueue(label: "dev.nexus.droid.scrcpy.io", qos: .userInteractive, attributes: .concurrent)
    private let controlWriteQueue = DispatchQueue(label: "dev.nexus.droid.scrcpy.control.tx", qos: .userInteractive)
    private let reapQueue = DispatchQueue(label: "dev.nexus.droid.scrcpy.reap", qos: .utility)

    public init(
        avdName: String,
        serial: String,
        paths: SDKPaths = SDKLocator.detect(),
        adb: ADBController? = nil,
        config: MirroringSessionConfig = MirroringSessionConfig(),
        displayLayer: AVSampleBufferDisplayLayer? = nil,
        onStateChanged: StateHandler? = nil,
        onDeviceClipboard: ClipboardHandler? = nil,
        onForwardCleanupFailed: ForwardCleanupFailureHandler? = nil
    ) {
        self.avdName = avdName
        self.serial = serial
        self.paths = paths
        self.adb = adb ?? ADBController(paths: paths)
        self.config = config
        self.videoDecoder = ScrcpyVideoDecoder(displayLayer: displayLayer)
        self.audioPlayer = ScrcpyAudioPlayer()
        state.withLock { s in
            s.stateHandler = onStateChanged
            s.clipboardHandler = onDeviceClipboard
            s.forwardFailureHandler = onForwardCleanupFailed
        }
    }

    deinit {
        let (forwardPort, failureHandler) = stopSyncCleanup(invalidateGeneration: true)
        if let port = forwardPort {
            Self.detachForwardRemoval(
                adbURL: paths.adbURL,
                env: paths.baseEnvironment,
                serial: serial,
                localPort: port,
                onFailure: failureHandler
            )
        }
    }

    public var currentState: MirroringSessionState {
        state.withLock { $0.sessionState }
    }

    public func setHandlers(
        onStateChanged: StateHandler? = nil,
        onDeviceClipboard: ClipboardHandler? = nil,
        onForwardCleanupFailed: ForwardCleanupFailureHandler? = nil
    ) {
        state.withLock { s in
            if let onStateChanged { s.stateHandler = onStateChanged }
            if let onDeviceClipboard { s.clipboardHandler = onDeviceClipboard }
            if let onForwardCleanupFailed { s.forwardFailureHandler = onForwardCleanupFailed }
        }
    }

    /// Starts the full managed session against an Android emulator:
    /// 1) Verifies `scrcpy-server` SHA-256 via `AssetBootstrapEngine.verifyAssetBeforeExecution(.scrcpyServer)`.
    /// 2) Pushes JAR to `/data/local/tmp/nexus-scrcpy-server.jar` if missing or hash differs.
    /// 3) Sets up localhost-only `adb forward tcp:0 localabstract:scrcpy_<random31bitScid>`.
    /// 4) Spawns `app_process ... com.genymobile.scrcpy.Server 5.1` in its own process group.
    /// 5) Connects Video, Audio, and Control TCP streams on `127.0.0.1:<localPort>`.
    public func start(allowUnverifiedAsset: Bool = false) async throws {
        // Tear down any previous generation cleanly before starting a new one.
        let (prevPort, _) = stopSyncCleanup(invalidateGeneration: true)
        if let prevPort {
            await removeADBForward(localPort: prevPort)
        }

        let myGen: UInt64 = state.withLock { s in
            s.generation &+= 1
            s.stopping = false
            return s.generation
        }
        transition(to: .connecting, ifGeneration: myGen)

        do {
            // 1. Fail-closed SHA-256 verification before touching Android
            let serverJarURL = try AssetBootstrapEngine.verifyAssetBeforeExecution(
                .scrcpyServer,
                paths: paths,
                allowUnverified: allowUnverifiedAsset
            )
            try assertActiveGeneration(myGen)

            // 2. Push JAR only when missing or SHA-256 differs on device
            try await ensureServerJarOnDevice(localURL: serverJarURL)
            try assertActiveGeneration(myGen)

            // 3. Random 31-bit scid + localhost-only ephemeral port forward (`tcp:0`)
            let scid = ScrcpyProtocol.generateRandomSCID()
            let forwardRes = try await adb.runADB(
                ["-s", serial, "forward", "tcp:0", "localabstract:scrcpy_\(scid)"],
                timeout: 15
            )
            guard let localPort = Int(forwardRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)),
                  localPort > 0, localPort <= 65535 else {
                throw NexusDroidError.verificationFailed("Failed to parse ephemeral ADB forward port: '\(forwardRes.stdout)'")
            }

            let publishedForward: Bool = state.withLock { s in
                guard s.generation == myGen, !s.stopping else { return false }
                s.scid = scid
                s.forwardedLocalPort = localPort
                return true
            }
            if !publishedForward {
                await removeADBForward(localPort: localPort)
                throw CancellationError()
            }

            // 4. Spawn scrcpy-server v5.1 via `adb shell` in a dedicated process group
            let childPID = try spawnServerProcess(scid: scid)
            let publishedChild: Bool = state.withLock { s in
                guard s.generation == myGen, !s.stopping else { return false }
                s.serverChildPID = childPID
                return true
            }
            if !publishedChild {
                reapServerProcess(childPID)
                await removeADBForward(localPort: localPort)
                throw CancellationError()
            }

            // 5. Connect to `127.0.0.1:<localPort>` with bounded retry window (server needs ~150-800ms to bind abstract socket)
            var lastError: Error?
            for _ in 0..<25 {
                try assertActiveGeneration(myGen)
                do {
                    try connectToLoopbackServer(port: localPort, enableAudio: config.enableAudio, expectedGeneration: myGen)
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            throw lastError ?? NexusDroidError.verificationFailed("Timed out connecting to scrcpy-server v5.1")
        } catch {
            let wasStopped = state.withLock { $0.generation != myGen || $0.stopping }
            let (portToRemove, _) = stopSyncCleanup(onlyIfGeneration: myGen)
            if let portToRemove {
                await removeADBForward(localPort: portToRemove)
            }
            if !wasStopped && !(error is CancellationError) {
                transition(to: .failed(SecretRedactor.redact(error.localizedDescription)), ifGeneration: myGen)
            }
            throw error
        }
    }

    /// Connects directly to a local TCP port speaking the `scrcpy v5.1` wire protocol.
    /// Used both by `start()` (through `adb forward`) and by deterministic loopback unit tests.
    public func connectToLoopbackServer(
        port: Int,
        enableAudio: Bool,
        handshakeTimeoutSeconds: Int = 5
    ) throws {
        let myGen: UInt64 = state.withLock { s in
            s.generation &+= 1
            s.stopping = false
            return s.generation
        }
        try connectToLoopbackServer(
            port: port,
            enableAudio: enableAudio,
            expectedGeneration: myGen,
            handshakeTimeoutSeconds: handshakeTimeoutSeconds
        )
    }

    private func connectToLoopbackServer(
        port: Int,
        enableAudio: Bool,
        expectedGeneration myGen: UInt64,
        handshakeTimeoutSeconds: Int = 5
    ) throws {
        try assertActiveGeneration(myGen)

        var vfd: Int32 = -1
        var afd: Int32 = -1
        var cfd: Int32 = -1

        func cleanupAttemptFDs() {
            let toClose: [Int32] = state.withLock { s in
                var fds: [Int32] = []
                if s.generation == myGen {
                    if vfd >= 0 && s.videoFD == vfd { s.videoFD = -1 }
                    if afd >= 0 && s.audioFD == afd { s.audioFD = -1 }
                    if cfd >= 0 && s.controlFD == cfd { s.controlFD = -1 }
                }
                if vfd >= 0 { fds.append(vfd); vfd = -1 }
                if afd >= 0 { fds.append(afd); afd = -1 }
                if cfd >= 0 { fds.append(cfd); cfd = -1 }
                return fds
            }
            for fd in toClose {
                Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
            }
        }

        do {
            // 1. Video socket (first socket carries dummy byte + 64B device name + 4B video codec ID)
            vfd = try Self.connectLoopbackSocket(port: port, recvTimeoutSeconds: handshakeTimeoutSeconds)
            try publishPendingFD(vfd, slot: .video, generation: myGen)

            // Wait for 1-byte dummy byte confirming server accepted localabstract socket (not just adb forward)
            let dummy = try Self.readExact(fd: vfd, count: 1)
            guard dummy.first == 0x00 else {
                throw NexusDroidError.verificationFailed("Unexpected scrcpy dummy byte: \(dummy.first.map(String.init) ?? "eof")")
            }

            // 2. Audio socket (when requested) + 3. Control socket
            if enableAudio {
                afd = try Self.connectLoopbackSocket(port: port, recvTimeoutSeconds: handshakeTimeoutSeconds)
                try publishPendingFD(afd, slot: .audio, generation: myGen)
            }
            cfd = try Self.connectLoopbackSocket(port: port, recvTimeoutSeconds: handshakeTimeoutSeconds)
            try publishPendingFD(cfd, slot: .control, generation: myGen)

            // 4. Device metadata (64-byte UTF-8 null-padded name on first socket)
            let nameBytes = try Self.readExact(fd: vfd, count: ScrcpyProtocol.deviceNameFieldBytes)
            let deviceName = ScrcpyProtocol.decodeDeviceName(nameBytes)

            // 5. Video stream codec metadata (4 bytes in scrcpy v5.1: "h264").
            // Note: Audio's 4-byte codec header is read asynchronously inside `runAudioLoop` because Android's
            // `AudioRawRecorder` initializes capture on its own thread and must never stall video startup.
            let videoCodecBytes = try Self.readExact(fd: vfd, count: 4)
            let videoCodec = readBigEndianUInt32(videoCodecBytes, offset: 0)
            guard videoCodec == ScrcpyProtocol.videoCodecH264 else {
                throw NexusDroidError.verificationFailed(String(format: "Unsupported scrcpy video codec 0x%08x", videoCodec))
            }

            // Clear handshake recv timeout so steady-state idle screens never trigger false EAGAIN timeouts
            Self.setReceiveTimeout(fd: vfd, seconds: 0)
            if afd >= 0 { Self.setReceiveTimeout(fd: afd, seconds: 0) }
            Self.setReceiveTimeout(fd: cfd, seconds: 0)

            let context: ReaderContext? = state.withLock { s in
                guard s.generation == myGen, !s.stopping else { return nil }
                s.audioEnabled = enableAudio
                s.deviceName = deviceName
                return ReaderContext(
                    generation: myGen,
                    session: self,
                    videoDecoder: videoDecoder,
                    audioPlayer: audioPlayer,
                    clipboardHandler: s.clipboardHandler
                )
            }
            guard let context else {
                cleanupAttemptFDs()
                throw CancellationError()
            }

            let stats = videoDecoder.stats
            transition(to: .streaming(deviceName: deviceName, width: stats.width, height: stats.height), ifGeneration: myGen)

            let videoFDForLoop = vfd
            let audioFDForLoop = afd
            let controlFDForLoop = cfd

            ioQueue.async {
                Self.runVideoLoop(fd: videoFDForLoop, context: context)
            }
            if enableAudio && audioFDForLoop >= 0 {
                ioQueue.async {
                    Self.runAudioLoop(fd: audioFDForLoop, context: context)
                }
            }
            ioQueue.async {
                Self.runControlReaderLoop(fd: controlFDForLoop, context: context)
            }
        } catch {
            cleanupAttemptFDs()
            throw error
        }
    }

    /// Enqueues a host-to-device control message onto a bounded serial background queue (never blocks the main thread).
    /// High-frequency `.move` touch events are coalesced to the latest position while preserving all press/release/key/scroll events.
    @discardableResult
    public func sendControl(_ message: ScrcpyControlMessage) -> Bool {
        let canSend = state.withLock { !$0.stopping && $0.controlFD >= 0 }
        guard canSend else { return false }

        let payload = message.encode()
        let isTouchMove: Bool
        if case .injectTouch(let action, _, _, _, _, _) = message, action == .move {
            isTouchMove = true
        } else {
            isTouchMove = false
        }

        let shouldSchedule: Bool = controlQueueState.withLock { q in
            if isTouchMove {
                q.coalescedMove = payload
            } else {
                if q.queue.count >= ControlQueueState.maxQueuedMessages {
                    q.queue.removeFirst()
                }
                q.queue.append(payload)
            }
            if q.draining {
                return false
            }
            q.draining = true
            return true
        }

        if shouldSchedule {
            controlWriteQueue.async { [weak self] in
                self?.drainControlWriteQueue()
            }
        }
        return true
    }

    private func drainControlWriteQueue() {
        while true {
            let nextPayload: Data? = controlQueueState.withLock { q in
                if !q.queue.isEmpty {
                    return q.queue.removeFirst()
                }
                if let move = q.coalescedMove {
                    q.coalescedMove = nil
                    return move
                }
                q.draining = false
                return nil
            }
            guard let payload = nextPayload else { return }
            let fd = state.withLock { $0.stopping ? Int32(-1) : $0.controlFD }
            guard fd >= 0 else {
                controlQueueState.withLock {
                    $0.queue.removeAll()
                    $0.coalescedMove = nil
                    $0.draining = false
                }
                return
            }
            if !Self.writeAll(fd: fd, data: payload) {
                let gen = state.withLock { $0.generation }
                controlQueueState.withLock {
                    $0.queue.removeAll()
                    $0.coalescedMove = nil
                    $0.draining = false
                }
                handleStreamTerminated(generation: gen, reason: "scrcpy control socket write failed")
                return
            }
        }
    }

    /// Gracefully stops the session, terminates the server process group, closes all FDs, and removes the ADB forward.
    public func stop() async {
        let (forwardPort, _) = stopSyncCleanup(invalidateGeneration: true)
        if let port = forwardPort {
            await removeADBForward(localPort: port)
        }
        transition(to: .stopped, ifGeneration: nil)
    }

    private func handleStreamTerminated(generation: UInt64, reason: String?) {
        let (forwardPort, failureHandler) = stopSyncCleanup(onlyIfGeneration: generation)
        if let port = forwardPort {
            Self.detachForwardRemoval(
                adbURL: paths.adbURL,
                env: paths.baseEnvironment,
                serial: serial,
                localPort: port,
                onFailure: failureHandler
            )
        }
        if let reason, !reason.isEmpty {
            transition(to: .failed(SecretRedactor.redact(reason)), ifGeneration: nil)
        } else {
            transition(to: .stopped, ifGeneration: nil)
        }
    }

    @discardableResult
    private func stopSyncCleanup(
        invalidateGeneration: Bool = false,
        onlyIfGeneration: UInt64? = nil
    ) -> (forwardPort: Int?, failureHandler: ForwardCleanupFailureHandler?) {
        let (fds, childPID, forwardPort, failureHandler): ([Int32], pid_t, Int?, ForwardCleanupFailureHandler?) = state.withLock { s in
            if let onlyIfGeneration, s.generation != onlyIfGeneration {
                return ([], 0, nil, nil)
            }
            if invalidateGeneration {
                s.generation &+= 1
            }
            s.stopping = true
            let toClose = [s.videoFD, s.audioFD, s.controlFD].filter { $0 >= 0 }
            s.videoFD = -1
            s.audioFD = -1
            s.controlFD = -1
            let pid = s.serverChildPID
            s.serverChildPID = 0
            let port = s.forwardedLocalPort
            s.forwardedLocalPort = nil
            s.scid = nil
            return (toClose, pid, port, s.forwardFailureHandler)
        }

        controlQueueState.withLock { q in
            q.queue.removeAll()
            q.coalescedMove = nil
        }

        for fd in fds {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }

        audioPlayer.stop()
        videoDecoder.reset()

        if childPID > 0 {
            reapServerProcess(childPID)
        }
        return (forwardPort, failureHandler)
    }

    // MARK: - Private Stream Reader Loops (Static, Zero Strong-Self Retain)

    private static func runVideoLoop(fd: Int32, context: ReaderContext) {
        var headerBuf = Data(count: ScrcpyProtocol.packetHeaderBytes)
        var exitReason: String?
        while true {
            guard readExactInto(fd: fd, buffer: &headerBuf, count: ScrcpyProtocol.packetHeaderBytes) else {
                break
            }
            do {
                let header = try ScrcpyPacketHeader.decode(from: headerBuf, maxPacketBytes: ScrcpyProtocol.maxVideoPacketBytes)
                switch header {
                case .sessionMeta(let width, let height, _):
                    context.videoDecoder.handleSessionDimensions(width: Int(width), height: Int(height))
                    if let session = context.session {
                        let name = session.state.withLock { $0.deviceName }
                        session.transition(
                            to: .streaming(deviceName: name, width: Int(width), height: Int(height)),
                            ifGeneration: context.generation
                        )
                    }
                case .packet(let ptsUs, let isConfig, let isKeyFrame, let packetSize):
                    if packetSize == 0 { continue }
                    let payload = try readExact(fd: fd, count: Int(packetSize))
                    _ = try context.videoDecoder.decodeAnnexBPacket(
                        payload,
                        ptsUs: ptsUs,
                        isConfig: isConfig,
                        isKeyFrame: isKeyFrame
                    )
                }
            } catch {
                exitReason = error.localizedDescription
                break
            }
        }
        if let session = context.session {
            let expectedStop = session.state.withLock { $0.stopping || $0.generation != context.generation }
            if !expectedStop {
                session.handleStreamTerminated(generation: context.generation, reason: exitReason)
            }
        }
    }

    private static func runAudioLoop(fd: Int32, context: ReaderContext) {
        // Read 4-byte audio codec header asynchronously so audio init never delays video startup.
        guard let codecBytes = try? readExact(fd: fd, count: 4) else {
            return
        }
        let audioCodec = readBigEndianUInt32(codecBytes, offset: 0)
        guard audioCodec == ScrcpyProtocol.audioCodecRAW else {
            // 0 = cleanly disabled by device; 1 = audio capture error; either way keep video streaming.
            return
        }
        try? context.audioPlayer.start()

        var headerBuf = Data(count: ScrcpyProtocol.packetHeaderBytes)
        while true {
            guard readExactInto(fd: fd, buffer: &headerBuf, count: ScrcpyProtocol.packetHeaderBytes) else {
                break
            }
            do {
                let header = try ScrcpyPacketHeader.decode(from: headerBuf, maxPacketBytes: ScrcpyProtocol.maxAudioPacketBytes)
                switch header {
                case .sessionMeta:
                    continue
                case .packet(_, let isConfig, _, let packetSize):
                    if packetSize == 0 { continue }
                    let payload = try readExact(fd: fd, count: Int(packetSize))
                    if !isConfig {
                        context.audioPlayer.enqueueRawPCM(payload)
                    }
                }
            } catch {
                break
            }
        }
    }

    private static func runControlReaderLoop(fd: Int32, context: ReaderContext) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                break
            }
            buffer.append(contentsOf: chunk[0..<n])
            while true {
                do {
                    guard let (msg, consumed) = try ScrcpyDeviceMessage.decodeNext(from: buffer) else {
                        break
                    }
                    buffer.removeFirst(consumed)
                    if buffer.isEmpty {
                        buffer = Data() // Reset slice startIndex to 0 cleanly
                    }
                    if case .clipboard(let text) = msg {
                        context.clipboardHandler?(text)
                    }
                } catch {
                    return
                }
            }
            if buffer.count > ScrcpyProtocol.maxDeviceMessageBytes {
                break
            }
        }
    }

    // MARK: - Device Preparation & Process Management

    private enum FDSlot { case video, audio, control }

    private func publishPendingFD(_ fd: Int32, slot: FDSlot, generation: UInt64) throws {
        let accepted: Bool = state.withLock { s in
            guard s.generation == generation, !s.stopping else { return false }
            switch slot {
            case .video: s.videoFD = fd
            case .audio: s.audioFD = fd
            case .control: s.controlFD = fd
            }
            return true
        }
        guard accepted else {
            throw CancellationError()
        }
    }

    private func assertActiveGeneration(_ generation: UInt64) throws {
        if Task.isCancelled {
            throw CancellationError()
        }
        let ok = state.withLock { $0.generation == generation && !$0.stopping }
        guard ok else {
            throw CancellationError()
        }
    }

    private func ensureServerJarOnDevice(localURL: URL) async throws {
        let localHash = try AssetVerificationHelpers.sha256Hex(of: localURL)
        let remotePath = ScrcpyProtocol.remoteServerPath
        let checkRes = try? await adb.runADB(
            ["-s", serial, "shell", "sha256sum \(remotePath) 2>/dev/null || true"],
            timeout: 10
        )
        let remoteHash = checkRes?.stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ")
            .first
            .map { String($0).lowercased() }
        if remoteHash == localHash {
            return
        }
        let pushRes = try await adb.runADB(["-s", serial, "push", localURL.path, remotePath], timeout: 30)
        guard pushRes.succeeded else {
            throw NexusDroidError.commandFailed(
                command: "adb push scrcpy-server",
                exitCode: pushRes.exitCode,
                stderr: SecretRedactor.redact(pushRes.stderr)
            )
        }
    }

    private func spawnServerProcess(scid: String) throws -> pid_t {
        let serverCmd = [
            "CLASSPATH=\(ScrcpyProtocol.remoteServerPath)",
            "app_process", "/", "com.genymobile.scrcpy.Server", ScrcpyProtocol.serverVersion,
            "scid=\(scid)",
            "tunnel_forward=true",
            "video=true",
            "audio=\(config.enableAudio ? "true" : "false")",
            "audio_codec=raw",
            "control=true",
            "video_codec=h264",
            "max_fps=\(config.maxFPS)",
            "video_bit_rate=\(config.videoBitRate)",
            "max_size=\(config.maxSize)",
            "send_device_meta=true",
            "send_frame_meta=true",
            "send_stream_meta=true",
            "send_dummy_byte=true",
            "cleanup=true"
        ].joined(separator: " ")

        let argvStrings = [paths.adbURL.path, "-s", serial, "shell", serverCmd]
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgs.append(nil)
        defer { for ptr in cArgs { if let ptr { free(ptr) } } }

        let env = paths.baseEnvironment
        var cEnv: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer { for ptr in cEnv { if let ptr { free(ptr) } } }

        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attrs, 0)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, paths.adbURL.path, &fileActions, &attrs, &cArgs, &cEnv)
        guard rc == 0, pid > 0 else {
            throw NexusDroidError.commandFailed(
                command: "posix_spawn scrcpy-server",
                exitCode: rc,
                stderr: String(cString: strerror(rc))
            )
        }
        return pid
    }

    private func reapServerProcess(_ pid: pid_t) {
        _ = Darwin.kill(-pid, SIGTERM)
        reapQueue.async {
            var status: Int32 = 0
            // Wait up to 400ms for graceful exit before escalating to SIGKILL
            for _ in 0..<8 {
                let r = Darwin.waitpid(pid, &status, WNOHANG)
                if r == pid || (r < 0 && errno == ECHILD) {
                    return
                }
                usleep(50_000)
            }
            _ = Darwin.kill(-pid, SIGKILL)
            // Definitive blocking reap loop handling EINTR so zero zombie child survives
            while true {
                let r = Darwin.waitpid(pid, &status, 0)
                if r == pid || (r < 0 && errno != EINTR) {
                    return
                }
            }
        }
    }

    private func removeADBForward(localPort: Int) async {
        let failureHandler = state.withLock { $0.forwardFailureHandler }
        do {
            let res = try await adb.runADB(["-s", serial, "forward", "--remove", "tcp:\(localPort)"], timeout: 5)
            if !res.succeeded {
                failureHandler?(localPort, SecretRedactor.redact(res.stderr))
            }
        } catch {
            failureHandler?(localPort, SecretRedactor.redact(error.localizedDescription))
        }
    }

    private static func detachForwardRemoval(
        adbURL: URL,
        env: [String: String],
        serial: String,
        localPort: Int,
        onFailure: ForwardCleanupFailureHandler?
    ) {
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = adbURL
            proc.arguments = ["-s", serial, "forward", "--remove", "tcp:\(localPort)"]
            proc.environment = env
            let stderrPipe = Pipe()
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = stderrPipe
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus != 0 {
                    let msg = String(decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    onFailure?(localPort, SecretRedactor.redact(msg))
                }
            } catch {
                onFailure?(localPort, SecretRedactor.redact(error.localizedDescription))
            }
        }
    }

    private func transition(to newState: MirroringSessionState, ifGeneration requiredGen: UInt64?) {
        let handler: StateHandler? = state.withLock { s in
            if let requiredGen, s.generation != requiredGen {
                return nil
            }
            s.sessionState = newState
            return s.stateHandler
        }
        handler?(newState)
    }

    // MARK: - POSIX Loopback Socket Helpers

    private static func connectLoopbackSocket(port: Int, recvTimeoutSeconds: Int) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NexusDroidError.commandFailed(command: "socket", exitCode: errno, stderr: String(cString: strerror(errno)))
        }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var noDelay: Int32 = 1
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
        var sndTimeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))
        setReceiveTimeout(fd: fd, seconds: recvTimeoutSeconds)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NexusDroidError.commandFailed(
                command: "connect 127.0.0.1:\(port)",
                exitCode: err,
                stderr: String(cString: strerror(err))
            )
        }
        return fd
    }

    private static func setReceiveTimeout(fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func readExact(fd: Int32, count: Int) throws -> Data {
        var buf = Data(count: count)
        guard readExactInto(fd: fd, buffer: &buf, count: count) else {
            throw NexusDroidError.verificationFailed("Unexpected EOF or timeout reading \(count) bytes from scrcpy socket")
        }
        return buf
    }

    private static func readExactInto(fd: Int32, buffer: inout Data, count: Int) -> Bool {
        if count == 0 { return true }
        if buffer.count < count { buffer.count = count }
        return buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var received = 0
            while received < count {
                let n = Darwin.read(fd, base.advanced(by: received), count - received)
                if n > 0 {
                    received += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}

// MARK: - gRPC Boot & FLAG_SECURE Screenshot Fallback (`EmulatorController/getScreenshot`)

/// Pure-Swift gRPC `EmulatorController/getScreenshot` client for boot animation frames
/// (before `adbd` is online) and explicit opt-in `FLAG_SECURE` framebuffer previews (`RFC §3.1, §9`).
public enum GRPCScreenshotFallback {
    /// Encodes `ImageFormat { format = PNG (0) }` wrapped in a 5-byte gRPC message frame.
    public static func encodeGetScreenshotRequestFrame(width: UInt32 = 0, height: UInt32 = 0) -> Data {
        var msg = Data()
        if width > 0 {
            msg.append(0x10) // field 2 (width), varint
            msg.append(encodeVarint(UInt64(width)))
        }
        if height > 0 {
            msg.append(0x18) // field 3 (height), varint
            msg.append(encodeVarint(UInt64(height)))
        }
        var frame = Data(capacity: 5 + msg.count)
        frame.append(0x00) // compressed = false
        appendBigEndian(UInt32(msg.count), to: &frame)
        frame.append(msg)
        return frame
    }

    /// Extracts field 5 (`bytes image`) from an `Image` protobuf wrapped in a 5-byte gRPC response frame.
    public static func decodeScreenshotPNG(fromGRPCFrame frame: Data) -> Data? {
        guard frame.count >= 5, frame[frame.startIndex] == 0x00 else { return nil }
        let msgLen = Int(readBigEndianUInt32(frame, offset: 1))
        guard frame.count >= 5 + msgLen else { return nil }
        let payload = frame.subdata(in: (frame.startIndex + 5)..<(frame.startIndex + 5 + msgLen))

        var idx = 0
        while idx < payload.count {
            guard let (tag, next) = EmulatorGRPCClipCodec.decodeVarint(payload, from: idx) else { return nil }
            idx = next
            let fieldNumber = tag >> 3
            let wireType = tag & 0x07
            switch wireType {
            case 0: // varint
                guard let (_, nextIdx) = EmulatorGRPCClipCodec.decodeVarint(payload, from: idx) else { return nil }
                idx = nextIdx
            case 1: // 64-bit
                idx += 8
            case 2: // length-delimited
                guard let (fieldLen, start) = EmulatorGRPCClipCodec.decodeVarint(payload, from: idx) else { return nil }
                let end = start + Int(fieldLen)
                guard end <= payload.count else { return nil }
                if fieldNumber == 5 {
                    return payload.subdata(in: start..<end)
                }
                idx = end
            case 5: // 32-bit
                idx += 4
            default:
                return nil
            }
        }
        return nil
    }

    /// Fetches a single PNG screenshot frame via the emulator's local authenticated gRPC endpoint.
    public static func fetchPNG(
        serial: String,
        runner: any ProcessRunning = SystemProcessRunner.shared,
        timeout: TimeInterval = 5
    ) async -> Data? {
        guard let endpoint = EmulatorGRPCClipCodec.discoverGRPCEndpoint(forSerial: serial) else {
            return nil
        }
        let reqFrame = encodeGetScreenshotRequestFrame()
        var args = [
            "--http2-prior-knowledge", "-sS", "-X", "POST",
            "http://127.0.0.1:\(endpoint.port)/android.emulation.control.EmulatorController/getScreenshot",
            "-H", "content-type: application/grpc",
            "-H", "te: trailers",
            "--data-binary", "@-"
        ]
        if let token = endpoint.token, !token.isEmpty {
            args += ["-H", "authorization: Bearer \(token)"]
        }
        guard let res = try? await runner.run(
            executable: "/usr/bin/curl",
            arguments: args,
            environment: [:],
            workingDirectory: nil,
            stdinData: reqFrame,
            timeout: timeout
        ), res.succeeded else {
            return nil
        }
        return decodeScreenshotPNG(fromGRPCFrame: res.stdoutData)
    }

    private static func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while true {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
            if v == 0 { break }
        }
        return out
    }
}
