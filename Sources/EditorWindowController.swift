import AppKit

@MainActor
private final class EditorWindow: NSWindow {
    private var tabPress: (cell: TabCell, start: NSPoint)?
    private var tabDrag: TabDrag?
    var handlingTabPress: Bool { tabPress != nil || tabDrag != nil }
    var beginTabDrag: ((TabCell, NSPoint) -> TabDrag?)?
    var closeTab: (() -> Void)?
    var stepTab: ((Int) -> Void)?
    var focusGroupAt: ((NSPoint) -> Void)?
    var focusGroup: ((UUID) -> Void)?

    // WindowServer can start moving the transparent title bar before AppKit delivers a drag.
    // Disarm it on hover as well as on press. Crossing an empty gap must not unlock a live drag.
    func setPointerOverTab(_ overTab: Bool) {
        let movable = !overTab && tabPress == nil && tabDrag == nil
        if isMovable != movable { isMovable = movable }
    }

    func cancelTabDrag() {
        tabPress = nil
        tabDrag?.cancel()
        tabDrag = nil
        setPointerOverTab(false)
    }

    override func sendEvent(_ event: NSEvent) {
        let point = event.locationInWindow
        // The transparent title bar can delay an inactive window's first mouse-down until a drag
        // is recognized, swallowing short clicks. Track only tab titles, leaving buttons to AppKit.
        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            if tabPress != nil || tabDrag != nil { cancelTabDrag() }
            focusGroupAt?(point)
            if event.type == .leftMouseDown, !event.modifierFlags.contains(.control), attachedSheet == nil,
               let cell = contentView?.hitTest(point) as? TabCell {
                tabPress = (cell, point)
                setPointerOverTab(true)
                if !isKeyWindow { makeKeyAndOrderFront(nil) }
                return
            }
            setPointerOverTab(false)
        case .leftMouseDragged:
            if let press = tabPress {
                guard hypot(press.start.x - point.x, press.start.y - point.y) > 4 else { return }
                guard press.cell.window === self,
                      let drag = beginTabDrag?(press.cell, press.cell.convert(press.start, from: nil)) else {
                    cancelTabDrag()
                    return
                }
                tabDrag = drag
                tabPress = nil
            }
            if let tabDrag {
                tabDrag.update(at: convertPoint(toScreen: point))
                return
            }
        case .leftMouseUp:
            defer { setPointerOverTab(false) }
            if let press = tabPress {
                tabPress = nil
                if press.cell.window === self { press.cell.activate?(press.cell.id) }
                return
            }
            // Only a release commits. Losing focus or pressing Escape outside must never tear off a tab.
            if let drag = tabDrag {
                tabDrag = nil
                drag.finish(at: convertPoint(toScreen: point))
                return
            }
        case .keyDown where event.keyCode == 53 && (tabPress != nil || tabDrag != nil):
            cancelTabDrag()
            return
        default: break
        }
        super.sendEvent(event)
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        guard super.makeFirstResponder(responder) else { return false }
        var view = responder as? NSView
        while let current = view {
            if let pane = current as? EditorPane {
                focusGroup?(pane.id)
                break
            }
            view = current.superview
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.control, .shift, .option, .command])
        if event.keyCode == 48, flags == .control || flags == [.control, .shift] {
            // A dialog on the window keeps the tab it is about.
            if attachedSheet == nil { stepTab?(flags.contains(.shift) ? -1 : 1) }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func performClose(_ sender: Any?) { closeTab?() }
}

@MainActor
private final class FileDropView: NSView {
    var open: (([URL]) -> Void)?
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { urls(sender).isEmpty ? [] : .copy }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let files = urls(sender)
        guard !files.isEmpty else { return false }
        open?(files)
        return true
    }
    private func urls(_ sender: any NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
}

@MainActor
final class EditorWindowController: NSWindowController, NSWindowDelegate {
    private static let imageZoomStep: CGFloat = 1.2

    private let manager: DocumentManager
    private let preferences: PreferencesStore
    // A single owner distributes manager updates. Installing a second manager.update callback would
    // leave the original window stale, and a second session writer could lose edits on quit.
    private let windowID: UUID
    private weak var windowOwner: EditorWindowController?
    private var additionalEditors: [UUID: EditorWindowController] = [:]
    private var synchronizingWindows = false
    weak var agents: AgentAPI?
    private var detachPoint: NSPoint?
    private var primary: EditorWindowController { windowOwner ?? self }

    private func editor(for id: UUID) -> EditorWindowController? {
        let root = primary
        return id == root.windowID ? root : root.additionalEditors[id]
    }

    var editors: [EditorWindowController] {
        manager.tabs.windows.compactMap { editor(for: $0.id) }
    }

    var activeEditor: EditorWindowController {
        editor(for: manager.tabs.activeWindow.id) ?? primary
    }

    private let workspaceArea = NSView()
    private var panes: [UUID: EditorPane] = [:]
    private var splits: [UUID: EditorSplitView] = [:]
    private var searchWindow: SearchWindowController?
    private var resultsWindow: SearchResultsWindowController?
    /// Find All in Open Tabs while it runs. A new Find All replaces it.
    private var openTabsSearch: Task<Void, Never>?
    /// Replace All in Open Tabs from its confirmation to its last tab. Find All is unavailable meanwhile: when one task
    /// served both, Find All cancelled the replacement after its first tabs and nothing said what it had replaced.
    private var openTabsReplacement: Task<Void, Never>?
    /// Find All in Open Tabs lists at most this many matches, so a pattern such as `e` stays quick to show.
    static let openTabsLimit = 5_000
    private let caret = NSTextField(labelWithString: "Ln 1, Col 1")
    private let notice = NSTextField(labelWithString: "")
    private let format = NSTextField(labelWithString: "")
    private let encoding = NSButton()
    private let lineEnding = NSButton()
    private let indentationButton = NSButton()
    private let markdownPreview = NSButton()
    private let language = NSButton()
    private let reload = NSButton()
    private let imageControls = NSStackView()
    private let imageZoom = NSTextField(labelWithString: "")
    private let searchEngine = TextSearch()
    private var searchTask: Task<Void, Never>?
#if DEBUG
    /// Moves the selection at the exact point where a completed search is about to apply its result.
    var afterSearchRunForTest: (() -> Void)?
    /// Answers the confirmation of Replace All in Open Tabs without showing it.
    var confirmsReplacementForTest: Bool?
    /// Receives File ▸ Print's operation instead of the print panel.
    var printsForTest: ((NSPrintOperation) -> Void)?
#endif
    /// Laying out a large text for File ▸ Print, while its sheet shows.
    private var printPreparation: Task<Void, Never>?
    /// The match Find showed in the displayed document, which Replace acts on.
    private var searchSession = SearchSession()
    /// The text searched last. A tab without unsaved changes keeps no copy of its text, so without this each search,
    /// including every letter typed in the Find field, would copy the whole document again.
    private var searchText: (document: UUID, revision: Int, text: String)?
    private var displayedGroupID: UUID?
    private weak var displayedDocument: DocumentModel?
    private weak var displayedEditor: EditorAdapter?
    private weak var displayedImageViewer: ImageViewer?
    private weak var displayedMediaPlayer: MediaPlayerView?
    private var syntax: [UUID: (editor: EditorAdapter, service: HighlightService)] = [:]
    private var highlightWarnings: Set<UUID> = []
    private var pinch: (start: Double, total: CGFloat)?
    private var symbolPicker: SymbolPicker?
    private var symbolTask: Task<Void, Never>?

    convenience init(manager: DocumentManager, preferences: PreferencesStore) {
        self.init(manager: manager, preferences: preferences, id: manager.tabs.windows[0].id, owner: nil)
    }

    private init(manager: DocumentManager, preferences: PreferencesStore, id: UUID, owner: EditorWindowController?) {
        self.windowID = id
        self.windowOwner = owner
        self.manager = manager
        self.preferences = preferences
        let window = EditorWindow(contentRect: NSRect(x: 0, y: 0, width: 950, height: 650),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 650, height: 275)
        window.isReleasedWhenClosed = false
        let frameName = owner == nil ? "N Editor" : "N Editor \(id.uuidString)"
        let restoredFrame = window.setFrameUsingName(frameName)
        window.setFrameAutosaveName(frameName)
        window.closeTab = { [weak self] in self?.closeActive() }
        window.stepTab = { [weak manager] step in manager?.step(step) }
        window.focusGroupAt = { [weak self] point in self?.focusGroup(at: point) }
        window.focusGroup = { [weak self] id in
            guard let self, !primary.synchronizingWindows else { return }
            manager.focusGroup(id)
        }
        window.beginTabDrag = { [weak self] cell, origin in
            guard let self, manager.canMoveTab(cell.id) else { return nil }
            return TabDrag(cell: cell, origin: origin, panes: { [weak self] in
                self?.editors.flatMap { Array($0.panes.values) } ?? []
            }, detach: { [weak self] tab, point in
                guard let root = self?.primary else { return }
                root.detachPoint = point
                root.manager.detach(tab)
                root.detachPoint = nil
            })
        }
        buildLayout(in: window)
        if !restoredFrame { window.center() }
        guard owner == nil else { return }
        manager.window = window
        manager.update = { [weak self] change in self?.changed(change) }
        manager.saveCleanup = (preferences.value.trimsTrailingWhitespace, preferences.value.endsWithNewline)
        preferences.changed = { [weak self] in
            guard let self else { return }
            let value = preferences.value
            manager.saveCleanup = (value.trimsTrailingWhitespace, value.endsWithNewline)
            // Hidden tabs apply settings when they are shown, so a zoom step costs one layout, not one per tab.
            for editor in editors {
                for pane in editor.panes.values {
                    pane.document?.editor?.apply(value)
                    pane.document?.markdownPreview?.allowsRemoteImages = value.loadsRemoteImages
                }
                editor.updateStatus()
            }
        }
    }

    required init?(coder: NSCoder) { nil }

    func windowDidBecomeKey(_ notification: Notification) {
        // Switching windows by keyboard has no mouse event to focus the selected group.
        guard !primary.synchronizingWindows, let group = displayedGroupID else { return }
        manager.focusGroup(group)
    }

    func windowDidResignKey(_ notification: Notification) {
        (window as? EditorWindow)?.cancelTabDrag()
    }

    func windowWillClose(_ notification: Notification) {
        (window as? EditorWindow)?.cancelTabDrag()
        searchWindow?.window?.orderOut(nil)
        cancelSearch()
        printPreparation?.cancel()
        for pane in panes.values { (pane.content as? MediaPlayerView)?.deactivate() }
    }

    private func buildLayout(in window: NSWindow) {
        let root = FileDropView()
        root.open = { [weak self] files in self?.manager.open(files) }
        root.registerForDraggedTypes([.fileURL])
        window.contentView = root
        let status = makeStatus()
        let stack = NSStackView(views: [workspaceArea, status])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.distribution = .fill
        stack.spacing = 0
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: root.topAnchor), stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                                     stack.leadingAnchor.constraint(equalTo: root.leadingAnchor), stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                                     status.heightAnchor.constraint(equalToConstant: 23)])
        workspaceArea.setContentHuggingPriority(.defaultLow, for: .vertical)
        workspaceArea.wantsLayer = true
    }

    private func makeStatus() -> NSView {
        let background = NSVisualEffectView()
        background.material = .windowBackground
        background.blendingMode = .withinWindow
        for label in [caret, notice, format, imageZoom] {
            label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
            label.textColor = .secondaryLabelColor
        }
        notice.lineBreakMode = .byTruncatingTail
        notice.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        notice.setAccessibilityIdentifier("documentNotice")
        format.setContentCompressionResistancePriority(.required, for: .horizontal)
        caret.setContentCompressionResistancePriority(.required, for: .horizontal)
        caret.setAccessibilityIdentifier("documentPositionOrDimensions")
        configure(language, title: "Plain Text", action: #selector(showLanguages))
        configure(encoding, title: "UTF-8", action: #selector(showEncodings))
        configure(lineEnding, title: "LF", action: #selector(showLineEndings))
        configure(indentationButton, title: "Spaces: 4", action: #selector(showIndentation))
        indentationButton.setAccessibilityIdentifier("indentationButton")
        configure(markdownPreview, title: "Preview", action: #selector(toggleMarkdownPreview))
        encoding.toolTip = "Change the encoding used when saving"
        lineEnding.toolTip = "Change the line endings used when saving"
        markdownPreview.toolTip = "Show the rendered Markdown next to the text (⌥⌘P)"
        markdownPreview.setButtonType(.pushOnPushOff)
        encoding.setAccessibilityIdentifier("encodingButton")
        lineEnding.setAccessibilityIdentifier("lineEndingButton")
        configure(reload, title: "File Changed · Reload…", action: #selector(reloadFile))
        configureImageControls()
        let spacer = NSView()
        let row = NSStackView(views: [caret, reload, notice, spacer, markdownPreview, language, encoding, lineEnding,
                                      indentationButton, format, imageControls])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 9
        row.translatesAutoresizingMaskIntoConstraints = false
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(separator)
        background.addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 10),
                                     row.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -10),
                                     row.centerYAnchor.constraint(equalTo: background.centerYAnchor, constant: 0),
                                     separator.leadingAnchor.constraint(equalTo: background.leadingAnchor),
                                     separator.trailingAnchor.constraint(equalTo: background.trailingAnchor),
                                     separator.topAnchor.constraint(equalTo: background.topAnchor)])
        return background
    }

    private func configure(_ button: NSButton, title: String, action: Selector) {
        button.title = title
        button.isBordered = false
        button.bezelStyle = .inline
        button.font = .systemFont(ofSize: 10, weight: .medium)
        button.target = self
        button.action = action
    }

    private func configureImageControls() {
        imageControls.orientation = .horizontal
        imageControls.alignment = .centerY
        imageControls.spacing = 4
        imageControls.isHidden = true
        imageZoom.toolTip = "Scroll to zoom around the pointer. Drag to pan."
        imageZoom.setAccessibilityIdentifier("imageZoom")
        let zoomOut = NSButton()
        let zoomIn = NSButton()
        for (button, symbol, title, action) in [(zoomOut, "minus", "Zoom Out", #selector(zoomImageOut)),
                                                (zoomIn, "plus", "Zoom In", #selector(zoomImageIn))] {
            configure(button, title: title, action: action)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            button.symbolConfiguration = .init(pointSize: 10, weight: .medium)
            button.imagePosition = .imageOnly
            button.toolTip = title
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: 22),
                                         button.heightAnchor.constraint(equalToConstant: 21)])
        }
        for view in [zoomOut, imageZoom, zoomIn] as [NSView] { imageControls.addArrangedSubview(view) }
        for (title, action) in [("Center", #selector(centerImage)), ("Fit", #selector(fitImage)), ("Actual Size", #selector(actualImageSize))] {
            let button = NSButton()
            configure(button, title: title, action: action)
            imageControls.addArrangedSubview(button)
        }
    }

    private func changed(_ change: DocumentManager.Update) {
        if change == .edit || change == .layout { agents?.synchronize() }
        if change == .layout { synchronizeWindows() }
        for editor in editors { editor.updateStatus() }
    }

    func refreshAgentIndicators() {
        for editor in editors {
            for pane in editor.panes.values { pane.tabBar.updateAgentIndicators() }
        }
    }

    private func synchronizeWindows() {
        guard !synchronizingWindows else { return }
        synchronizingWindows = true
        defer { synchronizingWindows = false }
        let tabs = manager.tabs
        let previous = manager.window
        let visible = Set(tabs.groupIDs.compactMap { tabs.group($0)?.selected })
        for document in tabs.documents where !visible.contains(document.id) { document.releaseMarkdownPreview() }

        // Detach views from their old owners first. A late cleanup by the source can otherwise remove
        // the text view just installed in the destination (or stop a video that moved with its tab).
        for editor in [self] + Array(additionalEditors.values) {
            let state = tabs.windows.first { $0.id == editor.windowID }
            editor.releaseMovedViews(in: state, visible: visible)
            guard state == nil, !editor.panes.isEmpty else { continue }
            editor.panes.removeAll()
            editor.splits.removeAll()
            editor.workspaceArea.subviews.forEach { $0.removeFromSuperview() }
            editor.window?.close()
            if editor !== self {
                NSWindow.removeFrame(usingName: "N Editor \(editor.windowID.uuidString)")
                additionalEditors[editor.windowID] = nil
            }
        }

        var openedWindow = false
        for state in tabs.windows {
            if let editor = editor(for: state.id) {
                editor.refreshWorkspace(state)
            } else {
                openEditor(for: state)
                openedWindow = true
            }
        }
        let active = activeEditor
        manager.window = active.window
        // On restore a secondary window may have just covered the previously focused first window.
        if openedWindow || previous !== active.window { active.window?.makeKeyAndOrderFront(nil) }
    }

    private func openEditor(for state: WorkspaceWindow) {
        let editor = EditorWindowController(manager: manager, preferences: preferences, id: state.id, owner: self)
        additionalEditors[state.id] = editor
        if let point = detachPoint, let window = editor.window {
            // Put the tab under the pointer, keeping the title bar reachable on the destination display.
            let screen = NSScreen.screens.first { $0.frame.contains(point) }
            var frame = window.frame
            frame.origin = NSPoint(x: point.x - 145, y: point.y + 16 - frame.height)
            if let area = screen?.visibleFrame {
                frame.origin.x = max(area.minX, min(frame.minX, area.maxX - frame.width))
            }
            window.setFrame(window.constrainFrameRect(frame, to: screen), display: false)
        }
        editor.window?.orderFront(nil)
        editor.refreshWorkspace(state)
    }

    private func releaseMovedViews(in state: WorkspaceWindow?, visible: Set<UUID>) {
        let tabs = manager.tabs
        let local = Set(state?.layout.groupIDs ?? [])
        let documents = Set(local.flatMap { tabs.documents(in: $0) }.filter(\.isText).map(\.id))
        for (id, entry) in syntax where !documents.contains(id) {
            entry.service.clear()
            syntax[id] = nil
        }
        highlightWarnings.formIntersection(documents)
        for (id, pane) in panes {
            if let previous = pane.document, local.contains(id), tabs.group(id)?.selected == previous.id { continue }
            // A video moved to a different pane or window is still visible and should keep playing.
            if pane.document.map({ visible.contains($0.id) }) != true {
                if let previous = pane.document { syntax[previous.id]?.service.setActive(false) }
                (pane.content as? MediaPlayerView)?.deactivate()
            }
            pane.show(nil, document: nil)
        }
    }

    private func refreshWorkspace(_ state: WorkspaceWindow) {
        // Moving a view to a new parent, as Markdown Preview does with the editor, takes keyboard focus from it.
        let focusedPane = panes.first { $0.value.containsFirstResponder }?.key
        let tabs = manager.tabs
        let layout = tabs.visibleLayout(in: state)
        let groupIDs = layout.groupIDs
        let activeGroup = state.activeGroup

        var usedSplits: Set<UUID> = []
        let root = workspaceView(layout, leadingGroup: groupIDs.first, usedSplits: &usedSplits)
        if root.superview !== workspaceArea {
            workspaceArea.subviews.forEach { $0.removeFromSuperview() }
            root.removeFromSuperview()
            root.frame = workspaceArea.bounds
            root.autoresizingMask = [.width, .height]
            workspaceArea.addSubview(root)
        }
        panes = panes.filter { groupIDs.contains($0.key) }
        splits = splits.filter { usedSplits.contains($0.key) }
        window?.contentView?.layoutSubtreeIfNeeded()

        for id in groupIDs {
            guard let pane = panes[id], let group = tabs.group(id) else { continue }
            pane.tabBar.groupIsFocused = id == activeGroup
            pane.tabBar.update(tabs.documents(in: id), active: group.selected)
            if let document = group.selected.flatMap(tabs.document(_:)) { display(document, in: pane) }
        }

        let pane = panes[activeGroup]
        let document = pane?.document
        let editor = document?.editor
        let viewer = pane?.content as? ImageViewer
        let player = pane?.content as? MediaPlayerView
        let changed = displayedGroupID != activeGroup || displayedDocument !== document || displayedEditor !== editor
            || displayedImageViewer !== viewer || displayedMediaPlayer !== player
        displayedGroupID = activeGroup
        displayedDocument = document
        displayedEditor = editor
        displayedImageViewer = viewer
        displayedMediaPlayer = player
        window?.title = document?.title ?? "Napu"
        window?.representedURL = document?.url
        if changed {
            cancelSearch()
            clearSearchScope()
            symbolPicker?.close()
            window?.makeFirstResponder(pane?.responder)
        } else if let focusedPane, let pane = panes[focusedPane], !pane.containsFirstResponder, window?.firstResponder === window {
            window?.makeFirstResponder(pane.responder)
        }
    }

    private func workspaceView(_ layout: WorkspaceLayout, leadingGroup: UUID?, usedSplits: inout Set<UUID>) -> NSView {
        switch layout {
        case .group(let id):
            let pane = panes[id] ?? makePane(id)
            pane.tabBar.leadingInset = id == leadingGroup ? 85 : 5
            return pane
        case .split(let id, let axis, let fraction, let first, let second):
            let split = splits[id] ?? EditorSplitView(id: id, axis: axis, fraction: fraction)
            splits[id] = split
            usedSplits.insert(id)
            split.resized = { [weak manager] id, fraction in manager?.resizeSplit(id, to: fraction) }
            let left = workspaceView(first, leadingGroup: leadingGroup, usedSplits: &usedSplits)
            let right = workspaceView(second, leadingGroup: leadingGroup, usedSplits: &usedSplits)
            split.show(left, right, fraction: fraction)
            return split
        }
    }

    private func makePane(_ id: UUID) -> EditorPane {
        let pane = EditorPane(id: id)
        panes[id] = pane
        let tabs = pane.tabBar
        tabs.agentMenu = { [weak self] id in self?.primary.agents?.menu(for: id) }
        tabs.agentIndicator = { [weak self] id in self?.primary.agents?.indicator(for: id) }
        tabs.pointerOverTab = { [weak window = window as? EditorWindow] overTab in window?.setPointerOverTab(overTab) }
        tabs.activate = { [weak manager] in manager?.activate($0) }
        tabs.close = { [weak manager] in manager?.close($0) }
        tabs.closeOthers = { [weak manager] in manager?.closeOthers($0) }
        tabs.canMoveTab = { [weak manager] in manager?.canMoveTab($0) == true }
        tabs.move = { [weak manager] tab, before in manager?.move(tab, to: id, before: before) }
        tabs.splitTab = { [weak manager] tab, direction in manager?.split(tab, beside: id, toward: direction) }
        tabs.newFile = { [weak manager] in manager?.new(in: id) }
        tabs.openFiles = { [weak manager] in manager?.openPanel(in: id) }
        tabs.rename = { [weak manager] in manager?.editFileName($0) }
        tabs.showInFinder = { [weak manager] id in
            guard let document = manager?.tabs.document(id), document.observedVersion != nil, let url = document.url else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        tabs.saveAs = { [weak manager] in manager?.saveAs($0) }
        tabs.copyPath = { [weak manager] id in
            guard let url = manager?.tabs.document(id)?.url else { return }
            Self.copyPath(url)
        }
        pane.body.openFiles = { [weak manager] in manager?.open($0, in: id) }
        pane.body.dropTab = { [weak manager] tab, direction in
            if let direction { manager?.split(tab, beside: id, toward: direction) }
            else if manager?.tabs.group(containing: tab) == id { manager?.activate(tab) }
            else { manager?.move(tab, to: id) }
        }
        return pane
    }

    private func focusGroup(at point: NSPoint) {
        guard let pane = panes.values.first(where: { $0.bounds.contains($0.convert(point, from: nil)) }) else { return }
        manager.focusGroup(pane.id)
    }

    private func display(_ document: DocumentModel, in pane: EditorPane) {
        if let viewer = document.imageViewer() {
            if pane.show(viewer, document: document) {
                viewer.zoomChanged = { [weak self, weak document] in
                    if self?.displayedDocument === document { self?.updateImageZoom() }
                }
            }
        } else if let player = document.mediaPlayerView() {
            if let old = pane.content as? MediaPlayerView, old !== player { old.deactivate() }
            pane.show(player, document: document)
        } else {
            if let old = pane.content as? MediaPlayerView { old.deactivate() }
            displayText(document, in: pane)
        }
    }

    private func displayText(_ document: DocumentModel, in pane: EditorPane) {
        let editor = document.editor(using: preferences.value)
        manager.freezeEditingIfQuitting(document)
        let preview = document.markdownPreview(document.showsMarkdownPreview && document.canPreviewMarkdown)
        if let preview {
            let group = pane.id
            preview.allowsRemoteImages = preferences.value.loadsRemoteImages
            preview.openFile = { [weak self] url, anchor in self?.openLinked(url, anchor: anchor, in: group) }
            preview.reload = { [weak preview, weak document, weak editor] in
                guard let preview, let document else { return }
                preview.show(revision: document.revision, directory: document.url?.deletingLastPathComponent(),
                             text: { [weak document] in document?.text ?? "" }, immediately: true)
                if let line = editor?.topLine { preview.scroll(toLine: line) }
            }
            preview.show(revision: document.revision, directory: document.url?.deletingLastPathComponent(),
                         text: { [weak document] in document?.text ?? "" }, immediately: true)
            if let line = editor.topLine { preview.scroll(toLine: line) }
        }
        if pane.show(preview?.view(with: editor.scrollView) ?? editor.scrollView, document: document) {
            editor.apply(preferences.value)
            editor.textView.setAccessibilityLabel("Editor")
            editor.textView.setAccessibilityIdentifier("documentEditor")
            editor.positionChanged = nil
            editor.restore(document.position)
            connect(editor, to: document, group: pane.id)
        }
        configureHighlighting(document, editor: editor)
    }

    /// Routes an editor's edits, caret moves and scrolling to its tab. A tab gets this when it is shown, and a hidden
    /// tab that Replace All in Open Tabs edits gets it first, so the edit is recorded and saved to the session.
    private func connect(_ editor: EditorAdapter, to document: DocumentModel, group: UUID) {
        editor.agentMenu = { [weak owner = primary, id = document.id] in owner?.agents?.menu(for: id) }
        editor.openFiles = { [weak manager] urls in manager?.open(urls, in: group) }
        // Replace All can create an editor for a hidden tab in another window. Recording its text
        // and selection must outlive the window that initiated the replacement.
        editor.edited = { [weak self, weak manager, weak document, weak editor] edit in
            guard let manager, let document, let editor else { return }
            self?.syntax[document.id]?.service.changed(edit)
            if self?.displayedDocument === document { self?.cancelSearch() }
            manager.recordEdit(document, editor: editor)
            document.markdownPreview?.show(revision: document.revision, directory: document.url?.deletingLastPathComponent(),
                                           length: editor.length, text: { [weak document] in document?.text ?? "" }, immediately: false)
        }
        editor.positionChanged = { [weak manager, weak document, weak editor] in
            guard let manager, let document, let editor else { return }
            manager.recordPosition(document, editor: editor)
        }
        editor.visibleRangeChanged = { [weak self, weak document, weak editor] in
            guard let document else { return }
            self?.syntax[document.id]?.service.schedule()
            if let preview = document.markdownPreview, let line = editor?.topLine { preview.scroll(toLine: line) }
        }
        editor.magnified = { [weak self] event in self?.pinch(event) }
        editor.searchScopeCleared = { [weak self] in self?.searchWindow?.setInSelection(false) }
        editor.appearanceChanged = { [weak self, weak document] in
            if let document { self?.syntax[document.id]?.service.invalidateAppearance() }
        }
    }

    /// A link in Markdown Preview: the file opens beside the preview, at the linked heading when it is a Markdown file.
    private func openLinked(_ url: URL, anchor: String?, in group: UUID) {
        manager.open([url], in: group) { [weak self] document in
            guard let self, let anchor, !anchor.isEmpty, document.isText, document.language == .markdown,
                  let line = MarkdownRenderer.anchors(in: document.text)[anchor],
                  displayedDocument === document, let editor = displayedEditor else { return }
            editor.go(toLine: line)
        }
    }

    private func configureHighlighting(_ document: DocumentModel, editor: EditorAdapter) {
        let previous = syntax[document.id]
        if !document.allowsHighlighting || previous?.service.language != document.language || previous?.editor !== editor {
            previous?.service.clear()
            syntax[document.id] = nil
            highlightWarnings.remove(document.id)
        }
        guard document.allowsHighlighting else { return }
        if let existing = syntax[document.id] { existing.service.setActive(true); return }
        let service = HighlightService(editor: editor, language: document.language)
        service.unavailable = { [weak self, weak document] in
            if let document { self?.highlightWarnings.insert(document.id) }
            self?.updateStatus()
        }
        syntax[document.id] = (editor, service)
        service.setActive(true)
    }

    private func updateStatus() {
        let canReplace = displayedEditor?.isEditable == true && displayedDocument?.busy == false
            && window?.attachedSheet == nil && !manager.quitting
        searchWindow?.setDocument(displayedEditor == nil ? nil : displayedDocument?.title, canReplace: canReplace,
                                  canReplaceAll: canReplace && displayedDocument?.simplified == false)
        searchWindow?.setOpenTabs(canFind: canSearchOpenTabs, canReplace: canReplaceInOpenTabs)
        guard let document = displayedDocument else { return }
        let showsImage = document.image != nil
        for view in [language, encoding, lineEnding, indentationButton, format] as [NSView] { view.isHidden = !document.isText }
        markdownPreview.isHidden = !document.canPreviewMarkdown
        markdownPreview.state = document.showsMarkdownPreview ? .on : .off
        markdownPreview.contentTintColor = document.showsMarkdownPreview ? .controlAccentColor : nil
        imageControls.isHidden = !showsImage
        let fileSize = document.isText ? nil : document.savedVersion.map {
            ByteCountFormatter.string(fromByteCount: Int64($0.size), countStyle: .file)
        }
        if let image = document.image {
            let dimensions = "\(image.width) × \(image.height) px"
            let alpha = displayedImageViewer?.hasAlphaChannel == true ? "Alpha" : nil
            caret.stringValue = [dimensions, fileSize, alpha].compactMap { $0 }.joined(separator: "    ")
            updateImageZoom()
        } else if let media = document.media {
            let dimensions = media.videoSize.map { "\(Int($0.width.rounded())) × \(Int($0.height.rounded())) px" }
            let bitrate = document.savedVersion.flatMap { media.bitrateLabel(byteCount: $0.size) }
            caret.stringValue = [dimensions, fileSize, media.durationLabel ?? "Duration —", bitrate ?? "Bitrate —"]
                .compactMap { $0 }.joined(separator: "    ")
        } else if let editor = displayedEditor {
            let position = editor.caret
            var location = "Ln \(position.line), Col \(position.column)"
            if let selected = editor.selectionSummary {
                location += selected.lines > 1 ? "  (\(selected.characters.formatted()) selected, \(selected.lines.formatted()) lines)"
                    : "  (\(selected.characters.formatted()) selected)"
            }
            caret.stringValue = location
            language.title = "\(document.language.title) ▾"
            let settings = preferences.value
            let wrap = document.wrapsLines || (settings.wraps && !document.simplified) ? "On" : "Off"
            encoding.title = Self.title(document.format)
            lineEnding.title = document.format.lineEnding.rawValue
            let zoom = abs(settings.zoom - 1) < 0.001 ? "" : "    " + settings.zoom.formatted(.percent.precision(.fractionLength(0)))
            format.stringValue = "Wrap \(wrap)\(zoom)"
            indentationButton.title = effectiveIndentation(of: document).title(tabWidth: settings.tabWidth)
            indentationButton.toolTip = document.indentation == nil ? "Indentation from Settings. Click to change it for this tab"
                : "Indentation of this tab. Click to change it"
        }
        reload.isHidden = !document.externalChange
        if let issue = manager.statusNotice {
            notice.stringValue = issue
        } else if manager.loading > 0 {
            notice.stringValue = "Opening…"
        } else if document.simplified || document.wrapsLines {
            notice.stringValue = [document.simplified ? "Large File Mode" : nil, document.wrapsLines ? "Long Lines Wrapped" : nil]
                .compactMap { $0 }.joined(separator: " · ")
        } else if highlightWarnings.contains(document.id) {
            notice.stringValue = "Highlighting paused"
        } else {
            notice.stringValue = ""
        }
        notice.toolTip = notice.stringValue
        notice.isHidden = notice.stringValue.isEmpty
    }

    private func updateImageZoom() {
        guard let viewer = displayedImageViewer else { return }
        let scale = Double(viewer.zoomScale)
        let value = scale.formatted(.percent.precision(.fractionLength(0...(scale < 0.01 ? 2 : 0))))
        if imageZoom.stringValue != value { imageZoom.stringValue = value }
    }

    func closeActive() {
        if let id = displayedDocument?.id { manager.close(id) }
    }

    func showEditor() {
        if manager.tabs.documents.isEmpty { manager.new() }
        activeEditor.window?.makeKeyAndOrderFront(nil)
    }

    func command(_ command: EditorAdapter.LineCommand) {
        displayedEditor?.command(command)
    }

    var canToggleComment: Bool { displayedEditor?.isEditable == true && displayedDocument?.language.commentStyle != nil }

    func toggleComment() {
        guard let style = displayedDocument?.language.commentStyle else { return }
        displayedEditor?.toggleComment(style)
    }

    // MARK: Zoom

    /// View ▸ Zoom In (+1), Zoom Out (-1) and Actual Size (0). Image tabs zoom the image, text tabs the font.
    func zoom(_ direction: Int) {
        if let viewer = displayedImageViewer {
            switch direction {
            case 0: viewer.actualSize()
            case 1...: viewer.zoom(by: Self.imageZoomStep)
            default: viewer.zoom(by: 1 / Self.imageZoomStep)
            }
            return
        }
        guard displayedEditor != nil else { return }
        if direction == 0 { preferences.value.zoom = 1 }
        else if let level = preferences.value.zoomLevel(stepping: direction) { preferences.value.zoom = level }
    }

    func canZoom(_ direction: Int) -> Bool {
        if displayedImageViewer != nil { return true }
        guard displayedEditor != nil else { return false }
        if direction == 0 { return abs(preferences.value.zoom - 1) > 0.001 }
        return preferences.value.zoomLevel(stepping: direction) != nil
    }

    /// Trackpad pinch on the text: follows the fingers in 5% steps between 50% and 300%.
    private func pinch(_ event: NSEvent) {
        if event.phase.contains(.began) || pinch == nil { pinch = (preferences.value.zoom, 0) }
        guard var state = pinch else { return }
        state.total += event.magnification
        pinch = state
        let range = EditorPreferences.zoomRange
        let target = min(range.upperBound, max(range.lowerBound, state.start * Double(1 + state.total)))
        let stepped = (target * 20).rounded() / 20
        if abs(stepped - preferences.value.zoom) > 0.001 { preferences.value.zoom = stepped }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { pinch = nil }
    }

    // MARK: File

    static func copyPath(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
    }

    // MARK: Go to Symbol

    var canGoToSymbol: Bool {
        guard let document = displayedDocument, displayedEditor != nil else { return false }
        return !document.simplified && SymbolIndex.supports(document.language)
    }

    func goToSymbol() { goToSymbol(retried: false) }

    private func goToSymbol(retried: Bool) {
        guard let window, window.attachedSheet == nil, let document = displayedDocument, let editor = displayedEditor, canGoToSymbol else { return }
        symbolTask?.cancel()
        let text = document.text
        let language = document.language
        let revision = document.revision
        symbolTask = Task { [weak self, weak document, weak editor] in
            let result = await Task.detached(priority: .userInitiated) { Result { try SymbolIndex.symbols(in: text, language: language) } }.value
            guard !Task.isCancelled, let self, let document, let editor, displayedDocument === document, displayedEditor === editor else { return }
            // Typing during indexing moves the symbols, so index the current text once more. If typing goes on,
            // give up quietly rather than open the panel in the middle of it.
            guard document.revision == revision else {
                if !retried { goToSymbol(retried: true) } else { NSSound.beep() }
                return
            }
            let caret = editor.selection.location
            switch result {
            case .success(let symbols):
                symbolPicker?.close()
                let picker = SymbolPicker(symbols: symbols, current: caret) { [weak self, weak editor] symbol in
                    guard let editor else { return }
                    editor.select(symbol.range)
                    self?.window?.makeFirstResponder(editor.textView)
                }
                picker.closed = { [weak self, weak picker] in
                    if self?.symbolPicker === picker { self?.symbolPicker = nil }
                }
                symbolPicker = picker
                picker.present(over: window)
            case .failure:
                NSSound.beep()
            }
        }
    }

    // MARK: Find

    var canUseSelectionForFind: Bool { (1...10_000).contains(displayedEditor?.selection.length ?? 0) }

    /// Closes Go to Symbol if it is the key window, so ⌘W does not close the tab behind it.
    /// Menu commands act on the window only while it is on screen and not showing a dialog.
    var acceptsCommands: Bool { window?.isVisible == true && window?.attachedSheet == nil }
    var allowsAgentChanges: Bool {
        window?.attachedSheet == nil && (window as? EditorWindow)?.handlingTabPress != true
    }

    func closeSymbolPickerIfKey() -> Bool {
        guard let picker = symbolPicker, picker.window?.isKeyWindow == true else { return false }
        picker.close()
        return true
    }

    /// Find ▸ Use Selection for Find: the selected text becomes the search, so Find Next works without opening the panel.
    func useSelectionForFind() {
        guard let editor = displayedEditor, editor.selection.length > 0, editor.selection.length <= 10_000 else { return }
        let text = editor.selectedText()
        searchController().useForFind(text)
        let pasteboard = NSPasteboard(name: .find)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func searchController() -> SearchWindowController {
        if let searchWindow { return searchWindow }
        let controller = SearchWindowController()
        controller.run = { [weak self] action in self?.search(action) }
        controller.dismissed = { [weak self] in self?.searchDismissed() }
        controller.scopeChanged = { [weak self] on in self?.setSearchScope(on) }
        controller.findInTabs = { [weak self] in self?.findInOpenTabs() }
        controller.replaceInTabs = { [weak self] in self?.replaceInOpenTabs() }
        searchWindow = controller
        return controller
    }

    // MARK: Find and replace in open tabs

    private func resultsController() -> SearchResultsWindowController {
        if let resultsWindow { return resultsWindow }
        let controller = SearchResultsWindowController()
        controller.open = { [weak self] id, hit, revision, focus in self?.openResult(id, hit: hit, revision: revision, focus: focus) }
        resultsWindow = controller
        return controller
    }

    var canSearchOpenTabs: Bool {
        manager.tabs.documents.contains(where: \.isText) && !manager.quitting && openTabsReplacement == nil
    }
    var canReplaceInOpenTabs: Bool { canSearchOpenTabs && openTabsSearch == nil && window?.attachedSheet == nil }

    /// Find All in Open Tabs: every match of the Find panel's query in every text tab, listed by tab in Search
    /// Results, like Find All in All Opened Documents in Notepad++.
    func findInOpenTabs() {
        guard let window, canSearchOpenTabs else { return }
        guard let query = searchWindow?.query, !query.pattern.isEmpty, searchWindow?.window?.isVisible == true else {
            showSearch()
            return
        }
        openTabsSearch?.cancel()
        let ids = manager.tabs.documents.filter(\.isText).map(\.id)
        searchWindow?.message("Searching open tabs…")
        openTabsSearch = Task { [weak self] in
            guard let self else { return }
            var results: [TabSearchResult] = []
            var total = 0
            var truncated = false
            var stopped: [String] = []
            do {
                for id in ids {
                    // Each tab's text is taken when its turn comes, so a tab edited meanwhile is searched as it is then.
                    guard let document = manager.tabs.document(id), document.isText else { continue }
                    guard total < Self.openTabsLimit else { truncated = true; break }
                    let revision = document.revision
                    do {
                        let found = try await searchEngine.findAll(query, in: document.text, limit: Self.openTabsLimit - total)
                        truncated = truncated || found.truncated
                        guard !found.hits.isEmpty else { continue }
                        total += found.hits.count
                        results.append(TabSearchResult(document: id, title: document.title, path: document.displayPath,
                                                       revision: revision, hits: found.hits))
                    } catch SearchError.timeLimit {
                        stopped.append(document.title)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                openTabsSearch = nil
                updateStatus()
                searchWindow?.message(error.localizedDescription)
                return
            }
            guard !Task.isCancelled else { return }
            openTabsSearch = nil
            updateStatus()
            var summary = total == 0 ? "No matches for “\(query.pattern)” in \(ids.count == 1 ? "1 open tab" : "\(ids.count) open tabs")"
                : "“\(query.pattern)”: \(total == 1 ? "1 match" : "\(total.formatted()) matches") in \(results.count) of \(ids.count) open tabs"
            if truncated { summary += ", showing the first \(Self.openTabsLimit.formatted())" }
            if !stopped.isEmpty { summary += ". Search limit reached in " + stopped.map { "“\($0)”" }.joined(separator: ", ") }
            searchWindow?.message(total == 0 ? "No matches in open tabs" : "")
            resultsController().show(results, summary: summary, over: window)
        }
        updateStatus()
    }

    /// A result from Search Results: its tab comes forward with the match selected. A tab edited since the search
    /// shows the match's line instead, since the range may now hold other text. `focus` moves the keyboard to the editor.
    private func openResult(_ id: UUID, hit: SearchHit, revision: Int, focus: Bool) {
        guard let document = manager.tabs.document(id) else {
            resultsWindow?.message("That tab was closed")
            NSSound.beep()
            return
        }
        guard window?.attachedSheet == nil, !manager.quitting else { NSSound.beep(); return }
        manager.activate(id)
        let target = activeEditor
        guard let editor = document.editor, target.displayedDocument === document else { return }
        if document.revision == revision {
            editor.select(hit.range)
        } else {
            editor.go(toLine: hit.line)
            resultsWindow?.message("“\(document.title)” changed after the search, so its line \(hit.line) is shown")
        }
        if focus {
            target.window?.makeKeyAndOrderFront(nil)
            target.window?.makeFirstResponder(editor.textView)
        }
    }

    /// Replace All in Open Tabs: Replace All in every text tab, after one confirmation. Each tab takes it as one step
    /// it can undo. A large file in Large File Mode, a tab being saved and a tab edited during the replacement are
    /// left as they are and named afterwards.
    func replaceInOpenTabs() {
        guard let window, canReplaceInOpenTabs else { return }
        guard let query = searchWindow?.query, !query.pattern.isEmpty, searchWindow?.window?.isVisible == true else {
            showSearch()
            return
        }
        // The tabs the confirmation counts are the tabs it replaces in. Taken after it, they included a file opened
        // while it waited, so a confirmation for one tab changed two.
        let tabs = manager.tabs.documents.filter(\.isText).map { (id: $0.id, title: $0.title) }
        let alert = NSAlert()
        alert.messageText = "Replace in All Open Tabs?"
        alert.informativeText = "Every match of “\(query.pattern)” in \(tabs.count == 1 ? "1 open tab" : "\(tabs.count) open tabs") "
            + "will be replaced with “\(query.replacement)”. Edit ▸ Undo takes it back in each tab."
        alert.addButton(withTitle: "Replace All")
        alert.addButton(withTitle: "Cancel")
        openTabsReplacement = Task { [weak self] in
            let confirmed = await self?.confirmReplacement(alert, in: window) == true
            guard let self else { return }
            defer {
                openTabsReplacement = nil
                updateStatus()
            }
            guard confirmed, !Task.isCancelled else { return }
            await replaceAll(query, inTabs: tabs)
        }
        updateStatus()
    }

    private func confirmReplacement(_ alert: NSAlert, in window: NSWindow) async -> Bool {
#if DEBUG
        if let confirmsReplacementForTest { return confirmsReplacementForTest }
#endif
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    private func replaceAll(_ query: SearchQuery, inTabs confirmed: [(id: UUID, title: String)]) async {
        var replaced = 0
        var tabs = 0
        var skipped: [String] = []
        for (id, title) in confirmed {
            guard let document = manager.tabs.document(id), document.isText else {
                skipped.append("“\(title)” (closed)")
                continue
            }
            if document.simplified { skipped.append("“\(document.title)” (Large File Mode)"); continue }
            if document.busy { skipped.append("“\(document.title)” (being saved)"); continue }
            if document.editor?.isComposing == true || document.editor?.isEditable == false {
                skipped.append("“\(document.title)” (not editable now)")
                continue
            }
            let revision = document.revision
            let result: SearchResult
            do {
                result = try await searchEngine.run(query, in: document.text, selection: NSRange(location: 0, length: 0), action: .replaceAll)
            } catch let error as SearchError {
                skipped.append("“\(document.title)” (\(error.localizedDescription))")
                continue
            } catch is CancellationError {
                return
            } catch {
                searchWindow?.message(error.localizedDescription)
                return
            }
            guard case .replacement(let edit, let count) = result else { continue }
            guard manager.tabs.document(id) === document, document.revision == revision, !document.busy, !manager.quitting else {
                skipped.append("“\(document.title)” (changed during the replacement)")
                continue
            }
            guard apply([edit], to: document, name: "Replace All") else {
                skipped.append("“\(document.title)” (not editable now)")
                continue
            }
            replaced += count
            tabs += 1
        }
        var message = replaced == 0 ? "No matches in open tabs"
            : "\(replaced == 1 ? "1 replaced" : "\(replaced.formatted()) replaced") in \(tabs == 1 ? "1 tab" : "\(tabs) tabs")"
        if !skipped.isEmpty { message += ". Skipped: " + skipped.joined(separator: ", ") }
        searchWindow?.message(message)
    }

    /// Replace All and reviewed changes share the same Undo path. A hidden tab may need
    /// an editor connected here so it records the edit and keeps its caret and scroll position.
    func apply(_ edits: [TextEdit], to document: DocumentModel, name: String) -> Bool {
        let editor: EditorAdapter
        var restored: EditorPosition?
        if let existing = document.editor {
            editor = existing
        } else {
            guard let group = manager.tabs.group(containing: document.id) else { return false }
            let position = document.position
            editor = document.editor(using: preferences.value)
            editor.select(position.range, reveal: false)
            connect(editor, to: document, group: group)
            restored = position
        }
        guard editor.apply(edits, name: name) else { return false }
        if let restored {
            let selection = editor.selection
            document.position = EditorPosition(location: selection.location, length: selection.length,
                                               scrollX: restored.scrollX, scrollY: restored.scrollY)
        }
        return true
    }

    /// Find in Selection: limits Find and Replace All to the text selected when the option is turned on.
    private func setSearchScope(_ on: Bool) {
        guard let editor = displayedEditor else { searchWindow?.setInSelection(false); return }
        if on, editor.selection.length == 0 {
            searchWindow?.setInSelection(false)
            searchWindow?.message("Select the text to search in first")
            return
        }
        editor.searchScope = on ? editor.selection : nil
        search(.preview)
    }

    private func clearSearchScope() {
        for pane in panes.values { pane.document?.editor?.searchScope = nil }
        searchWindow?.setInSelection(false)
    }

    func goToLine() {
        guard let window, window.attachedSheet == nil, let editor = displayedEditor else { return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 155, height: 24))
        field.placeholderString = "1–\(editor.lineIndex.starts.count)"
        let prompt = NSAlert()
        prompt.messageText = "Go to Line"
        prompt.accessoryView = field
        prompt.addButton(withTitle: "Go")
        prompt.addButton(withTitle: "Cancel")
        prompt.window.initialFirstResponder = field
        Task {
            if await prompt.beginSheetModal(for: window) == .alertFirstButtonReturn,
               let line = Int(field.stringValue.trimmingCharacters(in: .whitespaces)), line > 0 {
                editor.go(toLine: line)
                window.makeFirstResponder(editor.textView)
            }
        }
    }

    func showSearch() {
        guard let editor = displayedEditor, let window else { return }
        let seed: String?
        if searchWindow?.window?.isKeyWindow != true, editor.selection.length > 0, editor.selection.length < 200 {
            let selected = editor.selectedText()
            seed = selected.contains("\n") ? nil : selected
        } else {
            seed = nil
        }
        let controller = searchController()
        updateStatus()
        controller.present(over: window, seed: seed)
        search(.preview)
    }

    func closeFindWindowIfKey() -> Bool { searchWindow?.closeIfKey() == true || resultsWindow?.closeIfKey() == true }

    /// Search Results, once Find All in Open Tabs has shown it.
    var searchResults: SearchResultsWindowController? { resultsWindow }

    var canPrint: Bool { displayedDocument.map { $0.isText || $0.image != nil } == true && window?.attachedSheet == nil }

    /// File ▸ Print: the tab shown in the active group, as `Printing` lays it out, with the print panel as a sheet.
    /// A text that takes longer than `Printing.promptLayoutTime` to lay out goes on behind `preparePrinting`'s sheet,
    /// and a text with a line over `Printing.longestLine`, or `Printing.longestComplexLine` for a line with more than
    /// plain text, is not printed.
    func printDisplayed() {
        guard let window, canPrint, let document = displayedDocument,
              let job = Printing.job(for: document, preferences: preferences.value) else { return }
        switch job {
        case .ready(let operation):
            run(operation, in: window)
        case .lineTooLong(let title, let characters, let limit):
            let alert = NSAlert()
            alert.messageText = "“\(title)” Can’t Be Printed"
            let line = limit == Printing.longestLine
                ? "Its longest line has \(characters.formatted()) characters. Napu prints lines of up to "
                : "It has a line of \(characters.formatted()) characters with text that takes longer to lay out than "
                    + "Latin, Greek or Cyrillic in the Settings font, such as Arabic, Hebrew, Thai, Chinese, emoji or "
                    + "combining marks. Napu prints such lines of up to "
            alert.informativeText = line + "\(limit.formatted()) characters: laying out a longer one holds the window "
                + "for seconds, and printing could not be cancelled meanwhile. Break the line into shorter ones, for "
                + "example by formatting the file, and print again."
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: window, completionHandler: nil)
        case .text(let text):
            if Printing.layOut(text.view, for: Printing.promptLayoutTime) {
                run(text.operation(), in: window)
            } else {
                preparePrinting(text, in: window)
            }
        }
    }

    /// Goes on laying out a text that `printDisplayed` could not lay out within `Printing.promptLayoutTime`, in steps
    /// behind a sheet with its size, the fewest pages it takes, a progress bar and Cancel. The print panel follows
    /// when it is done. Without it, ⌘P on a 20 MB file held the window for 9.5 s before anything showed, on 100 MB for
    /// 38 s and 2.7 GB, and on a 583 KB file of Arabic for 6 s, with no way to stop.
    private func preparePrinting(_ text: Printing.TextJob, in window: NSWindow) {
        let sheet = NSAlert()
        sheet.messageText = "Preparing “\(text.title)” for Printing"
        let size = ByteCountFormatter.string(fromByteCount: Int64(text.bytes), countStyle: .file)
        let pages = text.minimumPages > 1 ? " and takes at least \(text.minimumPages.formatted()) pages" : ""
        sheet.informativeText = "The text is \(size)\(pages). Laying it out takes a while; Cancel stops it."
        sheet.addButton(withTitle: "Cancel")
        let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 300, height: 20))
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.setAccessibilityIdentifier("printPreparationProgress")
        sheet.accessoryView = bar
        let task = Task { [weak window] in
            do {
                try await Printing.layOut(text.view) { bar.doubleValue = $0 }
            } catch {
                // Cancel has closed the sheet. A window that closed, as when its last tab closes, still holds it and
                // would show it, stopped, when it opens again.
                if let window, window.attachedSheet === sheet.window { window.endSheet(sheet.window, returnCode: .cancel) }
                return
            }
            if let window { window.endSheet(sheet.window, returnCode: .OK) }
        }
        printPreparation = task
        sheet.beginSheetModal(for: window) { [weak self, weak window] response in
            self?.printPreparation = nil
            guard response == .OK else {
                task.cancel()
                return
            }
            if let self, let window { run(text.operation(), in: window) }
        }
    }

    private func run(_ operation: NSPrintOperation, in window: NSWindow) {
#if DEBUG
        if let printsForTest {
            printsForTest(operation)
            return
        }
#endif
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    private func searchDismissed() {
        cancelSearch()
        searchText = nil
        clearSearchScope()
        guard let window, window.isVisible else { return }
        window.makeKeyAndOrderFront(nil)
        if let displayedGroupID { window.makeFirstResponder(panes[displayedGroupID]?.responder) }
    }

    private func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchSession.reset()
        searchWindow?.message()
        if searchWindow?.window?.isVisible != true { searchText = nil }
    }

    func search(_ action: SearchAction) {
        guard let document = displayedDocument, let editor = displayedEditor else { return }
        if action == .replace || action == .replaceAll {
            guard editor.isEditable, !document.busy, !manager.quitting, window?.attachedSheet == nil else { return }
            if editor.isComposing {
                searchTask?.cancel()
                searchWindow?.message("Finish composing text before replacing it")
                return
            }
        }
        if action == .replaceAll && document.simplified { return }
        searchTask?.cancel()
        guard let query = searchWindow?.query, !query.pattern.isEmpty else {
            if action != .preview { showSearch() }
            return
        }
        let revision = document.revision
        let selection = editor.selection
        let start = searchSession.start(query, action: action, document: document.id, revision: revision, selection: selection)
        let scope = editor.searchScope
        searchTask = Task { [weak self, weak document, weak editor] in
            do {
                if action == .preview { try await Task.sleep(for: .milliseconds(150)) }
                guard let self, let document, let editor, document.revision == revision else { return }
                if searchText?.document != document.id || searchText?.revision != revision {
                    searchText = (document.id, revision, document.text)
                }
                let result = try await searchEngine.run(query, in: searchText?.text ?? document.text, selection: selection, action: action,
                                                        current: start.current, skipEmptyAt: start.skipEmptyAt, scope: scope)
#if DEBUG
                afterSearchRunForTest?()
#endif
                guard !Task.isCancelled, displayedDocument === document, displayedEditor === editor,
                      document.revision == revision else { return }
                // Find and Replace use the captured selection. If the user moves it while the worker runs,
                // applying this result would jump the caret back or edit a match they are no longer on.
                guard action == .replaceAll || editor.selection == selection else { return }
                switch result {
                case .match(let range):
                    editor.select(range)
                    searchSession.found(range, revision: document.revision)
                    searchWindow?.message()
                case .replacement(let edit, let count):
                    guard !document.busy, !manager.quitting, window?.attachedSheet == nil else { return }
                    // The edit clears old search results. Carry the current match through this particular edit.
                    var session = searchSession
                    guard editor.replace(edit.range, with: edit.replacement, name: action == .replaceAll ? "Replace All" : "Replace") else {
                        searchWindow?.message("The replacement could not be applied")
                        return
                    }
                    session.replaced(edit, revision: document.revision)
                    searchSession = session
                    searchWindow?.message(count == 1 ? "1 replaced" : "\(count) replaced")
                case .missing:
                    searchWindow?.message("No matches")
                    // ⌘G with the panel hidden has no other way to say it found nothing.
                    if searchWindow?.window?.isVisible != true { NSSound.beep() }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.searchWindow?.message(error.localizedDescription)
                if self?.searchWindow?.window?.isVisible != true { NSSound.beep() }
            }
        }
    }

    @objc func showLanguages() {
        guard let document = displayedDocument, document.isText else { return }
        let menu = NSMenu()
        let automatic = NSMenuItem(title: "Automatic (\(document.detectedLanguage.title))", action: #selector(selectLanguage(_:)), keyEquivalent: "")
        automatic.target = self
        automatic.state = document.manualLanguage == nil ? .on : .off
        menu.addItem(automatic)
        menu.addItem(.separator())
        for option in Language.allCases {
            let item = NSMenuItem(title: option.title, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = option.rawValue
            item.state = document.manualLanguage == option ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let toggle = NSMenuItem(title: "Syntax Highlighting", action: #selector(toggleHighlighting), keyEquivalent: "")
        toggle.target = self
        toggle.state = document.highlighting ? .on : .off
        menu.addItem(toggle)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: language.bounds.maxY), in: language)
    }

    private static func title(_ format: FileFormat) -> String {
        format.hasBOM && format.encoding == .utf8 ? "UTF-8 BOM" : format.encoding.rawValue
    }

    private static let encodingChoices: [(String, FileFormat)] = [
        ("UTF-8", FileFormat(encoding: .utf8, hasBOM: false)),
        ("UTF-8 with BOM", FileFormat(encoding: .utf8, hasBOM: true)),
        ("UTF-16 Little Endian", FileFormat(encoding: .utf16LE, hasBOM: true)),
        ("UTF-16 Big Endian", FileFormat(encoding: .utf16BE, hasBOM: true)),
        ("Cyrillic (Windows-1251)", FileFormat(encoding: .windows1251, hasBOM: false)),
    ]

    @objc func showEncodings() {
        guard let document = displayedDocument, document.isText else { return }
        let menu = NSMenu()
        menu.addItem(withTitle: "Save With Encoding", action: nil, keyEquivalent: "").isEnabled = false
        for (title, choice) in Self.encodingChoices {
            let item = NSMenuItem(title: title, action: #selector(selectEncoding(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = Self.encodingChoices.firstIndex { $0.0 == title }
            let current = document.format
            item.state = current.encoding == choice.encoding && (current.hasBOM == choice.hasBOM || current.encoding.usesCodeUnits) ? .on : .off
            item.isEnabled = !document.busy
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let reopen = NSMenuItem(title: "Reopen with Encoding…", action: #selector(reopenWithEncoding), keyEquivalent: "")
        reopen.target = self
        reopen.isEnabled = document.url != nil && !document.busy
        menu.addItem(reopen)
        menu.autoenablesItems = false
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: encoding.bounds.maxY), in: encoding)
    }

    @objc func showLineEndings() {
        guard let document = displayedDocument, document.isText else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: "Save With Line Endings", action: nil, keyEquivalent: "").isEnabled = false
        for (title, ending) in [("macOS and Linux (LF)", LineEnding.lf), ("Windows (CRLF)", .crlf), ("Classic Mac OS (CR)", .cr)] {
            let item = NSMenuItem(title: title, action: #selector(selectLineEnding(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ending.rawValue
            item.state = document.format.lineEnding == ending ? .on : .off
            item.isEnabled = !document.busy
            menu.addItem(item)
        }
        if document.format.lineEnding == .mixed {
            menu.addItem(.separator())
            let mixed = menu.addItem(withTitle: "Mixed (choose one to save)", action: nil, keyEquivalent: "")
            mixed.state = .on
            mixed.isEnabled = false
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: lineEnding.bounds.maxY), in: lineEnding)
    }

    /// What Tab and Indent insert in `document`: its own indentation, or the Settings default.
    private func effectiveIndentation(of document: DocumentModel) -> Indentation {
        document.indentation ?? (preferences.value.usesSpaces ? .spaces(preferences.value.tabWidth) : .tabs)
    }

    @objc func showIndentation() {
        guard let menu = indentationMenu() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: indentationButton.bounds.maxY), in: indentationButton)
    }

    /// Indentation choices for the displayed tab. They last while the tab is open; reopening reads the file again.
    func indentationMenu() -> NSMenu? {
        guard let document = displayedDocument, document.isText else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let current = effectiveIndentation(of: document)
        let choices: [(String, Indentation)] = [("Indent Using Tabs", .tabs)]
            + Indentation.spaceWidths.map { ("Indent Using \($0) Spaces", .spaces($0)) }
        for (title, choice) in choices {
            let item = NSMenuItem(title: title, action: #selector(selectIndentation(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice == .tabs ? "tabs" : "\(Indentation.spaceWidths.first { .spaces($0) == choice } ?? 4)"
            item.state = current == choice ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let detect = NSMenuItem(title: "Detect from Text", action: #selector(selectIndentation(_:)), keyEquivalent: "")
        detect.target = self
        detect.representedObject = "detect"
        menu.addItem(detect)
        return menu
    }

    @objc private func selectIndentation(_ sender: NSMenuItem) {
        guard let document = displayedDocument, let choice = sender.representedObject as? String else { return }
        switch choice {
        case "tabs": document.indentation = .tabs
        case "detect": document.indentation = Indentation.detect(in: document.text)
        default: document.indentation = Int(choice).map(Indentation.spaces)
        }
        updateStatus()
    }

    @objc private func selectEncoding(_ sender: NSMenuItem) {
        guard let document = displayedDocument, let index = sender.representedObject as? Int else { return }
        var format = document.format
        let choice = Self.encodingChoices[index].1
        // A UTF-16 file without a BOM stays without one when its own encoding is chosen again.
        guard !(choice.encoding == format.encoding && format.encoding.usesCodeUnits) else { return }
        format.encoding = choice.encoding
        format.hasBOM = choice.hasBOM
        manager.changeFormat(of: document, to: format)
    }

    @objc private func selectLineEnding(_ sender: NSMenuItem) {
        guard let document = displayedDocument, let ending = (sender.representedObject as? String).flatMap(LineEnding.init) else { return }
        var format = document.format
        format.lineEnding = ending
        manager.changeFormat(of: document, to: format)
    }

    @objc private func reopenWithEncoding() { manager.reopenActive() }
    @objc private func toggleMarkdownPreview() { manager.toggleMarkdownPreview() }

    @objc private func selectLanguage(_ sender: NSMenuItem) { manager.changeLanguage((sender.representedObject as? String).flatMap(Language.init)) }
    @objc private func toggleHighlighting() { manager.toggleHighlighting() }
    @objc private func reloadFile() { manager.reloadActive() }
    @objc private func zoomImageOut() { displayedImageViewer?.zoom(by: 1 / Self.imageZoomStep) }
    @objc private func zoomImageIn() { displayedImageViewer?.zoom(by: Self.imageZoomStep) }
    @objc private func centerImage() { displayedImageViewer?.centerImage() }
    @objc private func fitImage() { displayedImageViewer?.fitImage() }
    @objc private func actualImageSize() { displayedImageViewer?.actualSize() }
}
