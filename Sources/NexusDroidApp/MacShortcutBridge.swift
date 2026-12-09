import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import NexusDroidCore

/// Intercepts standard macOS editing shortcuts (`Cmd+C/V/X/A/Z`) ONLY when an Android Emulator
/// (`qemu-system-*`) managed by Nexus Droid is the frontmost macOS application, forwarding them
/// cleanly to our UTF-8 / ADB shortcut bridge.
///
/// Safety guarantees:
/// - Opt-in only (`isEnabled` defaults to `false`).
/// - Checks `AXIsProcessTrusted()` before installing `CGEventTap`; never crashes or blocks if TCC
///   permission is missing — instead reports a non-blocking hint and falls back to Menu Bar / Right Rail.
/// - NEVER intercepts system/window shortcuts (`Cmd+Q`, `Cmd+W`, `Cmd+Tab`, `Cmd+Space`, `Cmd+M`, etc.).
/// - Only intercepts exact `Cmd` (no `Shift` / `Control` / `Option`) + `C/V/X/A/Z`.
@MainActor
final class MacShortcutBridge {
    enum Shortcut: Sendable, Equatable {
        case copy
        case paste
        case cut
        case selectAll
        case undo

        var action: DeviceHardwareAction {
            switch self {
            case .copy: return .copy
            case .paste: return .paste
            case .cut: return .cut
            case .selectAll: return .selectAll
            case .undo: return .undo
            }
        }
    }

    /// Invoked on the main actor when a supported shortcut is intercepted for a frontmost managed AVD.
    var onShortcut: (@MainActor (String, Shortcut) -> Void)?

    private(set) var isEnabled: Bool = false
    private(set) var accessibilityWarning: String? = nil

    private nonisolated(unsafe) var eventTap: CFMachPort? = nil
    private nonisolated(unsafe) var runLoopSource: CFRunLoopSource? = nil

    /// Map of running managed emulator QEMU PID -> AVD name.
    private var runningEmulatorPIDToAVD: [pid_t: String] = [:]

    /// Fallback active AVD name if a frontmost `qemu-system-*` process matches the only running managed AVD.
    private var fallbackSingleRunningAVD: String? = nil

    // macOS US-ANSI virtual keycodes (HIToolbox Events.h)
    private static let keyCodeA: Int64 = 0
    private static let keyCodeZ: Int64 = 6
    private static let keyCodeX: Int64 = 7
    private static let keyCodeC: Int64 = 8
    private static let keyCodeV: Int64 = 9

    deinit {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
        }
    }

    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Keeps the PID -> AVD mapping synchronized with live ViewModel polling.
    func updateRunningEmulators(pidToAVD: [pid_t: String], runningManagedAVDs: [String]) {
        self.runningEmulatorPIDToAVD = pidToAVD
        self.fallbackSingleRunningAVD = runningManagedAVDs.count == 1 ? runningManagedAVDs.first : nil
    }

    /// Attempts to start the `CGEventTap`. Returns `true` if active, or `false` with `accessibilityWarning` populated.
    @discardableResult
    func start(promptForAccessibility: Bool = false) -> Bool {
        if isEnabled, eventTap != nil {
            accessibilityWarning = nil
            return true
        }

        guard Self.isAccessibilityTrusted(prompt: promptForAccessibility) else {
            isEnabled = false
            accessibilityWarning = L10n.tr(
                "尚未授予 macOS 辅助功能权限：请在「系统设置 → 隐私与安全性 → 辅助功能」中启用 Nexus Droid；授权前仍可使用右侧控制栏按钮或菜单栏快捷键（⌘⇧C / ⌘⇧V）。",
                "macOS Accessibility permission is not granted yet. Enable Nexus Droid in System Settings → Privacy & Security → Accessibility. Meanwhile, Right Rail buttons and Menu Bar shortcuts (⌘⇧C / ⌘⇧V) remain fully usable."
            )
            return false
        }

        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: macShortcutBridgeEventCallback,
            userInfo: userInfo
        ) else {
            isEnabled = false
            accessibilityWarning = L10n.tr(
                "无法创建快捷键监听（CGEventTap）。请检查系统辅助功能权限并重试，或直接使用右侧控制栏按钮。",
                "Could not initialize CGEventTap. Verify Accessibility permission or use the Right Rail buttons directly."
            )
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        self.isEnabled = true
        self.accessibilityWarning = nil
        return true
    }

    func stop() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        isEnabled = false
    }

    /// Returns `true` to consume (swallow) the event, or `false` to pass it through untouched.
    fileprivate func handleTapKeyEvent(
        type: CGEventType,
        flags: CGEventFlags,
        keyCode: Int64
    ) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap, isEnabled {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }

        guard isEnabled, type == .keyDown else {
            return false
        }

        // Only match pure Command (no Shift, Control, or Option modifiers) so system/app
        // chord shortcuts like Cmd+Shift+V or Cmd+Opt+C are never altered.
        let relevantModifiers: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate]
        let activeModifiers = flags.intersection(relevantModifiers)
        guard activeModifiers == .maskCommand else {
            return false
        }

        let shortcut: Shortcut
        switch keyCode {
        case Self.keyCodeC: shortcut = .copy
        case Self.keyCodeV: shortcut = .paste
        case Self.keyCodeX: shortcut = .cut
        case Self.keyCodeA: shortcut = .selectAll
        case Self.keyCodeZ: shortcut = .undo
        default:
            // Never intercept Cmd+Q, Cmd+W, Cmd+Tab, Cmd+Space, etc.
            return false
        }

        guard let avdName = frontmostManagedEmulatorAVD() else {
            return false
        }

        if let handler = onShortcut {
            Task { @MainActor in
                handler(avdName, shortcut)
            }
        }
        return true
    }

    private func frontmostManagedEmulatorAVD() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier

        // 1. Direct PID match against running managed AVD telemetry
        if let exactAVD = runningEmulatorPIDToAVD[pid] {
            return exactAVD
        }

        // 2. Fallback: inspect the exact frontmost window title owned by this PID (`Android Emulator - <avdName>:<port>`)
        //    so multi-AVD routing NEVER sends a shortcut to the wrong emulator even before the next poll tick!
        if let avdFromTitle = Self.resolveAVDNameFromWindowTitle(forPID: pid),
           runningEmulatorPIDToAVD.values.contains(avdFromTitle) || fallbackSingleRunningAVD == avdFromTitle {
            return avdFromTitle
        }

        // 3. Single-instance fallback when exactly one managed qemu-system-* emulator is running
        let execName = app.executableURL?.lastPathComponent.lowercased() ?? ""
        let localized = app.localizedName?.lowercased() ?? ""
        let isQEMU = execName.contains("qemu-system") || localized.contains("qemu-system") || localized.contains("android emulator")
        if isQEMU, let single = fallbackSingleRunningAVD {
            return single
        }

        return nil
    }

    static func resolveAVDNameFromWindowTitle(forPID pid: pid_t) -> String? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32, ownerPID == pid,
                  let title = info[kCGWindowName as String] as? String,
                  title.hasPrefix("Android Emulator - ") else { continue }
            let rest = title.dropFirst("Android Emulator - ".count)
            if let colon = rest.lastIndex(of: ":") {
                return String(rest[..<colon])
            }
            return String(rest)
        }
        return nil
    }
}

/// C-compatible `CGEventTap` trampoline. Because the `CFRunLoopSource` is attached strictly to
/// `CFRunLoopGetMain()`, this callback executes on the main thread.
private func macShortcutBridgeEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let bridge = Unmanaged<MacShortcutBridge>.fromOpaque(userInfo).takeUnretainedValue()
    guard Thread.isMainThread else {
        return Unmanaged.passUnretained(event)
    }
    let flags = event.flags
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let consumed = MainActor.assumeIsolated {
        bridge.handleTapKeyEvent(type: type, flags: flags, keyCode: keyCode)
    }
    return consumed ? nil : Unmanaged.passUnretained(event)
}
