import AppKit
import NexusDroidCore

/// Manages the lifecycle, focus routing, cascading geometry, and live preferences of all
/// native Apple `iPhone Mirroring`-style `MirroringNSWindow` instances (`UX-07` Phase 2).
@MainActor
final class MirroringWindowManager {
    struct Actions {
        let onStopInstance: @MainActor (String) -> Void
        let onInstallAPK: @MainActor (String, [URL]) -> Void
        let onPushFiles: @MainActor (String, [URL]) -> Void
        let onTakeScreenshot: @MainActor (String, Bool) -> Void // (avdName, copyToClipboard)
        let onToggleRecording: @MainActor (String) -> Void
        let onQuickSnapshot: @MainActor (String) -> Void
        let onSwitchToClassicQt: @MainActor (String) -> Void
        let onToast: @MainActor (String, Bool) -> Void // (message, isWarning)

        init(
            onStopInstance: @escaping @MainActor (String) -> Void,
            onInstallAPK: @escaping @MainActor (String, [URL]) -> Void,
            onPushFiles: @escaping @MainActor (String, [URL]) -> Void,
            onTakeScreenshot: @escaping @MainActor (String, Bool) -> Void,
            onToggleRecording: @escaping @MainActor (String) -> Void,
            onQuickSnapshot: @escaping @MainActor (String) -> Void,
            onSwitchToClassicQt: @escaping @MainActor (String) -> Void,
            onToast: @escaping @MainActor (String, Bool) -> Void
        ) {
            self.onStopInstance = onStopInstance
            self.onInstallAPK = onInstallAPK
            self.onPushFiles = onPushFiles
            self.onTakeScreenshot = onTakeScreenshot
            self.onToggleRecording = onToggleRecording
            self.onQuickSnapshot = onQuickSnapshot
            self.onSwitchToClassicQt = onSwitchToClassicQt
            self.onToast = onToast
        }
    }

    private let service: NexusDroidService
    private let preferencesProvider: @MainActor () -> MirroringPreferences
    private let actions: Actions

    private var controllersByAVD: [String: MirroringWindowController] = [:]
    private var orderedAVDNames: [String] = []

    private(set) var activeAVDName: String?

    init(
        service: NexusDroidService,
        preferencesProvider: @escaping @MainActor () -> MirroringPreferences,
        actions: Actions
    ) {
        self.service = service
        self.preferencesProvider = preferencesProvider
        self.actions = actions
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
        recomputeActiveWindow()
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
            recomputeActiveWindow()
        }
        await controller.attachAndStartStreaming(
            displayName: displayName,
            isProtected: isProtected
        )
    }

    func updateDisplayName(for avdName: String, displayName: String) {
        controllersByAVD[avdName]?.updateDisplayName(displayName)
    }

    func updatePreferences(_ preferences: MirroringPreferences) {
        for controller in controllersByAVD.values {
            controller.applyPreferences(preferences)
        }
    }

    func closeWindow(for avdName: String) {
        guard let controller = controllersByAVD.removeValue(forKey: avdName) else { return }
        orderedAVDNames.removeAll { $0 == avdName }
        controller.forceTeardownAndClose()
        recomputeActiveWindow()
    }

    func closeAllWindows() {
        let allControllers = Array(controllersByAVD.values)
        controllersByAVD.removeAll()
        orderedAVDNames.removeAll()
        for controller in allControllers {
            controller.forceTeardownAndClose()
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
        if let keyMirror = NSApp.keyWindow as? MirroringNSWindow,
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
        recomputeActiveWindow()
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
            self?.recomputeActiveWindow()
        }
        controller.onWindowDidHide = { [weak self] _ in
            self?.recomputeActiveWindow()
        }
        controller.onWindowDidClose = { [weak self] name in
            guard let self else { return }
            self.controllersByAVD.removeValue(forKey: name)
            self.orderedAVDNames.removeAll { $0 == name }
            self.recomputeActiveWindow()
        }

        controllersByAVD[avdName] = controller
        orderedAVDNames.append(avdName)
        return controller
    }

    private func handleWindowDidBecomeKey(_ avdName: String) {
        guard let controller = controllersByAVD[avdName], controller.isWindowVisible else {
            recomputeActiveWindow()
            return
        }
        activeAVDName = avdName
        service.setActiveMirroringAVDName(avdName)
    }

    /// Keeps `activeAVDName` and `service.setActiveMirroringAVDName(...)` populated ONLY while a
    /// visible `MirroringNSWindow` is `NSApp.keyWindow`, clearing to `nil` when focus moves to
    /// Control Center or when all mirroring windows resign/hide/close.
    private func recomputeActiveWindow() {
        if let keyMirror = NSApp.keyWindow as? MirroringNSWindow,
           keyMirror.isVisible,
           let controller = controllersByAVD[keyMirror.avdName],
           controller.window === keyMirror {
            activeAVDName = keyMirror.avdName
            service.setActiveMirroringAVDName(keyMirror.avdName)
        } else {
            activeAVDName = nil
            service.setActiveMirroringAVDName(nil)
        }
    }

    private func nextCascadedOrigin() -> NSPoint {
        let defaultSize = NSSize(width: 360, height: 800)
        let screenVisible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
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
