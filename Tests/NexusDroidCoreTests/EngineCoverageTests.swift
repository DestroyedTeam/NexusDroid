import CryptoKit
import Foundation
import XCTest
@testable import NexusDroidCore

// This mock intentionally models the ProcessRunning boundary rather than shelling out.
// It is lock-backed because the engines make concurrent async calls during boot/pipeline work.
final class MockProcessRunner: ProcessRunning, @unchecked Sendable {
    struct Invocation: Sendable, Equatable {
        let executable: String
        let arguments: [String]
        let stdin: Data?
    }

    struct Rule: Sendable {
        let executableContains: String?
        let argumentContains: String?
        let result: ProcessResult
    }

    private let lock = NSLock()
    private var rules: [Rule]
    private var recorded: [Invocation] = []
    var defaultResult: ProcessResult
    var createAVDDirectories = false
    var ramdiskPatchURL: URL?
    var ramdiskPatchData = Data("patched-ramdisk".utf8)
    var simulatedRunningSerial: String?
    var simulatedRunningAVDName: String?
    var dynamicHandler: (@Sendable (String, [String], Data?) -> ProcessResult?)?

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    init(defaultResult: ProcessResult = ProcessResult(exitCode: 0, stdout: "", stderr: "", stdoutData: Data()), rules: [Rule] = []) {
        self.defaultResult = defaultResult
        self.rules = rules
    }

    func addRule(executableContains: String? = nil, argumentContains: String? = nil, result: ProcessResult) {
        withLock { rules.append(Rule(executableContains: executableContains, argumentContains: argumentContains, result: result)) }
    }

    var invocations: [Invocation] {
        withLock { recorded }
    }

    func matchingInvocations(_ fragment: String) -> [Invocation] {
        invocations.filter { ($0.executable + " " + $0.arguments.joined(separator: " ")).contains(fragment) }
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL?,
        stdinData: Data?,
        timeout: TimeInterval
    ) async throws -> ProcessResult {
        let (matched, fallback, handler) = withLock { () -> (ProcessResult?, ProcessResult, (@Sendable (String, [String], Data?) -> ProcessResult?)?) in
            recorded.append(Invocation(executable: executable, arguments: arguments, stdin: stdinData))
            let command = arguments.joined(separator: " ")
            let matched = rules.first { rule in
                (rule.executableContains == nil || executable.contains(rule.executableContains!))
                    && (rule.argumentContains == nil || command.contains(rule.argumentContains!))
            }?.result
            return (matched, defaultResult, dynamicHandler)
        }
        if let custom = handler?(executable, arguments, stdinData) {
            return custom
        }

        if executable.contains("adb"), arguments == ["devices"], let serial = simulatedRunningSerial {
            return ProcessResult(exitCode: 0, stdout: "List of devices attached\n\(serial)\tdevice\n", stderr: "")
        }
        if executable.contains("adb"), arguments.contains("emu"), arguments.contains("kill") {
            simulatedRunningSerial = nil
            simulatedRunningAVDName = nil
        }
        if executable.contains("adb"), arguments.contains("emu"), arguments.contains("name"), let simulatedRunningAVDName {
            return ProcessResult(exitCode: 0, stdout: "\(simulatedRunningAVDName)\nOK\n", stderr: "")
        }
        if createAVDDirectories, executable.contains("avdmanager"), arguments.contains("create"),
           let nameIndex = arguments.firstIndex(of: "--name"), nameIndex + 1 < arguments.count,
           let avdHome = environment["ANDROID_AVD_HOME"] {
            let name = arguments[nameIndex + 1]
            let dir = URL(fileURLWithPath: avdHome).appendingPathComponent("\(name).avd", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let config = AVDConfigINI().applying(HardwareSpec()).data()
            try? config.write(to: dir.appendingPathComponent("config.ini"))
            try? "path=\(dir.path)\npath.rel=avd/\(name).avd\n".data(using: .utf8)?.write(to: URL(fileURLWithPath: avdHome).appendingPathComponent("\(name).ini"))
        }
        if executable.contains("rootAVD.sh"), let ramdiskPatchURL {
            try? ramdiskPatchData.write(to: ramdiskPatchURL, options: .atomic)
        }
        return matched ?? fallback
    }
}

final class EngineCoverageTests: XCTestCase {
    private func temp(_ label: String = "nexus-tests") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func paths(root: URL) -> SDKPaths {
        SDKPaths(
            sdkRoot: root.appendingPathComponent("sdk", isDirectory: true),
            avdHome: root.appendingPathComponent("avd", isDirectory: true),
            javaHome: root.appendingPathComponent("jbr", isDirectory: true),
            hostClashConfigURL: root.appendingPathComponent("host.yaml"),
            stagingAssetsDir: root.appendingPathComponent("staging", isDirectory: true),
            mumuBackupURL: root.appendingPathComponent("mumu.json"),
            appSupportDir: root.appendingPathComponent("support", isDirectory: true)
        )
    }

    private func installImage(_ paths: SDKPaths, hardware: HardwareSpec = HardwareSpec()) throws -> URL {
        let dir = paths.sdkRoot.appendingPathComponent(hardware.relativeSystemImageDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("pristine-ramdisk".utf8).write(to: dir.appendingPathComponent("ramdisk.img.orig"))
        try Data("pristine-ramdisk".utf8).write(to: dir.appendingPathComponent("ramdisk.img"))
        return dir
    }

    private func createAVD(_ paths: SDKPaths, name: String, hardware: HardwareSpec = HardwareSpec(), metadata: MetadataStore? = nil) throws -> URL {
        let dir = paths.avdHome.appendingPathComponent("\(name).avd", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try AVDConfigINI().applying(hardware).write(to: dir.appendingPathComponent("config.ini"))
        try "path=\(dir.path)\npath.rel=avd/\(name).avd\n".data(using: .utf8)!.write(to: paths.avdHome.appendingPathComponent("\(name).ini"))
        try (metadata ?? MetadataStore(baseDirectory: paths.appSupportDir)).save(
            InstanceMetadata(avdName: name, managedByNexusDroid: true)
        )
        return dir
    }

    private func assertProtected(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("protected operation unexpectedly succeeded")
        } catch {
            XCTAssertTrue(String(describing: error).localizedCaseInsensitiveContains("protected"), "\(error)")
        }
    }

    private func assertThrows(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("operation unexpectedly succeeded")
        } catch {
            // Expected path.
        }
    }

    func testAVDListingContainmentCreationValidationAndPorts() async throws {
        let root = try temp("avd")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try FileManager.default.createDirectory(at: p.avdHome, withIntermediateDirectories: true)
        _ = try createAVD(p, name: "valid-1")
        try "path=/tmp/outside.avd\n".data(using: .utf8)!.write(to: p.avdHome.appendingPathComponent("traversal.ini"))
        try "path=\(p.avdHome.path)/missing.avd\n".data(using: .utf8)!.write(to: p.avdHome.appendingPathComponent("missing.ini"))
        let runner = MockProcessRunner()
        let manager = AVDManager(paths: p, runner: runner)
        let listed = try await manager.listInstances()
        XCTAssertEqual(listed.map(\.name), ["valid-1"])

        _ = try installImage(p)
        runner.createAVDDirectories = true
        let created = try await manager.createInstance(request: AVDCreationRequest(name: "new-avd"))
        XCTAssertEqual(created.name, "new-avd")
        XCTAssertEqual(AVDConfigINI(contents: try String(decoding: Data(contentsOf: p.avdHome.appendingPathComponent("new-avd.avd/config.ini")), as: UTF8.self)).hardwareSpec.ramMB, 3072)

        for bad in ["../evil", "a/b", "", String(repeating: "x", count: 65)] {
            await assertThrows { _ = try await manager.createInstance(request: AVDCreationRequest(name: bad)) }
        }
        for hardware in [HardwareSpec(ramMB: 512), HardwareSpec(cpuCores: 99), HardwareSpec(apiLevel: 20)] {
            await assertThrows { _ = try await manager.createInstance(request: AVDCreationRequest(name: UUID().uuidString, hardware: hardware)) }
        }
        await assertThrows { _ = try await manager.createInstance(request: AVDCreationRequest(name: "new-avd")) }

        try manager.updateHardware(avdName: "valid-1", hardware: HardwareSpec(ramMB: 4096))
        XCTAssertEqual(AVDConfigINI(contents: try String(decoding: Data(contentsOf: p.avdHome.appendingPathComponent("valid-1.avd/config.ini")), as: UTF8.self)).hardwareSpec.ramMB, 4096)
        XCTAssertNotEqual(try PortAllocator(baseDirectory: root).allocateFreePorts(usedConsolePorts: [5554]).consolePort, 5554)
    }

    func testAVDCloneSnapshotsStartArgumentsAndGRPCStatus() async throws {
        let root = try temp("avd-runtime")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try FileManager.default.createDirectory(at: p.avdHome, withIntermediateDirectories: true)
        let metadata = MetadataStore(baseDirectory: p.appSupportDir)
        _ = try createAVD(p, name: "source", metadata: metadata)
        var sourceMetadata = metadata.load(avdName: "source")
        sourceMetadata.rootEnabled = true
        sourceMetadata.boundCityPreset = .seoul
        try metadata.save(sourceMetadata)
        let snapshotRunner = MockProcessRunner()
        snapshotRunner.addRule(executableContains: p.adbURL.path, argumentContains: "devices", result: ProcessResult(exitCode: 0, stdout: "List of devices attached\nemulator-5554\tdevice\n", stderr: ""))
        snapshotRunner.addRule(executableContains: p.adbURL.path, argumentContains: "avd name", result: ProcessResult(exitCode: 0, stdout: "source\nOK\n", stderr: ""))
        snapshotRunner.addRule(executableContains: p.adbURL.path, argumentContains: "snapshot list", result: ProcessResult(exitCode: 0, stdout: "Snapshots list:\nbase\nwork\nOK\n", stderr: ""))
        let manager = AVDManager(paths: p, metadata: metadata, runner: snapshotRunner)
        let clone = try await manager.cloneInstance(sourceName: "source", newName: "clone")
        XCTAssertEqual(clone.name, "clone")
        XCTAssertTrue(FileManager.default.fileExists(atPath: p.avdHome.appendingPathComponent("clone.avd/config.ini").path))
        XCTAssertNotEqual(sourceMetadata.deviceIdentity?.imei, clone.metadata.deviceIdentity?.imei)
        XCTAssertTrue(try String(decoding: Data(contentsOf: p.avdHome.appendingPathComponent("clone.avd/config.ini")), as: UTF8.self).contains("avd.name=clone"))

        let instanceMetadata = metadata.load(avdName: "source")
        XCTAssertEqual(instanceMetadata.boundCityPreset, .seoul)
        let snapshots = try await manager.listSnapshots(avdName: "source")
        XCTAssertEqual(snapshots.map(\.tag), ["base", "work"])
        let frame = EmulatorGRPCClipCodec.wrapGRPCFrame(Data([0x10, 0xD2, 0x09, 0x18, 0x01, 0x30, 0x2A]))
        let status = AVDManager.decodeEmulatorStatusFrame(frame)
        XCTAssertEqual(status, EmulatorGRPCStatus(booted: true, heartbeat: 42, uptimeMs: 1234))

        let startRunner = MockProcessRunner()
        let startManager = AVDManager(paths: p, metadata: metadata, runner: startRunner)
        _ = try await startManager.startInstance(avdName: "source", headless: true, httpProxy: "http://proxy", waitForBoot: false, useIsolatedRamdisk: false)
        let launch = startRunner.invocations.first { $0.executable == p.emulatorURL.path }!
        XCTAssertTrue(launch.arguments.contains("-port"))
        XCTAssertTrue(launch.arguments.contains("-grpc"))
        XCTAssertTrue(launch.arguments.contains("-grpc-use-token"))
        XCTAssertTrue(launch.arguments.contains("-gpu") && launch.arguments.contains("host"))
        XCTAssertTrue(launch.arguments.contains("-no-window"))
        XCTAssertTrue(launch.arguments.contains("-http-proxy") && launch.arguments.contains("http://proxy"))
        XCTAssertTrue(launch.arguments.contains("-timezone") && launch.arguments.contains("Asia/Seoul"))
    }

    func testRollbackJournalRecoveryAndMismatch() throws {
        let root = try temp("journal")
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("ramdisk.img")
        let backup = root.appendingPathComponent("ramdisk.img.orig")
        try Data("original".utf8).write(to: backup)
        try Data("patched".utf8).write(to: target)
        let expected = try ProtectedAVDGuard.sha256Hex(of: backup)
        let journal = RollbackJournal(baseDirectory: root)
        let entry = RollbackJournalEntry(operation: "patch", targetPath: target.path, backupPath: backup.path, expectedTargetSHA256: expected)
        _ = try journal.begin(entry)
        let report = try journal.recoverPendingJournals()
        XCTAssertEqual(report.recoveredIDs, [entry.id])
        XCTAssertEqual(try ProtectedAVDGuard.sha256Hex(of: target), expected)
        XCTAssertTrue(journal.pendingEntries().isEmpty)

        try Data("bad".utf8).write(to: target)
        let bad = RollbackJournalEntry(operation: "patch", targetPath: target.path, backupPath: backup.path, expectedTargetSHA256: "wrong")
        _ = try journal.begin(bad)
        XCTAssertThrowsError(try journal.recoverPendingJournals()) { error in
            XCTAssertTrue(error.localizedDescription.contains("integrity mismatch"))
        }
    }

    func testMagiskRootCacheStatusAndModuleOperations() async throws {
        let root = try temp("magisk")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let hardware = HardwareSpec()
        let imageDir = try installImage(p, hardware: hardware)
        let scriptDir = p.stagingAssetsDir.appendingPathComponent("rootAVD", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptDir, withIntermediateDirectories: true)
        let script = scriptDir.appendingPathComponent("rootAVD.sh")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let runner = MockProcessRunner()
        runner.ramdiskPatchURL = imageDir.appendingPathComponent("ramdisk.img")
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "shell su -v", result: ProcessResult(exitCode: 0, stdout: "26.4\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "shell su", result: ProcessResult(exitCode: 0, stdout: "uid=0(root) gid=0(root)\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "devices", result: ProcessResult(exitCode: 0, stdout: "List of devices attached\n", stderr: ""))
        let adb = ADBController(paths: p, runner: runner)
        let engine = MagiskRootEngine(paths: p, adb: adb, runner: runner)
        let statusRunner = MockProcessRunner()
        statusRunner.addRule(executableContains: p.adbURL.path, argumentContains: "shell su -v", result: ProcessResult(exitCode: 0, stdout: "26.4\n", stderr: ""))
        statusRunner.addRule(executableContains: p.adbURL.path, argumentContains: "shell su", result: ProcessResult(exitCode: 0, stdout: "ZYGISK=1\nSHELL_POLICY=2\nMOD=zygisk|Zygisk|1.0|Magisk|0\n", stderr: ""))
        let status = try await MagiskRootEngine(paths: p, adb: ADBController(paths: p, runner: statusRunner), runner: statusRunner).inspectRootStatus(serial: "emulator-5554", systemImageDir: imageDir)
        XCTAssertTrue(status.isRooted && status.zygiskEnabled && status.shellAutoGranted && status.ramdiskBackupExists)
        XCTAssertEqual(status.modules.first?.id, "zygisk")

        let pristineHash = try ProtectedAVDGuard.sha256Hex(of: imageDir.appendingPathComponent("ramdisk.img.orig"))
        // R12-P0-01: Default fail-closed execution gate must reject unverified legacy staging rootAVD.sh
        do {
            _ = try await engine.rootAVD(avdName: "rootable", serial: "emulator-5554", hardware: hardware)
            XCTFail("Expected fail-closed rejection for unverified staging rootAVD.sh")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("manifest") || error.localizedDescription.contains("verified"))
        }
        // Explicit single-operation authorization permits mock execution in tests
        let cached = try await engine.rootAVD(avdName: "rootable", serial: "emulator-5554", hardware: hardware, allowUnverifiedAsset: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cached.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: engine.manifestURL(for: hardware).path))
        XCTAssertEqual(try ProtectedAVDGuard.sha256Hex(of: imageDir.appendingPathComponent("ramdisk.img")), pristineHash)
        XCTAssertNotNil(engine.verifiedCachedRamdiskURL(for: hardware))

        let module = root.appendingPathComponent("module.zip"); try Data("zip".utf8).write(to: module)
        let frida = root.appendingPathComponent("frida"); try Data("bin".utf8).write(to: frida)
        try await engine.setZygiskEnabled(serial: "emulator-5554", enabled: true)
        try await engine.installMagiskModule(serial: "emulator-5554", zipURL: module)
        try await engine.installFridaServer(serial: "emulator-5554", binaryURL: frida)
        try await engine.grantShellPermanentRoot(serial: "emulator-5554")
        XCTAssertTrue(runner.invocations.contains { String(decoding: $0.stdin ?? Data(), as: UTF8.self).contains("trap") })
    }

    func testClipboardEngineFallbackAndClashCaptureCA() async throws {
        let root = try temp("network")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let runner = MockProcessRunner()
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "shell sh", result: ProcessResult(exitCode: 0, stdout: "clipboard text", stderr: ""))
        let adb = ADBController(paths: p, runner: runner)
        let clipboard = ClipboardSyncEngine(adb: adb, runner: runner)
        try await clipboard.pushMacTextToAndroid(serial: "emulator-9999", text: "中文")
        let push = runner.invocations.last { $0.arguments.contains("shell") }!
        let pushScript = String(decoding: push.stdin ?? Data(), as: UTF8.self)
        XCTAssertFalse(pushScript.contains(".nexus_clip_utf8"))
        let pulled = try await clipboard.pullAndroidClipboard(serial: "emulator-9999")
        XCTAssertEqual(pulled, "clipboard text")
        let privateKeyHeader = ["-----BEGIN ", "PRIVATE KEY-----"].joined()
        await assertThrows { try await clipboard.pushMacTextToAndroid(serial: "emulator-9999", text: privateKeyHeader) }

        let clashRunner = MockProcessRunner()
        clashRunner.addRule(executableContains: "/usr/bin/openssl", result: ProcessResult(exitCode: 0, stdout: "abcd1234\n", stderr: ""))
        let clash = ClashNetworkEngine(paths: p, runner: clashRunner)
        try await clash.enablePacketCapture(serial: "emulator-1", hostProxyHost: "10.0.2.2", hostProxyPort: 9090)
        try await clash.disablePacketCapture(serial: "emulator-1")
        let cert = root.appendingPathComponent("ca.pem"); try Data("cert".utf8).write(to: cert)
        let caHash = try await clash.installSystemCACert(serial: "emulator-1", certURL: cert, apiLevel: 34)
        XCTAssertEqual(caHash, "abcd1234")
        XCTAssertTrue(clashRunner.invocations.contains { String(decoding: $0.stdin ?? Data(), as: UTF8.self).contains("trap") })
        XCTAssertTrue(clashRunner.invocations.contains { $0.arguments.contains(":0") })
        XCTAssertTrue(clashRunner.invocations.contains { String(decoding: $0.stdin ?? Data(), as: UTF8.self).contains("com.android.conscrypt") })
    }

    func testADBControllerMockIntegrationAndRedaction() async throws {
        let root = try temp("adb")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let runner = MockProcessRunner()
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "devices", result: ProcessResult(exitCode: 0, stdout: "List of devices attached\nemulator-5554\tdevice\noffline\toffline\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "avd name", result: ProcessResult(exitCode: 0, stdout: "Pixel_Test\nOK\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "sys.boot_completed", result: ProcessResult(exitCode: 0, stdout: "1\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "pm path android", result: ProcessResult(exitCode: 0, stdout: "package:/system/framework/framework.jar\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "/proc/meminfo", result: ProcessResult(exitCode: 0, stdout: "MemTotal:       4096000 kB\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "packages -3", result: ProcessResult(exitCode: 0, stdout: "package:/data/app/a.apk=com.example.a\npackage:com.example.b\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "resolve-activity", result: ProcessResult(exitCode: 0, stdout: "priority=0\ncom.example.a/.MainActivity\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "logcat", result: ProcessResult(exitCode: 0, stdout: "token=secret&api_key=abc\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "shell su", result: ProcessResult(exitCode: 0, stdout: "TUN=tun0\n::/0 unreachable\nDnsAddresses: [ /172.20.0.2 ]\n", stderr: ""))
        let adb = ADBController(paths: p, runner: runner)
        let devices = try await adb.listOnlineDevices()
        XCTAssertEqual(devices, ["emulator-5554"])
        let avdName = try await adb.avdName(forSerial: "emulator-5554")
        XCTAssertEqual(avdName, "Pixel_Test")
        let running = try await adb.mapRunningAVDs()
        XCTAssertEqual(running["Pixel_Test"]?.port, 5554)
        try await adb.waitForBootCompleted(serial: "emulator-5554", timeout: 1)
        let mem = try await adb.readGuestMemTotalMB(serial: "emulator-5554")
        XCTAssertEqual(mem, 4000)
        _ = try await adb.runRootScript(serial: "emulator-5554", script: "id")
        let rootCall = runner.invocations.last { $0.arguments.contains("su") }!
        XCTAssertFalse(rootCall.arguments.contains("-c"))
        XCTAssertTrue(String(decoding: rootCall.stdin ?? Data(), as: UTF8.self).contains("exit"))
        try await adb.disableAnimations(serial: "emulator-5554")
        let packages = try await adb.listThirdPartyPackages(serial: "emulator-5554")
        XCTAssertEqual(packages.map(\.packageName), ["com.example.a", "com.example.b"])
        try await adb.launchApp(serial: "emulator-5554", package: "com.example.a")
        try await adb.forceStopApp(serial: "emulator-5554", package: "com.example.a")
        let local = root.appendingPathComponent("one.apk"); try Data("apk".utf8).write(to: local)
        let split = root.appendingPathComponent("two.apk"); try Data("split".utf8).write(to: split)
        try await adb.installAPK(serial: "emulator-5554", paths: [local])
        try await adb.installAPK(serial: "emulator-5554", paths: [local, split])
        try await adb.uninstallApp(serial: "emulator-5554", package: "com.example.a")
        try await adb.pushFile(serial: "emulator-5554", localURL: local, remotePath: "/data/local/tmp/one.apk")
        try await adb.pullFile(serial: "emulator-5554", remotePath: "/data/local/tmp/one.apk", localURL: root.appendingPathComponent("pulled.apk"))
        let shot = root.appendingPathComponent("shot.png")
        runner.defaultResult = ProcessResult(exitCode: 0, stdout: "", stderr: "", stdoutData: Data([0x89, 0x50, 0x4E, 0x47]))
        try await adb.captureScreenshot(serial: "emulator-5554", to: shot)
        XCTAssertEqual(try Data(contentsOf: shot), Data([0x89, 0x50, 0x4E, 0x47]))
        try await adb.setGPS(serial: "emulator-5554", latitude: 37.5, longitude: 126.9)
        let gps = runner.invocations.last { $0.arguments.contains("geo") }!
        XCTAssertEqual(gps.arguments.suffix(2), ["126.9", "37.5"])
        try await adb.setNetworkProfile(serial: "emulator-5554", profile: .edge)
        try await adb.setBatteryLevel(serial: "emulator-5554", level: 101, charging: true)
        let logcat = try await adb.fetchLogcat(serial: "emulator-5554")
        XCTAssertTrue(logcat.contains("token=<REDACTED>"))
        XCTAssertFalse(logcat.contains("secret"))
        let leak = try await adb.verifyVPNLeakGuard(serial: "emulator-5554")
        XCTAssertTrue(leak.allPassed)

        let egressRunner = MockProcessRunner()
        egressRunner.addRule(executableContains: "/usr/bin/curl", result: ProcessResult(exitCode: 0, stdout: "", stderr: "", stdoutData: Data(#"{"ip":"203.0.113.9","country":"KR","city":"Seoul","org":"Test ISP"}"#.utf8)))
        let egress = try await ADBController(paths: p, runner: egressRunner).checkEgressIP(serial: "emulator-5554")
        XCTAssertEqual(egress.country, "KR")

        let fallbackRunner = MockProcessRunner()
        fallbackRunner.addRule(executableContains: p.adbURL.path, argumentContains: "resolve-activity", result: ProcessResult(exitCode: 1, stdout: "", stderr: "not resolved"))
        try await ADBController(paths: p, runner: fallbackRunner).launchApp(serial: "emulator-5554", package: "com.example.a")
        XCTAssertTrue(fallbackRunner.invocations.contains { $0.arguments.contains("monkey") })
    }

    func testIdentityScriptsAndReadBackVerification() async throws {
        let identity = DeviceIdentity(brand: "Acme'Brand", manufacturer: "Acme", model: "A", device: "dev", product: "prod", imei: "355386113615557", serialNo: "serial", androidID: "abcdef0123456789", locale: "en-US", timezone: "Asia/Singapore")
        let engine = DeviceIdentityEngine()
        let reset = engine.generateResetpropScript(for: identity)
        XCTAssertTrue(reset.contains("exit 1"))
        XCTAssertTrue(reset.contains("ro.product.locale"))
        XCTAssertTrue(reset.contains("persist.sys.locale"))
        XCTAssertTrue(reset.contains("persist.sys.timezone"))
        XCTAssertTrue(reset.contains("'\\''"))
        let late = engine.generateLateServiceScript(for: identity)
        XCTAssertTrue(late.contains("sys.boot_completed"))
        XCTAssertTrue(late.contains("android_id"))
        XCTAssertTrue(late.contains("settings put system system_locales"))

        let root = try temp("identity")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let runner = MockProcessRunner()
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "getprop ro.product.brand", result: ProcessResult(exitCode: 0, stdout: "Acme\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "getprop ro.product.model", result: ProcessResult(exitCode: 0, stdout: "A\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "settings get secure android_id", result: ProcessResult(exitCode: 0, stdout: "abcdef0123456789\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "persist.sys.locale", result: ProcessResult(exitCode: 0, stdout: "en-US\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "persist.sys.timezone", result: ProcessResult(exitCode: 0, stdout: "Asia/Singapore\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "shell su", result: ProcessResult(exitCode: 0, stdout: "BRAND=Acme'Brand\nMODEL=A\nIMEI=355386113615557\nAID=abcdef0123456789\nLOCALE=en-US\nTZ=Asia/Singapore\n", stderr: ""))
        let passing = DeviceIdentityEngine(adb: ADBController(paths: p, runner: runner))
        let verified = try await passing.verifyAppliedIdentity(serial: "emulator-5554", expected: identity)
        XCTAssertTrue(verified.allMatched)
        let mismatch = MockProcessRunner()
        mismatch.addRule(executableContains: p.adbURL.path, argumentContains: "shell su", result: ProcessResult(exitCode: 0, stdout: "BRAND=Wrong\nMODEL=A\nIMEI=355386113615557\nAID=abcdef0123456789\nLOCALE=en-US\nTZ=Asia/Singapore\n", stderr: ""))
        do {
            _ = try await DeviceIdentityEngine(adb: ADBController(paths: p, runner: mismatch)).applyIdentity(serial: "emulator-5554", identity: identity)
            XCTFail("mismatch unexpectedly passed")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Verification failed"), String(describing: error)) }
    }

    func testClashDiscoveryYAMLValidationAndCountry() throws {
        let root = try temp("clash")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try FileManager.default.createDirectory(at: p.appSupportDir.appendingPathComponent("clash-sources"), withIntermediateDirectories: true)
        let yaml = """
        proxies:
          - name: 🇰🇷 Residential Seoul
            type: http
            server: kr.example
            port: 443
          - name: Relay-A
            type: anytls
            server: relay.example
            port: 8443
        proxy-groups:
          - name: GLOBAL
        """
        try yaml.data(using: .utf8)!.write(to: p.hostClashConfigURL)
        try yaml.data(using: .utf8)!.write(to: p.appSupportDir.appendingPathComponent("clash-sources/staged.yaml"))
        let engine = ClashNetworkEngine(paths: p, runner: MockProcessRunner())
        XCTAssertEqual(try engine.discoverAllClashProxies().count, 2)
        XCTAssertEqual(ClashNetworkEngine.inferredCountryCode(fromNodeName: "🇰🇷 Residential Seoul"), "KR")
        let fixed = try engine.generateFixedIPConfigYAML(boundNodeName: "🇰🇷 Residential Seoul", hostYAML: yaml)
        XCTAssertTrue(fixed.contains("MATCH,GLOBAL"))
        XCTAssertTrue(fixed.contains("mode: global"))
        XCTAssertTrue(fixed.contains("ipv6: false"))
        XCTAssertTrue(fixed.contains("allow-lan: false"))
        XCTAssertTrue(fixed.contains("223.5.5.5/dns-query"))
        XCTAssertNoThrow(try ClashNetworkEngine.validateFixedIPConfigYAML(fixed))
        for bad in [fixed.replacingOccurrences(of: "ipv6: false", with: "ipv6: true"), fixed.replacingOccurrences(of: "allow-lan: false", with: "allow-lan: true"), fixed.replacingOccurrences(of: "https://223.5.5.5/dns-query", with: "https://dns.example/dns-query").replacingOccurrences(of: "https://1.12.12.12/dns-query", with: "https://dns2.example/dns-query"), fixed.replacingOccurrences(of: "mode: global", with: "mode: rule")] {
            XCTAssertThrowsError(try ClashNetworkEngine.validateFixedIPConfigYAML(bad))
        }
    }

    func testClipboardPrivacySymmetryAndCodec() {
        XCTAssertTrue(ClipboardPrivacyFilter.isAllowed(types: ["public.utf8-plain-text"], text: "", allowEmpty: true))
        XCTAssertTrue(ClipboardPrivacyFilter.isAndroidOriginTextAllowed("", allowEmpty: true))
        XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(types: ["org.nspasteboard.ConcealedType"], text: "secret"))
        let privateKeyHeader = ["-----BEGIN ", "PRIVATE KEY-----"].joined()
        XCTAssertFalse(ClipboardPrivacyFilter.isAndroidOriginTextAllowed(privateKeyHeader + "\nabc"))
        XCTAssertFalse(ClipboardPrivacyFilter.isAndroidOriginTextAllowed(["ghp_", "123456789012345678901234567890"].joined()))
        XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(types: ["public.utf8-plain-text"], text: String(repeating: "x", count: 256 * 1024 + 1)))
        for value in ["中文 clipboard", ""] {
            XCTAssertEqual(EmulatorGRPCClipCodec.decodeClipDataFrame(EmulatorGRPCClipCodec.encodeClipDataFrame(text: value)), value)
        }
    }

    func testBoundaryParsersAndGuards() throws {
        XCTAssertNil(ADBController.parseEgressJSON(Data("not-json".utf8)))
        let alternate = try XCTUnwrap(ADBController.parseEgressJSON(Data(#"{"ip":"198.51.100.2","country_code":"SG","organization":"Example"}"#.utf8)))
        XCTAssertEqual(alternate.country, "SG")
        XCTAssertEqual(alternate.org, "Example")
        XCTAssertNil(ADBController.parseEgressJSON(Data(#"{"country":"SG"}"#.utf8)))
        XCTAssertNil(AVDManager.decodeEmulatorStatusFrame(Data([0, 0, 0])))
        XCTAssertNil(EmulatorGRPCClipCodec.decodeClipDataFrame(Data([0, 0, 0, 0, 4, 1])))
        XCTAssertNil(EmulatorGRPCClipCodec.decodeVarint(Data([0x80]), from: 0))
        for (name, code) in [("Bristol-UK", "GB"), ("Austin-US", "US"), ("Tokyo-JP", "JP"), ("Singapore-SG", "SG")] {
            XCTAssertEqual(ClashNetworkEngine.inferredCountryCode(fromNodeName: name), code)
        }
        XCTAssertNil(ClashNetworkEngine.inferredCountryCode(fromNodeName: "unknown-node"))
        XCTAssertThrowsError(try ProtectedAVDGuard.validateAVDName("../escape"))
        let root = try temp("containment")
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try ProtectedAVDGuard.verifyContainment(childURL: root.appendingPathComponent("../escape"), within: root))
        let baselineFile = root.appendingPathComponent("baseline")
        try Data("ok".utf8).write(to: baselineFile)
        let baseline = ProtectedAssetBaseline(fileHashes: [baselineFile.path: try ProtectedAVDGuard.sha256Hex(of: baselineFile)])
        XCTAssertNoThrow(try ProtectedAVDGuard.verifyProtectedBaseline(baseline))
    }

    func testMetadataProtectionServiceAndMCPGates() async throws {
        let root = try temp("service")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let store = MetadataStore(baseDirectory: p.appSupportDir)
        let service = NexusDroidService(paths: p, metadataStore: store, runner: MockProcessRunner())
        try service.setProtection(avdName: "custom", protected: true)
        XCTAssertTrue(store.isProtected("custom"))
        try service.setProtection(avdName: "custom", protected: false)
        XCTAssertFalse(store.isProtected("custom"))
        let hw = HardwareSpec()
        let cert = root.appendingPathComponent("ca.pem"); try Data("cert".utf8).write(to: cert)
        await assertProtected { try service.updateHardware(avdName: "Pixel_9_API_36_Daily", hardware: hw) }
        await assertProtected { try await service.deleteInstance(avdName: "Pixel_9_API_36_Daily") }
        await assertProtected { try await service.applyIdentity(avdName: "Pixel_9_API_36_Daily", identity: DeviceIdentity(brand: "a", manufacturer: "a", model: "a", device: "a", product: "a", imei: "355386113615557")) }
        await assertProtected { _ = try await service.rootInstance(avdName: "Pixel_9_API_36_Daily", hardware: hw) }
        await assertProtected { try await service.grantShellPermanentRoot(avdName: "Pixel_9_API_36_Daily") }
        await assertProtected { try await service.setZygiskEnabled(avdName: "Pixel_9_API_36_Daily", enabled: true) }
        await assertProtected { try await service.installMagiskModule(avdName: "Pixel_9_API_36_Daily", zipURL: cert) }
        await assertProtected { try await service.installFridaServer(avdName: "Pixel_9_API_36_Daily", binaryURL: cert) }
        await assertProtected { _ = try await service.provisionVPN(avdName: "Pixel_9_API_36_Daily", boundNodeName: "node") }
        await assertProtected { try await service.enablePacketCapture(avdName: "Pixel_9_API_36_Daily") }
        await assertProtected { try await service.disablePacketCapture(avdName: "Pixel_9_API_36_Daily") }
        await assertProtected { _ = try await service.installSystemCACert(avdName: "Pixel_9_API_36_Daily", certURL: cert, apiLevel: 34) }
        await assertProtected { try await service.setGPS(avdName: "Pixel_9_API_36_Daily", city: .seoul) }
        await assertProtected { try await service.setNetworkProfile(avdName: "Pixel_9_API_36_Daily", profile: .lte) }
        await assertProtected { try await service.installAPK(avdName: "Pixel_9_API_36_Daily", paths: [cert]) }
        await assertProtected { try await service.saveSnapshot(avdName: "Pixel_9_API_36_Daily", tag: "x") }
        await assertProtected { try await service.loadSnapshot(avdName: "Pixel_9_API_36_Daily", tag: "x") }
        await assertProtected { try await service.deleteSnapshot(avdName: "Pixel_9_API_36_Daily", tag: "x") }
        await assertProtected { try await service.pushClipboard(avdName: "Pixel_9_API_36_Daily", text: "x") }
        await assertProtected { _ = try await service.pullClipboard(avdName: "Pixel_9_API_36_Daily") }

        let mcp = MCPServerHandler(service: service)
        let initializeResult = await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}")
        let initialize = try XCTUnwrap(initializeResult)
        XCTAssertTrue(initialize.contains("2024-11-05"))
        let ping = await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}")
        let tools = await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}")
        let doctorCall = await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"doctor\"}}")
        let instancesCall = await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"list_instances\"}}")
        let protectedCall = await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"update_hardware\",\"arguments\":{\"avdName\":\"Pixel_9_API_36_Daily\"}}}")
        let parseError = await mcp.handleLine("not json")
        let unknown = await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"nope\"}")
        XCTAssertTrue(ping?.contains("result") == true)
        XCTAssertTrue(tools?.contains("list_instances") == true)
        XCTAssertTrue(doctorCall?.contains("sdkReady") == true)
        XCTAssertTrue(instancesCall?.contains("isError") == true)
        XCTAssertTrue(protectedCall?.contains("isError") == true)
        XCTAssertTrue(parseError?.contains("-32700") == true)
        XCTAssertTrue(unknown?.contains("-32601") == true)
    }

    func testProvisioningPipelineStagesAndRollbackOnFailure() async throws {
        let root = try temp("pipeline")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        _ = try installImage(p)
        let runner = MockProcessRunner()
        runner.createAVDDirectories = true
        runner.simulatedRunningSerial = "emulator-5554"
        runner.simulatedRunningAVDName = "pipeline-ok"
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "MemTotal", result: ProcessResult(exitCode: 0, stdout: "MemTotal: 4096000 kB\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "shell sh", result: ProcessResult(exitCode: 0, stdout: "NexusDroid-OK-中文", stderr: ""))
        let service = NexusDroidService(paths: p, metadataStore: MetadataStore(baseDirectory: p.appSupportDir), runner: runner)
        let options = ProvisioningOptions(enableRoot: false, applyIdentity: false, bindVPN: false, alignGPS: false, rollbackOnFailure: true)
        let report = try await ProvisioningPipelineActor(service: service).run(request: AVDCreationRequest(name: "pipeline-ok"), options: options)
        XCTAssertTrue(report.succeeded)
        XCTAssertEqual(report.stages.map(\.stage), [.createAVD, .coldBoot, .verifyClipboard])

        let failingRoot = try temp("pipeline-failure")
        defer { try? FileManager.default.removeItem(at: failingRoot) }
        let fp = paths(root: failingRoot)
        _ = try installImage(fp)
        let failingRunner = MockProcessRunner()
        failingRunner.createAVDDirectories = true
        failingRunner.simulatedRunningSerial = "emulator-5554"
        failingRunner.simulatedRunningAVDName = "pipeline-fail"
        let privateKeyHeader = ["-----BEGIN ", "PRIVATE KEY-----"].joined()
        failingRunner.addRule(executableContains: fp.adbURL.path, argumentContains: "shell sh", result: ProcessResult(exitCode: 0, stdout: privateKeyHeader, stderr: ""))
        let failingService = NexusDroidService(paths: fp, metadataStore: MetadataStore(baseDirectory: fp.appSupportDir), runner: failingRunner)
        do {
            _ = try await ProvisioningPipelineActor(service: failingService).run(request: AVDCreationRequest(name: "pipeline-fail"), options: options)
            XCTFail("pipeline unexpectedly succeeded")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: fp.avdHome.appendingPathComponent("pipeline-fail.avd").path))
        }
    }

    func testServiceDiscoveryAndModelValueMatrix() async throws {
        let root = try temp("service-matrix")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let runner = MockProcessRunner()
        let metadata = MetadataStore(baseDirectory: p.appSupportDir)
        let service = NexusDroidService(paths: p, metadataStore: metadata, runner: runner)
        _ = service.runDoctor()
        XCTAssertTrue(try service.recoverPendingJournals().succeeded)
        XCTAssertTrue(service.installedSystemImages().isEmpty)
        let serviceInstances = try await service.listInstances()
        XCTAssertTrue(serviceInstances.isEmpty)
        try service.saveMetadata(InstanceMetadata(avdName: "matrix", managedByNexusDroid: true, notes: "safe"))
        let identity = DeviceIdentity(brand: "Acme", manufacturer: "Acme", model: "M", device: "m", product: "m", imei: "355386113615557", androidID: "abcdef0123456789")
        let applied = try await service.applyIdentityAndVerify(avdName: "matrix", identity: identity)
        XCTAssertTrue(applied.allMatched)
        try await service.installSystemImage(packageID: "system-images;android-33;google_apis_playstore;arm64-v8a")

        for scenario in ScenarioPreset.allCases {
            _ = scenario.displayNameEN; _ = scenario.displayNameZH; _ = scenario.summaryEN; _ = scenario.summaryZH
            XCTAssertNoThrow(try scenario.defaultHardware.validate())
        }
        for tag in SystemImageTag.allCases { _ = tag.displayName; _ = tag.playStoreEnabled }
        for gpu in GPUMode.allCases { _ = gpu.displayName; _ = gpu.id }
        for city in CityGPSPreset.allCases {
            _ = city.displayName; _ = city.latitude; _ = city.longitude; _ = city.timezone; _ = city.expectedCountryCode; _ = city.defaultLocale
        }
        for profile in NetworkThrottleProfile.allCases { _ = profile.displayName; _ = profile.emulatorSpeedArg; _ = profile.emulatorDelayArg }
        let spec = HardwareSpec(apiLevel: 33, imageTag: .googleApis, abi: "x86_64", cpuCores: 4, ramMB: 4096, diskSizeGB: 16, screenWidth: 1080, screenHeight: 1920, screenDPI: 420, fpsCap: 90, gpuMode: .auto, disableAnimations: false, disableCameras: false, headless: true)
        XCTAssertEqual(spec.sdkPackageID, "system-images;android-33;google_apis;x86_64")
        XCTAssertTrue(spec.relativeSystemImageDir.contains("android-33"))
        XCTAssertTrue(spec.resolutionSummary.contains("1080"))
        var ini = AVDConfigINI(data: Data("hw.ramSize=4096M\nhw.cpu.ncore=4\nfoo=bar\n".utf8))
        ini.normalizeRAM()
        ini.apply(spec)
        XCTAssertEqual(ini["hw.ramSize"], "4096")
        XCTAssertEqual(AVDConfigINI(values: ["hw.ramSize": "2048"]).hardwareSpec.ramMB, 2048)
        let titled = DeviceIdentity(brand: "Acme", manufacturer: "Acme", model: "M", device: "m", product: "m", miitModel: "X", imei: "355386113615557")
        XCTAssertEqual(titled.displayTitle, "Acme M (X)")
        let codec = JSONEncoder()
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(DeviceIdentity.self, from: codec.encode(titled)), titled)
        let roundTripMetadata = InstanceMetadata(avdName: "matrix", deviceIdentity: titled, boundCityPreset: .seoul, rootEnabled: true)
        XCTAssertEqual(try decoder.decode(InstanceMetadata.self, from: codec.encode(roundTripMetadata)), roundTripMetadata)
        XCTAssertEqual(try decoder.decode(HardwareSpec.self, from: codec.encode(spec)), spec)
        XCTAssertEqual(try decoder.decode(AVDCreationRequest.self, from: codec.encode(AVDCreationRequest(name: "matrix", hardware: spec))).name, "matrix")
        XCTAssertNotNil(NexusDroidVersion.current.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression))
        XCTAssertEqual(NexusDroidVersion.build, "1")
        XCTAssertEqual(EgressStatus(ip: "1.2.3.4", country: "KR", city: "Seoul").summary, "1.2.3.4 (Seoul, KR)")
        XCTAssertTrue(VPNLeakCheckResult(tun0Up: true, ipv6Blocked: true, tunnelDNSActive: true, details: "ok").allPassed)
        XCTAssertEqual(InstalledAppInfo(packageName: "a").id, "a")
        XCTAssertEqual(SnapshotInfo(tag: "base").id, "base")
        XCTAssertEqual(MagiskModuleInfo(id: "m", name: "M").id, "m")
        XCTAssertEqual(HostProcessTelemetry(pid: 1, rssMB: 2, cpuPercent: 3).physFootprintMB, 2)
        XCTAssertEqual(PacketCaptureConfig().hostProxyHost, "10.0.2.2")
        XCTAssertEqual(ProvisioningStage.allCases.count, 7)
        let provisioning = ProvisioningReport(avdName: "matrix", stages: [ProvisioningStageResult(stage: .createAVD, succeeded: true, detail: "ok", durationSeconds: 0)])
        XCTAssertTrue(provisioning.succeeded)
        XCTAssertTrue(DoctorReport(checks: [], installedImages: [], protectedAVDs: []).allCriticalOK)
    }

    func testServiceRunningAVDForwardersAndSnapshots() async throws {
        let root = try temp("service-running")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let metadata = MetadataStore(baseDirectory: p.appSupportDir)
        _ = try createAVD(p, name: "matrix", metadata: metadata)
        let runner = MockProcessRunner()
        runner.simulatedRunningSerial = "emulator-5554"
        runner.simulatedRunningAVDName = "matrix"
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "shell su -v", result: ProcessResult(exitCode: 0, stdout: "26.4\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "shell su", result: ProcessResult(exitCode: 0, stdout: "ZYGISK=1\nSHELL_POLICY=2\n", stderr: ""))
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "snapshot list", result: ProcessResult(exitCode: 0, stdout: "Snapshots list:\nbase\n", stderr: ""))
        runner.addRule(executableContains: "/usr/bin/openssl", result: ProcessResult(exitCode: 0, stdout: "abcd1234\n", stderr: ""))
        runner.addRule(executableContains: "/usr/bin/curl", result: ProcessResult(exitCode: 0, stdout: "", stderr: "", stdoutData: Data(#"{"ip":"203.0.113.9","country":"KR","city":"Seoul"}"#.utf8)))
        let service = NexusDroidService(paths: p, metadataStore: metadata, runner: runner)
        _ = try await service.startInstance(avdName: "matrix", waitForBoot: false)
        let serial = try await service.runningSerial(for: "matrix")
        XCTAssertEqual(serial, "emulator-5554")
        let snapshots = try await service.listSnapshots(avdName: "matrix")
        XCTAssertEqual(snapshots.map(\.tag), ["base"])
        try await service.saveSnapshot(avdName: "matrix", tag: "new")
        try await service.loadSnapshot(avdName: "matrix", tag: "new")
        try await service.deleteSnapshot(avdName: "matrix", tag: "new")
        let apk = root.appendingPathComponent("app.apk"); try Data("apk".utf8).write(to: apk)
        try await service.installAPK(avdName: "matrix", paths: [apk])
        try await service.setGPS(avdName: "matrix", city: .seoul)
        try await service.setGPS(avdName: "matrix", latitude: 1.2, longitude: 3.4, altitude: 5.6)
        try await service.setNetworkProfile(avdName: "matrix", profile: .lte)
        _ = try await service.listThirdPartyPackages(avdName: "matrix")
        _ = try await service.fetchLogcat(avdName: "matrix")
        let screenshot = root.appendingPathComponent("screen.png")
        try await service.captureScreenshot(avdName: "matrix", to: screenshot)
        try await service.enablePacketCapture(avdName: "matrix")
        try await service.disablePacketCapture(avdName: "matrix")
        let cert = root.appendingPathComponent("cert.pem"); try Data("cert".utf8).write(to: cert)
        let caHash = try await service.installSystemCACert(avdName: "matrix", certURL: cert, apiLevel: 33)
        XCTAssertEqual(caHash, "abcd1234")
        let egress = try await service.checkEgressIP(avdName: "matrix")
        XCTAssertEqual(egress.country, "KR")
        try await service.stopInstance(avdName: "matrix")
        try await service.avdManager.deleteInstance(avdName: "matrix")
    }

    func testDoctorRedactorRunnerAndWindowReport() async throws {
        let root = try temp("misc")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        for url in [p.adbURL, p.emulatorURL, p.avdManagerURL, p.sdkManagerURL] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let report = SDKLocator.runDoctor(paths: p)
        XCTAssertTrue(report.sdkReady)
        XCTAssertTrue(report.jbrDetected)
        XCTAssertTrue(report.protectedAVDStates.isEmpty)
        let secret = "api_key=one access_token=two client_secret=three cookie=four Bearer abcdefgh ?token=xyz https://u:p@example.test"
        let safe = SecretRedactor.redact(secret)
        for value in ["one", "two", "three", "four", "abcdefgh", "xyz", "u:p"] { XCTAssertFalse(safe.contains(value)) }
        let echo = try await SystemProcessRunner.shared.run(executable: "/bin/echo", arguments: ["hello"])
        XCTAssertEqual(echo.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hello")
        let options = WindowTilingOptions(columns: 2, padding: 8, displayFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
        XCTAssertEqual(options.columns, 2)
        XCTAssertEqual(options.padding, 8)
        let report0 = WindowTilingResult(tiledCount: 0, accessibilityGranted: false, warning: "permission")
        XCTAssertEqual(report0.tiledCount, 0)
        XCTAssertFalse(report0.accessibilityGranted)
        XCTAssertEqual(report0.warning, "permission")
        _ = WindowTiler().isAccessibilityTrusted()
        do {
            _ = try await SystemProcessRunner.shared.run(executable: "/bin/sleep", arguments: ["1"], timeout: 0.01)
            XCTFail("sleep did not time out")
        } catch { XCTAssertTrue(error.localizedDescription.contains("timed out")) }
        do { _ = try await SystemProcessRunner.shared.run(executable: "/definitely/missing/nexus-tool") } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
        _ = SDKLocator.detect(fileManager: .default)
    }
}
