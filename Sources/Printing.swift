import AppKit
import WebKit

/// File ▸ Print: what each kind of tab puts on paper. A text tab prints all its text in the Settings font at 100%,
/// black on white whatever the appearance, wrapped to the page, with the title and page numbers in the margins.
/// Markdown with its preview shown prints the rendered page, and an image tab prints the image fitted to the page.
@MainActor
enum Printing {
    /// How long ⌘P lays a text out before it shows the print panel. A text that takes longer is laid out in steps
    /// behind a sheet that gives its size and can stop it. A limit in characters, a million, let a 583 KB file of
    /// Arabic hold the main thread for 6 s with nothing on screen: Arabic, Thai or emoji take 10–20 times as long per
    /// character as Latin. Laid out at once, 20 MB of Latin held it for 9.5 s and 100 MB for 38 s.
    static let promptLayoutTime = Duration.milliseconds(100)
    /// How long one step behind the sheet lays out before the window gets its turn. Steps of 100,000 characters took
    /// 0.3 s each on Arabic text in paragraphs of a few thousand characters, and 0.8 s near `longestComplexLine`.
    static let stepTime = Duration.milliseconds(50)
    /// Characters laid out between looks at the clock: about 2 ms of Latin, 20 ms of Arabic in short paragraphs. A
    /// paragraph is laid out whole, so a step can run over by one, at most 0.16 s within the line limits below.
    static let pieceLength = 10_000
    /// The longest line, in UTF-16 units, that File ▸ Print lays out when all of it is plain text
    /// (`plainCharacters`). A line is one paragraph, and TextKit checks the font of every character in a paragraph
    /// before it lays out any part of it, at about 0.1 s per million characters. A minified 100 MB JSON file, all one
    /// line, held the main thread for 11–12 s before the first step, and Cancel waited as long. A longer line is not
    /// printed, and the sheet says why. The editor warns from the same length (`EditingCost.freezingLineLength`).
    /// DECISION: AGENTS.md, “Printing long lines”.
    static let longestLine = 1_000_000
    /// The longest line, in UTF-16 units, that File ▸ Print lays out when it holds anything but plain text. For every
    /// line it sets in such a paragraph CoreText searches the paragraph's runs and bounds again, so the time grows
    /// with the square of its length: the 583 KB Arabic JSON file, all one line, held the main thread for 6 s, and a
    /// paragraph of 100,000 Arabic characters for 2.7 s. At this length the slowest measured, Arabic with emoji, takes
    /// 0.14 s, as long as a plain line at `longestLine`. DECISION: AGENTS.md, “Printing long lines”.
    static let longestComplexLine = 20_000

    /// What a tab prints: an operation ready to run, a text that has to be laid out first, or a text with a line over
    /// `limit`, `longestLine` or `longestComplexLine`, which is not printed.
    enum Job {
        case ready(NSPrintOperation)
        case text(TextJob)
        case lineTooLong(title: String, characters: Int, limit: Int)
    }

    @MainActor
    struct TextJob {
        let view: NSTextView
        let info: NSPrintInfo
        let title: String
        /// The text's size in UTF-8, as the file takes it on disk in most encodings.
        let bytes: Int
        /// The fewest pages the text can take: every line is at least one line high, and wrapping only adds.
        let minimumPages: Int
        var length: Int { view.textStorage?.length ?? 0 }

        /// The operation for the laid-out text.
        func operation() -> NSPrintOperation { finish(NSPrintOperation(view: view, printInfo: info), title: title) }
    }

    static func printInfo() -> NSPrintInfo {
        let info = NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo()
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] = true
        return info
    }

    static func job(for document: DocumentModel, preferences: EditorPreferences) -> Job? {
        let info = printInfo()
        if document.isText {
            if document.showsMarkdownPreview, document.canPreviewMarkdown, let preview = document.markdownPreview {
                let operation = preview.webView.printOperation(with: info)
                // WebKit prints blank pages from a view without a frame.
                operation.view?.frame = preview.webView.bounds
                return .ready(finish(operation, title: document.title))
            }
            var settings = preferences
            settings.zoom = 1
            let text = document.text
            let font = settings.font
            let measure = lines(in: text, font: font)
            if measure.longestComplex > 0 {
                return .lineTooLong(title: document.title, characters: measure.longestComplex, limit: longestComplexLine)
            }
            guard measure.longest <= longestLine else {
                return .lineTooLong(title: document.title, characters: measure.longest, limit: longestLine)
            }
            let height = Double(measure.count) * NSLayoutManager().defaultLineHeight(for: font)
            return .text(TextJob(view: textView(text, font: font, tabWidth: settings.tabWidth, width: pageWidth(info)), info: info,
                                 title: document.title, bytes: text.utf8.count,
                                 minimumPages: max(1, Int((height / pageHeight(info)).rounded(.up)))))
        }
        if let image = document.image {
            return .ready(finish(NSPrintOperation(view: imageView(image, info: info), printInfo: info), title: document.title))
        }
        return nil
    }

    /// The operation for `document` with its text laid out at once; `nil` for a line over `longestLine`.
    static func operation(for document: DocumentModel, preferences: EditorPreferences) -> NSPrintOperation? {
        switch job(for: document, preferences: preferences) {
        case .ready(let operation): return operation
        case .text(let job):
            layOut(job.view)
            return job.operation()
        case .lineTooLong, nil: return nil
        }
    }

    private static func finish(_ operation: NSPrintOperation, title: String) -> NSPrintOperation {
        operation.jobTitle = title
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        return operation
    }

    static func pageWidth(_ info: NSPrintInfo) -> CGFloat {
        max(72, info.paperSize.width - info.leftMargin - info.rightMargin)
    }

    static func pageHeight(_ info: NSPrintInfo) -> CGFloat {
        max(72, info.paperSize.height - info.topMargin - info.bottomMargin)
    }

    /// The whole text, set for printing at `width` but not laid out yet; `layOut` does that.
    static func textView(_ text: String, font: NSFont, tabWidth: Int, width: CGFloat) -> NSTextView {
        // TextKit 1 from the start: a view made with `init(frame:)` uses TextKit 2 and switches when `layoutManager` is
        // first asked for, laying out the whole text in that one call. On 100 MB it took 2.4 s before the first step.
        let view = NSTextView(usingTextLayoutManager: false)
        view.frame = NSRect(x: 0, y: 0, width: width, height: 10)
        view.isEditable = false
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        let style = NSMutableParagraphStyle()
        style.tabStops = []
        style.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: font]).width * CGFloat(max(1, tabWidth))
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor.black, .paragraphStyle: style,
        ]))
        return view
    }

    /// Lays out the whole text at once and sizes the view to it; pagination cuts it between lines.
    static func layOut(_ view: NSTextView) {
        guard let container = view.textContainer, let layout = view.layoutManager else { return }
        layout.ensureLayout(for: container)
        let font = view.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let height = max(layout.usedRect(for: container).height, font.boundingRectForFont.height)
        view.setFrameSize(NSSize(width: view.frame.width, height: ceil(height)))
    }

    /// Lays out the text a piece at a time until all of it is laid out, then sizes the view and returns `true`; or
    /// until `time` has passed, and returns `false`. Each call lays out at least one piece, and the next goes on
    /// where it stopped.
    static func layOut(_ view: NSTextView, for time: Duration) -> Bool {
        guard let layout = view.layoutManager else { return true }
        let length = view.textStorage?.length ?? 0
        let deadline = ContinuousClock.now + time
        var end = layout.firstUnlaidCharacterIndex()
        while end < length {
            layout.ensureLayout(forCharacterRange: NSRange(location: 0, length: min(length, end + pieceLength)))
            // A paragraph is laid out whole and may end past the piece, so the next piece starts after it. Counted
            // from the piece, a text that ended inside its last paragraph went on behind the sheet with nothing left.
            end = max(min(length, end + pieceLength), layout.firstUnlaidCharacterIndex())
            if end < length, ContinuousClock.now >= deadline { return false }
        }
        layOut(view)
        return true
    }

    /// Lays out the text in steps of `stepTime` and reports the share done after each. Between steps the main thread
    /// goes back to its run loop, so the window stays responsive and Cancel is heard; the task's cancellation stops it
    /// with `CancellationError`.
    static func layOut(_ view: NSTextView, progress: (Double) -> Void) async throws {
        let length = max(1, view.textStorage?.length ?? 0)
        while !layOut(view, for: stepTime) {
            progress(Double(view.layoutManager?.firstUnlaidCharacterIndex() ?? 0) / Double(length))
            // A sleep rather than `Task.yield()`: it waits on a timer, so events queued meanwhile are handled first.
            try await Task.sleep(for: .milliseconds(1))
            // A sleep that ended just before Cancel returns normally. Without this check one more step ran after
            // Cancel, and after the last step the preparation finished as if nothing had been chosen.
            try Task.checkCancellation()
        }
    }

    /// What `job` learns about a text's lines before laying it out, in UTF-16 units, the characters TextKit works
    /// through.
    struct Lines: Equatable {
        /// One more than the line breaks.
        var count = 1
        /// The longest line.
        var longest = 0
        /// The longest line over `longestComplexLine` with a character outside `plainCharacters`, or 0 when there is
        /// none. Shorter lines are not looked into.
        var longestComplex = 0
    }

    /// The text's lines as `font` prints them. Its line breaks are always `\n` (`FileCodec.normalized`).
    static func lines(in text: String, font: NSFont) -> Lines {
        let plain = plainCharacters(in: font)
        var text = text
        return text.withUTF8 { bytes in
            var lines = Lines()
            guard let base = bytes.baseAddress else { return lines }
            let end = base + bytes.count
            var start = base
            while true {
                let found = memchr(start, 10, end - start).map { UnsafePointer($0.assumingMemoryBound(to: UInt8.self)) } ?? end
                // A line never has fewer UTF-8 bytes than UTF-16 units, so only a line with more bytes than the longest
                // so far, or than `longestComplexLine`, can change the answer.
                let bytes = found - start
                if bytes > lines.longest || bytes > longestComplexLine {
                    let line = measure(from: start, to: found, plain: plain)
                    lines.longest = max(lines.longest, line.units)
                    if !line.plain, line.units > longestComplexLine { lines.longestComplex = max(lines.longestComplex, line.units) }
                }
                guard found < end else { return lines }
                lines.count += 1
                start = found + 1
            }
        }
    }

    /// The characters a long paragraph lays out in time that grows only with its length, by scalar value up to
    /// U+2BFF: tab, and the Latin, Greek and Cyrillic letters, digits, punctuation and symbols that `font` has. With
    /// anything else, TextKit took from 10 times as long per character to time that grows with the square of the
    /// length, measured on a paragraph of 100,000 characters against 0.014 s for Latin:
    /// - right-to-left text, reordered line by line: Arabic 2.7 s, Hebrew 2.1 s, Latin between bidi controls 0.1 s.
    ///   Arabic in Courier New, which has it, took 0.14 s, but 1.8 s for 300,000 characters of JSON;
    /// - scripts shaped in clusters: Thai 1.2 s, Devanagari 0.36 s, Latin with three combining marks a letter 0.2 s;
    /// - characters `font` lacks, emoji and CJK included, which split the paragraph into runs of other fonts: Cyrillic
    ///   in Courier 1.7 s for a million characters against 0.14 s in the system font.
    static func plainCharacters(in font: NSFont) -> [Bool] {
        let covered = font.coveredCharacterSet
        let blocks = [0x20...0x2FF, 0x370...0x52F, 0x1E00...0x1FFF, 0x2000...0x2BFF]
        return (0..<0x2C00).map { value in
            guard value != 0x09 else { return true }
            guard blocks.contains(where: { $0.contains(value) }), let scalar = Unicode.Scalar(UInt32(value)) else { return false }
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark, .format, .control: return false
            default: return covered.contains(scalar)
            }
        }
    }

    /// A line of well-formed UTF-8 in UTF-16 units, and whether all its characters are plain. A four-byte character
    /// is a surrogate pair in UTF-16 and lies past `plain`.
    private static func measure(from start: UnsafePointer<UInt8>, to end: UnsafePointer<UInt8>,
                                plain: [Bool]) -> (units: Int, plain: Bool) {
        plain.withUnsafeBufferPointer { plain in
            var units = 0
            var isPlain = true
            var next = start
            while next < end {
                let byte = next.pointee
                let value: Int
                let size: Int
                switch byte {
                case ..<0x80: (value, size) = (Int(byte), 1)
                case ..<0xE0: (value, size) = (Int(byte & 0x1F) << 6 | Int(next[1] & 0x3F), 2)
                case ..<0xF0: (value, size) = (Int(byte & 0x0F) << 12 | Int(next[1] & 0x3F) << 6 | Int(next[2] & 0x3F), 3)
                default: (value, size) = (0x10000, 4)
                }
                units += size == 4 ? 2 : 1
                if isPlain, value >= plain.count || !plain[value] { isPlain = false }
                next += size
            }
            return (units, isPlain)
        }
    }

    private static func imageView(_ image: CGImage, info: NSPrintInfo) -> NSView {
        let page = NSSize(width: pageWidth(info), height: pageHeight(info))
        let size = NSSize(width: image.width, height: image.height)
        let scale = min(1, page.width / max(1, size.width), page.height / max(1, size.height))
        let view = NSImageView(frame: NSRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
        view.image = NSImage(cgImage: image, size: size)
        view.imageScaling = .scaleProportionallyUpOrDown
        return view
    }
}
