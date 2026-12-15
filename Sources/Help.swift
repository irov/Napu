import AppKit

/// Renders the bundled command reference with the Markdown preview.
@MainActor
final class HelpWindowController: NSWindowController, NSWindowDelegate {
    private let preview = MarkdownPreview()

    init?(reference: URL? = Bundle.main.url(forResource: "NapuHelp", withExtension: "md")) {
        guard let reference, let text = try? String(contentsOf: reference, encoding: .utf8) else { return nil }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.identifier = NSUserInterfaceItemIdentifier("helpWindow")
        window.title = "Napu Help"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 420, height: 300)
        window.setFrameAutosaveName("N Help")
        window.contentView = preview.webView
        window.delegate = self
        preview.openFile = { _, _ in NSSound.beep() }
        preview.reload = { [weak preview] in preview?.show(revision: 0, directory: nil, text: { text }, immediately: true) }
        preview.show(revision: 0, directory: nil, text: { text }, immediately: true)
        if !window.setFrameUsingName("N Help") { window.center() }
    }

    required init?(coder: NSCoder) { nil }
}

/// Help ▸ Report a Problem: what to send. A copy of Napu from outside the App Store sends its crash reports to Apple
/// only, so the person attaches them; this finds them and copies the details of the Mac and the Napu version.
@MainActor
enum ProblemReport {
    static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
    }

    static var details: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(1, size))
        let modelName = sysctlbyname("hw.model", &model, &size, nil, 0) == 0
            ? String(decoding: model.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : "unknown"
        return """
        Napu \(version)
        macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        Mac \(modelName), \(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) GB memory
        """
    }

    /// Napu's crash reports from the last 30 days, newest first.
    static func crashReports(in folder: URL = FileManager.default.homeDirectoryForCurrentUser
                                .appendingPathComponent("Library/Logs/DiagnosticReports"), now: Date = Date()) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        let recent = files.compactMap { url -> (URL, Date)? in
            let name = url.lastPathComponent
            guard name.hasPrefix("Napu"), ["ips", "crash", "diag", "hang"].contains(url.pathExtension),
                  let date = try? url.resourceValues(forKeys: Set(keys)).contentModificationDate,
                  now.timeIntervalSince(date) < 30 * 86_400 else { return nil }
            return (url, date)
        }
        return recent.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// Where reports go, when the build names one: `NapuSupportURL` in Info.plist, a mailto: or https: link.
    static var supportURL: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "NapuSupportURL") as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
    }

    static func present() {
        let reports = crashReports()
        let alert = NSAlert()
        alert.messageText = "Report a Problem"
        var text = "Describe what you did and what happened. “Copy Details” copies the Napu version and the details of "
            + "this Mac to paste into the report."
        text += reports.isEmpty ? " Napu found no crash reports from the last 30 days."
            : " Attach the \(reports.count == 1 ? "crash report" : "\(reports.count) crash reports") that “Show Crash Reports” selects in Finder."
        alert.informativeText = text
        alert.addButton(withTitle: "Copy Details")
        if !reports.isEmpty { alert.addButton(withTitle: "Show Crash Reports") }
        if let supportURL { alert.addButton(withTitle: supportURL.scheme == "mailto" ? "Write Email" : "Open Support Page") }
        alert.addButton(withTitle: "Close")
        var buttons = ["copy"] + (reports.isEmpty ? [] : ["show"]) + (supportURL == nil ? [] : ["support"])
        buttons.append("close")
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        switch buttons.indices.contains(index) ? buttons[index] : "close" {
        case "copy":
            let names = reports.map(\.lastPathComponent)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(details + (names.isEmpty ? "" : "\nCrash reports: " + names.joined(separator: ", ")),
                                           forType: .string)
        case "show":
            NSWorkspace.shared.activateFileViewerSelecting(reports)
        case "support":
            if let supportURL { NSWorkspace.shared.open(supportURL) }
        default:
            break
        }
    }
}
