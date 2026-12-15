import AppKit
import UniformTypeIdentifiers
import WebKit
import cmark_gfm
import cmark_gfm_extensions

/// GitHub Flavored Markdown to HTML with cmark-gfm, the parser GitHub uses.
enum MarkdownRenderer {
    private static let registered: Void = cmark_gfm_core_extensions_ensure_registered()

    /// What the preview shows for a Markdown text: its HTML, and the anchor of each heading with the line it starts on.
    struct Rendered: Sendable {
        var html = ""
        /// The line of each heading by its anchor, so a link such as `notes.md#plan` can open the file at that heading.
        var anchors: [String: Int] = [:]
    }

    /// Anchors are the heading's text in lower case, without punctuation, spaces turned into dashes, and `-1`, `-2`
    /// added to repeats. The preview's page takes them from here, so a link inside the preview and a link from another
    /// file reach the same heading.
    static func anchors(in markdown: String) -> [String: Int] { render(markdown, html: false).anchors }

    static func html(from markdown: String) -> String { render(markdown, html: true).html }

    static func render(_ markdown: String, html wantsHTML: Bool = true) -> Rendered {
        _ = registered
        // Raw HTML stays: the preview runs no scripts and its page loads nothing remote unless web images are allowed.
        let options = CMARK_OPT_SOURCEPOS | CMARK_OPT_UNSAFE | CMARK_OPT_FOOTNOTES
        guard let parser = cmark_parser_new(options) else { return Rendered() }
        defer { cmark_parser_free(parser) }
        for name in ["table", "strikethrough", "autolink", "tasklist"] {
            if let syntax = cmark_find_syntax_extension(name) { cmark_parser_attach_syntax_extension(parser, syntax) }
        }
        var source = markdown
        source.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { cmark_parser_feed(parser, $0.baseAddress, $0.count) }
        }
        guard let document = cmark_parser_finish(parser) else { return Rendered() }
        defer { cmark_node_free(document) }
        var rendered = Rendered()
        if let iterator = cmark_iter_new(document) {
            defer { cmark_iter_free(iterator) }
            var nextSuffix: [String: Int] = [:]
            while case let event = cmark_iter_next(iterator), event != CMARK_EVENT_DONE {
                guard event == CMARK_EVENT_ENTER, let node = cmark_iter_get_node(iterator), cmark_node_get_type(node) == CMARK_NODE_HEADING,
                      let text = cmark_render_plaintext(node, CMARK_OPT_DEFAULT, 0) else { continue }
                let base = anchor(for: String(cString: text))
                free(text)
                var slug = base
                while rendered.anchors[slug] != nil {
                    let suffix = nextSuffix[base, default: 1]
                    slug = "\(base)-\(suffix)"
                    nextSuffix[base] = suffix + 1
                }
                rendered.anchors[slug] = Int(cmark_node_get_start_line(node))
            }
        }
        if wantsHTML, let html = cmark_render_html(document, options, cmark_parser_get_syntax_extensions(parser)) {
            rendered.html = String(cString: html)
            free(html)
        }
        return rendered
    }

    /// `\p{L}`, `\p{N}`, whitespace, `_` and `-` stay, and whitespace becomes `-`.
    static func anchor(for heading: String) -> String {
        var slug = ""
        for scalar in heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                slug.unicodeScalars.append(scalar)
            default:
                if scalar.properties.isWhitespace { slug.append("-") }
                else if scalar == "_" || scalar == "-" { slug.unicodeScalars.append(scalar) }
            }
        }
        return slug
    }
}

/// Serves local images under `napu-preview://local/<absolute path>`; relative paths resolve from the document's folder.
/// Any image file the user can read may be shown, including `../` paths, but nothing else: other file types are refused,
/// also behind a link named like an image. The page runs no scripts, so a document can display an image but never
/// read its pixels or send them anywhere.
@MainActor
final class PreviewFiles: NSObject, WKURLSchemeHandler {
    static let scheme = "napu-preview"
    private var stopped: Set<ObjectIdentifier> = []

    /// The image file `url` names, after links, or nil when it is not a regular file with an image type.
    nonisolated static func image(at url: URL) -> (file: URL, type: UTType)? {
        let file = URL(fileURLWithPath: url.path).resolvingSymlinksInPath()
        guard let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .image),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return (file, type)
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.host == "local",
              let named = UTType(filenameExtension: url.pathExtension), named.conforms(to: .image) else {
            task.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        let id = ObjectIdentifier(task)
        Task {
            let loaded = await Task.detached(priority: .userInitiated) { () -> (Data, UTType)? in
                guard let image = Self.image(at: url), let data = try? Data(contentsOf: image.file, options: .mappedIfSafe) else { return nil }
                return (data, image.type)
            }.value
            if stopped.remove(id) != nil { return }
            guard let (data, type) = loaded else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            task.didReceive(URLResponse(url: url, mimeType: type.preferredMIMEType, expectedContentLength: data.count, textEncodingName: nil))
            task.didReceive(data)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { stopped.insert(ObjectIdentifier(task)) }
}

/// The editor and its rendered Markdown side by side.
@MainActor
final class MarkdownPreview: NSObject, WKNavigationDelegate {
    private actor Renderer {
        func render(_ source: String) -> MarkdownRenderer.Rendered? {
            guard !Task.isCancelled else { return nil }
            return MarkdownRenderer.render(source)
        }
    }

    private static let renderer = Renderer()

    // A plain split could shrink the editor to its ruler or hide the preview entirely.
    // Use the same minimum widths and preferred divider position as the workspace.
    private let split = EditorSplitView(id: UUID(), axis: .sideBySide, fraction: 0.5)
    let webView: WKWebView
    private var loaded = false
    private var requested = false
    private var directory: URL?
    private var renderedRevision: Int?
    private var shownRevision: Int?
    private var crashedRevision: Int?
    private var pendingHTML: MarkdownRenderer.Rendered?
    private var renderTask: Task<Void, Never>?
    private var pendingLine: Int?
    private var scrolling = false
    /// Opens a linked local file, such as another Markdown document, in Napu, at the anchor after `#` if there is one.
    var openFile: ((URL, String?) -> Void)?
    /// Images from https servers load only when this is on; turning it on or off reloads the page.
    var allowsRemoteImages = false {
        didSet { if allowsRemoteImages != oldValue { requested = false; reload?() } }
    }
    /// Asks the owner to call `show` again, after the web content process ended.
    var reload: (() -> Void)?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(PreviewFiles(), forURLScheme: PreviewFiles.scheme)
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.setAccessibilityIdentifier("markdownPreview")
        split.setAccessibilityIdentifier("markdownPreviewDivider")
        split.translatesAutoresizingMaskIntoConstraints = false
    }

    /// The split view to show in the pane, with `editor` on the left.
    func view(with editor: NSView) -> NSView {
        if editor.superview !== split || split.subviews.first !== editor {
            editor.removeFromSuperview()
            editor.translatesAutoresizingMaskIntoConstraints = true
            split.show(editor, webView, fraction: 0.5)
        }
        return split
    }

    /// Renders `text` unless this revision is already shown. Typing waits a little so each keystroke does not rebuild the page.
    func show(revision: Int, directory: URL?, length: Int = 0, text: @escaping () -> String, immediately: Bool) {
        if !requested || directory != self.directory {
            self.directory = directory
            requested = true
            loaded = false
            renderedRevision = nil
            pendingHTML = nil
            webView.loadHTMLString(Self.page(base: baseURL, remoteImages: allowsRemoteImages), baseURL: URL(string: "\(PreviewFiles.scheme)://local/"))
        }
        shownRevision = revision
        guard revision != renderedRevision else { return }
        renderedRevision = revision
        renderTask?.cancel()
        let delay: Duration = immediately ? .zero : .milliseconds(150 + length / 10_000)
        renderTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, self != nil else { return }
            let source = text()
            guard let html = await Self.renderer.render(source), !Task.isCancelled, let self else { return }
            self.pendingHTML = html
            if self.loaded { self.flush() }
        }
    }

    /// Scrolls so the block that starts at or above `line` in the source is at the top.
    func scroll(toLine line: Int) {
        pendingLine = line
        guard loaded, !scrolling else { return }
        scrolling = true
        pendingLine = nil
        webView.callAsyncJavaScript(Self.scrollScript, arguments: ["line": line], in: nil, in: .defaultClient) { [weak self] _ in
            guard let self else { return }
            scrolling = false
            if let next = pendingLine { scroll(toLine: next) }
        }
    }

    private var baseURL: String {
        guard let directory else { return "\(PreviewFiles.scheme)://local/" }
        var components = URLComponents()
        components.scheme = PreviewFiles.scheme
        components.host = "local"
        components.path = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        return components.url?.absoluteString ?? "\(PreviewFiles.scheme)://local/"
    }

    private func flush() {
        guard let rendered = pendingHTML else { return }
        pendingHTML = nil
        // Heading ids come from the renderer by line, the same anchors a link from another file uses.
        let anchors = Dictionary(uniqueKeysWithValues: rendered.anchors.map { (String($0.value), $0.key) })
        webView.callAsyncJavaScript(Self.contentScript, arguments: ["html": rendered.html, "anchors": anchors], in: nil,
                                    in: .defaultClient) { [weak self] _ in
            if let self, let line = pendingLine { scroll(toLine: line) }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        flush()
    }

    /// The web content process can be killed under memory pressure; load the page again instead of staying blank.
    /// Reloads once per text revision: content that keeps crashing the process waits for the next edit instead of looping.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        requested = false
        loaded = false
        renderedRevision = nil
        guard crashedRevision != shownRevision else { return }
        crashedRevision = shownRevision
        reload?()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard action.navigationType == .linkActivated, let url = action.request.url else {
            // Only the page this class loads itself may navigate the view.
            decisionHandler(action.navigationType == .other && action.targetFrame?.isMainFrame == true && !loaded ? .allow : .cancel)
            return
        }
        decisionHandler(.cancel)
        switch url.scheme?.lowercased() {
        case PreviewFiles.scheme:
            let path = url.path
            if let fragment = url.fragment(percentEncoded: false), ["", "/", directory?.path ?? ""].contains(path) {
                webView.callAsyncJavaScript("document.getElementById(id)?.scrollIntoView()", arguments: ["id": fragment],
                                            in: nil, in: .defaultClient)
            } else {
                var isFolder: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { NSSound.beep(); return }
                let file = URL(fileURLWithPath: path)
                // A folder opens in Finder; a file opens as a tab, at the linked heading.
                if isFolder.boolValue { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                else { openFile?(file, url.fragment(percentEncoded: false)) }
            }
        case "http", "https", "mailto":
            NSWorkspace.shared.open(url)
        default:
            NSSound.beep()
        }
    }

    private static let contentScript = """
    // Parsed in an inert template first: a <link> or <meta> in the document would otherwise reach the network as
    // soon as it is inserted, before anything could remove it, and the page's policy does not cover them all.
    const template = document.createElement('template');
    template.innerHTML = html;
    for (const element of template.content.querySelectorAll('link, meta, base')) { element.remove(); }
    const root = document.getElementById('content');
    root.replaceChildren(template.content);
    for (const heading of root.querySelectorAll('h1[data-sourcepos], h2[data-sourcepos], h3[data-sourcepos], h4[data-sourcepos], h5[data-sourcepos], h6[data-sourcepos]')) {
        const line = String(parseInt(heading.getAttribute('data-sourcepos')));
        if (Object.hasOwn(anchors, line)) { heading.id = anchors[line]; }
    }
    """

    private static let scrollScript = """
    if (line <= 1) { window.scrollTo(0, 0); return; }
    let before = null, after = null;
    for (const element of document.querySelectorAll('[data-sourcepos]')) {
        const start = parseInt(element.getAttribute('data-sourcepos'));
        if (start <= line) { before = { element, start }; } else { after = { element, start }; break; }
    }
    if (!before) { window.scrollTo(0, 0); return; }
    const top = (element) => element.getBoundingClientRect().top + window.scrollY;
    let y = top(before.element);
    if (after && after.start > before.start) {
        y += (top(after.element) - y) * (line - before.start) / (after.start - before.start);
    }
    window.scrollTo(0, Math.max(0, y - 12));
    """

    private static func page(base: String, remoteImages: Bool) -> String {
        let escaped = base.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
        let policy = "default-src 'none'; img-src \(PreviewFiles.scheme): data:\(remoteImages ? " https:" : ""); style-src 'unsafe-inline'"
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(policy)">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <base href="\(escaped)">
        <style>\(style)</style>
        </head><body><article id="content"></article></body></html>
        """
    }

    private static let style = """
    :root { color-scheme: light dark; --border: #d0d7de; --muted: #59636e; --code: rgba(175, 184, 193, 0.2); --link: #0969da; }
    @media (prefers-color-scheme: dark) { :root { --border: #3d444d; --muted: #9198a1; --code: rgba(101, 108, 118, 0.2); --link: #4493f8; } }
    body { font: 15px/1.6 -apple-system, BlinkMacSystemFont, sans-serif; margin: 0; padding: 20px 28px 48px; word-wrap: break-word; }
    article { max-width: 860px; margin: 0 auto; }
    a { color: var(--link); text-decoration: none; } a:hover { text-decoration: underline; }
    h1, h2, h3, h4, h5, h6 { margin: 1.4em 0 0.6em; line-height: 1.25; font-weight: 600; }
    h1 { font-size: 2em; } h2 { font-size: 1.5em; } h3 { font-size: 1.25em; } h4 { font-size: 1em; } h5 { font-size: 0.875em; } h6 { font-size: 0.85em; color: var(--muted); }
    h1, h2 { padding-bottom: 0.3em; border-bottom: 1px solid var(--border); }
    article > :first-child { margin-top: 0; }
    p, ul, ol, blockquote, pre, table { margin: 0 0 1em; }
    ul, ol { padding-left: 2em; } li + li { margin-top: 0.25em; }
    li > input[type=checkbox] { margin: 0 0.4em 0 -1.4em; vertical-align: middle; }
    ul:has(> li > input[type=checkbox]) { list-style: none; }
    blockquote { padding: 0 1em; color: var(--muted); border-left: 0.25em solid var(--border); }
    code, pre { font: 0.86em/1.45 ui-monospace, SFMono-Regular, Menlo, monospace; }
    code { padding: 0.2em 0.4em; border-radius: 6px; background: var(--code); }
    pre { padding: 1em; overflow: auto; border-radius: 6px; background: var(--code); }
    pre code { padding: 0; background: none; font-size: 1em; }
    table { border-collapse: collapse; display: block; overflow: auto; }
    th, td { padding: 6px 13px; border: 1px solid var(--border); } th { font-weight: 600; }
    img { max-width: 100%; }
    hr { height: 0.25em; margin: 1.5em 0; border: 0; background: var(--border); }
    .footnotes { font-size: 0.85em; color: var(--muted); }
    """
}
