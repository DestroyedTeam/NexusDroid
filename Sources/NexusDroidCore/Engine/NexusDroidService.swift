import Foundation

public struct EndToEndVerificationReport: Codable, Equatable, Sendable {
    public let avdName: String
    public let serial: String
    public let timestamp: Date
    public let protectedBaselineOK: Bool
    public let guestMemTotalMB: Int?
    public let expectedRAMMB: Int
    public let ramCheckOK: Bool
    public let grpcHeartbeatBefore: Int64?
    public let grpcHeartbeatAfter: Int64?
    public let heartbeatOK: Bool
    public let rootStatus: RootStatus
    public let identityVerification: IdentityVerificationResult?
    public let vpnLeakCheck: VPNLeakCheckResult?
    public let egress: EgressStatus?
    public let expectedCountry: String?
    public let countryMatchOK: Bool
    public let clipboardChineseOK: Bool
    public let clipboardEmptyOK: Bool
    public let clipboardPrivacyBlockedOK: Bool
    public let googleChecks: [GoogleAppCheckResult]
    public let hostTelemetry: HostProcessTelemetry?
    public let grpcUptimeBeforeMs: Int64?
    public let grpcUptimeAfterMs: Int64?
    public let clipboardLongTextOK: Bool
    public let clipboardReverseMacOK: Bool
    public let vpnReconnectOK: Bool?
    public let googleBlackBoxIncluded: Bool

    public var allPassed: Bool {
        let googleOK = !googleBlackBoxIncluded || (!googleChecks.isEmpty && googleChecks.allSatisfy(\.uiVerified))
        let reconnectOK = vpnReconnectOK ?? true
        return protectedBaselineOK
            && ramCheckOK
            && heartbeatOK
            && rootStatus.isRooted
            && (identityVerification?.allMatched ?? false)
            && (vpnLeakCheck?.allPassed ?? false)
            && countryMatchOK
            && clipboardChineseOK
            && clipboardEmptyOK
            && clipboardLongTextOK
            && clipboardReverseMacOK
            && clipboardPrivacyBlockedOK
            && reconnectOK
            && googleOK
    }
}

/// The single high-level facade consumed by `NexusDroidApp` (SwiftUI), `nexus-droid` (CLI), and `MCPServerHandler`.
/// Enforces unified `ProtectedAVDGuard`, AVD name validation, before/after SHA-256 baseline gates,
/// and crash-recovery `RollbackJournal` on startup (F-P0-001, RUNTIME-F-03, RELEASE-P1-02).
public final class NexusDroidService: @unchecked Sendable {
    public let paths: SDKPaths
    public let metadataStore: MetadataStore
    public let rollbackJournal: RollbackJournal
    public let adb: ADBController
    public let avdManager: AVDManager
    public let deviceIdentity: DeviceIdentityEngine
    public let magisk: MagiskRootEngine
    public let clash: ClashNetworkEngine
    public let clipboard: ClipboardSyncEngine
    public let windowTiler: WindowTiler
    public private(set) var startupRecoveryReport: RollbackRecoveryReport?
    public private(set) var startupRecoveryError: String?

    public init(
        paths: SDKPaths = SDKLocator.detect(),
        metadataStore: MetadataStore? = nil,
        runner: any ProcessRunning = SystemProcessRunner.shared
    ) {
        self.paths = paths
        self.metadataStore = metadataStore ?? MetadataStore(baseDirectory: paths.appSupportDir)
        self.rollbackJournal = RollbackJournal(baseDirectory: paths.appSupportDir)
        self.adb = ADBController(paths: paths, runner: runner)
        self.avdManager = AVDManager(paths: paths, metadata: self.metadataStore, runner: runner)
        self.deviceIdentity = DeviceIdentityEngine(adb: self.adb)
        self.magisk = MagiskRootEngine(paths: paths, adb: self.adb, runner: runner, journal: self.rollbackJournal)
        self.clash = ClashNetworkEngine(paths: paths, adb: self.adb, runner: runner)
        self.clipboard = ClipboardSyncEngine(adb: self.adb, runner: runner)
        self.windowTiler = WindowTiler()
        self.startupRecoveryReport = nil
        self.startupRecoveryError = nil

        // Automatic startup crash recovery for any open ramdisk patch journals (RELEASE-P1-02)
        do {
            self.startupRecoveryReport = try self.rollbackJournal.recoverPendingJournals()
        } catch {
            self.startupRecoveryError = SecretRedactor.redact(error.localizedDescription)
        }
    }

    // MARK: - Unified Protection & Integrity Gates (F-P0-001 / RUNTIME-F-03)

    public func assertMutable(_ avdName: String) throws {
        try ProtectedAVDGuard.validateAVDName(avdName)
        guard !metadataStore.isProtected(avdName, avdHome: paths.avdHome) else {
            throw NexusDroidError.protectedAVD(avdName)
        }
    }

    public func assertJournalHealthy() throws {
        if let startupRecoveryError {
            throw NexusDroidError.commandFailed(command: "rollback recovery", exitCode: 1, stderr: startupRecoveryError)
        }
        try rollbackJournal.assertNoUnresolvedFailures()
    }

    public func setProtection(avdName: String, protected isProtected: Bool) throws {
        try metadataStore.setProtection(avdName: avdName, protected: isProtected)
    }

    private func withProtectedBaselineGate<T>(_ body: () async throws -> T) async throws -> T {
        let baseline = ProtectedAVDGuard.captureProtectedBaseline(
            paths: paths,
            protectedNames: metadataStore.allProtectedAVDNames(in: paths.avdHome)
        )
        do {
            let result = try await body()
            try ProtectedAVDGuard.verifyProtectedBaseline(baseline)
            return result
        } catch let operationError {
            do {
                try ProtectedAVDGuard.verifyProtectedBaseline(baseline)
            } catch let baselineError {
                throw NexusDroidError.verificationFailed(
                    "Protected baseline verification failed after operation error: \(baselineError.localizedDescription); original error: \(operationError.localizedDescription)"
                )
            }
            throw operationError
        }
    }

    private func withProtectedBaselineGateSync<T>(_ body: () throws -> T) throws -> T {
        let baseline = ProtectedAVDGuard.captureProtectedBaseline(
            paths: paths,
            protectedNames: metadataStore.allProtectedAVDNames(in: paths.avdHome)
        )
        do {
            let result = try body()
            try ProtectedAVDGuard.verifyProtectedBaseline(baseline)
            return result
        } catch let operationError {
            do {
                try ProtectedAVDGuard.verifyProtectedBaseline(baseline)
            } catch let baselineError {
                throw NexusDroidError.verificationFailed(
                    "Protected baseline verification failed after operation error: \(baselineError.localizedDescription); original error: \(operationError.localizedDescription)"
                )
            }
            throw operationError
        }
    }

    // MARK: - Doctor, Recovery & Discovery

    public func runDoctor() -> DoctorReport {
        SDKLocator.runDoctor(paths: paths)
    }

    public func recoverPendingJournals() throws -> RollbackRecoveryReport {
        try rollbackJournal.recoverPendingJournals()
    }

    public func installedSystemImages() -> [SystemImageInfo] {
        SDKLocator.installedSystemImages(paths: paths)
    }

    public func installSystemImage(packageID: String) async throws {
        try assertJournalHealthy()
        try await withProtectedBaselineGate {
            try await avdManager.installSystemImage(packageID: packageID)
            try self.rollbackJournal.assertNoUnresolvedFailures()
        }
    }

    // MARK: - AVD Lifecycle & Pipeline

    public func listInstances() async throws -> [AVDInstance] {
        try await avdManager.listInstances()
    }

    public func createInstance(_ request: AVDCreationRequest) async throws -> AVDInstance {
        try assertJournalHealthy()
        try assertMutable(request.name)
        return try await withProtectedBaselineGate {
            try await avdManager.createInstance(request: request)
        }
    }

    public func provisionInstance(
        _ request: AVDCreationRequest,
        options: ProvisioningOptions = ProvisioningOptions(),
        onProgress: (@Sendable (ProvisioningStage, String) -> Void)? = nil
    ) async throws -> ProvisioningReport {
        try assertMutable(request.name)
        let pipeline = ProvisioningPipelineActor(service: self)
        return try await pipeline.run(request: request, options: options, onProgress: onProgress)
    }

    public func updateHardware(avdName: String, hardware: HardwareSpec) throws {
        try assertJournalHealthy()
        try assertMutable(avdName)
        try withProtectedBaselineGateSync {
            try avdManager.updateHardware(avdName: avdName, hardware: hardware)
        }
    }

    public func saveMetadata(_ metadata: InstanceMetadata) throws {
        try assertMutable(metadata.avdName)
        try metadataStore.save(metadata)
    }

    public func startInstance(
        avdName: String,
        coldBoot: Bool = false,
        headless: Bool = false,
        httpProxy: String? = nil,
        waitForBoot: Bool = true,
        useIsolatedRamdisk: Bool = true
    ) async throws -> AVDInstance {
        try assertJournalHealthy()
        try assertMutable(avdName)
        return try await withProtectedBaselineGate {
            try await avdManager.startInstance(
                avdName: avdName,
                coldBoot: coldBoot,
                headless: headless,
                httpProxy: httpProxy,
                waitForBoot: waitForBoot,
                useIsolatedRamdisk: useIsolatedRamdisk
            )
        }
    }

    public func stopInstance(avdName: String) async throws {
        try assertJournalHealthy()
        try assertMutable(avdName)
        try await withProtectedBaselineGate {
            try await avdManager.stopInstance(avdName: avdName)
        }
    }

    public func deleteInstance(avdName: String) async throws {
        try assertJournalHealthy()
        try assertMutable(avdName)
        try await withProtectedBaselineGate {
            try await avdManager.deleteInstance(avdName: avdName)
        }
    }

    public func cloneInstance(sourceName: String, newName: String) async throws -> AVDInstance {
        try assertJournalHealthy()
        try assertMutable(sourceName)
        try assertMutable(newName)
        return try await withProtectedBaselineGate {
            try await avdManager.cloneInstance(sourceName: sourceName, newName: newName)
        }
    }

    public func runningSerial(for avdName: String) async throws -> String {
        try ProtectedAVDGuard.validateAVDName(avdName)
        guard let found = try await adb.mapRunningAVDs()[avdName] else {
            throw NexusDroidError.avdNotRunning(avdName)
        }
        return found.serial
    }

    /// Resolves and verifies that a supplied `serial` actually belongs to `avdName` (F-P2-004).
    private func verifiedSerial(for avdName: String, expectedSerial: String? = nil) async throws -> String {
        let actual = try await runningSerial(for: avdName)
        if let expectedSerial, expectedSerial != actual {
            throw NexusDroidError.invalidConfig("Serial mismatch for '\(avdName)': expected \(actual), got \(expectedSerial)")
        }
        return actual
    }

    // MARK: - Snapshots (ProtectedAVDGuard enforced on mutating ops!)

    public func listSnapshots(avdName: String) async throws -> [SnapshotInfo] {
        try await avdManager.listSnapshots(avdName: avdName)
    }

    public func saveSnapshot(avdName: String, tag: String) async throws {
        try assertMutable(avdName)
        try await avdManager.saveSnapshot(avdName: avdName, tag: tag)
    }

    public func loadSnapshot(avdName: String, tag: String) async throws {
        try assertMutable(avdName)
        try await avdManager.loadSnapshot(avdName: avdName, tag: tag)
    }

    public func deleteSnapshot(avdName: String, tag: String) async throws {
        try assertMutable(avdName)
        try await avdManager.deleteSnapshot(avdName: avdName, tag: tag)
    }

    // MARK: - Device Identity & Spoofing

    public func importMuMuBackup(from url: URL? = nil) throws -> [(vmKey: String, vmName: String, identity: DeviceIdentity, hardwareSummary: String)] {
        try deviceIdentity.importMuMuBackup(from: url ?? paths.mumuBackupURL)
    }

    public func applyIdentity(avdName: String, identity: DeviceIdentity) async throws {
        _ = try await applyIdentityAndVerify(avdName: avdName, identity: identity)
    }

    public func applyIdentityAndVerify(avdName: String, identity: DeviceIdentity) async throws -> IdentityVerificationResult {
        try assertMutable(avdName)
        var meta = metadataStore.load(avdName: avdName)
        meta.deviceIdentity = identity
        try metadataStore.save(meta)
        if let running = try await adb.mapRunningAVDs()[avdName] {
            return try await deviceIdentity.applyIdentity(serial: running.serial, identity: identity)
        }
        return IdentityVerificationResult(
            brand: identity.brand,
            model: identity.model,
            imei: identity.imei,
            androidID: identity.androidID,
            locale: identity.locale,
            timezone: identity.timezone,
            allMatched: true
        )
    }

    // MARK: - Root & Modules (ALL mutating paths gated by ProtectedAVDGuard + Baseline!)

    public func inspectRootStatus(avdName: String, hardware: HardwareSpec) async throws -> RootStatus {
        let serial = try await runningSerial(for: avdName)
        let imageDir = paths.sdkRoot.appendingPathComponent(hardware.relativeSystemImageDir, isDirectory: true)
        return try await magisk.inspectRootStatus(serial: serial, systemImageDir: imageDir)
    }

    @discardableResult
    public func rootInstance(avdName: String, serial: String? = nil, hardware: HardwareSpec) async throws -> URL {
        try assertJournalHealthy()
        try assertMutable(avdName)
        let verified = try await verifiedSerial(for: avdName, expectedSerial: serial)
        return try await withProtectedBaselineGate {
            let url = try await magisk.rootAVD(avdName: avdName, serial: verified, hardware: hardware)
            var meta = metadataStore.load(avdName: avdName)
            meta.rootEnabled = true
            try metadataStore.save(meta)
            return url
        }
    }

    public func grantShellPermanentRoot(avdName: String) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await magisk.grantShellPermanentRoot(serial: serial)
    }

    public func setZygiskEnabled(avdName: String, enabled: Bool) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await magisk.setZygiskEnabled(serial: serial, enabled: enabled)
    }

    public func installMagiskModule(avdName: String, zipURL: URL) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await magisk.installMagiskModule(serial: serial, zipURL: zipURL)
    }

    public func installFridaServer(avdName: String, binaryURL: URL, startNow: Bool = true) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await magisk.installFridaServer(serial: serial, binaryURL: binaryURL, startNow: startNow)
    }

    // MARK: - Clash Residential IP & Packet Capture

    public func listHostClashProxies(from url: URL? = nil) throws -> [ClashProxyNode] {
        try clash.discoverAllClashProxies(explicitURL: url)
    }

    @discardableResult
    public func provisionVPN(
        serial: String? = nil,
        avdName: String,
        boundNodeName: String,
        fallbackNodeName: String? = nil,
        prebuiltConfigURL: URL? = nil,
        lockdown: Bool = false
    ) async throws -> EgressStatus? {
        try assertMutable(avdName)
        let verified = try await verifiedSerial(for: avdName, expectedSerial: serial)
        let egress = try await clash.provisionClashMetaVPN(
            serial: verified,
            avdName: avdName,
            boundNodeName: boundNodeName,
            fallbackNodeName: fallbackNodeName,
            prebuiltConfigURL: prebuiltConfigURL,
            lockdown: lockdown,
            verifyEgress: true
        )
        var meta = metadataStore.load(avdName: avdName)
        meta.boundProxyNode = boundNodeName
        meta.fallbackProxyNode = fallbackNodeName
        try metadataStore.save(meta)
        return egress
    }

    public func checkEgressIP(avdName: String) async throws -> EgressStatus {
        let serial = try await runningSerial(for: avdName)
        return try await adb.checkEgressIP(serial: serial)
    }

    public func enablePacketCapture(avdName: String, hostProxyHost: String = "10.0.2.2", hostProxyPort: Int = 9090) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await clash.enablePacketCapture(serial: serial, hostProxyHost: hostProxyHost, hostProxyPort: hostProxyPort)
        var meta = metadataStore.load(avdName: avdName)
        meta.packetCapture.enabled = true
        meta.packetCapture.hostProxyHost = hostProxyHost
        meta.packetCapture.hostProxyPort = hostProxyPort
        try metadataStore.save(meta)
    }

    public func disablePacketCapture(avdName: String) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await clash.disablePacketCapture(serial: serial)
        var meta = metadataStore.load(avdName: avdName)
        meta.packetCapture.enabled = false
        try metadataStore.save(meta)
    }

    public func installSystemCACert(avdName: String, certURL: URL, apiLevel: Int) async throws -> String {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        let hash = try await clash.installSystemCACert(serial: serial, certURL: certURL, apiLevel: apiLevel)
        var meta = metadataStore.load(avdName: avdName)
        meta.packetCapture.installedCAHash = hash
        meta.packetCapture.installedCALabel = certURL.lastPathComponent
        try metadataStore.save(meta)
        return hash
    }

    // MARK: - Toolkit, GPS, Clipboard, Apps & Window Tiling

    public func setGPS(avdName: String, city: CityGPSPreset) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await adb.setGPS(serial: serial, latitude: city.latitude, longitude: city.longitude)
        var meta = metadataStore.load(avdName: avdName)
        meta.boundCityPreset = city
        try metadataStore.save(meta)
    }

    public func setGPS(avdName: String, latitude: Double, longitude: Double, altitude: Double? = nil) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await adb.setGPS(serial: serial, latitude: latitude, longitude: longitude, altitude: altitude)
    }

    public func launchApp(avdName: String, packageName: String) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await withProtectedBaselineGate {
            try await adb.launchApp(serial: serial, package: packageName)
        }
    }

    public func forceStopApp(avdName: String, packageName: String) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await withProtectedBaselineGate {
            try await adb.forceStopApp(serial: serial, package: packageName)
        }
    }

    public func uninstallApp(avdName: String, packageName: String) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await withProtectedBaselineGate {
            try await adb.uninstallApp(serial: serial, package: packageName)
        }
    }

    public func testVPNReconnect(avdName: String) async throws -> Bool {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        return try await withProtectedBaselineGate {
            try await clash.testVPNReconnect(serial: serial)
        }
    }

    public func setNetworkProfile(avdName: String, profile: NetworkThrottleProfile) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await adb.setNetworkProfile(serial: serial, profile: profile)
        var meta = metadataStore.load(avdName: avdName)
        meta.networkProfile = profile
        try metadataStore.save(meta)
    }

    public func installAPK(avdName: String, paths apkPaths: [URL]) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await adb.installAPK(serial: serial, paths: apkPaths)
    }

    public func captureScreenshot(avdName: String, to outputURL: URL) async throws {
        let serial = try await runningSerial(for: avdName)
        try await adb.captureScreenshot(serial: serial, to: outputURL)
    }

    public func listThirdPartyPackages(avdName: String) async throws -> [InstalledAppInfo] {
        let serial = try await runningSerial(for: avdName)
        return try await adb.listThirdPartyPackages(serial: serial)
    }

    public func fetchLogcat(avdName: String, lines: Int = 200, filter: String? = nil) async throws -> String {
        let serial = try await runningSerial(for: avdName)
        return try await adb.fetchLogcat(serial: serial, lines: lines, filter: filter)
    }

    public func pushClipboard(avdName: String, text: String) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await clipboard.pushMacTextToAndroid(serial: serial, text: text)
    }

    public func pullClipboard(avdName: String) async throws -> String {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        return try await clipboard.pullAndroidClipboard(serial: serial)
    }

    @discardableResult
    public func tileWindows(options: WindowTilingOptions = WindowTilingOptions()) -> Int {
        windowTiler.tileRunningEmulators(options: options)
    }

    public func tileWindowsWithReport(options: WindowTilingOptions = WindowTilingOptions()) -> WindowTilingResult {
        windowTiler.tileRunningEmulatorsWithReport(options: options)
    }

    // MARK: - Executable Real-Device End-to-End Acceptance Suite (RUNTIME-F-01 / F-08 / F-09)

    public func verifyInstanceEndToEnd(
        avdName: String,
        expectedCountry: String? = nil,
        coldRebootFirst: Bool = false,
        includeGoogleBlackBox: Bool = true,
        screenshotDir: URL? = nil,
        testReconnect: Bool = false
    ) async throws -> EndToEndVerificationReport {
        try assertMutable(avdName)
        let baseline = ProtectedAVDGuard.captureProtectedBaseline(
            paths: paths,
            protectedNames: metadataStore.allProtectedAVDNames(in: paths.avdHome)
        )

        if coldRebootFirst {
            try? await stopInstance(avdName: avdName)
            _ = try await startInstance(avdName: avdName, coldBoot: true, waitForBoot: true)
            try? await Task.sleep(for: .seconds(5))
        }

        let instances = try await listInstances()
        guard let inst = instances.first(where: { $0.name == avdName }),
              let serial = inst.adbSerial else {
            throw NexusDroidError.avdNotRunning(avdName)
        }

        // 1. Guest MemTotal check (>= 85% of configured hw.ramSize)
        let guestMem = try? await adb.readGuestMemTotalMB(serial: serial)
        let ramOK = (guestMem ?? 0) >= Int(Double(inst.hardware.ramMB) * 0.85)

        // 2. gRPC heartbeat monotonic check
        let grpcBefore = await avdManager.checkGRPCHeartbeat(serial: serial)
        var grpcAfter: EmulatorGRPCStatus?
        for _ in 0..<8 {
            try await Task.sleep(for: .seconds(1))
            grpcAfter = await avdManager.checkGRPCHeartbeat(serial: serial)
            if let before = grpcBefore, let after = grpcAfter,
               before.heartbeat > 0, after.heartbeat > 0,
               before.uptimeMs > 0, after.uptimeMs > 0,
               after.heartbeat > before.heartbeat || after.uptimeMs > before.uptimeMs {
                break
            }
        }
        let hbBefore = grpcBefore?.heartbeat
        let hbAfter = grpcAfter?.heartbeat
        let uptimeBefore = grpcBefore?.uptimeMs
        let uptimeAfter = grpcAfter?.uptimeMs
        let hbOK: Bool = {
            guard let before = grpcBefore, let after = grpcAfter,
                  before.heartbeat > 0, after.heartbeat > 0,
                  before.uptimeMs > 0, after.uptimeMs > 0 else { return false }
            return after.heartbeat > before.heartbeat || after.uptimeMs > before.uptimeMs
        }()

        // 3. Root status
        let rootStatus = try await inspectRootStatus(avdName: avdName, hardware: inst.hardware)

        // 4. Identity read-back
        let identityVerify: IdentityVerificationResult? = {
            return nil
        }()
        var resolvedIdentityVerify = identityVerify
        if let expectedID = inst.metadata.deviceIdentity {
            resolvedIdentityVerify = try? await deviceIdentity.verifyAppliedIdentity(serial: serial, expected: expectedID)
        }

        // 5. VPN leak guard & live egress IP/country/ASN (retry briefly after cold boot while residential relay handshakes)
        let leakCheck = try? await adb.verifyVPNLeakGuard(serial: serial)
        var egress: EgressStatus? = nil
        for attempt in 0..<3 {
            if let probed = try? await adb.checkEgressIP(serial: serial), !probed.ip.isEmpty {
                egress = probed
                break
            }
            if attempt < 2 {
                try? await Task.sleep(for: .seconds(4))
            }
        }
        let targetCountry = expectedCountry?.uppercased() ?? inst.metadata.boundCityPreset?.expectedCountryCode
        let countryOK: Bool = {
            guard let egress else { return false }
            guard let targetCountry else { return !egress.ip.isEmpty }
            return egress.country.uppercased() == targetCountry
        }()

        // 6. Bidirectional clipboard: Chinese UTF-8, empty, 64 KB, reverse NSPasteboard, and privacy filter.
        let clipboardVerification = try await clipboard.verifyBidirectionalClipboard(serial: serial)
        let cnOK = clipboardVerification.chineseUTF8OK
        let emptyOK = clipboardVerification.emptyStringOK
        let longTextOK = clipboardVerification.longText64KBOK
        let reverseMacOK = clipboardVerification.androidToMacReverseOK
        let privacyBlockedOK = clipboardVerification.privacyFilterOK

        let vpnReconnectOK: Bool?
        if testReconnect {
            do {
                vpnReconnectOK = try await clash.testVPNReconnect(serial: serial)
            } catch {
                vpnReconnectOK = false
            }
        } else {
            vpnReconnectOK = nil
        }

        // 7. Real Google Play / Gmail / YouTube / Google Sign-In black-box UI checks
        let googleChecks: [GoogleAppCheckResult]
        if includeGoogleBlackBox {
            googleChecks = (try? await adb.verifyGoogleServicesBlackBox(serial: serial, screenshotDir: screenshotDir)) ?? []
        } else {
            googleChecks = []
        }

        // 8. Verify protected baseline unchanged
        var baselineOK = true
        do {
            try ProtectedAVDGuard.verifyProtectedBaseline(baseline)
        } catch {
            baselineOK = false
        }

        return EndToEndVerificationReport(
            avdName: avdName,
            serial: serial,
            timestamp: Date(),
            protectedBaselineOK: baselineOK,
            guestMemTotalMB: guestMem,
            expectedRAMMB: inst.hardware.ramMB,
            ramCheckOK: ramOK,
            grpcHeartbeatBefore: hbBefore,
            grpcHeartbeatAfter: hbAfter,
            heartbeatOK: hbOK,
            rootStatus: rootStatus,
            identityVerification: resolvedIdentityVerify,
            vpnLeakCheck: leakCheck,
            egress: egress,
            expectedCountry: targetCountry,
            countryMatchOK: countryOK,
            clipboardChineseOK: cnOK,
            clipboardEmptyOK: emptyOK,
            clipboardPrivacyBlockedOK: privacyBlockedOK,
            googleChecks: googleChecks,
            hostTelemetry: inst.telemetry,
            grpcUptimeBeforeMs: uptimeBefore,
            grpcUptimeAfterMs: uptimeAfter,
            clipboardLongTextOK: longTextOK,
            clipboardReverseMacOK: reverseMacOK,
            vpnReconnectOK: vpnReconnectOK,
            googleBlackBoxIncluded: includeGoogleBlackBox
        )
    }
}
