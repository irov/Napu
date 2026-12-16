import AppKit

/// One text tab's editor: the native text view, line index and editing commands.
@MainActor
final class EditorAdapter: NSObject {
    enum LineCommand { case indent, outdent, duplicate, moveUp, moveDown }

    let scrollView: NSScrollView
    private let engine: EditorTextView
    var textView: NSView { engine }
    private(set) var lineIndex = LineIndex()
    private let simplified: Bool
    private let wrapsLines: Bool
    private var settings: EditorPreferences?
    private var isLoading = false
    /// The selection moved while an edit was in progress; it is reported after the edit.
    private var selectionMovedDuringEdit = false
    private var bracketTints: [NSRange] = []
    private var tintedScope: NSRange?
    private var decorationsSuspended = false
    private var edits = 0
    private var caretCache: (location: Int, edits: Int, value: (line: Int, column: Int))?
    /// The tab's own indentation, detected from its file or chosen in the status bar; `nil` uses Settings. Tab
    /// characters are always drawn at the Settings width.
    var indentation: Indentation?
    /// Find in Selection limits searches to this range and tints it.
    var searchScope: NSRange? { didSet { if searchScope != oldValue { updateDecorations() } } }
    /// Called when edits remove all the text of the Find in Selection scope.
    var searchScopeCleared: (() -> Void)?
    var edited: ((TextEdit) -> Void)?
    var positionChanged: (() -> Void)?
    var visibleRangeChanged: (() -> Void)?
    var openFiles: (([URL]) -> Void)? {
        get { engine.editorEvents.openFiles }
        set { engine.editorEvents.openFiles = newValue }
    }
    var magnified: ((NSEvent) -> Void)? {
        get { engine.editorEvents.magnified }
        set { engine.editorEvents.magnified = newValue }
    }
    var appearanceChanged: (() -> Void)? {
        get { engine.editorEvents.appearanceChanged }
        set { engine.editorEvents.appearanceChanged = newValue }
    }
    var agentMenu: (() -> NSMenu?)? {
        get { engine.editorEvents.agentMenu }
        set { engine.editorEvents.agentMenu = newValue }
    }
    /// The text length, from the text storage, which every range is checked against.
    var length: Int { engine.textLength }
    var isEditable: Bool { engine.isEditable }
    func setEditable(_ editable: Bool) { engine.isEditable = editable }
    var selection: NSRange { engine.primarySelection }

    /// `wrapsLines` forces soft wrapping: TextKit 2 lays out an unwrapped line as a single fragment,
    /// so typing slows down linearly with its length and lines of a few hundred KiB stall layout entirely.
    init(preferences: EditorPreferences, simplified: Bool, wrapsLines: Bool = false) {
        self.simplified = simplified
        self.wrapsLines = wrapsLines
        let frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        engine = EditorTextView(editorFrame: frame)
        scrollView = EditorScrollView(frame: frame)
        super.init()
        scrollView.contentView = EditorClipView(frame: scrollView.contentView.frame)
        scrollView.documentView = engine
        scrollView.clipsToBounds = true
        scrollView.hasVerticalScroller = true
        // Overlay thumbs fade even when more text is available, so the mouse loses its drag target.
        scrollView.scrollerStyle = .legacy
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.borderType = .noBorder
        scrollView.contentView.postsBoundsChangedNotifications = true
        engine.install(in: scrollView, lineIndex: { [weak self] in self?.lineIndex })
        let events = engine.editorEvents
        events.key = { [weak self] in self?.handleKey($0) ?? false }
        events.edited = { [weak self] in self?.engineEdited($0) }
        events.selectionChanged = { [weak self] in self?.engineSelectionChanged() }
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        apply(preferences)
    }

    func apply(_ preferences: EditorPreferences) {
        guard settings != preferences else { return }
        let previous = settings
        settings = preferences
        engine.apply(preferences, previous: previous, wraps: wrapsLines || (preferences.wraps && !simplified),
                     showsInvisibles: preferences.showsInvisibles && !simplified)
    }

    func load(_ text: String, index: LineIndex? = nil) {
        isLoading = true
        engine.loadText(text)
        lineIndex = index ?? LineIndex(text)
        engine.undoManager?.removeAllActions()
        edits += 1
        bracketTints.removeAll()
        engine.lineCountChanged(lineIndex.starts.count)
        isLoading = false
    }

    func snapshot() -> String { engine.currentText() }

    func selectedText() -> String { substring(selection) }

    func textPrefix(upTo limit: Int) -> String {
        substring(NSRange(location: 0, length: min(length, limit)))
    }

    func position() -> EditorPosition {
        let range = selection
        let clip = scrollView.contentView
        // Save the offset from the first column, accounting for any leading inset of the clip view.
        let x = max(0, clip.bounds.minX + clip.contentInsets.left)
        return EditorPosition(location: range.location == NSNotFound ? 0 : range.location, length: range.length,
                              scrollX: Double(x), scrollY: Double(clip.bounds.minY))
    }

    func restore(_ position: EditorPosition) {
        select(position.range, reveal: false)
        scrollView.layoutSubtreeIfNeeded()
        let clip = scrollView.contentView
        // A saved vertical offset can exceed the scroll range after the end padding shrinks.
        var proposedBounds = clip.bounds
        proposedBounds.origin.y = max(0, position.scrollY)
        let y = clip.constrainBoundsRect(proposedBounds).minY
        clip.scroll(to: NSPoint(x: max(0, position.scrollX) - clip.contentInsets.left, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    func select(_ range: NSRange, reveal: Bool = true) {
        engine.selectRange(clamped(range), reveal: reveal)
    }

    /// `range` limited to the text.
    private func clamped(_ range: NSRange) -> NSRange {
        let length = self.length
        let start = min(max(0, range.location), length)
        return NSRange(location: start, length: min(max(0, range.length), length - start))
    }

    func visibleCharacterRange() -> NSRange { engine.visibleCharacterRange() }

    func visibleRange() -> NSRange { engine.visibleTextRange() }

    /// The 1-based line at the top of the visible area, which Markdown Preview scrolls to.
    var topLine: Int? { engine.topVisibleLocation().map { lineIndex.row(at: min($0, lineIndex.length)) + 1 } }

    /// Characters and lines covered by all selections, or `nil` when nothing is selected.
    var selectionSummary: (characters: Int, lines: Int)? {
        let ranges = selectedRanges.filter { $0.length > 0 }
        guard !ranges.isEmpty else { return nil }
        let units = ranges.reduce(0) { $0 + $1.length }
        // Counting characters walks the text; large selections report UTF-16 units, which differ only for emoji and the like.
        let characters = units <= 200_000 ? ranges.reduce(0) { $0 + substring($1).count } : units
        let lines = ranges.reduce(0) { total, range in
            total + lineIndex.row(at: max(range.location, NSMaxRange(range) - 1)) - lineIndex.row(at: range.location) + 1
        }
        return (characters, lines)
    }

    private var selectedRanges: [NSRange] { engine.selectedTextRanges }
    private var selectionCount: Int { engine.selectedTextRanges.count }

    /// Line and column of the caret. Scrolling asks for it on every step, so it is cached until the caret or text moves.
    /// Beyond 10,000 UTF-16 units into a line the column counts units instead of characters, so a huge line stays fast.
    var caret: (line: Int, column: Int) {
        let offset = min(lineIndex.length, selection.location)
        if let cache = caretCache, cache.location == offset, cache.edits == edits { return cache.value }
        let row = lineIndex.row(at: offset)
        let start = lineIndex.starts[row]
        let units = offset - start
        let column = (units > 10_000 ? units : substring(NSRange(location: start, length: units)).count) + 1
        caretCache = (offset, edits, (row + 1, column))
        return (row + 1, column)
    }

    func go(toLine line: Int) {
        let row = min(lineIndex.starts.count - 1, max(0, line - 1))
        select(NSRange(location: lineIndex.starts[row], length: 0))
    }

    /// True while an input method is composing text. The composed text is not final yet, so nothing else edits
    /// the text until it is: an edit before it would leave the text view's marked range pointing at other characters.
    var isComposing: Bool { engine.hasMarkedText() }

    /// Whether an edit can start now; a refused edit during a composition beeps.
    private func acceptsEdit() -> Bool {
        guard isEditable else { return false }
        if isComposing { NSSound.beep(); return false }
        return true
    }

    @discardableResult
    func replace(_ range: NSRange, with replacement: String, select newSelection: NSRange? = nil, name: String) -> Bool {
        guard acceptsEdit(), range.location <= length, range.length <= length - range.location else { return false }
        engine.editAsStep(name) { engine.replaceText(in: range, with: replacement) }
        let end = range.location + replacement.utf16.count
        select(newSelection ?? NSRange(location: end, length: 0))
        return true
    }

    func command(_ command: LineCommand) {
        guard acceptsEdit(), let settings else { return }
        let selection = self.selection
        let first = lineIndex.row(at: min(length, selection.location))
        let last = lineIndex.row(at: min(length, selection.location + max(0, selection.length - 1)))
        let range = NSUnionRange(lineIndex.range(of: first), lineIndex.range(of: last))
        let block = substring(range)
        switch command {
        case .indent, .outdent:
            let unit = indentUnit(settings)
            let indentation = unit.usesSpaces ? String(repeating: " ", count: unit.width) : "\t"
            let hasNewline = block.hasSuffix("\n")
            let content = hasNewline ? String(block.dropLast()) : block
            let changed = content.components(separatedBy: "\n").map { line in
                if command == .indent { return indentation + line }
                if line.hasPrefix("\t") { return String(line.dropFirst()) }
                return String(line.dropFirst(line.prefix(unit.width).prefix { $0 == " " }.count))
            }.joined(separator: "\n") + (hasNewline ? "\n" : "")
            guard changed != block else { return }
            let next = selection.length == 0
                ? NSRange(location: max(range.location, selection.location + changed.utf16.count - range.length), length: 0)
                : NSRange(location: range.location, length: changed.utf16.count)
            replace(range, with: changed, select: next, name: command == .indent ? "Indent" : "Outdent")
        case .duplicate:
            let endsInNewline = block.hasSuffix("\n")
            let prefix = endsInNewline ? "" : "\n"
            let offset = range.length + prefix.utf16.count
            let next = NSRange(location: selection.location + offset, length: selection.length)
            replace(NSRange(location: NSMaxRange(range), length: 0), with: prefix + block, select: next, name: "Duplicate Lines")
        case .moveUp, .moveDown:
            let up = command == .moveUp
            let neighbor = up ? first - 1 : last + 1
            guard lineIndex.starts.indices.contains(neighbor) else { return }
            let otherRange = lineIndex.range(of: neighbor)
            let other = substring(otherRange)
            let union = NSUnionRange(range, otherRange)
            let trailing = (up ? block : other).hasSuffix("\n") ? "\n" : ""
            let strip = { (text: String) in text.hasSuffix("\n") ? String(text.dropLast()) : text }
            let newText = (up ? [strip(block), strip(other)] : [strip(other), strip(block)]).joined(separator: "\n") + trailing
            let start = up ? union.location : union.location + strip(other).utf16.count + 1
            let next = NSRange(location: start + selection.location - range.location, length: selection.length)
            replace(union, with: newText, select: next, name: "Move Lines")
        }
    }

    func toggleComment(_ style: TextTransforms.CommentStyle) {
        guard acceptsEdit() else { return }
        let selection = self.selection
        let first = lineIndex.row(at: min(length, selection.location))
        let last = lineIndex.row(at: min(length, selection.location + max(0, selection.length - 1)))
        let range = NSUnionRange(lineIndex.range(of: first), lineIndex.range(of: last))
        let block = substring(range)
        // Inside an unclosed block comment, a new comment would end the existing one early.
        if case .block(let open, let close) = style, isInsideBlockComment(before: range.location, open: open, close: close) {
            NSSound.beep()
            return
        }
        guard let changed = TextTransforms.toggleComment(block, style: style) else {
            NSSound.beep()
            return
        }
        guard changed != block else { return }
        let next: NSRange
        if case .block(let open, _) = style, selection.length == 0, block.allSatisfy(\.isWhitespace) {
            // An empty comment on a blank line puts the caret between its markers.
            let indent = block.prefix { $0 == " " || $0 == "\t" }.utf16.count
            next = NSRange(location: range.location + indent + open.utf16.count + 1, length: 0)
        } else if selection.length == 0, first == last {
            let line = lineIndex.range(of: first)
            let column = TextTransforms.map(selection.location - line.location, from: block, to: changed)
            next = NSRange(location: range.location + column, length: 0)
        } else {
            next = NSRange(location: range.location, length: changed.utf16.count)
        }
        replace(range, with: changed, select: next, name: "Toggle Comment")
    }

    /// Whether the text before `location`, within 100,000 units, ends inside a block comment.
    private func isInsideBlockComment(before location: Int, open: String, close: String) -> Bool {
        let start = max(0, location - 100_000)
        return TextTransforms.endsInsideBlockComment(substring(NSRange(location: start, length: location - start)) as NSString,
                                                     open: open, close: close)
    }

    /// Applies non-overlapping edits as one undo step and keeps the selection on the same text.
    /// Returns false when the edits were not applied: the text is read-only or an input method is composing.
    @discardableResult
    func apply(_ edits: [TextEdit], name: String) -> Bool {
        guard !edits.isEmpty else { return true }
        guard acceptsEdit() else { return false }
        let ordered = edits.sorted { $0.range.location < $1.range.location }
        let selection = self.selection
        let start = TextTransforms.map(selection.location, through: ordered)
        let end = TextTransforms.map(NSMaxRange(selection), through: ordered)
        engine.editAsStep(name) {
            if ordered.count > 64, let first = ordered.first, let last = ordered.last {
                // One replacement keeps TextKit and the line index from redoing their work for every line. It spans
                // first to last edit, which would stretch the find scope over it, so the scope follows each edit instead,
                // the same way it follows typing.
                let scope = searchScope.map { scope in ordered.reversed().reduce(scope) { Self.shift($0, by: $1) } }
                searchScope = nil
                let span = NSUnionRange(first.range, last.range)
                let shifted = ordered.map { TextEdit(range: NSRange(location: $0.range.location - span.location, length: $0.range.length),
                                                     replacement: $0.replacement) }
                engine.replaceText(in: span, with: TextTransforms.applying(shifted, to: substring(span)))
                if let scope, scope.length > 0 { searchScope = scope } else if scope != nil { searchScopeCleared?() }
            } else {
                for edit in ordered.reversed() { engine.replaceText(in: edit.range, with: edit.replacement) }
            }
        }
        select(NSRange(location: start, length: max(0, end - start)), reveal: false)
        return true
    }

    /// Keeps a range on the same text across an edit; edits inside it grow or shrink it.
    static func shift(_ range: NSRange, by edit: TextEdit) -> NSRange {
        let inserted = edit.replacement.utf16.count
        let delta = inserted - edit.range.length
        if NSMaxRange(edit.range) <= range.location { return NSRange(location: range.location + delta, length: range.length) }
        if edit.range.location >= NSMaxRange(range) { return range }
        let start = min(range.location, edit.range.location)
        let end = max(NSMaxRange(range) + delta, edit.range.location + inserted)
        return NSRange(location: start, length: max(0, end - start))
    }

    /// Tints the Find in Selection scope and the bracket pair next to the caret. The whole scope is tinted only when
    /// a new scope is set; edits and caret moves redo the visible text and `touched`, so typing in a large scope stays fast.
    private func updateDecorations(touching touched: [NSRange] = []) {
        guard !decorationsSuspended else { return }
        let tint: NSAttributedString.Key = .backgroundColor
        let all = NSRange(location: 0, length: length)
        let scopeChanged = searchScope != tintedScope
        var cleared = bracketTints
        // Edits may leave tints where text moved, so the visible text is cleared too while anything is tinted.
        if !bracketTints.isEmpty || searchScope != nil || tintedScope != nil { cleared.append(visibleRange()) }
        if searchScope != nil || tintedScope != nil { cleared += touched }
        if scopeChanged, let old = tintedScope { cleared.append(old) }
        for range in cleared {
            let valid = NSIntersectionRange(range, all)
            if valid.length > 0 { engine.removeRenderingAttribute(tint, range: valid) }
        }
        bracketTints.removeAll()
        if let scope = searchScope {
            for range in scopeChanged ? [scope] : cleared {
                let valid = NSIntersectionRange(NSIntersectionRange(range, scope), all)
                if valid.length > 0 { engine.addRenderingAttributes([tint: NSColor.findHighlightColor.withAlphaComponent(0.22)], range: valid) }
            }
        }
        tintedScope = searchScope
        let caret = selection
        guard selectionCount == 1, caret.length == 0, caret.location != NSNotFound, length > 0 else { return }
        // Most keystrokes are not next to a bracket, so look at the two neighbors before copying a window of text.
        let neighbors = NSRange(location: max(0, caret.location - 1), length: min(length, caret.location + 1) - max(0, caret.location - 1))
        guard substring(neighbors).utf16.contains(where: { [0x28, 0x29, 0x5B, 0x5D, 0x7B, 0x7D].contains($0) }) else { return }
        let start = max(0, caret.location - 20_000)
        let span = NSRange(location: start, length: min(length, caret.location + 20_000) - start)
        let text = substring(span) as NSString
        guard let (bracket, partner) = TextTransforms.matchingBrackets(in: text, caret: caret.location - span.location) else { return }
        for offset in [bracket, partner] {
            let range = NSRange(location: span.location + offset, length: 1)
            engine.addRenderingAttributes([tint: NSColor.controlAccentColor.withAlphaComponent(0.3)], range: range)
            bracketTints.append(range)
        }
    }

    func addRenderingAttributes(_ attributes: [NSAttributedString.Key: Any], range: NSRange) {
        engine.addRenderingAttributes(attributes, range: range)
    }

    func removeRenderingAttribute(_ key: NSAttributedString.Key, range: NSRange) {
        engine.removeRenderingAttribute(key, range: range)
    }

    /// One indentation step: the tab's own indentation, or Settings when the file did not show one.
    private func indentUnit(_ settings: EditorPreferences) -> (usesSpaces: Bool, width: Int) {
        switch indentation {
        case .tabs: (false, settings.tabWidth)
        case .spaces(let width): (true, max(1, width))
        case nil: (settings.usesSpaces, settings.tabWidth)
        }
    }

    func substring(_ range: NSRange) -> String {
        engine.string(in: NSIntersectionRange(range, NSRange(location: 0, length: length)))
    }

    // Validate a page boundary without copying an entire large document into a Swift string.
    func isScalarBoundary(_ offset: Int) -> Bool {
        guard offset > 0, offset < length, let string = engine.textStorage?.mutableString else { return true }
        return !UTF16.isTrailSurrogate(string.character(at: offset))
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard isEditable, let settings, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        guard selectionCount == 1 else { return false }
        let selection = self.selection
        switch event.keyCode {
        case 36, 76:
            let start = lineIndex.starts[lineIndex.row(at: selection.location)]
            let prefix = substring(NSRange(location: start, length: selection.location - start)).prefix { $0 == " " || $0 == "\t" }
            replace(selection, with: "\n" + prefix, name: "New Line")
            return true
        case 48:
            if event.modifierFlags.contains(.shift) { command(.outdent) }
            else if selection.length > 0 { command(.indent) }
            else {
                let rowStart = lineIndex.starts[lineIndex.row(at: selection.location)]
                let column = substring(NSRange(location: rowStart, length: selection.location - rowStart)).reduce(0) {
                    $1 == "\t" ? $0 + settings.tabWidth - $0 % settings.tabWidth : $0 + 1
                }
                let unit = indentUnit(settings)
                let whitespace = unit.usesSpaces ? String(repeating: " ", count: unit.width - column % unit.width) : "\t"
                replace(selection, with: whitespace, name: "Indent")
            }
            return true
        default:
            return false
        }
    }

    /// One finished edit from the engine: the line index, the find scope and the tints follow it.
    private func engineEdited(_ edit: TextEdit) {
        guard !isLoading else { return }
        lineIndex.apply(edit)
        edits += 1
        var touched = [NSRange(location: edit.range.location, length: edit.replacement.utf16.count)]
        if let scope = searchScope {
            let shifted = Self.shift(scope, by: edit)
            if let tinted = tintedScope {
                // The tint follows the text like the scope. Whether TextKit moved it or left it in place, only the
                // stretch between the old and new ends can be wrong.
                let moved = Self.shift(tinted, by: edit)
                touched += [Self.span(tinted.location, moved.location), Self.span(NSMaxRange(tinted), NSMaxRange(moved))]
                tintedScope = moved
            }
            decorationsSuspended = true
            searchScope = shifted.length == 0 ? nil : shifted
            decorationsSuspended = false
            if shifted.length == 0 { searchScopeCleared?() }
        }
        updateDecorations(touching: touched)
        engine.lineCountChanged(lineIndex.starts.count)
        edited?(edit)
        if selectionMovedDuringEdit {
            selectionMovedDuringEdit = false
            positionChanged?()
        }
    }

    private static func span(_ a: Int, _ b: Int) -> NSRange {
        NSRange(location: max(0, min(a, b) - 1), length: abs(a - b) + 2)
    }

    private func engineSelectionChanged() {
        guard !isLoading else { return }
        // During an edit the line index still has the old length; the edit's report decorates and updates the position.
        if engine.isApplyingEdit {
            selectionMovedDuringEdit = true
            return
        }
        updateDecorations()
        positionChanged?()
    }

    @objc private func scrolled() {
        if !isLoading {
            engine.documentScrolled()
            positionChanged?()
            visibleRangeChanged?()
        }
    }
}

private final class EditorScrollView: NSScrollView {
    // AppKit sets the style again when the system's scrollbar preference or pointing devices change.
    override var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set { super.scrollerStyle = .legacy }
    }
}

private final class EditorClipView: NSClipView {
    // At the scroll limit the last line would sit against the status bar. A clip inset adds space
    // below it while AppKit lays out the scrollbar and ruler at their full height.
    override var contentInsets: NSEdgeInsets {
        get { super.contentInsets }
        set {
            var insets = newValue
            let viewportHeight = max(0, bounds.height - insets.top - insets.bottom)
            if let editor = documentView as? NSTextView, editor.frame.height > viewportHeight,
               let font = editor.typingAttributes[.font] as? NSFont {
                let lineHeight = font.ascender - font.descender + font.leading
                insets.bottom += lineHeight / 2
            }
            super.contentInsets = insets
        }
    }
}
