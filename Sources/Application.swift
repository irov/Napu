import AppKit

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let preferences = PreferencesStore()
    private var primaryEditor: EditorWindowController?
    private var agents: AgentAPI?
    // Menu actions follow the key editor, including after a tab has been torn into another window.
    private var editor: EditorWindowController? { primaryEditor?.activeEditor }
    private var manager: DocumentManager?
    private var settings: PreferencesWindow?
    private var initialURLs: [URL] = []
    private let recentFiles = RecentFilesMenu()
    #if !NAPU_APP_STORE
    private var updates: Updates?
    #endif
    private var help: HelpWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.raiseOpenFileLimit()
        let environment = ProcessInfo.processInfo.environment
        if environment["N_TEST_RUN"] == "1" { return }
        #if DEBUG
        let profile = "N Debug"
        #else
        let profile = "N"
        #endif
        let standardDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(profile, isDirectory: true)
        let directory = environment["N_SESSION_DIRECTORY"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? standardDirectory
        #if NAPU_APP_STORE
        let sandbox = SandboxFiles()
        #else
        let sandbox: SandboxFiles? = nil
        #endif
        let manager = DocumentManager(session: SessionStore(directory: directory), sandbox: sandbox)
        manager.notesRecentFile = { NSDocumentController.shared.noteNewRecentDocumentURL($0) }
        self.manager = manager
        let editor = EditorWindowController(manager: manager, preferences: preferences)
        primaryEditor = editor
        agents = AgentAPI(manager: manager, editor: editor)
        recentFiles.open = { [weak self] url in self?.openURLs([url]) }
        #if !NAPU_APP_STORE
        updates = Updates()
        #endif
        NSApp.mainMenu = makeMenu()
        manager.start()
        editor.showEditor()
        manager.open(initialURLs)
        initialURLs.removeAll()
        #if N_PERFORMANCE_PROBE
        PerformanceProbe.launch(environment: environment, window: editor.window, manager: manager, preferences: preferences)
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) {
        agents?.stop()
        manager?.releaseWaits()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if manager == nil { initialURLs.append(contentsOf: urls) } else { openURLs(urls) }
    }

    /// Each text tab watches its file and its folder. Apps start with a limit of 256 open files, which about a hundred
    /// tabs would reach; after that, opening and saving fail. Raise it to the system's per-process maximum.
    static func raiseOpenFileLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let wanted = min(rlim_t(10_240), limit.rlim_max)
        guard limit.rlim_cur < wanted else { return }
        limit.rlim_cur = wanted
        setrlimit(RLIMIT_NOFILE, &limit)
    }

    private func openURLs(_ urls: [URL]) {
        manager?.open(urls)
        editor?.showEditor()
    }

    /// The Dock lists recent files above these items on its own, from the list `notesRecentFile` maintains.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        for (title, action) in [("New Tab", #selector(newTabFromDock)), ("Open…", #selector(openFromDock))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        return menu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        editor?.showEditor()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let manager else { return .terminateNow }
        // A second ⌘Q while the first one still asks about tabs: the first one answers, and must not be canceled here.
        if manager.quitting { return .terminateCancel }
        if let reason = manager.quitBlocker {
            editor?.showEditor()
            let alert = NSAlert()
            alert.messageText = "Napu Can’t Quit Yet"
            alert.informativeText = reason
            alert.runModal()
            return .terminateCancel
        }
        manager.requestQuit { approved in sender.reply(toApplicationShouldTerminate: approved) }
        return .terminateLater
    }

    /// The main menu. Tests build it to check the commands and their keys.
    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        func command(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command], responder: Bool = false) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = responder ? nil : self
            return item
        }
        func add(_ name: String, _ items: [NSMenuItem]) -> NSMenu {
            let root = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: name)
            items.forEach { submenu.addItem($0) }
            root.submenu = submenu
            menu.addItem(root)
            return submenu
        }
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Napu"
        let about = command("About \(appName)", #selector(showAbout))
        #if NAPU_APP_STORE
        let appItems = [about]
        let terminalTool = command("Command Line Tool…", #selector(installCommandLineTool))
        #else
        var appItems = [about]
        let terminalTool = command("Install Command Line Tool…", #selector(installCommandLineTool))
        // Hidden until a release names its update feed; see `Updates`.
        if updates?.isAvailable == true { appItems.append(command("Check for Updates…", #selector(checkForUpdates))) }
        #endif
        _ = add(appName, appItems + [.separator(), command("Settings…", #selector(showSettings), ","),
                          terminalTool, .separator(),
                          command("Hide \(appName)", #selector(NSApplication.hide(_:)), "h", responder: true),
                          command("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], responder: true),
                          command("Show All", #selector(NSApplication.unhideAllApplications(_:)), responder: true), .separator(),
                          command("Quit \(appName)", #selector(NSApplication.terminate(_:)), "q", responder: true)])
        let openRecent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        openRecent.submenu = recentFiles.menu
        _ = add("File", [command("New Tab", #selector(newTab), "n"), command("Open…", #selector(openFile), "o"), openRecent,
                         command("Reopen Closed Tab", #selector(reopenClosedTab), "t", [.command, .shift]), .separator(),
                         command("Save", #selector(saveFile), "s"), command("Save As…", #selector(saveAs), "s", [.command, .shift]),
                         command("Save All", #selector(saveAll), "s", [.command, .option]),
                         command("Reload from Disk…", #selector(reloadFile)), command("Reopen with Encoding…", #selector(reopenEncoding)), .separator(),
                         command("Show in Finder", #selector(showInFinder)), command("Copy Path", #selector(copyPath), "c", [.command, .option]),
                         .separator(), command("Page Setup…", #selector(pageSetup), "p", [.command, .shift]),
                         command("Print…", #selector(printDocument), "p"),
                         .separator(), command("Close Tab", #selector(closeTab), "w")])
        _ = add("Edit", [command("Undo", Selector(("undo:")), "z", responder: true), command("Redo", Selector(("redo:")), "z", [.command, .shift], responder: true), .separator(),
                         command("Cut", #selector(NSText.cut(_:)), "x", responder: true), command("Copy", #selector(NSText.copy(_:)), "c", responder: true),
                         command("Paste", #selector(NSText.paste(_:)), "v", responder: true), command("Select All", #selector(NSText.selectAll(_:)), "a", responder: true), .separator(),
                         command("Indent Lines", #selector(indent)), command("Outdent Lines", #selector(outdent)),
                         command("Duplicate Lines", #selector(duplicate), "d", [.command, .shift]),
                         command("Move Lines Up", #selector(moveUp), String(UnicodeScalar(NSUpArrowFunctionKey)!), [.command, .option]),
                         command("Move Lines Down", #selector(moveDown), String(UnicodeScalar(NSDownArrowFunctionKey)!), [.command, .option]),
                         command("Toggle Comment", #selector(toggleComment), "/")])
        _ = add("Find", [command("Find and Replace…", #selector(showFind), "f"), command("Find Next", #selector(findNext), "g"),
                         command("Find Previous", #selector(findPrevious), "g", [.command, .shift]),
                         command("Use Selection for Find", #selector(useSelectionForFind), "e"), .separator(),
                         command("Find All in Open Tabs", #selector(findInOpenTabs), "f", [.command, .shift]),
                         command("Replace All in Open Tabs…", #selector(replaceInOpenTabs))])
        // ⌘= also zooms in, like Safari, because ⌘+ needs Shift on most keyboards.
        let zoomInAlternative = command("Zoom In", #selector(zoomIn), "=")
        zoomInAlternative.isHidden = true
        zoomInAlternative.allowsKeyEquivalentWhenHidden = true
        _ = add("View", [command("Go to Line…", #selector(goToLine), "l"), command("Go to Symbol…", #selector(goToSymbol), "o", [.command, .shift]),
                         command("Language…", #selector(chooseLanguage)), command("Syntax Highlighting", #selector(highlighting)), .separator(),
                         command("Zoom In", #selector(zoomIn), "+"), zoomInAlternative, command("Zoom Out", #selector(zoomOut), "-"),
                         command("Actual Size", #selector(actualSize), "0"), .separator(),
                         command("Wrap Long Lines", #selector(wrap)), command("Show Invisible Characters", #selector(invisibles)),
                         command("Markdown Preview", #selector(markdownPreview), "p", [.command, .option]), .separator(),
                         command("Split Right", #selector(splitRight)), command("Split Down", #selector(splitDown))])
        if let agents { agents.install(in: add("Agent", [])) }
        let next = command("Select Next Tab", #selector(nextTab), "\t", [.control])
        let previous = command("Select Previous Tab", #selector(previousTab), "\t", [.control, .shift])
        let nextAlternative = command(next.title, #selector(nextTab), "]", [.command, .shift])
        let previousAlternative = command(previous.title, #selector(previousTab), "[", [.command, .shift])
        for item in [nextAlternative, previousAlternative] { item.isHidden = true; item.allowsKeyEquivalentWhenHidden = true }
        NSApp.windowsMenu = add("Window", [command("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", responder: true),
                                          command("Zoom", #selector(NSWindow.performZoom(_:)), responder: true), .separator(),
                                          next, previous, nextAlternative, previousAlternative, .separator(),
                                          command("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), responder: true)])
        // A Help menu also gives the app the system's search field for menu commands.
        NSApp.helpMenu = add("Help", [command("Napu Help", #selector(showHelp), "?"), .separator(),
                                      command("Report a Problem…", #selector(reportProblem))])
        return menu
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let document = manager?.tabs.active
        switch item.action {
        case #selector(showSettings), #selector(installCommandLineTool), #selector(showAbout), #selector(showHelp),
             #selector(reportProblem):
            return true
        #if !NAPU_APP_STORE
        case #selector(checkForUpdates):
            return updates?.canCheck == true
        #endif
        case #selector(newTab), #selector(openFile), #selector(newTabFromDock), #selector(openFromDock):
            // These bring the editor window back, but not past a dialog it is showing.
            return editor?.window?.attachedSheet == nil
        case #selector(closeTab):
            // ⌘W closes whichever window is in front: a panel, Settings or About, or else the editor's tab.
            if let key = NSApp.keyWindow, key !== editor?.window { return true }
            return editor?.acceptsCommands == true
        default:
            break
        }
        // Every other command acts on the editor window, so it waits while that window is closed or shows a dialog.
        guard editor?.acceptsCommands == true, !(NSApp.keyWindow?.windowController is AgentReview) else { return false }
        switch item.action {
        case #selector(saveFile), #selector(saveAs):
            return document?.isText == true && document?.busy == false
        case #selector(saveAll):
            return manager?.canSaveAll == true
        case #selector(reopenClosedTab):
            return manager?.canReopenClosedTab == true
        case #selector(printDocument):
            return editor?.canPrint == true
        case #selector(findInOpenTabs):
            return editor?.canSearchOpenTabs == true
        case #selector(replaceInOpenTabs):
            return editor?.canReplaceInOpenTabs == true
        case #selector(duplicate), #selector(indent), #selector(outdent), #selector(moveUp), #selector(moveDown):
            // Line commands wait while an input method composes text.
            return document?.isText == true && document?.busy == false && document?.editor?.isComposing != true
        case #selector(reloadFile):
            return document?.url != nil && document?.busy == false
        case #selector(reopenEncoding):
            return document?.isText == true && document?.url != nil && document?.busy == false
        case #selector(showFind), #selector(findNext), #selector(findPrevious), #selector(goToLine), #selector(chooseLanguage):
            return document?.isText == true
        case #selector(splitRight), #selector(splitDown):
            return manager?.canSplit == true
        case #selector(wrap):
            item.state = preferences.value.wraps || document?.wrapsLines == true ? .on : .off
            return document?.isText == true && document?.simplified == false && document?.wrapsLines == false
        case #selector(invisibles):
            item.state = preferences.value.showsInvisibles ? .on : .off
            return document?.isText == true && document?.simplified == false
        case #selector(highlighting):
            item.state = document?.highlighting == true ? .on : .off
            return document?.isText == true && document?.simplified == false
        case #selector(showInFinder):
            return document?.url != nil && document?.observedVersion != nil
        case #selector(copyPath):
            return document?.url != nil
        case #selector(toggleComment):
            return document?.busy == false && editor?.canToggleComment == true && document?.editor?.isComposing != true
        case #selector(useSelectionForFind):
            return editor?.canUseSelectionForFind == true
        case #selector(goToSymbol):
            return editor?.canGoToSymbol == true
        case #selector(zoomIn):
            return editor?.canZoom(1) == true
        case #selector(zoomOut):
            return editor?.canZoom(-1) == true
        case #selector(actualSize):
            return editor?.canZoom(0) == true
        case #selector(markdownPreview):
            item.state = document?.showsMarkdownPreview == true && document?.canPreviewMarkdown == true ? .on : .off
            return document?.canPreviewMarkdown == true
        default:
            return true
        }
    }

    @objc private func showSettings() {
        if settings == nil { settings = PreferencesWindow(store: preferences) }
        settings?.showWindow(nil)
    }
    @objc private func newTab() {
        manager?.new()
        editor?.showEditor()
    }
    @objc private func openFile() {
        editor?.showEditor()
        manager?.openPanel()
    }
    @objc private func newTabFromDock() {
        NSApp.activate()
        newTab()
    }
    @objc private func openFromDock() {
        NSApp.activate()
        openFile()
    }
    @objc private func showAbout() {
        // The standard panel reads the single copyright line from Info.plist.
        NSApp.orderFrontStandardAboutPanel(nil)
    }
    #if !NAPU_APP_STORE
    @objc private func checkForUpdates() { updates?.check() }
    #endif
    @objc private func showHelp() {
        if help == nil { help = HelpWindowController() }
        guard let help else { NSSound.beep(); return }
        help.showWindow(nil)
    }
    @objc private func reportProblem() { ProblemReport.present() }
    @objc private func reopenClosedTab() {
        editor?.showEditor()
        manager?.reopenClosedTab()
    }
    @objc private func saveAll() { manager?.saveAll() }
    @objc private func pageSetup() { NSApp.runPageLayout(nil) }
    @objc private func printDocument() { editor?.printDisplayed() }
    @objc private func findInOpenTabs() { editor?.findInOpenTabs() }
    @objc private func replaceInOpenTabs() { editor?.replaceInOpenTabs() }
    @objc private func saveFile() { manager?.saveActive() }
    @objc private func saveAs() { manager?.saveActive(choosesDestination: true) }
    @objc private func reloadFile() { manager?.reloadActive() }
    @objc private func reopenEncoding() { manager?.reopenActive() }
    @objc private func closeTab() {
        if editor?.closeFindWindowIfKey() == true || editor?.closeSymbolPickerIfKey() == true { return }
        if let key = NSApp.keyWindow, key !== editor?.window { key.performClose(nil) }
        else if editor?.acceptsCommands == true { editor?.closeActive() }
    }
    @objc private func nextTab() { manager?.step(1) }
    @objc private func previousTab() { manager?.step(-1) }
    @objc private func duplicate() { editor?.command(.duplicate) }
    @objc private func indent() { editor?.command(.indent) }
    @objc private func outdent() { editor?.command(.outdent) }
    @objc private func moveUp() { editor?.command(.moveUp) }
    @objc private func moveDown() { editor?.command(.moveDown) }
    @objc private func showFind() { editor?.showSearch() }
    @objc private func findNext() { editor?.search(.next) }
    @objc private func findPrevious() { editor?.search(.previous) }
    @objc private func splitRight() { manager?.splitGroup(.right) }
    @objc private func splitDown() { manager?.splitGroup(.below) }
    @objc private func goToLine() { editor?.goToLine() }
    @objc private func chooseLanguage() { editor?.showLanguages() }
    @objc private func highlighting() { manager?.toggleHighlighting() }
    @objc private func wrap() { preferences.value.wraps.toggle() }
    @objc private func showInFinder() {
        if let url = manager?.tabs.active?.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
    @objc private func copyPath() {
        if let url = manager?.tabs.active?.url { EditorWindowController.copyPath(url) }
    }
    @objc private func toggleComment() { editor?.toggleComment() }
    @objc private func useSelectionForFind() { editor?.useSelectionForFind() }
    @objc private func goToSymbol() { editor?.goToSymbol() }
    @objc private func zoomIn() { editor?.zoom(1) }
    @objc private func zoomOut() { editor?.zoom(-1) }
    @objc private func actualSize() { editor?.zoom(0) }
    @objc private func markdownPreview() { manager?.toggleMarkdownPreview() }

    /// Links `napu` into /usr/local/bin when that folder is writable, and otherwise shows the command to run.
    @objc private func installCommandLineTool() {
        let tool = Bundle.main.bundleURL.appendingPathComponent("Contents/SharedSupport/bin/napu")
        #if NAPU_APP_STORE
        let alert = NSAlert()
        alert.messageText = "Use napu in Terminal"
        alert.informativeText = "Run this command in Terminal to see how to open files and wait for their tabs to close."
        alert.addButton(withTitle: "Copy Command")
        alert.addButton(withTitle: "Close")
        if alert.runModal() == .alertFirstButtonReturn {
            let path = tool.path.replacingOccurrences(of: "'", with: "'\"'\"'")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("'\(path)' --help", forType: .string)
        }
        #else
        let link = URL(fileURLWithPath: "/usr/local/bin/napu")
        let alert = NSAlert()
        // A quarantined app runs from a random read-only copy; a link to it would break after the next launch.
        guard !tool.path.contains("/AppTranslocation/") else {
            alert.messageText = "Move Napu to Applications First"
            alert.informativeText = "Napu is running from a temporary copy that macOS made for a downloaded app. "
                + "Move Napu to the Applications folder, open it from there, and choose this command again."
            alert.runModal()
            return
        }
        let fs = FileManager.default
        let existingTarget = try? fs.destinationOfSymbolicLink(atPath: link.path)
        let ownLink = existingTarget?.hasSuffix("/Contents/SharedSupport/bin/napu") == true
        // Replace an older Napu link, never someone else's napu.
        if !ownLink, existingTarget != nil || fs.fileExists(atPath: link.path) {
            alert.messageText = "Another napu Is Installed"
            alert.informativeText = existingTarget.map { "/usr/local/bin/napu links to \($0)." } ?? "/usr/local/bin/napu is a file."
            alert.informativeText += " Napu left it unchanged. Remove it first to install Napu’s command line tool."
            alert.runModal()
            return
        }
        // A link to another copy of Napu is replaced only when the person agrees.
        if let existingTarget, ownLink, existingTarget != tool.path,
           !confirm("Replace the Link to Another Napu?", "/usr/local/bin/napu opens the copy of Napu at "
                    + "\(Self.appPath(ofTool: existingTarget)). Link it to this copy instead?", action: "Replace") {
            return
        }
        // A link into a build folder or a disk image breaks once that copy moves or goes away.
        let installed = ["/Applications/", fs.homeDirectoryForCurrentUser.path + "/Applications/"]
        if !installed.contains(where: { Bundle.main.bundleURL.path.hasPrefix($0) }),
           !confirm("Napu Is Not in Applications", "This copy runs from \(Bundle.main.bundleURL.deletingLastPathComponent().path). "
                    + "The napu command stops working if this copy is moved or deleted.", action: "Install Anyway") {
            return
        }
        do {
            guard fs.isWritableFile(atPath: link.deletingLastPathComponent().path) else { throw CocoaError(.fileWriteNoPermission) }
            if ownLink { try fs.removeItem(at: link) }
            try fs.createSymbolicLink(at: link, withDestinationURL: tool)
            alert.messageText = "Command Line Tool Installed"
            alert.informativeText = "Use “napu file.txt” to open files and “command | napu” to open output in Terminal."
            alert.runModal()
        } catch {
            let quoted = "'" + tool.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            // -f only replaces an older Napu link; anything else was ruled out above.
            let command = "sudo mkdir -p /usr/local/bin && sudo ln -s\(ownLink ? "f" : "") \(quoted) /usr/local/bin/napu"
            alert.messageText = "Install the Command Line Tool"
            alert.informativeText = "Run this command in Terminal. It asks for your password.\n\n\(command)\n\n"
                + "Then use “napu file.txt” to open files and “command | napu” to open output."
            alert.addButton(withTitle: "Copy Command")
            alert.addButton(withTitle: "Close")
            if alert.runModal() == .alertFirstButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
        }
        #endif
    }
    @objc private func invisibles() { preferences.value.showsInvisibles.toggle() }

    private func confirm(_ title: String, _ details: String, action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The app folder of a `…/Napu.app/Contents/SharedSupport/bin/napu` link target.
    static func appPath(ofTool target: String) -> String {
        target.hasSuffix("/Contents/SharedSupport/bin/napu") ? String(target.dropLast("/Contents/SharedSupport/bin/napu".count)) : target
    }
}

/// File ▸ Open Recent, rebuilt from the system list of recent documents each time it opens.
/// AppKit fills this menu automatically only for NSDocument apps whose menu comes from a nib.
@MainActor
final class RecentFilesMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu(title: "Open Recent")
    var open: ((URL) -> Void)?

    override init() {
        super.init()
        menu.delegate = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let urls = NSDocumentController.shared.recentDocumentURLs
        for (url, title) in zip(urls, Self.titles(for: urls)) {
            let item = NSMenuItem(title: title, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.toolTip = url.path
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            menu.addItem(item)
        }
        if !urls.isEmpty { menu.addItem(.separator()) }
        let clear = NSMenuItem(title: "Clear Menu", action: urls.isEmpty ? nil : #selector(clearMenu), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }

    /// Adds the folder name to files that share a name, such as “CMakeLists.txt — iOSApplication”.
    static func titles(for urls: [URL]) -> [String] {
        let counts = Dictionary(urls.map { ($0.lastPathComponent, 1) }, uniquingKeysWith: +)
        return urls.map { url in
            let name = url.lastPathComponent
            guard counts[name, default: 0] > 1 else { return name }
            return "\(name) — \(url.deletingLastPathComponent().lastPathComponent)"
        }
    }

    @objc private func openRecent(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { open?(url) }
    }

    @objc private func clearMenu() { NSDocumentController.shared.clearRecentDocuments(nil) }
}

@main
struct NapuApplication {
    @MainActor static func main() {
        // `napu` runs this executable as a command line tool, before anything of the app starts.
        let arguments = CommandLine.arguments
        if arguments.count > 1, arguments[1] == CommandLineTool.flag {
            exit(CommandLineTool.run(Array(arguments.dropFirst(2))))
        }
        let app = NSApplication.shared
        let delegate = ApplicationDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
