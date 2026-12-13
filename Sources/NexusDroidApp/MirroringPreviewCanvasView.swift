import AppKit
import AVFoundation
import NexusDroidCore
import SwiftUI

/// Phase-1 unadorned native VideoToolbox preview surface backed directly by `AVSampleBufferDisplayLayer` (`UX-07`).
/// Phase 2 wraps this canvas inside the full Apple `iPhone Mirroring` hover-reveal `NSWindow` with `NSTextInputClient` IME.
@MainActor
final class MirroringVideoNSView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    weak var session: ScrcpySession?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = displayLayer
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    private func mapEventPoint(_ event: NSEvent) -> AndroidDevicePoint? {
        guard let session else { return nil }
        let stats = session.videoDecoder.stats
        let localPoint = convert(event.locationInWindow, from: nil)
        return MirroringCoordinateMapper.mapToDevice(
            viewPoint: localPoint,
            viewSize: bounds.size,
            isFlipped: isFlipped,
            deviceWidth: stats.width,
            deviceHeight: stats.height
        )
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let pt = mapEventPoint(event) else { return }
        session?.sendControl(.injectTouch(action: .down, position: pt, pressure: 1.0, actionButton: 1, buttons: 1))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pt = mapEventPoint(event) else { return }
        session?.sendControl(.injectTouch(action: .move, position: pt, pressure: 1.0, actionButton: 0, buttons: 1))
    }

    override func mouseUp(with event: NSEvent) {
        guard let pt = mapEventPoint(event) else { return }
        session?.sendControl(.injectTouch(action: .up, position: pt, pressure: 0.0, actionButton: 1, buttons: 0))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let pt = mapEventPoint(event) else { return }
        let dx = Float(event.scrollingDeltaX) * (event.hasPreciseScrollingDeltas ? 0.05 : 1.0)
        let dy = Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.05 : 1.0)
        session?.sendControl(.injectScroll(position: pt, horizontalScroll: dx, verticalScroll: dy))
    }
}

struct MirroringPreviewCanvasView: NSViewRepresentable {
    let session: ScrcpySession

    func makeNSView(context: Context) -> MirroringVideoNSView {
        let view = MirroringVideoNSView(frame: .zero)
        view.session = session
        session.videoDecoder.attachDisplayLayer(view.displayLayer)
        return view
    }

    func updateNSView(_ nsView: MirroringVideoNSView, context: Context) {
        if nsView.session !== session {
            nsView.session?.videoDecoder.attachDisplayLayer(nil)
            nsView.session = session
            session.videoDecoder.attachDisplayLayer(nsView.displayLayer)
        }
    }

    static func dismantleNSView(_ nsView: MirroringVideoNSView, coordinator: ()) {
        nsView.session?.videoDecoder.attachDisplayLayer(nil)
        nsView.session = nil
    }
}
