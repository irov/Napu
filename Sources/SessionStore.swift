import Darwin
import Foundation
import CryptoKit

struct EditorPosition: Codable, Equatable, Sendable {
    var location = 0
    var length = 0
    var scrollX = 0.0
    var scrollY = 0.0

    var range: NSRange { NSRange(location: location, length: length) }
}

struct SessionTab: Codable, Sendable {
    let id: UUID
    let url: URL?
    /// The baseline's version and fingerprint, kept beside `baseline` so an older Napu can still read the session.
    let version: FileVersion?
    /// The format the tab saves with, which may differ from the file's while it has unsaved changes.
    let format: FileFormat
    let position: EditorPosition
    let language: Language?
    let highlighting: Bool
    let snapshot: UUID?
    /// SHA-256 of the local recovery copy. Unlike the saved file's fingerprint, this also covers unsaved text.
    var snapshotDigest: Data? = nil
    var draftName: String? = nil
    var markdownPreview: Bool? = nil
    /// The folder of a file `napu` named that did not exist yet; the first save writes the file there.
    var draftFolder: URL? = nil
    /// The closest existing folder above that file when its tab opened. Sessions written before it have none, and
    /// their drafts ask where to save (AGENTS.md, “CLI drafts for missing files”).
    var draftFolderAnchor: FolderAnchor? = nil
    var savedFingerprint: Data? = nil
    var baseline: DiskBaseline? = nil
    /// The disk check could not finish before quitting, so this snapshot is a backup of a clean tab.
    var snapshotWasClean: Bool? = nil
    /// App Sandbox file access for a tab opened with a user-selected URL.
    var fileBookmark: Data? = nil

    /// The file as the tab last knew it. Sessions written before `baseline` existed give only the version and the
    /// fingerprint, so their format is taken from the tab. Fields older sessions wrote about volumes are ignored.
    var restoredBaseline: DiskBaseline? {
        baseline ?? version.map { DiskBaseline(version: $0, format: format, fingerprint: savedFingerprint) }
    }
}

struct SessionManifest: Codable, Sendable {
    let schema: Int
    let active: UUID?
    let tabs: [SessionTab]
    var workspace: WorkspaceState? = nil
    /// Written by older versions for copies of tabs that left the session. Read for compatibility only: such files
    /// stay in Snapshots, because only a manifest that named a copy as a tab's may delete it.
    var preservedSnapshots: [UUID]? = nil
}

struct SessionDraft: Sendable {
    let active: UUID?
    let entries: [(tab: SessionTab, text: String?)]
    var workspace: WorkspaceState? = nil
}

struct RecoveryState: Sendable {
    let manifest: SessionManifest?
    /// Where an unreadable session was moved, so recovery can start over without deleting it.
    var setAside: URL? = nil
}

struct RestoredSession: Sendable {
    var active: UUID?
    var entries: [(tab: SessionTab, text: String?)] = []
}

struct SnapshotAside: Sendable {
    /// The new folder holding the moved copies, or nil when none of them was there any more.
    var folder: URL? = nil
    /// Every copy named, moved or already gone. Their tabs leave the session.
    var removed: Set<UUID> = []
}

enum SessionStoreError: LocalizedError {
    case inUse, missingSnapshot
    /// A recovery copy whose bytes are not the ones the session recorded for it, found when it is read at launch.
    case snapshotChanged(Set<UUID>)
    /// A write named recovery copies that are gone and gave no text for them. The previous manifest stays. The writer
    /// sends the text again under a new name (`DocumentModel.discardUnusableSnapshot`).
    case snapshotsMissing(Set<UUID>)

    var errorDescription: String? {
        switch self {
        case .inUse: "Another copy of Napu is using this recovery folder."
        case .missingSnapshot, .snapshotsMissing: "The recovery copy is missing."
        case .snapshotChanged: "Another program changed the recovery copy."
        }
    }
}

/// The recovery folder: `session.json` and one file per unsaved tab in `Snapshots`.
///
/// The folder belongs to this Napu (AGENTS.md, “Threat model”). `flock` keeps a second copy of Napu out, and nothing
/// else is expected to write here while Napu runs. So a write needs no rechecks between system calls:
/// - A copy is written once, under a name that changes with every edit (`DocumentModel.recordEdit`), through a
///   temporary file, fsync and rename. A copy already written by this process is not written or hashed again.
/// - `session.json` is replaced by one rename after every copy it names is on disk. A crash at any point leaves the
///   previous session or the new one, never a manifest naming a copy that was not written.
/// - After the commit, copies the previous manifest named and this one does not are deleted. Files no manifest names
///   stay (AGENTS.md, “Writing a session and cleaning up copies”).
/// Damage by another program is found when the copy is read at launch: its SHA-256 differs from the recorded one, and
/// `setAside(snapshots:)` moves it to `Changed Copies …` (AGENTS.md, “Unrecoverable draft copies”).
final class SessionStore: @unchecked Sendable {
    private struct Writer {
        let directory: Int32
        let marker: Int32

        func close() {
            Darwin.close(marker)
            Darwin.close(directory)
        }
    }

    private let directory: URL
    private let queue = DispatchQueue(label: "local.wonderland.N.session", qos: .utility)
    /// Runs just before `session.json` is replaced. Tests throw here to stand in for a crash before the commit.
    private let beforeManifestCommit: (() throws -> Void)?
    /// Runs after `session.json` is replaced, before old copies are deleted. Tests throw here to stand in for a crash
    /// after the commit.
    private let afterManifestCommit: (() throws -> Void)?
    private var writer: Writer?
    /// SHA-256 of each copy this process wrote, or read and verified, by file name. Used only on `queue`.
    private var known: [String: Data] = [:]
    /// Copies `setAside` could not move. Their tabs leave the session, so the next write would otherwise delete the only
    /// copy of their text as one the replaced manifest named. Kept out of cleanup; once a manifest without them is
    /// published, no later write names them for deletion either. Used only on `queue`.
    private var spared: Set<UUID> = []

    init(directory: URL, beforeManifestCommit: (() throws -> Void)? = nil, afterManifestCommit: (() throws -> Void)? = nil) {
        self.directory = directory
        self.beforeManifestCommit = beforeManifestCommit
        self.afterManifestCommit = afterManifestCommit
    }

    deinit { writer?.close() }

    private static let manifestName = "session.json"
    private static let snapshotsName = "Snapshots"
    private var snapshotsURL: URL { directory.appendingPathComponent(Self.snapshotsName, isDirectory: true) }
    private func fileName(_ id: UUID) -> String { id.uuidString + ".txt" }
    private func snapshotURL(_ id: UUID) -> URL { snapshotsURL.appendingPathComponent(fileName(id)) }

    /// Claims the folder and reads the session. A session this version cannot read (damaged, or written by a newer
    /// version) is moved into an "Unreadable" folder with its snapshots; otherwise recovery would stay off for good.
    func openForRecovery() async throws -> RecoveryState {
        try await perform {
            let folder = try self.claimWriter()
            guard let data = try self.contents(of: Self.manifestName, in: folder) else { return RecoveryState(manifest: nil) }
            if let manifest = self.decodedManifest(data) { return RecoveryState(manifest: manifest) }
            return RecoveryState(manifest: nil, setAside: try self.setAsideUnreadable(in: folder))
        }
    }

    /// DECISION — chosen by the project owner on 2026-11-23, recorded in AGENTS.md (“Unrecoverable draft copies”).
    /// Moves recovery copies that could not be restored, because another program changed them or they cannot be read,
    /// into a new folder beside the session. Their tabs leave the session; the copies stay for the person to open.
    /// `prefix` names the folder: "Changed Copies", or "Postponed Copies" for large drafts the person chose to restore later.
    func setAside(snapshots ids: Set<UUID>, prefix: String = "Changed Copies") async throws -> SnapshotAside {
        try await perform {
            do { return try self.moveAside(ids, prefix: prefix) }
            catch {
                self.spared.formUnion(ids)
                throw error
            }
        }
    }

    private func moveAside(_ ids: Set<UUID>, prefix: String) throws -> SnapshotAside {
        let folder = try claimWriter()
        var result = SnapshotAside(removed: ids)
        let snapshots = openat(folder, Self.snapshotsName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if snapshots < 0, errno == ENOENT { return result }
        guard snapshots >= 0 else { throw systemError }
        defer { Darwin.close(snapshots) }
        let present = ids.filter { isPresent(fileName($0), in: snapshots) }
        guard !present.isEmpty else { return result }
        let name = asideName(prefix)
        guard mkdirat(folder, name, 0o700) == 0 else { throw systemError }
        let aside = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard aside >= 0 else { throw systemError }
        defer { Darwin.close(aside) }
        for id in present {
            let file = fileName(id)
            known[file] = nil
            guard renameat(snapshots, file, aside, file) == 0 || errno == ENOENT else { throw systemError }
        }
        result.folder = directory.appendingPathComponent(name, isDirectory: true)
        return result
    }

    private func asideName(_ prefix: String) -> String {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        return "\(prefix) \(stamp)-\(UUID().uuidString.prefix(8))"
    }

    private func setAsideUnreadable(in folder: Int32) throws -> URL {
        let name = asideName("Unreadable")
        guard mkdirat(folder, name, 0o700) == 0 else { throw systemError }
        let aside = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard aside >= 0 else { throw systemError }
        defer { Darwin.close(aside) }
        // Snapshots move first. If the app stops in between, the unreadable manifest is still there and is set aside
        // again on the next launch; the other order would leave snapshots that no manifest names.
        guard renameat(folder, Self.snapshotsName, aside, Self.snapshotsName) == 0 || errno == ENOENT else { throw systemError }
        guard renameat(folder, Self.manifestName, aside, Self.manifestName) == 0 else { throw systemError }
        return directory.appendingPathComponent(name, isDirectory: true)
    }

    func snapshotVersion(_ id: UUID) async throws -> FileVersion {
        try await perform {
            guard let version = try FileStore.version(self.snapshotURL(id)) else { throw SessionStoreError.missingSnapshot }
            return version
        }
    }

    func readSnapshot(_ id: UUID, expected: FileVersion, digest: Data? = nil) async throws -> String {
        try await perform {
            do { return try self.readSnapshotFromDisk(id, expected: expected, digest: digest) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { throw SessionStoreError.missingSnapshot }
        }
    }

    func read() async throws -> RestoredSession {
        try await perform {
            let data: Data
            do { data = try Data(contentsOf: self.directory.appendingPathComponent(Self.manifestName)) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return RestoredSession() }
            let manifest = try JSONDecoder().decode(SessionManifest.self, from: data)
            guard manifest.schema == 1 else { throw CocoaError(.fileReadCorruptFile) }
            let entries = manifest.tabs.map { tab in
                (tab: tab, text: tab.snapshot.flatMap { try? self.readSnapshotFromDisk($0, digest: tab.snapshotDigest) })
            }
            return RestoredSession(active: manifest.active, entries: entries)
        }
    }

    func write(_ draft: SessionDraft, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async {
            completion(Result {
                let folder = try self.claimWriter()
                try self.writeToDisk(draft, in: folder)
            })
        }
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private var systemError: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private func readSnapshotFromDisk(_ id: UUID, expected: FileVersion? = nil, digest: Data? = nil) throws -> String {
        let data = try FileStore.readBytes(snapshotURL(id), expected: expected).data
        let actual = Data(SHA256.hash(data: data))
        // Other bytes, or bytes that are not the UTF-8 this store writes, are not the draft.
        guard digest == nil || digest == actual, let text = FileCodec.decodeUTF8(data) else {
            throw SessionStoreError.snapshotChanged([id])
        }
        known[fileName(id)] = actual
        return text
    }

    private func decodedManifest(_ data: Data?) -> SessionManifest? {
        guard let data, let manifest = try? JSONDecoder().decode(SessionManifest.self, from: data),
              manifest.schema == 1 else { return nil }
        return manifest
    }

    private func writeToDisk(_ draft: SessionDraft, in folder: Int32) throws {
        guard mkdirat(folder, Self.snapshotsName, 0o700) == 0 || errno == EEXIST else { throw systemError }
        let snapshots = openat(folder, Self.snapshotsName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard snapshots >= 0 else { throw systemError }
        defer { Darwin.close(snapshots) }
        let previous = decodedManifest(try contents(of: Self.manifestName, in: folder))
        let previousDigests: [UUID: Data] = (previous?.tabs ?? []).reduce(into: [:]) { digests, tab in
            if let id = tab.snapshot, let digest = tab.snapshotDigest { digests[id] = digest }
        }
        var digests: [UUID: Data] = [:]
        var missing: Set<UUID> = []
        var wrote = false
        for (tab, text) in draft.entries {
            guard let id = tab.snapshot else { continue }
            let name = fileName(id)
            guard let text else {
                // The copy written earlier under this name is the tab's text. It must still be there. Its digest was
                // recorded when it was written or verified; hashing it again on every write made ⌘Q with a 190 MB
                // draft take 4.5 s.
                guard isPresent(name, in: snapshots) else { missing.insert(id); continue }
                digests[id] = known[name] ?? tab.snapshotDigest ?? previousDigests[id]
                continue
            }
            // A name changes with every edit, so a copy this process wrote under it holds exactly this text.
            if let digest = known[name], isPresent(name, in: snapshots) {
                digests[id] = digest
                continue
            }
            let data = Data(text.utf8)
            do {
                try writeAtomically(data, as: name, in: snapshots)
            } catch let error as POSIXError where error.code == .EISDIR || error.code == .ENOTEMPTY {
                // Something other than a file occupies the name. The tab sends its text again under a new one.
                missing.insert(id)
                continue
            }
            let digest = Data(SHA256.hash(data: data))
            known[name] = digest
            digests[id] = digest
            wrote = true
        }
        guard missing.isEmpty else { throw SessionStoreError.snapshotsMissing(missing) }
        // The copies' names must be on disk before a manifest names them.
        if wrote, fsync(snapshots) != 0 { throw systemError }
        let tabs = draft.entries.map { entry -> SessionTab in
            var tab = entry.tab
            tab.snapshotDigest = tab.snapshot.flatMap { digests[$0] }
            return tab
        }
        let manifest = SessionManifest(schema: 1, active: draft.active, tabs: tabs, workspace: draft.workspace)
        let data = try JSONEncoder().encode(manifest)
        try beforeManifestCommit?()
        try writeAtomically(data, as: Self.manifestName, in: folder)
        guard fsync(folder) == 0 else { throw systemError }
        let retained = Set(tabs.compactMap(\.snapshot))
        let retainedNames = Set(retained.map(fileName))
        known = known.filter { retainedNames.contains($0.key) }
        try afterManifestCommit?()
        // DECISION (AGENTS.md, “Writing a session and cleaning up copies”). Only the manifest just replaced can authorize deleting a
        // copy: the ones it named for its tabs and this one does not. A file no manifest named stays for manual recovery.
        for id in Set(previous?.tabs.compactMap(\.snapshot) ?? []).subtracting(retained).subtracting(spared) {
            _ = unlinkat(snapshots, fileName(id), 0)
        }
    }

    /// A regular file under `name`. A directory or link in its place is not a copy.
    private func isPresent(_ name: String, in folder: Int32) -> Bool {
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    private func contents(of name: String, in folder: Int32) throws -> Data? {
        let descriptor = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw systemError }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return try handle.readToEnd() ?? Data()
    }

    private func writeAtomically(_ data: Data, as name: String, in folder: Int32) throws {
        let temporary = ".\(UUID().uuidString).tmp"
        let descriptor = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw systemError }
        defer { _ = unlinkat(folder, temporary, 0) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard renameat(folder, temporary, folder, name) == 0 else { throw systemError }
    }

    /// The directory inode is the lock, so removing the compatibility marker cannot start a second writer.
    /// A writer can claim a replacement directory, but must acquire both locks there before it can write.
    private func claimWriter() throws -> Int32 {
        if let writer, isCurrentDirectory(writer.directory) {
            if let marker = identity(of: writer.marker), marker == identity(at: writer.directory, name: "session.lock") {
                return writer.directory
            }
            let marker = try lockMarker(in: writer.directory)
            Darwin.close(writer.marker)
            self.writer = Writer(directory: writer.directory, marker: marker)
            return writer.directory
        }

        var folder = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if folder < 0, errno == ENOENT {
            // A late write can restore the recovery folder itself. Its removal must not recreate any parent.
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: writer == nil,
                                                    attributes: [.posixPermissions: 0o700])
            folder = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard folder >= 0 else { throw systemError }
        do {
            try lock(folder)
            guard isCurrentDirectory(folder) else { throw POSIXError(.ESTALE) }
            let marker = try lockMarker(in: folder)
            writer?.close()
            writer = Writer(directory: folder, marker: marker)
            // Copies verified in another folder say nothing about this one.
            known.removeAll()
            return folder
        } catch {
            Darwin.close(folder)
            throw error
        }
    }

    private func lock(_ descriptor: Int32) throws {
        guard flock(descriptor, LOCK_EX | LOCK_NB) != 0 else { return }
        if errno == EWOULDBLOCK { throw SessionStoreError.inUse }
        throw systemError
    }

    private func lockMarker(in folder: Int32) throws -> Int32 {
        let name = "session.lock"
        let marker = openat(folder, name, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard marker >= 0 else { throw systemError }
        do {
            try lock(marker)
            var info = stat()
            guard fstat(marker, &info) == 0 else { throw systemError }
            guard info.st_mode & S_IFMT == S_IFREG,
                  FileIdentity(device: info.st_dev, inode: info.st_ino) == identity(at: folder, name: name) else {
                throw POSIXError(.ESTALE)
            }
            return marker
        } catch {
            Darwin.close(marker)
            throw error
        }
    }

    private func identity(of descriptor: Int32) -> FileIdentity? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }

    private func identity(at folder: Int32, name: String) -> FileIdentity? {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }

    private func isCurrentDirectory(_ folder: Int32) -> Bool {
        var info = stat()
        guard let expected = identity(of: folder), stat(directory.path, &info) == 0 else { return false }
        return expected == FileIdentity(device: info.st_dev, inode: info.st_ino)
    }
}
