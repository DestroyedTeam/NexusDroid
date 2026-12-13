import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct WindowTilingOptions: Sendable, Equatable {
    public var columns: Int?
    public var padding: CGFloat
    public var displayFrame: CGRect?

    public init(columns: Int? = nil, padding: CGFloat = 12, displayFrame: CGRect? = nil) {
        self.columns = columns
        self.padding = padding
        self.displayFrame = displayFrame
    }
}

public struct WindowTilingResult: Codable, Equatable, Sendable {
    public let tiledCount: Int
    public let accessibilityGranted: Bool
    public let warning: String?

    public init(tiledCount: Int, accessibilityGranted: Bool, warning: String? = nil) {
        self.tiledCount = tiledCount
        self.accessibilityGranted = accessibilityGranted
        self.warning = warning
    }
}

public final class WindowTiler: @unchecked Sendable {
    public init() {}

    public func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    public func tileRunningEmulatorsWithReport(options: WindowTilingOptions = WindowTilingOptions()) -> WindowTilingResult {
        let trusted = isAccessibilityTrusted()
        let windows = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []).filter { info in
            let owner = ((info[kCGWindowOwnerName as String] as? String) ?? "").lowercased()
            let name = ((info[kCGWindowName as String] as? String) ?? "").lowercased()
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { return false }
            return owner.contains("android emulator") || owner.contains("qemu-system-aarch64") || name.contains("android emulator")
        }
        guard !windows.isEmpty else {
            return WindowTilingResult(tiledCount: 0, accessibilityGranted: trusted, warning: nil)
        }

        var seenPIDs = Set<Int32>()
        let uniquePIDs: [Int32] = windows.compactMap { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32, !seenPIDs.contains(pid) else { return nil }
            seenPIDs.insert(pid)
            return pid
        }
        guard !uniquePIDs.isEmpty else {
            return WindowTilingResult(tiledCount: 0, accessibilityGranted: trusted, warning: nil)
        }

        if !trusted {
            return WindowTilingResult(
                tiledCount: 0,
                accessibilityGranted: false,
                warning: "macOS Accessibility permission is required to move Android Emulator windows. Enable Nexus Droid in System Settings → Privacy & Security → Accessibility."
            )
        }

        let frame = options.displayFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let screenHeight = NSScreen.main?.frame.height ?? frame.maxY
        let count = uniquePIDs.count
        let columns = max(1, min(count, options.columns ?? Int(ceil(sqrt(Double(count))))))
        let rows = Int(ceil(Double(count) / Double(columns)))
        let width = (frame.width - CGFloat(columns + 1) * options.padding) / CGFloat(columns)
        let height = (frame.height - CGFloat(rows + 1) * options.padding) / CGFloat(rows)

        var errors: [String] = []
        var moved = 0
        for (index, pid) in uniquePIDs.enumerated() {
            let col = index % columns
            let row = index / columns
            let x = frame.minX + options.padding + CGFloat(col) * (width + options.padding)
            let cocoaTopY = frame.maxY - options.padding - CGFloat(row) * (height + options.padding)
            let topLeftY = max(25, screenHeight - cocoaTopY)
            if let err = moveProcessWindow(pid: pid, to: CGRect(x: x, y: topLeftY, width: width, height: height)) {
                errors.append(err)
            } else {
                moved += 1
            }
        }
        return WindowTilingResult(
            tiledCount: moved,
            accessibilityGranted: trusted,
            warning: errors.isEmpty ? nil : errors.joined(separator: "; ")
        )
    }

    @discardableResult
    public func tileRunningEmulators(options: WindowTilingOptions = WindowTilingOptions()) -> Int {
        tileRunningEmulatorsWithReport(options: options).tiledCount
    }

    @discardableResult
    public func tileAllRunningEmulatorWindows(options: WindowTilingOptions = WindowTilingOptions()) -> Int {
        tileRunningEmulators(options: options)
    }

    @discardableResult
    @MainActor
    public func tileNativeWindows(
        _ windows: [NSWindow],
        options: WindowTilingOptions = WindowTilingOptions()
    ) -> WindowTilingResult {
        var seen = Set<ObjectIdentifier>()
        let active = windows.filter { window in
            guard window.isVisible && !window.isMiniaturized else { return false }
            return seen.insert(ObjectIdentifier(window)).inserted
        }
        guard !active.isEmpty else {
            return WindowTilingResult(tiledCount: 0, accessibilityGranted: true, warning: nil)
        }

        let frame = options.displayFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let padding = options.padding.isFinite ? max(0, options.padding) : 12
        let count = active.count
        let requestedColumns = options.columns.map { max(1, $0) }
        let columns = max(1, min(count, requestedColumns ?? Int(ceil(sqrt(Double(count))))))
        let rows = max(1, Int(ceil(Double(count) / Double(columns))))
        let cellWidth = max(64, (frame.width - CGFloat(columns + 1) * padding) / CGFloat(columns))
        let cellHeight = max(64, (frame.height - CGFloat(rows + 1) * padding) / CGFloat(rows))

        for (index, window) in active.enumerated() {
            let col = index % columns
            let row = index / columns
            let cellX = frame.minX + padding + CGFloat(col) * (cellWidth + padding)
            let cellY = frame.maxY - padding - CGFloat(row + 1) * cellHeight - CGFloat(row) * padding
            let cellRect = CGRect(x: cellX, y: cellY, width: cellWidth, height: cellHeight)

            let ratio = window.contentAspectRatio
            let fittedRect: CGRect
            if ratio.width.isFinite, ratio.height.isFinite, ratio.width > 0, ratio.height > 0 {
                let scale = min(cellRect.width / ratio.width, cellRect.height / ratio.height)
                let fittedW = (ratio.width * scale).rounded()
                let fittedH = (ratio.height * scale).rounded()
                let fittedX = (cellRect.minX + (cellRect.width - fittedW) * 0.5).rounded()
                let fittedY = (cellRect.minY + (cellRect.height - fittedH) * 0.5).rounded()
                fittedRect = CGRect(x: fittedX, y: fittedY, width: max(1, fittedW), height: max(1, fittedH))
            } else if let delegate = window.delegate,
                      let proposed = delegate.windowWillResize?(window, to: cellRect.size),
                      proposed.width.isFinite, proposed.height.isFinite,
                      proposed.width > 0, proposed.height > 0 {
                // Honor delegate-computed aspect-locked size (e.g. MirroringWindowController chrome+phone geometry),
                // clamped proportionally into `cellRect` and centered (`R22-P2-01`).
                let clampScale = min(1.0, min(cellRect.width / proposed.width, cellRect.height / proposed.height))
                let fittedW = (proposed.width * clampScale).rounded()
                let fittedH = (proposed.height * clampScale).rounded()
                let fittedX = (cellRect.minX + (cellRect.width - fittedW) * 0.5).rounded()
                let fittedY = (cellRect.minY + (cellRect.height - fittedH) * 0.5).rounded()
                fittedRect = CGRect(x: fittedX, y: fittedY, width: max(1, fittedW), height: max(1, fittedH))
            } else if window.frame.width.isFinite, window.frame.height.isFinite,
                      window.frame.width > 0, window.frame.height > 0 {
                // Fallback to preserving the window's current frame aspect ratio inside `cellRect` (`R22-P2-01`).
                let currentSize = window.frame.size
                let scale = min(cellRect.width / currentSize.width, cellRect.height / currentSize.height)
                let fittedW = (currentSize.width * scale).rounded()
                let fittedH = (currentSize.height * scale).rounded()
                let fittedX = (cellRect.minX + (cellRect.width - fittedW) * 0.5).rounded()
                let fittedY = (cellRect.minY + (cellRect.height - fittedH) * 0.5).rounded()
                fittedRect = CGRect(x: fittedX, y: fittedY, width: max(1, fittedW), height: max(1, fittedH))
            } else {
                fittedRect = cellRect.integral
            }

            window.setFrame(fittedRect, display: true, animate: true)
            window.orderFront(nil)
        }

        return WindowTilingResult(
            tiledCount: active.count,
            accessibilityGranted: true,
            warning: nil
        )
    }

    private func moveProcessWindow(pid: Int32, to rect: CGRect) -> String? {
        let script = """
        tell application "System Events"
            set targetProcs to (every process whose unix id is \(pid))
            if (count of targetProcs) > 0 then
                set p to item 1 of targetProcs
                if (count of windows of p) > 0 then
                    set position of window 1 of p to {\(Int(rect.minX)), \(Int(rect.minY))}
                end if
            end if
        end tell
        """
        var errorDict: NSDictionary?
        _ = NSAppleScript(source: script)?.executeAndReturnError(&errorDict)
        if let err = errorDict?[NSAppleScript.errorMessage] as? String {
            return err
        }
        return nil
    }
}
