import AppKit
import Carbon
import SwiftUI
import ServiceManagement

/// A global shortcut: Carbon key code + Carbon modifier flags, with a readable label.
struct Shortcut: Equatable {
    var keyCode: UInt32
    var modifiers: UInt32

    static let standard = Shortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey))

    static func load() -> Shortcut {
        let d = UserDefaults.standard
        guard d.object(forKey: "shortcutKeyCode") != nil else { return .standard }
        return Shortcut(keyCode: UInt32(d.integer(forKey: "shortcutKeyCode")),
                        modifiers: UInt32(d.integer(forKey: "shortcutModifiers")))
    }

    func save() {
        UserDefaults.standard.set(Int(keyCode), forKey: "shortcutKeyCode")
        UserDefaults.standard.set(Int(modifiers), forKey: "shortcutModifiers")
    }

    init(keyCode: UInt32, modifiers: UInt32) { self.keyCode = keyCode; self.modifiers = modifiers }

    /// From a key press; nil unless it has ⌘, ⌃ or ⌥ (a bare key would block normal typing).
    init?(event: NSEvent) {
        let f = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var m: UInt32 = 0
        if f.contains(.control) { m |= UInt32(controlKey) }
        if f.contains(.option) { m |= UInt32(optionKey) }
        if f.contains(.shift) { m |= UInt32(shiftKey) }
        if f.contains(.command) { m |= UInt32(cmdKey) }
        guard m & UInt32(controlKey | optionKey | cmdKey) != 0 else { return nil }
        keyCode = UInt32(event.keyCode); modifiers = m
    }

    /// Why this shortcut would get in the way of normal typing or app shortcuts (nil if it's fine).
    var problem: String? {
        let ctrl = modifiers & UInt32(controlKey) != 0
        let opt = modifiers & UInt32(optionKey) != 0
        let cmd = modifiers & UInt32(cmdKey) != 0
        let fKeys: Set<Int> = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                               kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        if ctrl || fKeys.contains(Int(keyCode)) { return nil }
        if cmd && opt { return nil }
        if cmd { return "\(label) would replace a normal app shortcut. Add ⌃ or ⌥." }
        if opt && Int(keyCode) != kVK_Space { return "\(label) is used to type special characters. Add ⌃ or ⌘." }
        return nil
    }

    var label: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + Self.keyName(Int(keyCode))
    }

    static func keyName(_ code: Int) -> String {
        let special: [Int: String] = [
            kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Escape: "Esc", kVK_Delete: "⌫",
            kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
            kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        ]
        if let s = special[code] { return s }
        // Ask the current keyboard layout what character the key types.
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return "Key \(code)" }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var dead: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var len = 0
        let status = data.withUnsafeBytes { raw -> OSStatus in
            let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!
            return UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0,
                                  UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                  &dead, chars.count, &len, &chars)
        }
        guard status == noErr, len > 0 else { return "Key \(code)" }
        return String(utf16CodeUnits: chars, count: len).uppercased()
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    @Published var shortcut: Shortcut
    @Published var recording = false
    @Published var shortcutError: String?
    @Published var idleMinutes: Int {
        didSet { UserDefaults.standard.set(idleMinutes, forKey: "idleMinutes") }
    }
    @Published var openAtLogin: Bool
    @Published var nearCursor: Bool {
        didSet { UserDefaults.standard.set(nearCursor, forKey: "nearCursor") }
    }
    @Published var axTrusted = CaretLocator.isTrusted
    /// After Return, paste into the app you were typing in (needs Accessibility).
    @Published var autoPaste: Bool {
        didSet { UserDefaults.standard.set(autoPaste, forKey: "autoPaste") }
    }

    /// Set by the app: try a new shortcut, return false if macOS refused it.
    var apply: (Shortcut) -> Bool = { _ in true }
    /// Set by the app: pause/resume the global shortcut while recording.
    var setPaused: (Bool) -> Void = { _ in }
    private var monitor: Any?

    init() {
        shortcut = .load()
        let m = UserDefaults.standard.integer(forKey: "idleMinutes")
        idleMinutes = m > 0 ? m : 5
        openAtLogin = SMAppService.mainApp.status == .enabled
        nearCursor = UserDefaults.standard.object(forKey: "nearCursor") as? Bool ?? true
        autoPaste = UserDefaults.standard.object(forKey: "autoPaste") as? Bool ?? true
    }

    func refresh() {
        openAtLogin = SMAppService.mainApp.status == .enabled
        axTrusted = CaretLocator.isTrusted
    }

    func setOpenAtLogin(_ on: Bool) {
        if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
        refresh()
    }

    func startRecording() {
        shortcutError = nil
        recording = true
        setPaused(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, self.recording else { return e }
            if e.keyCode == UInt16(kVK_Escape) { self.stopRecording(); return nil }
            guard let s = Shortcut(event: e) else {
                self.shortcutError = "Include ⌘, ⌃ or ⌥ in the shortcut."
                return nil
            }
            if let why = s.problem { self.shortcutError = why; return nil }
            self.finish(s)
            return nil
        }
    }

    func resetToDefault() { finish(.standard) }

    private func finish(_ s: Shortcut) {
        let old = shortcut
        if apply(s) {
            shortcut = s; s.save(); shortcutError = nil
        } else {
            _ = apply(old)
            shortcutError = "\(s.label) is already used by another app. Try another."
        }
        stopRecording(resume: false)
    }

    func stopRecording(resume: Bool = true) {
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if resume { setPaused(false) }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var server: LlamaServer
    @ObservedObject var theme: Theme
    @ObservedObject var setup: SetupModel

    private var modelStatus: String {
        switch server.state {
        case .ready: return "Loaded: \(server.modelName), using about 5.4 GB"
        case .loading: return "Loading…"
        case .stopped: return "Not loaded (loads when you open the box)"
        case .failed(let m): return "Error: \(m)"
        }
    }

    var body: some View {
        Form {
          if !setup.isComplete || setup.download != .idle {
            Section("Setup") { SetupView(setup: setup) }
          }
          Section("General") {
            LabeledContent("Open the writing box") {
                HStack(spacing: 8) {
                    Button(model.recording ? "Press the new shortcut…" : model.shortcut.label) {
                        model.recording ? model.stopRecording() : model.startRecording()
                    }
                    .frame(minWidth: 150)
                    if model.shortcut != .standard, !model.recording {
                        Button("Reset") { model.resetToDefault() }
                    }
                }
            }
            if let err = model.shortcutError {
                Text(err).font(.callout).foregroundStyle(.orange)
            } else if model.recording {
                Text("Press keys with ⌃ (or ⌘⌥). Esc cancels.").font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Open next to the text cursor", isOn: $model.nearCursor)
                if model.nearCursor && !model.axTrusted {
                    HStack(spacing: 8) {
                        Text("Needs Accessibility permission to see where your cursor is. Until then the box opens in the middle of the screen.")
                            .font(.callout).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Allow…") {
                            CaretLocator.requestPermission()
                            CaretLocator.openAccessibilitySettings()
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Paste into the app automatically", isOn: $model.autoPaste)
                Text(model.autoPaste && !model.axTrusted
                     ? "Needs Accessibility permission. Until then Return only copies, and you paste with ⌘V."
                     : "After Return, the text is pasted where you were typing. It also stays on the clipboard.")
                    .font(.callout)
                    .foregroundStyle(model.autoPaste && !model.axTrusted ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Picker("Free the model's memory after", selection: $model.idleMinutes) {
                ForEach([2, 5, 10, 15, 30, 60], id: \.self) { Text("\($0) idle minutes").tag($0) }
            }
            LabeledContent("Model") {
                HStack(spacing: 8) {
                    Text(modelStatus).foregroundStyle(.secondary)
                    Button("Unload Now") { server.stop() }
                        .disabled(!(server.state == .ready || server.state == .loading))
                        .help("Free the model's memory now instead of waiting for the idle time.")
                }
            }
            Toggle("Open at login", isOn: Binding(get: { model.openAtLogin },
                                                  set: { model.setOpenAtLogin($0) }))
          }
          ThemeSettingsView(theme: theme)
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize()
    }
}
