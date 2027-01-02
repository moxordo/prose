#if canImport(AppKit)
import AppKit

/// The popup: a text box, what Prose understood, what would improve the draft, and one better version on request.
///
/// The panel takes the keyboard without activating Prose, like Spotlight. The app
/// you came from stays in front, so Return can paste straight into it.
@MainActor
public final class ComposerPanel: NSObject, NSTextViewDelegate, NSWindowDelegate {
    static let width: CGFloat = 620
    private static let side: CGFloat = 18
    /// Long text gets smaller, so that the popup stays a popup.
    private static func font(for text: String) -> NSFont { .systemFont(ofSize: text.count > 220 ? 15 : 18) }

    private var suggester: ComposerSuggesting
    private var showsSuggestions: Bool
    private let panel: KeyablePanel
    private let background = NSVisualEffectView()
    private let scroll = NSScrollView()
    let textView = ComposerTextView()
    private let previewScroll = NSScrollView(), previewText = NSTextView()
    private let sendButton = NSButton()
    private let divider = NSBox()
    private var rows: [NSView] = []

    private(set) var reading: PromptReading?
    /// The box shows the better version, and Return sends it. Only ↓ or a click turns
    /// this on, so Return never sends a prompt that you have not seen.
    private(set) var previewing = false
    private var pause: Timer?
    private var request: Task<Void, Never>?
    private var asked = ""
    private var notice: String?
    private enum Phase { case idle, reading, stale, failed }
    private var phase = Phase.idle
    /// The app behind the popup.
    private var app: NSRunningApplication?
    private var recent: [String: [String]] = [:]
    private(set) var windowText: String?
    private var readingWindow = false, windowFailed = false
    /// Reads the window behind the popup. Replaced in tests.
    var readWindow: (NSRunningApplication) async -> String? = { await WindowText.read($0) }
    private var better: String? { phase == .idle ? reading?.better : nil }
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
        let front = NSWorkspace.shared.frontmostApplication
        app = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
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
        schedule()
    }

    /// The draft stays, so closing by accident loses nothing.
    public func hide() {
        pause?.invalidate()
        request?.cancel()
        request = nil
        asked = ""
        notice = nil
        previewing = false
        reading = nil
        phase = .idle
        // Window text lasts for one opening of the popup.
        windowText = nil
        readingWindow = false
        windowFailed = false
        suggester.release()
        panel.orderOut(nil)
    }

    public func windowDidResignKey(_ notification: Notification) { if isVisible { hide() } }

    func send() {
        var text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if previewing, let better { text = better }
        let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        recent[bundle] = Array(((recent[bundle] ?? []) + [text]).suffix(3))
        panel.orderOut(nil)
        let pasted = deliver(text)
        Log.write("composer: \(pasted ? "pasted" : "copied") \(text.count) chars → \(bundle)")
        textView.string = ""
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

    // MARK: Reading the draft

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    public func textDidChange(_ notification: Notification) {
        notice = nil
        previewing = false
        asked = ""
        request?.cancel()
        // The old reading stays in place, dimmed, until the new one arrives. Its prompts
        // replace an older draft, so they cannot be used.
        if trimmed.count < PromptReader.minDraft { reading = nil }
        phase = reading == nil ? .idle : .stale
        layout()
        schedule()
    }

    private func schedule() {
        pause?.invalidate()
        guard showsSuggestions else { return }
        pause = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.ask() }
        }
    }

    private func ask() {
        let text = trimmed
        guard isVisible, showsSuggestions, !textView.hasMarkedText(), text.count >= PromptReader.minDraft, text != asked else { return }
        asked = text
        request?.cancel()
        phase = reading == nil ? .reading : .stale
        previewing = false
        layout()
        let context = PromptContext(app: app?.localizedName, recent: recent[app?.bundleIdentifier ?? ""] ?? [], window: windowText)
        let suggester = self.suggester, started = Date()
        request = Task { [weak self] in
            do {
                let result = try await suggester.read(text, context: context)
                guard let self, !Task.isCancelled, self.trimmed == text else { return }
                let scores = PromptReading.Criterion.allCases.map { String(result.levels[$0] ?? 0) }.joined()
                Log.write("composer: scores \(scores), better=\(result.better != nil) in \(Int(Date().timeIntervalSince(started) * 1000))ms")
                self.reading = result
                self.phase = .idle
            } catch {
                guard let self, !Task.isCancelled, self.trimmed == text else { return }
                Log.write("composer: reading FAILED — \(error.localizedDescription)")
                self.reading = nil
                self.phase = .failed
            }
            self?.layout()
        }
    }

    /// Puts the better version in the box in place of the draft, to edit it.
    func accept() {
        guard let better else { return }
        // Through the text system and apart from the typing, so ⌘Z brings the draft back.
        textView.breakUndoCoalescing()
        textView.insertText(better, replacementRange: NSRange(location: 0, length: (draft as NSString).length))
        textView.scrollToEndOfDocument(nil)
    }

    func setPreview(_ on: Bool) {
        previewing = on && better != nil
        layout()
        if previewing { previewText.scroll(.zero) }
    }

    /// One screen up or down in a long preview. False at the end.
    private func scrollPreview(by direction: CGFloat) -> Bool {
        let clip = previewScroll.contentView, end = max(0, previewText.frame.height - clip.bounds.height)
        let y = min(max(0, clip.bounds.minY + direction * clip.bounds.height * 0.8), end)
        guard abs(y - clip.bounds.minY) > 1 else { return false }
        clip.scroll(to: NSPoint(x: 0, y: y))
        previewScroll.reflectScrolledClipView(clip)
        return true
    }

    private var canReadWindow: Bool { app != nil && !WindowText.isBlocked(app?.bundleIdentifier) && Permissions.isAccessibilityTrusted }

    /// ⌘L: give Prose the text of the window behind the popup, or take it back.
    func toggleWindow() {
        guard let app, !WindowText.isBlocked(app.bundleIdentifier), !readingWindow else { return }
        if windowText != nil {
            windowText = nil
            askAgain()
            return
        }
        readingWindow = true
        windowFailed = false
        layout()
        Task { [weak self] in
            guard let text = await self?.readWindow(app) else {
                self?.windowDone(nil, app)
                return
            }
            self?.windowDone(text, app)
        }
    }

    private func windowDone(_ text: String?, _ from: NSRunningApplication) {
        // Closed in the meantime: forget the text.
        guard readingWindow, isVisible, from == app else { return }
        readingWindow = false
        windowFailed = text == nil
        windowText = text
        Log.write("composer: window \(text.map { "read, \($0.count) chars" } ?? "not readable") ← \(from.bundleIdentifier ?? "?")")
        text == nil ? layout() : askAgain()
    }

    private func askAgain() {
        asked = ""
        layout()
        ask()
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
        case #selector(NSResponder.insertTab(_:)): accept()
        case #selector(NSResponder.moveDown(_:)) where previewing: _ = scrollPreview(by: 1)
        case #selector(NSResponder.moveUp(_:)) where previewing: if !scrollPreview(by: -1) { setPreview(false) }
        case #selector(NSResponder.moveDown(_:)) where atEnd && better != nil: setPreview(true)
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
        textView.font = Self.font(for: "")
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
        textView.onReadWindow = { [weak self] in self?.toggleWindow() }
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        background.addSubview(scroll)

        // Not selectable, so a click cannot take the keyboard from the box.
        previewText.isEditable = false
        previewText.isSelectable = false
        previewText.drawsBackground = false
        previewText.textContainerInset = .zero
        previewText.textContainer?.lineFragmentPadding = 0
        previewText.textContainer?.widthTracksTextView = true
        previewText.isVerticallyResizable = true
        previewText.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        previewText.autoresizingMask = .width
        previewText.setAccessibilityLabel("Better version")
        previewScroll.documentView = previewText
        previewScroll.drawsBackground = false
        previewScroll.hasVerticalScroller = true
        previewScroll.autohidesScrollers = true
        previewScroll.scrollerStyle = .overlay
        background.addSubview(previewScroll)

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
        if !textView.hasMarkedText() { textView.font = Self.font(for: draft) }
        let shown = previewing ? previewText : textView
        if previewing, let reading, let better = reading.better {
            let text = NSMutableAttributedString(string: better, attributes: [.font: Self.font(for: better), .foregroundColor: NSColor.labelColor])
            for range in reading.added { text.addAttribute(.backgroundColor, value: NSColor.controlAccentColor.withAlphaComponent(0.35), range: range) }
            previewText.textStorage?.setAttributedString(text)
        }
        // Transparent, not hidden: a hidden view loses the keyboard.
        scroll.alphaValue = previewing ? 0 : 1
        previewScroll.isHidden = !previewing
        let font = shown.font ?? Self.font(for: "")
        var textHeight = ceil(font.boundingRectForFont.height)
        if let container = shown.textContainer, let manager = shown.layoutManager {
            shown.setFrameSize(NSSize(width: textWidth, height: shown.frame.height))
            manager.ensureLayout(for: container)
            // Whole lines only, so the top line is never cut in half.
            let line = manager.defaultLineHeight(for: font)
            textHeight = min(max(textHeight, ceil(manager.usedRect(for: container).height)), line * (previewing ? 16 : 7))
        }
        rows.forEach { $0.removeFromSuperview() }
        rows = makeRows()
        let listHeight = rows.isEmpty ? 0 : rows.reduce(13) { $0 + $1.frame.height }
        let boxHeight = textHeight + 34, height = boxHeight + listHeight

        scroll.frame = NSRect(x: Self.side, y: listHeight + 17, width: textWidth, height: textHeight)
        previewScroll.frame = scroll.frame
        sendButton.frame = NSRect(x: Self.width - 46, y: listHeight + 13, width: 30, height: 30)
        sendButton.isEnabled = !trimmed.isEmpty
        sendButton.contentTintColor = sendButton.isEnabled ? .controlAccentColor : .tertiaryLabelColor
        divider.isHidden = rows.isEmpty
        divider.frame = NSRect(x: Self.side, y: listHeight - 1, width: Self.width - Self.side * 2, height: 1)
        var y = listHeight - 7
        for row in rows {
            y -= row.frame.height
            row.setFrameOrigin(NSPoint(x: 8, y: y))
            background.addSubview(row)
        }
        panel.setFrame(NSRect(x: panel.frame.minX, y: top - height, width: Self.width, height: height), display: true)
        panel.invalidateShadow()
        textView.needsDisplay = true
    }

    private func makeRows() -> [NSView] {
        if let notice { return [InfoRow(NSAttributedString(string: notice, attributes: InfoRow.main))] }
        guard let reading else {
            switch phase {
            case .reading: return [InfoRow(NSAttributedString(string: "Reading your prompt…", attributes: InfoRow.dim))]
            case .failed: return [InfoRow(NSAttributedString(string: "Prose could not check this. You can still send it.", attributes: InfoRow.dim))]
            default: return []
            }
        }
        let goal = NSMutableAttributedString(string: "Goal  ", attributes: InfoRow.dim)
        goal.append(NSAttributedString(string: reading.goal, attributes: InfoRow.main))
        if let unclear = reading.unclear {
            let extra = NSAttributedString(string: "   Unclear: \(unclear)", attributes: InfoRow.dim)
            // Half a remark helps nobody: all of it, or none.
            if goal.size().width + extra.size().width < Self.width - 44 { goal.append(extra) }
        }
        var rows: [NSView] = previewing ? [] : [InfoRow(goal)]
        rows += reading.weak.map { FixRow($0, level: reading.levels[$0] ?? 0, fix: reading.fixes[$0]) }

        var left: [NSButton] = []
        if previewing {
            left = [link("↩ Send this", #selector(sendClicked)), link("⇥ Edit it", #selector(acceptClicked)), link("↑ Back to yours", #selector(backClicked))]
        } else if reading.better != nil {
            left = [link("↓ See the better version", #selector(previewClicked), strong: true)]
        }
        let note = reading.isGood ? "✓ Good to send" : reading.better != nil ? nil
            : draft.count > PromptReader.maxRewrite ? "Long draft: scores only" : "No better version this time"
        rows.append(FooterRow(note: note, left: left, right: previewing ? nil : windowButton()))
        if phase == .stale { rows.forEach { $0.alphaValue = 0.45 } }
        return rows
    }

    private func link(_ title: String, _ action: Selector, strong: Bool = false, on: Bool = false) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.isBordered = false
        button.refusesFirstResponder = true
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: strong ? .semibold : .regular),
            .foregroundColor: on ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(strong ? 1 : 0.72),
        ])
        button.sizeToFit()
        return button
    }

    @objc private func previewClicked() { setPreview(true) }
    @objc private func backClicked() { setPreview(false) }
    @objc private func acceptClicked() { accept() }

    private func windowButton() -> NSButton? {
        guard canReadWindow || snapshotApp != nil else { return nil }
        let name = snapshotApp ?? app?.localizedName ?? "window"
        let title = readingWindow ? "Reading \(name)…" : windowText != nil ? "✓ Using \(name)  ⌘L" : windowFailed ? "Could not read \(name)" : "Read \(name)  ⌘L"
        let button = link(title, #selector(windowClicked), on: windowText != nil)
        button.toolTip = windowText != nil
            ? "Prose sent this window's text to your model. Click to stop using it."
            : "Send the text of this window to your model, so Prose knows what you mean."
        button.sizeToFit()
        return button
    }

    @objc private func windowClicked() { toggleWindow() }
    private var snapshotApp: String?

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
    public func renderForSnapshot(text: String, reading: PromptReading?, preview: Bool = false, app: String? = nil, usingWindow: Bool = false) -> NSImage? {
        textView.string = text
        self.reading = reading
        previewing = preview && reading?.better != nil
        snapshotApp = app
        windowText = usingWindow ? "…" : nil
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
    var onReadWindow: (() -> Void)?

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
        case ("l", true): onReadWindow?()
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

/// One line of text that is not an action.
private final class InfoRow: NSView {
    static let main: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor]
    static let dim: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor.withAlphaComponent(0.6)]
    static let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor.withAlphaComponent(0.72)]
    static let weak: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.systemOrange]

    init(_ text: NSAttributedString) {
        let width = ComposerPanel.width - 16
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        let label = NSTextField(labelWithAttributedString: text)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = text.string
        label.frame = NSRect(x: 10, y: 5, width: width - 20, height: 18)
        addSubview(label)
    }

    required init?(coder: NSCoder) { nil }
}

/// One weak score, and what the better version does about it.
private final class FixRow: NSView {
    init(_ criterion: PromptReading.Criterion, level: Int, fix: String?) {
        let width = ComposerPanel.width - 16
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 26))
        func add(_ text: String, x: CGFloat, width: CGFloat, _ attributes: [NSAttributedString.Key: Any]) {
            let label = NSTextField(labelWithAttributedString: NSAttributedString(string: text, attributes: attributes))
            label.lineBreakMode = .byTruncatingTail
            label.toolTip = text
            label.frame = NSRect(x: x, y: 4, width: width, height: 18)
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        add(criterion.rawValue, x: 10, width: 72, InfoRow.dim)
        add(String(repeating: "●", count: level) + String(repeating: "○", count: 3 - level), x: 84, width: 48, level == 1 ? InfoRow.weak : InfoRow.small)
        if let fix { add(fix, x: 138, width: width - 148, InfoRow.main) }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(criterion.rawValue), \(level) of 3. \(fix ?? "")")
    }

    required init?(coder: NSCoder) { nil }
}

/// The keys you can press now.
private final class FooterRow: NSView {
    init(note: String?, left: [NSButton], right: NSButton?) {
        let width = ComposerPanel.width - 16
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 30))
        var x: CGFloat = 10
        if let note {
            let label = NSTextField(labelWithAttributedString: NSAttributedString(string: note, attributes: InfoRow.small))
            label.setFrameOrigin(NSPoint(x: x - 2, y: 13 - label.frame.height / 2))
            addSubview(label)
            x = label.frame.maxX + 16
        }
        for button in left {
            button.setFrameOrigin(NSPoint(x: x, y: 13 - button.frame.height / 2))
            addSubview(button)
            x = button.frame.maxX + 18
        }
        if let right {
            right.setFrameOrigin(NSPoint(x: width - 10 - right.frame.width, y: 13 - right.frame.height / 2))
            addSubview(right)
        }
    }

    required init?(coder: NSCoder) { nil }
}
#endif
