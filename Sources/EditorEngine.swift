import AppKit

/// What a text view tells its `EditorAdapter`.
@MainActor
final class EditorEngineEvents {
    /// A finished edit, sent once the text and the selection are final.
    var edited: ((TextEdit) -> Void)?
    var selectionChanged: (() -> Void)?
    /// Return and Tab before the text view handles them; returns true when handled.
    var key: ((NSEvent) -> Bool)?
    /// Files dropped onto the text.
    var openFiles: (([URL]) -> Void)?
    /// Trackpad pinches, which zoom the text like View ▸ Zoom In and Zoom Out.
    var magnified: ((NSEvent) -> Void)?
    var appearanceChanged: (() -> Void)?
    var agentMenu: (() -> NSMenu?)?
}

/// The native view for both editor modes. The text storage reports character edits before TextKit expands
/// its attribute edits to whole paragraphs. The adapter receives those edits after the selection has settled.
@MainActor
final class EditorTextView: NSTextView, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate {
    let editorEvents = EditorEngineEvents()
    private let history = UndoManager()
    private var pendingEdits: [TextEdit] = []
    private var isLoadingText = false
    private var defersEditReport = false
    private var textRevision = 0
    private(set) var gutterView: EditorRuler?
    private var highlightsLine = true
    private var showsInvisibles = false

    private struct DragSelection {
        let ranges: [NSRange]
        let mergedCopy: NSAttributedString?
    }

    /// The ranges refer to a particular revision, since the document can change while the drag is in flight.
    private var movingText: (sequence: Int, revision: Int, selection: DragSelection)?

    convenience init(editorFrame: NSRect) {
        self.init(usingTextLayoutManager: true)
        frame = editorFrame
        // The default document view stops growing at ten million points, before the last lines of some files.
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        isVerticallyResizable = true
        autoresizingMask = [.width]
        isRichText = false
        allowsUndo = true
        // A source file uses its literal input, including spaces around words and punctuation.
        smartInsertDeleteEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        backgroundColor = .textBackgroundColor
        registerForDraggedTypes([.fileURL, .string])
        delegate = self
        textStorage?.delegate = self
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(undoHistoryChanged), name: .NSUndoManagerDidUndoChange, object: history)
        notifications.addObserver(self, selector: #selector(undoHistoryChanged), name: .NSUndoManagerDidRedoChange, object: history)
    }

    /// A top-aligned plain text editor already knows this origin. The default getter can lay out the document
    /// to compute it, blocking even the first viewport of a large, unwrapped file.
    override var textContainerOrigin: NSPoint {
        NSPoint(x: bounds.minX + textContainerInset.width, y: bounds.minY + textContainerInset.height)
    }

    override var undoManager: UndoManager? { history }

    @objc func undo(_ sender: Any?) {
        guard isEditable, !hasMarkedText(), history.canUndo else { return NSSound.beep() }
        breakUndoCoalescing()
        history.undo()
    }

    @objc func redo(_ sender: Any?) {
        guard isEditable, !hasMarkedText(), history.canRedo else { return NSSound.beep() }
        breakUndoCoalescing()
        history.redo()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            (item as? NSMenuItem)?.title = history.undoMenuItemTitle
            return isEditable && !hasMarkedText() && history.canUndo
        case #selector(redo(_:)):
            (item as? NSMenuItem)?.title = history.redoMenuItemTitle
            return isEditable && !hasMarkedText() && history.canRedo
        default:
            return super.validateUserInterfaceItem(item)
        }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard isEditable else { return }
        // AppKit can send didChangeText before it has updated the marked range or omit it for a canceled composition.
        defersEditReport = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        defersEditReport = false
        reportEdits()
    }

    override func unmarkText() {
        super.unmarkText()
        reportEdits()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard isEditable else { return }
        super.insertText(string, replacementRange: replacementRange)
        reportEdits()
    }

    var textLength: Int { textStorage?.length ?? 0 }
    var primarySelection: NSRange { selectedRanges.last?.rangeValue ?? selectedRange() }
    var selectedTextRanges: [NSRange] { selectedRanges.map(\.rangeValue) }
    var isApplyingEdit: Bool { !pendingEdits.isEmpty }

    func install(in scrollView: NSScrollView, lineIndex: @escaping () -> LineIndex?) {
        let ruler = EditorRuler(scrollView: scrollView, textView: self, lineIndex: lineIndex)
        gutterView = ruler
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
    }

    func apply(_ preferences: EditorPreferences, previous: EditorPreferences?, wraps: Bool, showsInvisibles: Bool) {
        let fontChanged = previous?.fontName != preferences.fontName || previous?.displayFontSize != preferences.displayFontSize
        let wrappingChanged = previous == nil || isHorizontallyResizable == wraps
        let anchor = previous != nil && (fontChanged || wrappingChanged) ? topVisibleLocation() : nil
        if wrappingChanged {
            isHorizontallyResizable = !wraps
            enclosingScrollView?.hasHorizontalScroller = !wraps
            if wraps, let scrollView = enclosingScrollView { setFrameSize(NSSize(width: scrollView.contentSize.width, height: frame.height)) }
            textContainer?.widthTracksTextView = wraps
            textContainer?.containerSize = NSSize(width: wraps ? bounds.width : maxSize.width, height: maxSize.height)
        }
        if fontChanged || previous?.tabWidth != preferences.tabWidth {
            let font = preferences.font
            let paragraph = NSMutableParagraphStyle()
            paragraph.tabStops = []
            paragraph.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: font]).width * CGFloat(preferences.tabWidth)
            defaultParagraphStyle = paragraph
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph, .foregroundColor: NSColor.textColor]
            textContentStorage?.performEditingTransaction {
                textStorage?.setAttributes(attributes, range: NSRange(location: 0, length: textLength))
            }
            typingAttributes = attributes
            gutterView?.update(fontSize: font.pointSize, lines: nil)
        }
        highlightsLine = preferences.highlightsLine
        self.showsInvisibles = showsInvisibles
        if let anchor { scroll(toTopAt: anchor) }
        setNeedsDisplay(visibleTextRect)
    }

    func loadText(_ text: String) {
        // Loading a new snapshot is outside the edit history and its previous line index.
        breakUndoCoalescing()
        isLoadingText = true
        defer { isLoadingText = false }
        let attributes = typingAttributes
        textContentStorage?.performEditingTransaction {
            textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        }
        setSelectedRange(NSRange(location: 0, length: 0))
        typingAttributes = attributes
        textRevision &+= 1
    }

    func currentText() -> String { string }

    func string(in range: NSRange) -> String {
        guard range.length > 0 else { return "" }
        return textStorage?.mutableString.substring(with: range) ?? ""
    }

    func selectRange(_ range: NSRange, reveal: Bool) {
        setSelectedRange(range)
        if reveal {
            scrollRangeToVisible(range)
            enclosingScrollView?.layoutSubtreeIfNeeded()
        }
    }

    func replaceText(in range: NSRange, with text: String) {
        guard isEditable, shouldChangeText(in: range, replacementString: text) else { return }
        textContentStorage?.performEditingTransaction {
            textStorage?.replaceCharacters(in: range, with: NSAttributedString(string: text, attributes: typingAttributes))
        }
        didChangeText()
    }

    func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard !isLoadingText, editedMask.contains(.editedCharacters) else { return }
        let replaced = NSRange(location: editedRange.location, length: editedRange.length - delta)
        pendingEdits.append(TextEdit(range: replaced, replacement: textStorage.mutableString.substring(with: editedRange)))
        textRevision &+= 1
    }

    func textDidChange(_ notification: Notification) { reportEdits() }

    // Undo on TextKit 2 can restore storage without a text-view change notification.
    @objc private func undoHistoryChanged() { reportEdits() }

    private func reportEdits() {
        guard !defersEditReport, !pendingEdits.isEmpty else { return }
        let finished = pendingEdits
        pendingEdits.removeAll(keepingCapacity: true)
        for edit in finished { editorEvents.edited?(edit) }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        gutterView?.needsDisplay = true
        editorEvents.selectionChanged?()
    }

    override func keyDown(with event: NSEvent) {
        guard isEditable else { return }
        if !hasMarkedText(), editorEvents.key?(event) == true { return }
        super.keyDown(with: event)
    }

    func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        guard let agent = editorEvents.agentMenu?() else { return menu }
        let item = NSMenuItem(title: agent.title, action: nil, keyEquivalent: "")
        item.submenu = agent
        menu.addItem(.separator())
        menu.addItem(item)
        return menu
    }

    override func magnify(with event: NSEvent) {
        if let magnified = editorEvents.magnified { magnified(event) } else { super.magnify(with: event) }
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        pastePlainText(from: pasteboard)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        gutterView?.needsDisplay = true
        editorEvents.appearanceChanged?()
    }

    /// Pastes plain text with Unix line endings as its own undo step, apart from the typing around it.
    func pastePlainText(from pasteboard: NSPasteboard) -> Bool {
        guard let text = pasteboard.string(forType: .string) else { return false }
        return pastePlainText(text)
    }

    private func pastePlainText(_ text: String) -> Bool {
        guard isEditable else { return false }
        editAsStep("Paste") { insertText(FileCodec.normalized(text), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        return true
    }

    func editAsStep(_ name: String, _ edit: () -> Void) {
        breakUndoCoalescing()
        history.beginUndoGrouping()
        edit()
        history.setActionName(name)
        history.endUndoGrouping()
        breakUndoCoalescing()
    }

    private func dragOperationFromEditor(_ sender: any NSDraggingInfo) -> NSDragOperation? {
        guard let source = EditorTextView.dragSource(of: sender) else { return nil }
        guard isEditable, !hasMarkedText() else { return [] }
        source.rememberDrag(sender.draggingSequenceNumber)
        let mask = sender.draggingSourceOperationMask
        if mask.contains(.move), source.rangesForDrag(sender.draggingSequenceNumber) != nil { return .move }
        return mask.contains(.copy) ? .copy : []
    }

    private func performDropFromEditor(_ sender: any NSDraggingInfo, at offset: Int) -> Bool? {
        guard let source = EditorTextView.dragSource(of: sender) else { return nil }
        guard (0...textLength).contains(offset) else { return false }
        switch dragOperationFromEditor(sender) {
        case .move: return source.moveDrag(sender.draggingSequenceNumber, to: self, at: offset)
        case .copy:
            let text = source.textForDrag(sender.draggingSequenceNumber) ?? sender.draggingPasteboard.string(forType: .string)
            guard let text else { return false }
            selectRange(NSRange(location: offset, length: 0), reveal: false)
            return pastePlainText(text)
        default: return false
        }
    }

    /// Files dragged over the text open as tabs instead of inserting their paths.
    private func dragOperationForFiles(_ sender: any NSDraggingInfo) -> NSDragOperation? {
        sender.draggingPasteboard.availableType(from: [.fileURL]) != nil ? .copy : nil
    }

    private func openDroppedFiles(_ sender: any NSDraggingInfo) -> Bool {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
              !urls.isEmpty else { return false }
        editorEvents.openFiles?(urls)
        return true
    }

    override func beginDraggingSession(with items: [NSDraggingItem], event: NSEvent, source: any NSDraggingSource) -> NSDraggingSession {
        guard source as AnyObject === self else { return super.beginDraggingSession(with: items, event: event, source: source) }
        let revision = textRevision
        let selection = selectionForDrag()
        rememberSelectionForDrag()
        var payload = items
        if items.count == 1, let item = items.first, let merged = selection.mergedCopy {
            let replacement = NSDraggingItem(pasteboardWriter: merged)
            replacement.draggingFrame = item.draggingFrame
            replacement.imageComponentsProvider = item.imageComponentsProvider
            payload = [replacement]
        }
        let session = super.beginDraggingSession(with: payload, event: event, source: textDragSource)
        movingText = (session.draggingSequenceNumber, revision, selection)
        return session
    }

    /// The editor a drag of text started in, whether AppKit names it or the source that stands in for it.
    static func dragSource(of info: any NSDraggingInfo) -> EditorTextView? {
        (info.draggingSource as? TextDragSource)?.view ?? info.draggingSource as? EditorTextView
    }

    /// Napu handles moves within and between its editors. Other apps receive copies.
    final class TextDragSource: NSObject, NSDraggingSource {
        weak var view: EditorTextView?

        static func operations(for context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? .copy : [.move, .copy]
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            Self.operations(for: context)
        }

        func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
            view?.draggingSession(session, willBeginAt: screenPoint)
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            view?.draggingSession(session, endedAt: screenPoint, operation: operation)
            view?.restoreSelectionAfterDrag(operation)
        }
    }

    /// The selection when a drag began, put back when the text did not move.
    private var selectionBeforeDrag: (ranges: [NSRange], revision: Int)?
    /// The selection before another view's drag moved the caret over this text, by drag sequence.
    private var selectionBeforeHover: (sequence: Int, ranges: [NSRange], revision: Int)?

    func rememberSelectionForDrag() {
        selectionBeforeDrag = (selectedTextRanges, textRevision)
    }

    /// A canceled or copied drag leaves the source selection as it was.
    func restoreSelectionAfterDrag(_ operation: NSDragOperation) {
        guard let before = selectionBeforeDrag else { return }
        selectionBeforeDrag = nil
        if !operation.contains(.move), textRevision == before.revision { selectRanges(before.ranges) }
    }

    private(set) lazy var textDragSource: TextDragSource = {
        let source = TextDragSource()
        source.view = self
        return source
    }()

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if let files = dragOperationForFiles(sender) { return files }
        // The caret follows the pointer over this text. A drag that only passes by gives the selection back.
        if EditorTextView.dragSource(of: sender) !== self, selectionBeforeHover?.sequence != sender.draggingSequenceNumber {
            selectionBeforeHover = (sender.draggingSequenceNumber, selectedTextRanges, textRevision)
        }
        return dragOperationFromEditor(sender) ?? allowed(super.draggingEntered(sender), by: sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if let files = dragOperationForFiles(sender) { return files }
        let proposed = dragOperationFromEditor(sender)
        let operation = super.draggingUpdated(sender) // TextKit positions the caret under the pointer.
        return proposed ?? allowed(operation, by: sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        // AppKit can call cleanUpAfterDragOperation while leaving the view.
        let savedSelection = selectionBeforeHover
        super.draggingExited(sender)
        guard let hover = savedSelection, sender?.draggingSequenceNumber == hover.sequence else { return }
        selectionBeforeHover = nil
        if textRevision == hover.revision { selectRanges(hover.ranges) }
    }

    /// The Find field and other apps can offer just a copy. A drop has to use an operation the source allows.
    private func allowed(_ operation: NSDragOperation, by sender: any NSDraggingInfo) -> NSDragOperation {
        let mask = sender.draggingSourceOperationMask
        if operation.isEmpty || !mask.intersection(operation).isEmpty { return operation }
        if mask.contains(.copy) { return .copy }
        return mask.contains(.generic) ? .generic : operation
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        selectionBeforeHover = nil
        if openDroppedFiles(sender) { return true }
        if Self.dragSource(of: sender) != nil {
            let offset = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
            return performDropFromEditor(sender, at: offset) == true
        }
        return super.performDragOperation(sender)
    }

    override func cleanUpAfterDragOperation() {
        super.cleanUpAfterDragOperation()
        movingText = nil
        selectionBeforeHover = nil
    }

    /// Overlapping ranges move as one range, so the common text is moved only once.
    private func selectionForDrag() -> DragSelection {
        let sorted = selectedTextRanges.filter { $0.location != NSNotFound && $0.length > 0 }.sorted { $0.location < $1.location }
        var merged: [NSRange] = []
        for range in sorted {
            if let last = merged.last, range.location < NSMaxRange(last) { merged[merged.count - 1] = NSUnionRange(last, range) }
            else { merged.append(range) }
        }
        guard merged.count < sorted.count, let storage = textStorage, merged.allSatisfy({ NSMaxRange($0) <= storage.length }) else {
            return DragSelection(ranges: merged, mergedCopy: nil)
        }
        let copy = NSMutableAttributedString()
        for (index, range) in merged.enumerated() {
            if index > 0 { copy.append(NSAttributedString(string: "\n")) }
            copy.append(storage.attributedSubstring(from: range))
        }
        return DragSelection(ranges: merged, mergedCopy: copy)
    }

    private func selectRanges(_ ranges: [NSRange]) {
        guard !ranges.isEmpty else { return }
        setSelectedRanges(ranges.map(NSValue.init(range:)), affinity: .downstream, stillSelecting: false)
    }

    fileprivate func rememberDrag(_ sequence: Int) {
        if movingText?.sequence != sequence { movingText = (sequence, textRevision, selectionForDrag()) }
    }

    private func textForDrag(_ sequence: Int) -> String? {
        dragRanges(sequence)?.map { string(in: $0) }.joined(separator: "\n")
    }

    private func dragRanges(_ sequence: Int) -> [NSRange]? {
        guard let drag = movingText, drag.sequence == sequence, drag.revision == textRevision,
              !drag.selection.ranges.isEmpty, drag.selection.ranges.allSatisfy({ NSMaxRange($0) <= textLength }) else { return nil }
        return drag.selection.ranges
    }

    private func rangesForDrag(_ sequence: Int) -> [NSRange]? {
        guard isEditable, !hasMarkedText() else { return nil }
        return dragRanges(sequence)
    }

    fileprivate func moveDrag(_ sequence: Int, to target: EditorTextView, at offset: Int) -> Bool {
        guard let ranges = rangesForDrag(sequence) else { return false }
        if target === self { return moveText(ranges, to: offset) }

        let text = ranges.map { string(in: $0) }.joined(separator: "\n")
        let destination = NSRange(location: offset, length: 0)
        let insertedLength = text.utf16.count
        let lengthBefore = target.textLength
        let sourceRevision = textRevision
        target.editAsStep("Move") { target.replaceText(in: destination, with: text) }
        // The receiving engine can reject an insertion. Only remove the source after its text arrived.
        guard target.textLength == lengthBefore + insertedLength else { return false }
        if textRevision == sourceRevision {
            editAsStep("Move") { for range in ranges.reversed() { replaceText(in: range, with: "") } }
            selectRange(NSRange(location: ranges[0].location, length: 0), reveal: false)
        }
        target.selectRange(NSRange(location: offset, length: insertedLength), reveal: false)
        return true
    }

    /// A drop on the dragged text or its edges leaves the text and its selection in place.
    private func moveText(_ ranges: [NSRange], to offset: Int) -> Bool {
        if ranges.contains(where: { $0.location <= offset && offset <= NSMaxRange($0) }) {
            selectRanges(ranges)
            return false
        }
        let moved = ranges.map { string(in: $0) }.joined(separator: "\n")
        let target = offset - ranges.filter { NSMaxRange($0) <= offset }.reduce(0) { $0 + $1.length }
        editAsStep("Move") {
            for range in ranges.reversed() { replaceText(in: range, with: "") }
            replaceText(in: NSRange(location: target, length: 0), with: moved)
        }
        selectRange(NSRange(location: target, length: (moved as NSString).length), reveal: false)
        return true
    }

    private func textRange(_ range: NSRange, in layout: NSTextLayoutManager) -> NSTextRange? {
        guard range.length > 0, range.location >= 0, range.location <= textLength, range.length <= textLength - range.location,
              let start = layout.location(layout.documentRange.location, offsetBy: range.location),
              let end = layout.location(start, offsetBy: range.length) else { return nil }
        return NSTextRange(location: start, end: end)
    }

    func addRenderingAttributes(_ attributes: [NSAttributedString.Key: Any], range: NSRange) {
        guard let layout = textLayoutManager, let textRange = textRange(range, in: layout) else { return }
        for (key, value) in attributes { layout.addRenderingAttribute(key, value: value, for: textRange) }
        setNeedsDisplay(visibleTextRect)
    }

    func removeRenderingAttribute(_ key: NSAttributedString.Key, range: NSRange) {
        guard let layout = textLayoutManager, let textRange = textRange(range, in: layout) else { return }
        layout.removeRenderingAttribute(key, for: textRange)
        setNeedsDisplay(visibleTextRect)
    }

    func visibleTextRange() -> NSRange {
        guard let layout = textLayoutManager, let range = layout.textViewportLayoutController.viewportRange else {
            return NSRange(location: 0, length: min(textLength, 4096))
        }
        let start = layout.offset(from: layout.documentRange.location, to: range.location)
        return NSRange(location: start, length: layout.offset(from: range.location, to: range.endLocation))
    }

    private var visibleTextRect: NSRect { enclosingScrollView?.documentVisibleRect ?? visibleRect }

    /// Visits the visual lines already laid out in the viewport. A wrapped paragraph can have many more lines
    /// than fit on screen; start from the first line that reaches the clip instead of scanning the paragraph.
    func enumerateVisibleLines(in rect: NSRect, _ visit: (NSTextLineFragment, NSRange, NSRect) -> Bool) {
        guard let layout = textLayoutManager, let viewport = layout.textViewportLayoutController.viewportRange else { return }
        let origin = textContainerOrigin
        layout.enumerateTextLayoutFragments(from: viewport.location, options: []) { fragment in
            let location = fragment.rangeInElement.location
            if location.compare(viewport.endLocation) == .orderedDescending { return false }
            let frame = fragment.layoutFragmentFrame.offsetBy(dx: origin.x, dy: origin.y)
            if frame.minY > rect.maxY { return false }
            if frame.maxY < rect.minY { return true }
            let lines = fragment.textLineFragments
            let base = layout.offset(from: layout.documentRange.location, to: location)
            var lower = 0
            var upper = lines.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if frame.minY + lines[middle].typographicBounds.maxY < rect.minY { lower = middle + 1 }
                else { upper = middle }
            }
            for line in lines[lower...] {
                let bounds = line.typographicBounds.offsetBy(dx: frame.minX, dy: frame.minY)
                if bounds.minY > rect.maxY { return false }
                let range = NSRange(location: base + line.characterRange.location, length: line.characterRange.length)
                if !visit(line, range, bounds) { return false }
            }
            return true
        }
    }

    func visibleCharacterRange() -> NSRange {
        let viewport = visibleTextRange()
        guard viewport.length > 16_384 else { return viewport }
        var first: Int?
        var end = 0
        enumerateVisibleLines(in: visibleTextRect) { _, range, _ in
            if first == nil { first = range.location }
            end = NSMaxRange(range)
            return true
        }
        guard let first, end > first else { return viewport }
        return NSIntersectionRange(NSRange(location: first, length: end - first), NSRange(location: 0, length: textLength))
    }

    func topVisibleLocation() -> Int? {
        var offset: Int?
        enumerateVisibleLines(in: visibleTextRect) { _, range, _ in
            offset = range.location
            return false
        }
        return offset
    }

    func scroll(toTopAt offset: Int) {
        guard let scroll = enclosingScrollView, offset > 0, offset <= textLength else { return }
        scrollRangeToVisible(NSRange(location: offset, length: 0))
        scroll.layoutSubtreeIfNeeded()
        guard let line = visibleLine(at: offset) else { return }
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: line.minY))
        scroll.reflectScrolledClipView(clip)
    }

    private func visibleLine(at offset: Int) -> NSRect? {
        var result: NSRect?
        enumerateVisibleLines(in: visibleTextRect) { _, range, rect in
            guard NSLocationInRange(offset, range) || (offset == textLength && offset == NSMaxRange(range)) else { return true }
            result = NSRect(x: bounds.minX, y: rect.minY, width: bounds.width, height: rect.height)
            // At EOF a trailing newline has a separate empty line. Let it replace the preceding line's band.
            return offset == textLength && range.length != 0
        }
        return result
    }

    var highlightedLine: NSRect? {
        let caret = primarySelection
        guard highlightsLine, caret.length == 0, caret.location != NSNotFound else { return nil }
        return visibleLine(at: caret.location)
    }

    func lineCountChanged(_ lines: Int) { gutterView?.update(fontSize: nil, lines: lines) }

    func documentScrolled() { gutterView?.needsDisplay = true }

    override func layout() {
        super.layout()
        gutterView?.needsDisplay = true
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        let old = highlightedLine
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        let new = highlightedLine
        guard old != new else { return }
        // The system draws the caret separately, so a caret movement alone doesn't repaint the text background.
        if let old { setNeedsDisplay(old) }
        if let new { setNeedsDisplay(new) }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        if let line = highlightedLine {
            NSColor.controlAccentColor.withAlphaComponent(0.085).setFill()
            rect.intersection(line).fill()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard showsInvisibles, let storage = textStorage?.mutableString, let font else { return }
        let rect = visibleTextRect.intersection(dirtyRect)
        guard !rect.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.tertiaryLabelColor]
        enumerateVisibleLines(in: rect) { line, range, bounds in
            let end = min(NSMaxRange(range), storage.length)
            guard range.location < end else { return true }
            for offset in range.location..<end {
                let marker: String
                switch storage.character(at: offset) {
                case 0x20: marker = "·"
                case 0x09: marker = "→"
                case 0x0A: marker = "¶"
                default: continue
                }
                let index = line.characterRange.location + offset - range.location
                let x = bounds.minX + line.locationForCharacter(at: index).x
                if x >= rect.minX - font.pointSize, x <= rect.maxX {
                    marker.draw(at: NSPoint(x: x, y: bounds.minY), withAttributes: attributes)
                }
            }
            return true
        }
    }
}

@MainActor
final class EditorRuler: NSRulerView {
    final class Markers {
        let colors: [Int: NSColor]
        let open: (Int) -> Void

        init(colors: [Int: NSColor], open: @escaping (Int) -> Void) {
            self.colors = colors
            self.open = open
        }
    }

    weak var diagnosticMarkers: Markers? { didSet { needsDisplay = true } }
    private(set) var font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    private let lineIndex: () -> LineIndex?
    private var digitCount = 2

    init(scrollView: NSScrollView, textView: EditorTextView, lineIndex: @escaping () -> LineIndex?) {
        self.lineIndex = lineIndex
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        clipsToBounds = true
    }

    required init(coder: NSCoder) {
        lineIndex = { nil }
        super.init(coder: coder)
    }

    override var isFlipped: Bool { true }

    func update(fontSize: CGFloat?, lines: Int?) {
        if let fontSize, fontSize != font.pointSize {
            let digits = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular)
            font = NSFont(descriptor: digits.fontDescriptor.withSymbolicTraits(.condensed), size: fontSize) ?? digits
        }
        if let lines { digitCount = max(2, String(lines).count) }
        let label = String(repeating: "9", count: digitCount)
        let width = ceil(label.size(withAttributes: [.font: font]).width) + 14
        if ruleThickness != width { ruleThickness = width }
        needsDisplay = true
    }

    // Resolve clicks against the same TextKit fragments we draw. Cached click rectangles would drift
    // after a scroll, a zoom or a change to the width of a wrapped paragraph.
    private func enumerateLabels(in rect: NSRect, _ visit: (Int, NSRect, Bool) -> Bool) {
        guard let editor = clientView as? EditorTextView, let index = lineIndex() else { return }
        let caretRow = index.row(at: min(editor.primarySelection.location, index.length))
        editor.enumerateVisibleLines(in: editor.convert(rect, from: self)) { _, range, line in
            let row = index.row(at: min(range.location, index.length))
            guard range.location == index.starts[row] else { return true }
            let y = convert(NSPoint(x: 0, y: line.minY), from: editor).y
            return visit(row + 1, NSRect(x: bounds.minX, y: y, width: bounds.width, height: line.height), row == caretRow)
        }
    }

    private func diagnosticLine(at point: NSPoint) -> Int? {
        guard let diagnosticMarkers else { return nil }
        var hit: Int?
        enumerateLabels(in: NSRect(origin: point, size: NSSize(width: 1, height: 1))) { number, frame, _ in
            guard frame.contains(point), diagnosticMarkers.colors[number] != nil else { return true }
            hit = number
            return false
        }
        return hit
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // NSRulerView's content view consumes clicks before they reach mouseDown.
        guard let hit = super.hitTest(point) else { return nil }
        return diagnosticLine(at: convert(point, from: superview)) == nil ? hit : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        // The diagnostics panel can be key when the user clicks the next marker.
        if let event, diagnosticLine(at: convert(event.locationInWindow, from: nil)) != nil { return true }
        return super.acceptsFirstMouse(for: event)
    }

    override func mouseDown(with event: NSEvent) {
        guard let line = diagnosticLine(at: convert(event.locationInWindow, from: nil)) else {
            super.mouseDown(with: event)
            return
        }
        diagnosticMarkers?.open(line)
    }

    override func drawHashMarksAndLabels(in dirtyRect: NSRect) {
        // AppKit can pass an invalidation rect that extends into the editor. Only paint the ruler strip.
        let rect = dirtyRect.intersection(bounds)
        guard !rect.isEmpty else { return }
        NSColor.textBackgroundColor.setFill()
        rect.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()
        enumerateLabels(in: rect) { number, frame, isCurrent in
            if let color = diagnosticMarkers?.colors[number] {
                // Fit in the existing padding so diagnostics never move the first column.
                let height = min(11, max(4, frame.height - 4))
                let mark = NSRect(x: bounds.minX + 1, y: frame.midY - height / 2, width: 4, height: height)
                color.setFill()
                NSBezierPath(roundedRect: mark, xRadius: 2, yRadius: 2).fill()
            }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: isCurrent ? NSColor.labelColor : NSColor.secondaryLabelColor,
            ]
            let label = String(number)
            let size = label.size(withAttributes: attributes)
            label.draw(at: CGPoint(x: bounds.maxX - 7 - size.width, y: frame.midY - size.height / 2), withAttributes: attributes)
            return true
        }
    }
}
