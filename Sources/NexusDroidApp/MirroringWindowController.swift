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

    private static let shortcutModifierMask: NSEvent.ModifierFlags = [.command, .shift, .option, .control]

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
        let flags = event.modifierFlags.intersection(Self.shortcutModifierMask)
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

// MARK: - Non-Interactive Frosted Shell Backdrop

private final class ShellBackdropEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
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

// MARK: - Hover Icon Button (AppKit SF Symbol Button)

@MainActor
private final class HoverBarIconButton: NSButton {
    private var trackingAreaRef: NSTrackingArea?
    private let symbolPointSize: CGFloat
    private var isHovered = false {
        didSet { updateBackground() }
    }

    init(
        symbolName: String,
        tooltip: String,
        size: CGFloat = 24,
        pointSize: CGFloat = 12,
        target: AnyObject?,
        action: Selector?
    ) {
        self.symbolPointSize = pointSize
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = size >= 28 ? 7 : 6
        layer?.masksToBounds = true
        setSymbol(name: symbolName, tooltip: tooltip, tintColor: .labelColor)
        self.target = target
        self.action = action

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSymbol(name: String, tooltip: String, tintColor: NSColor = .labelColor) {
        toolTip = tooltip
        setAccessibilityTitle(tooltip)
        let config = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .semibold)
        image = NSImage(systemSymbolName: name, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(config)
        contentTintColor = tintColor
    }

    override var isEnabled: Bool {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.35
            if !isEnabled {
                isHovered = false
            }
        }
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
        guard isEnabled else { return }
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    private func updateBackground() {
        layer?.backgroundColor = isHovered
            ? NSColor.labelColor.withAlphaComponent(0.16).cgColor
            : NSColor.clear.cgColor
    }
}

// MARK: - Optional Integrated Right Quick Rail (`46pt` Frosted Vertical Bar)

@MainActor
private final class RightQuickRailView: NSVisualEffectView {
    var onHardwareAction: ((DeviceHardwareAction) -> Void)?
    var onToggleMute: (() -> Void)?
    var onScreenshot: (() -> Void)?
    var onToggleRecording: (() -> Void)?
    var onPaste: (() -> Void)?

    private let scrollView = NSScrollView()
    private let stackView = NSStackView()

    private lazy var backButton = makeButton("chevron.left", L10n.tr("返回 (⌘[)", "Back (⌘[)"), #selector(handleBack))
    private lazy var homeButton = makeButton("house", L10n.tr("主页 (⌘1)", "Home (⌘1)"), #selector(handleHome))
    private lazy var recentsButton = makeButton("square.stack", L10n.tr("多任务 (⌘2)", "Recents (⌘2)"), #selector(handleRecents))
    private lazy var powerButton = makeButton("power", L10n.tr("电源", "Power"), #selector(handlePower))
    private lazy var volUpButton = makeButton("speaker.plus", L10n.tr("音量+", "Volume Up"), #selector(handleVolUp))
    private lazy var volDownButton = makeButton("speaker.minus", L10n.tr("音量-", "Volume Down"), #selector(handleVolDown))
    private lazy var rotateButton = makeButton("rotate.right", L10n.tr("旋转", "Rotate"), #selector(handleRotate))
    private lazy var muteButton = makeButton("speaker.wave.2", L10n.tr("静音本窗口", "Mute Window"), #selector(handleMute))
    private lazy var screenshotButton = makeButton("camera.on.rectangle", L10n.tr("截屏并复制", "Screenshot to Clipboard"), #selector(handleScreenshot))
    private lazy var recordButton = makeButton("record.circle", L10n.tr("开始录屏", "Start Recording"), #selector(handleRecord))
    private lazy var pasteButton = makeButton("doc.on.clipboard", L10n.tr("推送 Mac 剪贴板", "Push Mac Clipboard"), #selector(handlePaste))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        setupLayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func makeButton(_ symbol: String, _ tooltip: String, _ action: Selector) -> HoverBarIconButton {
        HoverBarIconButton(
            symbolName: symbol,
            tooltip: tooltip,
            size: 28,
            pointSize: 12.5,
            target: self,
            action: action
        )
    }

    private func makeSeparator() -> NSView {
        let sep = NSView()
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.wantsLayer = true
        sep.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        NSLayoutConstraint.activate([
            sep.widthAnchor.constraint(equalToConstant: 24),
            sep.heightAnchor.constraint(equalToConstant: 1)
        ])
        return sep
    }

    private func setupLayout() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let documentView = NSView()
        documentView.translatesAutoresizingMaskIntoConstraints = false

        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.orientation = .vertical
        stackView.alignment = .centerX
        stackView.spacing = 6

        for view: NSView in [
            backButton,
            homeButton,
            recentsButton,
            makeSeparator(),
            powerButton,
            volUpButton,
            volDownButton,
            rotateButton,
            makeSeparator(),
            muteButton,
            screenshotButton,
            recordButton,
            pasteButton
        ] {
            stackView.addArrangedSubview(view)
        }

        documentView.addSubview(stackView)
        scrollView.documentView = documentView
        addSubview(scrollView)

        let minHeightConstraint = documentView.heightAnchor.constraint(greaterThanOrEqualTo: scrollView.heightAnchor)
        minHeightConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),

            documentView.widthAnchor.constraint(equalTo: scrollView.widthAnchor),
            minHeightConstraint,

            stackView.centerXAnchor.constraint(equalTo: documentView.centerXAnchor),
            stackView.centerYAnchor.constraint(equalTo: documentView.centerYAnchor),
            stackView.topAnchor.constraint(greaterThanOrEqualTo: documentView.topAnchor, constant: 4),
            stackView.bottomAnchor.constraint(lessThanOrEqualTo: documentView.bottomAnchor, constant: -4)
        ])
    }

    func setMuted(_ muted: Bool, audioAvailable: Bool) {
        muteButton.isEnabled = audioAvailable
        muteButton.setSymbol(
            name: muted ? "speaker.slash.fill" : "speaker.wave.2",
            tooltip: muted ? L10n.tr("取消静音", "Unmute") : L10n.tr("静音本窗口", "Mute Window"),
            tintColor: muted ? .systemOrange : .labelColor
        )
    }

    func setRecording(_ recording: Bool) {
        recordButton.setSymbol(
            name: recording ? "stop.circle.fill" : "record.circle",
            tooltip: recording ? L10n.tr("停止录屏", "Stop Recording") : L10n.tr("开始录屏", "Start Recording"),
            tintColor: recording ? .systemRed : .labelColor
        )
    }

    func setProtectedAVD(_ protected: Bool) {
        let mutatingButtons = [
            backButton, homeButton, recentsButton,
            powerButton, volUpButton, volDownButton, rotateButton,
            recordButton, pasteButton
        ]
        for btn in mutatingButtons {
            btn.isEnabled = !protected
        }
    }

    @objc private func handleBack() { onHardwareAction?(.back) }
    @objc private func handleHome() { onHardwareAction?(.home) }
    @objc private func handleRecents() { onHardwareAction?(.recents) }
    @objc private func handlePower() { onHardwareAction?(.power) }
    @objc private func handleVolUp() { onHardwareAction?(.volumeUp) }
    @objc private func handleVolDown() { onHardwareAction?(.volumeDown) }
    @objc private func handleRotate() { onHardwareAction?(.rotate) }
    @objc private func handleMute() { onToggleMute?() }
    @objc private func handleScreenshot() { onScreenshot?() }
    @objc private func handleRecord() { onToggleRecording?() }
    @objc private func handlePaste() { onPaste?() }
}

// MARK: - Strict AppKit Hover Reveal Overlay (`HoverRevealStateMachine` + `NSTrackingArea`)

/// Full-window transparent overlay tracking top-edge pointer hover via AppKit `NSTrackingArea`
/// and `HoverRevealStateMachine` (ZERO SwiftUI `.onHover`!).
/// Coordinates the Apple `iPhone Mirroring` upward-extending `38pt` top shell & frosted chrome backdrop
/// so Android's status bar has 0.0px occlusion, and passes every click straight through (`hitTest -> nil`)
/// when hidden or outside the `38pt` top bar.
@MainActor
private final class HoverRevealOverlayView: NSView {
    static let barHeight: CGFloat = MirroringWindowController.topShellHeight

    var onBack: (() -> Void)?
    var onHome: (() -> Void)?
    var onRecents: (() -> Void)?
    var onToggleControlsPopover: ((NSView) -> Void)?

    weak var chromeShellView: NSView?

    private var stateMachine = HoverRevealStateMachine()
    private var trackingAreaRef: NSTrackingArea?
    private var showTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var dragEndMonitorTask: Task<Void, Never>?
    private nonisolated(unsafe) var dragMouseUpMonitor: Any?

    private var isPopoverLocked = false
    private var isDraggingBar = false
    private var isBarVisible = false

    private let barView = NSView()
    private let hairlineView = NSView()
    private let statusDotView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let buttonsStack = NSStackView()
    private var titleCenterYConstraint: NSLayoutConstraint?
    private var buttonsCenterYConstraint: NSLayoutConstraint?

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
        dragEndMonitorTask?.cancel()
        if let monitor = dragMouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            dragMouseUpMonitor = nil
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            cancelPendingTimers()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func layout() {
        super.layout()
        alignTopBarWithTrafficLights()
    }

    private func setupTopBar() {
        barView.translatesAutoresizingMaskIntoConstraints = false
        barView.appearance = NSAppearance(named: .darkAqua)
        barView.wantsLayer = true
        barView.alphaValue = 0.0

        hairlineView.translatesAutoresizingMaskIntoConstraints = false
        hairlineView.wantsLayer = true
        hairlineView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor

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

        let titleCY = titleCluster.centerYAnchor.constraint(equalTo: barView.centerYAnchor, constant: 0)
        let buttonsCY = buttonsStack.centerYAnchor.constraint(equalTo: barView.centerYAnchor, constant: 0)
        self.titleCenterYConstraint = titleCY
        self.buttonsCenterYConstraint = buttonsCY

        NSLayoutConstraint.activate([
            barView.leadingAnchor.constraint(equalTo: leadingAnchor),
            barView.trailingAnchor.constraint(equalTo: trailingAnchor),
            barView.topAnchor.constraint(equalTo: topAnchor),
            barView.heightAnchor.constraint(equalToConstant: Self.barHeight),

            hairlineView.leadingAnchor.constraint(equalTo: barView.leadingAnchor, constant: MirroringWindowController.bezelInset),
            hairlineView.trailingAnchor.constraint(equalTo: barView.trailingAnchor, constant: -MirroringWindowController.bezelInset),
            hairlineView.bottomAnchor.constraint(equalTo: barView.bottomAnchor),
            hairlineView.heightAnchor.constraint(equalToConstant: 1),

            statusDotView.widthAnchor.constraint(equalToConstant: 7),
            statusDotView.heightAnchor.constraint(equalToConstant: 7),

            // Left 72pt reserved for native red/yellow/green traffic lights
            titleCluster.leadingAnchor.constraint(greaterThanOrEqualTo: barView.leadingAnchor, constant: 72),
            titleCluster.trailingAnchor.constraint(lessThanOrEqualTo: buttonsStack.leadingAnchor, constant: -8),
            titleCY,
            centerTitleX,

            buttonsStack.trailingAnchor.constraint(equalTo: barView.trailingAnchor, constant: -8),
            buttonsCY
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

    private func distanceFromPhoneTop(for localPoint: NSPoint) -> CGFloat {
        // Phone card starts `topShellHeight` (38pt) below the top of `rootContainer` (`bounds.maxY`).
        // Pointer inside the 38pt upward shell yields negative distance (-38...0) -> immediate reveal / stay open.
        (bounds.maxY - Self.barHeight) - localPoint.y
    }

    private func syncRevealLock() {
        let locked = isPopoverLocked || isDraggingBar
        let action = stateMachine.handleLockChanged(locked)
        applyStateMachineAction(action)
        if !locked, let window {
            let pointInWindow = window.mouseLocationOutsideOfEventStream
            let localPoint = convert(pointInWindow, from: nil)
            let inside = bounds.contains(localPoint)
            let distance = distanceFromPhoneTop(for: localPoint)
            let postUnlockAction = stateMachine.handlePointerMoved(
                distanceFromTop: distance,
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
        stopDragMonitor()
        isDraggingBar = false
        syncRevealLock()
    }

    /// Aligns the top bar's title cluster and action buttons vertically to match the exact center Y
    /// of AppKit's native red/yellow/green traffic lights.
    func alignTopBarWithTrafficLights() {
        guard let closeBtn = window?.standardWindowButton(.closeButton),
              let btnSuperview = closeBtn.superview,
              barView.bounds.height > 0 else {
            return
        }
        let rectInWindow = btnSuperview.convert(closeBtn.frame, to: nil)
        let rectInBar = barView.convert(rectInWindow, from: nil)
        guard rectInBar.height > 0 else { return }

        // In non-flipped view coordinates, `maxY` is top; AutoLayout `centerY` positive constant moves downward.
        let trafficCenterFromTop = barView.bounds.maxY - rectInBar.midY
        let offset = trafficCenterFromTop - (barView.bounds.height * 0.5)
        let clampedOffset = min(max(offset, -8), 8)
        titleCenterYConstraint?.constant = clampedOffset
        buttonsCenterYConstraint?.constant = clampedOffset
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
        let distance = distanceFromPhoneTop(for: local)
        let insideBounds = bounds.contains(local)
        let action = stateMachine.handlePointerMoved(distanceFromTop: distance, insideBounds: insideBounds)
        applyStateMachineAction(action)
    }

    /// Non-starving state machine dispatcher (`R21-P1-04`): continuous 60–120Hz `mouseMoved` events
    /// never cancel and restart an already-scheduled show or hide countdown.
    private func applyStateMachineAction(_ action: HoverRevealStateMachine.Action) {
        switch action {
        case .none:
            break
        case .showImmediately:
            showTask?.cancel()
            showTask = nil
            hideTask?.cancel()
            hideTask = nil
            setChromeVisible(true, animated: true)
        case .scheduleShow(let delayMs):
            hideTask?.cancel()
            hideTask = nil
            guard showTask == nil else { return }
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
            guard hideTask == nil else { return }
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
            showTask?.cancel()
            showTask = nil
            hideTask?.cancel()
            hideTask = nil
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

        alignTopBarWithTrafficLights()

        if visible {
            for btn in trafficButtons {
                btn.isHidden = false
            }
        }

        if !animated {
            barView.alphaValue = targetAlpha
            chromeShellView?.alphaValue = targetAlpha
            for btn in trafficButtons {
                btn.alphaValue = targetAlpha
                btn.isHidden = !visible
            }
            window?.invalidateShadow()
            return
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = visible ? 0.16 : 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: visible ? .easeOut : .easeInEaseOut)
            barView.animator().alphaValue = targetAlpha
            chromeShellView?.animator().alphaValue = targetAlpha
            for btn in trafficButtons {
                btn.animator().alphaValue = targetAlpha
            }
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.isBarVisible {
                    for btn in [
                        self.window?.standardWindowButton(.closeButton),
                        self.window?.standardWindowButton(.miniaturizeButton),
                        self.window?.standardWindowButton(.zoomButton)
                    ].compactMap({ $0 }) {
                        btn.isHidden = true
                    }
                }
                self.window?.invalidateShadow()
            }
        })
        window?.invalidateShadow()
    }

    // MARK: - Hit Testing & Top-Bar Window Dragging

    override func hitTest(_ point: NSPoint) -> NSView? {
        // When hidden, pass every click straight through to the phone screen!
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
        // Otherwise handle window drag in the 38pt upward shell header
        return self
    }

    override func mouseDown(with event: NSEvent) {
        guard isBarVisible else {
            super.mouseDown(with: event)
            return
        }
        beginBarDragLock()
        window?.performDrag(with: event)
    }

    /// Keeps `isDraggingBar` locked across asynchronous `NSWindow.performDrag(with:)` until
    /// left mouse button is actually released (`R21-P1-04`).
    private func beginBarDragLock() {
        stopDragMonitor()
        isDraggingBar = true
        syncRevealLock()

        dragMouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            self?.finishBarDragLock()
            return event
        }

        dragEndMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled, let self else { break }
                if (NSEvent.pressedMouseButtons & 1) == 0 {
                    self.finishBarDragLock()
                    break
                }
            }
        }
    }

    private func finishBarDragLock() {
        guard isDraggingBar else {
            stopDragMonitor()
            return
        }
        stopDragMonitor()
        isDraggingBar = false
        syncRevealLock()
    }

    private func stopDragMonitor() {
        dragEndMonitorTask?.cancel()
        dragEndMonitorTask = nil
        if let monitor = dragMouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            dragMouseUpMonitor = nil
        }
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
        appearance = NSAppearance(named: .darkAqua)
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
        appearance = NSAppearance(named: .darkAqua)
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
    var showRightQuickRail: Bool = false

    init(
        displayName: String,
        isProtectedAVD: Bool,
        isMuted: Bool,
        volume: Double,
        audioAvailable: Bool,
        showRightQuickRail: Bool
    ) {
        self.displayName = displayName
        self.isProtectedAVD = isProtectedAVD
        self.isMuted = isMuted
        self.volume = volume
        self.audioAvailable = audioAvailable
        self.showRightQuickRail = showRightQuickRail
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
    let onToggleRightQuickRail: () -> Void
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
                    label: L10n.tr("电源", "Power"),
                    disabled: model.isProtectedAVD
                ) { onHardwareAction(.power) }

                popoverIconTile(
                    icon: "speaker.minus",
                    label: L10n.tr("音量-", "Vol-"),
                    disabled: model.isProtectedAVD
                ) { onHardwareAction(.volumeDown) }

                popoverIconTile(
                    icon: "speaker.plus",
                    label: L10n.tr("音量+", "Vol+"),
                    disabled: model.isProtectedAVD
                ) { onHardwareAction(.volumeUp) }

                popoverIconTile(
                    icon: "rotate.right",
                    label: L10n.tr("旋转", "Rotate"),
                    disabled: model.isProtectedAVD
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
                    .focusEffectDisabled()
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
                    tint: model.isRecording ? .red : nil,
                    disabled: model.isProtectedAVD
                ) { onToggleRecording() }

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
                    title: L10n.tr("推送 Mac 剪贴板", "Push Mac Clipboard"),
                    disabled: model.isProtectedAVD
                ) { onPushClipboard() }
            }

            Divider()

            // Layout, Window Fallback & Stop Instance
            VStack(spacing: 2) {
                popoverRowButton(
                    icon: "sidebar.right",
                    title: L10n.tr("右侧快捷栏", "Right Quick Rail"),
                    trailingBadge: model.showRightQuickRail ? L10n.tr("开", "On") : L10n.tr("关", "Off"),
                    trailingHighlighted: model.showRightQuickRail
                ) { onToggleRightQuickRail() }

                popoverRowButton(
                    icon: "macwindow.on.rectangle",
                    title: L10n.tr("切换到经典 Qt 窗口", "Switch to Classic Qt Window"),
                    disabled: model.isProtectedAVD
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
        .frame(width: 268)
    }

    private func popoverIconTile(
        icon: String,
        label: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(disabled ? Color.secondary.opacity(0.45) : Color.primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(disabled)
    }

    private func popoverRowButton(
        icon: String,
        title: String,
        tint: Color? = nil,
        disabled: Bool = false,
        trailingBadge: String? = nil,
        trailingHighlighted: Bool = false,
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
                if let trailingBadge {
                    Text(trailingBadge)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(trailingHighlighted ? Color.accentColor : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            (trailingHighlighted ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.07)),
                            in: Capsule()
                        )
                } else if disabled && model.isProtectedAVD {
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
        .focusEffectDisabled()
        .disabled(disabled)
    }
}

// MARK: - MirroringWindowController

/// Controls a single native Apple `iPhone Mirroring`-style `NSWindow` for one Android Emulator instance.
@MainActor
final class MirroringWindowController: NSWindowController, NSWindowDelegate, NSPopoverDelegate {
    // True Apple `iPhone Mirroring` upward-extending zero-occlusion shell constants
    static let topShellHeight: CGFloat = 38
    static let bezelInset: CGFloat = 6
    static let rightRailWidth: CGFloat = 46
    static let rightRailGap: CGFloat = 4

    static func defaultInitialWindowSize(
        showRightQuickRail: Bool,
        visibleFrame: NSRect = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    ) -> NSSize {
        let hInset = bezelInset * 2 + (showRightQuickRail ? (rightRailWidth + rightRailGap) : 0)
        let vInset = topShellHeight + bezelInset
        let maxPhoneH = max(420, floor(visibleFrame.height * 0.88) - vInset)
        let phoneH = min(800, maxPhoneH)
        let phoneW = round(phoneH * (720.0 / 1600.0))
        return NSSize(width: phoneW + hInset, height: phoneH + vInset)
    }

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
    var onWindowDidMiniaturize: ((String) -> Void)?
    var onWindowDidClose: ((String) -> Void)?

    // UI Components
    private let rootContainer = NSView()
    private let chromeShellView = ShellBackdropEffectView()
    private let phoneContainerView = NSView()
    private let rightQuickRailView = RightQuickRailView(frame: .zero)
    let videoView = MirroringVideoNSView(frame: .zero)
    private let hoverOverlay = HoverRevealOverlayView(frame: .zero)
    private let flagSecureBanner = FlagSecureBannerView(frame: .zero)
    private let toastPill = MirroringToastPillView(frame: .zero)
    private let controlsPopover = NSPopover()
    private var popoverModel: MirroringControlsPopoverModel

    private var phoneTrailingConstraint: NSLayoutConstraint?
    private var isRightQuickRailVisible: Bool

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

    private var horizontalChromeInset: CGFloat {
        Self.bezelInset * 2 + (isRightQuickRailVisible ? (Self.rightRailWidth + Self.rightRailGap) : 0)
    }

    private var verticalChromeInset: CGFloat {
        Self.topShellHeight + Self.bezelInset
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
        self.isRightQuickRailVisible = prefs.showRightQuickRail
        self.actions = actions
        self.popoverModel = MirroringControlsPopoverModel(
            displayName: displayName,
            isProtectedAVD: isProtected,
            isMuted: !prefs.enableAudio,
            volume: 1.0,
            audioAvailable: prefs.enableAudio,
            showRightQuickRail: prefs.showRightQuickRail
        )

        let screenVisible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let initialSize = Self.defaultInitialWindowSize(
            showRightQuickRail: prefs.showRightQuickRail,
            visibleFrame: screenVisible
        )
        let origin = initialOrigin ?? NSPoint(
            x: round(screenVisible.midX - initialSize.width * 0.5),
            y: round(screenVisible.midY - initialSize.height * 0.5)
        )
        let window = MirroringNSWindow(
            avdName: avdName,
            contentRect: NSRect(origin: origin, size: initialSize)
        )
        window.title = displayName

        super.init(window: window)
        window.delegate = self
        window.onQuickShortcut = { [weak self] action in
            self?.sendHardwareAction(action)
        }

        updateWindowMinSize(for: window)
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
        // Transparent root container so idle mode shows ONLY the clean phone card (+ optional right rail)
        rootContainer.wantsLayer = true
        rootContainer.layer?.backgroundColor = NSColor.clear.cgColor
        rootContainer.layer?.masksToBounds = false

        // Bottom layer: Apple `iPhone Mirroring` upward-extending frosted shell backdrop (alpha 0 <-> 1 on hover)
        chromeShellView.translatesAutoresizingMaskIntoConstraints = false
        chromeShellView.material = .hudWindow
        chromeShellView.blendingMode = .behindWindow
        chromeShellView.state = .active
        chromeShellView.appearance = NSAppearance(named: .darkAqua)
        chromeShellView.wantsLayer = true
        chromeShellView.layer?.masksToBounds = true
        chromeShellView.layer?.cornerRadius = 24
        chromeShellView.layer?.borderWidth = 1.0
        chromeShellView.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        chromeShellView.alphaValue = 0.0

        // Middle layer: Phone screen card pinned BELOW the 38pt top shell (0.0px status-bar overlap!)
        phoneContainerView.translatesAutoresizingMaskIntoConstraints = false
        phoneContainerView.wantsLayer = true
        phoneContainerView.layer?.masksToBounds = true
        phoneContainerView.layer?.backgroundColor = NSColor.black.cgColor
        phoneContainerView.layer?.cornerRadius = 22
        phoneContainerView.layer?.borderWidth = 1.0
        phoneContainerView.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        videoView.translatesAutoresizingMaskIntoConstraints = false
        videoView.avdName = avdName
        videoView.isProtectedAVD = isProtectedAVD
        videoView.setCornerRadius(22)
        videoView.onToast = { [weak self] msg, isWarn in
            self?.showInlineToast(msg, isWarning: isWarn)
            self?.actions.onToast(msg, isWarn)
        }
        videoView.onInstallAPK = { [weak self] urls in
            guard let self else { return }
            self.actions.onInstallAPK(self.avdName, urls)
        }
        videoView.onPushFiles = { [weak self] urls, deleteSourceTempFiles in
            guard let self else { return }
            self.actions.onPushFiles(self.avdName, urls, deleteSourceTempFiles)
        }
        videoView.onDeviceDimensionsChanged = { [weak self] w, h in
            self?.updateDeviceDimensions(width: w, height: h)
        }

        // Optional integrated Right Quick Rail (default OFF)
        rightQuickRailView.isHidden = !isRightQuickRailVisible
        rightQuickRailView.alphaValue = isRightQuickRailVisible ? 1.0 : 0.0
        rightQuickRailView.setProtectedAVD(isProtectedAVD)
        rightQuickRailView.setMuted(popoverModel.isMuted, audioAvailable: popoverModel.audioAvailable)
        rightQuickRailView.setRecording(actions.isRecordingProvider(avdName))
        rightQuickRailView.onHardwareAction = { [weak self] action in
            self?.sendHardwareAction(action)
        }
        rightQuickRailView.onToggleMute = { [weak self] in
            guard let self else { return }
            let next = !self.popoverModel.isMuted
            self.popoverModel.isMuted = next
            self.session?.audioPlayer.setMuted(next)
            self.rightQuickRailView.setMuted(next, audioAvailable: self.popoverModel.audioAvailable)
        }
        rightQuickRailView.onScreenshot = { [weak self] in
            guard let self else { return }
            self.actions.onTakeScreenshot(self.avdName, true)
        }
        rightQuickRailView.onToggleRecording = { [weak self] in
            self?.toggleRecordingAndSyncUI()
        }
        rightQuickRailView.onPaste = { [weak self] in
            self?.pushMacClipboardToDevice()
        }

        hoverOverlay.chromeShellView = chromeShellView
        hoverOverlay.onBack = { [weak self] in self?.sendHardwareAction(.back) }
        hoverOverlay.onHome = { [weak self] in self?.sendHardwareAction(.home) }
        hoverOverlay.onRecents = { [weak self] in self?.sendHardwareAction(.recents) }
        hoverOverlay.onToggleControlsPopover = { [weak self] anchor in
            self?.toggleControlsPopover(relativeTo: anchor)
        }

        flagSecureBanner.onTogglePreview = { [weak self] in
            self?.toggleManualFlagSecurePreview()
        }

        phoneContainerView.addSubview(videoView)
        phoneContainerView.addSubview(flagSecureBanner)
        phoneContainerView.addSubview(toastPill)

        rootContainer.addSubview(chromeShellView)
        rootContainer.addSubview(phoneContainerView)
        rootContainer.addSubview(rightQuickRailView)
        rootContainer.addSubview(hoverOverlay)

        let trailingOffset: CGFloat = isRightQuickRailVisible
            ? -(Self.rightRailWidth + Self.rightRailGap + Self.bezelInset)
            : -Self.bezelInset
        let phoneTrailing = phoneContainerView.trailingAnchor.constraint(
            equalTo: rootContainer.trailingAnchor,
            constant: trailingOffset
        )
        self.phoneTrailingConstraint = phoneTrailing

        NSLayoutConstraint.activate([
            chromeShellView.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
            chromeShellView.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
            chromeShellView.topAnchor.constraint(equalTo: rootContainer.topAnchor),
            chromeShellView.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor),

            phoneContainerView.topAnchor.constraint(equalTo: rootContainer.topAnchor, constant: Self.topShellHeight),
            phoneContainerView.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: Self.bezelInset),
            phoneContainerView.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor, constant: -Self.bezelInset),
            phoneTrailing,

            videoView.leadingAnchor.constraint(equalTo: phoneContainerView.leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: phoneContainerView.trailingAnchor),
            videoView.topAnchor.constraint(equalTo: phoneContainerView.topAnchor),
            videoView.bottomAnchor.constraint(equalTo: phoneContainerView.bottomAnchor),

            flagSecureBanner.leadingAnchor.constraint(greaterThanOrEqualTo: phoneContainerView.leadingAnchor, constant: 10),
            flagSecureBanner.trailingAnchor.constraint(lessThanOrEqualTo: phoneContainerView.trailingAnchor, constant: -10),
            flagSecureBanner.centerXAnchor.constraint(equalTo: phoneContainerView.centerXAnchor),
            flagSecureBanner.topAnchor.constraint(equalTo: phoneContainerView.topAnchor, constant: 10),

            toastPill.leadingAnchor.constraint(greaterThanOrEqualTo: phoneContainerView.leadingAnchor, constant: 12),
            toastPill.trailingAnchor.constraint(lessThanOrEqualTo: phoneContainerView.trailingAnchor, constant: -12),
            toastPill.centerXAnchor.constraint(equalTo: phoneContainerView.centerXAnchor),
            toastPill.topAnchor.constraint(equalTo: phoneContainerView.topAnchor, constant: 46),

            rightQuickRailView.topAnchor.constraint(equalTo: phoneContainerView.topAnchor),
            rightQuickRailView.bottomAnchor.constraint(equalTo: phoneContainerView.bottomAnchor),
            rightQuickRailView.leadingAnchor.constraint(equalTo: phoneContainerView.trailingAnchor, constant: Self.rightRailGap),
            rightQuickRailView.widthAnchor.constraint(equalToConstant: Self.rightRailWidth),

            hoverOverlay.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
            hoverOverlay.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
            hoverOverlay.topAnchor.constraint(equalTo: rootContainer.topAnchor),
            hoverOverlay.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor)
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
                guard let self else { return }
                self.session?.audioPlayer.setMuted(muted)
                self.rightQuickRailView.setMuted(muted, audioAvailable: self.popoverModel.audioAvailable)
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
                self?.toggleRecordingAndSyncUI()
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
                guard let self, !self.isProtectedAVD else { return }
                self.controlsPopover.performClose(nil)
                self.pushMacClipboardToDevice()
            },
            onToggleRightQuickRail: { [weak self] in
                guard let self else { return }
                let next = !self.cachedPreferences.showRightQuickRail
                self.popoverModel.showRightQuickRail = next
                self.actions.onToggleRightQuickRail(next)
            },
            onSwitchToClassicQt: { [weak self] in
                guard let self, !self.isProtectedAVD else { return }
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

    private func toggleRecordingAndSyncUI() {
        guard !isProtectedAVD else { return }
        actions.onToggleRecording(avdName)
        let immediateState = actions.isRecordingProvider(avdName)
        popoverModel.isRecording = immediateState
        rightQuickRailView.setRecording(immediateState)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            let synced = self.actions.isRecordingProvider(self.avdName)
            self.popoverModel.isRecording = synced
            self.rightQuickRailView.setRecording(synced)
        }
    }

    // MARK: - Public Lifecycle & Updates

    func showAndPresent(displayName: String, isProtected: Bool, startInBootingMode: Bool) {
        updateDisplayName(displayName)
        updateProtection(isProtected)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(videoView)
        hoverOverlay.syncTrafficLightsAlpha(animated: false)

        if startInBootingMode && !isProtectedAVD {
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

    /// Live lock/unlock protection propagation (`R21-P1-05`).
    func updateProtection(_ protected: Bool) {
        let wasProtected = isProtectedAVD
        let hadActiveStream = (session != nil || isBooting)

        isProtectedAVD = protected
        videoView.isProtectedAVD = protected
        popoverModel.isProtectedAVD = protected
        rightQuickRailView.setProtectedAVD(protected)

        if protected && (!wasProtected || hadActiveStream) {
            teardownStreamingResources(clearDisplayedFrame: false, forTermination: false)
            hoverOverlay.updateStatus(.idleOrError)
            let msg = L10n.tr(
                "受保护实例已启用只读守卫，已断开镜像控制连接",
                "Protected AVD is read-only — mirroring control disconnected"
            )
            showInlineToast(msg, isWarning: true)
            actions.onToast(msg, true)
        }
    }

    func applyPreferences(_ preferences: MirroringPreferences) {
        cachedPreferences = preferences
        popoverModel.audioAvailable = preferences.enableAudio
        popoverModel.showRightQuickRail = preferences.showRightQuickRail

        if preferences.showRightQuickRail != isRightQuickRailVisible {
            setRightQuickRailVisible(preferences.showRightQuickRail, animated: true)
        }

        if !preferences.enableAudio {
            popoverModel.isMuted = true
            session?.audioPlayer.setMuted(true)
        }
        rightQuickRailView.setMuted(popoverModel.isMuted, audioAvailable: preferences.enableAudio)

        // Re-evaluate FLAG_SECURE UI immediately if currently on a secure screen
        if isFlagSecureOnScreen {
            applyFlagSecurePolicyForCurrentState()
        }
        if preferences.throttleWhenOccluded && isWindowOccluded {
            pausePollingForOcclusion()
        } else if isWindowVisible && (!isWindowOccluded || !preferences.throttleWhenOccluded) {
            resumePollingAfterOcclusion()
            session?.sendControl(.resetVideo)
        }
    }

    private func setRightQuickRailVisible(_ visible: Bool, animated: Bool) {
        guard visible != isRightQuickRailVisible else { return }
        isRightQuickRailVisible = visible
        popoverModel.showRightQuickRail = visible

        let deltaWidth = Self.rightRailWidth + Self.rightRailGap
        let trailingOffset: CGFloat = visible
            ? -(Self.rightRailWidth + Self.rightRailGap + Self.bezelInset)
            : -Self.bezelInset
        phoneTrailingConstraint?.constant = trailingOffset

        if visible {
            rightQuickRailView.setRecording(actions.isRecordingProvider(avdName))
            rightQuickRailView.setMuted(popoverModel.isMuted, audioAvailable: popoverModel.audioAvailable)
            rightQuickRailView.setProtectedAVD(isProtectedAVD)
            rightQuickRailView.isHidden = false
            rightQuickRailView.alphaValue = 1.0
        } else {
            rightQuickRailView.alphaValue = 0.0
            rightQuickRailView.isHidden = true
        }

        guard let window else { return }
        updateWindowMinSize(for: window)

        var newFrame = window.frame
        newFrame.size.width = round(newFrame.size.width + (visible ? deltaWidth : -deltaWidth))

        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if newFrame.maxX > visibleFrame.maxX - 8 {
            newFrame.origin.x = max(visibleFrame.minX + 8, visibleFrame.maxX - newFrame.width - 8)
        }

        window.setFrame(newFrame, display: true, animate: animated)
        window.invalidateShadow()
    }

    func showInlineToast(_ message: String, isWarning: Bool) {
        toastPill.show(message: message, isWarning: isWarning)
    }

    /// Attaches a fresh `ScrcpySession` and begins H.264 VideoToolbox streaming + RAW PCM audio + Control socket.
    func attachAndStartStreaming(displayName: String, isProtected: Bool) async {
        updateDisplayName(displayName)
        updateProtection(isProtected)

        if isProtectedAVD {
            stopAllFallbackTasksAndClearSession()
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

    /// Unconditionally stops streaming & timers and closes the window (called by `MirroringWindowManager.closeWindow` / `closeAllWindows`).
    func forceTeardownAndClose(forTermination: Bool = false) {
        isProgrammaticClose = true
        controlsPopover.performClose(nil)
        teardownStreamingResources(clearDisplayedFrame: true, forTermination: forTermination)
        hoverOverlay.cancelPendingTimers()
        toastPill.hideImmediately()
        window?.orderOut(nil)
        window?.close()
        isProgrammaticClose = false
    }

    func sendHardwareAction(_ action: DeviceHardwareAction) {
        guard !isProtectedAVD else { return }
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

    /// Cancels all boot/FLAG_SECURE polling tasks, resets banner/preview state, and clears any active session (`R21-P1-01`).
    private func stopAllFallbackTasksAndClearSession() {
        stopBootGRPCPolling()
        stopFlagSecureMonitoring()
        stopFlagSecureFramePolling()
        isBooting = false
        isFlagSecureOnScreen = false
        isManualFlagSecurePreviewActive = false
        flagSecureBanner.setMode(.hidden)

        videoView.cancelActiveTouches()
        if let activeSession = session {
            session = nil
            videoView.session = nil
            activeSession.videoDecoder.attachDisplayLayer(nil)
            Task {
                await activeSession.stop()
            }
        } else {
            videoView.session = nil
        }
    }

    private func startNewScrcpySession() async {
        sessionEpoch &+= 1
        let myEpoch = sessionEpoch

        // Stop FLAG_SECURE polling from any previous epoch before starting a new session (`R21-P1-01`)
        stopFlagSecureMonitoring()
        stopFlagSecureFramePolling()
        isFlagSecureOnScreen = false
        isManualFlagSecurePreviewActive = false
        flagSecureBanner.setMode(.hidden)

        // Stop any existing session before creating a new one
        videoView.cancelActiveTouches()
        if let existing = session {
            session = nil
            videoView.session = nil
            existing.videoDecoder.attachDisplayLayer(nil)
            await existing.stop()
        }

        guard sessionEpoch == myEpoch, isWindowVisible, !isProtectedAVD else {
            stopBootGRPCPolling()
            return
        }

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
            guard sessionEpoch == myEpoch, isWindowVisible, !isProtectedAVD else {
                await newSession.stop()
                stopBootGRPCPolling()
                return
            }

            if !shouldThrottleForOcclusion {
                newSession.videoDecoder.attachDisplayLayer(videoView.displayLayer)
            }

            let sessionSerial = newSession.serial
            let targetAVDName = self.avdName
            let firstFrameLatch = Mutex(false)

            newSession.setHandlers(
                onStateChanged: { [weak self] newState in
                    Task { @MainActor [weak self] in
                        self?.handleSessionStateChanged(newState, epoch: myEpoch)
                    }
                },
                onDeviceClipboard: { [weak self] text in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let now = Date()
                        let allowUnsolicitedOrCopy = (self.window?.isKeyWindow == true)
                            || (now.timeIntervalSince(self.videoView.lastExplicitCopyAt) < 1.5)
                        guard allowUnsolicitedOrCopy else { return }
                        if let imeText = self.videoView.lastIMEText,
                           text == imeText,
                           now.timeIntervalSince(self.videoView.lastIMETextAt) < 1.5 {
                            return
                        }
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
            let effectiveMuted = popoverModel.isMuted || !prefs.enableAudio
            newSession.audioPlayer.setMuted(effectiveMuted)
            newSession.audioPlayer.setVolume(Float(popoverModel.volume))
            rightQuickRailView.setMuted(effectiveMuted, audioAvailable: prefs.enableAudio)

            self.session = newSession
            self.videoView.session = newSession
            self.videoView.serial = sessionSerial

            try await newSession.start()

            guard sessionEpoch == myEpoch, !isProtectedAVD else {
                await newSession.stop()
                return
            }
            reconnectAttempt = 0
            startFlagSecureMonitoring()
        } catch is CancellationError {
            // Expected cancellation when closing/hiding
        } catch {
            guard sessionEpoch == myEpoch else { return }
            if !isWindowVisible || isProtectedAVD {
                stopAllFallbackTasksAndClearSession()
                return
            }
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
            if isWindowVisible && !isProtectedAVD {
                scheduleReconnectIfAppropriate(reason: reason, epoch: epoch)
            } else {
                stopAllFallbackTasksAndClearSession()
                hoverOverlay.updateStatus(.idleOrError)
            }
        case .stopped:
            // Unexpected EOF while window is still visible (programmatic teardown already bumped `sessionEpoch`)
            if isWindowVisible && !isProtectedAVD {
                scheduleReconnectIfAppropriate(reason: "Stream ended", epoch: epoch)
            } else {
                stopAllFallbackTasksAndClearSession()
                hoverOverlay.updateStatus(.idleOrError)
            }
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
        guard epoch == sessionEpoch else { return }
        guard isWindowVisible, !isProtectedAVD else {
            stopAllFallbackTasksAndClearSession()
            return
        }
        guard reconnectScheduledEpoch != epoch else { return }
        reconnectScheduledEpoch = epoch
        guard reconnectAttempt < 4 else {
            stopAllFallbackTasksAndClearSession()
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

    private func teardownStreamingResources(clearDisplayedFrame: Bool, forTermination: Bool = false) {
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

        videoView.cancelActiveTouches()

        if let activeSession = session {
            session = nil
            videoView.session = nil
            activeSession.videoDecoder.attachDisplayLayer(nil)
            if forTermination {
                // Synchronous cleanup on caller thread so `adb forward --list` is empty before `exit(0)` (`R21-P1-02`)
                activeSession.stopSynchronouslyForTermination()
            } else {
                Task {
                    await activeSession.stop()
                }
            }
        } else {
            videoView.session = nil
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
                let knownSerial = self.session?.serial
                let isSecure = await self.service.detectFlagSecureOnScreen(
                    avdName: self.avdName,
                    knownSerial: knownSerial
                )
                guard !Task.isCancelled,
                      self.session != nil,
                      self.isWindowVisible,
                      !self.shouldThrottleForOcclusion else {
                    continue
                }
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
        guard flagSecureFrameTask == nil, !isProtectedAVD, session != nil else { return }
        flagSecureFrameGen &+= 1
        let myGen = flagSecureFrameGen
        flagSecureFrameTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                guard self.session != nil else { break }
                if self.isWindowVisible && !self.shouldThrottleForOcclusion {
                    if let pngData = try? await self.service.fetchGRPCScreenshotPNG(avdName: self.avdName, timeout: 2.0),
                       !Task.isCancelled,
                       self.session != nil,
                       self.isFlagSecureOnScreen,
                       !self.shouldThrottleForOcclusion,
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

    private var isDisplayLayerDetachedForOcclusion = false

    private func pausePollingForOcclusion() {
        stopBootGRPCPolling()
        stopFlagSecureFramePolling()
        isDisplayLayerDetachedForOcclusion = true
        session?.videoDecoder.attachDisplayLayer(nil)
    }

    private func resumePollingAfterOcclusion() {
        isDisplayLayerDetachedForOcclusion = false
        session?.videoDecoder.attachDisplayLayer(videoView.displayLayer)
        if !hasReceivedFirstVideoFrame && (isBooting || session != nil) {
            startBootGRPCPollingIfNeeded()
        }
        if isFlagSecureOnScreen {
            applyFlagSecurePolicyForCurrentState()
        }
    }

    // MARK: - Exact Inner-Phone Aspect Ratio & Rotation Animation

    private func minimumPhoneSize(for ratio: CGFloat) -> NSSize {
        let isLandscape = ratio > 1.0
        let minW: CGFloat = isLandscape ? 360 : 240
        let minH: CGFloat = isLandscape ? 220 : 420
        let wFromH = minH * ratio
        if wFromH >= minW {
            return NSSize(width: ceil(wFromH), height: ceil(minH))
        } else {
            return NSSize(width: ceil(minW), height: ceil(minW / ratio))
        }
    }

    private func updateWindowMinSize(for window: NSWindow) {
        let ratio = CGFloat(currentDeviceWidth) / CGFloat(max(currentDeviceHeight, 1))
        let minPhone = minimumPhoneSize(for: ratio)
        window.contentMinSize = NSSize(
            width: minPhone.width + horizontalChromeInset,
            height: minPhone.height + verticalChromeInset
        )
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let ratio = CGFloat(currentDeviceWidth) / CGFloat(max(currentDeviceHeight, 1))
        let hInset = horizontalChromeInset
        let vInset = verticalChromeInset
        let minPhone = minimumPhoneSize(for: ratio)

        let visibleFrame = sender.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxPhoneW = max(minPhone.width, visibleFrame.width * 0.92 - hInset)
        let maxPhoneH = max(minPhone.height, visibleFrame.height * 0.94 - vInset)

        let deltaW = abs(frameSize.width - sender.frame.width)
        let deltaH = abs(frameSize.height - sender.frame.height)

        var phoneW: CGFloat
        var phoneH: CGFloat
        if deltaW >= deltaH {
            phoneW = max(frameSize.width - hInset, minPhone.width)
            phoneH = phoneW / ratio
            if phoneH < minPhone.height {
                phoneH = minPhone.height
                phoneW = phoneH * ratio
            }
            if phoneH > maxPhoneH {
                phoneH = maxPhoneH
                phoneW = phoneH * ratio
            }
            if phoneW > maxPhoneW {
                phoneW = maxPhoneW
                phoneH = phoneW / ratio
            }
        } else {
            phoneH = max(frameSize.height - vInset, minPhone.height)
            phoneW = phoneH * ratio
            if phoneW < minPhone.width {
                phoneW = minPhone.width
                phoneH = phoneW / ratio
            }
            if phoneW > maxPhoneW {
                phoneW = maxPhoneW
                phoneH = phoneW / ratio
            }
            if phoneH > maxPhoneH {
                phoneH = maxPhoneH
                phoneW = phoneH * ratio
            }
        }

        return NSSize(
            width: round(phoneW + hInset),
            height: round(phoneH + vInset)
        )
    }

    /// Preserves exact phone aspect ratio + chrome insets on green Zoom button clicks (`R22-P2-01`).
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        let ratio = CGFloat(currentDeviceWidth) / CGFloat(max(currentDeviceHeight, 1))
        let hInset = horizontalChromeInset
        let vInset = verticalChromeInset
        let minPhone = minimumPhoneSize(for: ratio)
        let availPhoneW = max(minPhone.width, newFrame.width - hInset - 24)
        let availPhoneH = max(minPhone.height, newFrame.height - vInset - 24)

        var targetPhoneH = availPhoneH
        var targetPhoneW = targetPhoneH * ratio
        if targetPhoneW > availPhoneW {
            targetPhoneW = availPhoneW
            targetPhoneH = targetPhoneW / ratio
        }
        let targetW = round(targetPhoneW + hInset)
        let targetH = round(targetPhoneH + vInset)
        let originX = round(newFrame.minX + (newFrame.width - targetW) * 0.5)
        let originY = round(newFrame.minY + (newFrame.height - targetH) * 0.5)
        return NSRect(x: originX, y: originY, width: targetW, height: targetH)
    }

    private func updateDeviceDimensions(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        guard width != currentDeviceWidth || height != currentDeviceHeight else { return }

        currentDeviceWidth = width
        currentDeviceHeight = height

        let isLandscape = width > height
        let shellRadius: CGFloat = isLandscape ? 18 : 24
        let phoneRadius: CGFloat = isLandscape ? 16 : 22
        chromeShellView.layer?.cornerRadius = shellRadius
        phoneContainerView.layer?.cornerRadius = phoneRadius
        videoView.setCornerRadius(phoneRadius)

        guard let window else { return }
        let ratio = CGFloat(width) / CGFloat(height)
        let hInset = horizontalChromeInset
        let vInset = verticalChromeInset
        let minPhone = minimumPhoneSize(for: ratio)
        updateWindowMinSize(for: window)

        let oldFrame = window.frame
        let oldPhoneW = max(oldFrame.width - hInset, 240)
        let oldPhoneH = max(oldFrame.height - vInset, 240)
        let currentPhoneArea = max(oldPhoneW * oldPhoneH, 340 * 756)

        var targetPhoneW = sqrt(currentPhoneArea * ratio)
        var targetPhoneH = targetPhoneW / ratio

        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxPhoneW = max(minPhone.width, visibleFrame.width * 0.88 - hInset)
        let maxPhoneH = max(minPhone.height, visibleFrame.height * 0.90 - vInset)

        if targetPhoneW > maxPhoneW {
            targetPhoneW = maxPhoneW
            targetPhoneH = targetPhoneW / ratio
        }
        if targetPhoneH > maxPhoneH {
            targetPhoneH = maxPhoneH
            targetPhoneW = targetPhoneH * ratio
        }

        // Scale both axes proportionally to satisfy minimum size without distorting aspect ratio (`R21-P3-02`)
        let scaleUp = max(minPhone.width / targetPhoneW, minPhone.height / targetPhoneH, 1.0)
        targetPhoneW *= scaleUp
        targetPhoneH *= scaleUp

        let targetWindowW = round(targetPhoneW + hInset)
        let targetWindowH = round(targetPhoneH + vInset)

        var newOriginX = oldFrame.midX - targetWindowW * 0.5
        var newOriginY = oldFrame.midY - targetWindowH * 0.5
        newOriginX = min(max(newOriginX, visibleFrame.minX + 12), visibleFrame.maxX - targetWindowW - 12)
        newOriginY = min(max(newOriginY, visibleFrame.minY + 12), visibleFrame.maxY - targetWindowH - 12)

        let newFrame = NSRect(
            x: round(newOriginX),
            y: round(newOriginY),
            width: targetWindowW,
            height: targetWindowH
        )
        window.setFrame(newFrame, display: true, animate: true)
        window.invalidateShadow()
    }

    // MARK: - Popover & Toolbar Actions

    private func toggleControlsPopover(relativeTo anchor: NSView) {
        if controlsPopover.isShown {
            controlsPopover.performClose(nil)
            return
        }
        let latestPrefs = preferencesProvider()
        cachedPreferences = latestPrefs
        popoverModel.isRecording = actions.isRecordingProvider(avdName)
        popoverModel.isProtectedAVD = isProtectedAVD
        popoverModel.showRightQuickRail = latestPrefs.showRightQuickRail
        popoverModel.audioAvailable = latestPrefs.enableAudio
        if let player = session?.audioPlayer {
            popoverModel.isMuted = player.isMuted
            popoverModel.volume = Double(player.volume)
        }
        rightQuickRailView.setRecording(popoverModel.isRecording)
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
        guard !isProtectedAVD else { return }
        if session != nil {
            videoView.paste(nil)
            return
        }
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
        teardownStreamingResources(clearDisplayedFrame: true, forTermination: false)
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

        // Exclude Cmd+Option+W ("Close All Windows") from powering off running VMs (`R21-P2-05`)
        let optionOnly = NSEvent.modifierFlags.contains(.option) && !NSEvent.modifierFlags.contains(.command)
        let closeBehavior = preferencesProvider().closeBehavior

        if optionOnly || closeBehavior == .stopInstance {
            if isProtectedAVD {
                // Protected AVD hard safety boundary: hide only, never stop destructively
                teardownStreamingResources(clearDisplayedFrame: false, forTermination: false)
                hoverOverlay.cancelPendingTimers()
                sender.orderOut(nil)
                actions.onWindowHidden(avdName)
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

            teardownStreamingResources(clearDisplayedFrame: true, forTermination: false)
            hoverOverlay.cancelPendingTimers()
            actions.onStopInstance(avdName)
            onWindowDidClose?(avdName)
            return true
        }

        // Default `.hideKeepRunning`: hide window & free mirroring CPU while keeping AVD alive in background
        teardownStreamingResources(clearDisplayedFrame: false, forTermination: false)
        hoverOverlay.cancelPendingTimers()
        sender.orderOut(nil)
        actions.onWindowHidden(avdName)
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
        videoView.cancelActiveTouches()
        onWindowDidResignKey?(avdName)
    }

    func windowDidMiniaturize(_ notification: Notification) {
        videoView.cancelActiveTouches()
        if preferencesProvider().throttleWhenOccluded {
            pausePollingForOcclusion()
        }
        onWindowDidMiniaturize?(avdName)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        let nowVisible = window.occlusionState.contains(.visible)
        let wasOccluded = isWindowOccluded
        isWindowOccluded = !nowVisible

        if !nowVisible {
            if preferencesProvider().throttleWhenOccluded {
                pausePollingForOcclusion()
            }
        } else if wasOccluded || isDisplayLayerDetachedForOcclusion {
            resumePollingAfterOcclusion()
            session?.sendControl(.resetVideo)
        }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if preferencesProvider().throttleWhenOccluded {
            resumePollingAfterOcclusion()
        }
        hoverOverlay.syncTrafficLightsAlpha(animated: false)
        session?.sendControl(.resetVideo)
    }

    func windowDidResize(_ notification: Notification) {
        hoverOverlay.syncTrafficLightsAlpha(animated: false)
    }
}
