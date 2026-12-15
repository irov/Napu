import AppKit

/// The matches of one tab for Find All in Open Tabs. `revision` is the text they were found in: once the tab changes,
/// a result leads to its line instead of selecting a range that may now hold other text.
struct TabSearchResult: Sendable {
    let document: UUID
    let title: String
    let path: String?
    let revision: Int
    let hits: [SearchHit]
}

@MainActor
private final class ResultGroup: NSObject {
    let result: TabSearchResult
    private(set) var lines: [ResultLine] = []

    init(_ result: TabSearchResult) {
        self.result = result
        super.init()
        lines = result.hits.map { ResultLine(hit: $0, group: self) }
    }
}

@MainActor
private final class ResultLine: NSObject {
    let hit: SearchHit
    unowned let group: ResultGroup

    init(hit: SearchHit, group: ResultGroup) {
        self.hit = hit
        self.group = group
    }
}

/// Return opens the selected result, like a click.
@MainActor
private final class ResultsOutlineView: NSOutlineView {
    override func keyDown(with event: NSEvent) {
        if [36, 76].contains(event.keyCode) { sendAction(doubleAction, to: target) } else { super.keyDown(with: event) }
    }
}

/// Search Results: every match of Find All in Open Tabs, grouped by tab, like the results pane of Notepad++.
@MainActor
final class SearchResultsWindowController: NSWindowController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private static let frameName = "N Search Results"
    private let outline = ResultsOutlineView()
    private let summary = NSTextField(labelWithString: "")
    private var groups: [ResultGroup] = []
    private var positioned = false
    /// Opens a result: the tab, the match, the revision it was found in, and whether the editor takes the keyboard.
    /// A click only shows the match, so the arrow keys keep moving through the results; Return and a double click
    /// go to the editor.
    var open: ((UUID, SearchHit, Int, Bool) -> Void)?

    init() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 300),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.identifier = NSUserInterfaceItemIdentifier("searchResultsWindow")
        panel.title = "Search Results"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.minSize = NSSize(width: 360, height: 160)
        panel.setFrameAutosaveName(Self.frameName)
        panel.contentView = makeContent()
    }

    required init?(coder: NSCoder) { nil }

    private func makeContent() -> NSView {
        let root = NSVisualEffectView()
        root.material = .windowBackground
        root.blendingMode = .withinWindow
        summary.font = .systemFont(ofSize: 11)
        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byTruncatingTail
        summary.setAccessibilityIdentifier("searchResultsSummary")
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.rowSizeStyle = .small
        outline.style = .plain
        outline.usesAlternatingRowBackgroundColors = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(showSelected)
        outline.doubleAction = #selector(goToSelected)
        outline.setAccessibilityLabel("Search Results")
        outline.setAccessibilityIdentifier("searchResults")
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        for view in [summary, scroll] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([summary.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
                                     summary.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
                                     summary.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
                                     scroll.topAnchor.constraint(equalTo: summary.bottomAnchor, constant: 6),
                                     scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
                                     scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
                                     scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8)])
        return root
    }

    func show(_ results: [TabSearchResult], summary text: String, over editor: NSWindow) {
        guard let window else { return }
        groups = results.map(ResultGroup.init)
        summary.stringValue = text
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
        if let first = groups.first?.lines.first { outline.selectRowIndexes([outline.row(forItem: first)], byExtendingSelection: false) }
        if !positioned {
            positioned = true
            if !window.setFrameUsingName(Self.frameName) {
                let available = editor.screen?.visibleFrame ?? editor.frame
                let origin = NSPoint(x: editor.frame.minX + 40, y: max(available.minY, editor.frame.minY + 40))
                window.setFrameOrigin(origin)
            }
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(outline)
    }

    func message(_ text: String) { summary.stringValue = text }

    func closeIfKey() -> Bool {
        guard let window, window.isKeyWindow else { return false }
        window.performClose(nil)
        return true
    }

    /// The rows as they read, for tests: a tab's title and count, then `line: excerpt` for each match.
    var rowTexts: [String] {
        (0..<outline.numberOfRows).compactMap { row in
            switch outline.item(atRow: row) {
            case let group as ResultGroup: title(of: group).string
            case let line as ResultLine: text(of: line).string
            default: nil
            }
        }
    }

    /// Opens the result in `row` as a click does, or as Return does with `focus`.
    func openRow(_ row: Int, focus: Bool = false) {
        outline.selectRowIndexes([row], byExtendingSelection: false)
        openSelected(focus: focus)
    }

    @objc private func showSelected() { openSelected(focus: false) }
    @objc private func goToSelected() { openSelected(focus: true) }

    private func openSelected(focus: Bool) {
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        switch outline.item(atRow: row) {
        case let line as ResultLine:
            open?(line.group.result.document, line.hit, line.group.result.revision, focus)
        case let group as ResultGroup:
            if let first = group.lines.first { open?(group.result.document, first.hit, group.result.revision, focus) }
        default:
            break
        }
    }

    // MARK: Outline

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item else { return groups.count }
        return (item as? ResultGroup)?.lines.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let group = item as? ResultGroup else { return groups[index] }
        return group.lines[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { item is ResultGroup }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("resultCell")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView ?? {
            let cell = NSTableCellView()
            cell.identifier = identifier
            let field = NSTextField(labelWithString: "")
            field.lineBreakMode = .byTruncatingTail
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            cell.textField = field
            NSLayoutConstraint.activate([field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                                         field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                                         field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }()
        switch item {
        case let group as ResultGroup:
            cell.textField?.attributedStringValue = title(of: group)
            cell.toolTip = group.result.path
        case let line as ResultLine:
            cell.textField?.attributedStringValue = text(of: line)
            cell.toolTip = nil
        default:
            break
        }
        return cell
    }

    private func title(of group: ResultGroup) -> NSAttributedString {
        let count = group.result.hits.count
        let text = NSMutableAttributedString(string: group.result.title, attributes: [.font: NSFont.boldSystemFont(ofSize: 12)])
        text.append(NSAttributedString(string: "  \(count == 1 ? "1 match" : "\(count.formatted()) matches")",
                                       attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        return text
    }

    private func text(of line: ResultLine) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let text = NSMutableAttributedString(string: "\(line.hit.line): ",
                                             attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
        let excerpt = NSMutableAttributedString(string: line.hit.excerpt, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        let match = NSIntersectionRange(line.hit.excerptMatch, NSRange(location: 0, length: excerpt.length))
        if match.length > 0 {
            excerpt.addAttributes([.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold),
                                   .backgroundColor: NSColor.findHighlightColor.withAlphaComponent(0.35)], range: match)
        }
        text.append(excerpt)
        return text
    }
}
