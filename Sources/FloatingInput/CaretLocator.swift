import AppKit
import ApplicationServices

/// Finds where the text cursor is in the app you are typing in, using the Accessibility API.
/// Needs the Accessibility permission. Returns a rect in Cocoa screen coordinates (origin bottom-left).
enum CaretLocator {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that sends you to Privacy & Security > Accessibility.
    static func requestPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    enum Kind { case caret, field }

    /// Each Accessibility call may take this long before giving up (a hung app must not stall the box).
    static let callTimeout: Float = 0.1
    /// Total time allowed to find the cursor before falling back to the middle of the screen.
    static let budget: TimeInterval = 0.3

    static func locate(in app: NSRunningApplication?) -> (NSRect, Kind)? {
        guard isTrusted else { return nil }
        let deadline = Date().addingTimeInterval(budget)
        func timeLeft() -> Bool { Date() < deadline }

        // Ask the app itself first (Chrome/Electron often refuse the system-wide query), then system-wide.
        var found: AXUIElement?
        var appEl: AXUIElement?
        if let app {
            let el = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(el, callTimeout)
            appEl = el
            found = focused(el)
        }
        if found == nil, timeLeft() {
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, callTimeout)
            found = focused(system)
        }
        // Electron apps (Slack, VS Code, Claude…) only expose text fields once asked to.
        // Only ask when the normal lookup failed and the app really is Electron.
        if found == nil, timeLeft(), let app, let appEl, isElectron(app) {
            AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            found = focused(appEl)
        }
        guard let el = found, timeLeft() else { return nil }
        AXUIElementSetMessagingTimeout(el, callTimeout)

        if let r = caretRect(el, deadline: deadline) { return (toCocoa(r), .caret) }
        if timeLeft(), let r = frame(el), r.width > 0, r.height > 0 { return (toCocoa(r), .field) }
        return nil
    }

    private static func focused(_ el: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let v = ref, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func isElectron(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL else { return false }
        let fw = url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        return FileManager.default.fileExists(atPath: fw.path)
    }

    private static func caretRect(_ el: AXUIElement, deadline: Date) -> CGRect? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rv = rangeRef, CFGetTypeID(rv) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rv as! AXValue, .cfRange, &range) else { return nil }
        // Try the selection itself, then the character before the cursor.
        var tries = [CFRange(location: range.location, length: max(range.length, 0))]
        if range.location > 0 { tries.append(CFRange(location: range.location - 1, length: 1)) }
        tries.append(CFRange(location: range.location, length: 1))
        for var t in tries {
            guard Date() < deadline else { return nil }
            guard let param = AXValueCreate(.cfRange, &t) else { continue }
            var boundsRef: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(el, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                          param, &boundsRef) == .success,
               let bv = boundsRef, CFGetTypeID(bv) == AXValueGetTypeID() {
                var rect = CGRect.zero
                if AXValueGetValue(bv as! AXValue, .cgRect, &rect), rect.height > 0,
                   rect.origin != .zero || rect.width > 0 {
                    if t.location < range.location { rect.origin.x = rect.maxX } // caret is after that character
                    rect.size.width = max(rect.width, 1)
                    return rect
                }
            }
        }
        return nil
    }

    private static func frame(_ el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let p = posRef, let s = sizeRef else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    /// Accessibility uses top-left origin on the main screen; Cocoa uses bottom-left.
    private static func toCocoa(_ r: CGRect) -> NSRect {
        let h = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }
}
