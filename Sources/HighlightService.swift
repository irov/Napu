import AppKit
import Neon
import SwiftTreeSitter

struct HighlightFrame: Sendable {
    let invalidated: IndexSet
    let applications: [TokenApplication]
}

enum HighlightFailure: Error { case grammar, parse }

final class HighlightParser: @unchecked Sendable {
    let language: Language
    private let queue = DispatchQueue(label: "local.wonderland.N.syntax", qos: .userInitiated)
    private var parser: Parser?
    private var query: Query?
    private var tree: MutableTree?
    private var previousIndex = LineIndex()

    init(language: Language) { self.language = language }

    func frame(text: String, index: LineIndex, edits: [TextEdit], visible: NSRange, valid: IndexSet) async throws -> HighlightFrame {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.makeFrame(text: text, index: index, edits: edits, visible: visible, valid: valid) })
            }
        }
    }

    private func prepare() throws -> (Parser, Query) {
        if let parser, let query { return (parser, query) }
        guard let pointer = NapuGrammars.parser(language), let path = NapuGrammars.highlightQuery(language) else {
            throw HighlightFailure.grammar
        }
        let languageID = SwiftTreeSitter.Language(pointer)
        let parser = Parser()
        try parser.setLanguage(languageID)
        parser.timeout = 4
        var rules = Data()
        let parent: Language? = switch language {
        case .cpp, .objc: .c
        case .typescript: .javascript
        default: nil
        }
        if let parent, let url = NapuGrammars.highlightQuery(parent) {
            rules.append(try Data(contentsOf: url))
            rules.append(10)
        }
        rules.append(try Data(contentsOf: path))
        let query = try Query(language: languageID, data: rules)
        self.parser = parser
        self.query = query
        return (parser, query)
    }

    private func makeFrame(text: String, index: LineIndex, edits: [TextEdit], visible: NSRange, valid: IndexSet) throws -> HighlightFrame {
        let (parser, query) = try prepare()
        var invalidated = IndexSet()
        if tree == nil || !edits.isEmpty {
            if let tree {
                for edit in edits {
                    let start = edit.range.location
                    let oldEnd = NSMaxRange(edit.range)
                    let newEnd = start + edit.replacement.utf16.count
                    let startPoint = point(start, in: previousIndex)
                    let oldPoint = point(oldEnd, in: previousIndex)
                    previousIndex.apply(edit)
                    tree.edit(InputEdit(startByte: start * 2, oldEndByte: oldEnd * 2, newEndByte: newEnd * 2,
                                        startPoint: startPoint, oldEndPoint: oldPoint, newEndPoint: point(newEnd, in: previousIndex)))
                }
            }
            let prior = tree
            guard let updated = parser.parse(tree: prior, string: text, chunkSize: 8192) else {
                parser.reset()
                tree = nil
                throw HighlightFailure.parse
            }
            if let prior {
                for changed in prior.changedRanges(from: updated) {
                    invalidated.insert(integersIn: Int(changed.bytes.lowerBound / 2)..<Int(changed.bytes.upperBound / 2))
                }
            } else {
                invalidated.insert(integersIn: 0..<index.length)
            }
            tree = updated
            previousIndex = index
        }

        guard let tree, visible.length > 0 else { return HighlightFrame(invalidated: invalidated, applications: []) }
        var requested = IndexSet(integersIn: visible.location..<NSMaxRange(visible))
        requested.subtract(valid.subtracting(invalidated))
        let context = SwiftTreeSitter.Predicate.Context(string: text)
        let colors = requested.rangeView.map { offsets in
            let target = NSRange(offsets)
            let cursor = query.execute(in: tree)
            cursor.setRange(target)
            cursor.matchLimit = 4096
            var tokens: [Neon.Token] = []
            for match in cursor.resolve(with: context) {
                for capture in match.captures {
                    guard let name = capture.name else { continue }
                    let range = NSIntersectionRange(capture.node.range, target)
                    if range.length > 0 { tokens.append(Neon.Token(name: name, range: range)) }
                }
            }
            return TokenApplication(tokens: tokens, range: target)
        }
        return HighlightFrame(invalidated: invalidated, applications: colors)
    }

    private func point(_ offset: Int, in index: LineIndex) -> Point {
        let row = index.row(at: offset)
        return Point(row: row, column: (offset - index.starts[row]) * 2)
    }
}

@MainActor
final class HighlightService {
    private weak var editor: EditorAdapter?
    private let parser: HighlightParser
    private var active = false
    private var version = 0
    private var edits: [TextEdit] = []
    private var styled = IndexSet()
    private var updateTask: Task<Void, Never>?
    private var failed = false
    var unavailable: (() -> Void)?

    init(editor: EditorAdapter, language: Language) {
        self.editor = editor
        self.parser = HighlightParser(language: language)
    }

    var language: Language { parser.language }

    func setActive(_ active: Bool) {
        self.active = active
        if active { schedule() }
    }

    func changed(_ edit: TextEdit) {
        // After a failure nothing parses again, so keeping edits would only grow memory.
        guard let editor, !failed else { return }
        version += 1
        edits.append(edit)
        let lower = edit.range.location
        let oldEnd = NSMaxRange(edit.range)
        let inserted = edit.replacement.utf16.count
        styled.remove(integersIn: lower..<oldEnd)
        let shifted = NSMutableIndexSet(indexSet: styled)
        shifted.shiftIndexesStarting(at: oldEnd, by: inserted - edit.range.length)
        styled = shifted as IndexSet
        let first = editor.lineIndex.range(of: editor.lineIndex.row(at: min(lower, editor.length)))
        let last = editor.lineIndex.range(of: editor.lineIndex.row(at: min(lower + inserted, editor.length)))
        styled.remove(integersIn: first.location..<NSMaxRange(last))
        schedule()
    }

    func clear() {
        active = false
        version += 1
        edits.removeAll()
        if let editor, editor.length > 0 {
            editor.removeRenderingAttribute(.foregroundColor, range: NSRange(location: 0, length: editor.length))
        }
    }

    func invalidateAppearance() {
        styled.removeAll()
        version += 1
        schedule()
    }

    func schedule() {
        guard active, !failed, updateTask == nil, let editor, editor.length > 0 else { return }
        updateTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(55))
            await self?.process()
        }
    }

    private func process() async {
        guard active, !failed, let editor else { updateTask = nil; return }
        let visible = viewport(editor)
        if edits.isEmpty && styled.contains(integersIn: visible.location..<NSMaxRange(visible)) {
            updateTask = nil
            return
        }
        let requested = version
        let pending = edits
        edits.removeAll(keepingCapacity: true)
        let snapshot = editor.snapshot()
        do {
            let frame = try await parser.frame(text: snapshot, index: editor.lineIndex, edits: pending, visible: visible, valid: styled)
            if requested == version, active {
                styled.subtract(frame.invalidated)
                for application in frame.applications { apply(application, to: editor) }
            } else {
                styled.removeAll()
            }
        } catch {
            if editor.length == 0 {
                styled.removeAll()
            } else {
                clear()
                failed = true
                unavailable?()
            }
        }
        updateTask = nil
        let next = viewport(editor)
        if active, !failed, editor.length > 0, !edits.isEmpty || !styled.contains(integersIn: next.location..<NSMaxRange(next)) {
            schedule()
        }
    }

    private func viewport(_ editor: EditorAdapter) -> NSRange {
        // The characters on screen, not the whole paragraph: a long wrapped line would otherwise stay uncolored past 16K.
        let visible = editor.visibleCharacterRange()
        let start = min(editor.length, max(0, visible.location - 128))
        let end = min(editor.length, min(start + 16_384, max(NSMaxRange(visible) + 256, start + 1024)))
        return NSRange(location: start, length: end - start)
    }

    private func apply(_ frame: TokenApplication, to editor: EditorAdapter) {
        guard let range = frame.range else { return }
        editor.removeRenderingAttribute(.foregroundColor, range: range)
        for token in frame.tokens {
            guard let color = Self.color(token.name) else { continue }
            editor.addRenderingAttributes([.foregroundColor: color], range: token.range)
        }
        styled.insert(integersIn: range.location..<NSMaxRange(range))
    }

    static func color(_ token: String) -> NSColor? {
        let category = token.split(separator: ".").first ?? ""
        switch category {
        case "comment", "spell": return adaptiveColor(light: 0x637185, dark: 0x8D9AAA)
        case "keyword", "conditional", "repeat", "exception", "include", "storageclass", "preproc": return adaptiveColor(light: 0x813589, dark: 0xC698E7)
        case "string", "character", "escape", "text": return adaptiveColor(light: 0xAE3929, dark: 0xEBA38A)
        case "number", "float", "boolean", "constant", "integer": return adaptiveColor(light: 0x935416, dark: 0xEDB779)
        case "type", "constructor", "tag", "label", "namespace": return adaptiveColor(light: 0x007675, dark: 0x79CCC6)
        case "function", "method", "attribute", "property", "heading", "markup": return adaptiveColor(light: 0x2855A9, dark: 0x92B7F1)
        default: return nil
        }
    }
    private static func adaptiveColor(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }
}
