import AppKit
import Darwin
import Dispatch

/// `napu`, the command line tool. The script in SharedSupport/bin runs Napu's own executable with
/// `--napu-command`, so the arguments are read here with the same code that reads JSON layouts in the app: mistakes are
/// reported in Terminal with an exit status, before anything opens. The request goes to Napu as a `napu-request.*`
/// file in the per-user temporary folder, opened with `open -a`.
enum CommandLineTool {
    static let flag = "--napu-command"

    static let help = """
    napu: open files in Napu from Terminal.

      napu FILE...                 Open files of any kind as tabs, in the order given. A file that does not exist yet
                                   opens as an empty tab; the first save writes it to that path, creating folders.
      napu --columns A B C         Each file in its own group, side by side (--rows: on top of each other).
      napu A B --right C --below D Put the files after a flag into a new group beside the previous group:
                                   --left, --right, --above (--top) or --below (--bottom). A row of the same
                                   flag shares the space equally.
      napu --layout FILE|JSON|-    Arrange the window as a layout described in JSON: a file, inline text, or standard
                                   input. Open tabs the layout does not name stay in its first group.
      napu --wait ...              Return only after the tabs napu opened are closed (-w), for EDITOR="napu -w".
                                   A request that could not open every file, or a quit with unsaved edits in
                                   a requested file, returns an error.
      napu -- FILE...              Names after -- are files even if they start with -.
      napu --mcp                   Serve local agent tools over MCP stdio.
      napu --api                   Read one JSON request per line. Use tools/list for the command schemas.
      COMMAND | napu               Open standard input in a new untitled tab and return when it opens.

    A JSON layout node is a file, a list of files (one tab group), {"tabs": [...], "select": "file"}, or
    {"columns": [...]} / {"rows": [...]} of nodes; a list of lists is columns. Any object inside columns or rows can
    have its own "size": a number is a weight (1 when missing), "60%" an exact share. Relative paths start from the
    JSON file's folder, or from the current folder for inline text and standard input. Example:
      napu --layout '{"columns": [{"size": "60%", "tabs": ["a.swift", "b.swift"]}, {"rows": ["README.md", "todo.md"]}]}'
    """

    static let usage = """
    usage: napu [-w] [FILE ...] [--left|--right|--above|--below FILE ...] ...
           napu [-w] --columns|--rows FILE ...
           napu [-w] --layout FILE|JSON|-
           napu [-w] -- FILE ...
           COMMAND | napu [-w] [-]
    """

    struct Failure: Error, Equatable {
        /// 2 for a mistake in the arguments, 1 for anything else.
        var status: Int32
        var message: String
    }

    /// What the arguments ask for.
    enum Action: Equatable {
        case help
        /// Just bring Napu forward.
        case activate
        /// The request tokens after the header. `readsInput` adds standard input as an untitled tab.
        case request(tokens: [String], readsInput: Bool, waits: Bool)
    }

    /// Reads the arguments. `directory` is the current folder, nil when it was deleted; `input` reads standard input,
    /// for `--layout -`. The Store launcher leaves disk checks to the window, which can ask for file access.
    static func action(for arguments: [String], in directory: URL?, inputIsTerminal: Bool,
                       defersFileAccess: Bool = false,
                       input: () throws -> Data) throws -> Action {
        // Only a relative name needs the current folder: --help, absolute paths and piped input work without it.
        func folder() throws -> URL {
            guard let directory else {
                throw Failure(status: 1, message: "the current folder no longer exists; use absolute paths or cd to another folder")
            }
            return directory
        }
        func resolve(_ name: String) throws -> URL {
            name.hasPrefix("/") ? URL(fileURLWithPath: name) : try folder().appendingPathComponent(name)
        }
        var arguments = arguments
        var waits = false
        // --wait counts anywhere before --.
        let end = arguments.firstIndex(of: "--") ?? arguments.endIndex
        let waitFlags = arguments[..<end].indices.filter { ["-w", "--wait"].contains(arguments[$0]) }
        for index in waitFlags.reversed() { arguments.remove(at: index) }
        waits = !waitFlags.isEmpty

        if arguments.first == "-h" || arguments.first == "--help" { return .help }
        if arguments.isEmpty || arguments == ["-"] {
            if arguments.isEmpty && inputIsTerminal {
                guard !waits else { throw Failure(status: 2, message: "--wait needs files to wait for.\n" + usage) }
                return .activate
            }
            return .request(tokens: [], readsInput: true, waits: waits)
        }

        if arguments.first == "--layout" {
            guard arguments.count == 2 else { throw Failure(status: 2, message: usage) }
            let source = arguments[1]
            let json: Data
            let base: URL?
            if source == "-" {
                json = try input()
                base = directory
            } else if !((try? resolve(source)).map(isFile) ?? false),
                      let first = source.first(where: { !$0.isWhitespace }), first == "{" || first == "[" {
                json = Data(source.utf8)
                base = directory
            } else {
                let file = try resolve(source)
                if defersFileAccess {
                    return .request(tokens: ["@layout-file:" + file.path], readsInput: false, waits: waits)
                }
                guard let data = try? OpenRequest.readFile(file) else {
                    throw Failure(status: 1, message: "\(source) is not a layout file")
                }
                json = data
                base = file.deletingLastPathComponent()
            }
            guard let text = String(data: json, encoding: .utf8), !text.contains("\0") else {
                throw Failure(status: 1, message: "the layout is not UTF-8 text")
            }
            do {
                let layout = try OpenRequest.layout(fromJSON: json, base: base)
                if !defersFileAccess { try OpenRequest.check(layout.groups) }
            } catch {
                throw Failure(status: 1, message: error.localizedDescription)
            }
            return .request(tokens: ["@base:" + (base?.path ?? "/"), "@layout:" + text], readsInput: false, waits: waits)
        }

        var tokens: [String] = []
        var groups: [[String]] = [[]]
        var filesOnly = false
        var each: String?          // right or below after --columns or --rows: every file gets its own group
        var emitted = false        // a file has been written, so the next --columns file starts a new group
        var splitOpen = false      // a group was just started by a flag and has no file yet
        var lastFlag = ""
        let directions = ["--left": "left", "--right": "right", "--above": "above", "--top": "above",
                          "--below": "below", "--bottom": "below"]
        func split(_ direction: String) {
            tokens.append("@split:" + direction)
            groups.append([])
        }
        for argument in arguments {
            if !filesOnly {
                switch argument {
                case "--": filesOnly = true; continue
                case "--columns": each = "right"; continue
                case "--rows": each = "below"; continue
                case "--layout": throw Failure(status: 1, message: "--layout takes one layout and no other arguments")
                default:
                    if let direction = directions[argument] {
                        if splitOpen { throw Failure(status: 2, message: "\(argument) follows another flag; put files between them\n" + usage) }
                        each = nil
                        splitOpen = true
                        split(direction)
                        lastFlag = argument
                        continue
                    }
                    if argument.hasPrefix("-") { throw Failure(status: 2, message: "unknown option \(argument)\n" + usage) }
                }
            }
            guard !argument.isEmpty else { throw Failure(status: 2, message: usage) }
            let path = try resolve(argument).path
            if let each, emitted, !splitOpen { split(each) }
            tokens.append(path)
            groups[groups.count - 1].append(path)
            emitted = true
            splitOpen = false
        }
        if splitOpen { throw Failure(status: 2, message: "\(lastFlag) needs a file after it\n" + usage) }
        guard emitted else { throw Failure(status: 2, message: "no files to open\n" + usage) }
        guard groups.count <= OpenRequest.maximumGroups else {
            throw Failure(status: 1, message: "napu can open at most \(OpenRequest.maximumGroups) groups at once")
        }
        do {
            if !defersFileAccess { try OpenRequest.check(groups) }
        } catch {
            throw Failure(status: 1, message: error.localizedDescription)
        }
        return .request(tokens: tokens, readsInput: false, waits: waits)
    }

    /// Runs `napu` and returns its exit status.
    static func run(_ arguments: [String]) -> Int32 {
        // Agent stdin carries a stream of commands. Keep it out of the one-shot piped document path.
        if arguments == ["--mcp"] || arguments == ["--api"] {
            return AgentProtocol.run(mcp: arguments == ["--mcp"], tools: AgentCommand.tools) { name, arguments in
                try AgentBridge.call(name, arguments: arguments, path: AgentBridge.endpoint())
            }
        }
        do {
            let directory = currentDirectory()
            #if NAPU_APP_STORE
            let defersFileAccess = true
            #else
            let defersFileAccess = false
            #endif
            let action = try action(for: arguments, in: directory, inputIsTerminal: isatty(0) == 1,
                                    defersFileAccess: defersFileAccess) {
                try OpenRequest.read(from: .standardInput)
            }
            switch action {
            case .help:
                print(help)
                return 0
            case .activate:
                try openNapu(with: nil)
                return 0
            case .request(var tokens, let readsInput, let waits):
                // Until Napu has the request, an interruption or a failure leaves nothing behind. Piped input then
                // belongs to Napu, which deletes it with its tab; the reply file is napu's until it returns.
                let cleanup = InterruptCleanup()
                defer { cleanup.finish() }
                let input = try readsInput ? saveStandardInput(cleanup) : nil
                if let input { tokens.append(OpenRequest.standardInputPrefix + input.path) }
                // Wait for a successful open or refusal when the editor owns the only copy of the input or
                // when it checks the files and asks for access on the Store launcher's behalf.
                let replyFile = try waits || readsInput || defersFileAccess ? cleanup.add(temporaryFile("napu-wait")) : nil
                if let replyFile {
                    let prefix = waits ? OpenRequest.closeReplyPrefix : OpenRequest.openReplyPrefix
                    tokens.insert(prefix + replyFile.path, at: 0)
                }
                let data = try OpenRequest.encode(tokens)
                // Launch Services requires a sandboxed caller's target to claim the document type.
                let request = try cleanup.add(temporaryFile("napu-request", suffix: ".napurequest"))
                try data.write(to: request)
                try openNapu(with: request, input: input, cleanup: cleanup)
                if let replyFile {
                    do {
                        try waitForReply(at: replyFile, request: request)
                    } catch {
                        try? FileManager.default.removeItem(at: request)
                        let reason = (error as? Failure)?.message ?? error.localizedDescription
                        if let input, FileManager.default.fileExists(atPath: input.path), !reason.contains(input.path) {
                            throw Failure(status: 1, message: "\(reason)\nStandard input was kept at \(input.path)")
                        }
                        throw error
                    }
                }
                return 0
            }
        } catch let failure as Failure {
            FileHandle.standardError.write(Data("napu: \(failure.message)\n".utf8))
            return failure.status
        } catch {
            FileHandle.standardError.write(Data("napu: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    /// The folder the shell is in: `$PWD` keeps the path as typed through links, like the shell itself.
    private static func currentDirectory() -> URL? {
        let physical = FileManager.default.currentDirectoryPath
        // A folder deleted while the shell is still in it has no path; names would otherwise stay relative.
        guard physical.hasPrefix("/") else { return nil }
        if let logical = ProcessInfo.processInfo.environment["PWD"], logical.hasPrefix("/"),
           URL(fileURLWithPath: logical).resolvingSymlinksInPath() == URL(fileURLWithPath: physical).resolvingSymlinksInPath() {
            return URL(fileURLWithPath: logical, isDirectory: true)
        }
        return URL(fileURLWithPath: physical, isDirectory: true)
    }

    private static func isFile(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && !isFolder.boolValue
    }

    static func absolute(_ name: String, in directory: URL) -> URL {
        name.hasPrefix("/") ? URL(fileURLWithPath: name) : directory.appendingPathComponent(name)
    }

    /// The per-user temporary folder, where Napu accepts requests.
    static func temporaryFolder() throws -> URL {
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(length, 1))
        guard length > 0, confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 else {
            throw Failure(status: 1, message: "the temporary folder is not available")
        }
        return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
    }

    private static func temporaryFile(_ prefix: String, suffix: String = "") throws -> URL {
        var template = Array(try temporaryFolder().appendingPathComponent(prefix + ".XXXXXX" + suffix).path.utf8CString)
        let descriptor = mkstemps(&template, Int32(suffix.utf8.count))
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(descriptor)
        return URL(fileURLWithPath: String(cString: template))
    }

    /// Standard input goes to `napu-stdin.*`, which Napu opens as an untitled tab and deletes once it is safe.
    private static func saveStandardInput(_ cleanup: InterruptCleanup) throws -> URL {
        let file = try cleanup.add(temporaryFile("napu-stdin"))
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        while let chunk = try FileHandle.standardInput.read(upToCount: 1 << 20), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
        return file
    }

    /// The temporary files napu still owns. They are removed when napu returns, fails, or is stopped by Ctrl-C,
    /// `kill` or a closed Terminal window, unless they were handed over to Napu first.
    final class InterruptCleanup: @unchecked Sendable {
        private let lock = NSLock()
        private var owned: [URL] = []
        /// A signal arrived; its handler finishes napu.
        private var interrupted = false
        private var sources: [(Int32, sig_t?, DispatchSourceSignal)] = []

        init() {
            sources = [SIGINT, SIGTERM, SIGHUP].compactMap { number in
                let previous = signal(number, SIG_IGN)
                // nohup and background jobs ignore some signals; napu keeps ignoring them and waits on.
                if let previous, unsafeBitCast(previous, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self) { return nil }
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                source.setEventHandler { [weak self] in
                    guard let self else { return }
                    let stops = self.lock.withLock {
                        guard !self.interrupted else { return false }
                        self.interrupted = true
                        self.removeOwned()
                        return true
                    }
                    guard stops else { return }
                    // End by the signal itself, as shells expect: a loop of `napu -w` stops at Ctrl-C.
                    signal(number, SIG_DFL)
                    kill(getpid(), number)
                    usleep(200_000)
                    _exit(128 + number)
                }
                source.resume()
                return (number, previous, source)
            }
        }

        @discardableResult
        func add(_ file: URL) -> URL {
            lock.withLock {
                if interrupted { _ = unlink(file.path) }
                else { owned.append(file) }
            }
            return file
        }

        /// The launch process takes ownership as soon as it exists, including when it outlives napu.
        func handOver(_ files: [URL], launching: () -> Int32) -> Int32 {
            lock.withLock {
                guard !interrupted else { return EINTR }
                let status = launching()
                if status == 0 { owned.removeAll(where: files.contains) }
                return status
            }
        }

        private func removeOwned() {
            for file in owned { _ = unlink(file.path) }
            owned.removeAll()
        }

        func finish() {
            let stopping = lock.withLock {
                guard !interrupted else { return true }
                removeOwned()
                for (number, previous, source) in sources {
                    source.cancel()
                    signal(number, previous)
                }
                return false
            }
            // Let the signal handler terminate the process with the shell-visible status.
            while stopping { sleep(1) }
        }
    }

    private static var app: URL { Bundle.main.bundleURL }

    /// `open -a`, found through PATH like the shell would, so tests can stand in for it.
    ///
    /// Ctrl-C reaches every process in Terminal's foreground group. `open` is started without Foundation's reset of
    /// signals, so it keeps the ones napu ignores and still hands over a request napu already gave away.
    private static func openNapu(with request: URL?, input: URL? = nil, cleanup: InterruptCleanup? = nil) throws {
        let executable: String
        let arguments: [String]
        if let request {
            executable = "/bin/sh"
            // Keep cleanup with the launcher. If Napu has already consumed the request, it owns the input.
            let script = """
            /usr/bin/env open -a "$1" "$2"
            status=$?
            if [ "$status" -ne 0 ] && /bin/unlink "$2" 2>/dev/null && [ -n "$3" ]; then
                /bin/unlink "$3" 2>/dev/null
            fi
            exit "$status"
            """
            arguments = ["sh", "-c", script, "napu-launch", app.path, request.path, input?.path ?? ""]
        } else {
            executable = "/usr/bin/env"
            arguments = ["env", "open", "-a", app.path]
        }
        let environment = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        let argv = arguments.map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var child = pid_t()
        func spawn() -> Int32 { posix_spawn(&child, executable, nil, nil, argv, envp) }
        let spawned = cleanup?.handOver([request, input].compactMap { $0 }, launching: spawn) ?? spawn()
        guard spawned == 0 else { throw POSIXError(POSIXErrorCode(rawValue: spawned) ?? .EIO) }
        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        // Exited normally with status 0.
        guard status & 0x7f == 0, (status >> 8) & 0xff == 0 else { throw Failure(status: 1, message: "could not open \(app.path)") }
    }

    /// Waits for an explicit result. Once accepted, the PID identifies the app handling this request.
    private static func waitForReply(at file: URL, request: URL) throws {
        let identifier = Bundle.main.bundleIdentifier
        let own = ProcessInfo.processInfo.processIdentifier
        var seenRunning = false
        let started = ContinuousClock.now
        while true {
            let reply = try OpenRequest.Reply.read(from: file)
            let problem: String?
            switch reply {
            case .finished:
                return
            case .failed(let message):
                throw Failure(status: 1, message: message)
            case .accepted(let pid):
                let running = pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
                problem = running ? nil : "Napu quit before completing the request."
            case nil:
                let running = identifier.map { id in
                    NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { $0.processIdentifier != own }
                } ?? true
                if running { seenRunning = true }
                if !FileManager.default.fileExists(atPath: request.path) {
                    problem = "Napu removed the request without acknowledging it. Restart Napu to use this version of napu."
                } else if !running && (seenRunning || ContinuousClock.now - started > .seconds(30)) {
                    problem = "Napu stopped before opening the requested tabs."
                } else {
                    problem = nil
                }
            }
            if let problem {
                // A reply may have arrived between checking the file and observing the app exit or the request disappear.
                if try OpenRequest.Reply.read(from: file) != reply { continue }
                throw Failure(status: 1, message: problem)
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }
}
