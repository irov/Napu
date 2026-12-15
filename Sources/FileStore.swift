import Foundation
import CryptoKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

struct FileIdentity: Codable, Hashable, Sendable {
    let device: Int32
    let inode: UInt64
}

/// A folder as a tab that will create a file below it found it: the path as written, the folder there, and the UUID
/// of its volume when the volume reports one. Device and inode numbers alone repeat across disks: two exFAT images
/// mounted in turn at one place had the same device number and root inode (AGENTS.md, “CLI drafts for missing files”).
struct FolderAnchor: Codable, Equatable, Sendable {
    let path: String
    let identity: FileIdentity
    let volumeUUID: Data?
}

struct FileVersion: Codable, Equatable, Sendable {
    let identity: FileIdentity
    let size: Int
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int
    /// Permission bits, so a file deleted on disk is written again with the permissions it had.
    var permissions: UInt16? = nil

    /// Checks the file identity, size, and modification time. Rename and changes to attributes can move ctime.
    func matchesDataAttributes(_ other: FileVersion?) -> Bool {
        guard let other else { return false }
        return identity == other.identity && size == other.size && modifiedSeconds == other.modifiedSeconds &&
            modifiedNanoseconds == other.modifiedNanoseconds
    }

    func matchesVersion(_ other: FileVersion?) -> Bool {
        guard let other, matchesDataAttributes(other) else { return false }
        return changedSeconds == other.changedSeconds && changedNanoseconds == other.changedNanoseconds
    }
}

struct FileState: Sendable {
    let version: FileVersion
    let linkCount: Int
}

/// What must be at the destination for a write or rename to go ahead. Each case is one rule, so a caller cannot pass a
/// combination that means something else by accident.
///
/// A file is its bytes (AGENTS.md, “Threat model”): no rule depends on which volume holds the path. Metadata only lets
/// the check skip a hash. A save still hashes the file it displaces and puts it back when those bytes differ.
enum WritePrecondition: Sendable {
    /// Nothing may be there: a new file, a path named on the command line, or a file deleted on disk.
    case absent
    /// Exactly this version, which the person saw in the save panel and agreed to replace, or a preview's file.
    case exactly(FileVersion)
    /// The bytes of this version. Local APFS can skip the hash when the metadata matches. On other volumes the
    /// timestamps may be too coarse to establish that the bytes are unchanged.
    case sameContent(FileVersion, fingerprint: Data?)

    var isAbsent: Bool {
        if case .absent = self { true } else { false }
    }
}

struct LoadedFile: Sendable {
    let url: URL
    let version: FileVersion
    /// The UUID of the volume the bytes were read from, when it reports one.
    let volumeUUID: Data?
    let fingerprint: Data
    let decoded: DecodedText
    let index: LineIndex
    let longestLine: Int
    var simplified: Bool { version.size > FileStore.standardSize }
    var wrapsLines: Bool { longestLine > FileStore.wrapLineLength }
    var cost: EditingCost { EditingCost(lines: index.starts.count, longestLine: longestLine, bytes: version.size) }
}

/// How slow a text file will feel, based on the Release measurements in VALIDATION.md.
/// Files over a limit still open, but only after the person reads what to expect and confirms.
struct EditingCost: Sendable {
    /// A keystroke feels instant up to about 0.1 s.
    static let typingLimit: Duration = .milliseconds(100)
    /// A freeze of a few seconds breaks the train of thought.
    static let freezeLimit: Duration = .seconds(5)
    /// In a narrow window with a large font, laying out a wrapped line of about 1.25 million characters
    /// stalled for more than 20 s instead of taking about 0.2 s.
    static let freezingLineLength = 1_000_000

    let lines: Int
    let longestLine: Int
    let bytes: Int

    private var wrapsLines: Bool { longestLine > FileStore.wrapLineLength }

    /// Each keystroke lays the whole wrapped line out again: about 0.15 ms per 1,000 characters.
    var typingDelay: Duration { wrapsLines ? .nanoseconds(longestLine * 150) : .zero }
    var jumpDelay: Duration {
        // Large unwrapped files lay out the target viewport directly. A jump in the 100 MB fixture took under 100 ms.
        if bytes > FileStore.standardSize && !wrapsLines { return .milliseconds(100) }
        // TextKit 2 estimates the height of intervening lines, at about 10 µs per line.
        return .microseconds(lines * 10)
    }
    /// About 6.5 bytes per byte of the file, plus about 300 bytes per character of a wrapped line.
    var memory: Int64 {
        let estimate = Double(bytes) * 6.5 + (wrapsLines ? Double(longestLine) * 300 : 0)
        return Int64(exactly: estimate.rounded(.down)) ?? Int64.max
    }
    // Keep room for the system and other tabs before committing to decoding or laying out a large document.
    var exceedsMemoryBudget: Bool { UInt64(memory) > ProcessInfo.processInfo.physicalMemory / 2 }
    var formattedMemory: String { ByteCountFormatter.string(fromByteCount: memory, countStyle: .memory) }
    var mayFreeze: Bool { longestLine >= Self.freezingLineLength }
    var exceedsLimits: Bool { mayFreeze || typingDelay > Self.typingLimit || jumpDelay > Self.freezeLimit }

    static var appName: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Napu" }

    var explanation: String {
        let app = Self.appName
        var parts: [String] = []
        if mayFreeze {
            parts.append("Its longest line has \(longestLine.formatted()) characters. Lines this long can freeze \(app) "
                + "for a minute or more while they are laid out. If that happens, force quit \(app) with Option-Command-Escape.")
        } else if typingDelay > Self.typingLimit {
            parts.append("Its longest line has \(longestLine.formatted()) characters, so each keystroke in that line "
                + "will take about \(Self.approximate(typingDelay)).")
        }
        if jumpDelay > Self.freezeLimit {
            parts.append("It has \(lines.formatted()) lines. Jumping far down the file, for example with Go to Line or Find, "
                + "can freeze \(app) for about \(Self.approximate(jumpDelay)).")
        }
        parts.append("It will use about \(formattedMemory) of memory.")
        return parts.joined(separator: "\n\n")
    }

    private static func approximate(_ duration: Duration) -> String {
        duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .wide, maximumUnitCount: 1, fractionalPart: .hide))
    }
}

struct LoadedImage: Sendable {
    let url: URL
    let version: FileVersion
    let pixels: CGImage
}

/// How far a read on the file queue has come. A volume that stopped responding holds a read in the kernel, while a
/// large file on a slow disk keeps finishing blocks; only the first is given up on. Work on bytes already read, such as
/// decoding and indexing, does not count as waiting for the disk.
final class ReadActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var lastProgress = ContinuousClock.now
    private var computing = 0

    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key, nil)
        return key
    }()

    /// The read running on this thread, if any.
    private static var current: ReadActivity? {
        pthread_getspecific(key).map { Unmanaged<ReadActivity>.fromOpaque($0).takeUnretainedValue() }
    }

    /// A block of the file arrived.
    static func progressed() {
        guard let activity = current else { return }
        activity.lock.withLock { activity.lastProgress = .now }
    }

    /// Runs work that needs no disk.
    static func computing<T>(_ work: () throws -> T) rethrows -> T {
        guard let activity = current else { return try work() }
        activity.lock.withLock { activity.computing += 1 }
        defer {
            activity.lock.withLock {
                activity.computing -= 1
                activity.lastProgress = .now
            }
        }
        return try work()
    }

    func run<T>(_ work: () throws -> T) rethrows -> T {
        let previous = pthread_getspecific(Self.key)
        pthread_setspecific(Self.key, Unmanaged.passUnretained(self).toOpaque())
        defer { pthread_setspecific(Self.key, previous) }
        return try work()
    }

    func hasStalled(for limit: Duration) -> Bool {
        lock.withLock { computing == 0 && ContinuousClock.now - lastProgress >= limit }
    }
}

private final class FileReadCompletion<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) { self.continuation = continuation }

    func finish(_ result: Result<Value, Error>) {
        let pending = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }
}

final class FileStore: Sendable {
    /// Above this size a document opens without syntax highlighting, wrapping or invisibles.
    static let standardSize = 10_000_000
    /// Lines longer than this (UTF-16 units) make unwrapped typing exceed ~30 ms, so the document wraps.
    static let wrapLineLength = 16_384
    /// Concurrent: a volume that stops responding in the middle of an operation holds that operation's thread, not
    /// every open and save on other volumes. Operations on one tab are kept apart by its `busy` state.
    private let queue = DispatchQueue(label: "local.wonderland.N.files", qos: .userInitiated, attributes: .concurrent)
    private let inspections: DispatchQueue
    private let probes: DispatchQueue
    private let readTimeout: Duration
    private let probeTimeout: Duration
    private let beforeReadingText: (@Sendable (URL) -> Void)?

    /// `inspections` runs read-only checks; tests pass a queue they can hold to stand in for a volume that stopped responding.
    /// `probes` answers `responds`; tests pass a queue they can hold to stand in for a volume that stopped responding.
    /// `readTimeout` is how long a read may go without progress, `probeTimeout` how long `responds` waits.
    init(inspections: DispatchQueue = DispatchQueue(label: "local.wonderland.N.file-checks", qos: .userInitiated, attributes: .concurrent),
         probes: DispatchQueue = DispatchQueue(label: "local.wonderland.N.volume-probes", qos: .userInitiated, attributes: .concurrent),
         readTimeout: Duration = .seconds(10), probeTimeout: Duration = .seconds(2),
         beforeReadingText: (@Sendable (URL) -> Void)? = nil) {
        self.inspections = inspections
        self.probes = probes
        self.readTimeout = readTimeout
        self.probeTimeout = probeTimeout
        self.beforeReadingText = beforeReadingText
    }

    /// One spelling per file, whether or not it exists yet. Foundation resolves links and drops `/private` only for an
    /// existing path, so a new `/private/tmp/a.txt` would change its spelling once written. The deepest existing
    /// folder is resolved instead, and the missing names are added back.
    static func canonical(_ url: URL) -> URL {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        while existing.path != "/", !FileManager.default.fileExists(atPath: existing.path) {
            missing.append(existing.lastPathComponent)
            existing = existing.deletingLastPathComponent()
        }
        var result = existing.resolvingSymlinksInPath()
        for name in missing.reversed() { result.appendPathComponent(name) }
        return result
    }

    /// The closest folder above `url` that exists, following links. A draft for a missing path records it when it
    /// opens, and its first save writes below it only while the same folder of the same volume is still at that path
    /// (AGENTS.md, “CLI drafts for missing files”). Names are compared by the file system itself,
    /// through an exclusive create at save time, so Napu needs no copy of any volume's case table.
    static func nearestFolder(above url: URL) -> FolderAnchor? {
        var folder = url.deletingLastPathComponent().standardizedFileURL
        while true {
            switch folderState(at: folder) {
            case .folder(let anchor): return anchor
            case .missing where folder.path != "/": folder = folder.deletingLastPathComponent()
            default: return nil
            }
        }
    }

    private enum FolderState {
        case folder(FolderAnchor)
        case missing
        case other
    }

    private static func folderState(at folder: URL) -> FolderState {
        var info = stat()
        let status = folder.withUnsafeFileSystemRepresentation { path in path.map { stat($0, &info) } ?? -1 }
        guard status == 0 else { return errno == ENOENT ? .missing : .other }
        guard info.st_mode & S_IFMT == S_IFDIR else { return .other }
        return .folder(FolderAnchor(path: folder.path, identity: FileIdentity(device: info.st_dev, inode: info.st_ino),
                                    volumeUUID: volumeUUID(at: folder)))
    }

    /// The UUID of the volume holding `url`, when the volume reports one. It is read at the volume's mount point.
    static func volumeUUID(at url: URL) -> Data? {
        var info = statfs()
        let status = url.withUnsafeFileSystemRepresentation { path in path.map { statfs($0, &info) } ?? -1 }
        return status == 0 ? volumeUUID(info) : nil
    }

    static func volumeUUID(ofDescriptor descriptor: Int32) -> Data? {
        var info = statfs()
        return fstatfs(descriptor, &info) == 0 ? volumeUUID(info) : nil
    }

    private static func volumeUUID(_ info: statfs) -> Data? {
        let mountPoint = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        var attributes = attrlist(bitmapcount: u_short(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: 0,
                                  volattr: ATTR_VOL_INFO | attrgroup_t(ATTR_VOL_UUID), dirattr: 0, fileattr: 0, forkattr: 0)
        // The result is a UInt32 length followed by the volume's UUID bytes.
        let headerSize = MemoryLayout<UInt32>.size
        var buffer = Data(count: headerSize + MemoryLayout<uuid_t>.size)
        let status = buffer.withUnsafeMutableBytes { bytes in getattrlist(mountPoint, &attributes, bytes.baseAddress, bytes.count, 0) }
        let uuid = Data(buffer.dropFirst(headerSize))
        return status == 0 && uuid.contains(where: { $0 != 0 }) ? uuid : nil
    }

    static func version(_ url: URL) throws -> FileVersion? {
        try fileState(url)?.version
    }

    static func fileState(_ url: URL, followingLinks: Bool = true) throws -> FileState? {
        var value = stat()
        let status = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return followingLinks ? stat(path, &value) : lstat(path, &value)
        }
        guard status == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard value.st_mode & S_IFMT == S_IFREG else { throw DocumentError.notRegularFile }
        return FileState(version: fileVersion(value), linkCount: Int(value.st_nlink))
    }

    private static func fileVersion(_ value: stat) -> FileVersion {
        FileVersion(identity: FileIdentity(device: value.st_dev, inode: value.st_ino), size: Int(value.st_size),
                    modifiedSeconds: value.st_mtimespec.tv_sec, modifiedNanoseconds: value.st_mtimespec.tv_nsec,
                    changedSeconds: value.st_ctimespec.tv_sec, changedNanoseconds: value.st_ctimespec.tv_nsec,
                    permissions: UInt16(value.st_mode & 0o7777))
    }

    private static func version(of descriptor: Int32) throws -> FileVersion {
        var value = stat()
        guard fstat(descriptor, &value) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard value.st_mode & S_IFMT == S_IFREG else { throw DocumentError.notRegularFile }
        return fileVersion(value)
    }

    func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    /// Bounds a short read-only operation as a whole. A syscall that finishes late has no result to deliver.
    func withReadDeadline<T: Sendable>(within limit: Duration? = nil, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let duration = limit ?? readTimeout
        return try await withCheckedThrowingContinuation { continuation in
            let completion = FileReadCompletion(continuation)
            let deadline = Task {
                do { try await Task.sleep(for: duration) }
                catch { return }
                completion.finish(.failure(DocumentError.volumeNotResponding))
            }
            Task {
                do { completion.finish(.success(try await operation())) }
                catch { completion.finish(.failure(error)) }
                deadline.cancel()
            }
        }
    }

    /// Reads on the file queue and gives up when the read goes `readTimeout` without progress, reporting a volume that
    /// does not respond. A large file on a slow disk is not cut off: each block read counts as progress.
    func read<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let activity = ReadActivity()
        let limit = readTimeout
        return try await withCheckedThrowingContinuation { continuation in
            let completion = FileReadCompletion(continuation)
            let watchdog = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: min(limit, .milliseconds(200)))
                    if activity.hasStalled(for: limit) {
                        completion.finish(.failure(DocumentError.volumeNotResponding))
                        return
                    }
                }
            }
            queue.async {
                completion.finish(Result { try activity.run(operation) })
                watchdog.cancel()
            }
        }
    }

    /// Whether the volume holding `url` answers a status request. A missing file answers.
    func responds(_ url: URL, within limit: Duration? = nil, followingLinks: Bool = false) async -> Bool {
        (try? await withReadDeadline(within: limit ?? probeTimeout) {
            await withCheckedContinuation { continuation in
                self.probes.async {
                    var info = stat()
                    _ = url.withUnsafeFileSystemRepresentation { path in
                        path.map { followingLinks ? stat($0, &info) : lstat($0, &info) } ?? -1
                    }
                    continuation.resume(returning: true)
                }
            }
        }) ?? false
    }

    /// Read-only checks run beside the file queue: a volume that stops responding holds up only the checks of its
    /// own files, not every open and save.
    func inspect<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            inspections.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    static func loadImage(_ requestedURL: URL, beforeDecodingImage: () throws -> Void = {}) throws -> LoadedImage? {
        let url = canonical(requestedURL)
        // Every file opened passes through here first, text included. Telling whether it is an image reads only its
        // header and never reports a change: Finder, Launch Services and Spotlight write tags, the last used date and
        // other extended attributes while a file opens, and counting those made opening fail with "The file changed".
        return try retryingMetadataChanges { _ in
            guard let kind = imageKind(of: url) else { return nil }
            try beforeDecodingImage()
            return try loadImageOnce(url, kind: kind)
        }
    }

    private enum ImageKind {
        case png, jpeg, other
    }

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Identifies image data without reading the whole file.
    private static func imageKind(of url: URL) -> ImageKind? {
        // A regular file only: opening a FIFO or a device to look at its first bytes could wait forever.
        guard (try? fileState(url)) != nil else { return nil }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { return nil }
        var signature = [UInt8](repeating: 0, count: pngSignature.count)
        let count = Darwin.read(descriptor, &signature, signature.count)
        close(descriptor)
        guard count > 0 else { return nil }
        if count == signature.count, signature == pngSignature { return .png }
        if signature.prefix(3).elementsEqual([0xFF, 0xD8, 0xFF]) { return .jpeg }
        guard let header = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(header),
              UTType(identifier as String)?.conforms(to: .image) == true else { return nil }
        return .other
    }

    /// A preview is never saved back, so only a change of its bytes makes the read invalid, not a change of metadata.
    private static func loadImageOnce(_ url: URL, kind: ImageKind) throws -> LoadedImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let (loaded, version) = try readStableFile(url, expected: nil, checkingDataOnly: true) {
            handle, version -> CGImage? in
            guard version.size > 0 else { return nil }
            let signature = try handle.read(upToCount: 8) ?? Data()
            let currentKind: ImageKind = if signature.elementsEqual(pngSignature) { .png }
                else if signature.prefix(3).elementsEqual([0xFF, 0xD8, 0xFF]) { .jpeg }
                else { .other }
            guard currentKind == kind else { throw DocumentError.changedOnDisk }
            // Without an end marker the file was cut short, by an interrupted download or copy. ImageIO still shows
            // what is there, as Preview does, so the whole file is read; refusing it made such files fail to open with
            // "isn't in the correct format". Padding kept out of the decoder always follows an end marker.
            let size: Int
            switch kind {
            case .png: size = try pngDataLength(from: handle, size: version.size) ?? version.size
            case .jpeg: size = try jpegDataLength(from: handle, size: version.size) ?? version.size
            case .other: size = version.size
            }
            try handle.seek(toOffset: 0)
            let data = try readContents(from: handle, size: size)
            return try ReadActivity.computing {
                guard let source = CGImageSourceCreateWithData(data as CFData, options),
                      let pixels = decodeImage(source) else { throw CocoaError(.fileReadCorruptFile) }
                return pixels
            }
        }
        return loaded.map { LoadedImage(url: url, version: version, pixels: $0) }
    }

    /// PNG ends with IEND. Skip chunk contents when finding it, so trailing data never goes into the decoder.
    /// Nil when there is no IEND.
    private static func pngDataLength(from handle: FileHandle, size: Int) throws -> Int? {
        var offset = 8
        while size - offset >= 12 {
            try handle.seek(toOffset: UInt64(offset))
            guard let header = try handle.read(upToCount: 8), header.count == 8 else { throw DocumentError.changedOnDisk }
            ReadActivity.progressed()
            let length = Int(header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) })
            // A chunk has an 8-byte header and a 4-byte CRC in addition to its data.
            guard length <= size - offset - 12 else { break }
            offset += length + 12
            if length == 0, header.suffix(4).elementsEqual([0x49, 0x45, 0x4E, 0x44]) { return offset }
        }
        return nil
    }

    /// Skip JPEG segments and stop at the first end marker outside a segment. Tail padding is not image data.
    /// Nil when no end marker is found.
    private static func jpegDataLength(from handle: FileHandle, size: Int) throws -> Int? {
        var offset = 2
        var pendingMarker: UInt8?
        var sawScan = false
        while offset < size || pendingMarker != nil {
            let marker: UInt8
            if let pendingMarker {
                marker = pendingMarker
            } else {
                try handle.seek(toOffset: UInt64(offset))
                guard let prefix = try handle.read(upToCount: 1), prefix == Data([0xFF]) else { return nil }
                repeat {
                    guard let code = try handle.read(upToCount: 1)?.first else { return nil }
                    offset += 1
                    if code != 0xFF { marker = code; break }
                } while true
                offset += 1
            }
            pendingMarker = nil
            if marker == 0xD9, sawScan { return offset }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { continue }
            try handle.seek(toOffset: UInt64(offset))
            guard let bytes = try handle.read(upToCount: 2), bytes.count == 2 else { return nil }
            let length = Int(bytes[0]) << 8 | Int(bytes[1])
            guard length >= 2, length <= size - offset else { return nil }
            offset += length
            guard marker == 0xDA else { continue }
            sawScan = true
            try handle.seek(toOffset: UInt64(offset))
            var afterFF = false
            scan: while offset < size {
                guard let block = try handle.read(upToCount: min(1 << 20, size - offset)), !block.isEmpty else {
                    throw DocumentError.changedOnDisk
                }
                ReadActivity.progressed()
                for byte in block {
                    offset += 1
                    if afterFF {
                        if byte == 0xFF { continue }
                        afterFF = false
                        if byte == 0x00 || (0xD0...0xD7).contains(byte) { continue }
                        pendingMarker = byte
                        break scan
                    }
                    afterFF = byte == 0xFF
                }
                if pendingMarker != nil { break }
            }
        }
        return nil
    }

    private static func decodeImage(_ source: CGImageSource) -> CGImage? {
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
        let pixels: CGImage?
        if orientation != 1, let width = properties?[kCGImagePropertyPixelWidth] as? Int,
           let height = properties?[kCGImagePropertyPixelHeight] as? Int {
            pixels = CGImageSourceCreateThumbnailAtIndex(source, index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        } else {
            pixels = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        return pixels
    }

    /// `fallback` is the encoding the file had before; it is used only when the bytes have no BOM and are not UTF-8.
    static func load(_ requestedURL: URL, encoding: TextEncoding? = nil, fallback: TextEncoding? = nil,
                     expected: FileVersion? = nil) throws -> LoadedFile {
        let url = canonical(requestedURL)
        return try retryingMetadataChanges { _ in try loadOnce(url, encoding: encoding, fallback: fallback, expected: expected) }
    }

    func loadText(_ url: URL, encoding: TextEncoding?, fallback: TextEncoding?, expected: FileVersion) throws -> LoadedFile {
        beforeReadingText?(url)
        return try Self.load(url, encoding: encoding, fallback: fallback, expected: expected)
    }

    /// Repeats `read` when the file changes while it is read. Launch Services and Spotlight change metadata at any moment;
    /// a file that keeps changing is reported. `read` receives the attempt number.
    static func retryingMetadataChanges<T>(_ read: (Int) throws -> T) throws -> T {
        for attempt in 0..<2 {
            do { return try read(attempt) } catch DocumentError.changedOnDisk { continue }
        }
        return try read(2)
    }

    private static func loadOnce(_ url: URL, encoding: TextEncoding?, fallback: TextEncoding?, expected: FileVersion?) throws -> LoadedFile {
        guard let current = try version(url) else { throw CocoaError(.fileReadNoSuchFile) }
        if let expected, !current.matchesDataAttributes(expected) { throw DocumentError.changedOnDisk }
        let ((data, volumeUUID), before) = try readStableFile(url, expected: current) { handle, version in
            (try readContents(from: handle, size: version.size), volumeUUID(ofDescriptor: handle.fileDescriptor))
        }
        let (fingerprint, decoded, index) = try ReadActivity.computing {
            let decoded = try FileCodec.decode(data, requested: encoding, fallback: fallback)
            return (Data(SHA256.hash(data: data)), decoded, LineIndex(decoded.text))
        }
        guard let latest = try version(url) else { throw DocumentError.changedOnDisk }
        if !latest.matchesVersion(before) {
            // Launch Services can tag the file while it decodes. Verify the bytes before accepting the new stamp.
            guard latest.matchesDataAttributes(before), try self.fingerprint(of: url, expected: latest) == fingerprint else {
                throw DocumentError.changedOnDisk
            }
        }
        return LoadedFile(url: url, version: latest, volumeUUID: volumeUUID, fingerprint: fingerprint, decoded: decoded,
                          index: index, longestLine: index.longestLine)
    }

    static func readBytes(_ url: URL, expected: FileVersion? = nil) throws -> (data: Data, version: FileVersion) {
        try readStableFile(url, expected: expected) { handle, version in
            try readContents(from: handle, size: version.size)
        }
    }

    /// Reads in blocks of 4 MB, each of which counts as progress for a read that watches for a stalled volume.
    private static func readContents(from handle: FileHandle, size: Int) throws -> Data {
        guard size > 0 else { return Data() }
        var data = Data(count: size)
        var offset = 0
        let descriptor = handle.fileDescriptor
        try data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            while offset < size {
                let count = Darwin.read(descriptor, base + offset, min(size - offset, 4 << 20))
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if count == 0 { break }
                offset += count
                ReadActivity.progressed()
            }
        }
        guard offset == size else { throw DocumentError.changedOnDisk }
        return data
    }

    static func fingerprint(of url: URL, expected: FileVersion) throws -> Data {
        try readStableFile(url, expected: expected) { handle, version in
            try fingerprint(from: handle, size: version.size)
        }.0
    }

    private static func fingerprint(from handle: FileHandle, size: Int) throws -> Data {
        var hash = SHA256()
        var remaining = size
        while remaining > 0 {
            let count = min(remaining, 1_048_576)
            guard let block = try handle.read(upToCount: count), block.count == count else { throw DocumentError.changedOnDisk }
            ReadActivity.progressed()
            hash.update(data: block)
            remaining -= count
        }
        return Data(hash.finalize())
    }

    /// Reads `url` and confirms it did not change meanwhile. By default the change time counts too, which also catches a
    /// rewrite within one modification time step; text relies on that and retries reads that only metadata disturbed.
    /// `checkingDataOnly` compares identity, size and modification time, for reads whose result is never saved back.
    private static func readStableFile<T>(_ url: URL, expected: FileVersion?, checkingDataOnly: Bool = false,
                                          read: (FileHandle, FileVersion) throws -> T) throws -> (T, FileVersion) {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else {
            if errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let before = try version(of: descriptor)
        if let expected, !before.matchesVersion(expected) { throw DocumentError.changedOnDisk }
        let result = try read(handle, before)
        func unchanged(_ current: FileVersion?) -> Bool {
            checkingDataOnly ? current?.matchesDataAttributes(before) == true : current?.matchesVersion(before) == true
        }
        guard unchanged(try version(of: descriptor)), unchanged(try version(url)) else {
            throw DocumentError.changedOnDisk
        }
        return (result, before)
    }

    /// Only local APFS gives us the timestamp precision used by the metadata fast path.
    static func hasReliableModificationTimes(at url: URL) -> Bool {
        var volume = statfs()
        let result = url.withUnsafeFileSystemRepresentation { path in path.map { statfs($0, &volume) } ?? -1 }
        guard result == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        return withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) == "apfs" }
    }

    /// Captures the destination approved in Save As. The person agreed to replace the file at that path.
    static func replacementPrecondition(at url: URL, current: FileVersion?) -> WritePrecondition {
        guard let current else { return .absent }
        return .exactly(current)
    }

    /// Returns the state that passed verification, including after a retry. For `.absent` it must be missing.
    static func verifiedState(_ precondition: WritePrecondition, at url: URL, current: FileState?) throws -> FileState? {
        switch precondition {
        case .absent:
            guard current == nil else { throw DocumentError.changedOnDisk }
            return nil
        case .exactly(let version):
            guard let current, current.version.matchesVersion(version) else { throw DocumentError.changedOnDisk }
            return current
        case .sameContent(let version, let fingerprint):
            guard let current else { throw DocumentError.changedOnDisk }
            if current.version.matchesVersion(version), hasReliableModificationTimes(at: url) { return current }
            guard let fingerprint, current.version.size == version.size else { throw DocumentError.changedOnDisk }
            return try verifiedBytes(version, fingerprint: fingerprint, at: url, current: current)
        }
    }

    private static func verifiedBytes(_ version: FileVersion, fingerprint: Data, at url: URL,
                                      current: FileState) throws -> FileState {
        let matched = try retryingMetadataChanges { attempt -> FileState? in
            guard let latest = attempt == 0 ? current : try fileState(url), latest.version.size == version.size else { return nil }
            return try self.fingerprint(of: url, expected: latest.version) == fingerprint ? latest : nil
        }
        guard let matched else { throw DocumentError.changedOnDisk }
        return matched
    }

    /// Creates the missing folders above a draft's file at `url` and returns them, outermost first, so a failed write
    /// can remove them. `anchor` is the closest folder that existed when the draft opened. It must still be at its path:
    /// the same folder on the same volume. Folders between it and the file may have appeared since, for example made by
    /// another draft's save, but they must lie inside the anchor. Otherwise a folder link was moved, a missing folder
    /// became a link or the mount point of another disk, or another disk is mounted in place of the draft's, and the
    /// save asks for Save As instead of putting the file somewhere the person never named.
    static func createFolders(for url: URL, anchoredAt anchor: FolderAnchor) throws -> [URL] {
        guard case .folder(let current) = folderState(at: URL(fileURLWithPath: anchor.path)), current.identity == anchor.identity,
              anchor.volumeUUID == nil || current.volumeUUID == anchor.volumeUUID,
              let nearest = nearestFolder(above: url), lies(nearest, inside: anchor) else {
            throw DocumentError.draftLocationChanged
        }
        return try createMissingFolders(for: url)
    }

    /// True when `folder`, the closest existing folder above a draft's file, is its anchor or lies inside it on the
    /// anchor's volume once links are resolved. A folder that was missing when the draft opened can since have become a
    /// link to any folder, which the write follows: a save then put the draft outside the folder it opened for without
    /// a question. A disk mounted at such a folder lies inside by path but is another volume. Folders are compared by
    /// device and inode, never by name (AGENTS.md, “Threat model”).
    private static func lies(_ folder: FolderAnchor, inside anchor: FolderAnchor) -> Bool {
        guard folder.identity.device == anchor.identity.device else { return false }
        let resolved = URL(fileURLWithPath: folder.path).withUnsafeFileSystemRepresentation { path in
            path.flatMap { realpath($0, nil) }
        }
        guard let resolved else { return false }
        defer { free(resolved) }
        // A resolved path holds no links, so every folder above it is the physical parent of the one below.
        var path = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        while true {
            var info = stat()
            let status = path.withUnsafeFileSystemRepresentation { name in name.map { lstat($0, &info) } ?? -1 }
            guard status == 0 else { return false }
            if FileIdentity(device: info.st_dev, inode: info.st_ino) == anchor.identity { return true }
            guard path.path != "/" else { return false }
            path = path.deletingLastPathComponent()
        }
    }

    /// Creates the missing folders above a file deleted on disk, only while the closest existing folder is on the
    /// device, and on a volume with the UUID, the file was on. The empty mount point of a disk that is away is a folder
    /// on the startup disk, and another disk at that mount point can repeat the device number.
    static func createFolders(for url: URL, onDevice device: Int32, volumeUUID: Data?) throws -> [URL] {
        guard let nearest = nearestFolder(above: url), nearest.identity.device == device,
              volumeUUID == nil || nearest.volumeUUID == volumeUUID else {
            throw DocumentError.draftLocationChanged
        }
        return try createMissingFolders(for: url)
    }

    private static func createMissingFolders(for url: URL) throws -> [URL] {
        var missing: [URL] = []
        var folder = url.deletingLastPathComponent().standardizedFileURL
        while folder.path != "/", !FileManager.default.fileExists(atPath: folder.path) {
            missing.insert(folder, at: 0)
            folder = folder.deletingLastPathComponent()
        }
        // A missing folder in /Volumes is a disk that is not connected; making it would put the file on the startup disk.
        if let outermost = missing.first, outermost.deletingLastPathComponent().path == "/Volumes" {
            throw CocoaError(.fileWriteVolumeReadOnly, userInfo: [NSFilePathErrorKey: outermost.path])
        }
        var created: [URL] = []
        do {
            for folder in missing {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                created.append(folder)
            }
        } catch {
            removeEmptyFolders(created)
            throw error
        }
        return created
    }

    /// Removes folders `createFolders` made, innermost first, as long as they are still empty.
    static func removeEmptyFolders(_ folders: [URL]) {
        for folder in folders.reversed() where rmdir(folder.path) != 0 { return }
    }

    /// `copied` is true when the volume needed a copy; `version` then describes the verified copy.
    /// The file is identified by `precondition`, its bytes; a move to another volume fails in the kernel.
    static func rename(_ url: URL, to destination: URL, keeping precondition: WritePrecondition)
        throws -> (url: URL, version: FileVersion?, copied: Bool) {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var result: Result<(url: URL, version: FileVersion?, copied: Bool), Error>?
        coordinator.coordinate(writingItemAt: url, options: .forMoving, writingItemAt: destination, options: .forReplacing,
                               error: &coordinationError) { source, target in
            result = Result {
                _ = try verifiedState(precondition, at: source, current: fileState(source))
                let copy: FileVersion?
                do {
                    copy = try moveExclusively(source, to: target)
                } catch let error as POSIXError where error.code == .EEXIST {
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: target])
                }
                coordinator.item(at: source, didMoveTo: target)
                return (target, copy ?? (try? version(target)), copy != nil)
            }
        }
        if let result { return try result.get() }
        if let coordinationError { throw coordinationError }
        throw CocoaError(.fileWriteUnknown)
    }

    /// Moves `from` to `destination` only if nothing is there, failing with EEXIST otherwise. Returns the version of
    /// a verified copy when the volume needed one.
    @discardableResult
    static func moveExclusively(_ from: URL, to destination: URL) throws -> FileVersion? {
        let status = from.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target in
                guard let source, let target else { return Int32(-1) }
                return renamex_np(source, target, UInt32(RENAME_EXCL))
            }
        }
        guard status != 0 else { return nil }
        let failure = errno
        // exFAT, and some network volumes, have no exclusive rename.
        guard failure == ENOTSUP else { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
        return try moveClaimingName(from, to: destination)
    }

    /// On volumes without exclusive rename, copy into the descriptor opened with O_EXCL. A subsequent change of name
    /// cannot redirect our writes to a different file. Remove the source only after the copy is installed and synced.
    /// Returns the version of a verified copy, or nil when the file itself was moved.
    @discardableResult
    static func moveClaimingName(_ from: URL, to destination: URL, afterClaimingName: () throws -> Void = {}) throws -> FileVersion? {
        let source = from.path
        let target = destination.path
        guard let state = try fileState(from, followingLinks: false) else { throw POSIXError(.ENOENT) }
        let original = state.version
        if state.linkCount > 1, link(source, target) == 0 {
            // A copy would break the relationship between the existing hard links.
            guard try fileState(destination, followingLinks: false)?.version.matchesDataAttributes(original) == true,
                  try fileState(from, followingLinks: false)?.version.matchesDataAttributes(original) == true else {
                throw POSIXError(.EEXIST)
            }
            guard unlink(source) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return nil
        }
        let output = Darwin.open(target, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
                                 mode_t(original.permissions ?? 0o666) & 0o7777)
        if output < 0 {
            let failure = errno
            // A rename that only changes case finds the file itself under the new name on a case-insensitive volume.
            if failure == EEXIST, from.deletingLastPathComponent() == destination.deletingLastPathComponent(),
               from.lastPathComponent.caseInsensitiveCompare(destination.lastPathComponent) == .orderedSame,
               (try? fileState(destination, followingLinks: false))?.version.identity == original.identity {
                guard Darwin.rename(source, target) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return nil
            }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        defer { close(output) }
        let claimed = try version(of: output)
        var cleanupVersion = claimed.size == 0 ? claimed : nil
        defer {
            // Remove an unchanged empty claim or verified copy. A writer can change the contents through the same
            // file descriptor's inode, and exFAT can renumber that inode when data is first written.
            if let cleanupVersion, (try? version(of: output)) == cleanupVersion,
               (try? fileState(destination, followingLinks: false))?.version == cleanupVersion {
                _ = unlink(target)
            }
        }
        try afterClaimingName()
        guard state.linkCount == 1 else { throw DocumentError.hardLinkedFile }
        let (copied, _) = try readStableFile(from, expected: original) { input, _ in
            guard claimed.size == 0, try version(of: output) == claimed,
                  try fileState(destination, followingLinks: false)?.version == claimed else {
                cleanupVersion = nil
                throw POSIXError(.EEXIST)
            }
            guard let copy = copyfile_state_alloc() else { throw POSIXError(.ENOMEM) }
            defer { copyfile_state_free(copy) }
            cleanupVersion = nil
            let copyError: POSIXError? = fcopyfile(input.fileDescriptor, output, copy, copyfile_flags_t(COPYFILE_ALL)) == 0
                ? nil : POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            if copyError == nil {
                keepCopyAttributes(from: input.fileDescriptor, to: output, show: from.lastPathComponent.hasPrefix(".")
                                   && !destination.lastPathComponent.hasPrefix("."))
            }
            let written = try version(of: output)
            if let copyError {
                // On ENOSPC a prefix may have been written. Only remove it if its size and bytes match that copy.
                var transferred: off_t = 0
                guard copyfile_state_get(copy, UInt32(COPYFILE_STATE_COPIED), &transferred) == 0,
                      transferred == written.size else { throw copyError }
            }
            guard written.size <= original.size, try matchesCopiedBytes(input, output: output, count: written.size),
                  try version(of: output) == written else { throw copyError ?? POSIXError(.EEXIST) }
            cleanupVersion = written
            if let copyError { throw copyError }
            guard fsync(output) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return written
        }
        guard copied.size == original.size, try fileState(destination, followingLinks: false)?.version == copied else {
            throw POSIXError(.EEXIST)
        }
        // The source goes only while it is still the file that was copied; a newer file saved in its place stays.
        guard try fileState(from, followingLinks: false)?.version.matchesVersion(original) == true else {
            throw DocumentError.changedOnDisk
        }
        cleanupVersion = nil
        guard unlink(source) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return copied
    }

    private static func matchesCopiedBytes(_ input: FileHandle, output: Int32, count: Int) throws -> Bool {
        let copy = FileHandle(fileDescriptor: output, closeOnDealloc: false)
        try input.seek(toOffset: 0)
        try copy.seek(toOffset: 0)
        var remaining = count
        while remaining > 0 {
            let size = min(1_048_576, remaining)
            guard let expected = try input.read(upToCount: size), expected.count == size,
                  try copy.read(upToCount: size) == expected else { return false }
            remaining -= size
        }
        return true
    }

    private static func keepCopyAttributes(from input: Int32, to output: Int32, show: Bool) {
        var info = stat()
        // exFAT hides files made under dot names. Clear the flag inherited from a temporary file.
        if show, fstat(output, &info) == 0, info.st_flags & UInt32(UF_HIDDEN) != 0 {
            _ = fchflags(output, info.st_flags & ~UInt32(UF_HIDDEN))
        }
        // Keep the source's creation date across a rename.
        guard fstat(input, &info) == 0, info.st_birthtimespec.tv_sec != 0 else { return }
        var created = info.st_birthtimespec
        var attributes = attrlist(bitmapcount: u_short(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: attrgroup_t(ATTR_CMN_CRTIME),
                                  volattr: 0, dirattr: 0, fileattr: 0, forkattr: 0)
        _ = fsetattrlist(output, &attributes, &created, MemoryLayout<timespec>.size, 0)
    }

    /// `permissions` applies to a new file only; a replaced file keeps its own.
    static func save(_ text: String, format: FileFormat, at url: URL, precondition: WritePrecondition,
                     permissions: UInt16? = nil) throws -> FileVersion {
        try save(FileCodec.encode(text, as: format), at: url, precondition: precondition, permissions: permissions)
    }

    /// Writes `data` to a hidden file beside `url` and swaps it in. The displaced file is hashed after the swap and
    /// put back unless it holds the bytes `precondition` names: that check has no gap between check and replace, so
    /// it alone decides whether the file at the path was the tab's, on whatever volume (AGENTS.md, “Threat model”).
    static func save(_ data: Data, at url: URL, precondition: WritePrecondition, permissions: UInt16? = nil,
                     beforeReplacing: () throws -> Void = {},
                     beforeInstallingReplacement: () throws -> Void = {},
                     afterExchange: () throws -> Void = {}) throws -> FileVersion {
        let folder = url.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".N-\(UUID().uuidString).tmp")
        var removeTemporary = true
        // The copy gets the permissions of the file it replaces, so a private file is never readable by others
        // while it waits to be swapped in. A new file gets the default permissions after the umask.
        let existing = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber
        let mode = mode_t(existing?.uint16Value ?? permissions ?? 0o666) & 0o7777
        let descriptor = temporary.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode) } ?? -1
        }
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { withExtendedLifetime(handle) { if removeTemporary { removeStagedFile(temporary, descriptor: descriptor) } } }
        try handle.write(contentsOf: data)

        let replaces = if case .absent = precondition { false } else { true }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var result: Result<FileVersion, Error>?
        coordinator.coordinate(writingItemAt: url, options: replaces ? .forReplacing : [], error: &coordinationError) { destination in
            result = Result {
                let verified = try verifiedState(precondition, at: destination, current: fileState(destination, followingLinks: false))
                let original: Data?
                if let verified {
                    guard verified.linkCount == 1 else { throw DocumentError.hardLinkedFile }
                    let expected: Data?
                    switch precondition {
                    case .sameContent(_, let fingerprint): expected = fingerprint
                    case .exactly, .absent: expected = nil
                    }
                    original = try readStableFile(destination, expected: verified.version) { source, version in
                        try copyReplacementMetadata(from: source.fileDescriptor, to: descriptor, replacing: destination)
                        return try expected ?? fingerprint(from: source, size: version.size)
                    }.0
                } else {
                    original = nil
                }
                try handle.synchronize()
                let staged = try version(of: descriptor)
                if let verified, let original {
                    try beforeReplacing()
                    return try replace(temporary, at: destination, staged: staged, original: verified.version, fingerprint: original,
                                       newData: data, removeTemporary: &removeTemporary,
                                       beforeInstallingReplacement: beforeInstallingReplacement, afterExchange: afterExchange)
                }
                return try install(temporary, at: destination, staged: staged)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }

    /// Flags that forbid replacing a file: Finder's Locked (`uchg`), append-only, and their system variants.
    private static let lockingFlags = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)

    private static func copyReplacementMetadata(from source: Int32, to staged: Int32, replacing destination: URL) throws {
        var original = stat()
        guard fstat(source, &original) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // A locked file cannot be replaced. Copying its flags first would lock the staged copy too: the replacement then
        // fails and the hidden copy stays beside the file, where it cannot be deleted until it is unlocked, one more on
        // every attempt. Refuse before anything is copied, with the message other apps give for a locked file.
        guard original.st_flags & lockingFlags == 0 else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: destination.path, NSURLErrorKey: destination])
        }
        var before = stat()
        guard fstat(staged, &before) == 0, fcopyfile(source, staged, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        keepCopyAttributes(from: source, to: staged, show: original.st_flags & UInt32(UF_HIDDEN) == 0)
        // Give the new contents their own modification time. COPYFILE_STAT copied the old one.
        guard futimens(staged, [before.st_atimespec, before.st_mtimespec]) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// A source ACL can deny deletion after it has been copied to the private staging file. Clear restrictions only
    /// on that exact staged inode when a failed save needs to remove it.
    private static func removeStagedFile(_ url: URL, descriptor: Int32) {
        guard let staged = try? version(of: descriptor),
              (try? fileState(url, followingLinks: false))?.version.identity == staged.identity else { return }
        if unlink(url.path) == 0 { return }
        var info = stat()
        if fstat(descriptor, &info) == 0, info.st_flags & lockingFlags != 0 {
            _ = fchflags(descriptor, info.st_flags & ~lockingFlags)
        }
        if let empty = acl_init(1) {
            _ = acl_set_fd_np(descriptor, empty, ACL_TYPE_EXTENDED)
            _ = acl_free(UnsafeMutableRawPointer(empty))
        }
        _ = unlink(url.path)
    }

    private static func install(_ temporary: URL, at destination: URL, staged: FileVersion) throws -> FileVersion {
        do {
            if let copy = try moveExclusively(temporary, to: destination) { return copy }
        } catch let error as POSIXError where error.code == .EEXIST {
            throw DocumentError.changedOnDisk
        }
        guard let saved = try fileState(destination, followingLinks: false)?.version, staged.matchesDataAttributes(saved) else {
            throw DocumentError.changedOnDisk
        }
        return saved
    }

    /// A replacement receives the old file before anything is deleted. Its fingerprint also catches writes that
    /// fit inside one timestamp step and writes made through a descriptor while the file still had its old name.
    private static func replace(_ temporary: URL, at target: URL, staged: FileVersion, original: FileVersion, fingerprint: Data,
                                newData: Data, removeTemporary: inout Bool,
                                beforeInstallingReplacement: () throws -> Void,
                                afterExchange: () throws -> Void) throws -> FileVersion {
        if renamex_np(temporary.path, target.path, UInt32(RENAME_SWAP)) == 0 {
            removeTemporary = false
            let approved = matchesReplacement(at: temporary, version: original, fingerprint: fingerprint)
            if approved {
                // The displaced original goes first. The staged copy's cleanup only removes the staged inode, so if the
                // check of the new file below fails, an original still here would stay beside the file as a hidden
                // `.N-….tmp` that nothing names.
                guard let displaced = try fileState(temporary, followingLinks: false),
                      displaced.version.matchesDataAttributes(original), displaced.version.permissions == original.permissions,
                      unlink(temporary.path) == 0 else {
                    throw DocumentError.replacementConflict(recovery: temporary)
                }
                try afterExchange()
                guard let saved = try fileState(target, followingLinks: false)?.version, staged.matchesDataAttributes(saved) else {
                    throw DocumentError.changedOnDisk
                }
                return saved
            }
            let written = Data(SHA256.hash(data: newData))
            if matchesReplacement(at: target, version: staged, fingerprint: written),
               renamex_np(temporary.path, target.path, UInt32(RENAME_SWAP)) == 0,
               matchesReplacement(at: temporary, version: staged, fingerprint: written) {
                removeTemporary = true
                throw DocumentError.changedOnDisk
            }
            // Another writer may also change the path during rollback. Keep any file displaced by that exchange.
            throw DocumentError.replacementConflict(recovery: temporary)
        }
        let failure = errno
        if failure == ENOENT { throw DocumentError.changedOnDisk }
        guard failure == ENOTSUP || failure == EOPNOTSUPP else {
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        return try replaceWithoutSwap(temporary, at: target, staged: staged, original: original, fingerprint: fingerprint,
                                      beforeInstallingReplacement: beforeInstallingReplacement)
    }

    private static func matchesReplacement(at url: URL, version: FileVersion, fingerprint: Data) -> Bool {
        guard let state = try? fileState(url, followingLinks: false), state.linkCount == 1,
              version.matchesDataAttributes(state.version), state.version.permissions == version.permissions else { return false }
        return (try? self.fingerprint(of: url, expected: state.version)) == fingerprint
    }

    /// exFAT has no exchange. First capture the current file under a unique name, then rename the new file into the
    /// vacant path (see `renameIntoVacantPath` for why it is a rename and not an exclusive copy).
    private static func replaceWithoutSwap(_ temporary: URL, at target: URL, staged: FileVersion, original: FileVersion,
                                           fingerprint: Data, beforeInstallingReplacement: () throws -> Void) throws -> FileVersion {
        let backup = target.deletingLastPathComponent().appendingPathComponent("Napu Recovery \(UUID().uuidString).bak")
        let claim = Darwin.open(backup.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard claim >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        Darwin.close(claim)
        var removeBackup = true
        defer { if removeBackup { _ = unlink(backup.path) } }
        guard Darwin.rename(target.path, backup.path) == 0 else {
            if errno == ENOENT { throw DocumentError.changedOnDisk }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        removeBackup = false
        do {
            guard matchesReplacement(at: backup, version: original, fingerprint: fingerprint) else {
                throw DocumentError.changedOnDisk
            }
            try beforeInstallingReplacement()
            do { try renameIntoVacantPath(temporary, to: target) }
            catch let error as POSIXError where error.code == .EEXIST { throw DocumentError.changedOnDisk }
            // exFAT keeps the file number across a rename, so this recognizes the staged file.
            guard let saved = try fileState(target, followingLinks: false)?.version, staged.matchesDataAttributes(saved) else {
                throw DocumentError.changedOnDisk
            }
            removeBackup = true
            return saved
        } catch {
            do { try renameIntoVacantPath(backup, to: target) }
            catch { throw DocumentError.replacementConflict(recovery: backup) }
            throw error
        }
    }

    /// DECISION — chosen by the project owner on 2026-11-23, recorded in AGENTS.md (“Replacing files on exFAT”).
    /// Do not change it to an exclusive copy (`moveExclusively`/`moveClaimingName`) without the owner's approval:
    /// the two were swapped back and forth over several reviews.
    ///
    /// Installs into a path this save emptied a moment ago by moving the old file aside. exFAT has neither exchange
    /// nor exclusive rename, so the choice is:
    /// - Rename after checking that the path is still empty (this). One step on exFAT: no partial file is ever at the
    ///   path, and the bytes are written once (60 MB in 0.10–0.12 s). Cost: a file another program creates at this path
    ///   between the check and the rename, a window of two system calls, is replaced.
    /// - Exclusive copy. Never replaces such a file, but writes the bytes a second time (0.19–0.22 s) and leaves a
    ///   partial file at the path while it copies, which an unplugged stick or a crash then leaves behind.
    /// Unplugging a stick mid-save is far more likely than another program creating this exact file in that window.
    /// `testReplacingAFileOnExFATNeverShowsAPartialFileAtItsPath` fails if this becomes a copy again.
    private static func renameIntoVacantPath(_ source: URL, to target: URL) throws {
        var info = stat()
        guard lstat(target.path, &info) != 0, errno == ENOENT else { throw POSIXError(.EEXIST) }
        guard Darwin.rename(source.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

}

final class FileObservation: @unchecked Sendable {
    private let sources: [DispatchSourceFileSystemObject]

    init(url: URL, notify: @escaping @Sendable () -> Void) {
        let events: DispatchSource.FileSystemEvent = [.write, .extend, .rename, .delete, .revoke, .attrib]
        sources = [url, url.deletingLastPathComponent()].compactMap { path in
            let descriptor = path.withUnsafeFileSystemRepresentation { $0.map { open($0, O_EVTONLY | O_CLOEXEC) } ?? -1 }
            guard descriptor >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: .main)
            source.setEventHandler(handler: notify)
            source.setCancelHandler { close(descriptor) }
            source.resume()
            return source
        }
    }

    deinit { sources.forEach { $0.cancel() } }
}
