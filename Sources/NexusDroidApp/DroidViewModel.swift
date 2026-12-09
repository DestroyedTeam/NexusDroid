import AppKit
import Foundation
import NexusDroidCore
import Observation
import SwiftUI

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

    // Core Data
    var instances: [AVDInstance] = []
    var selectedInstanceName: String? = nil
    var selectedTab: NexusDroidTab = .overview

    // Diagnostics & Host Context
    var doctorReport: DoctorReport? = nil
    var installedImages: [SystemImageInfo] = []
    var hostClashNodes: [ClashProxyNode] = []

    // Per-instance live caches (preserved across 4s background polls)
    var egressByAVD: [String: EgressStatus] = [:]
    var rootStatusByAVD: [String: RootStatus] = [:]
    var snapshotsByAVD: [String: [SnapshotInfo]] = [:]
    var installedAppsByAVD: [String: [InstalledAppInfo]] = [:]
    var logcatByAVD: [String: String] = [:]

    // Clipboard Single-Target Sync
    var clipboardSyncTargetAVD: String? = nil

    // Sheets & UI State
    var showCreationWizard: Bool = false
    var showSettingsDoctor: Bool = false
    var isLoading: Bool = false
    var isRefreshingDoctor: Bool = false
    var busyAVDs: Set<String> = []
    var busyMessage: String? = nil
    var provisioningStageText: String? = nil
    var errorBanner: String? = nil
    var toast: DroidToast? = nil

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
        let storedAppearance = UserDefaults.standard.string(forKey: AppAppearance.storageKey)
        self.appearance = storedAppearance.flatMap(AppAppearance.init(rawValue:)) ?? .system
    }

    // MARK: - Computed Properties

    var selectedInstance: AVDInstance? {
        guard let name = selectedInstanceName else { return nil }
        return instances.first(where: { $0.name == name })
    }

    var runningInstances: [AVDInstance] {
        instances.filter { $0.state == .running }
    }

    var stoppedInstances: [AVDInstance] {
        instances.filter { $0.state != .running }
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

    func startPolling() {
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshAll()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                if Task.isCancelled { break }
                await self.refreshInstances(silent: true)
            }
        }
    }

    func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    func refreshAll() async {
        isLoading = true
        defer { isLoading = false }
        refreshDoctor()
        refreshHostClashNodes()
        await refreshInstances(silent: false)
    }

    func refreshInstances(silent: Bool = false) async {
        do {
            let fetched = try await service.listInstances()
            let merged: [AVDInstance] = fetched.map { item in
                var copy = item
                if let cachedEgress = egressByAVD[item.name], item.state == .running {
                    copy.egress = cachedEgress
                } else if item.state != .running {
                    egressByAVD.removeValue(forKey: item.name)
                }
                if let cachedRoot = rootStatusByAVD[item.name] {
                    copy.rootStatus = cachedRoot
                }
                return copy
            }
            self.instances = merged

            if let selected = selectedInstanceName, !merged.contains(where: { $0.name == selected }) {
                self.selectedInstanceName = merged.first?.name
            } else if selectedInstanceName == nil {
                self.selectedInstanceName = merged.first(where: { $0.state == .running })?.name ?? merged.first?.name
            }

            // Ensure clipboard sync stops if target AVD is no longer running
            if let target = clipboardSyncTargetAVD {
                if let targetInst = merged.first(where: { $0.name == target }), targetInst.state == .running {
                    // still active
                } else {
                    service.clipboard.stopSync()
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
        isRefreshingDoctor = true
        defer { isRefreshingDoctor = false }
        let report = service.runDoctor()
        self.doctorReport = report
        self.installedImages = report.installedImages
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

    private func withBusy<T>(avdName: String? = nil, message: String? = nil, _ operation: () async throws -> T) async -> T? {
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

    func startInstance(_ instance: AVDInstance, coldBoot: Bool = false, headless: Bool? = nil) async {
        let useHeadless = headless ?? instance.hardware.headless
        let label = L10n.tr("正在启动 \(instance.name)…", "Starting \(instance.name)…")
        let started = await withBusy(avdName: instance.name, message: label) {
            try await service.startInstance(
                avdName: instance.name,
                coldBoot: coldBoot,
                headless: useHeadless,
                waitForBoot: true,
                useIsolatedRamdisk: true
            )
        }
        await refreshInstances(silent: true)
        if started != nil {
            showToast(L10n.tr("\(instance.name) 已启动", "\(instance.name) is running"), kind: .success)
            await inspectRootStatus(for: instance.name, hardware: instance.hardware, silent: true)
        }
    }

    func stopInstance(_ instance: AVDInstance) async {
        let label = L10n.tr("正在停止 \(instance.name)…", "Stopping \(instance.name)…")
        let ok = await withBusy(avdName: instance.name, message: label) {
            try await service.stopInstance(avdName: instance.name)
            return true
        }
        if clipboardSyncTargetAVD == instance.name {
            service.clipboard.stopSync()
            clipboardSyncTargetAVD = nil
        }
        await refreshInstances(silent: true)
        if ok == true {
            showToast(L10n.tr("\(instance.name) 已停止", "\(instance.name) stopped"), kind: .info)
        }
    }

    func restartInstance(_ instance: AVDInstance, coldBoot: Bool = false) async {
        await stopInstance(instance)
        try? await Task.sleep(for: .milliseconds(700))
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

    func batchStartManaged() async {
        let targets = instances.filter { $0.state != .running && !$0.isProtected }
        guard !targets.isEmpty else {
            showToast(L10n.tr("没有可启动的已停止纳管实例", "No stopped managed instances to start"), kind: .info)
            return
        }
        busyMessage = L10n.tr("批量启动 \(targets.count) 个实例…", "Starting \(targets.count) instances…")
        defer { busyMessage = nil }
        for inst in targets {
            busyAVDs.insert(inst.name)
            do {
                _ = try await service.startInstance(
                    avdName: inst.name,
                    coldBoot: false,
                    headless: inst.hardware.headless,
                    waitForBoot: false,
                    useIsolatedRamdisk: true
                )
            } catch {
                reportError(error)
            }
            busyAVDs.remove(inst.name)
        }
        await refreshInstances(silent: true)
        showToast(L10n.tr("已触发批量启动", "Batch start launched"), kind: .success)
    }

    func batchStopAll() async {
        let targets = runningInstances
        guard !targets.isEmpty else {
            showToast(L10n.tr("当前没有运行中的实例", "No running instances to stop"), kind: .info)
            return
        }
        busyMessage = L10n.tr("正在停止 \(targets.count) 个运行中的实例…", "Stopping \(targets.count) running instances…")
        defer { busyMessage = nil }
        for inst in targets {
            busyAVDs.insert(inst.name)
            do {
                try await service.stopInstance(avdName: inst.name)
            } catch {
                reportError(error)
            }
            busyAVDs.remove(inst.name)
        }
        service.clipboard.stopSync()
        clipboardSyncTargetAVD = nil
        await refreshInstances(silent: true)
        showToast(L10n.tr("已停止所有运行中的实例", "Stopped all running instances"), kind: .info)
    }

    func tileWindows(columns: Int? = nil) {
        let result = service.tileWindowsWithReport(options: WindowTilingOptions(columns: columns))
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
            service.clipboard.stopSync()
            clipboardSyncTargetAVD = nil
            showToast(L10n.tr("已停止剪贴板自动同步", "Clipboard auto-sync stopped"), kind: .info)
            return
        }
        guard let serial = instance.adbSerial, instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        service.clipboard.startSync(serial: serial)
        clipboardSyncTargetAVD = instance.name
        showToast(L10n.tr("已开启单目标双向剪贴板同步：\(instance.name)", "Single-target clipboard sync active: \(instance.name)"), kind: .success)
    }

    func stopClipboardSync() {
        service.clipboard.stopSync()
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
        guard let serial = instance.adbSerial else { return }
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在启动 \(packageName)…", "Launching \(packageName)…")) {
            try await service.adb.launchApp(serial: serial, package: packageName)
            return true
        }
        if ok == true {
            showToast(L10n.tr("已启动 \(packageName)", "Launched \(packageName)"), kind: .success)
        }
    }

    func forceStopApp(for instance: AVDInstance, packageName: String) async {
        guard let serial = instance.adbSerial else { return }
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在强停 \(packageName)…", "Force stopping \(packageName)…")) {
            try await service.adb.forceStopApp(serial: serial, package: packageName)
            return true
        }
        if ok == true {
            showToast(L10n.tr("已强制停止 \(packageName)", "Force stopped \(packageName)"), kind: .info)
        }
    }

    func uninstallApp(for instance: AVDInstance, packageName: String) async {
        guard let serial = instance.adbSerial else { return }
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在卸载 \(packageName)…", "Uninstalling \(packageName)…")) {
            try await service.adb.uninstallApp(serial: serial, package: packageName)
            return true
        }
        if ok == true {
            showToast(L10n.tr("已卸载 \(packageName)", "Uninstalled \(packageName)"), kind: .warning)
            await refreshInstalledApps(for: instance, silent: true)
        }
    }

    func captureScreenshot(for instance: AVDInstance) async {
        guard instance.state == .running else {
            reportError(NexusDroidError.avdNotRunning(instance.name))
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "\(instance.name)-\(formatter.string(from: Date())).png"
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let targetURL = desktop.appendingPathComponent(filename)
        let ok = await withBusy(avdName: instance.name, message: L10n.tr("正在截屏…", "Capturing screenshot…")) {
            try await service.captureScreenshot(avdName: instance.name, to: targetURL)
            return true
        }
        if ok == true {
            showToast(L10n.tr("截图已保存到桌面：\(filename)", "Screenshot saved to Desktop: \(filename)"), kind: .success)
            NSWorkspace.shared.activateFileViewerSelecting([targetURL])
        }
    }

    func openADBTerminal(for instance: AVDInstance) {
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
}
