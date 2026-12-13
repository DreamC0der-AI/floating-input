import AppKit

MainActor.assumeIsolated {
    // `FloatingInput --selftest file.txt` runs the real correction code on each line and prints the results.
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--selftest" {
        let lines = (try? String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8))?
            .split(separator: "\n").map(String.init).filter { !$0.isEmpty } ?? []
        Task { @MainActor in
            let server = LlamaServer()
            let tutor = Tutor(server: server)
            for line in lines {
                let t0 = Date()
                tutor.text = line
                tutor.checkNow()
                try? await Task.sleep(nanoseconds: 30_000_000)
                var tCorr: Double?
                while true {
                    if tCorr == nil, tutor.pendingCount == 0 { tCorr = Date().timeIntervalSince(t0) }
                    if tutor.correctedComplete { break }
                    if case .error(let m) = tutor.phase { print("ERROR", m); break }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                let total = Date().timeIntervalSince(t0)
                print("IN : \(line)")
                print("OUT: \(tutor.corrected)   [corrected \(String(format: "%.2f", tCorr ?? -1))s, all \(String(format: "%.2f", total))s]")
                let diff = WordDiff.diff(line, tutor.corrected).map { p -> String in
                    switch p.kind { case .same: return p.text; case .removed: return "[-\(p.text)-]"; case .added: return "{+\(p.text)+}" }
                }.joined()
                print("DIF: \(diff)")
                for f in tutor.fixes { print("   - \"\(f.original)\" -> \"\(f.corrected)\": \(f.why)") }
                print("")
            }
            server.stop()
            exit(0)
        }
        RunLoop.main.run()
    }
    // `FloatingInput --incremental-test` types text in steps and reports how many sentences each step re-checked.
    if CommandLine.arguments.contains("--incremental-test") {
        Task { @MainActor in
            let server = LlamaServer()
            let tutor = Tutor(server: server)
            let steps = [
                "I have send the report yesterday. Me and Tom was working on it.",
                "I have send the report yesterday. Me and Tom was working on it.\n1. Add an application register.",
                "I have send the report yesterday. Me and Tom was working on it.\n1. Add an application register. 2. We needs more test",
                "I have send the report yesterday. Me and Tom were working on it.\n1. Add an application register. 2. We needs more test",
            ]
            for step in steps {
                let before = tutor.requestCount
                let t0 = Date()
                tutor.text = step
                try? await Task.sleep(nanoseconds: 700_000_000) // the typing pause
                while !tutor.correctedComplete { try? await Task.sleep(nanoseconds: 20_000_000) }
                print("sent \(tutor.requestCount - before) sentence(s), \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
                print("  OUT: \(tutor.corrected.replacingOccurrences(of: "\n", with: " / "))")
                print("  fixes: \(tutor.fixes.map { "\($0.original)->\($0.corrected)" })")
            }
            // Return pressed right after typing: copy without waiting for explanations.
            tutor.text = "She don't like apples. They goes to school every days. I has two cat."
            let t0 = Date()
            let final = await tutor.finalText()
            print("copy now: \(String(format: "%.1f", Date().timeIntervalSince(t0)))s unchecked=\(final.unchecked) error=\(final.error ?? "-")")
            print("  OUT: \(final.text)")
            server.stop(); exit(0)
        }
        RunLoop.main.run()
    }
    // `FloatingInput --download-test` runs the model download (point it at a small file with FI_MODEL_URL etc.).
    if CommandLine.arguments.contains("--download-test") {
        let setup = SetupModel()
        setup.startDownload()
        Task { @MainActor in
            var last = ""
            while true {
                let now = "\(setup.download)"
                if now != last { print(now); last = now }
                if setup.download == .idle || { if case .failed = setup.download { return true }; return false }() { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            setup.refresh()
            print("model file present:", FileManager.default.fileExists(atPath: SetupModel.modelsDir.appendingPathComponent(SetupModel.modelFile).path))
            exit(0)
        }
        RunLoop.main.run()
    }
    // `FloatingInput --split-test "text"` shows how text is split into sentences.
    if let i = CommandLine.arguments.firstIndex(of: "--split-test"), i + 1 < CommandLine.arguments.count {
        for p in Tutor.split(CommandLine.arguments[i + 1]) { print(p.isSentence ? "S" : "_", "[\(p.text.replacingOccurrences(of: "\n", with: "\\n"))]") }
        exit(0)
    }
    // `FloatingInput --caret-test` prints where the text cursor of the front app is (no window shown).
    if CommandLine.arguments.contains("--caret-test") {
        let front = NSWorkspace.shared.frontmostApplication
        print("trusted:", CaretLocator.isTrusted, "front:", front?.localizedName ?? "-")
        if let (r, kind) = CaretLocator.locate(in: front) { print("found \(kind):", r) } else { print("not found") }
        print("screen:", NSScreen.screens.map { $0.frame })
        exit(0)
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
