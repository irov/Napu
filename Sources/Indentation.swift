import Foundation

/// How one tab indents: with tab characters, or with a number of spaces. It is read from the file's own lines when the
/// tab opens, so a Go file indented with tabs keeps tabs and a YAML file keeps two spaces whatever the Settings
/// default is; without it Tab and Indent mixed the Settings default into such files. `nil` in a tab means Settings.
enum Indentation: Equatable, Sendable {
    case tabs
    case spaces(Int)

    static let spaceWidths = [2, 3, 4, 8]

    /// The indentation most indented lines use among the first 2,000 lines or 256 KB, or `nil` when fewer than two
    /// lines are indented. A space-indented line counts the step from the previous line's indentation, so nested
    /// two-space blocks read as two spaces even four levels deep. Steps of one space are alignment, and so are the
    /// ` * ` lines that continue a block comment; neither counts.
    static func detect(in text: String) -> Indentation? {
        var tabLines = 0
        var spaceLines = 0
        var steps: [Int: Int] = [:]
        var depths: [Int: Int] = [:]
        var previous = 0
        var lines = 0
        let space = UInt8(ascii: " "), tab = UInt8(ascii: "\t"), star = UInt8(ascii: "*"), carriageReturn = UInt8(ascii: "\r")
        for line in text.utf8.prefix(262_144).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            lines += 1
            if lines > 2_000 { break }
            guard let first = line.firstIndex(where: { $0 != space && $0 != tab }), line[first] != carriageReturn else {
                continue // A blank line says nothing and keeps the previous depth.
            }
            let leading = line[line.startIndex..<first]
            if leading.isEmpty {
                previous = 0
            } else if leading.first == tab {
                tabLines += 1
                previous = 0
            } else if !leading.contains(tab), line[first] != star {
                spaceLines += 1
                let depth = leading.count
                depths[depth, default: 0] += 1
                let step = abs(depth - previous)
                if (2...8).contains(step) { steps[step, default: 0] += 1 }
                previous = depth
            }
        }
        guard tabLines + spaceLines >= 2 else { return nil }
        if tabLines > spaceLines { return .tabs }
        // The most frequent step wins; a tie goes to the smaller one, which the larger steps are made of.
        let counts = steps.isEmpty ? depths.filter { (2...8).contains($0.key) } : steps
        guard let width = counts.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key })?.key else { return nil }
        return .spaces(width)
    }

    /// The status bar title, with the tab width Settings uses to draw tab characters.
    func title(tabWidth: Int) -> String {
        switch self {
        case .tabs: "Tabs: \(tabWidth)"
        case .spaces(let width): "Spaces: \(width)"
        }
    }
}
