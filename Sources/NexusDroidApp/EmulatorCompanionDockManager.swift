import AppKit
import CoreGraphics
import NexusDroidCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Non-Activating Floating Panel for Emulator Right-Edge Companion Dock

private final class NonActivatingCompanionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isFloatingPanel = true
        self.level = .floating
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.isMovableByWindowBackground = false
        self.animationBehavior = .none
    }
}

/// Small key-capable popover panel used ONLY when the user explicitly clicks the Quick CJK Keyboard icon
/// on the floating emulator dock so they can type Chinese/UTF-8 straight into that emulator.
private final class QuickInputPopoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isFloatingPanel = true
        self.level = .floating
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.animationBehavior = .utilityWindow
    }
}

// MARK: - Tracked Emulator Window Snapshot

struct TrackedEmulatorWindow: Equatable {
    let avdName: String
    let pid: pid_t
    /// Window frame in AppKit global bottom-left screen coordinates.
    let appKitFrame: NSRect
}

// MARK: - Per-Emulator Right-Edge Companion Dock Manager

/// Tracks every running Android Emulator (`qemu-system-aarch64`) main window via
/// `CGWindowListCopyWindowInfo` (zero Accessibility permission required!) and snaps a native
/// macOS Tahoe Liquid Glass `.nonactivatingPanel` flush to the right edge of EACH emulator window,
/// cleanly covering and replacing the buggy 54pt Qt right-side toolbar without stealing emulator focus.
@MainActor
final class EmulatorCompanionDockManager {
    private weak var viewModel: DroidViewModel?
    private let localization: LocalizationStore

    private var panelsByAVD: [String: NonActivatingCompanionPanel] = [:]
    private var quickInputPanel: QuickInputPopoverPanel? = nil
    private var quickInputAVDName: String? = nil
    private var trackingTask: Task<Void, Never>? = nil

    var isEnabled: Bool = true {
        didSet {
            if !isEnabled {
                hideAllPanels()
            } else {
                syncNow()
            }
        }
    }

    static let dockWidth: CGFloat = 58
    static let dockHeight: CGFloat = 540

    init(viewModel: DroidViewModel, localization: LocalizationStore) {
        self.viewModel = viewModel
        self.localization = localization
    }

    private var hasActiveManagedEmulators: Bool {
        guard let viewModel else { return false }
        return viewModel.instances.contains { !$0.isProtected && ($0.state == .running || $0.state == .booting) }
    }

    func startTracking() {
        guard trackingTask == nil else { return }
        trackingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                if self.isEnabled && self.hasActiveManagedEmulators {
                    self.syncNow()
                    try? await Task.sleep(for: .milliseconds(180))
                } else {
                    // Idle mode (0 managed emulators running): hide any stale panels without calling
                    // CGWindowListCopyWindowInfo at all, keeping host idle CPU near 0%.
                    if !self.panelsByAVD.isEmpty || self.quickInputPanel != nil {
                        self.hideAllPanels()
                        self.panelsByAVD.removeAll()
                    }
                    try? await Task.sleep(for: .milliseconds(2000))
                }
            }
        }
    }

    func stopTracking() {
        trackingTask?.cancel()
        trackingTask = nil
        hideAllPanels()
    }

    func hideAllPanels() {
        for panel in panelsByAVD.values {
            panel.orderOut(nil)
        }
        closeQuickInputPopover()
    }

    func toggleQuickInputPopover(for avdName: String, anchorPanel: NSPanel) {
        if quickInputAVDName == avdName, let panel = quickInputPanel, panel.isVisible {
            closeQuickInputPopover()
            return
        }
        guard let viewModel else { return }
        closeQuickInputPopover()

        let popWidth: CGFloat = 290
        let popHeight: CGFloat = 178
        var originX = anchorPanel.frame.maxX + 8
        let screenFrame = anchorPanel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if originX + popWidth > screenFrame.maxX {
            originX = anchorPanel.frame.minX - popWidth - 8
        }
        let originY = max(screenFrame.minY + 12, min(anchorPanel.frame.midY - popHeight / 2, screenFrame.maxY - popHeight - 12))

        let panel = QuickInputPopoverPanel(contentRect: NSRect(x: originX, y: originY, width: popWidth, height: popHeight))
        let rootView = EmulatorQuickInputPopoverView(
            avdName: avdName,
            viewModel: viewModel,
            localization: localization,
            onClose: { [weak self] in self?.closeQuickInputPopover() }
        )
        .preferredColorScheme(viewModel.appearance.colorScheme)
        .environment(\.locale, localization.locale)

        panel.contentView = NSHostingView(rootView: rootView)
        panel.makeKeyAndOrderFront(nil)
        self.quickInputPanel = panel
        self.quickInputAVDName = avdName
    }

    func closeQuickInputPopover() {
        quickInputPanel?.orderOut(nil)
        quickInputPanel = nil
        quickInputAVDName = nil
    }

    func syncNow() {
        guard isEnabled, let viewModel, hasActiveManagedEmulators else {
            if !panelsByAVD.isEmpty || quickInputPanel != nil {
                hideAllPanels()
                panelsByAVD.removeAll()
            }
            return
        }

        // Only float companion docks when an Android Emulator OR Nexus Droid is frontmost
        // (so docks never intrude over unrelated apps like Browser/IDE/Terminal).
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontExec = frontApp?.executableURL?.lastPathComponent.lowercased() ?? ""
        let frontBundle = frontApp?.bundleIdentifier?.lowercased() ?? ""
        let isRelevantFrontmost = frontExec.contains("qemu-system")
            || frontBundle == "dev.nexus.droid"
            || frontApp?.processIdentifier == ProcessInfo.processInfo.processIdentifier

        let managedByName = Dictionary(uniqueKeysWithValues: viewModel.instances.map { ($0.name, $0) })
        // If quick-input popover targets an AVD that was just re-locked as protected, close it immediately (R9-P2-01).
        if let qName = quickInputAVDName, managedByName[qName]?.isProtected != false {
            closeQuickInputPopover()
        }
        let tracked = Self.discoverVisibleEmulatorWindows(managedInstances: managedByName)

        // Close panels for AVDs no longer running/visible
        let activeNames = Set(tracked.map(\.avdName))
        for (name, panel) in panelsByAVD where !activeNames.contains(name) {
            panel.orderOut(nil)
            panelsByAVD.removeValue(forKey: name)
            if quickInputAVDName == name {
                closeQuickInputPopover()
            }
        }

        guard isRelevantFrontmost else {
            for panel in panelsByAVD.values {
                panel.orderOut(nil)
            }
            if quickInputPanel?.isKeyWindow != true {
                closeQuickInputPopover()
            }
            return
        }

        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 900
        let frontPID = frontApp?.processIdentifier

        // Order tracked windows front-to-back: if a qemu emulator is frontmost, it goes first
        // so its dock always wins when two emulators are stacked at the same screen coordinates.
        let orderedTracked = tracked.sorted { lhs, rhs in
            if lhs.pid == frontPID { return true }
            if rhs.pid == frontPID { return false }
            return false
        }

        var claimedDockFrames: [NSRect] = []
        var visibleInPass: [(String, NonActivatingCompanionPanel)] = []

        for win in orderedTracked {
            guard let inst = managedByName[win.avdName], !inst.isProtected else {
                panelsByAVD[win.avdName]?.orderOut(nil)
                continue
            }

            // Snap flush onto the right edge of the Android Emulator main window, aligned right under
            // its macOS titlebar so it cleanly covers and replaces the buggy 54x506 white Qt strip
            // with zero white edge bleed.
            let targetHeight = min(Self.dockHeight, max(512, win.appKitFrame.height - 26))
            let targetX = win.appKitFrame.maxX - 1
            let targetY = max(
                24,
                min(win.appKitFrame.maxY - 26 - targetHeight, primaryScreenHeight - targetHeight - 26)
            )
            let frame = NSRect(x: targetX, y: targetY, width: Self.dockWidth, height: targetHeight)

            // If a frontmost emulator's dock already occupies this screen region (e.g. stacked emulators),
            // hide the occluded background emulator's dock so clicks never route to the wrong AVD.
            if claimedDockFrames.contains(where: { $0.intersects(frame) }) {
                panelsByAVD[win.avdName]?.orderOut(nil)
                continue
            }
            claimedDockFrames.append(frame)

            let panel: NonActivatingCompanionPanel
            if let existing = panelsByAVD[win.avdName] {
                panel = existing
                if abs(panel.frame.origin.x - frame.origin.x) > 1
                    || abs(panel.frame.origin.y - frame.origin.y) > 1
                    || abs(panel.frame.height - frame.height) > 2 {
                    panel.setFrame(frame, display: false)
                }
            } else {
                panel = NonActivatingCompanionPanel(contentRect: frame)
                let dockView = EmulatorCompanionDockView(
                    avdName: win.avdName,
                    viewModel: viewModel,
                    localization: localization,
                    onToggleQuickInput: { [weak self, weak panel] in
                        guard let self, let panel else { return }
                        self.toggleQuickInputPopover(for: win.avdName, anchorPanel: panel)
                    }
                )
                .preferredColorScheme(viewModel.appearance.colorScheme)
                .environment(\.locale, localization.locale)
                panel.contentView = NSHostingView(rootView: dockView)
                panelsByAVD[win.avdName] = panel
            }

            visibleInPass.append((win.avdName, panel))
        }

        // Order back-to-front so the frontmost emulator's dock is always strictly on top.
        for (_, panel) in visibleInPass.reversed() {
            panel.orderFrontRegardless()
        }
    }

    /// Reads visible `qemu-system-*` main emulator windows from Quartz and converts top-left CG coords
    /// into AppKit bottom-left screen coordinates.
    ///
    /// Matches primarily by `kCGWindowOwnerPID` against `managedInstances` telemetry PIDs — this works
    /// with ZERO Screen Recording or Accessibility permissions on macOS 15+ (where `kCGWindowName`
    /// is redacted to `nil` for other processes without Screen Recording consent), with title parsing
    /// retained as a secondary fallback.
    private static func discoverVisibleEmulatorWindows(managedInstances: [String: AVDInstance]) -> [TrackedEmulatorWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let primaryHeight = NSScreen.screens.first?.frame.height else {
            return []
        }

        var pidToInstance: [Int32: AVDInstance] = [:]
        for inst in managedInstances.values where inst.state == .running || inst.state == .booting {
            if let pid = inst.telemetry?.pid {
                pidToInstance[pid] = inst
            }
        }

        var results: [TrackedEmulatorWindow] = []
        var seenAVDs = Set<String>()

        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let owner = info[kCGWindowOwnerName as String] as? String,
                  owner.lowercased().contains("qemu-system"),
                  let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgX = (boundsDict["X"] as? NSNumber)?.doubleValue,
                  let cgY = (boundsDict["Y"] as? NSNumber)?.doubleValue,
                  let cgW = (boundsDict["Width"] as? NSNumber)?.doubleValue,
                  let cgH = (boundsDict["Height"] as? NSNumber)?.doubleValue,
                  cgW >= 200, cgH >= 300 else {
                continue
            }

            // Primary: zero-permission PID match from AVDManager telemetry.
            // Secondary fallback: window title when Screen Recording consent is present.
            let resolvedInstance: AVDInstance?
            if let byPID = pidToInstance[pid] {
                resolvedInstance = byPID
            } else if let title = info[kCGWindowName as String] as? String,
                      title.hasPrefix("Android Emulator - ") {
                let rest = title.dropFirst("Android Emulator - ".count)
                let rawTitleName = rest.lastIndex(of: ":").map { String(rest[..<$0]) } ?? String(rest)
                if let byName = managedInstances[rawTitleName],
                   byName.state == .running || byName.state == .booting {
                    resolvedInstance = byName
                } else if let byDisplayName = managedInstances.values.first(where: {
                    ($0.state == .running || $0.state == .booting)
                        && $0.effectiveDisplayName.caseInsensitiveCompare(rawTitleName) == .orderedSame
                }) {
                    resolvedInstance = byDisplayName
                } else {
                    resolvedInstance = nil
                }
            } else {
                resolvedInstance = nil
            }

            guard let inst = resolvedInstance,
                  !seenAVDs.contains(inst.name) else {
                continue
            }
            seenAVDs.insert(inst.name)

            // Convert CG top-left origin -> AppKit bottom-left origin
            let appKitY = primaryHeight - cgY - cgH
            let rect = NSRect(x: cgX, y: appKitY, width: cgW, height: cgH)
            results.append(TrackedEmulatorWindow(avdName: inst.name, pid: pid, appKitFrame: rect))
        }

        return results
    }
}

// MARK: - Floating Liquid Glass Companion Dock SwiftUI View

private struct EmulatorCompanionDockView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let avdName: String
    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore
    let onToggleQuickInput: () -> Void

    private var instance: AVDInstance? {
        viewModel.instances.first(where: { $0.name == avdName })
    }

    private var isRecording: Bool {
        viewModel.isRecording(avdName)
    }

    var body: some View {
        VStack(spacing: 4) {
            // Top Brand Icon + Flag Indicator (click to focus instance in Nexus Droid Control Center)
            Button {
                viewModel.selectedInstanceName = avdName
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    BrandIconBadgeView(
                        brand: instance?.effectiveBrandIcon ?? .generic,
                        size: 28,
                        cornerRadius: 7
                    )
                    Circle()
                        .fill(isRecording ? NexusTokens.danger : NexusTokens.live)
                        .frame(width: 7.5, height: 7.5)
                        .overlay(Circle().stroke(.black.opacity(0.6), lineWidth: 1.2))
                        .offset(x: 2, y: 2)
                }
                .overlay(alignment: .topLeading) {
                    if let flag = instance.flatMap({ viewModel.countryFlag(for: $0) }) {
                        Text(flag)
                            .font(.system(size: 10))
                            .offset(x: -5, y: -5)
                    }
                }
                .frame(width: 42, height: 34)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(
                localization.tr(
                    "\(instance?.effectiveDisplayName ?? avdName) (\(avdName)) — 点击打开 Nexus Droid 中控台",
                    "\(instance?.effectiveDisplayName ?? avdName) (\(avdName)) — Click to focus in Nexus Droid"
                )
            )

            dividerLine

            // Hardware Keys: Power / Vol+ / Vol- / Rotate
            dockIconButton("power", help: localization.tr("电源 / 锁屏", "Power")) {
                send(.power)
            }
            dockIconButton("speaker.wave.3.fill", help: localization.tr("音量 +", "Volume Up")) {
                send(.volumeUp)
            }
            dockIconButton("speaker.wave.1.fill", help: localization.tr("音量 -", "Volume Down")) {
                send(.volumeDown)
            }
            dockIconButton("rotate.right", help: localization.tr("横竖屏旋转", "Rotate")) {
                send(.rotate)
            }

            dividerLine

            // Capture & Shortcuts: Screenshot / ScreenRecord / Paste UTF-8 / Copy / Quick CJK Input
            dockIconButton("camera.fill", help: localization.tr("截屏保存到桌面", "Screenshot to Desktop")) {
                if let inst = instance { Task { await viewModel.captureScreenshot(for: inst) } }
            }
            dockIconButton(
                isRecording ? "stop.circle.fill" : "record.circle",
                tint: isRecording ? NexusTokens.dangerForeground(for: colorScheme) : nil,
                highlighted: isRecording,
                help: isRecording
                    ? localization.tr("停止录屏并保存 MP4", "Stop Recording & Save MP4")
                    : localization.tr("开始录屏 (MP4)", "Start Screen Recording")
            ) {
                if let inst = instance { Task { await viewModel.toggleScreenRecording(for: inst) } }
            }

            dockIconButton(
                "doc.on.clipboard.fill",
                tint: NexusTokens.onBrandForeground(for: colorScheme),
                isPrimary: true,
                help: localization.tr("⌘V 粘贴 Mac 剪贴板（支持中文 UTF-8）到当前焦点", "⌘V Paste Mac Clipboard (UTF-8) into focused field")
            ) {
                if let inst = instance { Task { await viewModel.pasteFromMacClipboard(for: inst) } }
            }

            dockIconButton("doc.on.doc", help: localization.tr("⌘C 复制安卓选中文本到 Mac", "⌘C Copy from Android to Mac")) {
                if let inst = instance { Task { await viewModel.copyFromAndroidToMac(for: inst) } }
            }

            dockIconButton("keyboard", help: localization.tr("宿主机中文/UTF-8 键盘快输 & 快捷操作", "Host UTF-8 Keyboard & Shortcuts Popover")) {
                onToggleQuickInput()
            }

            dividerLine

            // Android Navigation Bar: Back / Home / Recents
            dockIconButton("chevron.left", help: localization.tr("返回 (Back)", "Back")) {
                send(.back)
            }
            dockIconButton("circle", help: localization.tr("主页 (Home)", "Home")) {
                send(.home)
            }
            dockIconButton("square", help: localization.tr("多任务 (Recents)", "Recents")) {
                send(.recents)
            }

            Spacer(minLength: 2)

            // Accessibility Quick Fix Badge if Cmd+C/V tap isn't trusted yet
            if !viewModel.macShortcutBridgeEnabled {
                dockIconButton(
                    "command.square.fill",
                    tint: NexusTokens.warningForeground(for: colorScheme),
                    highlighted: true,
                    help: localization.tr("点击授予辅助功能权限，以在模拟器内直接使用 Cmd+C/V/X/A/Z", "Grant Accessibility permission for direct Cmd+C/V/X/A/Z inside Emulator")
                ) {
                    viewModel.setMacShortcutBridge(enabled: true, promptForAccessibility: true)
                    MacShortcutBridge.openAccessibilitySettings()
                }
            }

            // More Actions Menu (GPS / APK / Snapshot / ADB / Restart / Hide Dock)
            Menu {
                if let inst = instance {
                    Menu(localization.tr("虚拟 GPS 定位", "Virtual GPS")) {
                        ForEach([CityGPSPreset.seoul, .bristol, .austin, .tokyo, .singapore, .london, .newYork]) { city in
                            Button(city.displayName) {
                                Task { await viewModel.setGPS(for: inst, city: city) }
                            }
                        }
                    }
                    Button(localization.tr("安装 APK / XAPK…", "Install APK / XAPK…")) {
                        pickAndInstallAPK(for: inst)
                    }
                    Button(localization.tr("快速保存快照", "Quick Snapshot")) {
                        Task { await viewModel.quickSnapshot(for: inst) }
                    }
                    Button(localization.tr("打开 ADB 终端", "Open ADB Terminal")) {
                        viewModel.openADBTerminal(for: inst)
                    }
                    .disabled(inst.isProtected)
                    Divider()
                    Button(localization.tr("⌘A 全选", "⌘A Select All")) {
                        Task { await viewModel.selectAllOnAndroid(for: inst) }
                    }
                    Button(localization.tr("⌘X 剪切", "⌘X Cut")) {
                        Task { await viewModel.cutFromAndroidToMac(for: inst) }
                    }
                    Button(localization.tr("⌘Z 撤销", "⌘Z Undo")) {
                        Task { await viewModel.undoOnAndroid(for: inst) }
                    }
                    Divider()
                    Button(localization.tr("重启模拟器", "Restart Emulator")) {
                        Task { await viewModel.restartInstance(inst, coldBoot: false) }
                    }
                    Button(localization.tr("停止模拟器", "Stop Emulator"), role: .destructive) {
                        Task { await viewModel.stopInstance(inst) }
                    }
                    Divider()
                }
                Button(localization.tr("隐藏贴边伴随工具条", "Hide Floating Dock")) {
                    viewModel.setEmulatorCompanionDock(enabled: false)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 42, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                    )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .focusEffectDisabled()
            .fixedSize()
            .help(localization.tr("更多设备操作 (GPS / APK / 快照 / ADB)", "More actions (GPS / APK / Snapshots / ADB)"))
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .frame(width: EmulatorCompanionDockManager.dockWidth)
        .frame(maxHeight: .infinity)
        .background {
            if reduceTransparency {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor))
            } else {
                ZStack {
                    VisualEffectBackground(material: .hudWindow, blendingMode: .behindWindow, state: .active, cornerRadius: 12)
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(colorScheme == .dark ? Color(red: 0.10, green: 0.13, blue: 0.18).opacity(0.76) : Color.white.opacity(0.84))
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(NexusTokens.subtleStroke(for: colorScheme), lineWidth: 1)
        )
    }

    private var dividerLine: some View {
        Rectangle()
            .fill(NexusTokens.subtleStroke(for: colorScheme))
            .frame(width: 30, height: 0.75)
            .padding(.vertical, 1)
    }

    private func send(_ action: DeviceHardwareAction) {
        guard let inst = instance else { return }
        Task { await viewModel.sendHardwareAction(for: inst, action: action) }
    }

    private func dockIconButton(
        _ systemImage: String,
        tint: Color? = nil,
        highlighted: Bool = false,
        isPrimary: Bool = false,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(tint ?? .primary)
                .frame(width: 42, height: 30)
                .background {
                    if isPrimary {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(NexusTokens.primaryButtonGradient(for: colorScheme))
                    } else if highlighted {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill((tint ?? NexusTokens.brandPrimary).opacity(colorScheme == .dark ? 0.24 : 0.16))
                    } else {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.045))
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(NexusInteractiveButtonStyle(pressedScale: 0.94))
        .focusEffectDisabled()
        .help(help)
    }

    private func pickAndInstallAPK(for inst: AVDInstance) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "apk") ?? .data,
            UTType(filenameExtension: "xapk") ?? .data,
            UTType(filenameExtension: "apkm") ?? .data
        ]
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            Task { await viewModel.installAPKs(for: inst, urls: panel.urls) }
        }
    }
}

// MARK: - Quick CJK Keyboard & Shortcut Popover beside Emulator

private struct EmulatorQuickInputPopoverView: View {
    @Environment(\.colorScheme) private var colorScheme

    let avdName: String
    @Bindable var viewModel: DroidViewModel
    let localization: LocalizationStore
    let onClose: () -> Void

    @State private var draftText: String = ""

    private var instance: AVDInstance? {
        viewModel.instances.first(where: { $0.name == avdName })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "keyboard.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(NexusTokens.accentForeground(for: colorScheme))
                Text(localization.tr("快输到 \(avdName)", "Type into \(avdName)"))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }

            HStack(spacing: 6) {
                TextField(
                    localization.tr("输入中文/英文后按回车发送…", "Type UTF-8 / English & press Enter…"),
                    text: $draftText
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .onSubmit { sendText() }

                NexusActionButton(localization.tr("发送", "Send"), systemImage: "paperplane.fill", variant: .primary, size: .compact) {
                    sendText()
                }
                .disabled(draftText.isEmpty)
            }

            // Shortcut row: ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z
            HStack(spacing: 4) {
                shortcutChip("⌘C") { if let i = instance { Task { await viewModel.copyFromAndroidToMac(for: i) } } }
                shortcutChip("⌘V") { if let i = instance { Task { await viewModel.pasteFromMacClipboard(for: i) } } }
                shortcutChip("⌘X") { if let i = instance { Task { await viewModel.cutFromAndroidToMac(for: i) } } }
                shortcutChip("⌘A") { if let i = instance { Task { await viewModel.selectAllOnAndroid(for: i) } } }
                shortcutChip("⌘Z") { if let i = instance { Task { await viewModel.undoOnAndroid(for: i) } } }
            }

            // Navigation keys row
            HStack(spacing: 4) {
                shortcutChip(localization.tr("回车", "↵")) { sendKey(.enter) }
                shortcutChip(localization.tr("退格", "⌫")) { sendKey(.backspace) }
                shortcutChip("Tab") { sendKey(.tab) }
                shortcutChip("Esc") { sendKey(.escape) }
                shortcutChip("↑") { sendKey(.dpadUp) }
                shortcutChip("↓") { sendKey(.dpadDown) }
                shortcutChip("←") { sendKey(.dpadLeft) }
                shortcutChip("→") { sendKey(.dpadRight) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(NexusTokens.cardSurface(for: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(NexusTokens.subtleStroke(for: colorScheme), lineWidth: 1)
        )
    }

    private func sendText() {
        guard let inst = instance, !draftText.isEmpty else { return }
        let payload = draftText
        draftText = ""
        Task { await viewModel.inputHostText(for: inst, text: payload) }
    }

    private func sendKey(_ action: DeviceHardwareAction) {
        guard let inst = instance else { return }
        Task { await viewModel.sendHardwareAction(for: inst, action: action) }
    }

    private func shortcutChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06))
                )
        }
        .buttonStyle(NexusInteractiveButtonStyle(pressedScale: 0.95))
        .focusEffectDisabled()
    }
}
