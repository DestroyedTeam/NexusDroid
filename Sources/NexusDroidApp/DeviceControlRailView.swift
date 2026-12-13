import AppKit
import NexusDroidCore
import SwiftUI
import UniformTypeIdentifiers

/// Parallels Desktop Control Center inspired Right-Side Device Control Rail (~232pt).
/// Always responsive, zero focus rings, cleanly guarded when the selected AVD is stopped or protected.
struct DeviceControlRailView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore

    @State private var quickInputText: String = ""
    @State private var pulseRecording: Bool = false
    @FocusState private var isQuickInputFocused: Bool

    private var s: DroidStrings { localization.strings }
    private var instance: AVDInstance? { viewModel.selectedInstance }
    private var isRunning: Bool { instance?.state == .running }
    private var isProtected: Bool { instance?.isProtected ?? false }
    private var canControlLive: Bool {
        guard let instance else { return false }
        return instance.state == .running && !instance.isProtected
    }
    private var disabledTooltip: String {
        guard let instance else {
            return localization.tr("请先选择一个实例", "Select an instance first")
        }
        if instance.isProtected {
            return s.overviewProtectedNotice
        }
        return localization.tr("请先启动 \(instance.name) 以启用实时控制", "Start \(instance.name) to use live device controls")
    }

    var body: some View {
        VStack(spacing: 0) {
            railHeader

            Divider()
                .opacity(colorScheme == .dark ? 0.35 : 0.55)

            if let instance {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: NexusTokens.spaceSM) {
                        if !canControlLive {
                            statusHintBanner(for: instance)
                        }

                        hardwareControlsCard(for: instance)
                        macShortcutsAndInputCard(for: instance)
                        quickToolsCard(for: instance)
                    }
                    .padding(10)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary.opacity(0.6))
                    Text(localization.tr("未选择实例", "No Instance Selected"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 232)
        .background(
            Color.primary.opacity(colorScheme == .dark ? 0.035 : 0.02)
        )
        .onChange(of: viewModel.quickInputFocusTrigger) { _, _ in
            isQuickInputFocused = true
        }
        .onChange(of: viewModel.selectedInstanceName) { _, _ in
            quickInputText = ""
        }
    }

    // MARK: - Rail Header

    private var railHeader: some View {
        HStack(spacing: 6) {
            if let instance {
                Circle()
                    .fill(stateColor(for: instance.state))
                    .frame(width: 7, height: 7)
                    .shadow(color: instance.state == .running ? NexusTokens.live.opacity(0.6) : .clear, radius: 3)

                VStack(alignment: .leading, spacing: 1) {
                    Text(localization.tr("设备控制栏", "Device Control"))
                        .font(.system(size: 11.5, weight: .bold))
                        .lineLimit(1)
                    Text("\(instance.name) · \(s.stateTitle(instance.state))")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                Text(localization.tr("设备控制栏", "Device Control"))
                    .font(.system(size: 11.5, weight: .bold))
            }

            Spacer(minLength: 4)

            NexusIconButton(systemImage: "sidebar.right", dimension: 22, iconSize: 10.5, isActive: true) {
                viewModel.showRightControlRail = false
            }
            .help(localization.tr("隐藏右侧设备控制栏", "Hide Right Device Control Rail"))
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
    }

    private func statusHintBanner(for instance: AVDInstance) -> some View {
        HStack(spacing: 6) {
            Image(systemName: instance.isProtected ? "lock.shield.fill" : "pause.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(
                    instance.isProtected
                        ? NexusTokens.warningForeground(for: colorScheme)
                        : .secondary
                )
            Text(
                instance.isProtected
                    ? localization.tr("受保护实例：实时控制已禁用", "Protected AVD: live controls locked")
                    : localization.tr("实例\(s.stateTitle(instance.state))，启动后可用", "Instance \(s.stateTitle(instance.state)) — start to control")
            )
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(instance.isProtected ? NexusTokens.warningForeground(for: colorScheme) : .secondary)
            .lineLimit(2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: NexusTokens.radiusTile, style: .continuous)
                .fill(
                    instance.isProtected
                        ? NexusTokens.warning.opacity(colorScheme == .dark ? 0.16 : 0.12)
                        : Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04)
                )
        )
    }

    // MARK: - Section 1: Android Hardware Controls

    private func hardwareControlsCard(for instance: AVDInstance) -> some View {
        LiquidGlassCard(cornerRadius: NexusTokens.radiusCard, padding: 10) {
            VStack(alignment: .leading, spacing: 8) {
                railSectionLabel(localization.tr("Android 硬件按键", "Android Hardware"), systemImage: "iphone.gen3")

                // 3-Button Android Navigation Bar
                HStack(spacing: 5) {
                    railKeyButton(
                        title: localization.tr("返回", "Back"),
                        systemImage: "chevron.left",
                        enabled: canControlLive
                    ) {
                        Task { await viewModel.sendHardwareAction(for: instance, action: .back) }
                    }

                    railKeyButton(
                        title: localization.tr("主页", "Home"),
                        systemImage: "circle",
                        enabled: canControlLive
                    ) {
                        Task { await viewModel.sendHardwareAction(for: instance, action: .home) }
                    }

                    railKeyButton(
                        title: localization.tr("任务", "Recent"),
                        systemImage: "square",
                        enabled: canControlLive
                    ) {
                        Task { await viewModel.sendHardwareAction(for: instance, action: .recents) }
                    }
                }

                // Hardware Strip: Power / Vol+ / Vol- / Rotate
                HStack(spacing: 5) {
                    railIconTile(
                        systemImage: "power",
                        label: localization.tr("电源", "Power"),
                        enabled: canControlLive
                    ) {
                        Task { await viewModel.sendHardwareAction(for: instance, action: .power) }
                    }

                    railIconTile(
                        systemImage: "speaker.plus.fill",
                        label: localization.tr("音量+", "Vol+"),
                        enabled: canControlLive
                    ) {
                        Task { await viewModel.sendHardwareAction(for: instance, action: .volumeUp) }
                    }

                    railIconTile(
                        systemImage: "speaker.minus.fill",
                        label: localization.tr("音量-", "Vol-"),
                        enabled: canControlLive
                    ) {
                        Task { await viewModel.sendHardwareAction(for: instance, action: .volumeDown) }
                    }

                    railIconTile(
                        systemImage: "rotate.right",
                        label: localization.tr("旋转", "Rotate"),
                        enabled: canControlLive
                    ) {
                        Task { await viewModel.sendHardwareAction(for: instance, action: .rotate) }
                    }
                }
            }
        }
    }

    // MARK: - Section 2: macOS Shortcuts & Host Keyboard Quick Input

    private func macShortcutsAndInputCard(for instance: AVDInstance) -> some View {
        LiquidGlassCard(cornerRadius: NexusTokens.radiusCard, padding: 10) {
            VStack(alignment: .leading, spacing: 8) {
                railSectionLabel(localization.tr("macOS 快捷与键鼠直通", "Mac Shortcuts & Input"), systemImage: "command")

                // 5 One-Click Mac Edit Shortcuts (UTF-8 Bridge)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                    NexusActionButton(
                        localization.tr("⌘C 复制", "⌘C Copy"),
                        variant: .secondary,
                        size: .mini,
                        fullWidth: true
                    ) {
                        Task { await viewModel.copyFromAndroidToMac(for: instance) }
                    }
                    .disabled(!canControlLive)
                    .help(canControlLive ? localization.tr("从安卓复制选中文本到 Mac（⌘⇧C）", "Copy selection from Android to Mac (⌘⇧C)") : disabledTooltip)

                    NexusActionButton(
                        localization.tr("⌘V 粘贴", "⌘V Paste"),
                        variant: .primary,
                        size: .mini,
                        fullWidth: true
                    ) {
                        Task { await viewModel.pasteFromMacClipboard(for: instance) }
                    }
                    .disabled(!canControlLive)
                    .help(canControlLive ? localization.tr("将 Mac 剪贴板 UTF-8 文本粘贴到安卓（⌘⇧V）", "Paste Mac UTF-8 clipboard into Android (⌘⇧V)") : disabledTooltip)

                    NexusActionButton(
                        localization.tr("⌘X 剪切", "⌘X Cut"),
                        variant: .secondary,
                        size: .mini,
                        fullWidth: true
                    ) {
                        Task { await viewModel.cutFromAndroidToMac(for: instance) }
                    }
                    .disabled(!canControlLive)
                    .help(canControlLive ? localization.tr("剪切安卓选中文本到 Mac", "Cut selection from Android to Mac") : disabledTooltip)

                    NexusActionButton(
                        localization.tr("⌘A 全选", "⌘A All"),
                        variant: .secondary,
                        size: .mini,
                        fullWidth: true
                    ) {
                        Task { await viewModel.selectAllOnAndroid(for: instance) }
                    }
                    .disabled(!canControlLive)
                    .help(canControlLive ? localization.tr("在安卓当前输入框全选", "Select all in Android input field") : disabledTooltip)
                }

                NexusActionButton(
                    localization.tr("⌘Z 撤销", "⌘Z Undo"),
                    systemImage: "arrow.uturn.backward",
                    variant: .secondary,
                    size: .mini,
                    fullWidth: true
                ) {
                    Task { await viewModel.undoOnAndroid(for: instance) }
                }
                .disabled(!canControlLive)
                .help(canControlLive ? localization.tr("撤销安卓当前编辑", "Undo last edit in Android") : disabledTooltip)

                Divider().opacity(0.45)

                if viewModel.mirroringPreferences.displayBackend == .classicQtWindow {
                    // Cmd -> Android CGEventTap Bridge Toggle
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(localization.tr("Cmd→Android 直通", "Cmd→Android Pass"))
                                .font(.system(size: 10.5, weight: .semibold))
                                .lineLimit(1)
                            Text(localization.tr("模拟器前台拦截 ⌘C/V/X/A/Z", "Intercept ⌘C/V/X/A/Z in Emulator"))
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.macShortcutBridgeEnabled },
                                set: { newVal in
                                    viewModel.setMacShortcutBridgeEnabled(newVal, promptForAccessibility: newVal)
                                }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(NexusSwitchStyle(showsLabel: false))
                        .disabled(instance.isProtected)
                    }

                    if let warning = viewModel.accessibilityNotice {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(warning)
                                .font(.system(size: 9.5))
                                .foregroundStyle(NexusTokens.warningForeground(for: colorScheme))
                                .fixedSize(horizontal: false, vertical: true)
                            NexusActionButton(
                                localization.tr("打开辅助功能设置", "Open Accessibility"),
                                systemImage: "gearshape",
                                variant: .subtleWarning,
                                size: .mini,
                                fullWidth: true
                            ) {
                                MacShortcutBridge.openAccessibilitySettings()
                            }
                        }
                        .padding(7)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(NexusTokens.warning.opacity(colorScheme == .dark ? 0.16 : 0.12))
                        )
                    }
                } else {
                    Text(localization.tr("原生镜像支持 ⌘C/V/X/A/Z 和中文输入法，无需额外权限。",
                                         "Native mirroring supports ⌘C/V/X/A/Z and Chinese IME without extra permissions."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider().opacity(0.45)

                // Host Keyboard CJK Quick Input Bar
                VStack(alignment: .leading, spacing: 5) {
                    Text(localization.tr("宿主机快输框 (UTF-8 / 中文)", "Quick Input (UTF-8 / CJK)"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 4) {
                        TextField(
                            localization.tr("输入中文或英文回车发送…", "Type ASCII/CJK & Enter…"),
                            text: $quickInputText
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                        .focused($isQuickInputFocused)
                        .disabled(!canControlLive)
                        .onSubmit {
                            sendQuickInput(to: instance)
                        }

                        NexusIconButton(
                            systemImage: "paperplane.fill",
                            dimension: 22,
                            iconSize: 10,
                            isActive: !quickInputText.isEmpty && canControlLive
                        ) {
                            sendQuickInput(to: instance)
                        }
                        .disabled(!canControlLive || quickInputText.isEmpty)
                        .help(canControlLive ? localization.tr("发送到安卓当前焦点输入框", "Send UTF-8 text to focused Android field") : disabledTooltip)
                    }

                    // Quick Keyboard Keys: Enter / Backspace / Tab / Esc
                    HStack(spacing: 4) {
                        miniKeyCap(localization.tr("回车", "↵"), enabled: canControlLive) {
                            Task { await viewModel.sendHardwareAction(for: instance, action: .enter) }
                        }
                        miniKeyCap(localization.tr("退格", "⌫"), enabled: canControlLive) {
                            Task { await viewModel.sendHardwareAction(for: instance, action: .backspace) }
                        }
                        miniKeyCap("Tab", enabled: canControlLive) {
                            Task { await viewModel.sendHardwareAction(for: instance, action: .tab) }
                        }
                        miniKeyCap("Esc", enabled: canControlLive) {
                            Task { await viewModel.sendHardwareAction(for: instance, action: .escape) }
                        }
                    }

                    // D-Pad Strip
                    HStack(spacing: 4) {
                        miniKeyCap("↑", enabled: canControlLive) {
                            Task { await viewModel.sendHardwareAction(for: instance, action: .dpadUp) }
                        }
                        miniKeyCap("↓", enabled: canControlLive) {
                            Task { await viewModel.sendHardwareAction(for: instance, action: .dpadDown) }
                        }
                        miniKeyCap("←", enabled: canControlLive) {
                            Task { await viewModel.sendHardwareAction(for: instance, action: .dpadLeft) }
                        }
                        miniKeyCap("→", enabled: canControlLive) {
                            Task { await viewModel.sendHardwareAction(for: instance, action: .dpadRight) }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 3: Quick Device Tools & Hardware Keyboard Indicator

    private func quickToolsCard(for instance: AVDInstance) -> some View {
        let isRec = viewModel.isRecording(instance.name)
        let isBusy = viewModel.isBusy(instance.name)
        return LiquidGlassCard(cornerRadius: NexusTokens.radiusCard, padding: 10) {
            VStack(alignment: .leading, spacing: 8) {
                railSectionLabel(localization.tr("设备工具快操", "Device Quick Tools"), systemImage: "wrench.and.screwdriver")

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                    NexusActionButton(
                        s.toolkitScreenshot,
                        systemImage: "camera.fill",
                        variant: .secondary,
                        size: .mini,
                        fullWidth: true
                    ) {
                        Task { await viewModel.captureScreenshot(for: instance) }
                    }
                    .disabled(!canControlLive || isBusy)
                    .help(canControlLive ? localization.tr("截屏并保存到桌面", "Save screenshot to Desktop") : disabledTooltip)

                    NexusActionButton(
                        variant: isRec ? .destructive : .secondary,
                        size: .mini,
                        isGlowing: isRec,
                        fullWidth: true
                    ) {
                        Task { await viewModel.toggleScreenRecording(for: instance) }
                    } label: {
                        HStack(spacing: 4) {
                            if isRec {
                                Circle()
                                    .fill(NexusTokens.danger)
                                    .frame(width: 6, height: 6)
                                    .opacity(pulseRecording ? 0.35 : 1.0)
                                    .onAppear {
                                        guard !reduceMotion else { return }
                                        withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                                            pulseRecording = true
                                        }
                                    }
                                    .onDisappear { pulseRecording = false }
                                Text(localization.tr("停止录屏", "Stop Rec"))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .lineLimit(1)
                            } else {
                                Image(systemName: "record.circle")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(s.toolkitScreenRecord)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .lineLimit(1)
                            }
                        }
                    }
                    .disabled(!canControlLive || isBusy)
                    .help(canControlLive ? localization.tr("开始/停止录屏并保存 MP4 到桌面", "Start/stop screen recording (.mp4 to Desktop)") : disabledTooltip)

                    NexusActionButton(
                        localization.tr("快速快照", "Snapshot"),
                        systemImage: "camera.metering.matrix",
                        variant: .secondary,
                        size: .mini,
                        fullWidth: true
                    ) {
                        Task { await viewModel.quickSnapshot(for: instance) }
                    }
                    .disabled(!canControlLive || isBusy)
                    .help(canControlLive ? localization.tr("立即保存时间戳快照", "Save timestamped snapshot now") : disabledTooltip)

                    NexusActionButton(
                        s.toolkitInstallAPK,
                        systemImage: "shippingbox.fill",
                        variant: .secondary,
                        size: .mini,
                        fullWidth: true
                    ) {
                        pickAndInstallAPKs(for: instance)
                    }
                    .disabled(!canControlLive || isBusy)
                    .help(canControlLive ? localization.tr("选择 .apk / .xapk 安装", "Browse & install .apk / .xapk") : disabledTooltip)

                    NexusActionButton(
                        s.toolkitADBTerminal,
                        systemImage: "terminal.fill",
                        variant: .secondary,
                        size: .mini,
                        fullWidth: true
                    ) {
                        viewModel.openADBTerminal(for: instance)
                    }
                    .disabled(instance.isProtected)
                    .help(localization.tr("在 macOS 终端打开 ADB Shell", "Open ADB shell in macOS Terminal"))

                    NexusActionButton(
                        s.actionRestart,
                        systemImage: "arrow.triangle.2.circlepath",
                        variant: .subtleWarning,
                        size: .mini,
                        fullWidth: true
                    ) {
                        Task { await viewModel.restartInstance(instance, coldBoot: false) }
                    }
                    .disabled(!canControlLive || isBusy)
                    .help(canControlLive ? localization.tr("重启当前实例", "Restart running instance") : disabledTooltip)
                }

                Divider().opacity(0.45)

                // Hardware Keyboard Status Indicator + 1-Click Enable
                HStack(spacing: 6) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(
                            instance.hardware.hardwareKeyboard
                                ? NexusTokens.liveForeground(for: colorScheme)
                                : NexusTokens.warningForeground(for: colorScheme)
                        )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(localization.tr("物理键盘 (hw.keyboard)", "HW Keyboard"))
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                        Text(
                            instance.hardware.hardwareKeyboard
                                ? localization.tr("已开启 (yes)", "Enabled (yes)")
                                : localization.tr("未开启 (no)", "Disabled (no)")
                        )
                        .font(NexusTokens.monoCaption)
                        .foregroundStyle(
                            instance.hardware.hardwareKeyboard
                                ? NexusTokens.liveForeground(for: colorScheme)
                                : NexusTokens.warningForeground(for: colorScheme)
                        )
                    }
                    Spacer(minLength: 4)
                    if !instance.hardware.hardwareKeyboard {
                        NexusActionButton(
                            localization.tr("开启", "Enable"),
                            variant: .primary,
                            size: .mini
                        ) {
                            Task { await viewModel.setHardwareKeyboard(for: instance, enabled: true) }
                        }
                        .disabled(instance.isProtected || isBusy)
                    } else {
                        NexusBadgePill(
                            text: "ON",
                            tint: NexusTokens.liveForeground(for: colorScheme)
                        )
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func sendQuickInput(to instance: AVDInstance) {
        let payload = quickInputText
        guard !payload.isEmpty, canControlLive else { return }
        Task {
            if await viewModel.inputHostText(for: instance, text: payload) {
                quickInputText = ""
            }
        }
    }

    private func pickAndInstallAPKs(for instance: AVDInstance) {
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

    private func railSectionLabel(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(NexusTokens.accentForeground(for: colorScheme))
            Text(title)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer()
        }
    }

    private func railKeyButton(title: String, systemImage: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        NexusActionButton(variant: .secondary, size: .compact, fullWidth: true, action: action) {
            HStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 9.5, weight: .bold))
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .disabled(!enabled)
        .help(enabled ? title : disabledTooltip)
    }

    private func railIconTile(systemImage: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(enabled ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(NexusTokens.controlStroke(for: colorScheme), lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(NexusInteractiveButtonStyle())
        .focusEffectDisabled()
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.45)
        .help(enabled ? label : disabledTooltip)
    }

    private func miniKeyCap(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        NexusActionButton(title, variant: .secondary, size: .mini, fullWidth: true, action: action)
            .disabled(!enabled)
            .help(enabled ? title : disabledTooltip)
    }

    private func stateColor(for state: AVDState) -> Color {
        switch state {
        case .running: return NexusTokens.live
        case .booting, .stopping: return NexusTokens.warning
        case .stopped: return NexusTokens.offline
        case .error: return NexusTokens.danger
        }
    }
}
