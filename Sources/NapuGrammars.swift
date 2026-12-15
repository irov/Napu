import Foundation
import TreeSitterBash
import TreeSitterC
import TreeSitterCPP
import TreeSitterGo
import TreeSitterHTML
import TreeSitterJSON
import TreeSitterJava
import TreeSitterKotlin
import TreeSitterMarkdown
import TreeSitterObjc
import TreeSitterSwift
import TreeSitterTypeScript
import TreeSitterXML

enum NapuGrammars {
    static func parser(_ language: Language) -> OpaquePointer? {
        grammar(language)?.parser()
    }

    static func highlightQuery(_ language: Language) -> URL? {
        query("highlights", for: language)
    }

    static func tagsQuery(_ language: Language) -> URL? {
        query("tags", for: language)
    }

    private static func query(_ name: String, for language: Language) -> URL? {
        guard let grammar = grammar(language) else { return nil }
        return Bundle.main.url(forResource: name, withExtension: "scm", subdirectory: grammar.queries)
    }

    private static func grammar(_ language: Language) -> (parser: () -> OpaquePointer?, queries: String)? {
        switch language {
        case .c: (tree_sitter_c, packageQueries("TreeSitterC"))
        case .cpp: (tree_sitter_cpp, packageQueries("TreeSitterCPP"))
        case .objc: (tree_sitter_objc, packageQueries("TreeSitterObjc"))
        case .swift: (tree_sitter_swift, packageQueries("TreeSitterSwift"))
        case .java: (tree_sitter_java, packageQueries("TreeSitterJava"))
        case .kotlin: (tree_sitter_kotlin, packageQueries("TreeSitterKotlin"))
        case .python: (tree_sitter_python, "NapuGrammars/python/queries")
        case .go: (tree_sitter_go, packageQueries("TreeSitterGo"))
        case .javascript: (tree_sitter_javascript, "NapuGrammars/javascript/queries")
        case .typescript: (tree_sitter_typescript, packageQueries("TreeSitterTypeScript"))
        case .json: (tree_sitter_json, packageQueries("TreeSitterJSON"))
        case .xml: (tree_sitter_xml, packageQueries("TreeSitterXML", directory: "xml"))
        case .html: (tree_sitter_html, packageQueries("TreeSitterHTML"))
        case .css: (tree_sitter_css, "NapuGrammars/css/queries")
        case .bash: (tree_sitter_bash, packageQueries("TreeSitterBash"))
        case .markdown: (tree_sitter_markdown, packageQueries("TreeSitterMarkdown"))
        case .yaml: (tree_sitter_yaml, "NapuGrammars/yaml/queries")
        case .plain: nil
        }
    }

    private static func packageQueries(_ module: String, directory: String = "queries") -> String {
        "\(module)_\(module).bundle/Contents/Resources/\(directory)"
    }
}
