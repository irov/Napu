import AppKit

/// Only user actions grant existing tabs. Every grant has a fresh public ID, so a client
/// cannot keep using an old selection after access is revoked and later granted again.
@MainActor
final class AgentSharing {
    private struct Grant {
        weak var document: DocumentModel?
        let token = UUID().uuidString
        let selection: NSRange?
        var revision: Int
    }

    private var grants: [UUID: Grant] = [:]
    private let tabs: TabManager
    let diagnostics = AgentDiagnostics()

    init(tabs: TabManager) { self.tabs = tabs }

    func share(_ document: DocumentModel, selection: NSRange? = nil) {
        guard document.isText, tabs.document(document.id) === document else { return }
        if selection == nil, let grant = grants[document.id], grant.selection == nil, grant.document === document { return }
        diagnostics.clear(document.id)
        grants[document.id] = Grant(document: document, selection: selection, revision: document.revision)
    }

    func revoke(_ id: UUID) {
        grants[id] = nil
        diagnostics.clear(id)
    }

    func clear() {
        grants.removeAll()
        diagnostics.clearAll()
    }

    func indicator(for id: UUID) -> String? {
        guard let grant = grants[id] else { return nil }
        return grant.selection == nil ? "Tab shared with local agents" : "Selection shared with local agents"
    }

    /// Moving the caret keeps a selection grant fixed. Any text change invalidates it,
    /// even when the new text happens to have exactly the same length.
    func synchronize() -> Bool {
        var changed = false
        for (id, grant) in grants {
            guard let document = grant.document, tabs.document(id) === document, document.isText,
                  grant.selection == nil || document.revision == grant.revision else {
                revoke(id)
                changed = true
                continue
            }
            if document.revision != grant.revision {
                diagnostics.clear(id)
                grants[id]?.revision = document.revision
            }
        }
        return changed
    }

    func context(_ document: DocumentModel) -> AgentText? {
        guard let grant = grants[document.id], grant.document === document, tabs.document(document.id) === document,
              document.isText, grant.selection == nil || grant.revision == document.revision else { return nil }
        return AgentText(document, token: grant.token, selection: grant.selection)
    }

    func resolve(_ token: String?, revision: Int? = nil) throws -> AgentText {
        guard let token, let document = grants.values.first(where: { $0.token == token })?.document,
              let text = context(document) else { throw AgentError.unavailable }
        if let revision, revision != text.revision { throw AgentError.conflict }
        if document.editor?.isComposing == true { throw AgentError.busy }
        return text
    }
}

extension AgentAPI: NSMenuDelegate {
    func install(in menu: NSMenu) {
        menu.delegate = self
        menu.autoenablesItems = false
        mainMenu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let access = menu.addItem(withTitle: "Allow Local Access", action: #selector(toggleAccess), keyEquivalent: "")
        access.target = self
        access.state = enabled ? .on : .off
        if let id = manager.tabs.activeID, !(NSApp.keyWindow?.windowController is AgentReview) {
            menu.addItem(.separator())
            addSharingCommands(to: menu, id: id)
        }
        if enabled {
            menu.addItem(.separator())
            menu.addItem(withTitle: "Stop Sharing All Tabs", action: #selector(revokeAll), keyEquivalent: "").target = self
        }
    }

    func menu(for id: UUID) -> NSMenu? {
        guard manager.tabs.document(id)?.isText == true else { return nil }
        let menu = NSMenu(title: "Agent")
        menu.autoenablesItems = false
        addSharingCommands(to: menu, id: id)
        return menu
    }

    private func addSharingCommands(to menu: NSMenu, id: UUID) {
        guard let document = manager.tabs.document(id) else { return }
        func add(_ title: String, _ action: Selector, available: Bool = true) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.isEnabled = available
        }
        if document.isText {
            let selected = document.editor?.selection.length ?? 0
            add("Share Selection", #selector(shareSelection), available: selected > 0 && document.editor?.isComposing == false)
            add("Share Tab", #selector(shareTab))
        }
        add("Share Tab Group", #selector(shareGroup))
        if let indicator = indicator(for: id) {
            menu.addItem(.separator())
            add(indicator, #selector(revokeTab), available: false)
            add("Stop Sharing Tab", #selector(revokeTab))
        }
    }

    @objc private func toggleAccess() {
        if enabled { stop() } else { _ = confirmAccess() }
    }

    private func confirmAccess() -> Bool {
        if enabled { return true }
        let alert = NSAlert()
        alert.messageText = "Allow Local Agent Access Until Quit?"
        alert.informativeText = "Programs running as you can read shared text, arrange shared tabs, create drafts and request edits. "
            + "Agents may send shared text to their providers. You choose which tabs or selections to share and review proposed changes."
        alert.addButton(withTitle: "Allow Access")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        do {
            try start(at: AgentBridge.endpoint())
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }

    @objc private func shareSelection(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let document = manager.tabs.document(id),
              let editor = document.editor, !editor.isComposing, editor.selection.length > 0 else { return }
        let selection = editor.selection
        let revision = document.revision
        guard confirmAccess(), document.revision == revision else { return }
        sharing.share(document, selection: selection)
        controller.refreshAgentIndicators()
    }

    @objc private func shareTab(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let document = manager.tabs.document(id), confirmAccess() else { return }
        sharing.share(document)
        controller.refreshAgentIndicators()
    }

    @objc private func shareGroup(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let group = manager.tabs.group(containing: id) else { return }
        let documents = manager.tabs.documents(in: group)
        guard confirmAccess() else { return }
        for document in documents { sharing.share(document) }
        controller.refreshAgentIndicators()
    }

    @objc private func revokeTab(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        sharing.revoke(id)
        controller.refreshAgentIndicators()
    }

    @objc private func revokeAll() {
        sharing.clear()
        controller.refreshAgentIndicators()
    }
}
