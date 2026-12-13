import AppKit
import SwiftUI

/// Look of the writing box. Every change is saved and applied at once.
@MainActor
final class Theme: ObservableObject {
    enum Appearance: String, CaseIterable, Identifiable {
        case system = "Match macOS", light = "Light", dark = "Dark"
        var id: String { rawValue }
    }

    @Published var appearance: Appearance { didSet { save() } }
    /// Background blur behind the box (frosted glass) vs a flat color.
    @Published var blur: Bool { didSet { save() } }
    @Published var tint: Color { didSet { save() } }
    /// 0.3 … 1.0, how solid the box background is.
    @Published var opacity: Double { didSet { save() } }
    @Published var border: Bool { didSet { save() } }
    @Published var borderColor: Color { didSet { save() } }
    @Published var cornerRadius: Double { didSet { save() } }
    @Published var fontSize: Double { didSet { save() } }
    @Published var inputColor: Color { didSet { save() } }
    @Published var correctionColor: Color { didSet { save() } }

    static let defaultTint = Color(.sRGB, red: 0.5, green: 0.5, blue: 0.5, opacity: 0)
    static let defaultInput = Color(.sRGB, red: 0.5, green: 0.5, blue: 0.5, opacity: 0.12)
    static let defaultCorrection = Color(.sRGB, red: 0.35, green: 0.6, blue: 1.0, opacity: 0.14)
    static let defaultBorder = Color(.sRGB, red: 0.5, green: 0.5, blue: 0.5, opacity: 0.35)

    private var loading = true
    private let d = UserDefaults.standard

    init() {
        appearance = Appearance(rawValue: d.string(forKey: "theme.appearance") ?? "") ?? .system
        blur = d.object(forKey: "theme.blur") as? Bool ?? true
        tint = Self.color(d.string(forKey: "theme.tint")) ?? Self.defaultTint
        opacity = d.object(forKey: "theme.opacity") as? Double ?? 1.0
        border = d.object(forKey: "theme.border") as? Bool ?? true
        borderColor = Self.color(d.string(forKey: "theme.borderColor")) ?? Self.defaultBorder
        cornerRadius = d.object(forKey: "theme.cornerRadius") as? Double ?? 10
        fontSize = d.object(forKey: "theme.fontSize") as? Double ?? 17
        inputColor = Self.color(d.string(forKey: "theme.inputColor")) ?? Self.defaultInput
        correctionColor = Self.color(d.string(forKey: "theme.correctionColor")) ?? Self.defaultCorrection
        loading = false
    }

    var colorScheme: ColorScheme? {
        switch appearance { case .system: return nil; case .light: return .light; case .dark: return .dark }
    }

    func reset() {
        loading = true
        appearance = .system; blur = true; tint = Self.defaultTint; opacity = 1.0
        border = true; borderColor = Self.defaultBorder; cornerRadius = 10; fontSize = 17
        inputColor = Self.defaultInput; correctionColor = Self.defaultCorrection
        loading = false
        save()
    }

    private func save() {
        guard !loading else { return }
        d.set(appearance.rawValue, forKey: "theme.appearance")
        d.set(blur, forKey: "theme.blur")
        d.set(Self.string(tint), forKey: "theme.tint")
        d.set(opacity, forKey: "theme.opacity")
        d.set(border, forKey: "theme.border")
        d.set(Self.string(borderColor), forKey: "theme.borderColor")
        d.set(cornerRadius, forKey: "theme.cornerRadius")
        d.set(fontSize, forKey: "theme.fontSize")
        d.set(Self.string(inputColor), forKey: "theme.inputColor")
        d.set(Self.string(correctionColor), forKey: "theme.correctionColor")
    }

    private static func string(_ c: Color) -> String {
        let n = NSColor(c).usingColorSpace(.sRGB) ?? .gray
        return "\(n.redComponent),\(n.greenComponent),\(n.blueComponent),\(n.alphaComponent)"
    }

    private static func color(_ s: String?) -> Color? {
        guard let p = s?.split(separator: ",").compactMap({ Double($0) }), p.count == 4 else { return nil }
        return Color(.sRGB, red: p[0], green: p[1], blue: p[2], opacity: p[3])
    }
}

/// The box's background and border, drawn from the theme.
struct ThemedBackground: View {
    @ObservedObject var theme: Theme
    var blending: NSVisualEffectView.BlendingMode = .behindWindow
    var drawBorder = true
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: theme.cornerRadius, style: .continuous)
        ZStack {
            if theme.blur {
                VisualEffect(blending: blending)
            } else {
                Color(nsColor: .windowBackgroundColor)
            }
            theme.tint
        }
        .opacity(theme.opacity)
        .clipShape(shape)
        .overlay(shape.strokeBorder(theme.border && drawBorder ? theme.borderColor : .clear, lineWidth: 1))
    }
}

struct ThemeSettingsView: View {
    @ObservedObject var theme: Theme
    var body: some View {
        Section("Writing box look") {
            ThemePreview(theme: theme)
                .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
            Picker("Appearance", selection: $theme.appearance) {
                ForEach(Theme.Appearance.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("Background", selection: $theme.blur) {
                Text("Frosted glass").tag(true)
                Text("Solid").tag(false)
            }
            ColorRow(label: "Color tint", color: $theme.tint)
            ColorRow(label: "Typing area color", color: $theme.inputColor)
            ColorRow(label: "Corrections area color", color: $theme.correctionColor)
            LabeledContent("Opacity") {
                HStack {
                    Slider(value: $theme.opacity, in: 0.3...1.0)
                    Text("\(Int(theme.opacity * 100))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                }
            }
            Toggle("Border", isOn: $theme.border)
            if theme.border {
                ColorRow(label: "Border color", color: $theme.borderColor)
            }
            LabeledContent("Corner roundness") {
                Slider(value: $theme.cornerRadius, in: 0...20)
            }
            LabeledContent("Text size") {
                HStack {
                    Slider(value: $theme.fontSize, in: 13...24, step: 1)
                    Text("\(Int(theme.fontSize)) pt").monospacedDigit().frame(width: 40, alignment: .trailing)
                }
            }
            HStack {
                Spacer()
                Button("Reset to Default") { theme.reset() }
            }
        }
    }
}

/// A sample writing box in Settings that shows the look as you change it.
struct ThemePreview: View {
    @ObservedObject var theme: Theme

    private var scheme: ColorScheme? { theme.colorScheme }

    var body: some View {
        let typed = "I look forward to hear from you."
        let fixed = "I look forward to hearing from you."
        let shape = RoundedRectangle(cornerRadius: theme.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            Text(typed).font(.system(size: theme.fontSize))
                .padding(.horizontal, 15).padding(.top, 12).padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.inputColor)
            VStack(alignment: .leading, spacing: 10) {
                Text(sampleDiff(typed, fixed))
                FixRow(fix: Fix(original: "hear", corrected: "hearing",
                                why: "After 'look forward to', use the -ing form of the verb."))
            }
            .padding(.horizontal, 15).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.correctionColor)
            HStack(spacing: 14) {
                Hint(key: "↩", label: "Copy corrected")
                Hint(key: "esc", label: "Close")
                Spacer()
                Image(systemName: "lightbulb.fill").foregroundStyle(.yellow).font(.system(size: 11))
                Text("1 change").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
        }
        .background(ThemedBackground(theme: theme, blending: .withinWindow, drawBorder: false))
        .clipShape(shape)
        .overlay(shape.strokeBorder(theme.border ? theme.borderColor : .clear, lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(
            LinearGradient(colors: [.blue.opacity(0.35), .purple.opacity(0.25), .orange.opacity(0.3)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)))
        .modifier(SchemeModifier(scheme: scheme))
        .allowsHitTesting(false)
    }

    private func sampleDiff(_ a: String, _ b: String) -> AttributedString {
        var out = AttributedString()
        let pieces = WordDiff.diff(a, b)
        for (i, p) in pieces.enumerated() {
            var s = AttributedString(p.text)
            s.font = .system(size: theme.fontSize - 1)
            switch p.kind {
            case .same: break
            case .removed:
                s.foregroundColor = .red.opacity(0.85); s.strikethroughStyle = .single
                if i + 1 < pieces.count, pieces[i + 1].kind == .added { s += AttributedString(" ") }
            case .added:
                s.foregroundColor = .green; s.font = .system(size: theme.fontSize - 1, weight: .semibold)
            }
            out += s
        }
        return out
    }
}

private struct SchemeModifier: ViewModifier {
    let scheme: ColorScheme?
    func body(content: Content) -> some View {
        if let scheme { content.environment(\.colorScheme, scheme) } else { content }
    }
}

/// A color setting shown as a solid swatch plus a strength slider, so the swatch always shows the
/// chosen color clearly (macOS draws see-through colors as a confusing black/white split).
struct ColorRow: View {
    let label: String
    @Binding var color: Color

    private var rgba: (Double, Double, Double, Double) {
        let n = NSColor(color).usingColorSpace(.sRGB) ?? .gray
        return (n.redComponent, n.greenComponent, n.blueComponent, n.alphaComponent)
    }

    var body: some View {
        let (r, g, b, a) = rgba
        LabeledContent(label) {
            HStack(spacing: 10) {
                Slider(value: Binding(get: { a }, set: { color = Color(.sRGB, red: r, green: g, blue: b, opacity: $0) }),
                       in: 0...1)
                    .frame(width: 140)
                Text("\(Int(a * 100))%").monospacedDigit().foregroundStyle(.secondary).frame(width: 38, alignment: .trailing)
                ColorPicker("", selection: Binding(
                    get: { Color(.sRGB, red: r, green: g, blue: b, opacity: 1) },
                    set: { new in
                        let n = NSColor(new).usingColorSpace(.sRGB) ?? .gray
                        // Picking a color while strength is 0 would show nothing, so give it some strength.
                        color = Color(.sRGB, red: n.redComponent, green: n.greenComponent, blue: n.blueComponent,
                                      opacity: a < 0.05 ? 0.3 : a)
                    }), supportsOpacity: false)
                .labelsHidden()
            }
        }
    }
}
