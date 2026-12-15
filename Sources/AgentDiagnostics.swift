import AppKit

/// Diagnostics belong to a particular version of an open tab. The gutter and the list share
/// the same rows, even if the tab moves to a different pane or window.
@MainActor
final class AgentDiagnostics: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Item {
        let range: NSRange
        let severity: String
        let message: String
        let replacement: String?

        fileprivate var priority: Int {
            switch severity {
            case "error": 0
            case "warning": 1
            case "info": 2
            default: 3
            }
        }

        fileprivate var color: NSColor {
            switch severity {
            case "error": .systemRed
            case "warning": .systemOrange
            case "info": .systemBlue
            default: .systemTeal
            }
        }
    }

    @MainActor
    private struct Source {
        weak var document: DocumentModel?
        weak var ruler: EditorRuler?
        let revision: Int
        let markers: EditorRuler.Markers
        let reveal: (NSRange) -> Void
        let propose: (TextEdit) -> Void

        func removeMarkers() {
            if ruler?.diagnosticMarkers === markers { ruler?.diagnosticMarkers = nil }
        }
    }

    private struct Row {
        let id: UUID
        let line: Int
        let item: Item
    }

    private var sources: [UUID: Source] = [:]
    private var rows: [Row] = []
    private(set) var panel: NSPanel?
    private lazy var table = NSTableView()
    private lazy var message = NSTextView()
    private lazy var review = NSButton(title: "Review Fix…", target: self, action: #selector(reviewFix))
    private lazy var go = NSButton(title: "Go to Line", target: self, action: #selector(revealSelected))

    func show(_ items: [Item], document: DocumentModel, editor: EditorAdapter,
              reveal: @escaping (NSRange) -> Void, propose: @escaping (TextEdit) -> Void) {
        let id = document.id
        guard !items.isEmpty else { clear(id); return }
        let ruler = editor.scrollView.verticalRulerView as? EditorRuler
        // Several notes can start on the same line. Its most severe one gets the marker
        // and opens first, with the others immediately below it in the list.
        let additions = items.map { Row(id: id, line: editor.lineIndex.row(at: $0.range.location) + 1, item: $0) }
            .sorted { ($0.line, $0.item.priority, $0.item.range.location) < ($1.line, $1.item.priority, $1.item.range.location) }
        let colors = Dictionary(additions.map { ($0.line, $0.item.color) }, uniquingKeysWith: { first, _ in first })
        let markers = EditorRuler.Markers(colors: colors) { [weak self] line in
            self?.openMarker(id: id, line: line)
        }
        remove(id)
        sources[id] = Source(document: document, ruler: ruler, revision: document.revision, markers: markers,
                             reveal: reveal, propose: propose)
        ruler?.diagnosticMarkers = markers
        let first = rows.count
        rows.append(contentsOf: additions)
        if panel == nil { panel = makePanel(over: editor.scrollView.window) }
        reload(selecting: first)
        panel?.orderFront(nil)
    }

    private func remove(_ id: UUID) {
        guard let source = sources.removeValue(forKey: id) else { return }
        source.removeMarkers()
        rows.removeAll { $0.id == id }
    }

    func clear(_ id: UUID) {
        guard sources[id] != nil else { return }
        let index = rows.prefix(max(0, table.selectedRow)).count { $0.id != id }
        remove(id)
        reload(selecting: index)
    }

    func clearAll() {
        for source in sources.values { source.removeMarkers() }
        sources.removeAll()
        rows.removeAll()
        reload(selecting: 0)
    }

    private func reload(selecting index: Int) {
        guard let panel else { return }
        table.reloadData()
        panel.title = "Agent Diagnostics (\(rows.count))"
        if rows.isEmpty {
            panel.orderOut(nil)
            message.string = ""
        } else {
            select(min(index, rows.count - 1))
        }
    }

    private func select(_ index: Int) {
        table.selectRowIndexes([index], byExtendingSelection: false)
        table.scrollRowToVisible(index)
        displayMessage()
    }

    private func openMarker(id: UUID, line: Int) {
        guard let index = rows.firstIndex(where: { $0.id == id && $0.line == line }) else { return }
        select(index)
        revealSelected()
        if !rows.isEmpty {
            panel?.makeKeyAndOrderFront(nil)
            panel?.makeFirstResponder(table)
        }
    }

    // A user can still click a displayed note while a tab is being edited or reloaded.
    // Resolve the revision at the action, before handing its range to the editor.
    private func currentNote() -> (Source, Item)? {
        guard rows.indices.contains(table.selectedRow) else { return nil }
        let row = rows[table.selectedRow]
        guard let source = sources[row.id], let document = source.document, document.revision == source.revision else {
            clear(row.id)
            return nil
        }
        return (source, row.item)
    }

    @objc private func revealSelected() {
        guard let (source, item) = currentNote() else { return }
        source.reveal(item.range)
    }

    @objc private func reviewFix() {
        guard let (source, item) = currentNote(), let replacement = item.replacement else { return }
        // A floating utility panel would cover the side-by-side review. The markers can reopen it.
        panel?.orderOut(nil)
        source.propose(TextEdit(range: item.range, replacement: replacement))
    }

    func tableViewSelectionDidChange(_ notification: Notification) { displayMessage() }

    private func displayMessage() {
        let item = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].item : nil
        message.string = item?.message ?? ""
        message.scrollRangeToVisible(NSRange(location: 0, length: 0))
        review.isEnabled = item?.replacement != nil
        go.isEnabled = item != nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
        guard let key = tableColumn?.identifier else { return nil }
        let label = tableView.makeView(withIdentifier: key, owner: self) as? NSTextField ?? NSTextField(labelWithString: "")
        label.identifier = key
        let row = rows[index]
        switch key.rawValue {
        case "severity":
            let text = NSMutableAttributedString(string: "●  ", attributes: [.foregroundColor: row.item.color])
            text.append(NSAttributedString(string: row.item.severity.capitalized, attributes: [.font: NSFont.boldSystemFont(ofSize: 11)]))
            label.attributedStringValue = text
            label.setAccessibilityLabel(row.item.severity.capitalized)
        case "location":
            let title = sources[row.id]?.document?.title ?? ""
            label.lineBreakMode = .byTruncatingMiddle
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.stringValue = "\(title):\(row.line)"
            label.toolTip = label.stringValue
        default:
            label.lineBreakMode = .byTruncatingTail
            label.font = .systemFont(ofSize: 12)
            label.stringValue = row.item.message
        }
        return label
    }

    private func makePanel(over window: NSWindow?) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: 300),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier("agentDiagnostics")
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 350, height: 240)
        for (name, width) in [("severity", 70), ("location", 124), ("message", 250)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(name))
            column.width = CGFloat(width)
            column.resizingMask = name == "message" ? .autoresizingMask : []
            table.addTableColumn(column)
        }
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 22
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.action = #selector(revealSelected)
        table.setAccessibilityLabel("Agent diagnostics")
        let list = NSScrollView()
        list.documentView = table
        list.hasVerticalScroller = true
        list.borderType = .bezelBorder

        let detail = NSScrollView()
        detail.hasVerticalScroller = true
        message.isEditable = false
        message.drawsBackground = false
        message.textContainerInset = NSSize(width: 0, height: 4)
        message.autoresizingMask = [.width]
        message.isVerticallyResizable = true
        message.textContainer?.widthTracksTextView = true
        message.font = .systemFont(ofSize: 13)
        message.setAccessibilityLabel("Diagnostic message")
        detail.documentView = message
        detail.drawsBackground = false
        go.keyEquivalent = "\r"
        let content = NSView()
        panel.contentView = content
        for view in [list, detail, review, go] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            list.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            list.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            detail.leadingAnchor.constraint(equalTo: list.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: list.trailingAnchor),
            detail.topAnchor.constraint(equalTo: list.bottomAnchor, constant: 6),
            detail.heightAnchor.constraint(equalTo: content.heightAnchor, multiplier: 0.3),
            go.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 8),
            go.trailingAnchor.constraint(equalTo: list.trailingAnchor),
            go.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            review.trailingAnchor.constraint(equalTo: go.leadingAnchor, constant: -8),
            review.centerYAnchor.constraint(equalTo: go.centerYAnchor)
        ])
        if let frame = window?.frame {
            panel.setFrameOrigin(NSPoint(x: frame.maxX - panel.frame.width - 18, y: frame.minY + 28))
            panel.setFrame(panel.constrainFrameRect(panel.frame, to: window?.screen), display: false)
        } else {
            panel.center()
        }
        return panel
    }
}
