import AppKit

@MainActor
final class EditorPane: NSView {
    let id: UUID
    let tabBar = TabBarView()
    let body = PaneDropView()
    weak var document: DocumentModel?
    private(set) weak var content: NSView?

    init(id: UUID) {
        self.id = id
        super.init(frame: .zero)
        setAccessibilityIdentifier("editorGroup")
        addSubview(tabBar)
        addSubview(body)
    }

    required init?(coder: NSCoder) { nil }

    static let minimumWidth: CGFloat = 140
    var minimumLayoutSize: NSSize { NSSize(width: tabBar.leadingInset > 10 ? 218 : Self.minimumWidth, height: 92) }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let height = min(32, bounds.height)
        tabBar.frame = NSRect(x: 0, y: bounds.height - height, width: bounds.width, height: height)
        body.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - height)
    }

    @discardableResult
    func show(_ view: NSView?, document: DocumentModel?) -> Bool {
        if content === view, self.document === document, view == nil || view?.superview === body { return false }
        if content?.superview === body { content?.removeFromSuperview() }
        self.document = document
        content = view
        if let view { body.install(view) }
        return true
    }

    /// Whether keyboard focus is somewhere in this pane.
    var containsFirstResponder: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: self) == true }

    var responder: NSView? {
        if let editor = document?.editor { return editor.textView }
        return content
    }
}

@MainActor
final class PaneDropView: NSView {
    private final class Highlight: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private let highlight = Highlight()
    private var dropTarget: (point: NSPoint, edge: SplitDirection?)? {
        didSet { updateHighlight() }
    }
    var dropTab: ((UUID, SplitDirection?) -> Void)?
    var openFiles: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
        highlight.wantsLayer = true
        highlight.isHidden = true
        addSubview(highlight)
        updateHighlightColor()
    }

    required init?(coder: NSCoder) { nil }

    func install(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view, positioned: .below, relativeTo: highlight)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor),
                                     view.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     view.topAnchor.constraint(equalTo: topAnchor),
                                     view.bottomAnchor.constraint(equalTo: bottomAnchor)])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHighlightColor()
    }

    private func updateHighlightColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            highlight.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.20).cgColor
            highlight.layer?.borderColor = NSColor.controlAccentColor.cgColor
            highlight.layer?.borderWidth = 1
        }
    }

    func direction(at location: NSPoint) -> SplitDirection? {
        let point = convert(location, from: nil)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let x = (point.x - bounds.minX) / bounds.width
        let y = (point.y - bounds.minY) / bounds.height
        let edges: [(SplitDirection, CGFloat)] = [(.left, x), (.right, 1 - x), (.below, y), (.above, 1 - y)]
        guard let nearest = edges.min(by: { $0.1 < $1.1 }), nearest.1 < 0.24 else { return nil }
        return nearest.0
    }

    override func layout() {
        super.layout()
        if dropTarget != nil { updateHighlight() }
    }

    func showDropTarget(at point: NSPoint, edge: SplitDirection? = nil) {
        dropTarget = (point, edge)
    }

    func clearDropTarget() { dropTarget = nil }

    private func updateHighlight() {
        // An outside strip fixes the side. Inside, a moving divider can change the side under a stationary pointer.
        guard let dropTarget, dropTarget.edge != nil || bounds.contains(convert(dropTarget.point, from: nil)) else {
            highlight.isHidden = true
            return
        }
        var rect = bounds
        switch dropTarget.edge ?? direction(at: dropTarget.point) {
        case .left: rect.size.width /= 2
        case .right:
            rect.size.width /= 2
            rect.origin.x = bounds.midX
        case .below: rect.size.height /= 2
        case .above:
            rect.size.height /= 2
            rect.origin.y = bounds.midY
        case nil: break
        }
        highlight.isHidden = rect.width <= 4 || rect.height <= 4
        if !highlight.isHidden { highlight.frame = rect.insetBy(dx: 2, dy: 2) }
    }

    // AppKit still delivers files from Finder. TabDrag owns the entire local tab gesture.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        openFiles != nil && !fileURLs(from: sender.draggingPasteboard).isEmpty ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = fileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty, let openFiles else { return false }
        openFiles(urls)
        return true
    }

    private func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
}

@MainActor
final class EditorSplitView: NSSplitView, NSSplitViewDelegate {
    let id: UUID
    private var fraction: Double
    var resized: ((UUID, Double) -> Void)?

    init(id: UUID, axis: SplitAxis, fraction: Double) {
        self.id = id
        self.fraction = fraction
        super.init(frame: .zero)
        isVertical = axis == .sideBySide
        dividerStyle = .thin
        delegate = self
        setAccessibilityIdentifier("editorGroupDivider")
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var dividerColor: NSColor { .separatorColor }

    func show(_ first: NSView, _ second: NSView, fraction: Double) {
        let children = arrangedSubviews
        let sameChildren = children.count == 2 && children[0] === first && children[1] === second
        guard !sameChildren || self.fraction != fraction else { return }
        self.fraction = fraction
        if !sameChildren {
            children.forEach { $0.removeFromSuperview() }
            for child in [first, second] {
                child.autoresizingMask = []
                addArrangedSubview(child)
            }
        }
        placeChildren()
    }

    var minimumLayoutSize: NSSize {
        let sizes = arrangedSubviews.map(minimumSize(of:))
        if isVertical {
            return NSSize(width: sizes.map(\.width).reduce(dividerThickness, +), height: sizes.map(\.height).max() ?? 0)
        }
        return NSSize(width: sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).reduce(dividerThickness, +))
    }

    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        placeChildren()
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(proposedMinimumPosition, range.lowerBound)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(proposedMaximumPosition, range.upperBound)
    }

    override func mouseDown(with event: NSEvent) {
        let before = actualFraction
        super.mouseDown(with: event)
        recordMovement(from: before)
    }

    override func setPosition(_ position: CGFloat, ofDividerAt dividerIndex: Int) {
        let before = actualFraction
        super.setPosition(position, ofDividerAt: dividerIndex)
        recordMovement(from: before)
    }

    private var actualFraction: Double? {
        let children = arrangedSubviews
        guard children.count == 2, usable > 0 else { return nil }
        let first = extent(children[0].frame.size)
        let second = extent(children[1].frame.size)
        guard abs(first + second - usable) < 1 else { return nil }
        return Double(first / usable)
    }

    private func recordMovement(from before: Double?) {
        // Window resizes clamp the displayed frames. Only divider actions change the preferred fraction.
        guard let before, let newFraction = actualFraction,
              abs(newFraction - before) > 0.0001, abs(newFraction - fraction) > 0.0001 else { return }
        fraction = newFraction
        resized?(id, newFraction)
    }

    private var usable: CGFloat { max(0, extent(bounds.size) - dividerThickness) }

    private var range: ClosedRange<CGFloat> {
        let children = arrangedSubviews
        guard children.count == 2 else { return 0...usable }
        let first = extent(minimumSize(of: children[0]))
        let second = extent(minimumSize(of: children[1]))
        if first + second > usable {
            // Even when both minima no longer fit, the two panes must meet on the same pixel as their divider.
            let position = min(usable, (usable * first / (first + second)).rounded())
            return position...position
        }
        return first...(usable - second)
    }

    private func extent(_ size: NSSize) -> CGFloat { isVertical ? size.width : size.height }

    private func minimumSize(of view: NSView) -> NSSize {
        if let pane = view as? EditorPane { return pane.minimumLayoutSize }
        if let split = view as? EditorSplitView { return split.minimumLayoutSize }
        // The text and web views inside a Markdown split have no tab bars of their own.
        return NSSize(width: EditorPane.minimumWidth, height: 0)
    }

    private func placeChildren() {
        let children = arrangedSubviews
        // A newly attached split has no frame yet. Shrinking the editor to zero here drops its ruler inset
        // just as restore() sets the scroll position, hiding the first columns under the ruler.
        guard children.count == 2, usable > 0 else { return }
        let limits = range
        let first = min(limits.upperBound, max(limits.lowerBound, (usable * fraction).rounded()))
        let second = usable - first
        if isVertical {
            children[0].frame = NSRect(x: 0, y: 0, width: first, height: bounds.height)
            children[1].frame = NSRect(x: first + dividerThickness, y: 0, width: second, height: bounds.height)
        } else {
            children[0].frame = NSRect(x: 0, y: 0, width: bounds.width, height: first)
            children[1].frame = NSRect(x: 0, y: first + dividerThickness, width: bounds.width, height: second)
        }
    }
}
