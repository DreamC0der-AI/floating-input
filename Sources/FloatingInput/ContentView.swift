import SwiftUI
import AppKit

struct ContentView: View {
    @ObservedObject var tutor: Tutor
    @ObservedObject var server: LlamaServer
    @ObservedObject var ui: PanelUIState
    @ObservedObject var theme: Theme
    var onHeightChange: (CGFloat) -> Void = { _ in }

    static let width: CGFloat = 620
    static let maxFixesHeight: CGFloat = 300

    private var hasResults: Bool {
        guard hasText else { return false }
        if case .error = tutor.phase { return true }
        if ui.notice != nil { return true }
        return tutor.hasChanges || !tutor.fixes.isEmpty
    }

    private var hasText: Bool { !tutor.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        // The typing area never moves: when the box sits above your cursor it grows upward,
        // so the corrections go above the typing area; otherwise they go below it.
        // The two areas run edge to edge as flat bands of different color.
        let shape = RoundedRectangle(cornerRadius: theme.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            if ui.inputAtBottom {
                if hasResults { correctionsBox }
                editorBox
            } else {
                editorBox
                if hasResults { correctionsBox }
            }
            footer.padding(.horizontal, 14).padding(.vertical, 7)
        }
        .frame(width: Self.width, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { g in
            Color.clear
                .onAppear { onHeightChange(g.size.height) }
                .onChange(of: g.size.height) { _, h in onHeightChange(h) }
        })
        .background(ThemedBackground(theme: theme, drawBorder: false))
        .clipShape(shape)
        .overlay(shape.strokeBorder(theme.border ? theme.borderColor : .clear, lineWidth: 1))
        // Pin to the fixed edge while the window catches up with a new height (no one-frame jump).
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: ui.inputAtBottom ? .bottom : .top)
        .onChange(of: tutor.text) { _, _ in if ui.notice != nil { ui.notice = nil } }
    }

    /// Typing area and corrections area each get their own background color (set in Settings).
    private var editorBox: some View {
        editor
            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 8)
            .background(theme.inputColor)
    }

    private var correctionsBox: some View {
        resultArea
            .padding(.horizontal, 15).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.correctionColor)
    }

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            // Invisible copy of the text sets the editor's height, so it grows line by line.
            Text(tutor.text.isEmpty ? " " : tutor.text + (tutor.text.hasSuffix("\n") ? " " : ""))
                .font(.system(size: theme.fontSize))
                .padding(.horizontal, 5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(8)
                .hidden()
            if tutor.text.isEmpty {
                Text("Type in English…")
                    .font(.system(size: theme.fontSize))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 5).padding(.top, 1)
                    .allowsHitTesting(false)
            }
            TextEditor(text: $tutor.text)
                .font(.system(size: theme.fontSize))
                .scrollContentBackground(.hidden)
                .scrollIndicators(.never)
                .background(Color.clear)
        }
    }

    @ViewBuilder private var resultArea: some View {
        // Results stay on screen while you type; only the sentences you change are re-checked.
        VStack(alignment: .leading, spacing: 10) {
            if case .error(let msg) = tutor.phase {
                Label(msg, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5)).foregroundStyle(.orange).lineLimit(2)
            }
            if let notice = ui.notice {
                Label(notice, systemImage: "exclamationmark.circle.fill")
                    .font(.system(size: 12.5)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if tutor.hasChanges {
                Text(diffText(tutor.diffPieces))
                    .font(.system(size: theme.fontSize - 1))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !tutor.fixes.isEmpty {
                let rows = VStack(alignment: .leading, spacing: 8) {
                    ForEach(tutor.fixes) { fix in FixRow(fix: fix) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .vertical) {
                    rows.fixedSize(horizontal: false, vertical: true)
                    ScrollView { rows }.frame(height: Self.maxFixesHeight)
                }
            }
        }
    }

    /// A small status at the right of the bottom bar, so it never changes the box's size.
    @ViewBuilder private var footerStatus: some View {
        let changes = max(tutor.fixes.count, tutor.changeCount)
        HStack(spacing: 5) {
            if ui.copying {
                ProgressView().controlSize(.mini); Text("Copying…")
            } else if server.state == .loading || tutor.phase == .loadingModel {
                ProgressView().controlSize(.mini); Text("Loading model…")
            } else if !hasText {
                if server.state == .ready { Text(server.modelName) }
            } else if case .error = tutor.phase {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange); Text("Error")
            } else if tutor.pendingCount > 0 {
                if tutor.isChecking { ProgressView().controlSize(.mini); Text("Checking…") }
                else { Text("Typing…") }
            } else if changes > 0 {
                Image(systemName: "lightbulb.fill").foregroundStyle(.yellow)
                Text(changes == 1 ? "1 change" : "\(changes) changes")
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green); Text("Looks good")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .frame(height: 14)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Hint(key: "↩", label: ui.willPaste ? "Paste corrected" : "Copy corrected")
            Hint(key: "⌥↩", label: ui.willPaste ? "Paste as typed" : "Copy as typed")
            Hint(key: "⇧↩", label: "New line")
            Hint(key: "esc", label: "Close")
            Spacer()
            footerStatus
            PinHandle(pinned: $ui.pinned, window: { ui.window })
                .help(ui.pinned ? "Click to unpin. Drag to move the box." : "Click to pin (keep the box open). Drag to move the box.")
        }
    }

    /// True when the correction differs from the input in more than whitespace.
    static func changed(_ a: String, _ b: String) -> Bool {
        let squash = { (s: String) in s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        return squash(a) != squash(b)
    }

    func diffText(_ pieces: [DiffPiece]) -> AttributedString {
        var out = AttributedString()
        for (idx, p) in pieces.enumerated() {
            var s = AttributedString(p.text)
            switch p.kind {
            case .same: break
            case .removed:
                s.foregroundColor = .red.opacity(0.85)
                s.strikethroughStyle = .single
                if idx + 1 < pieces.count, pieces[idx + 1].kind == .added { s += AttributedString(" ") }
            case .added:
                s.foregroundColor = .green
                s.font = .system(size: theme.fontSize - 1, weight: .semibold)
            }
            out += s
        }
        return out
    }
}

struct FixRow: View {
    let fix: Fix
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(fix.original).strikethrough().foregroundStyle(.red.opacity(0.85))
                Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(.secondary)
                Text(fix.corrected).fontWeight(.semibold).foregroundStyle(.green)
            }
            .font(.system(size: 13.5))
            Text(fix.why)
                .font(.system(size: 13))
                .foregroundStyle(.primary.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        .textSelection(.enabled)
    }
}

struct Hint: View {
    let key: String
    let label: String
    var body: some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08)))
            Text(label).font(.system(size: 11))
        }
        .foregroundStyle(.secondary)
    }
}

struct VisualEffect: NSViewRepresentable {
    var blending: NSVisualEffectView.BlendingMode = .behindWindow
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = blending
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.appearance = NSAppearance(named: context.environment.colorScheme == .dark ? .darkAqua : .aqua)
    }
}

/// The pin: click to pin or unpin, drag to move the box.
struct PinHandle: View {
    @Binding var pinned: Bool
    let window: () -> NSWindow?
    @State private var start: (mouse: NSPoint, origin: NSPoint)?

    var body: some View {
        Image(systemName: pinned ? "pin.fill" : "pin")
            .font(.system(size: 12, weight: .medium))
            .rotationEffect(.degrees(pinned ? 0 : 45))
            .foregroundStyle(pinned ? Color.accentColor : Color.secondary)
            .frame(width: 22, height: 18)
            .contentShape(Rectangle())
            .onTapGesture { pinned.toggle() }
            .gesture(DragGesture(minimumDistance: 3)
                .onChanged { _ in
                    guard let w = window() else { return }
                    let mouse = NSEvent.mouseLocation
                    if start == nil { start = (mouse, w.frame.origin) }
                    if let s = start {
                        w.setFrameOrigin(NSPoint(x: s.origin.x + mouse.x - s.mouse.x,
                                                 y: s.origin.y + mouse.y - s.mouse.y))
                    }
                }
                .onEnded { _ in start = nil })
            .onHover { inside in
                // set() rather than push/pop: a pop can be missed when the box closes under the mouse.
                if inside { NSCursor.openHand.set() } else { NSCursor.arrow.set() }
            }
    }
}

final class PanelUIState: ObservableObject {
    weak var window: NSWindow?
    @Published var copying = false
    /// Return pastes into the previous app (auto-paste on and allowed), rather than only copying.
    @Published var willPaste = false
    /// Shown when Return couldn't finish checking (nothing was copied).
    @Published var notice: String?
    /// True when the box sits above the text cursor: corrections go above the typing area.
    @Published var inputAtBottom = false
    /// Pinned: the box stays open when you click elsewhere or copy. Esc still closes it.
    @Published var pinned = UserDefaults.standard.bool(forKey: "pinned") {
        didSet { UserDefaults.standard.set(pinned, forKey: "pinned") }
    }
}
