import AppKit
import NexusDroidCore

/// Manages the lifecycle, focus routing, cascading geometry, and live preferences of all
/// native Apple `iPhone Mirroring`-style `MirroringNSWindow` instances (`UX-07` Phase 2).
@MainActor
final class MirroringWindowManager {
    struct Actions {
        let onStopInstance: @MainActor (String) -> Void
        let onInstallAPK: @MainActor (String, [URL]) -> Void
        let onPushFiles: @MainActor (String, [URL], Bool) -> Void // (avdName, urls, deleteSourceTempFiles)
        let onTakeScreenshot: @MainActor (String, Bool) -> Void // (avdName, copyToClipboard)
        let onToggleRecording: @MainActor (String) -> Void
        let isRecordingProvider: @MainActor (String) -> Bool
        let onQuickSnapshot: @MainActor (String) -> Void
        let onSwitchToClassicQt: @MainActor (String) -> Void
        let onToggleRightQuickRail: @MainActor (Bool) -> Void
        let onWindowHidden: @MainActor (String) -> Void
        let onToast: @MainActor (String, Bool) -> Void // (message, isWarning)

        init(
            onStopInstance: @escaping @MainActor (String) -> Void,
            onInstallAPK: @escaping @MainActor (String, [URL]) -> Void,
            onPushFiles: @escaping @MainActor (String, [URL], Bool) -> Void,
            onTakeScreenshot: @escaping @MainActor (String, Bool) -> Void,
            onToggleRecording: @escaping @MainActor (String) -> Void,
            isRecordingProvider: @escaping @MainActor (String) -> Bool,
            onQuickSnapshot: @escaping @MainActor (String) -> Void,
            onSwitchToClassicQt: @escaping @MainActor (String) -> Void,
            onToggleRightQuickRail: @escaping @MainActor (Bool) -> Void,
            onWindowHidden: @escaping @MainActor (String) -> Void,
            onToast: @escaping @MainActor (String, Bool) -> Void
        ) {
            self.onStopInstance = onStopInstance
            self.onInstallAPK = onInstallAPK
            self.onPushFiles = onPushFiles
            self.onTakeScreenshot = onTakeScreenshot
            self.onToggleRecording = onToggleRecording
            self.isRecordingProvider = isRecordingProvider
            self.onQuickSnapshot = onQuickSnapshot
            self.onSwitchToClassicQt = onSwitchToClassicQt
            self.onToggleRightQuickRail = onToggleRightQuickRail
            self.onWindowHidden = onWindowHidden
            self.onToast = onToast
        }
    }

    private let service: NexusDroidService
    private let preferencesProvider: @MainActor () -> MirroringPreferences
    private let actions: Actions

    private var controllersByAVD: [String: MirroringWindowController] = [:]
    private var orderedAVDNames: [String] = []
    private nonisolated(unsafe) var keyWindowObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var resignKeyWindowObserver: (any NSObjectProtocol)?

    private(set) var activeAVDName: String?
    var onFocusStateChanged: (@MainActor (Bool) -> Void)?

    func window(for avdName: String) -> NSWindow? {
        controllersByAVD[avdName]?.window
    }

    init(
        service: NexusDroidService,
        preferencesProvider: @escaping @MainActor () -> MirroringPreferences,
        actions: Actions
    ) {
        self.service = service
        self.preferencesProvider = preferencesProvider
        self.actions = actions

        self.keyWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let window = NSApp.keyWindow {
                    self.handleAnyWindowDidBecomeKey(window)
                } else {
                    self.recomputeActiveWindow(clearingIfNoKeyMirror: false)
                }
            }
        }

        self.resignKeyWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.notifyFocusStateChanged()
            }
        }
    }

    deinit {
        if let observer = keyWindowObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = resignKeyWindowObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func notifyFocusStateChanged() {
        onFocusStateChanged?(hasFocusedMirroringWindow)
    }

    // MARK: - Queries

    /// Set of AVD names whose native mirroring windows are currently visible or booting.
    var openAVDNames: Set<String> {
        Set(
            controllersByAVD.values
                .filter { $0.isWindowVisible || $0.isBooting }
                .map(\.avdName)
        )
    }

    /// True when a managed `MirroringNSWindow` or one of its child popovers/sheets is currently key.
    var hasFocusedMirroringWindow: Bool {
        guard let mirror = managedMirroringWindow(for: NSApp.keyWindow) else {
            return false
        }
        return mirror.isVisible && !mirror.isMiniaturized
    }

    /// All currently visible native mirroring `NSWindow` instances in deterministic creation order (for `WindowTiler`).
    var visibleWindows: [NSWindow] {
        orderedAVDNames.compactMap { name -> NSWindow? in
            guard let controller = controllersByAVD[name],
                  controller.isWindowVisible,
                  let window = controller.window else {
                return nil
            }
            return window
        }
    }

    func hasWindow(for avdName: String) -> Bool {
        guard let controller = controllersByAVD[avdName] else { return false }
        return controller.isWindowVisible || controller.isBooting
    }

    // MARK: - Window Lifecycle

    func openWindow(
        for avdName: String,
        displayName: String,
        isProtected: Bool,
        startInBootingMode: Bool
    ) {
        let controller = ensureController(
            for: avdName,
            displayName: displayName,
            isProtected: isProtected
        )
        controller.showAndPresent(
            displayName: displayName,
            isProtected: isProtected,
            startInBootingMode: startInBootingMode
        )
        recomputeActiveWindow(clearingIfNoKeyMirror: false)
    }

    func attachAndStartStreaming(
        for avdName: String,
        displayName: String,
        isProtected: Bool
    ) async {
        let controller = ensureController(
            for: avdName,
            displayName: displayName,
            isProtected: isProtected
        )
        if !controller.isWindowVisible {
            controller.showAndPresent(
                displayName: displayName,
                isProtected: isProtected,
                startInBootingMode: true
            )
            recomputeActiveWindow(clearingIfNoKeyMirror: false)
        }
        await controller.attachAndStartStreaming(
            displayName: displayName,
            isProtected: isProtected
        )
    }

    func updateDisplayName(for avdName: String, displayName: String) {
        controllersByAVD[avdName]?.updateDisplayName(displayName)
    }

    func updateProtection(for avdName: String, isProtected: Bool) {
        controllersByAVD[avdName]?.updateProtection(isProtected)
    }

    func updatePreferences(_ preferences: MirroringPreferences) {
        for controller in controllersByAVD.values {
            controller.applyPreferences(preferences)
        }
    }

    func closeWindow(for avdName: String) {
        guard let controller = controllersByAVD.removeValue(forKey: avdName) else { return }
        orderedAVDNames.removeAll { $0 == avdName }
        controller.forceTeardownAndClose(forTermination: false)
        recomputeActiveWindow(clearingIfNoKeyMirror: activeAVDName == avdName)
    }

    func closeAllWindows(forTermination: Bool = false) {
        let allControllers = Array(controllersByAVD.values)
        controllersByAVD.removeAll()
        orderedAVDNames.removeAll()
        for controller in allControllers {
            controller.forceTeardownAndClose(forTermination: forTermination)
        }
        activeAVDName = nil
        service.setActiveMirroringAVDName(nil)
    }

    func sendHardwareActionToActiveWindow(_ action: DeviceHardwareAction) {
        if let activeAVDName,
           let controller = controllersByAVD[activeAVDName],
           controller.isWindowVisible {
            controller.sendHardwareAction(action)
            return
        }
        if let keyMirror = managedMirroringWindow(for: NSApp.keyWindow),
           let controller = controllersByAVD[keyMirror.avdName],
           controller.isWindowVisible {
            controller.sendHardwareAction(action)
        }
    }

    func bringAllToFront() {
        let windows = visibleWindows
        guard !windows.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        for window in windows {
            window.orderFront(nil)
        }
        if let activeAVDName,
           let activeWindow = controllersByAVD[activeAVDName]?.window,
           activeWindow.isVisible {
            activeWindow.makeKeyAndOrderFront(nil)
        } else {
            windows.last?.makeKeyAndOrderFront(nil)
        }
        recomputeActiveWindow(clearingIfNoKeyMirror: false)
    }

    // MARK: - Internal Helpers

    private func ensureController(
        for avdName: String,
        displayName: String,
        isProtected: Bool
    ) -> MirroringWindowController {
        if let existing = controllersByAVD[avdName] {
            existing.updateDisplayName(displayName)
            existing.updateProtection(isProtected)
            return existing
        }

        let initialOrigin = nextCascadedOrigin()
        let controller = MirroringWindowController(
            avdName: avdName,
            displayName: displayName,
            isProtected: isProtected,
            service: service,
            preferencesProvider: preferencesProvider,
            actions: actions,
            initialOrigin: initialOrigin
        )

        controller.onWindowDidBecomeKey = { [weak self] name in
            self?.handleWindowDidBecomeKey(name)
        }
        controller.onWindowDidResignKey = { [weak self] _ in
            self?.handleWindowDidResignKey()
        }
        controller.onWindowDidHide = { [weak self] name in
            self?.handleWindowHiddenOrMiniaturized(name)
        }
        controller.onWindowDidMiniaturize = { [weak self] name in
            self?.handleWindowHiddenOrMiniaturized(name)
        }
        controller.onWindowDidClose = { [weak self] name in
            guard let self else { return }
            self.controllersByAVD.removeValue(forKey: name)
            self.orderedAVDNames.removeAll { $0 == name }
            self.recomputeActiveWindow(clearingIfNoKeyMirror: self.activeAVDName == name)
        }

        controllersByAVD[avdName] = controller
        orderedAVDNames.append(avdName)
        return controller
    }

    /// Resolves a managed `MirroringNSWindow` directly or through its `parent` / `sheetParent` chain
    /// (so child `⋯` `NSPopover` windows and `NSOpenPanel` sheets preserve the parent mirror's focus).
    private func managedMirroringWindow(for window: NSWindow?) -> MirroringNSWindow? {
        var current = window
        var depth = 0
        while let candidate = current, depth < 6 {
            if let mirror = candidate as? MirroringNSWindow,
               let controller = controllersByAVD[mirror.avdName],
               controller.window === mirror {
                return mirror
            }
            current = candidate.parent ?? candidate.sheetParent
            depth += 1
        }
        return nil
    }

    private func handleAnyWindowDidBecomeKey(_ window: NSWindow) {
        if let mirror = managedMirroringWindow(for: window),
           mirror.isVisible,
           !mirror.isMiniaturized {
            activeAVDName = mirror.avdName
            service.setActiveMirroringAVDName(mirror.avdName)
        } else {
            // Focus moved to another in-app window (e.g. Control Center / Settings) -> clear active mirror target.
            activeAVDName = nil
            service.setActiveMirroringAVDName(nil)
        }
        notifyFocusStateChanged()
    }

    private func handleWindowDidBecomeKey(_ avdName: String) {
        guard let controller = controllersByAVD[avdName],
              controller.isWindowVisible,
              let window = controller.window,
              !window.isMiniaturized else {
            recomputeActiveWindow(clearingIfNoKeyMirror: false)
            return
        }
        activeAVDName = avdName
        service.setActiveMirroringAVDName(avdName)
        notifyFocusStateChanged()
    }

    /// Preserves `activeAVDName` when `NSApp.keyWindow == nil` (`!NSApp.isActive`, e.g., when
    /// NemessixPaste activates to target this app over `interop.sock`), while clearing immediately
    /// if focus moved to another in-app window.
    private func handleWindowDidResignKey() {
        if let keyWindow = NSApp.keyWindow {
            handleAnyWindowDidBecomeKey(keyWindow)
        } else {
            notifyFocusStateChanged()
        }
        // When `NSApp.keyWindow == nil`, do NOT clear `activeAVDName` so NemessixPaste interop routing works.
    }

    private func handleWindowHiddenOrMiniaturized(_ avdName: String) {
        if activeAVDName == avdName {
            recomputeActiveWindow(clearingIfNoKeyMirror: true)
        } else {
            notifyFocusStateChanged()
        }
    }

    private func recomputeActiveWindow(clearingIfNoKeyMirror: Bool) {
        defer { notifyFocusStateChanged() }
        if let keyMirror = managedMirroringWindow(for: NSApp.keyWindow),
           keyMirror.isVisible,
           !keyMirror.isMiniaturized {
            activeAVDName = keyMirror.avdName
            service.setActiveMirroringAVDName(keyMirror.avdName)
            return
        }

        if clearingIfNoKeyMirror || NSApp.keyWindow != nil {
            activeAVDName = nil
            service.setActiveMirroringAVDName(nil)
            return
        }

        // App is deactivated (`NSApp.keyWindow == nil`): keep `activeAVDName` only if still visible & not miniaturized.
        if let current = activeAVDName,
           let controller = controllersByAVD[current],
           controller.isWindowVisible,
           let window = controller.window,
           !window.isMiniaturized {
            service.setActiveMirroringAVDName(current)
        } else {
            activeAVDName = nil
            service.setActiveMirroringAVDName(nil)
        }
    }

    private func nextCascadedOrigin() -> NSPoint {
        let screenVisible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let defaultSize = MirroringWindowController.defaultInitialWindowSize(
            showRightQuickRail: preferencesProvider().showRightQuickRail,
            visibleFrame: screenVisible
        )
        let visibleCount = visibleWindows.count
        let baseX = screenVisible.midX - defaultSize.width * 0.5
        let baseY = screenVisible.midY - defaultSize.height * 0.5
        let step = CGFloat(visibleCount % 6)
        let rawX = baseX + step * 36
        let rawY = baseY - step * 24
        let clampedX = min(max(rawX, screenVisible.minX + 16), screenVisible.maxX - defaultSize.width - 16)
        let clampedY = min(max(rawY, screenVisible.minY + 16), screenVisible.maxY - defaultSize.height - 16)
        return NSPoint(x: round(clampedX), y: round(clampedY))
    }
}
