import AppKit
import Foundation
import NexusDroidCore
import Observation
import Synchronization
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Appearance Preference

enum AppAppearance: String, CaseIterable, Identifiable, Hashable, Sendable {
    case system
    case light
    case dark

    static let storageKey = "nexusDroid.appearance"

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var systemImage: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    func displayName(strings: DroidStrings) -> String {
        switch self {
        case .system: return strings.settingsAppearanceSystem
        case .light: return strings.settingsAppearanceLight
        case .dark: return strings.settingsAppearanceDark
        }
    }
}

// MARK: - Toast Notification

struct DroidToast: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case info
        case success
        case warning
        case error
    }

    let id = UUID()
    let message: String
    let kind: Kind
}

// MARK: - MuMu Import Candidate

struct MuMuImportProfile: Identifiable, Equatable, Sendable {
    let id: String
    let vmKey: String
    let vmName: String
    let identity: DeviceIdentity
    let hardwareSummary: String

    init(vmKey: String, vmName: String, identity: DeviceIdentity, hardwareSummary: String) {
        self.id = vmKey
        self.vmKey = vmKey
        self.vmName = vmName
        self.identity = identity
        self.hardwareSummary = hardwareSummary
    }
}

// MARK: - Main Workstation ViewModel

@Observable
@MainActor
final class DroidViewModel {
    let service: NexusDroidService

    private static let mirroringKey = "nexus.droid.mirroring.preferences.v1"
    private(set) var mirroringPreferences: MirroringPreferences
    @ObservationIgnored private(set) var mirroringWindowManager: MirroringWindowManager!
    @ObservationIgnored private var attachments: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var serverFetch: Task<Void, Error>?

    // Core Data
    var instances: [AVDInstance] = []
    var selectedInstanceName: String? = nil
    var selectedTab: NexusDroidTab = .overview

    // Diagnostics & Host Context
    var doctorReport: DoctorReport? = nil
    var installedImages: [SystemImageInfo] = []
    var hostClashNodes: [ClashProxyNode] = []

    // Per-instance live caches (preserved across 1.5s background polls while running)
    var egressByAVD: [String: EgressStatus] = [:]
    var rootStatusByAVD: [String: RootStatus] = [:]
    var snapshotsByAVD: [String: [SnapshotInfo]] = [:]
    var installedAppsByAVD: [String: [InstalledAppInfo]] = [:]
    var logcatByAVD: [String: String] = [:]

    // Optimistic transition & live device control state
    var bootingAVDs: Set<String> = []
    var stoppingAVDs: Set<String> = []
    var recordingAVDs: Set<String> = []
    var recordingRemotePathsByAVD: [String: String] = [:]

    // Clipboard Single-Target Sync & Mac Shortcut Bridge
    var clipboardSyncTargetAVD: String? = nil
    var macShortcutBridgeEnabled: Bool = false
    var macShortcutBridgePreferred: Bool = true {
        didSet {
            UserDefaults.standard.set(macShortcutBridgePreferred, forKey: Self.shortcutBridgePrefKey)
        }
    }
    var emulatorCompanionDockEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(emulatorCompanionDockEnabled, forKey: Self.companionDockStorageKey)
            companionDockManager?.isEnabled = emulatorCompanionDockEnabled
        }
    }
    var accessibilityNotice: String? = nil
    var quickInputFocusTrigger: UUID = UUID()

    // Sheets & UI State
    var showCreationWizard: Bool = false
    var showSettingsDoctor: Bool = false
    var showBootstrapWizard: Bool = false
    var openBootstrapAfterDoctorDismiss: Bool = false
    var bootstrapPlan: BootstrapPlan? = nil
    var bootstrapProgress: BootstrapProgressEvent? = nil
    var isBootstrapping: Bool = false
    var bootstrapError: String? = nil
    var bootstrapLastResult: BootstrapResult? = nil
    var managedAssets: [ManagedAssetStatus] = []
    var busyAssetIDs: Set<ManagedAssetID> = []
    var assetDownloadProgress: [ManagedAssetID: Double] = [:]
    var showRightControlRail: Bool = true {
        didSet {
            UserDefaults.standard.set(showRightControlRail, forKey: Self.rightRailStorageKey)
        }
    }
    var isLoading: Bool = false
    var isRefreshingDoctor: Bool = false
    var busyAVDs: Set<String> = []
    var busyMessage: String? = nil
    var provisioningStageText: String? = nil
    var errorBanner: String? = nil
    var toast: DroidToast? = nil

    @ObservationIgnored
    private static let rightRailStorageKey = "nexusDroid.showRightControlRail"

    @ObservationIgnored
    private static let shortcutBridgePrefKey = "nexusDroid.macShortcutBridgePreferred"

    @ObservationIgnored
    private static let companionDockStorageKey = "nexusDroid.emulatorCompanionDockEnabled"

    @ObservationIgnored
    let shortcutBridge = MacShortcutBridge()

    @ObservationIgnored
    private var companionDockManager: EmulatorCompanionDockManager? = nil

    @ObservationIgnored
    private var refreshInFlight: Bool = false

    @ObservationIgnored
    private var startTasksByAVD: [String: Task<AVDInstance?, Error>] = [:]

    @ObservationIgnored
    private var hasEvaluatedFirstRunBootstrap: Bool = false

    @ObservationIgnored
    private var activeBootstrapTask: Task<Void, Never>?

    @ObservationIgnored
    private var doctorRefreshGeneration: UInt64 = 0

    @ObservationIgnored
    private var bootstrapRunID: UInt64 = 0

    @ObservationIgnored
    private var lastBootstrapSequence: UInt64 = 0

    @ObservationIgnored
    private var willTerminateObserver: NSObjectProtocol? = nil

    var appVersion: String {
        NexusDroidVersion.current
    }

    func isProtectedAVD(_ avdName: String) -> Bool {
        service.metadataStore.isProtected(avdName)
    }

    // Appearance (persisted)
    var appearance: AppAppearance {
        didSet {
            guard appearance != oldValue else { return }
            UserDefaults.standard.set(appearance.rawValue, forKey: AppAppearance.storageKey)
        }
    }

    @ObservationIgnored
    private var pollingTask: Task<Void, Never>? = nil

    @ObservationIgnored
    private var toastDismissTask: Task<Void, Never>? = nil

    init(service: NexusDroidService = NexusDroidService()) {
        self.service = service
        mirroringPreferences = UserDefaults.standard.data(forKey: Self.mirroringKey)
            .flatMap { try? JSONDecoder().decode(MirroringPreferences.self, from: $0) } ?? MirroringPreferences()
        let storedAppearance = UserDefaults.standard.string(forKey: AppAppearance.storageKey)
        self.appearance = storedAppearance.flatMap(AppAppearance.init(rawValue:)) ?? .system
        if UserDefaults.standard.object(forKey: Self.rightRailStorageKey) != nil {
            self.showRightControlRail = UserDefaults.standard.bool(forKey: Self.rightRailStorageKey)
        } else {
            self.showRightControlRail = true
        }
        if UserDefaults.standard.object(forKey: Self.shortcutBridgePrefKey) != nil {
            self.macShortcutBridgePreferred = UserDefaults.standard.bool(forKey: Self.shortcutBridgePrefKey)
        } else {
            self.macShortcutBridgePreferred = true
        }
        if UserDefaults.standard.object(forKey: Self.companionDockStorageKey) != nil {
            self.emulatorCompanionDockEnabled = UserDefaults.standard.bool(forKey: Self.companionDockStorageKey)
        } else {
            self.emulatorCompanionDockEnabled = true
        }
        mirroringWindowManager = MirroringWindowManager(
            service: service,
            preferencesProvider: { [weak self] in self?.mirroringPreferences ?? MirroringPreferences() },
            actions: .init(
                onStopInstance: { [weak self] name in
                    guard let self, let instance = self.managedInstance(name) else { return }
                    Task { await self.stopInstance(instance) }
                },
                onInstallAPK: { [weak self] name, urls in
                    self?.confirmInstallation(name, urls: urls)
                },
                onPushFiles: { [weak self] name, urls in
                    Task { await self?.pushFilesToInstance(avdName: name, urls: urls) }
                },
                onTakeScreenshot: { [weak self] name, copy in
                    guard let self, let instance = self.managedInstance(name) else { return }
                    Task { await self.captureScreenshot(for: instance, copyToClipboard: copy) }
                },
                onToggleRecording: { [weak self] name in
                    guard let self, let instance = self.managedInstance(name) else { return }
                    Task { await self.toggleScreenRecording(for: instance) }
                },
                onQuickSnapshot: { [weak self] name in
                    guard let self, let instance = self.managedInstance(name) else { return }
                    Task { await self.quickSnapshot(for: instance) }
                },
                onSwitchToClassicQt: { [weak self] name in self?.switchInstanceToClassicQt(avdName: name) },
                onToast: { [weak self] message, warning in self?.showToast(message, kind: warning ? .warning : .info) }
            )
        )
        self.shortcutBridge.onShortcut = { [weak self] avdName, shortcut in
            guard let self else { return }
            guard let inst = self.instances.first(where: { $0.name == avdName && $0.state == .running && !$0.isProtected }) else {
                return
            }
            Task { @MainActor in
                switch shortcut {
                case .copy:
                    await self.copyFromAndroidToMac(for: inst)
                case .paste:
                    await self.pasteFromMacClipboard(for: inst)
                case .cut:
                    await self.cutFromAndroidToMac(for: inst)
                case .selectAll:
                    await self.selectAllOnAndroid(for: inst)
                case .undo:
                    await self.undoOnAndroid(for: inst)
                }
            }
        }
    }

    // MARK: - Computed Properties

    var selectedInstance: AVDInstance? {
        guard let name = selectedInstanceName else { return nil }
        return instances.first(where: { $0.name == name })
    }

    var runningInstances: [AVDInstance] {
        instances.filter { $0.state == .running }
    }

    var activeInstances: [AVDInstance] {
        instances.filter { $0.state == .running || $0.state == .booting || $0.state == .stopping }
    }

    var stoppedInstances: [AVDInstance] {
        instances.filter { $0.state == .stopped || $0.state == .error }
    }

    func isRecording(_ avdName: String) -> Bool {
        recordingAVDs.contains(avdName)
    }

    var totalRunningRSSMB: Double {
        runningInstances.compactMap { $0.telemetry?.rssMB }.reduce(0, +)
    }

    var totalPhysicalMemoryGB: Double {
        Double(ProcessInfo.processInfo.physicalMemory) / (1024.0 * 1024.0 * 1024.0)
    }

    var memoryPressureRatio: Double {
        let totalMB = totalPhysicalMemoryGB * 1024.0
        guard totalMB > 0 else { return 0 }
        return totalRunningRSSMB / totalMB
    }

    func isBusy(_ avdName: String) -> Bool {
        busyAVDs.contains(avdName)
    }

    func resolvedEgress(for instance: AVDInstance) -> EgressStatus? {
        egressByAVD[instance.name] ?? instance.egress
    }

    func resolvedRootStatus(for instance: AVDInstance) -> RootStatus {
        rootStatusByAVD[instance.name] ?? instance.rootStatus
    }

    func countryFlag(for instance: AVDInstance) -> String? {
        if let egress = resolvedEgress(for: instance), !egress.country.isEmpty {
            return Self.flagEmoji(forCountryCode: egress.country)
        }
        if let city = instance.metadata.boundCityPreset {
            return String(city.displayName.prefix(2))
        }
        if let node = instance.metadata.boundProxyNode {
            for flag in ["🇰🇷", "🇬🇧", "🇺🇸", "🇯🇵", "🇸🇬", "🇭🇰", "🇹🇼", "🇩🇪", "🇫🇷", "🇨🇦"] {
                if node.contains(flag) { return flag }
            }
        }
        return nil
    }

    static func flagEmoji(forCountryCode code: String) -> String {
        let upper = code.uppercased()
        guard upper.count == 2 else { return "🌐" }
        let base: UInt32 = 127397
        var scalars = String.UnicodeScalarView()
        for scalar in upper.unicodeScalars {
            guard let regional = UnicodeScalar(base + scalar.value) else { return "🌐" }
            scalars.append(regional)
        }
        return String(scalars)
    }

    // MARK: - Polling & Initial Bootstrap

    func updateMirroringPreferences(_ update: (inout MirroringPreferences) -> Void) {
        update(&mirroringPreferences)
        if let data = try? JSONEncoder().encode(mirroringPreferences) {
            UserDefaults.standard.set(data, forKey: Self.mirroringKey)
        }
        mirroringWindowManager.updatePreferences(mirroringPreferences)
        configureClassicIntegration()
    }

    private func stopClassicIntegration() {
        companionDockManager?.stopTracking()
        companionDockManager = nil
        if shortcutBridge.isEnabled { shortcutBridge.stop() }
        macShortcutBridgeEnabled = false
        accessibilityNotice = nil
    }

    private func configureClassicIntegration() {
        guard mirroringPreferences.displayBackend == .classicQtWindow else {
            stopClassicIntegration()
            return
        }
        if companionDockManager == nil {
            let manager = EmulatorCompanionDockManager(viewModel: self, localization: LocalizationStore.shared)
            manager.isEnabled = emulatorCompanionDockEnabled
            manager.startTracking()
            companionDockManager = manager
        }
        if macShortcutBridgePreferred && !shortcutBridge.isEnabled {
            let started = shortcutBridge.start(promptForAccessibility: false)
            macShortcutBridgeEnabled = started
            accessibilityNotice = started ? nil : shortcutBridge.accessibilityWarning
        }
    }

    func startPolling() {
        configureClassicIntegration()
        if willTerminateObserver == nil {
            willTerminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stopPolling()
                }
            }
        }
        do {
            try service.startInteropBridge { [weak self] notification in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let kind: DroidToast.Kind
                    switch notification.level {
                    case .info: kind = .info
                    case .success: kind = .success
                    case .warning: kind = .warning
                    case .error: kind = .error
                    }
                    self.showToast(notification.message, kind: kind)
                }
            }
        } catch {
            NSLog("NexusDroid interop bridge start failed: %@", SecretRedactor.redact(error.localizedDescription))
        }
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshAll()
            while !Task.isCancelled {
                let hasActive = self.instances.contains {
                    $0.state == .running || $0.state == .booting || $0.state == .stopping
                } || !self.busyAVDs.isEmpty
                try? await Task.sleep(for: .milliseconds(hasActive ? 1500 : 3000))
                if Task.isCancelled { break }
                await self.refreshInstances(silent: true)
            }
        }
    }

    func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
        stopClassicIntegration()
        for task in attachments.values { task.cancel() }
        attachments.removeAll()
        serverFetch?.cancel()
        mirroringWindowManager.closeAllWindows()
        service.stopInteropBridge()
        if let obs = willTerminateObserver {
            NotificationCenter.default.removeObserver(obs)
            willTerminateObserver = nil
        }
    }

    func refreshAll() async {
        isLoading = true
        defer { isLoading = false }
        refreshDoctor()
        refreshHostClashNodes()
        await refreshInstances(silent: false)
    }

    func refreshInstances(silent: Bool = false) async {
        if silent && refreshInFlight { return }
        refreshInFlight = true
        defer { refreshInFlight = false }
        do {
            let fetched = try await service.listInstances()
            let merged: [AVDInstance] = fetched.map { item in
                var copy = item

                // Reconcile optimistic booting / stopping states against live QEMU/ADB truth
                switch item.state {
                case .running:
                    bootingAVDs.remove(item.name)
                    if stoppingAVDs.contains(item.name) {
                        copy.state = .stopping
                    }
                case .booting:
                    if stoppingAVDs.contains(item.name) {
                        copy.state = .stopping
                    }
                case .stopping:
                    break
                case .stopped, .error:
                    stoppingAVDs.remove(item.name)
                    if bootingAVDs.contains(item.name), item.state == .stopped {
                        copy.state = .booting
                    } else {
                        // Process exited (clean stop, window closed, emu kill, or crash): purge stale runtime caches
                        egressByAVD.removeValue(forKey: item.name)
                        snapshotsByAVD.removeValue(forKey: item.name)
                        installedAppsByAVD.removeValue(forKey: item.name)
                        recordingAVDs.remove(item.name)
                        recordingRemotePathsByAVD.removeValue(forKey: item.name)
                        if item.lastErrorSummary != nil {
                            copy.state = .error
                        }
                    }
                }

                if copy.state == .running, let cachedEgress = egressByAVD[item.name] {
                    copy.egress = cachedEgress
                }
                if let cachedRoot = rootStatusByAVD[item.name] {
                    copy.rootStatus = cachedRoot
                }
                return copy
            }
            if self.instances != merged {
                self.instances = merged
            }

            if mirroringPreferences.displayBackend == .classicQtWindow {
                // Synchronize running emulator PIDs with MacShortcutBridge
                var pidMap: [pid_t: String] = [:]
                var runningManaged: [String] = []
                for inst in merged where inst.state == .running && !inst.isProtected {
                    runningManaged.append(inst.name)
                    if let pid = inst.telemetry?.pid {
                        pidMap[pid] = inst.name
                    }
                }
                shortcutBridge.updateRunningEmulators(pidToAVD: pidMap, runningManagedAVDs: runningManaged)

                // Auto-activate MacShortcutBridge the instant Accessibility permission is granted
                if macShortcutBridgePreferred && !shortcutBridge.isEnabled && MacShortcutBridge.isAccessibilityTrusted(prompt: false) {
                    let started = shortcutBridge.start(promptForAccessibility: false)
                    macShortcutBridgeEnabled = started
                    if started {
                        accessibilityNotice = nil
                    }
                }
                companionDockManager?.syncNow()
            }

            if let selected = selectedInstanceName, !merged.contains(where: { $0.name == selected }) {
                self.selectedInstanceName = merged.first?.name
            } else if selectedInstanceName == nil {
                self.selectedInstanceName = merged.first(where: { $0.state == .running })?.name ?? merged.first?.name
            }

            // Immediately stop clipboard sync if target AVD is no longer running
            if let target = clipboardSyncTargetAVD {
                if let targetInst = merged.first(where: { $0.name == target }), targetInst.state == .running {
                    // still active
                } else {
                    service.stopClipboardSync()
                    clipboardSyncTargetAVD = nil
                }
            }
        } catch {
            if !silent {
                reportError(error)
            }
        }
    }

    func refreshDoctor() {
        doctorRefreshGeneration &+= 1
        let generation = doctorRefreshGeneration
        isRefreshingDoctor = true
        let svc = self.service
        Task.detached(priority: .userInitiated) {
            let report = svc.runDoctor()
            let images = svc.installedSystemImages()
            await MainActor.run { [weak self] in
                guard let self, self.doctorRefreshGeneration == generation else { return }
                self.isRefreshingDoctor = false
                self.doctorReport = report
                self.installedImages = images
                self.evaluateFirstRunBootstrapIfNeeded(report: report)
            }
        }
    }

    private func evaluateFirstRunBootstrapIfNeeded(report: DoctorReport) {
        guard !hasEvaluatedFirstRunBootstrap else { return }
        hasEvaluatedFirstRunBootstrap = true
        if report.sdkReady && report.jbrDetected {
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshBootstrapPlan()
            self.showBootstrapWizard = true
        }
    }

    // MARK: - Environment Bootstrap & Managed Assets

    func refreshBootstrapPlan(options: BootstrapOptions = .init()) async {
        let plan = await service.auditBootstrap(options: options)
        self.bootstrapPlan = plan
    }

    func refreshManagedAssets() async {
        let statuses = await service.listManagedAssets()
        self.managedAssets = statuses
    }

    func runBootstrap(
        options: BootstrapOptions,
        assetIDs: [ManagedAssetID] = [],
        customAssetMirrorPrefix: String? = nil
    ) async {
        guard !isBootstrapping else { return }
        isBootstrapping = true
        bootstrapError = nil
        bootstrapLastResult = nil
        bootstrapProgress = nil
        bootstrapRunID &+= 1
        lastBootstrapSequence = 0
        let capturedRunID = bootstrapRunID
        let sequence = Atomic<UInt64>(0)

        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.bootstrapRunID == capturedRunID {
                    self.activeBootstrapTask = nil
                }
            }
            guard let self = self else { return }
            do {
                let result = try await self.service.runBootstrap(
                    options: options,
                    assetIDs: assetIDs,
                    customAssetMirrorPrefix: customAssetMirrorPrefix
                ) { event in
                    let seq = sequence.add(1, ordering: .relaxed).newValue
                    let viewModel = self
                    Task { @MainActor [weak viewModel] in
                        guard let viewModel,
                              capturedRunID == viewModel.bootstrapRunID,
                              seq > viewModel.lastBootstrapSequence else { return }
                        viewModel.lastBootstrapSequence = seq
                        viewModel.bootstrapProgress = BootstrapProgressEvent(
                            phase: event.phase,
                            stepIndex: event.stepIndex,
                            totalSteps: event.totalSteps,
                            fraction: event.fraction,
                            message: SecretRedactor.redact(event.message),
                            bytesDownloaded: event.bytesDownloaded,
                            bytesTotal: event.bytesTotal
                        )
                    }
                }
                self.bootstrapLastResult = result
                self.isBootstrapping = false

                if result.finalPhase == .ready {
                    self.doctorReport = result.doctorReport
                    self.installedImages = result.doctorReport.installedImages
                    self.refreshDoctor()
                    await self.refreshBootstrapPlan(options: options)
                    await self.refreshManagedAssets()
                    await self.refreshInstances(silent: true)
                    self.showToast(
                        L10n.tr(
                            "环境初始化完成，SDK 与 Java 17+ 已就绪",
                            "Environment bootstrap complete — SDK & Java 17+ ready"
                        ),
                        kind: .success
                    )
                } else if result.finalPhase == .cancelled {
                    await self.refreshBootstrapPlan(options: options)
                    self.showToast(
                        L10n.tr(
                            "已取消环境初始化，临时文件已清理",
                            "Bootstrap cancelled; temporary files cleaned"
                        ),
                        kind: .warning
                    )
                } else if let msg = result.errorMessage, !msg.isEmpty {
                    let safe = SecretRedactor.redact(msg)
                    self.bootstrapError = safe
                    self.showToast(safe, kind: .error)
                }
            } catch is CancellationError {
                let svc = self.service
                let refreshed = Task.detached(priority: .userInitiated) { () -> (DoctorReport, [SystemImageInfo]) in
                    let report = svc.runDoctor()
                    return (report, svc.installedSystemImages())
                }
                self.isBootstrapping = false
                await self.refreshBootstrapPlan(options: options)
                let (report, images) = await refreshed.value
                self.doctorReport = report
                self.installedImages = images
                self.showToast(
                    L10n.tr(
                        "已取消环境初始化，临时文件已清理",
                        "Bootstrap cancelled; temporary files cleaned"
                    ),
                    kind: .warning
                )
            } catch {
                let svc = self.service
                let refreshed = Task.detached(priority: .userInitiated) { () -> (DoctorReport, [SystemImageInfo]) in
                    let report = svc.runDoctor()
                    return (report, svc.installedSystemImages())
                }
                self.isBootstrapping = false
                let safe = SecretRedactor.redact(error.localizedDescription)
                self.bootstrapError = safe
                await self.refreshBootstrapPlan(options: options)
                let (report, images) = await refreshed.value
                self.doctorReport = report
                self.installedImages = images
                self.showToast(safe, kind: .error)
            }
        }
        activeBootstrapTask = task
        await task.value
    }

    func cancelBootstrap() async {
        activeBootstrapTask?.cancel()
        await service.cancelBootstrap()
    }

    func fetchManagedAsset(_ id: ManagedAssetID, customMirrorPrefix: String? = nil) async {
        guard !busyAssetIDs.contains(id) else { return }
        busyAssetIDs.insert(id)
        assetDownloadProgress[id] = 0
        defer {
            busyAssetIDs.remove(id)
            assetDownloadProgress.removeValue(forKey: id)
        }
        do {
            let status = try await service.fetchManagedAsset(
                id,
                customMirrorPrefix: customMirrorPrefix
            ) { [weak self] fraction, _, _ in
                Task { @MainActor [weak self] in
                    self?.assetDownloadProgress[id] = min(max(fraction, 0), 1)
                }
            }
            await refreshManagedAssets()
            refreshDoctor()
            showToast(
                L10n.tr(
                    "已下载并校验 \(status.displayName) (\(status.version))",
                    "Downloaded & verified \(status.displayName) (\(status.version))"
                ),
                kind: .success
            )
        } catch is CancellationError {
            let spec = BuiltInAssetCatalog.spec(for: id)
            showToast(
                L10n.tr(
                    "已取消下载 \(spec.displayName)",
                    "Cancelled download of \(spec.displayName)"
                ),
                kind: .warning
            )
        } catch {
            reportError(error)
        }
    }

    func verifyManagedAssets() async {
        let statuses = await service.verifyManagedAssets()
        self.managedAssets = statuses
        let validCount = statuses.filter { $0.installed && $0.checksumValid }.count
        let mismatchCount = statuses.filter { $0.installed && !$0.checksumValid }.count
        let totalCount = statuses.count
        if mismatchCount > 0 {
            showToast(
                L10n.tr(
                    "资产校验完成：\(validCount)/\(totalCount) 通过，\(mismatchCount) 项哈希不匹配",
                    "Asset verification: \(validCount)/\(totalCount) verified, \(mismatchCount) mismatch"
                ),
                kind: .warning
            )
        } else {
            showToast(
                L10n.tr(
                    "资产校验完成：\(validCount)/\(totalCount) 已就绪且 SHA-256 一致",
                    "Asset verification: \(validCount)/\(totalCount) ready & SHA-256 verified"
                ),
                kind: validCount == totalCount && totalCount > 0 ? .success : .info
            )
        }
    }

    func removeManagedAsset(_ id: ManagedAssetID) async {
        guard !busyAssetIDs.contains(id) else { return }
        busyAssetIDs.insert(id)
        defer { busyAssetIDs.remove(id) }
        let spec = BuiltInAssetCatalog.spec(for: id)
        do {
            try await service.removeManagedAsset(id)
            await refreshManagedAssets()
            refreshDoctor()
            showToast(
                L10n.tr(
                    "已移除托管缓存：\(spec.displayName)",
                    "Removed managed cache: \(spec.displayName)"
                ),
                kind: .info
            )
        } catch {
            reportError(error)
        }
    }

    func importManagedAsset(_ id: ManagedAssetID, from url: URL) async {
        guard !busyAssetIDs.contains(id) else { return }
        busyAssetIDs.insert(id)
        defer { busyAssetIDs.remove(id) }
        do {
            let status = try await service.importManagedAsset(
                id,
                from: url,
                allowUnverifiedChecksum: false
            )
            await refreshManagedAssets()
            refreshDoctor()
            showToast(
                L10n.tr(
                    "已导入并校验 \(status.displayName)",
                    "Imported & verified \(status.displayName)"
                ),
                kind: .success
            )
        } catch {
            reportError(error)
        }
    }

    func refreshHostClashNodes() {
        do {
            self.hostClashNodes = try service.listHostClashProxies()
        } catch {
            // Host Clash Party config is optional on machines without Clash Party installed
            self.hostClashNodes = []
        }
    }

    // MARK: - Notifications & Error Handling

    func showToast(_ message: String, kind: DroidToast.Kind = .info) {
        let safe = SecretRedactor.redact(message)
        toast = DroidToast(message: safe, kind: kind)
        toastDismissTask?.cancel()
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            if !Task.isCancelled {
                self?.toast = nil
            }
        }
    }

    func reportError(_ error: Error) {
        let raw = error.localizedDescription
        let safe = SecretRedactor.redact(raw)
        errorBanner = safe
        showToast(safe, kind: .error)
    }

    func reportErrorMessage(_ message: String) {
        let safe = SecretRedactor.redact(message)
        errorBanner = safe
        showToast(safe, kind: .error)
    }

    func dismissError() {
        errorBanner = nil
    }

    private func withBusy<T: Sendable>(avdName: String? = nil, message: String? = nil, _ operation: @MainActor () async throws -> T) async -> T? {
        if let avdName { busyAVDs.insert(avdName) }
        if let message { busyMessage = message }
        defer {
            if let avdName { busyAVDs.remove(avdName) }
            if busyMessage == message { busyMessage = nil }
        }
        do {
            return try await operation()
        } catch {
            reportError(error)
            return nil
        }
    }

    // MARK: - Lifecycle Actions

    private func setOptimisticState(_ state: AVDState, for avdName: String) {
        if let idx = instances.firstIndex(where: { $0.name == avdName }) {
            instances[idx].state = state
        }
    }

    private func managedInstance(_ name: String) -> AVDInstance? {
        instances.first { $0.name == name && !$0.isProtected && !isProtectedAVD(name) }
    }

    private func confirmInstallation(_ name: String, urls: [URL]) {
        guard let instance = managedInstance(name), !urls.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = L10n.tr("安装到 \(instance.effectiveDisplayName)？", "Install on \(instance.effectiveDisplayName)?")
        alert.informativeText = urls.map(\.lastPathComponent).joined(separator: "\n")
        alert.addButton(withTitle: L10n.tr("安装", "Install"))
        alert.addButton(withTitle: L10n.tr("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await installAPKs(for: instance, urls: urls) }
    }

    func pushFilesToInstance(avdName: String, urls: [URL]) async {
        guard managedInstance(avdName)?.state == .running, !urls.isEmpty else { return }
        let adb = service.adb
        do {
            try service.assertMutable(avdName)
            let serial = try await service.runningSerial(for: avdName)
            for url in urls {
                guard url.isFileURL else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else {
                    throw NexusDroidError.invalidConfig("Only regular non-symlink files can be pushed to the emulator")
                }
                // Core's runADB is internal. Use the same runner, SDK and environment.
                func runADB(_ arguments: [String]) async throws {
                    try Task.checkCancellation()
                    guard managedInstance(avdName)?.state == .running else { throw NexusDroidError.avdNotRunning(avdName) }
                    let result = try await adb.runner.run(executable: adb.paths.adbURL.path,
                                                          arguments: ["-s", serial] + arguments,
                                                          environment: adb.paths.baseEnvironment, timeout: 120)
                    guard result.succeeded else { throw CocoaError(.fileWriteUnknown) }
                }
                let rawName = url.lastPathComponent
                let cleanedName = rawName.unicodeScalars.map { scalar -> Character in
                    if scalar == "/" || scalar == "\\" || scalar.value < 0x20 || scalar.value == 0x7F {
                        return "_"
                    }
                    return Character(scalar)
                }
                var safeName = String(cleanedName).replacingOccurrences(of: "..", with: "_")
                if safeName.isEmpty || safeName == "." || safeName == "_" {
                    safeName = "file-\(UUID().uuidString.prefix(8))"
                }
                let image = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
                let directory = image ? "/sdcard/Pictures/NexusDroid/" : "/sdcard/Download/NexusDroid/"
                let remote = directory + safeName
                try await runADB(["shell", "mkdir", "-p", directory])
                try await runADB(["push", url.path, remote])
                let uri = URL(fileURLWithPath: remote).absoluteString
                let escapedURI = uri.replacingOccurrences(of: "'", with: "'\\''")
                try await runADB(["shell", "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d '\(escapedURI)'"])
            }
            showToast(L10n.tr("已发送 \(urls.count) 个文件", "Sent \(urls.count) files"), kind: .success)
        } catch {
            reportError(error)
        }
    }

    func canOpenScreen(_ instance: AVDInstance) -> Bool {
        instance.state == .running && (mirroringPreferences.displayBackend != .classicQtWindow ||
            instance.hardware.headless || mirroringWindowManager.hasWindow(for: instance.name))
    }

    func openMirroringWindow(for instance: AVDInstance) {
        guard instance.state == .running, !stoppingAVDs.contains(instance.name) else { return }
        mirroringWindowManager.openWindow(for: instance.name, displayName: instance.effectiveDisplayName,
                                          isProtected: instance.isProtected, startInBootingMode: false)
        attachMirroring(instance)
    }

    private func ensureServer() async throws {
        if let serverFetch { return try await serverFetch.value }
        let fetch = Task { [service] in
            let statuses = await service.listManagedAssets()
            if !statuses.contains(where: { $0.id == .scrcpyServer && $0.installed && $0.checksumValid }) {
                _ = try await service.assetBootstrap.fetchAsset(.scrcpyServer)
            }
        }
        serverFetch = fetch
        defer { serverFetch = nil }
        try await fetch.value
    }

    private func attachMirroring(_ instance: AVDInstance) {
        let name = instance.name
        // Cancel any stale in-flight attachment (e.g. from a previous hide/reopen cycle) before starting fresh.
        attachments.removeValue(forKey: name)?.cancel()
        var taskRef: Task<Void, Never>?
        let task = Task {
            defer {
                if let current = attachments[name], let selfTask = taskRef, current == selfTask {
                    attachments.removeValue(forKey: name)
                }
            }
            do {
                try await ensureServer()
                guard !Task.isCancelled, mirroringWindowManager.hasWindow(for: name) else { return }
                let current = instances.first { $0.name == name } ?? instance
                await mirroringWindowManager.attachAndStartStreaming(
                    for: name, displayName: current.effectiveDisplayName, isProtected: current.isProtected
                )
            } catch {
                if !Task.isCancelled {
                    mirroringWindowManager.closeWindow(for: name)
                    reportError(error)
                }
            }
        }
        taskRef = task
        attachments[name] = task
    }

    private func closeMirroring(_ name: String) {
        attachments.removeValue(forKey: name)?.cancel()
        mirroringWindowManager.closeWindow(for: name)
    }

    func switchInstanceToClassicQt(avdName: String) {
        guard var instance = managedInstance(avdName), !stoppingAVDs.contains(avdName) else { return }
        updateMirroringPreferences { $0.displayBackend = .classicQtWindow }
        // Override the headless preset for this explicit fallback only.
        instance.hardware.headless = false
        Task {
            guard await stopAndConfirm(instance), !Task.isCancelled,
                  mirroringPreferences.displayBackend == .classicQtWindow else { return }
            await startInstance(instance)
        }
    }

    func startInstance(_ instance: AVDInstance, coldBoot: Bool = false, headless: Bool? = nil) async {
        let avdName = instance.name
        guard !instance.isProtected, !isProtectedAVD(avdName) else {
            reportError(NexusDroidError.protectedAVD(avdName))
            return
        }
        let displayMode: DisplayBackendMode = headless == true || instance.hardware.headless
            ? .nativeMirroring : mirroringPreferences.displayBackend
        let label = L10n.tr("正在启动 \(avdName)…", "Starting \(avdName)…")

        // Cancel any previous in-flight start wait for the same AVD
        startTasksByAVD[avdName]?.cancel()
        bootingAVDs.insert(avdName)
        stoppingAVDs.remove(avdName)
        busyAVDs.insert(avdName)
        busyMessage = label
        setOptimisticState(.booting, for: avdName)

        if displayMode != .classicQtWindow {
            mirroringWindowManager.openWindow(for: avdName, displayName: instance.effectiveDisplayName,
                                              isProtected: instance.isProtected, startInBootingMode: true)
        } else {
            configureClassicIntegration()
        }
        let task = Task<AVDInstance?, Error> { [service] in
            try await service.startInstance(
                avdName: avdName,
                coldBoot: coldBoot,
                headless: displayMode == .nativeMirroring,
                httpProxy: nil,
                waitForBoot: true,
                useIsolatedRamdisk: true,
                displayMode: displayMode
            )
        }
        startTasksByAVD[avdName] = task

        var started: AVDInstance?
        var wasCancelled = false
        do {
            started = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            wasCancelled = task.isCancelled || Task.isCancelled
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            // If stopInstance intentionally cancelled this start wait, suppress spurious failure toasts
            if Task.isCancelled || task.isCancelled || stoppingAVDs.contains(avdName) {
                wasCancelled = true
            } else {
                reportError(error)
            }
        }

        let isCurrentTask = (startTasksByAVD[avdName] == task)
        if isCurrentTask {
            startTasksByAVD.removeValue(forKey: avdName)
        }
        // R10-P1-02: Never clear busy/booting/message or trigger a stale refresh if this start task
        // was superseded by a newer startInstance or an in-flight stopInstance.
        guard isCurrentTask, !stoppingAVDs.contains(avdName) else {
            return
        }
        bootingAVDs.remove(avdName)
        busyAVDs.remove(avdName)
        if busyMessage == label { busyMessage = nil }

        if displayMode != .classicQtWindow {
            if let started, !wasCancelled {
                attachMirroring(started)
            } else {
                closeMirroring(avdName)
            }
        }
        await refreshInstances(silent: true)
        if !wasCancelled, started != nil, !stoppingAVDs.contains(avdName) {
            showToast(L10n.tr("\(avdName) 已启动", "\(avdName) is running"), kind: .success)
            await inspectRootStatus(for: avdName, hardware: instance.hardware, silent: true)
        }
    }

    func stopInstance(_ instance: AVDInstance) async {
        _ = await stopAndConfirm(instance)
    }

    private func stopAndConfirm(_ instance: AVDInstance) async -> Bool {
        let avdName = instance.name
        let label = L10n.tr("正在停止 \(avdName)…", "Stopping \(avdName)…")

        // Immediately cancel any in-flight start wait so stop doesn't stall behind a 180s boot poll
        startTasksByAVD[avdName]?.cancel()
        startTasksByAVD.removeValue(forKey: avdName)

        stoppingAVDs.insert(avdName)
        bootingAVDs.remove(avdName)
        setOptimisticState(.stopping, for: avdName)
        if clipboardSyncTargetAVD == avdName {
            service.stopClipboardSync()
            clipboardSyncTargetAVD = nil
        }
        defer { stoppingAVDs.remove(avdName) }

        let ok = await withBusy(avdName: avdName, message: label) {
            closeMirroring(avdName)
            try await service.stopInstance(avdName: avdName)
            return true
        }
        stoppingAVDs.remove(avdName)
        egressByAVD.removeValue(forKey: avdName)
        snapshotsByAVD.removeValue(forKey: avdName)
        installedAppsByAVD.removeValue(forKey: avdName)
        recordingAVDs.remove(avdName)
        recordingRemotePathsByAVD.removeValue(forKey: avdName)
        await refreshInstances(silent: true)
        if ok == true {
            showToast(L10n.tr("\(avdName) 已停止", "\(avdName) stopped"), kind: .info)
        }
        return ok == true
    }

    func restartInstance(_ instance: AVDInstance, coldBoot: Bool = false) async {
        guard await stopAndConfirm(instance) else { return }
        try? await Task.sleep(for: .milliseconds(700))
        guard !Task.isCancelled else { return }
        await startInstance(instance, coldBoot: coldBoot)
    }

    func deleteInstance(_ instance: AVDInstance) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let label = L10n.tr("正在删除 \(instance.name)…", "Deleting \(instance.name)…")
        let ok = await withBusy(avdName: instance.name, message: label) {
            try await service.deleteInstance(avdName: instance.name)
            return true
        }
        await refreshInstances(silent: true)
        if ok == true {
            showToast(L10n.tr("已删除 \(instance.name)", "Deleted \(instance.name)"), kind: .warning)
        }
    }

    func cloneInstance(_ instance: AVDInstance, newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let label = L10n.tr("正在克隆 \(instance.name) → \(trimmed)…", "Cloning \(instance.name) → \(trimmed)…")
        let cloned = await withBusy(avdName: instance.name, message: label) {
            try await service.cloneInstance(sourceName: instance.name, newName: trimmed)
        }
        await refreshInstances(silent: true)
        if let cloned {
            selectedInstanceName = cloned.name
            showToast(L10n.tr("克隆完成：\(cloned.name)", "Cloned as \(cloned.name)"), kind: .success)
        }
    }

    func updateDisplayBranding(
        for instance: AVDInstance,
        displayName: String?,
        customBrandIcon: DeviceBrandIcon?,
        clearCustomBrandIcon: Bool = false
    ) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let label = L10n.tr("正在更新名称与图标…", "Updating display name & icon…")
        let updated = await withBusy(avdName: instance.name, message: label) {
            try await service.updateDisplayBranding(
                avdName: instance.name,
                displayName: displayName,
                customBrandIcon: customBrandIcon,
                clearCustomBrandIcon: clearCustomBrandIcon
            )
        }
        if let updated {
            mirroringWindowManager.updateDisplayName(for: instance.name, displayName: updated.effectiveDisplayName)
        }
        await refreshInstances(silent: true)
        if let updated {
            showToast(L10n.tr("已更新显示名称：\(updated.effectiveDisplayName)", "Display name updated: \(updated.effectiveDisplayName)"), kind: .success)
        }
    }

    func batchStartManaged() async {
        let targets = instances.filter { ($0.state == .stopped || $0.state == .error) && !$0.isProtected && !isBusy($0.name) }
        guard !targets.isEmpty else {
            showToast(L10n.tr("没有可启动的已停止纳管实例", "No stopped managed instances to start"), kind: .info)
            return
        }
        for instance in targets {
            guard !Task.isCancelled else { return }
            await startInstance(instance)
        }
    }

    func batchStopAll() async {
        let targets = runningInstances.filter { !$0.isProtected }
        guard !targets.isEmpty else {
            showToast(L10n.tr("当前没有运行中的实例", "No running instances to stop"), kind: .info)
            return
        }
        var stopped = 0
        for instance in targets {
            if await stopAndConfirm(instance) { stopped += 1 }
        }
        if stopped == targets.count {
            showToast(L10n.tr("已停止所有运行中的实例", "Stopped all running instances"), kind: .info)
        }
    }

    func tileWindows(columns: Int? = nil) {
        let nativeWindows = mirroringWindowManager.visibleWindows
        let options = WindowTilingOptions(columns: columns)
        if !nativeWindows.isEmpty {
            let result = service.windowTiler.tileNativeWindows(nativeWindows, options: options)
            showToast(L10n.tr("已平铺 \(result.tiledCount) 个原生镜像窗口", "Tiled \(result.tiledCount) mirroring windows"), kind: .success)
            return
        }
        if mirroringPreferences.displayBackend != .classicQtWindow {
            showToast(L10n.tr("未发现可平铺的可见原生镜像窗口", "No visible mirroring windows found to tile"), kind: .info)
            return
        }
        let result = service.windowTiler.tileRunningEmulatorsWithReport(options: options)
        if !result.accessibilityGranted {
            let msg = result.warning ?? L10n.tr(
                "需要 macOS 辅助功能权限才能平铺模拟器窗口。请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 Nexus Droid。",
                "macOS Accessibility permission is required to tile Android Emulator windows. Enable Nexus Droid in System Settings → Privacy & Security → Accessibility."
            )
            errorBanner = SecretRedactor.redact(msg)
            showToast(msg, kind: .warning)
            return
        }
        if result.tiledCount > 0 {
            if let warning = result.warning, !warning.isEmpty {
                let msg = L10n.tr(
                    "已平铺 \(result.tiledCount) 个模拟器窗口（警告：\(warning)）",
                    "Tiled \(result.tiledCount) emulator window\(result.tiledCount == 1 ? "" : "s") (warning: \(warning))"
                )
                errorBanner = SecretRedactor.redact(msg)
                showToast(msg, kind: .warning)
            } else {
                showToast(L10n.tr("已平铺 \(result.tiledCount) 个模拟器窗口", "Tiled \(result.tiledCount) emulator window\(result.tiledCount == 1 ? "" : "s")"), kind: .success)
            }
        } else if let warning = result.warning, !warning.isEmpty {
            errorBanner = SecretRedactor.redact(warning)
            showToast(warning, kind: .warning)
        } else {
            showToast(L10n.tr("未发现可平铺的可见模拟器窗口", "No visible emulator windows found to tile"), kind: .warning)
        }
    }

    func setProtection(avdName: String, protected isProtected: Bool) async {
        do {
            try service.setProtection(avdName: avdName, protected: isProtected)
            refreshDoctor()
            await refreshInstances(silent: true)
            showToast(
                isProtected
                    ? L10n.tr("已重新锁定受保护 AVD：\(avdName)", "Re-locked protected AVD: \(avdName)")
                    : L10n.tr("已解锁 AVD 保护：\(avdName)（完成后建议重新锁定）", "Unlocked protection for \(avdName) (re-lock when finished)"),
                kind: isProtected ? .success : .warning
            )
        } catch {
            reportError(error)
        }
    }

    // MARK: - Creation, Auto-Provision Pipeline & Hardware

    func createInstance(_ request: AVDCreationRequest) async -> AVDInstance? {
        let label = L10n.tr("正在创建 \(request.name)…", "Creating \(request.name)…")
        let created = await withBusy(avdName: request.name, message: label) {
            try await service.createInstance(request)
        }
        await refreshInstances(silent: true)
        if let created {
            selectedInstanceName = created.name
            selectedTab = .overview
            showToast(L10n.tr("已创建实例 \(created.name)", "Created instance \(created.name)"), kind: .success)
        }
        return created
    }

    func provisionInstance(
        request: AVDCreationRequest,
        options: ProvisioningOptions = ProvisioningOptions(),
        onStage: (@MainActor @Sendable (ProvisioningStage, String) -> Void)? = nil
    ) async -> ProvisioningReport? {
        let initialLabel = L10n.tr("正在自动编排 \(request.name)…", "Auto-provisioning \(request.name)…")
        busyAVDs.insert(request.name)
        busyMessage = initialLabel
        provisioningStageText = initialLabel
        defer {
            busyAVDs.remove(request.name)
            busyMessage = nil
            provisioningStageText = nil
        }

        do {
            let report = try await service.provisionInstance(request, options: options) { [weak self] stage, detail in
                let formatted = "[\(stage.rawValue)] \(detail)"
                Task { @MainActor [weak self] in
                    self?.provisioningStageText = formatted
                    self?.busyMessage = formatted
                    onStage?(stage, detail)
                }
            }
            if let egress = report.egress {
                egressByAVD[request.name] = egress
            }
            await refreshInstances(silent: true)
            selectedInstanceName = request.name
            selectedTab = .overview
            if let created = instances.first(where: { $0.name == request.name }), created.state == .running {
                await inspectRootStatus(for: created.name, hardware: created.hardware, silent: true)
            }
            let doneMsg = L10n.tr(
                "自动编排完成：\(request.name)（\(report.stages.count) 个阶段全部通过）",
                "Auto-provisioned \(request.name) (\(report.stages.count) stages completed)"
            )
            showToast(doneMsg, kind: .success)
            return report
        } catch {
            await refreshInstances(silent: true)
            reportError(error)
            return nil
        }
    }

    func updateHardware(for instance: AVDInstance, hardware: HardwareSpec, restartAfter: Bool) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let label = L10n.tr("正在保存硬件配置…", "Saving hardware configuration…")
        let saved = await withBusy(avdName: instance.name, message: label) {
            try service.updateHardware(avdName: instance.name, hardware: hardware)
            return true
        }
        guard saved == true else { return }
        await refreshInstances(silent: true)
        if restartAfter && instance.state == .running {
            await restartInstance(instance, coldBoot: true)
        } else {
            showToast(L10n.tr("硬件配置已写入 config.ini（纯整数 MB）", "Hardware saved to config.ini (pure integer MB)"), kind: .success)
        }
    }

    // MARK: - Device Identity

    func importMuMuBackup(from url: URL? = nil) -> [MuMuImportProfile] {
        do {
            let items = try service.importMuMuBackup(from: url)
            return items.map { MuMuImportProfile(vmKey: $0.vmKey, vmName: $0.vmName, identity: $0.identity, hardwareSummary: $0.hardwareSummary) }
        } catch {
            reportError(error)
            return []
        }
    }

    func applyIdentity(for instance: AVDInstance, identity: DeviceIdentity) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let label = L10n.tr("正在写入持久化设备身份…", "Applying persistent device identity…")
        let ok = await withBusy(avdName: instance.name, message: label) {
            try await service.applyIdentity(avdName: instance.name, identity: identity)
            return true
        }
        await refreshInstances(silent: true)
        if ok == true {
            let msg = instance.state == .running
                ? L10n.tr("设备身份已持久化并应用（resetprop）", "Device identity persisted & applied (resetprop)")
                : L10n.tr("设备身份已保存，启动并 Root 后自动生效", "Device identity saved for next rooted boot")
            showToast(msg, kind: .success)
        }
    }

    // MARK: - Root & Magisk Modules

    func inspectRootStatus(for avdName: String, hardware: HardwareSpec, silent: Bool = false) async {
        do {
            let status = try await service.inspectRootStatus(avdName: avdName, hardware: hardware)
            rootStatusByAVD[avdName] = status
            if let idx = instances.firstIndex(where: { $0.name == avdName }) {
                instances[idx].rootStatus = status
            }
        } catch {
            if !silent { reportError(error) }
        }
    }

    func rootInstance(_ instance: AVDInstance) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        let label = L10n.tr("正在对 \(instance.name) 执行隔离 rootAVD 与 Magisk 授权…", "Running isolated rootAVD + Magisk for \(instance.name)…")
        let patched = await withBusy(avdName: instance.name, message: label) {
            try await service.rootInstance(avdName: instance.name, hardware: instance.hardware)
        }
        if patched != nil {
            showToast(L10n.tr("rootAVD 完成（已保留 ramdisk.img.orig），请冷重启生效", "rootAVD finished (ramdisk.img.orig preserved). Cold-boot to activate."), kind: .success)
            await inspectRootStatus(for: instance.name, hardware: instance.hardware, silent: true)
        }
    }

    func grantShellSU(for instance: AVDInstance) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let label = L10n.tr("正在授予 Shell 永久 su 权限…", "Granting permanent Shell su…")
        let ok = await withBusy(avdName: instance.name, message: label) {
            try await service.grantShellPermanentRoot(avdName: instance.name)
            return true
        }
        if ok == true {
            showToast(L10n.tr("已授予 com.android.shell 永久 Root 权限", "Permanent Shell su granted"), kind: .success)
            await inspectRootStatus(for: instance.name, hardware: instance.hardware, silent: true)
        }
    }

    func setZygisk(for instance: AVDInstance, enabled: Bool) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let label = L10n.tr(enabled ? "正在开启 Zygisk…" : "正在关闭 Zygisk…", enabled ? "Enabling Zygisk…" : "Disabling Zygisk…")
        let ok = await withBusy(avdName: instance.name, message: label) {
            try await service.setZygiskEnabled(avdName: instance.name, enabled: enabled)
            return true
        }
        if ok == true {
            showToast(L10n.tr("Zygisk 状态已更新，重启后生效", "Zygisk updated (takes effect after reboot)"), kind: .success)
            await inspectRootStatus(for: instance.name, hardware: instance.hardware, silent: true)
        }
    }

    func installMagiskModule(for instance: AVDInstance, zipURL: URL) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let label = L10n.tr("正在安装 Magisk 模块 \(zipURL.lastPathComponent)…", "Installing Magisk module \(zipURL.lastPathComponent)…")
        let ok = await withBusy(avdName: instance.name, message: label) {
            try await service.installMagiskModule(avdName: instance.name, zipURL: zipURL)
            return true
        }
        if ok == true {
            showToast(L10n.tr("模块安装完成，重启后生效", "Module installed (reboot to activate)"), kind: .success)
            await inspectRootStatus(for: instance.name, hardware: instance.hardware, silent: true)
        }
    }

    func installFridaServer(for instance: AVDInstance, binaryURL: URL) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let label = L10n.tr("正在部署并启动 Frida Server…", "Deploying & starting Frida Server…")
        let ok = await withBusy(avdName: instance.name, message: label) {
            try await service.installFridaServer(avdName: instance.name, binaryURL: binaryURL, startNow: true)
            return true
        }
        if ok == true {
            showToast(L10n.tr("Frida Server 已启动（端口 27042）", "Frida Server started on port 27042"), kind: .success)
        }
    }

    // MARK: - Network, Residential IP & Packet Capture

    func provisionVPN(
        for instance: AVDInstance,
        boundNode: ClashProxyNode,
        fallbackNode: String? = nil,
        prebuiltConfigURL: URL? = nil,
        lockdown: Bool = false,
        alignGeo: Bool = true
    ) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        let label = L10n.tr("正在为 \(instance.name) 绑定固定家宽 \(boundNode.name)…", "Binding \(boundNode.name) to \(instance.name)…")
        let result = await withBusy(avdName: instance.name, message: label) {
            let egress = try await service.provisionVPN(
                avdName: instance.name,
                boundNodeName: boundNode.name,
                fallbackNodeName: fallbackNode,
                prebuiltConfigURL: prebuiltConfigURL,
                lockdown: lockdown
            )
            if alignGeo, let city = boundNode.suggestedCityPreset {
                try? await service.setGPS(avdName: instance.name, city: city)
            }
            return egress
        }
        if let egress = result ?? nil {
            egressByAVD[instance.name] = egress
        }
        await refreshInstances(silent: true)
        if result != nil {
            showToast(L10n.tr("固定家宽 VPN 已下发并启用 Always-on", "Residential VPN provisioned with Always-on"), kind: .success)
            if egressByAVD[instance.name] == nil {
                await checkEgressIP(for: instance)
            }
        }
    }

    func checkEgressIP(for instance: AVDInstance) async {
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        let label = L10n.tr("正在检测 \(instance.name) 实时出口 IP…", "Checking live egress IP for \(instance.name)…")
        let status = await withBusy(avdName: instance.name, message: label) {
            try await service.checkEgressIP(avdName: instance.name)
        }
        if let status {
            egressByAVD[instance.name] = status
            if let idx = instances.firstIndex(where: { $0.name == instance.name }) {
                instances[idx].egress = status
            }
            showToast(L10n.tr("出口 IP：\(status.summary)", "Egress: \(status.summary)"), kind: .success)
        }
    }

    func enablePacketCapture(for instance: AVDInstance, host: String, port: Int) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let label = L10n.tr("正在启用抓包代理 \(host):\(port)…", "Enabling capture proxy \(host):\(port)…")
        let ok = await withBusy(avdName: instance.name, message: label) {
            try await service.enablePacketCapture(avdName: instance.name, hostProxyHost: host, hostProxyPort: port)
            return true
        }
        await refreshInstances(silent: true)
        if ok == true {
            showToast(L10n.tr("已开启抓包代理 \(host):\(port)", "Capture proxy enabled at \(host):\(port)"), kind: .warning)
        }
    }

    func disablePacketCapture(for instance: AVDInstance) async {
        let label = L10n.tr("正在关闭抓包代理…", "Disabling capture proxy…")
        let ok = await withBusy(avdName: instance.name, message: label) {
            try await service.disablePacketCapture(avdName: instance.name)
            return true
        }
        await refreshInstances(silent: true)
        if ok == true {
            showToast(L10n.tr("抓包代理已关闭", "Capture proxy disabled"), kind: .info)
        }
    }

    func installSystemCA(for instance: AVDInstance, certURL: URL) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let label = L10n.tr("正在注入系统 CA 证书 \(certURL.lastPathComponent)…", "Injecting system CA \(certURL.lastPathComponent)…")
        let hash = await withBusy(avdName: instance.name, message: label) {
            try await service.installSystemCACert(avdName: instance.name, certURL: certURL, apiLevel: instance.hardware.apiLevel)
        }
        await refreshInstances(silent: true)
        if let hash {
            showToast(L10n.tr("系统 CA 已注入（\(hash).0）", "System CA injected (\(hash).0)"), kind: .warning)
        }
    }

    func setNetworkProfile(for instance: AVDInstance, profile: NetworkThrottleProfile) async {
        let label = L10n.tr("正在切换网络制式…", "Updating network throttling…")
        let ok = await withBusy(avdName: instance.name, message: label) {
            try await service.setNetworkProfile(avdName: instance.name, profile: profile)
            return true
        }
        await refreshInstances(silent: true)
        if ok == true {
            showToast(L10n.tr("网络制式已切换为 \(profile.displayName)", "Network profile set to \(profile.displayName)"), kind: .success)
        }
    }

    // MARK: - Clipboard, GPS, APK & Snapshots

    func toggleClipboardSync(for instance: AVDInstance) {
        if clipboardSyncTargetAVD == instance.name {
            service.stopClipboardSync()
            clipboardSyncTargetAVD = nil
            showToast(L10n.tr("已停止剪贴板自动同步", "Clipboard auto-sync stopped"), kind: .info)
            return
        }
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        guard let serial = instance.adbSerial, instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        do {
            try service.startClipboardSync(avdName: instance.name, serial: serial)
            clipboardSyncTargetAVD = instance.name
            showToast(L10n.tr("已开启单目标双向剪贴板同步：\(instance.name)", "Single-target clipboard sync active: \(instance.name)"), kind: .success)
        } catch {
            reportError(error)
        }
    }

    func stopClipboardSync() {
        service.stopClipboardSync()
        clipboardSyncTargetAVD = nil
        showToast(L10n.tr("已关闭剪贴板自动同步", "Clipboard auto-sync off"), kind: .info)
    }

    func pushClipboard(for instance: AVDInstance, text: String) async {
        guard !text.isEmpty else { return }
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在推送 UTF-8 剪贴板…", "Pushing UTF-8 clipboard…")) {
            try await service.pushClipboard(avdName: instance.name, text: text)
            return true
        }
        if ok == true {
            showToast(L10n.tr("已推送至 \(instance.name) 剪贴板", "Pushed to \(instance.name) clipboard"), kind: .success)
        }
    }

    func pullClipboard(for instance: AVDInstance) async -> String? {
        let pulled = await withBusy(avdName: instance.name, message: L10n.tr("正在读取设备剪贴板…", "Pulling Android clipboard…")) {
            try await service.pullClipboard(avdName: instance.name)
        }
        if let pulled {
            showToast(L10n.tr("已读取 \(pulled.count) 个字符", "Pulled \(pulled.count) chars"), kind: .info)
        }
        return pulled
    }

    func setGPS(for instance: AVDInstance, city: CityGPSPreset) async {
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在设置 GPS：\(city.displayName)…", "Setting GPS to \(city.displayName)…")) {
            try await service.setGPS(avdName: instance.name, city: city)
            return true
        }
        await refreshInstances(silent: true)
        if ok == true {
            showToast(L10n.tr("GPS 已定位到 \(city.displayName)", "GPS moved to \(city.displayName)"), kind: .success)
        }
    }

    func setGPS(for instance: AVDInstance, latitude: Double, longitude: Double) async {
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在设置自定义 GPS…", "Setting custom GPS…")) {
            try await service.setGPS(avdName: instance.name, latitude: latitude, longitude: longitude)
            return true
        }
        if ok == true {
            showToast(String(format: "GPS %.4f, %.4f", latitude, longitude), kind: .success)
        }
    }

    func installAPKs(for instance: AVDInstance, urls: [URL]) async {
        let validURLs = urls.filter {
            let ext = $0.pathExtension.lowercased()
            return ext == "apk" || ext == "xapk" || ext == "apkm"
        }
        guard !validURLs.isEmpty else {
            reportErrorMessage(L10n.tr("请选择 .apk 或 .xapk 文件", "Please provide .apk or .xapk files"))
            return
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        let names = validURLs.map(\.lastPathComponent).joined(separator: ", ")
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在安装 \(names)…", "Installing \(names)…")) {
            try await service.installAPK(avdName: instance.name, paths: validURLs)
            return true
        }
        if ok == true {
            showToast(L10n.tr("APK 安装成功：\(names)", "Installed \(names)"), kind: .success)
            await refreshInstalledApps(for: instance, silent: true)
        }
    }

    func refreshSnapshots(for instance: AVDInstance, silent: Bool = false) async {
        guard instance.state == .running else {
            snapshotsByAVD[instance.name] = []
            return
        }
        do {
            let list = try await service.listSnapshots(avdName: instance.name)
            snapshotsByAVD[instance.name] = list
        } catch {
            if !silent { reportError(error) }
        }
    }

    func saveSnapshot(for instance: AVDInstance, tag: String) async {
        let clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在保存快照 \(clean)…", "Saving snapshot \(clean)…")) {
            try await service.saveSnapshot(avdName: instance.name, tag: clean)
            return true
        }
        if ok == true {
            showToast(L10n.tr("快照 \(clean) 已保存", "Snapshot '\(clean)' saved"), kind: .success)
            await refreshSnapshots(for: instance, silent: true)
        }
    }

    func loadSnapshot(for instance: AVDInstance, tag: String) async {
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在回滚快照 \(tag)…", "Loading snapshot \(tag)…")) {
            try await service.loadSnapshot(avdName: instance.name, tag: tag)
            return true
        }
        if ok == true {
            showToast(L10n.tr("已恢复快照 \(tag)", "Loaded snapshot '\(tag)'"), kind: .success)
        }
    }

    func deleteSnapshot(for instance: AVDInstance, tag: String) async {
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在删除快照 \(tag)…", "Deleting snapshot \(tag)…")) {
            try await service.deleteSnapshot(avdName: instance.name, tag: tag)
            return true
        }
        if ok == true {
            showToast(L10n.tr("已删除快照 \(tag)", "Deleted snapshot '\(tag)'"), kind: .warning)
            await refreshSnapshots(for: instance, silent: true)
        }
    }

    // MARK: - Toolkit: Logcat, Apps, Screenshot, ADB Terminal

    func refreshLogcat(for instance: AVDInstance, lines: Int = 200, filter: String? = nil) async {
        guard instance.state == .running else {
            logcatByAVD[instance.name] = ""
            return
        }
        let cleanedFilter = filter?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveFilter = (cleanedFilter?.isEmpty == false) ? cleanedFilter : nil
        let output = await withBusy(avdName: instance.name, message: L10n.tr("正在拉取 Logcat…", "Fetching Logcat…")) {
            try await service.fetchLogcat(avdName: instance.name, lines: lines, filter: effectiveFilter)
        }
        if let output {
            logcatByAVD[instance.name] = SecretRedactor.redact(output)
        }
    }

    func refreshInstalledApps(for instance: AVDInstance, silent: Bool = false) async {
        guard instance.state == .running else {
            installedAppsByAVD[instance.name] = []
            return
        }
        do {
            let apps = try await service.listThirdPartyPackages(avdName: instance.name)
            installedAppsByAVD[instance.name] = apps.sorted { $0.packageName < $1.packageName }
        } catch {
            if !silent { reportError(error) }
        }
    }

    func launchApp(for instance: AVDInstance, packageName: String) async {
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在启动 \(packageName)…", "Launching \(packageName)…")) {
            try await service.launchApp(avdName: instance.name, packageName: packageName)
            return true
        }
        if ok == true {
            showToast(L10n.tr("已启动 \(packageName)", "Launched \(packageName)"), kind: .success)
        }
    }

    func forceStopApp(for instance: AVDInstance, packageName: String) async {
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在强停 \(packageName)…", "Force stopping \(packageName)…")) {
            try await service.forceStopApp(avdName: instance.name, packageName: packageName)
            return true
        }
        if ok == true {
            showToast(L10n.tr("已强制停止 \(packageName)", "Force stopped \(packageName)"), kind: .info)
        }
    }

    func uninstallApp(for instance: AVDInstance, packageName: String) async {
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在卸载 \(packageName)…", "Uninstalling \(packageName)…")) {
            try await service.uninstallApp(avdName: instance.name, packageName: packageName)
            return true
        }
        if ok == true {
            showToast(L10n.tr("已卸载 \(packageName)", "Uninstalled \(packageName)"), kind: .warning)
            await refreshInstalledApps(for: instance, silent: true)
        }
    }

    func captureScreenshot(for instance: AVDInstance, copyToClipboard: Bool = false) async {
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "\(instance.name)-\(formatter.string(from: Date())).png"
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let targetURL = copyToClipboard
            ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            : desktop.appendingPathComponent(filename)
        defer { if copyToClipboard { try? FileManager.default.removeItem(at: targetURL) } }
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在截屏…", "Capturing screenshot…")) {
            try await service.captureScreenshot(avdName: instance.name, to: targetURL)
            return true
        }
        if ok == true {
            if copyToClipboard {
                guard let data = try? Data(contentsOf: targetURL) else { return }
                NSPasteboard.general.clearContents()
                if NSPasteboard.general.setData(data, forType: .png) {
                    showToast(L10n.tr("截图已复制", "Screenshot copied"), kind: .success)
                }
                return
            }
            showToast(L10n.tr("截图已保存到桌面：\(filename)", "Screenshot saved to Desktop: \(filename)"), kind: .success)
            NSWorkspace.shared.activateFileViewerSelecting([targetURL])
        }
    }

    func openADBTerminal(for instance: AVDInstance) {
        guard !instance.isProtected && !isProtectedAVD(instance.name) else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let adbPath = service.paths.adbURL.path.replacingOccurrences(of: "\"", with: "\\\"")
        let command: String
        if let serial = instance.adbSerial, instance.state == .running {
            let safeSerial = serial.replacingOccurrences(of: "\"", with: "\\\"")
            command = "export ANDROID_SERIAL=\(safeSerial); clear; echo 'Nexus Droid ADB · \(instance.name) (\(safeSerial))'; '\(adbPath)' -s '\(safeSerial)' shell"
        } else {
            command = "export ANDROID_HOME='\(service.paths.sdkRoot.path)'; clear; echo 'Nexus Droid SDK Shell · \(instance.name) (stopped)'; '\(adbPath)' devices"
        }
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        var errInfo: NSDictionary?
        if let script = NSAppleScript(source: appleScript) {
            _ = script.executeAndReturnError(&errInfo)
        }
        if errInfo != nil {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-a", "Terminal"]
            try? proc.run()
        }
        showToast(L10n.tr("已打开 ADB 终端", "Opened ADB Terminal"), kind: .info)
    }

    func installSystemImage(packageID: String) async {
        let label = L10n.tr("正在下载系统镜像 \(packageID)…", "Downloading system image \(packageID)…")
        let ok = await withBusy(message: label) {
            try await service.installSystemImage(packageID: packageID)
            return true
        }
        refreshDoctor()
        if ok == true {
            showToast(L10n.tr("系统镜像安装完成：\(packageID)", "Installed system image: \(packageID)"), kind: .success)
        }
    }

    // MARK: - Right Control Rail, Hardware Keys, UTF-8 Input & Mac Shortcut Bridge

    func setMacShortcutBridge(enabled: Bool, promptForAccessibility: Bool = false) {
        setMacShortcutBridgeEnabled(enabled, promptForAccessibility: promptForAccessibility)
    }

    func setEmulatorCompanionDock(enabled: Bool) {
        emulatorCompanionDockEnabled = enabled
        showToast(
            enabled
                ? L10n.tr("已开启模拟器右侧贴边控制栏（自动跟随每个运行中模拟器）", "Floating Emulator Right-Edge Dock enabled")
                : L10n.tr("已隐藏模拟器右侧贴边控制栏", "Floating Emulator Right-Edge Dock hidden"),
            kind: .info
        )
    }

    func setMacShortcutBridgeEnabled(_ enabled: Bool, promptForAccessibility: Bool = false) {
        macShortcutBridgePreferred = enabled
        guard mirroringPreferences.displayBackend == .classicQtWindow else {
            stopClassicIntegration()
            return
        }
        if enabled {
            let started = shortcutBridge.start(promptForAccessibility: promptForAccessibility)
            macShortcutBridgeEnabled = started
            accessibilityNotice = shortcutBridge.accessibilityWarning
            if started {
                showToast(
                    L10n.tr(
                        "已开启 Cmd→Android 快捷键直通（模拟器前台生效）",
                        "Cmd→Android shortcut bridge active when Emulator is frontmost"
                    ),
                    kind: .success
                )
            } else if let notice = accessibilityNotice {
                showToast(notice, kind: .warning)
            }
        } else {
            shortcutBridge.stop()
            macShortcutBridgeEnabled = false
            accessibilityNotice = nil
            showToast(L10n.tr("已关闭 Cmd→Android 快捷键直通", "Cmd→Android shortcut bridge off"), kind: .info)
        }
    }

    func focusQuickInputBar() {
        showRightControlRail = true
        quickInputFocusTrigger = UUID()
    }

    func sendHardwareAction(for instance: AVDInstance, action: DeviceHardwareAction) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        do {
            try await service.sendHardwareAction(avdName: instance.name, action: action)
        } catch {
            reportError(error)
        }
    }

    @discardableResult
    func inputHostText(for instance: AVDInstance, text: String) async -> Bool {
        guard !text.isEmpty else { return false }
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return false
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return false
        }
        do {
            try await service.inputHostText(avdName: instance.name, text: text)
            showToast(
                L10n.tr("已输入 \(text.count) 个字符到 \(instance.name)", "Sent \(text.count) chars to \(instance.name)"),
                kind: .success
            )
            return true
        } catch {
            reportError(error)
            return false
        }
    }

    func pasteFromMacClipboard(for instance: AVDInstance) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        do {
            let pasted = try await service.pasteFromMacClipboard(avdName: instance.name)
            showToast(
                L10n.tr("⌘V 已粘贴 \(pasted.count) 字至 \(instance.name)", "⌘V pasted \(pasted.count) chars into \(instance.name)"),
                kind: .success
            )
        } catch {
            reportError(error)
        }
    }

    func copyFromAndroidToMac(for instance: AVDInstance) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        do {
            let copied = try await service.copyFromAndroidToMac(avdName: instance.name)
            showToast(
                L10n.tr("⌘C 已复制到 Mac（\(copied.count) 字）", "⌘C copied \(copied.count) chars to Mac"),
                kind: .success
            )
        } catch {
            reportError(error)
        }
    }

    func cutFromAndroidToMac(for instance: AVDInstance) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        do {
            let cut = try await service.cutFromAndroidToMac(avdName: instance.name)
            showToast(
                L10n.tr("⌘X 已剪切到 Mac（\(cut.count) 字）", "⌘X cut \(cut.count) chars to Mac"),
                kind: .success
            )
        } catch {
            reportError(error)
        }
    }

    func selectAllOnAndroid(for instance: AVDInstance) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        do {
            try await service.selectAllOnAndroid(avdName: instance.name)
            showToast(L10n.tr("⌘A 已全选", "⌘A Select All sent"), kind: .info)
        } catch {
            reportError(error)
        }
    }

    func undoOnAndroid(for instance: AVDInstance) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        do {
            try await service.undoOnAndroid(avdName: instance.name)
            showToast(L10n.tr("⌘Z 已撤销", "⌘Z Undo sent"), kind: .info)
        } catch {
            reportError(error)
        }
    }

    func toggleScreenRecording(for instance: AVDInstance) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }

        if recordingAVDs.contains(instance.name) {
            let remotePath = recordingRemotePathsByAVD[instance.name] ?? "/sdcard/Download/nexus_droid_rec.mp4"
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let filename = "\(instance.name)-\(formatter.string(from: Date())).mp4"
            let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
            let targetURL = desktop.appendingPathComponent(filename)

            let savedURL = await withBusy(avdName: instance.name, message: L10n.tr("正在停止录屏并导出 MP4…", "Stopping screen recording & saving MP4…")) {
                try await service.stopScreenRecording(avdName: instance.name, remotePath: remotePath, saveTo: targetURL)
            }
            recordingAVDs.remove(instance.name)
            recordingRemotePathsByAVD.removeValue(forKey: instance.name)
            if let savedURL {
                showToast(
                    L10n.tr("录屏已保存到桌面：\(savedURL.lastPathComponent)", "Recording saved to Desktop: \(savedURL.lastPathComponent)"),
                    kind: .success
                )
                NSWorkspace.shared.activateFileViewerSelecting([savedURL])
            }
        } else {
            let remotePath = "/sdcard/Download/nexus_droid_\(Int(Date().timeIntervalSince1970)).mp4"
            do {
                _ = try await service.startScreenRecording(avdName: instance.name, remotePath: remotePath, timeLimitSeconds: 180)
                recordingAVDs.insert(instance.name)
                recordingRemotePathsByAVD[instance.name] = remotePath
                showToast(
                    L10n.tr("开始录制 \(instance.name) 屏幕（最长 180 秒，再次点击停止保存）", "Recording \(instance.name) (up to 180s — click again to stop & save)"),
                    kind: .warning
                )
            } catch {
                reportError(error)
            }
        }
    }

    func quickSnapshot(for instance: AVDInstance) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let tag = "quick_\(formatter.string(from: Date()))"
        await saveSnapshot(for: instance, tag: tag)
    }

    func setHardwareKeyboard(for instance: AVDInstance, enabled: Bool) async {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return
        }
        let label = L10n.tr("正在更新物理键盘配置…", "Updating hardware keyboard setting…")
        let ok = await withBusy(avdName: instance.name, message: label) {
            try service.enableHardwareKeyboard(avdName: instance.name, enabled: enabled)
            return true
        }
        await refreshInstances(silent: true)
        if ok == true {
            let msg = enabled
                ? L10n.tr("已开启 hw.keyboard=yes（重启实例后完全生效）", "Enabled hw.keyboard=yes (restarts apply to running AVD)")
                : L10n.tr("已关闭 hw.keyboard", "Disabled hw.keyboard")
            showToast(msg, kind: .success)
        }
    }

    func parseManualProxyURI(_ raw: String) -> ManualProxyConfig? {
        do {
            let parsed = try NexusDroidService.parseManualProxyURI(raw)
            showToast(
                L10n.tr("已解析 \(parsed.scheme.rawValue.uppercased()) \(parsed.host):\(parsed.port)", "Parsed \(parsed.scheme.rawValue.uppercased()) \(parsed.host):\(parsed.port)"),
                kind: .info
            )
            return parsed
        } catch {
            reportError(error)
            return nil
        }
    }

    @discardableResult
    func bindManualProxy(
        for instance: AVDInstance,
        config: ManualProxyConfig,
        cityPreset: CityGPSPreset? = nil,
        lockdown: Bool = true
    ) async -> Bool {
        guard !instance.isProtected else {
            reportError(NexusDroidError.protectedAVD(instance.name))
            return false
        }
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return false
        }
        let label = L10n.tr(
            "正在下发手动代理 \(config.scheme.rawValue.uppercased()) \(config.host):\(config.port) 并验证出口 IP…",
            "Binding manual \(config.scheme.rawValue.uppercased()) \(config.host):\(config.port) & verifying egress…"
        )
        let egress = await withBusy(avdName: instance.name, message: label) {
            try await service.provisionManualProxy(
                avdName: instance.name,
                config: config,
                cityPreset: cityPreset,
                lockdown: lockdown
            )
        }
        if let egress {
            egressByAVD[instance.name] = egress
            await refreshInstances(silent: true)
            showToast(
                L10n.tr("手动代理已生效 · 出口：\(egress.summary)", "Manual proxy active · Egress: \(egress.summary)"),
                kind: .success
            )
            return true
        }
        await refreshInstances(silent: true)
        return false
    }
}
