import Foundation

/// Both entry points dispatch the same named tools. Discovery stays local so a client can register
/// Napu without opening a window, asking for access or waiting for the editor to start.
struct AgentProtocol {
    typealias Object = [String: Any]
    private static let currentVersion = "2026-07-28"
    private static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private static let serverInfo = ["name": "napu", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"]
    private static let capabilities: Object = ["tools": Object()]
    private let mcp: Bool
    private let tools: [Object]
    private let call: (String, Object) throws -> Object
    private var legacyVersion: String?

    init(mcp: Bool, tools: [Object], call: @escaping (String, Object) throws -> Object) {
        self.mcp = mcp
        self.tools = tools
        self.call = call
    }

    static func run(mcp: Bool, tools: [Object], call: @escaping (String, Object) throws -> Object) -> Int32 {
        var server = AgentProtocol(mcp: mcp, tools: tools, call: call)
        do {
            try server.serve(input: .standardInput, output: .standardOutput)
            return 0
        } catch {
            // stdout belongs to the protocol. Never include a client's message or document in logs.
            FileHandle.standardError.write(Data("napu: Agent stream closed unexpectedly.\n".utf8))
            return 1
        }
    }

    mutating func serve(input: FileHandle, output: FileHandle, limit: Int = 1 << 20) throws {
        var bytes = [UInt8](repeating: 0, count: 16_384)
        var line = Data()
        var oversized = false
        while true {
            // Read only what is available. A client may keep stdin open while waiting for one reply.
            let count = read(input.fileDescriptor, &bytes, bytes.count)
            if count == -1 && errno == EINTR { continue }
            guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            var start = 0
            while start < count {
                let end = bytes[start..<count].firstIndex(of: 10) ?? count
                // Drain the entire rejected frame so its tail cannot become another command.
                if end - start > limit - line.count { oversized = true }
                if !oversized { line.append(contentsOf: bytes[start..<end]) }
                if end < count {
                    try send(line, oversized: oversized, to: output)
                    line.removeAll(keepingCapacity: true)
                    oversized = false
                }
                start = end + 1
            }
            if count == 0 {
                if oversized || !line.isEmpty { try send(line, oversized: oversized, to: output) }
                return
            }
        }
    }

    private mutating func send(_ line: Data, oversized: Bool, to output: FileHandle) throws {
        // This helper can run for the whole editor session, outside an AppKit event loop.
        try autoreleasepool {
            let response = oversized ? failure(-32600, "Request exceeds the line limit") : reply(to: line)
            guard let response else { return }
            var data = try JSONSerialization.data(withJSONObject: response, options: .withoutEscapingSlashes)
            data.append(10)
            try output.write(contentsOf: data)
        }
    }

    private func failure(_ code: Int, _ message: String, id: Any = NSNull(), data: Object? = nil) -> Object {
        var error: Object = ["code": code, "message": message]
        error["data"] = data
        var response: Object = ["id": id, "error": error]
        if mcp { response["jsonrpc"] = "2.0" }
        return response
    }

    private static func validID(_ value: Any) -> Bool {
        if value is String { return true }
        // JSONSerialization bridges booleans and floating-point values to NSNumber too.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return !CFNumberIsFloatType(number)
    }

    private mutating func reply(to line: Data) -> Any? {
        // ASCII in UTF-16/32 passes a UTF-8 check with embedded NULs. Foundation otherwise accepts it
        // as a different encoding, whose newline bytes can split requests differently from this stream.
        guard !line.contains(0), String(data: line, encoding: .utf8) != nil,
              let value = try? JSONSerialization.jsonObject(with: line, options: .fragmentsAllowed) else {
            return failure(-32700, "Parse error")
        }
        // Only the March 2025 revision batches messages, and only after a standalone handshake.
        // Bound the number of replies held at once even when their requests fit on a small line.
        if legacyVersion == "2025-03-26", let batch = value as? [Any] {
            guard (1...8).contains(batch.count) else { return failure(-32600, "Expected 1 to 8 requests in a batch") }
            let replies = batch.compactMap { dispatch($0) }
            return replies.isEmpty ? nil : replies
        }
        return dispatch(value)
    }

    private mutating func dispatch(_ value: Any) -> Object? {
        guard let request = value as? Object, let method = request["method"] as? String,
              !mcp || request["jsonrpc"] as? String == "2.0" else {
            return failure(-32600, "Invalid request")
        }
        // No tool implements notifications. In particular, an id-less tools/call must never edit a tab.
        if mcp && request["id"] == nil { return nil }
        guard let id = request["id"], Self.validID(id) else { return failure(-32600, "Expected a string or integer id") }
        guard let params = (request["params"] ?? Object()) as? Object else {
            return failure(-32602, "Expected an object for params", id: id)
        }
        if !mcp {
            if method == "tools/list" { return ["id": id, "result": ["tools": tools]] }
            if method == "ping" { return ["id": id, "result": Object()] }
            guard knows(method) else { return failure(-32601, "Unknown method", id: id) }
            let result = invoke(method, params)
            if let error = result["error"] { return ["id": id, "error": error] }
            return ["id": id, "result": result]
        }
        return mcpReply(id: id, method: method, params: params)
    }

    private func knows(_ name: String) -> Bool {
        tools.contains { $0["name"] as? String == name }
    }

    private func invoke(_ name: String, _ arguments: Object) -> Object {
        do { return try call(name, arguments) }
        catch { return ["error": ["code": "EDITOR_UNAVAILABLE", "message": error.localizedDescription]] }
    }

    private mutating func mcpReply(id: Any, method: String, params: Object) -> Object {
        // Modern clients send their version on each request. Earlier clients negotiate it once.
        let metadata = params["_meta"] as? Object
        let version = metadata?["io.modelcontextprotocol/protocolVersion"]
        let modern = version != nil || method == "server/discover"
        let versions = [Self.currentVersion] + Self.legacyVersions
        if modern {
            guard let version = version as? String, metadata?["io.modelcontextprotocol/clientCapabilities"] is Object else {
                return failure(-32602, "Expected protocolVersion and clientCapabilities in _meta", id: id)
            }
            guard version == Self.currentVersion else {
                return failure(-32022, "Unsupported protocol version", id: id, data: ["requested": version, "supported": versions])
            }
        } else if method != "initialize" && method != "ping" && legacyVersion == nil {
            return failure(-32602, "Initialize first or provide MCP request metadata", id: id)
        }

        var result: Object = [:]
        switch method {
        case "initialize" where !modern && legacyVersion == nil:
            guard let requested = params["protocolVersion"] as? String else {
                return failure(-32602, "Expected protocolVersion", id: id)
            }
            let selected = Self.legacyVersions.contains(requested) ? requested : Self.legacyVersions[0]
            legacyVersion = selected
            result = ["protocolVersion": selected, "serverInfo": Self.serverInfo, "capabilities": Self.capabilities]
        case "server/discover":
            result = ["supportedVersions": versions, "capabilities": Self.capabilities]
        case "ping":
            break
        case "tools/list":
            result = ["tools": tools]
        case "tools/call":
            guard let name = params["name"] as? String, knows(name) else { return failure(-32602, "Unknown tool", id: id) }
            guard let arguments = (params["arguments"] ?? Object()) as? Object else {
                return failure(-32602, "Expected an object for arguments", id: id)
            }
            let body = invoke(name, arguments)
            guard let data = try? JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes) else {
                return failure(-32603, "Could not encode tool result", id: id)
            }
            result = ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]], "isError": body["error"] != nil]
            if modern || (legacyVersion ?? "") >= "2025-06-18" { result["structuredContent"] = body }
        default:
            return failure(-32601, "Method not found", id: id)
        }
        if modern {
            result["resultType"] = "complete"
            result["_meta"] = ["io.modelcontextprotocol/serverInfo": Self.serverInfo]
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }
}
