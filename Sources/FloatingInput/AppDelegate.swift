import AppKit
import Carbon
import SwiftUI
import ServiceManagement
import Combine

final class FloatingPanel: NSPanel {
    init(content: NSView) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 620, height: 90),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        contentView = content
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let server = LlamaServer()
    lazy var tutor = Tutor(server: server)
    let ui = PanelUIState()
    var panel: FloatingPanel!
    var statusItem: NSStatusItem!
    var hotKey: HotKey?
    var previousApp: NSRunningApplication?
    var keyMonitor: Any?
    var statusMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    let settings = SettingsModel()
    let setup = SetupModel()
    let theme = Theme()
    var themeSub: AnyCancellable?
    var settingsWindow: NSWindow?
    var openMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    var unloadMenuItem = NSMenuItem(title: "Unload Model Now", action: nil, keyEquivalent: "")
    var shortcutLabel: String { settings.shortcut.label }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Only one copy of the app: a second one would fight over the shortcut and the model.
        if !RunMode.isTest, let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id)
               .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            NSApp.terminate(nil); return
        }
        buildMainMenu()
        buildStatusItem()

        let host = NSHostingView(rootView: ContentView(tutor: tutor, server: server, ui: ui, theme: theme) { [weak self] h in
            self?.resizePanel(height: h)
        })
        host.sizingOptions = []
        panel = FloatingPanel(content: host)
        ui.window = panel
        themeSub = theme.$appearance.sink { [weak self] a in
            switch a {
            case .system: self?.panel.appearance = nil
            case .light: self?.panel.appearance = NSAppearance(named: .aqua)
            case .dark: self?.panel.appearance = NSAppearance(named: .darkAqua)
            }
        }
        // A pinned box left in the background does not keep the model loaded forever.
        server.isInUse = { [weak self] in self?.panel.isKeyWindow ?? false }

        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                               object: panel, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.ui.copying, !self.ui.pinned else { return }
                self.hide(reactivate: false)
            }
        }

        server.idleMinutesProvider = { [weak self] in Double(self?.settings.idleMinutes ?? 5) }
        settings.apply = { [weak self] s in self?.registerHotKey(s) ?? false }
        settings.setPaused = { [weak self] paused in
            guard let self else { return }
            if paused { self.hotKey = nil } else { _ = self.registerHotKey(self.settings.shortcut) }
        }
        if !registerHotKey(settings.shortcut), !CommandLine.arguments.contains("--demo") {
            let alert = NSAlert()
            alert.messageText = "Could not register the \(shortcutLabel) shortcut"
            alert.informativeText = "Another app may already use it. Choose a different one in Settings."
            alert.runModal()
            openSettings()
        }

        // First run on a new Mac: walk through installing llama.cpp and the model.
        if !setup.isComplete, !RunMode.isTest { openSettings() }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKey(event)
        }

        // Debug aid: `--hotkey-test` presses the shortcut's action after 3 s and logs the result.
        if CommandLine.arguments.contains("--hotkey-test") {
            NSLog("FI: hotkey registered = \(hotKey?.registered == true)")
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                NSLog("FI: front app before = \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "-")")
                toggle()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                NSLog("FI: visible=\(panel.isVisible) key=\(panel.isKeyWindow) firstResponder=\(String(describing: type(of: panel.firstResponder!))) appActive=\(NSApp.isActive) front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "-")")
                tutor.text = "I look forward to hear from you."
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                _ = await tutor.finalText()
                NSLog("FI: corrected=\(tutor.corrected)")
                NSApp.terminate(nil)
            }
            return
        }

        // Debug aid: `--settings-test out.png` renders Settings off screen and tries a shortcut change.
        if let i = CommandLine.arguments.firstIndex(of: "--settings-test"), i + 1 < CommandLine.arguments.count {
            let e = Shortcut(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(controlKey | shiftKey))
            for t in [Shortcut(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(cmdKey | shiftKey)),
                      Shortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey)),
                      Shortcut(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(optionKey)),
                      Shortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)),
                      Shortcut(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(cmdKey | optionKey)),
                      Shortcut(keyCode: UInt32(kVK_F5), modifiers: UInt32(cmdKey)), .standard] {
                NSLog("FI: check \(t.label) -> \(t.problem ?? "ok")")
            }
            NSLog("FI: default=\(settings.shortcut.label) registered=\(hotKey != nil) login=\(SMAppService.mainApp.status.rawValue)")
            NSLog("FI: apply \(e.label) -> \(settings.apply(e)) ; back to default -> \(settings.apply(.standard))")
            let host = NSHostingView(rootView: SettingsView(model: settings, server: server, theme: theme, setup: setup))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let w = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            w.alphaValue = 0; w.contentView = host; w.orderFront(nil)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
                }
                NSApp.terminate(nil)
            }
            return
        }

        // Debug aid: `--demo "text"` opens the box with text already typed.
        if let i = CommandLine.arguments.firstIndex(of: "--demo"), i + 1 < CommandLine.arguments.count {
            show()
            if CommandLine.arguments.contains("--bottom") { growUpward = true }
            tutor.text = CommandLine.arguments[i + 1]
            if let j = CommandLine.arguments.firstIndex(of: "--snapshot"), j + 1 < CommandLine.arguments.count {
                let out = CommandLine.arguments[j + 1]
                panel.alphaValue = 0 // invisible: test only
                Task { @MainActor in
                    while !tutor.text.isEmpty, !tutor.correctedComplete { try? await Task.sleep(nanoseconds: 100_000_000) }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    if let v = panel.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                    }
                    NSApp.terminate(nil)
                }
            }
            return
        }

        // Start at login (turned on once; the menu item can turn it off).
        if !UserDefaults.standard.bool(forKey: "loginItemSet") {
            UserDefaults.standard.set(true, forKey: "loginItemSet")
            try? SMAppService.mainApp.register()
        }

        // First launch: show the box once so it is clear the app is running.
        if !UserDefaults.standard.bool(forKey: "launchedBefore") {
            UserDefaults.standard.set(true, forKey: "launchedBefore")
            show()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        server.stop()
    }

    // MARK: Panel

    func toggle() {
        if panel.isVisible && panel.isKeyWindow { hide(reactivate: true) } else { show() }
    }

    @discardableResult
    func registerHotKey(_ s: Shortcut) -> Bool {
        hotKey = nil // unregister the old one first
        let hk = HotKey(keyCode: s.keyCode, modifiers: s.modifiers) { [weak self] in
            Task { @MainActor in self?.toggle() }
        }
        hotKey = hk.registered ? hk : nil
        return hk.registered
    }

    @objc func openSettings() {
        settings.refresh()
        if settingsWindow == nil {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable],
                             backing: .buffered, defer: false)
            w.title = "Floating Input Settings"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SettingsView(model: settings, server: server, theme: theme, setup: setup))
            w.center()
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                Task { @MainActor in if self?.settings.recording == true { self?.settings.stopRecording() } }
            }
            // Clicking away while recording must not leave the shortcut switched off.
            NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: w, queue: .main) { [weak self] _ in
                Task { @MainActor in if self?.settings.recording == true { self?.settings.stopRecording() } }
            }
            NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.settings.refresh(); self?.setup.refresh() }
            }
            settingsWindow = w
        }
        hide(reactivate: false)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Grow or shrink the box from its top edge so it never jumps around.
    /// When the box sits above the text cursor it grows upward instead, so it never covers the line you were typing on.
    var growUpward = false { didSet { ui.inputAtBottom = growUpward } }

    func resizePanel(height: CGFloat) {
        guard let panel, height > 0 else { return }
        var f = panel.frame
        if abs(f.height - height) < 0.5 { return }
        let top = f.maxY
        f.size = NSSize(width: ContentView.width, height: height)
        if !growUpward { f.origin.y = top - height }
        if let vf = (panel.screen ?? NSScreen.main)?.visibleFrame {
            if f.minY < vf.minY { f.origin.y = vf.minY }
            if f.maxY > vf.maxY { f.origin.y = vf.maxY - height }
        }
        panel.setFrame(f, display: true)
    }

    /// Put the box next to the text cursor of the app you are in, or the middle of the screen if that is unknown.
    private func positionPanel() {
        let size = panel.frame.size
        var target: (NSRect, CaretLocator.Kind)?
        if settings.nearCursor {
            if CaretLocator.isTrusted {
                target = CaretLocator.locate(in: previousApp)
            } else if !UserDefaults.standard.bool(forKey: "axPrompted") {
                UserDefaults.standard.set(true, forKey: "axPrompted")
                CaretLocator.requestPermission()
            }
        }
        AppLog.write("open: nearCursor=\(settings.nearCursor) trusted=\(CaretLocator.isTrusted) app=\(previousApp?.localizedName ?? "-") found=\(target.map { "\($0.1) \($0.0)" } ?? "nothing")")
        if let (raw, kind) = target {
            // For a big text area without a known cursor, aim at its top line.
            var r = raw
            if kind == .field, r.height > 60 { r = NSRect(x: r.minX, y: r.maxY - 24, width: r.width, height: 24) }
            let screen = NSScreen.screens.first { $0.frame.intersects(r) } ?? NSScreen.main
            if let vf = screen?.visibleFrame {
                let expected: CGFloat = 380 // room the box needs once corrections arrive
                var x = r.minX - (kind == .caret ? 20 : 0)
                x = min(max(x, vf.minX + 8), vf.maxX - size.width - 8)
                let gap: CGFloat = 8
                if r.minY - gap - expected >= vf.minY {
                    growUpward = false
                    panel.setFrameOrigin(NSPoint(x: x, y: r.minY - gap - size.height))
                } else {
                    growUpward = true
                    panel.setFrameOrigin(NSPoint(x: x, y: min(r.maxY + gap, vf.maxY - size.height)))
                }
                return
            }
        }
        growUpward = false
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: vf.midX - size.width / 2,
                                         y: vf.maxY - vf.height * 0.25 - size.height))
        }
    }

    func show() {
        ui.willPaste = settings.autoPaste && CaretLocator.isTrusted
        // Nothing to check with until llama.cpp and the model are installed: show the setup steps.
        setup.refresh()
        if !setup.isComplete, !RunMode.isTest { openSettings(); return }
        if ui.pinned, panel.isVisible {
            // A pinned box stays where you put it; just give it the keyboard.
            let front = NSWorkspace.shared.frontmostApplication
            if front?.bundleIdentifier != Bundle.main.bundleIdentifier { previousApp = front }
            panel.makeKeyAndOrderFront(nil)
            focusEditor()
            Task { try? await server.ensureRunning() }
            return
        }
        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier != Bundle.main.bundleIdentifier { previousApp = front }

        positionPanel()
        panel.makeKeyAndOrderFront(nil)
        focusEditor()
        // Start loading the model right away so it is ready when you pause.
        Task { try? await server.ensureRunning() }
    }

    func hide(reactivate: Bool) {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        NSCursor.arrow.set()
        ui.notice = nil
        server.touch()
        if reactivate, NSApp.isActive { previousApp?.activate() }
    }

    private func focusEditor() {
        func find(_ v: NSView) -> NSTextView? {
            if let t = v as? NSTextView { return t }
            for s in v.subviews { if let t = find(s) { return t } }
            return nil
        }
        if let content = panel.contentView, let tv = find(content) {
            panel.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
        }
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard panel.isKeyWindow else { return event }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let tv = panel.firstResponder as? NSTextView
        switch Int(event.keyCode) {
        case kVK_Escape:
            if tv?.hasMarkedText() == true { return event }
            hide(reactivate: true)
            return nil
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if tv?.hasMarkedText() == true { return event } // let input methods finish
            if flags.contains(.shift) { return event }      // new line
            submit(asTyped: flags.contains(.option))
            return nil
        default:
            return event
        }
    }

    private func submit(asTyped: Bool) {
        guard !ui.copying else { return }
        if tutor.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            hide(reactivate: true); return
        }
        ui.notice = nil
        Task {
            var result = tutor.text
            if !asTyped {
                if !tutor.hasResultForCurrentText { ui.copying = true }
                let final = await tutor.finalText()
                ui.copying = false
                if final.unchecked > 0 || final.error != nil {
                    // Never copy unchecked text without saying so: keep the box open and explain.
                    let what = final.error != nil ? "The check failed" : "Checking took too long"
                    let n = final.unchecked
                    let left = n > 0 ? " (\(n) sentence\(n == 1 ? "" : "s") not checked)" : ""
                    ui.notice = "\(what)\(left), so nothing was copied. Press ↩ to try again, or ⌥↩ to copy as typed."
                    return
                }
                result = final.text
            }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(result, forType: .string)
            tutor.clear()
            if ui.pinned {
                // Pinned: stay on screen, hand the keyboard back so you can paste.
                previousApp?.activate()
            } else {
                hide(reactivate: true)
            }
            pasteIntoPreviousApp()
        }
    }

    /// Pastes the clipboard into the app you were typing in by sending it ⌘V.
    /// Needs Accessibility; without it (or if that app never comes back to the front) Return only copies.
    private func pasteIntoPreviousApp() {
        guard settings.autoPaste, CaretLocator.isTrusted, CGPreflightPostEventAccess(), let app = previousApp, !app.isTerminated else { return }
        Task { @MainActor in
            // Wait until that app is in front again, so the keystroke goes to its text field.
            var front = false
            for _ in 0..<40 {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { front = true; break }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            guard front else {
                AppLog.write("paste: skipped, \(app.localizedName ?? "-") did not come to the front")
                return
            }
            try? await Task.sleep(nanoseconds: 60_000_000) // let its window take focus
            let source = CGEventSource(stateID: .hidSystemState)
            // The key that types "v" in the current layout (not always the QWERTY position).
            let v = CGKeyCode((0..<128).first { Shortcut.keyName($0) == "V" } ?? kVK_ANSI_V)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: false) else { return }
            // Only ⌘, even if ⌥ is still held from ⌥Return.
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            AppLog.write("paste: sent to \(app.localizedName ?? "-")")
        }
    }

    // MARK: Menus

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "text.badge.checkmark",
                                           accessibilityDescription: "Floating Input")
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        openMenuItem.action = #selector(openFromMenu)
        openMenuItem.target = self
        menu.addItem(openMenuItem)
        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(NSMenuItem(title: "Quit Floating Input", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        openMenuItem.title = "Open Writing Box  (\(shortcutLabel))"
        let loaded = server.state == .ready || server.state == .loading
        unloadMenuItem.isEnabled = loaded
        unloadMenuItem.title = loaded ? "Unload Model Now (free memory)" : "Unload Model Now"
        switch server.state {
        case .ready: statusMenuItem.title = "Model loaded: \(server.modelName) (unloads after \(settings.idleMinutes) idle min)"
        case .loading: statusMenuItem.title = "Model loading…"
        case .stopped: statusMenuItem.title = "Model not loaded (loads when you open the box)"
        case .failed(let m): statusMenuItem.title = "Model error: \(m)"
        }
    }

    @objc private func openFromMenu() { show() }
    @objc private func unloadModel() { server.stop() }

    /// An Edit menu so ⌘C, ⌘V, ⌘X, ⌘A and ⌘Z work in the text box.
    private func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }
}
