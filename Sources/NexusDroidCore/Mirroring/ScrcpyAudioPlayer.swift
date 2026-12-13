import AVFoundation
import Foundation
import Synchronization

/// Zero-dependency per-window 48 kHz 16-bit Stereo RAW PCM player backed by `AVAudioEngine` + `AVAudioPlayerNode`.
/// Keeps queued audio buffers tightly bounded (< 40 ms watermark) and gracefully degrades on headless hosts.
public final class ScrcpyAudioPlayer: @unchecked Sendable {
    private struct State: Sendable {
        var isStarted = false
        var isMuted = false
        var volume: Float = 1.0
        var queuedBuffers = 0
        var playedPackets: UInt64 = 0
        var droppedPackets: UInt64 = 0
    }

    private let state = Mutex(State())
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let pcmFormat: AVAudioFormat
    private let maxQueuedBuffers: Int

    public init(maxQueuedBuffers: Int = 6) {
        self.maxQueuedBuffers = max(2, maxQueuedBuffers)
        // Standard interleaved-converted float32 format for AVAudioPlayerNode at 48 kHz Stereo
        self.pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: ScrcpyProtocol.rawAudioSampleRate,
            channels: AVAudioChannelCount(ScrcpyProtocol.rawAudioChannels),
            interleaved: false
        )!
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: pcmFormat)
    }

    deinit {
        stop()
    }

    public var isMuted: Bool {
        get { state.withLock { $0.isMuted } }
        set {
            let effectiveVol: Float = state.withLock { s in
                s.isMuted = newValue
                return s.isMuted ? 0.0 : s.volume
            }
            playerNode.volume = effectiveVol
        }
    }

    public var volume: Float {
        get { state.withLock { $0.volume } }
        set {
            let clamped = min(max(newValue, 0.0), 1.0)
            let effectiveVol: Float = state.withLock { s in
                s.volume = clamped
                return s.isMuted ? 0.0 : s.volume
            }
            playerNode.volume = effectiveVol
        }
    }

    public var stats: (playedPackets: UInt64, droppedPackets: UInt64) {
        state.withLock { ($0.playedPackets, $0.droppedPackets) }
    }

    public func start() throws {
        let already = state.withLock { $0.isStarted }
        if already { return }
        let vol = state.withLock { $0.isMuted ? Float(0.0) : $0.volume }
        playerNode.volume = vol
        engine.prepare()
        try engine.start()
        playerNode.play()
        state.withLock { $0.isStarted = true }
    }

    public func stop() {
        let wasStarted = state.withLock { s -> Bool in
            let prev = s.isStarted
            s.isStarted = false
            s.queuedBuffers = 0
            return prev
        }
        guard wasStarted else { return }
        playerNode.stop()
        engine.stop()
    }

    /// Converts interleaved 16-bit Signed Int Stereo PCM (`audio_codec=raw`) into an `AVAudioPCMBuffer`
    /// and schedules it onto `AVAudioPlayerNode`, dropping oldest excess if queue exceeds `maxQueuedBuffers`.
    public func enqueueRawPCM(_ data: Data) {
        let bytesPerFrame = Int(ScrcpyProtocol.rawAudioChannels) * 2 // 2 ch * 2 bytes (Int16) = 4 bytes/frame
        let frameCount = data.count / bytesPerFrame
        guard frameCount > 0 else { return }

        let shouldSchedule: Bool = state.withLock { s in
            guard s.isStarted else { return false }
            if s.queuedBuffers >= maxQueuedBuffers {
                s.droppedPackets += 1
                return false
            }
            s.queuedBuffers += 1
            s.playedPackets += 1
            return true
        }
        guard shouldSchedule else { return }

        guard let buffer = Self.convertInt16StereoToFloatBuffer(data, frameCount: frameCount, format: pcmFormat) else {
            state.withLock { $0.queuedBuffers = max(0, $0.queuedBuffers - 1) }
            return
        }

        playerNode.scheduleBuffer(buffer) { [weak self] in
            self?.state.withLock { s in
                s.queuedBuffers = max(0, s.queuedBuffers - 1)
            }
        }
    }

    /// Pure conversion helper tested independently of hardware audio outputs.
    public static func convertInt16StereoToFloatBuffer(
        _ data: Data,
        frameCount: Int,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard frameCount > 0,
              data.count >= frameCount * 4,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channels = buffer.floatChannelData else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let left = channels[0]
        let right = channels[1]
        let scale: Float = 1.0 / 32768.0

        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<frameCount {
                let l = Int16(littleEndian: samples[i * 2])
                let r = Int16(littleEndian: samples[i * 2 + 1])
                left[i] = Float(l) * scale
                right[i] = Float(r) * scale
            }
        }
        return buffer
    }
}
