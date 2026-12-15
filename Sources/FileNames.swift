import Foundation

enum FileNameError: LocalizedError {
    case invalidName, busy

    var errorDescription: String? {
        switch self {
        case .invalidName: "Enter a filename without a path or control characters."
        case .busy: "This tab is already handling a file operation."
        }
    }
}

enum FileNames {
    static func validate(_ name: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name != ".", name != "..", !containsInvalidCharacters(name) else { throw FileNameError.invalidName }
    }

    static func suggestedExtensions(for text: String) -> [String] {
        let sample = String(decoding: text.utf8.prefix(8192), as: UTF8.self)
        let trimmed = sample.trimmingCharacters(in: .whitespacesAndNewlines)
        let shebang = Language.detect(fileName: nil, text: sample)
        if shebang != .plain { return [shebang.preferredExtension] }
        guard !trimmed.isEmpty else { return [] }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("<plist") || (lower.hasPrefix("<?xml") && (lower.contains("<plist") || lower.contains("<!doctype plist"))) { return ["plist"] }
        if lower.hasPrefix("<!doctype html") || lower.hasPrefix("<html") { return ["html"] }
        if lower.hasPrefix("<?xml") || matches(#"\A<[A-Za-z_][\w:.-]*(?:\s[^<>]*|/?)>"#, in: trimmed) { return ["xml"] }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) != nil || matches(#"\A\{\s*"[^"\n]+"\s*:"#, in: trimmed) {
                return ["json"]
            }
        }

        if matches(#"(?m)^\s*(?:@interface\b|@implementation\b|#import\b)"#, in: sample) { return ["m"] }
        if matches(#"\bstd::|\bnamespace\s+\w+\s*\{|\btemplate\s*<|#include\s*<(?:iostream|vector|string)>"#, in: sample) { return ["cpp"] }
        if matches(#"(?m)^\s*(?:import\s+java\.|public\s+(?:final\s+)?class\s+)|\bpublic\s+static\s+void\s+main\b"#, in: sample) { return ["java"] }
        if matches(#"(?m)^\s*package\s+[A-Za-z_]\w*\s*$"#, in: sample), matches(#"\bfunc\s+"#, in: sample) { return ["go"] }
        if matches(#"(?m)^\s*(?:async\s+)?def\s+\w+\s*\([^\n]*\)\s*(?:->[^:\n]+)?\s*:"#, in: sample) { return ["py"] }
        if matches(#"(?m)^\s*(?:(?:private|public|internal|suspend)\s+)*fun\s+\w+\s*\("#, in: sample) { return ["kt"] }
        if matches(#"(?m)^\s*import\s+(?:SwiftUI|AppKit|UIKit)\b|\bfunc\s+\w+\s*\([^\n]*\)\s*->"#, in: sample) { return ["swift"] }
        if matches(#"(?m)^\s*(?:export\s+)?(?:interface\s+\w+\s*\{|type\s+\w+\s*=)"#, in: sample) { return ["ts"] }
        if matches(#"\bfunction\s+\w+\s*\(|\b(?:const|let)\s+\w+\s*=\s*(?:\([^)]*\)|\w+)\s*=>"#, in: sample) { return ["js", "ts"] }
        if matches(#"(?m)^\s*#include\s*[<"]|^\s*(?:(?:static|inline|extern|const|unsigned|signed)\s+)*(?:void|int|char|long|short|float|double|bool|size_t)\s+[*&\s]*[A-Za-z_]\w*\s*\([^\n)]*\)\s*[\{;]"#, in: sample) { return ["c", "cpp"] }
        if matches(#"(?m)^\s*func\s+\w+\s*\("#, in: sample) { return ["swift", "go"] }
        return []
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func containsInvalidCharacters(_ name: String) -> Bool {
        name.contains("/") || name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f }
    }
}
