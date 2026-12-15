#if canImport(AppKit)
import AppKit
import Carbon.HIToolbox

/// Live Coach controller: polls the focused field of allowed apps, waits for a
/// typing pause, asks the coach backend for a stronger draft, and shows it in a
/// panel that never takes focus.
///
/// Why polling and not `AXObserver` value-changed notifications: terminals and
/// many Electron apps never post them. A 0.4 s poll of one element is cheap
/// and works everywhere AX exposes a value.
@MainActor
public final class LiveCoach {
    private var config: ProseConfig
    private var rewriter: Rewriting
    private var detector: TypingPauseDetector
    private let panel = CoachPanelPresenter()
    private var timer: Timer?
    private var applyTrigger: HotkeyTrigger?

    /// Increments whenever a request or a shown suggestion becomes stale.
    private var generation = 0
    private var inFlight: Task<Void, Never>?
    /// The draft being coached or shown, and the field it came from.
    private var activeDraft: String?
    private var activeField: FocusedField?
    private var activeReplaces = false
    /// Suggestions Prose produced recently. A draft equal to one of these is
    /// the user pasting or applying a suggestion, so it is never coached.
    private var ownTexts: [String] = []

    /// Called with true while a coaching request runs (menu-bar icon feedback).
    public var onBusy: ((Bool) -> Void)?

    public init(config: ProseConfig) {
        self.config = config
        self.rewriter = LiveCoach.makeCoachRewriter(config)
        self.detector = TypingPauseDetector(pause: config.coach.pauseSeconds, minCharacters: config.coach.minCharacters)
        panel.onApply = { [weak self] in self?.apply() }
        panel.onCopy = { [weak self] in self?.copy() }
        panel.onDismiss = { [weak self] in self?.retract(reason: "dismissed") }
    }

    public var isRunning: Bool { timer != nil }

    private static func makeCoachRewriter(_ config: ProseConfig) -> Rewriting {
        makeRewriter(config: config.coachBackendConfig(keyLookup: { ConfigLoader.resolveKey(for: $0) }))
    }

    public func start() {
        guard timer == nil else { return }
        let backend = config.coachBackendConfig(keyLookup: { _ in nil })
        Log.write("coach: started — provider=\(backend.provider.rawValue) model=\(backend.model) pause=\(config.coach.pauseSeconds)s apps=\(config.coach.allowedApps.count)")
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        retract(reason: "stopped")
        detector.reset()
        Log.write("coach: stopped")
    }

    /// Apply new settings. Starts or stops the coach to match `coach.enabled`.
    public func update(config: ProseConfig) {
        self.config = config
        rewriter = LiveCoach.makeCoachRewriter(config)
        detector = TypingPauseDetector(pause: config.coach.pauseSeconds, minCharacters: config.coach.minCharacters)
        retract(reason: "settings changed")
        if config.coach.enabled { start() } else if isRunning { stop() }
    }

    // MARK: Polling

    private func tick() {
        guard Permissions.isAccessibilityTrusted,
              let app = NSWorkspace.shared.frontmostApplication else { return }
        // Prose itself in front (Preferences window): leave state alone.
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier { return }

        let coach = config.coach
        guard coach.isAllowed(app.bundleIdentifier) else { leaveField(); return }
        let terminal = coach.isTerminal(app.bundleIdentifier)
        guard let field = FocusedFieldReader.read(app: app, visibleOnly: terminal), !field.isSecure else {
            leaveField()
            return
        }

        let draft = DraftExtractor.extract(
            value: field.value, caret: field.caret, terminal: terminal, maxCharacters: coach.maxCharacters)

        // Typing resumed, or focus moved: the suggestion no longer fits.
        if let active = activeDraft, draft?.text != active || field.identity != activeField?.identity {
            retract(reason: "draft changed")
        }

        if let text = draft?.text, ownTexts.contains(text) {
            detector.acknowledge(text)
            return
        }

        guard let ready = detector.observe(draft: draft?.text, field: field.identity, at: Date()),
              let draft else { return }
        request(ready, field: field, replaces: draft.isWholeValue && !terminal, terminal: terminal)
    }

    private func leaveField() {
        detector.reset()
        if activeDraft != nil { retract(reason: "left field") }
    }

    // MARK: Request

    private func request(_ draft: String, field: FocusedField, replaces: Bool, terminal: Bool) {
        retract(reason: nil)
        generation += 1
        let gen = generation
        activeDraft = draft
        activeField = field
        activeReplaces = replaces

        let context = CoachContext(
            appName: field.appName, bundleID: field.bundleID,
            windowTitle: field.windowTitle, isTerminal: terminal)
        let message = CoachRequest.message(draft: draft, context: context)
        let rewriter = self.rewriter
        Log.write("coach: pause in \(field.bundleID) — \(draft.count) chars → requesting")
        onBusy?(true)

        inFlight = Task { [weak self] in
            let started = Date()
            let result: Result<String, Error> = await Task.detached {
                do { return .success(try await rewriter.rewrite(message)) } catch { return .failure(error) }
            }.value
            self?.deliver(result, generation: gen, draft: draft, elapsed: Date().timeIntervalSince(started))
        }
    }

    private func deliver(_ result: Result<String, Error>, generation gen: Int, draft: String, elapsed: TimeInterval) {
        guard gen == generation else { return }  // stale: the user kept typing
        inFlight = nil
        onBusy?(false)
        let ms = Int(elapsed * 1000)

        switch result {
        case .failure(let error):
            Log.write("coach: FAILED after \(ms)ms — \(error.localizedDescription)")
            activeDraft = nil
        case .success(let raw):
            guard case .improved(let intent, let missing, let text)? = CoachSuggestion.parse(raw),
                  text != draft else {
                Log.write("coach: no change (\(ms)ms)")
                activeDraft = nil
                return
            }
            Log.write("coach: suggestion ready (\(ms)ms, \(text.count) chars)")
            show(intent: intent, missing: missing, text: text)
        }
    }

    // MARK: Panel

    private func show(intent: String?, missing: String?, text: String) {
        guard let field = activeField else { return }
        let m = panel.model
        m.appName = field.appName
        m.intent = intent
        m.missing = missing
        m.suggestion = text
        m.canReplace = activeReplaces
        m.applyLabel = config.coach.applyHotkey.label
        panel.show(near: FocusedFieldReader.caretRect(of: field))

        let trigger = HotkeyTrigger(config: config.coach.applyHotkey)
        trigger.start { [weak self] in self?.apply() }
        applyTrigger = trigger
    }

    /// Drop the in-flight request and the visible suggestion.
    private func retract(reason: String?) {
        if inFlight != nil {
            inFlight?.cancel()
            inFlight = nil
            onBusy?(false)
        }
        generation += 1
        if let reason, activeDraft != nil { Log.write("coach: retracted (\(reason))") }
        activeDraft = nil
        applyTrigger?.stop()
        applyTrigger = nil
        panel.hide()
    }

    private func remember(_ text: String) {
        ownTexts.append(text)
        if ownTexts.count > 5 { ownTexts.removeFirst() }
    }

    // MARK: Actions

    private func apply() {
        let text = panel.model.suggestion
        guard !text.isEmpty, let field = activeField else { return }
        guard activeReplaces else { copy(); return }

        remember(text)
        Pasteboard.setString(text)
        retract(reason: nil)
        Log.write("coach: applied to \(field.bundleID) (⌘A ⌘V)")
        // The source app kept focus (the panel never takes it); activate anyway
        // in case a click moved it. Select the field's text, then paste.
        NSRunningApplication(processIdentifier: field.pid)?.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            Keyboard.postCombo(CGKeyCode(kVK_ANSI_A))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                Keyboard.postComboV()
            }
        }
    }

    /// Terminals and long documents: replacing in place is unsafe (⌘A selects
    /// the whole screen or document), so the suggestion goes to the clipboard.
    private func copy() {
        let text = panel.model.suggestion
        guard !text.isEmpty else { return }
        remember(text)
        Pasteboard.setString(text)
        panel.model.status = activeReplaces ? "Copied" : "Copied — clear the box, then ⌘V"
        Log.write("coach: copied suggestion (\(text.count) chars)")
        applyTrigger?.stop()
        applyTrigger = nil
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.panel.hide()
        }
    }
}
#endif
