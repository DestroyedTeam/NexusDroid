import AppKit
import NexusDroidCore
import SwiftUI

/// Transparent full-size window chrome helper so the sidebar runs smoothly
/// beneath macOS traffic lights without an orphaned titlebar strip.
/// Idempotent per NSWindow instance to prevent continuous NSDisplayCycleFlush / layoutIfNeeded CPU loops.
private struct WindowChromeConfigurator: NSViewRepresentable {
    final class Coordinator {
        weak var configuredWindow: NSWindow?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        DispatchQueue.main.async { [weak view] in
            guard let window = view?.window, coordinator.configuredWindow !== window else { return }
            configure(window)
            coordinator.configuredWindow = window
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            guard context.coordinator.configuredWindow !== window else { return }
            configure(window)
            context.coordinator.configuredWindow = window
            return
        }
        let coordinator = context.coordinator
        DispatchQueue.main.async { [weak nsView] in
            guard let window = nsView?.window, coordinator.configuredWindow !== window else { return }
            configure(window)
            coordinator.configuredWindow = window
        }
    }

    private func configure(_ window: NSWindow) {
        if !window.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = true
        }
        if window.titleVisibility != .hidden {
            window.titleVisibility = .hidden
        }
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        // CRITICAL: Never allow window background dragging to hijack SwiftUI controls or split dividers
        if window.isMovableByWindowBackground {
            window.isMovableByWindowBackground = false
        }
    }
}

struct MainWindowView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    private var s: DroidStrings { localization.strings }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            // Tahoe Liquid Glass base canvas
            backgroundLayer

            // Full-bleed OrbStack / Proxyman split layout extending under traffic lights
            HSplitView {
                InstanceSidebarView(viewModel: viewModel, localization: localization)
                    .frame(minWidth: 272, idealWidth: 296, maxWidth: 348)

                VStack(spacing: 0) {
                    workspaceToolbar

                    Divider()
                        .opacity(colorScheme == .dark ? 0.35 : 0.55)

                    if let errorText = viewModel.errorBanner {
                        errorBannerView(errorText)
                    }

                    if viewModel.mirroringPreferences.displayBackend == .classicQtWindow,
                       let axNotice = viewModel.accessibilityNotice, !viewModel.macShortcutBridgeEnabled {
                        accessibilityNoticeStrip(axNotice)
                    }

                    if let busyMessage = viewModel.busyMessage {
                        busyProgressStrip(busyMessage)
                    }

                    HStack(spacing: 0) {
                        InstanceDetailView(viewModel: viewModel, localization: localization)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if viewModel.showRightControlRail {
                            Divider()
                                .opacity(colorScheme == .dark ? 0.35 : 0.55)
                            DeviceControlRailView(viewModel: viewModel, localization: localization)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea(.container, edges: .top)

            if let toast = viewModel.toast {
                toastBanner(toast)
                    .padding(16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(WindowChromeConfigurator())
        .animation(.easeInOut(duration: 0.2), value: viewModel.toast?.id)
        .animation(.easeInOut(duration: 0.2), value: viewModel.errorBanner)
        .sheet(isPresented: $viewModel.showCreationWizard) {
            CreationWizardView(viewModel: viewModel, localization: localization)
                .preferredColorScheme(viewModel.appearance.colorScheme)
        }
        .sheet(isPresented: $viewModel.showSettingsDoctor, onDismiss: {
            if viewModel.openBootstrapAfterDoctorDismiss {
                viewModel.openBootstrapAfterDoctorDismiss = false
                viewModel.showBootstrapWizard = true
            }
        }) {
            SettingsDoctorSheet(viewModel: viewModel, localization: localization)
                .preferredColorScheme(viewModel.appearance.colorScheme)
        }
        .sheet(isPresented: $viewModel.showBootstrapWizard) {
            BootstrapWizardSheet(viewModel: viewModel, localization: localization)
                .preferredColorScheme(viewModel.appearance.colorScheme)
        }
    }

    // MARK: - Background

    private var backgroundLayer: some View {
        ZStack {
            if reduceTransparency {
                NexusTokens.pageBackground(for: colorScheme)
            } else {
                VisualEffectBackground(material: .underWindowBackground, blendingMode: .behindWindow)
                NexusTokens.pageBackground(for: colorScheme)
                    .opacity(colorScheme == .dark ? 0.84 : 0.82)
            }
        }
        .ignoresSafeArea()
    }

    // MARK: - Unified Right Workspace Toolbar

    private var workspaceToolbar: some View {
        HStack(spacing: NexusTokens.spaceSM) {
            // Active status summary on left of toolbar
            if let selected = viewModel.selectedInstance {
                HStack(spacing: 6) {
                    Text(localization.tr("工作区", "Workspace"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary.opacity(0.6))
                    Text(selected.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            } else {
                Text(s.tagline)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            // Active Clipboard Sync Target Badge
            if let clipTarget = viewModel.clipboardSyncTargetAVD {
                Button {
                    viewModel.stopClipboardSync()
                } label: {
                    NexusBadgePill(
                        text: localization.tr("剪贴板: \(clipTarget)", "Clip: \(clipTarget)"),
                        systemImage: "doc.on.clipboard.fill",
                        tint: NexusTokens.accentForeground(for: colorScheme)
                    )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(localization.tr("点击关闭剪贴板自动同步", "Click to stop clipboard auto-sync"))
            }

            // Active Recording Indicator
            if !viewModel.recordingAVDs.isEmpty {
                NexusBadgePill(
                    text: localization.tr("录制中 (\(viewModel.recordingAVDs.count))", "REC (\(viewModel.recordingAVDs.count))"),
                    systemImage: "record.circle.fill",
                    tint: NexusTokens.dangerForeground(for: colorScheme)
                )
            }

            Spacer(minLength: 8)

            // Tile Windows Menu
            Menu {
                Button(localization.tr("自动网格平铺", "Auto Grid")) {
                    viewModel.tileWindows(columns: nil)
                }
                Button(localization.tr("双列并排 (2 Cols)", "Side by Side (2 Cols)")) {
                    viewModel.tileWindows(columns: 2)
                }
                Button(localization.tr("三列平铺 (3 Cols)", "Three Columns (3 Cols)")) {
                    viewModel.tileWindows(columns: 3)
                }
            } label: {
                NexusMenuLabel(
                    title: localization.tr("平铺", "Tile"),
                    systemImage: "rectangle.split.2x2",
                    size: .compact
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .focusEffectDisabled()
            .fixedSize()

            // Batch Start / Stop Menu
            Menu {
                Button {
                    Task { await viewModel.batchStartManaged() }
                } label: {
                    Label(localization.tr("批量启动纳管实例", "Start All Managed"), systemImage: "play.fill")
                }
                Button {
                    Task { await viewModel.batchStopAll() }
                } label: {
                    Label(localization.tr("停止所有运行中实例", "Stop All Running"), systemImage: "stop.fill")
                }
                Divider()
                Button {
                    Task { await viewModel.refreshAll() }
                } label: {
                    Label(s.actionRefresh, systemImage: "arrow.clockwise")
                }
            } label: {
                NexusMenuLabel(
                    title: localization.tr("批量", "Batch"),
                    systemImage: "bolt.horizontal.circle",
                    size: .compact
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .focusEffectDisabled()
            .fixedSize()

            // Appearance Cycle Button
            NexusIconButton(
                systemImage: viewModel.appearance.systemImage,
                dimension: 26,
                iconSize: 12
            ) {
                let all = AppAppearance.allCases
                if let idx = all.firstIndex(of: viewModel.appearance) {
                    viewModel.appearance = all[(idx + 1) % all.count]
                }
            }
            .help("\(s.settingsAppearance): \(viewModel.appearance.displayName(strings: s))")

            // Language Quick Toggle
            Menu {
                ForEach(AppLanguage.allCases) { lang in
                    Button {
                        localization.setLanguage(lang)
                    } label: {
                        HStack {
                            Text(lang.displayName(in: localization.effectiveLanguage))
                            if localization.language == lang {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                NexusIconButton(systemImage: "globe", dimension: 26, iconSize: 12) {}
                    .allowsHitTesting(false)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .focusEffectDisabled()
            .fixedSize()
            .help(s.settingsLanguage)

            // Settings & Doctor Sheet Button
            NexusIconButton(systemImage: "gearshape", dimension: 26, iconSize: 12) {
                viewModel.refreshDoctor()
                viewModel.showSettingsDoctor = true
            }
            .help("\(s.doctorTitle) & \(s.settingsTitle)")

            // Floating Companion Dock (Classic Qt Fallback Mode only — hidden in Native Mirroring mode, R21-P2-06)
            if viewModel.mirroringPreferences.displayBackend == .classicQtWindow {
                NexusIconButton(
                    systemImage: "macwindow.on.rectangle",
                    dimension: 26,
                    iconSize: 12,
                    isActive: viewModel.emulatorCompanionDockEnabled
                ) {
                    viewModel.setEmulatorCompanionDock(enabled: !viewModel.emulatorCompanionDockEnabled)
                }
                .help(localization.tr("切换模拟器右侧贴边控制条（自动贴合每个运行中的模拟器窗口）", "Toggle Floating Companion Dock on each Android Emulator window"))
            }

            // Right-Side Device Control Rail Toggle (ON by default)
            NexusIconButton(
                systemImage: "sidebar.right",
                dimension: 26,
                iconSize: 12,
                isActive: viewModel.showRightControlRail
            ) {
                viewModel.showRightControlRail.toggle()
            }
            .help(
                viewModel.showRightControlRail
                    ? localization.tr("隐藏右侧设备控制栏", "Hide Device Control Rail")
                    : localization.tr("显示右侧设备控制栏", "Show Device Control Rail")
            )

            // Primary CTA: + New Instance
            NexusActionButton(
                s.sidebarNewInstance,
                systemImage: "plus",
                variant: .primary,
                size: .compact
            ) {
                viewModel.refreshHostClashNodes()
                viewModel.showCreationWizard = true
            }
        }
        .padding(.horizontal, NexusTokens.spaceLG)
        .frame(height: 50)
        .background(
            Color.primary.opacity(colorScheme == .dark ? 0.025 : 0.015)
        )
    }

    // MARK: - Banners

    private func accessibilityNoticeStrip(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "command.square.fill")
                .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer()
            NexusActionButton(
                localization.tr("一键打开辅助功能设置", "Open Accessibility Settings"),
                systemImage: "hand.raised.fill",
                variant: .subtleWarning,
                size: .mini
            ) {
                viewModel.setMacShortcutBridge(enabled: true, promptForAccessibility: true)
                MacShortcutBridge.openAccessibilitySettings()
            }
            Button {
                viewModel.accessibilityNotice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
        }
        .padding(.horizontal, NexusTokens.spaceMD)
        .padding(.vertical, 7)
        .background(NexusTokens.warning.opacity(colorScheme == .dark ? 0.18 : 0.11))
        .overlay(alignment: .bottom) {
            Divider().background(NexusTokens.warning.opacity(0.32))
        }
    }

    private func errorBannerView(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(NexusTokens.dangerForeground(for: colorScheme))
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(3)
                .textSelection(.enabled)
            Spacer()
            Button {
                viewModel.dismissError()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, NexusTokens.spaceMD)
        .padding(.vertical, 8)
        .background(NexusTokens.danger.opacity(colorScheme == .dark ? 0.20 : 0.12))
        .overlay(alignment: .bottom) {
            Divider().background(NexusTokens.danger.opacity(0.35))
        }
    }

    private func busyProgressStrip(_ message: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, NexusTokens.spaceMD)
        .padding(.vertical, 6)
        .background(NexusTokens.brandPrimary.opacity(colorScheme == .dark ? 0.12 : 0.08))
    }

    private func toastBanner(_ toast: DroidToast) -> some View {
        let tint: Color = switch toast.kind {
        case .info: NexusTokens.infoForeground(for: colorScheme)
        case .success: NexusTokens.liveForeground(for: colorScheme)
        case .warning: NexusTokens.warningForeground(for: colorScheme)
        case .error: NexusTokens.dangerForeground(for: colorScheme)
        }
        let icon: String = switch toast.kind {
        case .info: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
        return LiquidGlassCard(cornerRadius: NexusTokens.radiusCard, padding: 10, isHighlighted: true, highlightColor: tint) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                    .font(.system(size: 13, weight: .semibold))
                Text(toast.message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: 420)
    }
}
