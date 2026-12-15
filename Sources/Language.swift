import Foundation

enum Language: String, Codable, CaseIterable, Sendable {
    case plain, c, cpp, objc, swift, java, kotlin, python, go, javascript, typescript
    case json, xml, html, css, bash, markdown, yaml

    var title: String {
        switch self {
        case .plain: "Plain Text"
        case .c: "C"
        case .cpp: "C++"
        case .objc: "Objective-C"
        case .swift: "Swift"
        case .java: "Java"
        case .kotlin: "Kotlin"
        case .python: "Python"
        case .go: "Go"
        case .javascript: "JavaScript"
        case .typescript: "TypeScript"
        case .json: "JSON"
        case .xml: "XML"
        case .html: "HTML"
        case .css: "CSS"
        case .bash: "Shell / Bash"
        case .markdown: "Markdown"
        case .yaml: "YAML"
        }
    }

    var preferredExtension: String {
        switch self {
        case .plain: "txt"
        case .objc: "m"
        case .kotlin: "kt"
        case .python: "py"
        case .javascript: "js"
        case .typescript: "ts"
        case .bash: "sh"
        case .markdown: "md"
        default: rawValue
        }
    }

    static func detect(fileName: String?, text: String) -> Language {
        let pathExtension = ((fileName ?? "") as NSString).pathExtension.lowercased()
        let known: Language? = switch pathExtension {
        case "c", "h": .c
        case "cc", "cpp", "cxx", "hh", "hpp", "hxx", "ipp": .cpp
        case "m", "mm": .objc
        case "swift": .swift
        case "java": .java
        case "kt", "kts": .kotlin
        case "py", "pyw": .python
        case "go": .go
        case "js", "mjs", "cjs", "jsx": .javascript
        case "ts", "mts", "cts", "tsx": .typescript
        case "json": .json
        case "xml", "plist", "svg", "xsl", "xsd": .xml
        case "html", "htm": .html
        case "css": .css
        case "sh", "bash", "zsh": .bash
        case "md", "markdown": .markdown
        case "yaml", "yml": .yaml
        default: nil
        }
        if let known { return known }
        if let name = fileName?.lowercased(), [".bashrc", ".bash_profile", ".zshrc", ".profile"].contains(name) { return .bash }
        let firstLine = String(decoding: text.utf8.prefix(256).prefix { $0 != 10 }, as: UTF8.self)
        guard firstLine.hasPrefix("#!") else { return .plain }
        let words = firstLine.dropFirst(2).split(whereSeparator: { $0.isWhitespace })
            .map { $0.split(separator: "/").last?.lowercased() ?? "" }
        if words.contains(where: { $0.hasPrefix("python") }) { return .python }
        if words.contains(where: { ["sh", "bash", "zsh", "dash", "ksh"].contains($0) }) { return .bash }
        if words.contains(where: { ["node", "nodejs"].contains($0) }) { return .javascript }
        if words.contains("swift") { return .swift }
        return .plain
    }
}
