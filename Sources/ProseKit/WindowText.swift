#if canImport(AppKit)
import AppKit
import ApplicationServices

/// Reads the text of an app's front window through Accessibility. No screenshot.
/// Runs only when the person presses the key for it.
enum WindowText {
    static let blocked: Set<String> = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.apple.Passwords",
        "com.apple.keychainaccess", "com.dashlane.dashlanephonefinal", "com.lastpass.LastPass",
    ]
    static let maxCharacters = 6000

    static func isBlocked(_ bundleID: String?) -> Bool { bundleID.map(blocked.contains) ?? true }

    /// nil when nothing is readable, or a password field has the focus.
    @MainActor
    static func read(_ app: NSRunningApplication) async -> String? {
        guard !isBlocked(app.bundleIdentifier) else { return nil }
        let field = FocusedFieldReader.read(app: app, visibleOnly: true)
        if field?.isSecure == true { return nil }
        let focused = field?.value.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pid = app.processIdentifier
        var text = focused
        // A terminal or editor shows its content in the focused field. In a chat
        // app that field is only the input box, so collect the whole window.
        if focused.count < 300 {
            for attempt in 0..<2 {
                let walked = await Task.detached { walk(pid: pid) }.value
                if walked.count > text.count { text = walked }
                if text.count >= 40 || attempt == 1 { break }
                // Electron builds its tree after the first request.
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        guard !text.isEmpty else { return nil }
        let title = field?.windowTitle ?? ""
        return SecretMask.apply((title.isEmpty ? "" : "Title: \(title)\n") + text.suffix(maxCharacters))
    }

    private static func walk(pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let window: AXUIElement = get(app, kAXFocusedWindowAttribute) else { return "" }
        let deadline = Date().addingTimeInterval(1.5)
        var lines: [String] = [], seen = 0
        func visit(_ e: AXUIElement, depth: Int) {
            seen += 1
            guard depth < 60, seen < 6000, Date() < deadline else { return }
            let subrole: String? = get(e, kAXSubroleAttribute)
            guard subrole != (kAXSecureTextFieldSubrole as String) else { return }
            let role: String = get(e, kAXRoleAttribute) ?? ""
            if [kAXStaticTextRole, kAXTextAreaRole, kAXTextFieldRole].contains(role), let v: String = get(e, kAXValueAttribute) {
                let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty, lines.last != t { lines.append(String(t.suffix(maxCharacters))) }
                return
            }
            let children: [AXUIElement] = get(e, kAXChildrenAttribute) ?? []
            for child in children { visit(child, depth: depth + 1) }
        }
        visit(window, depth: 0)
        return lines.joined(separator: "\n")
    }

    private static func get<T>(_ e: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v as? T
    }
}
#endif
