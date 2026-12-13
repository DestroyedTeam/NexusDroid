import AppKit
import CoreGraphics
import Darwin
import Foundation
import Synchronization
import XCTest
@testable import NexusDroidCore

final class PasteInteropTests: XCTestCase {

    // MARK: - Helpers

    private final class RecordingProcessRunner: ProcessRunning, Sendable {
        struct Call: Sendable {
            let executable: String
            let arguments: [String]
            let stdin: Data?
        }

        private let callsBox = Mutex<[Call]>([])
        private let delayNs: UInt64
        private let clipboardPullText: String

        init(delayMs: Int = 0, clipboardPullText: String = "") {
            self.delayNs = UInt64(max(0, delayMs)) * 1_000_000
            self.clipboardPullText = clipboardPullText
        }

        func run(
            executable: String,
            arguments: [String],
            environment: [String: String],
            workingDirectory: URL?,
            stdinData: Data?,
            timeout: TimeInterval
        ) async throws -> ProcessResult {
            callsBox.withLock { $0.append(Call(executable: executable, arguments: arguments, stdin: stdinData)) }
            if delayNs > 0 && arguments.contains("push") {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            if arguments.contains("sh"),
               let stdinData,
               let script = String(data: stdinData, encoding: .utf8),
               script.contains("cmd clipboard get") {
                return ProcessResult(exitCode: 0, stdout: clipboardPullText, stderr: "")
            }
            return ProcessResult(exitCode: 0, stdout: "Success\n", stderr: "")
        }

        var calls: [Call] {
            callsBox.withLock { $0 }
        }
    }

    private func makeShortTempDir(prefix: String = "nd-i") throws -> URL {
        // Keep path short (< 45 bytes) so Unix sun_path (104-byte macOS limit) always fits cleanly
        let shortID = String(UUID().uuidString.prefix(8))
        let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func makeSandboxPaths(root: URL) -> SDKPaths {
        SDKPaths(
            sdkRoot: root.appendingPathComponent("sdk", isDirectory: true),
            avdHome: root.appendingPathComponent("avd", isDirectory: true),
            javaHome: nil,
            hostClashConfigURL: root.appendingPathComponent("clash/config.yaml"),
            stagingAssetsDir: root.appendingPathComponent("staging", isDirectory: true),
            mumuBackupURL: root.appendingPathComponent("mumu.json"),
            appSupportDir: root.appendingPathComponent("app", isDirectory: true)
        )
    }

    // MARK: - 1. Wire Contract & Bounded Redacted Response

    func testWireContractCamelCaseDecodingAndBoundedResponseEncoding() throws {
        // Exact NemessixPaste c516fb09:NexusDroidInterop.kt wire payload (camelCase keys, optional text omitted)
        let rawJSON = """
        {
          "schema": "nexus.paste.interop.v1",
          "requestId": "req-001",
          "sourceApp": "dev.nexus.paste",
          "targetPid": 66531,
          "explicitUserTrigger": true,
          "kind": "text",
          "text": "你好 Nexus Paste 🇰🇷",
          "filePaths": [],
          "apkInstallPolicy": "ask",
          "clearGuestClipboardAfterSec": 0
        }
        """
        let decoded = try JSONDecoder().decode(PasteInteropRequest.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded.schema, "nexus.paste.interop.v1")
        XCTAssertEqual(decoded.requestId, "req-001")
        XCTAssertEqual(decoded.sourceApp, "dev.nexus.paste")
        XCTAssertEqual(decoded.targetPid, 66531)
        XCTAssertTrue(decoded.explicitUserTrigger)
        XCTAssertEqual(decoded.kind, .text)
        XCTAssertEqual(decoded.text, "你好 Nexus Paste 🇰🇷")
        XCTAssertEqual(decoded.filePaths, [])
        XCTAssertEqual(decoded.apkInstallPolicy, .ask)
        XCTAssertEqual(decoded.clearGuestClipboardAfterSec, 0)

        // Response must be single-line JSON + "\n", <= 64 KiB, and redact credentials
        let hugeReason = "https://alice:supersecret99@proxy.example.com/path " + String(repeating: "X", count: 90_000)
        let resp = PasteInteropResponse.fallback(requestId: "req-big", reason: hugeReason)
        let encoded = resp.encodedLineData()
        XCTAssertLessThanOrEqual(encoded.count, PasteInteropResponse.maxResponseBytes)
        XCTAssertEqual(encoded.last, 0x0A)
        let lineText = String(decoding: encoded.dropLast(), as: UTF8.self)
        XCTAssertFalse(lineText.contains("\n"))
        XCTAssertFalse(lineText.contains("supersecret99"))
        let parsedResp = try JSONDecoder().decode(PasteInteropResponse.self, from: Data(lineText.utf8))
        XCTAssertEqual(parsedResp.status, "fallback")
    }

    // MARK: - 2. Real UDS Server Security, 0600 Permissions, getpeereid, Oversized Frame

    func testRealUDSServerPermissionsGetpeereidInvalidSchemaAndOversizedFrame() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        // 2a. Symlinked parent directory MUST be rejected
        let realTarget = root.appendingPathComponent("real", isDirectory: true)
        try fm.createDirectory(at: realTarget, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let symlinkParent = root.appendingPathComponent("symparent")
        try fm.createSymbolicLink(atPath: symlinkParent.path, withDestinationPath: realTarget.path)
        let symServer = InteropBridgeServer(socketURL: symlinkParent.appendingPathComponent("interop.sock")) { _ in
            .fallback(reason: "unreachable")
        }
        XCTAssertThrowsError(try symServer.start(), "Symlinked parent directory must be rejected")

        // 2b. Existing regular file at interop.sock MUST NOT be deleted or overwritten
        let appDir = root.appendingPathComponent("app", isDirectory: true)
        try fm.createDirectory(at: appDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let sockURL = appDir.appendingPathComponent("interop.sock")
        let sentinel = Data("do-not-delete-me".utf8)
        try sentinel.write(to: sockURL)
        let collisionServer = InteropBridgeServer(socketURL: sockURL) { _ in .fallback(reason: "unreachable") }
        XCTAssertThrowsError(try collisionServer.start(), "Regular file at interop.sock must fail closed")
        XCTAssertEqual(try Data(contentsOf: sockURL), sentinel)
        try fm.removeItem(at: sockURL)

        // 2c. Start real server: parent tightened to 0700, socket is S_IFSOCK with 0600
        let server = InteropBridgeServer(socketURL: sockURL, maxFrameBytes: 4096) { req in
            guard req.schema == PasteInteropRequest.expectedSchema else {
                return .fallback(requestId: req.requestId, reason: "Invalid schema")
            }
            return .delivered(requestId: req.requestId, avdName: "AVD_Test")
        }
        try server.start()
        defer { server.stop() }

        var parentSt = stat()
        XCTAssertEqual(lstat(appDir.path, &parentSt), 0)
        XCTAssertEqual(parentSt.st_mode & 0o777, 0o700, "Parent dir must be hardened to 0700")

        var sockSt = stat()
        XCTAssertEqual(lstat(sockURL.path, &sockSt), 0)
        XCTAssertEqual(sockSt.st_mode & S_IFMT, S_IFSOCK, "Socket must be S_IFSOCK")
        XCTAssertEqual(sockSt.st_mode & 0o777, 0o600, "Socket must have strict 0600 permissions")

        // 2d. Valid round-trip over real UDS with SHUT_WR
        let okReq = PasteInteropRequest(
            requestId: "uds-ok-1",
            targetPid: 12345,
            explicitUserTrigger: true,
            kind: .text,
            text: "Hello UDS"
        )
        let okLine = try JSONEncoder().encode(okReq)
        let okReplyData = try XCTUnwrap(PasteInteropUDSClient.send(requestLineData: okLine, to: sockURL))
        let okReply = try JSONDecoder().decode(PasteInteropResponse.self, from: okReplyData)
        XCTAssertEqual(okReply.status, "delivered")
        XCTAssertEqual(okReply.avdName, "AVD_Test")

        // 2e. Invalid schema returns fallback
        let badSchemaReq = PasteInteropRequest(
            schema: "evil.schema.v9",
            requestId: "uds-bad-schema",
            targetPid: 12345,
            explicitUserTrigger: true,
            kind: .text,
            text: "hi"
        )
        let badReplyData = try XCTUnwrap(PasteInteropUDSClient.send(requestLineData: try JSONEncoder().encode(badSchemaReq), to: sockURL))
        let badReply = try JSONDecoder().decode(PasteInteropResponse.self, from: badReplyData)
        XCTAssertEqual(badReply.status, "fallback")

        // 2f. Oversized frame (> maxFrameBytes 4096) rejected cleanly with fallback
        let oversized = Data((String(repeating: "A", count: 6000) + "\n").utf8)
        let overReplyData = try XCTUnwrap(PasteInteropUDSClient.send(requestLineData: oversized, to: sockURL))
        let overReply = try JSONDecoder().decode(PasteInteropResponse.self, from: overReplyData)
        XCTAssertEqual(overReply.status, "fallback")
        XCTAssertTrue(overReply.reason?.contains("limit") == true)

        server.stop()
        var afterStopSt = stat()
        XCTAssertNotEqual(lstat(sockURL.path, &afterStopSt), 0, "stop() must unlink bound socket")

        // 2g. Peer UID mismatch (getpeereid != geteuid()) rejects without invoking handler
        let handlerCalled = Mutex<Bool>(false)
        let mismatchSock = appDir.appendingPathComponent("mismatch.sock")
        let mismatchServer = InteropBridgeServer(
            socketURL: mismatchSock,
            peerUIDProvider: { _ in geteuid() &+ 1 }
        ) { _ in
            handlerCalled.withLock { $0 = true }
            return .delivered(requestId: "nope", avdName: "nope")
        }
        try mismatchServer.start()
        defer { mismatchServer.stop() }
        let mismatchReply = try PasteInteropUDSClient.send(requestLineData: okLine, to: mismatchSock)
        XCTAssertTrue(mismatchReply == nil || mismatchReply?.isEmpty == true, "Mismatched peer UID must be dropped")
        XCTAssertFalse(handlerCalled.withLock { $0 }, "Handler must never run on peer UID mismatch")
    }

    // MARK: - 3. Protected AVD Iron Rule (`Pixel_9_API_36_Daily`)

    func testProtectedAVDBlocksFilePushAndAPKInstallButAllowsSafePlainText() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makeSandboxPaths(root: root)
        let runner = RecordingProcessRunner()
        let adb = ADBController(paths: paths, runner: runner)
        let clipboard = ClipboardSyncEngine(adb: adb, runner: runner)

        let engine = PasteInteropEngine(adb: adb, clipboard: clipboard) { pid in
            guard pid == 4242 else { return nil }
            return PasteInteropTarget(
                avdName: "Pixel_9_API_36_Daily",
                serial: "emulator-5554",
                pid: 4242,
                isProtected: true
            )
        }

        let sampleFile = root.appendingPathComponent("photo.png")
        try Data("PNGDATA".utf8).write(to: sampleFile)
        let sampleAPK = root.appendingPathComponent("app.apk")
        try Data("APKDATA".utf8).write(to: sampleAPK)

        // Protected AVD MUST reject image, files, composite, and APK auto_install with ZERO adb push/install calls
        for (kind, files) in [
            (PasteInteropKind.image, [sampleFile.path]),
            (PasteInteropKind.files, [sampleAPK.path]),
            (PasteInteropKind.composite, [sampleFile.path])
        ] {
            let req = PasteInteropRequest(
                requestId: "prot-\(kind.rawValue)",
                targetPid: 4242,
                explicitUserTrigger: true,
                kind: kind,
                text: kind == .composite ? "caption" : nil,
                filePaths: files,
                apkInstallPolicy: .autoInstall
            )
            let outcome = await engine.deliver(req)
            XCTAssertEqual(outcome.response.status, "fallback", "Protected AVD must reject \(kind.rawValue)")
        }
        XCTAssertFalse(runner.calls.contains { $0.arguments.contains("push") }, "Protected AVD must NEVER execute adb push")
        XCTAssertFalse(runner.calls.contains { $0.arguments.contains("install") }, "Protected AVD must NEVER execute adb install")

        // Protected AVD rejects sensitive credentials even in plain text
        let secretReq = PasteInteropRequest(
            requestId: "prot-secret",
            targetPid: 4242,
            explicitUserTrigger: true,
            kind: .text,
            text: "password=letmein123"
        )
        let secretOutcome = await engine.deliver(secretReq)
        XCTAssertEqual(secretOutcome.response.status, "fallback")

        // Protected AVD allows controlled safe plain text
        let textReq = PasteInteropRequest(
            requestId: "prot-text",
            targetPid: 4242,
            explicitUserTrigger: true,
            kind: .text,
            text: "你好 Protected AVD"
        )
        let textOutcome = await engine.deliver(textReq)
        XCTAssertEqual(textOutcome.response.status, "delivered")
    }

    // MARK: - 4. Path Traversal, Symlink Rejection, Filename Sanitization & APK Policy

    func testSourceFileSecurityRejectsTraversalSymlinkDirectoryAndRespectsAPKPolicy() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let paths = makeSandboxPaths(root: root)
        let runner = RecordingProcessRunner()
        let adb = ADBController(paths: paths, runner: runner)
        let clipboard = ClipboardSyncEngine(adb: adb, runner: runner)

        let engine = PasteInteropEngine(adb: adb, clipboard: clipboard) { pid in
            pid == 5555 ? PasteInteropTarget(avdName: "AVD_Work", serial: "emulator-5556", pid: 5555, isProtected: false) : nil
        }

        // Unmanaged / unknown PID -> fallback
        let unknownRes = await engine.deliver(PasteInteropRequest(
            requestId: "unknown-pid",
            targetPid: 99999,
            explicitUserTrigger: true,
            kind: .text,
            text: "hello"
        ))
        XCTAssertEqual(unknownRes.response.status, "fallback")

        // Path traversal `..` rejected
        let travRes = await engine.deliver(PasteInteropRequest(
            requestId: "trav",
            targetPid: 5555,
            explicitUserTrigger: true,
            kind: .files,
            filePaths: ["/tmp/../etc/passwd"]
        ))
        XCTAssertEqual(travRes.response.status, "fallback")

        // Symlink source rejected (O_NOFOLLOW / lstat)
        let realFile = root.appendingPathComponent("real.txt")
        try Data("hello".utf8).write(to: realFile)
        let symFile = root.appendingPathComponent("link.txt")
        try fm.createSymbolicLink(atPath: symFile.path, withDestinationPath: realFile.path)
        let symRes = await engine.deliver(PasteInteropRequest(
            requestId: "sym",
            targetPid: 5555,
            explicitUserTrigger: true,
            kind: .files,
            filePaths: [symFile.path]
        ))
        XCTAssertEqual(symRes.response.status, "fallback")

        // Directory rejected
        let dirRes = await engine.deliver(PasteInteropRequest(
            requestId: "dir",
            targetPid: 5555,
            explicitUserTrigger: true,
            kind: .files,
            filePaths: [root.path]
        ))
        XCTAssertEqual(dirRes.response.status, "fallback")

        // Sanitized filenames strip dangerous chars & avoid collision overwrites
        let cleanA = PasteInteropValidator.sanitizeRemoteFileName("/a/b/..evil$(id)'name.png", requestId: "req12345", index: 0)
        let cleanB = PasteInteropValidator.sanitizeRemoteFileName("/c/d/..evil$(id)'name.png", requestId: "req12345", index: 1)
        XCTAssertNotEqual(cleanA, cleanB)
        XCTAssertFalse(cleanA.contains(".."))
        XCTAssertFalse(cleanA.contains("/"))
        XCTAssertFalse(cleanA.contains("$"))
        XCTAssertFalse(cleanA.contains("'"))
        XCTAssertTrue(cleanA.hasSuffix(".png"))

        // APK policy: default `ask` pushes APK to Download/NexusPaste and NEVER calls adb install
        let apkFile = root.appendingPathComponent("sample.apk")
        try Data("APK-CONTENT".utf8).write(to: apkFile)
        let askRes = await engine.deliver(PasteInteropRequest(
            requestId: "apk-ask",
            targetPid: 5555,
            explicitUserTrigger: true,
            kind: .files,
            filePaths: [apkFile.path],
            apkInstallPolicy: .ask
        ))
        XCTAssertEqual(askRes.response.status, "delivered")
        XCTAssertEqual(askRes.response.apkPendingPaths?.count, 1)
        XCTAssertTrue(askRes.response.apkPendingPaths?.first?.hasPrefix("/sdcard/Download/NexusPaste/") == true)
        XCTAssertFalse(runner.calls.contains { $0.arguments.contains("install") }, "apkInstallPolicy=ask must NEVER silently install")

        // APK auto_install without explicitUserTrigger MUST be rejected
        let nonExplicitAPK = await engine.deliver(PasteInteropRequest(
            requestId: "apk-auto-blocked",
            targetPid: 5555,
            explicitUserTrigger: false,
            kind: .files,
            filePaths: [apkFile.path],
            apkInstallPolicy: .autoInstall
        ))
        XCTAssertEqual(nonExplicitAPK.response.status, "fallback")
        XCTAssertFalse(runner.calls.contains { $0.arguments.contains("install") })

        // APK auto_install WITH explicitUserTrigger on non-protected AVD queues under async mode (R15-P2-03) and installs under sync mode
        let queuedAPK = await engine.deliver(PasteInteropRequest(
            requestId: "apk-auto-queued",
            targetPid: 5555,
            explicitUserTrigger: true,
            kind: .files,
            filePaths: [apkFile.path],
            apkInstallPolicy: .autoInstall
        ))
        XCTAssertEqual(queuedAPK.response.status, "delivered")
        XCTAssertEqual(queuedAPK.response.queued, true)

        let explicitAPK = await engine.deliver(PasteInteropRequest(
            requestId: "apk-auto-ok",
            targetPid: 5555,
            explicitUserTrigger: true,
            kind: .files,
            filePaths: [apkFile.path],
            apkInstallPolicy: .autoInstall
        ), allowInProcessAsyncQueue: false)
        XCTAssertEqual(explicitAPK.response.status, "delivered")
        XCTAssertNil(explicitAPK.response.apkPendingPaths)
        XCTAssertTrue(runner.calls.contains { $0.arguments.contains("install") })
    }

    // MARK: - 5. All Modalities, Non-Explicit Privacy Gate & < 500ms Queued Large-File ACK

    func testAllModalitiesAndAsyncQueuedLargeZipDeliveryUnder500ms() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makeSandboxPaths(root: root)
        // Simulate 1.2s adb push latency to verify large-file async queue ACKs in < 500ms
        let runner = RecordingProcessRunner(delayMs: 1200)
        let adb = ADBController(paths: paths, runner: runner)
        let clipboard = ClipboardSyncEngine(adb: adb, runner: runner)

        let engine = PasteInteropEngine(
            adb: adb,
            clipboard: clipboard,
            syncSizeThresholdBytes: 1024 // low threshold in unit test to trigger queued path cleanly
        ) { pid in
            pid == 7777 ? PasteInteropTarget(avdName: "AVD_Seoul", serial: "emulator-5558", pid: 7777, isProtected: false) : nil
        }

        // explicitUserTrigger == false MUST pass full ClipboardPrivacyFilter
        let nonExplicitSecret = await engine.deliver(PasteInteropRequest(
            requestId: "priv-block",
            targetPid: 7777,
            explicitUserTrigger: false,
            kind: .text,
            text: ["ghp_", "123456789012345678901234567890"].joined()
        ))
        XCTAssertEqual(nonExplicitSecret.response.status, "fallback")

        // Composite small payload (text + small PNG): synchronous delivered
        let smallImg = root.appendingPathComponent("clip.png")
        try Data(repeating: 0x42, count: 128).write(to: smallImg)
        let compOutcome = await engine.deliver(PasteInteropRequest(
            requestId: "comp-1",
            targetPid: 7777,
            explicitUserTrigger: true,
            kind: .composite,
            text: "图配文 Composite 测试",
            filePaths: [smallImg.path]
        ))
        XCTAssertEqual(compOutcome.response.status, "delivered")
        XCTAssertNil(compOutcome.response.queued)
        XCTAssertTrue(compOutcome.response.deliveredPaths?.first?.hasPrefix("/sdcard/Pictures/NexusPaste/") == true)
        XCTAssertTrue(runner.calls.contains { $0.arguments.joined(separator: " ").contains("MEDIA_SCANNER_SCAN_FILE") })

        // Large .zip (> syncSizeThresholdBytes): returns `queued: true` in < 500ms and finishes in background
        let bigZip = root.appendingPathComponent("archive.zip")
        try Data(repeating: 0x50, count: 4096).write(to: bigZip)
        let doneSem = DispatchSemaphore(value: 0)
        let notifications = Mutex<[PasteInteropNotification]>([])
        engine.setNotificationHandler { note in
            notifications.withLock { $0.append(note) }
            if note.level == .success || note.level == .error {
                doneSem.signal()
            }
        }

        let t0 = ContinuousClock.now
        let queuedOutcome = await engine.deliver(PasteInteropRequest(
            requestId: "zip-big",
            targetPid: 7777,
            explicitUserTrigger: true,
            kind: .files,
            filePaths: [bigZip.path]
        ))
        let elapsed = t0.duration(to: ContinuousClock.now)
        XCTAssertEqual(queuedOutcome.response.status, "delivered")
        XCTAssertEqual(queuedOutcome.response.queued, true)
        XCTAssertTrue(queuedOutcome.response.deliveredPaths?.first?.hasPrefix("/sdcard/Download/NexusPaste/") == true)
        XCTAssertLessThan(elapsed, .milliseconds(500), "Large zip ACK must return < 500ms to stay well under 8s UDS timeout")

        // Wait for background transfer completion notification
        let completed = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: doneSem.wait(timeout: .now() + 5) == .success)
            }
        }
        XCTAssertTrue(completed, "Queued background transfer should emit completion notification")
        let allNotes = notifications.withLock { $0 }
        XCTAssertTrue(allNotes.contains { $0.level == .success && $0.requestId == "zip-big" })

        // Duplicate requestId returns cached delivered response without triggering another background push
        let callsBeforeDup = runner.calls.count
        let dupOutcome = await engine.deliver(PasteInteropRequest(
            requestId: "zip-big",
            targetPid: 7777,
            explicitUserTrigger: true,
            kind: .files,
            filePaths: [bigZip.path]
        ))
        XCTAssertEqual(dupOutcome.response.status, "delivered")
        XCTAssertEqual(dupOutcome.response.queued, true)
        XCTAssertEqual(runner.calls.count, callsBeforeDup, "Duplicate requestId must be deduplicated")

        // Large composite (text + large zip) queues the ENTIRE transaction before any ADB I/O (< 500ms ACK!)
        let compStart = ContinuousClock.now
        let largeCompOutcome = await engine.deliver(PasteInteropRequest(
            requestId: "comp-big",
            targetPid: 7777,
            explicitUserTrigger: true,
            kind: .composite,
            text: "大文件图文复合投递",
            filePaths: [bigZip.path],
            clearGuestClipboardAfterSec: 5
        ), allowInProcessAsyncQueue: false, returnDetachedJobForLargeTransfer: true)
        let compElapsed = compStart.duration(to: ContinuousClock.now)
        XCTAssertEqual(largeCompOutcome.response.status, "delivered")
        XCTAssertEqual(largeCompOutcome.response.queued, true)
        XCTAssertLessThan(compElapsed, .milliseconds(500))
        XCTAssertEqual(largeCompOutcome.detachedJob?.text, "大文件图文复合投递")
        XCTAssertEqual(largeCompOutcome.detachedJob?.clearGuestClipboardAfterSec, 5)

        // CLI direct text delivery with clearGuestClipboardAfterSec > 0 emits a detached clear job so it survives CLI exit
        let clearTextOutcome = await engine.deliver(PasteInteropRequest(
            requestId: "text-clear-cli",
            targetPid: 7777,
            explicitUserTrigger: true,
            kind: .text,
            text: "临时文本",
            clearGuestClipboardAfterSec: 15
        ), allowInProcessAsyncQueue: false, returnDetachedJobForLargeTransfer: true)
        XCTAssertEqual(clearTextOutcome.response.status, "delivered")
        XCTAssertEqual(clearTextOutcome.detachedJob?.files.isEmpty, true)
        XCTAssertEqual(clearTextOutcome.detachedJob?.clearGuestClipboardAfterSec, 15)
    }

    // MARK: - 6. CLI `interop-deliver --pid <emuPid> --stdin-json`

    func testCLIInteropDeliverStdinJSONAndUDSForwarding() throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let appDir = root.appendingPathComponent("app", isDirectory: true)
        let sockURL = appDir.appendingPathComponent("interop.sock")

        let bundleURL = Bundle(for: PasteInteropTests.self).bundleURL
        let cliURL = bundleURL.deletingLastPathComponent().appendingPathComponent("nexus-droid")
        guard FileManager.default.isExecutableFile(atPath: cliURL.path) else {
            XCTFail("Expected nexus-droid executable at \(cliURL.path)")
            return
        }

        func runCLI(_ args: [String], stdin: Data? = nil) throws -> (status: Int32, stdout: String, stderr: String) {
            let p = Process()
            p.executableURL = cliURL
            p.arguments = args
            p.environment = [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                SDKLocator.appSupportEnvironmentKey: appDir.path
            ]
            let outPipe = Pipe()
            let errPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = errPipe
            if let stdin {
                let inPipe = Pipe()
                p.standardInput = inPipe
                try p.run()
                inPipe.fileHandleForWriting.write(stdin)
                try? inPipe.fileHandleForWriting.close()
            } else {
                p.standardInput = FileHandle.nullDevice
                try p.run()
            }
            p.waitUntilExit()
            let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (p.terminationStatus, out, err)
        }

        // Missing --stdin-json -> exit 2 usage error
        let usageRes = try runCLI(["interop-deliver", "--pid", "12345"])
        XCTAssertEqual(usageRes.status, 2)

        // Direct fallback when UDS absent & targetPid unmanaged -> clean single-line JSON fallback
        let req = PasteInteropRequest(
            requestId: "cli-1",
            targetPid: 987654,
            explicitUserTrigger: true,
            kind: .text,
            text: "CLI fallback test"
        )
        let reqData = try JSONEncoder().encode(req)
        let directRes = try runCLI(["interop-deliver", "--pid", "987654", "--stdin-json"], stdin: reqData)
        XCTAssertEqual(directRes.status, 0, "stderr: \(directRes.stderr)")
        let directDecoded = try JSONDecoder().decode(PasteInteropResponse.self, from: Data(directRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        XCTAssertEqual(directDecoded.status, "fallback")

        // PID mismatch -> fallback
        let mismatchRes = try runCLI(["interop-deliver", "--pid", "111", "--stdin-json"], stdin: reqData)
        XCTAssertEqual(mismatchRes.status, 0)
        let mismatchDecoded = try JSONDecoder().decode(PasteInteropResponse.self, from: Data(mismatchRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        XCTAssertEqual(mismatchDecoded.status, "fallback")

        // When live UDS server is listening, CLI forwards cleanly and returns delivered JSON
        let server = InteropBridgeServer(socketURL: sockURL) { incoming in
            .delivered(requestId: incoming.requestId, avdName: "AVD_CLI_Forward")
        }
        try server.start()
        defer { server.stop() }

        let fwdRes = try runCLI(["interop-deliver", "--pid", "987654", "--stdin-json"], stdin: reqData)
        XCTAssertEqual(fwdRes.status, 0, "stderr: \(fwdRes.stderr)")
        let fwdDecoded = try JSONDecoder().decode(PasteInteropResponse.self, from: Data(fwdRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        XCTAssertEqual(fwdDecoded.status, "delivered")
        XCTAssertEqual(fwdDecoded.avdName, "AVD_CLI_Forward")
    }

    // MARK: - 7. Bidirectional `dev.nexus.droid.origin` (`<= 4096 B`) & Loop Prevention

    func testBidirectionalPasteboardOriginTagAndLoopPrevention() async throws {
        // Oversized avdName still encodes strictly <= 4096 bytes with valid JSON
        let hugeOrigin = NexusDroidClipboardOrigin(
            avdName: String(repeating: "A", count: 10_000),
            kind: "text",
            serial: "emulator-5554"
        )
        let hugeEncoded = hugeOrigin.encodedJSONData()
        XCTAssertLessThanOrEqual(hugeEncoded.count, NexusDroidClipboardOrigin.maxEncodedBytes)
        let decodedHuge = try JSONDecoder().decode(NexusDroidClipboardOrigin.self, from: hugeEncoded)
        XCTAssertEqual(decodedHuge.kind, "text")

        // syncAndroidToMacOnce writes BOTH text AND `dev.nexus.droid.origin` to isolated named pasteboard
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makeSandboxPaths(root: root)
        let runner = RecordingProcessRunner(clipboardPullText: "Android 复制文本 🚀")
        let adb = ADBController(paths: paths, runner: runner)
        let engine = ClipboardSyncEngine(adb: adb, runner: runner)
        let pbName = "dev.nexus.droid.test.\(UUID().uuidString)"

        let synced = try await engine.syncAndroidToMacOnce(
            serial: "emulator-5554",
            avdName: "AVD_KR_Seoul",
            pasteboardName: pbName
        )
        XCTAssertTrue(synced)

        let (pbText, originData, bgRead) = await MainActor.run { () -> (String?, Data?, String?) in
            let pb = NSPasteboard(name: NSPasteboard.Name(pbName))
            let txt = pb.string(forType: .string)
            let orig = pb.data(forType: NSPasteboard.PasteboardType(ClipboardPrivacyFilter.nexusDroidOriginType))
            let bg = ClipboardPrivacyFilter.readSafeMacPasteboardText(pb, backgroundSync: true)
            return (txt, orig, bg)
        }
        XCTAssertEqual(pbText, "Android 复制文本 🚀")
        let unwrappedOrigin = try XCTUnwrap(originData, "Expected dev.nexus.droid.origin metadata on pasteboard")
        XCTAssertLessThanOrEqual(unwrappedOrigin.count, 4096)
        let parsedOrigin = try JSONDecoder().decode(NexusDroidClipboardOrigin.self, from: unwrappedOrigin)
        XCTAssertEqual(parsedOrigin.avdName, "AVD_KR_Seoul")
        XCTAssertEqual(parsedOrigin.kind, "text")
        XCTAssertEqual(parsedOrigin.serial, "emulator-5554")
        XCTAssertNil(bgRead, "Background Mac->Android polling must ignore dev.nexus.droid.origin to prevent echo loops")

        // Background polling ignores Nexus Paste origins; explicit paste allows non-sensitive Nexus Paste items;
        // ConcealedType / password managers / credential regexes remain hard-blocked in ALL modes!
        XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(
            types: ["public.utf8-plain-text", "dev.nexus.paste.origin"],
            text: "Hello from NemessixPaste",
            backgroundSync: true
        ))
        XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(
            types: ["public.utf8-plain-text", "com.destroyedteam.nemessixpaste"],
            text: "Hello from NemessixPaste",
            backgroundSync: true
        ))
        XCTAssertTrue(ClipboardPrivacyFilter.isAllowed(
            types: ["public.utf8-plain-text", "dev.nexus.paste.origin", "org.nspasteboard.TransientType"],
            text: "Hello from NemessixPaste",
            backgroundSync: false
        ))
        XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(
            types: ["public.utf8-plain-text", "dev.nexus.paste.origin", "org.nspasteboard.ConcealedType"],
            text: "Hello from NemessixPaste",
            backgroundSync: false
        ))
        XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(
            types: ["public.utf8-plain-text", "dev.nexus.paste.origin", "com.agilebits.onepassword"],
            text: "Hello from NemessixPaste",
            backgroundSync: false
        ))
        XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(
            types: ["public.utf8-plain-text", "dev.nexus.paste.origin"],
            text: "password=supersecret",
            backgroundSync: false
        ))
    }

    // MARK: - 8. `MacShortcutMatcher` Strictly Passes Through `Ctrl+V` (NemessixPaste Fallback)

    func testMacShortcutMatcherPassesCtrlVAndChordsThrough() {
        // Pure Command + C/V/X/A/Z matched
        XCTAssertEqual(MacShortcutMatcher.match(type: .keyDown, flags: .maskCommand, keyCode: MacShortcutMatcher.keyCodeC), .copy)
        XCTAssertEqual(MacShortcutMatcher.match(type: .keyDown, flags: .maskCommand, keyCode: MacShortcutMatcher.keyCodeV), .paste)
        XCTAssertEqual(MacShortcutMatcher.match(type: .keyDown, flags: .maskCommand, keyCode: MacShortcutMatcher.keyCodeX), .cut)
        XCTAssertEqual(MacShortcutMatcher.match(type: .keyDown, flags: .maskCommand, keyCode: MacShortcutMatcher.keyCodeA), .selectAll)
        XCTAssertEqual(MacShortcutMatcher.match(type: .keyDown, flags: .maskCommand, keyCode: MacShortcutMatcher.keyCodeZ), .undo)

        // Ctrl+V (NemessixPaste fallback paste) MUST pass through untouched!
        XCTAssertNil(MacShortcutMatcher.match(type: .keyDown, flags: .maskControl, keyCode: MacShortcutMatcher.keyCodeV))
        // Chords & non-editing shortcuts MUST pass through untouched!
        XCTAssertNil(MacShortcutMatcher.match(type: .keyDown, flags: [.maskCommand, .maskControl], keyCode: MacShortcutMatcher.keyCodeV))
        XCTAssertNil(MacShortcutMatcher.match(type: .keyDown, flags: [.maskCommand, .maskShift], keyCode: MacShortcutMatcher.keyCodeV))
        XCTAssertNil(MacShortcutMatcher.match(type: .keyDown, flags: [.maskCommand, .maskAlternate], keyCode: MacShortcutMatcher.keyCodeV))
        XCTAssertNil(MacShortcutMatcher.match(type: .keyDown, flags: .maskCommand, keyCode: 12)) // Cmd+Q
        XCTAssertNil(MacShortcutMatcher.match(type: .keyDown, flags: .maskCommand, keyCode: 13)) // Cmd+W
        XCTAssertNil(MacShortcutMatcher.match(type: .keyUp, flags: .maskCommand, keyCode: MacShortcutMatcher.keyCodeV))
    }

    // MARK: - 9. R15 Regression Matrix (P1-01..P1-05, P2-01..P2-07, P3-01..P3-03)

    func testR15P101RunJobRejectsUnsafeFilesWithoutDeletingAndBlocksProtectedAVD() throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let appDir = root.appendingPathComponent("app", isDirectory: true)
        let tmpDir = appDir.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let bundleURL = Bundle(for: PasteInteropTests.self).bundleURL
        let cliURL = bundleURL.deletingLastPathComponent().appendingPathComponent("nexus-droid")
        guard fm.isExecutableFile(atPath: cliURL.path) else {
            XCTFail("Expected nexus-droid CLI at \(cliURL.path)")
            return
        }

        func runJob(_ path: String) throws -> Int32 {
            let p = Process()
            p.executableURL = cliURL
            p.arguments = ["interop-deliver", "--run-job", path]
            p.environment = [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                SDKLocator.appSupportEnvironmentKey: appDir.path
            ]
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        }

        // 1) File outside appSupport/tmp -> MUST fail AND MUST NOT be deleted!
        let outsideFile = root.appendingPathComponent("important-user-file.txt")
        let sentinel = Data("keep-me".utf8)
        try sentinel.write(to: outsideFile)
        XCTAssertNotEqual(try runJob(outsideFile.path), 0)
        XCTAssertEqual(try Data(contentsOf: outsideFile), sentinel, "Rejected outside file must NEVER be deleted")

        // 2) World-readable 0644 file inside tmp -> MUST fail AND MUST NOT be deleted!
        let looseJob = tmpDir.appendingPathComponent("interop-job-loose.json")
        try sentinel.write(to: looseJob)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: looseJob.path)
        XCTAssertNotEqual(try runJob(looseJob.path), 0)
        XCTAssertEqual(try Data(contentsOf: looseJob), sentinel, "Rejected 0644 file must NEVER be deleted")

        // 3) Symlink inside tmp -> MUST fail AND neither symlink nor target deleted!
        let symJob = tmpDir.appendingPathComponent("interop-job-sym.json")
        try fm.createSymbolicLink(atPath: symJob.path, withDestinationPath: outsideFile.path)
        XCTAssertNotEqual(try runJob(symJob.path), 0)
        XCTAssertEqual(try Data(contentsOf: outsideFile), sentinel)
        var symSt = stat()
        XCTAssertEqual(lstat(symJob.path, &symSt), 0, "Rejected symlink must NEVER be unlinked")

        // 4) Valid 0600 job targeting protected AVD (Pixel_9_API_36_Daily) -> fails V2 gate AND job file unlinked before execution
        let sampleFile = root.appendingPathComponent("doc.txt")
        try Data("hello".utf8).write(to: sampleFile)
        let protJob = PasteInteropBackgroundJob(
            requestId: "r15-prot-job",
            avdName: "Pixel_9_API_36_Daily",
            serial: "emulator-5554",
            files: [
                ValidatedInteropFile(
                    localPath: sampleFile.path,
                    remoteDirectory: PasteInteropValidator.downloadsRemoteDir,
                    remoteFileName: "r15_0_doc.txt",
                    remotePath: "\(PasteInteropValidator.downloadsRemoteDir)/r15_0_doc.txt",
                    sizeBytes: 5,
                    category: .genericFile
                )
            ],
            autoInstallAPKs: false
        )
        let protJobURL = tmpDir.appendingPathComponent("interop-job-prot.json")
        try JSONEncoder().encode(protJob).write(to: protJobURL)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: protJobURL.path)
        XCTAssertNotEqual(try runJob(protJobURL.path), 0, "Protected AVD job must be blocked by V2 gate")
        XCTAssertFalse(fm.fileExists(atPath: protJobURL.path), "Verified job file should be unlinked before execution")
    }

    func testR15P102StartSyncDoesNotOverwriteInteropTextWithStaleMacClipboard() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makeSandboxPaths(root: root)
        let runner = RecordingProcessRunner()
        let adb = ADBController(paths: paths, runner: runner)
        let clipboard = ClipboardSyncEngine(adb: adb, runner: runner)
        let pbName = "dev.nexus.droid.r15p102.\(UUID().uuidString)"

        // Populate Mac pasteboard with M_old and run one normal Mac->Android sync tick
        await MainActor.run {
            let pb = NSPasteboard(name: NSPasteboard.Name(pbName))
            pb.clearContents()
            pb.setString("M_old_mac_text", forType: .string)
        }
        let firstPush = try await clipboard.syncMacToAndroidOnce(serial: "emulator-5554", pasteboardName: pbName)
        XCTAssertTrue(firstPush)

        // NemessixPaste UDS delivers NEW_INTEROP_TEXT directly to Android without altering Mac pasteboard (still M_old)
        try await clipboard.writeTextForInterop(serial: "emulator-5554", text: "NEW_INTEROP_TEXT", bypassPrivacyFilter: true)
        let callsAfterInterop = runner.calls.count

        // Next startSync tick MUST NOT overwrite Android with stale M_old_mac_text!
        let secondPush = try await clipboard.syncMacToAndroidOnce(serial: "emulator-5554", pasteboardName: pbName)
        XCTAssertFalse(secondPush, "startSync must NOT re-push stale Mac clipboard after writeTextForInterop")
        XCTAssertEqual(runner.calls.count, callsAfterInterop)
    }

    func testR15P103PIDResolutionAndFailClosedRunningAVDProtection() throws {
        // Command-line parser covers -avd, -avd=, @avdName, and *.avd/userdata-qemu.img
        XCTAssertEqual(AVDManager.parseAVDName(fromCommandLine: "/sdk/emulator -avd Pixel_Work -no-boot-anim"), "Pixel_Work")
        XCTAssertEqual(AVDManager.parseAVDName(fromCommandLine: "/sdk/emulator -avd=Pixel_Eq"), "Pixel_Eq")
        XCTAssertEqual(AVDManager.parseAVDName(fromCommandLine: "/sdk/emulator @AVD_KR_Seoul"), "AVD_KR_Seoul")
        XCTAssertEqual(AVDManager.parseAVDName(fromCommandLine: "/sdk/qemu-system-aarch64 -drive file=/Users/u/.android/avd/AVD_UK.avd/userdata-qemu.img"), "AVD_UK")

        // O(1) pid_<pid>.ini direct reader
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let runningDir = root.appendingPathComponent("running", isDirectory: true)
        try FileManager.default.createDirectory(at: runningDir, withIntermediateDirectories: true)
        let pidINI = runningDir.appendingPathComponent("pid_42424.ini")
        try "port.serial=5558\navd.name=AVD_Fast_Lookup\ngrpc.port=8556\n".write(to: pidINI, atomically: true, encoding: .utf8)
        let fast = AVDManager.readRunningPIDINI(forPID: 42424, searchDirs: [runningDir])
        XCTAssertEqual(fast?.avdName, "AVD_Fast_Lookup")
        XCTAssertEqual(fast?.serial, "emulator-5558")

        // Fail-closed protection for running external AVD outside default avdHome
        let paths = makeSandboxPaths(root: root)
        let store = MetadataStore(baseDirectory: paths.appSupportDir, avdHome: paths.avdHome)
        XCTAssertTrue(store.isProtectedRunningAVD("External_Custom_Home_AVD", avdHome: paths.avdHome))
        var managedMeta = InstanceMetadata(avdName: "Managed_AVD")
        managedMeta.managedByNexusDroid = true
        try store.save(managedMeta)
        XCTAssertFalse(store.isProtectedRunningAVD("Managed_AVD", avdHome: paths.avdHome))
    }

    func testR15P104FDStagingIsolatesSourceDeletionAndP105MediaScannerPercentEncoding() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let paths = makeSandboxPaths(root: root)
        let stageDir = paths.appSupportDir.appendingPathComponent("tmp/interop-stage", isDirectory: true)

        // Filename with spaces, #, %, Unicode RLO (U+202E), and CJK
        let weirdName = "Screenshot 2026 #1 %50 \u{202E}截图.png"
        let srcURL = root.appendingPathComponent(weirdName)
        try Data("STAGED-PNG-BYTES".utf8).write(to: srcURL)

        let (validated, _) = try PasteInteropValidator.validateSourceFiles(
            [srcURL.path],
            requestId: "r15-stage",
            kind: .image,
            stagingDirectory: stageDir
        )
        let item = try XCTUnwrap(validated.first)
        let stagedPath = try XCTUnwrap(item.stagedPath)
        XCTAssertTrue(fm.fileExists(atPath: stagedPath))
        XCTAssertFalse(item.remoteFileName.contains("#"))
        XCTAssertFalse(item.remoteFileName.contains("%"))
        XCTAssertFalse(item.remoteFileName.contains("\u{202E}"))

        // Verify MediaScanner URI percent-encodes spaces & non-ASCII cleanly
        let uri = PasteInteropValidator.mediaScannerFileURI(forRemotePath: item.remotePath)
        XCTAssertTrue(uri.hasPrefix("file:///sdcard/Pictures/NexusPaste/"))
        XCTAssertFalse(uri.contains(" "), "MediaScanner URI must percent-encode spaces: \(uri)")
        XCTAssertTrue(uri.contains("%20"), "Expected %20 in URI: \(uri)")

        // Delete original source BEFORE executing transfer: staged 0600 copy still pushes intact and cleans up afterward!
        try fm.removeItem(at: srcURL)
        let runner = RecordingProcessRunner()
        let adb = ADBController(paths: paths, runner: runner)
        let clipboard = ClipboardSyncEngine(adb: adb, runner: runner)
        let engine = PasteInteropEngine(adb: adb, clipboard: clipboard, stagingDirectory: stageDir) { _ in nil }
        let job = PasteInteropBackgroundJob(
            requestId: "r15-stage",
            avdName: "AVD_Work",
            serial: "emulator-5554",
            files: [item],
            autoInstallAPKs: false
        )
        _ = try await engine.executeFileTransferJob(job)
        XCTAssertTrue(runner.calls.contains { $0.arguments.contains("push") && $0.arguments.contains(stagedPath) })
        XCTAssertTrue(runner.calls.contains { $0.arguments.joined(separator: " ").contains("%20") })
        XCTAssertFalse(fm.fileExists(atPath: stagedPath), "Staged file must be cleaned up in defer after transfer")
    }

    func testR15P201MultiLineJSONUDSForwardAndAmbiguousNoDoubleExec() throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let appDir = root.appendingPathComponent("app", isDirectory: true)
        let sockURL = appDir.appendingPathComponent("interop.sock")

        let bundleURL = Bundle(for: PasteInteropTests.self).bundleURL
        let cliURL = bundleURL.deletingLastPathComponent().appendingPathComponent("nexus-droid")
        guard FileManager.default.isExecutableFile(atPath: cliURL.path) else {
            XCTFail("Expected nexus-droid CLI at \(cliURL.path)")
            return
        }

        // 1) Pretty-printed multi-line JSON forwarded cleanly via compact single-line re-encode to UDS server
        let server = InteropBridgeServer(socketURL: sockURL) { req in
            .delivered(requestId: req.requestId, avdName: "AVD_MultiLine")
        }
        try server.start()

        let prettyJSON = """
        {
          "schema": "nexus.paste.interop.v1",
          "requestId": "multiline-1",
          "sourceApp": "dev.nexus.paste",
          "targetPid": 77777,
          "explicitUserTrigger": true,
          "kind": "text",
          "text": "多行 JSON 测试",
          "filePaths": []
        }
        """
        let p = Process()
        p.executableURL = cliURL
        p.arguments = ["interop-deliver", "--pid", "77777", "--stdin-json"]
        p.environment = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            SDKLocator.appSupportEnvironmentKey: appDir.path
        ]
        let outPipe = Pipe()
        let inPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = Pipe()
        p.standardInput = inPipe
        try p.run()
        inPipe.fileHandleForWriting.write(Data(prettyJSON.utf8))
        try? inPipe.fileHandleForWriting.close()
        p.waitUntilExit()
        let outStr = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let resp = try JSONDecoder().decode(PasteInteropResponse.self, from: Data(outStr.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        XCTAssertEqual(resp.status, "delivered")
        XCTAssertEqual(resp.avdName, "AVD_MultiLine")
        server.stop()

        // 2) Server accepts & closes immediately without reply -> sendDetailed returns .ambiguous (NOT .unavailable)
        let silentSock = appDir.appendingPathComponent("silent.sock")
        let silentServer = InteropBridgeServer(socketURL: silentSock, peerUIDProvider: { _ in geteuid() &+ 1 }) { _ in
            .delivered(requestId: "x", avdName: "x")
        }
        try silentServer.start()
        defer { silentServer.stop() }
        let sendRes = try PasteInteropUDSClient.sendDetailed(
            requestLineData: Data("{\"schema\":\"nexus.paste.interop.v1\"}\n".utf8),
            to: silentSock
        )
        if case .ambiguous = sendRes {
            // Expected: never falls back to duplicate direct CLI execution
        } else {
            XCTFail("Expected .ambiguous on silent close after submission, got: \(sendRes)")
        }
    }

    func testR15P205AndP207ClearHashCheckAPKAliasesMultiAPKAndUTF8OriginCap() async throws {
        // APK policy aliases: "never" -> .pushOnly, "install" -> .autoInstall
        let neverPolicy = try JSONDecoder().decode(PasteInteropAPKPolicy.self, from: Data("\"never\"".utf8))
        let installPolicy = try JSONDecoder().decode(PasteInteropAPKPolicy.self, from: Data("\"install\"".utf8))
        XCTAssertEqual(neverPolicy, .pushOnly)
        XCTAssertEqual(installPolicy, .autoInstall)

        // Multi-byte UTF-8 CJK avdName in dev.nexus.droid.origin stays strictly <= 4096 bytes
        let cjkOrigin = NexusDroidClipboardOrigin(
            avdName: String(repeating: "中文测试模拟器", count: 2000),
            kind: "text",
            serial: "emulator-5554"
        )
        let cjkData = cjkOrigin.encodedJSONData()
        XCTAssertLessThanOrEqual(cjkData.count, 4096)
        _ = try JSONDecoder().decode(NexusDroidClipboardOrigin.self, from: cjkData)

        // SecretRedactor possessive quantifier redacts >1000-char URL password in linear time without 512B truncation
        let longPass = String(repeating: "s", count: 1200)
        let redacted = SecretRedactor.redact("Failed: https://alice:\(longPass)@proxy.example.com/p " + String(repeating: "X", count: 50_000))
        XCTAssertFalse(redacted.contains(longPass))
        XCTAssertTrue(redacted.contains("https://<REDACTED>:<REDACTED>@proxy.example.com/p"))

        // Multi-APK installs individually (not install-multiple) and .xapk is NEVER auto-installed
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let apk1 = root.appendingPathComponent("one.apk")
        let apk2 = root.appendingPathComponent("two.apk")
        let xapk = root.appendingPathComponent("bundle.xapk")
        try Data("A1".utf8).write(to: apk1)
        try Data("A2".utf8).write(to: apk2)
        try Data("XA".utf8).write(to: xapk)

        let paths = makeSandboxPaths(root: root)
        // Simulate Android clipboard already changed to "NEWER_USER_COPY" so hash-checked clear MUST NOT clobber it!
        let runner = RecordingProcessRunner(clipboardPullText: "NEWER_USER_COPY")
        let adb = ADBController(paths: paths, runner: runner)
        let clipboard = ClipboardSyncEngine(adb: adb, runner: runner)
        let engine = PasteInteropEngine(adb: adb, clipboard: clipboard) { pid in
            pid == 8888 ? PasteInteropTarget(avdName: "AVD_MultiAPK", serial: "emulator-5554", pid: 8888, isProtected: false) : nil
        }

        let (files, _) = try PasteInteropValidator.validateSourceFiles(
            [apk1.path, apk2.path, xapk.path],
            requestId: "multi-apk",
            kind: .files
        )
        let job = PasteInteropBackgroundJob(
            requestId: "multi-apk",
            avdName: "AVD_MultiAPK",
            serial: "emulator-5554",
            text: "ORIGINAL_TEMP_TEXT",
            explicitUserTrigger: true,
            files: files,
            autoInstallAPKs: true,
            clearGuestClipboardAfterSec: 1,
            expectedClearTextSHA256: PasteInteropValidator.sha256Hex(of: "ORIGINAL_TEMP_TEXT")
        )
        let (_, pending) = try await engine.executeFileTransferJob(job, performClearSynchronously: true)
        XCTAssertEqual(pending.count, 1, ".xapk must remain pending and never auto-installed")
        let installCalls = runner.calls.filter { $0.arguments.contains("install") }
        XCTAssertEqual(installCalls.count, 2, "Two standalone APKs must be installed individually, not via install-multiple")
        XCTAssertFalse(runner.calls.contains { $0.arguments.contains("install-multiple") })

        // Verify delayed clear did NOT overwrite "NEWER_USER_COPY" with empty string
        let emptyClearWrites = runner.calls.filter { call in
            guard call.arguments.contains("sh"),
                  let stdin = call.stdin,
                  let script = String(data: stdin, encoding: .utf8) else { return false }
            return script.contains("printf '%s' '' | base64 -d")
        }
        XCTAssertTrue(emptyClearWrites.isEmpty, "Hash-checked clear must NOT clobber newer Android clipboard text")
    }

    // MARK: - 10. R16 Regression Tests (P1-01, P2-01, P2-03, P2-04)

    func testR16P203Long80ChineseCharFilenameStagingAndSanitization() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let paths = makeSandboxPaths(root: root)
        let stageDir = paths.appSupportDir.appendingPathComponent("tmp/interop-stage", isDirectory: true)

        // 80 Chinese characters = 240 UTF-8 bytes + ".png" / ".apk" -> fits APFS 255B max cleanly after staging & sanitization!
        let stem80 = String(repeating: "测", count: 80)
        let pngURL = root.appendingPathComponent("\(stem80).png")
        let apkURL = root.appendingPathComponent("\(stem80).apk")
        try Data("PNG-80-CJK".utf8).write(to: pngURL)
        try Data("APK-80-CJK".utf8).write(to: apkURL)

        let (files, _) = try PasteInteropValidator.validateSourceFiles(
            [pngURL.path, apkURL.path],
            requestId: "r16-cjk80",
            kind: .files,
            stagingDirectory: stageDir
        )
        XCTAssertEqual(files.count, 2)
        for item in files {
            XCTAssertLessThanOrEqual(item.remoteFileName.utf8.count, 200, "Sanitized remote filename must stay well under APFS 255B limit")
            let staged = try XCTUnwrap(item.stagedPath)
            let stagedName = URL(fileURLWithPath: staged).lastPathComponent
            XCTAssertLessThanOrEqual(stagedName.utf8.count, 64, "Staging filename must be compact ASCII <= 64B")
            XCTAssertTrue(fm.fileExists(atPath: staged))
        }
        XCTAssertTrue(try XCTUnwrap(files[0].stagedPath).hasSuffix(".png"))
        XCTAssertTrue(try XCTUnwrap(files[1].stagedPath).hasSuffix(".apk"))

        // R16-P1-01: public cleanupStagedFiles removes staged copies cleanly
        PasteInteropEngine.cleanupStagedFiles(files, stagingDirectory: stageDir)
        for item in files {
            XCTAssertFalse(fm.fileExists(atPath: try XCTUnwrap(item.stagedPath)))
        }
    }

    func testR16P101AndP201AndP204CleanupInFlightDedupAndUnconditionalJobVerifier() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makeSandboxPaths(root: root)

        // R16-P2-01: Concurrent identical requestId calls execute deliverCore exactly ONCE
        let resolveCount = Mutex<Int>(0)
        let runner = RecordingProcessRunner(delayMs: 50)
        let adb = ADBController(paths: paths, runner: runner)
        let clipboard = ClipboardSyncEngine(adb: adb, runner: runner)
        let verifierInvocations = Mutex<Int>(0)

        let engine = PasteInteropEngine(
            adb: adb,
            clipboard: clipboard,
            targetResolver: { pid in
                guard pid == 9001 else { return nil }
                resolveCount.withLock { $0 += 1 }
                try? await Task.sleep(for: .milliseconds(80))
                return PasteInteropTarget(avdName: "AVD_Dedup", serial: "emulator-5554", pid: 9001, isProtected: false)
            },
            jobVerifier: { job in
                verifierInvocations.withLock { $0 += 1 }
                if job.serial != "emulator-5554" {
                    throw NexusDroidError.verificationFailed("serial mismatch")
                }
            }
        )

        let req = PasteInteropRequest(
            requestId: "concurrent-dedup-id",
            targetPid: 9001,
            explicitUserTrigger: true,
            kind: .text,
            text: "并发去重测试"
        )
        async let r1 = engine.deliver(req)
        async let r2 = engine.deliver(req)
        async let r3 = engine.deliver(req)
        let results = await [r1, r2, r3]
        XCTAssertTrue(results.allSatisfy { $0.response.status == "delivered" })
        XCTAssertEqual(resolveCount.withLock { $0 }, 1, "Concurrent identical requestId must deduplicate atomically under a single lock")

        // R16-P2-04: executeFileTransferJob unconditionally calls jobVerifier even on text-only/clear-only jobs
        let textOnlyJob = PasteInteropBackgroundJob(
            requestId: "r16-verify-text-only",
            avdName: "AVD_Dedup",
            serial: "emulator-WRONG",
            text: "hello",
            explicitUserTrigger: true,
            files: [],
            autoInstallAPKs: false
        )
        do {
            _ = try await engine.executeFileTransferJob(textOnlyJob)
            XCTFail("Expected unconditional jobVerifier to reject mismatched serial on text-only job")
        } catch {
            XCTAssertGreaterThanOrEqual(verifierInvocations.withLock { $0 }, 1)
        }
    }
}
