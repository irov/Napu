import AppKit

/// Tracks one mouse gesture in screen coordinates, even after it leaves the title bar or crosses displays.
@MainActor
final class TabDrag {
    private enum Target {
        case strip(TabBarView, at: NSPoint)
        case pane(PaneDropView, at: NSPoint, edge: SplitDirection?)
        case newWindow
        case none
    }

    private let tab: UUID
    private let origin: NSPoint
    private let panes: () -> [EditorPane]
    private let detach: (UUID, NSPoint) -> Void
    private let preview: NSPanel
    private let newWindowHint: NSPanel
    private var guides: [SplitDirection: NSPanel] = [:]
    private var target = Target.none
    private var scrollTimer: Timer?

    init(cell: TabCell, origin: NSPoint, panes: @escaping () -> [EditorPane], detach: @escaping (UUID, NSPoint) -> Void) {
        tab = cell.id
        self.origin = origin
        self.panes = panes
        self.detach = detach
        preview = Self.panel(content: NSImageView(image: cell.dragPreview()), size: cell.bounds.size)
        preview.alphaValue = 0.93
        preview.contentView?.setAccessibilityIdentifier("movingTab")
        preview.contentView?.wantsLayer = true
        preview.contentView?.layer?.cornerRadius = 5
        preview.contentView?.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.7).cgColor
        preview.contentView?.layer?.borderWidth = 1
        let label = NSTextField(labelWithString: "New Window")
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        newWindowHint = Self.badge(content: label, size: NSSize(width: 98, height: 26))
        newWindowHint.contentView?.setAccessibilityIdentifier("newWindowHint")
    }

    private static func panel(content: NSView, size: NSSize) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.hasShadow = true
        panel.collectionBehavior = [.transient, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = content
        return panel
    }

    private static func badge(content: NSView, size: NSSize) -> NSPanel {
        let box = NSView(frame: NSRect(origin: .zero, size: size))
        box.wantsLayer = true
        box.layer?.cornerRadius = 9
        box.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([content.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                                     content.centerYAnchor.constraint(equalTo: box.centerYAnchor)])
        return panel(content: box, size: size)
    }

    /// Draw and hit-test the same four strips. The corners beyond their ends belong to the desktop.
    private static func strip(_ edge: SplitDirection, along frame: NSRect) -> NSRect {
        let depth: CGFloat = 48
        switch edge {
        case .left: return NSRect(x: frame.minX - depth, y: frame.minY, width: depth, height: frame.height)
        case .right: return NSRect(x: frame.maxX, y: frame.minY, width: depth, height: frame.height)
        case .above: return NSRect(x: frame.minX, y: frame.maxY, width: frame.width, height: depth)
        case .below: return NSRect(x: frame.minX, y: frame.minY - depth, width: frame.width, height: depth)
        }
    }

    static func edge(at point: NSPoint, outside frame: NSRect) -> SplitDirection? {
        guard !frame.contains(point) else { return nil }
        return SplitDirection.allCases.first { edge in
            let rect = strip(edge, along: frame)
            return (rect.minX...rect.maxX).contains(point.x) && (rect.minY...rect.maxY).contains(point.y)
        }
    }

    private func showGuides(around window: NSWindow, selected: SplitDirection) {
        for edge in SplitDirection.allCases {
            let frame = Self.strip(edge, along: window.frame)
            let guide: NSPanel
            if let existing = guides[edge] {
                guide = existing
            } else {
                let strip = SplitStrip(frame: NSRect(origin: .zero, size: frame.size))
                strip.wantsLayer = true
                strip.layer?.cornerRadius = 9
                strip.layer?.masksToBounds = true
                switch edge {
                case .left: strip.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
                case .right: strip.layer?.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
                case .above: strip.layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
                case .below: strip.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
                }
                strip.setAccessibilityIdentifier("splitHandle.\(edge.rawValue)")
                strip.setAccessibilityLabel("Split \(edge.rawValue)")
                guide = Self.panel(content: strip, size: frame.size)
                guide.hasShadow = false
                guides[edge] = guide
            }
            guide.appearance = window.effectiveAppearance
            (guide.contentView as? SplitStrip)?.highlighted = edge == selected
            if guide.frame != frame { guide.setFrame(frame, display: true) }
            if !guide.isVisible { guide.orderFront(nil) }
        }
    }

    private func destination(at point: NSPoint) -> Target {
        let available = panes().filter { $0.window?.isVisible == true && $0.window?.isMiniaturized == false }
        let ordered = NSApp.orderedWindows.filter { window in available.contains { $0.window === window } }
        // A tab can be dragged straight back to another window. Prefer its actual content over an
        // overlapping snap zone, and never detach when a sheet blocks the intended destination.
        guard let window = ordered.first(where: { $0.frame.contains(point) })
                ?? ordered.first(where: { Self.edge(at: point, outside: $0.frame) != nil }) else {
            return ordered.isEmpty ? .none : .newWindow
        }
        guard window.attachedSheet == nil else { return .none }
        let cursor = window.convertPoint(fromScreen: point)
        let candidates = available.filter { $0.window === window }
        if let edge = Self.edge(at: point, outside: window.frame) {
            // Use the nearest group on that side, including when a status bar or divider is under the pointer.
            guard let nearest = candidates.min(by: { distance(cursor, to: $0) < distance(cursor, to: $1) }) else { return .none }
            return .pane(nearest.body, at: cursor, edge: edge)
        }
        guard let pane = candidates.first(where: { $0.bounds.contains($0.convert(cursor, from: nil)) }) else { return .none }
        if pane.tabBar.bounds.contains(pane.tabBar.convert(cursor, from: nil)) { return .strip(pane.tabBar, at: cursor) }
        return .pane(pane.body, at: cursor, edge: nil)
    }

    private func distance(_ point: NSPoint, to pane: EditorPane) -> CGFloat {
        let rect = pane.convert(pane.bounds, to: nil)
        return hypot(max(0, rect.minX - point.x, point.x - rect.maxX), max(0, rect.minY - point.y, point.y - rect.maxY))
    }

    func update(at point: NSPoint) {
        let next = destination(at: point)
        switch (target, next) {
        case (.strip(let old, _), .strip(let new, _)) where old === new: break
        case (.pane(let old, _, _), .pane(let new, _, _)) where old === new: break
        case (.newWindow, .newWindow): break
        default: clearTarget()
        }
        target = next
        if case .pane(let body, _, let edge?) = next, let window = body.window {
            showGuides(around: window, selected: edge)
        } else {
            hideGuides()
        }

        var position = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        switch next {
        case .strip(let bar, let cursor):
            guard let window = bar.window else { return }
            if bar.previewInsertion(tab, at: cursor) { startScrolling() }
            else { stopScrolling() }
            // A wide tab dragged to the first position must not cover the traffic lights.
            let strip = window.convertToScreen(bar.stripInWindow)
            position.x = max(strip.minX, min(position.x, strip.maxX - preview.frame.width))
            position.y = strip.minY + 1
        case .pane(let body, let cursor, let edge):
            body.showDropTarget(at: cursor, edge: edge)
            // Keep the floating name just inside the pane, leaving the full highlighted strip visible.
            position.y = point.y - preview.frame.height - 8
            if edge != nil, let window = body.window {
                let frame = window.convertToScreen(body.convert(body.bounds, to: nil))
                position.x = min(frame.maxX - preview.frame.width - 8, max(frame.minX + 8, position.x))
                position.y = min(frame.maxY - preview.frame.height - 8, max(frame.minY + 8, position.y))
            }
        case .newWindow, .none: break
        }
        preview.setFrameOrigin(NSPoint(x: position.x.rounded(), y: position.y.rounded()))
        if !preview.isVisible { preview.orderFront(nil) }
        if case .newWindow = next {
            let size = newWindowHint.frame.size
            newWindowHint.setFrameOrigin(NSPoint(x: point.x - size.width / 2, y: position.y - size.height - 6))
            // The tab is already visible when leaving a split strip. Ordering the hint front would cover it.
            if !newWindowHint.isVisible { newWindowHint.order(.below, relativeTo: preview.windowNumber) }
        }
    }

    private func hideGuides() {
        for guide in guides.values where guide.isVisible { guide.orderOut(nil) }
    }

    private func startScrolling() {
        // AppKit stops delivering drag events when the pointer rests against a scroll arrow.
        guard scrollTimer == nil else { return }
        scrollTimer = Timer.scheduledTimer(withTimeInterval: 0.09, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, case .strip(let bar, let cursor) = self.target, bar.window != nil else {
                    timer.invalidate()
                    return
                }
                if !bar.previewInsertion(self.tab, at: cursor) { self.stopScrolling() }
            }
        }
    }

    private func stopScrolling() {
        scrollTimer?.invalidate()
        scrollTimer = nil
    }

    private func clearTarget() {
        stopScrolling()
        switch target {
        case .strip(let bar, _): bar.clearInsertion()
        case .pane(let body, _, _): body.clearDropTarget()
        case .newWindow: newWindowHint.orderOut(nil)
        case .none: break
        }
        target = .none
    }

    func cancel() {
        clearTarget()
        preview.orderOut(nil)
        hideGuides()
    }

    func finish(at point: NSPoint) {
        // A sheet may have opened or a divider may have moved without another pointer event.
        defer { cancel() }
        switch destination(at: point) {
        case .strip(let bar, let cursor): bar.commitInsertion(tab, at: cursor)
        case .pane(let body, let cursor, let edge): body.dropTab?(tab, edge ?? body.direction(at: cursor))
        case .newWindow: detach(tab, point)
        case .none: break
        }
    }
}

/// A translucent continuation of the edge with a grip along its length, flush against the editor.
@MainActor
private final class SplitStrip: NSView {
    var highlighted = false {
        didSet { if highlighted != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        let accent = NSColor.controlAccentColor
        let color = NSColor.windowBackgroundColor.blended(withFraction: highlighted ? 0.30 : 0.04, of: accent) ?? .windowBackgroundColor
        color.withAlphaComponent(highlighted ? 0.96 : 0.84).setFill()
        bounds.fill()
        let horizontal = bounds.width > bounds.height
        let length = min(96, max(bounds.width, bounds.height) * 0.25).rounded()
        let size = horizontal ? NSSize(width: length, height: 4) : NSSize(width: 4, height: length)
        let grip = NSRect(x: (bounds.midX - size.width / 2).rounded(), y: (bounds.midY - size.height / 2).rounded(),
                          width: size.width, height: size.height)
        (highlighted ? accent : NSColor.tertiaryLabelColor).setFill()
        NSBezierPath(roundedRect: grip, xRadius: 2, yRadius: 2).fill()
    }
}
