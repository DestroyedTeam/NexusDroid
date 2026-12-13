import AppKit
import NexusDroidCore
import SwiftUI

@main
struct NexusDroidApp: App {
    @State private var viewModel = DroidViewModel()
    @State private var localization = LocalizationStore.shared

    // AppKit key-window changes are not observable through the window manager.
    @State private var mirroringFocused = false

    var body: some Scene {
        WindowGroup("Nexus Droid", id: "workstation") {
            MainWindowView(viewModel: viewModel, localization: localization)
                .frame(minWidth: 1080, minHeight: 660)
                .preferredColorScheme(viewModel.appearance.colorScheme)
                .environment(\.locale, localization.locale)
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    viewModel.startPolling()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                    mirroringFocused = viewModel.mirroringWindowManager.hasFocusedMirroringWindow
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                    mirroringFocused = false
                }
        }
        .defaultSize(width: 1320, height: 780)
        .windowStyle(.hiddenTitleBar)
        .commands {
            // Leave SwiftUI's Edit groups intact so AppKit routes editing to the first responder.
            CommandGroup(replacing: .newItem) {
                Button(localization.strings.sidebarNewInstance) {
                    viewModel.showCreationWizard = true
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            CommandMenu("Instances") {
                Button(localization.tr("刷新实例列表", "Refresh Instances")) {
                    Task { await viewModel.refreshAll() }
                }
                .keyboardShortcut("r", modifiers: .command)

                Divider()

                Button(localization.strings.doctorTitle) {
                    viewModel.showSettingsDoctor = true
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu(localization.tr("镜像窗口", "Mirroring")) {
                Button(localization.tr("主页", "Home")) {
                    guard viewModel.mirroringWindowManager.hasFocusedMirroringWindow else { return }
                    viewModel.mirroringWindowManager.sendHardwareActionToActiveWindow(.home)
                }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(!mirroringFocused || !viewModel.mirroringWindowManager.hasFocusedMirroringWindow)
                Button(localization.tr("最近任务", "Recents")) {
                    guard viewModel.mirroringWindowManager.hasFocusedMirroringWindow else { return }
                    viewModel.mirroringWindowManager.sendHardwareActionToActiveWindow(.recents)
                }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(!mirroringFocused || !viewModel.mirroringWindowManager.hasFocusedMirroringWindow)
                Button(localization.tr("返回", "Back")) {
                    guard viewModel.mirroringWindowManager.hasFocusedMirroringWindow else { return }
                    viewModel.mirroringWindowManager.sendHardwareActionToActiveWindow(.back)
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!mirroringFocused || !viewModel.mirroringWindowManager.hasFocusedMirroringWindow)
                Divider()
                Button(localization.tr("平铺镜像窗口", "Tile Mirroring Windows")) {
                    viewModel.tileWindows()
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                Button(localization.tr("前置所有镜像窗口", "Bring All Mirroring Windows to Front")) {
                    viewModel.mirroringWindowManager.bringAllToFront()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            }
            CommandMenu(localization.tr("设备控制", "Device")) {
                Button(localization.tr("粘贴 Mac 剪贴板到安卓 (UTF-8)", "Paste Mac Clipboard to Android")) {
                    if let inst = viewModel.selectedInstance {
                        Task { await viewModel.pasteFromMacClipboard(for: inst) }
                    }
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
                .disabled(viewModel.selectedInstance?.state != .running || viewModel.selectedInstance?.isProtected == true)

                Button(localization.tr("从安卓复制到 Mac", "Copy from Android to Mac")) {
                    if let inst = viewModel.selectedInstance {
                        Task { await viewModel.copyFromAndroidToMac(for: inst) }
                    }
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(viewModel.selectedInstance?.state != .running || viewModel.selectedInstance?.isProtected == true)

                Button(localization.tr("聚焦宿主机快输框", "Focus Quick Input Bar")) {
                    viewModel.focusQuickInputBar()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])

                Divider()

                Button(localization.tr("返回键 (Back)", "Back")) {
                    if let inst = viewModel.selectedInstance {
                        Task { await viewModel.sendHardwareAction(for: inst, action: .back) }
                    }
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(viewModel.selectedInstance?.state != .running || viewModel.selectedInstance?.isProtected == true)

                Button(localization.tr("主页键 (Home)", "Home")) {
                    if let inst = viewModel.selectedInstance {
                        Task { await viewModel.sendHardwareAction(for: inst, action: .home) }
                    }
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(viewModel.selectedInstance?.state != .running || viewModel.selectedInstance?.isProtected == true)

                Button(localization.tr("横竖屏旋转 (Rotate)", "Rotate Screen")) {
                    if let inst = viewModel.selectedInstance {
                        Task { await viewModel.sendHardwareAction(for: inst, action: .rotate) }
                    }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(viewModel.selectedInstance?.state != .running || viewModel.selectedInstance?.isProtected == true)
            }
        }

        MenuBarExtra {
            MenuBarQuickControllerView(viewModel: viewModel, localization: localization)
                .preferredColorScheme(viewModel.appearance.colorScheme)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                if !viewModel.runningInstances.isEmpty {
                    Text("\(viewModel.runningInstances.count)")
                        .monospacedDigit()
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Menu Bar Quick Controller

private struct MenuBarQuickControllerView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme

    let viewModel: DroidViewModel
    let localization: LocalizationStore

    private var s: DroidStrings { localization.strings }

    var body: some View {
        VStack(alignment: .leading, spacing: NexusTokens.spaceMD) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(s.appName)
                        .font(.system(size: 13, weight: .semibold))
                    Text(
                        localization.tr(
                            "\(viewModel.runningInstances.count) 运行中 · \(String(format: "%.1f", viewModel.totalRunningRSSMB / 1024.0)) GB RSS",
                            "\(viewModel.runningInstances.count) running · \(String(format: "%.1f", viewModel.totalRunningRSSMB / 1024.0)) GB RSS"
                        )
                    )
                    .font(NexusTokens.monoCaption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                NexusActionButton(
                    localization.tr("打开主窗口", "Open"),
                    systemImage: "macwindow",
                    variant: .primary,
                    size: .mini
                ) {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "workstation")
                }
            }

            Divider()

            if viewModel.instances.isEmpty {
                Text(s.sidebarNoInstances)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(viewModel.instances) { inst in
                            HStack(spacing: 8) {
                                ZStack(alignment: .bottomTrailing) {
                                    BrandIconBadgeView(brand: inst.effectiveBrandIcon, size: 20)
                                    Circle()
                                        .fill(dotColor(for: inst.state))
                                        .frame(width: 6.5, height: 6.5)
                                        .overlay(Circle().stroke(.background, lineWidth: 1))
                                        .offset(x: 1.5, y: 1.5)
                                }

                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        if let flag = viewModel.countryFlag(for: inst) {
                                            Text(flag).font(.system(size: 11))
                                        }
                                        Text(inst.effectiveDisplayName)
                                            .font(.system(size: 12, weight: .medium))
                                            .lineLimit(1)
                                        if inst.isProtected {
                                            Image(systemName: "lock.shield.fill")
                                                .font(.system(size: 9))
                                                .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                                        }
                                    }
                                    if inst.state == .running, let tel = inst.telemetry {
                                        Text(String(format: "%.1f GB · %.0f%% CPU", tel.rssMB / 1024.0, tel.cpuPercent))
                                            .font(NexusTokens.monoCaption)
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Text("API \(inst.hardware.apiLevel) · \(s.stateTitle(inst.state))")
                                            .font(NexusTokens.monoCaption)
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                Spacer()

                                if inst.state == .running {
                                    NexusIconButton(
                                        systemImage: viewModel.clipboardSyncTargetAVD == inst.name ? "doc.on.clipboard.fill" : "doc.on.clipboard",
                                        dimension: 22,
                                        iconSize: 10,
                                        isActive: viewModel.clipboardSyncTargetAVD == inst.name
                                    ) {
                                        viewModel.toggleClipboardSync(for: inst)
                                    }
                                    .disabled(inst.isProtected)
                                    .help(s.toolkitClipboardSync)
                                }

                                NexusIconButton(
                                    systemImage: inst.state == .running ? "stop.fill" : "play.fill",
                                    dimension: 22,
                                    iconSize: 10,
                                    isActive: inst.state == .running
                                ) {
                                    Task {
                                        if inst.state == .running {
                                            await viewModel.stopInstance(inst)
                                        } else {
                                            await viewModel.startInstance(inst)
                                        }
                                    }
                                }
                                .disabled(viewModel.isBusy(inst.name) || inst.state == .booting || inst.state == .stopping)
                                .help(inst.state == .running ? s.actionStop : s.actionStart)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
                            )
                        }
                    }
                }
                .frame(maxHeight: 230)
            }

            Divider()

            HStack(spacing: 6) {
                NexusActionButton(
                    localization.tr("平铺窗口", "Tile"),
                    systemImage: "rectangle.split.2x2",
                    variant: .secondary,
                    size: .mini
                ) {
                    viewModel.tileWindows()
                }

                NexusActionButton(
                    localization.tr("刷新", "Refresh"),
                    systemImage: "arrow.clockwise",
                    variant: .secondary,
                    size: .mini
                ) {
                    Task { await viewModel.refreshInstances(silent: false) }
                }

                Spacer()

                NexusActionButton(
                    localization.tr("退出", "Quit"),
                    systemImage: "power",
                    variant: .destructive,
                    size: .mini
                ) {
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(12)
        .frame(width: 316)
    }

    private func dotColor(for state: AVDState) -> Color {
        switch state {
        case .running: return NexusTokens.live
        case .booting, .stopping: return NexusTokens.warning
        case .stopped: return NexusTokens.offline
        case .error: return NexusTokens.danger
        }
    }
}
