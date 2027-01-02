#if canImport(AppKit)
import AppKit

/// The popup: one text box, a send button, and at most three one-line suggestions.
///
/// The panel takes the keyboard without activating Prose, like Spotlight. The app
/// you came from stays in front, so Return can paste straight into it.
@MainActor
public final class ComposerPanel: NSObject, NSTextViewDelegate, NSWindowDelegate {
    static let width: CGFloat = 620
    private static let side: CGFloat = 18, rowHeight: CGFloat = 32, maxTextHeight: CGFloat = 220
    private static let font = NSFont.systemFont(ofSize: 18)

    private var suggester: ComposerSuggesting
    private var showsSuggestions: Bool
    private let panel: KeyablePanel
    private let background = NSVisualEffectView()
    private let scroll = NSScrollView()
    let textView = ComposerTextView()
    private let sendButton = NSButton()
    private let divider = NSBox()
    private var rows: [SuggestionRow] = []

    private(set) var suggestions: [String] = []
    /// The line Return sends along. nil until you pick one with ↓, so Return never
    /// adds a line that appeared a moment before the key press.
    private(set) var selected: Int?
    private var pause: Timer?
    private var request: Task<Void, Never>?
    private var asked = ""
    private var notice: String?
    /// Top edge on screen. It stays put while the popup grows downward.
    private var top: CGFloat = 0

    /// Puts the finished prompt into the app in front. False = only copied. Replaced in tests.
    var deliver: (String) -> Bool = ComposerPanel.pasteIntoFrontApp

    public init(config: ProseConfig) {
        suggester = makeComposerSuggester(config: config)
        showsSuggestions = config.composer.suggestions
        panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 60),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        build()
    }

    init(suggester: ComposerSuggesting) {
        self.suggester = suggester
        showsSuggestions = true
        panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 60),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        build()
    }

    public var isVisible: Bool { panel.isVisible }
    public var draft: String { textView.string }

    public func update(config: ProseConfig) {
        hide()
        suggester = makeComposerSuggester(config: config)
        showsSuggestions = config.composer.suggestions
    }

    // MARK: Open and close

    public func toggle() { isVisible ? hide() : show() }

    public func show() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let f = screen?.visibleFrame {
            top = f.maxY - f.height * 0.24
            panel.setFrameOrigin(NSPoint(x: f.midX - Self.width / 2, y: top))
        }
        if showsSuggestions { suggester.prepare() }
        layout()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: (draft as NSString).length, length: 0))
        if suggestions.isEmpty { schedule() }
    }

    /// The draft stays, so closing by accident loses nothing.
    public func hide() {
        pause?.invalidate()
        request?.cancel()
        request = nil
        asked = ""
        notice = nil
        selected = nil
        suggester.release()
        panel.orderOut(nil)
    }

    public func windowDidResignKey(_ notification: Notification) { if isVisible { hide() } }

    func send() {
        var text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let selected, suggestions.indices.contains(selected) {
            text += ComposerSuggestions.insertion(of: suggestions[selected], after: text)
        }
        let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        panel.orderOut(nil)
        let pasted = deliver(text)
        Log.write("composer: \(pasted ? "pasted" : "copied") \(text.count) chars → \(bundle)")
        textView.string = ""
        suggestions = []
        hide()
        guard !pasted else { return }
        // No Accessibility grant: say what to do, then get out of the way.
        notice = "Copied. Press ⌘V to paste. Turn on Accessibility for Prose to skip this step."
        layout()
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.notice != nil else { return }
            self.hide()
            self.layout()
        }
    }

    /// The prompt also stays on the clipboard, in case the app had no field to paste into.
    private static func pasteIntoFrontApp(_ text: String) -> Bool {
        Pasteboard.setString(text)
        guard Permissions.isAccessibilityTrusted else { return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { Keyboard.postComboV() }
        return true
    }

    // MARK: Suggestions

    public func textDidChange(_ notification: Notification) {
        notice = nil
        let text = draft
        // Old lines stay while you add to the draft, and go when you start over.
        if text.trimmingCharacters(in: .whitespacesAndNewlines).count < ComposerSuggestions.minDraft { suggestions = [] }
        suggestions.removeAll { text.contains($0) }
        selected = nil
        layout()
        schedule()
    }

    private func schedule() {
        pause?.invalidate()
        guard showsSuggestions else { return }
        pause = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.ask() }
        }
    }

    private func ask() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isVisible, !textView.hasMarkedText(), text.count >= ComposerSuggestions.minDraft, text != asked else { return }
        asked = text
        request?.cancel()
        let suggester = self.suggester, started = Date()
        request = Task { [weak self] in
            do {
                let lines = try await suggester.suggest(for: text)
                // A picked line must not change under the finger that is about to press Return.
                guard let self, !Task.isCancelled, self.selected == nil else { return }
                let now = self.draft
                // You rewrote the draft in the meantime: the next pause asks again.
                guard now.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(text) else { return }
                Log.write("composer: \(lines.count) suggestions in \(Int(Date().timeIntervalSince(started) * 1000))ms")
                self.suggestions = lines.filter { !now.contains($0) }
                self.layout()
            } catch {
                // Writing must go on without the model, so a failure only reaches the log.
                if !Task.isCancelled { Log.write("composer: suggestions FAILED — \(error.localizedDescription)") }
            }
        }
    }

    func accept(_ index: Int) {
        guard suggestions.indices.contains(index) else { return }
        let line = suggestions.remove(at: index)
        let end = NSRange(location: (draft as NSString).length, length: 0)
        // Through the text system, so ⌘Z takes it out again.
        textView.insertText(ComposerSuggestions.insertion(of: line, after: draft), replacementRange: end)
        textView.scrollToEndOfDocument(nil)
    }

    // MARK: Keys

    public func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
        let atEnd = view.selectedRange().location == (draft as NSString).length
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            // ⇧↩ and ⌥↩ make a new line.
            if let f = NSApp.currentEvent?.modifierFlags, !f.isDisjoint(with: [.shift, .option]), NSApp.currentEvent?.type == .keyDown {
                view.insertNewlineIgnoringFieldEditor(nil)
            } else { send() }
        case #selector(NSResponder.cancelOperation(_:)): hide()
        case #selector(NSResponder.insertTab(_:)): accept(selected ?? 0)
        case #selector(NSResponder.moveDown(_:)) where atEnd && !suggestions.isEmpty:
            selected = min((selected ?? -1) + 1, suggestions.count - 1); layout()
        case #selector(NSResponder.moveUp(_:)) where atEnd && selected != nil:
            selected = selected.flatMap { $0 > 0 ? $0 - 1 : nil }; layout()
        default: return false
        }
        return true
    }

    // MARK: View

    private func build() {
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.delegate = self

        background.material = .popover
        background.state = .active
        background.maskImage = Self.roundedMask(radius: 20)
        panel.contentView = background

        textView.delegate = self
        textView.font = Self.font
        textView.textColor = .labelColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.autoresizingMask = .width
        textView.setAccessibilityLabel("Prompt")
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        background.addSubview(scroll)

        sendButton.image = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: "Send")?
            .withSymbolConfiguration(.init(pointSize: 26, weight: .regular))
        sendButton.isBordered = false
        sendButton.refusesFirstResponder = true
        sendButton.target = self
        sendButton.action = #selector(sendClicked)
        sendButton.toolTip = "Put it in the app you came from (↩)"
        background.addSubview(sendButton)
        divider.boxType = .separator
        background.addSubview(divider)
        layout()
    }

    @objc private func sendClicked() { send() }

    private func layout() {
        let textWidth = Self.width - Self.side * 2 - 42
        let line = ceil(Self.font.boundingRectForFont.height)
        var textHeight = line
        if let container = textView.textContainer, let manager = textView.layoutManager {
            textView.setFrameSize(NSSize(width: textWidth, height: textView.frame.height))
            manager.ensureLayout(for: container)
            textHeight = min(max(line, ceil(manager.usedRect(for: container).height)), Self.maxTextHeight)
        }
        let lines = notice.map { [$0] } ?? suggestions
        let listHeight = lines.isEmpty ? 0 : CGFloat(lines.count) * Self.rowHeight + 13
        let boxHeight = textHeight + 34, height = boxHeight + listHeight

        scroll.frame = NSRect(x: Self.side, y: listHeight + 17, width: textWidth, height: textHeight)
        sendButton.frame = NSRect(x: Self.width - 46, y: listHeight + 13, width: 30, height: 30)
        sendButton.isEnabled = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        sendButton.contentTintColor = sendButton.isEnabled ? .controlAccentColor : .tertiaryLabelColor
        divider.isHidden = lines.isEmpty
        divider.frame = NSRect(x: Self.side, y: listHeight - 1, width: Self.width - Self.side * 2, height: 1)

        rows.forEach { $0.removeFromSuperview() }
        rows = lines.enumerated().map { i, text in
            let row = SuggestionRow(
                text: text, selected: notice == nil && i == selected, plain: notice != nil,
                key: notice != nil ? nil : i == selected ? "↩" : selected == nil && i == 0 ? "⇥" : nil) { [weak self] in self?.accept(i) }
            row.frame = NSRect(x: 8, y: listHeight - 7 - CGFloat(i + 1) * Self.rowHeight, width: Self.width - 16, height: Self.rowHeight)
            background.addSubview(row)
            return row
        }
        panel.setFrame(NSRect(x: panel.frame.minX, y: top - height, width: Self.width, height: height), display: true)
        panel.invalidateShadow()
        textView.needsDisplay = true
    }

    private static func roundedMask(radius r: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: r * 2 + 1, height: r * 2 + 1), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        image.resizingMode = .stretch
        return image
    }

    // MARK: Snapshot

    /// Render offscreen for `prose snapshot --composer`.
    public func renderForSnapshot(text: String, suggestions: [String], picked: Int? = nil) -> NSImage? {
        textView.string = text
        self.suggestions = suggestions
        selected = picked
        layout()
        background.layoutSubtreeIfNeeded()
        guard let rep = background.bitmapImageRepForCachingDisplay(in: background.bounds) else { return nil }
        background.cacheDisplay(in: background.bounds, to: rep)
        let image = NSImage(size: background.bounds.size)
        image.addRepresentation(rep)
        return image
    }
}

/// Text view with a placeholder, and the edit shortcuts an app without an Edit menu lacks.
final class ComposerTextView: NSTextView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        ("Write a prompt" as NSString).draw(at: .zero, withAttributes: [
            .font: font ?? .systemFont(ofSize: 18), .foregroundColor: NSColor.labelColor.withAlphaComponent(0.5),
        ])
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags == .command || flags == [.command, .shift] else { return super.performKeyEquivalent(with: event) }
        switch (event.charactersIgnoringModifiers?.lowercased(), flags == .command) {
        case ("a", true): selectAll(nil)
        case ("c", true): copy(nil)
        case ("x", true): cut(nil)
        case ("v", true): pasteAsPlainText(nil)
        case ("z", true): undoManager?.undo()
        case ("z", false): undoManager?.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

private final class SuggestionRow: NSView {
    private let action: () -> Void
    private let plain: Bool

    init(text: String, selected: Bool, plain: Bool, key hint: String?, action: @escaping () -> Void) {
        self.action = action
        self.plain = plain
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        if selected { layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 14)
        label.textColor = selected ? .labelColor : .labelColor.withAlphaComponent(0.72)
        label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(x: 10, y: 7, width: ComposerPanel.width - 16 - 54, height: 18)
        addSubview(label)
        if let hint {
            let key = NSTextField(labelWithString: hint)
            key.font = .systemFont(ofSize: 13)
            key.textColor = .secondaryLabelColor
            key.frame = NSRect(x: ComposerPanel.width - 16 - 32, y: 7, width: 22, height: 18)
            addSubview(key)
        }
        if !plain {
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel("Add: \(text)")
        }
    }

    required init?(coder: NSCoder) { nil }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) { if !plain { action() } }
    override func accessibilityPerformPress() -> Bool { action(); return true }
}
#endif
