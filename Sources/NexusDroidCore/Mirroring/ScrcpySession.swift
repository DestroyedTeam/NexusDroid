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

/// Manages one live `scrcpy-server v5.1` mirroring session (SHA-256 verified per-session JAR push, random 31-bit `scid`,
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

    /// Reference-counted POSIX file descriptor owner preventing close-while-in-use FD number reuse races (`R18-P1-01`).
    private final class ManagedFD: @unchecked Sendable {
        private struct FDState: Sendable {
            var fd: Int32
            var owners: Int
            var shutDown: Bool = false
            var closed: Bool = false
        }

        private let state: Mutex<FDState>

        init(fd: Int32, initialOwners: Int = 1) {
            self.state = Mutex(FDState(fd: fd, owners: max(1, initialOwners)))
        }

        deinit {
            let rawFD: Int32 = state.withLock { s in
                guard !s.closed, s.fd >= 0 else { return -1 }
                s.closed = true
                let toClose = s.fd
                s.fd = -1
                return toClose
            }
            if rawFD >= 0 {
                Darwin.shutdown(rawFD, SHUT_RDWR)
                Darwin.close(rawFD)
            }
        }

        /// Wakes any blocked `read`/`write` on this socket WITHOUT closing the FD number,
        /// holding an active owner reference across `Darwin.shutdown` to prevent close-before-shutdown TOCTOU (`R19-P1-02`).
        func shutdown() {
            let rawFD: Int32 = state.withLock { s in
                guard !s.closed, !s.shutDown, s.fd >= 0 else { return -1 }
                s.shutDown = true
                s.owners += 1
                return s.fd
            }
            if rawFD >= 0 {
                Darwin.shutdown(rawFD, SHUT_RDWR)
                releaseOwner()
            }
        }

        /// Acquires an active owner reference for an I/O call; returns `nil` if already shut down or closed.
        func retainOwner() -> Int32? {
            state.withLock { s in
                guard !s.closed, !s.shutDown, s.fd >= 0 else { return nil }
                s.owners += 1
                return s.fd
            }
        }

        /// Releases one owner reference and closes the underlying POSIX FD ONLY when the last owner exits.
        func releaseOwner() {
            let rawFD: Int32 = state.withLock { s in
                if s.owners > 0 {
                    s.owners -= 1
                }
                guard s.owners == 0, !s.closed, s.fd >= 0 else { return -1 }
                s.closed = true
                let toClose = s.fd
                s.fd = -1
                return toClose
            }
            if rawFD >= 0 {
                Darwin.close(rawFD)
            }
        }

        /// Unchecked FD peek for setup calls made by the initial sole owner before spawning loops.
        var rawDescriptorForSetup: Int32 {
            state.withLock { $0.fd }
        }
    }

    private struct QueuedControl: Sendable {
        let payload: Data
        let touchMovePointerId: Int64?
    }

    private struct ControlQueueState: Sendable {
        var queue: [QueuedControl] = []
        var draining = false
        static let maxQueuedMessages = 64
    }

    private struct RuntimeState: Sendable {
        var generation: UInt64 = 0
        var sessionState: MirroringSessionState = .idle
        var scid: String?
        var forwardedLocalPort: Int?
        var serverChildPID: pid_t = 0
        var videoHandle: ManagedFD?
        var audioHandle: ManagedFD?
        var controlHandle: ManagedFD?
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

    private struct CleanupResult: Sendable {
        let didCleanup: Bool
        let targetGeneration: UInt64
        let forwardPort: Int?
        let failureHandler: ForwardCleanupFailureHandler?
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
        self.videoDecoder.setCallbacks(onKeyFrameNeeded: { [weak self] in
            _ = self?.sendControl(.resetVideo)
        })
    }

    deinit {
        let cleanup = stopSyncCleanup(invalidateGeneration: true)
        if let port = cleanup.forwardPort {
            Self.detachForwardRemoval(
                adbURL: paths.adbURL,
                env: paths.baseEnvironment,
                serial: serial,
                localPort: port,
                onFailure: cleanup.failureHandler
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
    /// 1) Enforces `ProtectedAVDGuard` & verifies `serial` actually belongs to `avdName` (`R18-P1-03`).
    /// 2) Verifies `scrcpy-server` SHA-256 via `AssetBootstrapEngine.verifyAssetBeforeExecution(.scrcpyServer)` and no-follow snapshot.
    /// 3) Pushes JAR to per-session `/data/local/tmp/nexus-scrcpy-server-<scid>.jar` (`R18-P2-02`).
    /// 4) Sets up localhost-only `adb forward tcp:0 localabstract:scrcpy_<random31bitScid>`.
    /// 5) Spawns `app_process ... com.genymobile.scrcpy.Server 5.1` in its own process group.
    /// 6) Connects Video, Audio, and Control TCP streams on `127.0.0.1:<localPort>`.
    public func start(allowUnverifiedAsset: Bool = false) async throws {
        // 0. Fail-closed ProtectedAVDGuard + serial ownership verification before touching guest (`R19-P1-01`)
        try ProtectedAVDGuard.validateAVDName(avdName)
        let metadataStore = MetadataStore(baseDirectory: paths.appSupportDir, avdHome: paths.avdHome)
        guard !metadataStore.isProtectedRunningAVD(avdName, avdHome: paths.avdHome) else {
            throw NexusDroidError.protectedAVD(avdName)
        }
        guard let running = try await adb.mapRunningAVDs()[avdName], running.serial == serial else {
            throw NexusDroidError.invalidConfig("Serial '\(serial)' does not belong to running AVD '\(avdName)'")
        }

        // Tear down any previous generation cleanly before starting a new one.
        let prevCleanup = stopSyncCleanup(invalidateGeneration: true)
        if let prevPort = prevCleanup.forwardPort {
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

            // 2. Random 31-bit scid + per-session TOCTOU-safe JAR snapshot & push (`R18-P2-02`)
            let scid = ScrcpyProtocol.generateRandomSCID()
            let remoteJarPath = try await ensureServerJarOnDevice(
                localURL: serverJarURL,
                scid: scid,
                allowUnverifiedAsset: allowUnverifiedAsset
            )
            try assertActiveGeneration(myGen)

            // 3. Localhost-only ephemeral port forward (`tcp:0`)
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
            let childPID = try spawnServerProcess(scid: scid, remoteJarPath: remoteJarPath)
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

            // 5. Connect to `127.0.0.1:<localPort>` with bounded retry window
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
            let cleanup = stopSyncCleanup(onlyIfGeneration: myGen)
            if let portToRemove = cleanup.forwardPort {
                await removeADBForward(localPort: portToRemove)
            }
            if cleanup.didCleanup && !wasStopped && !(error is CancellationError) {
                transition(to: .failed(SecretRedactor.redact(error.localizedDescription)), ifGeneration: cleanup.targetGeneration)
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

        var videoHandle: ManagedFD?
        var audioHandle: ManagedFD?
        var controlHandle: ManagedFD?

        func cleanupAttemptHandles() {
            state.withLock { s in
                if s.generation == myGen {
                    if let vh = videoHandle, s.videoHandle === vh { s.videoHandle = nil }
                    if let ah = audioHandle, s.audioHandle === ah { s.audioHandle = nil }
                    if let ch = controlHandle, s.controlHandle === ch { s.controlHandle = nil }
                }
            }
            if let vh = videoHandle { vh.shutdown(); vh.releaseOwner(); videoHandle = nil }
            if let ah = audioHandle { ah.shutdown(); ah.releaseOwner(); audioHandle = nil }
            if let ch = controlHandle { ch.shutdown(); ch.releaseOwner(); controlHandle = nil }
        }

        do {
            // 1. Video socket (first socket carries dummy byte + 64B device name + 4B video codec ID)
            let vfd = try Self.connectLoopbackSocket(port: port, recvTimeoutSeconds: handshakeTimeoutSeconds)
            let vh = ManagedFD(fd: vfd, initialOwners: 1)
            videoHandle = vh
            try publishPendingHandle(vh, slot: .video, generation: myGen)

            // Wait for 1-byte dummy byte confirming server accepted localabstract socket
            let dummy = try Self.readExact(fd: vfd, count: 1)
            guard dummy.first == 0x00 else {
                throw NexusDroidError.verificationFailed("Unexpected scrcpy dummy byte: \(dummy.first.map(String.init) ?? "eof")")
            }

            // 2. Audio socket (when requested) + 3. Control socket
            if enableAudio {
                let afd = try Self.connectLoopbackSocket(port: port, recvTimeoutSeconds: handshakeTimeoutSeconds)
                let ah = ManagedFD(fd: afd, initialOwners: 1)
                audioHandle = ah
                try publishPendingHandle(ah, slot: .audio, generation: myGen)
            }
            let cfd = try Self.connectLoopbackSocket(port: port, recvTimeoutSeconds: handshakeTimeoutSeconds)
            let ch = ManagedFD(fd: cfd, initialOwners: 1)
            controlHandle = ch
            try publishPendingHandle(ch, slot: .control, generation: myGen)

            // 4. Device metadata (64-byte UTF-8 null-padded name on first socket)
            let nameBytes = try Self.readExact(fd: vfd, count: ScrcpyProtocol.deviceNameFieldBytes)
            let deviceName = ScrcpyProtocol.decodeDeviceName(nameBytes)

            // 5. Video stream codec metadata (4 bytes in scrcpy v5.1: "h264").
            // Audio's 4-byte codec header is read asynchronously inside `runAudioLoop` with `SO_RCVTIMEO` still active (`R18-P2-03`).
            let videoCodecBytes = try Self.readExact(fd: vfd, count: 4)
            let videoCodec = readBigEndianUInt32(videoCodecBytes, offset: 0)
            guard videoCodec == ScrcpyProtocol.videoCodecH264 else {
                throw NexusDroidError.verificationFailed(String(format: "Unsupported scrcpy video codec 0x%08x", videoCodec))
            }

            // Clear handshake recv timeout on video & control; keep audio recv timeout until 4B audio codec header arrives (`R18-P2-03`).
            Self.setReceiveTimeout(fd: vfd, seconds: 0)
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
                cleanupAttemptHandles()
                throw CancellationError()
            }

            let stats = videoDecoder.stats
            transition(to: .streaming(deviceName: deviceName, width: stats.width, height: stats.height), ifGeneration: myGen)

            // Transfer initial owner references cleanly to each reader loop (`R18-P1-01`).
            let handedVideo = vh
            let handedAudio = audioHandle
            let handedControl = ch
            videoHandle = nil
            audioHandle = nil
            controlHandle = nil

            ioQueue.async {
                Self.runVideoLoop(handle: handedVideo, context: context)
            }
            if enableAudio, let handedAudio {
                ioQueue.async {
                    Self.runAudioLoop(handle: handedAudio, context: context)
                }
            }
            ioQueue.async {
                Self.runControlReaderLoop(handle: handedControl, context: context)
            }
        } catch {
            cleanupAttemptHandles()
            throw error
        }
    }

    /// Enqueues a host-to-device control message onto a bounded serial background queue (never blocks the main thread).
    /// High-frequency `.move` touch events coalesce IN-PLACE at the tail of the FIFO queue so `DOWN -> MOVE -> UP` order is strictly preserved (`R18-P1-05`).
    /// Outbound `.setClipboard` payloads are filtered through `ClipboardPrivacyFilter` (`R18-P1-05`).
    @discardableResult
    public func sendControl(_ message: ScrcpyControlMessage) -> Bool {
        if case .setClipboard(_, let text, _) = message {
            guard ClipboardPrivacyFilter.isAndroidOriginTextAllowed(text, allowEmpty: false) else {
                return false
            }
        }

        let canSend = state.withLock { !$0.stopping && $0.controlHandle != nil }
        guard canSend else { return false }

        let payload = message.encode()
        let touchMovePointerId: Int64?
        if case .injectTouch(let action, let pointerId, _, _, _, _) = message, action == .move {
            touchMovePointerId = pointerId
        } else {
            touchMovePointerId = nil
        }

        let shouldSchedule: Bool = controlQueueState.withLock { q in
            if let ptrId = touchMovePointerId, q.queue.last?.touchMovePointerId == ptrId {
                q.queue[q.queue.count - 1] = QueuedControl(payload: payload, touchMovePointerId: ptrId)
            } else {
                if q.queue.count >= ControlQueueState.maxQueuedMessages {
                    q.queue.removeFirst()
                }
                q.queue.append(QueuedControl(payload: payload, touchMovePointerId: touchMovePointerId))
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
            let nextItem: QueuedControl? = controlQueueState.withLock { q in
                if !q.queue.isEmpty {
                    return q.queue.removeFirst()
                }
                q.draining = false
                return nil
            }
            guard let item = nextItem else { return }

            // Atomically snapshot `(controlHandle, generation)` in one lock (`R18-P1-02`).
            let (handle, gen): (ManagedFD?, UInt64) = state.withLock { s in
                (s.stopping ? nil : s.controlHandle, s.generation)
            }
            guard let handle, let fd = handle.retainOwner() else {
                controlQueueState.withLock {
                    $0.queue.removeAll()
                    $0.draining = false
                }
                return
            }

            let wroteOK: Bool
            do {
                defer { handle.releaseOwner() }
                wroteOK = Self.writeAll(fd: fd, data: item.payload)
            }

            if !wroteOK {
                controlQueueState.withLock {
                    $0.queue.removeAll()
                    $0.draining = false
                }
                handleStreamTerminated(generation: gen, reason: "scrcpy control socket write failed")
                return
            }
        }
    }

    /// Gracefully stops the session, shuts down all sockets safely, terminates the server process group, and removes the ADB forward.
    public func stop() async {
        let cleanup = stopSyncCleanup(invalidateGeneration: true)
        if let port = cleanup.forwardPort {
            await removeADBForward(localPort: port)
        }
        if cleanup.didCleanup {
            transition(to: .stopped, ifGeneration: cleanup.targetGeneration)
        }
    }

    /// Synchronously shuts down sockets, reaps the scrcpy-server process group, and removes any active `adb forward`
    /// within a bounded deadline so `NSApplication.willTerminate` leaves zero orphaned ADB forward ports (`R21-P1-02`).
    public func stopSynchronouslyForTermination(forwardRemovalTimeoutSeconds: TimeInterval = 1.5) {
        let cleanup = stopSyncCleanup(invalidateGeneration: true, synchronousReap: true)
        if let port = cleanup.forwardPort {
            let clampedTimeout = forwardRemovalTimeoutSeconds.isFinite
                ? max(0.05, min(forwardRemovalTimeoutSeconds, 10.0))
                : 1.5
            let proc = Process()
            proc.executableURL = paths.adbURL
            proc.arguments = ["-s", serial, "forward", "--remove", "tcp:\(port)"]
            proc.environment = paths.baseEnvironment
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                let deadline = Date().addingTimeInterval(clampedTimeout)
                while proc.isRunning && Date() < deadline {
                    usleep(25_000)
                }
                if proc.isRunning {
                    proc.terminate()
                    for _ in 0..<4 where proc.isRunning {
                        usleep(25_000)
                    }
                    if proc.isRunning, proc.processIdentifier > 1 {
                        _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                    }
                    cleanup.failureHandler?(port, "Timed out removing adb forward tcp:\(port)")
                } else if proc.terminationStatus != 0 {
                    cleanup.failureHandler?(
                        port,
                        "adb forward --remove tcp:\(port) exited with status \(proc.terminationStatus)"
                    )
                }
            } catch {
                cleanup.failureHandler?(port, SecretRedactor.redact(error.localizedDescription))
            }
        }
        if cleanup.didCleanup {
            transition(to: .stopped, ifGeneration: cleanup.targetGeneration)
        }
    }

    private func handleStreamTerminated(generation: UInt64, reason: String?) {
        let cleanup = stopSyncCleanup(onlyIfGeneration: generation)
        guard cleanup.didCleanup else { return }
        if let port = cleanup.forwardPort {
            Self.detachForwardRemoval(
                adbURL: paths.adbURL,
                env: paths.baseEnvironment,
                serial: serial,
                localPort: port,
                onFailure: cleanup.failureHandler
            )
        }
        if let reason, !reason.isEmpty {
            transition(to: .failed(SecretRedactor.redact(reason)), ifGeneration: cleanup.targetGeneration)
        } else {
            transition(to: .stopped, ifGeneration: cleanup.targetGeneration)
        }
    }

    @discardableResult
    private func stopSyncCleanup(
        invalidateGeneration: Bool = false,
        onlyIfGeneration: UInt64? = nil,
        synchronousReap: Bool = false
    ) -> CleanupResult {
        let (didCleanup, targetGen, handles, childPID, forwardPort, failureHandler): (Bool, UInt64, [ManagedFD], pid_t, Int?, ForwardCleanupFailureHandler?) = state.withLock { s in
            if let onlyIfGeneration, (s.generation != onlyIfGeneration || s.stopping) {
                return (false, s.generation, [], 0, nil, nil)
            }
            if invalidateGeneration {
                s.generation &+= 1
            }
            s.stopping = true
            var active: [ManagedFD] = []
            if let vh = s.videoHandle { active.append(vh); s.videoHandle = nil }
            if let ah = s.audioHandle { active.append(ah); s.audioHandle = nil }
            if let ch = s.controlHandle { active.append(ch); s.controlHandle = nil }
            let pid = s.serverChildPID
            s.serverChildPID = 0
            let port = s.forwardedLocalPort
            s.forwardedLocalPort = nil
            s.scid = nil
            return (true, s.generation, active, pid, port, s.forwardFailureHandler)
        }

        guard didCleanup else {
            return CleanupResult(didCleanup: false, targetGeneration: targetGen, forwardPort: nil, failureHandler: nil)
        }

        controlQueueState.withLock { q in
            q.queue.removeAll()
        }

        // Only `shutdown()` here so blocked reader/writer threads wake up cleanly and close their FDs on `defer` (`R18-P1-01`).
        for handle in handles {
            handle.shutdown()
        }

        audioPlayer.stop()
        videoDecoder.reset()

        if childPID > 0 {
            reapServerProcess(childPID, synchronous: synchronousReap)
        }
        return CleanupResult(
            didCleanup: true,
            targetGeneration: targetGen,
            forwardPort: forwardPort,
            failureHandler: failureHandler
        )
    }

    // MARK: - Private Stream Reader Loops (Static, Zero Strong-Self Retain, Owns FD Close)

    private static func runVideoLoop(handle: ManagedFD, context: ReaderContext) {
        defer { handle.releaseOwner() }
        let fd = handle.rawDescriptorForSetup
        guard fd >= 0 else { return }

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

    private static func runAudioLoop(handle: ManagedFD, context: ReaderContext) {
        defer { handle.releaseOwner() }
        let fd = handle.rawDescriptorForSetup
        guard fd >= 0 else { return }

        // Read 4-byte audio codec header while handshake `SO_RCVTIMEO` is still active (`R18-P2-03`).
        guard let codecBytes = try? readExact(fd: fd, count: 4) else {
            return
        }
        let audioCodec = readBigEndianUInt32(codecBytes, offset: 0)
        guard audioCodec == ScrcpyProtocol.audioCodecRAW else {
            // 0 = cleanly disabled by device; 1 = audio capture error; keep video streaming.
            return
        }
        // Clear receive timeout only after audio codec handshake succeeds (`R18-P2-03`).
        setReceiveTimeout(fd: fd, seconds: 0)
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

    private static func runControlReaderLoop(handle: ManagedFD, context: ReaderContext) {
        defer { handle.releaseOwner() }
        let fd = handle.rawDescriptorForSetup
        guard fd >= 0 else { return }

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
                        buffer = Data()
                    }
                    if case .clipboard(let text) = msg {
                        // Enforce symmetric clipboard privacy filter on inbound Android clipboard (`R18-P1-05`).
                        guard ClipboardPrivacyFilter.isAndroidOriginTextAllowed(text, allowEmpty: false) else {
                            continue
                        }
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

    private func publishPendingHandle(_ handle: ManagedFD, slot: FDSlot, generation: UInt64) throws {
        let accepted: Bool = state.withLock { s in
            guard s.generation == generation, !s.stopping else { return false }
            switch slot {
            case .video: s.videoHandle = handle
            case .audio: s.audioHandle = handle
            case .control: s.controlHandle = handle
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

    /// Reads the local `scrcpy-server` JAR via `O_RDONLY | O_NOFOLLOW | O_CLOEXEC` into an isolated `0600` temp snapshot,
    /// verifies its SHA-256 on the exact copied bytes (eliminating TOCTOU), and pushes to a per-session remote path
    /// `/data/local/tmp/nexus-scrcpy-server-<scid>.jar` so concurrent sessions with `cleanup=true` never race (`R18-P2-02`).
    private func ensureServerJarOnDevice(
        localURL: URL,
        scid: String,
        allowUnverifiedAsset: Bool
    ) async throws -> String {
        let srcFD = Darwin.open(localURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard srcFD >= 0 else {
            throw NexusDroidError.commandFailed(
                command: "open scrcpy-server (O_NOFOLLOW)",
                exitCode: errno,
                stderr: String(cString: strerror(errno))
            )
        }
        defer { Darwin.close(srcFD) }

        var st = stat()
        guard Darwin.fstat(srcFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw NexusDroidError.verificationFailed("scrcpy-server asset must be a regular non-symlink file")
        }

        let snapshotURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexus-scrcpy-snapshot-\(scid)-\(UUID().uuidString).jar")
        let dstFD = Darwin.open(snapshotURL.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard dstFD >= 0 else {
            throw NexusDroidError.commandFailed(
                command: "create scrcpy snapshot",
                exitCode: errno,
                stderr: String(cString: strerror(errno))
            )
        }
        defer { try? FileManager.default.removeItem(at: snapshotURL) }

        var hasher = SHA256()
        var totalBytes: Int64 = 0
        var ioBuf = [UInt8](repeating: 0, count: 64 * 1024)
        var copyOK = true
        while true {
            let n = Darwin.read(srcFD, &ioBuf, ioBuf.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                copyOK = false
                break
            }
            totalBytes += Int64(n)
            if totalBytes > 16 * 1024 * 1024 {
                copyOK = false
                break
            }
            hasher.update(data: ioBuf[0..<n])
            var written = 0
            while written < n {
                let w = ioBuf.withUnsafeBytes { raw in
                    Darwin.write(dstFD, raw.baseAddress!.advanced(by: written), n - written)
                }
                if w > 0 {
                    written += w
                } else if w < 0 && errno == EINTR {
                    continue
                } else {
                    copyOK = false
                    break
                }
            }
            if !copyOK { break }
        }
        Darwin.close(dstFD)
        guard copyOK, totalBytes > 0 else {
            throw NexusDroidError.verificationFailed("Failed to snapshot scrcpy-server JAR safely")
        }

        let actualSHA256 = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if !allowUnverifiedAsset {
            let expectedSHA256 = BuiltInAssetCatalog.spec(for: .scrcpyServer).expectedSHA256.lowercased()
            guard actualSHA256 == expectedSHA256 else {
                throw NexusDroidError.verificationFailed(
                    "scrcpy-server snapshot SHA-256 mismatch (expected \(expectedSHA256), got \(actualSHA256))"
                )
            }
        }

        let remotePath = "/data/local/tmp/nexus-scrcpy-server-\(scid).jar"
        let pushRes = try await adb.runADB(["-s", serial, "push", snapshotURL.path, remotePath], timeout: 30)
        guard pushRes.succeeded else {
            throw NexusDroidError.commandFailed(
                command: "adb push scrcpy-server",
                exitCode: pushRes.exitCode,
                stderr: SecretRedactor.redact(pushRes.stderr)
            )
        }
        return remotePath
    }

    private func spawnServerProcess(scid: String, remoteJarPath: String) throws -> pid_t {
        let serverCmd = [
            "CLASSPATH=\(remoteJarPath)",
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
        // Isolate process group AND close unrelated host FDs in child (`R18-P2-01`).
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attrs, 0)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, paths.adbURL.path, &fileActions, &attrs, &cArgs, &cEnv)
        guard rc == 0, pid > 1 else {
            throw NexusDroidError.commandFailed(
                command: "posix_spawn scrcpy-server",
                exitCode: rc,
                stderr: String(cString: strerror(rc))
            )
        }
        return pid
    }

    private func reapServerProcess(_ pid: pid_t, synchronous: Bool = false) {
        // Guard against pid <= 1 so kill(-pid, ...) can never broadcast to init/own pgrp (`R18-P2-01`).
        guard pid > 1 else { return }
        _ = Darwin.kill(-pid, SIGTERM)
        if synchronous {
            var status: Int32 = 0
            for _ in 0..<10 {
                let r = Darwin.waitpid(pid, &status, WNOHANG)
                if r == pid || (r < 0 && errno == ECHILD) {
                    return
                }
                usleep(25_000)
            }
            _ = Darwin.kill(-pid, SIGKILL)
            for _ in 0..<20 {
                let r = Darwin.waitpid(pid, &status, WNOHANG)
                if r == pid || (r < 0 && errno != EINTR) {
                    return
                }
                usleep(10_000)
            }
            _ = Darwin.waitpid(pid, &status, WNOHANG)
            return
        }
        reapQueue.async {
            var status: Int32 = 0
            for _ in 0..<8 {
                let r = Darwin.waitpid(pid, &status, WNOHANG)
                if r == pid || (r < 0 && errno == ECHILD) {
                    return
                }
                usleep(50_000)
            }
            _ = Darwin.kill(-pid, SIGKILL)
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

        // Prevent child processes from inheriting mirroring sockets (`R18-P2-01`).
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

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
    /// Overflow-safe against malformed varint lengths and out-of-bounds fixed fields (`R18-P1-04`).
    public static func decodeScreenshotPNG(fromGRPCFrame frame: Data) -> Data? {
        guard frame.count >= 5, frame[frame.startIndex] == 0x00 else { return nil }
        let msgLenU32 = readBigEndianUInt32(frame, offset: 1)
        guard UInt64(msgLenU32) <= UInt64(frame.count - 5) else { return nil }
        let msgLen = Int(msgLenU32)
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
                guard idx <= payload.count, payload.count - idx >= 8 else { return nil }
                idx += 8
            case 2: // length-delimited
                guard let (fieldLen, start) = EmulatorGRPCClipCodec.decodeVarint(payload, from: idx) else { return nil }
                guard start <= payload.count, fieldLen <= UInt64(payload.count - start) else { return nil }
                let end = start + Int(fieldLen)
                if fieldNumber == 5 {
                    return payload.subdata(in: start..<end)
                }
                idx = end
            case 5: // 32-bit
                guard idx <= payload.count, payload.count - idx >= 4 else { return nil }
                idx += 4
            default:
                return nil
            }
        }
        return nil
    }

    /// Fetches a single PNG screenshot frame via the emulator's local authenticated gRPC endpoint.
    /// Passes Bearer auth via an atomic `0600` temp header file (never exposing tokens in `curl` `argv` — `R18-P1-04`).
    public static func fetchPNG(
        serial: String,
        expectedAVDName: String? = nil,
        runner: any ProcessRunning = SystemProcessRunner.shared,
        timeout: TimeInterval = 5
    ) async -> Data? {
        guard let endpoint = EmulatorGRPCClipCodec.discoverGRPCEndpoint(
            forSerial: serial,
            expectedAVDName: expectedAVDName
        ) else {
            return nil
        }
        let reqFrame = encodeGetScreenshotRequestFrame()
        let safeTimeout = (timeout.isFinite && timeout > 0) ? min(timeout, 300) : 5
        let maxTimeSecs = max(1, Int(safeTimeout.rounded(.up)))
        var args = [
            "--http2-prior-knowledge", "-sS",
            "--connect-timeout", "2",
            "--max-time", "\(maxTimeSecs)",
            "-X", "POST",
            "http://127.0.0.1:\(endpoint.port)/android.emulation.control.EmulatorController/getScreenshot",
            "-H", "content-type: application/grpc",
            "-H", "te: trailers",
            "--data-binary", "@-"
        ]

        var headerFileURL: URL?
        defer {
            if let headerFileURL {
                try? FileManager.default.removeItem(at: headerFileURL)
            }
        }
        if let token = endpoint.token, !token.isEmpty {
            guard !token.contains("\r"), !token.contains("\n"), !token.contains("\0") else {
                return nil
            }
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("nexus-grpc-hdr-\(UUID().uuidString).txt")
            let fd = Darwin.open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return nil }
            headerFileURL = tempURL
            let headerData = Data("authorization: Bearer \(token)\n".utf8)
            let wroteOK = headerData.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n > 0 { written += n }
                    else if n < 0 && errno == EINTR { continue }
                    else { return false }
                }
                return true
            }
            Darwin.close(fd)
            guard wroteOK else { return nil }
            args += ["-H", "@\(tempURL.path)"]
        }

        guard let res = try? await runner.run(
            executable: "/usr/bin/curl",
            arguments: args,
            environment: [:],
            workingDirectory: nil,
            stdinData: reqFrame,
            timeout: safeTimeout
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
