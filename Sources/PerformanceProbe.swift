#if N_PERFORMANCE_PROBE
import AppKit
import QuartzCore
import OSLog

@MainActor
struct PerformanceProbe {
    let window: NSWindow
    let manager: DocumentManager
    let preferences: PreferencesStore
    let configuration: [String: String]
    private let signposter = OSSignposter(subsystem: "local.wonderland.N", category: "PerformanceProbe")

    static func launch(environment: [String: String], window: NSWindow?, manager: DocumentManager, preferences: PreferencesStore) {
        guard environment["N_PROBE_MODE"] != nil, let window else { return }
        let probe = PerformanceProbe(window: window, manager: manager, preferences: preferences, configuration: environment)
        Task {
            do {
                try await probe.run()
                RunLoop.main.perform { NSApp.terminate(nil) }
            } catch {
                probe.emit("ERROR \(error.localizedDescription)")
                exit(1)
            }
        }
    }

    private func run() async throws {
        draw()
        emit("READY")
        try await waitFor { !manager.restoring && manager.tabs.active != nil }
        switch configuration["N_PROBE_MODE"] {
        case "recovery-seed": try await seedRecovery()
        case "recovery-verify": try verifyRecovery()
        default: try await measure()
        }
    }

    private func measure() async throws {
        guard let fixturePath = configuration["N_PROBE_FIXTURES"] else { throw ProbeError.failure("Fixture path is required") }
        let directory = URL(fileURLWithPath: fixturePath, isDirectory: true)
        manager.confirmsSlowFile = { [self] name, cost in
            emit(String(format: "ASKED %@ typing_ms=%.0f jump_ms=%.0f", name, cost.typingDelay / .milliseconds(1), cost.jumpDelay / .milliseconds(1)))
            return true
        }
        for name in ["1MB.swift", "long-line.txt", "10MB.swift", "20MB.swift", "100MB.swift"] {
            let url = directory.appendingPathComponent(name)
            let interval = signposter.beginInterval("Open to AppKit display")
            let start = DispatchTime.now()
            let pulse = MainPulse()
            pulse.start()
            manager.open([url])
            try await waitFor { manager.loading == 0 && manager.tabs.active?.url?.lastPathComponent == name }
            guard let document = manager.tabs.active, let editor = document.editor else { throw ProbeError.failure("Missing editor") }
            draw()
            pulse.end()
            let openTime = since(start)
            signposter.endInterval("Open to AppKit display", interval)
            let kind = document.simplified ? "large-file-mode" : "standard"
            emit(String(format: "OPEN %@ %.2f %@ heartbeat_gap_ms=%.2f", name, openTime, kind, pulse.longestGap))
            if name == "long-line.txt", !document.wrapsLines { throw ProbeError.failure("Expected long lines to wrap") }
            if ["1MB.swift", "10MB.swift", "100MB.swift", "long-line.txt"].contains(name) {
                let latency = try await measureKeys(editor, line: document.wrapsLines ? 1 : 4)
                emit(String(format: "INPUT %@ %.2f", name, latency))
            }
            if document.simplified {
                let jump = DispatchTime.now()
                editor.go(toLine: editor.lineIndex.starts.count)
                draw()
                emit(String(format: "JUMP_TO_END %@ %.2f", name, since(jump)))
                let visible = editor.visibleRange()
                guard editor.selection.location >= visible.location, editor.selection.location <= NSMaxRange(visible),
                      editor.scrollView.contentView.bounds.maxY > editor.scrollView.contentView.bounds.height else {
                    throw ProbeError.failure("Jump to the last line did not reveal it")
                }
                editor.go(toLine: 1)
                draw()
                let newlines = try Data(contentsOf: url).reduce(0) { $1 == 10 ? $0 + 1 : $0 }
                guard editor.isEditable, editor.lineIndex.starts.count == newlines + 1 else {
                    throw ProbeError.failure("Expected the whole file in editable large-file mode")
                }
            }
        }
        for _ in 0..<15 { manager.new() }
        guard manager.tabs.documents.count == 20 else { throw ProbeError.failure("Expected 20 tabs") }
        var switches: [Double] = []
        for _ in 0..<40 {
            let start = DispatchTime.now()
            manager.step(1)
            draw()
            switches.append(since(start))
            await Task.yield()
        }
        emit(String(format: "TABS %.2f", percentile(switches)))
        if let path = configuration["N_PROBE_SCREENSHOT"] { try await screenshots(directory: directory, path: path) }
    }

    private func measureKeys(_ editor: EditorAdapter, line: Int) async throws -> Double {
        var times: [Double] = []
        let beginLength = editor.length
        editor.go(toLine: line)
        window.makeFirstResponder(editor.textView)
        for _ in 0..<100 {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7) else {
                throw ProbeError.failure("Could not generate a keyboard event")
            }
            let start = DispatchTime.now()
            editor.textView.keyDown(with: event)
            draw()
            times.append(since(start))
            try await Task.sleep(for: .milliseconds(8))
        }
        guard editor.length == beginLength + 100 else { throw ProbeError.failure("Keyboard events did not reach the editor") }
        return percentile(times)
    }

    private func seedRecovery() async throws {
        guard let path = configuration["N_PROBE_RECOVERY_FILE"], let sessionPath = configuration["N_SESSION_DIRECTORY"] else {
            throw ProbeError.failure("Recovery paths are required")
        }
        manager.open([URL(fileURLWithPath: path)])
        try await waitFor { manager.loading == 0 && manager.tabs.active?.url != nil }
        guard let editor = manager.tabs.active?.editor else { throw ProbeError.failure("Missing named document") }
        editor.replace(NSRange(location: 0, length: editor.length), with: "named local edit", name: "Recovery check")
        manager.new()
        guard let temporary = manager.tabs.active?.editor else { throw ProbeError.failure("Missing temporary document") }
        temporary.replace(.init(), with: "first\nemoji 👩🏽‍💻 cafe\u{301}\nlast", name: "Recovery check")
        temporary.go(toLine: 2)
        let store = SessionStore(directory: URL(fileURLWithPath: sessionPath))
        let deadline = DispatchTime.now() + .seconds(4)
        while DispatchTime.now() < deadline {
            if let session = try? await store.read(), session.entries.count == 2,
               session.entries[0].text == "named local edit", session.entries[1].tab.position.location == 6 {
                emit("RECOVERY_CHECKPOINT")
                try await Task.sleep(for: .seconds(25))
                throw ProbeError.failure("Expected the separate recovery test to stop the process")
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw ProbeError.failure("Recovery snapshot did not commit")
    }

    private func verifyRecovery() throws {
        let documents = manager.tabs.documents
        guard documents.count == 2, documents[0].text == "named local edit", documents[0].dirty,
              documents[1].text == "first\nemoji 👩🏽‍💻 cafe\u{301}\nlast", documents[1].dirty,
              manager.tabs.activeID == documents[1].id, documents[1].editor?.selection.location == 6 else {
            throw ProbeError.failure("Restored content, selection or tab order did not match")
        }
        emit("RECOVERY_VERIFIED")
    }

    private func screenshots(directory: URL, path: String) async throws {
        manager.open([directory.appendingPathComponent("preview.swift")])
        try await waitFor { manager.loading == 0 && manager.tabs.active?.url?.lastPathComponent == "preview.swift" }
        try await Task.sleep(for: .milliseconds(350))
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(210))
            draw()
            guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + "-" + name + ".png"))
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let end = DispatchTime.now() + .seconds(12)
        while !condition() {
            guard DispatchTime.now() < end else { throw ProbeError.failure("Timed out waiting for the editor") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func draw() {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    private func since(_ start: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000 }
    private func percentile(_ values: [Double]) -> Double { values.sorted()[Int(ceil(Double(values.count) * 0.95)) - 1] }
    private func emit(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

    enum ProbeError: LocalizedError {
        case failure(String)
        var errorDescription: String? { if case .failure(let message) = self { message } else { nil } }
    }
}

@MainActor
private final class MainPulse: NSObject {
    private var timer: Timer?
    private var last = DispatchTime.now()
    private(set) var longestGap = 0.0
    func start() {
        last = DispatchTime.now()
        timer = Timer.scheduledTimer(timeInterval: 0.01, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
    }
    func end() {
        tick()
        timer?.invalidate()
        timer = nil
    }
    @objc private func tick() {
        let now = DispatchTime.now()
        longestGap = max(longestGap, Double(now.uptimeNanoseconds - last.uptimeNanoseconds) / 1_000_000)
        last = now
    }
}
#endif
