import AppKit
import CryptoKit
import CoreFoundation
import Darwin

@MainActor
final class DocumentManager {
    enum Update: Equatable { case layout, status, position, edit }

    private enum LoadedDocument: Sendable {
        case text(LoadedFile, SHA256.Digest?)
        case image(LoadedImage)
        case media(LoadedMedia)

        var url: URL {
            switch self {
            case .text(let file, _): file.url
            case .image(let file): file.url
            case .media(let file): file.url
            }
        }

        var version: FileVersion {
            switch self {
            case .text(let file, _): file.version
            case .image(let file): file.version
            case .media(let file): file.version
            }
        }

        var fingerprint: Data? {
            if case .text(let file, _) = self { return file.fingerprint }
            return nil
        }

    }

    private struct OpenedTab {
        let id: UUID
        var fileURL: URL?
        var draftURL: URL?
    }

    private struct OpenResult {
        var tabs: [OpenedTab] = []
        var selected: UUID?
    }

    private struct OpenBatch {
        let files: [URL]
        let group: UUID?
        let fileAccess: ScopedFileAccess?
        let opened: ((DocumentModel) -> Void)?
    }

    let tabs = TabManager()
    private let files: FileStore
    private let session: SessionStore
    private let sandbox: SandboxFiles?
    weak var window: NSWindow?
    var update: ((Update) -> Void)?
    /// Replaces the alert that asks before opening a text file over the `EditingCost` limits. Used by tests and the probe.
    var confirmsSlowFile: (@MainActor (_ name: String, _ cost: EditingCost) async -> Bool)?
    /// Receives each file the person opens, saves or renames, for File ▸ Open Recent and the Dock menu.
    /// Session restore does not report files, so relaunching does not reorder the list.
    var notesRecentFile: ((URL) -> Void)?
    /// Settings ▸ the cleanup applied to a text tab just before it is saved.
    var saveCleanup = (trimsTrailingWhitespace: false, endsWithNewline: false)
    private(set) var restoring = true
    private var pendingOpens: [OpenBatch] = []
    private var opening = false
    private var recoveryTimer: Task<Void, Never>?
    private var recoveryInFlight = false
    private var recoveryNeedsWrite = false
    private struct RecoveryCompletion {
        let preserveText: Set<UUID>
        let answer: (Bool) -> Void
    }
    private var recoveryCompletion: RecoveryCompletion?
    private var recoveryError: String?
    private var fileNotice: String?
    /// Parent folders whose own lookup stalled during this round of opening.
    private var silentDirectories: Set<URL> = []
    private var recoveryRetry: Duration?
    private var recoveryDeadline: ContinuousClock.Instant?
    private var recoveryFailures = 0
    /// After a failed write, no new attempt starts before this time, however often typing asks for one.
    private var recoveryBackoffUntil: ContinuousClock.Instant?
    private struct PendingInput: Sendable {
        let url: URL
        let version: FileVersion
    }
    /// Each temporary input belongs to one tab until that tab gets a committed recovery copy.
    private var inputsAwaitingRecovery: [UUID: PendingInput] = [:]
    private struct PendingWait {
        var tabs: [UUID: OpenedTab]
        var reply: OpenRequest.Reply?
    }
    private var waits: [URL: PendingWait] = [:]
    private var persistenceAvailable = true
    private var closing: Set<UUID> = []
    private var destinationPaths: Set<URL> = []
    private var destinationIdentities: Set<FileIdentity> = []
    private(set) var loading = 0
    private(set) var quitting = false
    private var editabilityBeforeQuit: [UUID: Bool] = [:]
    /// File opens that arrived while quitting, including both Finder and CLI requests.
    private var opensDuringQuit: [OpenBatch] = []
    private var mountObserver: NSObjectProtocol?
    /// Tabs whose close is under way, unlike `closing`, which also reserves the tab Close Other Tabs keeps.
    private var beingClosed: Set<UUID> = []
    /// Files of the tabs closed in this run, newest last, for File ▸ Reopen Closed Tab: where each was and its caret.
    private(set) var closedTabs: [(url: URL, group: UUID, position: EditorPosition, fileAccess: ScopedFileAccess?)] = []
    private static let closedTabLimit = 20
    /// File ▸ Save All is going through the tabs.
    private(set) var savingAll = false

    init(session: SessionStore, files: FileStore = FileStore(), sandbox: SandboxFiles? = nil) {
        self.session = session
        self.files = files
        self.sandbox = sandbox
    }

    func start() {
        // A file on a volume that was not connected has no watcher. Its tab is checked again when a volume appears.
        mountObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil,
                                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.volumeMounted() }
        }
        let placeholder = DocumentModel()
        tabs.add(placeholder)
        update?(.layout)
        Task {
            var issues: [String] = []
            do {
                let recovery = try await session.openForRecovery()
                let state = recovery.manifest
                if let folder = recovery.setAside {
                    issues.append("The previous session could not be read, so its files were moved to “\(folder.lastPathComponent)” "
                        + "in the recovery folder. Recovery continues with a new session.")
                }
                var restored: [(index: Int, document: DocumentModel)] = []
                // AGENTS.md, “Tabs at launch”: every tab is restored now or leaves the session with a
                // message. No tab waits hidden for a later launch. A clean tab's file stays on its disk, and a copy
                // that cannot be restored moves to a folder beside the session, where the person can open it.
                var unrestorable: [SessionTab] = []
                var postponed: [SessionTab] = []
                for (index, entry) in (state?.tabs ?? []).enumerated() {
                    do {
                        let access: ScopedFileAccess? = if let sandbox, let url = entry.url {
                            await sandbox.restoreFileAccess(entry.fileBookmark, to: url, using: files)
                        } else { nil }
                        guard let model = try await restore(entry) else {
                            // The person chose “Later” for a large copy. Its text must not be deleted with the tab,
                            // also when it is the backup of a clean tab whose file is unavailable: then it is the
                            // only copy left. Before, the next session write deleted such a backup.
                            if entry.snapshot != nil { postponed.append(entry) }
                            continue
                        }
                        model.fileAccess = access
                        if Self.alreadyRestored(model, among: restored) { continue }
                        restored.append((index, model))
                    } catch SessionStoreError.missingSnapshot {
                        issues.append("\(Self.recoveryName(entry)): its recovery copy is missing, so the tab was removed.")
                    } catch where entry.snapshot != nil {
                        // DECISION (AGENTS.md, “Unrecoverable draft copies”). Changed or unreadable, the copy is not
                        // a draft this launch can show. It moves aside instead of waiting for a later launch. A clean
                        // tab's backup gets here only when its file did not open either, so it is kept the same way.
                        unrestorable.append(entry)
                    } catch DocumentError.volumeNotResponding {
                        issues.append("\(Self.recoveryName(entry)) left the session. Its disk did not respond.")
                    } catch {
                        issues.append("\(Self.recoveryName(entry)) left the session. \(error.localizedDescription)")
                    }
                }
                if let message = await setAsideCopies(unrestorable, prefix: "Changed Copies",
                                                      reason: "its recovery copy was changed by another program or cannot be read") {
                    issues.append(message)
                }
                if let message = await setAsideCopies(postponed, prefix: "Postponed Copies", reason: "it was not restored now") {
                    issues.append(message)
                }
                if !restored.isEmpty {
                    let keepUserTabs = placeholder.dirty || placeholder.draftName != nil || placeholder.busy || tabs.documents.count > 1
                        || tabs.document(placeholder.id) == nil
                    let local = keepUserTabs ? tabs.activeID : nil
                    if !keepUserTabs { tabs.remove(placeholder.id) }
                    for (_, document) in restored.sorted(by: { $0.index < $1.index }) {
                        tabs.add(document, activate: false)
                        observe(document)
                    }
                    tabs.restore(state?.workspace, active: state?.active, keeping: local)
                }
            } catch SessionStoreError.inUse {
                persistenceAvailable = false
                recoveryError = SessionStoreError.inUse.localizedDescription
                issues.append("Another copy of Napu is using this recovery folder. Save changes to files in this copy.")
            } catch {
                persistenceAvailable = false
                recoveryError = error.localizedDescription
                issues.append("The previous session could not be read. Its recovery files are still available in Application Support.")
            }
            restoring = false
            silentDirectories = []
            update?(.layout)
            scheduleRecovery()
            drainOpens()
            if !issues.isEmpty { await alert("Session Recovery", issues.joined(separator: "\n")) }
        }
    }

    func new(in group: UUID? = nil) {
        guard !quitting else { return }
        tabs.add(DocumentModel(), to: group)
        update?(.layout)
        scheduleRecovery()
    }

    func addAgentDraft(_ document: DocumentModel) {
        // Like piped input, an agent draft exists only in memory until the first recovery write.
        document.cleanRevision = nil
        tabs.add(document)
        update?(.layout)
        scheduleRecovery(after: .zero)
    }

    func openPanel(in group: UUID? = nil) {
        guard let window, window.attachedSheet == nil, !quitting else { return }
        let destination = group ?? tabs.activeGroupID
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        Task {
            if await panel.beginSheetModal(for: window) == .OK { open(panel.urls, in: destination) }
        }
    }

    /// `opened` receives the tab that ends up selected, once everything is open.
    func open(_ urls: [URL], in group: UUID? = nil, fileAccess: ScopedFileAccess? = nil,
              opened: ((DocumentModel) -> Void)? = nil) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        let destination = group ?? (restoring ? nil : tabs.activeGroupID)
        let batch = OpenBatch(files: files, group: destination, fileAccess: fileAccess, opened: opened)
        if quitting {
            opensDuringQuit.append(batch)
            return
        }
        enqueueOpens([batch])
    }

    private func enqueueOpens(_ batches: [OpenBatch]) {
        pendingOpens.append(contentsOf: batches)
        if loading == 0, !restoring {
            fileNotice = nil
            silentDirectories = []
        }
        loading += batches.reduce(0) { $0 + $1.files.count }
        update?(.status)
        drainOpens()
    }

    /// Runs one open at a time, including the requests queued while the previous session was restoring.
    private func drainOpens() {
        guard !restoring, !opening, !pendingOpens.isEmpty else { return }
        opening = true
        Task {
            while !pendingOpens.isEmpty {
                let batches = pendingOpens
                pendingOpens.removeAll()
                for batch in batches { await open(batch) }
            }
            opening = false
        }
    }

    private func open(_ batch: OpenBatch) async {
        let destination = batch.group.flatMap { tabs.group($0)?.id } ?? tabs.activeGroupID
        let available = tabs.documents(in: destination)
        let placeholder = available.count == 1 && available.first.map(isPlaceholder) == true ? available.first : nil
        var selection: UUID?
        var openedInDestination = false
        for url in batch.files {
            let result: OpenResult
            if Self.isOpenRequest(url) {
                result = await openRequest(url, in: destination)
            } else if let id = await openFile(url, in: destination, fileAccess: batch.fileAccess) {
                result = OpenResult(tabs: [OpenedTab(id: id)], selected: id)
            } else {
                result = OpenResult()
            }
            selection = result.selected ?? selection
            if result.tabs.contains(where: { tabs.group(containing: $0.id) == destination }) { openedInDestination = true }
            if !result.tabs.isEmpty, batch.files.count > 1 { update?(.layout) }
            loading -= 1
            update?(.status)
        }
        if let selection, tabs.document(selection) != nil {
            if let placeholder, isPlaceholder(placeholder), openedInDestination, tabs.group(containing: placeholder.id) == destination {
                tabs.remove(placeholder.id)
            }
            activate(selection)
            if let document = tabs.document(selection) { batch.opened?(document) }
        }
    }

    /// A request that arrived while Napu quit. Its piped input stays on disk, and `napu --wait` learns where.
    nonisolated private static func refuseAtQuit(_ request: URL) {
        defer { try? FileManager.default.removeItem(at: request) }
        guard let data = try? OpenRequest.readFile(request) else { return }
        var message = "Napu quit before opening the request."
        if case .standardInput(let input)? = try? OpenRequest.plan(data) {
            message = "Napu quit before opening the piped input. It is saved at \(input.path)."
        }
        if let address = try? OpenRequest.replyAddress(in: data) {
            finishWait(at: address.file, reply: .failed(message))
        } else if let legacy = try? OpenRequest.waitFile(in: data, token: "@wait:") {
            finishWait(at: legacy, reply: nil)
        }
    }

    /// `napu FILE…` sends its names as one `napu-request.*` file, so they open in the order given.
    nonisolated static func isOpenRequest(_ url: URL) -> Bool { isFromCommandLine(url, prefix: "napu-request.") }

    nonisolated private static func isFromCommandLine(_ url: URL, prefix: String) -> Bool {
        guard url.lastPathComponent.hasPrefix(prefix), let folder = try? CommandLineTool.temporaryFolder() else { return false }
        return FileStore.canonical(url.deletingLastPathComponent()) == FileStore.canonical(folder)
    }

    nonisolated static let openRequestHeader = OpenRequest.headers[0]

    /// The absolute paths in a version 1 request, for tests and tools that only list files.
    nonisolated static func paths(inOpenRequest data: Data) -> [String]? {
        guard case .sets(let sets)? = try? OpenRequest.plan(data) else { return nil }
        return sets.flatMap(\.paths)
    }

    /// Opens a `napu` request: groups of files beside each other, from flags or a JSON layout. Existing files of any
    /// kind open as usual and missing ones as empty tabs bound to their path. The request file is deleted first.
    private func openRequest(_ url: URL, in group: UUID) async -> OpenResult {
        let data = try? await files.read { try OpenRequest.readFile(url) }
        let address = data.flatMap { try? OpenRequest.replyAddress(in: $0) }
        if let address { OpenRequest.Reply.accepted(ProcessInfo.processInfo.processIdentifier).send(to: address.file) }
        try? FileManager.default.removeItem(at: url)
        var waitFile = data.flatMap { try? OpenRequest.waitFile(in: $0, token: "@wait:") }
        do {
            guard let data else { throw OpenLayoutError(message: "The list of files from napu could not be read.") }
            let request = try OpenRequest.request(data)
            waitFile = request.waitFile
            let (result, requested) = try await open(request.plan, in: group, replyFile: address?.file)
            if let address {
                let completion: OpenRequest.Reply
                if result.tabs.isEmpty, case .standardInput = request.plan { completion = .failed("Napu did not open standard input.") }
                else if result.tabs.isEmpty { completion = .failed("Napu did not open any of the requested tabs.") }
                else if result.tabs.count < requested { completion = .failed("Napu could not open all of the requested tabs.") }
                else { completion = .finished }
                if address.whenOpened { Self.finishWait(at: address.file, reply: completion) }
                else { wait(for: result.tabs, at: address.file, reply: completion) }
            } else if let waitFile {
                wait(for: result.tabs, at: waitFile, reply: nil)
            }
            return result
        } catch {
            if let address { Self.finishWait(at: address.file, reply: .failed(error.localizedDescription)) }
            else if let waitFile { Self.finishWait(at: waitFile, reply: nil) }
            await alert("Could Not Open the Layout", error.localizedDescription)
            return OpenResult()
        }
    }

    private func open(_ plan: OpenRequest.Plan, in group: UUID, replyFile: URL?) async throws -> (OpenResult, requested: Int) {
        switch plan {
        case .sets(let sets):
            let unavailable = try await checkRequestFiles(sets.map(\.paths))
            // Flags add groups to the window, which has room for a limited number.
            let destination = tabs.window(containing: group) ?? tabs.activeWindow
            guard tabs.visibleLayout(in: destination).groupIDs.count + sets.filter({ $0.direction != nil }).count <= OpenRequest.maximumGroups else {
                throw OpenLayoutError(message: "The window would have more than \(OpenRequest.maximumGroups) groups.")
            }
            let anchor = tabs.group(group) == nil ? tabs.activeGroupID : group
            let targets = tabs.layoutTargets(sets, in: anchor)
            return (await openLayout(targets, keeping: anchor, skipping: unavailable), targets.reduce(0) { $0 + $1.paths.count })
        case .layout(let layout):
            return try await openLayout(layout, in: group)
        case .layoutFile(let path):
            let file = URL(fileURLWithPath: path)
            if let sandbox, !(await sandbox.authorizeFolder(for: file, action: "open", in: window, using: files)) {
                throw OpenLayoutError(message: "Access to “\(file.lastPathComponent)” was not granted.")
            }
            let json = try await files.read { try OpenRequest.readFile(file) }
            return try await openLayout(OpenRequest.layout(fromJSON: json, base: file.deletingLastPathComponent()), in: group)
        case .standardInput(let input):
            let anchor = tabs.group(group) == nil ? tabs.activeGroupID : group
            guard let tab = await openStandardInput(input, in: anchor, replyFile: replyFile) else { return (OpenResult(), 1) }
            return (OpenResult(tabs: [OpenedTab(id: tab)], selected: tab), 1)
        }
    }

    private func openLayout(_ layout: OpenLayout, in group: UUID) async throws -> (OpenResult, requested: Int) {
        let unavailable = try await checkRequestFiles(layout.groups)
        let destination = tabs.window(containing: group) ?? tabs.activeWindow
        let anchor = destination.activeGroup
        // A save in another window must not prevent this window from replacing its previous layout.
        if destination.layout.groupIDs.allSatisfy({ id in tabs.documents(in: id).allSatisfy { canMoveTab($0.id) } }) {
            tabs.gather(into: anchor)
        }
        let targets = tabs.layoutTargets(layout, in: anchor)
        return (await openLayout(targets, keeping: anchor, skipping: unavailable), targets.reduce(0) { $0 + $1.paths.count })
    }

    private func checkRequestFiles(_ groups: [[String]]) async throws -> Set<String> {
        var checked = OpenRequest.GroupFiles()
        var unavailable: Set<String> = []
        for (index, paths) in groups.enumerated() {
            for path in paths where !unavailable.contains(path) {
                let url = URL(fileURLWithPath: path)
                do {
                    guard await respondsWhileOpening(url) else { throw DocumentError.volumeNotResponding }
                    if let sandbox, !(await sandbox.authorizeFolder(for: url, action: "open", in: window, using: files)) {
                        unavailable.insert(path)
                        continue
                    }
                    let file = try await files.read { try OpenRequest.readPath(path) }
                    try checked.add(file, to: index)
                } catch DocumentError.volumeNotResponding {
                    unavailable.insert(path)
                    reportUnavailable(url.lastPathComponent)
                }
            }
        }
        return unavailable
    }

    /// Reports the result when the last opened tab closes, or immediately if there were none.
    private func wait(for opened: [OpenedTab], at file: URL, reply: OpenRequest.Reply?) {
        let open = Dictionary(opened.filter { tabs.document($0.id) != nil }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if open.isEmpty { Self.finishWait(at: file, reply: reply) }
        else { waits[file] = PendingWait(tabs: open, reply: reply) }
    }

    /// Lets every waiting `napu` return, as when Napu quits.
    func releaseWaits() {
        for batch in opensDuringQuit {
            for request in batch.files where Self.isOpenRequest(request) { Self.refuseAtQuit(request) }
        }
        opensDuringQuit.removeAll()
        for (file, wait) in waits {
            let documents = wait.tabs.keys.compactMap { tabs.document($0) }
            let reply = waitReply(wait, closing: documents)
            // A file the caller reads next, such as a commit message, still has its old text when the edits stayed
            // unsaved in the session: `napu --wait` fails, so git and others stop instead of using the old text.
            let unsaved = documents.filter { $0.dirty && ($0.url != nil || $0.draftName != nil) }
            if reply == .finished, !unsaved.isEmpty {
                let names = unsaved.map(\.title).joined(separator: ", ")
                Self.finishWait(at: file, reply: .failed("Napu quit without saving \(names)."))
            } else {
                Self.finishWait(at: file, reply: reply)
            }
        }
        waits.removeAll()
    }

    /// An empty untitled tab that a file opened into its group replaces. A tab `napu --wait` waits for stays, and so
    /// does piped input until the session holds its text.
    private func isPlaceholder(_ document: DocumentModel) -> Bool {
        document.isEmptyUntitled && inputsAwaitingRecovery[document.id] == nil
            && !waits.values.contains { $0.tabs[document.id] != nil }
    }

    /// The caller needs the original path. A tab can close cleanly after Rename or Save As changed that path.
    private func waitReply(_ wait: PendingWait, closing documents: [DocumentModel]) -> OpenRequest.Reply? {
        guard wait.reply == .finished else { return wait.reply }
        for document in documents {
            guard let opened = wait.tabs[document.id], let expected = opened.fileURL else { continue }
            let samePath = document.url.map { $0 == expected } ?? (opened.draftURL != nil && document.draftURL == opened.draftURL)
            if !samePath { return .failed("Napu changed the path of the requested file \(expected.path).") }
        }
        return .finished
    }

    private func tabsClosed(_ documents: [DocumentModel]) {
        for (file, var waiting) in waits {
            waiting.reply = waitReply(waiting, closing: documents)
            for document in documents { waiting.tabs.removeValue(forKey: document.id) }
            if waiting.tabs.isEmpty {
                waits[file] = nil
                Self.finishWait(at: file, reply: waiting.reply)
            } else {
                waits[file] = waiting
            }
        }
    }

    nonisolated private static func finishWait(at file: URL, reply: OpenRequest.Reply?) {
        if let reply, reply.send(to: file) { return }
        _ = unlink(file.path)
    }

    private func openLayout(_ targets: [TabManager.LayoutTarget], keeping anchor: UUID, skipping unavailable: Set<String>) async -> OpenResult {
        let groups = Set(targets.map(\.group)).union([anchor])
        var result = OpenResult()
        for target in targets {
            let opened = await fill(target, keeping: groups, skipping: unavailable)
            result.tabs += opened.tabs
            result.selected = opened.selected ?? result.selected
        }
        for group in tabs.groupIDs where groups.contains(group) && tabs.documents(in: group).isEmpty {
            tabs.add(DocumentModel(), activate: false, to: group)
        }
        update?(.layout)
        scheduleRecovery()
        return result
    }

    /// Opens `paths` in order into `group`. A file already open elsewhere moves here, so the layout comes out as asked.
    /// A group left without tabs gets an empty one, because a group cannot be empty.
    private func fill(_ target: TabManager.LayoutTarget, keeping groups: Set<UUID>, skipping unavailable: Set<String>) async -> OpenResult {
        var opened: [OpenedTab] = []
        var selected: UUID?
        for path in target.paths where !unavailable.contains(path) {
            let url = URL(fileURLWithPath: path)
            guard await respondsWhileOpening(url) else { reportUnavailable(url.lastPathComponent); continue }
            guard tabs.group(target.group) != nil else { break }
            let id = await openDraft(at: url, in: target.group)
            guard let id, let document = tabs.document(id), let current = tabs.group(containing: id),
                  tabs.group(target.group) != nil else { continue }
            // A tab asking whether to save before it closes is going away; `napu --wait` must not count on it. The tab
            // Close Other Tabs keeps is reserved too, but stays.
            guard !beingClosed.contains(id) else { continue }
            if current != target.group {
                guard canMoveTab(id) else { continue }
                tabs.move(id, to: target.group, keepingSource: groups.contains(current))
            }
            opened.append(OpenedTab(id: id, fileURL: document.url ?? url, draftURL: document.draftURL))
            if path == target.select { selected = id }
        }
        selected = selected ?? opened.last?.id
        if let selected { tabs.select(selected) }
        return OpenResult(tabs: opened, selected: selected)
    }

    /// An empty tab for a file that does not exist yet. Recheck the path here: a file can appear after the request
    /// is inspected. Nothing is written until Save, which targets the URL as given.
    ///
    /// AGENTS.md, “CLI drafts for missing files”: only the same spelling of the path reuses a tab. Napu does not
    /// fold names by any volume's case rules. Another spelling of the same future file opens its own tab, and the file
    /// system decides at save time: the second save finds the file there and asks for another name.
    func openDraft(at url: URL, in group: UUID) async -> UUID? {
        let found: (canonical: URL, anchor: FolderAnchor?)?
        do {
            found = try await files.read {
                guard !FileManager.default.fileExists(atPath: url.path) else { return nil }
                return (FileStore.canonical(url), FileStore.nearestFolder(above: url))
            }
        } catch DocumentError.volumeNotResponding {
            reportUnavailable(url.lastPathComponent)
            return nil
        } catch {
            await alert("Could Not Open \(url.lastPathComponent)", error.localizedDescription)
            return nil
        }
        guard tabs.group(group) != nil else { return nil }
        guard let found else { return await openFile(url, in: group) }
        let folder = url.deletingLastPathComponent().standardizedFileURL
        let name = url.lastPathComponent
        // A draft for this path, or the tab of a file deleted there, which still holds its text.
        if let current = tabs.documents.first(where: { $0.url == nil && $0.draftFolder == folder && $0.draftName == name })
            ?? tabs.documents.first(where: { $0.url == found.canonical }) {
            return current.id
        }
        let document = DocumentModel(draftName: name)
        document.draftFolder = folder
        document.draftFolderAnchor = found.anchor
        tabs.add(document, activate: false, to: group)
        scheduleRecovery()
        return document.id
    }

    /// Opens piped input as an untitled tab. The temporary file remains until the tab is safely recorded on disk.
    private func openStandardInput(_ url: URL, in group: UUID, replyFile: URL?, encoding: TextEncoding? = nil) async -> UUID? {
        let incoming = (try? await files.read { try FileStore.version(url) }).map { PendingInput(url: url, version: $0) }
        // A refused input stays while napu still waits to tell the caller where it is; with napu gone, nobody would.
        func discardOnCancel() async {
            if let replyFile, FileManager.default.fileExists(atPath: replyFile.path) { return }
            if let incoming { try? await files.perform { Self.removeInput(incoming) } }
        }
        do {
            guard case .text(let file, _)? = try await load(url, encoding: encoding, detectsPreviews: false, action: "Open") else {
                await discardOnCancel()
                return nil
            }
            let document = DocumentModel(text: file.decoded.text, format: file.decoded.format, simplified: file.simplified,
                                         wrapsLines: file.wrapsLines, index: file.index)
            // Piped text exists nowhere else, so closing the tab asks to save it.
            document.cleanRevision = nil
            tabs.add(document, activate: false, to: group)
            // The temporary file stays until the session holds a copy, so a crash in between loses nothing.
            inputsAwaitingRecovery[document.id] = PendingInput(url: url, version: file.version)
            scheduleRecovery(after: .zero)
            return document.id
        } catch let error as DocumentError where encoding == nil && error.asksForEncoding {
            if let chosen = await chooseEncoding(for: "Standard Input") {
                return await openStandardInput(url, in: group, replyFile: replyFile, encoding: chosen)
            }
            await discardOnCancel()
        } catch DocumentError.volumeNotResponding {
            reportUnavailable("Standard input")
        } catch {
            let kept = FileManager.default.fileExists(atPath: url.path) ? "\n\nThe input is kept in \(url.path)." : ""
            await alert("Could Not Open Standard Input", error.localizedDescription + kept)
        }
        return nil
    }

    /// The file on disk compared with what was just read. On volumes with coarse timestamps a rewrite of the same
    /// size within one timestamp step shows only in the bytes.
    private func diskStateAfterLoad(_ file: LoadedDocument) async throws -> (observed: FileVersion?, changed: Bool) {
        try await files.read {
            let current = try? FileStore.version(file.url)
            let matches = if let fingerprint = file.fingerprint {
                Self.matchesDiskContents(file.url, current: current, saved: file.version, fingerprint: fingerprint)
            } else {
                current?.matchesDataAttributes(file.version) == true
            }
            return (current, !matches)
        }
    }

    /// A tab restored from its file, checked against the disk the same way as a file being opened.
    private func restoredDocument(_ file: LoadedDocument, restoring entry: SessionTab) async throws -> DocumentModel {
        let (observed, changed) = try await diskStateAfterLoad(file)
        let document = makeDocument(file, restoring: entry)
        document.observedVersion = observed
        document.externalChange = changed
        if !changed, let observed { document.adoptVersion(observed) }
        return document
    }

    private func openFile(_ url: URL, encoding: TextEncoding? = nil, in group: UUID,
                          fileAccess: ScopedFileAccess? = nil, canRequestAccess: Bool = true) async -> UUID? {
        var access = fileAccess
        do {
            guard await respondsWhileOpening(url) else { throw DocumentError.volumeNotResponding }
            if access == nil, let sandbox { access = await sandbox.fileAccess(for: url, using: files) }
            let normalizedURL = try await files.read { FileStore.canonical(url) }
            // One path, one tab, whichever disk is mounted there (AGENTS.md, “Threat model”). If that disk's file
            // holds other bytes, the tab's background check shows it as changed on disk.
            if let current = tabs.documents.first(where: { $0.url == normalizedURL }) { return noteOpened(current) }
            guard let file = try await load(normalizedURL, encoding: encoding, detectsPreviews: encoding == nil, action: "Open") else { return nil }
            let (observed, changed) = try await diskStateAfterLoad(file)
            let identity = observed?.identity ?? file.version.identity
            if let current = matching(url: file.url, identity: identity) { return noteOpened(current) }
            if destinationPaths.contains(file.url) || destinationIdentities.contains(identity) { return nil }
            let document = makeDocument(file)
            document.fileAccess = access
            document.observedVersion = observed
            document.externalChange = changed
            if !changed, let observed { document.adoptVersion(observed) }
            tabs.add(document, activate: false, to: group)
            observe(document)
            scheduleRecovery()
            return noteOpened(document)
        } catch let error as DocumentError where encoding == nil && error.asksForEncoding {
            if let encoding = await chooseEncoding(for: url.lastPathComponent) {
                return await openFile(url, encoding: encoding, in: group, fileAccess: access, canRequestAccess: canRequestAccess)
            }
        } catch DocumentError.volumeNotResponding {
            reportUnavailable(url.lastPathComponent)
        } catch {
            // Open Recent may supply a path without a live grant from the last run.
            if canRequestAccess, let sandbox, SandboxFiles.denied(error) {
                guard await sandbox.authorizeFolder(for: url, action: "open", in: window, using: files) else { return nil }
                return await openFile(url, encoding: encoding, in: group, canRequestAccess: false)
            }
            await alert("Could Not Open \(url.lastPathComponent)", error.localizedDescription)
        }
        return nil
    }

    private func noteOpened(_ document: DocumentModel) -> UUID {
        if let url = document.url { notesRecentFile?(url) }
        return document.id
    }

    func activate(_ id: UUID) {
        guard !quitting else { return }
        tabs.activate(id)
        update?(.layout)
        scheduleRecovery()
    }

    func focusGroup(_ id: UUID) {
        guard !quitting, id != tabs.activeGroupID, tabs.group(id) != nil else { return }
        tabs.activate(group: id)
        update?(.layout)
        scheduleRecovery()
    }

    func step(_ delta: Int) {
        guard !quitting else { return }
        tabs.activate(relative: delta)
        update?(.layout)
        scheduleRecovery()
    }

    func move(_ id: UUID, to group: UUID, before target: UUID? = nil) {
        guard canMoveTab(id), tabs.group(group) != nil else { return }
        tabs.move(id, to: group, before: target)
        update?(.layout)
        scheduleRecovery()
    }

    func detach(_ tab: UUID) {
        guard canMoveTab(tab), tabs.detach(tab) != nil else { return }
        update?(.layout)
        scheduleRecovery()
    }

    var canSplit: Bool { !restoring && !quitting }

    func canMoveTab(_ id: UUID) -> Bool {
        canSplit && !closing.contains(id) && tabs.document(id)?.busy == false
    }

    func splitGroup(_ direction: SplitDirection) {
        guard canSplit, let group = tabs.split(tabs.activeGroupID, toward: direction) else { return }
        new(in: group)
    }

    func split(_ tab: UUID, beside target: UUID, toward direction: SplitDirection) {
        guard canMoveTab(tab), let source = tabs.group(containing: tab), let group = tabs.split(target, toward: direction) else { return }
        if source == target, tabs.group(source)?.tabs.count == 1 { tabs.add(DocumentModel(), activate: false, to: source) }
        move(tab, to: group)
    }

    func resizeSplit(_ id: UUID, to fraction: Double) {
        guard canSplit else { return }
        tabs.resize(id, to: fraction)
        scheduleRecovery()
    }

    func close(_ id: UUID) {
        guard let document = tabs.documents.first(where: { $0.id == id }), !document.busy, !quitting, closing.insert(id).inserted else { return }
        Task {
            defer { closing.remove(id) }
            await closeDocuments([document])
        }
    }

    func closeOthers(_ keptID: UUID) {
        guard !quitting, closing.isEmpty, window?.attachedSheet == nil,
              let group = tabs.group(containing: keptID) else { return }
        let documents = tabs.documents(in: group)
        let others = documents.filter { $0.id != keptID }
        guard !others.isEmpty, !others.contains(where: \.busy) else { return }
        let reserved = documents.map(\.id)
        closing.formUnion(reserved)
        activate(keptID)
        Task {
            defer { closing.subtract(reserved) }
            await closeDocuments(others)
        }
    }

    private func confirmClosing(_ documents: [DocumentModel], focusing: Bool = false) async -> Bool {
        // A tab confirmed early can change while a later tab asks: it may receive edits, or lose its file on disk and
        // become the only copy of its text. Then the questions start over, so nothing closes unasked.
        for _ in 0..<3 {
            var confirmed: [(revision: Int, dirty: Bool)] = []
            for document in documents {
                guard !document.busy else { return false }
                if focusing && document.dirty {
                    tabs.activate(document.id)
                    update?(.layout)
                }
                guard await confirmClose(document) else { return false }
                confirmed.append((document.revision, document.dirty))
            }
            let clean = zip(documents, confirmed).compactMap { document, answer in answer.dirty ? nil : document }
            let targets = fileCheckTargets(in: clean)
            let checked = await checkForMissingFiles(targets)
            markMissingFiles(targets.filter { checked[$0.id] == true })
            let stillConfirmed = {
                zip(documents, confirmed).allSatisfy { document, answer in
                    !document.busy && document.revision == answer.revision && (!document.dirty || answer.dirty)
                }
            }
            guard stillConfirmed() else { continue }
            let unverified = targets.filter { checked[$0.id] == nil }
            if !unverified.isEmpty {
                let names = unverified.map { "“\($0.url.lastPathComponent)”" }.joined(separator: ", ")
                let action = focusing ? "Quit Anyway" : "Close Anyway"
                let choice = await ask("Could Not Check Files on Disk",
                                       "Napu could not verify \(names) on disk. Their tabs may hold the only copy of their text.",
                                       ["Cancel", action])
                guard choice == .alertSecondButtonReturn else { return false }
                guard stillConfirmed() else { continue }
            }
            return true
        }
        return false
    }

    private struct FileCheckTarget: Sendable {
        let id: UUID
        let url: URL
        let observed: FileVersion
    }

    private func fileCheckTargets(in documents: [DocumentModel]) -> [FileCheckTarget] {
        documents.compactMap { document in
            guard document.isText, document.savedVersion != nil, let url = document.url,
                  let observed = document.observedVersion else { return nil }
            return FileCheckTarget(id: document.id, url: url, observed: observed)
        }
    }

    /// A missing entry means the disk state could not be verified, also within `limit`: a volume that stopped
    /// responding must not hold up closing a tab or quitting.
    private func checkForMissingFiles(_ targets: [FileCheckTarget], within limit: Duration = .seconds(1)) async -> [UUID: Bool] {
        guard !targets.isEmpty else { return [:] }
        final class Results: @unchecked Sendable {
            private let lock = NSLock()
            private var missing: [UUID: Bool] = [:]
            var values: [UUID: Bool] { lock.withLock { missing } }
            func record(_ id: UUID, _ isMissing: Bool) { lock.withLock { missing[id] = isMissing } }
        }
        let results = Results()
        let store = files
        // Each file on its own: one on a volume that stopped responding leaves the others verified.
        await Self.waitAtMost(limit) {
            await withTaskGroup(of: Void.self) { group in
                for file in targets {
                    group.addTask {
                        _ = try? await store.inspect {
                            do { results.record(file.id, try FileStore.version(file.url) == nil) }
                            catch DocumentError.notRegularFile { results.record(file.id, true) }
                            catch {}
                        }
                    }
                }
            }
        }
        return results.values
    }

    private func markMissingFiles(_ missing: [FileCheckTarget]) {
        var changed = false
        for file in missing {
            guard let document = tabs.document(file.id), document.url == file.url,
                  document.observedVersion == file.observed else { continue }
            document.observedVersion = nil
            document.externalChange = true
            changed = true
        }
        if changed {
            update?(.layout)
            scheduleRecovery(after: .zero)
        }
    }

    private func closeDocuments(_ documents: [DocumentModel]) async {
        let ids = Set(documents.map(\.id))
        beingClosed.formUnion(ids)
        defer { beingClosed.subtract(ids) }
        guard await confirmClosing(documents) else { return }
        let closesWindow = tabs.documents.count == 1 && tabs.active?.isEmptyUntitled == true && window?.attachedSheet == nil
        defer { tabsClosed(documents) }
        for document in documents {
            if let url = document.url {
                closedTabs.append((url, tabs.group(containing: document.id) ?? tabs.activeGroupID,
                                   document.position, document.fileAccess))
                if closedTabs.count > Self.closedTabLimit { closedTabs.removeFirst() }
            }
            cancelCheck(document)
            document.verifyTask?.cancel()
            document.observationTask?.cancel()
            document.observation = nil
            tabs.remove(document.id)
            // A closed tab no longer needs its piped input: the text was saved to a file or deliberately discarded.
            if let input = inputsAwaitingRecovery.removeValue(forKey: document.id) {
                Task { try? await files.perform { Self.removeInput(input) } }
            }
        }
        if tabs.documents.isEmpty {
            if closesWindow {
                window?.close()
            } else {
                tabs.add(DocumentModel())
            }
        }
        update?(.layout)
        commitRecovery()
    }

    private func confirmClose(_ document: DocumentModel) async -> Bool {
        guard document.dirty else { return true }
        let revision = document.revision
        let choice = await ask("Save Changes to “\(document.title)”?", "Your edits will be discarded if you close this tab without saving.",
                               ["Save", "Cancel", "Don't Save"])
        switch choice {
        case .alertFirstButtonReturn: return await save(document) && !document.dirty
        case .alertThirdButtonReturn: return document.revision == revision
        default: return false
        }
    }

    func recordEdit(_ document: DocumentModel, editor: EditorAdapter) {
        let previous = document.dirty
        document.recordEdit()
        document.position = editor.position()
        scheduleRecovery()
        // Undo can return to the saved text. Only a document of the saved length can match, so others skip the hash.
        if let baseline = document.baseline, baseline.textDigest != nil, editor.length == baseline.textLength,
           editor.textView.undoManager?.isUndoing == true || editor.textView.undoManager?.isRedoing == true {
            verifyClean(document)
        }
        update?(previous != document.dirty ? .layout : .edit)
    }

    func recordPosition(_ document: DocumentModel, editor: EditorAdapter) {
        let position = editor.position()
        guard position != document.position else { return }
        document.position = position
        update?(.position)
        scheduleRecovery()
    }

    func changeLanguage(_ language: Language?) {
        guard let document = tabs.active, document.isText else { return }
        document.manualLanguage = language
        update?(.layout)
        scheduleRecovery()
    }

    func toggleHighlighting() {
        guard let document = tabs.active, document.isText else { return }
        document.highlighting.toggle()
        update?(.layout)
        scheduleRecovery()
    }

    func toggleMarkdownPreview() {
        guard let document = tabs.active, document.canPreviewMarkdown else { return }
        document.showsMarkdownPreview.toggle()
        update?(.layout)
        scheduleRecovery()
    }

    /// Changes the encoding or line endings the tab is saved with. The text itself does not change.
    func changeFormat(of document: DocumentModel, to format: FileFormat) {
        guard document.isText, !document.busy, !quitting, format != document.format else { return }
        Task {
            if format.encoding != document.format.encoding, !format.encoding.encodesAllText {
                let text = document.text
                let target = format.encoding.foundation
                let encodable = (try? await files.perform { text.canBeConverted(to: target) }) ?? false
                guard encodable else {
                    await alert("Can’t Use \(format.encoding.rawValue)", DocumentError.cannotEncode(format.encoding).localizedDescription)
                    return
                }
            }
            guard !document.busy, !quitting, tabs.documents.contains(where: { $0 === document }) else { return }
            document.format = format
            update?(.layout)
            scheduleRecovery()
        }
    }

    func editFileName(_ id: UUID) {
        guard let document = tabs.documents.first(where: { $0.id == id }),
              !quitting, !document.busy, !closing.contains(id), window?.attachedSheet == nil else { return }
        document.busy = true
        Task {
            let title = document.title
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            field.stringValue = title
            field.placeholderString = "Filename"
            var detail = document.url == nil ? "This filename will be used when you save the tab."
                : "Rename this file in its current folder."
            let suggestions = document.isText ? FileNames.suggestedExtensions(for: document.textSample()) : []
            if !suggestions.isEmpty {
                let choices = suggestions.map { ".\($0)" }.joined(separator: " or ")
                detail += "\n\nThe contents suggest \(choices)."
            }
            let reply = await ask("Rename", detail, ["Rename", "Cancel"], accessory: field, initialFirstResponder: field)
            document.busy = false
            guard reply == .alertFirstButtonReturn else { check(document); return }
            do {
                try await rename(document, to: field.stringValue)
            } catch {
                check(document)
                await alert("Could Not Rename \(title)", error.localizedDescription)
            }
        }
    }

    func rename(_ document: DocumentModel, to name: String) async throws {
        try FileNames.validate(name)
        guard !quitting, !document.busy, !closing.contains(document.id), tabs.documents.contains(where: { $0 === document }) else {
            throw FileNameError.busy
        }
        guard name != document.title else { check(document); return }
        guard let url = document.url else {
            // A draft names its future file only. Another tab already holding that exact path keeps it; another
            // spelling of the same file is settled by the file system when one of them saves.
            if let destination = document.draftFolder?.appendingPathComponent(name, isDirectory: false) {
                guard !tabs.documents.contains(where: {
                    $0.id != document.id && ($0.url == destination || $0.url == nil && $0.draftURL == destination)
                }) else {
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: destination])
                }
            }
            document.draftName = name
            document.detectedLanguage = .detect(fileName: name, text: document.textSample())
            update?(.layout)
            commitRecovery()
            return
        }

        guard let baseline = document.baseline else { throw DocumentError.changedOnDisk }
        let expected = baseline.version
        let destination = url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false).standardizedFileURL
        guard matching(url: destination, identity: nil, excluding: document.id) == nil,
              !tabs.documents.contains(where: { $0.url == nil && $0.draftURL == destination }) else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: destination])
        }
        guard !destinationPaths.contains(destination), !destinationPaths.contains(url),
              !destinationIdentities.contains(expected.identity) else {
            throw FileNameError.busy
        }
        document.busy = true
        cancelCheck(document)
        destinationPaths.insert(destination)
        destinationIdentities.insert(expected.identity)
        defer {
            destinationPaths.remove(destination)
            destinationIdentities.remove(expected.identity)
            document.busy = false
            check(document)
            update?(.status)
        }
        // Text is recognized by its bytes, on whatever volume; a preview by the exact version its viewer read.
        let condition = document.isText ? baseline.precondition : .exactly(baseline.version)
        guard await files.responds(url) else { throw DocumentError.volumeNotResponding }
        if let sandbox, !(await sandbox.authorizeFolder(for: url, action: "rename", in: window, using: files)) { return }
        let moved = try await files.perform {
            let file = try FileStore.rename(url, to: destination, keeping: condition)
            let matches: Bool
            if let version = file.version, file.copied || version.identity == expected.identity && version.size == expected.size {
                // The same file under a new name, or a copy FileStore verified byte for byte.
                matches = true
            } else {
                // A volume without exclusive rename may have needed a verified copy under the new name.
                matches = Self.matchesDiskContents(file.url, current: file.version, saved: expected, fingerprint: baseline.fingerprint)
            }
            return (url: file.url, version: file.version, matches: matches)
        }
        document.url = moved.url
        document.fileAccess = nil
        notesRecentFile?(moved.url)
        document.observedVersion = moved.version
        if let version = moved.version, moved.matches {
            document.adoptVersion(version)
            document.externalChange = false
        } else {
            document.externalChange = true
        }
        if document.isText {
            document.detectedLanguage = .detect(fileName: moved.url.lastPathComponent, text: document.textSample())
        }
        observe(document)
        update?(.layout)
        commitRecovery()
    }

    /// Selects the tab first, so the save panel clearly belongs to the tab the person right-clicked.
    var canReopenClosedTab: Bool { !closedTabs.isEmpty && !quitting && !restoring && window?.attachedSheet == nil }

    /// File ▸ Reopen Closed Tab: opens the file of the last closed tab again, in its group if that is still open, with
    /// the caret where it was. The file is read from disk; edits discarded when the tab closed stay discarded.
    func reopenClosedTab() {
        guard canReopenClosedTab, let last = closedTabs.popLast() else { return }
        let group = tabs.group(last.group) != nil ? last.group : tabs.activeGroupID
        open([last.url], in: group, fileAccess: last.fileAccess) { [weak self] document in
            guard let self, document.isText, document.url == FileStore.canonical(last.url) else { return }
            document.position = last.position
            document.editor?.restore(last.position)
            update?(.position)
        }
    }

    var canSaveAll: Bool { !savingAll && !quitting && tabs.documents.contains { $0.isText && $0.dirty && !$0.busy } }

    /// File ▸ Save All: saves every text tab with unsaved changes, one after another. A tab without a file comes to
    /// the front and asks where to save it; canceling that leaves the tab unsaved and the others still save.
    func saveAll() {
        guard canSaveAll, window?.attachedSheet == nil else { return }
        let targets = tabs.documents.filter { $0.isText && $0.dirty && !$0.busy }
        savingAll = true
        Task {
            defer { savingAll = false }
            for document in targets where tabs.document(document.id) === document && document.dirty && !quitting {
                if document.url == nil && document.draftFolderAnchor == nil { activate(document.id) }
                _ = await save(document)
            }
        }
    }

    func saveAs(_ id: UUID) {
        guard !quitting, tabs.documents.contains(where: { $0.id == id }) else { return }
        activate(id)
        saveActive(choosesDestination: true)
    }

    func saveActive(choosesDestination: Bool = false) {
        guard let document = tabs.active, !quitting else { return }
        Task { _ = await save(document, choosesDestination: choosesDestination) }
    }

    private func save(_ document: DocumentModel, choosesDestination: Bool = false) async -> Bool {
        guard !document.busy, document.isText else { return false }
        document.busy = true
        defer {
            document.busy = false
            if document.url != nil { check(document) }
            update?(.status)
        }
        let boundDraft = document.url == nil ? document.draftURL : nil
        // A draft from a session written before anchors existed cannot tell which folder it was opened for, so it
        // asks where to save instead of writing to whatever is at its path now.
        let anchor = document.url == nil ? document.draftFolderAnchor : nil
        let needsPanel = choosesDestination || document.url == nil && (boundDraft == nil || anchor == nil)
        guard let targetURL = needsPanel ? await chooseSaveURL(document) : document.url ?? boundDraft else { return false }
        var format = document.format
        if format.lineEnding == .mixed {
            guard let ending = await chooseLineEnding() else { return false }
            format.lineEnding = ending
        }
        do {
            // A name given to napu may point into folders that do not exist yet. They are made just before the write,
            // and only below the folder the draft found when it opened.
            let draftAnchor = needsPanel ? nil : anchor
            // The tab's own file, even when its path is now spelled differently: renamed by case, or replaced by a link.
            let ownFile = document.url != nil && !needsPanel
            let baseline = ownFile ? document.baseline : nil
            // A file deleted on disk, possibly with its folder, is written again only on the device it was on: the
            // empty mount point of a disk that is away is a folder on the startup disk (AGENTS.md, “Threat model”).
            let deletedFileDevice = baseline?.version.identity.device
            let deletedFileVolume = baseline?.volumeUUID
            guard await files.responds(targetURL) else { throw DocumentError.volumeNotResponding }
            if let sandbox, !(await sandbox.authorizeFolder(for: targetURL, action: "save", in: window, using: files)) { return false }
            let (canonical, actual, precondition) = try await files.perform { () -> (URL, FileVersion?, WritePrecondition) in
                let canonical = FileStore.canonical(targetURL)
                let current = try FileStore.version(canonical)
                if needsPanel {
                    return (canonical, current, FileStore.replacementPrecondition(at: canonical, current: current))
                }
                // The file at the path is the tab's if it holds the tab's bytes, on whatever volume: the save hashes
                // the file it displaces and puts it back otherwise (AGENTS.md, “Threat model”).
                if ownFile, current != nil, let baseline { return (canonical, current, baseline.precondition) }
                // A deleted file or a path named on the command line: a file that appears there before the write,
                // under any spelling the file system treats as the same name, triggers a conflict.
                return (canonical, current, WritePrecondition.absent)
            }
            let identity = actual?.identity
            guard matching(url: canonical, identity: identity, excluding: document.id) == nil,
                  !tabs.documents.contains(where: { $0.id != document.id && $0.url == nil && $0.draftURL == targetURL }),
                  !destinationPaths.contains(canonical),
                  identity.map({ !destinationIdentities.contains($0) }) ?? true else {
                await alert("File Is Already Open", "Choose a different destination to save this tab.")
                return false
            }
            destinationPaths.insert(canonical)
            if let identity { destinationIdentities.insert(identity) }
            defer {
                destinationPaths.remove(canonical)
                if let identity { destinationIdentities.remove(identity) }
            }
            let revision = document.revision
            let snapshot = document.text
            let requestedFormat = format
            // While an input method composes, the text is saved as shown and left alone: cleanup edits would move the
            // composition's marked range.
            let composing = document.editor?.isComposing == true
            let trims = !composing && !document.simplified && saveCleanup.trimsTrailingWhitespace
                && Self.language(of: document, savedAt: canonical) != .markdown
            let newline = !composing && !document.simplified && saveCleanup.endsWithNewline
            // A file deleted on disk comes back with the permissions it had, not the default ones.
            let permissions = ownFile ? document.savedVersion?.permissions : nil
            let saved = try await files.perform {
                let edits = trims || newline ? TextTransforms.cleanupEdits(in: snapshot, trimsTrailingWhitespace: trims, endsWithNewline: newline) : []
                let text = edits.isEmpty ? snapshot : TextTransforms.applying(edits, to: snapshot)
                let data = try FileCodec.encode(text, as: requestedFormat)
                let created: [URL]
                if let draftAnchor {
                    // The draft's path as written: its anchor folder is a spelling of that path, links included.
                    created = try FileStore.createFolders(for: targetURL, anchoredAt: draftAnchor)
                } else if ownFile, precondition.isAbsent, let deletedFileDevice {
                    created = try FileStore.createFolders(for: canonical, onDevice: deletedFileDevice, volumeUUID: deletedFileVolume)
                } else {
                    created = []
                }
                let version: FileVersion
                do {
                    version = try FileStore.save(data, at: canonical, precondition: precondition, permissions: permissions)
                } catch {
                    FileStore.removeEmptyFolders(created)
                    throw error
                }
                return (version: version, volumeUUID: FileStore.volumeUUID(at: canonical),
                        fingerprint: Data(SHA256.hash(data: data)), digest: Self.digest(text),
                        length: text.utf16.count, edits: edits, language: Language.detect(fileName: canonical.lastPathComponent, text: text))
            }
            // A successful write can still be followed by newer live edits. Apply cleanup only to the revision it describes.
            let cleanRevision: Int?
            if saved.edits.isEmpty {
                cleanRevision = revision
            } else if document.revision == revision {
                // A composition that began during the write keeps the cleanup out; the tab then stays unsaved.
                if let editor = document.editor {
                    cleanRevision = withQuitFreezeLifted(document) { editor.apply(saved.edits, name: "Clean Up Whitespace") }
                        ? document.revision : nil
                } else {
                    document.applyToStoredText(saved.edits)
                    cleanRevision = document.revision
                }
            } else {
                cleanRevision = nil
            }
            document.url = canonical
            document.fileAccess = nil
            notesRecentFile?(canonical)
            // Piped input saved to a file no longer needs its temporary copy.
            if let input = inputsAwaitingRecovery.removeValue(forKey: document.id) {
                Task { try? await files.perform { Self.removeInput(input) } }
            }
            document.draftName = nil
            document.draftFolder = nil
            document.draftFolderAnchor = nil
            document.adopt(DiskBaseline(version: saved.version, format: format, fingerprint: saved.fingerprint,
                                        textDigest: Data(saved.digest), textLength: saved.length, volumeUUID: saved.volumeUUID))
            document.cleanRevision = cleanRevision
            document.format = format
            document.detectedLanguage = saved.language
            observe(document)
            update?(.layout)
            commitRecovery()
            return true
        } catch DocumentError.hardLinkedFile {
            let reply = await ask("File Has Multiple Hard Links", DocumentError.hardLinkedFile.localizedDescription,
                                  ["Save As…", "Cancel"])
            document.busy = false
            if reply == .alertFirstButtonReturn { return await save(document, choosesDestination: true) }
            return false
        } catch DocumentError.draftLocationChanged {
            let reply = await ask("Folder Changed", DocumentError.draftLocationChanged.localizedDescription,
                                  ["Save As…", "Keep Edits"])
            document.busy = false
            if reply == .alertFirstButtonReturn { return await save(document, choosesDestination: true) }
            return false
        } catch DocumentError.changedOnDisk {
            let reply: NSApplication.ModalResponse
            if document.url != nil && !needsPanel {
                document.externalChange = true
                reply = await ask("File Changed on Disk", DocumentError.changedOnDisk.localizedDescription, ["Save As…", "Keep Edits", "Reload…"])
            } else {
                // A tab without a file has nothing to reload: something else now occupies the path it was going to take.
                reply = await ask("File Already Exists", "“\(targetURL.lastPathComponent)” appeared in “\(targetURL.deletingLastPathComponent().path)” "
                                  + "after this tab was opened. Choose another name to save the tab.", ["Save As…", "Keep Edits"])
            }
            document.busy = false
            if reply == .alertFirstButtonReturn { return await save(document, choosesDestination: true) }
            if reply == .alertThirdButtonReturn, document.url != nil { await reload(document) }
            return false
        } catch {
            await alert("Could Not Save \(document.title)", error.localizedDescription)
            return false
        }
    }

    /// The language a tab will have once saved at `url`, which decides whether Markdown's trailing spaces stay.
    static func language(of document: DocumentModel, savedAt url: URL) -> Language {
        document.manualLanguage ?? .detect(fileName: url.lastPathComponent, text: document.textSample())
    }

    func reloadActive() {
        guard !quitting, let document = tabs.active else { return }
        Task { if !quitting { await reload(document) } }
    }

    func reopenActive() {
        guard !quitting, let document = tabs.active, document.isText, let url = document.url else { return }
        Task {
            if !quitting, let encoding = await chooseEncoding(for: url.lastPathComponent), !quitting {
                await reload(document, encoding: encoding)
            }
        }
    }

    private func reload(_ document: DocumentModel, encoding: TextEncoding? = nil) async {
        guard let url = document.url, !document.busy else { return }
        document.busy = true
        defer { document.busy = false; check(document) }
        let revision = document.revision
        if document.dirty {
            let reply = await ask("Reload “\(document.title)”?", "Reloading will discard local edits in this tab.", ["Cancel", "Reload"])
            guard reply == .alertSecondButtonReturn, revision == document.revision else { return }
        }
        do {
            // Detect the encoding again, falling back to the saved one: the file may have been converted elsewhere.
            let savedEncoding = document.isText ? document.savedFormat?.encoding : nil
            guard await files.responds(url) else { throw DocumentError.volumeNotResponding }
            // Reload shows the file now at the tab's path, whichever disk holds it: the person asked for its bytes.
            guard let file = try await load(url, encoding: encoding, fallback: savedEncoding, detectsPreviews: encoding == nil,
                                            action: "Reload") else { return }
            let unchanged = try await files.read {
                let current = try FileStore.version(file.url)
                if let fingerprint = file.fingerprint {
                    return Self.matchesDiskContents(file.url, current: current, saved: file.version, fingerprint: fingerprint)
                }
                return current?.matchesDataAttributes(file.version) == true
            }
            guard unchanged else {
                throw DocumentError.changedOnDisk
            }
            guard revision == document.revision else {
                await alert("Reload Canceled", "This tab received new edits while the file was being read.")
                return
            }
            switch file {
            case .text(let file, let digest):
                let position = document.position
                document.replace(with: file, digest: digest)
                document.position = position
            case .image(let file):
                document.replace(with: file)
            case .media(let file):
                document.replace(with: file)
            }
            observe(document)
            update?(.layout)
            commitRecovery()
        } catch let error as DocumentError where encoding == nil && error.asksForEncoding {
            document.busy = false
            if let explicit = await chooseEncoding(for: document.title) { await reload(document, encoding: explicit) }
        } catch {
            await alert("Could Not Reload \(document.title)", error.localizedDescription)
        }
    }

    private func matching(url: URL, identity: FileIdentity?, excluding: UUID? = nil) -> DocumentModel? {
        tabs.documents.first { document in
            document.id != excluding && (document.url == url || (identity != nil && document.observedVersion?.identity == identity))
        }
    }

    /// A clean tab whose path an earlier restored tab already has; one path is one tab.
    private static func alreadyRestored(_ model: DocumentModel,
                                        among restored: [(index: Int, document: DocumentModel)]) -> Bool {
        guard let url = model.url, !model.dirty else { return false }
        return restored.contains { $0.document.url == url }
    }

    private func load(_ url: URL, encoding: TextEncoding? = nil, fallback: TextEncoding? = nil, detectsPreviews: Bool = true,
                      action: String) async throws -> LoadedDocument? {
        let store = files
        var mediaError: MediaOpenError?
        if detectsPreviews, FileStore.hasMediaExtension(url) {
            do { return .media(try await store.withReadDeadline { try await store.loadMedia(url) }) }
            catch let error as MediaOpenError { mediaError = error }
        }
        do {
            if detectsPreviews, let image = try await store.read({ try FileStore.loadImage(url) }) { return .image(image) }
            guard let version = try await store.read({ try FileStore.version(url) }) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            let sizeCost = EditingCost(lines: 0, longestLine: 0, bytes: version.size)
            let name = url.lastPathComponent
            if sizeCost.exceedsMemoryBudget,
               await confirmCost(sizeCost, name: name, action: action, beforeReading: true) == false { return nil }
            let (file, digest) = try await store.read {
                let file = try store.loadText(url, encoding: encoding, fallback: fallback, expected: version)
                return (file, ReadActivity.computing { Self.digest(file.decoded.text) })
            }
            guard await accepts(file.cost, name: name, action: action, confirmedFileSize: sizeCost.exceedsMemoryBudget) else { return nil }
            return .text(file, digest)
        } catch let textError as DocumentError {
            switch textError {
            case .encodingRequired, .binary:
                if let mediaError { throw mediaError }
                if detectsPreviews {
                    do { return .media(try await store.withReadDeadline { try await store.loadMedia(url) }) }
                    catch is MediaOpenError { }
                }
            default: break
            }
            throw textError
        }
    }

    private func makeDocument(_ loaded: LoadedDocument, restoring entry: SessionTab? = nil) -> DocumentModel {
        let id = entry?.id ?? UUID()
        switch loaded {
        case .text(let file, let digest):
            let baseline = DiskBaseline(version: file.version, format: file.decoded.format, fingerprint: file.fingerprint,
                                        textDigest: digest.map { Data($0) }, textLength: file.index.length,
                                        volumeUUID: file.volumeUUID)
            return DocumentModel(id: id, text: file.decoded.text, url: file.url, baseline: baseline, format: file.decoded.format,
                                 position: entry?.position ?? EditorPosition(), manualLanguage: entry?.language,
                                 highlighting: entry?.highlighting ?? true, simplified: file.simplified,
                                 wrapsLines: file.wrapsLines, index: file.index, showsMarkdownPreview: entry?.markdownPreview == true)
        case .image(let file):
            let baseline = DiskBaseline(version: file.version, format: FileFormat())
            return DocumentModel(id: id, url: file.url, baseline: baseline, preview: .image(file.pixels))
        case .media(let file):
            let baseline = DiskBaseline(version: file.version, format: FileFormat())
            return DocumentModel(id: id, url: file.url, baseline: baseline, preview: .media(file.details))
        }
    }

    /// Returns `nil` when the person declines to open a costly tab.
    private func restore(_ entry: SessionTab) async throws -> DocumentModel? {
        let backupOnly = entry.snapshotWasClean == true
        if let url = entry.url, backupOnly || entry.snapshot == nil {
            guard entry.snapshot != nil else { return try await restoreFile(entry, at: url) }
            // A clean tab's recovery copy is only a fallback for an unavailable original. Opening the original first
            // also keeps a missing or altered backup from hiding a perfectly readable file at the tab's path.
            do {
                return try await restoreFile(entry, at: url)
            } catch {
                // An unreadable original can still be present in stat. Use the local copy without trying that
                // file again: another read used to keep the tab out of the window despite an intact backup.
            }
        }
        if let snapshot = entry.snapshot {
            // The recovery copy is on the local disk. A large one takes as long as it takes; giving up on it would keep
            // unsaved text out of reach on every launch.
            let version = try await session.snapshotVersion(snapshot)
            let sizeCost = EditingCost(lines: 0, longestLine: 0, bytes: version.size)
            let name = Self.recoveryName(entry)
            if sizeCost.exceedsMemoryBudget,
               await confirmCost(sizeCost, name: name, action: "Restore", beforeReading: true) == false { return nil }
            let text = try await session.readSnapshot(snapshot, expected: version, digest: entry.snapshotDigest)
            let (index, cost) = try await files.perform {
                let index = LineIndex(text)
                return (index, EditingCost(lines: index.starts.count, longestLine: index.longestLine, bytes: sizeCost.bytes))
            }
            guard await accepts(cost, name: name, action: "Restore", confirmedFileSize: sizeCost.exceedsMemoryBudget) else { return nil }
            // The baseline comes back whole, so an unsaved encoding change stays unsaved and Undo can find the saved text.
            let document = DocumentModel(id: entry.id, text: text, url: entry.url, draftName: entry.draftName,
                                         baseline: entry.restoredBaseline,
                                         format: entry.format, position: entry.position, manualLanguage: entry.language,
                                         highlighting: entry.highlighting, simplified: cost.bytes > FileStore.standardSize,
                                         wrapsLines: cost.longestLine > FileStore.wrapLineLength, index: index, snapshot: entry.snapshot,
                                         showsMarkdownPreview: entry.markdownPreview == true)
            // The file is compared with the baseline by the background check that `start` begins for every restored
            // tab, so a disk that does not respond cannot hold up text that is already here.
            document.observedVersion = nil
            document.draftFolder = entry.url == nil ? entry.draftFolder : nil
            document.draftFolderAnchor = entry.url == nil ? entry.draftFolderAnchor : nil
            return document
        }
        let document = DocumentModel(id: entry.id, draftName: entry.draftName)
        document.draftFolder = entry.draftFolder
        document.draftFolderAnchor = entry.draftFolderAnchor
        return document
    }

    /// A clean tab opens the file now at its path, whichever disk holds it and whatever it holds: it has no edits,
    /// so this is the same as opening the file again (AGENTS.md, “Tabs at launch”).
    private func restoreFile(_ entry: SessionTab, at url: URL) async throws -> DocumentModel? {
        guard await respondsWhileOpening(url) else { throw DocumentError.volumeNotResponding }
        guard let file = try await load(url, fallback: entry.format.encoding, action: "Open") else { return nil }
        return try await restoredDocument(file, restoring: entry)
    }

    private func accepts(_ cost: EditingCost, name: String, action: String, confirmedFileSize: Bool) async -> Bool {
        guard cost.exceedsLimits || (cost.exceedsMemoryBudget && !confirmedFileSize) else { return true }
        return await confirmCost(cost, name: name, action: action)
    }

    private func confirmCost(_ cost: EditingCost, name: String, action: String, beforeReading: Bool = false) async -> Bool {
        if let confirmsSlowFile { return await confirmsSlowFile(name, cost) }
        let alert = NSAlert()
        let highRisk = cost.mayFreeze || cost.exceedsMemoryBudget
        alert.alertStyle = highRisk ? .critical : .warning
        alert.messageText = beforeReading ? "High Memory Use for “\(name)”" : "\(EditingCost.appName) May Be Slow with “\(name)”"
        alert.informativeText = beforeReading
            ? "Editing this file can use about \(cost.formattedMemory), more than half of this Mac’s memory."
            : cost.explanation
        let proceed = alert.addButton(withTitle: "\(action) Anyway")
        let decline = alert.addButton(withTitle: action == "Restore" ? "Later" : "Cancel")
        decline.keyEquivalent = "\u{1b}"
        if highRisk {
            proceed.keyEquivalent = ""
            alert.window.defaultButtonCell = nil
            alert.window.initialFirstResponder = decline
        }
        let response = if let window { await alert.beginSheetModal(for: window) } else { alert.runModal() }
        return response == .alertFirstButtonReturn
    }

    private func observe(_ document: DocumentModel) {
        guard let url = document.url else { return }
        document.observationTask?.cancel()
        document.observation = nil
        let notify: @Sendable () -> Void = { [weak self, weak document] in
            MainActor.assumeIsolated {
                guard let self, let document, document.url == url, self.tabs.document(document.id) === document else { return }
                self.check(document)
            }
        }
        check(document)
        let store = files
        document.observationTask = Task { [weak self, weak document] in
            guard let observation = try? await store.inspect({ FileObservation(url: url, notify: notify) }),
                  !Task.isCancelled, let document, document.url == url else { return }
            document.observation = observation
            self?.check(document)
        }
    }

    /// Looks at the file 120 ms after the first of a burst of file system events. Later events in the burst do not
    /// postpone the check, so a folder where files keep appearing cannot hold it off forever.
    private func check(_ document: DocumentModel) {
        guard !document.busy, !document.checkPending, let url = document.url else { return }
        document.checkPending = true
        document.checkTask = Task { [weak self, weak document] in
            do {
                try await Task.sleep(for: .milliseconds(120))
                guard let self, let document else { return }
                document.checkPending = false
                guard !document.busy, document.url == url else { return }
                let observed = document.observedVersion
                let saved = document.savedVersion
                let fingerprint = document.baseline?.fingerprint
                let isText = document.isText
                let baseline = document.baseline
                // Whatever disk is at the path, its file is compared with the tab's bytes (AGENTS.md, “Threat model”).
                // This only decides what the tab shows; a save compares the bytes again.
                let result = try await files.inspect { () -> (current: FileVersion?, matches: Bool)? in
                    let current = try FileStore.version(url)
                    guard current != observed else { return nil }
                    let matches = if isText {
                        Self.matchesDiskContents(url, current: current, saved: saved, fingerprint: fingerprint,
                                                 checkingBytesUpTo: FileStore.standardSize)
                    } else {
                        current?.matchesDataAttributes(saved) == true
                    }
                    return (current, matches)
                }
                guard !Task.isCancelled, !document.busy, document.url == url else { return }
                // A queued comparison may finish after the tab adopted a new fingerprint or volume with the same
                // FileVersion. Applying that result would bind the newer baseline to bytes it never compared.
                guard document.observedVersion == observed, document.baseline == baseline else { check(document); return }
                guard let (current, matches) = result else { return }
                let identityChanged = current?.identity != observed?.identity
                let wasDirty = document.dirty
                document.observedVersion = current
                if matches, let current { document.adoptVersion(current) }
                document.externalChange = !matches
                if identityChanged { observe(document) }
                update?(wasDirty != document.dirty ? .layout : .status)
                // A file deleted on disk leaves its text only in this tab, so the session copy is written at once.
                if wasDirty != document.dirty { scheduleRecovery(after: .zero) }
            } catch { return }
        }
    }

    func volumeMounted() {
        for document in tabs.documents where document.url != nil && document.observedVersion == nil {
            observe(document)
            check(document)
            // A tab restored from its clean copy while the file was away is clean again once the text matches.
            verifyClean(document)
        }
    }

    private func cancelCheck(_ document: DocumentModel) {
        document.checkTask?.cancel()
        document.checkTask = nil
        document.checkPending = false
    }

    nonisolated private static func matchesDiskContents(_ url: URL, current: FileVersion?, saved: FileVersion?, fingerprint: Data?,
                                                        checkingBytesUpTo limit: Int = .max) -> Bool {
        guard let current, let saved else { return false }
        if current.matchesVersion(saved), FileStore.hasReliableModificationTimes(at: url) { return true }
        guard let fingerprint, current.size == saved.size, current.size <= limit else { return false }
        // Spotlight or Launch Services may touch the file while it is read; that is not a change of contents.
        return (try? FileStore.retryingMetadataChanges { attempt in
            guard let latest = attempt == 0 ? current : try FileStore.version(url), latest.size == saved.size else { return false }
            return try FileStore.fingerprint(of: url, expected: latest) == fingerprint
        }) ?? false
    }

    /// Waits for Undo or Redo to settle, then hashes the text once to see whether it is back to the saved state.
    private func verifyClean(_ document: DocumentModel) {
        document.verifyTask?.cancel()
        let revision = document.revision
        document.verifyTask = Task { [weak self, weak document] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, let document, document.revision == revision else { return }
            let text = document.text
            let digest = try? await files.perform { Self.digest(text) }
            guard document.revision == revision, let digest, Data(digest) == document.baseline?.textDigest else { return }
            document.cleanRevision = revision
            update?(.layout)
            scheduleRecovery()
        }
    }

    nonisolated private static func digest(_ text: String) -> SHA256.Digest {
        var text = text
        var hash = SHA256()
        text.withUTF8 { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        return hash.finalize()
    }

    /// Writes the session after `delay`, unless a write is already due sooner. A sooner request replaces a later one,
    /// so a large draft waiting its turn does not hold back edits in other tabs.
    private func scheduleRecovery(after delay: Duration = .milliseconds(500)) {
        guard !restoring, !quitting, persistenceAvailable else { return }
        let deadline = max(ContinuousClock.now + delay, recoveryBackoffUntil ?? .now)
        if recoveryTimer != nil, let pending = recoveryDeadline, pending <= deadline { return }
        recoveryTimer?.cancel()
        recoveryDeadline = deadline
        recoveryTimer = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            recoveryTimer = nil
            recoveryDeadline = nil
            commitRecovery()
        }
    }

    private func commitRecovery(force: Bool = false, preserveText: Set<UUID> = [], completion: ((Bool) -> Void)? = nil) {
        recoveryTimer?.cancel()
        recoveryTimer = nil
        recoveryDeadline = nil
        guard !restoring, persistenceAvailable else { completion?(false); return }
        if let completion { recoveryCompletion = RecoveryCompletion(preserveText: preserveText, answer: completion) }
        if recoveryInFlight {
            recoveryNeedsWrite = true
            return
        }
        recoveryInFlight = true
        let documents = tabs.documents
        let now = ContinuousClock.now
        let current = documents.map { document in
            document.recoveryEntry(at: now, force: force, preserveText: recoveryCompletion?.preserveText.contains(document.id) == true)
        }
        recoveryRetry = current.compactMap(\.retry).min()
        let entries = current.map { (tab: $0.tab, text: $0.text) }
        let draft = SessionDraft(active: tabs.activeID, entries: entries, workspace: tabs.workspace)
        let inputs = entries.compactMap { entry -> (UUID, PendingInput)? in
            guard entry.text != nil, let input = inputsAwaitingRecovery[entry.tab.id] else { return nil }
            return (entry.tab.id, input)
        }
        session.write(draft) { [weak self] result in
            let committed: [UUID]
            if case .success = result {
                committed = inputs.map { id, input in
                    Self.removeInput(input)
                    return id
                }
            } else {
                committed = []
            }
            let runLoop = CFRunLoopGetMain()
            let modes = [RunLoop.Mode.common.rawValue, RunLoop.Mode.modalPanel.rawValue] as CFArray
            CFRunLoopPerformBlock(runLoop, modes) {
                MainActor.assumeIsolated { self?.recoveryFinished(result, committedInputs: committed) }
            }
            CFRunLoopWakeUp(runLoop)
        }
    }

    /// Deletes piped input that is safely elsewhere now. A Finder tag may have changed its metadata, but not its bytes.
    nonisolated private static func removeInput(_ input: PendingInput) {
        guard (try? FileStore.version(input.url))?.matchesDataAttributes(input.version) == true else { return }
        _ = unlink(input.url.path)
    }

    private func recoveryFinished(_ result: Result<Void, Error>, committedInputs: [UUID]) {
        recoveryInFlight = false
        for id in committedInputs { inputsAwaitingRecovery.removeValue(forKey: id) }
        let error: Error?
        switch result {
        case .success: error = nil
        case .failure(let failure): error = failure
        }
        recoveryError = error?.localizedDescription
        if error != nil { tabs.documents.forEach { $0.forgetPersistedSnapshot() } }
        recoveryFailures = error == nil ? 0 : recoveryFailures + 1
        // Wait longer after each failed write (2 s, 4 s … 1 min), so a full disk is not hammered.
        recoveryBackoffUntil = error == nil ? nil : .now + .seconds(min(60, 1 << min(recoveryFailures, 6)))
        if let storeError = error as? SessionStoreError, case .snapshotsMissing(let missing) = storeError {
            // Every tab has its text here, so a copy that went away is written again, under a fresh name if a
            // symlink or directory occupied the old one.
            tabs.documents.forEach { $0.discardUnusableSnapshot(in: missing) }
            // Write it now instead of after the wait: quitting is waiting for this answer. Only once in a row.
            if recoveryFailures == 1 { recoveryNeedsWrite = true }
        }
        update?(.status)
        continueRecovery(after: error)
    }

    /// Writes again if that was asked for meanwhile, or answers whoever waits for this write, such as ⌘Q.
    private func continueRecovery(after error: Error?) {
        if recoveryNeedsWrite {
            recoveryNeedsWrite = false
            commitRecovery(force: recoveryCompletion != nil)
        } else {
            if recoveryCompletion == nil {
                // Try a failed write again once the wait is over.
                if recoveryFailures > 0 { scheduleRecovery(after: .zero) }
                if let retry = recoveryRetry { scheduleRecovery(after: retry) }
            }
            let completion = recoveryCompletion?.answer
            recoveryCompletion = nil
            completion?(error == nil)
        }
    }

    var statusNotice: String? {
        guard let recoveryError else { return fileNotice }
        if let id = tabs.activeID, let input = inputsAwaitingRecovery[id] { return "Recovery unavailable. Input kept at \(input.url.path)" }
        return "Recovery unavailable: \(recoveryError)"
    }

    /// Probe the folder every file there must traverse. A lexical mount prefix can lead to another disk through a link.
    private func respondsWhileOpening(_ url: URL) async -> Bool {
        let directory = url.deletingLastPathComponent().standardizedFileURL
        if silentDirectories.contains(directory) { return false }
        guard await files.responds(directory, followingLinks: true) else {
            silentDirectories.insert(directory)
            return false
        }
        return true
    }

    /// Moves recovery copies that this launch does not restore into a folder beside the session, and says where.
    /// Their tabs leave the session; the next write would otherwise delete copies no tab names.
    private func setAsideCopies(_ entries: [SessionTab], prefix: String, reason: String) async -> String? {
        let ids = Set(entries.compactMap(\.snapshot))
        guard !ids.isEmpty else { return nil }
        let names = entries.map(Self.recoveryName).joined(separator: ", ")
        do {
            let aside = try await session.setAside(snapshots: ids, prefix: prefix)
            return "\(names) left the session: \(reason)."
                + (aside.folder.map { " The copies were moved to “\($0.lastPathComponent)” in the recovery folder." } ?? "")
        } catch {
            return "\(names) left the session: \(reason). The copies could not be moved aside, and stay in “Snapshots” "
                + "in the recovery folder. \(error.localizedDescription)"
        }
    }

    nonisolated private static func recoveryName(_ tab: SessionTab) -> String {
        tab.url?.lastPathComponent ?? tab.draftName ?? "Untitled"
    }

    private func reportUnavailable(_ name: String) {
        fileNotice = "\(name) could not be opened. Its volume did not respond."
        update?(.status)
    }

    var canRequestQuit: Bool { quitBlocker == nil }

    /// Why Napu cannot quit right now, to tell the person instead of ignoring ⌘Q.
    var quitBlocker: String? {
        if restoring { return "Napu is still restoring the previous session." }
        if loading > 0 {
            return "Napu is still opening a file."
        }
        // A notice on the window does not stop quitting; a question about a tab, a save or a rename does.
        if !closing.isEmpty || tabs.documents.contains(where: \.busy) {
            // A close checks the disk for a second before it shows anything.
            return window?.attachedSheet == nil && NSApp.modalWindow == nil
                ? "Napu is still closing a tab or saving a file. Try again in a moment."
                : "Finish or cancel the dialog in the Napu window first."
        }
        return nil
    }

    func requestQuit(_ answer: @escaping (Bool) -> Void) {
        guard !quitting, canRequestQuit else { answer(false); return }
        quitting = true
        for document in tabs.documents { freezeEditingIfQuitting(document) }
        guard persistenceAvailable else {
            // Another copy of Napu keeps the recovery folder, so there is no session to hold unsaved text.
            // Each unsaved tab asks, as in any document app, and with nothing unsaved Napu just quits.
            Task {
                let approved = await confirmClosing(tabs.documents, focusing: true)
                if approved {
                    // Every unsaved tab was saved or deliberately discarded, so copies of piped input can go.
                    let inputs = Array(inputsAwaitingRecovery.values)
                    inputsAwaitingRecovery.removeAll()
                    // Beside the file queue, which a volume that stopped responding may hold.
                    if !inputs.isEmpty { _ = try? await files.inspect { inputs.forEach(Self.removeInput) } }
                } else {
                    quitCanceled()
                }
                answer(approved)
            }
            return
        }
        Task {
            // Keep copies of recently deleted files and of any files the check could not verify before its deadline.
            let targets = fileCheckTargets(in: tabs.documents)
            let checked = await checkForMissingFiles(targets)
            markMissingFiles(targets.filter { checked[$0.id] == true })
            let unverified = Set(targets.filter { checked[$0.id] == nil }.map(\.id))
            commitQuitRecovery(preserveText: unverified, answer)
        }
    }

    /// Waits for `work`, but no longer than `limit`; the work itself may finish later.
    static func waitAtMost(_ limit: Duration, _ work: @escaping @MainActor () async -> Void) async {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
            func resume() {
                let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    defer { continuation = nil }
                    return continuation
                }
                pending?.resume()
            }
        }
        await withCheckedContinuation { continuation in
            let once = Once(continuation)
            Task { @MainActor in
                await work()
                once.resume()
            }
            Task {
                try? await Task.sleep(for: limit)
                once.resume()
            }
        }
    }

    private func quitCanceled() {
        quitting = false
        for document in tabs.documents {
            if let editable = editabilityBeforeQuit[document.id] { document.editor?.setEditable(editable) }
        }
        editabilityBeforeQuit.removeAll()
        let batches = opensDuringQuit
        opensDuringQuit.removeAll()
        enqueueOpens(batches)
    }

    private func commitQuitRecovery(preserveText: Set<UUID>, _ answer: @escaping (Bool) -> Void) {
        let revisions = Dictionary(uniqueKeysWithValues: tabs.documents.map { ($0.id, $0.revision) })
        commitRecovery(force: true, preserveText: preserveText) { [weak self] success in
            guard let self else { answer(false); return }
            if success {
                if self.tabs.documents.contains(where: { revisions[$0.id] != $0.revision }) {
                    self.commitQuitRecovery(preserveText: preserveText, answer)
                } else {
                    answer(true)
                }
                return
            }
            let alert = NSAlert()
            alert.messageText = "Could Not Save the Session"
            alert.informativeText = "Save open changes to files before quitting, or quit without a new recovery snapshot."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Quit Anyway")
            let quits = alert.runModal() == .alertSecondButtonReturn
            if !quits {
                self.quitCanceled()
                self.scheduleRecovery(after: .seconds(2))
            }
            answer(quits)
        }
    }

    func freezeEditingIfQuitting(_ document: DocumentModel) {
        guard quitting, let editor = document.editor else { return }
        if editabilityBeforeQuit[document.id] == nil { editabilityBeforeQuit[document.id] = editor.isEditable }
        editor.setEditable(false)
    }

    /// Runs an edit Napu makes itself while quitting has frozen the editor. When another copy of Napu holds the
    /// recovery folder, quitting asks about each unsaved tab and "Save" saves it there and then. The frozen editor
    /// refused the whitespace cleanup that the save had already written to the file, so the tab stayed unsaved, the
    /// question counted as declined and quitting was canceled without a word, on every ⌘Q. The person cannot type in
    /// between: this runs synchronously on the main thread.
    private func withQuitFreezeLifted<T>(_ document: DocumentModel, _ edit: () -> T) -> T {
        guard quitting, let editor = document.editor, !editor.isEditable, editabilityBeforeQuit[document.id] == true else { return edit() }
        editor.setEditable(true)
        defer { editor.setEditable(false) }
        return edit()
    }

    private func chooseSaveURL(_ document: DocumentModel) async -> URL? {
        guard let window, window.attachedSheet == nil else { return nil }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = document.title
        panel.directoryURL = document.url?.deletingLastPathComponent() ?? document.draftFolder
        panel.canCreateDirectories = true
        return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
    }

    private func chooseEncoding(for name: String) async -> TextEncoding? {
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 220, height: 26))
        picker.addItems(withTitles: TextEncoding.allCases.map(\.rawValue))
        let response = await ask("Open “\(name)” with Encoding", "Choose the encoding for this text file. Cancel if the file contains binary data.",
                                 ["Open", "Cancel"], accessory: picker)
        return response == .alertFirstButtonReturn ? TextEncoding.allCases[picker.indexOfSelectedItem] : nil
    }

    private func chooseLineEnding() async -> LineEnding? {
        let endings: [LineEnding] = [.lf, .crlf, .cr]
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 220, height: 26))
        picker.addItems(withTitles: endings.map(\.rawValue))
        let response = await ask("Mixed Line Endings", "Saving will convert all line endings to the selected format.", ["Save", "Cancel"], accessory: picker)
        return response == .alertFirstButtonReturn ? endings[picker.indexOfSelectedItem] : nil
    }

    private func alert(_ title: String, _ details: String) async {
        _ = await ask(title, details, ["OK"])
    }

    private func ask(_ title: String, _ details: String, _ options: [String], accessory: NSView? = nil,
                     initialFirstResponder: NSView? = nil) async -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details
        alert.accessoryView = accessory
        options.forEach { alert.addButton(withTitle: $0) }
        if let initialFirstResponder { alert.window.initialFirstResponder = initialFirstResponder }
        if let window { return await alert.beginSheetModal(for: window) }
        return alert.runModal()
    }
}
