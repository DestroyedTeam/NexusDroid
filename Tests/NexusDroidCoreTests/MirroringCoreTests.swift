import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import Darwin
import Foundation
import Synchronization
import XCTest
@testable import NexusDroidCore

final class MirroringCoreTests: XCTestCase {

    // Valid Baseline-profile H.264 16x16 SPS & PPS NAL payloads (standard H.264 spec test vectors)
    private static let sampleSPS = Data([0x67, 0x42, 0xC0, 0x0A, 0xD9, 0x0F, 0x0A, 0x68, 0x40, 0x00, 0x00, 0x03, 0x00, 0x40, 0x00, 0x00, 0x0F, 0x03, 0xC5, 0x8B, 0x92])
    private static let samplePPS = Data([0x68, 0xCE, 0x3C, 0x80])
    private static let sampleIDR = Data([0x65, 0x88, 0x84, 0x00, 0x10, 0xFF, 0xFE, 0xF6])

    // MARK: - 1. Asset Catalog Pin & DisplayBackendMode Launch Flags

    func testScrcpyServerAssetSpecPinnedAndLaunchArgumentsContract() {
        let spec = BuiltInAssetCatalog.spec(for: .scrcpyServer)
        XCTAssertEqual(spec.version, ScrcpyProtocol.serverVersion)
        XCTAssertEqual(spec.expectedSHA256, "7adb82c9634e015df3b34d7eef44a2a0fde4cd2a5d302a886e438e47f15c1739")
        XCTAssertEqual(spec.expectedSizeBytes, 734_514)
        XCTAssertEqual(spec.licenseName, "Apache-2.0")
        XCTAssertTrue(spec.primaryURL.hasPrefix("https://github.com/Genymobile/scrcpy/releases/download/v5.1/"))

        // RFC §3.2: -no-window MUST NEVER emit -gpu auto (upgrades to -gpu host)
        var autoGPUHardware = HardwareSpec()
        autoGPUHardware.gpuMode = .auto
        let nativeArgs = AVDManager.buildEmulatorLaunchArguments(
            avdName: "AVD_Test",
            port: 5554,
            grpcPort: 8554,
            hardware: autoGPUHardware,
            displayMode: .nativeMirroring
        )
        XCTAssertTrue(nativeArgs.contains("-no-window"))
        XCTAssertTrue(nativeArgs.contains("-no-audio"))
        XCTAssertFalse(nativeArgs.contains("-qt-hide-window"))
        if let gpuIdx = nativeArgs.firstIndex(of: "-gpu") {
            XCTAssertEqual(nativeArgs[gpuIdx + 1], "host", "Under -no-window, -gpu auto must be upgraded to -gpu host")
        } else {
            XCTFail("Missing -gpu argument")
        }

        // Explicit swiftshader_indirect preference is respected
        var swHardware = HardwareSpec()
        swHardware.gpuMode = .swiftshaderIndirect
        let swArgs = AVDManager.buildEmulatorLaunchArguments(
            avdName: "AVD_SW",
            port: 5556,
            grpcPort: 8555,
            hardware: swHardware,
            displayMode: .nativeMirroring
        )
        if let gpuIdx = swArgs.firstIndex(of: "-gpu") {
            XCTAssertEqual(swArgs[gpuIdx + 1], "swiftshader_indirect")
        }

        // Hot-fallback mode emits -qt-hide-window -gpu host
        let hiddenQtArgs = AVDManager.buildEmulatorLaunchArguments(
            avdName: "AVD_Test",
            port: 5554,
            grpcPort: 8554,
            hardware: autoGPUHardware,
            displayMode: .hiddenQtMirroring
        )
        XCTAssertTrue(hiddenQtArgs.contains("-qt-hide-window"))
        XCTAssertFalse(hiddenQtArgs.contains("-no-window"))
        if let gpuIdx = hiddenQtArgs.firstIndex(of: "-gpu") {
            XCTAssertEqual(hiddenQtArgs[gpuIdx + 1], "host")
        }

        // Hot-fallback log detector
        XCTAssertTrue(AVDManager.shouldFallbackToHiddenQt(fromEmulatorLog: "ERROR | cannot initialize host GPU in headless mode"))
        XCTAssertTrue(AVDManager.shouldFallbackToHiddenQt(fromEmulatorLog: "WARNING | Unable to load Quick Boot snapshot"))
        XCTAssertFalse(AVDManager.shouldFallbackToHiddenQt(fromEmulatorLog: "INFO | Boot completed normally"))
    }

    // MARK: - 2. scrcpy v5.1 12-Byte Packet Header Framing

    func testScrcpyV51PacketHeaderEncodeDecodeAndSizeCap() throws {
        // Session meta packet (bit 63 set)
        let sessionHdr = ScrcpyPacketHeader.sessionMeta(width: 1080, height: 2400, isClientResize: true)
        let sessionData = sessionHdr.encode()
        XCTAssertEqual(sessionData.count, 12)
        XCTAssertEqual(try ScrcpyPacketHeader.decode(from: sessionData), sessionHdr)

        // Config packet (bit 62 set)
        let configHdr = ScrcpyPacketHeader.packet(ptsUs: 0, isConfig: true, isKeyFrame: false, packetSize: 42)
        let configDecoded = try ScrcpyPacketHeader.decode(from: configHdr.encode())
        XCTAssertEqual(configDecoded, configHdr)

        // Keyframe media packet (bit 61 set + 61-bit PTS)
        let keyHdr = ScrcpyPacketHeader.packet(ptsUs: 123_456_789, isConfig: false, isKeyFrame: true, packetSize: 8192)
        let keyDecoded = try ScrcpyPacketHeader.decode(from: keyHdr.encode())
        XCTAssertEqual(keyDecoded, keyHdr)

        // Oversized packet rejected
        let hugeHdr = ScrcpyPacketHeader.packet(ptsUs: 1, isConfig: false, isKeyFrame: false, packetSize: 32_000_000)
        XCTAssertThrowsError(try ScrcpyPacketHeader.decode(from: hugeHdr.encode(), maxPacketBytes: 16 * 1024 * 1024))

        // Device name NUL-padding decode
        var nameBuf = Data("Pixel 9 Pro".utf8)
        nameBuf.append(Data(repeating: 0, count: 64 - nameBuf.count))
        XCTAssertEqual(ScrcpyProtocol.decodeDeviceName(nameBuf), "Pixel 9 Pro")

        // Random SCID format (8 lowercase hex chars, non-zero)
        let scid = ScrcpyProtocol.generateRandomSCID()
        XCTAssertEqual(scid.count, 8)
        XCTAssertNotEqual(scid, "00000000")
    }

    // MARK: - 3. H.264 Annex-B Splitting, AVCC Conversion & VideoToolbox SampleBuffer Creation

    func testH264AnnexBConverterAndScrcpyVideoDecoder() throws {
        var configAnnexB = Data([0x00, 0x00, 0x00, 0x01])
        configAnnexB.append(Self.sampleSPS)
        configAnnexB.append(contentsOf: [0x00, 0x00, 0x01]) // 3-byte start code mixed in
        configAnnexB.append(Self.samplePPS)

        let parsedConfig = H264AnnexBConverter.parsePacket(configAnnexB)
        XCTAssertEqual(parsedConfig.sps, [Self.sampleSPS])
        XCTAssertEqual(parsedConfig.pps, [Self.samplePPS])
        XCTAssertTrue(parsedConfig.avccFrameData.isEmpty)
        XCTAssertFalse(parsedConfig.containsIDR)

        var idrAnnexB = Data([0x00, 0x00, 0x00, 0x01])
        idrAnnexB.append(Self.sampleIDR)
        let parsedIDR = H264AnnexBConverter.parsePacket(idrAnnexB)
        XCTAssertTrue(parsedIDR.containsIDR)
        XCTAssertEqual(parsedIDR.avccFrameData.count, 4 + Self.sampleIDR.count)
        XCTAssertEqual(readBigEndianUInt32(parsedIDR.avccFrameData, offset: 0), UInt32(Self.sampleIDR.count))

        // Feed into real CoreMedia ScrcpyVideoDecoder
        let receivedSamples = Mutex<Int>(0)
        let decoder = ScrcpyVideoDecoder(onSampleBuffer: { _ in
            receivedSamples.withLock { $0 += 1 }
        })

        // Frame before config is safely dropped and counted
        let dropped = try decoder.decodeAnnexBPacket(idrAnnexB, ptsUs: 1000, isConfig: false, isKeyFrame: true)
        XCTAssertNil(dropped)
        XCTAssertEqual(decoder.stats.droppedBeforeConfig, 1)

        // Config builds real CMVideoFormatDescription
        let cfgOut = try decoder.decodeAnnexBPacket(configAnnexB, ptsUs: 0, isConfig: true, isKeyFrame: false)
        XCTAssertNil(cfgOut)
        XCTAssertEqual(decoder.stats.configUpdates, 1)

        // IDR produces a valid CMSampleBuffer with DisplayImmediately attachment
        let sample = try XCTUnwrap(decoder.decodeAnnexBPacket(idrAnnexB, ptsUs: 33_333, isConfig: false, isKeyFrame: true))
        XCTAssertEqual(decoder.stats.decodedFrames, 1)
        XCTAssertEqual(decoder.stats.lastPTSUs, 33_333)
        XCTAssertEqual(receivedSamples.withLock { $0 }, 1)
        XCTAssertTrue(CMSampleBufferIsValid(sample))
    }

    // MARK: - 4. Aspect-Fit Coordinate & Rotation Mapper

    func testCoordinateMapperLetterboxAndRotations() throws {
        // Portrait 720x1600 inside wide 1000x800 view -> video rect width = 360, height = 800, x = 320..680
        let rect = MirroringCoordinateMapper.aspectFitRect(
            videoSize: CGSize(width: 720, height: 1600),
            in: CGSize(width: 1000, height: 800)
        )
        XCTAssertEqual(rect.origin.x, 320, accuracy: 0.5)
        XCTAssertEqual(rect.size.width, 360, accuracy: 0.5)

        // Center click -> middle of 720x1600 = (360, 800)
        let center = try XCTUnwrap(MirroringCoordinateMapper.mapToDevice(
            viewPoint: CGPoint(x: 500, y: 400),
            viewSize: CGSize(width: 1000, height: 800),
            isFlipped: false,
            deviceWidth: 720,
            deviceHeight: 1600
        ))
        XCTAssertEqual(center.x, 360)
        XCTAssertEqual(center.y, 800)

        // AppKit non-flipped top-left of video (x=320, y=800) -> Android (0, 0)
        let topLeft = try XCTUnwrap(MirroringCoordinateMapper.mapToDevice(
            viewPoint: CGPoint(x: 320, y: 800),
            viewSize: CGSize(width: 1000, height: 800),
            isFlipped: false,
            deviceWidth: 720,
            deviceHeight: 1600
        ))
        XCTAssertEqual(topLeft.x, 0)
        XCTAssertEqual(topLeft.y, 0)

        // Out-of-bounds click clamps cleanly to (0..width-1, 0..height-1)
        let clamped = try XCTUnwrap(MirroringCoordinateMapper.mapToDevice(
            viewPoint: CGPoint(x: 9999, y: -100),
            viewSize: CGSize(width: 1000, height: 800),
            isFlipped: false,
            deviceWidth: 720,
            deviceHeight: 1600
        ))
        XCTAssertEqual(clamped.x, 719)
        XCTAssertEqual(clamped.y, 1599)

        // 90° clockwise rotation swaps axes cleanly
        let rot90 = try XCTUnwrap(MirroringCoordinateMapper.mapToDevice(
            viewPoint: CGPoint(x: 0, y: 0),
            viewSize: CGSize(width: 1600, height: 720),
            isFlipped: true,
            deviceWidth: 720,
            deviceHeight: 1600,
            extraClockwiseRotationDegrees: 90
        ))
        XCTAssertEqual(rot90.x, 0)
        XCTAssertEqual(rot90.y, 1599)
    }

    // MARK: - 5. Control Message Encoding & Device Message Decoding

    func testControlAndDeviceMessagesExactBinaryLayout() throws {
        // INJECT_KEYCODE = 14 bytes
        let keyData = ScrcpyControlMessage.injectKeycode(action: .down, keycode: 66, repeatCount: 0, metaState: 1).encode()
        XCTAssertEqual(keyData.count, 14)
        XCTAssertEqual(keyData[0], 0)
        XCTAssertEqual(keyData[1], 0)
        XCTAssertEqual(readBigEndianUInt32(keyData, offset: 2), 66)
        XCTAssertEqual(readBigEndianUInt32(keyData, offset: 10), 1)

        // INJECT_TOUCH_EVENT = 32 bytes
        let pos = AndroidDevicePoint(x: 100, y: 200, screenWidth: 720, screenHeight: 1600)
        let touchData = ScrcpyControlMessage.injectTouch(action: .down, pointerId: -2, position: pos, pressure: 1.0).encode()
        XCTAssertEqual(touchData.count, 32)
        XCTAssertEqual(touchData[0], 2)
        XCTAssertEqual(readBigEndianUInt32(touchData, offset: 10), 100)
        XCTAssertEqual(readBigEndianUInt32(touchData, offset: 14), 200)
        XCTAssertEqual(readBigEndianUInt16(touchData, offset: 18), 720)
        XCTAssertEqual(readBigEndianUInt16(touchData, offset: 20), 1600)
        XCTAssertEqual(readBigEndianUInt16(touchData, offset: 22), 0xFFFF)

        // INJECT_SCROLL_EVENT = 21 bytes
        let scrollData = ScrcpyControlMessage.injectScroll(position: pos, horizontalScroll: 0, verticalScroll: -4.0).encode()
        XCTAssertEqual(scrollData.count, 21)
        XCTAssertEqual(scrollData[0], 3)

        // SET_CLIPBOARD with UTF-8 Chinese + paste=true
        let clipText = "你好 scrcpy v5.1 🚀"
        let clipData = ScrcpyControlMessage.setClipboard(sequence: 42, text: clipText, paste: true).encode()
        let utf8Len = Data(clipText.utf8).count
        XCTAssertEqual(clipData.count, 14 + utf8Len)
        XCTAssertEqual(clipData[0], 9)
        XCTAssertEqual(readBigEndianUInt64(clipData, offset: 1), 42)
        XCTAssertEqual(clipData[9], 1)
        XCTAssertEqual(readBigEndianUInt32(clipData, offset: 10), UInt32(utf8Len))

        // Device -> Host clipboard message decode
        var devBuf = Data([0]) // TYPE_CLIPBOARD
        appendBigEndian(UInt32(utf8Len), to: &devBuf)
        devBuf.append(Data(clipText.utf8))
        let decodedClip = try XCTUnwrap(try ScrcpyDeviceMessage.decodeNext(from: devBuf))
        XCTAssertEqual(decodedClip.message, .clipboard(clipText))
        XCTAssertEqual(decodedClip.consumed, devBuf.count)

        // Multi-message stream with non-zero Data slice startIndex after removeFirst (P1-4 regression)
        var multi = Data([0xAA, 0xBB, 0xCC]) // prefix padding removed via removeFirst
        multi.append(devBuf)
        multi.append(1) // TYPE_ACK_CLIPBOARD
        appendBigEndian(UInt64(bitPattern: 42), to: &multi)
        multi.append(2) // TYPE_UHID_OUTPUT
        appendBigEndian(UInt16(7), to: &multi)
        appendBigEndian(UInt16(3), to: &multi)
        multi.append(Data([0xDE, 0xAD, 0xBE]))
        multi.removeFirst(3) // advances multi.startIndex to 3!
        let m1 = try XCTUnwrap(try ScrcpyDeviceMessage.decodeNext(from: multi))
        XCTAssertEqual(m1.message, .clipboard(clipText))
        multi.removeFirst(m1.consumed)
        let m2 = try XCTUnwrap(try ScrcpyDeviceMessage.decodeNext(from: multi))
        XCTAssertEqual(m2.message, .ackClipboard(sequence: 42))
        multi.removeFirst(m2.consumed)
        let m3 = try XCTUnwrap(try ScrcpyDeviceMessage.decodeNext(from: multi))
        XCTAssertEqual(m3.message, .uhidOutput(id: 7, payload: Data([0xDE, 0xAD, 0xBE])))
        multi.removeFirst(m3.consumed)
        XCTAssertTrue(multi.isEmpty)

        // Oversized device clipboard (> 256 KiB) rejected
        var badDevBuf = Data([0])
        appendBigEndian(UInt32(300_000), to: &badDevBuf)
        XCTAssertThrowsError(try ScrcpyDeviceMessage.decodeNext(from: badDevBuf))

        // RAW PCM Int16 Stereo -> Float32 conversion
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        var pcm = Data()
        var sLeft: Int16 = Int16(16384).littleEndian
        var sRight: Int16 = Int16(-16384).littleEndian
        withUnsafeBytes(of: &sLeft) { pcm.append(contentsOf: $0) }
        withUnsafeBytes(of: &sRight) { pcm.append(contentsOf: $0) }
        let audioBuf = try XCTUnwrap(ScrcpyAudioPlayer.convertInt16StereoToFloatBuffer(pcm, frameCount: 1, format: fmt))
        XCTAssertEqual(audioBuf.floatChannelData![0][0], 0.5, accuracy: 0.001)
        XCTAssertEqual(audioBuf.floatChannelData![1][0], -0.5, accuracy: 0.001)

        // gRPC Screenshot fallback protobuf encode/decode
        let reqFrame = GRPCScreenshotFallback.encodeGetScreenshotRequestFrame(width: 720, height: 1600)
        XCTAssertGreaterThan(reqFrame.count, 5)
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var protoResp = Data([0x2A, UInt8(fakePNG.count)]) // field 5, wire type 2
        protoResp.append(fakePNG)
        let wrapped = EmulatorGRPCClipCodec.wrapGRPCFrame(protoResp)
        XCTAssertEqual(GRPCScreenshotFallback.decodeScreenshotPNG(fromGRPCFrame: wrapped), fakePNG)
    }

    // MARK: - 6. Real Loopback TCP End-to-End `ScrcpySession` Handshake, Decode & Control Round-Trip

    func testLoopbackScrcpyV51SessionEndToEndHandshakeDecodeAndControl() async throws {
        // Bind ephemeral local loopback TCP listener mimicking scrcpy-server v5.1
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        var reuse: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(Darwin.listen(listenFD, 4), 0)

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listenFD, $0, &boundLen)
            }
        }
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        XCTAssertGreaterThan(port, 0)

        let serverReceivedControl = Mutex<Data>(Data())
        let serverControlSem = DispatchSemaphore(value: 0)
        let serverQueue = DispatchQueue(label: "test.scrcpy.mock.server")

        @Sendable func sendBytes(_ fd: Int32, _ data: Data) {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var off = 0
                while off < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: off), raw.count - off)
                    if n <= 0 { break }
                    off += n
                }
            }
        }

        let serverFDs = Mutex<[Int32]>([])
        serverQueue.async {
            // 1. Accept video socket -> send dummy byte 0x00
            let vfd = Darwin.accept(listenFD, nil, nil)
            guard vfd >= 0 else { return }
            serverFDs.withLock { $0.append(vfd) }
            sendBytes(vfd, Data([0x00]))

            // 2. Accept audio socket & control socket
            let afd = Darwin.accept(listenFD, nil, nil)
            guard afd >= 0 else { return }
            serverFDs.withLock { $0.append(afd) }
            let cfd = Darwin.accept(listenFD, nil, nil)
            guard cfd >= 0 else { return }
            serverFDs.withLock { $0.append(cfd) }

            // 3. Send 64B device name + 4B video codec ("h264") + 4B audio codec (0 = disabled cleanly in CI)
            var name = Data("Pixel_9_Mirror_Test".utf8)
            name.append(Data(repeating: 0, count: 64 - name.count))
            sendBytes(vfd, name)
            var vCodec = Data()
            appendBigEndian(ScrcpyProtocol.videoCodecH264, to: &vCodec)
            sendBytes(vfd, vCodec)

            var aCodec = Data()
            appendBigEndian(ScrcpyProtocol.streamDisabled, to: &aCodec)
            sendBytes(afd, aCodec)

            // 4. Send session meta (720x1600), H.264 config (SPS+PPS), and keyframe IDR
            sendBytes(vfd, ScrcpyPacketHeader.sessionMeta(width: 720, height: 1600, isClientResize: false).encode())

            var cfgPayload = Data([0x00, 0x00, 0x00, 0x01])
            cfgPayload.append(Self.sampleSPS)
            cfgPayload.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
            cfgPayload.append(Self.samplePPS)
            sendBytes(vfd, ScrcpyPacketHeader.packet(ptsUs: 0, isConfig: true, isKeyFrame: false, packetSize: UInt32(cfgPayload.count)).encode())
            sendBytes(vfd, cfgPayload)

            var idrPayload = Data([0x00, 0x00, 0x00, 0x01])
            idrPayload.append(Self.sampleIDR)
            sendBytes(vfd, ScrcpyPacketHeader.packet(ptsUs: 16_666, isConfig: false, isKeyFrame: true, packetSize: UInt32(idrPayload.count)).encode())
            sendBytes(vfd, idrPayload)

            // 5. Read one control message from host, then send back a device clipboard event
            var buf = [UInt8](repeating: 0, count: 256)
            let n = Darwin.read(cfd, &buf, buf.count)
            if n > 0 {
                serverReceivedControl.withLock { $0 = Data(buf[0..<n]) }
                serverControlSem.signal()
            }
            let echoText = "Device->Mac Clipboard"
            var echoMsg = Data([0])
            appendBigEndian(UInt32(echoText.utf8.count), to: &echoMsg)
            echoMsg.append(Data(echoText.utf8))
            sendBytes(cfd, echoMsg)
        }

        defer {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            serverFDs.withLock { fds in
                for fd in fds { _ = Darwin.shutdown(fd, SHUT_RDWR); _ = Darwin.close(fd) }
                fds.removeAll()
            }
            serverQueue.sync {}
        }

        let frameSem = DispatchSemaphore(value: 0)
        let clipSem = DispatchSemaphore(value: 0)
        let receivedClip = Mutex<String>("")

        let session = ScrcpySession(
            avdName: "AVD_Loopback",
            serial: "emulator-5554",
            onDeviceClipboard: { text in
                receivedClip.withLock { $0 = text }
                clipSem.signal()
            }
        )
        session.videoDecoder.setCallbacks(onSampleBuffer: { _ in
            frameSem.signal()
        })

        try session.connectToLoopbackServer(port: port, enableAudio: true)

        let gotFrame = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async { cont.resume(returning: frameSem.wait(timeout: .now() + 5) == .success) }
        }
        XCTAssertTrue(gotFrame, "Expected loopback H.264 IDR frame to decode into CMSampleBuffer")
        XCTAssertEqual(session.videoDecoder.stats.decodedFrames, 1)

        // Send a ROTATE_DEVICE control message and verify server receives byte 0x0B
        XCTAssertTrue(session.sendControl(.rotateDevice))
        let gotCtrl = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async { cont.resume(returning: serverControlSem.wait(timeout: .now() + 5) == .success) }
        }
        XCTAssertTrue(gotCtrl)
        XCTAssertEqual(serverReceivedControl.withLock { $0 }, Data([11]))

        let gotClip = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async { cont.resume(returning: clipSem.wait(timeout: .now() + 5) == .success) }
        }
        XCTAssertTrue(gotClip)
        XCTAssertEqual(receivedClip.withLock { $0 }, "Device->Mac Clipboard")

        await session.stop()
        XCTAssertEqual(session.currentState, .stopped)

        // Ensure service-level ProtectedAVDGuard refuses mirroring on protected AVDs (in an isolated sandbox!)
        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexus-droid-mirror-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }
        let isolatedPaths = SDKLocator.detect(environment: [
            "HOME": sandboxRoot.path,
            "ANDROID_HOME": sandboxRoot.appendingPathComponent("sdk").path,
            "ANDROID_AVD_HOME": sandboxRoot.appendingPathComponent("avd").path,
            "NEXUS_DROID_APP_SUPPORT": sandboxRoot.appendingPathComponent("app-support").path
        ])
        let service = NexusDroidService(paths: isolatedPaths)
        do {
            _ = try await service.makeMirroringSession(avdName: "Pixel_9_API_36_Daily")
            XCTFail("Expected protectedAVD error for Pixel_9_API_36_Daily")
        } catch let error as NexusDroidError {
            if case .protectedAVD = error {
                // Expected fail-closed behavior
            } else {
                XCTFail("Unexpected NexusDroidError: \(error)")
            }
        }
    }

    func testLoopbackHandshakeTimeoutFailsFastWithoutHanging() throws {
        // Silent TCP server that accepts a connection but never sends the dummy byte -> must time out in ~1s (P1-1 regression)
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        var reuse: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(Darwin.listen(listenFD, 2), 0)
        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &boundLen)
            }
        }
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        defer { Darwin.close(listenFD) }

        let session = ScrcpySession(avdName: "AVD_Timeout", serial: "emulator-5566")
        let started = Date()
        XCTAssertThrowsError(try session.connectToLoopbackServer(port: port, enableAudio: false, handshakeTimeoutSeconds: 1))
        XCTAssertLessThan(Date().timeIntervalSince(started), 4.0, "Handshake read must fail fast on timeout")
    }

    // MARK: - 7. R18 Regression Tests (P0 + P1 + P2 Boundary Coverage)

    func testR18P001FixedPointOverflowNaNAndNonFiniteCoordinates() {
        // Near-1.0 normalized scroll (15.99984 / 16.0 = 0.99999 -> * 32768 = 32767.67 -> rounded 32768) must clamp to Int16.max without crashing
        let nearOneScroll = ScrcpyControlMessage.injectScroll(
            position: AndroidDevicePoint(x: 100, y: 200, screenWidth: 720, screenHeight: 1600),
            horizontalScroll: 15.99984,
            verticalScroll: Float.nan
        ).encode()
        XCTAssertEqual(nearOneScroll.count, 21)
        let hFixed = Int16(bitPattern: readBigEndianUInt16(nearOneScroll, offset: 13))
        let vFixed = Int16(bitPattern: readBigEndianUInt16(nearOneScroll, offset: 15))
        XCTAssertEqual(hFixed, Int16.max)
        XCTAssertEqual(vFixed, 0)

        // NaN / +/-inf pressure in touch event must never trap
        let nanTouch = ScrcpyControlMessage.injectTouch(
            action: .down,
            position: AndroidDevicePoint(x: 10, y: 20, screenWidth: 720, screenHeight: 1600),
            pressure: Float.nan,
            actionButton: 1,
            buttons: 1
        ).encode()
        XCTAssertEqual(readBigEndianUInt16(nanTouch, offset: 22), 0)

        let infTouch = ScrcpyControlMessage.injectTouch(
            action: .down,
            position: AndroidDevicePoint(x: 10, y: 20, screenWidth: 720, screenHeight: 1600),
            pressure: Float.infinity,
            actionButton: 1,
            buttons: 1
        ).encode()
        XCTAssertEqual(readBigEndianUInt16(infTouch, offset: 22), UInt16.max)

        // Non-finite viewPoint / viewSize must cleanly return nil
        XCTAssertNil(MirroringCoordinateMapper.mapToDevice(
            viewPoint: CGPoint(x: Double.nan, y: 100),
            viewSize: CGSize(width: 360, height: 800),
            isFlipped: false,
            deviceWidth: 720,
            deviceHeight: 1600
        ))
        XCTAssertNil(MirroringCoordinateMapper.mapToDevice(
            viewPoint: CGPoint(x: 100, y: 100),
            viewSize: CGSize(width: Double.infinity, height: 800),
            isFlipped: false,
            deviceWidth: 720,
            deviceHeight: 1600
        ))
    }

    func testR18P105UTF8ScalarTruncationLimitsAndFIFOMoveOrdering() async throws {
        // Multi-byte UTF-8 (CJK + 4-byte emoji) must truncate strictly on scalar boundaries
        let cjkEmoji = "你好世界🚀End"
        let trunc5 = ScrcpyProtocol.truncateUTF8(cjkEmoji, maxBytes: 5)
        XCTAssertEqual(trunc5.count, 3)
        XCTAssertEqual(String(data: trunc5, encoding: .utf8), "你")

        let trunc14 = ScrcpyProtocol.truncateUTF8(cjkEmoji, maxBytes: 14) // 12 bytes CJK + 2 bytes of emoji -> must stop at 12
        XCTAssertEqual(trunc14.count, 12)
        XCTAssertEqual(String(data: trunc14, encoding: .utf8), "你好世界")

        // Verify scrcpy v5.1 exact limits: injectText=300, setClipboard=262_130, scanFile=256
        XCTAssertEqual(ScrcpyProtocol.maxInjectTextBytes, 300)
        XCTAssertEqual(ScrcpyProtocol.maxClipboardTextBytes, 262_130)
        XCTAssertEqual(ScrcpyProtocol.maxScanFileBytes, 256)

        let longText = String(repeating: "a", count: 400)
        let injectEncoded = ScrcpyControlMessage.injectText(longText).encode()
        XCTAssertEqual(Int(readBigEndianUInt32(injectEncoded, offset: 1)), 300)

        let longClip = String(repeating: "b", count: 270_000)
        let clipEncoded = ScrcpyControlMessage.setClipboard(sequence: 1, text: longClip, paste: false).encode()
        XCTAssertEqual(Int(readBigEndianUInt32(clipEncoded, offset: 10)), 262_130)

        let longPath = String(repeating: "c", count: 300)
        let scanEncoded = ScrcpyControlMessage.scanFile(path: longPath).encode()
        XCTAssertEqual(Int(readBigEndianUInt32(scanEncoded, offset: 1)), 256)

        // Verify loopback control ordering preserves DOWN -> MOVE -> UP (never DOWN -> UP -> MOVE)
        // AND outbound secret clipboard is blocked by ClipboardPrivacyFilter!
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        var reuse: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(Darwin.listen(listenFD, 4), 0)
        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &boundLen)
            }
        }
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        let rxControl = Mutex<Data>(Data())
        let doneSem = DispatchSemaphore(value: 0)
        let serverFDs = Mutex<[Int32]>([])
        defer {
            Darwin.close(listenFD)
            for fd in serverFDs.withLock({ $0 }) { Darwin.close(fd) }
        }

        DispatchQueue(label: "test.r18.fifo.server").async {
            let vfd = Darwin.accept(listenFD, nil, nil)
            guard vfd >= 0 else { return }
            serverFDs.withLock { $0.append(vfd) }
            _ = Data([0x00]).withUnsafeBytes { Darwin.write(vfd, $0.baseAddress!, 1) }
            let cfd = Darwin.accept(listenFD, nil, nil)
            guard cfd >= 0 else { return }
            serverFDs.withLock { $0.append(cfd) }

            var hdr = Data("Pixel_FIFO".utf8)
            hdr.append(Data(repeating: 0, count: 64 - hdr.count))
            appendBigEndian(ScrcpyProtocol.videoCodecH264, to: &hdr)
            _ = hdr.withUnsafeBytes { Darwin.write(vfd, $0.baseAddress!, hdr.count) }

            // Read 3 touch packets (32 bytes each = 96 bytes)
            var acc = Data()
            var buf = [UInt8](repeating: 0, count: 256)
            while acc.count < 96 {
                let n = Darwin.read(cfd, &buf, buf.count)
                if n <= 0 { break }
                acc.append(contentsOf: buf[0..<n])
            }
            rxControl.withLock { $0 = acc }
            doneSem.signal()
        }

        let session = ScrcpySession(avdName: "AVD_FIFO", serial: "emulator-5568")
        try session.connectToLoopbackServer(port: port, enableAudio: false)

        // Outbound secret clipboard must be blocked by ClipboardPrivacyFilter (assembled dynamically for CI hygiene)
        let syntheticSecret = ["sk", "proj", String(repeating: "a", count: 32)].joined(separator: "-")
        XCTAssertFalse(session.sendControl(.setClipboard(sequence: 1, text: syntheticSecret, paste: true)))

        let pt = AndroidDevicePoint(x: 100, y: 200, screenWidth: 720, screenHeight: 1600)
        XCTAssertTrue(session.sendControl(.injectTouch(action: .down, position: pt, pressure: 1, actionButton: 1, buttons: 1)))
        XCTAssertTrue(session.sendControl(.injectTouch(action: .move, position: pt, pressure: 1, actionButton: 0, buttons: 1)))
        XCTAssertTrue(session.sendControl(.injectTouch(action: .up, position: pt, pressure: 0, actionButton: 1, buttons: 0)))

        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async { cont.resume(returning: doneSem.wait(timeout: .now() + 5) == .success) }
        }
        XCTAssertTrue(ok)
        let bytes = rxControl.withLock { $0 }
        XCTAssertGreaterThanOrEqual(bytes.count, 96)
        // Byte 1 of each 32-byte touch packet is AndroidMotionAction (0=DOWN, 2=MOVE, 1=UP)
        XCTAssertEqual(bytes[1], 0)
        XCTAssertEqual(bytes[33], 2)
        XCTAssertEqual(bytes[65], 1)

        await session.stop()
    }

    func testR18P106AudioUnalignedSliceAndInvalidFormatGuards() throws {
        let stereoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        // Build an odd-offset Data slice (prefix 1 dummy byte then dropFirst(1)) -> must NOT trap on unaligned load!
        var padded = Data([0xFF])
        var sL: Int16 = Int16(8192).littleEndian
        var sR: Int16 = Int16(-8192).littleEndian
        withUnsafeBytes(of: &sL) { padded.append(contentsOf: $0) }
        withUnsafeBytes(of: &sR) { padded.append(contentsOf: $0) }
        let oddSlice = padded.dropFirst(1)
        let buf = try XCTUnwrap(ScrcpyAudioPlayer.convertInt16StereoToFloatBuffer(oddSlice, frameCount: 1, format: stereoFmt))
        XCTAssertEqual(buf.floatChannelData![0][0], 0.25, accuracy: 0.001)
        XCTAssertEqual(buf.floatChannelData![1][0], -0.25, accuracy: 0.001)

        // Mono and interleaved formats must safely return nil instead of OOB UB
        let monoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        XCTAssertNil(ScrcpyAudioPlayer.convertInt16StereoToFloatBuffer(oddSlice, frameCount: 1, format: monoFmt))
        let interleavedFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)!
        XCTAssertNil(ScrcpyAudioPlayer.convertInt16StereoToFloatBuffer(oddSlice, frameCount: 1, format: interleavedFmt))
        XCTAssertNil(ScrcpyAudioPlayer.convertInt16StereoToFloatBuffer(Data([0x00, 0x01]), frameCount: 1, format: stereoFmt))
    }

    func testR18P107P108DecoderSafetyCapsKeyFrameGateAndLeadingZeroNAL() throws {
        // R18-P1-07: empty parameter sets & oversized lists rejected cleanly
        XCTAssertThrowsError(try ScrcpyVideoDecoder.makeH264FormatDescription(spsList: [Data()], ppsList: [Data([0x68])]))
        XCTAssertThrowsError(try ScrcpyVideoDecoder.makeH264FormatDescription(
            spsList: Array(repeating: Data([0x67, 0x42]), count: 32),
            ppsList: [Data([0x68, 0xCE])]
        ))

        // R18-P2-05: 5-byte start code 00 00 00 00 01 must not leave trailing 0x00 on previous NAL
        let annexB = Data([0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x00, 0x00, 0x00, 0x01, 0x68, 0xCE])
        let nals = H264AnnexBConverter.splitNALUnits(annexB)
        XCTAssertEqual(nals.count, 2)
        XCTAssertEqual(nals[0], Data([0x67, 0x42]))
        XCTAssertEqual(nals[1], Data([0x68, 0xCE]))

        // R18-P1-08: non-IDR P-frame skipped while needsKeyFrame == true and fires onKeyFrameNeeded
        let keyframeRequests = Mutex<Int>(0)
        let decoder = ScrcpyVideoDecoder(onKeyFrameNeeded: {
            keyframeRequests.withLock { $0 += 1 }
        })
        let validSPS = Data([0x67, 0x42, 0xC0, 0x1E, 0xD9, 0x00, 0xB4, 0x35, 0xF9, 0x70, 0x11, 0x00, 0x00, 0x03, 0x00, 0x01, 0x00, 0x00, 0x03, 0x00, 0x3C, 0x8F, 0x16, 0x2E, 0x48])
        let validPPS = Data([0x68, 0xCE, 0x3C, 0x80])
        var cfg = Data([0x00, 0x00, 0x00, 0x01])
        cfg.append(validSPS)
        cfg.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        cfg.append(validPPS)
        _ = try decoder.decodeAnnexBPacket(cfg, ptsUs: 0, isConfig: true, isKeyFrame: false)

        // Send a non-IDR slice (NAL type 1) -> must be skipped while needsKeyFrame is true
        let nonIDR = Data([0x00, 0x00, 0x00, 0x01, 0x41, 0x9A, 0x01, 0x02])
        let skipped = try decoder.decodeAnnexBPacket(nonIDR, ptsUs: 1000, isConfig: false, isKeyFrame: false)
        XCTAssertNil(skipped)
        XCTAssertEqual(keyframeRequests.withLock { $0 }, 1)

        // Send an IDR slice (NAL type 5) -> clears needsKeyFrame and decodes cleanly
        let idr = Data([0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x00, 0x10])
        let decodedIDR = try decoder.decodeAnnexBPacket(idr, ptsUs: 2000, isConfig: false, isKeyFrame: true)
        XCTAssertNotNil(decodedIDR)
    }

    func testR18P103P104P202GRPCVarintOverflowProtectedGatesAndStagingSymlink() async throws {
        // R18-P1-04: Huge varint length (2^63) in gRPC protobuf must return nil without arithmetic overflow crash
        var badProto = Data([0x2A]) // field 5, wireType 2
        badProto.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F])
        let badFrame = EmulatorGRPCClipCodec.wrapGRPCFrame(badProto)
        XCTAssertNil(GRPCScreenshotFallback.decodeScreenshotPNG(fromGRPCFrame: badFrame))

        // Truncated wireType 1 (64-bit) & wireType 5 (32-bit) must return nil
        XCTAssertNil(GRPCScreenshotFallback.decodeScreenshotPNG(fromGRPCFrame: EmulatorGRPCClipCodec.wrapGRPCFrame(Data([0x09, 0x01, 0x02]))))
        XCTAssertNil(GRPCScreenshotFallback.decodeScreenshotPNG(fromGRPCFrame: EmulatorGRPCClipCodec.wrapGRPCFrame(Data([0x0D, 0x01]))))

        // R18-P1-03: Isolated sandbox verifies BOTH service.fetchGRPCScreenshotPNG AND direct ScrcpySession.start() block protected AVDs
        let sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexus-droid-r18-guards-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }
        let paths = SDKLocator.detect(environment: [
            "HOME": sandboxRoot.path,
            "ANDROID_HOME": sandboxRoot.appendingPathComponent("sdk").path,
            "ANDROID_AVD_HOME": sandboxRoot.appendingPathComponent("avd").path,
            "NEXUS_DROID_APP_SUPPORT": sandboxRoot.appendingPathComponent("app-support").path
        ])
        let service = NexusDroidService(paths: paths)
        do {
            _ = try await service.fetchGRPCScreenshotPNG(avdName: "Pixel_9_API_36_Daily")
            XCTFail("Expected protectedAVD error for fetchGRPCScreenshotPNG")
        } catch let error as NexusDroidError {
            guard case .protectedAVD = error else { return XCTFail("Unexpected error: \(error)") }
        }

        let directSession = ScrcpySession(avdName: "Pixel_9_API_36_Daily", serial: "emulator-5554", paths: paths)
        do {
            try await directSession.start()
            XCTFail("Expected protectedAVD error for direct ScrcpySession.start()")
        } catch let error as NexusDroidError {
            guard case .protectedAVD = error else { return XCTFail("Unexpected error: \(error)") }
        }

        // R19-P1-01: External unmanaged AVD outside default avdHome must ALSO fail-closed as protectedAVD
        let externalSession = ScrcpySession(avdName: "External_Unmanaged_AVD", serial: "emulator-5562", paths: paths)
        do {
            try await externalSession.start()
            XCTFail("Expected protectedAVD error for External_Unmanaged_AVD")
        } catch let error as NexusDroidError {
            guard case .protectedAVD = error else { return XCTFail("Unexpected error: \(error)") }
        }

        // R18-P2-02: Symlink inside stagingAssetsDir must NOT be trusted as stagingFallback
        try FileManager.default.createDirectory(at: paths.stagingAssetsDir, withIntermediateDirectories: true)
        let targetFile = sandboxRoot.appendingPathComponent("decoy.jar")
        try Data("decoy".utf8).write(to: targetFile)
        let symlinkURL = paths.stagingAssetsDir.appendingPathComponent("scrcpy-server-5.1.jar")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetFile)
        let assetEngine = AssetBootstrapEngine(paths: paths)
        let statuses = await assetEngine.listStatuses()
        let scrcpyStatus = try XCTUnwrap(statuses.first(where: { $0.id == .scrcpyServer }))
        XCTAssertFalse(scrcpyStatus.installed)
        XCTAssertEqual(scrcpyStatus.source, "missing")

        // R18-P2-04: classicQtWindow must NEVER emit -no-window even if hardware.headless == true
        var hw = HardwareSpec()
        hw.headless = true
        let classicArgs = AVDManager.buildEmulatorLaunchArguments(
            avdName: "AVD_Classic",
            port: 5560,
            grpcPort: 8557,
            hardware: hw,
            displayMode: .classicQtWindow,
            coldBoot: false,
            httpProxy: nil,
            timezone: nil,
            ramdiskPath: nil
        )
        XCTAssertFalse(classicArgs.contains("-no-window"))
        XCTAssertFalse(classicArgs.contains("-qt-hide-window"))
    }

    // MARK: - 8. UX-07 Phase 2 Regression Tests (Preferences, Hover Hysteresis, KeyMapper, Interop PID Routing, FLAG_SECURE, Native Tiler)

    func testPhase2MirroringPreferencesDefaultsClampingAndCodable() throws {
        // Verify the 3 user-approved default policies (RFC §9)
        let defaults = MirroringPreferences()
        XCTAssertEqual(defaults.displayBackend, .nativeMirroring)
        XCTAssertEqual(defaults.closeBehavior, .hideKeepRunning)
        XCTAssertEqual(defaults.flagSecurePolicy, .bannerPrompt)
        XCTAssertEqual(defaults.maxFPS, 60)
        XCTAssertTrue(defaults.enableAudio)
        XCTAssertTrue(defaults.throttleWhenOccluded)

        // FPS clamping on init, mutation, and JSON decode
        var clamped = MirroringPreferences(maxFPS: 999)
        XCTAssertEqual(clamped.maxFPS, 120)
        clamped.maxFPS = 5
        XCTAssertEqual(clamped.maxFPS, 15)

        let rawJSON = Data(#"{"displayBackend":"classic_qt_window","closeBehavior":"stopInstance","flagSecurePolicy":"autoFallback","maxFPS":240,"enableAudio":false,"throttleWhenOccluded":false}"#.utf8)
        let decoded = try JSONDecoder().decode(MirroringPreferences.self, from: rawJSON)
        XCTAssertEqual(decoded.displayBackend, .classicQtWindow)
        XCTAssertEqual(decoded.closeBehavior, .stopInstance)
        XCTAssertEqual(decoded.flagSecurePolicy, .autoFallback)
        XCTAssertEqual(decoded.maxFPS, 120)
        XCTAssertFalse(decoded.enableAudio)
        XCTAssertFalse(decoded.throttleWhenOccluded)
    }

    func testPhase2HoverRevealStateMachineHysteresisAndLockContract() {
        XCTAssertEqual(HoverRevealStateMachine.topShellHeight, 38)
        XCTAssertEqual(HoverRevealStateMachine.phoneTopTriggerHeight, 28)
        XCTAssertEqual(HoverRevealStateMachine.immediateEdgeHeight, 10)
        XCTAssertEqual(HoverRevealStateMachine.topTriggerHeight, 36)
        XCTAssertEqual(HoverRevealStateMachine.exitHysteresisHeight, 46)
        XCTAssertEqual(HoverRevealStateMachine.hoverIntentDelayMs, 120)
        XCTAssertEqual(HoverRevealStateMachine.exitDelayMs, 1600)

        var sm = HoverRevealStateMachine()
        XCTAssertFalse(sm.isVisible)
        XCTAssertFalse(sm.isRevealLocked)

        // Middle of phone screen -> no reveal
        XCTAssertEqual(sm.handlePointerMoved(distanceFromTop: 200, insideBounds: true), .cancelPendingShow)
        XCTAssertFalse(sm.isVisible)

        // Hover intent zone (10 < y <= 36) -> schedule 120ms delay (prevents flicker on quick pass)
        XCTAssertEqual(sm.handlePointerMoved(distanceFromTop: 24, insideBounds: true), .scheduleShow(delayMs: 120))
        XCTAssertFalse(sm.isVisible)
        XCTAssertTrue(sm.commitScheduledShow())
        XCTAssertTrue(sm.isVisible)

        // Buffer zone (36 < y <= 46) while visible -> stays visible (hysteresis!)
        XCTAssertEqual(sm.handlePointerMoved(distanceFromTop: 44, insideBounds: true), .cancelPendingHide)
        XCTAssertTrue(sm.isVisible)

        // Exit below 46pt -> schedule 1600ms calm settle before hiding
        XCTAssertEqual(sm.handlePointerMoved(distanceFromTop: 80, insideBounds: true), .scheduleHide(delayMs: 1600))
        XCTAssertTrue(sm.commitScheduledHide())
        XCTAssertFalse(sm.isVisible)

        // Negative upward-extending shell (-topShellHeight...0, e.g. -20pt) -> show immediately & cancel hide
        XCTAssertEqual(sm.handlePointerMoved(distanceFromTop: -20, insideBounds: true), .showImmediately)
        XCTAssertTrue(sm.isVisible)
        XCTAssertEqual(sm.handlePointerMoved(distanceFromTop: -20, insideBounds: true), .cancelPendingHide)
        XCTAssertTrue(sm.isVisible)
        XCTAssertEqual(sm.handlePointerMoved(distanceFromTop: 90, insideBounds: true), .scheduleHide(delayMs: 1600))
        XCTAssertTrue(sm.commitScheduledHide())
        XCTAssertFalse(sm.isVisible)

        // Immediate top edge (<= 10pt) -> show immediately with 0ms delay
        XCTAssertEqual(sm.handlePointerMoved(distanceFromTop: 6, insideBounds: true), .showImmediately)
        XCTAssertTrue(sm.isVisible)

        // Lock while popover is open -> moving away or exiting window NEVER hides top bar
        XCTAssertEqual(sm.handleLockChanged(true), .cancelPendingHide)
        XCTAssertEqual(sm.handlePointerMoved(distanceFromTop: 300, insideBounds: true), .cancelPendingHide)
        XCTAssertEqual(sm.handlePointerExited(), .none)
        XCTAssertFalse(sm.commitScheduledHide())
        XCTAssertTrue(sm.isVisible)

        // Unlock -> exiting now schedules 1600ms hide cleanly
        XCTAssertEqual(sm.handleLockChanged(false), .none)
        XCTAssertEqual(sm.handlePointerExited(), .scheduleHide(delayMs: 1600))
        XCTAssertTrue(sm.commitScheduledHide())
        XCTAssertFalse(sm.isVisible)
    }

    func testPhase2AndroidKeyCodeMapperNavigationLettersModifiersAndCommandExclusion() {
        // Return / Backspace / Escape / Arrows
        XCTAssertEqual(AndroidKeyCodeMapper.mapMacKeyEvent(keyCode: 36, charactersIgnoringModifiers: "\r", modifierFlagsRaw: 0)?.keyCode, 66) // KEYCODE_ENTER
        XCTAssertEqual(AndroidKeyCodeMapper.mapMacKeyEvent(keyCode: 51, charactersIgnoringModifiers: nil, modifierFlagsRaw: 0)?.keyCode, 67) // KEYCODE_DEL
        XCTAssertEqual(AndroidKeyCodeMapper.mapMacKeyEvent(keyCode: 53, charactersIgnoringModifiers: nil, modifierFlagsRaw: 0)?.keyCode, 111) // KEYCODE_ESCAPE
        XCTAssertEqual(AndroidKeyCodeMapper.mapMacKeyEvent(keyCode: 123, charactersIgnoringModifiers: nil, modifierFlagsRaw: 0)?.keyCode, 21) // DPAD_LEFT
        XCTAssertEqual(AndroidKeyCodeMapper.mapMacKeyEvent(keyCode: 126, charactersIgnoringModifiers: nil, modifierFlagsRaw: 0)?.keyCode, 19) // DPAD_UP

        // Shift + A -> KEYCODE_A (29) with META_SHIFT_ON
        let shiftFlag = NSEvent.ModifierFlags.shift.rawValue
        let mappedA = AndroidKeyCodeMapper.mapMacKeyEvent(keyCode: 0, charactersIgnoringModifiers: "a", modifierFlagsRaw: shiftFlag)
        XCTAssertEqual(mappedA?.keyCode, 29)
        XCTAssertNotEqual((mappedA?.metaState ?? 0) & 0x1, 0)

        // Command chords must NOT be mapped as raw Android keystrokes (handled by NSResponder menu chain)
        let cmdFlag = NSEvent.ModifierFlags.command.rawValue
        XCTAssertNil(AndroidKeyCodeMapper.mapMacKeyEvent(keyCode: 8, charactersIgnoringModifiers: "c", modifierFlagsRaw: cmdFlag))
    }

    func testPhase2ServiceActiveMirroringSelfPIDInteropRoutingAndFlagSecureDetection() async throws {
        // Mock ProcessRunner simulating 1 running managed AVD (`AVD_Mirror_Test` on `emulator-5564`)
        // plus `dumpsys window windows` with FLAG_SECURE on background window vs focused window.
        final class Phase2MockRunner: ProcessRunning, @unchecked Sendable {
            let dumpsysMode = Mutex<String>("background_only")
            func run(
                executable: String,
                arguments: [String],
                environment: [String: String],
                workingDirectory: URL?,
                stdinData: Data?,
                timeout: TimeInterval
            ) async throws -> ProcessResult {
                let joined = arguments.joined(separator: " ")
                if arguments == ["devices"] {
                    return ProcessResult(exitCode: 0, stdout: "List of devices attached\nemulator-5564\tdevice\n", stderr: "")
                }
                if joined.contains("emu avd name") {
                    return ProcessResult(exitCode: 0, stdout: "AVD_Mirror_Test\nOK\n", stderr: "")
                }
                if joined.contains("dumpsys window windows") {
                    let mode = dumpsysMode.withLock { $0 }
                    if mode == "background_only" {
                        let out = """
                          Window #1 Window{aaaa111 u0 com.bank.hidden/SecureActivity}:
                            mAttrs={(0,0)(fillxfill) fl=FLAG_SECURE}
                          Window #2 Window{bbbb222 u0 com.android.launcher3/Launcher}:
                            mAttrs={(0,0)(fillxfill) fl=FLAG_LAYOUT_IN_SCREEN}
                          mCurrentFocus=Window{bbbb222 u0 com.android.launcher3/Launcher}
                        """
                        return ProcessResult(exitCode: 0, stdout: out, stderr: "")
                    } else {
                        let out = """
                          Window #1 Window{cccc333 u0 com.bank.pay/PayActivity}:
                            mAttrs={(0,0)(fillxfill) fl=FLAG_SECURE FLAG_DIM_BEHIND}
                          mCurrentFocus=Window{cccc333 u0 com.bank.pay/PayActivity}
                        """
                        return ProcessResult(exitCode: 0, stdout: out, stderr: "")
                    }
                }
                return ProcessResult(exitCode: 0, stdout: "", stderr: "")
            }
        }

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexus-droid-p2-service-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let paths = SDKLocator.detect(environment: [
            "HOME": sandbox.path,
            "ANDROID_HOME": sandbox.appendingPathComponent("sdk").path,
            "ANDROID_AVD_HOME": sandbox.appendingPathComponent("avd").path,
            "NEXUS_DROID_APP_SUPPORT": sandbox.appendingPathComponent("app-support").path
        ])
        let runner = Phase2MockRunner()
        let service = NexusDroidService(paths: paths, runner: runner)

        // Register AVD_Mirror_Test as managed by Nexus Droid
        var meta = InstanceMetadata(avdName: "AVD_Mirror_Test")
        meta.managedByNexusDroid = true
        try service.metadataStore.save(meta)

        // 1. With no active mirroring window, targetPid == getpid() must return fallback (never hijack Control Center!)
        XCTAssertNil(service.activeMirroringAVDName())
        let reqNoActive = PasteInteropRequest(
            requestId: "req-no-active",
            targetPid: Int64(getpid()),
            explicitUserTrigger: true,
            kind: .text,
            text: "Hello"
        )
        let respNoActive = await service.deliverPasteInterop(reqNoActive, allowAsyncQueue: false)
        XCTAssertFalse(respNoActive.isDelivered)

        // 2. With AVD_Mirror_Test active in a native mirroring window, targetPid == getpid() resolves AVD_Mirror_Test!
        service.setActiveMirroringAVDName("AVD_Mirror_Test")
        XCTAssertEqual(service.activeMirroringAVDName(), "AVD_Mirror_Test")
        let resolved = await service.avdManager.resolveRunningTarget(forAVDName: "AVD_Mirror_Test")
        XCTAssertEqual(resolved?.avdName, "AVD_Mirror_Test")
        XCTAssertEqual(resolved?.serial, "emulator-5564")
        XCTAssertEqual(resolved?.isProtected, false)

        // 3. FLAG_SECURE detection must ignore background windows and trigger ONLY on mCurrentFocus
        let bgFlagSecure = await service.detectFlagSecureOnScreen(avdName: "AVD_Mirror_Test")
        XCTAssertFalse(bgFlagSecure, "Background hidden FLAG_SECURE window must NOT trigger false positive")

        runner.dumpsysMode.withLock { $0 = "focused_secure" }
        let focusedFlagSecure = await service.detectFlagSecureOnScreen(avdName: "AVD_Mirror_Test")
        XCTAssertTrue(focusedFlagSecure, "Focused FLAG_SECURE window must be detected accurately")

        service.setActiveMirroringAVDName(nil)
        XCTAssertNil(service.activeMirroringAVDName())
    }

    @MainActor
    func testPhase2WindowTilerNativeWindowsRequiresZeroAccessibilityPermission() {
        let tiler = WindowTiler()
        let empty = tiler.tileNativeWindows([])
        XCTAssertEqual(empty.tiledCount, 0)
        XCTAssertTrue(empty.accessibilityGranted)
        XCTAssertNil(empty.warning)
    }

    // MARK: - 9. R21 Remediation Regression Suite (P1 + P2)

    func testR21PasteInteropSelfPIDPositiveAndProtectedRejection() async throws {
        final class R21InteropMockRunner: ProcessRunning, @unchecked Sendable {
            let pushedArgs = Mutex<[[String]]>([])
            func run(
                executable: String,
                arguments: [String],
                environment: [String: String],
                workingDirectory: URL?,
                stdinData: Data?,
                timeout: TimeInterval
            ) async throws -> ProcessResult {
                let joined = arguments.joined(separator: " ")
                if arguments == ["devices"] {
                    let out = """
                    List of devices attached
                    emulator-5614\tdevice
                    emulator-5616\tdevice
                    emulator-5618\tdevice
                    """
                    return ProcessResult(exitCode: 0, stdout: out, stderr: "")
                }
                if joined.contains("emulator-5614 emu avd name") {
                    return ProcessResult(exitCode: 0, stdout: "AVD_R21_Managed\nOK\n", stderr: "")
                }
                if joined.contains("emulator-5616 emu avd name") {
                    return ProcessResult(exitCode: 0, stdout: "AVD_R21_ExternalProtected\nOK\n", stderr: "")
                }
                if joined.contains("emulator-5618 emu avd name") {
                    return ProcessResult(exitCode: 0, stdout: "Pixel_9_API_36_Daily\nOK\n", stderr: "")
                }
                if arguments.contains("push") {
                    pushedArgs.withLock { $0.append(arguments) }
                }
                return ProcessResult(exitCode: 0, stdout: "", stderr: "")
            }
        }

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexus-droid-r21-interop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let paths = SDKLocator.detect(environment: [
            "HOME": sandbox.path,
            "ANDROID_HOME": sandbox.appendingPathComponent("sdk").path,
            "ANDROID_AVD_HOME": sandbox.appendingPathComponent("avd").path,
            "NEXUS_DROID_APP_SUPPORT": sandbox.appendingPathComponent("app-support").path
        ])
        let runner = R21InteropMockRunner()
        let service = NexusDroidService(paths: paths, runner: runner)

        var managedMeta = InstanceMetadata(avdName: "AVD_R21_Managed")
        managedMeta.managedByNexusDroid = true
        try service.metadataStore.save(managedMeta)

        let sampleFile = sandbox.appendingPathComponent("clip-photo.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: sampleFile)

        // 1. Positive self-PID delivery (text + file) to active managed mirroring AVD
        service.setActiveMirroringAVDName("AVD_R21_Managed")
        let textResp = await service.deliverPasteInterop(
            PasteInteropRequest(
                requestId: "r21-selfpid-text-ok",
                targetPid: Int64(getpid()),
                explicitUserTrigger: true,
                kind: .text,
                text: "Hello Native Mirroring"
            ),
            allowAsyncQueue: false
        )
        XCTAssertTrue(textResp.isDelivered)
        XCTAssertEqual(textResp.avdName, "AVD_R21_Managed")

        let fileResp = await service.deliverPasteInterop(
            PasteInteropRequest(
                requestId: "r21-selfpid-file-ok",
                targetPid: Int64(getpid()),
                explicitUserTrigger: true,
                kind: .image,
                filePaths: [sampleFile.path]
            ),
            allowAsyncQueue: false
        )
        XCTAssertTrue(fileResp.isDelivered)
        XCTAssertEqual(fileResp.avdName, "AVD_R21_Managed")
        XCTAssertEqual(fileResp.deliveredPaths?.count, 1)
        XCTAssertEqual(runner.pushedArgs.withLock { $0.count }, 1)

        // 2. Fail-closed rejection when active mirroring AVD is unmanaged/protected or Pixel_9_API_36_Daily
        service.setActiveMirroringAVDName("AVD_R21_ExternalProtected")
        let extProtectedResp = await service.deliverPasteInterop(
            PasteInteropRequest(
                requestId: "r21-selfpid-protected-ext",
                targetPid: Int64(getpid()),
                explicitUserTrigger: true,
                kind: .files,
                filePaths: [sampleFile.path]
            ),
            allowAsyncQueue: false
        )
        XCTAssertFalse(extProtectedResp.isDelivered)
        XCTAssertEqual(extProtectedResp.status, "fallback")
        XCTAssertTrue((extProtectedResp.reason ?? "").lowercased().contains("protected"))

        service.setActiveMirroringAVDName("Pixel_9_API_36_Daily")
        let dailyProtectedResp = await service.deliverPasteInterop(
            PasteInteropRequest(
                requestId: "r21-selfpid-protected-daily",
                targetPid: Int64(getpid()),
                explicitUserTrigger: true,
                kind: .files,
                filePaths: [sampleFile.path]
            ),
            allowAsyncQueue: false
        )
        XCTAssertFalse(dailyProtectedResp.isDelivered)
        XCTAssertEqual(dailyProtectedResp.status, "fallback")
        XCTAssertEqual(runner.pushedArgs.withLock { $0.count }, 1, "Protected AVDs must incur zero adb push calls")
    }

    func testR21FlagSecureParserAndroid13To16FormatsAndSpoofResistance() async throws {
        // 1. Android 14–16 `fl=#<hex>` bitmask (`0x2000` set vs clear)
        let hashHexSecure = """
          Window #1 Window{a1b2c3d u0 com.bank.app/.VaultActivity}:
            mAttrs={(0,0)(fillxfill) ty=BASE_APPLICATION fl=#81812100 pfl=0x20000}
          mCurrentFocus=Window{a1b2c3d u0 com.bank.app/.VaultActivity}
        """
        XCTAssertTrue(NexusDroidService.parseFlagSecureFromWindowDump(hashHexSecure))

        let hashHexNonSecure = """
          Window #1 Window{a1b2c3d u0 com.normal.app/.MainActivity}:
            mAttrs={(0,0)(fillxfill) ty=BASE_APPLICATION fl=#81810100 pfl=0x20000}
          mCurrentFocus=Window{a1b2c3d u0 com.normal.app/.MainActivity}
        """
        XCTAssertFalse(NexusDroidService.parseFlagSecureFromWindowDump(hashHexNonSecure))

        // 2. `fl=0x00002000` hex bitmask
        let oxHexSecure = """
          Window #1 Window{beef001 u0 com.otp.auth/.PinActivity}:
            mAttrs={(0,0)(fillxfill) ty=1 fl=0x00002000}
          mCurrentFocus=Window{beef001 u0 com.otp.auth/.PinActivity}
        """
        XCTAssertTrue(NexusDroidService.parseFlagSecureFromWindowDump(oxHexSecure))

        // 3. Bracketed symbolic `fl=[SECURE]` (and word-boundary resistance against `INSECURE`)
        let bracketSecure = """
          Window #1 Window{cafe777 u0 com.wallet.pay/.CardActivity}:
            mAttrs={(0,0)(fillxfill) ty=BASE_APPLICATION
              fl=[LAYOUT_IN_SCREEN SECURE HARDWARE_ACCELERATED]}
          mCurrentFocus=Window{cafe777 u0 com.wallet.pay/.CardActivity}
        """
        XCTAssertTrue(NexusDroidService.parseFlagSecureFromWindowDump(bracketSecure))

        let bracketFalseWord = """
          Window #1 Window{cafe778 u0 com.demo.app/.MainActivity}:
            mAttrs={(0,0)(fillxfill) fl=[LAYOUT_IN_SCREEN INSECURE]}
            mTitle=com.demo.app/FLAG_SECURE isSecure=true
            title=FLAG_SECURE fl=#81812100
          mCurrentFocus=Window{cafe778 u0 com.demo.app/.MainActivity}
        """
        XCTAssertFalse(NexusDroidService.parseFlagSecureFromWindowDump(bracketFalseWord))

        // 4. WindowState `isSecure=true` + `mCurrentFocus=null` fallback to `mFocusedWindow=`
        let nullFocusFallback = """
          mCurrentFocus=null
          mFocusedWindow=Window{dead999 u0 com.drm.player/.VideoActivity}
          Window #1 Window{dead999 u0 com.drm.player/.VideoActivity}:
            mHasSurface=true isSecure=true
        """
        XCTAssertTrue(NexusDroidService.parseFlagSecureFromWindowDump(nullFocusFallback))

        // 5. Spoofed activity/window title containing `FLAG_SECURE` MUST return false
        let spoofedTitleDump = """
          Window #1 Window{1234 u0 com.evil/FLAG_SECURE_Activity}:
            mActivityRecord=ActivityRecord{9999 u0 com.evil/.FLAG_SECURE_Activity t42}
            mSurfaceController=WindowSurfaceController{surface=Surface(name=com.evil/FLAG_SECURE_Activity)}
            mAttrs={(0,0)(fillxfill) ty=BASE_APPLICATION fl=#81810100 packageName=com.evil}
            isSecure=false
          mCurrentFocus=Window{1234 u0 com.evil/FLAG_SECURE_Activity}
        """
        XCTAssertFalse(
            NexusDroidService.parseFlagSecureFromWindowDump(spoofedTitleDump),
            "Spoofed window title com.evil/FLAG_SECURE_Activity must never trigger FLAG_SECURE"
        )

        // 6. Verify `knownSerial` fast-path skips `adb devices` / `emu avd name`
        final class KnownSerialRunner: ProcessRunning, @unchecked Sendable {
            let dumpOutput: String
            let calls = Mutex<[[String]]>([])
            init(dumpOutput: String) {
                self.dumpOutput = dumpOutput
            }
            func run(
                executable: String,
                arguments: [String],
                environment: [String: String],
                workingDirectory: URL?,
                stdinData: Data?,
                timeout: TimeInterval
            ) async throws -> ProcessResult {
                calls.withLock { $0.append(arguments) }
                if arguments.joined(separator: " ").contains("dumpsys window") {
                    return ProcessResult(exitCode: 0, stdout: dumpOutput, stderr: "")
                }
                return ProcessResult(exitCode: 1, stdout: "", stderr: "unexpected call")
            }
        }
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexus-droid-r21-flagsecure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let paths = SDKLocator.detect(environment: [
            "HOME": sandbox.path,
            "ANDROID_HOME": sandbox.appendingPathComponent("sdk").path,
            "ANDROID_AVD_HOME": sandbox.appendingPathComponent("avd").path,
            "NEXUS_DROID_APP_SUPPORT": sandbox.appendingPathComponent("app-support").path
        ])
        let serialRunner = KnownSerialRunner(dumpOutput: hashHexSecure)
        let service = NexusDroidService(paths: paths, runner: serialRunner)
        let detected = await service.detectFlagSecureOnScreen(avdName: "AVD_FastSerial", knownSerial: "emulator-5698")
        XCTAssertTrue(detected)
        let recorded = serialRunner.calls.withLock { $0 }
        XCTAssertEqual(recorded.count, 1)
        XCTAssertFalse(recorded.contains(where: { $0 == ["devices"] || $0.contains("emu") }))
    }

    func testR21PushFilesToInstanceSymlinkProtectedAndTempCleanup() async throws {
        final class R21PushRunner: ProcessRunning, @unchecked Sendable {
            let pushed = Mutex<[(local: String, remote: String)]>([])
            func run(
                executable: String,
                arguments: [String],
                environment: [String: String],
                workingDirectory: URL?,
                stdinData: Data?,
                timeout: TimeInterval
            ) async throws -> ProcessResult {
                let joined = arguments.joined(separator: " ")
                if arguments == ["devices"] {
                    return ProcessResult(exitCode: 0, stdout: "List of devices attached\nemulator-5620\tdevice\n", stderr: "")
                }
                if joined.contains("emulator-5620 emu avd name") {
                    return ProcessResult(exitCode: 0, stdout: "AVD_Push_Managed\nOK\n", stderr: "")
                }
                if let pushIdx = arguments.firstIndex(of: "push"), pushIdx + 2 < arguments.count {
                    pushed.withLock { $0.append((arguments[pushIdx + 1], arguments[pushIdx + 2])) }
                }
                return ProcessResult(exitCode: 0, stdout: "", stderr: "")
            }
        }

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexus-droid-r21-push-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let paths = SDKLocator.detect(environment: [
            "HOME": sandbox.path,
            "ANDROID_HOME": sandbox.appendingPathComponent("sdk").path,
            "ANDROID_AVD_HOME": sandbox.appendingPathComponent("avd").path,
            "NEXUS_DROID_APP_SUPPORT": sandbox.appendingPathComponent("app-support").path
        ])
        let runner = R21PushRunner()
        let service = NexusDroidService(paths: paths, runner: runner)

        var managedMeta = InstanceMetadata(avdName: "AVD_Push_Managed")
        managedMeta.managedByNexusDroid = true
        try service.metadataStore.save(managedMeta)

        // 1. Protected AVD is rejected AND deleteSourceTempFiles cleans up controlled `nexus-droid-paste-*` temp file inside temporaryDirectory
        let tempForProtected = sandbox.appendingPathComponent("nexus-droid-paste-protected.png")
        try Data("temp-protected".utf8).write(to: tempForProtected)
        do {
            _ = try await service.pushFilesToInstance(
                avdName: "Pixel_9_API_36_Daily",
                urls: [tempForProtected],
                deleteSourceTempFiles: true
            )
            XCTFail("Expected protectedAVD rejection for Pixel_9_API_36_Daily")
        } catch let error as NexusDroidError {
            guard case .protectedAVD = error else {
                return XCTFail("Expected .protectedAVD, got \(error)")
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: tempForProtected.path),
            "deleteSourceTempFiles must delete controlled nexus-droid-paste-* temp file inside temporaryDirectory even when push fails"
        )

        // 1b. R22-P1-01 negative guard: files/directories OUTSIDE temporaryDirectory (or lacking controlled prefix) must NEVER be deleted!
        let outsideDir = URL(fileURLWithPath: "/tmp/nexus-r22-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        let outsideFile = outsideDir.appendingPathComponent("nexus-droid-paste-must-survive.png")
        try Data("precious-user-file".utf8).write(to: outsideFile)
        let unprefixedTempFile = sandbox.appendingPathComponent("user-photo-no-prefix.png")
        try Data("keep-me".utf8).write(to: unprefixedTempFile)

        do {
            _ = try await service.pushFilesToInstance(
                avdName: "Pixel_9_API_36_Daily",
                urls: [outsideFile, outsideDir, unprefixedTempFile],
                deleteSourceTempFiles: true
            )
            XCTFail("Expected protectedAVD rejection")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path), "File outside temporaryDirectory must NEVER be deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideDir.path), "Directory outside temporaryDirectory must NEVER be deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unprefixedTempFile.path), "Unprefixed file inside temporaryDirectory must NEVER be deleted")

        // 1c. Non-file URLs rejected explicitly (`R22-P1-01`)
        do {
            _ = try await service.pushFilesToInstance(
                avdName: "AVD_Push_Managed",
                urls: [URL(string: "https://example.com/file.png")!],
                deleteSourceTempFiles: false
            )
            XCTFail("Expected invalidConfig rejection for non-file URL")
        } catch let error as NexusDroidError {
            guard case .invalidConfig = error else {
                return XCTFail("Expected .invalidConfig, got \(error)")
            }
        }

        // 2. Symlink source is rejected AND deleteSourceTempFiles cleans up controlled temp file while leaving symlink & target intact
        let secretTarget = sandbox.appendingPathComponent("secret-target.txt")
        try Data("sensitive".utf8).write(to: secretTarget)
        let symlinkURL = sandbox.appendingPathComponent("nexus-droid-paste-evil-symlink.txt")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: secretTarget)
        let tempAlongsideSymlink = sandbox.appendingPathComponent("nexus-droid-paste-fail.png")
        try Data("temp-fail".utf8).write(to: tempAlongsideSymlink)

        do {
            _ = try await service.pushFilesToInstance(
                avdName: "AVD_Push_Managed",
                urls: [tempAlongsideSymlink, symlinkURL],
                deleteSourceTempFiles: true
            )
            XCTFail("Expected symlink rejection in pushFilesToInstance")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempAlongsideSymlink.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secretTarget.path), "Symlink target must remain untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: symlinkURL.path), "Symlink itself must not be unlinked by safeUnlinkTemporaryPasteFile (S_IFREG only)")
        XCTAssertEqual(runner.pushed.withLock { $0.count }, 0)

        // 3. Valid managed push succeeds, deletes controlled temp file when requested, and cleans staged copy
        let validTempImage = sandbox.appendingPathComponent("nexus-droid-paste-shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: validTempImage)
        let delivered = try await service.pushFilesToInstance(
            avdName: "AVD_Push_Managed",
            urls: [validTempImage],
            deleteSourceTempFiles: true
        )
        XCTAssertEqual(delivered.count, 1)
        XCTAssertTrue(delivered[0].hasPrefix("/sdcard/Pictures/NexusPaste/"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: validTempImage.path))

        // 4. ADBController.installAPK lstat guard rejects symlinks and directories (`R21-P2-02`)
        let symlinkAPK = sandbox.appendingPathComponent("link.apk")
        try FileManager.default.createSymbolicLink(at: symlinkAPK, withDestinationURL: secretTarget)
        do {
            try await service.adb.installAPK(serial: "emulator-5620", paths: [symlinkAPK])
            XCTFail("Expected installAPK to reject symlink APK")
        } catch let error as NexusDroidError {
            guard case .invalidConfig = error else {
                return XCTFail("Expected .invalidConfig for symlink APK, got \(error)")
            }
        }

        let dirAPK = sandbox.appendingPathComponent("dir.apk", isDirectory: true)
        try FileManager.default.createDirectory(at: dirAPK, withIntermediateDirectories: true)
        do {
            try await service.adb.installAPK(serial: "emulator-5620", paths: [dirAPK])
            XCTFail("Expected installAPK to reject directory APK")
        } catch let error as NexusDroidError {
            guard case .invalidConfig = error else {
                return XCTFail("Expected .invalidConfig for directory APK, got \(error)")
            }
        }
    }

    @MainActor
    func testR21TileNativeWindowsMultiWindowAspectFit() {
        let w1 = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let w2 = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 360, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        w1.isReleasedWhenClosed = false
        w2.isReleasedWhenClosed = false
        w1.alphaValue = 0.0
        w2.alphaValue = 0.0
        w1.contentAspectRatio = NSSize(width: 9, height: 20)
        w2.contentAspectRatio = NSSize(width: 9, height: 20)
        w1.orderFront(nil)
        w2.orderFront(nil)
        defer {
            w1.orderOut(nil)
            w2.orderOut(nil)
            w1.close()
            w2.close()
        }

        let targetDisplay = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let tiler = WindowTiler()
        let result = tiler.tileNativeWindows(
            [w1, w2],
            options: WindowTilingOptions(columns: 2, padding: 16, displayFrame: targetDisplay)
        )

        XCTAssertEqual(result.tiledCount, 2)
        XCTAssertTrue(result.accessibilityGranted)
        XCTAssertNil(result.warning)
        XCTAssertFalse(w1.frame.intersects(w2.frame), "Tiled native windows must not overlap: \(w1.frame) vs \(w2.frame)")
        XCTAssertTrue(targetDisplay.contains(w1.frame))
        XCTAssertTrue(targetDisplay.contains(w2.frame))
        XCTAssertEqual(w1.frame.width / w1.frame.height, 9.0 / 20.0, accuracy: 0.02)
        XCTAssertEqual(w2.frame.width / w2.frame.height, 9.0 / 20.0, accuracy: 0.02)

        // R22-P2-01 regression: window with contentAspectRatio == .zero + windowWillResize delegate
        // (matching MirroringNSWindow chrome + phone geometry) must stay portrait and centered inside cellRect!
        final class PortraitMirrorDelegate: NSObject, NSWindowDelegate {
            func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
                let hInset: CGFloat = 12
                let vInset: CGFloat = 44
                let ratio: CGFloat = 720.0 / 1600.0
                let phoneH = max(100, frameSize.height - vInset)
                let phoneW = phoneH * ratio
                return NSSize(width: round(phoneW + hInset), height: round(phoneH + vInset))
            }
        }
        let mirrorDelegate = PortraitMirrorDelegate()
        let wZeroRatio = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 372, height: 844),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        wZeroRatio.isReleasedWhenClosed = false
        wZeroRatio.alphaValue = 0.0
        wZeroRatio.contentAspectRatio = .zero
        wZeroRatio.delegate = mirrorDelegate
        wZeroRatio.orderFront(nil)
        defer {
            wZeroRatio.delegate = nil
            wZeroRatio.orderOut(nil)
            wZeroRatio.close()
        }

        let r22Result = tiler.tileNativeWindows(
            [wZeroRatio],
            options: WindowTilingOptions(columns: 1, padding: 16, displayFrame: targetDisplay)
        )
        XCTAssertEqual(r22Result.tiledCount, 1)
        XCTAssertTrue(targetDisplay.contains(wZeroRatio.frame))
        // Must remain portrait (~390x868, NOT stretched to wide 1168x868!)
        XCTAssertLessThan(wZeroRatio.frame.width, 500, "Portrait mirror window must not stretch across wide cell: \(wZeroRatio.frame)")
        XCTAssertEqual((wZeroRatio.frame.width - 12) / (wZeroRatio.frame.height - 44), 720.0 / 1600.0, accuracy: 0.03)
    }

    func testR21MirroringPreferencesEmptyJSONDecodesDefaults() throws {
        let decoded = try JSONDecoder().decode(MirroringPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(decoded.displayBackend, .nativeMirroring)
        XCTAssertEqual(decoded.closeBehavior, .hideKeepRunning)
        XCTAssertEqual(decoded.flagSecurePolicy, .bannerPrompt)
        XCTAssertEqual(decoded.maxFPS, 60)
        XCTAssertTrue(decoded.enableAudio)
        XCTAssertTrue(decoded.throttleWhenOccluded)
        XCTAssertFalse(decoded.showRightQuickRail)

        var customized = decoded
        customized.showRightQuickRail = true
        let encoded = try JSONEncoder().encode(customized)
        let roundTrip = try JSONDecoder().decode(MirroringPreferences.self, from: encoded)
        XCTAssertTrue(roundTrip.showRightQuickRail)
    }

    func testR21DualFingerPinchMoveCoalescingPreservesBothPointers() async throws {
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        var reuse: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(Darwin.listen(listenFD, 4), 0)
        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &boundLen)
            }
        }
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))

        let receivedTouchPackets = Mutex<[Data]>([])
        let doneSem = DispatchSemaphore(value: 0)
        let serverFDs = Mutex<[Int32]>([])
        defer {
            Darwin.close(listenFD)
            for fd in serverFDs.withLock({ $0 }) { Darwin.close(fd) }
        }

        DispatchQueue(label: "test.r21.pinch.server").async {
            let vfd = Darwin.accept(listenFD, nil, nil)
            guard vfd >= 0 else { return }
            serverFDs.withLock { $0.append(vfd) }
            _ = Data([0x00]).withUnsafeBytes { Darwin.write(vfd, $0.baseAddress!, 1) }

            let cfd = Darwin.accept(listenFD, nil, nil)
            guard cfd >= 0 else { return }
            serverFDs.withLock { $0.append(cfd) }

            var hdr = Data("Pixel_Pinch".utf8)
            hdr.append(Data(repeating: 0, count: 64 - hdr.count))
            appendBigEndian(ScrcpyProtocol.videoCodecH264, to: &hdr)
            _ = hdr.withUnsafeBytes { Darwin.write(vfd, $0.baseAddress!, hdr.count) }

            var stream = Data()
            var buf = [UInt8](repeating: 0, count: 512)
            var packets: [Data] = []
            outer: while true {
                let n = Darwin.read(cfd, &buf, buf.count)
                if n <= 0 { break }
                stream.append(contentsOf: buf[0..<n])
                while !stream.isEmpty {
                    let msgType = stream[stream.startIndex]
                    if msgType == 2 { // TYPE_INJECT_TOUCH_EVENT (32 bytes)
                        guard stream.count >= 32 else { break }
                        let pkt = Data(stream.prefix(32))
                        packets.append(pkt)
                        stream.removeFirst(32)
                    } else if msgType == 11 { // TYPE_ROTATE_DEVICE (1-byte end sentinel)
                        stream.removeFirst(1)
                        break outer
                    } else {
                        break outer
                    }
                }
            }
            receivedTouchPackets.withLock { $0 = packets }
            doneSem.signal()
        }

        let session = ScrcpySession(avdName: "AVD_Pinch", serial: "emulator-5630")
        try session.connectToLoopbackServer(port: port, enableAudio: false)

        let p1Down = AndroidDevicePoint(x: 100, y: 300, screenWidth: 720, screenHeight: 1600)
        let p2Down = AndroidDevicePoint(x: 600, y: 1300, screenWidth: 720, screenHeight: 1600)

        // Enqueue an active pinch gesture burst where pointerId 1 `.move` is immediately followed by pointerId 2 `.move`
        XCTAssertTrue(session.sendControl(.injectTouch(action: .down, pointerId: 1, position: p1Down, pressure: 1, actionButton: 1, buttons: 1)))
        XCTAssertTrue(session.sendControl(.injectTouch(action: .down, pointerId: 2, position: p2Down, pressure: 1, actionButton: 0, buttons: 1)))
        for step in 1...8 {
            let p1Move = AndroidDevicePoint(x: Int32(100 + step * 10), y: Int32(300 + step * 10), screenWidth: 720, screenHeight: 1600)
            let p2Move = AndroidDevicePoint(x: Int32(600 - step * 10), y: Int32(1300 - step * 10), screenWidth: 720, screenHeight: 1600)
            XCTAssertTrue(session.sendControl(.injectTouch(action: .move, pointerId: 1, position: p1Move, pressure: 1, actionButton: 0, buttons: 1)))
            XCTAssertTrue(session.sendControl(.injectTouch(action: .move, pointerId: 2, position: p2Move, pressure: 1, actionButton: 0, buttons: 1)))
        }
        XCTAssertTrue(session.sendControl(.rotateDevice))

        let finished = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async {
                cont.resume(returning: doneSem.wait(timeout: .now() + 5) == .success)
            }
        }
        XCTAssertTrue(finished)

        let packets = receivedTouchPackets.withLock { $0 }
        let movePointerIDs: [Int64] = packets.compactMap { pkt in
            guard pkt.count == 32, pkt[1] == ScrcpyTouchAction.move.rawValue else { return nil }
            return Int64(bitPattern: readBigEndianUInt64(pkt, offset: 2))
        }
        XCTAssertTrue(movePointerIDs.contains(1), "Pointer 1 .move must NOT be overwritten by Pointer 2 .move")
        XCTAssertTrue(movePointerIDs.contains(2), "Pointer 2 .move must arrive cleanly alongside Pointer 1 .move")

        session.stopSynchronouslyForTermination()
        XCTAssertEqual(session.currentState, .stopped)
    }
}
