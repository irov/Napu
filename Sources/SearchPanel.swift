import AppKit

@MainActor
private final class FindPanel: NSPanel {
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

@MainActor
final class SearchWindowController: NSWindowController, NSWindowDelegate, NSSearchFieldDelegate {
    private static let frameName = "N Find"
    private let find = NSSearchField()
    private let replace = NSTextField()
    private let caseButton = NSButton(checkboxWithTitle: "Match Case", target: nil, action: nil)
    private let wordButton = NSButton(checkboxWithTitle: "Whole Word", target: nil, action: nil)
    private let regexButton = NSButton(checkboxWithTitle: "Regular Expression", target: nil, action: nil)
    private let scopeButton = NSButton(checkboxWithTitle: "In Selection", target: nil, action: nil)
    private let previous = NSButton(title: "Previous", target: nil, action: nil)
    private let next = NSButton(title: "Next", target: nil, action: nil)
    private let replaceButton = NSButton(title: "Replace", target: nil, action: nil)
    private let allButton = NSButton(title: "Replace All", target: nil, action: nil)
    private let findInTabsButton = NSButton(title: "Find All in Open Tabs", target: nil, action: nil)
    private let replaceInTabsButton = NSButton(title: "Replace All in Open Tabs…", target: nil, action: nil)
    /// The panel's content height. A frame saved by an older Napu, before the row of open-tab buttons, is taller or
    /// shorter, and the panel cannot be resized by hand.
    private static let contentHeight: CGFloat = 192
    private let target = NSTextField(labelWithString: "")
    private let feedback = NSTextField(labelWithString: "")
    private var positioned = false
    var run: ((SearchAction) -> Void)?
    var findInTabs: (() -> Void)?
    var replaceInTabs: (() -> Void)?
    var dismissed: (() -> Void)?
    var scopeChanged: ((Bool) -> Void)?
    /// The text Use Selection for Find put in the field, so turning Regular Expression on or off can re-escape it.
    private var selectionSeed: String?

    var query: SearchQuery {
        SearchQuery(pattern: find.stringValue, replacement: replace.stringValue,
                    caseSensitive: caseButton.state == .on, wholeWord: wordButton.state == .on, regex: regexButton.state == .on)
    }

    init() {
        let panel = FindPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: Self.contentHeight),
                              styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.identifier = NSUserInterfaceItemIdentifier("findWindow")
        panel.title = "Find & Replace"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.delegate = self
        panel.setFrameAutosaveName(Self.frameName)
        panel.contentView = makeContent()
    }

    required init?(coder: NSCoder) { nil }

    func present(over editor: NSWindow, seed: String?) {
        guard let window else { return }
        if !positioned {
            positioned = true
            if !window.setFrameUsingName(Self.frameName) {
                let available = editor.screen?.visibleFrame ?? editor.frame
                let x = min(available.maxX - window.frame.width, editor.frame.maxX - window.frame.width - 28)
                let y = min(available.maxY - window.frame.height, editor.frame.maxY - window.frame.height - 62)
                window.setFrameOrigin(NSPoint(x: max(available.minX, x), y: max(available.minY, y)))
            }
            let content = window.contentRect(forFrameRect: window.frame)
            if content.height != Self.contentHeight {
                let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: content.width, height: Self.contentHeight)).size
                window.setFrame(NSRect(x: window.frame.minX, y: window.frame.maxY - size.height, width: size.width, height: size.height),
                                display: false)
            }
        }
        // The selection is searched literally, with Regular Expression on or off.
        if let seed, !seed.isEmpty { useForFind(seed) }
        window.makeKeyAndOrderFront(nil)
        find.selectText(nil)
    }

    func closeIfKey() -> Bool {
        guard let window, window.isKeyWindow else { return false }
        window.performClose(nil)
        return true
    }

    func windowWillClose(_ notification: Notification) { dismissed?() }

    /// A long message, such as the tabs Replace All in Open Tabs skipped, is cut in the panel and shown whole as its tooltip.
    func message(_ text: String = "") {
        feedback.stringValue = text
        feedback.toolTip = text.isEmpty ? nil : text
    }

    func setInSelection(_ on: Bool) { scopeButton.state = on ? .on : .off }

    /// Use Selection for Find: sets the search text without showing the panel. With Regular Expression on, the
    /// selection is searched literally, as the command promises.
    func useForFind(_ text: String) {
        _ = window
        selectionSeed = text
        find.stringValue = regexButton.state == .on ? NSRegularExpression.escapedPattern(for: text) : text
    }

    func setOpenTabs(canFind: Bool, canReplace: Bool) {
        findInTabsButton.isEnabled = canFind
        replaceInTabsButton.isEnabled = canReplace
    }

    func setDocument(_ title: String?, canReplace: Bool, canReplaceAll: Bool) {
        let name = title ?? "Select a text tab"
        if target.stringValue != name { target.stringValue = name }
        next.isEnabled = title != nil
        previous.isEnabled = title != nil
        replaceButton.isEnabled = canReplace
        allButton.isEnabled = canReplaceAll
    }

    private func makeContent() -> NSView {
        let root = NSVisualEffectView()
        root.material = .windowBackground
        root.blendingMode = .withinWindow
        find.placeholderString = "Search text"
        find.setAccessibilityIdentifier("findField")
        find.sendsSearchStringImmediately = true
        find.delegate = self
        replace.placeholderString = "Replacement text"
        replace.setAccessibilityIdentifier("replaceField")
        replace.delegate = self
        for label in [target, feedback] {
            label.textColor = .secondaryLabelColor
            label.font = .systemFont(ofSize: 11)
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        target.setAccessibilityIdentifier("findDocument")
        feedback.setAccessibilityIdentifier("findFeedback")
        for (button, action) in [(previous, #selector(previousMatch)), (next, #selector(nextMatch)),
                                  (replaceButton, #selector(replaceMatch)), (allButton, #selector(replaceAll)),
                                  (findInTabsButton, #selector(findAllInTabs)), (replaceInTabsButton, #selector(replaceAllInTabs))] {
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
        }
        next.keyEquivalent = "\r"
        for control in [caseButton, wordButton, regexButton] {
            control.target = self
            control.action = #selector(optionsChanged)
        }
        scopeButton.target = self
        scopeButton.action = #selector(scopeToggled)
        scopeButton.setAccessibilityIdentifier("findInSelection")
        let options = row([caseButton, wordButton, regexButton, scopeButton, NSView()])
        let actions = row([NSView(), allButton, replaceButton, previous, next])
        let info = row([target, NSView(), feedback])
        findInTabsButton.setAccessibilityIdentifier("findInOpenTabs")
        replaceInTabsButton.setAccessibilityIdentifier("replaceInOpenTabs")
        let openTabs = row([NSView(), findInTabsButton, replaceInTabsButton])
        let stack = NSStackView(views: [fieldRow("Find", find), fieldRow("Replace", replace), options, info, actions, openTabs])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
                                     stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
                                     stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 13),
                                     stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -12)])
        return root
    }

    private func fieldRow(_ title: String, _ field: NSTextField) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: 58).isActive = true
        return row([label, field])
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        for case let control as NSControl in views {
            control.controlSize = .small
            control.font = .systemFont(ofSize: 12)
        }
        return stack
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSSearchField === find { run?(.preview) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            window?.performClose(nil)
            return true
        }
        guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
        if control === replace {
            if replaceButton.isEnabled { run?(.replace) }
        } else if next.isEnabled {
            run?(NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? .previous : .next)
        }
        return true
    }

    @objc private func optionsChanged() {
        if let seed = selectionSeed {
            let escaped = NSRegularExpression.escapedPattern(for: seed)
            if regexButton.state == .on, find.stringValue == seed { find.stringValue = escaped }
            if regexButton.state == .off, find.stringValue == escaped { find.stringValue = seed }
        }
        run?(.preview)
    }
    @objc private func scopeToggled() { scopeChanged?(scopeButton.state == .on) }
    @objc private func previousMatch() { run?(.previous) }
    @objc private func nextMatch() { run?(.next) }
    @objc private func replaceMatch() { run?(.replace) }
    @objc private func replaceAll() { run?(.replaceAll) }
    @objc private func findAllInTabs() { findInTabs?() }
    @objc private func replaceAllInTabs() { replaceInTabs?() }
}
