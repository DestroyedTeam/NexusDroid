import AppKit
import AVFoundation
import CoreMedia
import NexusDroidCore
import Observation
import QuartzCore
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

// MARK: - Native AppKit Mirroring Window (`UX-07` Phase 2)

/// Dedicated Apple `iPhone Mirroring`-style `NSWindow` owned by `Nexus Droid.app` (`dev.nexus.droid`).
/// Ensures native Traffic Lights, Mission Control, Window menu titles, and zero-TCC First Responder shortcuts.
@MainActor
final class MirroringNSWindow: NSWindow {
    let avdName: String
    var onQuickShortcut: ((DeviceHardwareAction) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    init(avdName: String, contentRect: NSRect) {
        self.avdName = avdName
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        collectionBehavior = [.managed, .participatesInCycle, .fullScreenNone]
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "[":
                onQuickShortcut?(.back)
                return true
            case "1":
                onQuickShortcut?(.home)
                return true
            case "2":
                onQuickShortcut?(.recents)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Mirroring Visual Status

enum MirroringChromeStatus: Equatable {
    case streaming
    case bootingOrReconnecting
    case flagSecurePreview
    case idleOrError

    var dotColor: NSColor {
        switch self {
        case .streaming: return .systemGreen
        case .bootingOrReconnecting: return .systemOrange
        case .flagSecurePreview: return .systemIndigo
        case .idleOrError: return .systemGray
        }
    }
}

// MARK: - Hover Icon Button (AppKit 24x24 SF Symbol Button)

@MainActor
private final class HoverBarIconButton: NSButton {
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false {
        didSet { updateBackground() }
    }

    init(symbolName: String, tooltip: String, target: AnyObject?, action: Selector?) {
        super.init(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        toolTip = tooltip
        setAccessibilityTitle(tooltip)

        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(config)
        contentTintColor = .labelColor
        self.target = target
        self.action = action

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 24),
            heightAnchor.constraint(equalToConstant: 24)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    private func updateBackground() {
        layer?.backgroundColor = isHovered
            ? NSColor.labelColor.withAlphaComponent(0.14).cgColor
            : NSColor.clear.cgColor
    }
}

// MARK: - Strict AppKit Hover Reveal Overlay (`HoverRevealStateMachine` + `NSTrackingArea`)

/// Full-window transparent overlay tracking top-edge pointer hover via AppKit `NSTrackingArea`
/// and `HoverRevealStateMachine` (ZERO SwiftUI `.onHover`!).
/// Passes every click straight through (`hitTest -> nil`) when hidden or outside the 34pt top bar.
@MainActor
private final class HoverRevealOverlayView: NSView {
    static let barHeight: CGFloat = 34

    var onBack: (() -> Void)?
    var onHome: (() -> Void)?
    var onRecents: (() -> Void)?
    var onToggleControlsPopover: ((NSView) -> Void)?

    private var stateMachine = HoverRevealStateMachine()
    private var trackingAreaRef: NSTrackingArea?
    private var showTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?

    private var isPopoverLocked = false
    private var isDraggingBar = false
    private var isBarVisible = false

    private let barView = NSVisualEffectView()
    private let hairlineView = NSView()
    private let statusDotView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let buttonsStack = NSStackView()
    private lazy var backButton = HoverBarIconButton(
        symbolName: "chevron.left",
        tooltip: L10n.tr("返回 (⌘[)", "Back (⌘[)"),
        target: self,
        action: #selector(handleBack)
    )
    private lazy var homeButton = HoverBarIconButton(
        symbolName: "house",
        tooltip: L10n.tr("主页 (⌘1)", "Home (⌘1)"),
        target: self,
        action: #selector(handleHome)
    )
    private lazy var recentsButton = HoverBarIconButton(
        symbolName: "square.stack",
        tooltip: L10n.tr("多任务 (⌘2)", "Recents (⌘2)"),
        target: self,
        action: #selector(handleRecents)
    )
    private lazy var moreButton = HoverBarIconButton(
        symbolName: "ellipsis.circle",
        tooltip: L10n.tr("设备控制", "Device Controls"),
        target: self,
        action: #selector(handleMore)
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setupTopBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        showTask?.cancel()
        hideTask?.cancel()
    }

    private func setupTopBar() {
        barView.translatesAutoresizingMaskIntoConstraints = false
        barView.material = .hudWindow
        barView.blendingMode = .withinWindow
        barView.state = .active
        barView.alphaValue = 0.0

        hairlineView.translatesAutoresizingMaskIntoConstraints = false
        hairlineView.wantsLayer = true
        hairlineView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor

        statusDotView.translatesAutoresizingMaskIntoConstraints = false
        statusDotView.wantsLayer = true
        statusDotView.layer?.cornerRadius = 3.5
        statusDotView.layer?.backgroundColor = MirroringChromeStatus.bootingOrReconnecting.dotColor.cgColor

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let titleCluster = NSStackView(views: [statusDotView, titleLabel])
        titleCluster.translatesAutoresizingMaskIntoConstraints = false
        titleCluster.orientation = .horizontal
        titleCluster.alignment = .centerY
        titleCluster.spacing = 6
        titleCluster.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        buttonsStack.translatesAutoresizingMaskIntoConstraints = false
        buttonsStack.orientation = .horizontal
        buttonsStack.alignment = .centerY
        buttonsStack.spacing = 2
        buttonsStack.addArrangedSubview(backButton)
        buttonsStack.addArrangedSubview(homeButton)
        buttonsStack.addArrangedSubview(recentsButton)
        buttonsStack.addArrangedSubview(moreButton)
        buttonsStack.setContentCompressionResistancePriority(.required, for: .horizontal)

        barView.addSubview(titleCluster)
        barView.addSubview(buttonsStack)
        barView.addSubview(hairlineView)
        addSubview(barView)

        let centerTitleX = titleCluster.centerXAnchor.constraint(equalTo: barView.centerXAnchor)
        centerTitleX.priority = .defaultHigh

        NSLayoutConstraint.activate([
            barView.leadingAnchor.constraint(equalTo: leadingAnchor),
            barView.trailingAnchor.constraint(equalTo: trailingAnchor),
            barView.topAnchor.constraint(equalTo: topAnchor),
            barView.heightAnchor.constraint(equalToConstant: Self.barHeight),

            hairlineView.leadingAnchor.constraint(equalTo: barView.leadingAnchor),
            hairlineView.trailingAnchor.constraint(equalTo: barView.trailingAnchor),
            hairlineView.bottomAnchor.constraint(equalTo: barView.bottomAnchor),
            hairlineView.heightAnchor.constraint(equalToConstant: 1),

            statusDotView.widthAnchor.constraint(equalToConstant: 7),
            statusDotView.heightAnchor.constraint(equalToConstant: 7),

            // Left 70pt reserved for native red/yellow/green traffic lights
            titleCluster.leadingAnchor.constraint(greaterThanOrEqualTo: barView.leadingAnchor, constant: 72),
            titleCluster.trailingAnchor.constraint(lessThanOrEqualTo: buttonsStack.leadingAnchor, constant: -8),
            titleCluster.centerYAnchor.constraint(equalTo: barView.centerYAnchor),
            centerTitleX,

            buttonsStack.trailingAnchor.constraint(equalTo: barView.trailingAnchor, constant: -8),
            buttonsStack.centerYAnchor.constraint(equalTo: barView.centerYAnchor)
        ])
    }

    func updateDisplayName(_ displayName: String) {
        titleLabel.stringValue = displayName
    }

    func updateStatus(_ status: MirroringChromeStatus) {
        statusDotView.layer?.backgroundColor = status.dotColor.cgColor
    }

    func setPopoverLocked(_ locked: Bool) {
        isPopoverLocked = locked
        syncRevealLock()
    }

    private func syncRevealLock() {
        let locked = isPopoverLocked || isDraggingBar
        let action = stateMachine.handleLockChanged(locked)
        applyStateMachineAction(action)
        if !locked, let window {
            let pointInWindow = window.mouseLocationOutsideOfEventStream
            let localPoint = convert(pointInWindow, from: nil)
            let inside = bounds.contains(localPoint)
            let distanceFromTop = bounds.maxY - localPoint.y
            let postUnlockAction = stateMachine.handlePointerMoved(
                distanceFromTop: distanceFromTop,
                insideBounds: inside
            )
            applyStateMachineAction(postUnlockAction)
        }
    }

    func syncTrafficLightsAlpha(animated: Bool = false) {
        setChromeVisible(isBarVisible, animated: animated)
    }

    func cancelPendingTimers() {
        showTask?.cancel()
        showTask = nil
        hideTask?.cancel()
        hideTask = nil
    }

    // MARK: - Tracking Area & Pointer Routing

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        handlePointerEvent(event)
    }

    override func mouseMoved(with event: NSEvent) {
        handlePointerEvent(event)
    }

    override func mouseExited(with event: NSEvent) {
        let action = stateMachine.handlePointerExited()
        applyStateMachineAction(action)
    }

    private func handlePointerEvent(_ event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let distanceFromTop = bounds.height - local.y
        let insideBounds = bounds.contains(local)
        let action = stateMachine.handlePointerMoved(distanceFromTop: distanceFromTop, insideBounds: insideBounds)
        applyStateMachineAction(action)
    }

    private func applyStateMachineAction(_ action: HoverRevealStateMachine.Action) {
        switch action {
        case .none:
            break
        case .showImmediately:
            cancelPendingTimers()
            setChromeVisible(true, animated: true)
        case .scheduleShow(let delayMs):
            hideTask?.cancel()
            hideTask = nil
            showTask?.cancel()
            showTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(max(0, delayMs)))
                guard !Task.isCancelled, let self else { return }
                self.showTask = nil
                if self.stateMachine.commitScheduledShow() {
                    self.setChromeVisible(true, animated: true)
                }
            }
        case .cancelPendingShow:
            showTask?.cancel()
            showTask = nil
        case .scheduleHide(let delayMs):
            showTask?.cancel()
            showTask = nil
            hideTask?.cancel()
            hideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(max(0, delayMs)))
                guard !Task.isCancelled, let self else { return }
                self.hideTask = nil
                if self.stateMachine.commitScheduledHide() {
                    self.setChromeVisible(false, animated: true)
                }
            }
        case .cancelPendingHide:
            hideTask?.cancel()
            hideTask = nil
        case .hideImmediately:
            cancelPendingTimers()
            setChromeVisible(false, animated: true)
        }
    }

    private func setChromeVisible(_ visible: Bool, animated: Bool) {
        isBarVisible = visible
        let targetAlpha: CGFloat = visible ? 1.0 : 0.0
        let trafficButtons: [NSButton] = [
            window?.standardWindowButton(.closeButton),
            window?.standardWindowButton(.miniaturizeButton),
            window?.standardWindowButton(.zoomButton)
        ].compactMap { $0 }

        if !animated {
            barView.alphaValue = targetAlpha
            for btn in trafficButtons {
                btn.alphaValue = targetAlpha
            }
            return
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = visible ? 0.14 : 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: visible ? .easeInEaseOut : .easeOut)
            barView.animator().alphaValue = targetAlpha
            for btn in trafficButtons {
                btn.animator().alphaValue = targetAlpha
            }
        }
    }

    // MARK: - Hit Testing & Top-Bar Window Dragging

    override func hitTest(_ point: NSPoint) -> NSView? {
        // When hidden, pass all events straight through to Android's status bar!
        guard isBarVisible, barView.alphaValue >= 0.05 else {
            return nil
        }
        let localPoint = convert(point, from: superview)
        let barPoint = barView.convert(localPoint, from: self)
        guard barView.bounds.contains(barPoint) else {
            return nil
        }
        // Check if one of the 4 icon buttons was hit
        for button in [backButton, homeButton, recentsButton, moreButton] {
            let btnPt = button.convert(barPoint, from: barView)
            if button.bounds.contains(btnPt) {
                return button
            }
        }
        // Otherwise handle drag in this overlay view
        return self
    }

    override func mouseDown(with event: NSEvent) {
        guard isBarVisible else {
            super.mouseDown(with: event)
            return
        }
        isDraggingBar = true
        syncRevealLock()
        window?.performDrag(with: event)
        isDraggingBar = false
        syncRevealLock()
    }

    // MARK: - Button Actions

    @objc private func handleBack() {
        onBack?()
    }

    @objc private func handleHome() {
        onHome?()
    }

    @objc private func handleRecents() {
        onRecents?()
    }

    @objc private func handleMore() {
        onToggleControlsPopover?(moreButton)
    }
}

// MARK: - Non-Interactive Top Toast Pill

@MainActor
private final class MirroringToastPillView: NSVisualEffectView {
    private let iconView = NSImageView()
    private let messageLabel = NSTextField(labelWithString: "")
    private var dismissTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        alphaValue = 0
        isHidden = true

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        messageLabel.textColor = .labelColor
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.maximumNumberOfLines = 1
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [iconView, messageLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        dismissTask?.cancel()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(message: String, isWarning: Bool) {
        dismissTask?.cancel()
        iconView.image = NSImage(
            systemSymbolName: isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
            accessibilityDescription: nil
        )
        iconView.contentTintColor = isWarning ? .systemOrange : .systemGreen
        messageLabel.stringValue = message
        isHidden = false

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            animator().alphaValue = 1.0
        }

        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2400))
            guard !Task.isCancelled, let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                self.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.alphaValue < 0.05 else { return }
                    self.isHidden = true
                }
            })
        }
    }

    func hideImmediately() {
        dismissTask?.cancel()
        dismissTask = nil
        alphaValue = 0
        isHidden = true
    }
}

// MARK: - FLAG_SECURE Glass Banner View

@MainActor
private final class FlagSecureBannerView: NSVisualEffectView {
    enum Mode: Equatable {
        case hidden
        case promptBanner(previewActive: Bool)
        case passiveAutoFallback
        case passiveStayBlank
    }

    var onTogglePreview: (() -> Void)?

    private let iconView = NSImageView()
    private let textLabel = NSTextField(labelWithString: "")
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private var currentMode: Mode = .hidden

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.systemIndigo.withAlphaComponent(0.38).cgColor
        isHidden = true
        alphaValue = 0

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSImage(systemSymbolName: "lock.shield.fill", accessibilityDescription: nil)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        iconView.contentTintColor = .systemIndigo

        textLabel.translatesAutoresizingMaskIntoConstraints = false
        textLabel.font = .systemFont(ofSize: 11, weight: .medium)
        textLabel.textColor = .labelColor
        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.maximumNumberOfLines = 1
        textLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        actionButton.translatesAutoresizingMaskIntoConstraints = false
        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .mini
        actionButton.font = .systemFont(ofSize: 10.5, weight: .semibold)
        actionButton.target = self
        actionButton.action = #selector(handleAction)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView(views: [iconView, textLabel, actionButton])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue >= 0.05 else { return nil }
        if case .passiveStayBlank = currentMode {
            return nil
        }
        return super.hitTest(point)
    }

    func setMode(_ mode: Mode) {
        guard mode != currentMode else { return }
        currentMode = mode
        switch mode {
        case .hidden:
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.currentMode == .hidden else { return }
                    self.isHidden = true
                }
            })
        case .promptBanner(let previewActive):
            textLabel.stringValue = previewActive
                ? L10n.tr("受保护页面 · 帧缓冲预览中", "Protected screen · Framebuffer preview")
                : L10n.tr("受保护页面 · 点击临时帧缓冲预览", "Protected screen · Preview via framebuffer")
            actionButton.title = previewActive
                ? L10n.tr("关闭", "Stop")
                : L10n.tr("临时预览", "Preview")
            actionButton.isHidden = false
            revealBanner()
        case .passiveAutoFallback:
            textLabel.stringValue = L10n.tr("受保护页面 · 已自动启用帧缓冲预览", "Protected screen · Auto framebuffer preview")
            actionButton.isHidden = true
            revealBanner()
        case .passiveStayBlank:
            textLabel.stringValue = L10n.tr("受保护页面 · 隐私遮蔽已生效", "Protected screen · Privacy blank active")
            actionButton.isHidden = true
            revealBanner()
        }
    }

    private func revealBanner() {
        isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            animator().alphaValue = 1.0
        }
    }

    @objc private func handleAction() {
        onTogglePreview?()
    }
}

// MARK: - `⋯` Controls Popover Model & SwiftUI View

@MainActor
@Observable
private final class MirroringControlsPopoverModel {
    var displayName: String
    var isProtectedAVD: Bool
    var isMuted: Bool
    var volume: Double
    var audioAvailable: Bool
    var isRecording: Bool = false

    init(
        displayName: String,
        isProtectedAVD: Bool,
        isMuted: Bool,
        volume: Double,
        audioAvailable: Bool
    ) {
        self.displayName = displayName
        self.isProtectedAVD = isProtectedAVD
        self.isMuted = isMuted
        self.volume = volume
        self.audioAvailable = audioAvailable
    }
}

private struct MirroringControlsPopoverView: View {
    @Bindable var model: MirroringControlsPopoverModel

    let onHardwareAction: (DeviceHardwareAction) -> Void
    let onSetMuted: (Bool) -> Void
    let onSetVolume: (Float) -> Void
    let onScreenshot: (Bool) -> Void
    let onToggleRecording: () -> Void
    let onQuickSnapshot: () -> Void
    let onInstallAPK: () -> Void
    let onPushClipboard: () -> Void
    let onSwitchToClassicQt: () -> Void
    let onStopInstance: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 6) {
                Image(systemName: "iphone.gen3")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(model.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if model.isProtectedAVD {
                    HStack(spacing: 3) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 10))
                        Text(L10n.tr("受保护", "Protected"))
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.14), in: Capsule())
                }
            }

            Divider()

            // Hardware Row: Power, Vol-, Vol+, Rotate
            HStack(spacing: 6) {
                popoverIconTile(
                    icon: "power",
                    label: L10n.tr("电源", "Power")
                ) { onHardwareAction(.power) }

                popoverIconTile(
                    icon: "speaker.minus",
                    label: L10n.tr("音量-", "Vol-")
                ) { onHardwareAction(.volumeDown) }

                popoverIconTile(
                    icon: "speaker.plus",
                    label: L10n.tr("音量+", "Vol+")
                ) { onHardwareAction(.volumeUp) }

                popoverIconTile(
                    icon: "rotate.right",
                    label: L10n.tr("旋转", "Rotate")
                ) { onHardwareAction(.rotate) }
            }

            // Per-Window Audio Mixer (Mute + Volume Slider)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Button {
                        let next = !model.isMuted
                        model.isMuted = next
                        onSetMuted(next)
                    } label: {
                        Image(systemName: model.isMuted || model.volume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.borderless)
                    .help(model.isMuted ? L10n.tr("取消静音", "Unmute") : L10n.tr("静音本窗口", "Mute Window"))

                    Slider(
                        value: Binding(
                            get: { model.isMuted ? 0.0 : model.volume },
                            set: { newValue in
                                model.volume = newValue
                                if model.isMuted && newValue > 0 {
                                    model.isMuted = false
                                    onSetMuted(false)
                                }
                                onSetVolume(Float(newValue))
                            }
                        ),
                        in: 0...1
                    )
                    .controlSize(.small)

                    Text("\(Int((model.isMuted ? 0 : model.volume) * 100))%")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }
                .disabled(!model.audioAvailable)
                .opacity(model.audioAvailable ? 1.0 : 0.45)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Divider()

            // Capture & Tools
            VStack(spacing: 2) {
                popoverRowButton(
                    icon: "camera.on.rectangle",
                    title: L10n.tr("截屏并复制到剪贴板", "Screenshot to Clipboard")
                ) { onScreenshot(true) }

                popoverRowButton(
                    icon: "square.and.arrow.down",
                    title: L10n.tr("截屏并保存为 PNG", "Save Screenshot as PNG")
                ) { onScreenshot(false) }

                popoverRowButton(
                    icon: model.isRecording ? "stop.circle.fill" : "record.circle",
                    title: model.isRecording
                        ? L10n.tr("停止录屏", "Stop Screen Recording")
                        : L10n.tr("开始录屏", "Start Screen Recording"),
                    tint: model.isRecording ? .red : nil
                ) {
                    model.isRecording.toggle()
                    onToggleRecording()
                }

                popoverRowButton(
                    icon: "camera.aperture",
                    title: L10n.tr("快速保存快照", "Quick Snapshot"),
                    disabled: model.isProtectedAVD
                ) { onQuickSnapshot() }

                popoverRowButton(
                    icon: "shippingbox",
                    title: L10n.tr("安装 APK…", "Install APK…"),
                    disabled: model.isProtectedAVD
                ) { onInstallAPK() }

                popoverRowButton(
                    icon: "doc.on.clipboard",
                    title: L10n.tr("推送 Mac 剪贴板", "Push Mac Clipboard")
                ) { onPushClipboard() }
            }

            Divider()

            // Window Fallback & Stop Instance
            VStack(spacing: 2) {
                popoverRowButton(
                    icon: "macwindow.on.rectangle",
                    title: L10n.tr("切换到经典 Qt 窗口", "Switch to Classic Qt Window")
                ) { onSwitchToClassicQt() }

                popoverRowButton(
                    icon: "power.circle.fill",
                    title: L10n.tr("停止模拟器实例", "Stop Instance"),
                    tint: .red,
                    disabled: model.isProtectedAVD
                ) { onStopInstance() }
            }
        }
        .padding(12)
        .frame(width: 264)
    }

    private func popoverIconTile(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func popoverRowButton(
        icon: String,
        title: String,
        tint: Color? = nil,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(disabled ? Color.secondary.opacity(0.5) : (tint ?? Color.secondary))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(disabled ? Color.secondary.opacity(0.5) : (tint ?? Color.primary))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if disabled && model.isProtectedAVD {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

// MARK: - MirroringWindowController

/// Controls a single native Apple `iPhone Mirroring`-style `NSWindow` for one Android Emulator instance.
@MainActor
final class MirroringWindowController: NSWindowController, NSWindowDelegate, NSPopoverDelegate {
    let avdName: String
    private(set) var displayName: String
    private(set) var isProtectedAVD: Bool

    private let service: NexusDroidService
    private let preferencesProvider: @MainActor () -> MirroringPreferences
    private var cachedPreferences: MirroringPreferences
    private let actions: MirroringWindowManager.Actions

    // Manager lifecycle hooks
    var onWindowDidBecomeKey: ((String) -> Void)?
    var onWindowDidResignKey: ((String) -> Void)?
    var onWindowDidHide: ((String) -> Void)?
    var onWindowDidClose: ((String) -> Void)?

    // UI Components
    private let rootContainer = NSView()
    let videoView = MirroringVideoNSView(frame: .zero)
    private let hoverOverlay = HoverRevealOverlayView(frame: .zero)
    private let flagSecureBanner = FlagSecureBannerView(frame: .zero)
    private let toastPill = MirroringToastPillView(frame: .zero)
    private let controlsPopover = NSPopover()
    private var popoverModel: MirroringControlsPopoverModel

    // Session & Polling State
    private(set) var session: ScrcpySession?
    private(set) var isBooting: Bool = false
    private var hasReceivedFirstVideoFrame = false
    private var isWindowOccluded = false
    private var isFlagSecureOnScreen = false
    private var isManualFlagSecurePreviewActive = false
    private var isProgrammaticClose = false
    private var currentDeviceWidth: Int = 720
    private var currentDeviceHeight: Int = 1600
    private var reconnectAttempt = 0
    private var sessionEpoch: UInt64 = 0

    private var bootPollingTask: Task<Void, Never>?
    private var flagSecureMonitorTask: Task<Void, Never>?
    private var flagSecureFrameTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    var isWindowVisible: Bool {
        window?.isVisible ?? false
    }

    init(
        avdName: String,
        displayName: String,
        isProtected: Bool,
        service: NexusDroidService,
        preferencesProvider: @escaping @MainActor () -> MirroringPreferences,
        actions: MirroringWindowManager.Actions,
        initialOrigin: NSPoint? = nil
    ) {
        self.avdName = avdName
        self.displayName = displayName
        self.isProtectedAVD = isProtected
        self.service = service
        self.preferencesProvider = preferencesProvider
        let prefs = preferencesProvider()
        self.cachedPreferences = prefs
        self.actions = actions
        self.popoverModel = MirroringControlsPopoverModel(
            displayName: displayName,
            isProtectedAVD: isProtected,
            isMuted: !prefs.enableAudio,
            volume: 1.0,
            audioAvailable: prefs.enableAudio
        )

        let initialSize = NSSize(width: 360, height: 800)
        let screenVisible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = initialOrigin ?? NSPoint(
            x: round(screenVisible.midX - initialSize.width * 0.5),
            y: round(screenVisible.midY - initialSize.height * 0.5)
        )
        let window = MirroringNSWindow(
            avdName: avdName,
            contentRect: NSRect(origin: origin, size: initialSize)
        )
        window.title = displayName
        window.contentAspectRatio = NSSize(width: 720, height: 1600)
        window.contentMinSize = NSSize(width: 240, height: 420)

        super.init(window: window)
        window.delegate = self
        window.onQuickShortcut = { [weak self] action in
            self?.sendHardwareAction(action)
        }

        setupContentHierarchy(in: window)
        setupControlsPopover()
        hoverOverlay.updateDisplayName(displayName)
        hoverOverlay.syncTrafficLightsAlpha(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        bootPollingTask?.cancel()
        flagSecureMonitorTask?.cancel()
        flagSecureFrameTask?.cancel()
        reconnectTask?.cancel()
    }

    // MARK: - View Hierarchy Setup

    private func setupContentHierarchy(in window: NSWindow) {
        rootContainer.wantsLayer = true
        rootContainer.layer?.backgroundColor = NSColor.black.cgColor
        rootContainer.layer?.masksToBounds = true
        rootContainer.layer?.cornerRadius = 26
        rootContainer.layer?.borderWidth = 1.0
        rootContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        videoView.translatesAutoresizingMaskIntoConstraints = false
        videoView.avdName = avdName
        videoView.isProtectedAVD = isProtectedAVD
        videoView.setCornerRadius(26)
        videoView.onToast = { [weak self] msg, isWarn in
            self?.showInlineToast(msg, isWarning: isWarn)
            self?.actions.onToast(msg, isWarn)
        }
        videoView.onInstallAPK = { [weak self] urls in
            guard let self else { return }
            self.actions.onInstallAPK(self.avdName, urls)
        }
        videoView.onPushFiles = { [weak self] urls in
            guard let self else { return }
            self.actions.onPushFiles(self.avdName, urls)
        }
        videoView.onDeviceDimensionsChanged = { [weak self] w, h in
            self?.updateDeviceDimensions(width: w, height: h)
        }

        hoverOverlay.onBack = { [weak self] in self?.sendHardwareAction(.back) }
        hoverOverlay.onHome = { [weak self] in self?.sendHardwareAction(.home) }
        hoverOverlay.onRecents = { [weak self] in self?.sendHardwareAction(.recents) }
        hoverOverlay.onToggleControlsPopover = { [weak self] anchor in
            self?.toggleControlsPopover(relativeTo: anchor)
        }

        flagSecureBanner.onTogglePreview = { [weak self] in
            self?.toggleManualFlagSecurePreview()
        }

        rootContainer.addSubview(videoView)
        rootContainer.addSubview(flagSecureBanner)
        rootContainer.addSubview(toastPill)
        rootContainer.addSubview(hoverOverlay)

        NSLayoutConstraint.activate([
            videoView.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
            videoView.topAnchor.constraint(equalTo: rootContainer.topAnchor),
            videoView.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor),

            hoverOverlay.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
            hoverOverlay.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
            hoverOverlay.topAnchor.constraint(equalTo: rootContainer.topAnchor),
            hoverOverlay.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor),

            flagSecureBanner.leadingAnchor.constraint(greaterThanOrEqualTo: rootContainer.leadingAnchor, constant: 12),
            flagSecureBanner.trailingAnchor.constraint(lessThanOrEqualTo: rootContainer.trailingAnchor, constant: -12),
            flagSecureBanner.centerXAnchor.constraint(equalTo: rootContainer.centerXAnchor),
            flagSecureBanner.topAnchor.constraint(equalTo: rootContainer.topAnchor, constant: HoverRevealOverlayView.barHeight + 6),

            toastPill.leadingAnchor.constraint(greaterThanOrEqualTo: rootContainer.leadingAnchor, constant: 16),
            toastPill.trailingAnchor.constraint(lessThanOrEqualTo: rootContainer.trailingAnchor, constant: -16),
            toastPill.centerXAnchor.constraint(equalTo: rootContainer.centerXAnchor),
            toastPill.topAnchor.constraint(equalTo: rootContainer.topAnchor, constant: HoverRevealOverlayView.barHeight + 44)
        ])

        window.contentView = rootContainer
    }

    private func setupControlsPopover() {
        controlsPopover.behavior = .transient
        controlsPopover.animates = true
        controlsPopover.delegate = self

        let contentView = MirroringControlsPopoverView(
            model: popoverModel,
            onHardwareAction: { [weak self] action in
                self?.sendHardwareAction(action)
            },
            onSetMuted: { [weak self] muted in
                self?.session?.audioPlayer.setMuted(muted)
            },
            onSetVolume: { [weak self] vol in
                self?.session?.audioPlayer.setVolume(vol)
            },
            onScreenshot: { [weak self] copyToClipboard in
                guard let self else { return }
                self.controlsPopover.performClose(nil)
                self.actions.onTakeScreenshot(self.avdName, copyToClipboard)
            },
            onToggleRecording: { [weak self] in
                guard let self else { return }
                self.actions.onToggleRecording(self.avdName)
            },
            onQuickSnapshot: { [weak self] in
                guard let self, !self.isProtectedAVD else { return }
                self.controlsPopover.performClose(nil)
                self.actions.onQuickSnapshot(self.avdName)
            },
            onInstallAPK: { [weak self] in
                guard let self, !self.isProtectedAVD else { return }
                self.controlsPopover.performClose(nil)
                self.presentInstallAPKPanel()
            },
            onPushClipboard: { [weak self] in
                guard let self else { return }
                self.controlsPopover.performClose(nil)
                self.pushMacClipboardToDevice()
            },
            onSwitchToClassicQt: { [weak self] in
                guard let self else { return }
                self.controlsPopover.performClose(nil)
                self.actions.onSwitchToClassicQt(self.avdName)
            },
            onStopInstance: { [weak self] in
                guard let self, !self.isProtectedAVD else { return }
                self.controlsPopover.performClose(nil)
                self.stopInstanceAndClose()
            }
        )
        controlsPopover.contentViewController = NSHostingController(rootView: contentView)
    }

    // MARK: - Public Lifecycle & Updates

    func showAndPresent(displayName: String, isProtected: Bool, startInBootingMode: Bool) {
        updateDisplayName(displayName)
        updateProtection(isProtected)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(videoView)
        hoverOverlay.syncTrafficLightsAlpha(animated: false)

        if startInBootingMode {
            isBooting = true
            hasReceivedFirstVideoFrame = false
            hoverOverlay.updateStatus(.bootingOrReconnecting)
            startBootGRPCPollingIfNeeded()
        }
    }

    func updateDisplayName(_ newName: String) {
        displayName = newName
        window?.title = newName
        hoverOverlay.updateDisplayName(newName)
        popoverModel.displayName = newName
    }

    func updateProtection(_ protected: Bool) {
        isProtectedAVD = protected
        videoView.isProtectedAVD = protected
        popoverModel.isProtectedAVD = protected
    }

    func applyPreferences(_ preferences: MirroringPreferences) {
        cachedPreferences = preferences
        popoverModel.audioAvailable = preferences.enableAudio
        if !preferences.enableAudio {
            popoverModel.isMuted = true
            session?.audioPlayer.setMuted(true)
        }
        // Re-evaluate FLAG_SECURE UI immediately if currently on a secure screen
        if isFlagSecureOnScreen {
            applyFlagSecurePolicyForCurrentState()
        }
        if preferences.throttleWhenOccluded && isWindowOccluded {
            pausePollingForOcclusion()
        } else if !isWindowOccluded && isWindowVisible {
            resumePollingAfterOcclusion()
        }
    }

    func showInlineToast(_ message: String, isWarning: Bool) {
        toastPill.show(message: message, isWarning: isWarning)
    }

    /// Attaches a fresh `ScrcpySession` and begins H.264 VideoToolbox streaming + RAW PCM audio + Control socket.
    func attachAndStartStreaming(displayName: String, isProtected: Bool) async {
        updateDisplayName(displayName)
        updateProtection(isProtected)

        if isProtectedAVD {
            stopBootGRPCPolling()
            hoverOverlay.updateStatus(.idleOrError)
            let msg = L10n.tr(
                "受保护实例启用只读守卫，已跳过 scrcpy 服务端推送",
                "Protected AVD is read-only — scrcpy-server injection skipped"
            )
            showInlineToast(msg, isWarning: true)
            actions.onToast(msg, true)
            return
        }

        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        await startNewScrcpySession()
    }

    /// Unconditionally stops streaming & timers and closes the window (called by `MirroringWindowManager.closeWindow`).
    func forceTeardownAndClose() {
        isProgrammaticClose = true
        controlsPopover.performClose(nil)
        teardownStreamingResources(clearDisplayedFrame: true)
        hoverOverlay.cancelPendingTimers()
        toastPill.hideImmediately()
        window?.orderOut(nil)
        window?.close()
        isProgrammaticClose = false
    }

    func sendHardwareAction(_ action: DeviceHardwareAction) {
        if let session {
            switch action {
            case .back:
                session.sendControl(.backOrScreenOn(action: .down))
                session.sendControl(.backOrScreenOn(action: .up))
            case .home:
                sendScrcpyKeyTap(3)
            case .recents:
                sendScrcpyKeyTap(187)
            case .power:
                sendScrcpyKeyTap(26)
            case .volumeUp:
                sendScrcpyKeyTap(24)
            case .volumeDown:
                sendScrcpyKeyTap(25)
            case .rotate:
                session.sendControl(.rotateDevice)
            case .enter:
                sendScrcpyKeyTap(66)
            case .backspace:
                sendScrcpyKeyTap(67)
            case .tab:
                sendScrcpyKeyTap(61)
            case .escape:
                sendScrcpyKeyTap(111)
            case .dpadUp:
                sendScrcpyKeyTap(19)
            case .dpadDown:
                sendScrcpyKeyTap(20)
            case .dpadLeft:
                sendScrcpyKeyTap(21)
            case .dpadRight:
                sendScrcpyKeyTap(22)
            case .copy:
                videoView.copy(nil)
            case .paste:
                videoView.paste(nil)
            case .cut:
                videoView.cut(nil)
            case .selectAll:
                videoView.selectAll(nil)
            case .undo:
                videoView.undo(nil)
            }
            return
        }

        guard !isProtectedAVD else { return }
        let service = self.service
        let avdName = self.avdName
        Task {
            try? await service.sendHardwareAction(avdName: avdName, action: action)
        }
    }

    // MARK: - ScrcpySession Management

    private func sendScrcpyKeyTap(_ keycode: Int32, metaState: Int32 = 0) {
        session?.sendControl(.injectKeycode(action: .down, keycode: keycode, repeatCount: 0, metaState: metaState))
        session?.sendControl(.injectKeycode(action: .up, keycode: keycode, repeatCount: 0, metaState: metaState))
    }

    private func startNewScrcpySession() async {
        sessionEpoch &+= 1
        let myEpoch = sessionEpoch

        // Stop any existing session before creating a new one
        if let existing = session {
            session = nil
            videoView.session = nil
            await existing.stop()
        }

        guard sessionEpoch == myEpoch, isWindowVisible else { return }

        let prefs = preferencesProvider()
        cachedPreferences = prefs
        hasReceivedFirstVideoFrame = false
        hoverOverlay.updateStatus(.bootingOrReconnecting)
        startBootGRPCPollingIfNeeded()

        let config = MirroringSessionConfig(
            maxFPS: prefs.maxFPS,
            enableAudio: prefs.enableAudio
        )

        do {
            let newSession = try await service.makeMirroringSession(
                avdName: avdName,
                config: config,
                displayLayer: nil
            )
            guard sessionEpoch == myEpoch, isWindowVisible else {
                await newSession.stop()
                return
            }

            newSession.videoDecoder.attachDisplayLayer(videoView.displayLayer)

            let sessionSerial = newSession.serial
            let targetAVDName = self.avdName
            let firstFrameLatch = Mutex(false)

            newSession.setHandlers(
                onStateChanged: { [weak self] newState in
                    Task { @MainActor [weak self] in
                        self?.handleSessionStateChanged(newState, epoch: myEpoch)
                    }
                },
                onDeviceClipboard: { text in
                    Task { @MainActor in
                        ClipboardPrivacyFilter.writeAndroidOriginTextToPasteboard(
                            text,
                            avdName: targetAVDName,
                            serial: sessionSerial,
                            kind: "text"
                        )
                    }
                }
            )

            // Preserve ScrcpySession's internal `onKeyFrameNeeded` by leaving it nil here!
            newSession.videoDecoder.setCallbacks(
                onSampleBuffer: { [weak self] _ in
                    let shouldNotify = firstFrameLatch.withLock { notified -> Bool in
                        guard !notified else { return false }
                        notified = true
                        return true
                    }
                    if shouldNotify {
                        Task { @MainActor [weak self] in
                            self?.handleFirstVideoFrameRendered(epoch: myEpoch)
                        }
                    }
                },
                onDimensionsChanged: { [weak self] width, height in
                    Task { @MainActor [weak self] in
                        guard let self, self.sessionEpoch == myEpoch else { return }
                        self.updateDeviceDimensions(width: width, height: height)
                        self.videoView.onDeviceDimensionsChanged?(width, height)
                    }
                },
                onKeyFrameNeeded: nil
            )

            // Sync initial per-window audio settings
            popoverModel.audioAvailable = prefs.enableAudio
            newSession.audioPlayer.setMuted(popoverModel.isMuted || !prefs.enableAudio)
            newSession.audioPlayer.setVolume(Float(popoverModel.volume))

            self.session = newSession
            self.videoView.session = newSession
            self.videoView.serial = sessionSerial

            try await newSession.start()

            guard sessionEpoch == myEpoch else {
                await newSession.stop()
                return
            }
            reconnectAttempt = 0
            startFlagSecureMonitoring()
        } catch is CancellationError {
            // Expected cancellation when closing/hiding
        } catch {
            guard sessionEpoch == myEpoch, isWindowVisible else { return }
            scheduleReconnectIfAppropriate(reason: error.localizedDescription, epoch: myEpoch)
        }
    }

    private func handleSessionStateChanged(_ newState: MirroringSessionState, epoch: UInt64) {
        guard epoch == sessionEpoch else { return }
        switch newState {
        case .idle, .bootingGRPC, .connecting, .reconnecting:
            hoverOverlay.updateStatus(.bootingOrReconnecting)
        case .streaming(_, let width, let height):
            isBooting = false
            hoverOverlay.updateStatus(isFlagSecurePreviewRunning ? .flagSecurePreview : .streaming)
            if width > 0, height > 0 {
                updateDeviceDimensions(width: width, height: height)
            }
        case .failed(let reason):
            if isWindowVisible {
                scheduleReconnectIfAppropriate(reason: reason, epoch: epoch)
            } else {
                hoverOverlay.updateStatus(.idleOrError)
            }
        case .stopped:
            hoverOverlay.updateStatus(.idleOrError)
        }
    }

    private func handleFirstVideoFrameRendered(epoch: UInt64) {
        guard epoch == sessionEpoch else { return }
        hasReceivedFirstVideoFrame = true
        isBooting = false
        stopBootGRPCPolling()
        if !isFlagSecurePreviewRunning {
            videoView.setBootOrFallbackImage(nil)
            hoverOverlay.updateStatus(.streaming)
        }
    }

    private var reconnectScheduledEpoch: UInt64 = 0
    private var bootPollingGen: UInt64 = 0
    private var flagSecureFrameGen: UInt64 = 0

    private func scheduleReconnectIfAppropriate(reason: String, epoch: UInt64) {
        guard epoch == sessionEpoch, isWindowVisible, !isProtectedAVD else { return }
        guard reconnectScheduledEpoch != epoch else { return }
        reconnectScheduledEpoch = epoch
        guard reconnectAttempt < 4 else {
            hoverOverlay.updateStatus(.idleOrError)
            showInlineToast(
                L10n.tr("画面连接中断：\(reason)", "Mirror stream disconnected: \(reason)"),
                isWarning: true
            )
            return
        }
        reconnectAttempt += 1
        let delayMs = 500 * (1 << (reconnectAttempt - 1)) // 500ms, 1s, 2s, 4s
        hoverOverlay.updateStatus(.bootingOrReconnecting)
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self, self.sessionEpoch == epoch, self.isWindowVisible else { return }
            await self.startNewScrcpySession()
        }
    }

    private func teardownStreamingResources(clearDisplayedFrame: Bool) {
        sessionEpoch &+= 1
        isBooting = false
        reconnectTask?.cancel()
        reconnectTask = nil
        stopBootGRPCPolling()
        stopFlagSecureMonitoring()
        stopFlagSecureFramePolling()
        isFlagSecureOnScreen = false
        isManualFlagSecurePreviewActive = false
        flagSecureBanner.setMode(.hidden)

        if let activeSession = session {
            session = nil
            videoView.session = nil
            activeSession.videoDecoder.attachDisplayLayer(nil)
            Task {
                await activeSession.stop()
            }
        }
        if clearDisplayedFrame {
            videoView.setBootOrFallbackImage(nil)
            videoView.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
    }

    // MARK: - Boot gRPC Framebuffer Polling (220ms)

    private var shouldThrottleForOcclusion: Bool {
        cachedPreferences.throttleWhenOccluded && isWindowOccluded
    }

    private func startBootGRPCPollingIfNeeded() {
        guard bootPollingTask == nil, !hasReceivedFirstVideoFrame, !isProtectedAVD else { return }
        bootPollingGen &+= 1
        let myGen = bootPollingGen
        bootPollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                if self.hasReceivedFirstVideoFrame {
                    break
                }
                if self.isWindowVisible && !self.shouldThrottleForOcclusion {
                    if let pngData = try? await self.service.fetchGRPCScreenshotPNG(avdName: self.avdName, timeout: 2.0),
                       !Task.isCancelled,
                       !self.hasReceivedFirstVideoFrame,
                       let image = NSImage(data: pngData) {
                        self.videoView.setBootOrFallbackImage(image)
                        if let rep = image.representations.first,
                           rep.pixelsWide > 0, rep.pixelsHigh > 0,
                           self.session == nil {
                            self.updateDeviceDimensions(width: rep.pixelsWide, height: rep.pixelsHigh)
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(220))
            }
            if let self, self.bootPollingGen == myGen {
                self.bootPollingTask = nil
            }
        }
    }

    private func stopBootGRPCPolling() {
        bootPollingGen &+= 1
        bootPollingTask?.cancel()
        bootPollingTask = nil
    }

    // MARK: - FLAG_SECURE Detection (2.0s) & Temporary 5fps gRPC Preview

    private var isFlagSecurePreviewRunning: Bool {
        flagSecureFrameTask != nil
    }

    private func startFlagSecureMonitoring() {
        stopFlagSecureMonitoring()
        guard !isProtectedAVD else { return }
        flagSecureMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { break }
                guard self.session != nil, self.isWindowVisible, !self.shouldThrottleForOcclusion else {
                    continue
                }
                let isSecure = await self.service.detectFlagSecureOnScreen(avdName: self.avdName)
                guard !Task.isCancelled, self.session != nil else { break }
                self.handleFlagSecureDetectionResult(isSecure)
            }
        }
    }

    private func stopFlagSecureMonitoring() {
        flagSecureMonitorTask?.cancel()
        flagSecureMonitorTask = nil
    }

    private func handleFlagSecureDetectionResult(_ detected: Bool) {
        let wasSecure = isFlagSecureOnScreen
        isFlagSecureOnScreen = detected

        if detected {
            applyFlagSecurePolicyForCurrentState()
        } else if wasSecure {
            // Left FLAG_SECURE screen: auto-revert immediately to 60fps scrcpy!
            let wasPreviewing = isFlagSecurePreviewRunning
            isManualFlagSecurePreviewActive = false
            stopFlagSecureFramePolling()
            flagSecureBanner.setMode(.hidden)
            if hasReceivedFirstVideoFrame {
                videoView.setBootOrFallbackImage(nil)
            }
            hoverOverlay.updateStatus(session != nil ? .streaming : .bootingOrReconnecting)
            if wasPreviewing {
                session?.sendControl(.resetVideo)
            }
        }
    }

    private func applyFlagSecurePolicyForCurrentState() {
        let policy = preferencesProvider().flagSecurePolicy
        switch policy {
        case .bannerPrompt:
            flagSecureBanner.setMode(.promptBanner(previewActive: isManualFlagSecurePreviewActive))
            if isManualFlagSecurePreviewActive {
                startFlagSecureFramePolling()
                hoverOverlay.updateStatus(.flagSecurePreview)
            } else {
                stopFlagSecureFramePolling()
                if hasReceivedFirstVideoFrame {
                    videoView.setBootOrFallbackImage(nil)
                }
                hoverOverlay.updateStatus(.streaming)
            }
        case .autoFallback:
            flagSecureBanner.setMode(.passiveAutoFallback)
            startFlagSecureFramePolling()
            hoverOverlay.updateStatus(.flagSecurePreview)
        case .stayBlank:
            isManualFlagSecurePreviewActive = false
            stopFlagSecureFramePolling()
            if hasReceivedFirstVideoFrame {
                videoView.setBootOrFallbackImage(nil)
            }
            flagSecureBanner.setMode(.passiveStayBlank)
            hoverOverlay.updateStatus(.streaming)
        }
    }

    private func toggleManualFlagSecurePreview() {
        guard isFlagSecureOnScreen else { return }
        isManualFlagSecurePreviewActive.toggle()
        applyFlagSecurePolicyForCurrentState()
        if !isManualFlagSecurePreviewActive {
            session?.sendControl(.resetVideo)
        }
    }

    private func startFlagSecureFramePolling() {
        guard flagSecureFrameTask == nil, !isProtectedAVD else { return }
        flagSecureFrameGen &+= 1
        let myGen = flagSecureFrameGen
        flagSecureFrameTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                if self.isWindowVisible && !self.shouldThrottleForOcclusion {
                    if let pngData = try? await self.service.fetchGRPCScreenshotPNG(avdName: self.avdName, timeout: 2.0),
                       !Task.isCancelled,
                       self.isFlagSecureOnScreen,
                       let image = NSImage(data: pngData) {
                        self.videoView.setBootOrFallbackImage(image)
                    }
                }
                // 5 fps temporary framebuffer preview
                try? await Task.sleep(for: .milliseconds(200))
            }
            if let self, self.flagSecureFrameGen == myGen {
                self.flagSecureFrameTask = nil
            }
        }
    }

    private func stopFlagSecureFramePolling() {
        flagSecureFrameGen &+= 1
        flagSecureFrameTask?.cancel()
        flagSecureFrameTask = nil
    }

    // MARK: - Occlusion Throttling Helpers

    private func pausePollingForOcclusion() {
        stopBootGRPCPolling()
        stopFlagSecureFramePolling()
    }

    private func resumePollingAfterOcclusion() {
        if !hasReceivedFirstVideoFrame && (isBooting || session != nil) {
            startBootGRPCPollingIfNeeded()
        }
        if isFlagSecureOnScreen {
            applyFlagSecurePolicyForCurrentState()
        }
    }

    // MARK: - Dynamic Aspect Ratio & Rotation Animation

    private func updateDeviceDimensions(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        guard width != currentDeviceWidth || height != currentDeviceHeight else { return }

        currentDeviceWidth = width
        currentDeviceHeight = height

        let isLandscape = width > height
        let cornerRadius: CGFloat = isLandscape ? 18 : 26
        rootContainer.layer?.cornerRadius = cornerRadius
        videoView.setCornerRadius(cornerRadius)

        guard let window else { return }
        let ratio = CGFloat(width) / CGFloat(height)
        window.contentAspectRatio = NSSize(width: width, height: height)
        window.contentMinSize = isLandscape ? NSSize(width: 420, height: 240) : NSSize(width: 240, height: 420)

        let oldFrame = window.frame
        let currentArea = max(oldFrame.width * oldFrame.height, 360 * 800)
        var targetWidth = sqrt(currentArea * ratio)
        var targetHeight = targetWidth / ratio

        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = visibleFrame.width * 0.88
        let maxH = visibleFrame.height * 0.90
        if targetWidth > maxW {
            targetWidth = maxW
            targetHeight = targetWidth / ratio
        }
        if targetHeight > maxH {
            targetHeight = maxH
            targetWidth = targetHeight * ratio
        }

        targetWidth = max(targetWidth, window.contentMinSize.width)
        targetHeight = max(targetHeight, window.contentMinSize.height)

        var newOriginX = oldFrame.midX - targetWidth * 0.5
        var newOriginY = oldFrame.midY - targetHeight * 0.5
        newOriginX = min(max(newOriginX, visibleFrame.minX + 12), visibleFrame.maxX - targetWidth - 12)
        newOriginY = min(max(newOriginY, visibleFrame.minY + 12), visibleFrame.maxY - targetHeight - 12)

        let newFrame = NSRect(
            x: round(newOriginX),
            y: round(newOriginY),
            width: round(targetWidth),
            height: round(targetHeight)
        )
        window.setFrame(newFrame, display: true, animate: true)
    }

    // MARK: - Popover & Toolbar Actions

    private func toggleControlsPopover(relativeTo anchor: NSView) {
        if controlsPopover.isShown {
            controlsPopover.performClose(nil)
            return
        }
        if let player = session?.audioPlayer {
            popoverModel.isMuted = player.isMuted
            popoverModel.volume = Double(player.volume)
        }
        controlsPopover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    private func presentInstallAPKPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.title = L10n.tr("选择要安装的 APK", "Choose APK to Install")
        if let apkType = UTType(filenameExtension: "apk") {
            panel.allowedContentTypes = [apkType]
        }
        guard let window else {
            if panel.runModal() == .OK, !panel.urls.isEmpty {
                actions.onInstallAPK(avdName, panel.urls)
            }
            return
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, !panel.urls.isEmpty else { return }
            Task { @MainActor in
                self.actions.onInstallAPK(self.avdName, panel.urls)
            }
        }
    }

    private func pushMacClipboardToDevice() {
        if session != nil {
            videoView.paste(nil)
            return
        }
        guard !isProtectedAVD else { return }
        let service = self.service
        let avdName = self.avdName
        Task { @MainActor [weak self] in
            do {
                _ = try await service.pasteFromMacClipboard(avdName: avdName)
                self?.showInlineToast(
                    L10n.tr("已推送 Mac 剪贴板", "Pushed Mac clipboard"),
                    isWarning: false
                )
            } catch {
                self?.showInlineToast(error.localizedDescription, isWarning: true)
            }
        }
    }

    private func stopInstanceAndClose() {
        guard !isProtectedAVD else { return }
        teardownStreamingResources(clearDisplayedFrame: true)
        hoverOverlay.cancelPendingTimers()
        isProgrammaticClose = true
        window?.close()
        isProgrammaticClose = false
        actions.onStopInstance(avdName)
        onWindowDidClose?(avdName)
    }

    // MARK: - NSPopoverDelegate

    func popoverWillShow(_ notification: Notification) {
        hoverOverlay.setPopoverLocked(true)
    }

    func popoverDidClose(_ notification: Notification) {
        hoverOverlay.setPopoverLocked(false)
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isProgrammaticClose {
            return true
        }
        controlsPopover.performClose(nil)

        let optionHeld = NSEvent.modifierFlags.contains(.option)
        let closeBehavior = preferencesProvider().closeBehavior

        if optionHeld || closeBehavior == .stopInstance {
            if isProtectedAVD {
                // Protected AVD hard safety boundary: hide only, never stop destructively
                teardownStreamingResources(clearDisplayedFrame: false)
                hoverOverlay.cancelPendingTimers()
                sender.orderOut(nil)
                actions.onToast(
                    L10n.tr(
                        "受保护实例 \(displayName) 仅隐藏窗口，不执行关机",
                        "Protected AVD \(displayName) hidden without stopping"
                    ),
                    true
                )
                onWindowDidHide?(avdName)
                return false
            }

            teardownStreamingResources(clearDisplayedFrame: true)
            hoverOverlay.cancelPendingTimers()
            actions.onStopInstance(avdName)
            onWindowDidClose?(avdName)
            return true
        }

        // Default `.hideKeepRunning`: hide window & free mirroring CPU while keeping AVD alive in background
        teardownStreamingResources(clearDisplayedFrame: false)
        hoverOverlay.cancelPendingTimers()
        sender.orderOut(nil)
        actions.onToast(
            L10n.tr(
                "已隐藏 \(displayName) 镜像窗口（实例仍在后台运行；按住 Option 关闭可关机）",
                "Hidden \(displayName) window (still running in background; Option-click close to stop)"
            ),
            false
        )
        onWindowDidHide?(avdName)
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        window?.makeFirstResponder(videoView)
        hoverOverlay.syncTrafficLightsAlpha(animated: false)
        onWindowDidBecomeKey?(avdName)
    }

    func windowDidResignKey(_ notification: Notification) {
        onWindowDidResignKey?(avdName)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        let nowVisible = window.occlusionState.contains(.visible)
        let wasOccluded = isWindowOccluded
        isWindowOccluded = !nowVisible

        guard preferencesProvider().throttleWhenOccluded else { return }
        if !nowVisible {
            pausePollingForOcclusion()
        } else if wasOccluded {
            resumePollingAfterOcclusion()
            session?.sendControl(.resetVideo)
        }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        hoverOverlay.syncTrafficLightsAlpha(animated: false)
        session?.sendControl(.resetVideo)
    }

    func windowDidResize(_ notification: Notification) {
        hoverOverlay.syncTrafficLightsAlpha(animated: false)
    }
}
