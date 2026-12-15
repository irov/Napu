import Foundation

struct SearchQuery: Equatable, Sendable {
    var pattern = ""
    var replacement = ""
    var caseSensitive = false
    var wholeWord = false
    var regex = false
}

enum SearchAction: Sendable {
    case next, previous, preview, replace, replaceAll
}

/// What Find last showed in one document. Replace acts only on that match, so an empty match such as `$` is replaced
/// once and the next search moves past it instead of matching at the caret again.
struct SearchSession: Equatable {
    private var query: SearchQuery?
    private var document: UUID?
    private var revision: Int?
    /// The match Find selected. Valid while the query, the text and the selection are unchanged.
    private var current: NSRange?
    /// An empty match here was already shown or replaced, so the next search starts after it.
    private var handledEmptyAt: Int?

    struct Start: Equatable {
        var current: NSRange?
        var skipEmptyAt: Int?
    }

    /// Call before each search. Another document, a new query, a preview or a changed text forgets what was shown.
    mutating func start(_ query: SearchQuery, action: SearchAction, document: UUID, revision: Int, selection: NSRange) -> Start {
        var matchQuery = query
        matchQuery.replacement = ""
        if matchQuery != self.query || action == .preview || document != self.document || revision != self.revision {
            current = nil
            handledEmptyAt = nil
        }
        self.query = matchQuery
        self.document = document
        self.revision = revision
        let shown = current == selection ? current : nil
        let skip = selection.length == 0 && handledEmptyAt == selection.location ? handledEmptyAt : nil
        return Start(current: shown, skipEmptyAt: skip)
    }

    mutating func found(_ range: NSRange, revision: Int) {
        self.revision = revision
        current = range
        handledEmptyAt = range.length == 0 ? range.location : nil
    }

    /// After replacing an empty match the caret moves with it, so skip it at its new position.
    mutating func replaced(_ edit: TextEdit, revision: Int) {
        self.revision = revision
        current = nil
        handledEmptyAt = edit.range.length == 0 ? edit.range.location + edit.replacement.utf16.count : nil
    }

    mutating func reset() { self = SearchSession() }
}

/// One match of Find All in Open Tabs, with the line around it for the results list.
struct SearchHit: Equatable, Sendable {
    let range: NSRange
    /// 1-based.
    let line: Int
    /// The line, without its indentation and shortened around the match, and where the match is in it.
    let excerpt: String
    let excerptMatch: NSRange
}

enum SearchResult: Sendable {
    case match(NSRange)
    case replacement(TextEdit, count: Int)
    case missing
}

enum SearchError: LocalizedError {
    case timeLimit, outputLimit

    var errorDescription: String? {
        switch self {
        case .timeLimit: "Search limit reached. Try a simpler pattern."
        case .outputLimit: "The replacement is too large. Narrow the search."
        }
    }
}

final class SearchCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var canceled = false
    func cancel() { lock.withLock { canceled = true } }
    var isCanceled: Bool { lock.withLock { canceled } }
}

final class TextSearch: Sendable {
    private let queue = DispatchQueue(label: "local.wonderland.N.search", qos: .userInitiated)

    func run(_ query: SearchQuery, in text: String, selection: NSRange, action: SearchAction, current: NSRange? = nil,
             skipEmptyAt: Int? = nil, scope: NSRange? = nil) async throws -> SearchResult {
        let token = SearchCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result { try Self.search(query, in: text, selection: selection, action: action,
                                                                       current: current, skipEmptyAt: skipEmptyAt, scope: scope,
                                                                       token: token) })
                }
            }
        } onCancel: {
            token.cancel()
        }
    }

    /// `scope` limits matches to part of the text (Find in Selection); searches wrap around inside it. Replace changes
    /// `current`, the match Find showed, if it still matches; otherwise it finds the next match. `skipEmptyAt` names an
    /// empty match that was already handled.
    static func search(_ query: SearchQuery, in text: String, selection: NSRange, action: SearchAction, current: NSRange? = nil,
                       skipEmptyAt: Int? = nil, scope: NSRange? = nil, token: SearchCancellation = SearchCancellation()) throws -> SearchResult {
        guard !token.isCanceled else { throw CancellationError() }
        guard !query.pattern.isEmpty else { return .missing }
        let regex = try expression(for: query)
        let source = text as NSString
        let whole = NSRange(location: 0, length: source.length)
        let all = scope.map { NSIntersectionRange($0, whole) } ?? whole
        let lower = all.location
        let limit = NSMaxRange(all)
        let origin = min(max(lower, selection.location), limit)
        // Clamp the end separately, so a selection that starts before the scope does not push the search past its start.
        let selectionEnd = max(origin, min(max(NSMaxRange(selection), lower), limit))
        let deadline = DispatchTime.now() + .seconds(4)

        // A scope of whole lines ends at the start of the next line, where `^` matches empty; that line is not selected.
        let scopeEndsAfterNewline = scope != nil && limit > lower && source.character(at: limit - 1) == 10

        func enumerate(_ range: NSRange, _ visit: (NSTextCheckingResult) -> Bool) throws {
            var timedOut = false
            var failed = false
            regex.enumerateMatches(in: text, options: [.reportProgress, .reportCompletion, .withTransparentBounds, .withoutAnchoringBounds], range: range) { result, flags, stop in
                if token.isCanceled || DispatchTime.now() > deadline {
                    timedOut = true
                    stop.pointee = true
                    return
                }
                if flags.contains(.internalError) { failed = true }
                guard let result else { return }
                if scopeEndsAfterNewline, result.range.length == 0, result.range.location == limit { return }
                if !visit(result) { stop.pointee = true }
            }
            if token.isCanceled { throw CancellationError() }
            if timedOut || failed { throw SearchError.timeLimit }
        }

        let template = query.regex ? Self.template(query.replacement) : query.replacement
        func expanded(_ match: NSTextCheckingResult) -> String {
            let replacement = query.regex ? regex.replacementString(for: match, in: text, offset: 0, template: template) : query.replacement
            return FileCodec.normalized(replacement)
        }

        if action == .replaceAll {
            let output = NSMutableString(capacity: min(limit, 1_000_000))
            var start: Int?
            var end = 0
            var count = 0
            var reachedLimit = false
            try enumerate(all) { match in
                autoreleasepool {
                    if start == nil { start = match.range.location; end = match.range.location }
                    if match.range.location > end { output.append(source.substring(with: NSRange(location: end, length: match.range.location - end))) }
                    output.append(expanded(match))
                    end = NSMaxRange(match.range)
                    count += 1
                    reachedLimit = output.length > 32_000_000
                    return !reachedLimit
                }
            }
            if reachedLimit { throw SearchError.outputLimit }
            guard let start else { return .missing }
            return .replacement(TextEdit(range: NSRange(location: start, length: end - start), replacement: output as String), count: count)
        }

        if action == .replace, let current, current == selection, current.location >= lower, NSMaxRange(current) <= limit {
            var exact: NSTextCheckingResult?
            try enumerate(NSRange(location: current.location, length: limit - current.location)) { match in
                if match.range == current { exact = match }
                return false
            }
            if let exact { return .replacement(TextEdit(range: exact.range, replacement: expanded(exact)), count: 1) }
        }

        let backwards = action == .previous
        let boundary = action == .preview || backwards ? origin : selectionEnd
        var found: NSRange?
        func shouldSkip(_ range: NSRange) -> Bool {
            range.length == 0 && skipEmptyAt == range.location
        }
        if backwards {
            if !query.regex && !query.pattern.utf8.contains(10) {
                // A single-line literal cannot cross a line feed. Start each block after one so enumeration keeps
                // the same non-overlapping matches it would find from the beginning of the scope.
                let nextBreak = source.range(of: "\n", options: .literal,
                                             range: NSRange(location: boundary, length: limit - boundary))
                var end = nextBreak.location == NSNotFound ? limit : nextBreak.location
                var size = 65_536
                while boundary > lower && end > lower {
                    let target = max(lower, end - size)
                    let previousBreak = source.range(of: "\n", options: [.literal, .backwards],
                                                     range: NSRange(location: lower, length: target - lower))
                    let start = previousBreak.location == NSNotFound ? lower : NSMaxRange(previousBreak)
                    try enumerate(NSRange(location: start, length: end - start)) { match in
                        guard match.range.location < boundary else { return false }
                        found = match.range
                        return true
                    }
                    if let found { return .match(found) }
                    end = start
                    size *= 4
                }
                // No match starts before the caret, so wrapping can enumerate just the remaining text.
                try enumerate(NSRange(location: boundary, length: limit - boundary)) { match in
                    found = match.range
                    return true
                }
                return found.map(SearchResult.match) ?? .missing
            }

            // A regex or a multiline literal can start before any proposed block. Enumerate from the scope's
            // beginning, stopping at the caret once a preceding match is known.
            try enumerate(all) { match in
                if match.range.location >= boundary, let found, found.location < boundary { return false }
                if !shouldSkip(match.range) { found = match.range }
                return true
            }
            return found.map(SearchResult.match) ?? .missing
        }

        func firstMatch(_ match: NSTextCheckingResult) -> Bool {
            if shouldSkip(match.range) { return true }
            found = match.range
            return false
        }
        let right = NSRange(location: boundary, length: limit - boundary)
        try enumerate(right, firstMatch)
        if found == nil, boundary > lower { try enumerate(all, firstMatch) }
        return found.map(SearchResult.match) ?? .missing
    }

    static func expression(for query: SearchQuery) throws -> NSRegularExpression {
        let pattern = query.regex ? query.pattern : NSRegularExpression.escapedPattern(for: query.pattern)
        let expression = query.wholeWord ? "\\b(?:\(pattern))\\b" : pattern
        // `^` and `$` match at every line, as in other editors, not only at the ends of the document. Lines end only at
        // line feeds, as in the line index, so a form feed or U+2028 inside a line is not a line end.
        var options: NSRegularExpression.Options = [.useUnicodeWordBoundaries, .anchorsMatchLines, .useUnixLineSeparators]
        if !query.caseSensitive { options.insert(.caseInsensitive) }
        return try NSRegularExpression(pattern: expression, options: options)
    }

    func findAll(_ query: SearchQuery, in text: String, limit: Int) async throws -> (hits: [SearchHit], truncated: Bool) {
        let token = SearchCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: Result { try Self.findAll(query, in: text, limit: limit, token: token) }) }
            }
        } onCancel: {
            token.cancel()
        }
    }

    /// Every match in `text`, in order, up to `limit`; `truncated` says more were left out. The same four-second limit
    /// as Find applies, so one tab with a runaway pattern reports an error instead of holding up the others.
    static func findAll(_ query: SearchQuery, in text: String, limit: Int,
                        token: SearchCancellation = SearchCancellation()) throws -> (hits: [SearchHit], truncated: Bool) {
        guard !token.isCanceled else { throw CancellationError() }
        guard !query.pattern.isEmpty, limit > 0 else { return ([], false) }
        let regex = try expression(for: query)
        let source = text as NSString
        let deadline = DispatchTime.now() + .seconds(4)
        var ranges: [NSRange] = []
        var truncated = false
        var timedOut = false
        regex.enumerateMatches(in: text, options: [.reportProgress], range: NSRange(location: 0, length: source.length)) { result, _, stop in
            if token.isCanceled || DispatchTime.now() > deadline {
                timedOut = true
                stop.pointee = true
                return
            }
            guard let result else { return }
            if ranges.count == limit {
                truncated = true
                stop.pointee = true
                return
            }
            ranges.append(result.range)
        }
        if token.isCanceled { throw CancellationError() }
        if timedOut { throw SearchError.timeLimit }
        var hits: [SearchHit] = []
        hits.reserveCapacity(ranges.count)
        var line = 1
        var counted = 0
        for range in ranges {
            // Line feeds are counted once, from the previous match on.
            var cursor = counted
            while cursor < range.location {
                let next = source.range(of: "\n", options: .literal, range: NSRange(location: cursor, length: range.location - cursor))
                guard next.location != NSNotFound else { break }
                line += 1
                cursor = next.location + 1
            }
            counted = range.location
            hits.append(hit(range, line: line, in: source))
        }
        return (hits, truncated)
    }

    /// The line of `range` for the results list: without its indentation, cut to about 160 characters around the match.
    private static func hit(_ range: NSRange, line: Int, in source: NSString) -> SearchHit {
        var lineRange = source.lineRange(for: NSRange(location: range.location, length: 0))
        while lineRange.length > 0, [10, 13].contains(source.character(at: NSMaxRange(lineRange) - 1)) { lineRange.length -= 1 }
        var start = lineRange.location
        while start < range.location, [9, 32].contains(source.character(at: start)) { start += 1 }
        var end = NSMaxRange(lineRange)
        var prefix = ""
        var suffix = ""
        if end - start > 160 {
            let from = max(start, range.location - 50)
            if from > start { prefix = "…"; start = from }
            if end - start > 160 { end = start + 160; suffix = "…" }
        }
        // A surrogate pair cut in half would draw as a replacement character.
        if end < NSMaxRange(lineRange), end > start, CFStringIsSurrogateHighCharacter(source.character(at: end - 1)) { end -= 1 }
        if start > lineRange.location, start < end, CFStringIsSurrogateLowCharacter(source.character(at: start)) { start += 1 }
        let excerpt = prefix + source.substring(with: NSRange(location: start, length: end - start)) + suffix
        let offset = (prefix as NSString).length
        let matchStart = min(max(range.location, start), end) - start + offset
        let matchEnd = min(max(NSMaxRange(range), start), end) - start + offset
        return SearchHit(range: range, line: line, excerpt: excerpt, excerptMatch: NSRange(location: matchStart, length: matchEnd - matchStart))
    }

    /// The replacement template with `\n` and `\t` turned into a line feed and a tab, as people expect from other editors.
    /// `\\` stays an escaped backslash, and the template's own `$1` and `\$` keep working.
    static func template(_ replacement: String) -> String {
        var result = ""
        var escaped = false
        for character in replacement {
            if escaped {
                switch character {
                case "n": result.append("\n")
                case "t": result.append("\t")
                default: result.append("\\"); result.append(character)
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                result.append(character)
            }
        }
        // A lone backslash at the end is literal; NSRegularExpression would drop it.
        if escaped { result.append("\\\\") }
        return result
    }
}
