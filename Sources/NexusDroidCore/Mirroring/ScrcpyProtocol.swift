import CoreGraphics
import Foundation

// MARK: - scrcpy-server v5.1 Wire Constants (Verified Against Genymobile/scrcpy v5.1)

public enum ScrcpyProtocol {
    public static let serverVersion = "5.1"
    public static let remoteServerPath = "/data/local/tmp/nexus-scrcpy-server.jar"

    // 4-byte ASCII Codec IDs (Streamer.java / AudioCodec.java / VideoCodec.java)
    public static let videoCodecH264: UInt32 = 0x68323634 // "h264"
    public static let audioCodecRAW: UInt32 = 0x00726177  // "\0raw"
    public static let streamDisabled: UInt32 = 0
    public static let streamError: UInt32 = 1

    // 12-byte packet header flag bits (scrcpy v5.1 Streamer.java)
    public static let packetFlagSession: UInt64 = 1 << 63
    public static let packetFlagConfig: UInt64 = 1 << 62
    public static let packetFlagKeyFrame: UInt64 = 1 << 61
    public static let packetPTSMask: UInt64 = ~(packetFlagSession | packetFlagConfig | packetFlagKeyFrame)

    // Safety caps against corrupt or malicious framing (scrcpy-server-5.1.jar)
    public static let deviceNameFieldBytes = 64
    public static let packetHeaderBytes = 12
    public static let maxVideoPacketBytes = 16 * 1024 * 1024 // 16 MiB
    public static let maxAudioPacketBytes = 2 * 1024 * 1024  // 2 MiB
    public static let maxDeviceMessageBytes = 256 * 1024     // 256 KiB (DeviceMessageWriter.MESSAGE_MAX_SIZE)
    public static let maxInjectTextBytes = 300               // ControlMessageReader.INJECT_TEXT_MAX_LENGTH
    public static let maxClipboardTextBytes = 262_130        // 262_144 - 14 (ControlMessageReader.CLIPBOARD_TEXT_MAX_LENGTH)
    public static let maxScanFileBytes = 256                 // ControlMessageReader scanFile path UTF-8 cap

    // RAW PCM audio parameters emitted by scrcpy-server `audio_codec=raw`
    public static let rawAudioSampleRate: Double = 48_000
    public static let rawAudioChannels: UInt32 = 2
    public static let rawAudioBitsPerSample: UInt32 = 16

    /// Generates a cryptographically random 31-bit scrcpy session identifier (`scid`) formatted as 8 lowercase hex chars.
    public static func generateRandomSCID() -> String {
        var generator = SystemRandomNumberGenerator()
        let raw = UInt32.random(in: 1...0x7FFF_FFFF, using: &generator)
        return String(format: "%08x", raw)
    }

    /// Parses a 64-byte NUL-padded UTF-8 device name from the scrcpy handshake.
    public static func decodeDeviceName(_ data: Data) -> String {
        let prefix = data.prefix(deviceNameFieldBytes)
        if let nulIdx = prefix.firstIndex(of: 0) {
            return String(decoding: prefix[..<nulIdx], as: UTF8.self)
        }
        return String(decoding: prefix, as: UTF8.self)
    }

    /// Truncates `text` to at most `maxBytes` UTF-8 bytes strictly on `Unicode.Scalar` boundaries,
    /// guaranteeing multi-byte CJK and Emoji scalars are never split mid-sequence.
    public static func truncateUTF8(_ text: String, maxBytes: Int) -> Data {
        guard maxBytes > 0, !text.isEmpty else { return Data() }
        let fullUTF8 = text.utf8
        if fullUTF8.count <= maxBytes {
            return Data(fullUTF8)
        }
        var out = Data()
        out.reserveCapacity(maxBytes)
        for scalar in text.unicodeScalars {
            let scalarUTF8 = scalar.utf8
            let scalarLen = scalarUTF8.count
            guard out.count + scalarLen <= maxBytes else {
                break
            }
            out.append(contentsOf: scalarUTF8)
        }
        return out
    }
}

// MARK: - 12-Byte Video/Audio Packet Header (`scrcpy v5.1`)

public enum ScrcpyPacketHeader: Equatable, Sendable {
    /// 12-byte session meta header (`PACKET_FLAG_SESSION` set; NO payload bytes follow).
    case sessionMeta(width: UInt32, height: UInt32, isClientResize: Bool)
    /// 12-byte media/config header followed by `packetSize` payload bytes.
    case packet(ptsUs: UInt64, isConfig: Bool, isKeyFrame: Bool, packetSize: UInt32)

    public static func decode(from data: Data, maxPacketBytes: Int = ScrcpyProtocol.maxVideoPacketBytes) throws -> ScrcpyPacketHeader {
        guard data.count >= ScrcpyProtocol.packetHeaderBytes else {
            throw NexusDroidError.verificationFailed("Truncated scrcpy packet header (\(data.count) bytes)")
        }
        let word0 = readBigEndianUInt64(data, offset: 0)
        let word1 = readBigEndianUInt32(data, offset: 8)

        if (word0 & ScrcpyProtocol.packetFlagSession) != 0 {
            let flags = readBigEndianUInt32(data, offset: 0)
            let width = readBigEndianUInt32(data, offset: 4)
            let height = word1
            let isClientResize = (flags & 0x0000_0001) != 0
            return .sessionMeta(width: width, height: height, isClientResize: isClientResize)
        }

        let isConfig = (word0 & ScrcpyProtocol.packetFlagConfig) != 0
        let isKeyFrame = (word0 & ScrcpyProtocol.packetFlagKeyFrame) != 0
        let ptsUs = word0 & ScrcpyProtocol.packetPTSMask
        guard Int(word1) <= maxPacketBytes else {
            throw NexusDroidError.verificationFailed("scrcpy packet size \(word1) exceeds limit \(maxPacketBytes)")
        }
        return .packet(ptsUs: ptsUs, isConfig: isConfig, isKeyFrame: isKeyFrame, packetSize: word1)
    }

    public func encode() -> Data {
        var out = Data(capacity: 12)
        switch self {
        case .sessionMeta(let width, let height, let isClientResize):
            let flags: UInt32 = 0x8000_0000 | (isClientResize ? 1 : 0)
            appendBigEndian(flags, to: &out)
            appendBigEndian(width, to: &out)
            appendBigEndian(height, to: &out)
        case .packet(let ptsUs, let isConfig, let isKeyFrame, let packetSize):
            var ptsAndFlags: UInt64
            if isConfig {
                ptsAndFlags = ScrcpyProtocol.packetFlagConfig
            } else {
                ptsAndFlags = ptsUs & ScrcpyProtocol.packetPTSMask
                if isKeyFrame {
                    ptsAndFlags |= ScrcpyProtocol.packetFlagKeyFrame
                }
            }
            appendBigEndian(ptsAndFlags, to: &out)
            appendBigEndian(packetSize, to: &out)
        }
        return out
    }
}

// MARK: - H.264 Annex-B Parser & AVCC Converter (Pure Swift)

public struct H264ParsedPacket: Equatable, Sendable {
    public let sps: [Data]
    public let pps: [Data]
    public let avccFrameData: Data
    public let containsIDR: Bool

    public init(sps: [Data], pps: [Data], avccFrameData: Data, containsIDR: Bool) {
        self.sps = sps
        self.pps = pps
        self.avccFrameData = avccFrameData
        self.containsIDR = containsIDR
    }
}

/// Converts H.264 Annex-B NAL streams (`0x000001` / `0x00000001`) emitted by Android MediaCodec
/// into SPS/PPS parameter sets + 4-byte big-endian length-prefixed AVCC buffers for Apple VideoToolbox.
public enum H264AnnexBConverter {
    /// Splits an Annex-B byte buffer into raw NAL unit payloads (start codes and extra leading `0x00` bytes stripped).
    public static func splitNALUnits(_ data: Data) -> [Data] {
        data.withUnsafeBytes { raw -> [Data] in
            let count = raw.count
            guard count >= 4, let base = raw.baseAddress else { return [] }
            let bytes = raw.bindMemory(to: UInt8.self)

            var nalStarts: [(startCodeIndex: Int, payloadIndex: Int)] = []
            var i = 0
            while i + 2 < count {
                if bytes[i] == 0x00 {
                    let zeroStart = i
                    var j = i
                    while j < count && bytes[j] == 0x00 {
                        j += 1
                    }
                    if (j - zeroStart) >= 2 && j < count && bytes[j] == 0x01 {
                        nalStarts.append((zeroStart, j + 1))
                        i = j + 1
                        continue
                    }
                    i = j + 1
                } else {
                    i += 1
                }
            }

            guard !nalStarts.isEmpty else { return [] }
            var units: [Data] = []
            units.reserveCapacity(nalStarts.count)
            for idx in 0..<nalStarts.count {
                let start = nalStarts[idx].payloadIndex
                let end = (idx + 1 < nalStarts.count) ? nalStarts[idx + 1].startCodeIndex : count
                if end > start {
                    units.append(Data(bytes: base.advanced(by: start), count: end - start))
                }
            }
            return units
        }
    }

    /// Labeled convenience overload forwarding to `splitNALUnits(_:)`.
    public static func splitNALUnits(from data: Data) -> [Data] {
        splitNALUnits(data)
    }

    /// Parses an Annex-B packet into SPS/PPS parameter sets and 4-byte length-prefixed AVCC data for VideoToolbox.
    public static func parsePacket(_ annexB: Data) -> H264ParsedPacket {
        let units = splitNALUnits(annexB)
        var sps: [Data] = []
        var pps: [Data] = []
        var avcc = Data()
        avcc.reserveCapacity(annexB.count + units.count * 4)
        var containsIDR = false

        for unit in units {
            guard let firstByte = unit.first else { continue }
            let nalType = firstByte & 0x1F
            switch nalType {
            case 7: // SPS
                sps.append(unit)
            case 8: // PPS
                pps.append(unit)
            case 5: // IDR slice
                containsIDR = true
                appendLengthPrefixedNAL(unit, to: &avcc)
            case 1, 2, 3, 4, 6, 9: // Non-IDR slices, SEI, AUD
                appendLengthPrefixedNAL(unit, to: &avcc)
            default:
                // Pass through other non-parameter-set NALs safely
                appendLengthPrefixedNAL(unit, to: &avcc)
            }
        }
        return H264ParsedPacket(sps: sps, pps: pps, avccFrameData: avcc, containsIDR: containsIDR)
    }

    private static func appendLengthPrefixedNAL(_ unit: Data, to output: inout Data) {
        guard unit.count <= Int(UInt32.max) else { return }
        let len = UInt32(unit.count)
        appendBigEndian(len, to: &output)
        output.append(unit)
    }
}

// MARK: - Coordinate & Aspect-Fit Rotation Mapper

public struct AndroidDevicePoint: Equatable, Sendable {
    public let x: Int32
    public let y: Int32
    public let screenWidth: UInt16
    public let screenHeight: UInt16

    public init(x: Int32, y: Int32, screenWidth: UInt16, screenHeight: UInt16) {
        self.x = x
        self.y = y
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
    }
}

/// Maps macOS `NSView` coordinates into exact Android device pixel coordinates accounting for
/// aspect-fit letterboxing, flipped/non-flipped AppKit coordinate origins, and rotation.
public enum MirroringCoordinateMapper {
    /// Computes the aspect-fit video rect inside `viewSize` for a video of `videoSize`.
    public static func aspectFitRect(videoSize: CGSize, in viewSize: CGSize) -> CGRect {
        guard videoSize.width.isFinite, videoSize.height.isFinite,
              viewSize.width.isFinite, viewSize.height.isFinite,
              videoSize.width > 0, videoSize.height > 0,
              viewSize.width > 0, viewSize.height > 0 else {
            return .zero
        }
        let scale = min(viewSize.width / videoSize.width, viewSize.height / videoSize.height)
        guard scale.isFinite, scale > 0 else { return .zero }
        let w = videoSize.width * scale
        let h = videoSize.height * scale
        let x = (viewSize.width - w) * 0.5
        let y = (viewSize.height - h) * 0.5
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Maps a point inside an `NSView` to clamped Android device coordinates.
    /// - Parameters:
    ///   - viewPoint: Point in the view's coordinate space.
    ///   - viewSize: View bounds size.
    ///   - isFlipped: `false` for default AppKit bottom-left origin (`NSView`), `true` for top-left origin.
    ///   - deviceWidth: Current encoded video width in pixels (already reflects Android rotation).
    ///   - deviceHeight: Current encoded video height in pixels.
    ///   - extraClockwiseRotationDegrees: Optional extra visual rotation (`0`, `90`, `180`, `270`).
    public static func mapToDevice(
        viewPoint: CGPoint,
        viewSize: CGSize,
        isFlipped: Bool = false,
        deviceWidth: Int,
        deviceHeight: Int,
        extraClockwiseRotationDegrees: Int = 0
    ) -> AndroidDevicePoint? {
        guard viewPoint.x.isFinite && viewPoint.y.isFinite && viewSize.width.isFinite && viewSize.height.isFinite else {
            return nil
        }
        guard deviceWidth > 0, deviceHeight > 0,
              deviceWidth <= Int(UInt16.max), deviceHeight <= Int(UInt16.max),
              viewSize.width > 0, viewSize.height > 0 else {
            return nil
        }

        let normRot = ((extraClockwiseRotationDegrees % 360) + 360) % 360
        let displaySize: CGSize = (normRot == 90 || normRot == 270)
            ? CGSize(width: deviceHeight, height: deviceWidth)
            : CGSize(width: deviceWidth, height: deviceHeight)

        let topDownY = isFlipped ? viewPoint.y : (viewSize.height - viewPoint.y)
        let videoRect = aspectFitRect(videoSize: displaySize, in: viewSize)
        guard videoRect.width > 0, videoRect.height > 0,
              videoRect.width.isFinite, videoRect.height.isFinite else { return nil }

        let rawNX = (viewPoint.x - videoRect.minX) / videoRect.width
        let rawNY = (topDownY - videoRect.minY) / videoRect.height
        guard !rawNX.isNaN, !rawNY.isNaN else { return nil }
        let nx = min(max(Double(rawNX), 0.0), 1.0)
        let ny = min(max(Double(rawNY), 0.0), 1.0)

        let devNormX: Double
        let devNormY: Double
        switch normRot {
        case 90:
            devNormX = ny
            devNormY = 1.0 - nx
        case 180:
            devNormX = 1.0 - nx
            devNormY = 1.0 - ny
        case 270:
            devNormX = 1.0 - ny
            devNormY = nx
        default:
            devNormX = nx
            devNormY = ny
        }

        let px = Int32(min(max(Int((devNormX * Double(deviceWidth)).rounded(.down)), 0), deviceWidth - 1))
        let py = Int32(min(max(Int((devNormY * Double(deviceHeight)).rounded(.down)), 0), deviceHeight - 1))
        return AndroidDevicePoint(
            x: px,
            y: py,
            screenWidth: UInt16(deviceWidth),
            screenHeight: UInt16(deviceHeight)
        )
    }
}

// MARK: - Control Socket Binary Encoder (`scrcpy v5.1 ControlMessageReader.java`)

public enum ScrcpyKeyAction: UInt8, Sendable {
    case down = 0
    case up = 1
}

public enum ScrcpyTouchAction: UInt8, Sendable {
    case down = 0
    case up = 1
    case move = 2
    case cancel = 3
}

public enum ScrcpyCopyKey: UInt8, Sendable {
    case none = 0
    case copy = 1
    case cut = 2
}

/// Bit-exact binary encoder for `scrcpy-server v5.1` host → device control messages.
public enum ScrcpyControlMessage: Equatable, Sendable {
    public static let pointerIDMouse: Int64 = -1
    public static let pointerIDGenericFinger: Int64 = -2

    case injectKeycode(action: ScrcpyKeyAction, keycode: Int32, repeatCount: Int32 = 0, metaState: Int32 = 0)
    case injectText(String)
    case injectTouch(
        action: ScrcpyTouchAction,
        pointerId: Int64 = ScrcpyControlMessage.pointerIDGenericFinger,
        position: AndroidDevicePoint,
        pressure: Float = 1.0,
        actionButton: Int32 = 1,
        buttons: Int32 = 1
    )
    case injectScroll(
        position: AndroidDevicePoint,
        horizontalScroll: Float,
        verticalScroll: Float,
        buttons: Int32 = 0
    )
    case backOrScreenOn(action: ScrcpyKeyAction)
    case getClipboard(copyKey: ScrcpyCopyKey = .none)
    case setClipboard(sequence: Int64, text: String, paste: Bool)
    case setDisplayPower(on: Bool)
    case rotateDevice
    case resetVideo
    case scanFile(path: String)

    public func encode() -> Data {
        var out = Data()
        switch self {
        case .injectKeycode(let action, let keycode, let repeatCount, let metaState):
            out.reserveCapacity(14)
            out.append(0) // TYPE_INJECT_KEYCODE
            out.append(action.rawValue)
            appendBigEndian(keycode, to: &out)
            appendBigEndian(repeatCount, to: &out)
            appendBigEndian(metaState, to: &out)

        case .injectText(let text):
            let utf8 = ScrcpyProtocol.truncateUTF8(text, maxBytes: ScrcpyProtocol.maxInjectTextBytes)
            out.reserveCapacity(5 + utf8.count)
            out.append(1) // TYPE_INJECT_TEXT
            appendBigEndian(UInt32(utf8.count), to: &out)
            out.append(utf8)

        case .injectTouch(let action, let pointerId, let position, let pressure, let actionButton, let buttons):
            out.reserveCapacity(32)
            out.append(2) // TYPE_INJECT_TOUCH_EVENT
            out.append(action.rawValue)
            appendBigEndian(pointerId, to: &out)
            appendBigEndian(position.x, to: &out)
            appendBigEndian(position.y, to: &out)
            appendBigEndian(position.screenWidth, to: &out)
            appendBigEndian(position.screenHeight, to: &out)
            appendBigEndian(Self.floatToU16FixedPoint(pressure), to: &out)
            appendBigEndian(actionButton, to: &out)
            appendBigEndian(buttons, to: &out)

        case .injectScroll(let position, let hScroll, let vScroll, let buttons):
            out.reserveCapacity(21)
            out.append(3) // TYPE_INJECT_SCROLL_EVENT
            appendBigEndian(position.x, to: &out)
            appendBigEndian(position.y, to: &out)
            appendBigEndian(position.screenWidth, to: &out)
            appendBigEndian(position.screenHeight, to: &out)
            // ControlMessageReader multiplies Binary.i16FixedPointToFloat() by 16
            appendBigEndian(Self.floatToI16FixedPoint(hScroll / 16.0), to: &out)
            appendBigEndian(Self.floatToI16FixedPoint(vScroll / 16.0), to: &out)
            appendBigEndian(buttons, to: &out)

        case .backOrScreenOn(let action):
            out.append(4) // TYPE_BACK_OR_SCREEN_ON
            out.append(action.rawValue)

        case .getClipboard(let copyKey):
            out.append(8) // TYPE_GET_CLIPBOARD
            out.append(copyKey.rawValue)

        case .setClipboard(let sequence, let text, let paste):
            let utf8 = ScrcpyProtocol.truncateUTF8(text, maxBytes: ScrcpyProtocol.maxClipboardTextBytes)
            out.reserveCapacity(14 + utf8.count)
            out.append(9) // TYPE_SET_CLIPBOARD
            appendBigEndian(sequence, to: &out)
            out.append(paste ? 1 : 0)
            appendBigEndian(UInt32(utf8.count), to: &out)
            out.append(utf8)

        case .setDisplayPower(let on):
            out.append(10) // TYPE_SET_DISPLAY_POWER
            out.append(on ? 1 : 0)

        case .rotateDevice:
            out.append(11) // TYPE_ROTATE_DEVICE

        case .resetVideo:
            out.append(17) // TYPE_RESET_VIDEO

        case .scanFile(let path):
            let utf8 = ScrcpyProtocol.truncateUTF8(path, maxBytes: ScrcpyProtocol.maxScanFileBytes)
            out.reserveCapacity(5 + utf8.count)
            out.append(22) // TYPE_SCAN_FILE
            appendBigEndian(UInt32(utf8.count), to: &out)
            out.append(utf8)
        }
        return out
    }

    /// Matches scrcpy `Binary.floatToU16FixedPoint`: maps `[0.0, 1.0]` -> `0...0xFFFF` (`NaN` -> `0`).
    public static func floatToU16FixedPoint(_ value: Float) -> UInt16 {
        guard !value.isNaN else { return 0 }
        let clamped = min(max(value, 0.0), 1.0)
        let scaled = UInt32((Double(clamped) * 65535.0).rounded())
        let bounded = min(max(scaled, 0), UInt32(UInt16.max))
        return UInt16(bounded)
    }

    /// Matches scrcpy `Binary.floatToI16FixedPoint`: maps `[-1.0, 1.0]` -> `-32768...32767` (`NaN` -> `0`).
    public static func floatToI16FixedPoint(_ value: Float) -> Int16 {
        guard !value.isNaN else { return 0 }
        let clamped = min(max(value, -1.0), 1.0)
        let scaled = Int32((Double(clamped) * 32768.0).rounded())
        let bounded = min(max(scaled, Int32(Int16.min)), Int32(Int16.max))
        return Int16(bounded)
    }
}

// MARK: - Device → Host Control Message Decoder (`DeviceMessageWriter.java`)

public enum ScrcpyDeviceMessage: Equatable, Sendable {
    case clipboard(String)
    case ackClipboard(sequence: Int64)
    case uhidOutput(id: UInt16, payload: Data)

    /// Attempts to decode one complete device message from `buffer` (safe for non-zero `startIndex` slices).
    /// Returns `(message, bytesConsumed)` when a full message is available, or `nil` when more bytes are needed.
    public static func decodeNext(from buffer: Data) throws -> (message: ScrcpyDeviceMessage, consumed: Int)? {
        guard let msgType = buffer.first else { return nil }
        let base = buffer.startIndex
        switch msgType {
        case 0: // TYPE_CLIPBOARD
            guard buffer.count >= 5 else { return nil }
            let len = Int(readBigEndianUInt32(buffer, offset: 1))
            guard len <= ScrcpyProtocol.maxDeviceMessageBytes - 5 else {
                throw NexusDroidError.verificationFailed("scrcpy device clipboard message exceeds 256 KiB cap")
            }
            guard buffer.count >= 5 + len else { return nil }
            let text = String(decoding: buffer[(base + 5)..<(base + 5 + len)], as: UTF8.self)
            return (.clipboard(text), 5 + len)

        case 1: // TYPE_ACK_CLIPBOARD
            guard buffer.count >= 9 else { return nil }
            let seq = Int64(bitPattern: readBigEndianUInt64(buffer, offset: 1))
            return (.ackClipboard(sequence: seq), 9)

        case 2: // TYPE_UHID_OUTPUT
            guard buffer.count >= 5 else { return nil }
            let id = readBigEndianUInt16(buffer, offset: 1)
            let len = Int(readBigEndianUInt16(buffer, offset: 3))
            guard buffer.count >= 5 + len else { return nil }
            let payload = Data(buffer[(base + 5)..<(base + 5 + len)])
            return (.uhidOutput(id: id, payload: payload), 5 + len)

        default:
            throw NexusDroidError.verificationFailed("Unknown scrcpy device message type \(msgType)")
        }
    }
}

// MARK: - macOS HIToolbox Virtual KeyCode → Android KeyEvent Mapper (`UX-07` Phase 2)

public enum AndroidKeyCodeMapper {
    public static let keyCodeCopy: Int32 = 278
    public static let keyCodeCut: Int32 = 277
    public static let keyCodePaste: Int32 = 279
    public static let keyCodeC: Int32 = 31
    public static let keyCodeV: Int32 = 50
    public static let keyCodeX: Int32 = 52
    public static let keyCodeA: Int32 = 29
    public static let keyCodeZ: Int32 = 54
    public static let metaCtrlOn: Int32 = 0x1000 | 0x2000

    public static let metaShiftOn: Int32 = 0x1 | 0x40
    public static let metaAltOn: Int32 = 0x2 | 0x10

    // macOS NSEvent.ModifierFlags bit shifts
    private static let macShiftMask: UInt = 1 << 17
    private static let macControlMask: UInt = 1 << 18
    private static let macOptionMask: UInt = 1 << 19
    private static let macCommandMask: UInt = 1 << 20

    public static func mapMacKeyEvent(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        modifierFlagsRaw: UInt
    ) -> (keyCode: Int32, metaState: Int32)? {
        // Command shortcuts are handled by AppKit NSResponder; never forward as META_META_ON or plain typing.
        guard (modifierFlagsRaw & macCommandMask) == 0 else {
            return nil
        }

        let resolvedKeyCode: Int32? = {
            if let special = mapSpecialOrNavigationKeyCode(keyCode) {
                return special
            }
            if isANSILetterKeyCode(keyCode),
               let letterCode = mapSingleASCIILetter(charactersIgnoringModifiers) {
                return letterCode
            }
            if let ansi = mapANSIPrintableKeyCode(keyCode) {
                return ansi
            }
            return mapFallbackCharacter(charactersIgnoringModifiers)
        }()

        guard let androidKeyCode = resolvedKeyCode else {
            return nil
        }

        var metaState: Int32 = 0
        if (modifierFlagsRaw & macShiftMask) != 0 {
            metaState |= metaShiftOn
        }
        if (modifierFlagsRaw & macControlMask) != 0 {
            metaState |= metaCtrlOn
        }
        if (modifierFlagsRaw & macOptionMask) != 0 {
            metaState |= metaAltOn
        }
        return (keyCode: androidKeyCode, metaState: metaState)
    }

    private static func mapSpecialOrNavigationKeyCode(_ keyCode: UInt16) -> Int32? {
        switch keyCode {
        case 36:  return 66  // Return -> KEYCODE_ENTER
        case 76:  return 160 // Keypad Enter -> KEYCODE_NUMPAD_ENTER
        case 48:  return 61  // Tab -> KEYCODE_TAB
        case 49:  return 62  // Space -> KEYCODE_SPACE
        case 51:  return 67  // Delete / Backspace -> KEYCODE_DEL
        case 53:  return 111 // Escape -> KEYCODE_ESCAPE
        case 117: return 112 // ForwardDelete -> KEYCODE_FORWARD_DEL
        case 123: return 21  // LeftArrow -> KEYCODE_DPAD_LEFT
        case 124: return 22  // RightArrow -> KEYCODE_DPAD_RIGHT
        case 125: return 20  // DownArrow -> KEYCODE_DPAD_DOWN
        case 126: return 19  // UpArrow -> KEYCODE_DPAD_UP
        case 115: return 122 // Home -> KEYCODE_MOVE_HOME
        case 119: return 123 // End -> KEYCODE_MOVE_END
        case 116: return 92  // PageUp -> KEYCODE_PAGE_UP
        case 121: return 93  // PageDown -> KEYCODE_PAGE_DOWN
        // Function keys F1-F12
        case 0x7A: return 131 // F1
        case 0x78: return 132 // F2
        case 0x63: return 133 // F3
        case 0x76: return 134 // F4
        case 0x60: return 135 // F5
        case 0x61: return 136 // F6
        case 0x62: return 137 // F7
        case 0x64: return 138 // F8
        case 0x65: return 139 // F9
        case 0x6D: return 140 // F10
        case 0x67: return 141 // F11
        case 0x6F: return 142 // F12
        // Numeric keypad
        case 0x52: return 144 // Keypad 0
        case 0x53: return 145 // Keypad 1
        case 0x54: return 146 // Keypad 2
        case 0x55: return 147 // Keypad 3
        case 0x56: return 148 // Keypad 4
        case 0x57: return 149 // Keypad 5
        case 0x58: return 150 // Keypad 6
        case 0x59: return 151 // Keypad 7
        case 0x5B: return 152 // Keypad 8
        case 0x5C: return 153 // Keypad 9
        case 0x4B: return 154 // Keypad Divide
        case 0x43: return 155 // Keypad Multiply
        case 0x4E: return 156 // Keypad Minus
        case 0x45: return 157 // Keypad Plus
        case 0x41: return 158 // Keypad Decimal
        case 0x51: return 161 // Keypad Equals
        default:
            return nil
        }
    }

    private static func isANSILetterKeyCode(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09,
             0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x1F, 0x20, 0x22,
             0x23, 0x25, 0x26, 0x28, 0x2D, 0x2E:
            return true
        default:
            return false
        }
    }

    private static func mapANSIPrintableKeyCode(_ keyCode: UInt16) -> Int32? {
        switch keyCode {
        // Letters A-Z (Carbon/HIToolbox kVK_ANSI_*)
        case 0x00: return 29 // A
        case 0x0B: return 30 // B
        case 0x08: return 31 // C
        case 0x02: return 32 // D
        case 0x0E: return 33 // E
        case 0x03: return 34 // F
        case 0x05: return 35 // G
        case 0x04: return 36 // H
        case 0x22: return 37 // I
        case 0x26: return 38 // J
        case 0x28: return 39 // K
        case 0x25: return 40 // L
        case 0x2E: return 41 // M
        case 0x2D: return 42 // N
        case 0x1F: return 43 // O
        case 0x23: return 44 // P
        case 0x0C: return 45 // Q
        case 0x0F: return 46 // R
        case 0x01: return 47 // S
        case 0x11: return 48 // T
        case 0x20: return 49 // U
        case 0x09: return 50 // V
        case 0x0D: return 51 // W
        case 0x07: return 52 // X
        case 0x10: return 53 // Y
        case 0x06: return 54 // Z
        // Digits 0-9
        case 0x1D: return 7  // 0
        case 0x12: return 8  // 1
        case 0x13: return 9  // 2
        case 0x14: return 10 // 3
        case 0x15: return 11 // 4
        case 0x17: return 12 // 5
        case 0x16: return 13 // 6
        case 0x1A: return 14 // 7
        case 0x1C: return 15 // 8
        case 0x19: return 16 // 9
        // Common punctuation - = [ ] \ ; ' , . / `
        case 0x1B: return 69 // - (KEYCODE_MINUS)
        case 0x18: return 70 // = (KEYCODE_EQUALS)
        case 0x21: return 71 // [ (KEYCODE_LEFT_BRACKET)
        case 0x1E: return 72 // ] (KEYCODE_RIGHT_BRACKET)
        case 0x2A: return 73 // \ (KEYCODE_BACKSLASH)
        case 0x29: return 74 // ; (KEYCODE_SEMICOLON)
        case 0x27: return 75 // ' (KEYCODE_APOSTROPHE)
        case 0x2B: return 55 // , (KEYCODE_COMMA)
        case 0x2F: return 56 // . (KEYCODE_PERIOD)
        case 0x2C: return 76 // / (KEYCODE_SLASH)
        case 0x32: return 68 // ` (KEYCODE_GRAVE)
        default:
            return nil
        }
    }

    private static func mapSingleASCIILetter(_ chars: String?) -> Int32? {
        guard let chars, chars.unicodeScalars.count == 1, let scalar = chars.unicodeScalars.first else {
            return nil
        }
        let v = scalar.value
        if v >= 65 && v <= 90 { // 'A'...'Z'
            return Int32(29 + (v - 65))
        }
        if v >= 97 && v <= 122 { // 'a'...'z'
            return Int32(29 + (v - 97))
        }
        return nil
    }

    private static func mapFallbackCharacter(_ chars: String?) -> Int32? {
        guard let chars, chars.unicodeScalars.count == 1, let scalar = chars.unicodeScalars.first else {
            return nil
        }
        if let letter = mapSingleASCIILetter(chars) {
            return letter
        }
        let v = scalar.value
        if v >= 48 && v <= 57 { // '0'...'9'
            return Int32(7 + (v - 48))
        }
        switch scalar {
        case "\r", "\n": return 66
        case "\t": return 61
        case " ": return 62
        case "\u{7F}", "\u{08}": return 67
        case "\u{1B}": return 111
        case "-": return 69
        case "=": return 70
        case "[": return 71
        case "]": return 72
        case "\\": return 73
        case ";": return 74
        case "'": return 75
        case ",": return 55
        case ".": return 56
        case "/": return 76
        case "`": return 68
        case "@": return 77
        case "+": return 81
        default:
            return nil
        }
    }
}

// MARK: - Big-Endian Helpers

@inline(__always)
internal func readBigEndianUInt16(_ data: Data, offset: Int) -> UInt16 {
    let base = data.startIndex + offset
    return (UInt16(data[base]) << 8) | UInt16(data[base + 1])
}

@inline(__always)
internal func readBigEndianUInt32(_ data: Data, offset: Int) -> UInt32 {
    let base = data.startIndex + offset
    return (UInt32(data[base]) << 24)
        | (UInt32(data[base + 1]) << 16)
        | (UInt32(data[base + 2]) << 8)
        | UInt32(data[base + 3])
}

@inline(__always)
internal func readBigEndianUInt64(_ data: Data, offset: Int) -> UInt64 {
    let hi = UInt64(readBigEndianUInt32(data, offset: offset))
    let lo = UInt64(readBigEndianUInt32(data, offset: offset + 4))
    return (hi << 32) | lo
}

@inline(__always)
internal func appendBigEndian(_ value: UInt16, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

@inline(__always)
internal func appendBigEndian(_ value: Int16, to data: inout Data) {
    appendBigEndian(UInt16(bitPattern: value), to: &data)
}

@inline(__always)
internal func appendBigEndian(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

@inline(__always)
internal func appendBigEndian(_ value: Int32, to data: inout Data) {
    appendBigEndian(UInt32(bitPattern: value), to: &data)
}

@inline(__always)
internal func appendBigEndian(_ value: UInt64, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

@inline(__always)
internal func appendBigEndian(_ value: Int64, to data: inout Data) {
    appendBigEndian(UInt64(bitPattern: value), to: &data)
}
