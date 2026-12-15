import AppKit

/// One session serves both the CLI and MCP. All document and permission decisions stay
/// on the main actor in the running editor, including revalidation after background work.
@MainActor
final class AgentAPI: NSObject {
    let manager: DocumentManager
    let controller: EditorWindowController
    let sharing: AgentSharing
    weak var mainMenu: NSMenu?
    private var bridge: AgentBridge?
    private var session = UUID()
    private let searchEngine = TextSearch()
    private let requests = AgentRequests()
    var enabled: Bool { bridge != nil }

    init(manager: DocumentManager, editor: EditorWindowController) {
        self.manager = manager
        controller = editor
        sharing = AgentSharing(tabs: manager.tabs)
        super.init()
        editor.agents = self
    }

    func start(at path: String) throws {
        guard !enabled else { return }
        let epoch = UUID()
        bridge = try AgentBridge(path: path) { [weak self] name, args in
            guard let self, session == epoch else { return AgentError.disabled.result }
            return await call(name, args)
        }
        session = epoch
        mainMenu?.title = "Agent •"
    }

    func stop() {
        session = UUID()
        bridge = nil
        sharing.clear()
        requests.clear()
        controller.refreshAgentIndicators()
        mainMenu?.title = "Agent"
    }

    func synchronize() {
        if enabled, sharing.synchronize() { controller.refreshAgentIndicators() }
    }

    func indicator(for id: UUID) -> String? { sharing.indicator(for: id) }

    func call(_ name: String, _ arguments: AgentObject) async -> AgentObject {
        let epoch = session
        do {
            guard enabled else { throw AgentError.disabled }
            guard let command = AgentCommand(rawValue: name) else { throw AgentError("UNKNOWN_COMMAND", "Unknown Napu command.") }
            guard !manager.restoring, !manager.quitting else { throw AgentError.busy }
            try command.validate(arguments)
            synchronize()
            var result = try await execute(command, arguments)
            guard enabled, epoch == session else { throw AgentError.disabled }
            result["apiVersion"] = 1
            return result
        } catch let error as AgentError {
            return error.result
        } catch {
            return AgentError("COMMAND_FAILED", error.localizedDescription).result
        }
    }

    private func execute(_ command: AgentCommand, _ args: AgentObject) async throws -> AgentObject {
        let id = args["documentId"] as? String
        let expected = args["expectedRevision"] as? Int
        switch command {
        case .list:
            return ["tabs": manager.tabs.documents.compactMap(sharing.context).map(describe)]
        case .create, .requestEdit:
            guard let text = args["text"] as? String, text.utf8.count <= AgentReview.maximumBytes else { throw AgentError.tooLarge }
            let title = args["title"] as? String
            if let title, title.isEmpty || title.contains("/") || title.contains(":") || title == "." || title == ".."
                || title.rangeOfCharacter(from: .controlCharacters) != nil {
                throw AgentError("INVALID_ARGUMENT", "Use a short title without paths or control characters.")
            }
            try checkWindows()
            if command == .requestEdit { return try requests.prompt(title: title ?? "Draft", text: text) }
            let normalized = FileCodec.normalized(text)
            let index = LineIndex(normalized)
            let draft = DocumentModel(text: normalized, draftName: title, wrapsLines: index.longestLine > FileStore.wrapLineLength,
                                      index: index)
            manager.addAgentDraft(draft)
            sharing.share(draft)
            controller.refreshAgentIndicators()
            controller.showEditor()
            guard let context = sharing.context(draft) else { throw AgentError.unavailable }
            return describe(context)
        case .status, .cancel:
            return try requests.status(args["requestId"] as? String, cancel: command == .cancel)
        case .search:
            return try await search(args)
        case .selection, .read:
            let context = try sharing.resolve(id, revision: expected)
            return try context.read(args, selectionOnly: command == .selection)
        case .symbols:
            return try await symbols(try sharing.resolve(id, revision: expected), args)
        case .layout:
            return try arrange(try sharing.resolve(id), args)
        case .reveal:
            let context = try sharing.resolve(id, revision: expected)
            var range: NSRange?
            if let span = args["range"] as? AgentObject {
                guard args["line"] == nil else { throw AgentText.mixedRanges }
                range = try context.checked(span)
            } else if let line = args["line"] as? Int {
                range = try context.lines(from: line, through: line)
            }
            try reveal(context, range: range)
            NSApp.activate()
            return describe(context)
        case .propose:
            let context = try sharing.resolve(id, revision: expected)
            let edits = try context.edits(args["edits"] as? [AgentObject] ?? [])
            return try propose(context, edits)
        case .diagnostics:
            let context = try sharing.resolve(id, revision: expected)
            return try diagnose(context, args["items"] as? [AgentObject] ?? [])
        }
    }

    private func describe(_ context: AgentText) -> AgentObject {
        let document = context.document
        let tabs = manager.tabs
        var item = context.info
        item["title"] = context.title
        item["scope"] = context.selection == nil ? "tab" : "selection"
        item["active"] = tabs.activeID == document.id
        item["length"] = context.length
        item["language"] = document.language.rawValue
        if let group = tabs.group(containing: document.id) {
            item["groupId"] = group.uuidString
            item["windowId"] = tabs.window(containing: group)?.id.uuidString
            item["selected"] = tabs.group(group)?.selected == document.id
        }
        if context.selection == nil {
            item["dirty"] = document.dirty
            item["largeFile"] = document.simplified
        }
        return item
    }

    private func symbols(_ context: AgentText, _ args: AgentObject) async throws -> AgentObject {
        let language = context.document.language
        guard SymbolIndex.supports(language), context.selection != nil || !context.document.simplified else {
            throw AgentError("UNSUPPORTED", "Symbols are unavailable for this language or large file. Use napu_search.")
        }
        let text = try context.snapshot(maximum: 4 * 1_048_576)
        let symbols = try await Task.detached(priority: .userInitiated) {
            try SymbolIndex.symbols(in: text, language: language)
        }.value
        _ = try sharing.resolve(context.token, revision: context.revision)
        let offset = args["offset"] as? Int ?? 0
        let limit = args["limit"] as? Int ?? 100
        let page = symbols.dropFirst(offset).prefix(limit)
        var result = context.info
        result["symbols"] = page.map { symbol -> AgentObject in
            ["name": String(symbol.name.prefix(256)), "kind": String(describing: symbol.kind),
             "range": symbol.range.agentRange, "line": symbol.line, "depth": symbol.depth]
        }
        if offset + page.count < symbols.count { result["nextOffset"] = offset + page.count }
        return result
    }

    private func search(_ args: AgentObject) async throws -> AgentObject {
        guard let pattern = args["pattern"] as? String, !pattern.isEmpty else { throw AgentError("INVALID_ARGUMENT", "Empty pattern.") }
        let query = SearchQuery(pattern: pattern, caseSensitive: args["caseSensitive"] as? Bool ?? false,
                                wholeWord: args["wholeWord"] as? Bool ?? false, regex: args["regex"] as? Bool ?? false)
        let contexts: [AgentText]
        if let token = args["documentId"] as? String { contexts = [try sharing.resolve(token)] }
        else { contexts = manager.tabs.documents.compactMap(sharing.context) }
        let limit = args["limit"] as? Int ?? 50
        var matches: [AgentObject] = []
        var truncated = false
        var skipped: [String] = []
        var visited: [AgentText] = []
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        for context in contexts {
            guard matches.count < limit, ContinuousClock.now < deadline else { truncated = true; break }
            _ = try sharing.resolve(context.token, revision: context.revision)
            visited.append(context)
            guard context.length <= 16 * 1_048_576 else { skipped.append(context.token); continue }
            let text = try context.snapshot(maximum: 64 * 1_048_576)
            let result = try await searchEngine.findAll(query, in: text, limit: limit - matches.count)
            for hit in result.hits {
                var item = context.info
                item["line"] = hit.line
                item["range"] = hit.range.agentRange
                item["excerpt"] = hit.excerpt
                matches.append(item)
            }
            if result.truncated { truncated = true; break }
        }
        // Even a skipped tab has an ID in the reply and may have been unshared during a later search.
        for context in visited { _ = try sharing.resolve(context.token, revision: context.revision) }
        return ["matches": matches, "truncated": truncated, "skippedLargeDocuments": skipped]
    }

    private func checkWindows() throws {
        guard NSApp.modalWindow == nil, controller.editors.allSatisfy(\.allowsAgentChanges) else {
            throw AgentError.busy
        }
    }

    private func reveal(_ context: AgentText, range: NSRange?) throws {
        try checkWindows()
        manager.activate(context.document.id)
        controller.showEditor()
        if let range { context.document.editor?.select(context.absolute(range)) }
    }

    private func arrange(_ context: AgentText, _ args: AgentObject) throws -> AgentObject {
        try checkWindows()
        let id = context.document.id
        guard manager.canMoveTab(id) else { throw AgentError.busy }
        let position = args["position"] as? String
        if position == "window" {
            guard args["targetId"] == nil else { throw AgentError("INVALID_ARGUMENT", "Omit targetId when detaching.") }
            manager.detach(id)
        } else {
            guard args["targetId"] != nil else { throw AgentError("INVALID_ARGUMENT", "Expected a targetId.") }
            let other = try sharing.resolve(args["targetId"] as? String).document.id
            guard other != id, let group = manager.tabs.group(containing: other), manager.canMoveTab(other) else {
                throw AgentError("INVALID_ARGUMENT", "Choose another movable, shared tab as targetId.")
            }
            if let direction = SplitDirection.allCases.first(where: { $0.rawValue.lowercased() == position }) {
                manager.split(id, beside: group, toward: direction)
            } else {
                let order = manager.tabs.documents(in: group).map(\.id).filter { $0 != id }
                let next = order.drop(while: { $0 != other }).dropFirst().first
                manager.move(id, to: group, before: position == "before" ? other : next)
            }
        }
        return describe(context)
    }

    private func propose(_ context: AgentText, _ edits: [TextEdit]) throws -> AgentObject {
        try checkWindows()
        guard manager.canMoveTab(context.document.id) else { throw AgentError.busy }
        let original = try context.snapshot(maximum: 1_048_576)
        let token = context.token
        let revision = context.revision
        return try requests.review(title: context.title, original: original, edits: edits) { [weak self] approved in
            guard let self, let current = try? sharing.resolve(token, revision: revision),
                  manager.canMoveTab(current.document.id), (try? checkWindows()) != nil else { return false }
            let actual = approved.map { TextEdit(range: current.absolute($0.range), replacement: FileCodec.normalized($0.replacement)) }
            return controller.apply(actual, to: current.document, name: "Agent Changes")
        }
    }

    private func diagnose(_ context: AgentText, _ items: [AgentObject]) throws -> AgentObject {
        guard context.selection == nil else { throw AgentError("TAB_REQUIRED", "Gutter diagnostics require a shared tab.") }
        let document = context.document
        let token = context.token
        let revision = context.revision
        let notes = try items.map { item -> AgentDiagnostics.Item in
            guard let severity = item["severity"] as? String, let message = item["message"] as? String, !message.isEmpty else {
                throw AgentError("INVALID_ARGUMENT", "Each diagnostic needs a severity and message.")
            }
            let replacement = (item["replacement"] as? String).map(FileCodec.normalized)
            if let replacement, replacement.utf8.count > AgentReview.maximumBytes { throw AgentError.tooLarge }
            return AgentDiagnostics.Item(range: try context.checked(item), severity: severity, message: message,
                                         replacement: replacement)
        }
        if notes.isEmpty {
            sharing.diagnostics.clear(document.id)
        } else {
            try reveal(context, range: nil)
            guard let editor = document.editor else { throw AgentError.busy }
            sharing.diagnostics.show(notes, document: document, editor: editor, reveal: { [weak self] range in
                guard let self, let current = try? sharing.resolve(token, revision: revision) else { return }
                try? reveal(current, range: range)
            }, propose: { [weak self] edit in
                guard let self else { return }
                do {
                    let current = try sharing.resolve(token, revision: revision)
                    _ = try propose(current, [edit])
                } catch {
                    NSAlert(error: error).runModal()
                }
            })
        }
        return ["count": notes.count, "revision": revision, "documentId": token]
    }
}
