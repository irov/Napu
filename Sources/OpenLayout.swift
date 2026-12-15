import Darwin
import Foundation

/// What `napu` asks Napu to open: groups of files placed beside each other, from command-line flags or a JSON layout.
indirect enum OpenLayout: Equatable, Sendable {
    /// One tab group. `select` is the path of the tab to show; otherwise the last one opened is shown.
    case group(paths: [String], select: String?)
    /// Groups side by side (`.sideBySide`, JSON `columns`) or on top of each other (`.stacked`, JSON `rows`).
    /// `sizes` are relative and have one entry per child.
    case split(SplitAxis, children: [OpenLayout], sizes: [Double])

    var groupCount: Int {
        switch self {
        case .group: 1
        case .split(_, let children, _): children.reduce(0) { $0 + $1.groupCount }
        }
    }

    /// The files of each group, in order.
    var groups: [[String]] {
        switch self {
        case .group(let paths, _): [paths]
        case .split(_, let children, _): children.flatMap(\.groups)
        }
    }
}

struct OpenLayoutError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// The request file `napu` writes. Version 1 is a header line and absolute paths separated by NUL bytes.
/// Version 2 adds tokens that start with `@`, which no absolute path does:
/// `@split:left|right|above|below` starts a new group beside the previous one, `@base:` names the folder that
/// relative paths in a following `@layout:` JSON text resolve from, `@layout-file:` names a JSON file, and
/// `@wait:` names a file for an older caller. A leading `@reply:` names the result file for `--wait`; `@reply-on-open:`
/// gets the result as soon as the requested tabs open.
/// `@stdin:` transfers a temporary file the caller made for piped input, to open as an untitled document.
enum OpenRequest {
    static let headers = [Data("napu-request 1\n".utf8), Data("napu-request 2\n".utf8)]
    static let standardInputPrefix = "@stdin:"
    static let closeReplyPrefix = "@reply:"
    static let openReplyPrefix = "@reply-on-open:"
    static let maximumGroups = 64
    /// Larger requests are refused rather than cut, which could turn the last name into a different file.
    static let maximumSize = 4 * 1_024 * 1_024
    private static let maximumDepth = 16

    enum Reply: Codable, Equatable, Sendable {
        case accepted(Int32)
        case finished
        case failed(String)

        /// Append a complete record to the caller's existing file. The caller may remove it while Napu is working.
        @discardableResult
        func send(to file: URL) -> Bool {
            guard var data = try? JSONEncoder().encode(self) else { return false }
            data.append(10)
            let descriptor = file.withUnsafeFileSystemRepresentation { path in
                path.map { Darwin.open($0, O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
            }
            guard descriptor >= 0 else { return false }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var state = stat()
            guard fstat(descriptor, &state) == 0, state.st_mode & S_IFMT == S_IFREG else { return false }
            return (try? handle.write(contentsOf: data)) != nil
        }

        static func read(from file: URL) throws -> Reply? {
            let data = try Data(contentsOf: file)
            guard let end = data.lastIndex(of: 10), let record = data[..<end].split(separator: 10).last else { return nil }
            return try JSONDecoder().decode(Reply.self, from: record)
        }
    }

    struct Request: Equatable, Sendable {
        var plan: Plan
        /// The file `napu --wait` watches; it goes away when the tabs the request opened are closed.
        var waitFile: URL?
    }

    struct ReplyAddress {
        let file: URL
        let whenOpened: Bool
    }

    /// A set of files and where its group goes relative to the previous set. The first set's group is the active one,
    /// unless it has a direction, which places it beside the active group.
    struct Set: Equatable, Sendable {
        var direction: SplitDirection?
        var paths: [String] = []
    }

    enum Plan: Equatable, Sendable {
        case sets([Set])
        case layout(OpenLayout)
        case layoutFile(String)
        case standardInput(URL)
    }

    static func plan(_ data: Data) throws -> Plan { try request(data).plan }

    static func encode(_ tokens: [String]) throws -> Data {
        var data = headers[1]
        for token in tokens {
            guard token.utf8.count < maximumSize - data.count else {
                throw OpenLayoutError(message: "The request from napu is too large.")
            }
            data.append(contentsOf: token.utf8)
            data.append(0)
        }
        return data
    }

    static func read(from handle: FileHandle) throws -> Data {
        var data = Data()
        while data.count <= maximumSize {
            let count = min(65_536, maximumSize + 1 - data.count)
            guard let block = try handle.read(upToCount: count), !block.isEmpty else { break }
            data.append(block)
        }
        return data
    }

    static func readFile(_ file: URL) throws -> Data {
        guard try FileStore.version(file) != nil else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try read(from: handle)
    }

    /// Read the return address before decoding the body, so even an invalid request can receive an error.
    static func waitFile(in data: Data, token: String) throws -> URL? {
        let header = headers[1]
        guard data.starts(with: header) else { return nil }
        let body = data.dropFirst(header.count)
        let prefix = token.utf8
        guard body.starts(with: prefix) else { return nil }
        let address = body.dropFirst(prefix.count)
        guard let end = address.firstIndex(of: 0), let path = String(data: address[..<end], encoding: .utf8) else {
            throw OpenLayoutError(message: "The reply address from napu could not be read.")
        }
        return try waitFile(path)
    }

    static func replyAddress(in data: Data) throws -> ReplyAddress? {
        if let file = try waitFile(in: data, token: closeReplyPrefix) { return ReplyAddress(file: file, whenOpened: false) }
        if let file = try waitFile(in: data, token: openReplyPrefix) { return ReplyAddress(file: file, whenOpened: true) }
        return nil
    }

    static func request(_ data: Data) throws -> Request {
        guard let header = headers.first(where: { data.starts(with: $0) }) else {
            throw OpenLayoutError(message: "The list of files from napu could not be read.")
        }
        guard data.count <= maximumSize else { throw OpenLayoutError(message: "The request from napu is too large.") }
        let hasReply = try replyAddress(in: data) != nil
        let tokens = data.dropFirst(header.count).split(separator: 0).dropFirst(hasReply ? 1 : 0)
        if header == headers[1], let first = tokens.first, first.starts(with: standardInputPrefix.utf8) {
            guard tokens.count == 1,
                  let path = String(data: first.dropFirst(standardInputPrefix.utf8.count), encoding: .utf8),
                  let input = temporaryFile(path, prefix: "napu-stdin.") else {
                throw OpenLayoutError(message: "The request from napu does not name a valid standard input file.")
            }
            return Request(plan: .standardInput(input), waitFile: nil)
        }
        var sets = [Set()]
        var base: URL?
        var waitFile: URL?
        for bytes in tokens {
            let token = String(decoding: bytes, as: UTF8.self)
            if token.hasPrefix("@wait:") {
                guard !hasReply else { throw OpenLayoutError(message: "The request from napu names two reply files.") }
                waitFile = try self.waitFile(String(token.dropFirst(6)))
            } else if token.hasPrefix("/") {
                sets[sets.count - 1].paths.append(token)
            } else if token.hasPrefix("@split:") {
                guard let direction = SplitDirection.allCases.first(where: { $0.rawValue.lowercased() == token.dropFirst(7) }) else {
                    throw OpenLayoutError(message: "Unknown direction in the request from napu: \(token)")
                }
                // A direction before any file places the first group beside the active one.
                if sets.count == 1, sets[0].paths.isEmpty, sets[0].direction == nil { sets[0].direction = direction }
                else { sets.append(Set(direction: direction)) }
            } else if token.hasPrefix("@base:") {
                base = URL(fileURLWithPath: String(token.dropFirst(6)), isDirectory: true)
            } else if token.hasPrefix("@layout:") {
                let folder = base ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                return Request(plan: .layout(try layout(fromJSON: Data(token.dropFirst(8).utf8), base: folder)), waitFile: waitFile)
            } else if token.hasPrefix("@layout-file:") {
                return Request(plan: .layoutFile(String(token.dropFirst(13))), waitFile: waitFile)
            } else {
                throw OpenLayoutError(message: "The request from napu has an unknown part: \(token.prefix(40)). Update napu or Napu.")
            }
        }
        if sets.count > maximumGroups { throw OpenLayoutError(message: "napu can open at most \(maximumGroups) groups at once.") }
        return Request(plan: .sets(sets), waitFile: waitFile)
    }

    /// Only a `napu-wait.*` file in the per-user temporary folder may be named, because Napu deletes it.
    private static func waitFile(_ path: String) throws -> URL {
        guard let url = temporaryFile(path, prefix: "napu-wait.") else {
            throw OpenLayoutError(message: "The request from napu names a file Napu does not wait on.")
        }
        return url
    }

    private static func temporaryFile(_ path: String, prefix: String) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path)
        let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        guard url.lastPathComponent.hasPrefix(prefix),
              url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == folder else { return nil }
        return url
    }

    /// Checks the files of a request against the disk: folders and links to missing files are refused, as is a file
    /// named in two groups, which could not be in both. Runs off the main thread.
    static func check(_ groups: [[String]]) throws {
        var checked = GroupFiles()
        for (index, paths) in groups.enumerated() {
            for path in paths { try checked.add(readPath(path), to: index) }
        }
    }

    struct CheckedPath: Sendable {
        let name: String
        let url: URL
        let identity: FileIdentity?
    }

    /// An existing file is one file under any path or link that leads to it. A missing file is its resolved path as
    /// written: Napu does not fold names by any volume's case rules (AGENTS.md, “CLI drafts for missing files”).
    struct GroupFiles {
        private var seen: [URL: Int] = [:]
        private var identities: [FileIdentity: Int] = [:]

        mutating func add(_ path: CheckedPath, to index: Int) throws {
            if seen[path.url, default: index] != index || (path.identity.flatMap { identities[$0] } ?? index) != index {
                throw OpenLayoutError(message: "\(path.name) is named in two groups; a file can be in one group only.")
            }
            seen[path.url] = index
            if let identity = path.identity { identities[identity] = index }
        }
    }

    static func readPath(_ path: String) throws -> CheckedPath {
        let name = (path as NSString).abbreviatingWithTildeInPath
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) {
            if isFolder.boolValue { throw OpenLayoutError(message: "\(name) is a folder.") }
        } else if (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil {
            throw OpenLayoutError(message: "\(name) is a link to a missing file.")
        }
        let url = FileStore.canonical(URL(fileURLWithPath: path))
        return CheckedPath(name: name, url: url, identity: try FileStore.version(url)?.identity)
    }

    /// Reads a JSON layout. A node is a list of file names (one tab group), `{"tabs": [...], "select": "..."}`,
    /// or `{"columns": [nodes]}` / `{"rows": [nodes]}`. An object inside columns or rows may give its own `"size"`:
    /// a number is a relative weight (items without one count as 1), and a percentage such as `"60%"` is an exact
    /// share, with items without a size splitting the rest. For the usual cases a file name alone is a group with that
    /// one tab, and a list of lists is columns: `[["a", "b"], ["c"]]`. Paths may be absolute, start with `~/`, or be
    /// relative to `base`.
    static func layout(fromJSON data: Data, base: URL?) throws -> OpenLayout {
        guard data.count <= maximumSize else { throw OpenLayoutError(message: "The layout from napu is too large.") }
        let value: Any
        do { value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }
        catch { throw OpenLayoutError(message: "The layout is not valid JSON: \(error.localizedDescription)") }
        if (value as? [String: Any])?["size"] != nil {
            throw OpenLayoutError(message: "layout: size belongs to an item inside columns or rows.")
        }
        let layout = try node(value, at: "layout", base: base, depth: 0)
        guard layout.groupCount <= maximumGroups else {
            throw OpenLayoutError(message: "The layout has \(layout.groupCount) groups; at most \(maximumGroups) are allowed.")
        }
        return layout
    }

    private enum Size: Equatable {
        case weight(Double)
        case percent(Double)
    }

    private static func node(_ value: Any, at path: String, base: URL?, depth: Int) throws -> OpenLayout {
        guard depth <= maximumDepth else { throw OpenLayoutError(message: "\(path): the layout is nested too deeply.") }
        if let name = value as? String {
            return .group(paths: try files([name], at: path, base: base), select: nil)
        }
        if let items = value as? [Any] {
            if items.allSatisfy({ $0 is String }) { return .group(paths: try files(items, at: path, base: base), select: nil) }
            guard items.allSatisfy({ !($0 is String) }) else {
                throw OpenLayoutError(message: "\(path): a list holds either file names (one group) or groups (columns), not both.")
            }
            // A list of groups is the short form of columns.
            return try split(.sideBySide, items, at: path, base: base, depth: depth)
        }
        guard let object = value as? [String: Any] else {
            throw OpenLayoutError(message: "\(path): expected a file name, a list of file names, or an object with tabs, columns or rows.")
        }
        if object["sizes"] != nil {
            throw OpenLayoutError(message: "\(path): \"sizes\" is gone; give each item its own \"size\", such as \"size\": 2 or \"size\": \"60%\".")
        }
        let known: Swift.Set<String> = ["tabs", "select", "columns", "rows", "size"]
        if let unknown = object.keys.sorted().first(where: { !known.contains($0) }) {
            throw OpenLayoutError(message: "\(path): unknown key \"\(unknown)\". Use tabs, select, columns, rows or size.")
        }
        let kinds = ["tabs", "columns", "rows"].filter { object[$0] != nil }
        guard kinds.count == 1, let kind = kinds.first else {
            throw OpenLayoutError(message: "\(path): give exactly one of tabs, columns or rows.")
        }
        if kind == "tabs" {
            guard let names = object["tabs"] as? [Any] else { throw OpenLayoutError(message: "\(path).tabs: expected a list of file names.") }
            let paths = try files(names, at: path + ".tabs", base: base)
            var selected: String?
            if let select = object["select"] {
                guard let name = select as? String else { throw OpenLayoutError(message: "\(path).select: expected a file name.") }
                let resolved = try resolve(name, base: base)
                guard paths.contains(resolved) else {
                    throw OpenLayoutError(message: "\(path).select: \"\(name)\" is not one of the tabs.")
                }
                selected = resolved
            }
            return .group(paths: paths, select: selected)
        }
        guard object["select"] == nil else { throw OpenLayoutError(message: "\(path): select belongs to a group with tabs.") }
        guard let items = object[kind] as? [Any], !items.isEmpty else {
            throw OpenLayoutError(message: "\(path).\(kind): expected a non-empty list.")
        }
        return try split(kind == "columns" ? .sideBySide : .stacked, items, at: "\(path).\(kind)", base: base, depth: depth)
    }

    /// Columns or rows: each item is a node, and an object item may carry its own size.
    private static func split(_ axis: SplitAxis, _ items: [Any], at path: String, base: URL?, depth: Int) throws -> OpenLayout {
        let children = try items.enumerated().map { try node($0.element, at: "\(path)[\($0.offset)]", base: base, depth: depth + 1) }
        let sizes = try items.enumerated().map { try size($0.element, at: "\(path)[\($0.offset)]") }
        let shares = try self.shares(sizes, at: path)
        return children.count == 1 ? children[0] : .split(axis, children: children, sizes: shares)
    }

    private static func size(_ value: Any, at path: String) throws -> Size? {
        guard let object = value as? [String: Any], let given = object["size"] else { return nil }
        if let number = given as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
           number.doubleValue.isFinite, number.doubleValue > 0 {
            return .weight(number.doubleValue)
        }
        if let text = given as? String, text.hasSuffix("%"),
           let percent = Double(text.dropLast().trimmingCharacters(in: .whitespaces)), percent > 0, percent <= 100 {
            return .percent(percent)
        }
        throw OpenLayoutError(message: "\(path).size: expected a positive number or a percentage such as \"60%\".")
    }

    /// Relative shares of the items of one list. Numbers are weights, 1 when missing. Percentages are exact, and items
    /// without a size split what is left; percentages that all items give must add up to 100%, give or take rounding.
    private static func shares(_ sizes: [Size?], at path: String) throws -> [Double] {
        let percents = sizes.compactMap { size -> Double? in if case .percent(let value)? = size { return value } else { return nil } }
        guard !percents.isEmpty else {
            return sizes.map { size in if case .weight(let value)? = size { return value } else { return 1 } }
        }
        guard !sizes.contains(where: { if case .weight? = $0 { return true } else { return false } }) else {
            throw OpenLayoutError(message: "\(path): sizes in one list are either numbers or percentages, not both.")
        }
        let total = percents.reduce(0, +)
        guard total <= 100.0001 else {
            throw OpenLayoutError(message: "\(path): the sizes add up to \(total.formatted())%, more than 100%.")
        }
        let unsized = sizes.filter { $0 == nil }.count
        guard unsized > 0 else {
            // Rounded shares such as 33% three times are fine; a clear shortfall is a mistake, since space cannot stay empty.
            guard total >= 99 else {
                throw OpenLayoutError(message: "\(path): the sizes add up to \(total.formatted())%. Make them add up to 100%, "
                                      + "or leave one item without a size to take the rest.")
            }
            return percents
        }
        let rest = (100 - total) / Double(unsized)
        guard rest > 0.0001 else {
            throw OpenLayoutError(message: "\(path): the sizes add up to 100%, leaving nothing for the items without a size.")
        }
        return sizes.map { size in if case .percent(let value)? = size { return value } else { return rest } }
    }

    private static func files(_ names: [Any], at path: String, base: URL?) throws -> [String] {
        try names.enumerated().map { index, name in
            guard let name = name as? String, !name.isEmpty else {
                throw OpenLayoutError(message: "\(path)[\(index)]: expected a file name.")
            }
            return try resolve(name, base: base)
        }
    }

    private static func resolve(_ name: String, base: URL?) throws -> String {
        let expanded = (name as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL.path }
        guard let base else {
            throw OpenLayoutError(message: "the current folder no longer exists. Use absolute paths or cd to another folder.")
        }
        return base.appendingPathComponent(expanded).standardizedFileURL.path
    }
}
