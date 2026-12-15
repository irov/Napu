import AppKit

/// The requesting agent can propose a change, but the decision and the edited reply belong to the user.
@MainActor
final class AgentReview: NSWindowController, NSWindowDelegate {
    static let maximumBytes = 512 * 1_024

    private struct Change {
        var edit: TextEdit
        var accepted: Bool?
    }

    private let source: EditorTextView?
    private let lines: LineIndex?
    private let response = EditorTextView(editorFrame: NSRect(x: 0, y: 0, width: 400, height: 360))
    private let status = NSTextField(labelWithString: "")
    private let heading = NSTextField(labelWithString: "")
    private let previous = NSButton()
    private let next = NSButton()
    private lazy var acceptAll = NSButton(title: "Accept All", target: self, action: #selector(acceptRemaining))
    private lazy var rejectAll = NSButton(title: "Reject All", target: self, action: #selector(rejectRemaining))
    private lazy var editButton = NSButton(title: "Edit Replacement", target: self, action: #selector(toggleEditing))
    private let preferences = PreferencesStore().value
    private var changes: [Change] = []
    private var current = 0
    private var apply: (([TextEdit]) -> Bool)?
    private var result: ((String) -> Void)?
    private var reply: ((String?) -> Void)?

    /// The caller validates the ranges against the shared snapshot before opening a review.
    init(title: String, original: String, edits: [TextEdit], apply: @escaping ([TextEdit]) -> Bool,
         completion: @escaping (String) -> Void) {
        source = EditorTextView(editorFrame: response.frame)
        lines = LineIndex(original)
        changes = edits.sorted { $0.range.location < $1.range.location }.map { Change(edit: $0) }
        self.apply = apply
        result = completion
        super.init(window: nil)
        configure(title: "Review Changes — \(title)")
        source?.loadText(original)
        displayChange()
    }

    init(title: String, text: String, completion: @escaping (String?) -> Void) {
        source = nil
        lines = nil
        reply = completion
        super.init(window: nil)
        configure(title: "Edit for Agent — \(title)")
        response.loadText(text)
    }

    required init?(coder: NSCoder) { nil }

    private func configure(title: String) {
        let frame = NSRect(x: 0, y: 0, width: source == nil ? 660 : 940, height: 480)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        self.window = window
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.identifier = NSUserInterfaceItemIdentifier("agentReview")
        window.title = title
        window.contentMinSize = NSSize(width: source == nil ? 390 : 620, height: 240)

        let root = NSView()
        let panes = NSStackView()
        panes.distribution = .fillEqually
        panes.alignment = .height
        let actions = NSStackView()
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.lineBreakMode = .byTruncatingTail
        status.setAccessibilityIdentifier("agentStatus")
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let source {
            source.isEditable = false
            response.isEditable = false
            panes.addArrangedSubview(pane(source, title: NSTextField(labelWithString: "Original")))
            heading.stringValue = "Proposed"
            if changes.count > 1 {
                actions.addArrangedSubview(rejectAll)
                actions.addArrangedSubview(acceptAll)
            }
            actions.addArrangedSubview(NSView())
            actions.addArrangedSubview(NSButton(title: "Reject", target: self, action: #selector(reject)))
            actions.addArrangedSubview(NSButton(title: "Accept", target: self, action: #selector(accept)))
        } else {
            heading.stringValue = "Done returns this text to the requesting agent."
            actions.addArrangedSubview(status)
            actions.addArrangedSubview(NSView())
            let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
            cancel.keyEquivalent = "\u{1B}"
            let done = NSButton(title: "Done", target: self, action: #selector(done))
            done.keyEquivalent = "\r"
            done.keyEquivalentModifierMask = [.command]
            actions.addArrangedSubview(cancel)
            actions.addArrangedSubview(done)
        }
        panes.addArrangedSubview(pane(response, title: heading))
        response.editorEvents.edited = { [weak self] _ in self?.updateStatus() }
        let stack = NSStackView(views: source == nil ? [panes, actions] : [reviewToolbar(), panes, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
                                     stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
                                     stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
                                     stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
                                     panes.widthAnchor.constraint(equalTo: stack.widthAnchor),
                                     actions.widthAnchor.constraint(equalTo: stack.widthAnchor)])
        window.contentView = root
        window.initialFirstResponder = response
        window.center()
    }

    private func reviewToolbar() -> NSView {
        for (button, label, symbol, action) in [
            (previous, "Previous Change", "chevron.left", #selector(goBack)),
            (next, "Next Change", "chevron.right", #selector(goForward))
        ] {
            button.title = ""
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.imagePosition = .imageOnly
            button.bezelStyle = .rounded
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.target = self
            button.action = action
        }
        return NSStackView(views: [previous, next, status, NSView(), editButton])
    }

    private func pane(_ text: EditorTextView, title: NSTextField) -> NSView {
        title.font = .systemFont(ofSize: 12, weight: .medium)
        title.textColor = .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let scroll = NSScrollView(frame: text.frame)
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = text
        text.textContainerInset = NSSize(width: 6, height: 8)
        text.apply(preferences, previous: nil, wraps: true, showsInvisibles: false)
        text.setAccessibilityIdentifier(text === source ? "agentOriginal" : "agentResponse")
        text.setAccessibilityLabel(title.stringValue)
        let column = NSStackView(views: [title, scroll])
        column.orientation = .vertical
        column.alignment = .leading
        scroll.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        return column
    }

    func show() {
        showWindow(nil)
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        if !changes.isEmpty { revealChange() }
    }

    private func updateStatus() {
        status.textColor = .labelColor
        guard let lines, !changes.isEmpty else {
            status.stringValue = ""
            return
        }
        let edit = changes[current].edit
        let row = lines.row(at: edit.range.location)
        let column = edit.range.location - lines.starts[row] + 1
        let decision = changes[current].accepted.map { $0 ? "   ·   Accepted" : "   ·   Rejected" } ?? ""
        status.stringValue = "Change \(current + 1) of \(changes.count)   ·   Line \(row + 1), column \(column)\(decision)"
    }

    private func displayChange() {
        guard let source, !changes.isEmpty else { return }
        let edit = changes[current].edit
        previous.isEnabled = current > 0
        next.isEnabled = current + 1 < changes.count
        updateStatus()
        let remaining = changes.contains { $0.accepted != nil }
        acceptAll.title = remaining ? "Accept Remaining" : "Accept All"
        rejectAll.title = remaining ? "Reject Remaining" : "Reject All"
        source.removeRenderingAttribute(.backgroundColor, range: NSRange(location: 0, length: source.textLength))
        source.addRenderingAttributes([.backgroundColor: NSColor.systemRed.withAlphaComponent(0.20)], range: edit.range)
        response.removeRenderingAttribute(.backgroundColor, range: NSRange(location: 0, length: response.textLength))
        // Each draft has its own coordinates. Undo on the next change must never insert the previous draft.
        response.undoManager?.removeAllActions()
        if response.isEditable {
            heading.stringValue = edit.range.length == 0 ? "Edit Inserted Text" : "Edit Replacement"
            editButton.title = "Preview"
            response.loadText(edit.replacement)
            response.selectRange(NSRange(location: 0, length: 0), reveal: true)
            window?.makeFirstResponder(response)
        } else {
            editButton.title = "Edit Replacement"
            if edit.replacement.isEmpty {
                heading.stringValue = "Proposed Deletion"
            } else {
                heading.stringValue = edit.range.length == 0 ? "Proposed Insertion" : "Proposed Replacement"
            }
            response.loadText(TextTransforms.applying([edit], to: source.string))
            let range = NSRange(location: edit.range.location, length: edit.replacement.utf16.count)
            response.addRenderingAttributes([.backgroundColor: NSColor.systemGreen.withAlphaComponent(0.17)], range: range)
            revealChange()
        }
        response.setAccessibilityLabel(heading.stringValue)
    }

    private func revealChange() {
        let start = NSRange(location: changes[current].edit.range.location, length: 0)
        source?.selectRange(start, reveal: true)
        if !response.isEditable { response.selectRange(start, reveal: true) }
    }

    // Let the user edit just this replacement. Editing the surrounding context would move the other ranges.
    @objc private func toggleEditing() {
        guard result != nil, saveReplacement() else { return }
        response.isEditable.toggle()
        displayChange()
    }

    private func saveReplacement() -> Bool {
        guard response.isEditable else { return true }
        let text = response.string
        var bytes = text.utf8.count
        for index in changes.indices where index != current {
            bytes += changes[index].edit.replacement.utf8.count
        }
        guard canSubmit(bytes) else { return false }
        changes[current].edit = TextEdit(range: changes[current].edit.range, replacement: text)
        return true
    }

    private func canSubmit(_ bytes: Int) -> Bool {
        guard !response.hasMarkedText() else {
            status.stringValue = "Finish composing the text first."
            status.textColor = .systemRed
            return false
        }
        guard bytes <= Self.maximumBytes else {
            status.stringValue = "Shorten the text to 512 KiB or less."
            status.textColor = .systemRed
            return false
        }
        return true
    }

    @objc private func goBack() { move(to: current - 1) }
    @objc private func goForward() { move(to: current + 1) }

    private func move(to index: Int) {
        guard result != nil, changes.indices.contains(index), saveReplacement() else { return }
        response.isEditable = false
        current = index
        displayChange()
    }

    @objc private func accept() { decide(true, remaining: false) }
    @objc private func reject() { decide(false, remaining: false) }
    @objc private func acceptRemaining() { decide(true, remaining: true) }
    @objc private func rejectRemaining() { decide(false, remaining: true) }

    private func decide(_ accepted: Bool, remaining: Bool) {
        guard let result, let apply, !changes.isEmpty else { return }
        // Reject must still work when a draft is too large to keep.
        if accepted || (remaining && changes[current].accepted == true) {
            guard saveReplacement() else { return }
        }
        if remaining {
            for index in changes.indices where changes[index].accepted == nil { changes[index].accepted = accepted }
        } else {
            changes[current].accepted = accepted
        }
        response.isEditable = false
        if let index = changes.firstIndex(where: { $0.accepted == nil }) {
            move(to: index)
            return
        }

        // All accepted ranges refer to the same snapshot. Submit once for a single revision check and Undo.
        let selected = changes.filter { $0.accepted == true }.map(\.edit)
        self.result = nil
        self.apply = nil
        if !selected.isEmpty && !apply(selected) {
            if let window, window.isVisible {
                let alert = NSAlert()
                alert.messageText = "Couldn’t Apply Changes"
                alert.informativeText = "The original changed or is no longer editable. You can copy the proposed text before closing."
                alert.addButton(withTitle: "Copy Proposed Text")
                alert.addButton(withTitle: "Close")
                alert.beginSheetModal(for: window) { [self] answer in
                    if answer == .alertFirstButtonReturn, let source {
                        let text = TextTransforms.applying(selected, to: source.string)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                    close()
                }
            }
            result("conflict")
            return
        }
        close()
        if selected.isEmpty {
            result("rejected")
        } else {
            result(selected.count == changes.count ? "accepted" : "partial")
        }
    }

    @objc private func done() {
        guard let reply, canSubmit(response.string.utf8.count) else { return }
        self.reply = nil
        let text = response.string
        close()
        reply(text)
    }

    func windowWillClose(_ notification: Notification) { finishCancellation() }

    @objc func cancel() {
        close()
        finishCancellation()
    }

    private func finishCancellation() {
        let pendingResult = result
        let pendingReply = reply
        result = nil
        reply = nil
        apply = nil
        pendingResult?("cancelled")
        pendingReply?(nil)
    }
}
