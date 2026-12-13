import Foundation
import Security

/// Command-line test modes run next to the real app: they must not touch its server or quit it.
enum RunMode {
    static let testFlags: Set<String> = ["--selftest", "--incremental-test", "--split-test", "--caret-test",
                                         "--demo", "--settings-test", "--hotkey-test", "--download-test"]
    static let isTest = CommandLine.arguments.contains { testFlags.contains($0) }
}

/// Runs a local llama.cpp server with the grammar model, loading it on demand
/// and unloading it after a few idle minutes so the memory is only used while writing.
@MainActor
final class LlamaServer: ObservableObject {
    enum State: Equatable {
        case stopped, loading, ready, failed(String)
    }

    @Published private(set) var state: State = .stopped
    private(set) var modelName = ""
    /// Random key for this launch; the server refuses requests without it.
    private(set) var apiKey = ""
    private var process: Process?
    private var port = 0
    private var loadTask: Task<URL, Error>?
    private var lastUse = Date()
    private var idleTimer: Timer?

    /// Minutes of no use before the model is unloaded (from Settings).
    var idleMinutesProvider: () -> Double = { 5 }
    var idleMinutes: Double { idleMinutesProvider() }
    /// Set by the app: while true the model is never unloaded.
    var isInUse: () -> Bool = { false }

    static let binaryCandidates = [
        "/opt/homebrew/bin/llama-server",
        "/usr/local/bin/llama-server",
    ]
    static var modelCandidates: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "\(home)/models/gemma-4-E4B-it-Q4_K_M.gguf",
            "\(home)/models/Qwen3.5-4B-Q4_K_M.gguf",
        ]
    }
    private static var appDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FloatingInput", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return dir
    }
    private static var pidFile: URL {
        appDir.appendingPathComponent(RunMode.isTest ? "llama-server-test.pid" : "llama-server.pid")
    }

    init() {
        Self.killLeftoverServer()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIdle() }
        }
    }

    func touch() { lastUse = Date() }

    /// Returns the server's base URL, starting it if needed.
    func ensureRunning() async throws -> URL {
        touch()
        if state == .ready, process?.isRunning == true {
            return URL(string: "http://127.0.0.1:\(port)")!
        }
        if let loadTask { return try await loadTask.value }
        let task = Task { try await self.start() }
        loadTask = task
        defer { loadTask = nil }
        do {
            return try await task.value
        } catch {
            // Unloading while it loads is not a failure.
            if error is CancellationError || task.isCancelled { state = .stopped }
            else { state = .failed(error.localizedDescription) }
            throw error
        }
    }

    func stop() {
        loadTask?.cancel()
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        try? FileManager.default.removeItem(at: Self.pidFile)
        if state != .stopped { state = .stopped }
    }

    private func checkIdle() {
        guard state == .ready, !isInUse() else { return }
        if Date().timeIntervalSince(lastUse) > idleMinutes * 60 { stop() }
    }

    private func start() async throws -> URL {
        let fm = FileManager.default
        guard let bin = Self.binaryCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            throw Failure("llama.cpp is not installed. Open Settings to finish setup.")
        }
        guard let model = Self.modelCandidates.first(where: { fm.fileExists(atPath: $0) }) else {
            throw Failure("The model is not downloaded yet. Open Settings to finish setup.")
        }
        modelName = (model as NSString).lastPathComponent
            .replacingOccurrences(of: "-Q4_K_M.gguf", with: "")
        state = .loading
        port = Self.freePort()
        apiKey = Self.randomKey()
        // The key goes in a private file, not on the command line where other processes could read it.
        let keyFile = Self.appDir.appendingPathComponent("server-key-\(UUID().uuidString)")
        guard fm.createFile(atPath: keyFile.path, contents: Data(apiKey.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw Failure("Could not write the server key file.")
        }
        defer { try? fm.removeItem(at: keyFile) }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = [
            "-m", model,
            "--host", "127.0.0.1", "--port", String(port),
            "-ngl", "99", "-c", "4096", "-np", "1",
            "--reasoning", "off", "--reasoning-budget", "0",
            "--no-webui", "--no-slots",
            "--api-key-file", keyFile.path,
            "--cors-origins", "http://localhost",
        ]
        let logDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/FloatingInput")
        try? fm.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("llama-server.log")
        fm.createFile(atPath: logURL.path, contents: nil)
        let log = try? FileHandle(forWritingTo: logURL)
        p.standardOutput = log ?? FileHandle.nullDevice
        p.standardError = log ?? FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            // A crash or kill outside the app: show the model as stopped so it reloads next time.
            Task { @MainActor in
                guard let self, self.process === proc else { return }
                self.process = nil
                try? FileManager.default.removeItem(at: Self.pidFile)
                if self.state != .stopped { self.state = .stopped }
            }
        }
        try p.run()
        process = p
        try? String(p.processIdentifier).write(to: Self.pidFile, atomically: true, encoding: .utf8)

        let base = URL(string: "http://127.0.0.1:\(port)")!
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            try Task.checkCancellation()
            guard p.isRunning else {
                throw Failure("The model server stopped while loading. See ~/Library/Logs/FloatingInput/llama-server.log")
            }
            var req = URLRequest(url: base.appendingPathComponent("health"))
            req.timeoutInterval = 1
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                // Make sure the port really belongs to our server, not something that grabbed it first.
                guard p.isRunning, Self.listeningPID(port: port) == p.processIdentifier else {
                    stop()
                    throw Failure("Another program is using the model's port. Try again.")
                }
                state = .ready
                touch()
                return base
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        stop()
        throw Failure("The model took too long to load.")
    }

    private static func randomKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            return UUID().uuidString + UUID().uuidString
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The process listening on a local TCP port (nil if none or unknown).
    private static func listeningPID(port: Int) -> Int32? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-a", "-iTCP@127.0.0.1:\(port)", "-sTCP:LISTEN", "-t"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let pids = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { Int32($0) }
        return pids.count == 1 ? pids[0] : nil
    }

    private static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        let port = Int(UInt16(bigEndian: addr.sin_port))
        return port > 0 ? port : 18765
    }

    /// If the app crashed last time, its server may still hold memory. Stop it.
    private static func killLeftoverServer() {
        guard let s = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        var buf = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0,
           String(cString: buf).hasSuffix("llama-server") {
            kill(pid, SIGTERM)
        }
        try? FileManager.default.removeItem(at: pidFile)
    }
}

struct Failure: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
