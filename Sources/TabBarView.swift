import AppKit

@MainActor
private final class TabClipView: NSClipView {
    var wheel: ((NSEvent) -> Void)?

    override var isFlipped: Bool { true }
    override func scrollWheel(with event: NSEvent) { wheel?(event) }
}

@MainActor
final class TabBarView: NSVisualEffectView, NSMenuItemValidation {
    fileprivate static let minimumTabWidth: CGFloat = 88
    private static let tabSpacing: CGFloat = 2
    private let scroll = TabClipView()
    private let track = NSView()
    private let previousButton = NSButton()
    private let nextButton = NSButton()
    private let menuButton = NSButton()
    private let marker = NSView()
    private var insertion: (tab: UUID, point: NSPoint)? {
        didSet { updateMarker() }
    }
    private var cells: [TabCell] = []
    private var restingFrames: [NSRect] = []
    private var insertBefore: UUID?
    /// The tab cells as objects, so a test can tell an update that kept them from one that rebuilt them.
    var cellIdentities: [ObjectIdentifier] { cells.map(ObjectIdentifier.init) }
    private weak var hoveredTab: TabCell?
    private var activeID: UUID?
    private var revealActive = false
    private var lastTabOffset: CGFloat = 0
    private var closingLayout: ClosingLayout?

    private struct ClosingLayout {
        let barWidth: CGFloat
        let tabWidths: [UUID: CGFloat]
        let offset: CGFloat
        let showsArrows: Bool
    }

    var pointerOverTab: ((Bool) -> Void)?
    var activate: ((UUID) -> Void)?
    var close: ((UUID) -> Void)?
    var closeOthers: ((UUID) -> Void)?
    var move: ((UUID, UUID?) -> Void)?
    var canMoveTab: ((UUID) -> Bool)?
    var splitTab: ((UUID, SplitDirection) -> Void)?
    var newFile: (() -> Void)?
    var openFiles: (() -> Void)?
    var rename: ((UUID) -> Void)?
    var showInFinder: ((UUID) -> Void)?
    var saveAs: ((UUID) -> Void)?
    var copyPath: ((UUID) -> Void)?
    var agentMenu: ((UUID) -> NSMenu?)?
    var agentIndicator: ((UUID) -> String?)?
    var leadingInset: CGFloat = 85 {
        didSet { if oldValue != leadingInset { needsLayout = true } }
    }
    var groupIsFocused = true {
        didSet {
            guard oldValue != groupIsFocused else { return }
            cells.forEach { $0.groupIsFocused = groupIsFocused }
        }
    }

    // A native drag region covering the whole strip also moves the window under a dragged tab.
    // hitTest returns this view itself only for the free background, leaving cells and buttons alone.
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard window?.contentView?.hitTest(event.locationInWindow) === self else { return }
        guard event.clickCount == 1, !event.modifierFlags.contains(.control) else {
            super.mouseDown(with: event)
            return
        }
        window?.performDrag(with: event)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .titlebar
        blendingMode = .withinWindow
        state = .followsWindowActiveState
        scroll.drawsBackground = false
        scroll.documentView = track
        // VoiceOver reads the tabs as one group of choices.
        track.setAccessibilityElement(true)
        track.setAccessibilityRole(.tabGroup)
        track.setAccessibilityLabel("Tabs")
        scroll.wheel = { [weak self] in self?.scrollWheel(with: $0) }
        configure(previousButton, symbol: "chevron.left", title: "Scroll Tabs Left", identifier: "scrollTabsLeft", action: #selector(scrollLeft))
        configure(nextButton, symbol: "chevron.right", title: "Scroll Tabs Right", identifier: "scrollTabsRight", action: #selector(scrollRight))
        configure(menuButton, symbol: "ellipsis", title: "All Tabs", identifier: "tabsMenu", action: #selector(showMenu))
        marker.wantsLayer = true
        marker.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        marker.isHidden = true
        for view in [scroll, previousButton, nextButton, menuButton, marker] as [NSView] { addSubview(view) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    func update(_ documents: [DocumentModel], active: UUID?) {
        if active != activeID { revealActive = true }
        activeID = active
        // AppKit keeps dependencies for discarded controls on the window. Recreating the strip on
        // every switch or reorder made those entries grow even after the old cells were released.
        let orderChanged = !cells.elementsEqual(documents) { $0.id == $1.id }
        if orderChanged {
            if let closingLayout, documents.contains(where: { closingLayout.tabWidths[$0.id] == nil }) {
                self.closingLayout = nil
            }
            clearInsertion()
            let previous = Dictionary(uniqueKeysWithValues: cells.map { ($0.id, $0) })
            cells = documents.map { previous[$0.id] ?? makeCell($0.id) }
        }
        for (cell, document) in zip(cells, documents) {
            if cell.update(document, active: document.id == active) { needsLayout = true }
        }
        if orderChanged {
            updateAgentIndicators()
            // Keep the accessibility and hit-test order in sync with the visual order.
            track.subviews = cells
            needsLayout = true
        }
    }

    func updateAgentIndicators() {
        for cell in cells { cell.agentAccess = agentIndicator?(cell.id) }
    }

    private func makeCell(_ id: UUID) -> TabCell {
        let cell = TabCell(id: id)
        cell.groupIsFocused = groupIsFocused
        cell.activate = { [weak self] in self?.activateTab($0) }
        cell.close = { [weak self] in self?.closeTab($0) }
        cell.contextMenu = { [weak self, weak cell] in
            guard let document = cell?.document else { return nil }
            return self?.tabMenu(for: document)
        }
        return cell
    }

    override func layout() {
        restoreFrames()
        super.layout()
        if let closingLayout, closingLayout.barWidth != bounds.width { self.closingLayout = nil }
        let tabStart = bounds.minX + leadingInset
        let buttonY = bounds.midY - 12
        let menuX = bounds.maxX - 32
        menuButton.frame = NSRect(x: menuX, y: buttonY, width: 27, height: 24)

        let spacing = CGFloat(max(0, cells.count - 1)) * Self.tabSpacing
        let available = max(0, menuX - tabStart - 4)
        let minimumWidth = CGFloat(cells.count) * Self.minimumTabWidth + spacing
        // In a narrow split the two arrows could leave only the close button visible, even for a single tab.
        // Keep room for a title. The menu and scrolling still reach every tab.
        let arrowsWidth: CGFloat = 44
        let showsArrows = closingLayout?.showsArrows ?? (minimumWidth > available && available >= Self.minimumTabWidth + arrowsWidth)
        previousButton.isHidden = !showsArrows
        nextButton.isHidden = !showsArrows
        previousButton.frame = NSRect(x: menuX - arrowsWidth, y: buttonY, width: arrowsWidth / 2, height: 24)
        nextButton.frame = NSRect(x: menuX - arrowsWidth / 2, y: buttonY, width: arrowsWidth / 2, height: 24)

        let mostRecentOffset = scroll.bounds.minX
        let width = max(0, available - (showsArrows ? arrowsWidth : 0))
        // Keep a visible selection in view as a divider moves, but respect a user who scrolled away from it.
        if width != scroll.frame.width, let active = cells.first(where: { $0.active }), scroll.bounds.intersects(active.frame) {
            revealActive = true
        }
        scroll.frame = NSRect(x: tabStart, y: bounds.minY + 1, width: width, height: max(0, bounds.height - 3))
        let widths = closingLayout.map { frozen in cells.map { frozen.tabWidths[$0.id] ?? $0.idealWidth } }
            ?? widthsFitting(max(0, width - spacing))
        var x: CGFloat = 0
        for (cell, width) in zip(cells, widths) {
            // Snap the accumulated edges, not each width. Otherwise resized labels sit between pixels or leave a gap.
            let frame = NSRect(x: x, y: 1, width: width, height: 27)
            cell.frame = track.backingAlignedRect(frame, options: .alignAllEdgesNearest)
            x += width + Self.tabSpacing
        }
        let contentWidth = cells.last?.frame.maxX ?? 0
        lastTabOffset = tabOffset(atOrAfter: max(0, contentWidth - width))
        // Give the last scroll step room to align a tab and keep the pointer anchored during repeated closes.
        let trackWidth = max(contentWidth, max(lastTabOffset, closingLayout?.offset ?? 0) + width)
        track.setFrameSize(NSSize(width: trackWidth, height: scroll.bounds.height))
        if let closingLayout {
            scroll(to: closingLayout.offset, limit: trackWidth - width)
            return
        }
        var offset = mostRecentOffset
        if revealActive, width > 0 {
            if let cell = cells.first(where: { $0.id == activeID }) {
                if cell.frame.minX < offset { offset = cell.frame.minX }
                if cell.frame.maxX > offset + width {
                    offset = min(cell.frame.minX, tabOffset(atOrAfter: cell.frame.maxX - width))
                }
            }
            revealActive = false
        }
        scroll(to: offset)
    }

    private func widthsFitting(_ budget: CGFloat) -> [CGFloat] {
        let preferred = cells.map(\.idealWidth)
        guard preferred.reduce(0, +) > budget else { return preferred }
        // Below the normal pane minimum, fit one cell down to the space reserved for its close button and dot.
        let minimum = min(Self.minimumTabWidth, max(48, scroll.frame.width))
        guard CGFloat(preferred.count) * minimum <= budget else { return preferred.map { _ in minimum } }
        var remaining = budget
        for (index, width) in preferred.sorted().enumerated() {
            let share = remaining / CGFloat(preferred.count - index)
            if width >= share { return preferred.map { min($0, share) } }
            remaining -= width
        }
        return preferred
    }

    private func configure(_ button: NSButton, symbol: String, title: String, identifier: String, action: Selector) {
        button.bezelStyle = .inline
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageOnly
        button.setAccessibilityIdentifier(identifier)
        button.toolTip = title
        button.target = self
        button.action = action
    }

    private func tabOffset(atOrAfter offset: CGFloat) -> CGFloat {
        cells.first { $0.frame.minX + 0.5 >= offset }?.frame.minX ?? cells.last?.frame.minX ?? 0
    }

    private func scroll(to offset: CGFloat, limit: CGFloat? = nil) {
        scroll.scroll(to: NSPoint(x: min(limit ?? lastTabOffset, max(0, offset)), y: 0))
        previousButton.isEnabled = adjacentTab(forward: false) != nil
        nextButton.isEnabled = adjacentTab(forward: true) != nil
        updateHover(at: window?.mouseLocationOutsideOfEventStream)
        if insertion != nil { updateMarker() }
    }

    private func adjacentTab(forward: Bool) -> TabCell? {
        let offset = scroll.bounds.minX
        if forward {
            return cells.first { $0.frame.minX > offset + 0.5 && $0.frame.minX <= lastTabOffset }
        }
        return cells.last { $0.frame.minX < offset - 0.5 && $0.frame.minX <= lastTabOffset }
    }

    private func stepScroll(forward: Bool) {
        finishClosingSeries()
        layoutSubtreeIfNeeded()
        guard let tab = adjacentTab(forward: forward) else { return }
        scroll(to: tab.frame.minX)
    }

    override func scrollWheel(with event: NSEvent) {
        let horizontal = event.scrollingDeltaX
        let vertical = event.scrollingDeltaY
        let delta = abs(horizontal) >= abs(vertical) ? horizontal : -vertical
        guard delta != 0 else { return }
        if event.hasPreciseScrollingDeltas {
            finishClosingSeries()
            layoutSubtreeIfNeeded()
            scroll(to: scroll.bounds.minX + delta)
        } else {
            stepScroll(forward: delta > 0)
        }
    }

    @objc private func scrollLeft() { stepScroll(forward: false) }
    @objc private func scrollRight() { stepScroll(forward: true) }

    private func closeTab(_ id: UUID) {
        if closingLayout == nil {
            closingLayout = ClosingLayout(barWidth: bounds.width, tabWidths: Dictionary(uniqueKeysWithValues: cells.map { ($0.id, $0.frame.width) }),
                                          offset: scroll.bounds.minX, showsArrows: !previousButton.isHidden)
        }
        close?(id)
    }

    private func finishClosingSeries() {
        guard closingLayout != nil else { return }
        closingLayout = nil
        needsLayout = true
    }

    private func activateTab(_ id: UUID) {
        finishClosingSeries()
        revealActive = true
        activate?(id)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === scroll || hit === track ? self : hit
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), point.x >= scroll.frame.minX, !menuButton.frame.contains(point),
              previousButton.isHidden || point.x < previousButton.frame.minX,
              tab(at: event.locationInWindow) == nil else { return nil }
        return fileMenu()
    }

    private func tabMenu(for document: DocumentModel) -> NSMenu {
        let menu = fileMenu()
        menu.insertItem(.separator(), at: 0)
        var actions = [("Rename…", #selector(renameTab(_:)))]
        if document.url != nil && document.observedVersion != nil {
            actions.append(("Show in Finder", #selector(showTabInFinder(_:))))
        } else if document.isText {
            actions.append(("Save As…", #selector(saveTabAs(_:))))
        }
        if document.url != nil { actions.append(("Copy Path", #selector(copyTabPath(_:)))) }
        actions += [("Close", #selector(closeTabFromMenu(_:))),
                    ("Close Other Tabs", #selector(closeOtherTabsFromMenu(_:)))]
        for (index, (title, action)) in actions.enumerated() {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = document.id
            menu.insertItem(item, at: index)
        }
        if splitTab != nil {
            let submenu = NSMenu(title: "Move Tab to New Group")
            for direction in SplitDirection.allCases {
                let item = submenu.addItem(withTitle: direction.rawValue, action: #selector(moveTabToSplit(_:)), keyEquivalent: "")
                item.representedObject = SplitRequest(tab: document.id, direction: direction)
                item.target = self
            }
            let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            menu.insertItem(item, at: actions.count)
        }
        if let submenu = agentMenu?(document.id) {
            let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            menu.insertItem(item, at: actions.count)
        }
        return menu
    }

    private struct SplitRequest {
        let tab: UUID
        let direction: SplitDirection
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(closeOtherTabsFromMenu(_:)) { return cells.count > 1 }
        if let split = item.representedObject as? SplitRequest { return canMoveTab?(split.tab) != false }
        return true
    }

    private func fileMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "New File", action: #selector(createFile), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Open Files…", action: #selector(chooseFiles), keyEquivalent: "").target = self
        return menu
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        let location = event.locationInWindow
        if !scroll.frame.contains(convert(location, from: nil)) { finishClosingSeries() }
        updateHover(at: location)
        // A layout pass also updates hover in every other pane. Only pointer events own this window-wide flag.
        pointerOverTab?(hoveredTab != nil)
    }
    override func mouseExited(with event: NSEvent) {
        finishClosingSeries()
        updateHover(at: nil)
        pointerOverTab?(false)
    }

    private func tab(at location: NSPoint) -> TabCell? {
        guard scroll.bounds.contains(scroll.convert(location, from: nil)) else { return nil }
        let point = track.convert(location, from: nil)
        return cells.first { $0.frame.contains(point) }
    }

    private func updateHover(at location: NSPoint?) {
        let cell = location.flatMap(tab(at:))
        guard hoveredTab !== cell else { return }
        hoveredTab?.setHovered(false)
        hoveredTab = cell
        cell?.setHovered(true)
    }

    @objc private func createFile() { newFile?() }
    @objc private func chooseFiles() { openFiles?() }
    @objc private func renameTab(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { rename?(id) }
    }
    @objc private func closeTabFromMenu(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { close?(id) }
    }
    @objc private func showTabInFinder(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { showInFinder?(id) }
    }
    @objc private func saveTabAs(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { saveAs?(id) }
    }
    @objc private func copyTabPath(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { copyPath?(id) }
    }
    @objc private func closeOtherTabsFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        finishClosingSeries()
        closeOthers?(id)
    }

    @objc private func moveTabToSplit(_ sender: NSMenuItem) {
        if let request = sender.representedObject as? SplitRequest { splitTab?(request.tab, request.direction) }
    }

    @objc private func showMenu() {
        let menu = NSMenu()
        for cell in cells {
            let item = NSMenuItem(title: cell.dirty ? "\(cell.title) •" : cell.title, action: #selector(selectTab(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = cell.id
            item.state = cell.active ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: menuButton.bounds.minY), in: menuButton)
    }

    @objc private func selectTab(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { activateTab(id) }
    }

    var stripInWindow: NSRect { convert(scroll.frame, to: nil) }

    @discardableResult
    func previewInsertion(_ id: UUID, at point: NSPoint) -> Bool {
        finishClosingSeries()
        layoutSubtreeIfNeeded()
        restoreFrames()
        let previousCursor = track.convert(point, from: nil)
        let visible = scroll.bounds
        // The two auto-scroll zones used to overlap when several groups squeezed the strip below 40 points.
        let edge = min(20, visible.width / 2)
        if previousCursor.x > visible.maxX - edge { scroll(to: visible.minX + 16) }
        else if previousCursor.x < visible.minX + edge { scroll(to: visible.minX - 16) }
        insertion = (id, point)
        return visible.minX != scroll.bounds.minX
    }

    // Use the resting positions for every hit test. Testing the shifted neighbors would flip the
    // target back and forth while the pointer was stationary. The model changes only on mouse-up.
    private func restoreFrames() {
        guard !restingFrames.isEmpty else { return }
        for (cell, frame) in zip(cells, restingFrames) {
            if cell.frame != frame { cell.frame = frame }
            cell.alphaValue = 1
        }
        restingFrames.removeAll(keepingCapacity: true)
    }

    private func updateMarker() {
        restoreFrames()
        insertBefore = nil
        // Scrolling and resizing change which gap is under a stationary pointer.
        guard let insertion, bounds.contains(convert(insertion.point, from: nil)), scroll.frame.width >= 2 else {
            marker.isHidden = true
            return
        }
        let cursor = track.convert(insertion.point, from: nil)
        let source = cells.first { $0.id == insertion.tab }
        let next = cells.first { cell in
            guard cell !== source else { return false }
            if let source, cell.frame.minX < source.frame.minX { return cursor.x <= cell.frame.midX }
            return cursor.x < cell.frame.midX
        }
        insertBefore = next?.id
        let x = previewGap(for: source, before: next)
        let coord = convert(NSPoint(x: x, y: 0), from: track)
        marker.frame = NSRect(x: min(scroll.frame.maxX - 2, max(scroll.frame.minX, coord.x)), y: 4, width: 2, height: 24)
        marker.isHidden = false
    }

    private func previewGap(for source: TabCell?, before next: TabCell?) -> CGFloat {
        let gap = next?.frame.minX ?? cells.last?.frame.maxX ?? 0
        guard let source else { return gap }
        restingFrames = cells.map(\.frame)
        source.alphaValue = 0
        let start = source.frame.minX
        let step = source.frame.width + Self.tabSpacing
        for neighbor in cells where neighbor !== source {
            let origin = neighbor.frame.origin
            if gap <= origin.x && origin.x < start {
                neighbor.setFrameOrigin(NSPoint(x: origin.x + step, y: origin.y))
            } else if start < origin.x && origin.x < gap {
                neighbor.setFrameOrigin(NSPoint(x: origin.x - step, y: origin.y))
            }
        }
        // Moving right closes the old gap first. There is no trailing spacing after the last tab.
        guard gap > start else { return gap }
        return gap - (next == nil ? source.frame.width : step)
    }

    func clearInsertion() { insertion = nil }

    func commitInsertion(_ id: UUID, at point: NSPoint) {
        // The last movement may have missed a layout change. Resolve the gap again without scrolling.
        layoutSubtreeIfNeeded()
        insertion = (id, point)
        let target = insertBefore
        let valid = !marker.isHidden
        clearInsertion()
        if valid, canMoveTab?(id) != false { move?(id, target) }
    }
}

@MainActor
final class TabCell: NSView {
    let id: UUID
    private(set) weak var document: DocumentModel?
    var title: String { label.stringValue }
    private(set) var active = false
    private(set) var dirty = false
    private(set) var idealWidth = TabBarView.minimumTabWidth
    private let label = NSTextField(labelWithString: "")
    private lazy var titleStart = label.leadingAnchor.constraint(equalTo: leadingAnchor)
    private let dismiss = NSButton()
    private let dot = NSView()
    // Sharing uses the close button's space until the pointer enters this tab.
    private let sharedIcon = NSImage(systemSymbolName: "person.crop.circle.badge.checkmark", accessibilityDescription: nil)
    var agentAccess: String? {
        didSet {
            guard oldValue != agentAccess else { return }
            setAccessibilityHelp(agentAccess)
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if agentAccess != nil, dismiss.isHidden, bounds.width >= TabBarView.minimumTabWidth {
            sharedIcon?.draw(in: NSRect(x: 7, y: 6, width: 15, height: 15))
        }
    }
    // Only the empty part of the title bar moves the window. A tab owns its horizontal gesture.
    override var mouseDownCanMoveWindow: Bool { false }
    // AppKit otherwise uses the first press in an inactive editor only to bring its window forward.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var groupIsFocused = true {
        didSet { if oldValue != groupIsFocused { setHovered(!dismiss.isHidden) } }
    }
    var activate: ((UUID) -> Void)?
    var close: ((UUID) -> Void)?
    var contextMenu: (() -> NSMenu?)?

    init(id: UUID) {
        self.id = id
        super.init(frame: NSRect(x: 0, y: 1, width: idealWidth, height: 27))
        label.lineBreakMode = .byTruncatingMiddle
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        // Close is also an action of the tab because its button only appears under the pointer.
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Close Tab") { [weak self] in
            guard let self else { return false }
            close?(id)
            return true
        }])
        dismiss.imageScaling = .scaleProportionallyDown
        dismiss.symbolConfiguration = .init(pointSize: 8, weight: .semibold)
        dismiss.isBordered = false
        dismiss.bezelStyle = .inline
        dismiss.target = self
        dismiss.action = #selector(closeTab)
        dismiss.isHidden = true
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 2.5
        for item in [label, dot, dismiss] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            addSubview(item)
        }
        NSLayoutConstraint.activate([titleStart,
                                     label.trailingAnchor.constraint(lessThanOrEqualTo: dot.leadingAnchor, constant: -5),
                                     label.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     dismiss.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
                                     dismiss.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     dismiss.widthAnchor.constraint(equalToConstant: 22), dismiss.heightAnchor.constraint(equalToConstant: 23),
                                     dot.widthAnchor.constraint(equalToConstant: 5), dot.heightAnchor.constraint(equalToConstant: 5),
                                     dot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), dot.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    required init?(coder: NSCoder) { nil }

    func update(_ document: DocumentModel, active: Bool) -> Bool {
        let title = document.title
        let path = document.displayPath ?? title
        let dirty = document.dirty
        let renamed = self.document == nil || self.title != title
        let selectionChanged = self.document == nil || self.active != active
        self.document = document
        guard renamed || selectionChanged || self.dirty != dirty || toolTip != path else { return false }
        self.active = active
        self.dirty = dirty
        if toolTip != path { toolTip = path }
        if renamed {
            label.stringValue = title
            dismiss.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close \(title)")
            setAccessibilityIdentifier("tab.\(title)")
        }
        if selectionChanged {
            label.font = .systemFont(ofSize: 12, weight: active ? .semibold : .regular)
            label.textColor = active ? .labelColor : .secondaryLabelColor
            setAccessibilityValue(active ? 1 : 0)
        }
        if renamed || selectionChanged {
            idealWidth = max(TabBarView.minimumTabWidth, min(180, label.intrinsicContentSize.width + 53))
        }
        // VoiceOver announces the edited state represented by the dot.
        setAccessibilityLabel(dirty ? "\(title), edited" : title)
        setHovered(!dismiss.isHidden)
        return true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit === dismiss ? dismiss : self
    }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        setHovered(!dismiss.isHidden)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateTitleStart()
    }

    private func updateTitleStart() {
        // A compressed group can leave only an ellipsis if the hidden close button keeps its 22 points.
        titleStart.constant = bounds.width < TabBarView.minimumTabWidth && dismiss.isHidden ? 7 : 29
    }

    func setHovered(_ hovered: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let selection = groupIsFocused ? NSColor.controlAccentColor.withAlphaComponent(0.16) : NSColor.labelColor.withAlphaComponent(0.09)
            layer?.backgroundColor = (active ? selection
                                      : hovered ? NSColor.labelColor.withAlphaComponent(0.055) : .clear).cgColor
            dot.layer?.backgroundColor = NSColor.secondaryLabelColor.cgColor
        }
        if agentAccess != nil, dismiss.isHidden == hovered { needsDisplay = true }
        dismiss.isHidden = !hovered
        dot.isHidden = !dirty
        updateTitleStart()
    }

    func dragPreview() -> NSImage {
        // Drawing the unbounded title cut off the extension and lost the edited dot during a drag.
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = label.lineBreakMode
        let caption = NSAttributedString(string: title, attributes: [.font: label.font ?? NSFont.systemFont(ofSize: 12),
                                                                    .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
        let dotFrame = dirty ? dot.frame : nil
        return NSImage(size: bounds.size, flipped: false) { rect in
            NSColor.controlBackgroundColor.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
            caption.draw(in: NSRect(x: 8, y: 5, width: rect.width - 26, height: 17))
            if let dotFrame {
                NSColor.secondaryLabelColor.setFill()
                NSBezierPath(ovalIn: dotFrame).fill()
            }
            return true
        }
    }

    override func accessibilityPerformPress() -> Bool { activate?(id); return true }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu = contextMenu?() else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY), in: self)
        return true
    }
    @objc private func closeTab() { close?(id) }
}
