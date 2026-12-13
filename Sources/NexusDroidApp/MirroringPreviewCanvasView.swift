import AppKit
import AVFoundation
import Darwin
import NexusDroidCore
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Non-Interactive Translucent Pill Container (IME Composition Overlay)

private final class NonInteractiveEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Core Native AppKit Mirroring Surface (`UX-07` Phase 2)

/// Native Apple Silicon VideoToolbox preview & input surface backed by `AVSampleBufferDisplayLayer`
/// with a layered boot/FLAG_SECURE framebuffer image overlay, zero-TCC `NSResponder` edit shortcuts,
/// `NSTextInputClient` CJK/Emoji IME support, Option+Drag pinch-to-zoom, and native Drag & Drop.
/// Inherits from `NSControl` with `mouseDownCanMoveWindow == false` so WindowServer never hijacks
/// top-of-phone status-bar swipes (`R21-P1-04`).
@MainActor
final class MirroringVideoNSView: NSControl, @preconcurrency NSTextInputClient, NSUserInterfaceValidations {
    let displayLayer = AVSampleBufferDisplayLayer()
    let bootImageLayer = CALayer()

    weak var session: ScrcpySession?

    var onToast: ((String, Bool) -> Void)?
    var onInstallAPK: (([URL]) -> Void)?
    var onPushFiles: (([URL], Bool) -> Void)?
    var onDeviceDimensionsChanged: ((Int, Int) -> Void)?

    var isProtectedAVD: Bool = false
    var avdName: String = ""
    var serial: String = ""

    // Clipboard & IME echo suppression timestamps (`R21-P2-03`)
    private(set) var lastExplicitCopyAt: Date = .distantPast
    private(set) var lastIMEText: String?
    private(set) var lastIMETextAt: Date = .distantPast

    private let rootLayer = CALayer()
    private let dropHighlightLayer = CALayer()

    // Touch & dual-finger pinch state
    private var isPrimaryTouchActive = false
    private var isPinching = false
    private var lastPinchPoints: (AndroidDevicePoint, AndroidDevicePoint)?
    private var lastPrimaryPoint: AndroidDevicePoint?

    // Monotonic sequence for scrcpy SET_CLIPBOARD
    private var clipboardSequence: Int64 = 1

    // NSTextInputClient marked composition state
    private var markedTextStorage = NSMutableAttributedString()
    private var markedSelectedRange = NSRange(location: 0, length: 0)

    // Floating translucent Pinyin/IME composition pill at bottom-center
    private let compositionPill = NonInteractiveEffectView()
    private let compositionLabel = NSTextField(labelWithString: "")

    private static let pinchPointerA: Int64 = 1
    private static let pinchPointerB: Int64 = 2

    /// Modifier mask stripping `.capsLock`, `.numericPad`, and `.function` so Caps Lock never breaks shortcuts.
    private static let shortcutModifierMask: NSEvent.ModifierFlags = [.command, .shift, .option, .control]

    /// Virtual macOS keyCodes that represent pure non-text navigation/control/function keys when not composing.
    private static let directNavigationKeyCodes: Set<UInt16> = [
        36,   // Return
        76,   // Numpad Enter
        51,   // Backspace / Delete
        117,  // Forward Delete
        48,   // Tab
        53,   // Escape
        123,  // Left Arrow
        124,  // Right Arrow
        125,  // Down Arrow
        126,  // Up Arrow
        115,  // Home
        119,  // End
        116,  // Page Up
        121,  // Page Down
        0x7A, // F1
        0x78, // F2
        0x63, // F3
        0x76, // F4
        0x60, // F5
        0x61, // F6
        0x62, // F7
        0x64, // F8
        0x65, // F9
        0x6D, // F10
        0x67, // F11
        0x6F  // F12
    ]

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        // Configure root hosting layer BEFORE `wantsLayer = true` (AppKit layer-hosting contract)
        rootLayer.backgroundColor = NSColor.black.cgColor
        rootLayer.masksToBounds = true

        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor

        bootImageLayer.contentsGravity = .resizeAspect
        bootImageLayer.backgroundColor = NSColor.black.cgColor
        bootImageLayer.isHidden = true
        bootImageLayer.opacity = 0

        dropHighlightLayer.borderWidth = 3.0
        dropHighlightLayer.borderColor = NSColor.systemCyan.withAlphaComponent(0.88).cgColor
        dropHighlightLayer.backgroundColor = NSColor.systemCyan.withAlphaComponent(0.10).cgColor
        dropHighlightLayer.isHidden = true
        dropHighlightLayer.zPosition = 20

        rootLayer.addSublayer(displayLayer)
        rootLayer.addSublayer(bootImageLayer)
        rootLayer.addSublayer(dropHighlightLayer)

        layer = rootLayer
        wantsLayer = true

        setupCompositionPill()
        registerForDraggedTypes([.fileURL, .png, .tiff, .string])
        syncBackingScale()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        // Layer-hosted view; prevent default NSControl cell drawing.
    }

    private func setupCompositionPill() {
        compositionPill.material = .hudWindow
        compositionPill.blendingMode = .withinWindow
        compositionPill.state = .active
        compositionPill.wantsLayer = true
        compositionPill.layer?.cornerRadius = 10
        compositionPill.layer?.masksToBounds = true
        compositionPill.layer?.borderWidth = 1
        compositionPill.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        compositionPill.isHidden = true

        compositionLabel.font = .systemFont(ofSize: 13, weight: .medium)
        compositionLabel.textColor = .labelColor
        compositionLabel.lineBreakMode = .byTruncatingHead
        compositionLabel.maximumNumberOfLines = 1
        compositionLabel.alignment = .center

        compositionPill.addSubview(compositionLabel)
        addSubview(compositionPill)
    }

    private func syncBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        rootLayer.contentsScale = scale
        displayLayer.contentsScale = scale
        bootImageLayer.contentsScale = scale
        dropHighlightLayer.contentsScale = scale
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        cancelActiveTouches()
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncBackingScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingScale()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        bootImageLayer.frame = bounds
        dropHighlightLayer.frame = bounds.insetBy(dx: 2, dy: 2)
        dropHighlightLayer.cornerRadius = max(0, rootLayer.cornerRadius - 2)
        CATransaction.commit()
        layoutCompositionPill()
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        true
    }

    override func resignFirstResponder() -> Bool {
        cancelActiveTouches()
        return super.resignFirstResponder()
    }

    // MARK: - Surface Presentation Helpers

    func setCornerRadius(_ radius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.cornerRadius = radius
        dropHighlightLayer.cornerRadius = max(0, radius - 2)
        CATransaction.commit()
    }

    /// Overlays a boot gRPC screenshot or `FLAG_SECURE` fallback framebuffer frame cleanly.
    /// Passing `nil` hides `bootImageLayer` so the 60fps VideoToolbox `AVSampleBufferDisplayLayer` shines through.
    func setBootOrFallbackImage(_ image: NSImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let image, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            bootImageLayer.contents = cgImage
            bootImageLayer.isHidden = false
            bootImageLayer.opacity = 1.0
        } else {
            bootImageLayer.isHidden = true
            bootImageLayer.opacity = 0.0
            bootImageLayer.contents = nil
        }
        CATransaction.commit()
    }

    func nextClipboardSequence() -> Int64 {
        clipboardSequence &+= 1
        if clipboardSequence == 0 {
            clipboardSequence = 1
        }
        return clipboardSequence
    }

    /// Sends `.up` for any active primary or dual-finger pinch pointers to prevent stuck Android touches.
    func cancelActiveTouches() {
        if isPinching {
            if let (d1, d2) = lastPinchPoints {
                session?.sendControl(.injectTouch(
                    action: .up,
                    pointerId: Self.pinchPointerA,
                    position: d1,
                    pressure: 0.0,
                    actionButton: 0,
                    buttons: 0
                ))
                session?.sendControl(.injectTouch(
                    action: .up,
                    pointerId: Self.pinchPointerB,
                    position: d2,
                    pressure: 0.0,
                    actionButton: 0,
                    buttons: 0
                ))
            }
            isPinching = false
            lastPinchPoints = nil
        }

        if isPrimaryTouchActive {
            if let lastPt = lastPrimaryPoint {
                session?.sendControl(.injectTouch(
                    action: .up,
                    pointerId: ScrcpyControlMessage.pointerIDMouse,
                    position: lastPt,
                    pressure: 0.0,
                    actionButton: 1,
                    buttons: 0
                ))
            }
            isPrimaryTouchActive = false
            lastPrimaryPoint = nil
        }
    }

    // MARK: - Coordinate Mapping

    private func mapViewPoint(_ localPoint: NSPoint) -> AndroidDevicePoint? {
        guard let session else { return nil }
        let stats = session.videoDecoder.stats
        guard stats.width > 0, stats.height > 0 else { return nil }
        return MirroringCoordinateMapper.mapToDevice(
            viewPoint: localPoint,
            viewSize: bounds.size,
            isFlipped: isFlipped,
            deviceWidth: stats.width,
            deviceHeight: stats.height
        )
    }

    private func mapEventPoint(_ event: NSEvent) -> AndroidDevicePoint? {
        let localPoint = convert(event.locationInWindow, from: nil)
        return mapViewPoint(localPoint)
    }

    private func symmetricPinchDevicePoints(for localPoint: NSPoint) -> (AndroidDevicePoint, AndroidDevicePoint)? {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        var dx = localPoint.x - center.x
        var dy = localPoint.y - center.y
        if hypot(dx, dy) < 12 {
            dx = 24
            dy = 0
        }
        let p1 = NSPoint(x: center.x + dx, y: center.y + dy)
        let p2 = NSPoint(x: center.x - dx, y: center.y - dy)
        guard let d1 = mapViewPoint(p1), let d2 = mapViewPoint(p2) else { return nil }
        return (d1, d2)
    }

    private func liftPinchPointers(using pair: (AndroidDevicePoint, AndroidDevicePoint)? = nil) {
        guard isPinching else { return }
        if let (d1, d2) = pair ?? lastPinchPoints {
            session?.sendControl(.injectTouch(
                action: .up,
                pointerId: Self.pinchPointerA,
                position: d1,
                pressure: 0.0,
                actionButton: 0,
                buttons: 0
            ))
            session?.sendControl(.injectTouch(
                action: .up,
                pointerId: Self.pinchPointerB,
                position: d2,
                pressure: 0.0,
                actionButton: 0,
                buttons: 0
            ))
        }
        isPinching = false
        lastPinchPoints = nil
    }

    // MARK: - Touch, Scroll & Option+Drag Pinch-to-Zoom

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        if isPinching && !event.modifierFlags.contains(.option) {
            liftPinchPointers()
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard !isProtectedAVD else { return }

        let localPoint = convert(event.locationInWindow, from: nil)

        if event.modifierFlags.contains(.option) {
            if let (d1, d2) = symmetricPinchDevicePoints(for: localPoint) {
                isPinching = true
                isPrimaryTouchActive = false
                lastPinchPoints = (d1, d2)
                session?.sendControl(.injectTouch(
                    action: .down,
                    pointerId: Self.pinchPointerA,
                    position: d1,
                    pressure: 1.0,
                    actionButton: 0,
                    buttons: 0
                ))
                session?.sendControl(.injectTouch(
                    action: .down,
                    pointerId: Self.pinchPointerB,
                    position: d2,
                    pressure: 1.0,
                    actionButton: 0,
                    buttons: 0
                ))
            }
            return
        }

        guard let pt = mapViewPoint(localPoint) else { return }
        isPinching = false
        isPrimaryTouchActive = true
        lastPrimaryPoint = pt
        session?.sendControl(.injectTouch(
            action: .down,
            pointerId: ScrcpyControlMessage.pointerIDMouse,
            position: pt,
            pressure: 1.0,
            actionButton: 1,
            buttons: 1
        ))
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isProtectedAVD else { return }
        let localPoint = convert(event.locationInWindow, from: nil)

        if isPinching {
            if !event.modifierFlags.contains(.option) {
                // Releasing Option mid-drag: cleanly lift both pinch pointers and start single-finger drag
                let pair = symmetricPinchDevicePoints(for: localPoint) ?? lastPinchPoints
                liftPinchPointers(using: pair)
                if let pt = mapViewPoint(localPoint) {
                    isPrimaryTouchActive = true
                    lastPrimaryPoint = pt
                    session?.sendControl(.injectTouch(
                        action: .down,
                        pointerId: ScrcpyControlMessage.pointerIDMouse,
                        position: pt,
                        pressure: 1.0,
                        actionButton: 1,
                        buttons: 1
                    ))
                }
                return
            }

            if let (d1, d2) = symmetricPinchDevicePoints(for: localPoint) {
                lastPinchPoints = (d1, d2)
                session?.sendControl(.injectTouch(
                    action: .move,
                    pointerId: Self.pinchPointerA,
                    position: d1,
                    pressure: 1.0,
                    actionButton: 0,
                    buttons: 0
                ))
                session?.sendControl(.injectTouch(
                    action: .move,
                    pointerId: Self.pinchPointerB,
                    position: d2,
                    pressure: 1.0,
                    actionButton: 0,
                    buttons: 0
                ))
            }
            return
        }

        // Support pressing Option mid-drag by cleanly lifting primary touch and transitioning to pinch
        if event.modifierFlags.contains(.option), let (d1, d2) = symmetricPinchDevicePoints(for: localPoint) {
            if isPrimaryTouchActive, let lastPt = lastPrimaryPoint {
                session?.sendControl(.injectTouch(
                    action: .up,
                    pointerId: ScrcpyControlMessage.pointerIDMouse,
                    position: lastPt,
                    pressure: 0.0,
                    actionButton: 1,
                    buttons: 0
                ))
                isPrimaryTouchActive = false
                lastPrimaryPoint = nil
            }
            isPinching = true
            lastPinchPoints = (d1, d2)
            session?.sendControl(.injectTouch(
                action: .down,
                pointerId: Self.pinchPointerA,
                position: d1,
                pressure: 1.0,
                actionButton: 0,
                buttons: 0
            ))
            session?.sendControl(.injectTouch(
                action: .down,
                pointerId: Self.pinchPointerB,
                position: d2,
                pressure: 1.0,
                actionButton: 0,
                buttons: 0
            ))
            return
        }

        guard isPrimaryTouchActive, let pt = mapViewPoint(localPoint) else { return }
        lastPrimaryPoint = pt
        session?.sendControl(.injectTouch(
            action: .move,
            pointerId: ScrcpyControlMessage.pointerIDMouse,
            position: pt,
            pressure: 1.0,
            actionButton: 0,
            buttons: 1
        ))
    }

    override func mouseUp(with event: NSEvent) {
        if isProtectedAVD {
            cancelActiveTouches()
            return
        }

        let localPoint = convert(event.locationInWindow, from: nil)

        if isPinching {
            let pair = symmetricPinchDevicePoints(for: localPoint) ?? lastPinchPoints
            liftPinchPointers(using: pair)
            return
        }

        guard isPrimaryTouchActive else { return }
        isPrimaryTouchActive = false
        guard let pt = mapViewPoint(localPoint) ?? lastPrimaryPoint else {
            lastPrimaryPoint = nil
            return
        }
        lastPrimaryPoint = nil
        session?.sendControl(.injectTouch(
            action: .up,
            pointerId: ScrcpyControlMessage.pointerIDMouse,
            position: pt,
            pressure: 0.0,
            actionButton: 1,
            buttons: 0
        ))
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isProtectedAVD else { return }
        guard event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 else { return }
        guard let pt = mapEventPoint(event) else { return }
        let scale: Float = event.hasPreciseScrollingDeltas ? 0.08 : 1.0
        let dx = Float(event.scrollingDeltaX) * scale
        let dy = Float(event.scrollingDeltaY) * scale
        session?.sendControl(.injectScroll(position: pt, horizontalScroll: dx, verticalScroll: dy))
    }

    // MARK: - Zero-TCC Standard macOS `NSResponder` Shortcuts (`Cmd+C / V / X / A / Z`)

    private func sendKeyTap(keycode: Int32, metaState: Int32 = 0) {
        guard !isProtectedAVD else { return }
        session?.sendControl(.injectKeycode(action: .down, keycode: keycode, repeatCount: 0, metaState: metaState))
        session?.sendControl(.injectKeycode(action: .up, keycode: keycode, repeatCount: 0, metaState: metaState))
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        guard session != nil, !isProtectedAVD else { return false }
        switch item.action {
        case #selector(copy(_:)),
             #selector(paste(_:)),
             #selector(cut(_:)),
             #selector(selectAll(_:)),
             #selector(undo(_:)):
            return true
        default:
            return false
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, session != nil, !isProtectedAVD else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(Self.shortcutModifierMask)
        guard flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        switch key {
        case "c":
            copy(nil)
            return true
        case "v":
            paste(nil)
            return true
        case "x":
            cut(nil)
            return true
        case "a":
            selectAll(nil)
            return true
        case "z":
            undo(nil)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    @objc func copy(_ sender: Any?) {
        guard !isProtectedAVD else { return }
        lastExplicitCopyAt = Date()
        session?.sendControl(.getClipboard(copyKey: .copy))
    }

    @objc func cut(_ sender: Any?) {
        guard !isProtectedAVD else { return }
        lastExplicitCopyAt = Date()
        session?.sendControl(.getClipboard(copyKey: .cut))
    }

    @objc override func selectAll(_ sender: Any?) {
        guard !isProtectedAVD else { return }
        sendKeyTap(keycode: AndroidKeyCodeMapper.keyCodeA, metaState: AndroidKeyCodeMapper.metaCtrlOn)
    }

    @objc func undo(_ sender: Any?) {
        guard !isProtectedAVD else { return }
        sendKeyTap(keycode: AndroidKeyCodeMapper.keyCodeZ, metaState: AndroidKeyCodeMapper.metaCtrlOn)
    }

    @objc func paste(_ sender: Any?) {
        handlePasteboardTransfer(NSPasteboard.general, fromDrag: false)
    }

    private static func isRegularNonSymlinkFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }

    private func hasValidDropPayload(_ pb: NSPasteboard) -> Bool {
        let fileURLs = (pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []

        if !fileURLs.isEmpty {
            return fileURLs.contains(where: Self.isRegularNonSymlinkFile)
        }

        let pbTypes = pb.types ?? []
        if pbTypes.contains(.png) || pbTypes.contains(.tiff) {
            return true
        }
        if let text = pb.string(forType: .string), !text.isEmpty {
            return true
        }
        return false
    }

    @discardableResult
    private func handlePasteboardTransfer(_ pb: NSPasteboard, fromDrag: Bool) -> Bool {
        if isProtectedAVD {
            onToast?(
                L10n.tr(
                    "受保护实例已启用只读守卫，拒绝输入、安装或传输内容",
                    "Protected AVD is read-only — input, APK install, and transfer blocked"
                ),
                true
            )
            return false
        }

        // 1. File URLs (.apk -> install, others -> push); strictly reject symlinks & directories via `lstat`
        let fileURLs = (pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []

        if !fileURLs.isEmpty {
            let validFiles = fileURLs.filter(Self.isRegularNonSymlinkFile)
            guard !validFiles.isEmpty else {
                onToast?(
                    L10n.tr(
                        "仅支持常规文件（已拒绝符号链接或文件夹）",
                        "Only regular files are supported (symlinks and directories rejected)"
                    ),
                    true
                )
                return false
            }

            if validFiles.count < fileURLs.count {
                onToast?(
                    L10n.tr(
                        "已跳过符号链接或文件夹，仅处理常规文件",
                        "Skipped symlinks or directories; processing regular files only"
                    ),
                    true
                )
            }

            let apks = validFiles.filter { $0.pathExtension.lowercased() == "apk" }
            let others = validFiles.filter { $0.pathExtension.lowercased() != "apk" }
            if !apks.isEmpty {
                // Dispatch asynchronously so `performDragOperation` returns immediately without blocking Finder CoreDrag
                Task { @MainActor [weak self] in
                    self?.onInstallAPK?(apks)
                }
            }
            if !others.isEmpty {
                onPushFiles?(others, false)
            }
            return true
        }

        // 2. Image payload (.png / .tiff) -> secure temporary PNG file -> push & auto-delete temp file
        let pbTypes = pb.types ?? []
        let hasImageType = pbTypes.contains(.png) || pbTypes.contains(.tiff)
        if hasImageType, let image = NSImage(pasteboard: pb) {
            if let pngURL = Self.writeTempPNG(from: image) {
                onPushFiles?([pngURL], true)
                return true
            }
            onToast?(
                L10n.tr("无法编码剪贴板图片为 PNG", "Failed to encode clipboard image as PNG"),
                true
            )
            return false
        }

        // 3. Text payload -> symmetric ClipboardPrivacyFilter -> SET_CLIPBOARD(paste: true)
        if let text = pb.string(forType: .string) {
            let typeNames = pbTypes.map(\.rawValue)
            guard ClipboardPrivacyFilter.isAllowed(types: typeNames, text: text, allowEmpty: false) else {
                onToast?(
                    L10n.tr(
                        "隐私防火墙已拦截敏感或受限剪贴板内容",
                        "Privacy filter blocked sensitive or restricted clipboard content"
                    ),
                    true
                )
                return false
            }
            guard let session else { return false }
            let sent = session.sendControl(.setClipboard(sequence: nextClipboardSequence(), text: text, paste: true))
            if sent && fromDrag {
                onToast?(
                    L10n.tr("已粘贴文本到设备光标处", "Pasted dropped text to device"),
                    false
                )
            }
            return sent
        }

        return false
    }

    private static func writeTempPNG(from image: NSImage) -> URL? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let pngData = rep.representation(using: .png, properties: [:]) else {
            return nil
        }
        let filename = "nexus-droid-paste-\(UUID().uuidString).png"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        let fd = Darwin.open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }

        let wroteAll: Bool = pngData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return false }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(
                    fd,
                    baseAddress.advanced(by: totalWritten),
                    rawBuffer.count - totalWritten
                )
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                totalWritten += written
            }
            return true
        }
        Darwin.close(fd)

        if !wroteAll {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }

    // MARK: - Keyboard & Native macOS Chinese/CJK/Emoji IME (`NSTextInputClient`)

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(Self.shortcutModifierMask)

        // Allow native macOS menu shortcuts (Cmd+C/V/X/A/Z/W/M/1/2/[) to propagate
        if flags.contains(.command) {
            super.keyDown(with: event)
            return
        }

        guard !isProtectedAVD else { return }

        // When NOT composing, send pure navigation/control/function keys (and Ctrl-combos) directly via INJECT_KEYCODE
        let isComposing = markedTextStorage.length > 0
        if !isComposing && (Self.directNavigationKeyCodes.contains(event.keyCode) || flags.contains(.control)) {
            if let mapped = AndroidKeyCodeMapper.mapMacKeyEvent(
                keyCode: event.keyCode,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                modifierFlagsRaw: event.modifierFlags.rawValue
            ) {
                sendKeyTap(keycode: mapped.keyCode, metaState: mapped.metaState)
                return
            }
        }

        // Route all text & IME keys through AppKit's input manager so Pinyin/Cangjie/Japanese/Emoji run natively
        interpretKeyEvents([event])
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        clearMarkedTextState()
        guard !isProtectedAVD else { return }

        let text: String
        if let str = string as? String {
            text = str
        } else if let attr = string as? NSAttributedString {
            text = attr.string
        } else {
            return
        }
        guard !text.isEmpty else { return }

        if text.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) {
            session?.sendControl(.injectText(text))
        } else {
            guard ClipboardPrivacyFilter.isAndroidOriginTextAllowed(text, allowEmpty: false) else {
                onToast?(
                    L10n.tr(
                        "隐私防火墙已拦截敏感输入内容",
                        "Privacy filter blocked sensitive text input"
                    ),
                    true
                )
                return
            }
            lastIMEText = text
            lastIMETextAt = Date()
            session?.sendControl(.setClipboard(sequence: nextClipboardSequence(), text: text, paste: true))
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let attr: NSAttributedString
        if let attributed = string as? NSAttributedString {
            attr = attributed
        } else if let plain = string as? String {
            attr = NSAttributedString(string: plain)
        } else {
            attr = NSAttributedString()
        }

        markedTextStorage = NSMutableAttributedString(attributedString: attr)
        let totalLen = markedTextStorage.length
        if totalLen == 0 || selectedRange.location == NSNotFound {
            markedSelectedRange = NSRange(location: 0, length: 0)
        } else {
            let loc = min(max(selectedRange.location, 0), totalLen)
            let clampedLen = min(max(selectedRange.length, 0), totalLen - loc)
            markedSelectedRange = NSRange(location: loc, length: clampedLen)
        }
        updateCompositionPillVisibility()
    }

    func unmarkText() {
        clearMarkedTextState()
    }

    func hasMarkedText() -> Bool {
        markedTextStorage.length > 0
    }

    func markedRange() -> NSRange {
        guard markedTextStorage.length > 0 else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(location: 0, length: markedTextStorage.length)
    }

    func selectedRange() -> NSRange {
        markedSelectedRange
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        let totalLen = markedTextStorage.length
        guard totalLen > 0, range.location != NSNotFound else {
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return nil
        }
        let clampedLocation = min(max(range.location, 0), totalLen)
        let clampedLength = min(max(range.length, 0), totalLen - clampedLocation)
        let clampedRange = NSRange(location: clampedLocation, length: clampedLength)
        let effectiveRange = (markedTextStorage.string as NSString).rangeOfComposedCharacterSequences(for: clampedRange)
        actualRange?.pointee = effectiveRange
        return markedTextStorage.attributedSubstring(from: effectiveRange)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.underlineStyle, .foregroundColor, .backgroundColor]
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let totalLen = markedTextStorage.length
        if let actualRange {
            if totalLen == 0 || range.location == NSNotFound {
                actualRange.pointee = NSRange(location: 0, length: totalLen)
            } else {
                let loc = min(max(range.location, 0), totalLen)
                let len = min(max(range.length, 0), totalLen - loc)
                let clamped = NSRange(location: loc, length: len)
                actualRange.pointee = (markedTextStorage.string as NSString).rangeOfComposedCharacterSequences(for: clamped)
            }
        }
        let pillWidth = min(max(compositionPill.frame.width, 120), max(120, bounds.width - 32))
        let localRect = NSRect(
            x: max(16, (bounds.width - pillWidth) * 0.5),
            y: 44,
            width: pillWidth,
            height: 24
        )
        let windowRect = convert(localRect, to: nil)
        return window?.convertToScreen(windowRect) ?? windowRect
    }

    func characterIndex(for point: NSPoint) -> Int {
        NSNotFound
    }

    override func doCommand(by selector: Selector) {
        guard !isProtectedAVD else { return }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            sendKeyTap(keycode: 66) // KEYCODE_ENTER
        case #selector(NSResponder.deleteBackward(_:)),
             #selector(NSResponder.deleteBackwardByDecomposingPreviousCharacter(_:)):
            sendKeyTap(keycode: 67) // KEYCODE_DEL
        case #selector(NSResponder.deleteForward(_:)):
            sendKeyTap(keycode: 112) // KEYCODE_FORWARD_DEL
        case #selector(NSResponder.insertTab(_:)):
            sendKeyTap(keycode: 61) // KEYCODE_TAB
        case #selector(NSResponder.insertBacktab(_:)):
            sendKeyTap(keycode: 61, metaState: 0x01 | 0x40) // SHIFT + TAB
        case #selector(NSResponder.cancelOperation(_:)):
            sendKeyTap(keycode: 111) // KEYCODE_ESCAPE
        case #selector(NSResponder.moveLeft(_:)):
            sendKeyTap(keycode: 21) // KEYCODE_DPAD_LEFT
        case #selector(NSResponder.moveRight(_:)):
            sendKeyTap(keycode: 22) // KEYCODE_DPAD_RIGHT
        case #selector(NSResponder.moveUp(_:)):
            sendKeyTap(keycode: 19) // KEYCODE_DPAD_UP
        case #selector(NSResponder.moveDown(_:)):
            sendKeyTap(keycode: 20) // KEYCODE_DPAD_DOWN
        case #selector(NSResponder.moveToBeginningOfLine(_:)),
             #selector(NSResponder.moveToBeginningOfDocument(_:)):
            sendKeyTap(keycode: 122) // KEYCODE_MOVE_HOME
        case #selector(NSResponder.moveToEndOfLine(_:)),
             #selector(NSResponder.moveToEndOfDocument(_:)):
            sendKeyTap(keycode: 123) // KEYCODE_MOVE_END
        case #selector(NSResponder.pageUp(_:)):
            sendKeyTap(keycode: 92) // KEYCODE_PAGE_UP
        case #selector(NSResponder.pageDown(_:)):
            sendKeyTap(keycode: 93) // KEYCODE_PAGE_DOWN
        default:
            break
        }
    }

    private func clearMarkedTextState() {
        markedTextStorage = NSMutableAttributedString()
        markedSelectedRange = NSRange(location: 0, length: 0)
        updateCompositionPillVisibility()
    }

    private func updateCompositionPillVisibility() {
        let text = markedTextStorage.string
        if text.isEmpty {
            compositionPill.isHidden = true
            compositionLabel.stringValue = ""
        } else {
            compositionLabel.stringValue = text
            compositionPill.isHidden = false
            layoutCompositionPill()
        }
    }

    private func layoutCompositionPill() {
        guard !compositionPill.isHidden else { return }
        compositionLabel.sizeToFit()
        let horizontalPadding: CGFloat = 14
        let verticalPadding: CGFloat = 6
        let maxPillWidth = max(80, bounds.width - 32)
        let pillWidth = min(max(compositionLabel.frame.width + horizontalPadding * 2, 48), maxPillWidth)
        let pillHeight = max(26, compositionLabel.frame.height + verticalPadding * 2)
        compositionPill.frame = NSRect(
            x: round((bounds.width - pillWidth) * 0.5),
            y: 16,
            width: round(pillWidth),
            height: round(pillHeight)
        )
        compositionLabel.frame = NSRect(
            x: horizontalPadding,
            y: round((pillHeight - compositionLabel.frame.height) * 0.5),
            width: max(16, pillWidth - horizontalPadding * 2),
            height: compositionLabel.frame.height
        )
    }

    // MARK: - Native Drag & Drop (`NSDraggingDestination`)

    private func setDropHighlightVisible(_ visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropHighlightLayer.isHidden = !visible
        CATransaction.commit()
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isProtectedAVD, hasValidDropPayload(sender.draggingPasteboard) else {
            setDropHighlightVisible(false)
            return []
        }
        setDropHighlightVisible(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isProtectedAVD, hasValidDropPayload(sender.draggingPasteboard) else {
            setDropHighlightVisible(false)
            return []
        }
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        setDropHighlightVisible(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        setDropHighlightVisible(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        setDropHighlightVisible(false)
        return handlePasteboardTransfer(sender.draggingPasteboard, fromDrag: true)
    }
}

// MARK: - SwiftUI Wrapper (Preserved for SwiftUI Consumers)

struct MirroringPreviewCanvasView: NSViewRepresentable {
    let session: ScrcpySession

    func makeNSView(context: Context) -> MirroringVideoNSView {
        let view = MirroringVideoNSView(frame: .zero)
        view.session = session
        view.avdName = session.avdName
        view.serial = session.serial
        session.videoDecoder.attachDisplayLayer(view.displayLayer)
        return view
    }

    func updateNSView(_ nsView: MirroringVideoNSView, context: Context) {
        if nsView.session !== session {
            nsView.session?.videoDecoder.attachDisplayLayer(nil)
            nsView.session = session
            nsView.avdName = session.avdName
            nsView.serial = session.serial
            session.videoDecoder.attachDisplayLayer(nsView.displayLayer)
        }
    }

    static func dismantleNSView(_ nsView: MirroringVideoNSView, coordinator: ()) {
        nsView.session?.videoDecoder.attachDisplayLayer(nil)
        nsView.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        nsView.session = nil
    }
}
