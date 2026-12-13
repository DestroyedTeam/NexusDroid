import AVFoundation
import CoreMedia
import Foundation
import Synchronization

public struct MirroringVideoStats: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let decodedFrames: UInt64
    public let configUpdates: UInt64
    public let droppedBeforeConfig: UInt64
    public let lastPTSUs: UInt64

    public init(
        width: Int = 0,
        height: Int = 0,
        decodedFrames: UInt64 = 0,
        configUpdates: UInt64 = 0,
        droppedBeforeConfig: UInt64 = 0,
        lastPTSUs: UInt64 = 0
    ) {
        self.width = width
        self.height = height
        self.decodedFrames = decodedFrames
        self.configUpdates = configUpdates
        self.droppedBeforeConfig = droppedBeforeConfig
        self.lastPTSUs = lastPTSUs
    }
}

/// Zero-dependency Apple Silicon H.264 VideoToolbox / `AVSampleBufferDisplayLayer` decoder pipeline.
/// Rebuilds `CMVideoFormatDescription` dynamically on SPS/PPS config packets (rotation & resolution changes)
/// and enqueues AVCC `CMSampleBuffer` frames with `kCMSampleAttachmentKey_DisplayImmediately = true`.
public final class ScrcpyVideoDecoder: @unchecked Sendable {
    public typealias SampleBufferCallback = @Sendable (CMSampleBuffer) -> Void
    public typealias DimensionsCallback = @Sendable (Int, Int) -> Void
    public typealias KeyFrameRequestCallback = @Sendable () -> Void

    private static let keyFrameRequestCooldownSeconds: TimeInterval = 1.0

    private struct UncheckedBox<Value>: @unchecked Sendable {
        let value: Value
    }

    private struct State: @unchecked Sendable {
        weak var displayLayer: AVSampleBufferDisplayLayer?
        var formatDescription: CMVideoFormatDescription?
        var cachedSPS: [Data] = []
        var cachedPPS: [Data] = []
        var width: Int = 0
        var height: Int = 0
        var decodedFrames: UInt64 = 0
        var configUpdates: UInt64 = 0
        var droppedBeforeConfig: UInt64 = 0
        var lastPTSUs: UInt64 = 0
        var needsKeyFrame: Bool = true
        var lastKeyFrameRequestTime: TimeInterval = 0
        var dropEpoch: UInt64 = 0
        var sampleCallback: SampleBufferCallback?
        var dimensionsCallback: DimensionsCallback?
        var keyFrameRequestCallback: KeyFrameRequestCallback?
    }

    private let state = Mutex(State())

    public init(
        displayLayer: AVSampleBufferDisplayLayer? = nil,
        onSampleBuffer: SampleBufferCallback? = nil,
        onDimensionsChanged: DimensionsCallback? = nil,
        onKeyFrameNeeded: KeyFrameRequestCallback? = nil
    ) {
        state.withLock { s in
            s.displayLayer = displayLayer
            s.sampleCallback = onSampleBuffer
            s.dimensionsCallback = onDimensionsChanged
            s.keyFrameRequestCallback = onKeyFrameNeeded
            s.needsKeyFrame = true
        }
    }

    private static func runOnMainActor(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                work()
            }
        } else {
            DispatchQueue.main.async {
                work()
            }
        }
    }

    public func attachDisplayLayer(_ layer: AVSampleBufferDisplayLayer?) {
        state.withLock { s in
            s.displayLayer = layer
            s.needsKeyFrame = true
            s.dropEpoch &+= 1
        }
        if let layer {
            let box = UncheckedBox(value: layer)
            Self.runOnMainActor {
                box.value.sampleBufferRenderer.flush()
            }
        }
    }

    public func setCallbacks(
        onSampleBuffer: SampleBufferCallback? = nil,
        onDimensionsChanged: DimensionsCallback? = nil,
        onKeyFrameNeeded: KeyFrameRequestCallback? = nil
    ) {
        state.withLock { s in
            if let onSampleBuffer { s.sampleCallback = onSampleBuffer }
            if let onDimensionsChanged { s.dimensionsCallback = onDimensionsChanged }
            if let onKeyFrameNeeded { s.keyFrameRequestCallback = onKeyFrameNeeded }
        }
    }

    public var stats: MirroringVideoStats {
        state.withLock { s in
            MirroringVideoStats(
                width: s.width,
                height: s.height,
                decodedFrames: s.decodedFrames,
                configUpdates: s.configUpdates,
                droppedBeforeConfig: s.droppedBeforeConfig,
                lastPTSUs: s.lastPTSUs
            )
        }
    }

    /// Updates reported dimensions from a `scrcpy v5.1` `PACKET_FLAG_SESSION` meta packet.
    public func handleSessionDimensions(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        let callback: DimensionsCallback? = state.withLock { s in
            let changed = (s.width != width || s.height != height)
            s.width = width
            s.height = height
            return changed ? s.dimensionsCallback : nil
        }
        callback?(width, height)
    }

    /// Resets format state and flushes any queued frames in the attached display layer.
    public func reset() {
        let layerBox: UncheckedBox<AVSampleBufferDisplayLayer>? = state.withLock { s in
            s.formatDescription = nil
            s.cachedSPS.removeAll()
            s.cachedPPS.removeAll()
            s.needsKeyFrame = true
            s.lastKeyFrameRequestTime = 0
            s.dropEpoch &+= 1
            return s.displayLayer.map(UncheckedBox.init(value:))
        }
        if let layerBox {
            Self.runOnMainActor {
                layerBox.value.sampleBufferRenderer.flush()
            }
        }
    }

    private func markNeedsKeyFrameAndRequestIfAllowed(bumpDropEpoch: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let callback: KeyFrameRequestCallback? = state.withLock { s in
            s.needsKeyFrame = true
            if bumpDropEpoch {
                s.dropEpoch &+= 1
            }
            guard let cb = s.keyFrameRequestCallback else { return nil }
            if s.lastKeyFrameRequestTime == 0 || (now - s.lastKeyFrameRequestTime) >= Self.keyFrameRequestCooldownSeconds {
                s.lastKeyFrameRequestTime = now
                return cb
            }
            return nil
        }
        callback?()
    }

    /// Processes a single H.264 Annex-B packet received from `scrcpy-server`.
    /// Returns the created `CMSampleBuffer` if media frame data was produced (nil for config-only or gated non-keyframe packets).
    @discardableResult
    public func decodeAnnexBPacket(
        _ payload: Data,
        ptsUs: UInt64,
        isConfig: Bool,
        isKeyFrame: Bool
    ) throws -> CMSampleBuffer? {
        let parsed = H264AnnexBConverter.parsePacket(payload)

        // Update CMVideoFormatDescription whenever SPS/PPS appear (config packet or inline with IDR)
        if !parsed.sps.isEmpty || !parsed.pps.isEmpty {
            let (spsList, ppsList): ([Data], [Data]) = state.withLock { s in
                if !parsed.sps.isEmpty {
                    s.cachedSPS = parsed.sps
                    if parsed.pps.isEmpty {
                        s.cachedPPS.removeAll()
                        s.formatDescription = nil
                    }
                }
                if !parsed.pps.isEmpty {
                    s.cachedPPS = parsed.pps
                }
                return (s.cachedSPS, s.cachedPPS)
            }
            if !spsList.isEmpty && !ppsList.isEmpty {
                let formatDesc = try Self.makeH264FormatDescription(spsList: spsList, ppsList: ppsList)
                let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
                let dimCallback: DimensionsCallback? = state.withLock { s in
                    s.formatDescription = formatDesc
                    s.configUpdates += 1
                    let w = Int(dims.width)
                    let h = Int(dims.height)
                    let changed = (w > 0 && h > 0 && (s.width != w || s.height != h))
                    if w > 0 && h > 0 {
                        s.width = w
                        s.height = h
                    }
                    return changed ? s.dimensionsCallback : nil
                }
                if dims.width > 0 && dims.height > 0 {
                    dimCallback?(Int(dims.width), Int(dims.height))
                }
            }
        }

        if isConfig || parsed.avccFrameData.isEmpty {
            return nil
        }

        let effectiveIsKeyFrame = isKeyFrame || parsed.containsIDR

        enum FrameGateDecision {
            case missingConfig
            case skipWaitingForKeyFrame(KeyFrameRequestCallback?)
            case decode(CMVideoFormatDescription, UInt64)
        }

        let now = ProcessInfo.processInfo.systemUptime
        let decision: FrameGateDecision = state.withLock { s in
            guard let formatDesc = s.formatDescription else {
                s.droppedBeforeConfig += 1
                return .missingConfig
            }
            if s.needsKeyFrame && !effectiveIsKeyFrame {
                var cbToFire: KeyFrameRequestCallback?
                if let cb = s.keyFrameRequestCallback,
                   (s.lastKeyFrameRequestTime == 0 || (now - s.lastKeyFrameRequestTime) >= Self.keyFrameRequestCooldownSeconds) {
                    s.lastKeyFrameRequestTime = now
                    cbToFire = cb
                }
                return .skipWaitingForKeyFrame(cbToFire)
            }
            return .decode(formatDesc, s.dropEpoch)
        }

        let formatDesc: CMVideoFormatDescription
        let decodeEpoch: UInt64
        switch decision {
        case .missingConfig:
            return nil
        case .skipWaitingForKeyFrame(let cb):
            cb?()
            return nil
        case .decode(let desc, let epoch):
            formatDesc = desc
            decodeEpoch = epoch
        }

        let sampleBuffer = try Self.makeSampleBuffer(
            avccData: parsed.avccFrameData,
            formatDescription: formatDesc,
            ptsUs: ptsUs,
            isKeyFrame: effectiveIsKeyFrame
        )

        let (callback, layerBox, enqueueEpoch): (SampleBufferCallback?, UncheckedBox<AVSampleBufferDisplayLayer>?, UInt64) = state.withLock { s in
            if effectiveIsKeyFrame && s.dropEpoch == decodeEpoch {
                s.needsKeyFrame = false
            }
            s.decodedFrames += 1
            s.lastPTSUs = ptsUs & ScrcpyProtocol.packetPTSMask
            return (s.sampleCallback, s.displayLayer.map(UncheckedBox.init(value:)), s.dropEpoch)
        }

        if let layerBox {
            let sampleBox = UncheckedBox(value: sampleBuffer)
            Self.runOnMainActor { [weak self] in
                guard let self else { return }
                guard self.state.withLock({ $0.dropEpoch == enqueueEpoch }) else { return }
                let renderer = layerBox.value.sampleBufferRenderer
                if renderer.status == .failed {
                    renderer.flush()
                    self.markNeedsKeyFrameAndRequestIfAllowed(bumpDropEpoch: true)
                    return
                }
                if renderer.isReadyForMoreMediaData {
                    renderer.enqueue(sampleBox.value)
                } else {
                    self.markNeedsKeyFrameAndRequestIfAllowed(bumpDropEpoch: true)
                }
            }
        }
        callback?(sampleBuffer)
        return sampleBuffer
    }

    // MARK: - CoreMedia Builders

    public static func makeH264FormatDescription(spsList: [Data], ppsList: [Data]) throws -> CMVideoFormatDescription {
        guard !spsList.isEmpty, !ppsList.isEmpty else {
            throw NexusDroidError.verificationFailed("Cannot build H.264 CMFormatDescription without both SPS and PPS")
        }
        guard spsList.count <= 31 else {
            throw NexusDroidError.verificationFailed("H.264 SPS count (\(spsList.count)) exceeds maximum 31")
        }
        guard ppsList.count <= 255 else {
            throw NexusDroidError.verificationFailed("H.264 PPS count (\(ppsList.count)) exceeds maximum 255")
        }
        guard !spsList.contains(where: \.isEmpty), !ppsList.contains(where: \.isEmpty) else {
            throw NexusDroidError.verificationFailed("Cannot build H.264 CMFormatDescription with empty SPS/PPS parameter set")
        }

        let paramSets = spsList + ppsList
        let totalBytes = paramSets.reduce(0) { $0 + $1.count }
        var flatBytes: [UInt8] = []
        flatBytes.reserveCapacity(totalBytes)
        var offsets: [Int] = []
        var sizes: [Int] = []
        offsets.reserveCapacity(paramSets.count)
        sizes.reserveCapacity(paramSets.count)

        for set in paramSets {
            offsets.append(flatBytes.count)
            sizes.append(set.count)
            flatBytes.append(contentsOf: set)
        }

        var formatDesc: CMFormatDescription?
        let status: OSStatus = try flatBytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else {
                throw NexusDroidError.verificationFailed("Empty H.264 parameter set buffer")
            }
            var pointers: [UnsafePointer<UInt8>] = []
            pointers.reserveCapacity(offsets.count)
            for offset in offsets {
                pointers.append(base.advanced(by: offset))
            }
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &formatDesc
            )
        }
        guard status == noErr, let formatDesc else {
            throw NexusDroidError.commandFailed(
                command: "CMVideoFormatDescriptionCreateFromH264ParameterSets",
                exitCode: status,
                stderr: "Failed to build H.264 format description (OSStatus \(status))"
            )
        }
        return formatDesc
    }

    public static func makeSampleBuffer(
        avccData: Data,
        formatDescription: CMVideoFormatDescription,
        ptsUs: UInt64,
        isKeyFrame: Bool
    ) throws -> CMSampleBuffer {
        let length = avccData.count
        guard length > 0 else {
            throw NexusDroidError.verificationFailed("Empty AVCC frame payload")
        }

        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else {
            throw NexusDroidError.commandFailed(
                command: "CMBlockBufferCreateWithMemoryBlock",
                exitCode: allocStatus,
                stderr: "Failed to allocate CMBlockBuffer (OSStatus \(allocStatus))"
            )
        }

        let copyStatus = avccData.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: length
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            throw NexusDroidError.commandFailed(
                command: "CMBlockBufferReplaceDataBytes",
                exitCode: copyStatus,
                stderr: "Failed to copy AVCC bytes (OSStatus \(copyStatus))"
            )
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(
                value: CMTimeValue(ptsUs & ScrcpyProtocol.packetPTSMask),
                timescale: 1_000_000
            ),
            decodeTimeStamp: .invalid
        )
        var sampleSize = length
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else {
            throw NexusDroidError.commandFailed(
                command: "CMSampleBufferCreateReady",
                exitCode: sbStatus,
                stderr: "Failed to build CMSampleBuffer (OSStatus \(sbStatus))"
            )
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let dict = attachments.first {
            dict[kCMSampleAttachmentKey_DisplayImmediately as String] = kCFBooleanTrue
            dict[kCMSampleAttachmentKey_NotSync as String] = isKeyFrame ? kCFBooleanFalse : kCFBooleanTrue
        }
        return sampleBuffer
    }
}
