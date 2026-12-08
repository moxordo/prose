import Foundation

// Live Coach: watch the focused text field (via Accessibility, never raw
// keystrokes), wait for a typing pause, and suggest a stronger version of the
// draft — usually a prompt for an AI assistant.
//
// Everything in this file is pure and platform-neutral so it runs headlessly in
// unit tests and `prose coach-test`. The AppKit side (field reading, panel,
// timer) lives in FocusedField.swift / CoachPanel.swift / LiveCoach.swift.

// MARK: - Configuration

/// Settings for the Live Coach. Stored under `"coach"` in config.json.
public struct CoachConfig: Codable, Sendable, Equatable {
    /// Off by default: the coach reads text fields continuously, so it is opt-in.
    public var enabled: Bool
    /// Backend for coaching. nil = same provider as rewrites. A fast backend
    /// (Claude API + haiku, or a small Ollama model) suits per-pause calls far
    /// better than the CLI backends, which spawn a process per request.
    public var provider: LLMProvider?
    /// Model for coaching. nil = the rewrite model (same provider) or the
    /// coach provider's default model (different provider).
    public var model: String?
    /// Seconds without a change in the draft before the coach runs.
    public var pauseSeconds: Double
    /// Drafts shorter than this are ignored.
    public var minCharacters: Int
    /// The most text sent to the model; longer fields send a window that ends
    /// at the caret.
    public var maxCharacters: Int
    /// Bundle IDs the coach may read. Nothing outside this list is ever read.
    public var allowedApps: [String]
    /// Bundle IDs treated as terminals: only the Claude Code prompt box is
    /// read, never the scrollback.
    public var terminalApps: [String]
    /// nil = the built-in coach prompt (so prompt improvements ship with
    /// updates instead of being frozen into config.json).
    public var systemPrompt: String?
    /// Global hotkey that applies the visible suggestion. Registered only while
    /// a suggestion is on screen.
    public var applyHotkey: HotkeyConfig

    public init(
        enabled: Bool = false,
        provider: LLMProvider? = nil,
        model: String? = nil,
        pauseSeconds: Double = 1.5,
        minCharacters: Int = 25,
        maxCharacters: Int = 4000,
        allowedApps: [String] = CoachConfig.defaultAllowedApps,
        terminalApps: [String] = CoachConfig.defaultTerminalApps,
        systemPrompt: String? = nil,
        applyHotkey: HotkeyConfig = CoachConfig.defaultApplyHotkey
    ) {
        self.enabled = enabled
        self.provider = provider
        self.model = model
        self.pauseSeconds = pauseSeconds
        self.minCharacters = minCharacters
        self.maxCharacters = maxCharacters
        self.allowedApps = allowedApps
        self.terminalApps = terminalApps
        self.systemPrompt = systemPrompt
        self.applyHotkey = applyHotkey
    }

    public static let `default` = CoachConfig()

    public static let defaultTerminalApps = [
        "com.mitchellh.ghostty",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
    ]

    /// Where prompts and messages get written. Browsers are left out on
    /// purpose: add them yourself if you want the coach on web pages.
    public static let defaultAllowedApps = defaultTerminalApps + [
        "com.anthropic.claudefordesktop",
        "com.openai.chat",
        "com.tinyspeck.slackmacgap",
        "com.linear",
        "notion.id",
        "com.apple.Notes",
        "com.apple.TextEdit",
    ]

    // kVK_Return == 36; cmdKey | optionKey == 2304.
    public static let defaultApplyHotkey = HotkeyConfig(keyCode: 36, modifiers: 2304, label: "⌥⌘↩")

    private enum CodingKeys: String, CodingKey {
        case enabled, provider, model, pauseSeconds, minCharacters, maxCharacters
        case allowedApps, terminalApps, systemPrompt, applyHotkey
    }

    /// Lenient: every field is optional in JSON.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CoachConfig.default
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        provider = try c.decodeIfPresent(LLMProvider.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        pauseSeconds = try c.decodeIfPresent(Double.self, forKey: .pauseSeconds) ?? d.pauseSeconds
        minCharacters = try c.decodeIfPresent(Int.self, forKey: .minCharacters) ?? d.minCharacters
        maxCharacters = try c.decodeIfPresent(Int.self, forKey: .maxCharacters) ?? d.maxCharacters
        allowedApps = try c.decodeIfPresent([String].self, forKey: .allowedApps) ?? d.allowedApps
        terminalApps = try c.decodeIfPresent([String].self, forKey: .terminalApps) ?? d.terminalApps
        systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt)
        applyHotkey = try c.decodeIfPresent(HotkeyConfig.self, forKey: .applyHotkey) ?? d.applyHotkey
    }

    public func isAllowed(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return allowedApps.contains(bundleID)
    }

    public func isTerminal(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return terminalApps.contains(bundleID)
    }

    /// The coaching instruction. The output format is fixed so
    /// `CoachSuggestion.parse` can split notes from the improved text.
    public static let defaultSystemPrompt = """
        You are a writing coach. The user is drafting text in another app, and you \
        see the draft at a pause in their typing. Most drafts are prompts for an AI \
        assistant (Claude Code, Claude, ChatGPT, Codex). Some are messages, issues, \
        or notes. Infer which from the app, the window title, and the text.

        The draft may be unfinished. Infer what the writer wants to get, then write \
        the version of the draft most likely to get it.

        For a prompt to an AI assistant, a strong version states:
        - the goal, and why it matters when that is not obvious;
        - the context the assistant cannot see (systems, files, constraints, prior attempts);
        - the expected output, or what "done" looks like;
        - what to avoid, when that matters.
        For any other text: clear, concise, and in the register of the app.

        Never invent facts, names, files, or requirements the draft does not imply. \
        When a key detail is missing, insert a short question in square brackets, \
        such as [which environment?]. Keep the writer's language and voice. Keep \
        code, file paths, URLs, and @mentions verbatim. Add nothing that does not \
        help; a short draft can stay short.

        If the draft is already clear and complete for its purpose, reply with \
        exactly: LGTM

        Otherwise reply in exactly this format, with no other text:
        INTENT: <one line: what the writer is trying to get>
        MISSING: <one line: the most important gaps you filled or flagged>
        ---
        <the improved draft, ready to send as-is>
        """
}

// MARK: - Backend config

public extension ProseConfig {
    /// The config the coach hands to `makeRewriter`: the coach prompt, the
    /// user's Rules (hard constraints still apply), no Preferences (they target
    /// copy-editing, e.g. "shorter is better"), and the coach backend if set.
    func coachBackendConfig(keyLookup: (LLMProvider) -> String?) -> ProseConfig {
        var c = self
        if let p = coach.provider, p != provider {
            c.provider = p
            c.apiKey = keyLookup(p)
            c.model = (coach.model?.isEmpty == false) ? coach.model! : p.defaultModel
        } else if let m = coach.model, !m.isEmpty {
            c.model = m
        }
        c.systemPrompt = coach.systemPrompt ?? CoachConfig.defaultSystemPrompt
        c.preferences = []
        return c
    }
}

// MARK: - The request

/// Where the draft lives. Sent to the model so it can infer the register.
public struct CoachContext: Sendable, Equatable {
    public var appName: String
    public var bundleID: String
    public var windowTitle: String
    public var isTerminal: Bool

    public init(appName: String, bundleID: String, windowTitle: String = "", isTerminal: Bool = false) {
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.isTerminal = isTerminal
    }
}

public enum CoachRequest {
    /// The user message: context lines, then the draft between fences.
    public static func message(draft: String, context: CoachContext) -> String {
        var lines = ["App: \(context.appName) (\(context.bundleID))"]
        if !context.windowTitle.isEmpty { lines.append("Window: \(context.windowTitle)") }
        if context.isTerminal { lines.append("Field: the prompt box of a terminal AI agent (likely Claude Code)") }
        lines.append("Draft:")
        lines.append("<<<")
        lines.append(draft)
        lines.append(">>>")
        return lines.joined(separator: "\n")
    }
}

// MARK: - The response

public enum CoachSuggestion: Equatable, Sendable {
    /// The model judged the draft good enough.
    case noChange
    case improved(intent: String?, missing: String?, text: String)

    public var improvedText: String? {
        if case .improved(_, _, let text) = self { return text }
        return nil
    }

    /// Parse the model's reply. Tolerates a missing header, code fences around
    /// the body, and stray whitespace. Returns nil for an empty reply.
    public static func parse(_ raw: String) -> CoachSuggestion? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.uppercased().hasPrefix("LGTM") && trimmed.count < 40 { return .noChange }

        let lines = trimmed.components(separatedBy: "\n")
        var intent: String?
        var missing: String?
        var bodyLines = lines

        if let sep = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            for line in lines[..<sep] {
                let l = line.trimmingCharacters(in: .whitespaces)
                if let v = value(of: "INTENT:", in: l) { intent = v }
                if let v = value(of: "MISSING:", in: l) { missing = v }
            }
            bodyLines = Array(lines[(sep + 1)...])
        }

        var body = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        body = stripFence(body)
        guard !body.isEmpty else { return nil }
        if body.uppercased() == "LGTM" { return .noChange }
        return .improved(intent: intent, missing: missing, text: body)
    }

    private static func value(of key: String, in line: String) -> String? {
        guard line.uppercased().hasPrefix(key) else { return nil }
        let v = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? nil : v
    }

    private static func stripFence(_ s: String) -> String {
        guard s.hasPrefix("```"), s.hasSuffix("```"), s.count > 6 else { return s }
        var lines = s.components(separatedBy: "\n")
        guard lines.count >= 2 else { return s }
        lines.removeFirst()
        lines.removeLast()
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Pause detection

/// Decides when a draft is ready for coaching: the text changed, then stayed
/// unchanged for `pause` seconds. Fed by polling, so it works in apps that never
/// post AX value-changed notifications (terminals, many Electron apps).
///
/// Rules:
/// - Focusing a field sets a baseline. Text already there is not "typing".
/// - The same draft is coached at most once.
/// - `acknowledge` marks text Prose wrote itself, so applying a suggestion does
///   not trigger coaching of the suggestion.
public struct TypingPauseDetector: Sendable {
    public var pause: TimeInterval
    public var minCharacters: Int

    private var field: Int?
    private var lastDraft: String?
    private var lastChange: Date?
    private var lastCoached: String?

    public init(pause: TimeInterval, minCharacters: Int) {
        self.pause = pause
        self.minCharacters = minCharacters
    }

    /// Feed one observation. Returns the draft when it is ready for coaching.
    public mutating func observe(draft: String?, field: Int?, at now: Date) -> String? {
        guard let draft, let field else { reset(); return nil }

        if field != self.field {
            // New field: take a baseline, do not treat existing text as typing.
            self.field = field
            lastDraft = draft
            lastChange = nil
            lastCoached = nil
            return nil
        }

        if draft != lastDraft {
            lastDraft = draft
            lastChange = now
            return nil
        }

        guard let changed = lastChange, now.timeIntervalSince(changed) >= pause else { return nil }
        lastChange = nil
        guard draft != lastCoached,
              draft.trimmingCharacters(in: .whitespacesAndNewlines).count >= minCharacters else { return nil }
        lastCoached = draft
        return draft
    }

    /// The field now holds `text` because Prose wrote it. Do not coach it.
    public mutating func acknowledge(_ text: String) {
        lastDraft = text
        lastCoached = text
        lastChange = nil
    }

    public mutating func reset() {
        field = nil
        lastDraft = nil
        lastChange = nil
        lastCoached = nil
    }
}

// MARK: - Draft extraction

public struct Draft: Equatable, Sendable {
    public var text: String
    /// True when `text` is the field's entire value, so the whole field can be
    /// replaced. False for a window of a long document or a terminal prompt box.
    public var isWholeValue: Bool
}

public enum DraftExtractor {
    /// Pick the part of a field's value worth coaching.
    /// - Regular fields: the whole value, or a window ending at the caret when
    ///   the value is longer than `maxCharacters`.
    /// - Terminals: only the Claude Code prompt box. Scrollback is never sent.
    ///   Returns nil when no prompt box is visible (a plain shell prompt).
    public static func extract(value: String, caret: Int?, terminal: Bool, maxCharacters: Int) -> Draft? {
        if terminal { return terminalPrompt(in: value, maxCharacters: maxCharacters) }

        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if value.count <= maxCharacters { return Draft(text: trimmed, isWholeValue: true) }

        // Window of `maxCharacters` that ends at the caret (or the end).
        let end = min(max(caret ?? value.count, 0), value.count)
        let start = max(0, end - maxCharacters)
        let s = value.index(value.startIndex, offsetBy: start)
        let e = value.index(value.startIndex, offsetBy: end)
        let window = String(value[s..<e]).trimmingCharacters(in: .whitespacesAndNewlines)
        return window.isEmpty ? nil : Draft(text: window, isWholeValue: false)
    }

    /// Prompt-box markers used by AI CLIs (Claude Code `>`, and `❯` / `›`).
    static let promptMarkers: [Character] = [">", "❯", "›"]
    static let ruleCharacters: Set<Character> = ["─", "━", "╭", "╮", "╰", "╯", "┌", "┐", "└", "┘", "═"]

    /// Find the last prompt box in a terminal buffer:
    ///
    ///     ──────────────────        (rule line, or ╭───╮ for the boxed style)
    ///     > draft line one          (marker line)
    ///       draft line two
    ///     ──────────────────        (rule line, or ╰───╯)
    ///
    /// The rule line above the marker is required, so a shell prompt such as
    /// `❯ ls` is never taken as a draft.
    static func terminalPrompt(in value: String, maxCharacters: Int) -> Draft? {
        // Only the tail of the buffer can hold the live prompt box.
        let tail = String(value.suffix(20_000))
        let lines = tail.components(separatedBy: "\n").map(stripBorder)
        guard !lines.isEmpty else { return nil }

        var markerIndex: Int?
        for i in stride(from: lines.count - 1, through: max(0, lines.count - 80), by: -1) {
            guard let first = lines[i].first, promptMarkers.contains(first) else { continue }
            guard i > 0, isRule(lines[i - 1]) else { continue }
            markerIndex = i
            break
        }
        guard let m = markerIndex else { return nil }

        var draftLines = [String(lines[m].dropFirst()).trimmingCharacters(in: .whitespaces)]
        var i = m + 1
        while i < lines.count, !isRule(lines[i]) {
            draftLines.append(lines[i].trimmingCharacters(in: .whitespaces))
            i += 1
        }
        let text = draftLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isPlaceholder(text) else { return nil }
        return Draft(text: String(text.suffix(maxCharacters)), isWholeValue: false)
    }

    /// Drop the `│` side borders of the boxed prompt style.
    private static func stripBorder(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("│") { s.removeFirst() }
        if s.hasSuffix("│") { s.removeLast() }
        return s.trimmingCharacters(in: .whitespaces)
    }

    private static func isRule(_ line: String) -> Bool {
        let chars = line.filter { !$0.isWhitespace }
        return chars.count >= 3 && chars.allSatisfy { ruleCharacters.contains($0) }
    }

    /// Claude Code shows a dimmed suggestion such as `Try "fix lint errors"` in
    /// an empty prompt box. AX reports it as text, so filter it out.
    private static func isPlaceholder(_ text: String) -> Bool {
        text.hasPrefix("Try \"") || text.hasPrefix("Try “")
    }
}
