import AppKit
import Darwin

/// Keeps an App Sandbox extension alive for the URL that owns it. macOS starts access for URLs from the
/// Open panel and Finder. A bookmark resolved on a later launch has to start access explicitly.
final class ScopedFileAccess: Sendable {
    let url: URL
    let bookmark: Data?

    private init(_ url: URL, bookmark: Data?) {
        self.url = url
        self.bookmark = bookmark
    }

    deinit { url.stopAccessingSecurityScopedResource() }

    static func selected(_ url: URL) -> ScopedFileAccess {
        ScopedFileAccess(url, bookmark: try? url.bookmarkData(options: .withSecurityScope))
    }

    static func restore(_ bookmark: Data, at expectedURL: URL) -> ScopedFileAccess? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              url.startAccessingSecurityScopedResource() else { return nil }
        // A bookmark may follow a file or folder that moved. Napu restores and saves at the recorded path.
        guard FileStore.canonical(url).path == FileStore.canonical(expectedURL).path else {
            url.stopAccessingSecurityScopedResource()
            return nil
        }
        let refreshed = stale ? (try? url.bookmarkData(options: .withSecurityScope)) : nil
        return ScopedFileAccess(url, bookmark: refreshed ?? bookmark)
    }
}

/// The Store build asks once for a folder when it needs to create sibling files for safe saves or when a CLI
/// request supplies paths without file grants. Folder bookmarks survive launch. A tab that was only opened
/// carries its own file bookmark in the session.
@MainActor
final class SandboxFiles {
    private static let key = "sandboxFolderBookmarks"
    private var bookmarks: [String: Data]
    private var active: [String: ScopedFileAccess] = [:]
    private let defaults: UserDefaults
    private let roots = [
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
    ]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        bookmarks = defaults.dictionary(forKey: Self.key) as? [String: Data] ?? [:]
    }

    func fileAccess(for url: URL, using files: FileStore) async -> ScopedFileAccess? {
        if await hasFolderAccess(to: url, using: files) {
            url.stopAccessingSecurityScopedResource()
            return nil
        }
        return try? await files.read { ScopedFileAccess.selected(url) }
    }

    func restoreFileAccess(_ bookmark: Data?, to url: URL, using files: FileStore) async -> ScopedFileAccess? {
        guard !(await hasFolderAccess(to: url, using: files)), let bookmark else { return nil }
        return try? await files.read { ScopedFileAccess.restore(bookmark, at: url) }
    }

    func authorizeFolder(for url: URL, action: String, in window: NSWindow?, using files: FileStore) async -> Bool {
        if await hasFolderAccess(to: url, using: files) { return true }
        guard let anchor = try? await files.read({ FileStore.nearestFolder(above: url) }) else { return false }
        let folder = URL(fileURLWithPath: anchor.path, isDirectory: true)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Allow Access"
        panel.message = "Select “\(folder.lastPathComponent)” to let Napu \(action) “\(url.lastPathComponent)”."
        if window?.attachedSheet != nil { return false }
        let response = if let window { await panel.beginSheetModal(for: window) } else { panel.runModal() }
        guard response == .OK, let selection = panel.url else { return false }
        guard let (selectedPath, expectedPath, access) = try? await files.read({
            (FileStore.canonical(selection), FileStore.canonical(folder), ScopedFileAccess.selected(selection))
        }), selectedPath.path == expectedPath.path else { return false }
        let path = selectedPath.path
        active[path] = access
        if let bookmark = access.bookmark { remember(bookmark, for: path) }
        return true
    }

    private func hasFolderAccess(to url: URL, using files: FileStore) async -> Bool {
        guard let canonical = try? await files.read({ FileStore.canonical(url) }) else { return false }
        if roots.contains(where: { Self.contains($0, canonical) }) { return true }
        var folder = canonical.deletingLastPathComponent()
        while true {
            let path = folder.path
            if active[path] != nil { return true }
            let candidate = folder
            if let bookmark = bookmarks[path],
               let access = try? await files.read({ ScopedFileAccess.restore(bookmark, at: candidate) }) {
                active[path] = access
                if let refreshed = access.bookmark, refreshed != bookmark { remember(refreshed, for: path) }
                return true
            }
            guard path != "/" else { return false }
            folder.deleteLastPathComponent()
        }
    }

    private func remember(_ bookmark: Data, for path: String) {
        bookmarks[path] = bookmark
        defaults.set(bookmarks, forKey: Self.key)
    }

    static func denied(_ error: Error) -> Bool {
        let error = error as NSError
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        return [error, underlying].contains { candidate in
            guard let candidate else { return false }
            if candidate.domain == NSCocoaErrorDomain { return candidate.code == CocoaError.fileReadNoPermission.rawValue }
            return candidate.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(candidate.code)
        }
    }

    private static func contains(_ folder: URL, _ url: URL) -> Bool {
        url.standardizedFileURL.pathComponents.starts(with: folder.standardizedFileURL.pathComponents)
    }
}
