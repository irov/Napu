import Foundation

private let utf32BOMs = [Data([0xFF, 0xFE, 0, 0]), Data([0, 0, 0xFE, 0xFF])]

enum TextEncoding: String, Codable, CaseIterable, Sendable {
    case utf8 = "UTF-8"
    case utf16LE = "UTF-16 LE"
    case utf16BE = "UTF-16 BE"
    case windows1251 = "Windows-1251"

    var foundation: String.Encoding {
        switch self {
        case .utf8: .utf8
        case .utf16LE: .utf16LittleEndian
        case .utf16BE: .utf16BigEndian
        case .windows1251: .windowsCP1251
        }
    }

    var bom: Data {
        switch self {
        case .utf8: Data([0xEF, 0xBB, 0xBF])
        case .utf16LE: Data([0xFF, 0xFE])
        case .utf16BE: Data([0xFE, 0xFF])
        case .windows1251: Data()
        }
    }

    var usesCodeUnits: Bool { self == .utf16LE || self == .utf16BE }
    /// Unicode encodings can store any text; legacy ones only their character set.
    var encodesAllText: Bool { self != .windows1251 }
}

enum LineEnding: String, Codable, CaseIterable, Sendable {
    case lf = "LF"
    case crlf = "CRLF"
    case cr = "CR"
    case mixed = "Mixed"

    var separator: String {
        switch self {
        case .lf, .mixed: "\n"
        case .crlf: "\r\n"
        case .cr: "\r"
        }
    }
}

struct FileFormat: Codable, Equatable, Sendable {
    var encoding: TextEncoding = .utf8
    var hasBOM = false
    var lineEnding: LineEnding = .lf
}

enum DocumentError: LocalizedError {
    case encodingRequired, binary, mixedLineEndings, changedOnDisk, notRegularFile, hardLinkedFile
    case volumeNotResponding
    /// The folder a draft found when it opened is no longer at its path (a moved folder link, or a disk that is not
    /// connected). Never write into another folder implicitly.
    case draftLocationChanged
    case cannotEncode(TextEncoding)
    case replacementConflict(recovery: URL)

    /// Text that did not decode on its own may still be text in an encoding the person knows, so Napu asks for one.
    var asksForEncoding: Bool {
        switch self {
        case .encodingRequired, .binary: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .encodingRequired: "The file could not be decoded as text. Choose its encoding or cancel if the file is binary."
        case .binary: "This file appears to contain binary data."
        case .mixedLineEndings: "Choose a line ending before saving this document."
        case .changedOnDisk: "The file changed on disk. Reload it or save your edits to a different file."
        case .notRegularFile: "Only regular files can be opened in the editor."
        case .hardLinkedFile: "Save your edits to a new file to keep the existing paths linked."
        case .volumeNotResponding: "The disk or server that holds this file is not responding. Try again when it is available."
        case .draftLocationChanged: "The folder for this unsaved file changed or is not connected. Use Save As to choose where to keep its text."
        case .cannotEncode(let encoding): "The document contains characters that cannot be saved as \(encoding.rawValue)."
        case .replacementConflict(let recovery):
            "The file changed during the save. A disk version was kept at “\(recovery.path)”. Your edits are still in this tab."
        }
    }
}

struct DecodedText: Sendable {
    let text: String
    let format: FileFormat
}

enum FileCodec {
    static func decodeUTF8(_ bytes: Data) -> String? {
        if #available(macOS 15, *) { return String(validating: bytes, as: UTF8.self) }
        guard let text = String(data: bytes, encoding: .utf8) else { return nil }
        // Foundation consumes a leading signature even when it belongs to the document body.
        return bytes.starts(with: TextEncoding.utf8.bom) ? "\u{FEFF}" + text : text
    }

    static func encoding(in data: Data, requested: TextEncoding?) throws -> (TextEncoding, Bool) {
        if utf32BOMs.contains(where: { data.starts(with: $0) }) { throw DocumentError.encodingRequired }
        if [Data([0x89, 0x50, 0x4E, 0x47]), Data([0xFF, 0xD8, 0xFF]),
            Data([0x50, 0x4B, 3, 4]), Data([0x7F, 0x45, 0x4C, 0x46])].contains(where: { data.starts(with: $0) }) {
            throw DocumentError.binary
        }
        let detected = TextEncoding.allCases.first { !$0.bom.isEmpty && data.starts(with: $0.bom) }
        if let requested, let detected, requested != detected { throw DocumentError.encodingRequired }
        return (requested ?? detected ?? .utf8, detected != nil)
    }

    /// Without a requested encoding, a BOM decides, then UTF-8. `fallback`, the encoding a tab had before, is tried
    /// only when the bytes are not UTF-8, so a Windows-1251 file converted to UTF-8 elsewhere reloads as UTF-8.
    static func decode(_ data: Data, requested: TextEncoding? = nil, fallback: TextEncoding?) throws -> DecodedText {
        guard requested == nil, let fallback, fallback != .utf8 else { return try decode(data, requested: requested) }
        do {
            let decoded = try decode(data)
            // ASCII reads the same in Windows-1251, so keep the tab's encoding for the next save.
            guard !decoded.format.hasBOM, fallback == .windows1251, !data.contains(where: { $0 >= 0x80 }) else { return decoded }
            var format = decoded.format
            format.encoding = fallback
            return DecodedText(text: decoded.text, format: format)
        } catch DocumentError.encodingRequired {
            do {
                return try decode(data, requested: fallback)
            } catch DocumentError.binary {
                // NUL bytes rule out the fallback, not every encoding: ask, as opening without a fallback would.
                throw DocumentError.encodingRequired
            }
        }
    }

    static func decode(_ data: Data, requested: TextEncoding? = nil) throws -> DecodedText {
        let (encoding, hasBOM) = try encoding(in: data, requested: requested)
        let payload = hasBOM ? Data(data.dropFirst(encoding.bom.count)) : data
        let decoded = encoding == .utf8 ? decodeUTF8(payload)
            : String(data: payload, encoding: encoding.foundation)
        guard let string = decoded else { throw DocumentError.encodingRequired }
        if encoding.usesCodeUnits || encoding == .windows1251 {
            guard string.data(using: encoding.foundation, allowLossyConversion: false) == payload else {
                throw DocumentError.encodingRequired
            }
        }

        var endings: Set<LineEnding> = []
        var previousCR = false
        var controls = 0
        for byte in string.utf8 {
            if byte == 0 { throw requested == nil && !hasBOM ? DocumentError.encodingRequired : DocumentError.binary }
            if previousCR { endings.insert(byte == 10 ? .crlf : .cr) }
            if byte == 10 && !previousCR { endings.insert(.lf) }
            previousCR = byte == 13
            // Tab, newlines, form feed, backspace and the escape that starts terminal colors are normal in text and logs.
            if byte < 32 && ![8, 9, 10, 12, 13, 27].contains(byte) { controls += 1 }
        }
        // A short note with a stray control character is still text, and an encoding the person chose is respected.
        if requested == nil, controls > max(2, string.utf8.count / 50) { throw DocumentError.binary }
        if previousCR { endings.insert(.cr) }
        let lineEnding: LineEnding = endings.count > 1 ? .mixed : endings.first ?? .lf
        return DecodedText(text: lineEnding == .lf ? string : normalized(string),
                           format: FileFormat(encoding: encoding, hasBOM: hasBOM, lineEnding: lineEnding))
    }

    static func normalized(_ text: String) -> String {
        guard text.utf8.contains(13) else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
            .replacingOccurrences(of: "\r", with: "\n", options: .literal)
    }

    static func encode(_ text: String, as format: FileFormat) throws -> Data {
        guard format.lineEnding != .mixed else { throw DocumentError.mixedLineEndings }
        let normalizedText = normalized(text)
        let converted = format.lineEnding == .lf ? normalizedText : normalizedText.replacingOccurrences(of: "\n", with: format.lineEnding.separator)
        guard let bytes = converted.data(using: format.encoding.foundation, allowLossyConversion: false) else {
            throw DocumentError.cannotEncode(format.encoding)
        }
        return format.hasBOM ? format.encoding.bom + bytes : bytes
    }
}
