import AVFoundation
import Foundation
import Synchronization

/// Zero-dependency per-window 48 kHz 16-bit Stereo RAW PCM player backed by `AVAudioEngine` + `AVAudioPlayerNode`.
/// Serializes all `AVAudioEngine` / `AVAudioPlayerNode` mutations onto a dedicated `.userInteractive` queue,
/// defers HAL/mixer graph initialization until first `start()`, keeps queued buffers tightly bounded (< 40 ms watermark),
/// and automatically recovers across audio route / configuration changes.
public final class ScrcpyAudioPlayer: @unchecked Sendable {
    private static let queueKey = DispatchSpecificKey<Void>()

    private struct UncheckedBox<Value>: @unchecked Sendable {
        let value: Value
    }

    private struct State: Sendable {
        var running = false
        var isMuted = false
        var volume: Float = 1.0
        var queuedBuffers = 0
        var playedPackets: UInt64 = 0
        var droppedPackets: UInt64 = 0
    }

    private let state = Mutex(State())
    private let audioQueue = DispatchQueue(label: "dev.nexus.droid.scrcpy.audio", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let pcmFormat: AVAudioFormat
    private let maxQueuedBuffers: Int

    // Mutated exclusively on `audioQueue` (and cleaned up after draining `audioQueue` in `deinit`).
    private var generation: UInt64 = 0
    private var graphConfigured = false
    private var configObserver: (any NSObjectProtocol)?

    public init(maxQueuedBuffers: Int = 6) {
        self.maxQueuedBuffers = max(2, maxQueuedBuffers)
        // Standard non-interleaved float32 format for AVAudioPlayerNode at 48 kHz Stereo.
        // Graph attachment & `mainMixerNode` connection happen lazily on first `start()` inside `audioQueue`.
        self.pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: ScrcpyProtocol.rawAudioSampleRate,
            channels: AVAudioChannelCount(ScrcpyProtocol.rawAudioChannels),
            interleaved: false
        )!
        audioQueue.setSpecific(key: Self.queueKey, value: ())
    }

    deinit {
        if DispatchQueue.getSpecific(key: Self.queueKey) == nil {
            audioQueue.sync {}
        }
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        let wasRunning = state.withLock { s -> Bool in
            let prev = s.running
            s.running = false
            s.queuedBuffers = 0
            return prev
        }
        generation &+= 1
        if graphConfigured && (wasRunning || engine.isRunning) {
            let engineBox = UncheckedBox(value: engine)
            let playerBox = UncheckedBox(value: playerNode)
            if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
                playerBox.value.stop()
                engineBox.value.stop()
            } else {
                audioQueue.sync {
                    playerBox.value.stop()
                    engineBox.value.stop()
                }
            }
        }
    }

    private func onAudioQueueSync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            return try body()
        }
        return try audioQueue.sync(execute: body)
    }

    public var isMuted: Bool {
        get { state.withLock { $0.isMuted } }
        set { setMuted(newValue) }
    }

    public func setMuted(_ muted: Bool) {
        onAudioQueueSync {
            let effectiveVol: Float = state.withLock { s in
                s.isMuted = muted
                return s.isMuted ? 0.0 : s.volume
            }
            if graphConfigured {
                playerNode.volume = effectiveVol
            }
        }
    }

    public var volume: Float {
        get { state.withLock { $0.volume } }
        set { setVolume(newValue) }
    }

    public func setVolume(_ newVolume: Float) {
        let clamped: Float = newVolume.isNaN ? 0.0 : min(max(newVolume, 0.0), 1.0)
        onAudioQueueSync {
            let effectiveVol: Float = state.withLock { s in
                s.volume = clamped
                return s.isMuted ? 0.0 : s.volume
            }
            if graphConfigured {
                playerNode.volume = effectiveVol
            }
        }
    }

    public var stats: (playedPackets: UInt64, droppedPackets: UInt64) {
        state.withLock { ($0.playedPackets, $0.droppedPackets) }
    }

    public func start() throws {
        try onAudioQueueSync {
            let alreadyRunning = state.withLock { $0.running }
            if alreadyRunning && engine.isRunning {
                return
            }

            ensureGraphAndObserverConfiguredOnQueue()
            let effectiveVol = state.withLock { $0.isMuted ? Float(0.0) : $0.volume }
            playerNode.volume = effectiveVol
            generation &+= 1
            state.withLock { $0.queuedBuffers = 0 }

            engine.prepare()
            try engine.start()
            if engine.isRunning {
                playerNode.play()
            }
            state.withLock { $0.running = true }
        }
    }

    public func stop() {
        onAudioQueueSync {
            generation &+= 1
            let wasRunning = state.withLock { s -> Bool in
                let prev = s.running
                s.running = false
                s.queuedBuffers = 0
                return prev
            }
            guard graphConfigured, (wasRunning || engine.isRunning) else { return }
            playerNode.stop()
            engine.stop()
        }
    }

    private func ensureGraphAndObserverConfiguredOnQueue() {
        if !graphConfigured {
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: pcmFormat)
            graphConfigured = true
        } else {
            engine.connect(playerNode, to: engine.mainMixerNode, format: pcmFormat)
        }
        if configObserver == nil {
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                self?.audioQueue.async { [weak self] in
                    self?.handleConfigurationChangeOnQueue()
                }
            }
        }
    }

    private func handleConfigurationChangeOnQueue() {
        let isRunning = state.withLock { $0.running }
        guard isRunning, graphConfigured else { return }

        generation &+= 1
        state.withLock { $0.queuedBuffers = 0 }
        playerNode.stop()

        let effectiveVol = state.withLock { $0.isMuted ? Float(0.0) : $0.volume }
        engine.connect(playerNode, to: engine.mainMixerNode, format: pcmFormat)
        playerNode.volume = effectiveVol
        engine.prepare()
        do {
            try engine.start()
            if engine.isRunning {
                playerNode.play()
            }
        } catch {
            // Audio hardware temporarily unavailable (e.g. output unplugged or sleep/wake transition);
            // preserve `running == true` so the next configuration-change notification recovers playback.
        }
    }

    /// Converts interleaved 16-bit Signed Int Stereo PCM (`audio_codec=raw`) into an `AVAudioPCMBuffer`
    /// and schedules it onto `AVAudioPlayerNode` on `audioQueue`, dropping excess if queue exceeds `maxQueuedBuffers`.
    public func enqueueRawPCM(_ data: Data) {
        let bytesPerFrame = Int(ScrcpyProtocol.rawAudioChannels) * 2 // 2 ch * 2 bytes (Int16) = 4 bytes/frame
        let frameCount = data.count / bytesPerFrame
        guard frameCount > 0 else { return }

        onAudioQueueSync {
            let canAccept: Bool = state.withLock { s in
                guard s.running else { return false }
                if s.queuedBuffers >= maxQueuedBuffers {
                    s.droppedPackets += 1
                    return false
                }
                return true
            }
            guard canAccept else { return }

            guard graphConfigured, engine.isRunning else {
                state.withLock { $0.droppedPackets += 1 }
                return
            }

            guard let buffer = Self.convertInt16StereoToFloatBuffer(data, frameCount: frameCount, format: pcmFormat) else {
                return
            }

            state.withLock { s in
                s.queuedBuffers += 1
                s.playedPackets += 1
            }
            let gen = self.generation
            playerNode.scheduleBuffer(buffer) { [weak self] in
                self?.audioQueue.async { [weak self] in
                    guard let self, self.generation == gen else { return }
                    self.state.withLock { s in
                        s.queuedBuffers = max(0, s.queuedBuffers - 1)
                    }
                }
            }
        }
    }

    /// Pure conversion helper tested independently of hardware audio outputs.
    /// Alignment-safe for arbitrary odd-offset `Data` slices and fail-closed on non-float32 / interleaved / mono formats.
    public static func convertInt16StereoToFloatBuffer(
        _ pcmData: Data,
        frameCount: Int,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard format.commonFormat == .pcmFormatFloat32,
              !format.isInterleaved,
              format.channelCount >= 2,
              frameCount > 0,
              frameCount <= Int(AVAudioFrameCount.max) / 4,
              pcmData.count >= frameCount * 4,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channels = buffer.floatChannelData else {
            return nil
        }

        let channelBuffers = UnsafeBufferPointer(start: channels, count: Int(buffer.format.channelCount))
        guard channelBuffers.count >= 2 else {
            return nil
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        let left = channelBuffers[0]
        let right = channelBuffers[1]
        let scale: Float = 1.0 / 32768.0

        pcmData.withUnsafeBytes { raw in
            for i in 0..<frameCount {
                let byteOffset = i * 4
                let l = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self))
                let r = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: byteOffset + 2, as: Int16.self))
                left[i] = Float(l) * scale
                right[i] = Float(r) * scale
            }
        }
        return buffer
    }
}
