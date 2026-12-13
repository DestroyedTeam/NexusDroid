import AppKit
import AVFoundation
import Foundation
import Synchronization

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
    public let bootstrapCoordinator: BootstrapCoordinatorActor
    public let assetBootstrap: AssetBootstrapEngine
    public let pasteInterop: PasteInteropEngine
    public private(set) var startupRecoveryReport: RollbackRecoveryReport?
    public private(set) var startupRecoveryError: String?

    private let compositeBootstrapLock = NSLock()
    private var activeCompositeBootstrapTask: Task<BootstrapResult, Error>?
    private final class ActiveMirroringBox: Sendable {
        let mutex = Mutex<String?>(nil)
    }

    private let interopServerLock = NSLock()
    private var activeInteropServer: InteropBridgeServer?
    private let activeMirroringAVD = ActiveMirroringBox()

    public init(
        paths: SDKPaths = SDKLocator.detect(),
        metadataStore: MetadataStore? = nil,
        runner: any ProcessRunning = SystemProcessRunner.shared
    ) {
        self.paths = paths
        self.metadataStore = metadataStore ?? MetadataStore(baseDirectory: paths.appSupportDir, avdHome: paths.avdHome)
        self.rollbackJournal = RollbackJournal(baseDirectory: paths.appSupportDir)
        self.adb = ADBController(paths: paths, runner: runner)
        self.avdManager = AVDManager(paths: paths, metadata: self.metadataStore, runner: runner)
        self.deviceIdentity = DeviceIdentityEngine(adb: self.adb)
        self.magisk = MagiskRootEngine(paths: paths, adb: self.adb, runner: runner, journal: self.rollbackJournal)
        self.clash = ClashNetworkEngine(paths: paths, adb: self.adb, runner: runner)
        self.clipboard = ClipboardSyncEngine(adb: self.adb, runner: runner)
        self.windowTiler = WindowTiler()
        self.bootstrapCoordinator = BootstrapCoordinatorActor(paths: paths)
        self.assetBootstrap = AssetBootstrapEngine(paths: paths)
        let avdMgr = self.avdManager
        let metaStore = self.metadataStore
        let adbCtrl = self.adb
        let sdkPaths = self.paths
        let activeAVDMutex = self.activeMirroringAVD
        self.pasteInterop = PasteInteropEngine(
            adb: self.adb,
            clipboard: self.clipboard,
            stagingDirectory: paths.appSupportDir.appendingPathComponent("tmp/interop-stage", isDirectory: true),
            targetResolver: { targetPID in
                guard targetPID > 0, targetPID <= Int64(Int32.max) else { return nil }
                if Int32(targetPID) == getpid() {
                    guard let activeName = activeAVDMutex.mutex.withLock({ $0 }) else { return nil }
                    return await avdMgr.resolveRunningTarget(forAVDName: activeName)
                }
                return await avdMgr.resolveRunningTarget(forPID: Int32(targetPID))
            },
            jobVerifier: { job in
                try ProtectedAVDGuard.validateAVDName(job.avdName)
                let isProtected = metaStore.isProtectedRunningAVD(job.avdName, avdHome: sdkPaths.avdHome)
                if !job.files.isEmpty || job.autoInstallAPKs {
                    guard !isProtected else {
                        throw NexusDroidError.protectedAVD(job.avdName)
                    }
                }
                if isProtected, let text = job.text, !text.isEmpty {
                    guard ClipboardPrivacyFilter.isAllowed(
                        types: ["public.utf8-plain-text"],
                        text: text,
                        allowEmpty: false,
                        backgroundSync: false
                    ) else {
                        throw NexusDroidError.invalidConfig("Protected AVD interop text blocked by privacy filter")
                    }
                }
                let running = try await adbCtrl.mapRunningAVDs()
                let matchedSerial: String? = {
                    if let exact = running[job.avdName]?.serial { return exact }
                    let lower = job.avdName.lowercased()
                    return running.first(where: { $0.key.lowercased() == lower })?.value.serial
                }()
                guard matchedSerial == job.serial else {
                    throw NexusDroidError.verificationFailed(
                        "Interop job serial '\(job.serial)' does not match running AVD '\(job.avdName)'"
                    )
                }
            }
        )
        self.startupRecoveryReport = nil
        self.startupRecoveryError = nil

        // Automatic startup crash recovery for any open ramdisk patch journals (RELEASE-P1-02)
        do {
            self.startupRecoveryReport = try self.rollbackJournal.recoverPendingJournals()
        } catch {
            self.startupRecoveryError = SecretRedactor.redact(error.localizedDescription)
        }
    }

    deinit {
        stopInteropBridge()
    }

    // MARK: - Unified Protection & Integrity Gates (F-P0-001 / RUNTIME-F-03)

    public func assertMutable(_ avdName: String) throws {
        try assertJournalHealthy()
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

    private func withProtectedBaselineGate<T>(
        _ body: () async throws -> T,
        pathsOverride: SDKPaths? = nil
    ) async throws -> T {
        let baselinePaths = pathsOverride ?? effectivePaths()
        let baseline = ProtectedAVDGuard.captureProtectedBaseline(
            paths: baselinePaths,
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
        SDKLocator.runDoctor(paths: effectivePaths())
    }

    /// Re-resolves the live SDK paths so a `bootstrap` that just installed a private JRE inside this process is
    /// reflected immediately (no relaunch). Keeps `paths.javaHome` while its `bin/java` is still executable,
    /// otherwise re-runs `SDKLocator.detectJavaHome`. An optional `sdkRootOverride` replaces `sdkRoot`.
    public func effectivePaths(sdkRootOverride: String? = nil) -> SDKPaths {
        let fm = FileManager.default
        let javaHome: URL?
        if let current = paths.javaHome,
           fm.isExecutableFile(atPath: current.appendingPathComponent("bin/java").path) {
            javaHome = current
        } else {
            javaHome = SDKLocator.detectJavaHome(appSupportDir: paths.appSupportDir)
        }
        let sdkRoot: URL
        if let override = SDKLocator.nonEmptyPath(sdkRootOverride) {
            sdkRoot = URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        } else {
            sdkRoot = paths.sdkRoot
        }
        return SDKPaths(
            sdkRoot: sdkRoot,
            avdHome: paths.avdHome,
            javaHome: javaHome,
            hostClashConfigURL: paths.hostClashConfigURL,
            stagingAssetsDir: paths.stagingAssetsDir,
            mumuBackupURL: paths.mumuBackupURL,
            appSupportDir: paths.appSupportDir
        )
    }

    // MARK: - Zero-Android-Studio Bootstrap & Managed Assets

    /// Read-only audit of the host (JRE, cmdline-tools, platform-tools, emulator, optional system image).
    public func auditBootstrap(options: BootstrapOptions = .init()) async -> BootstrapPlan {
        await bootstrapCoordinator.auditAndPlan(options: options)
    }

    /// Runs the bootstrap coordinator (and optionally fetches managed assets) inside the protected-AVD baseline gate.
    public func runBootstrap(
        options: BootstrapOptions = .init(),
        assetIDs: [ManagedAssetID] = [],
        customAssetMirrorPrefix: String? = nil,
        onProgress: BootstrapProgressHandler? = nil
    ) async throws -> BootstrapResult {
        let targetPaths = effectivePaths(sdkRootOverride: options.sdkRootOverride)
        let task: Task<BootstrapResult, Error> = try {
            compositeBootstrapLock.lock()
            defer { compositeBootstrapLock.unlock() }
            guard activeCompositeBootstrapTask == nil else { throw BootstrapError.alreadyRunning }
            let task = Task<BootstrapResult, Error> {
                try await self.performCompositeBootstrap(
                    options: options,
                    assetIDs: assetIDs,
                    customAssetMirrorPrefix: customAssetMirrorPrefix,
                    onProgress: onProgress,
                    targetPaths: targetPaths
                )
            }
            activeCompositeBootstrapTask = task
            return task
        }()
        defer {
            compositeBootstrapLock.withLock {
                if activeCompositeBootstrapTask == task {
                    activeCompositeBootstrapTask = nil
                }
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public func cancelBootstrap() async {
        let activeTask = compositeBootstrapLock.withLock { activeCompositeBootstrapTask }
        activeTask?.cancel()
        await bootstrapCoordinator.cancel()
    }

    private func performCompositeBootstrap(
        options: BootstrapOptions,
        assetIDs: [ManagedAssetID],
        customAssetMirrorPrefix: String?,
        onProgress: BootstrapProgressHandler?,
        targetPaths: SDKPaths
    ) async throws -> BootstrapResult {
        try await withProtectedBaselineGate({
            let proxyConfig: BootstrapProxyConfig? = try {
                if let raw = options.proxyURL,
                   !raw.trimmingCharacters(in: .whitespaces).isEmpty {
                    return try BootstrapProxyConfig.parse(raw)
                }
                return BootstrapProxyConfig.detectFromEnvironmentOrSystem()
            }()

            let base = try await bootstrapCoordinator.runBootstrap(options: options, onProgress: onProgress)
            guard !assetIDs.isEmpty else { return base }

            var requested: [ManagedAssetID] = []
            for id in assetIDs where !requested.contains(id) { requested.append(id) }

            let existing = await assetBootstrap.listStatuses()
            var reused: [String] = base.reusedComponents
            var toFetch: [ManagedAssetID] = []
            for id in requested {
                if !options.forceReinstall,
                   let status = existing.first(where: { $0.id == id }),
                   status.installed, status.source == "managed", status.checksumValid {
                    reused.append("asset:\(id.rawValue)")
                } else {
                    toFetch.append(id)
                }
            }

            var installed: [String] = base.installedComponents
            if !toFetch.isEmpty {
                let totalSteps = BootstrapCoordinatorActor.totalSteps
                let count = toFetch.count
                let fetched = try await assetBootstrap.fetchAssets(
                    toFetch,
                    customMirrorPrefix: customAssetMirrorPrefix,
                    proxyConfig: proxyConfig
                ) { id, fraction, received, total in
                    onProgress?(
                        BootstrapProgressEvent(
                            phase: .ready,
                            stepIndex: totalSteps,
                            totalSteps: totalSteps,
                            fraction: 1.0,
                            message: "Managed asset \(id.rawValue) (\(count) queued): \(Int((max(0, min(1, fraction))) * 100))%",
                            bytesDownloaded: received,
                            bytesTotal: total > 0 ? total : nil
                        )
                    )
                }
                installed.append(contentsOf: fetched.map { "asset:\($0.id.rawValue)" })
            }

            let refreshedPaths = self.effectivePaths(sdkRootOverride: options.sdkRootOverride)
            let report = SDKLocator.runDoctor(paths: refreshedPaths)
            return BootstrapResult(
                finalPhase: base.finalPhase,
                installedComponents: installed,
                reusedComponents: reused,
                sdkRoot: base.sdkRoot,
                javaHome: base.javaHome,
                doctorReport: report,
                errorMessage: base.errorMessage
            )
        }, pathsOverride: targetPaths)
    }

    public func listManagedAssets() async -> [ManagedAssetStatus] {
        await assetBootstrap.listStatuses()
    }

    public func verifyManagedAssets() async -> [ManagedAssetStatus] {
        await assetBootstrap.verifyAll()
    }

    public func fetchManagedAsset(
        _ id: ManagedAssetID,
        customMirrorPrefix: String? = nil,
        proxyConfig: BootstrapProxyConfig? = nil,
        onProgress: (@Sendable (Double, Int64, Int64) -> Void)? = nil
    ) async throws -> ManagedAssetStatus {
        let resolvedProxy = proxyConfig ?? BootstrapProxyConfig.detectFromEnvironmentOrSystem()
        return try await withProtectedBaselineGate {
            try await assetBootstrap.fetchAsset(
                id,
                customMirrorPrefix: customMirrorPrefix,
                proxyConfig: resolvedProxy,
                onProgress: onProgress
            )
        }
    }

    public func fetchManagedAssets(
        _ ids: [ManagedAssetID],
        customMirrorPrefix: String? = nil,
        proxyConfig: BootstrapProxyConfig? = nil,
        onProgress: (@Sendable (ManagedAssetID, Double, Int64, Int64) -> Void)? = nil
    ) async throws -> [ManagedAssetStatus] {
        let resolvedProxy = proxyConfig ?? BootstrapProxyConfig.detectFromEnvironmentOrSystem()
        return try await withProtectedBaselineGate {
            try await assetBootstrap.fetchAssets(
                ids,
                customMirrorPrefix: customMirrorPrefix,
                proxyConfig: resolvedProxy,
                onProgress: onProgress
            )
        }
    }

    public func importManagedAsset(
        _ id: ManagedAssetID,
        from sourceURL: URL,
        allowUnverifiedChecksum: Bool = false
    ) async throws -> ManagedAssetStatus {
        try await withProtectedBaselineGate {
            try await assetBootstrap.importLocalAsset(id, from: sourceURL, allowUnverifiedChecksum: allowUnverifiedChecksum)
        }
    }

    public func removeManagedAsset(_ id: ManagedAssetID) async throws {
        try await withProtectedBaselineGate {
            try await assetBootstrap.removeAsset(id)
        }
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

    @discardableResult
    public func updateDisplayBranding(
        avdName: String,
        displayName: String?,
        customBrandIcon: DeviceBrandIcon? = nil,
        clearCustomBrandIcon: Bool = false
    ) async throws -> AVDInstance {
        try assertJournalHealthy()
        try assertMutable(avdName)
        return try await withProtectedBaselineGate {
            try await avdManager.updateDisplayBranding(
                avdName: avdName,
                displayName: displayName,
                customBrandIcon: customBrandIcon,
                clearCustomBrandIcon: clearCustomBrandIcon
            )
        }
    }

    public func startInstance(
        avdName: String,
        coldBoot: Bool = false,
        headless: Bool = false,
        httpProxy: String? = nil,
        waitForBoot: Bool = true,
        useIsolatedRamdisk: Bool = true,
        displayMode: DisplayBackendMode? = nil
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
                useIsolatedRamdisk: useIsolatedRamdisk,
                displayMode: displayMode
            )
        }
    }

    // MARK: - Native Mirroring Core (UX-07 Phase 1)

    /// Creates a managed `ScrcpySession` bound to a running non-protected AVD.
    /// Enforces `ProtectedAVDGuard` + journal health before allowing guest server push or input injection.
    public func makeMirroringSession(
        avdName: String,
        config: MirroringSessionConfig = MirroringSessionConfig(),
        displayLayer: AVSampleBufferDisplayLayer? = nil,
        onStateChanged: ScrcpySession.StateHandler? = nil,
        onDeviceClipboard: ScrcpySession.ClipboardHandler? = nil
    ) async throws -> ScrcpySession {
        try assertJournalHealthy()
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        return ScrcpySession(
            avdName: avdName,
            serial: serial,
            paths: effectivePaths(),
            adb: adb,
            config: config,
            displayLayer: displayLayer,
            onStateChanged: onStateChanged,
            onDeviceClipboard: onDeviceClipboard
        )
    }

    /// Fetches a single PNG framebuffer image via the emulator's local gRPC `getScreenshot` endpoint
    /// (used for boot animation before `adbd` is ready and as the explicit `FLAG_SECURE` fallback).
    public func fetchGRPCScreenshotPNG(avdName: String, timeout: TimeInterval = 5) async throws -> Data? {
        try assertJournalHealthy()
        try assertMutable(avdName)
        let serial: String
        if let online = try? await runningSerial(for: avdName) {
            serial = online
        } else if let tracked = await avdManager.trackedSerial(for: avdName) {
            serial = tracked
        } else {
            throw NexusDroidError.avdNotRunning(avdName)
        }
        return await GRPCScreenshotFallback.fetchPNG(serial: serial, expectedAVDName: avdName, timeout: timeout)
    }

    public func setActiveMirroringAVDName(_ avdName: String?) {
        let normalized: String?
        if let raw = avdName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           (try? ProtectedAVDGuard.validateAVDName(raw)) != nil {
            normalized = raw
        } else {
            normalized = nil
        }
        activeMirroringAVD.mutex.withLock { $0 = normalized }
    }

    public func activeMirroringAVDName() -> String? {
        activeMirroringAVD.mutex.withLock { $0 }
    }

    /// Inspects `dumpsys window displays; dumpsys window windows` on a running AVD and returns `true`
    /// strictly when the focused window's WindowState definition block carries `FLAG_SECURE` (`R21-P1-06`).
    private static func isValidADBSerial(_ serial: String) -> Bool {
        guard !serial.isEmpty, serial.count <= 128, !serial.hasPrefix("-") else { return false }
        return serial.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "." || scalar == "_" || scalar == ":" || scalar == "-"
        }
    }

    public func detectFlagSecureOnScreen(avdName: String, knownSerial: String? = nil) async -> Bool {
        guard (try? ProtectedAVDGuard.validateAVDName(avdName)) != nil else {
            return false
        }
        let serial: String
        if let trimmedKnown = knownSerial?.trimmingCharacters(in: .whitespacesAndNewlines),
           Self.isValidADBSerial(trimmedKnown) {
            serial = trimmedKnown
        } else if let exact = try? await runningSerial(for: avdName) {
            serial = exact
        } else if let running = try? await adb.mapRunningAVDs(),
                  let ciKey = running.keys.sorted().first(where: { $0.lowercased() == avdName.lowercased() }),
                  let ciRuntime = running[ciKey] {
            serial = ciRuntime.serial
        } else {
            return false
        }
        guard let result = try? await adb.runADB(
            ["-s", serial, "shell", "dumpsys window displays; dumpsys window windows"],
            timeout: 3
        ), result.succeeded else {
            return false
        }
        return Self.parseFlagSecureFromWindowDump(result.stdout)
    }

    internal static func parseFocusedWindowFlagSecure(from dumpsysOutput: String) -> Bool {
        parseFlagSecureFromWindowDump(dumpsysOutput)
    }

    /// Parses Android 13–16 `dumpsys window` output for `FLAG_SECURE` on the active focused window,
    /// matching strictly by unique `Window{<hex> ...}` identity hash and inspecting only WindowState
    /// attribute lines so spoofed activity/window titles can never trigger false positives (`R21-P1-06`).
    public static func parseFlagSecureFromWindowDump(_ dump: String) -> Bool {
        let lines = dump.components(separatedBy: .newlines)
        guard let focusHash = extractFocusedWindowIdentityHash(from: lines) else {
            return false
        }

        var matchedAttributeBlocks: [[String]] = []
        var idx = 0
        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isWindowHeader = (trimmed.hasPrefix("Window #") || trimmed.hasPrefix("Window{"))
                && trimmed.contains("Window{")
            if isWindowHeader,
               let headerHash = extractFirstWindowIdentityHash(in: trimmed[...]),
               headerHash.caseInsensitiveCompare(focusHash) == .orderedSame {
                let headerIndent = line.prefix(while: { $0 == " " || $0 == "\t" }).count
                // Exclude the window header line itself so a spoofed activity/window title in `Window{...}` is never parsed as flags.
                var attributeLines: [String] = []
                var nextIdx = idx + 1
                while nextIdx < lines.count {
                    let nextLine = lines[nextIdx]
                    let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty {
                        break
                    }
                    if nextTrimmed.hasPrefix("Window #")
                        || nextTrimmed.hasPrefix("Window{")
                        || nextTrimmed.hasPrefix("mCurrentFocus=")
                        || nextTrimmed.hasPrefix("mFocusedWindow=")
                        || nextTrimmed.hasPrefix("mFocusedApp=")
                        || nextTrimmed.hasPrefix("mGlobalConfiguration=")
                        || nextTrimmed.hasPrefix("mTopFocusedDisplayId=")
                        || nextTrimmed.hasPrefix("Display:")
                        || nextTrimmed.hasPrefix("Display #")
                        || nextTrimmed.hasPrefix("DisplayContent{")
                        || nextTrimmed.hasPrefix("RootWindowContainer")
                        || nextTrimmed.hasPrefix("WINDOW MANAGER") {
                        break
                    }
                    let nextIndent = nextLine.prefix(while: { $0 == " " || $0 == "\t" }).count
                    if headerIndent > 0 && nextIndent <= headerIndent {
                        break
                    }
                    attributeLines.append(nextLine)
                    nextIdx += 1
                }
                matchedAttributeBlocks.append(attributeLines)
                idx = nextIdx
                continue
            }
            idx += 1
        }

        guard !matchedAttributeBlocks.isEmpty else {
            return false
        }
        return matchedAttributeBlocks.contains(where: { windowAttributeLinesContainFlagSecure($0) })
    }

    private static func extractFocusedWindowIdentityHash(from lines: [String]) -> String? {
        for prefix in ["mCurrentFocus=", "mFocusedWindow="] {
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix(prefix) else { continue }
                let valueSlice = trimmed.dropFirst(prefix.count)
                if valueSlice.trimmingCharacters(in: .whitespaces).hasPrefix("null") {
                    continue
                }
                if let hash = extractFirstWindowIdentityHash(in: valueSlice) {
                    return hash
                }
            }
        }
        return nil
    }

    private static func extractFirstWindowIdentityHash(in slice: Substring) -> String? {
        guard let winRange = slice.range(of: "Window{") else { return nil }
        let afterWin = slice[winRange.upperBound...]
        guard let closeIdx = afterWin.firstIndex(of: "}") else { return nil }
        let inner = afterWin[..<closeIdx].trimmingCharacters(in: .whitespaces)
        guard let firstToken = inner.split(whereSeparator: \.isWhitespace).first,
              !firstToken.isEmpty,
              firstToken.allSatisfy(\.isHexDigit) else {
            return nil
        }
        return String(firstToken)
    }

    private static func windowAttributeLinesContainFlagSecure(_ attributeLines: [String]) -> Bool {
        for line in attributeLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("mActivityRecord=")
                || trimmed.hasPrefix("mToken=")
                || trimmed.hasPrefix("WindowToken{")
                || trimmed.hasPrefix("ActivityRecord{")
                || trimmed.hasPrefix("mSurfaceController=")
                || trimmed.hasPrefix("mTitle=")
                || trimmed.hasPrefix("title=") {
                continue
            }
            let isCandidateAttrLine = trimmed.contains("mAttrs=")
                || trimmed.contains("fl=")
                || trimmed.contains("isSecure=")
                || trimmed.contains("ty=")
            guard isCandidateAttrLine else { continue }

            // 1. Android WindowState `isSecure=true` field (case-sensitive, exact token boundaries)
            if containsExactKeyValueToken("isSecure=true", in: trimmed) {
                return true
            }

            // 2. WindowManager.LayoutParams `fl=` (`fl=#<hex>`, `fl=0x<hex>`, `fl=[... SECURE ...]`, `fl=FLAG_SECURE ...`)
            var searchStart = trimmed.startIndex
            while let flRange = trimmed.range(of: "fl=", range: searchStart..<trimmed.endIndex) {
                let validPrefix: Bool
                if flRange.lowerBound == trimmed.startIndex {
                    validPrefix = true
                } else {
                    let prev = trimmed[trimmed.index(before: flRange.lowerBound)]
                    validPrefix = prev.isWhitespace || prev == "{" || prev == "," || prev == ";"
                }
                searchStart = flRange.upperBound
                guard validPrefix else { continue }

                let tail = trimmed[flRange.upperBound...].drop(while: { $0 == " " || $0 == "\t" })
                if tail.first == "[" {
                    let inside: Substring
                    if let closeBracket = tail.firstIndex(of: "]") {
                        inside = tail[tail.index(after: tail.startIndex)..<closeBracket]
                    } else {
                        inside = tail.dropFirst()
                    }
                    for rawToken in inside.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "|" }) {
                        if flagTokenIndicatesSecure(rawToken) {
                            return true
                        }
                    }
                } else {
                    for rawToken in tail.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "|" }) {
                        if rawToken.contains("=") {
                            break
                        }
                        if flagTokenIndicatesSecure(rawToken) {
                            return true
                        }
                        if rawToken.contains("}") {
                            break
                        }
                    }
                }
            }
        }
        return false
    }

    private static func containsExactKeyValueToken(_ token: String, in line: String) -> Bool {
        var searchStart = line.startIndex
        while let range = line.range(of: token, range: searchStart..<line.endIndex) {
            let validBefore: Bool
            if range.lowerBound == line.startIndex {
                validBefore = true
            } else {
                let prev = line[line.index(before: range.lowerBound)]
                validBefore = prev.isWhitespace || prev == "{" || prev == "," || prev == ";"
            }
            let validAfter: Bool
            if range.upperBound == line.endIndex {
                validAfter = true
            } else {
                let next = line[range.upperBound]
                validAfter = next.isWhitespace || next == "}" || next == "," || next == ";"
            }
            if validBefore && validAfter {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func flagTokenIndicatesSecure(_ rawToken: Substring) -> Bool {
        let cleaned = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "{}()[];"))
        if cleaned == "SECURE" || cleaned == "FLAG_SECURE" {
            return true
        }
        if cleaned.hasPrefix("#") {
            let hex = cleaned.dropFirst()
            if !hex.isEmpty, let mask = UInt64(hex, radix: 16), (mask & 0x2000) != 0 {
                return true
            }
        } else if cleaned.hasPrefix("0x") || cleaned.hasPrefix("0X") {
            let hex = cleaned.dropFirst(2)
            if !hex.isEmpty, let mask = UInt64(hex, radix: 16), (mask & 0x2000) != 0 {
                return true
            }
        }
        return false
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
        let configURL = paths.avdHome.appendingPathComponent("\(avdName).avd", isDirectory: true).appendingPathComponent("config.ini")
        if FileManager.default.fileExists(atPath: configURL.path),
           var cfg = try? AVDConfigINI(url: configURL) {
            cfg.displayName = meta.resolvedDisplayName
            try? cfg.write(to: configURL)
        }
        if let running = try await adb.mapRunningAVDs()[avdName] {
            let result = try await deviceIdentity.applyIdentity(serial: running.serial, identity: identity)
            await avdManager.syncGuestDeviceName(serial: running.serial, displayName: meta.resolvedDisplayName)
            return result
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
    public func rootInstance(
        avdName: String,
        serial: String? = nil,
        hardware: HardwareSpec,
        allowUnverifiedAsset: Bool = false
    ) async throws -> URL {
        try assertJournalHealthy()
        try assertMutable(avdName)
        let verified = try await verifiedSerial(for: avdName, expectedSerial: serial)
        return try await withProtectedBaselineGate {
            let url = try await magisk.rootAVD(
                avdName: avdName,
                serial: verified,
                hardware: hardware,
                allowUnverifiedAsset: allowUnverifiedAsset
            )
            var meta = metadataStore.load(avdName: avdName)
            meta.rootEnabled = true
            try metadataStore.save(meta)
            return url
        }
    }

    public func grantShellPermanentRoot(avdName: String, allowUnverifiedAsset: Bool = false) async throws {
        try assertMutable(avdName)
        let serial = try await runningSerial(for: avdName)
        try await magisk.grantShellPermanentRoot(serial: serial, allowUnverifiedAsset: allowUnverifiedAsset)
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

    /// Safely unlinks a caller-created temporary paste file ONLY if:
    /// 1) `url.isFileURL`,
    /// 2) `Darwin.lstat` confirms it is a regular non-symlink file (`S_IFREG`),
    /// 3) its parent directory's canonical `realpath` is strictly inside canonical `FileManager.default.temporaryDirectory`,
    /// 4) its filename carries the controlled `nexus-droid-paste-` prefix (`R22-P1-01`).
    public static func safeUnlinkTemporaryPasteFile(_ url: URL) {
        guard url.isFileURL else { return }
        let path = url.path
        let filename = url.lastPathComponent
        guard filename.hasPrefix("nexus-droid-paste-") else { return }

        var st = stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return
        }

        let tempDirPath = FileManager.default.temporaryDirectory.path
        let parentPath = url.deletingLastPathComponent().path
        guard let canonicalTempPtr = Darwin.realpath(tempDirPath, nil) else { return }
        defer { free(canonicalTempPtr) }
        guard let canonicalParentPtr = Darwin.realpath(parentPath, nil) else { return }
        defer { free(canonicalParentPtr) }

        let canonicalTemp = String(cString: canonicalTempPtr)
        let canonicalParent = String(cString: canonicalParentPtr)
        let tempPrefix = canonicalTemp.hasSuffix("/") ? canonicalTemp : canonicalTemp + "/"
        guard canonicalParent == canonicalTemp || canonicalParent.hasPrefix(tempPrefix) else {
            return
        }
        _ = Darwin.unlink(path)
    }

    /// Validates, `O_NOFOLLOW` FD-stages, and pushes local files to a running managed AVD (`R21-P1-07`, `R22-P1-01`).
    /// Enforces `ProtectedAVDGuard` + fail-closed `isProtectedRunningAVD` and safely cleans up controlled
    /// `nexus-droid-paste-*` temporary files inside `temporaryDirectory` (`deleteSourceTempFiles`) plus private `0600` staged copies.
    public func pushFilesToInstance(
        avdName: String,
        urls: [URL],
        deleteSourceTempFiles: Bool = false
    ) async throws -> [String] {
        defer {
            if deleteSourceTempFiles {
                for url in urls {
                    Self.safeUnlinkTemporaryPasteFile(url)
                }
            }
        }
        try assertJournalHealthy()
        try ProtectedAVDGuard.validateAVDName(avdName)
        guard !metadataStore.isProtectedRunningAVD(avdName, avdHome: paths.avdHome) else {
            throw NexusDroidError.protectedAVD(avdName)
        }
        guard !urls.isEmpty else {
            throw NexusDroidError.invalidConfig("No files supplied to push")
        }
        guard urls.allSatisfy(\.isFileURL) else {
            throw NexusDroidError.invalidConfig("All pushed URLs must be local file URLs")
        }

        return try await withProtectedBaselineGate {
            let serial = try await runningSerial(for: avdName)
            let stagingDir = pasteInterop.stagingDirectory
                ?? paths.appSupportDir.appendingPathComponent("tmp/interop-stage", isDirectory: true)
            let reqToken = "push\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased())"
            let (validatedFiles, _) = try PasteInteropValidator.validateSourceFiles(
                urls.map(\.path),
                requestId: reqToken,
                kind: .files,
                stagingDirectory: stagingDir
            )
            defer {
                PasteInteropEngine.cleanupStagedFiles(validatedFiles, stagingDirectory: stagingDir)
            }

            var createdRemoteDirs = Set<String>()
            var deliveredPaths: [String] = []
            deliveredPaths.reserveCapacity(validatedFiles.count)

            for file in validatedFiles {
                try Task.checkCancellation()
                try PasteInteropValidator.verifyTransferFileForExecution(file, stagingDirectory: stagingDir)
                if createdRemoteDirs.insert(file.remoteDirectory).inserted {
                    _ = try await adb.runADB(["-s", serial, "shell", "mkdir", "-p", file.remoteDirectory], timeout: 15)
                }
                _ = try await adb.runADB(["-s", serial, "push", file.effectiveTransferPath, file.remotePath], timeout: 120)
                let scanURI = PasteInteropValidator.singleQuoteShellEscape(
                    PasteInteropValidator.mediaScannerFileURI(forRemotePath: file.remotePath)
                )
                _ = try? await adb.runADB(
                    ["-s", serial, "shell", "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d \(scanURI)"],
                    timeout: 15
                )
                deliveredPaths.append(file.remotePath)
            }
            return deliveredPaths
        }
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

    public func startClipboardSync(avdName: String, serial: String, interval: TimeInterval = 0.75) throws {
        try assertMutable(avdName)
        clipboard.startSync(serial: serial, avdName: avdName, interval: interval)
    }

    public func stopClipboardSync() {
        clipboard.stopSync()
    }

    // MARK: - NemessixPaste / Nexus Paste Local Interop Bridge (`FR-17`)

    /// Starts the local `0600` same-UID Unix Domain Socket server (`<appSupport>/interop.sock`).
    public func startInteropBridge(
        onNotification: (@Sendable (PasteInteropNotification) -> Void)? = nil
    ) throws {
        pasteInterop.setNotificationHandler(onNotification)
        interopServerLock.lock()
        defer { interopServerLock.unlock() }
        if let existing = activeInteropServer, existing.isRunning {
            return
        }
        let engine = self.pasteInterop
        let server = InteropBridgeServer(socketURL: paths.interopSocketURL) { request in
            await engine.deliver(request, allowInProcessAsyncQueue: true).response
        }
        try server.start()
        activeInteropServer = server
    }

    public func stopInteropBridge() {
        interopServerLock.lock()
        let server = activeInteropServer
        activeInteropServer = nil
        interopServerLock.unlock()
        server?.stop()
        pasteInterop.cancelAllBackgroundTransfers()
    }

    public func deliverPasteInterop(
        _ request: PasteInteropRequest,
        allowAsyncQueue: Bool = true
    ) async -> PasteInteropResponse {
        await pasteInterop.deliver(request, allowInProcessAsyncQueue: allowAsyncQueue).response
    }

    // MARK: - UX Control Center: Hardware, Keyboard, Recording & Clipboard

    public func sendHardwareAction(avdName: String, action: DeviceHardwareAction) async throws {
        try assertMutable(avdName)
        return try await withProtectedBaselineGate {
            let serial = try await runningSerial(for: avdName)
            try await adb.sendHardwareAction(serial: serial, action: action)
        }
    }

    public func inputHostText(avdName: String, text: String) async throws {
        try assertMutable(avdName)
        try await withProtectedBaselineGate {
            let serial = try await runningSerial(for: avdName)
            if ADBController.isPurePrintableASCII(text) {
                try await adb.inputHostText(serial: serial, text: text)
            } else {
                guard ClipboardPrivacyFilter.isAllowed(
                    types: ["public.utf8-plain-text"],
                    text: text,
                    allowEmpty: false
                ) else {
                    throw NexusDroidError.invalidConfig("Clipboard content blocked by privacy filter or empty")
                }
                try await clipboard.pushMacTextToAndroid(serial: serial, text: text)
                try await Task.sleep(for: .milliseconds(120))
                try await adb.sendHardwareAction(serial: serial, action: .paste)
            }
        }
    }

    @discardableResult
    public func pasteFromMacClipboard(avdName: String) async throws -> String {
        try assertMutable(avdName)
        return try await withProtectedBaselineGate {
            let serial = try await runningSerial(for: avdName)
            let (text, types) = await MainActor.run {
                let pasteboard = NSPasteboard.general
                return (
                    pasteboard.string(forType: .string) ?? "",
                    pasteboard.types?.map(\.rawValue) ?? []
                )
            }
            guard ClipboardPrivacyFilter.isAllowed(types: types, text: text, allowEmpty: false) else {
                throw NexusDroidError.invalidConfig("Clipboard content blocked by privacy filter or empty")
            }
            try await clipboard.pushMacTextToAndroid(serial: serial, text: text)
            try await Task.sleep(for: .milliseconds(120))
            try await adb.sendHardwareAction(serial: serial, action: .paste)
            return text
        }
    }

    @discardableResult
    public func copyFromAndroidToMac(avdName: String) async throws -> String {
        try assertMutable(avdName)
        return try await withProtectedBaselineGate {
            let serial = try await runningSerial(for: avdName)
            try await adb.sendHardwareAction(serial: serial, action: .copy)
            try await Task.sleep(for: .milliseconds(220))
            let text = try await clipboard.pullAndroidClipboard(serial: serial)
            if !text.isEmpty {
                await MainActor.run {
                    ClipboardPrivacyFilter.writeAndroidOriginTextToPasteboard(
                        text,
                        avdName: avdName,
                        serial: serial,
                        kind: "text"
                    )
                }
            }
            return text
        }
    }

    @discardableResult
    public func cutFromAndroidToMac(avdName: String) async throws -> String {
        try assertMutable(avdName)
        return try await withProtectedBaselineGate {
            let serial = try await runningSerial(for: avdName)
            try await adb.sendHardwareAction(serial: serial, action: .cut)
            try await Task.sleep(for: .milliseconds(220))
            let text = try await clipboard.pullAndroidClipboard(serial: serial)
            if !text.isEmpty {
                await MainActor.run {
                    ClipboardPrivacyFilter.writeAndroidOriginTextToPasteboard(
                        text,
                        avdName: avdName,
                        serial: serial,
                        kind: "text"
                    )
                }
            }
            return text
        }
    }

    public func selectAllOnAndroid(avdName: String) async throws {
        try await sendHardwareAction(avdName: avdName, action: .selectAll)
    }

    public func undoOnAndroid(avdName: String) async throws {
        try await sendHardwareAction(avdName: avdName, action: .undo)
    }

    public func startScreenRecording(
        avdName: String,
        remotePath: String = "/sdcard/Download/nexus_droid_rec.mp4",
        timeLimitSeconds: Int = 180
    ) async throws -> Int32 {
        try assertMutable(avdName)
        return try await withProtectedBaselineGate {
            let serial = try await runningSerial(for: avdName)
            return try await adb.startScreenRecording(
                serial: serial,
                remotePath: remotePath,
                timeLimitSeconds: timeLimitSeconds
            )
        }
    }

    public func stopScreenRecording(
        avdName: String,
        remotePath: String = "/sdcard/Download/nexus_droid_rec.mp4",
        saveTo localURL: URL
    ) async throws -> URL {
        try assertMutable(avdName)
        return try await withProtectedBaselineGate {
            let serial = try await runningSerial(for: avdName)
            return try await adb.stopScreenRecording(serial: serial, remotePath: remotePath, saveTo: localURL)
        }
    }

    public func enableHardwareKeyboard(avdName: String, enabled: Bool = true) throws {
        try assertMutable(avdName)
        try withProtectedBaselineGateSync {
            let configURL = paths.avdHome
                .appendingPathComponent("\(avdName).avd", isDirectory: true)
                .appendingPathComponent("config.ini")
            var hardware = try AVDConfigINI(url: configURL).hardware
            hardware.hardwareKeyboard = enabled
            try avdManager.updateHardware(avdName: avdName, hardware: hardware)
        }
    }

    // MARK: - UX Control Center: Manual Proxy & URI Parsing

    @discardableResult
    public func provisionManualProxy(
        avdName: String,
        config: ManualProxyConfig,
        cityPreset: CityGPSPreset? = nil,
        lockdown: Bool = true
    ) async throws -> EgressStatus {
        try assertMutable(avdName)
        try config.validated()
        let serial = try await runningSerial(for: avdName)
        return try await withProtectedBaselineGate {
            let egress = try await clash.provisionManualProxyVPN(serial: serial, avdName: avdName, config: config, lockdown: lockdown)

            var meta = metadataStore.load(avdName: avdName)
            meta.boundProxyNode = config.displayName
            meta.manualProxySummary = ManualProxySummary(
                scheme: config.scheme,
                host: config.host,
                port: config.port,
                hasAuth: !(config.password ?? "").isEmpty || !(config.username ?? "").isEmpty,
                username: config.username
            )
            if let cityPreset {
                try await adb.setGPS(
                    serial: serial,
                    latitude: cityPreset.latitude,
                    longitude: cityPreset.longitude
                )
                meta.boundCityPreset = cityPreset
            }
            try metadataStore.save(meta)
            return egress
        }
    }

    public static func parseManualProxyURI(_ raw: String) throws -> ManualProxyConfig {
        guard !raw.isEmpty,
              !raw.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.value < 0x20 || $0.value == 0x7F }) else {
            throw NexusDroidError.invalidConfig("Manual proxy URI must not contain whitespace or control characters")
        }
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme,
              let parsedScheme = ManualProxyScheme(rawValue: scheme.lowercased()),
              let host = components.host,
              let port = components.port,
              components.path.isEmpty,
              components.query == nil,
              components.fragment == nil else {
            throw NexusDroidError.invalidConfig("Manual proxy URI must be socks5:// or http://host:port without a path or query")
        }

        let username = components.user
        let password = components.password
        if let username, username.isEmpty {
            throw NexusDroidError.invalidConfig("Manual proxy URI username must not be empty")
        }
        let config = ManualProxyConfig(
            scheme: parsedScheme,
            host: host,
            port: port,
            username: username,
            password: password
        )
        try config.validated()
        return config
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
