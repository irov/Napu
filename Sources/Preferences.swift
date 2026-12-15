import AppKit

struct EditorPreferences: Equatable {
    var fontName = ""
    var fontSize = 13.0
    var tabWidth = 4
    var usesSpaces = true
    var wraps = false
    var showsInvisibles = false
    var highlightsLine = true
    var trimsTrailingWhitespace = false
    var endsWithNewline = false
    /// Markdown Preview loads images from the web only when asked, so opening a file does not contact other servers.
    var loadsRemoteImages = false
    /// View ▸ Zoom scales the font size from Settings, so Actual Size returns to it.
    var zoom = 1.0

    static let zoomLevels = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    static let zoomRange = 0.5...3.0

    var displayFontSize: Double { (fontSize * zoom * 2).rounded() / 2 }

    var font: NSFont {
        let size = displayFontSize
        return NSFont(name: fontName, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// The next zoom level in `direction`, or `nil` at the end of the range.
    func zoomLevel(stepping direction: Int) -> Double? {
        let levels = Self.zoomLevels
        let next = direction > 0 ? levels.first { $0 > zoom + 0.001 } : levels.last { $0 < zoom - 0.001 }
        return next
    }
}

extension Notification.Name {
    /// Posted by `PreferencesStore` after any change, so the Settings window can show changes made from menus.
    static let editorPreferencesChanged = Notification.Name("NapuEditorPreferencesChanged")
}

@MainActor
final class PreferencesStore {
    private let defaults: UserDefaults
    var value: EditorPreferences {
        didSet {
            defaults.set(value.fontName, forKey: "FontName")
            defaults.set(value.fontSize, forKey: "FontSize")
            defaults.set(value.tabWidth, forKey: "TabWidth")
            defaults.set(value.usesSpaces, forKey: "UsesSpaces")
            defaults.set(value.wraps, forKey: "Wraps")
            defaults.set(value.showsInvisibles, forKey: "ShowsInvisibles")
            defaults.set(value.highlightsLine, forKey: "HighlightsLine")
            defaults.set(value.trimsTrailingWhitespace, forKey: "TrimsTrailingWhitespace")
            defaults.set(value.endsWithNewline, forKey: "EndsWithNewline")
            defaults.set(value.loadsRemoteImages, forKey: "LoadsRemoteImages")
            defaults.set(value.zoom, forKey: "TextZoom")
            changed?()
            NotificationCenter.default.post(name: .editorPreferencesChanged, object: self)
        }
    }
    var changed: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: ["FontSize": 13, "TabWidth": 4, "UsesSpaces": true, "HighlightsLine": true, "TextZoom": 1.0])
        let tabWidth = defaults.integer(forKey: "TabWidth")
        let zoom = defaults.double(forKey: "TextZoom")
        value = EditorPreferences(fontName: defaults.string(forKey: "FontName") ?? "",
                                  fontSize: min(36, max(9, defaults.double(forKey: "FontSize"))),
                                  tabWidth: [2, 4, 8].contains(tabWidth) ? tabWidth : 4,
                                  usesSpaces: defaults.bool(forKey: "UsesSpaces"), wraps: defaults.bool(forKey: "Wraps"),
                                  showsInvisibles: defaults.bool(forKey: "ShowsInvisibles"), highlightsLine: defaults.bool(forKey: "HighlightsLine"),
                                  trimsTrailingWhitespace: defaults.bool(forKey: "TrimsTrailingWhitespace"),
                                  endsWithNewline: defaults.bool(forKey: "EndsWithNewline"),
                                  loadsRemoteImages: defaults.bool(forKey: "LoadsRemoteImages"),
                                  zoom: EditorPreferences.zoomRange.contains(zoom) ? zoom : 1)
    }
}

@MainActor
final class PreferencesWindow: NSWindowController {
    private let store: PreferencesStore
    private let family = NSPopUpButton()
    private let size = NSPopUpButton()
    private let spaces = NSPopUpButton()
    private let width = NSPopUpButton()
    private let wrap = NSButton(checkboxWithTitle: "Wrap long lines", target: nil, action: nil)
    private let invisibles = NSButton(checkboxWithTitle: "Show invisible characters", target: nil, action: nil)
    private let highlight = NSButton(checkboxWithTitle: "Highlight the current line", target: nil, action: nil)
    private let trim = NSButton(checkboxWithTitle: "Remove trailing spaces when saving", target: nil, action: nil)
    private let newline = NSButton(checkboxWithTitle: "End files with a newline when saving", target: nil, action: nil)
    private let remoteImages = NSButton(checkboxWithTitle: "Load web images in Markdown Preview", target: nil, action: nil)
    private var fontNames: [String] = [""]

    init(store: PreferencesStore) {
        self.store = store
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 336),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Settings"
        window.isReleasedWhenClosed = false
        let fixed = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
        fontNames += fixed.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        family.addItems(withTitles: ["System Monospace"] + Array(fontNames.dropFirst()))
        size.addItems(withTitles: (9...36).map(String.init))
        spaces.addItems(withTitles: ["Spaces", "Tabs"])
        width.addItems(withTitles: ["2", "4", "8"])
        let grid = NSGridView(views: [[NSTextField(labelWithString: "Font"), family],
                                      [NSTextField(labelWithString: "Size"), size],
                                      [NSTextField(labelWithString: "Indent using"), spaces],
                                      [NSTextField(labelWithString: "Tab width"), width]])
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .leading
        grid.rowSpacing = 7
        let stack = NSStackView(views: [grid, wrap, invisibles, highlight, trim, newline, remoteImages])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        guard let content = window.contentView else { return }
        content.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
                                     stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20),
                                     stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 19),
                                     family.widthAnchor.constraint(lessThanOrEqualToConstant: 245)])
        for control in [family, size, spaces, width, wrap, invisibles, highlight, trim, newline, remoteImages] as [NSControl] {
            control.target = self
            control.action = #selector(apply(_:))
        }
        NotificationCenter.default.addObserver(self, selector: #selector(preferencesChanged), name: .editorPreferencesChanged, object: store)
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    override func showWindow(_ sender: Any?) {
        refreshControls()
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
    }

    @objc private func preferencesChanged() { refreshControls() }

    private func refreshControls() {
        let value = store.value
        family.selectItem(at: fontNames.firstIndex(of: value.fontName) ?? 0)
        size.selectItem(withTitle: String(Int(value.fontSize)))
        spaces.selectItem(at: value.usesSpaces ? 0 : 1)
        width.selectItem(withTitle: String(value.tabWidth))
        wrap.state = value.wraps ? .on : .off
        invisibles.state = value.showsInvisibles ? .on : .off
        highlight.state = value.highlightsLine ? .on : .off
        trim.state = value.trimsTrailingWhitespace ? .on : .off
        newline.state = value.endsWithNewline ? .on : .off
        remoteImages.state = value.loadsRemoteImages ? .on : .off
    }

    /// Saves only the control that changed, so settings changed from menus while this window is open are kept.
    @objc private func apply(_ sender: NSControl) {
        var value = store.value
        switch sender {
        case family: value.fontName = fontNames[max(0, family.indexOfSelectedItem)]
        case size: value.fontSize = Double(size.titleOfSelectedItem ?? "13") ?? 13
        case width: value.tabWidth = Int(width.titleOfSelectedItem ?? "4") ?? 4
        case spaces: value.usesSpaces = spaces.indexOfSelectedItem == 0
        case wrap: value.wraps = wrap.state == .on
        case invisibles: value.showsInvisibles = invisibles.state == .on
        case highlight: value.highlightsLine = highlight.state == .on
        case trim: value.trimsTrailingWhitespace = trim.state == .on
        case newline: value.endsWithNewline = newline.state == .on
        case remoteImages: value.loadsRemoteImages = remoteImages.state == .on
        default: return
        }
        store.value = value
    }
}
