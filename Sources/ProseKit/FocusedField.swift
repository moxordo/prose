#if canImport(AppKit)
import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// A snapshot of the focused text field in the frontmost app, read through the
/// Accessibility API. Holds the text as the app renders it, so input-method
/// composition (Korean, Japanese), autocorrect, and pastes are already applied —
/// the reason the Live Coach reads fields instead of keystrokes.
public struct FocusedField {
    public let element: AXUIElement
    public let pid: pid_t
    public let bundleID: String
    public let appName: String
    public let windowTitle: String
    public let role: String
    public let value: String
    /// Caret position (UTF-16 offset per AX; treated as a character offset,
    /// which only matters for the window of very long fields).
    public let caret: Int?
    public let isSecure: Bool

    /// Stable while the same element keeps focus.
    public var identity: Int { Int(bitPattern: UInt(CFHash(element))) ^ Int(pid) }
}

@MainActor
public enum FocusedFieldReader {
    /// pids where `AXManualAccessibility` was already requested.
    private static var electronEnabled: Set<pid_t> = []

    /// Read the focused field of `app`. Returns nil when nothing readable has
    /// focus. Never reads a secure (password) field's value.
    /// - Parameter visibleOnly: read only the on-screen text when the app
    ///   reports it (terminals: the scrollback can be megabytes).
    public static func read(app: NSRunningApplication, visibleOnly: Bool = false) -> FocusedField? {
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        // An unresponsive app must not stall the menu-bar app's main thread.
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        enableElectronAccessibility(appElement, pid: pid)

        guard let element: AXUIElement = attribute(appElement, kAXFocusedUIElementAttribute) else { return nil }
        let role: String = attribute(element, kAXRoleAttribute) ?? ""
        let subrole: String = attribute(element, kAXSubroleAttribute) ?? ""
        let secure = subrole == (kAXSecureTextFieldSubrole as String) || IsSecureEventInputEnabled()

        let windowTitle: String = {
            guard let window: AXUIElement = attribute(appElement, kAXFocusedWindowAttribute) else { return "" }
            return attribute(window, kAXTitleAttribute) ?? ""
        }()

        var value = ""
        var caret: Int?
        if !secure {
            if visibleOnly, let visible = visibleText(element) {
                value = visible
            } else {
                guard let v: String = attribute(element, kAXValueAttribute) else { return nil }
                value = v
                caret = selectedRange(element)?.location
            }
        }

        return FocusedField(
            element: element,
            pid: pid,
            bundleID: app.bundleIdentifier ?? "",
            appName: app.localizedName ?? app.bundleIdentifier ?? "app",
            windowTitle: windowTitle,
            role: role,
            value: value,
            caret: caret,
            isSecure: secure
        )
    }

    /// Screen rect of the caret in Cocoa coordinates (origin bottom-left), or
    /// the field's frame when the app does not report caret bounds.
    public static func caretRect(of field: FocusedField) -> NSRect? {
        if let caret = field.caret {
            var range = CFRange(location: max(0, caret - 1), length: caret > 0 ? 1 : 0)
            if let rangeValue = AXValueCreate(.cfRange, &range) {
                var out: CFTypeRef?
                let err = AXUIElementCopyParameterizedAttributeValue(
                    field.element, kAXBoundsForRangeParameterizedAttribute as CFString, rangeValue, &out)
                if err == .success, let out, CFGetTypeID(out) == AXValueGetTypeID() {
                    var rect = CGRect.zero
                    // Force-cast is safe: the type ID was checked above.
                    if AXValueGetValue(out as! AXValue, .cgRect, &rect), rect.width + rect.height > 0 {
                        return cocoaRect(fromAX: rect)
                    }
                }
            }
        }
        guard let pos: AXValue = attribute(field.element, kAXPositionAttribute),
              let size: AXValue = attribute(field.element, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero
        var s = CGSize.zero
        guard AXValueGetValue(pos, .cgPoint, &p), AXValueGetValue(size, .cgSize, &s) else { return nil }
        return cocoaRect(fromAX: CGRect(origin: p, size: s))
    }

    /// AX uses a top-left origin on the primary screen; AppKit uses bottom-left.
    static func cocoaRect(fromAX rect: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.maxY ?? 0
        return NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Electron and Chromium apps (Slack, Claude desktop, Notion, Linear) build
    /// their AX tree only when an assistive app asks. `AXManualAccessibility`
    /// asks without the side effects of `AXEnhancedUserInterface`. Other apps
    /// ignore the attribute.
    private static func enableElectronAccessibility(_ appElement: AXUIElement, pid: pid_t) {
        guard !electronEnabled.contains(pid) else { return }
        electronEnabled.insert(pid)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    private static func visibleText(_ element: AXUIElement) -> String? {
        guard let rangeValue: AXValue = attribute(element, kAXVisibleCharacterRangeAttribute) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &out) == .success else { return nil }
        return out as? String
    }

    private static func selectedRange(_ element: AXUIElement) -> CFRange? {
        guard let v: AXValue = attribute(element, kAXSelectedTextRangeAttribute) else { return nil }
        var range = CFRange()
        return AXValueGetValue(v, .cfRange, &range) ? range : nil
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
#endif
