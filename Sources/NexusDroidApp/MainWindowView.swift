import AppKit
import NexusDroidCore
import SwiftUI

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

            VStack(spacing: 0) {
                unifiedHeaderBar

                Divider()
                    .opacity(0.6)

                if let errorText = viewModel.errorBanner {
                    errorBannerView(errorText)
                }

                if let busyMessage = viewModel.busyMessage {
                    busyProgressStrip(busyMessage)
                }

                // Workstation Split Layout
                HSplitView {
                    InstanceSidebarView(viewModel: viewModel, localization: localization)
                        .frame(minWidth: 265, idealWidth: 295, maxWidth: 360)

                    InstanceDetailView(viewModel: viewModel, localization: localization)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            if let toast = viewModel.toast {
                toastBanner(toast)
                    .padding(16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.toast?.id)
        .animation(.easeInOut(duration: 0.2), value: viewModel.errorBanner)
        .sheet(isPresented: $viewModel.showCreationWizard) {
            CreationWizardView(viewModel: viewModel, localization: localization)
                .preferredColorScheme(viewModel.appearance.colorScheme)
        }
        .sheet(isPresented: $viewModel.showSettingsDoctor) {
            SettingsDoctorSheet(viewModel: viewModel, localization: localization)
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
                    .opacity(colorScheme == .dark ? 0.56 : 0.48)
            }
        }
        .ignoresSafeArea()
    }

    // MARK: - Unified Tahoe Liquid Glass Header

    private var unifiedHeaderBar: some View {
        HStack(spacing: NexusTokens.spaceSM) {
            // Clearance for macOS hidden-titlebar traffic lights
            Spacer()
                .frame(width: 68)

            // Brand Title
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(NexusTokens.brandGradient)
                        .frame(width: 26, height: 26)
                    Image(systemName: "cpu.fill")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(s.appName)
                        .font(.system(size: 13.5, weight: .bold))
                        .lineLimit(1)
                    Text(s.tagline)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .fixedSize()

            Spacer(minLength: 8)

            // Live Host RSS Telemetry Pill
            let rssGB = viewModel.totalRunningRSSMB / 1024.0
            let hostGB = viewModel.totalPhysicalMemoryGB
            let rssTint: Color = viewModel.memoryPressureRatio > 0.65
                ? NexusTokens.warning
                : (viewModel.runningInstances.isEmpty ? NexusTokens.offline : NexusTokens.brandPrimary)
            NexusMetricPill(
                title: localization.tr("宿主 RSS", "Host RSS"),
                value: String(format: "%.1f / %.0f", rssGB, hostGB),
                unit: "GB",
                systemImage: "memorychip",
                tint: rssTint
            )

            // SDK Doctor Status Pill
            let doctorOK = viewModel.doctorReport?.allCriticalOK ?? false
            Button {
                viewModel.refreshDoctor()
                viewModel.showSettingsDoctor = true
            } label: {
                NexusBadgePill(
                    text: doctorOK
                        ? localization.tr("SDK 就绪", "SDK Ready")
                        : localization.tr("环境检查", "SDK Check"),
                    systemImage: doctorOK ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
                    tint: doctorOK ? NexusTokens.liveForeground(for: colorScheme) : NexusTokens.warningForeground(for: colorScheme)
                )
            }
            .buttonStyle(.plain)
            .help(s.doctorSubtitle)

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
                .help(localization.tr("点击关闭剪贴板自动同步", "Click to stop clipboard auto-sync"))
            }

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
            .fixedSize()
            .help(s.settingsLanguage)

            // Settings & Doctor Sheet Button
            NexusIconButton(systemImage: "gearshape", dimension: 26, iconSize: 12) {
                viewModel.refreshDoctor()
                viewModel.showSettingsDoctor = true
            }
            .help("\(s.doctorTitle) & \(s.settingsTitle)")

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
        .padding(.horizontal, NexusTokens.spaceMD)
        .padding(.vertical, 10)
        .background(
            Color.primary.opacity(colorScheme == .dark ? 0.03 : 0.02)
        )
    }

    // MARK: - Banners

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
