import AppKit
import NexusDroidCore
import SwiftUI
import UniformTypeIdentifiers

struct InstanceDetailView: View {
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var showDeleteConfirm: Bool = false
    @State private var showCloneAlert: Bool = false
    @State private var cloneName: String = ""
    @State private var showUnlockProtectionConfirm: Bool = false
    @State private var showBrandingEditor: Bool = false

    private var s: DroidStrings { localization.strings }

    var body: some View {
        if let instance = viewModel.selectedInstance {
            VStack(spacing: 0) {
                instanceHeaderCard(instance)
                    .sheet(isPresented: $showBrandingEditor) {
                    InstanceBrandingEditorSheet(instance: instance, localization: localization) { displayName, icon, clearIcon in
                        Task {
                            await viewModel.updateDisplayBranding(
                                for: instance,
                                displayName: displayName,
                                customBrandIcon: icon,
                                clearCustomBrandIcon: clearIcon
                            )
                        }
                    }
                }
                .padding(.horizontal, NexusTokens.spaceLG)
                    .padding(.top, NexusTokens.spaceMD)
                    .padding(.bottom, NexusTokens.spaceSM)

                // Horizontally scrollable Segmented 6-Tab Bar (never clips on narrow windows)
                ScrollView(.horizontal, showsIndicators: false) {
                    NexusSegmentedControl(
                        options: NexusDroidTab.allCases,
                        selection: $viewModel.selectedTab,
                        title: { tab in s.tabTitle(tab) }
                    )
                    .padding(.vertical, 1)
                }
                .sheet(isPresented: $showBrandingEditor) {
                    InstanceBrandingEditorSheet(instance: instance, localization: localization) { displayName, icon, clearIcon in
                        Task {
                            await viewModel.updateDisplayBranding(
                                for: instance,
                                displayName: displayName,
                                customBrandIcon: icon,
                                clearCustomBrandIcon: clearIcon
                            )
                        }
                    }
                }
                .padding(.horizontal, NexusTokens.spaceLG)
                .padding(.bottom, NexusTokens.spaceSM)

                Divider().opacity(0.5)

                // Active Tab Body (each tab keyed with .id(instance.name) to prevent @State leakage across AVDs)
                ScrollView {
                    VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
                        switch viewModel.selectedTab {
                        case .overview:
                            InstanceOverviewTab(
                                instance: instance,
                                viewModel: viewModel,
                                localization: localization
                            )
                            .id(instance.name)
                        case .hardware:
                            InstanceHardwareTab(
                                instance: instance,
                                viewModel: viewModel,
                                localization: localization
                            )
                            .id(instance.name)
                        case .identity:
                            IdentityTabView(
                                instance: instance,
                                viewModel: viewModel,
                                localization: localization
                            )
                            .id(instance.name)
                        case .rootModules:
                            RootModulesTabView(
                                instance: instance,
                                viewModel: viewModel,
                                localization: localization
                            )
                            .id(instance.name)
                        case .networkIP:
                            NetworkTabView(
                                instance: instance,
                                viewModel: viewModel,
                                localization: localization
                            )
                            .id(instance.name)
                        case .toolkitLogcat:
                            ToolkitTabView(
                                instance: instance,
                                viewModel: viewModel,
                                localization: localization
                            )
                            .id(instance.name)
                        }
                    }
                    .padding(NexusTokens.spaceLG)
                }
            }
            .alert(localization.tr("确认删除实例？", "Delete Instance?"), isPresented: $showDeleteConfirm) {
                Button(s.actionCancel, role: .cancel) {}
                Button(s.actionDelete, role: .destructive) {
                    Task { await viewModel.deleteInstance(instance) }
                }
            } message: {
                Text(localization.tr("将永久删除 \(instance.name) 及其虚拟磁盘，不可撤销。", "Permanently deletes \(instance.name) and its AVD disk images."))
            }
            .alert(localization.tr("克隆实例", "Clone Instance"), isPresented: $showCloneAlert) {
                TextField(s.wizardNamePlaceholder, text: $cloneName)
                Button(s.actionCancel, role: .cancel) {}
                Button(s.actionClone) {
                    let target = cloneName
                    Task { await viewModel.cloneInstance(instance, newName: target) }
                }
            } message: {
                Text(localization.tr("输入新实例名称（自动分配独立配置）", "Enter a name for the cloned AVD"))
            }
            .alert(
                localization.tr("确认解锁受保护 AVD？", "Unlock Protected AVD?"),
                isPresented: $showUnlockProtectionConfirm
            ) {
                Button(s.actionCancel, role: .cancel) {}
                Button(localization.tr("确认解锁", "Unlock Protection"), role: .destructive) {
                    Task { await viewModel.setProtection(avdName: instance.name, protected: false) }
                }
            } message: {
                Text(
                    localization.tr(
                        "解锁「\(instance.name)」的只读保护后，将允许修改硬件配置、执行 Root、改机、抓包或删除该 AVD。完成维护后可随时一键重新锁定。",
                        "Unlocking read-only protection on '\(instance.name)' allows modifying hardware, rooting, spoofing identity, packet capture, or deleting this AVD. You can re-lock protection at any time."
                    )
                )
            }
            .task(id: "\(instance.name)-\(instance.state.rawValue)") {
                if instance.state == .running {
                    await viewModel.refreshSnapshots(for: instance, silent: true)
                    await viewModel.inspectRootStatus(for: instance.name, hardware: instance.hardware, silent: true)
                }
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary.opacity(0.6))
                Text(s.overviewNoSelection)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                NexusActionButton(s.sidebarNewInstance, systemImage: "plus", variant: .primary, size: .regular) {
                    viewModel.showCreationWizard = true
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Instance Header Card

    private func stateDotColor(_ state: AVDState) -> Color {
        switch state {
        case .running: return NexusTokens.live
        case .booting, .stopping: return NexusTokens.warning
        case .stopped: return NexusTokens.offline
        case .error: return NexusTokens.danger
        }
    }

    private func statePillTint(_ state: AVDState) -> Color {
        switch state {
        case .running: return NexusTokens.liveForeground(for: colorScheme)
        case .booting, .stopping: return NexusTokens.warningForeground(for: colorScheme)
        case .stopped: return NexusTokens.offline
        case .error: return NexusTokens.dangerForeground(for: colorScheme)
        }
    }

    private func instanceHeaderCard(_ instance: AVDInstance) -> some View {
        let isRunning = instance.state == .running
        let isTransitioning = instance.state == .booting || instance.state == .stopping
        let isBusy = viewModel.isBusy(instance.name) || isTransitioning
        let rootStatus = viewModel.resolvedRootStatus(for: instance)

        return LiquidGlassCard(cornerRadius: NexusTokens.radiusPanel, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 7) {
                    // Row 1: Brand icon + Status dot + Display Name + Rename button + Badges
                    HStack(alignment: .center, spacing: 8) {
                        ZStack(alignment: .bottomTrailing) {
                            BrandIconBadgeView(brand: instance.effectiveBrandIcon, size: 28)
                            Circle()
                                .fill(stateDotColor(instance.state))
                                .frame(width: 8.5, height: 8.5)
                                .overlay(Circle().stroke(.background, lineWidth: 1.4))
                                .shadow(color: isRunning ? NexusTokens.live.opacity(0.65) : .clear, radius: 4)
                                .offset(x: 2, y: 2)
                        }

                        if let flag = viewModel.countryFlag(for: instance) {
                            Text(flag).font(.system(size: 14))
                        }
                        Text(instance.effectiveDisplayName)
                            .font(.system(size: 15.5, weight: .bold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        if !instance.isProtected {
                            Button {
                                showBrandingEditor = true
                            } label: {
                                Image(systemName: "pencil.line")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(localization.tr("自定义名称与品牌图标", "Customize Name & Brand Icon"))
                        }

                        if instance.effectiveDisplayName != instance.name {
                            Text(instance.name)
                                .font(NexusTokens.monoCaption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        NexusBadgePill(
                            text: s.stateTitle(instance.state),
                            tint: statePillTint(instance.state)
                        )
                        .fixedSize()

                        if instance.isProtected {
                            NexusBadgePill(
                                text: "🔒 \(s.sidebarProtected)",
                                tint: NexusTokens.warningForeground(for: colorScheme)
                            )
                            .fixedSize()
                        }

                        if rootStatus.isRooted {
                            let shortMagisk = rootStatus.magiskVersion?
                                .split(separator: ":").first
                                .map { "Magisk \($0)" } ?? s.rootRooted
                            NexusBadgePill(
                                text: shortMagisk,
                                systemImage: "shield.lefthalf.filled",
                                tint: NexusTokens.accentForeground(for: colorScheme)
                            )
                            .fixedSize()
                        }

                        Spacer(minLength: 4)
                    }

                    // Row 2: Telemetry ribbon + Primary Controls
                    HStack(alignment: .center, spacing: 8) {
                        HStack(spacing: 5) {
                            let shortABI = instance.hardware.abi == "arm64-v8a" ? "arm64" : instance.hardware.abi
                            Text("API \(instance.hardware.apiLevel) · \(shortImageLabel(instance.hardware.imageTag)) · \(shortABI)")
                                .font(NexusTokens.monoCaption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let serial = instance.adbSerial, isRunning {
                                Text("·")
                                    .foregroundStyle(.secondary.opacity(0.6))
                                Text(serial)
                                    .font(NexusTokens.monoCaption)
                                    .foregroundStyle(NexusTokens.accentForeground(for: colorScheme))
                                    .lineLimit(1)
                            }
                            if let tel = instance.telemetry, isRunning {
                                Text("·")
                                    .foregroundStyle(.secondary.opacity(0.6))
                                Text(String(format: "%.2f GB · %.0f%%", tel.rssMB / 1024.0, tel.cpuPercent))
                                    .font(NexusTokens.monoCaption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 6)

                        HStack(spacing: 6) {
                            if isRunning {
                                if viewModel.canOpenScreen(instance) {
                                    NexusActionButton(localization.tr("打开屏幕", "Open Screen"), systemImage: "iphone.gen3", variant: .primary, size: .compact) {
                                        viewModel.openMirroringWindow(for: instance)
                                    }
                                }
                                NexusChipToggle(
                                    title: localization.tr("剪贴板同步", "Clip Sync"),
                                    activeIcon: "doc.on.clipboard.fill",
                                    inactiveIcon: "doc.on.clipboard",
                                    isOn: viewModel.clipboardSyncTargetAVD == instance.name
                                ) {
                                    viewModel.toggleClipboardSync(for: instance)
                                }
                                .disabled(instance.isProtected)

                                NexusActionButton(s.actionRestart, systemImage: "arrow.triangle.2.circlepath", variant: .secondary, size: .compact) {
                                    Task { await viewModel.restartInstance(instance, coldBoot: false) }
                                }
                                .disabled(isBusy)

                                NexusActionButton(s.actionStop, systemImage: "stop.fill", variant: .subtleWarning, size: .compact) {
                                    Task { await viewModel.stopInstance(instance) }
                                }
                                .disabled(isBusy || instance.isProtected)
                            } else if instance.state == .booting {
                                NexusActionButton(s.actionStop, systemImage: "stop.fill", variant: .subtleWarning, size: .compact) {
                                    Task { await viewModel.stopInstance(instance) }
                                }
                                .disabled(instance.isProtected)
                            } else {
                                NexusActionButton(s.actionStart, systemImage: "play.fill", variant: .primary, size: .compact) {
                                    Task { await viewModel.startInstance(instance, coldBoot: false) }
                                }
                                .disabled(isBusy)

                                NexusActionButton(localization.tr("冷启动", "Cold Boot"), systemImage: "snowflake", variant: .secondary, size: .compact) {
                                    Task { await viewModel.startInstance(instance, coldBoot: true) }
                                }
                                .disabled(isBusy)
                            }

                            Menu {
                                Button(s.toolkitADBTerminal) {
                                    viewModel.openADBTerminal(for: instance)
                                }
                                .disabled(instance.isProtected)
                                Button(s.actionClone) {
                                    cloneName = "\(instance.name)_Copy"
                                    showCloneAlert = true
                                }
                                .disabled(instance.isProtected)
                                Button(s.actionRevealInFinder) {
                                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: instance.avdDirectoryPath)
                                }
                                Divider()
                                if instance.isProtected {
                                    Button(localization.tr("管理保护（解锁…）", "Manage Protection (Unlock…)")) {
                                        showUnlockProtectionConfirm = true
                                    }
                                } else {
                                    Button(localization.tr("锁定只读保护", "Lock Protection")) {
                                        Task { await viewModel.setProtection(avdName: instance.name, protected: true) }
                                    }
                                }
                                Divider()
                                Button(s.actionDelete, role: .destructive) {
                                    showDeleteConfirm = true
                                }
                                .disabled(instance.isProtected)
                            } label: {
                                NexusIconButton(systemImage: "ellipsis", dimension: 26, iconSize: 12) {}
                                    .allowsHitTesting(false)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .focusEffectDisabled()
                            .fixedSize()
                        }
                        .fixedSize()
                    }
                }

                // Protected AVD Notice with confirmation-gated Manage Protection (RELEASE-P2-02)
                if instance.isProtected {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                        Text(s.overviewProtectedNotice)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                        Spacer()
                        NexusActionButton(
                            localization.tr("管理保护", "Manage Protection"),
                            systemImage: "lock.open",
                            variant: .subtleWarning,
                            size: .mini
                        ) {
                            showUnlockProtectionConfirm = true
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                            .fill(NexusTokens.warning.opacity(colorScheme == .dark ? 0.16 : 0.12))
                    )
                } else if ProtectedAVDGuard.defaultProtectedNames.contains(instance.name) {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.open.fill")
                            .foregroundStyle(NexusTokens.dangerForeground(for: colorScheme))
                        Text(
                            localization.tr(
                                "受保护 AVD 临时已解锁：可修改或维护配置，完成后建议立即重新锁定。",
                                "Protected AVD is currently unlocked for maintenance. Re-lock when finished."
                            )
                        )
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(NexusTokens.dangerForeground(for: colorScheme))
                        Spacer()
                        NexusActionButton(
                            localization.tr("重新锁定保护", "Re-lock Protection"),
                            systemImage: "lock.fill",
                            variant: .subtleLive,
                            size: .mini
                        ) {
                            Task { await viewModel.setProtection(avdName: instance.name, protected: true) }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                            .fill(NexusTokens.danger.opacity(colorScheme == .dark ? 0.16 : 0.10))
                    )
                }

                // Runtime Error Summary Banner when .error or lastErrorSummary present
                if let err = instance.lastErrorSummary, !err.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .foregroundStyle(NexusTokens.dangerForeground(for: colorScheme))
                        Text(err)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(NexusTokens.dangerForeground(for: colorScheme))
                            .lineLimit(2)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                            .fill(NexusTokens.danger.opacity(colorScheme == .dark ? 0.20 : 0.12))
                    )
                }

                // MITM CA Active Warning Banner
                if let caHash = instance.metadata.packetCapture.installedCAHash {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                        Text(
                            localization.tr(
                                "MITM CA ACTIVE · 系统信任库已注入抓包根证书（\(instance.metadata.packetCapture.installedCALabel ?? caHash)）",
                                "MITM CA ACTIVE · Custom proxy CA installed in system trust store (\(instance.metadata.packetCapture.installedCALabel ?? caHash))"
                            )
                        )
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                            .fill(NexusTokens.warning.opacity(colorScheme == .dark ? 0.22 : 0.16))
                    )
                }
            }
        }
    }

    private func shortImageLabel(_ tag: SystemImageTag) -> String {
        switch tag {
        case .googleApisPlaystore: return "Google Play"
        case .googleApis: return "Google APIs"
        default: return tag.displayName
        }
    }
}

// MARK: - Overview Tab

private struct InstanceOverviewTab: View {
    @Environment(\.colorScheme) private var colorScheme

    let instance: AVDInstance
    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var customLat: String = "37.5665"
    @State private var customLon: String = "126.9780"
    @State private var clipDraft: String = ""
    @State private var pulledClip: String = ""
    @State private var newSnapshotTag: String = ""
    @State private var isAPKDropTargeted: Bool = false

    private var s: DroidStrings { localization.strings }
    private var isRunning: Bool { instance.state == .running }

    var body: some View {
        VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
            // Equal-height 2-Column Bento Grid for Row 1 & Row 2
            Grid(alignment: .topLeading, horizontalSpacing: NexusTokens.spaceMD, verticalSpacing: NexusTokens.spaceMD) {
                GridRow {
                    egressCard
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    quickActionsCard
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }

                GridRow {
                    virtualGPSCard
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    clipboardTesterCard
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }

            // Row 3: Drag-and-Drop APK Installer Zone
            apkDropZoneCard

            // Row 4: Multi-Snapshot Bar
            snapshotBarCard
        }
    }

    // MARK: Live Egress IP Card

    private var egressCard: some View {
        let egress = viewModel.resolvedEgress(for: instance)
        let proxySubtitle: String = {
            if let node = instance.metadata.boundProxyNode, !node.isEmpty {
                return node
            }
            if let manual = instance.metadata.manualProxySummary {
                return "\(manual.scheme.rawValue.uppercased()) \(manual.host):\(manual.port)"
            }
            return s.networkNoNode
        }()
        return LiquidGlassCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                NexusSectionHeader(
                    s.networkLiveEgress,
                    subtitle: proxySubtitle,
                    systemImage: "globe.americas.fill"
                ) {
                    NexusActionButton(
                        s.networkRefreshEgress,
                        systemImage: "arrow.clockwise",
                        variant: .secondary,
                        size: .mini
                    ) {
                        Task { await viewModel.checkEgressIP(for: instance) }
                    }
                    .disabled(!isRunning || viewModel.isBusy(instance.name))
                }

                if let egress, !egress.ip.isEmpty {
                    HStack(spacing: 10) {
                        Text(DroidViewModel.flagEmoji(forCountryCode: egress.country))
                            .font(.system(size: 26))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(egress.ip)
                                .font(.system(size: 14, weight: .bold, design: .monospaced))
                                .textSelection(.enabled)
                            Text([egress.city, egress.country, egress.org].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                } else {
                    Text(
                        isRunning
                            ? localization.tr("点击「刷新出口 IP」从实例内部核验真实出口。", "Click Refresh Egress IP to probe live egress from inside the AVD.")
                            : s.overviewNoTelemetry
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: Quick Actions Card

    private var quickActionsCard: some View {
        LiquidGlassCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                NexusSectionHeader(
                    s.overviewQuickActions,
                    subtitle: instance.hardware.resolutionSummary,
                    systemImage: "bolt.fill"
                )

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    NexusActionButton(s.toolkitADBTerminal, systemImage: "terminal", variant: .secondary, size: .compact, fullWidth: true) {
                        viewModel.openADBTerminal(for: instance)
                    }
                    .disabled(instance.isProtected)

                    NexusActionButton(s.toolkitScreenshot, systemImage: "camera", variant: .secondary, size: .compact, fullWidth: true) {
                        Task { await viewModel.captureScreenshot(for: instance) }
                    }
                    .disabled(!isRunning)

                    NexusActionButton(localization.tr("窗口平铺", "Tile Windows"), systemImage: "rectangle.split.2x2", variant: .secondary, size: .compact, fullWidth: true) {
                        viewModel.tileWindows()
                    }

                    NexusActionButton(
                        localization.tr("检视 Root", "Inspect Root"),
                        systemImage: "shield.lefthalf.filled",
                        variant: .secondary,
                        size: .compact,
                        fullWidth: true
                    ) {
                        Task { await viewModel.inspectRootStatus(for: instance.name, hardware: instance.hardware) }
                    }
                    .disabled(!isRunning)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: Virtual GPS Card

    private var virtualGPSCard: some View {
        LiquidGlassCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                NexusSectionHeader(
                    s.toolkitVirtualGPS,
                    subtitle: instance.metadata.boundCityPreset.map { s.cityTitle($0) }
                        ?? localization.tr("一键切换城市或自定义经纬度", "Jump to preset cities or custom lat/lon"),
                    systemImage: "location.fill"
                )

                // Primary 3 cities highlighted + other presets
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach([CityGPSPreset.seoul, .bristol, .austin]) { city in
                            let isBound = instance.metadata.boundCityPreset == city
                            NexusActionButton(
                                s.cityTitle(city),
                                variant: isBound ? .subtleLive : .secondary,
                                size: .mini
                            ) {
                                customLat = String(format: "%.4f", city.latitude)
                                customLon = String(format: "%.4f", city.longitude)
                                Task { await viewModel.setGPS(for: instance, city: city) }
                            }
                            .fixedSize()
                            .disabled(!isRunning)
                        }

                        Menu {
                            ForEach([CityGPSPreset.tokyo, .singapore, .london, .newYork]) { city in
                                Button(s.cityTitle(city)) {
                                    customLat = String(format: "%.4f", city.latitude)
                                    customLon = String(format: "%.4f", city.longitude)
                                    Task { await viewModel.setGPS(for: instance, city: city) }
                                }
                            }
                        } label: {
                            NexusMenuLabel(title: localization.tr("更多", "More"), size: .mini)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .focusEffectDisabled()
                        .fixedSize()
                        .disabled(!isRunning)
                    }
                }

                HStack(spacing: 6) {
                    TextField("Lat", text: $customLat)
                        .textFieldStyle(.roundedBorder)
                        .font(NexusTokens.monoCaption)
                    TextField("Lon", text: $customLon)
                        .textFieldStyle(.roundedBorder)
                        .font(NexusTokens.monoCaption)
                    NexusActionButton(s.actionApply, systemImage: "location.north.fill", variant: .secondary, size: .mini) {
                        if let lat = Double(customLat), let lon = Double(customLon) {
                            Task { await viewModel.setGPS(for: instance, latitude: lat, longitude: lon) }
                        } else {
                            viewModel.reportErrorMessage(localization.tr("无效的经纬度数值", "Invalid latitude/longitude"))
                        }
                    }
                    .disabled(!isRunning)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: Bidirectional UTF-8 Clipboard Tester Card

    private var clipboardTesterCard: some View {
        LiquidGlassCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                NexusSectionHeader(
                    s.toolkitClipboardSync,
                    subtitle: s.toolkitClipboardHint,
                    systemImage: "doc.on.clipboard"
                ) {
                    NexusChipToggle(
                        title: localization.tr("自动同步", "Auto"),
                        activeIcon: "arrow.triangle.2.circlepath.circle.fill",
                        inactiveIcon: "arrow.triangle.2.circlepath",
                        isOn: viewModel.clipboardSyncTargetAVD == instance.name
                    ) {
                        viewModel.toggleClipboardSync(for: instance)
                    }
                    .disabled(!isRunning || instance.isProtected)
                }

                HStack(spacing: 6) {
                    TextField(localization.tr("输入中文/UTF-8 文本推送到安卓…", "Enter UTF-8 / CJK text to push…"), text: $clipDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))

                    NexusActionButton(localization.tr("推送", "Push"), systemImage: "arrow.up.doc", variant: .primary, size: .mini) {
                        Task { await viewModel.pushClipboard(for: instance, text: clipDraft) }
                    }
                    .disabled(!isRunning || clipDraft.isEmpty)

                    NexusActionButton(localization.tr("拉取", "Pull"), systemImage: "arrow.down.doc", variant: .secondary, size: .mini) {
                        Task {
                            if let text = await viewModel.pullClipboard(for: instance) {
                                pulledClip = text
                            }
                        }
                    }
                    .disabled(!isRunning)
                }

                if !pulledClip.isEmpty {
                    HStack(spacing: 6) {
                        Text(pulledClip)
                            .font(NexusTokens.monoCaption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                        Spacer()
                        NexusIconButton(systemImage: "doc.on.doc", dimension: 20, iconSize: 10) {
                            ClipboardPrivacyFilter.writeAndroidOriginTextToPasteboard(
                                pulledClip,
                                avdName: instance.name,
                                serial: instance.adbSerial,
                                kind: "text"
                            )
                            viewModel.showToast(localization.tr("已复制到 Mac 剪贴板", "Copied to Mac pasteboard"), kind: .info)
                        }
                    }
                    .padding(6)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
                    )
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: Drag-and-Drop APK Zone

    private var apkDropZoneCard: some View {
        LiquidGlassCard(
            padding: 14,
            isHighlighted: isAPKDropTargeted,
            highlightColor: NexusTokens.androidGreen
        ) {
            HStack(spacing: 12) {
                Image(systemName: "shippingbox.and.arrow.backward.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(isAPKDropTargeted ? NexusTokens.androidGreen : NexusTokens.accentForeground(for: colorScheme))
                    .frame(width: 36, height: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(NexusTokens.brandPrimary.opacity(colorScheme == .dark ? 0.18 : 0.10))
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(s.toolkitDropAPK)
                        .font(.system(size: 13, weight: .semibold))
                    Text(
                        isRunning
                            ? s.toolkitDropAPKHint
                            : localization.tr("请先启动实例，再拖入或选择 .apk / .xapk 安装。", "Start this instance first, then drop or browse .apk / .xapk files.")
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }

                Spacer()

                NexusActionButton(s.actionBrowse, systemImage: "folder", variant: .secondary, size: .compact) {
                    pickAndInstallAPKs()
                }
                .disabled(!isRunning)
            }
            .padding(.vertical, 2)
        }
        .onDrop(of: [.fileURL], isTargeted: $isAPKDropTargeted) { providers in
            guard isRunning else { return false }
            return DroppedFileURLCollector.handleDrop(providers: providers) { urls in
                Task { await viewModel.installAPKs(for: instance, urls: urls) }
            }
        }
    }

    // MARK: Multi-Snapshot Bar

    private var snapshotBarCard: some View {
        let snapshots = viewModel.snapshotsByAVD[instance.name] ?? []
        return LiquidGlassCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                NexusSectionHeader(
                    s.toolkitSnapshots,
                    subtitle: localization.tr("多快照秒级保存与回滚", "Save and restore named AVD snapshots"),
                    systemImage: "camera.metering.matrix"
                ) {
                    HStack(spacing: 6) {
                        TextField(localization.tr("快照标签", "Tag"), text: $newSnapshotTag)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5))
                            .frame(width: 112)
                        NexusActionButton(s.toolkitCreateSnapshot, systemImage: "plus.circle", variant: .primary, size: .mini) {
                            let tag = newSnapshotTag
                            newSnapshotTag = ""
                            Task { await viewModel.saveSnapshot(for: instance, tag: tag) }
                        }
                        .fixedSize()
                        .disabled(!isRunning || newSnapshotTag.trimmingCharacters(in: .whitespaces).isEmpty)

                        NexusIconButton(systemImage: "arrow.clockwise", dimension: 22, iconSize: 10.5) {
                            Task { await viewModel.refreshSnapshots(for: instance) }
                        }
                        .disabled(!isRunning)
                    }
                }

                if snapshots.isEmpty {
                    Text(
                        isRunning
                            ? localization.tr("暂无快照。输入标签并点击创建即可保存当前状态。", "No snapshots yet. Enter a tag above to capture the current state.")
                            : localization.tr("启动实例后可查看与管理快照。", "Start the instance to list and manage snapshots.")
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(snapshots) { snap in
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(snap.tag)
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        if !snap.sizeDescription.isEmpty || !snap.createdAt.isEmpty {
                                            Text([snap.sizeDescription, snap.createdAt].filter { !$0.isEmpty }.joined(separator: " · "))
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                        }
                                    }

                                    NexusActionButton(localization.tr("恢复", "Load"), variant: .subtleLive, size: .mini) {
                                        Task { await viewModel.loadSnapshot(for: instance, tag: snap.tag) }
                                    }
                                    .disabled(!isRunning)

                                    NexusIconButton(systemImage: "trash", dimension: 20, iconSize: 10) {
                                        Task { await viewModel.deleteSnapshot(for: instance, tag: snap.tag) }
                                    }
                                    .disabled(!isRunning)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.045))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                                        .strokeBorder(NexusTokens.subtleStroke(for: colorScheme), lineWidth: 0.75)
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    private func pickAndInstallAPKs() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "apk") ?? .data,
            UTType(filenameExtension: "xapk") ?? .data,
            UTType(filenameExtension: "apkm") ?? .data
        ]
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            Task { await viewModel.installAPKs(for: instance, urls: panel.urls) }
        }
    }
}

// MARK: - Hardware Tab

private struct InstanceHardwareTab: View {
    @Environment(\.colorScheme) private var colorScheme

    let instance: AVDInstance
    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var draft: HardwareSpec
    @State private var ramText: String

    private var s: DroidStrings { localization.strings }

    init(instance: AVDInstance, viewModel: DroidViewModel, localization: LocalizationStore) {
        self.instance = instance
        self.viewModel = viewModel
        self.localization = localization
        self._draft = State(initialValue: instance.hardware)
        self._ramText = State(initialValue: String(instance.hardware.ramMB))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
            if instance.isProtected {
                LiquidGlassCard(padding: 12, isHighlighted: true, highlightColor: NexusTokens.warning) {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                        Text(s.overviewProtectedNotice)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                        Spacer()
                    }
                }
            }

            LiquidGlassCard(padding: 16) {
                VStack(alignment: .leading, spacing: 14) {
                    NexusSectionHeader(s.hardwareTitle, subtitle: s.hardwareSubtitle, systemImage: "cpu")

                    // Compute: CPU & Pure Integer RAM (MB)
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(s.hardwareCPU)
                                .font(.system(size: 11.5, weight: .semibold))
                            HStack(spacing: 6) {
                                ForEach([1, 2, 4, 6, 8], id: \.self) { cores in
                                    NexusActionButton(
                                        "\(cores)",
                                        variant: draft.cpuCores == cores ? .primary : .secondary,
                                        size: .mini
                                    ) {
                                        draft.cpuCores = cores
                                    }
                                }
                            }
                        }

                        Divider().frame(height: 44)

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text("\(s.hardwareRAM) (MB)")
                                    .font(.system(size: 11.5, weight: .semibold))
                                NexusBadgePill(
                                    text: "hw.ramSize=\(draft.ramMB)",
                                    tint: NexusTokens.accentForeground(for: colorScheme)
                                )
                            }
                            HStack(spacing: 6) {
                                TextField("3072", text: $ramText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(NexusTokens.monoValue)
                                    .frame(width: 86)
                                    .onChange(of: ramText) { _, newValue in
                                        let digits = newValue.filter(\.isNumber)
                                        if digits != newValue { ramText = digits }
                                        if let val = Int(digits), val >= 512, val <= 32768 {
                                            draft.ramMB = val
                                        }
                                    }
                                ForEach([2048, 3072, 4096, 6144], id: \.self) { presetMB in
                                    NexusActionButton(
                                        "\(presetMB)",
                                        variant: draft.ramMB == presetMB ? .primary : .secondary,
                                        size: .mini
                                    ) {
                                        draft.ramMB = presetMB
                                        ramText = String(presetMB)
                                    }
                                }
                            }
                        }
                    }

                    Divider().opacity(0.5)

                    // Display: 720p / 1080p Presets + DPI + FPS + GPU
                    VStack(alignment: .leading, spacing: 8) {
                        Text(s.hardwareResolution)
                            .font(.system(size: 11.5, weight: .semibold))

                        HStack(spacing: 8) {
                            resolutionPresetButton(title: "720p Tall (720×1600 @ 320)", w: 720, h: 1600, dpi: 320)
                            resolutionPresetButton(title: "720p Compact (720×1280 @ 280)", w: 720, h: 1280, dpi: 280)
                            resolutionPresetButton(title: "1080p FHD+ (1080×2400 @ 420)", w: 1080, h: 2400, dpi: 420)
                        }

                        HStack(spacing: 12) {
                            HStack(spacing: 6) {
                                Text(s.wizardWidth).font(.system(size: 11)).foregroundStyle(.secondary)
                                TextField("", value: $draft.screenWidth, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .font(NexusTokens.monoCaption)
                                    .frame(width: 70)
                            }
                            HStack(spacing: 6) {
                                Text(s.wizardHeight).font(.system(size: 11)).foregroundStyle(.secondary)
                                TextField("", value: $draft.screenHeight, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .font(NexusTokens.monoCaption)
                                    .frame(width: 70)
                            }
                            HStack(spacing: 6) {
                                Text(s.hardwareDPI).font(.system(size: 11)).foregroundStyle(.secondary)
                                TextField("", value: $draft.screenDPI, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .font(NexusTokens.monoCaption)
                                    .frame(width: 64)
                            }
                            HStack(spacing: 6) {
                                Text(s.hardwareFPS).font(.system(size: 11)).foregroundStyle(.secondary)
                                Picker("", selection: $draft.fpsCap) {
                                    ForEach([30, 60, 90, 120], id: \.self) { fps in
                                        Text("\(fps) FPS").tag(fps)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 90)
                            }
                        }
                    }

                    Divider().opacity(0.5)

                    // GPU & Optimizations
                    HStack(spacing: 20) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(s.hardwareGPU).font(.system(size: 11.5, weight: .semibold))
                            Picker("", selection: $draft.gpuMode) {
                                ForEach(GPUMode.allCases) { mode in
                                    Text(s.gpuTitle(mode)).tag(mode)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 210)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(s.hardwareDisk) (GB)").font(.system(size: 11.5, weight: .semibold))
                            Stepper("\(draft.diskSizeGB) GB", value: $draft.diskSizeGB, in: 4...64, step: 2)
                                .font(NexusTokens.monoValue)
                        }
                    }

                    LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], spacing: 10) {
                        Toggle(s.hardwareKeyboard, isOn: $draft.hardwareKeyboard)
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 12, weight: .medium))
                        Toggle(s.wizardDisableCameras, isOn: $draft.disableCameras)
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 12))
                        Toggle(s.wizardDisableAnimations, isOn: $draft.disableAnimations)
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 12))
                        Toggle(s.wizardHeadless, isOn: $draft.headless)
                            .toggleStyle(NexusSwitchStyle())
                            .font(.system(size: 12))
                    }

                    Text(s.hardwareKeyboardHint)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    Text(s.hardwareEditHint)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        NexusActionButton(s.actionSave, systemImage: "checkmark", variant: .primary, size: .regular) {
                            Task { await viewModel.updateHardware(for: instance, hardware: draft, restartAfter: false) }
                        }

                        if instance.state == .running {
                            NexusActionButton(s.hardwareApply, systemImage: "arrow.triangle.2.circlepath", variant: .subtleWarning, size: .regular) {
                                Task { await viewModel.updateHardware(for: instance, hardware: draft, restartAfter: true) }
                            }
                        }

                        Spacer()

                        NexusActionButton(s.hardwareResetDefaults, systemImage: "arrow.uturn.backward", variant: .secondary, size: .compact) {
                            var reset = instance.metadata.scenario.defaultHardware
                            reset.apiLevel = instance.hardware.apiLevel
                            reset.imageTag = instance.hardware.imageTag
                            reset.abi = instance.hardware.abi
                            draft = reset
                            ramText = String(reset.ramMB)
                        }
                    }
                }
            }
            .disabled(instance.isProtected)
            .opacity(instance.isProtected ? 0.6 : 1.0)
        }
        .onChange(of: instance.name) { _, _ in
            draft = instance.hardware
            ramText = String(instance.hardware.ramMB)
        }
        .onChange(of: instance.hardware) { _, newValue in
            draft = newValue
            ramText = String(newValue.ramMB)
        }
    }

    private func resolutionPresetButton(title: String, w: Int, h: Int, dpi: Int) -> some View {
        let active = draft.screenWidth == w && draft.screenHeight == h && draft.screenDPI == dpi
        return NexusActionButton(title, variant: active ? .primary : .secondary, size: .mini) {
            draft.screenWidth = w
            draft.screenHeight = h
            draft.screenDPI = dpi
        }
    }
}
