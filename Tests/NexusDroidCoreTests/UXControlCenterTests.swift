import Foundation
import XCTest
@testable import NexusDroidCore

private final class UXControlCenterRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var recorded: [[String]] = []

    private func append(_ invocation: [String]) {
        lock.lock()
        recorded.append(invocation)
        lock.unlock()
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL?,
        stdinData: Data?,
        timeout: TimeInterval
    ) async throws -> ProcessResult {
        append([executable] + arguments)

        if executable.contains("adb"), arguments == ["devices"] {
            return ProcessResult(exitCode: 0, stdout: "List of devices attached\nemulator-5554\tdevice\n", stderr: "")
        }
        if executable.contains("adb"), arguments.contains("avd"), arguments.contains("name") {
            return ProcessResult(exitCode: 0, stdout: "UX_AVD\nOK\n", stderr: "")
        }
        if executable.contains("adb"), arguments.joined(separator: " ").contains("screenrecord") {
            return ProcessResult(exitCode: 0, stdout: "4321\n", stderr: "")
        }
        if executable.contains("adb"), arguments.joined(separator: " ").contains("wc -c") {
            return ProcessResult(exitCode: 0, stdout: "12\n", stderr: "")
        }
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }

    func contains(_ fragment: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return recorded.contains { $0.joined(separator: " ").contains(fragment) }
    }
}

final class UXControlCenterTests: XCTestCase {
    private func paths() throws -> (URL, SDKPaths) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexus-ux-b1-\(UUID().uuidString)", isDirectory: true)
        let paths = SDKPaths(
            sdkRoot: root.appendingPathComponent("sdk", isDirectory: true),
            avdHome: root.appendingPathComponent("avd", isDirectory: true),
            javaHome: root.appendingPathComponent("jbr", isDirectory: true),
            hostClashConfigURL: root.appendingPathComponent("host.yaml"),
            stagingAssetsDir: root.appendingPathComponent("staging", isDirectory: true),
            mumuBackupURL: root.appendingPathComponent("mumu.json"),
            appSupportDir: root.appendingPathComponent("support", isDirectory: true)
        )
        try FileManager.default.createDirectory(at: paths.avdHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.appSupportDir, withIntermediateDirectories: true)
        return (root, paths)
    }

    private func identity(locale: String = "en-US", allowNonDefaultLocale: Bool = false) -> DeviceIdentity {
        DeviceIdentity(
            presetID: nil,
            brand: "Acme",
            manufacturer: "Acme",
            model: "UX-1",
            device: "ux1",
            product: "ux1",
            imei: "355386113615557",
            locale: locale,
            timezone: "UTC",
            allowNonDefaultLocale: allowNonDefaultLocale
        )
    }

    func testLocaleDefaultsAndCityAlignmentPreservePolicy() {
        XCTAssertEqual(DeviceIdentity.normalizedDisplayLocale("ko-KR"), "en-US")
        XCTAssertEqual(DeviceIdentity.normalizedDisplayLocale("ja-JP"), "en-US")
        XCTAssertEqual(DeviceIdentity.normalizedDisplayLocale("zh-CN"), "zh-CN")
        XCTAssertEqual(DeviceIdentity.normalizedDisplayLocale("zh-Hans"), "zh-CN")
        XCTAssertEqual(DeviceIdentity.normalizedDisplayLocale("ko-KR", allowNonDefault: true), "en-US")

        for city in CityGPSPreset.allCases {
            XCTAssertEqual(city.defaultLocale, "en-US")
        }

        let aligned = DeviceIdentityEngine.alignIdentity(identity(locale: "ko-KR"), to: .seoul)
        XCTAssertEqual(aligned.timezone, "Asia/Seoul")
        XCTAssertEqual(aligned.region, "KR")
        XCTAssertEqual(aligned.locale, "en-US")

        let chinese = DeviceIdentityEngine.alignIdentity(
            identity(locale: "zh-CN"),
            to: .seoul
        )
        XCTAssertEqual(chinese.timezone, "Asia/Seoul")
        XCTAssertEqual(chinese.region, "KR")
        XCTAssertEqual(chinese.locale, "zh-CN")
    }

    func testHardwareConfigAndAllControlActions() {
        var config = AVDConfigINI()
        config.apply(HardwareSpec(hardwareKeyboard: true))
        XCTAssertEqual(config["hw.keyboard"], "yes")
        XCTAssertEqual(config["hw.keyboard.charmap"], "qwerty2")
        XCTAssertEqual(config["hw.keyboard.lid"], "no")
        XCTAssertEqual(DeviceHardwareAction.allCases.count, 20)
        XCTAssertEqual(Set(DeviceHardwareAction.allCases.map(\.rawValue)).count, 20)
    }

    func testHardwareTextRoutingRecordingAndProtectedGuard() async throws {
        let (root, paths) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = UXControlCenterRunner()
        let service = NexusDroidService(paths: paths, runner: runner)

        try await service.inputHostText(avdName: "UX_AVD", text: "hello world")
        try await service.inputHostText(avdName: "UX_AVD", text: "你好\n世界")
        XCTAssertTrue(runner.contains("input text"))
        XCTAssertTrue(runner.contains("keyevent 279") || runner.contains("keycombination 113 50"))

        let pid = try await service.startScreenRecording(avdName: "UX_AVD", timeLimitSeconds: 30)
        XCTAssertEqual(pid, 4321)
        let output = root.appendingPathComponent("recording.mp4")
        let stopped = try await service.stopScreenRecording(avdName: "UX_AVD", saveTo: output)
        XCTAssertEqual(stopped, output)

        do {
            try await service.sendHardwareAction(avdName: "Pixel_9_API_36_Daily", action: .home)
            XCTFail("protected AVD hardware action unexpectedly succeeded")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("protected"))
        }
    }

    func testManualProxyURIAndMetadataNeverEncodePassword() throws {
        let parsed = try NexusDroidService.parseManualProxyURI("socks5://user:pass@1.2.3.4:1080")
        XCTAssertEqual(parsed.scheme, .socks5)
        XCTAssertEqual(parsed.host, "1.2.3.4")
        XCTAssertEqual(parsed.port, 1080)
        XCTAssertEqual(parsed.username, "user")
        XCTAssertEqual(parsed.password, "pass")

        let plain = try NexusDroidService.parseManualProxyURI("http://5.6.7.8:8080")
        XCTAssertEqual(plain.scheme, .http)
        XCTAssertNil(plain.password)
        for invalid in ["http://host:0", "ftp://host:8080", "http://host name:8080", "http://host:abc"] {
            XCTAssertThrowsError(try NexusDroidService.parseManualProxyURI(invalid), "expected rejection for \(invalid)")
        }

        let node = try ClashNetworkEngine.buildManualProxyNode(from: parsed)
        let yaml = try ClashNetworkEngine().generateFixedIPConfigYAML(boundNodeName: node.name, nodes: [node])
        XCTAssertNoThrow(try ClashNetworkEngine.validateFixedIPConfigYAML(yaml, expectedBoundNode: node.name))

        let summary = ManualProxySummary(scheme: .socks5, host: parsed.host, port: parsed.port, hasAuth: true, username: parsed.username)
        let encoded = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        XCTAssertFalse(encoded.localizedCaseInsensitiveContains("password"))
        XCTAssertFalse(encoded.contains("pass"))
    }

    func testAVDStateRoundTripAndOnlineDeviceFiltering() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for state in [AVDState.stopping, AVDState.error] {
            XCTAssertEqual(try decoder.decode(AVDState.self, from: encoder.encode(state)), state)
        }
        let adbOutput = """
        List of devices attached
        emulator-5554\tdevice
        emulator-5556\toffline
        emulator-5558\tunauthorized
        """
        XCTAssertEqual(ADBController.parseOnlineDeviceSerials(from: adbOutput), ["emulator-5554"])
    }

    func testServiceKeyboardToggleWritesConfig() throws {
        let (root, paths) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }
        let avdDir = paths.avdHome.appendingPathComponent("UX_AVD.avd", isDirectory: true)
        try FileManager.default.createDirectory(at: avdDir, withIntermediateDirectories: true)
        try AVDConfigINI().applying(HardwareSpec(hardwareKeyboard: true)).write(to: avdDir.appendingPathComponent("config.ini"))
        try Data("path=\(avdDir.path)\n".utf8).write(to: paths.avdHome.appendingPathComponent("UX_AVD.ini"))
        try MetadataStore(baseDirectory: paths.appSupportDir, avdHome: paths.avdHome)
            .save(InstanceMetadata(avdName: "UX_AVD", managedByNexusDroid: true))
        let service = NexusDroidService(paths: paths, runner: UXControlCenterRunner())
        try service.enableHardwareKeyboard(avdName: "UX_AVD", enabled: false)
        let config = try AVDConfigINI(url: avdDir.appendingPathComponent("config.ini"))
        XCTAssertEqual(config["hw.keyboard"], "no")
        XCTAssertEqual(config["hw.keyboard.charmap"], "qwerty2")
        XCTAssertEqual(config["hw.keyboard.lid"], "yes")
    }

    func testDisplayNameDefaultsSanitizationAndAll19BrandIcons() throws {
        // 1. All 19 built-in brands resolve to a non-generic DeviceBrandIcon
        for brand in DeviceIdentityEngine.availableBrands {
            let resolved = DeviceBrandIcon.resolve(brand: brand)
            XCTAssertNotEqual(resolved, .generic, "Brand '\(brand)' must map to a dedicated DeviceBrandIcon")
            XCTAssertFalse(resolved.monogram.isEmpty)
            XCTAssertTrue(resolved.accentHex.hasPrefix("#"))
        }
        XCTAssertEqual(DeviceBrandIcon.resolve(avdName: "Pixel_9_API_36_Daily"), .google)
        XCTAssertEqual(DeviceBrandIcon.resolve(brand: "Redmi", model: "K60 Ultra"), .redmi)
        XCTAssertEqual(DeviceBrandIcon.resolve(brand: "RedMagic", model: "9 Pro"), .redmagic)

        // 2. Display name fallback order: custom displayName -> Brand Model -> avdName
        var meta = InstanceMetadata(avdName: "AVD_KR_Seoul", managedByNexusDroid: true)
        XCTAssertEqual(meta.resolvedDisplayName, "AVD_KR_Seoul")
        meta.deviceIdentity = DeviceIdentity(
            brand: "Redmi", manufacturer: "Redmi", model: "K60 Ultra",
            device: "corot", product: "corot", imei: "355386113615557",
            androidID: "abcdef0123456789"
        )
        XCTAssertEqual(meta.resolvedDisplayName, "Redmi K60 Ultra")
        XCTAssertEqual(meta.resolvedBrandIcon, .redmi)

        meta.displayName = InstanceMetadata.sanitizedDisplayName("  Seoul Daily\nInjected  ")
        XCTAssertEqual(meta.resolvedDisplayName, "Seoul DailyInjected")
        meta.customBrandIcon = .samsung
        XCTAssertEqual(meta.resolvedBrandIcon, .samsung)
    }

    func testServiceUpdateDisplayBrandingSyncsConfigAndBlocksProtectedAVD() async throws {
        let (root, paths) = try paths()
        defer { try? FileManager.default.removeItem(at: root) }

        func seed(_ name: String, managed: Bool) throws -> URL {
            let avdDir = paths.avdHome.appendingPathComponent("\(name).avd", isDirectory: true)
            try FileManager.default.createDirectory(at: avdDir, withIntermediateDirectories: true)
            let cfgURL = avdDir.appendingPathComponent("config.ini")
            try AVDConfigINI().applying(HardwareSpec()).write(to: cfgURL)
            try Data("path=\(avdDir.path)\n".utf8).write(to: paths.avdHome.appendingPathComponent("\(name).ini"))
            if managed {
                try MetadataStore(baseDirectory: paths.appSupportDir, avdHome: paths.avdHome)
                    .save(InstanceMetadata(avdName: name, managedByNexusDroid: true))
            }
            return cfgURL
        }

        let managedCfg = try seed("AVD_Rename_Test", managed: true)
        let protectedCfg = try seed("Pixel_9_API_36_Daily", managed: false)
        let protectedBefore = try Data(contentsOf: protectedCfg)

        let runner = UXControlCenterRunner()
        let service = NexusDroidService(
            paths: paths,
            metadataStore: MetadataStore(baseDirectory: paths.appSupportDir, avdHome: paths.avdHome),
            runner: runner
        )

        // 1. Managed AVD rename writes config.ini avd.ini.displayname + sidecar displayName/customBrandIcon + guest device_name
        let updated = try await service.updateDisplayBranding(
            avdName: "AVD_Rename_Test",
            displayName: "Seoul K60 Work",
            customBrandIcon: .redmi
        )
        XCTAssertEqual(updated.effectiveDisplayName, "Seoul K60 Work")
        XCTAssertEqual(updated.effectiveBrandIcon, .redmi)
        let iniAfter = try AVDConfigINI(url: managedCfg)
        XCTAssertEqual(iniAfter.displayName, "Seoul K60 Work")
        XCTAssertEqual(iniAfter["avd.ini.displayname"], "Seoul K60 Work")

        // 2. Reset displayName falls back cleanly to model default / avdName
        let reset = try await service.updateDisplayBranding(
            avdName: "AVD_Rename_Test",
            displayName: nil,
            clearCustomBrandIcon: true
        )
        XCTAssertEqual(reset.effectiveDisplayName, "AVD_Rename_Test")
        XCTAssertNil(reset.metadata.customBrandIcon)

        // 3. Protected AVD is strictly blocked and config.ini remains byte-identical
        do {
            _ = try await service.updateDisplayBranding(avdName: "Pixel_9_API_36_Daily", displayName: "ShouldFail")
            XCTFail("Protected AVD rename must fail")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: protectedCfg), protectedBefore)
    }
}
