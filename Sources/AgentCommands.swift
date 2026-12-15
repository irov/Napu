import Foundation

typealias AgentObject = [String: Any]

struct AgentError: LocalizedError {
    let code: String
    let message: String

    init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }

    var errorDescription: String? { message }
    var result: AgentObject { ["error": ["code": code, "message": message]] }

    static let disabled = AgentError("ACCESS_DISABLED", "Open Napu and enable Agent → Allow Local Access for this session.")
    static let conflict = AgentError("CONFLICT", "The shared text changed. Read the current revision before trying again.")
    static let unavailable = AgentError("NOT_SHARED", "This document is closed or no longer shared. Refresh napu_list_tabs.")
    static let busy = AgentError("BUSY", "Finish the current editor operation and try again.")
    static let tooLarge = AgentError("TOO_LARGE", "Use a smaller range or share just the selection.")
}

/// The schema shown to clients and the validator at the editor boundary use the same definitions.
/// Numbers become NSRange components only after distinguishing JSON integers from booleans.
private indirect enum AgentField {
    case text(Int)
    case integer(Int, Int)
    case flag
    case choice([String])
    case array(AgentField, Int, Int)
    case object([String: AgentField], required: [String])

    var schema: AgentObject {
        switch self {
        case .text(let maximum): return ["type": "string", "maxLength": maximum]
        case .integer(let minimum, let maximum): return ["type": "integer", "minimum": minimum, "maximum": maximum]
        case .flag: return ["type": "boolean"]
        case .choice(let options): return ["type": "string", "enum": options]
        case .array(let item, let minimum, let maximum):
            return ["type": "array", "items": item.schema, "minItems": minimum, "maxItems": maximum]
        case .object(let fields, let required):
            return ["type": "object", "properties": fields.mapValues(\.schema), "required": required, "additionalProperties": false]
        }
    }

    func validate(_ value: Any, at path: String) throws {
        switch self {
        case .text(let maximum):
            if let text = value as? String, text.unicodeScalars.count <= maximum { return }
        case .integer(let minimum, let maximum):
            if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
               !CFNumberIsFloatType(number), let n = value as? Int, (minimum...maximum).contains(n) { return }
        case .flag:
            if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return }
        case .choice(let options):
            if let text = value as? String, options.contains(text) { return }
        case .array(let item, let minimum, let maximum):
            if let values = value as? [Any], (minimum...maximum).contains(values.count) {
                for (i, element) in values.enumerated() { try item.validate(element, at: "\(path)[\(i)]") }
                return
            }
        case .object(let fields, let required):
            if let object = value as? AgentObject {
                for key in required where object[key] == nil {
                    throw AgentError("INVALID_ARGUMENT", "Missing \(path).\(key).")
                }
                for (key, element) in object {
                    guard let field = fields[key] else { throw AgentError("INVALID_ARGUMENT", "Unexpected field in \(path).") }
                    try field.validate(element, at: "\(path).\(key)")
                }
                return
            }
        }
        throw AgentError("INVALID_ARGUMENT", "Invalid value for \(path). Check the tool schema.")
    }
}

enum AgentCommand: String, CaseIterable {
    case list = "napu_list_tabs"
    case selection = "napu_get_selection"
    case read = "napu_read_document"
    case symbols = "napu_get_symbols"
    case search = "napu_search"
    case create = "napu_create_document"
    case reveal = "napu_reveal"
    case layout = "napu_set_layout"
    case propose = "napu_propose_edits"
    case diagnostics = "napu_show_diagnostics"
    case requestEdit = "napu_request_edit"
    case status = "napu_get_request"
    case cancel = "napu_cancel_request"

    private var definition: (description: String, input: AgentField) {
        let id = AgentField.text(36)
        let offset = AgentField.integer(0, Int(Int32.max))
        let title = AgentField.text(128)
        let text = AgentField.text(524_288)
        let limit = AgentField.integer(1, 200)
        let span = AgentField.object(["offset": offset, "length": offset], required: ["offset", "length"])
        let edit = AgentField.object(["offset": offset, "length": offset, "replacement": text],
                                     required: ["offset", "length", "replacement"])
        let diagnostic = AgentField.object(["offset": offset, "length": offset, "message": .text(4096),
                                            "severity": .choice(["error", "warning", "info", "hint"]), "replacement": text],
                                           required: ["offset", "length", "message", "severity"])
        let target = ["documentId", "expectedRevision"]
        switch self {
        case .list:
            return ("List shared text tabs with documentId, revision, scope and active tab. Selection scopes are relative to the shared text.",
                    .object([:], required: []))
        case .selection:
            return ("Read the current selection or the fixed shared selection, including its UTF-16 range and revision.",
                    .object(["documentId": id], required: ["documentId"]))
        case .read:
            return ("Read live text. Supply range (zero-based UTF-16), offset, or startLine/endLine (one-based inclusive). "
                    + "Omit these for the first page. Continue with nextRange as range and the original revision as expectedRevision.",
                    .object(["documentId": id, "expectedRevision": offset, "range": span, "startLine": .integer(1, Int(Int32.max)),
                             "endLine": .integer(1, Int(Int32.max)), "offset": offset], required: ["documentId"]))
        case .symbols:
            return ("List Tree-sitter definitions and Markdown headings with UTF-16 name ranges. Use offset to page through symbols.",
                    .object(["documentId": id, "offset": offset, "limit": limit, "expectedRevision": offset], required: ["documentId"]))
        case .search:
            return ("Search shared text or one document. Returns excerpts, one-based lines and zero-based UTF-16 ranges. Limit 1–200.",
                    .object(["documentId": id, "pattern": .text(4096), "regex": .flag, "caseSensitive": .flag,
                             "wholeWord": .flag, "limit": limit], required: ["pattern"]))
        case .create:
            return ("Create a shared, unsaved text draft in the active group. Title is a display name, never a path. Text up to 512 KiB.",
                    .object(["title": title, "text": text], required: ["text"]))
        case .reveal:
            return ("Focus a shared tab and optionally select a zero-based UTF-16 range or reveal a one-based line.",
                    .object(["documentId": id, "expectedRevision": offset, "range": span, "line": .integer(1, Int(Int32.max))],
                            required: target))
        case .layout:
            return ("Move a shared tab relative to targetId. Split left/right/above/below, insert before/after, or detach to window (no target).",
                    .object(["documentId": id, "targetId": id, "position": .choice(["before", "after", "left", "right", "above", "below", "window"])],
                            required: ["documentId", "position"]))
        case .propose:
            return ("Show editable changes for human approval. Offsets and lengths are zero-based UTF-16 in one original revision. "
                    + "Source up to 1 MiB, replacements up to 512 KiB combined. "
                    + "Use non-overlapping edits. Poll napu_get_request for the outcome. Never saves to disk.",
                    .object(["documentId": id, "expectedRevision": offset, "edits": .array(edit, 1, 128)], required: target + ["edits"]))
        case .diagnostics:
            return ("Replace a shared tab’s gutter notes, or clear with []. Coordinates are zero-based UTF-16. Suggested fixes require review.",
                    .object(["documentId": id, "expectedRevision": offset, "items": .array(diagnostic, 0, 200)], required: target + ["items"]))
        case .requestEdit:
            return ("Ask a person to edit up to 512 KiB of text. Returns a requestId. Poll napu_get_request for the text after Done.",
                    .object(["title": title, "text": text], required: ["text"]))
        case .status:
            return ("Check an edit or review by requestId. Pending requests stay open. The last 20 results expire after 10 minutes.",
                    .object(["requestId": id], required: ["requestId"]))
        case .cancel:
            return ("Cancel an outstanding review or edit request by requestId.",
                    .object(["requestId": id], required: ["requestId"]))
        }
    }

    static let tools: [AgentObject] = allCases.map { command in
        let definition = command.definition
        return ["name": command.rawValue, "description": definition.description, "inputSchema": definition.input.schema]
    }

    func validate(_ arguments: AgentObject) throws {
        try definition.input.validate(arguments, at: "arguments")
    }
}
