import Foundation

/// Pure text edits behind Toggle Comment, the save cleanup and bracket matching, kept apart from the view for tests.
enum TextTransforms {
    enum CommentStyle: Equatable, Sendable {
        case line(String)
        case block(String, String)
    }

    /// Comments or uncomments whole lines. `block` holds complete lines and may end with a newline.
    /// Returns `nil` when a block comment cannot be added safely, because a line already contains its closing marker.
    static func toggleComment(_ block: String, style: CommentStyle) -> String? {
        let hasNewline = block.hasSuffix("\n")
        let content = hasNewline ? String(block.dropLast()) : block
        let result: String
        switch style {
        case .line(let token):
            var lines = content.components(separatedBy: "\n")
            let filled = lines.indices.filter { !isBlank(lines[$0]) }
            if filled.isEmpty {
                lines = lines.map { $0 + token + " " }
            } else if filled.allSatisfy({ lines[$0].drop(while: isIndent).hasPrefix(token) }) {
                for index in filled {
                    let line = lines[index]
                    let indent = line.prefix(while: isIndent)
                    var rest = line.dropFirst(indent.count).dropFirst(token.count)
                    if rest.first == " " { rest = rest.dropFirst() }
                    lines[index] = String(indent + rest)
                }
            } else {
                let column = filled.map { lines[$0].prefix(while: isIndent).count }.min() ?? 0
                for index in filled {
                    let line = lines[index]
                    lines[index] = line.prefix(column) + token + " " + line.dropFirst(column)
                }
            }
            result = lines.joined(separator: "\n")
        case .block(let open, let close):
            // Each line gets its own comment, so lines can be uncommented one by one and comments never nest.
            var lines = content.components(separatedBy: "\n")
            let filled = lines.indices.filter { !isBlank(lines[$0]) }
            func parts(_ text: Substring) -> (lead: Substring, core: Substring, trail: Substring) {
                let lead = text.prefix(while: { isIndent($0) || $0 == "\n" })
                let rest = text.dropFirst(lead.count)
                let trailCount = rest.reversed().prefix(while: { isIndent($0) || $0 == "\n" }).count
                return (lead, rest.dropLast(trailCount), rest.suffix(trailCount))
            }
            // The text inside a comment that spans all of `core`, or nil when `core` is not exactly one comment.
            func inner(_ core: Substring) -> Substring? {
                guard core.count >= open.count + close.count, core.hasPrefix(open), core.hasSuffix(close) else { return nil }
                var inside = core.dropFirst(open.count).dropLast(close.count)
                guard !inside.contains(close) else { return nil }
                if inside.first == " " { inside = inside.dropFirst() }
                if inside.last == " " { inside = inside.dropLast() }
                return inside
            }
            let whole = parts(Substring(content))
            if !filled.isEmpty, filled.allSatisfy({ inner(parts(Substring(lines[$0])).core) != nil }) {
                for index in filled {
                    let line = parts(Substring(lines[index]))
                    lines[index] = String(line.lead + (inner(line.core) ?? line.core) + line.trail)
                }
                result = lines.joined(separator: "\n")
            } else if let inside = inner(whole.core) {
                // One comment around several lines, as other editors write it.
                result = String(whole.lead + inside + whole.trail)
            } else if filled.isEmpty {
                result = content + open + " " + close
            } else {
                guard !filled.contains(where: { lines[$0].contains(close) || lines[$0].contains(open) }) else { return nil }
                for index in filled {
                    let line = parts(Substring(lines[index]))
                    lines[index] = String(line.lead) + open + " " + line.core + " " + close + line.trail
                }
                result = lines.joined(separator: "\n")
            }
        }
        return result + (hasNewline ? "\n" : "")
    }

    /// Where `offset` in `old` lands in `new` when one contiguous piece changed, for example after a line was commented.
    static func map(_ offset: Int, from old: String, to new: String) -> Int {
        let before = Array(old.utf16)
        let after = Array(new.utf16)
        var prefix = 0
        while prefix < before.count, prefix < after.count, before[prefix] == after[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < before.count - prefix, suffix < after.count - prefix,
              before[before.count - 1 - suffix] == after[after.count - 1 - suffix] { suffix += 1 }
        // A caret exactly where text was inserted moves past it, so a commented line keeps the caret before its code.
        if offset < prefix { return offset }
        if offset >= before.count - suffix { return offset + after.count - before.count }
        let removed = before[prefix..<(before.count - suffix)]
        let inserted = after[prefix..<(after.count - suffix)]
        let inside = offset - prefix
        if let start = firstRange(of: removed, in: inserted) { return prefix + start + inside }
        if let start = firstRange(of: inserted, in: removed) { return prefix + max(0, min(inserted.count, inside - start)) }
        return prefix + min(inside, inserted.count)
    }

    /// Edits that remove spaces and tabs at line ends and add a final newline, in document order.
    static func cleanupEdits(in text: String, trimsTrailingWhitespace: Bool, endsWithNewline: Bool) -> [TextEdit] {
        var edits: [TextEdit] = []
        var offset = 0
        var runStart: Int?
        var last: UInt16?
        if trimsTrailingWhitespace {
            for unit in text.utf16 {
                switch unit {
                case 0x20, 0x09:
                    if runStart == nil { runStart = offset }
                case 0x0A:
                    if let start = runStart { edits.append(TextEdit(range: NSRange(location: start, length: offset - start), replacement: "")) }
                    runStart = nil
                default:
                    runStart = nil
                }
                offset += 1
                last = unit
            }
            if let start = runStart { edits.append(TextEdit(range: NSRange(location: start, length: offset - start), replacement: "")) }
        } else {
            offset = text.utf16.count
            last = text.utf16.last
        }
        if endsWithNewline, let last, last != 0x0A {
            edits.append(TextEdit(range: NSRange(location: offset, length: 0), replacement: "\n"))
        }
        return edits
    }

    /// Applies non-overlapping edits to `text` in one forward pass, so the cost does not grow with the number of edits.
    static func applying(_ edits: [TextEdit], to text: String) -> String {
        let source = text as NSString
        let result = NSMutableString(capacity: source.length)
        var cursor = 0
        let ordered = edits.sorted { ($0.range.location, $0.range.length) < ($1.range.location, $1.range.length) }
        for edit in ordered {
            if edit.range.location > cursor {
                result.append(source.substring(with: NSRange(location: cursor, length: edit.range.location - cursor)))
            }
            result.append(edit.replacement)
            cursor = max(cursor, NSMaxRange(edit.range))
        }
        if cursor < source.length { result.append(source.substring(from: cursor)) }
        return result as String
    }

    /// Where `offset` lands after `edits` (in document order, not overlapping) are applied.
    static func map(_ offset: Int, through edits: [TextEdit]) -> Int {
        var shift = 0
        for edit in edits {
            let inserted = edit.replacement.utf16.count
            if NSMaxRange(edit.range) <= offset, !(edit.range.length == 0 && edit.range.location == offset) {
                shift += inserted - edit.range.length
            } else if edit.range.location < offset {
                return edit.range.location + shift + min(inserted, offset - edit.range.location)
            } else {
                break
            }
        }
        return offset + shift
    }

    private static let brackets: [UInt16: (match: UInt16, forward: Bool)] = [
        0x28: (0x29, true), 0x5B: (0x5D, true), 0x7B: (0x7D, true),
        0x29: (0x28, false), 0x5D: (0x5B, false), 0x7D: (0x7B, false),
    ]

    /// The bracket next to `caret` (the one before it wins) and its partner, as offsets in `text`.
    /// `text` is a window of the document; offsets are relative to it. Brackets in strings and comments count too.
    static func matchingBrackets(in text: NSString, caret: Int) -> (Int, Int)? {
        for position in [caret - 1, caret] where position >= 0 && position < text.length {
            let unit = text.character(at: position)
            guard let bracket = brackets[unit] else { continue }
            var depth = 0
            var index = position
            while index >= 0 && index < text.length {
                let current = text.character(at: index)
                if current == unit { depth += 1 } else if current == bracket.match { depth -= 1 }
                if depth == 0 { return (position, index) }
                index += bracket.forward ? 1 : -1
            }
            return nil
        }
        return nil
    }

    /// Whether `text`, the text before a position, ends inside a block comment: it has an opening marker with no closing
    /// marker after it. A marker inside a string or a code span on its line, such as Markdown's `` `<!--` ``, does not count.
    static func endsInsideBlockComment(_ text: NSString, open: String, close: String) -> Bool {
        var end = text.length
        while end > 0 {
            let opening = text.range(of: open, options: .backwards, range: NSRange(location: 0, length: end))
            guard opening.location != NSNotFound else { return false }
            let line = text.lineRange(for: NSRange(location: opening.location, length: 0))
            let before = text.substring(with: NSRange(location: line.location, length: opening.location - line.location))
            let quoted = before.filter { $0 == "`" }.count % 2 == 1 || before.filter { $0 == "\"" }.count % 2 == 1
            if quoted {
                end = opening.location
                continue
            }
            let after = NSMaxRange(opening)
            return text.range(of: close, range: NSRange(location: after, length: text.length - after)).location == NSNotFound
        }
        return false
    }

    private static func isIndent(_ character: Character) -> Bool { character == " " || character == "\t" }
    private static func isBlank(_ line: String) -> Bool { line.allSatisfy(isIndent) }

    private static func firstRange(of needle: ArraySlice<UInt16>, in haystack: ArraySlice<UInt16>) -> Int? {
        guard needle.count <= haystack.count else { return nil }
        let base = haystack.startIndex
        for start in 0...(haystack.count - needle.count) where haystack[(base + start)..<(base + start + needle.count)].elementsEqual(needle) {
            return start
        }
        return nil
    }
}

extension Language {
    var commentStyle: TextTransforms.CommentStyle? {
        switch self {
        case .c, .cpp, .objc, .swift, .java, .kotlin, .go, .javascript, .typescript: .line("//")
        case .python, .bash, .yaml: .line("#")
        case .css: .block("/*", "*/")
        case .html, .xml, .markdown: .block("<!--", "-->")
        case .plain, .json: nil
        }
    }
}
