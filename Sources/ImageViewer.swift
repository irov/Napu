import AppKit
import QuartzCore

@MainActor
private final class ImageClipView: NSClipView {
    override var documentRect: NSRect {
        documentView?.frame.insetBy(dx: -bounds.width, dy: -bounds.height) ?? super.documentRect
    }

    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        guard let image = documentView?.frame else { return super.constrainBoundsRect(proposed) }
        // Leave enough space around the image to keep any visible pixel under the pointer while zooming.
        var bounds = proposed
        bounds.origin.x = min(image.maxX, max(image.minX - bounds.width, bounds.minX))
        bounds.origin.y = min(image.maxY, max(image.minY - bounds.height, bounds.minY))
        return bounds
    }
}

@MainActor
private final class ImageCanvasView: NSView {
    let hasAlphaChannel: Bool

    init(pixels: CGImage) {
        switch pixels.alphaInfo {
        case .premultipliedFirst, .premultipliedLast, .first, .last, .alphaOnly:
            hasAlphaChannel = true
        default:
            hasAlphaChannel = false
        }
        let size = NSSize(width: pixels.width, height: pixels.height)
        super.init(frame: NSRect(origin: .zero, size: size))
        let bitmap = CALayer()
        bitmap.contents = pixels
        bitmap.contentsGravity = .resize
        bitmap.minificationFilter = .trilinear
        layer = bitmap
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Image Preview")
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
private final class ImageBackdropView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer = CALayer()
        wantsLayer = true
        updateColor()
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        }
    }
}

@MainActor
final class ImageViewer: NSScrollView {
    private let canvas: ImageCanvasView
    private let backdrop = ImageBackdropView(frame: .zero)
    private var fitsViewport = true
    private var backingScale: CGFloat = 1
    private var lastPanLocation: NSPoint?
    private var zoomTarget: (scale: CGFloat, location: NSPoint?, anchor: NSPoint)?
    private var zoomAnimation: Task<Void, Never>?
    var zoomChanged: (() -> Void)?
    var zoomScale: CGFloat { magnification * backingScale }
    var hasAlphaChannel: Bool { canvas.hasAlphaChannel }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init(image: CGImage) {
        canvas = ImageCanvasView(pixels: image)
        super.init(frame: .zero)

        contentView = ImageClipView()
        documentView = canvas
        setAccessibilityIdentifier("imageViewer")
        drawsBackground = false
        addSubview(backdrop, positioned: .below, relativeTo: contentView)
        hasHorizontalScroller = true
        hasVerticalScroller = true
        scrollerStyle = .overlay
        autohidesScrollers = true
        allowsMagnification = true
        minMagnification = min(0.01, 100 / max(canvas.bounds.width, canvas.bounds.height))
        maxMagnification = 16
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        if backdrop.frame != contentView.frame { backdrop.frame = contentView.frame }
        if fitsViewport { fitImage() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            endPan()
            cancelZoomAnimation()
        }
        updateBackingScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    @objc func fitImage() {
        fitsViewport = true
        let viewport = contentView.frame
        guard viewport.width > 0, viewport.height > 0 else { return }
        let size = canvas.frame.size
        setZoom(min(1 / backingScale, viewport.width / size.width, viewport.height / size.height))
        centerImage()
    }

    @objc func actualSize() {
        fitsViewport = false
        setZoom(1 / backingScale)
        centerImage()
    }

    @objc func centerImage() {
        cancelZoomAnimation()
        let viewport = contentView.bounds
        let image = canvas.frame
        pan(to: NSPoint(x: image.midX - viewport.width / 2, y: image.midY - viewport.height / 2))
    }

    func zoom(by factor: CGFloat, at locationInWindow: NSPoint? = nil, animated: Bool = true) {
        fitsViewport = false
        if !animated {
            cancelZoomAnimation()
            setZoom(magnification * factor, at: locationInWindow)
            return
        }
        let target = boundedMagnification((zoomTarget?.scale ?? magnification) * factor)
        if target == magnification {
            cancelZoomAnimation()
            return
        }
        zoomTarget = (target, locationInWindow, zoomAnchor(locationInWindow))
        guard zoomAnimation == nil else { return }
        zoomAnimation = Task { [weak self] in
            while !Task.isCancelled, self?.advanceZoom() == true {
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let vertical = event.scrollingDeltaY
        let horizontal = event.scrollingDeltaX
        guard horizontal != 0 || vertical != 0 else { return }
        let shift = event.modifierFlags.contains(.shift)
        if shift || vertical == 0 || abs(horizontal) > abs(vertical) {
            cancelZoomAnimation()
            fitsViewport = false
            // AppKit already maps Shift-wheel to horizontal on some devices. Use the canvas bounds so scrolling
            // can pan even when the image fits and AppKit's scrollbars have no travel.
            let dx = shift && horizontal == 0 ? vertical : horizontal
            let dy = shift && horizontal == 0 ? 0 : vertical
            let unit = (event.hasPreciseScrollingDeltas ? 1.0 : 10.0) / magnification
            let origin = contentView.bounds.origin
            pan(to: NSPoint(x: origin.x - dx * unit, y: origin.y + dy * unit * (contentView.isFlipped ? -1 : 1)))
            return
        }
        guard event.momentumPhase.isEmpty else { return }
        let step = vertical * (event.hasPreciseScrollingDeltas ? 0.003 : 0.07)
        zoom(by: exp(min(0.16, max(-0.16, step))), at: locationInWindow(for: event))
    }

    override func magnify(with event: NSEvent) {
        guard event.magnification != 0 else { return }
        zoom(by: 1 + event.magnification, at: locationInWindow(for: event), animated: false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === canvas || hit === contentView ? self : hit
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = contentView.convert(locationInWindow(for: event), from: nil)
        guard contentView.bounds.contains(point) else { return nil }
        let menu = NSMenu()
        for (title, action) in [("Fit", #selector(fitImage)), ("Center", #selector(centerImage)), ("Actual Size", #selector(actualSize))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        return menu
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        cancelZoomAnimation()
        lastPanLocation = event.locationInWindow
        window?.invalidateCursorRects(for: self)
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let previous = lastPanLocation else { return }
        lastPanLocation = event.locationInWindow
        fitsViewport = false
        let start = contentView.convert(previous, from: nil)
        let end = contentView.convert(event.locationInWindow, from: nil)
        let origin = contentView.bounds.origin
        pan(to: NSPoint(x: origin.x + start.x - end.x, y: origin.y + start.y - end.y))
    }

    override func mouseUp(with event: NSEvent) { endPan() }

    override func resetCursorRects() {
        super.resetCursorRects()
        if lastPanLocation != nil { addCursorRect(contentView.frame, cursor: .closedHand) }
    }

    private func endPan() {
        guard lastPanLocation != nil else { return }
        lastPanLocation = nil
        window?.invalidateCursorRects(for: self)
        NSCursor.arrow.set()
    }

    private func locationInWindow(for event: NSEvent) -> NSPoint {
        if event.window == nil, let window { return window.convertPoint(fromScreen: event.locationInWindow) }
        return event.locationInWindow
    }

    private var viewportCenter: NSPoint {
        NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }

    private func zoomAnchor(_ location: NSPoint?) -> NSPoint {
        location.map { contentView.convert($0, from: nil) } ?? viewportCenter
    }

    private func boundedMagnification(_ scale: CGFloat) -> CGFloat {
        max(minMagnification, min(maxMagnification, scale))
    }

    private func setZoom(_ scale: CGFloat, at location: NSPoint? = nil, keeping anchor: NSPoint? = nil) {
        let scale = boundedMagnification(scale)
        guard scale != magnification else { return }
        let point = zoomAnchor(location)
        setMagnification(scale, centeredAt: point)
        // Reapply the original anchor after AppKit aligns the scroll origin to the screen.
        let anchor = anchor ?? point
        let adjusted = zoomAnchor(location)
        let origin = contentView.bounds.origin
        pan(to: NSPoint(x: origin.x + anchor.x - adjusted.x, y: origin.y + anchor.y - adjusted.y))
        zoomChanged?()
    }

    private func advanceZoom() -> Bool {
        guard let target = zoomTarget else { return false }
        let previous = magnification
        let remaining = log(target.scale / previous)
        let settled = abs(remaining) < 0.001
        setZoom(settled ? target.scale : previous * exp(remaining * 0.4), at: target.location, keeping: target.anchor)
        if settled || magnification == previous {
            cancelZoomAnimation()
            return false
        }
        return true
    }

    private func cancelZoomAnimation() {
        zoomAnimation?.cancel()
        zoomAnimation = nil
        zoomTarget = nil
    }

    private func pan(to point: NSPoint) {
        let bounds = contentView.bounds
        let origin = contentView.constrainBoundsRect(NSRect(origin: point, size: bounds.size)).origin
        guard origin != bounds.origin else { return }
        contentView.scroll(to: origin)
        reflectScrolledClipView(contentView)
    }

    private func updateBackingScale() {
        guard let scale = window?.backingScaleFactor, scale != backingScale else { return }
        cancelZoomAnimation()
        let zoom = zoomScale
        backingScale = scale
        if fitsViewport { needsLayout = true }
        else { setZoom(zoom / scale) }
        zoomChanged?()
    }
}
