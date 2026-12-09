import Foundation
import XCTest
@testable import NexusDroidCore

final class R6RegressionTests: XCTestCase {
    private func temp(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("r6-\(label)-\(UUID().uuidString)", isDirectory: true)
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

    private func makeAVD(_ paths: SDKPaths, name: String, managed: Bool) throws {
        let fm = FileManager.default
        let dir = paths.avdHome.appendingPathComponent("\(name).avd", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try AVDConfigINI().applying(HardwareSpec()).write(to: dir.appendingPathComponent("config.ini"))
        try Data("path=\(dir.path)\npath.rel=avd/\(name).avd\n".utf8)
            .write(to: paths.avdHome.appendingPathComponent("\(name).ini"))
        if managed {
            try MetadataStore(baseDirectory: paths.appSupportDir, avdHome: paths.avdHome)
                .save(InstanceMetadata(avdName: name, managedByNexusDroid: true))
        }
    }

    private func assertProtected(
        _ operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await operation()
            XCTFail("protected operation unexpectedly succeeded", file: file, line: line)
        } catch {
            XCTAssertTrue(
                String(reflecting: error).localizedCaseInsensitiveContains("protected")
                    || error.localizedDescription.localizedCaseInsensitiveContains("protected"),
                "unexpected error: \(String(reflecting: error))",
                file: file,
                line: line
            )
        }
    }

    private func validFixedIPConfig() -> String {
        """
        mode: global
        allow-lan: false
        ipv6: false
        dns:
          enable: true
          enhanced-mode: redir-host
          proxy-server-nameserver:
            - https://223.5.5.5/dns-query
        proxies:
          - name: Node-A
            type: http
            server: proxy.example
            port: 443
        rules:
          - MATCH,GLOBAL
        """
    }

    private func passingReport(
        googleChecks: [GoogleAppCheckResult] = [
            GoogleAppCheckResult(
                name: "Gmail",
                packageName: "com.google.android.gm",
                installed: true,
                launched: true,
                uiVerified: true,
                detail: "ok"
            )
        ],
        identityVerification: IdentityVerificationResult? = IdentityVerificationResult(
            brand: "Acme",
            manufacturer: "Acme",
            model: "Model",
            device: "device",
            serialNo: "serial",
            imei: "355386113615557",
            androidID: "abcdef0123456789",
            locale: "en-SG",
            timezone: "Asia/Singapore",
            serviceScriptBytes: 256,
            allMatched: true
        ),
        heartbeatOK: Bool = true,
        vpnLeakCheck: VPNLeakCheckResult? = VPNLeakCheckResult(
            tun0Up: true,
            ipv6Blocked: true,
            tunnelDNSActive: true,
            guestRouteViaTun0: true,
            details: "ok"
        )
    ) -> EndToEndVerificationReport {
        EndToEndVerificationReport(
            avdName: "managed",
            serial: "emulator-5554",
            timestamp: Date(),
            protectedBaselineOK: true,
            guestMemTotalMB: 3072,
            expectedRAMMB: 3072,
            ramCheckOK: true,
            grpcHeartbeatBefore: 1,
            grpcHeartbeatAfter: 2,
            heartbeatOK: heartbeatOK,
            rootStatus: RootStatus(isRooted: true),
            identityVerification: identityVerification,
            vpnLeakCheck: vpnLeakCheck,
            egress: EgressStatus(ip: "203.0.113.1", country: "SG", city: "Singapore"),
            expectedCountry: "SG",
            countryMatchOK: true,
            clipboardChineseOK: true,
            clipboardEmptyOK: true,
            clipboardPrivacyBlockedOK: true,
            googleChecks: googleChecks,
            hostTelemetry: nil,
            grpcUptimeBeforeMs: 1,
            grpcUptimeAfterMs: 2,
            clipboardLongTextOK: true,
            clipboardReverseMacOK: true,
            vpnReconnectOK: nil,
            googleBlackBoxIncluded: true
        )
    }

    func testR6P001LaunchEscapingAndFailClosedGoogleChecks() async throws {
        let root = try temp("adb-launch")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let runner = MockProcessRunner()
        runner.addRule(
            executableContains: p.adbURL.path,
            argumentContains: "resolve-activity",
            result: ProcessResult(exitCode: 0, stdout: "com.example/O'Hare$HomeActivity\n", stderr: "")
        )
        let adb = ADBController(paths: p, runner: runner)
        try await adb.launchApp(serial: "emulator-5554", package: "com.example")
        let launch = try XCTUnwrap(runner.invocations.first { $0.arguments.contains("start") })
        XCTAssertTrue(launch.arguments.contains("'com.example/O'\\''Hare$HomeActivity'"))

        let errorRunner = MockProcessRunner()
        errorRunner.addRule(
            executableContains: p.adbURL.path,
            argumentContains: "resolve-activity",
            result: ProcessResult(exitCode: 0, stdout: "com.example/.MainActivity\n", stderr: "")
        )
        errorRunner.addRule(
            executableContains: p.adbURL.path,
            argumentContains: "am start",
            result: ProcessResult(exitCode: 0, stdout: "Starting: Intent\nError: Activity not started\n", stderr: "")
        )
        do {
            try await ADBController(paths: p, runner: errorRunner).launchApp(serial: "emulator-5554", package: "com.example")
            XCTFail("exit-zero Error: output unexpectedly passed")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Error:"))
        }

        XCTAssertTrue(ADBController.containsExactPackage("mCurrentFocus=com.google.android.gms/.auth.LoginActivity", package: "com.google.android.gms"))
        XCTAssertFalse(ADBController.containsExactPackage("mCurrentFocus=com.google.android.gm/.MainActivity", package: "com.google.android.gms"))
        XCTAssertFalse(ADBController.isValidGoogleSignInFocus("mCurrentFocus=com.android.settings/.accounts.ChooseAccountActivity", openedAccountsURLInChrome: false))
        XCTAssertTrue(ADBController.isValidGoogleSignInFocus("mCurrentFocus=com.google.android.gms/.auth.uiflows.addaccount.AccountIntroActivity", openedAccountsURLInChrome: false))
        XCTAssertFalse(ADBController.isValidGoogleSignInFocus("mCurrentFocus=com.android.settings/.ChooseAccountActivity", openedAccountsURLInChrome: true))

        let base = passingReport()
        XCTAssertTrue(base.allPassed)
        XCTAssertFalse(passingReport(googleChecks: [GoogleAppCheckResult(name: "Gmail", packageName: "com.google.android.gm", installed: true, launched: true, uiVerified: false, detail: "bad")]).allPassed)
        XCTAssertFalse(passingReport(identityVerification: nil).allPassed)
        XCTAssertFalse(passingReport(heartbeatOK: false).allPassed)
        XCTAssertFalse(passingReport(vpnLeakCheck: VPNLeakCheckResult(tun0Up: true, ipv6Blocked: true, tunnelDNSActive: false, details: "bad")).allPassed)
    }

    func testR6P002AliasesAndProtectedBaselineRollback() async throws {
        let root = try temp("protected-baseline")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try FileManager.default.createDirectory(at: p.avdHome, withIntermediateDirectories: true)
        let protectedDir = p.avdHome.appendingPathComponent("Pixel_9_API_36_Daily.avd", isDirectory: true)
        try FileManager.default.createDirectory(at: protectedDir, withIntermediateDirectories: true)
        let baselineData = Data("baseline-config".utf8)
        try baselineData.write(to: protectedDir.appendingPathComponent("config.ini"))
        try Data("path=\(protectedDir.path)\n".utf8).write(to: p.avdHome.appendingPathComponent("AliasPath.ini"))
        let symlink = p.avdHome.appendingPathComponent("AliasSymlink.avd", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: protectedDir)
        try Data("path=\(symlink.path)\n".utf8).write(to: p.avdHome.appendingPathComponent("AliasSymlink.ini"))

        let manager = AVDManager(paths: p, runner: MockProcessRunner())
        XCTAssertThrowsError(try manager.updateHardware(avdName: "AliasPath", hardware: HardwareSpec()))
        XCTAssertThrowsError(try manager.updateHardware(avdName: "AliasSymlink", hardware: HardwareSpec()))
        // R7-P0-02: APFS case-insensitive alias targeting Pixel_9_API_36_Daily must be rejected!
        await assertProtected { try manager.updateHardware(avdName: "pixel_9_api_36_daily", hardware: HardwareSpec()) }
        await assertProtected { try await manager.deleteInstance(avdName: "pixel_9_api_36_daily") }
        await assertProtected { try await manager.deleteInstance(avdName: "AliasPath") }
        await assertProtected { try await manager.deleteInstance(avdName: "AliasSymlink") }
        XCTAssertEqual(try Data(contentsOf: protectedDir.appendingPathComponent("config.ini")), baselineData)

        let baseline = ProtectedAVDGuard.captureProtectedBaseline(paths: p)
        try Data("mutated-config".utf8).write(to: protectedDir.appendingPathComponent("config.ini"))
        do {
            try ProtectedAVDGuard.verifyProtectedBaseline(baseline)
            XCTFail("mutated protected baseline unexpectedly passed")
        } catch {
            if case NexusDroidError.baselineHashMismatch = error {
                XCTAssertEqual(try Data(contentsOf: protectedDir.appendingPathComponent("config.ini")), Data("baseline-config".utf8))
            } else {
                XCTFail("wrong baseline error: \(String(reflecting: error))")
            }
        }
    }

    func testR6P003AndP004ProtectedLifecycleMCPAndExternalDiscovery() async throws {
        let root = try temp("protected-lifecycle")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try FileManager.default.createDirectory(at: p.avdHome, withIntermediateDirectories: true)
        try makeAVD(p, name: "External_Review_AVD", managed: false)
        let metadata = MetadataStore(baseDirectory: p.appSupportDir, avdHome: p.avdHome)
        let service = NexusDroidService(paths: p, metadataStore: metadata, runner: MockProcessRunner())

        let listed = try await service.listInstances()
        XCTAssertEqual(listed.first?.name, "External_Review_AVD")
        XCTAssertTrue(listed.first?.isProtected == true)

        for name in ["Pixel_9_API_36_Daily", "External_Review_AVD"] {
            await assertProtected { _ = try await service.startInstance(avdName: name, waitForBoot: false) }
            await assertProtected { try await service.stopInstance(avdName: name) }
            await assertProtected { try await service.launchApp(avdName: name, packageName: "com.example.app") }
            await assertProtected { try await service.forceStopApp(avdName: name, packageName: "com.example.app") }
            await assertProtected { try await service.uninstallApp(avdName: name, packageName: "com.example.app") }
            let mcpStart = await MCPServerHandler(service: service).handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"start_instance\",\"arguments\":{\"avdName\":\"\(name)\"}}}")
            let mcpStop = await MCPServerHandler(service: service).handleLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"stop_instance\",\"arguments\":{\"avdName\":\"\(name)\"}}}")
            XCTAssertTrue(mcpStart?.contains("isError") == true)
            XCTAssertTrue(mcpStop?.contains("isError") == true)
        }

        try service.setProtection(avdName: "External_Review_AVD", protected: false)
        let unlockedInstances = try await service.listInstances()
        XCTAssertFalse(unlockedInstances.first?.isProtected ?? true)
        try await service.deleteInstance(avdName: "External_Review_AVD")
        XCTAssertFalse(FileManager.default.fileExists(atPath: p.avdHome.appendingPathComponent("External_Review_AVD.ini").path))
    }

    func testR6P001CloneRejectsProtectedSource() async throws {
        let root = try temp("clone-protected")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let manager = AVDManager(paths: p, runner: MockProcessRunner())
        await assertProtected { _ = try await manager.cloneInstance(sourceName: "Pixel_9_API_36_Daily", newName: "clone") }
        try FileManager.default.createDirectory(at: p.avdHome, withIntermediateDirectories: true)
        try makeAVD(p, name: "External_Review_AVD", managed: false)
        await assertProtected { _ = try await manager.cloneInstance(sourceName: "External_Review_AVD", newName: "clone") }
    }

    func testR6P103ClashValidationRejectsCommentSpoofFakeIPAndMissingBinding() throws {
        let valid = validFixedIPConfig()
        let badConfigs = [
            valid.replacingOccurrences(of: "ipv6: false", with: "# ipv6: false"),
            valid.replacingOccurrences(of: "allow-lan: false", with: "# allow-lan: false"),
            valid.replacingOccurrences(of: "mode: global", with: "# mode: global"),
            valid.replacingOccurrences(of: "  - MATCH,GLOBAL", with: "  # - MATCH,GLOBAL"),
            valid.replacingOccurrences(of: "enhanced-mode: redir-host", with: "enhanced-mode: fake-ip")
        ]
        for bad in badConfigs {
            XCTAssertThrowsError(try ClashNetworkEngine.validateFixedIPConfigYAML(bad, expectedBoundNode: "Node-A"))
        }
        XCTAssertThrowsError(try ClashNetworkEngine.validateFixedIPConfigYAML(valid, expectedBoundNode: "Missing-Node"))
    }

    func testR6P104RollbackJournalFailuresBlockMutationGate() throws {
        let root = try temp("journal-failures")
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("support", isDirectory: true)
        let journal = RollbackJournal(baseDirectory: support, allowedRoots: [support])
        try FileManager.default.createDirectory(at: journal.journalsDirectory, withIntermediateDirectories: true)
        try Data("{ definitely not JSON".utf8).write(to: journal.journalsDirectory.appendingPathComponent("corrupt.json"))
        _ = journal.pendingEntries()
        XCTAssertTrue(journal.hasUnresolvedFailures)
        XCTAssertTrue(journal.unresolvedFailures.contains { $0.contains("corrupt") })

        let outside = root.deletingLastPathComponent().appendingPathComponent("r6-outside-\(UUID().uuidString)")
        let backup = support.appendingPathComponent("backup")
        try Data("backup".utf8).write(to: backup)
        let entry = RollbackJournalEntry(
            operation: "test",
            targetPath: outside.path,
            backupPath: backup.path,
            expectedTargetSHA256: "not-used"
        )
        _ = try journal.begin(entry)
        XCTAssertThrowsError(try journal.recoverPendingJournals())
        XCTAssertTrue(journal.hasUnresolvedFailures)
        XCTAssertTrue(journal.unresolvedFailures.contains { $0.contains("escapes allowed roots") })
        XCTAssertThrowsError(try journal.assertNoUnresolvedFailures())
    }

    func testR6P105ClipboardPrivacyBlocksSymmetrically() {
        let pem = ["-----BEGIN ", "PRIVATE KEY-----"].joined()
        let jwt = ["eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9", "eyJzdWIiOiIxMjM0NTY3ODkwIn0", "signature123"].joined(separator: ".")
        let forbidden = [
            "password=secret",
            "client_secret=a b c",
            "api_key=secret",
            "cookie: session=abc",
            "Authorization: Bearer token-value",
            "Authorization: Basic dXNlcjpwYXNz",
            jwt,
            pem + "\nvalue",
            String(repeating: "x", count: 256 * 1024 + 1)
        ]
        for value in forbidden {
            XCTAssertFalse(ClipboardPrivacyFilter.isAllowed(types: ["public.utf8-plain-text"], text: value), value)
            XCTAssertFalse(ClipboardPrivacyFilter.isAndroidOriginTextAllowed(value), value)
        }
        XCTAssertTrue(ClipboardPrivacyFilter.isAllowed(types: ["public.utf8-plain-text"], text: "safe clipboard"))
        XCTAssertTrue(ClipboardPrivacyFilter.isAndroidOriginTextAllowed("safe clipboard"))
    }

    func testR6P107VPNLeakGuardFailsClosed() {
        let emptyDNS = """
        TUN_LINK=tun0: <UP>
        ROUTE_PROBE=1.1.1.1 dev tun0
        IPV6_CHK=::/0 unreachable
        CONN_TUN=InterfaceName: tun0 DnsAddresses: []
        """
        XCTAssertFalse(ADBController.parseVPNLeakGuardOutput(emptyDNS).allPassed)
        XCTAssertFalse(ADBController.parseVPNLeakGuardOutput("TUN_LINK=tun0 state DOWN\nROUTE_PROBE=1.1.1.1 dev tun0\nIPV6_CHK=::/0 unreachable\nCONN_TUN=InterfaceName: tun0 DnsAddresses: [ /1.1.1.1 ]").allPassed)
        XCTAssertFalse(ADBController.parseVPNLeakGuardOutput("TUN_LINK=tun0: <UP>\nROUTE_PROBE=1.1.1.1 dev wlan0\nIPV6_CHK=::/0 unreachable\nCONN_TUN=InterfaceName: tun0 DnsAddresses: [ /1.1.1.1 ]").allPassed)
    }

    func testR6P108IdentityWriteReadbackAndBristolAlignment() async throws {
        let identity = DeviceIdentity(
            brand: "Acme",
            manufacturer: "Acme Inc",
            model: "Model",
            device: "device",
            product: "product",
            imei: "355386113615557",
            serialNo: "serial",
            androidID: "abcdef0123456789",
            locale: "en-SG",
            timezone: "Asia/Singapore"
        )
        let root = try temp("identity-r6")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let zeroRunner = MockProcessRunner()
        zeroRunner.addRule(executableContains: p.adbURL.path, argumentContains: "shell su", result: ProcessResult(exitCode: 0, stdout: "LATE_WRITE_BYTES=0\nLATE_WRITE_SHA256=\n", stderr: ""))
        do {
            _ = try await DeviceIdentityEngine(adb: ADBController(paths: p, runner: zeroRunner)).applyIdentity(serial: "emulator-5554", identity: identity)
            XCTFail("zero-byte service.d write unexpectedly passed")
        } catch { XCTAssertTrue(String(describing: error).contains("Verification failed")) }

        let mismatchRunner = MockProcessRunner()
        mismatchRunner.addRule(executableContains: p.adbURL.path, argumentContains: "shell su", result: ProcessResult(exitCode: 0, stdout: "BRAND=Wrong\nMANUFACTURER=Wrong\nMODEL=Wrong\nDEVICE=Wrong\nSERIAL=Wrong\nIMEI=000\nAID=wrong\nLOCALE=wrong\nTZ=wrong\nLATE_BYTES=0\n", stderr: ""))
        let mismatch = try await DeviceIdentityEngine(adb: ADBController(paths: p, runner: mismatchRunner)).verifyAppliedIdentity(serial: "emulator-5554", expected: identity)
        XCTAssertFalse(mismatch.allMatched)
        for field in ["ro.product.brand", "ro.product.manufacturer", "ro.product.model", "ro.product.device", "ro.serialno", "persist.radio.imei", "android_id", "persist.sys.locale", "persist.sys.timezone", "service.d/99-nexus-droid-identity-late.sh"] {
            XCTAssertTrue(mismatch.mismatchedFields.contains(field), field)
        }

        let backupURL = root.appendingPathComponent("mumu.json")
        let payload: [String: Any] = ["vms": ["bristol": ["vmName": "Bristol", "device": ["brand": "Acme", "model": "Model", "miit": "", "imei": "355386113615557", "phoneNumber": ""]]]]
        try JSONSerialization.data(withJSONObject: payload).write(to: backupURL)
        let imported = try DeviceIdentityEngine().importMuMuBackup(from: backupURL, city: .bristol)
        XCTAssertEqual(imported.first?.identity.timezone, "Europe/London")
    }

    func testR6P109ClipboardMismatchReportAndRollback() async throws {
        func makePipeline(_ name: String, rollback: Bool) throws -> (URL, SDKPaths, NexusDroidService, ProvisioningOptions) {
            let root = try temp(name)
            let p = paths(root: root)
            let imageDir = p.sdkRoot.appendingPathComponent("system-images/android-33/google_apis_playstore/arm64-v8a", isDirectory: true)
            try FileManager.default.createDirectory(at: imageDir, withIntermediateDirectories: true)
            try Data("ramdisk".utf8).write(to: imageDir.appendingPathComponent("ramdisk.img"))
            try Data("ramdisk".utf8).write(to: imageDir.appendingPathComponent("ramdisk.img.orig"))
            let runner = MockProcessRunner()
            runner.createAVDDirectories = true
            runner.simulatedRunningSerial = "emulator-5554"
            runner.simulatedRunningAVDName = name
            runner.addRule(executableContains: p.adbURL.path, argumentContains: "shell sh", result: ProcessResult(exitCode: 0, stdout: "not-the-probe", stderr: ""))
            let service = NexusDroidService(paths: p, metadataStore: MetadataStore(baseDirectory: p.appSupportDir, avdHome: p.avdHome), runner: runner)
            return (root, p, service, ProvisioningOptions(enableRoot: false, applyIdentity: false, bindVPN: false, alignGPS: false, rollbackOnFailure: rollback))
        }

        let (reportRoot, _, reportService, reportOptions) = try makePipeline("pipeline-mismatch", rollback: false)
        defer { try? FileManager.default.removeItem(at: reportRoot) }
        let report = try await ProvisioningPipelineActor(service: reportService).run(request: AVDCreationRequest(name: "pipeline-mismatch"), options: reportOptions)
        XCTAssertFalse(report.succeeded)
        XCTAssertEqual(report.stages.last?.stage, .verifyClipboard)
        XCTAssertFalse(report.stages.last?.succeeded ?? true)

        let (rollbackRoot, rollbackPaths, rollbackService, rollbackOptions) = try makePipeline("pipeline-rollback", rollback: true)
        defer { try? FileManager.default.removeItem(at: rollbackRoot) }
        do {
            _ = try await ProvisioningPipelineActor(service: rollbackService).run(request: AVDCreationRequest(name: "pipeline-rollback"), options: rollbackOptions)
            XCTFail("rollback-on-failure pipeline unexpectedly returned")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: rollbackPaths.avdHome.appendingPathComponent("pipeline-rollback.avd").path))
        }
    }

    func testR6P203SecretRedactorQuotedSpaces() {
        let redacted = SecretRedactor.redact("password: \"secret phrase\" client_secret=\"a b c\"")
        XCTAssertFalse(redacted.contains("secret phrase"))
        XCTAssertFalse(redacted.contains("a b c"))
        XCTAssertTrue(redacted.contains("<REDACTED>"))
    }

    func testR6GoogleBlackBoxInstalledScreenshotAntiSpoof() async throws {
        let root = try temp("google-black-box")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let runner = MockProcessRunner(defaultResult: ProcessResult(exitCode: 0, stdout: "", stderr: "", stdoutData: Data([0x89, 0x50, 0x4E, 0x47])))
        runner.addRule(
            executableContains: p.adbURL.path,
            argumentContains: "pm list packages",
            result: ProcessResult(
                exitCode: 0,
                stdout: """
                package:com.android.vending
                package:com.google.android.gm
                package:com.google.android.youtube
                package:com.google.android.gms
                package:com.android.chrome
                """,
                stderr: ""
            )
        )
        runner.addRule(
            executableContains: p.adbURL.path,
            argumentContains: "resolve-activity",
            result: ProcessResult(exitCode: 0, stdout: "com.google.android.gm/.MainActivity\n", stderr: "")
        )
        let results = try await ADBController(paths: p, runner: runner)
            .verifyGoogleServicesBlackBox(
                serial: "emulator-5554",
                screenshotDir: root.appendingPathComponent("shots"),
                settleDelaySeconds: 0
            )
        XCTAssertEqual(results.count, 4)
        XCTAssertTrue(results.dropFirst().contains { $0.detail.contains("ANTI-SPOOF") })
    }

    func testR6CoverageSmokeThroughPublicBoundaries() async throws {
        XCTAssertTrue(ADBController.containsActivityLaunchFailure("Error: unable to resolve Intent"))
        XCTAssertTrue(ADBController.containsActivityLaunchFailure("Exception: denied"))
        XCTAssertTrue(ADBController.containsActivityLaunchFailure("does not exist"))
        XCTAssertTrue(ADBController.containsActivityLaunchFailure("permission denial"))
        XCTAssertFalse(ADBController.containsActivityLaunchFailure("Starting: Intent { }"))
        XCTAssertEqual(
            ADBController.parseVPNLeakGuardOutput(
                "TUN=tun0\n::/0 unreachable\nDnsAddresses: [ /1.1.1.1 ]\n"
            ).allPassed,
            true
        )
        XCTAssertFalse(ADBController.isTun0InterfaceUp(in: "TUN_LINK=tun0 state DOWN"))
        XCTAssertFalse(ADBController.hasValidTun0DNSAddresses(in: "InterfaceName: tun0 DnsAddresses: []"))
        XCTAssertTrue(ADBController.hasValidTun0DNSAddresses(in: "DnsAddresses: [ /1.1.1.1, 2001:4860:4860::8888 ]"))
        XCTAssertNotNil(AVDManager.physicalFootprintMB(forPID: Int32(ProcessInfo.processInfo.processIdentifier)))
        XCTAssertEqual(AVDManager.parseSnapshotListOutput("one\n"), [SnapshotInfo(tag: "one")])
        XCTAssertNotNil(AVDManager.decodeEmulatorStatusFrame(EmulatorGRPCClipCodec.wrapGRPCFrame(Data([0x10, 0x01, 0x18, 0x01, 0x30, 0x02]))))

        let root = try temp("facade-coverage")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try makeAVD(p, name: "coverage-avd", managed: true)
        let runner = MockProcessRunner()
        runner.addRule(executableContains: p.adbURL.path, argumentContains: "shell sh", result: ProcessResult(exitCode: 0, stdout: "safe", stderr: ""))
        let adb = ADBController(paths: p, runner: runner)
        let leakJSON = try JSONEncoder().encode(VPNLeakCheckResult(tun0Up: true, ipv6Blocked: true, tunnelDNSActive: true, details: "decoded"))
        XCTAssertTrue(try JSONDecoder().decode(VPNLeakCheckResult.self, from: leakJSON).allPassed)
        XCTAssertTrue(ADBController.isTun0InterfaceUp(in: "tun0 interface UP"))
        do {
            _ = try await adb.checkEgressIP(serial: "emulator-5554")
            XCTFail("empty egress probes unexpectedly passed")
        } catch {}
        let xapk = root.appendingPathComponent("bundle.xapk")
        try Data("zip".utf8).write(to: xapk)
        try await adb.installAPK(serial: "emulator-5554", paths: [xapk])
        let service = NexusDroidService(
            paths: p,
            metadataStore: MetadataStore(baseDirectory: p.appSupportDir, avdHome: p.avdHome),
            runner: runner
        )
        try service.updateHardware(avdName: "coverage-avd", hardware: HardwareSpec(ramMB: 4096))
        XCTAssertThrowsError(try service.updateHardware(avdName: "coverage-avd", hardware: HardwareSpec(ramMB: 512)))
        try service.saveMetadata(InstanceMetadata(avdName: "coverage-avd", managedByNexusDroid: true, notes: "coverage"))
        let identity = DeviceIdentity(brand: "Acme", manufacturer: "Acme", model: "Model", device: "device", product: "product", imei: "355386113615557", androidID: "abcdef0123456789")
        let applied = try await service.applyIdentityAndVerify(avdName: "coverage-avd", identity: identity)
        XCTAssertTrue(applied.allMatched)
        do {
            _ = try await service.runningSerial(for: "coverage-avd")
            XCTFail("stopped AVD unexpectedly had a serial")
        } catch {}
        let host = root.appendingPathComponent("host.yaml")
        try Data("proxies:\n  - name: Node\n    type: http\n    server: example.test\n    port: 443\n".utf8).write(to: host)
        XCTAssertEqual(try service.listHostClashProxies(from: host).count, 1)
        let clone = try await service.cloneInstance(sourceName: "coverage-avd", newName: "coverage-clone")
        XCTAssertEqual(clone.name, "coverage-clone")

        runner.addRule(executableContains: p.sdkManagerURL.path, result: ProcessResult(exitCode: 1, stdout: "", stderr: "sdkmanager failed"))
        do {
            try await service.installSystemImage(packageID: "bad-image")
            XCTFail("failed sdkmanager unexpectedly passed")
        } catch {}

        let googleChecks = try await ADBController(paths: p, runner: runner)
            .verifyGoogleServicesBlackBox(serial: "emulator-5554", settleDelaySeconds: 0)
        XCTAssertEqual(googleChecks.count, 4)
        let mcp = MCPServerHandler(service: service)
        let notification = await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")
        let missingTool = await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{}}")
        let unknownTool = await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"unknown\"}}")
        let badGPS = await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"set_gps\",\"arguments\":{\"avdName\":\"coverage-avd\",\"city\":\"bad\"}}}")
        XCTAssertNil(notification)
        XCTAssertTrue((missingTool ?? "").contains("-32602"))
        XCTAssertTrue((unknownTool ?? "").contains("isError"))
        XCTAssertTrue((badGPS ?? "").contains("isError"))

        XCTAssertTrue(SecretRedactor.redact("Cookie: sid=abc; Authorization: Basic dXNlcjpwYXNz https://u:p@example.test?token=x").contains("<REDACTED>"))
    }

    func testR8P101ManualProxyValidationRejectsNewlinesAndControlChars() {
        XCTAssertThrowsError(try ManualProxyConfig(scheme: .socks5, host: "1.2.3.4\nrules:", port: 1080).validated())
        XCTAssertThrowsError(try ManualProxyConfig(scheme: .socks5, host: "1.2.3.4", port: 1080, username: "alice\nbob").validated())
        XCTAssertThrowsError(try ManualProxyConfig(scheme: .socks5, host: "1.2.3.4", port: 1080, password: "p\rq").validated())
        XCTAssertThrowsError(try ManualProxyConfig(scheme: .socks5, host: "1.2.3.4", port: 1080, label: "lbl\u{0000}x").validated())
        XCTAssertNoThrow(try ManualProxyConfig(scheme: .socks5, host: "proxy.example.test", port: 1080, username: "alice", password: "safe-pass", label: "Custom KR").validated())
    }

    func testR8P103ClashYAMLRejectsBlockScalarsAndQuotedDuplicateKeys() {
        let blockScalarYAML = """
        mode: rule
        allow-lan: false
        ipv6: false
        dns: |
          enable: true
          enhanced-mode: fake-ip
        proxies:
          - name: NodeA
            type: socks5
            server: 1.2.3.4
            port: 1080
        rules:
          - MATCH,NodeA
        """
        XCTAssertThrowsError(try ClashNetworkEngine.validateFixedIPConfigYAML(blockScalarYAML, expectedBoundNode: "NodeA"))

        let quotedDupYAML = """
        mode: rule
        "mode": direct
        allow-lan: false
        ipv6: false
        dns:
          enable: true
          enhanced-mode: fake-ip
          proxy-server-nameserver:
            - 1.1.1.1
        proxies:
          - name: NodeA
            type: socks5
            server: 1.2.3.4
            port: 1080
        rules:
          - MATCH,NodeA
        """
        XCTAssertThrowsError(try ClashNetworkEngine.validateFixedIPConfigYAML(quotedDupYAML, expectedBoundNode: "NodeA"))

        let singleQuotedDupDNS = """
        mode: rule
        allow-lan: false
        ipv6: false
        'dns':
          enable: true
          enhanced-mode: fake-ip
          proxy-server-nameserver:
            - 1.1.1.1
        dns:
          enable: false
        proxies:
          - name: NodeA
            type: socks5
            server: 1.2.3.4
            port: 1080
        rules:
          - MATCH,NodeA
        """
        XCTAssertThrowsError(try ClashNetworkEngine.validateFixedIPConfigYAML(singleQuotedDupDNS, expectedBoundNode: "NodeA"))
    }

    func testR8P105LaunchDetachedRedactsSecretsSplitAcrossPipeChunksAndEOL() throws {
        let root = try temp("r8-detached-redaction")
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("detached.log")
        let runner = SystemProcessRunner()
        let marker = "split" + "chunk" + "value"
        let spaced = "my" + " spaced" + " pass"
        let cmd = "printf 'token=split'; sleep 0.08; printf 'chunkvalue\\n'; printf 'password=my spaced pass\\n'"
        let pid = try runner.launchDetached(
            executable: "/bin/sh",
            arguments: ["-c", cmd],
            logFileURL: logURL
        )
        XCTAssertGreaterThan(pid, 0)
        // Wait for child process and async pipe EOF flush
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if let data = try? Data(contentsOf: logURL),
               let content = String(data: data, encoding: .utf8),
               content.components(separatedBy: "<REDACTED>").count >= 3 {
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let logged = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertFalse(logged.contains(marker), "Secret split across pipe chunks leaked into log: \(logged)")
        XCTAssertFalse(logged.contains(spaced), "Unquoted spaced password leaked into log: \(logged)")
        XCTAssertTrue(logged.contains("token=<REDACTED>"), "Expected redacted token in log: \(logged)")
        XCTAssertTrue(logged.contains("password=<REDACTED>"), "Expected redacted password in log: \(logged)")
        let attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testR8P001ServiceStartClipboardSyncBlocksProtectedAVD() throws {
        let root = try temp("r8-clip-protected")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try makeAVD(p, name: "Pixel_9_API_36_Daily", managed: false)
        let service = NexusDroidService(
            paths: p,
            metadataStore: MetadataStore(baseDirectory: p.appSupportDir, avdHome: p.avdHome),
            runner: MockProcessRunner()
        )
        XCTAssertThrowsError(try service.startClipboardSync(avdName: "Pixel_9_API_36_Daily", serial: "emulator-5554"))
        XCTAssertThrowsError(try service.startClipboardSync(avdName: "pixel_9_api_36_daily", serial: "emulator-5554"))
    }

    func testV011StopInstanceWaitsForQEMUExitAfterADBDisappears() async throws {
        let root = try temp("v011-stop-waits-qemu")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try makeAVD(p, name: "AVD_Stop_Wait", managed: true)

        final class SharedState: @unchecked Sendable {
            let lock = NSLock()
            var adbKilled = false
            var qemuPollsAfterKill = 0
            var signals: [(Int32, Int32)] = []
        }
        let shared = SharedState()

        let runner = MockProcessRunner(defaultResult: ProcessResult(exitCode: 0, stdout: "", stderr: ""))
        runner.dynamicHandler = { executable, arguments, _ in
            guard executable == p.adbURL.path else { return nil }
            if arguments == ["devices"] {
                let killed = shared.lock.withLock { shared.adbKilled }
                let out = killed ? "List of devices attached\n" : "List of devices attached\nemulator-5554\tdevice\n"
                return ProcessResult(exitCode: 0, stdout: out, stderr: "")
            }
            if arguments == ["-s", "emulator-5554", "emu", "avd", "name"] {
                return ProcessResult(exitCode: 0, stdout: "AVD_Stop_Wait\nOK\n", stderr: "")
            }
            if arguments == ["-s", "emulator-5554", "emu", "kill"] {
                shared.lock.withLock { shared.adbKilled = true }
                return ProcessResult(exitCode: 0, stdout: "OK\n", stderr: "")
            }
            return nil
        }

        let manager = AVDManager(
            paths: p,
            metadata: MetadataStore(baseDirectory: p.appSupportDir, avdHome: p.avdHome),
            runner: runner
        )
        manager.stopPollIntervalMilliseconds = 20
        manager.stopGracefulTimeoutSeconds = 2
        manager.liveTelemetryOverride = {
            shared.lock.withLock {
                if shared.adbKilled {
                    shared.qemuPollsAfterKill += 1
                    if shared.qemuPollsAfterKill >= 3 {
                        return [:]
                    }
                }
                return ["AVD_Stop_Wait": HostProcessTelemetry(pid: 41414, rssMB: 1200, physFootprintMB: 1400, cpuPercent: 5)]
            }
        }
        manager.processSignalHandler = { pid, sig in
            shared.lock.withLock { shared.signals.append((pid, sig)) }
            return 0
        }

        try await manager.stopInstance(avdName: "AVD_Stop_Wait")

        let (polls, signals) = shared.lock.withLock { (shared.qemuPollsAfterKill, shared.signals) }
        XCTAssertGreaterThanOrEqual(polls, 3, "stopInstance returned before QEMU exited")
        XCTAssertTrue(signals.isEmpty, "Graceful QEMU exit should not require SIGTERM/SIGKILL, got: \(signals)")
    }

    func testV011StopInstanceStopsBootingAVDViaPIDAndEscalatesToSIGKILL() async throws {
        let root = try temp("v011-stop-booting-pid")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try makeAVD(p, name: "AVD_Booting_Stop", managed: true)

        final class SharedState: @unchecked Sendable {
            let lock = NSLock()
            var alive = true
            var signals: [(Int32, Int32)] = []
        }
        let shared = SharedState()

        let runner = MockProcessRunner(defaultResult: ProcessResult(exitCode: 0, stdout: "List of devices attached\n", stderr: ""))
        let manager = AVDManager(
            paths: p,
            metadata: MetadataStore(baseDirectory: p.appSupportDir, avdHome: p.avdHome),
            runner: runner
        )
        manager.stopPollIntervalMilliseconds = 20
        manager.stopGracefulTimeoutSeconds = 0.08
        manager.stopSignalTimeoutSeconds = 0.08
        manager.liveTelemetryOverride = {
            let alive = shared.lock.withLock { shared.alive }
            return alive
                ? ["AVD_Booting_Stop": HostProcessTelemetry(pid: 42424, rssMB: 800, physFootprintMB: 900, cpuPercent: 20)]
                : [:]
        }
        manager.processSignalHandler = { pid, sig in
            shared.lock.withLock {
                shared.signals.append((pid, sig))
                if sig == SIGKILL {
                    shared.alive = false
                }
            }
            return 0
        }

        try await manager.stopInstance(avdName: "AVD_Booting_Stop")

        let signals = shared.lock.withLock { shared.signals }
        XCTAssertTrue(signals.contains { $0.0 == 42424 && $0.1 == SIGTERM }, "Expected SIGTERM for booting QEMU PID: \(signals)")
        XCTAssertTrue(signals.contains { $0.0 == 42424 && $0.1 == SIGKILL }, "Expected SIGKILL escalation when SIGTERM ignored: \(signals)")
    }

    func testV011ExternalShutdownNeverRegressesRunningAVDToBooting() async throws {
        let root = try temp("v011-shutdown-no-booting")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try makeAVD(p, name: "AVD_Lifecycle", managed: true)

        final class PhaseState: @unchecked Sendable {
            let lock = NSLock()
            var adbOnline = true
            var bootCompleted = true
            var qemuPID: Int32? = 55555
        }
        let phase = PhaseState()

        let runner = MockProcessRunner(defaultResult: ProcessResult(exitCode: 0, stdout: "", stderr: ""))
        runner.dynamicHandler = { executable, arguments, _ in
            guard executable == p.adbURL.path else { return nil }
            let (online, booted) = phase.lock.withLock { (phase.adbOnline, phase.bootCompleted) }
            if arguments == ["devices"] {
                return ProcessResult(
                    exitCode: 0,
                    stdout: online ? "List of devices attached\nemulator-5554\tdevice\n" : "List of devices attached\n",
                    stderr: ""
                )
            }
            if arguments == ["-s", "emulator-5554", "emu", "avd", "name"] {
                return ProcessResult(exitCode: 0, stdout: "AVD_Lifecycle\nOK\n", stderr: "")
            }
            if arguments.contains("sys.boot_completed") {
                return ProcessResult(exitCode: 0, stdout: booted ? "1\n" : "0\n", stderr: "")
            }
            return nil
        }

        let manager = AVDManager(
            paths: p,
            metadata: MetadataStore(baseDirectory: p.appSupportDir, avdHome: p.avdHome),
            runner: runner
        )
        manager.liveTelemetryOverride = {
            guard let pid = phase.lock.withLock({ phase.qemuPID }) else { return [:] }
            return ["AVD_Lifecycle": HostProcessTelemetry(pid: pid, rssMB: 1500, physFootprintMB: 1800, cpuPercent: 12)]
        }

        let p1 = try await manager.listInstances().first { $0.name == "AVD_Lifecycle" }
        XCTAssertEqual(p1?.state, .running)

        phase.lock.withLock { phase.adbOnline = false }
        let p2 = try await manager.listInstances().first { $0.name == "AVD_Lifecycle" }
        XCTAssertEqual(p2?.state, .stopping, "Previously running QEMU flushing snapshot must report .stopping, NEVER .booting")

        phase.lock.withLock { phase.qemuPID = nil }
        let p3 = try await manager.listInstances().first { $0.name == "AVD_Lifecycle" }
        XCTAssertEqual(p3?.state, .stopped)

        phase.lock.withLock { phase.qemuPID = 66666 }
        let p4 = try await manager.listInstances().first { $0.name == "AVD_Lifecycle" }
        XCTAssertEqual(p4?.state, .booting)
    }

    func testV011WaitForBootCompletedAbortsOnQEMUExitAndTaskCancellation() async throws {
        let root = try temp("v011-wait-boot-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        let runner = MockProcessRunner(defaultResult: ProcessResult(exitCode: 0, stdout: "0\n", stderr: ""))
        let adb = ADBController(paths: p, runner: runner)

        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var checks = 0
        }
        let counter = Counter()
        let t0 = Date()
        do {
            try await adb.waitForBootCompleted(serial: "emulator-5554", timeout: 60) {
                counter.lock.withLock {
                    counter.checks += 1
                    return counter.checks == 1
                }
            }
            XCTFail("waitForBootCompleted should abort when QEMU process exits")
        } catch let error as NexusDroidError {
            XCTAssertTrue(error.localizedDescription.contains("exited before boot completed"))
            XCTAssertLessThan(Date().timeIntervalSince(t0), 3.0)
        }

        let t1 = Date()
        let bootTask = Task {
            try await adb.waitForBootCompleted(serial: "emulator-5554", timeout: 60) { true }
        }
        try await Task.sleep(for: .milliseconds(80))
        bootTask.cancel()
        do {
            try await bootTask.value
            XCTFail("waitForBootCompleted should throw CancellationError on cancel")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(t1), 3.0)
        }
    }

    func testV011DisplayLocaleEnforcesStrictEnZhAndSystemLocalesAndConfig() async throws {
        XCTAssertEqual(DeviceIdentityEngine.parsePrimaryLocaleFromConfiguration("mConfiguration={1.0 310mcc260mnc [ko_KR,en_US] ldltr}"), "ko-KR")
        XCTAssertEqual(DeviceIdentityEngine.parsePrimaryLocaleFromConfiguration("mConfiguration={1.0 310mcc260mnc [zh_CN_#Hans] ldltr}"), "zh-CN")
        XCTAssertEqual(DeviceIdentityEngine.parsePrimaryLocaleFromConfiguration("mConfiguration={1.0 310mcc260mnc [en_US] ldltr}"), "en-US")

        let root = try temp("v011-display-locale")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)

        // 1. Verify verifyAppliedIdentity rejects residual ko-KR in system_locales or mConfiguration
        let staleRunner = MockProcessRunner(defaultResult: ProcessResult(
            exitCode: 0,
            stdout: """
            BRAND=Redmi
            MANUFACTURER=Redmi
            MODEL=K60 Ultra
            DEVICE=corot
            SERIAL=S123
            IMEI=355386113615557
            AID=abcdef0123456789
            LOCALE=en-US
            SYS_LOCALES=ko-KR
            CONFIG_LINE=mConfiguration={1.0 [ko_KR] ldltr}
            TZ=Asia/Seoul
            LATE_BYTES=360
            """,
            stderr: ""
        ))
        let engine = DeviceIdentityEngine(adb: ADBController(paths: p, runner: staleRunner))
        let id = DeviceIdentity(
            brand: "Redmi", manufacturer: "Redmi", model: "K60 Ultra",
            device: "corot", product: "corot", imei: "355386113615557",
            serialNo: "S123", androidID: "abcdef0123456789",
            locale: "ko-KR", timezone: "Asia/Seoul"
        )
        let badCheck = try await engine.verifyAppliedIdentity(serial: "emulator-5554", expected: id)
        XCTAssertFalse(badCheck.allMatched)
        XCTAssertTrue(badCheck.mismatchedFields.contains("settings.system_locales"))
        XCTAssertTrue(badCheck.mismatchedFields.contains("activity.mConfiguration.locales"))

        // 2. Verify enforceDisplayLocaleIfNeeded heals ko-KR -> en-US (with system_locales + stop&&start soft restart)
        final class LocaleState: @unchecked Sendable {
            let lock = NSLock()
            var prop = "ko-KR"
            var sys = "ko-KR"
            var cfg = "[ko_KR]"
            var softRestarted = false
        }
        let state = LocaleState()
        let healRunner = MockProcessRunner(defaultResult: ProcessResult(exitCode: 0, stdout: "", stderr: ""))
        healRunner.dynamicHandler = { executable, arguments, stdinData in
            guard executable == p.adbURL.path else { return nil }
            let stdinText = stdinData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if arguments.contains("sys.boot_completed") {
                return ProcessResult(exitCode: 0, stdout: "1\n", stderr: "")
            }
            if arguments.contains("pm") && arguments.contains("path") {
                return ProcessResult(exitCode: 0, stdout: "package:/system/framework/framework-res.apk\n", stderr: "")
            }
            if stdinText.contains("PROP_LOCALE=") {
                let (pr, sy, cf) = state.lock.withLock { (state.prop, state.sys, state.cfg) }
                return ProcessResult(exitCode: 0, stdout: "PROP_LOCALE=\(pr)\nSYS_LOCALES=\(sy)\nCONFIG_LINE=mConfiguration={1.0 \(cf) ldltr}\n", stderr: "")
            }
            if stdinText.contains("settings put system system_locales 'en-US'") {
                state.lock.withLock {
                    state.prop = "en-US"
                    state.sys = "en-US"
                }
                return ProcessResult(exitCode: 0, stdout: "", stderr: "")
            }
            if stdinText.contains("stop && start") {
                state.lock.withLock {
                    state.cfg = "[en_US]"
                    state.softRestarted = true
                }
                return ProcessResult(exitCode: 0, stdout: "", stderr: "")
            }
            return nil
        }
        let healEngine = DeviceIdentityEngine(adb: ADBController(paths: p, runner: healRunner))
        let result = try await healEngine.enforceDisplayLocaleIfNeeded(serial: "emulator-5554", targetLocale: "ko-KR", allowZygoteSoftRestart: true)
        XCTAssertEqual(result.propLocale, "en-US")
        XCTAssertEqual(result.systemLocales, "en-US")
        XCTAssertEqual(result.configLocale, "en-US")
        XCTAssertTrue(result.softRestarted)
    }

    func testR10P101StartRefusesWhileStoppingAndStopNeverSignalsReplacementPID() async throws {
        let root = try temp("r10-pid-generation")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try makeAVD(p, name: "AVD_Race", managed: true)

        final class RaceState: @unchecked Sendable {
            let lock = NSLock()
            var livePID: Int32? = 70001
            var polls = 0
            var signals: [(Int32, Int32)] = []
        }
        let state = RaceState()

        let runner = MockProcessRunner(defaultResult: ProcessResult(exitCode: 0, stdout: "List of devices attached\n", stderr: ""))
        let manager = AVDManager(
            paths: p,
            metadata: MetadataStore(baseDirectory: p.appSupportDir, avdHome: p.avdHome),
            runner: runner
        )
        manager.stopPollIntervalMilliseconds = 20
        manager.stopGracefulTimeoutSeconds = 0.2
        manager.stopSignalTimeoutSeconds = 0.2
        manager.liveTelemetryOverride = {
            state.lock.withLock {
                guard let pid = state.livePID else { return [:] }
                return ["AVD_Race": HostProcessTelemetry(pid: pid, rssMB: 1000, physFootprintMB: 1200, cpuPercent: 5)]
            }
        }
        manager.processSignalHandler = { pid, sig in
            state.lock.withLock {
                state.signals.append((pid, sig))
                if pid == 70001 {
                    // Simulate old PID 70001 exiting and a new replacement PID 70002 immediately taking over
                    state.livePID = 70002
                }
            }
            return 0
        }

        // Subtest A: startInstance refuses when a live QEMU PID already exists (even without ADB online)
        do {
            _ = try await manager.startInstance(avdName: "AVD_Race", waitForBoot: false)
            XCTFail("startInstance must refuse while live QEMU PID exists")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("live QEMU process"))
        }

        // Subtest B: startInstance refuses when a fresh stopping marker exists
        let stateDir = p.appSupportDir.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let nowTS = Int(Date().timeIntervalSince1970)
        try Data("70001:\(nowTS)".utf8).write(to: stateDir.appendingPathComponent("stopping-AVD_Race.pid"))
        do {
            _ = try await manager.startInstance(avdName: "AVD_Race", waitForBoot: false)
            XCTFail("startInstance must refuse while stopping marker is active")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("currently stopping"))
        }
        try? FileManager.default.removeItem(at: stateDir.appendingPathComponent("stopping-AVD_Race.pid"))

        // Subtest C: stopInstance pins PID 70001 and NEVER signals replacement PID 70002
        try await manager.stopInstance(avdName: "AVD_Race")
        let signals = state.lock.withLock { state.signals }
        XCTAssertTrue(signals.contains { $0.0 == 70001 && $0.1 == SIGTERM })
        XCTAssertFalse(signals.contains { $0.0 == 70002 }, "stopInstance must NEVER signal replacement PID 70002: \(signals)")
    }

    func testR10P103LocaleEnforcementNonRootFallbackAndFailClosedOnEmptyConfigLine() async throws {
        let root = try temp("r10-locale-failclosed")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)

        let id = DeviceIdentity(
            brand: "Redmi", manufacturer: "Redmi", model: "K60 Ultra",
            device: "corot", product: "corot", imei: "355386113615557",
            serialNo: "S123", androidID: "abcdef0123456789",
            locale: "en-US", timezone: "Asia/Seoul"
        )

        // Subtest A: verifyAppliedIdentity MUST fail closed when CONFIG_LINE is empty or unparseable
        for badConfig in ["", "unparseable-no-brackets"] {
            let runner = MockProcessRunner(defaultResult: ProcessResult(
                exitCode: 0,
                stdout: """
                BRAND=Redmi
                MANUFACTURER=Redmi
                MODEL=K60 Ultra
                DEVICE=corot
                SERIAL=S123
                IMEI=355386113615557
                AID=abcdef0123456789
                LOCALE=en-US
                SYS_LOCALES=en-US
                CONFIG_LINE=\(badConfig)
                TZ=Asia/Seoul
                LATE_BYTES=360
                """,
                stderr: ""
            ))
            let engine = DeviceIdentityEngine(adb: ADBController(paths: p, runner: runner))
            let check = try await engine.verifyAppliedIdentity(serial: "emulator-5554", expected: id)
            XCTAssertFalse(check.allMatched, "Empty/unparseable CONFIG_LINE must fail closed")
            XCTAssertTrue(check.mismatchedFields.contains("activity.mConfiguration.locales"))
        }

        // Subtest B: Non-rooted AVD (su fails -> falls back to non-root `adb shell sh` to write system_locales)
        final class NonRootState: @unchecked Sendable {
            let lock = NSLock()
            var sysLocale = "ko-KR"
            var usedNonRootApply = false
        }
        let nonRoot = NonRootState()
        let nonRootRunner = MockProcessRunner(defaultResult: ProcessResult(exitCode: 0, stdout: "", stderr: ""))
        nonRootRunner.dynamicHandler = { executable, arguments, stdinData in
            guard executable == p.adbURL.path else { return nil }
            let stdinText = stdinData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if arguments.contains("su") {
                return ProcessResult(exitCode: 127, stdout: "", stderr: "/system/bin/sh: su: inaccessible or not found")
            }
            if arguments.contains("sh") {
                if stdinText.contains("PROP_LOCALE=") {
                    let sys = nonRoot.lock.withLock { nonRoot.sysLocale }
                    return ProcessResult(
                        exitCode: 0,
                        stdout: "PROP_LOCALE=en-US\nSYS_LOCALES=\(sys)\nCONFIG_LINE=mGlobalConfig={1.0 [en_US] ldltr}\n",
                        stderr: ""
                    )
                }
                if stdinText.contains("settings put system system_locales 'en-US'") {
                    nonRoot.lock.withLock {
                        nonRoot.sysLocale = "en-US"
                        nonRoot.usedNonRootApply = true
                    }
                    return ProcessResult(exitCode: 0, stdout: "", stderr: "")
                }
            }
            return nil
        }
        let nonRootEngine = DeviceIdentityEngine(adb: ADBController(paths: p, runner: nonRootRunner))
        let res = try await nonRootEngine.enforceDisplayLocaleIfNeeded(serial: "emulator-5554", targetLocale: "en-US", allowZygoteSoftRestart: true)
        XCTAssertEqual(res.systemLocales, "en-US")
        XCTAssertFalse(res.softRestarted)
        XCTAssertTrue(nonRoot.lock.withLock { nonRoot.usedNonRootApply })

        // Subtest C: Rooted AVD where CONFIG_LINE stays empty/unparseable MUST fail closed (throw verificationFailed)
        let brokenCfgRunner = MockProcessRunner(defaultResult: ProcessResult(exitCode: 0, stdout: "", stderr: ""))
        brokenCfgRunner.dynamicHandler = { executable, arguments, stdinData in
            guard executable == p.adbURL.path else { return nil }
            let stdinText = stdinData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if stdinText.contains("PROP_LOCALE=") {
                return ProcessResult(exitCode: 0, stdout: "PROP_LOCALE=en-US\nSYS_LOCALES=en-US\nCONFIG_LINE=\n", stderr: "")
            }
            return ProcessResult(exitCode: 0, stdout: "", stderr: "")
        }
        let brokenCfgEngine = DeviceIdentityEngine(adb: ADBController(paths: p, runner: brokenCfgRunner))
        do {
            _ = try await brokenCfgEngine.enforceDisplayLocaleIfNeeded(serial: "emulator-5554", targetLocale: "en-US", allowZygoteSoftRestart: false)
            XCTFail("Empty CONFIG_LINE must fail closed instead of returning success")
        } catch let error as NexusDroidError {
            XCTAssertTrue(error.localizedDescription.contains("Display locale enforcement failed"))
        }
    }

    func testR10P201ExpiredEmptyStoppingMarkerAutoClearsAndDoesNotShadowStart() async throws {
        let root = try temp("r10-ttl-marker")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = paths(root: root)
        try makeAVD(p, name: "AVD_TTL", managed: true)

        let stateDir = p.appSupportDir.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let markerURL = stateDir.appendingPathComponent("stopping-AVD_TTL.pid")
        let expiredTS = Int(Date().timeIntervalSince1970) - 120
        try Data("0:\(expiredTS)".utf8).write(to: markerURL)

        let runner = MockProcessRunner(defaultResult: ProcessResult(exitCode: 0, stdout: "List of devices attached\n", stderr: ""))
        let manager = AVDManager(
            paths: p,
            metadata: MetadataStore(baseDirectory: p.appSupportDir, avdHome: p.avdHome),
            runner: runner
        )
        manager.stoppingMarkerTTLSeconds = 10
        manager.liveTelemetryOverride = { [:] }

        let inst = try await manager.listInstances().first { $0.name == "AVD_TTL" }
        XCTAssertEqual(inst?.state, .stopped, "Expired PID-less stopping marker must auto-clear and report .stopped")
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path), "Expired stopping marker file should be removed")
    }
}
