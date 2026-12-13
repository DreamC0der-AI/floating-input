import AppKit
import CryptoKit
import SwiftUI

/// First-run setup: checks that llama.cpp and a model are installed, and downloads the model for you.
@MainActor
final class SetupModel: NSObject, ObservableObject, URLSessionDownloadDelegate {
    enum Download: Equatable {
        case idle
        case downloading(received: Int64, total: Int64)
        case verifying
        case failed(String)
    }

    /// The default model: Gemma 4 E4B, instruction tuned, 4-bit (Apache 2.0, about 5 GB).
    nonisolated static let modelFile = "gemma-4-E4B-it-Q4_K_M.gguf"
    nonisolated static var modelURL: URL {
        URL(string: env["FI_MODEL_URL"] ?? "https://huggingface.co/unsloth/gemma-4-E4B-it-GGUF/resolve/main/gemma-4-E4B-it-Q4_K_M.gguf")!
    }
    nonisolated static let modelPage = URL(string: "https://huggingface.co/unsloth/gemma-4-E4B-it-GGUF")!
    nonisolated static let modelSize: Int64 = 4_977_171_584
    nonisolated static var modelSHA256: String { env["FI_MODEL_SHA256"] ?? "85a896a047553e842f25297ee5b031d64ff30147d9c4af17b1e4b394cd1fab87" }
    nonisolated static var modelsDir: URL {
        if let d = env["FI_MODELS_DIR"] { return URL(fileURLWithPath: d) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("models")
    }
    /// Test hooks (FI_MODEL_URL, FI_MODEL_SHA256, FI_MODELS_DIR, FI_SETUP_PREVIEW); unused in normal runs.
    nonisolated private static var env: [String: String] { ProcessInfo.processInfo.environment }

    @Published private(set) var llamaFound = false
    @Published private(set) var modelFound = false
    @Published private(set) var brewFound = false
    @Published private(set) var download: Download = .idle

    var isComplete: Bool { llamaFound && modelFound }

    private var session: URLSession?
    private var task: URLSessionDownloadTask?

    override init() {
        super.init()
        refresh()
    }

    func refresh() {
        let fm = FileManager.default
        llamaFound = LlamaServer.binaryCandidates.contains { fm.isExecutableFile(atPath: $0) }
        modelFound = LlamaServer.modelCandidates.contains { fm.fileExists(atPath: $0) }
        brewFound = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].contains { fm.isExecutableFile(atPath: $0) }
        if Self.env["FI_SETUP_PREVIEW"] != nil {
            llamaFound = false
            modelFound = fm.fileExists(atPath: Self.modelsDir.appendingPathComponent(Self.modelFile).path)
        }
    }

    // MARK: Model download

    func startDownload() {
        guard task == nil else { return }
        download = .downloading(received: 0, total: Self.modelSize)
        let s = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        session = s
        let t = s.downloadTask(with: Self.modelURL)
        task = t
        t.resume()
    }

    func cancelDownload() {
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        download = .idle
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : Self.modelSize
        MainActor.assumeIsolated {
            guard task === downloadTask else { return }
            download = .downloading(received: totalBytesWritten, total: total)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // The temporary file is deleted when this returns, so move it somewhere safe first.
        let fm = FileManager.default
        let dir = Self.modelsDir
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let partial = dir.appendingPathComponent(Self.modelFile + ".download")
        try? fm.removeItem(at: partial)
        let moved = (try? fm.moveItem(at: location, to: partial)) != nil
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        MainActor.assumeIsolated {
            guard task === downloadTask else { try? fm.removeItem(at: partial); return }
            task = nil
            guard moved, status == 200 else {
                try? fm.removeItem(at: partial)
                download = .failed(status == 200 ? "Could not save the file." : "The download failed (HTTP \(status)).")
                return
            }
            download = .verifying
            Task.detached(priority: .userInitiated) {
                let ok = Self.sha256(of: partial) == Self.modelSHA256
                await MainActor.run {
                    let fm = FileManager.default
                    if ok {
                        let dest = dir.appendingPathComponent(Self.modelFile)
                        try? fm.removeItem(at: dest)
                        try? fm.moveItem(at: partial, to: dest)
                        self.download = .idle
                    } else {
                        try? fm.removeItem(at: partial)
                        self.download = .failed("The downloaded file was damaged. Please try again.")
                    }
                    self.refresh()
                }
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        MainActor.assumeIsolated {
            guard self.task === task else { return }
            self.task = nil
            if (error as NSError).code != NSURLErrorCancelled {
                download = .failed(error.localizedDescription)
            }
        }
    }

    nonisolated static func sha256(of url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try? h.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// The setup steps, shown in Settings until everything is installed.
struct SetupView: View {
    @ObservedObject var setup: SetupModel
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Floating Input checks your writing with a free AI model that runs on your Mac. Two things are needed once:")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            step(1, done: setup.llamaFound, title: "llama.cpp (runs the model)") {
                if setup.brewFound {
                    Text("Paste this into Terminal:").font(.callout)
                } else {
                    HStack(spacing: 4) {
                        Text("Install Homebrew first from").font(.callout)
                        Link("brew.sh", destination: URL(string: "https://brew.sh")!).font(.callout)
                        Text(", then paste this into Terminal:").font(.callout)
                    }
                }
                HStack(spacing: 8) {
                    Text("brew install llama.cpp")
                        .font(.system(.callout, design: .monospaced))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
                        .textSelection(.enabled)
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("brew install llama.cpp", forType: .string)
                        copied = true
                    }
                }
            }
            step(2, done: setup.modelFound, title: "The Gemma 4 E4B model (5 GB download, needs about 6 GB of memory while you write)") {
                switch setup.download {
                case .idle:
                    HStack(spacing: 10) {
                        Button("Download Model") { setup.startDownload() }
                            .buttonStyle(.borderedProminent)
                        Text("Saved to ~/models").font(.callout).foregroundStyle(.secondary)
                    }
                case .downloading(let received, let total):
                    HStack(spacing: 10) {
                        ProgressView(value: Double(received), total: Double(max(total, 1)))
                            .frame(maxWidth: 260)
                        Text("\(Self.gb(received)) of \(Self.gb(total))")
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        Button("Cancel") { setup.cancelDownload() }
                    }
                case .verifying:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking the download…").font(.callout).foregroundStyle(.secondary)
                    }
                case .failed(let msg):
                    Text(msg).font(.callout).foregroundStyle(.orange)
                    Button("Try Again") { setup.startDownload() }
                }
                Text(LocalizedStringKey(Self.manualHint))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Check Again") { setup.refresh() }
            }
        }
    }

    @ViewBuilder
    private func step<C: View>(_ n: Int, done: Bool, title: String, @ViewBuilder content: () -> C) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(n).circle")
                .font(.title3)
                .foregroundStyle(done ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true)
                if done {
                    Text("Installed").font(.callout).foregroundStyle(.secondary)
                } else {
                    content()
                }
            }
        }
    }

    static let manualHint: String = "Or download it yourself from [Hugging Face](" + SetupModel.modelPage.absoluteString
        + ") and put " + SetupModel.modelFile + " in ~/models."

    static func gb(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }
}
