import AppKit

/// Human decisions can take longer than an MCP tool call. Return a handle immediately.
/// Never block the editor or the agent while a review window is open.
@MainActor
final class AgentRequests {
    private var pending: [String: AgentReview] = [:]
    private var finished: [String: AgentObject] = [:]
    private var order: [(id: String, expires: ContinuousClock.Instant)] = []
    private var expiry: Task<Void, Never>?

    func prompt(title: String, text: String) throws -> AgentObject {
        try present { id in
            AgentReview(title: title, text: text) { [weak self] reply in
                self?.finish(id, status: reply == nil ? "cancelled" : "completed", text: reply)
            }
        }
    }

    func review(title: String, original: String, edits: [TextEdit], apply: @escaping ([TextEdit]) -> Bool) throws -> AgentObject {
        try present { id in
            AgentReview(title: title, original: original, edits: edits, apply: apply) { [weak self] status in
                self?.finish(id, status: status)
            }
        }
    }

    private func present(_ makeReview: (String) -> AgentReview) throws -> AgentObject {
        guard pending.count < 6 else { throw AgentError("BUSY", "Finish or cancel an open review first.") }
        let id = UUID().uuidString
        let review = makeReview(id)
        pending[id] = review
        review.show()
        return ["requestId": id, "status": "pending"]
    }

    private func finish(_ id: String, status: String, text: String? = nil) {
        guard pending.removeValue(forKey: id) != nil else { return }
        var result: AgentObject = ["requestId": id, "status": status]
        result["text"] = text
        finished[id] = result
        order.append((id, .now.advanced(by: .seconds(600))))
        if order.count > 20 { finished[order.removeFirst().id] = nil }
        if expiry == nil { scheduleExpiry() }
    }

    private func scheduleExpiry() {
        guard let deadline = order.first?.expires else { expiry = nil; return }
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self else { return }
            while let first = order.first, first.expires <= .now {
                finished[order.removeFirst().id] = nil
            }
            scheduleExpiry()
        }
    }

    func status(_ id: String?, cancel: Bool) throws -> AgentObject {
        guard let id else { throw AgentError("INVALID_ARGUMENT", "Expected a requestId.") }
        if cancel { pending[id]?.cancel() }
        if let result = finished[id] { return result }
        guard pending[id] != nil else { throw AgentError("UNKNOWN_REQUEST", "The request is unknown or has expired.") }
        return ["requestId": id, "status": "pending"]
    }

    func clear() {
        expiry?.cancel()
        expiry = nil
        let reviews = pending.values
        pending.removeAll()
        for review in reviews { review.cancel() }
        finished.removeAll()
        order.removeAll()
    }
}
