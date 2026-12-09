import AppKit
import NexusDroidCore
import SwiftUI

@main
struct NexusDroidApp: App {
    @State private var viewModel = DroidViewModel()
    @State private var localization = LocalizationStore.shared

    var body: some Scene {
        WindowGroup("Nexus Droid", id: "workstation") {
            MainWindowView(viewModel: viewModel, localization: localization)
                .frame(minWidth: 920, minHeight: 620)
                .preferredColorScheme(viewModel.appearance.colorScheme)
                .environment(\.locale, localization.locale)
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    viewModel.startPolling()
                }
        }
        .defaultSize(width: 1140, height: 760)
        .windowStyle(.hiddenTitleBar)
        .commands {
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

                Button(localization.tr("平铺模拟器窗口", "Tile Emulator Windows")) {
                    viewModel.tileWindows()
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])

                Divider()

                Button(localization.strings.doctorTitle) {
                    viewModel.showSettingsDoctor = true
                }
                .keyboardShortcut(",", modifiers: .command)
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
                                Circle()
                                    .fill(inst.state == .running ? NexusTokens.live : NexusTokens.offline)
                                    .frame(width: 7, height: 7)

                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        if let flag = viewModel.countryFlag(for: inst) {
                                            Text(flag).font(.system(size: 11))
                                        }
                                        Text(inst.name)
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
                                .disabled(viewModel.isBusy(inst.name))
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
}
