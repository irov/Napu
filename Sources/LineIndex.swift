import Foundation

struct TextEdit: Sendable {
    let range: NSRange
    let replacement: String
}

struct LineIndex: Sendable {
    private(set) var starts = [0]
    private(set) var length = 0

    init(_ text: String = "") {
        for unit in text.utf16 {
            length += 1
            if unit == 10 { starts.append(length) }
        }
    }

    /// Length of the longest line in UTF-16 units, including its line break. O(lines).
    var longestLine: Int {
        var longest = 0
        var previous = 0
        for start in starts.dropFirst() {
            longest = max(longest, start - previous)
            previous = start
        }
        return max(longest, length - previous)
    }

    func row(at location: Int) -> Int { upperBound(location) - 1 }

    func range(of row: Int) -> NSRange {
        let start = starts[row]
        let end = row + 1 < starts.count ? starts[row + 1] : length
        return NSRange(location: start, length: end - start)
    }

    mutating func apply(_ edit: TextEdit) {
        let lower = upperBound(edit.range.location)
        let upper = upperBound(NSMaxRange(edit.range))
        let inserted = LineIndex(edit.replacement)
        let delta = inserted.length - edit.range.length
        let newStarts = inserted.starts.dropFirst().map { edit.range.location + $0 }
        starts.replaceSubrange(lower..<upper, with: newStarts)
        if delta != 0 {
            for index in (lower + newStarts.count)..<starts.count { starts[index] += delta }
        }
        length += delta
    }

    private func upperBound(_ location: Int) -> Int {
        var lower = 0
        var upper = starts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if starts[middle] <= location { lower = middle + 1 } else { upper = middle }
        }
        return max(1, lower)
    }
}
