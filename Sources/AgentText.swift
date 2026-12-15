import Foundation

/// A selection behaves like a separate document. Search excerpts, line numbers and even
/// the context shown during review must stay within the original grant.
@MainActor
struct AgentText {
    let document: DocumentModel
    let token: String
    let revision: Int
    let selection: NSRange?

    init(_ document: DocumentModel, token: String, selection: NSRange?) {
        self.document = document
        self.token = token
        self.selection = selection
        revision = document.revision
    }

    var length: Int { selection?.length ?? document.textLength }
    var start: Int { selection?.location ?? 0 }
    var title: String { selection == nil ? document.title : "Shared Selection" }
    var info: AgentObject { ["documentId": token, "revision": revision] }

    func absolute(_ range: NSRange) -> NSRange {
        NSRange(location: start + range.location, length: range.length)
    }

    private func substring(_ range: NSRange) -> String {
        if let editor = document.editor { return editor.substring(absolute(range)) }
        return (document.text as NSString).substring(with: absolute(range))
    }

    func snapshot(maximum: Int) throws -> String {
        guard length <= maximum else { throw AgentError.tooLarge }
        let text = substring(NSRange(location: 0, length: length))
        guard text.utf8.count <= maximum else { throw AgentError.tooLarge }
        return text
    }

    private func isBoundary(_ offset: Int) -> Bool {
        guard offset > 0, offset < length else { return true }
        let index = start + offset
        if let editor = document.editor { return editor.isScalarBoundary(index) }
        return !UTF16.isTrailSurrogate((document.text as NSString).character(at: index))
    }

    func checked(_ object: AgentObject) throws -> NSRange {
        guard let offset = object["offset"] as? Int, let count = object["length"] as? Int,
              offset >= 0, count >= 0, offset <= length, count <= length - offset,
              isBoundary(offset), isBoundary(offset + count) else {
            throw AgentError("INVALID_RANGE", "Use a UTF-16 range within the shared text, without splitting surrogate pairs.")
        }
        return NSRange(location: offset, length: count)
    }

    func lines(from first: Int, through end: Int?) throws -> NSRange {
        // Clip both edges to the grant. An LF at its end starts an empty final line.
        let index = document.lineIndex
        let firstRow = index.row(at: start)
        let count = index.row(at: start + length) - firstRow + 1
        let last = end ?? count
        guard first > 0, first <= last, last <= count else {
            throw AgentError("INVALID_RANGE", "Expected an inclusive line range within the shared text.")
        }
        let lower = max(start, index.starts[firstRow + first - 1])
        let upper = min(start + length, NSMaxRange(index.range(of: firstRow + last - 1)))
        return NSRange(location: lower - start, length: upper - lower)
    }

    func read(_ args: AgentObject, selectionOnly: Bool) throws -> AgentObject {
        let target: NSRange
        if selectionOnly {
            let current = document.editor?.selection ?? document.position.range
            target = selection == nil ? current : NSRange(location: 0, length: length)
            guard target.location <= length, target.length <= length - target.location else { throw AgentError.conflict }
        } else if let span = args["range"] as? AgentObject {
            guard args["startLine"] == nil, args["endLine"] == nil, args["offset"] == nil else { throw Self.mixedRanges }
            target = try checked(span)
        } else if let line = args["startLine"] as? Int {
            guard args["offset"] == nil else { throw Self.mixedRanges }
            target = try lines(from: line, through: args["endLine"] as? Int)
        } else {
            guard args["endLine"] == nil else { throw Self.mixedRanges }
            let offset = args["offset"] as? Int ?? 0
            guard offset <= length, isBoundary(offset) else { throw AgentError("INVALID_RANGE", "Invalid UTF-16 offset.") }
            target = NSRange(location: offset, length: length - offset)
        }
        var page = target
        // Bound each page even when a single line is millions of characters long.
        if page.length > 65_536 {
            page.length = 65_536
            if !isBoundary(NSMaxRange(page)) { page.length -= 1 }
        }
        var result = info
        result["text"] = substring(page)
        result["range"] = page.agentRange
        result["requestedRange"] = target.agentRange
        result["totalLength"] = length
        if page != target {
            // A continuation of a line or range request must stop at the original end.
            let next = NSMaxRange(page)
            result["nextOffset"] = next
            result["nextRange"] = NSRange(location: next, length: NSMaxRange(target) - next).agentRange
        }
        return result
    }

    static let mixedRanges = AgentError("INVALID_ARGUMENT", "Choose one range, offset or line specification.")

    func edits(_ items: [AgentObject]) throws -> [TextEdit] {
        let edits = try items.map { item -> TextEdit in
            guard let replacement = item["replacement"] as? String else {
                throw AgentError("INVALID_ARGUMENT", "Missing replacement.")
            }
            return TextEdit(range: try checked(item), replacement: FileCodec.normalized(replacement))
        }.sorted { $0.range.location < $1.range.location }
        for (previous, next) in zip(edits, edits.dropFirst()) {
            guard previous.range.location != next.range.location, NSMaxRange(previous.range) <= next.range.location else {
                throw AgentError("INVALID_RANGE", "Edits must have unique starts and cannot overlap.")
            }
        }
        guard edits.reduce(0, { $0 + $1.replacement.utf8.count }) <= AgentReview.maximumBytes else { throw AgentError.tooLarge }
        return edits
    }
}

extension NSRange {
    var agentRange: [String: Int] { ["offset": location, "length": length] }
}
