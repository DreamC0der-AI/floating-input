import Foundation

struct Fix: Identifiable, Equatable {
    let id = UUID()
    let original: String
    let corrected: String
    let why: String
}

/// One piece of the text: a sentence to check, or the spaces/line breaks between sentences.
struct Piece {
    let text: String
    let isSentence: Bool
    var key: String { text }
}

struct SegmentResult {
    let corrected: String
    let fixes: [Fix]
    /// False when the explanations were skipped (urgent copy) or cut off.
    var explained = true
}

/// Outcome of asking for the text to copy.
struct FinalText {
    let text: String
    /// Sentences that could not be checked in time (copied as typed).
    let unchecked: Int
    let error: String?
}

/// Watches what you type and checks it sentence by sentence after a short pause.
/// Sentences already checked are remembered, so editing one sentence re-checks only that one.
@MainActor
final class Tutor: ObservableObject {
    enum Phase: Equatable {
        case idle, loadingModel, correcting, explaining, done, error(String)
    }

    @Published var text = "" { didSet { if text != oldValue { textChanged() } } }
    /// The text the shown result belongs to (always the current text; kept for the view).
    @Published private(set) var checkedText = ""
    /// Corrected text: checked sentences corrected, unchecked ones as typed.
    @Published private(set) var corrected = ""
    @Published private(set) var fixes: [Fix] = []
    /// Sentences not checked yet.
    @Published private(set) var pendingCount = 0
    @Published private(set) var phase: Phase = .idle
    /// Word diff of typed vs corrected, built sentence by sentence (cheap on long text).
    @Published private(set) var diffPieces: [DiffPiece] = []
    /// Number of changed spots in the diff.
    @Published private(set) var changeCount = 0
    var hasChanges: Bool { changeCount > 0 }
    /// While copying: stop each sentence as soon as its corrected text arrives (skip explanations).
    private var urgent = false
    private var retried: Set<String> = []
    private var diffMemo: [String: [DiffPiece]] = [:]

    var correctedComplete: Bool { pendingCount == 0 && !inFlight }

    let server: LlamaServer
    private var task: Task<Void, Never>?
    @Published private(set) var inFlight = false
    /// How many sentences were sent to the model (for tests).
    private(set) var requestCount = 0
    var isChecking: Bool { inFlight }
    private var cache: [String: SegmentResult] = [:]
    /// Partial corrected text of the sentence being streamed right now.
    private var streaming: (key: String, corrected: String)?
    /// Pause after the last keystroke before checking.
    let debounce: UInt64 = 600_000_000

    static let instructions = """
    You are an English writing tutor for a non-native speaker writing short work messages \
    (Slack, email, tickets). Correct grammar, spelling, word choice and unnatural phrasing. \
    Do not rewrite sentences that are already correct. Do not change technical terms or names. \
    Keep the writer's meaning and tone. If the text is already correct, return it unchanged with an empty fixes list. \
    The text may be one sentence or list item from a longer message; do not add or remove list numbers or bullets. \
    For each fix, explain briefly why in one sentence so the writer learns. Only list real changes.
    """

    /// Written out as text because key order matters: the model fills the fields in this order,
    /// so "corrected" streams first and each fix reads original -> corrected -> why.
    static let schemaJSON = """
    {"type":"object","properties":{"corrected":{"type":"string"},"fixes":{"type":"array","items":\
    {"type":"object","properties":{"original":{"type":"string"},"corrected":{"type":"string"},"why":{"type":"string"}},\
    "required":["original","corrected","why"]}}},"required":["corrected","fixes"]}
    """

    init(server: LlamaServer) { self.server = server }

    var hasResultForCurrentText: Bool { pendingCount == 0 && checkedText == text }

    func clear() {
        task?.cancel(); task = nil
        inFlight = false
        text = ""
        recompute()
    }

    // MARK: Splitting

    static let abbreviations: Set<String> = ["mr", "mrs", "ms", "dr", "vs", "etc", "eg", "ie", "approx", "dept", "fig", "inc", "ltd", "jr", "sr"]

    /// End of a leading list marker plus its spaces ("1. ", "a) ", "- ", "• "), if there is one.
    static func listMarkerEnd(_ s: Substring) -> Substring.Index? {
        var i = s.startIndex
        if i < s.endIndex, "-*•–".contains(s[i]) {
            i = s.index(after: i)
        } else {
            let digits = s.prefix(while: { $0.isNumber })
            if (1...3).contains(digits.count) {
                i = digits.endIndex
            } else if i < s.endIndex, s[i].isLetter, s[i].isASCII {
                i = s.index(after: i)
            } else { return nil }
            guard i < s.endIndex, s[i] == "." || s[i] == ")" else { return nil }
            i = s.index(after: i)
        }
        guard i < s.endIndex, s[i] == " " || s[i] == "\t" else { return nil }
        while i < s.endIndex, s[i] == " " || s[i] == "\t" { i = s.index(after: i) }
        return i
    }

    /// Splits text into sentences and the whitespace between them (lines first, then sentences).
    static func split(_ text: String) -> [Piece] {
        var pieces: [Piece] = []
        func addGap(_ s: Substring) { if !s.isEmpty { pieces.append(Piece(text: String(s), isSentence: false)) } }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (li, line) in lines.enumerated() {
            var rest = Substring(line)
            while !rest.isEmpty {
                // leading spaces
                let lead = rest.prefix(while: { $0.isWhitespace })
                addGap(lead); rest = rest.dropFirst(lead.count)
                if rest.isEmpty { break }
                // a list marker ("1.", "a)", "-", "•") stays out of the sentence so the model cannot drop it
                if let markerEnd = Self.listMarkerEnd(rest) {
                    addGap(rest[rest.startIndex..<markerEnd]); rest = rest[markerEnd...]
                    continue
                }
                // a sentence ends at . ! ? (followed by space or end) — but not "1." list markers or decimals
                var end = rest.endIndex
                var i = rest.startIndex
                while i < rest.endIndex {
                    let ch = rest[i]
                    let next = rest.index(after: i)
                    if ".!?".contains(ch), next == rest.endIndex || rest[next].isWhitespace {
                        let before = rest[rest.startIndex..<i]
                                        // the word just before the dot, e.g. "e.g", "Mr", "etc"
                        let word = String(before.reversed().prefix(while: { !$0.isWhitespace }).reversed()).lowercased()
                        let isAbbrev = ch == "." && (word.contains(".") || Self.abbreviations.contains(word))
                        if !isAbbrev {
                            var e = next
                            while e < rest.endIndex, ".!?\"')".contains(rest[e]) { e = rest.index(after: e) }
                            end = e; break
                        }
                    }
                    i = next
                }
                let sentence = rest[rest.startIndex..<end]
                // keep trailing spaces out of the sentence
                let trimmed = sentence.reversed().drop(while: { $0.isWhitespace })
                let core = String(trimmed.reversed())
                pieces.append(Piece(text: core, isSentence: true))
                addGap(sentence.dropFirst(core.count))
                rest = rest[end...]
            }
            if li < lines.count - 1 { pieces.append(Piece(text: "\n", isSentence: false)) }
        }
        return pieces
    }

    /// Rebuilds the shown result from what is known for each sentence. Never blanks out known results.
    private func recompute() {
        let pieces = Self.split(text)
        var out = ""
        var allFixes: [Fix] = []
        var seen = Set<String>()
        var pending = 0
        var diff: [DiffPiece] = []
        var changes = 0
        func addSame(_ t: String) {
            if let last = diff.last, last.kind == .same { diff[diff.count - 1] = DiffPiece(text: last.text + t, kind: .same) }
            else { diff.append(DiffPiece(text: t, kind: .same)) }
        }
        for p in pieces {
            guard p.isSentence else { out += p.text; addSame(p.text); continue }
            if let r = cache[p.key] {
                out += r.corrected
                for f in r.fixes where seen.insert(f.original + "\u{0}" + f.corrected + "\u{0}" + f.why).inserted {
                    allFixes.append(f)
                }
                let memoKey = p.key + "\u{0}" + r.corrected
                let d = diffMemo[memoKey] ?? WordDiff.diff(p.key, r.corrected)
                if diffMemo.count > 1000 { diffMemo.removeAll() }
                diffMemo[memoKey] = d
                for piece in d {
                    let blank = piece.text.allSatisfy { $0.isWhitespace }
                    if piece.kind == .same || (blank && piece.kind == .added) { addSame(piece.text) }
                    else if blank { continue }
                    else {
                        if piece.kind == .removed || !(diff.last?.kind == .removed) { changes += 1 }
                        diff.append(piece)
                    }
                }
            } else {
                // Not checked yet (or still streaming): shown as typed until its correction is complete.
                out += p.text; addSame(p.text); pending += 1
            }
        }
        checkedText = text
        corrected = out
        fixes = allFixes
        diffPieces = diff
        changeCount = changes
        pendingCount = pending
        if pending == 0, !inFlight {
            if case .error = phase {} else { phase = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .idle : .done }
        }
    }

    private func textChanged() {
        task?.cancel(); inFlight = false; streaming = nil
        recompute()
        guard pendingCount > 0 else { return }
        if case .error = phase { phase = .idle }
        task = Task { [weak self, debounce] in
            try? await Task.sleep(nanoseconds: debounce)
            if Task.isCancelled { return }
            await self?.checkPending()
        }
    }

    /// Check unchecked sentences now, without waiting for the typing pause.
    func checkNow() {
        guard pendingCount > 0, !inFlight else { return }
        task?.cancel()
        task = Task { [weak self] in await self?.checkPending() }
    }

    /// The text to copy. Explanations are skipped so each sentence finishes as soon as its
    /// corrected text arrives. Whatever is corrected by the deadline is used; anything left is
    /// reported so the caller can say so instead of silently copying uncorrected text.
    func finalText(timeout: TimeInterval = 25) async -> FinalText {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return FinalText(text: text, unchecked: 0, error: nil) }
        urgent = true
        defer { urgent = false }
        checkNow()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if pendingCount == 0 { break }
            if case .error = phase { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        var err: String?
        if case .error(let m) = phase { err = m }
        return FinalText(text: corrected, unchecked: pendingCount, error: err)
    }

    private func checkPending() async {
        inFlight = true
        defer { if !Task.isCancelled { inFlight = false; streaming = nil; recompute() } }
        do {
            phase = server.state == .ready ? .correcting : .loadingModel
            let base = try await server.ensureRunning()
            while !Task.isCancelled {
                // Unchecked sentences first; then, when not in a hurry, retry once any whose explanations were cut off.
                let sentences = Self.split(text).filter { $0.isSentence }
                guard let next = sentences.first(where: { cache[$0.key] == nil })
                    ?? (urgent ? nil : sentences.first(where: { cache[$0.key]?.explained == false && !retried.contains($0.key) }))
                else { break }
                let isRetry = cache[next.key] != nil
                if isRetry { retried.insert(next.key) }
                phase = .correcting
                requestCount += 1
                let r = try await stream(next.key, base: base, maxTokens: isRetry ? 2048 : nil)
                if Task.isCancelled { return }
                if cache.count > 500 { cache.removeAll() }
                cache[next.key] = r
                streaming = nil
                recompute()
            }
        } catch is CancellationError {
        } catch let e as URLError where e.code == .cancelled {
        } catch {
            if !Task.isCancelled { phase = .error(error.localizedDescription) }
        }
    }

    private func stream(_ snapshot: String, base: URL, maxTokens cap: Int? = nil) async throws -> SegmentResult {
        // Cap the reply length so a runaway answer can never run on.
        let maxTokens = cap ?? min(2048, 600 + snapshot.count * 2)
        let body: [String: Any] = [
            "messages": [
                ["role": "system", "content": Self.instructions],
                ["role": "user", "content": "Text: " + snapshot],
            ],
            "temperature": 0,
            "max_tokens": maxTokens,
            "stream": true,
            "cache_prompt": true,
            "chat_template_kwargs": ["enable_thinking": false],
            "response_format": ["type": "json_schema",
                                "json_schema": ["name": "correction", "schema": "__SCHEMA__"]],
        ]
        var req = URLRequest(url: base.appendingPathComponent("v1/chat/completions"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
            .replacingOccurrences(of: "\"__SCHEMA__\"", with: Self.schemaJSON)
        req.httpBody = Data(json.utf8)
        req.timeoutInterval = 60
        req.setValue("Bearer \(server.apiKey)", forHTTPHeaderField: "Authorization")

        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure("The model server returned an error.")
        }
        var buffer = ""
        var correctedDone = false
        streaming = (snapshot, "")
        for try await line in bytes.lines {
            if Task.isCancelled { throw CancellationError() }
            server.touch()
            guard line.hasPrefix("data: ") else { continue }
            let payload = line.dropFirst(6)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choice = (obj["choices"] as? [[String: Any]])?.first,
                  let delta = choice["delta"] as? [String: Any],
                  let piece = delta["content"] as? String else { continue }
            buffer += piece
            if !correctedDone, let (value, closed) = PartialJSON.stringValue(for: "corrected", in: buffer) {
                streaming = (snapshot, value)
                recompute()
                if closed {
                    correctedDone = true; phase = .explaining
                    // Copying now: the corrected sentence is all we need.
                    if urgent {
                        let c = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        return SegmentResult(corrected: c.isEmpty ? snapshot : c, fixes: [], explained: false)
                    }
                }
            }
        }
        if Task.isCancelled { throw CancellationError() }
        guard let data = buffer.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // Explanations got cut off; keep the corrected text if we have it.
            if correctedDone, let s = streaming {
                let c = s.corrected.trimmingCharacters(in: .whitespacesAndNewlines)
                return SegmentResult(corrected: c.isEmpty ? snapshot : c, fixes: [], explained: false)
            }
            throw Failure("The model's answer was incomplete.")
        }
        let correctedText = ((obj["corrected"] as? String) ?? snapshot).trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = obj["fixes"] as? [[String: Any]] ?? []
        let fixes: [Fix] = raw.compactMap { f in
            guard let o = f["original"] as? String, let c = f["corrected"] as? String,
                  let w = f["why"] as? String else { return nil }
            let norm = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased() }
            if norm(o) == norm(c) { return nil } // drop "no change" pseudo-fixes
            return Fix(original: o, corrected: c, why: w)
        }
        return SegmentResult(corrected: correctedText.isEmpty ? snapshot : correctedText, fixes: fixes)
    }
}

/// Reads a string value out of JSON that is still being streamed.
enum PartialJSON {
    /// Returns the (possibly unfinished) string value of `key`, and whether its closing quote arrived.
    static func stringValue(for key: String, in s: String) -> (String, Bool)? {
        // Only the first top-level key counts (a "corrected" inside "fixes" is a different value).
        guard let keyRange = s.range(of: "\"\(key)\""),
              s[..<keyRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines) == "{" else { return nil }
        var i = keyRange.upperBound
        // skip whitespace and colon
        while i < s.endIndex, s[i] == " " || s[i] == ":" || s[i] == "\n" || s[i] == "\t" { i = s.index(after: i) }
        guard i < s.endIndex, s[i] == "\"" else { return nil }
        i = s.index(after: i)
        var out = ""
        while i < s.endIndex {
            let ch = s[i]
            if ch == "\"" { return (out, true) }
            if ch == "\\" {
                let n = s.index(after: i)
                guard n < s.endIndex else { return (out, false) }
                switch s[n] {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "r": out.append("\r")
                case "u":
                    let hexStart = s.index(after: n)
                    guard let hexEnd = s.index(hexStart, offsetBy: 4, limitedBy: s.endIndex),
                          let code = UInt32(s[hexStart..<hexEnd], radix: 16) else { return (out, false) }
                    if let sc = Unicode.Scalar(code) { out.unicodeScalars.append(sc) }
                    i = hexEnd
                    continue
                default: out.append(s[n])
                }
                i = s.index(after: n)
                continue
            }
            out.append(ch)
            i = s.index(after: i)
        }
        return (out, false)
    }
}
