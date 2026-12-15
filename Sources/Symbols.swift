import AppKit
import SwiftTreeSitter

struct DocumentSymbol: Equatable, Sendable {
    enum Kind: Sendable {
        case type, function, method, property, heading

        var image: NSImage? {
            let name = switch self {
            case .type: "t.square"
            case .function: "f.square"
            case .method: "m.square"
            case .property: "p.square"
            case .heading: "number"
            }
            return NSImage(systemSymbolName: name, accessibilityDescription: nil)
        }
    }

    let name: String
    let kind: Kind
    /// The symbol's name in the document, which Go to Symbol selects.
    let range: NSRange
    let line: Int
    let depth: Int
}

enum SymbolIndexError: Error { case unsupported, parse }

/// Definitions for Go to Symbol from Tree-sitter `tags.scm` queries.
/// Grammars without upstream tags get the small queries below.
enum SymbolIndex {
    private static let ownQueries: [Language: String] = [
        .objc: """
        (class_interface . (identifier) @name) @definition.class
        (class_implementation . (identifier) @name) @definition.class
        (protocol_declaration . (identifier) @name) @definition.interface
        (method_definition) @definition.method
        """,
        .bash: "(function_definition name: (word) @name) @definition.function",
        .css: """
        (rule_set (selectors) @name) @definition.selector
        (keyframes_statement (keyframes_name) @name) @definition.selector
        """,
        .markdown: """
        (atx_heading heading_content: (_) @name) @definition.heading
        (setext_heading heading_content: (_) @name) @definition.heading
        """,
    ]

    private static func querySources(_ language: Language) -> [URL?]? {
        switch language {
        case .c, .cpp, .swift, .java, .kotlin, .python, .go, .javascript: [NapuGrammars.tagsQuery(language)]
        case .typescript: [NapuGrammars.tagsQuery(.javascript), NapuGrammars.tagsQuery(.typescript)]
        case .objc: [NapuGrammars.tagsQuery(.c)]
        case .bash, .css, .markdown: []
        case .plain, .json, .xml, .html, .yaml: nil
        }
    }

    static func supports(_ language: Language) -> Bool { querySources(language) != nil }

    static func symbols(in text: String, language: Language) throws -> [DocumentSymbol] {
        guard let sources = querySources(language), let pointer = NapuGrammars.parser(language) else {
            throw SymbolIndexError.unsupported
        }
        var rules = Data()
        for source in sources {
            guard let source else { throw SymbolIndexError.unsupported }
            rules.append(try Data(contentsOf: source))
            rules.append(10)
        }
        if let own = ownQueries[language] { rules.append(Data(own.utf8)) }
        let grammar = SwiftTreeSitter.Language(pointer)
        let parser = Parser()
        try parser.setLanguage(grammar)
        guard let tree = parser.parse(text) else { throw SymbolIndexError.parse }
        let query = try Query(language: grammar, data: rules)
        let source = text as NSString
        let context = SwiftTreeSitter.Predicate.Context(string: text)

        struct Definition {
            var name: String
            var kind: DocumentSymbol.Kind
            var nameRange: NSRange
            var body: NSRange
            var isLocal: Bool
        }
        var byName: [NSRange: Definition] = [:]
        for match in query.execute(in: tree).resolve(with: context) {
            guard let definition = match.captures.first(where: { $0.nameComponents.first == "definition" }) else { continue }
            let label = definition.nameComponents.dropFirst().first ?? ""
            let kind: DocumentSymbol.Kind = switch label {
            case "function": .function
            case "method": .method
            case "heading": .heading
            case "constant", "property", "field", "variable": .property
            default: .type
            }
            let named = match.captures.first { $0.name == "name" }
            let nameRange = named?.node.range ?? NSRange(location: definition.node.range.location, length: 0)
            var name = named.map { source.substring(with: $0.node.range) } ?? signature(of: definition.node.range, in: source)
            name = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if name.count > 120 { name = String(name.prefix(119)) + "…" }
            guard !name.isEmpty else { continue }
            let isLocal = kind == .property && isInsideBody(definition.node)
            let candidate = Definition(name: name, kind: kind, nameRange: nameRange, body: definition.node.range, isLocal: isLocal)
            if var existing = byName[nameRange] {
                // Some tags match one definition twice, for example a Swift method as a function and as a method of its class.
                if existing.kind == .function, kind == .method { existing.kind = .method }
                if candidate.body.length < existing.body.length { existing.body = candidate.body }
                byName[nameRange] = existing
            } else {
                byName[nameRange] = candidate
            }
        }

        // Local variables inside function bodies, closures and accessors would bury the outline.
        let definitions = byName.values.filter { !$0.isLocal }.sorted { $0.nameRange.location < $1.nameRange.location }
        let index = LineIndex(text)
        let headingLevels = definitions.filter { $0.kind == .heading }.map { headingLevel($0.body, in: source) }
        let topLevel = headingLevels.min() ?? 1
        var headingIndex = 0
        // Types that enclose the current position, innermost last. Definitions arrive in document order, so one pass is enough.
        var open: [NSRange] = []
        return definitions.map { definition in
            let location = definition.nameRange.location
            open.removeAll { NSMaxRange($0) <= location }
            let depth: Int
            if definition.kind == .heading {
                depth = headingLevels[headingIndex] - topLevel
                headingIndex += 1
            } else {
                depth = open.filter { $0 != definition.body && NSLocationInRange(location, $0) }.count
            }
            if definition.kind == .type { open.append(definition.body) }
            return DocumentSymbol(name: definition.name, kind: definition.kind, range: definition.nameRange,
                                  line: index.row(at: location) + 1, depth: depth)
        }
    }

    /// Node types that hold statements, in the grammars whose tags mark variables.
    private static let bodies: Set<String> = [
        "function_body", "computed_property", "lambda_literal", "statement_block", "block", "compound_statement",
        "willset_clause", "didset_clause", "anonymous_initializer", "control_structure_body",
        "if_statement", "guard_statement", "for_statement", "while_statement", "repeat_while_statement", "do_statement",
    ]

    private static func isInsideBody(_ node: Node) -> Bool {
        var current = node.parent
        while let parent = current {
            if let type = parent.nodeType, bodies.contains(type) { return true }
            current = parent.parent
        }
        return false
    }

    /// The first line of a definition without its body, such as `- (void)viewDidLoad`.
    private static func signature(of range: NSRange, in text: NSString) -> String {
        let head = text.substring(with: NSRange(location: range.location, length: min(range.length, 300)))
        return String(head.prefix { $0 != "{" && $0 != ";" && $0 != "\n" }).trimmingCharacters(in: .whitespaces)
    }

    private static func headingLevel(_ range: NSRange, in text: NSString) -> Int {
        let heading = text.substring(with: range)
        let hashes = heading.prefix { $0 == "#" }.count
        if hashes > 0 { return hashes }
        return heading.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("=") ? 1 : 2
    }
}

/// A filterable list of the document's symbols, shown over the top of the editor window.
@MainActor
final class SymbolPicker: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { close() }
    }

    private let field = NSSearchField()
    private let table = NSTableView()
    private let symbols: [DocumentSymbol]
    private var shown: [DocumentSymbol]
    private let choose: (DocumentSymbol) -> Void
    var closed: (() -> Void)?

    init(symbols: [DocumentSymbol], current: Int, choose: @escaping (DocumentSymbol) -> Void) {
        self.symbols = symbols
        self.shown = symbols
        self.choose = choose
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 380), styleMask: [.titled, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init(window: panel)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.identifier = NSUserInterfaceItemIdentifier("symbolPicker")
        panel.contentView = makeContent()
        let selected = symbols.lastIndex { $0.range.location <= current } ?? 0
        if !symbols.isEmpty {
            table.selectRowIndexes([selected], byExtendingSelection: false)
            table.scrollRowToVisible(selected)
        }
    }

    required init?(coder: NSCoder) { nil }

    func present(over parent: NSWindow) {
        guard let window else { return }
        let frame = parent.frame
        window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2, y: frame.maxY - window.frame.height - 60))
        parent.addChildWindow(window, ordered: .above)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(field)
    }

    private func makeContent() -> NSView {
        let root = NSVisualEffectView()
        root.material = .menu
        root.state = .active
        field.placeholderString = symbols.isEmpty ? "No symbols in this document" : "Go to Symbol"
        field.delegate = self
        field.setAccessibilityIdentifier("symbolField")
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("symbol"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 22
        table.style = .plain
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(chooseSelected)
        table.setAccessibilityIdentifier("symbolList")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        for view in [field, scroll] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([field.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
                                     field.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
                                     field.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
                                     scroll.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 8),
                                     scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                                     scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                                     scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor)])
        return root
    }

    /// Keeps symbols whose name contains the typed letters in order, so "vdl" finds viewDidLoad.
    static func filter(_ symbols: [DocumentSymbol], by query: String) -> [DocumentSymbol] {
        let needle = query.lowercased().filter { !$0.isWhitespace }
        guard !needle.isEmpty else { return symbols }
        return symbols.filter { symbol in
            var rest = Substring(needle)
            for character in symbol.name.lowercased() where character == rest.first {
                rest = rest.dropFirst()
                if rest.isEmpty { return true }
            }
            return false
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        shown = Self.filter(symbols, by: field.stringValue)
        table.reloadData()
        if !shown.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false); table.scrollRowToVisible(0) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            guard !shown.isEmpty else { return true }
            let step = commandSelector == #selector(NSResponder.moveUp(_:)) ? -1 : 1
            let row = min(shown.count - 1, max(0, table.selectedRow + step))
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            chooseSelected()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            window?.close()
            return true
        default:
            return false
        }
    }

    @objc private func chooseSelected() {
        guard shown.indices.contains(table.selectedRow) else { return }
        let symbol = shown[table.selectedRow]
        window?.close()
        choose(symbol)
    }

    func windowDidResignKey(_ notification: Notification) { window?.close() }

    func windowWillClose(_ notification: Notification) {
        if let window, let parent = window.parent { parent.removeChildWindow(window) }
        closed?()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let symbol = shown[row]
        let icon = NSImageView(image: symbol.kind.image ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        let name = NSTextField(labelWithString: symbol.name)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let line = NSTextField(labelWithString: String(symbol.line))
        line.textColor = .secondaryLabelColor
        line.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let stack = NSStackView(views: [icon, name, NSView(), line])
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 12 + CGFloat(min(symbol.depth, 6)) * 14, bottom: 0, right: 12)
        return stack
    }
}
