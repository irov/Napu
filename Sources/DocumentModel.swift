import AppKit
import CryptoKit

/// What a tab knows about the bytes of its file as last opened, saved, reloaded or restored. It is assigned as a whole,
/// so its parts always describe the same bytes, and the session keeps it whole.
struct DiskBaseline: Codable, Equatable, Sendable {
    var version: FileVersion
    /// The encoding and line endings of those bytes. Choosing others is an unsaved change.
    var format: FileFormat
    /// SHA-256 of the bytes, which recognizes them after a metadata-only change. Nil for images and media.
    var fingerprint: Data? = nil
    /// SHA-256 of the decoded text and its UTF-16 length, which recognize Undo back to the saved text.
    var textDigest: Data? = nil
    var textLength: Int? = nil
    /// The UUID of the volume the bytes were last seen on, when it reports one. It decides one thing only: whether a
    /// file deleted on disk may be written again without asking where (`FileStore.createFolders(for:onDevice:volumeUUID:)`).
    /// Whether a file at the tab's path is the tab's file is decided by its bytes alone.
    var volumeUUID: Data? = nil

    /// The rule a save or rename uses: the file at the tab's path must still hold these bytes, on whatever volume it
    /// is now. The volume is not part of the rule (AGENTS.md, “Threat model”): another disk mounted at the same
    /// place with the same bytes is the tab's file, and with other bytes it is a file changed on disk.
    var precondition: WritePrecondition { .sameContent(version, fingerprint: fingerprint) }

    /// The same bytes with new metadata, after a rename, a remount or a change to attributes only.
    func with(version: FileVersion) -> DiskBaseline {
        var copy = self
        copy.version = version
        return copy
    }
}

@MainActor
final class DocumentModel {
    enum Preview {
        case image(CGImage)
        case media(MediaDetails)
    }

    let id: UUID
    var url: URL?
    var draftName: String?
    /// With `draftName`, the path a tab opened by `napu` for a missing file is saved to, without a save panel.
    var draftFolder: URL?
    /// The closest existing folder above that path when the draft opened. The first save writes without a panel only
    /// while that same folder is still there (`FileStore.createFolders(for:anchoredAt:)`).
    var draftFolderAnchor: FolderAnchor?
    var draftURL: URL? { draftName.flatMap { name in draftFolder?.appendingPathComponent(name) } }
    /// The file as last opened or saved. Nil for a tab that has never had a file.
    private(set) var baseline: DiskBaseline?
    /// The file as last seen on disk, which differs from the baseline after a change elsewhere.
    var observedVersion: FileVersion?
    var format: FileFormat
    var position: EditorPosition
    var manualLanguage: Language?
    var detectedLanguage: Language
    var highlighting: Bool
    /// Read from the text when the tab opens or reloads; the status bar can change it. `nil` uses Settings.
    var indentation: Indentation? { didSet { editor?.indentation = indentation } }
    var simplified: Bool
    var wrapsLines: Bool
    var observation: FileObservation?
    var fileAccess: ScopedFileAccess?
    var observationTask: Task<Void, Never>?
    var checkTask: Task<Void, Never>?
    var checkPending = false
    var verifyTask: Task<Void, Never>?
    var busy = false
    /// The file on disk no longer holds the baseline's bytes.
    var externalChange = false
    var savedVersion: FileVersion? { baseline?.version }
    var savedFormat: FileFormat? { baseline?.format }
    var showsMarkdownPreview: Bool
    private(set) var markdownPreview: MarkdownPreview?
    private(set) var revision = 0
    var cleanRevision: Int? = 0 {
        didSet { if cleanRevision == revision, url != nil { cachedText = nil } }
    }
    private var snapshotID = UUID()
    /// The snapshot last handed to the session store, so large drafts are not copied and written on every pause in typing.
    private var persistedSnapshot: (id: UUID, time: ContinuousClock.Instant)?
    private var body: String?
    private var cachedText: String?
    private var initialIndex: LineIndex?
    private(set) var editor: EditorAdapter?
    private var preview: Preview?
    private var viewer: ImageViewer?
    private var mediaPlayer: MediaPlayerView?

    /// `version` is shorthand for a baseline of that version in `format`, as for images and media.
    init(id: UUID = UUID(), text: String = "", url: URL? = nil, draftName: String? = nil, baseline: DiskBaseline? = nil,
         version: FileVersion? = nil, format: FileFormat = FileFormat(), position: EditorPosition = EditorPosition(),
         manualLanguage: Language? = nil, highlighting: Bool = true, simplified: Bool = false, wrapsLines: Bool = false,
         index: LineIndex? = nil, snapshot: UUID? = nil, preview: Preview? = nil, showsMarkdownPreview: Bool = false) {
        self.id = id
        self.body = text
        self.initialIndex = index
        self.url = url
        self.draftName = draftName
        self.baseline = baseline ?? version.map { DiskBaseline(version: $0, format: format) }
        self.observedVersion = self.baseline?.version
        self.format = format
        self.position = position
        self.manualLanguage = manualLanguage
        self.detectedLanguage = preview == nil ? .detect(fileName: url?.lastPathComponent ?? draftName, text: text) : .plain
        self.highlighting = highlighting
        self.indentation = preview == nil ? Indentation.detect(in: text) : nil
        self.simplified = simplified
        self.wrapsLines = wrapsLines
        self.preview = preview
        self.showsMarkdownPreview = showsMarkdownPreview
        if let snapshot {
            self.snapshotID = snapshot
            self.persistedSnapshot = (snapshot, .now)
            self.cleanRevision = nil
        }
    }

    var title: String { url?.lastPathComponent ?? draftName ?? "Untitled" }
    /// Where the tab's text lives or will be saved, for tooltips and Copy Path.
    var displayPath: String? { url?.path ?? draftURL?.path }
    var language: Language { manualLanguage ?? detectedLanguage }
    var dirty: Bool {
        (cleanRevision != revision || url != nil && (savedFormat.map { format != $0 } == true || deletedOnDisk))
            && (url != nil || textLength > 0)
    }
    /// The tab's file disappeared, so its text exists only here; closing asks to save and the session keeps a copy.
    var deletedOnDisk: Bool { isText && url != nil && savedVersion != nil && observedVersion == nil }
    var textLength: Int { editor?.length ?? (body as NSString?)?.length ?? 0 }
    /// Line requests on a hidden tab reuse the index from loading, without creating an editor.
    var lineIndex: LineIndex {
        if let editor { return editor.lineIndex }
        if let initialIndex { return initialIndex }
        let index = LineIndex(body ?? "")
        initialIndex = index
        return index
    }

    var text: String {
        if let body { return body }
        if let cachedText { return cachedText }
        let text = editor?.snapshot() ?? ""
        if dirty || url == nil { cachedText = text }
        return text
    }
    var isText: Bool { preview == nil }
    var isEmptyUntitled: Bool { isText && url == nil && draftName == nil && textLength == 0 }
    var allowsHighlighting: Bool { isText && highlighting && !simplified && language != .plain }

    var image: CGImage? {
        if case .image(let image) = preview { return image }
        return nil
    }

    var media: MediaDetails? {
        if case .media(let details) = preview { return details }
        return nil
    }

    func textSample() -> String {
        if let editor { return editor.textPrefix(upTo: 8192) }
        return String(decoding: (body ?? "").utf8.prefix(8192), as: UTF8.self)
    }

    func editor(using preferences: EditorPreferences) -> EditorAdapter {
        if let editor { return editor }
        let editor = EditorAdapter(preferences: preferences, simplified: simplified, wrapsLines: wrapsLines)
        editor.indentation = indentation
        editor.load(body ?? "", index: initialIndex)
        if dirty || url == nil { cachedText = body }
        self.editor = editor
        self.body = nil
        initialIndex = nil
        return editor
    }

    /// The preview next to the editor while Markdown Preview is on; `nil` releases its web view.
    func markdownPreview(_ shown: Bool) -> MarkdownPreview? {
        if !shown { markdownPreview = nil }
        else if markdownPreview == nil { markdownPreview = MarkdownPreview() }
        return markdownPreview
    }

    /// Frees the preview's web view while the tab is hidden; Markdown Preview stays on for it.
    func releaseMarkdownPreview() { markdownPreview = nil }

    var canPreviewMarkdown: Bool { isText && language == .markdown && !simplified }

    func imageViewer() -> ImageViewer? {
        guard let image else { return nil }
        if let viewer { return viewer }
        let viewer = ImageViewer(image: image)
        self.viewer = viewer
        return viewer
    }

    func mediaPlayerView() -> MediaPlayerView? {
        guard let media, let url else { return nil }
        if let mediaPlayer, mediaPlayer.fileURL == url { return mediaPlayer }
        let player = MediaPlayerView(url: url, details: media)
        mediaPlayer = player
        return player
    }

    /// Edits the text of a tab that has not been shown yet, so it has no editor.
    func applyToStoredText(_ edits: [TextEdit]) {
        guard let body, !edits.isEmpty else { return }
        self.body = TextTransforms.applying(edits, to: body)
        initialIndex = nil
        recordEdit()
    }

    func recordEdit() {
        revision += 1
        snapshotID = UUID()
        cachedText = nil
    }

    /// The file on disk now holds `baseline`'s bytes: it was just opened, saved or reloaded.
    func adopt(_ baseline: DiskBaseline) {
        self.baseline = baseline
        observedVersion = baseline.version
        externalChange = false
    }

    /// The file still holds the baseline's bytes, now with this metadata.
    func adoptVersion(_ version: FileVersion) {
        baseline = baseline?.with(version: version)
    }

    func replace(with file: LoadedFile, digest: SHA256.Digest?) {
        resetForReload()
        format = file.decoded.format
        adopt(DiskBaseline(version: file.version, format: format, fingerprint: file.fingerprint, textDigest: digest.map { Data($0) },
                           textLength: file.index.length, volumeUUID: file.volumeUUID))
        detectedLanguage = Language.detect(fileName: title, text: file.decoded.text)
        indentation = Indentation.detect(in: file.decoded.text)
        simplified = file.simplified
        wrapsLines = file.wrapsLines
        preview = nil
        body = file.decoded.text
        initialIndex = file.index
    }

    func replace(with file: LoadedImage) {
        replacePreview(.image(file.pixels), version: file.version)
    }

    func replace(with file: LoadedMedia) {
        replacePreview(.media(file.details), version: file.version)
    }

    private func replacePreview(_ preview: Preview, version: FileVersion) {
        resetForReload()
        format = FileFormat()
        adopt(DiskBaseline(version: version, format: format))
        detectedLanguage = .plain
        indentation = nil
        simplified = false
        wrapsLines = false
        body = nil
        initialIndex = nil
        self.preview = preview
    }

    private func resetForReload() {
        position = EditorPosition()
        recordEdit()
        cleanRevision = revision
        editor = nil
        viewer = nil
        mediaPlayer = nil
    }

    /// How long a draft of `length` UTF-16 units may lag behind typing: nothing up to 1 MB, 1 s at 10 MB, 10 s at 100 MB.
    /// Copying and writing the whole text then takes about 1% of the time.
    static func snapshotInterval(length: Int) -> Duration { .milliseconds(min(10_000, length / 10_000)) }

    /// The tab for the session file, plus draft text if it changed or the store needs to ensure a copy exists at quit.
    /// `retry` says when a newer draft is due, if this entry still points at an older one.
    func recoveryEntry(at now: ContinuousClock.Instant = .now, force: Bool = false,
                       preserveText: Bool = false) -> (tab: SessionTab, text: String?, retry: Duration?) {
        var snapshot: UUID?
        var draft: String?
        var retry: Duration?
        let cleanCopy = preserveText && isText && url != nil && !dirty
        if url == nil || dirty || cleanCopy {
            if let persisted = persistedSnapshot, persisted.id != snapshotID, !force {
                let wait = Self.snapshotInterval(length: textLength) - (now - persisted.time)
                if wait > .zero {
                    snapshot = persisted.id
                    retry = wait
                }
            }
            if snapshot == nil {
                snapshot = snapshotID
                if force || persistedSnapshot?.id != snapshotID {
                    persistedSnapshot = (snapshotID, now)
                    draft = text
                }
            }
        } else {
            // The store deletes snapshots that no tab lists, so a clean tab must not reuse its old one.
            persistedSnapshot = nil
        }
        let tab = SessionTab(id: id, url: url, version: savedVersion, format: format, position: position,
                             language: manualLanguage, highlighting: highlighting, snapshot: snapshot,
                             draftName: draftName, markdownPreview: showsMarkdownPreview ? true : nil,
                             draftFolder: url == nil ? draftFolder : nil, draftFolderAnchor: url == nil ? draftFolderAnchor : nil,
                             savedFingerprint: baseline?.fingerprint,
                             baseline: baseline, snapshotWasClean: cleanCopy ? true : nil, fileBookmark: fileAccess?.bookmark)
        return (tab, draft, retry)
    }

    /// Called when writing the session failed, so the next write sends every draft again.
    func forgetPersistedSnapshot() { persistedSnapshot = nil }

    /// A directory or symlink in place of the recovery file can outlive the retry. The live draft can use a new name.
    func discardUnusableSnapshot(in ids: Set<UUID>) {
        if ids.contains(snapshotID) { snapshotID = UUID() }
    }
}
