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
        var sampleCallback: SampleBufferCallback?
        var dimensionsCallback: DimensionsCallback?
    }

    private let state = Mutex(State())

    public init(
        displayLayer: AVSampleBufferDisplayLayer? = nil,
        onSampleBuffer: SampleBufferCallback? = nil,
        onDimensionsChanged: DimensionsCallback? = nil
    ) {
        state.withLock { s in
            s.displayLayer = displayLayer
            s.sampleCallback = onSampleBuffer
            s.dimensionsCallback = onDimensionsChanged
        }
    }

    public func attachDisplayLayer(_ layer: AVSampleBufferDisplayLayer?) {
        state.withLock { $0.displayLayer = layer }
        if let layer {
            let box = UncheckedBox(value: layer)
            DispatchQueue.main.async {
                box.value.sampleBufferRenderer.flush()
            }
        }
    }

    public func setCallbacks(
        onSampleBuffer: SampleBufferCallback? = nil,
        onDimensionsChanged: DimensionsCallback? = nil
    ) {
        state.withLock { s in
            if let onSampleBuffer { s.sampleCallback = onSampleBuffer }
            if let onDimensionsChanged { s.dimensionsCallback = onDimensionsChanged }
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
            return s.displayLayer.map(UncheckedBox.init(value:))
        }
        if let layerBox {
            DispatchQueue.main.async {
                layerBox.value.sampleBufferRenderer.flush()
            }
        }
    }

    /// Processes a single H.264 Annex-B packet received from `scrcpy-server`.
    /// Returns the created `CMSampleBuffer` if media frame data was produced (nil for config-only packets).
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
                if !parsed.sps.isEmpty { s.cachedSPS = parsed.sps }
                if !parsed.pps.isEmpty { s.cachedPPS = parsed.pps }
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

        guard let formatDesc = state.withLock({ $0.formatDescription }) else {
            state.withLock { $0.droppedBeforeConfig += 1 }
            return nil
        }

        let sampleBuffer = try Self.makeSampleBuffer(
            avccData: parsed.avccFrameData,
            formatDescription: formatDesc,
            ptsUs: ptsUs,
            isKeyFrame: isKeyFrame || parsed.containsIDR
        )

        let (callback, layerBox): (SampleBufferCallback?, UncheckedBox<AVSampleBufferDisplayLayer>?) = state.withLock { s in
            s.decodedFrames += 1
            s.lastPTSUs = ptsUs
            return (s.sampleCallback, s.displayLayer.map(UncheckedBox.init(value:)))
        }

        if let layerBox {
            let sampleBox = UncheckedBox(value: sampleBuffer)
            DispatchQueue.main.async {
                let renderer = layerBox.value.sampleBufferRenderer
                if renderer.status == .failed {
                    renderer.flush()
                }
                if renderer.isReadyForMoreMediaData {
                    renderer.enqueue(sampleBox.value)
                }
            }
        }
        callback?(sampleBuffer)
        return sampleBuffer
    }

    // MARK: - CoreMedia Builders

    public static func makeH264FormatDescription(spsList: [Data], ppsList: [Data]) throws -> CMVideoFormatDescription {
        let paramSets = spsList + ppsList
        guard !paramSets.isEmpty else {
            throw NexusDroidError.verificationFailed("Cannot build H.264 CMFormatDescription without SPS/PPS")
        }

        var formatDesc: CMFormatDescription?
        let status: OSStatus = paramSets.withUnsafeContiguousBytePointers { pointers, sizes in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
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
            presentationTimeStamp: CMTime(value: CMTimeValue(ptsUs), timescale: 1_000_000),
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

private extension Array where Element == Data {
    func withUnsafeContiguousBytePointers<R>(_ body: ([UnsafePointer<UInt8>], [Int]) -> R) -> R {
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        pointers.reserveCapacity(count)
        sizes.reserveCapacity(count)

        func recurse(index: Int) -> R {
            if index == count {
                return body(pointers, sizes)
            }
            return self[index].withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self).baseAddress!
                pointers.append(ptr)
                sizes.append(raw.count)
                return recurse(index: index + 1)
            }
        }
        return recurse(index: 0)
    }
}
