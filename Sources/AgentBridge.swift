import CryptoKit
import Darwin
import Foundation

/// A short-lived local connection per call. JSON-RPC belongs to the CLI. The GUI only
/// accepts a versioned command and its arguments, never a path or a shell command.
final class AgentBridge {
    typealias Handler = @MainActor (String, AgentObject) async -> AgentObject
    private let source: DispatchSourceRead
    private let path: String
    private let lock: Int32

    static func endpoint(session: String = ProcessInfo.processInfo.environment["N_SESSION_DIRECTORY"] ?? "") throws -> String {
        #if NAPU_APP_STORE
        // The sandbox already scopes the temporary directory to this bundle. Keep sun_path short.
        if session.isEmpty { return FileManager.default.temporaryDirectory.appendingPathComponent("napu").path }
        #endif
        let profile = (Bundle.main.bundleIdentifier ?? "napu") + "/" + session
        let key = SHA256.hash(data: Data(profile.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return try CommandLineTool.temporaryFolder().appendingPathComponent("napu-\(key)").path
    }

    init(path: String, handle: @escaping Handler) throws {
        self.path = path
        // A crash leaves a socket name behind. Only the process holding this lock can replace it.
        lock = open(path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw AgentSocket.failure }
        do {
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                throw AgentError("IN_USE", "Another copy of Napu is already sharing this session.")
            }
            let listener = try AgentSocket()
            unlink(path)
            try listener.address(path, operation: Darwin.bind)
            guard chmod(path, 0o600) == 0, fcntl(listener.fd, F_SETFD, FD_CLOEXEC) == 0,
                  listen(listener.fd, 8) == 0, fcntl(listener.fd, F_SETFL, O_NONBLOCK) == 0 else {
                throw AgentSocket.failure
            }
            let queue = DispatchQueue(label: "local.wonderland.N.agent")
            let slots = DispatchSemaphore(value: 8)
            source = DispatchSource.makeReadSource(fileDescriptor: listener.fd, queue: queue)
            source.setCancelHandler { withExtendedLifetime(listener) {} }
            source.setEventHandler {
                let fd = accept(listener.fd, nil, nil)
                guard fd >= 0 else { return }
                let peer = AgentSocket(fd: fd)
                guard slots.wait(timeout: .now()) == .success else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    do { try peer.prepare() } catch { slots.signal(); return }
                    do {
                        let request = try peer.readObject(maximum: 1_048_576)
                        guard let version = request["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
                              !CFNumberIsFloatType(version), version == 1, let method = request["method"] as? String,
                              let arguments = request["arguments"] as? AgentObject else {
                            throw AgentError("INVALID_REQUEST", "Expected a Napu v1 command.")
                        }
                        Task { @MainActor in
                            let result = await handle(method, arguments)
                            DispatchQueue.global(qos: .userInitiated).async {
                                defer { slots.signal() }
                                try? peer.sendObject(result)
                            }
                        }
                    } catch {
                        try? peer.sendObject(AgentError("INVALID_REQUEST", "Could not read the agent request.").result)
                        slots.signal()
                    }
                }
            }
            source.resume()
        } catch {
            close(lock)
            throw error
        }
    }

    deinit {
        source.cancel()
        unlink(path)
        close(lock)
    }

    static func call(_ name: String, arguments: AgentObject, path: String) throws -> AgentObject {
        let socket = try AgentSocket()
        do {
            try socket.address(path, operation: Darwin.connect)
        } catch let error as POSIXError where error.code == .ENOENT || error.code == .ECONNREFUSED {
            return AgentError.disabled.result
        }
        try socket.prepare()
        try socket.sendObject(["version": 1, "method": name, "arguments": arguments])
        return try socket.readObject(maximum: 4 * 1_048_576)
    }
}

private final class AgentSocket: Sendable {
    let fd: Int32
    static var failure: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    init(fd: Int32) {
        self.fd = fd
    }

    convenience init() throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.failure }
        self.init(fd: fd)
    }

    deinit { close(fd) }

    func address(_ path: String, operation: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { storage in
            storage.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
        }
        let length = socklen_t(address.sun_len)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation(fd, $0, length) }
        }
        guard result == 0 else { throw Self.failure }
    }

    func prepare() throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw POSIXError(.EACCES) }
        var yes: Int32 = 1
        var timeout = timeval(tv_sec: 20, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0 else { throw Self.failure }
    }

    func sendObject(_ object: AgentObject) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes)
        try data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { throw POSIXError(.EINVAL) }
            var offset = 0
            while offset < bytes.count {
                let count = send(fd, start.advanced(by: offset), bytes.count - offset, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Self.failure }
                offset += count
            }
        }
        shutdown(fd, SHUT_WR)
    }

    func readObject(maximum: Int) throws -> AgentObject {
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = recv(fd, &bytes, bytes.count, 0)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw Self.failure }
            if count == 0 { break }
            guard count <= maximum - data.count else { throw AgentError.tooLarge }
            data.append(contentsOf: bytes.prefix(count))
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? AgentObject else { throw POSIXError(.EINVAL) }
        return object
    }
}
