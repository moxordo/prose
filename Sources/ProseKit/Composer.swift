import Foundation

/// The composer: a small popup you summon over any app to write a prompt.
public struct ComposerConfig: Codable, Sendable, Equatable {
    public var hotkey: HotkeyConfig
    /// Model for suggestions. nil = the rewrite model, except on the Claude
    /// subscription, where `sonnet` answers at typing speed.
    public var model: String?
    public var suggestions: Bool

    // kVK_ANSI_P == 35; cmdKey | optionKey == 2304. ⌥Space belongs to Alfred.
    public static let defaultHotkey = HotkeyConfig(keyCode: 35, modifiers: 2304, label: "⌥⌘P")
    public static let `default` = ComposerConfig()

    public init(hotkey: HotkeyConfig = defaultHotkey, model: String? = nil, suggestions: Bool = true) {
        self.hotkey = hotkey
        self.model = model
        self.suggestions = suggestions
    }

    private enum CodingKeys: String, CodingKey { case hotkey, model, suggestions }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hotkey = try c.decodeIfPresent(HotkeyConfig.self, forKey: .hotkey) ?? Self.defaultHotkey
        model = try c.decodeIfPresent(String.self, forKey: .model)
        suggestions = try c.decodeIfPresent(Bool.self, forKey: .suggestions) ?? true
    }
}

public enum ComposerSuggestions {
    public static let limit = 3
    static let maxLength = 90
    static let minDraft = 12

    static let systemPrompt = """
        A person is writing a prompt for an AI tool, or a message, in a tiny popup. \
        You see the draft at a pause. Offer lines they can add with one key.

        First decide: does the draft start a piece of work, or is it a quick turn in a \
        conversation? Reply with exactly NONE when it is:
        - a reply, an approval, a question, or a short instruction that works as it is;
        - too unfinished to know what they want;
        - already clear about what matters.

        A draft that starts open-ended work but leaves the goal vague ("make this better", \
        "let's take it further") does need help, even though you cannot see what "this" is. \
        Offer lines that make the AI pin the work down, such as proposing options to choose \
        from, naming the weakest part first, or agreeing on what done means.

        Otherwise reply with 1 to 3 lines, most useful first. Each line:
        - has at most 10 words, and is an instruction to the AI, ready to send as written;
        - makes the result clearly better: a limit, an output format, a done check, a tone;
        - is specific to this draft. Leave out advice that fits every prompt;
        - states only what is safe to assume. Never invent facts, names, or numbers that matter;
        - is never a question, a placeholder, or a comment to the person.

        Write in the language of the draft. Output only the lines: no numbering, \
        bullets, quotes, or labels. Never answer the draft or carry it out.
        """

    static func message(for draft: String) -> String { "Draft:\n<<<\n\(draft.suffix(6000))\n>>>" }

    /// Model output → lines worth showing. Code enforces the limits, so a chatty
    /// reply can never make the popup noisy.
    static func parse(_ raw: String, draft: String) -> [String] {
        var out: [String] = []
        for line in raw.components(separatedBy: .newlines) {
            var s = line.trimmingCharacters(in: .whitespaces)
            s = s.replacingOccurrences(of: #"^([-*•]|\d+[.)])\s+"#, with: "", options: .regularExpression)
            s = s.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”` "))
            if s.uppercased().hasPrefix("NONE") { break }
            guard !s.isEmpty, s.count <= maxLength, !s.hasSuffix("?"), !s.hasSuffix("？"), !s.hasSuffix(":"), !s.contains("["),
                  draft.range(of: s, options: .caseInsensitive) == nil,
                  !out.contains(where: { $0.caseInsensitiveCompare(s) == .orderedSame }) else { continue }
            out.append(s)
            if out.count == limit { break }
        }
        return out
    }

    /// What Tab inserts at the end of `draft`: the line, on a line of its own.
    static func insertion(of line: String, after draft: String) -> String {
        draft.isEmpty || draft.hasSuffix("\n") ? line : "\n" + line
    }
}

/// Produces the suggestions with the user's backend.
protocol ComposerSuggesting: AnyObject, Sendable {
    /// Called when the popup opens and closes, to start and drop a waiting process.
    func prepare()
    func release()
    func suggest(for draft: String) async throws -> [String]
}

func makeComposerSuggester(config: ProseConfig) -> ComposerSuggesting {
    config.provider == .claudeSubscription
        ? WarmClaudeSuggester(model: config.composer.model ?? "sonnet")
        : BackendSuggester(config: config)
}

/// Any backend, through the same `Rewriting` protocol as rewrites.
final class BackendSuggester: ComposerSuggesting {
    private let rewriter: Rewriting

    init(config: ProseConfig) {
        var c = config
        c.systemPrompt = ComposerSuggestions.systemPrompt
        c.rules = []
        c.preferences = []
        if let model = config.composer.model { c.model = model }
        rewriter = c.provider == .codexSubscription
            ? CodexSubscriptionRewriter(config: c, instruction: "Reply as described above. Do not run commands or use tools.")
            : makeRewriter(config: c)
    }

    func prepare() {}
    func release() {}
    func suggest(for draft: String) async throws -> [String] {
        ComposerSuggestions.parse(try await rewriter.rewrite(ComposerSuggestions.message(for: draft)), draft: draft)
    }
}

/// The signed-in `claude` CLI, started before it is needed. Starting the CLI
/// costs more time than the short answer, so one process waits on stdin while
/// the popup is open. Each process answers once, and nothing waits when it is closed.
final class WarmClaudeSuggester: ComposerSuggesting, @unchecked Sendable {
    private let model: String
    private let lock = NSLock()
    private var open = false
    private var waiting: ClaudeStreamProcess?

    init(model: String) { self.model = model }
    deinit { waiting?.kill() }

    func prepare() {
        lock.withLock { open = true }
        Task { await refill() }
    }

    func release() {
        let p: ClaudeStreamProcess? = lock.withLock { open = false; defer { waiting = nil }; return waiting }
        p?.kill()
    }

    private func refill() async {
        guard lock.withLock({ open && waiting == nil }), let p = try? await start() else { return }
        let kept: Bool = lock.withLock {
            guard open, waiting == nil else { return false }
            waiting = p
            return true
        }
        if !kept { p.kill() }
    }

    private func start() async throws -> ClaudeStreamProcess {
        guard let claude = await ClaudeSubscriptionRewriter.resolveClaudePath() else {
            throw RewriteError.api("`claude` CLI not found.")
        }
        var env = await CLIEnvironment.environment(for: claude)
        env["MAX_THINKING_TOKENS"] = "0"
        return try ClaudeStreamProcess(executable: claude, model: model, system: ComposerSuggestions.systemPrompt, environment: env)
    }

    func suggest(for draft: String) async throws -> [String] {
        let ready: ClaudeStreamProcess? = lock.withLock { defer { waiting = nil }; return waiting }
        let process: ClaudeStreamProcess
        if let ready, ready.isRunning { process = ready } else { process = try await start() }
        Task { await refill() }
        return try await withTaskCancellationHandler {
            ComposerSuggestions.parse(try await process.ask(ComposerSuggestions.message(for: draft)), draft: draft)
        } onCancel: { process.kill() }
    }
}

/// One `claude -p` run that takes its prompt from stdin as stream-json.
final class ClaudeStreamProcess: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let exited = DispatchGroup()

    init(executable: String, model: String, system: String, environment: [String: String]) throws {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [
            "-p", "--model", model, "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--strict-mcp-config", "--tools", "", "--setting-sources", "", "--no-session-persistence",
            "--system-prompt", system,
        ]
        process.environment = environment
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A process that died while it waited must give an error, not a SIGPIPE that ends Prose.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        exited.enter()
        process.terminationHandler = { [exited] _ in exited.leave() }
        do { try process.run() } catch { process.terminationHandler = nil; exited.leave(); throw error }
    }

    var isRunning: Bool { process.isRunning }
    func kill() { if process.isRunning { process.terminate() } }

    func ask(_ text: String, timeout: TimeInterval = 20) async throws -> String {
        let body: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: body) + Data("\n".utf8))
        try input.fileHandleForWriting.close()
        let watchdog = DispatchWorkItem { [weak self] in self?.kill() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer { watchdog.cancel(); kill() }
        for try await line in output.fileHandleForReading.bytes.lines {
            guard let e = try? JSONDecoder().decode(ClaudeSubscriptionRewriter.Envelope.self, from: Data(line.utf8)),
                  e.type == "result" else { continue }
            if e.isError == true { throw RewriteError.api("claude CLI: \(e.result ?? "unknown error")") }
            return e.result ?? ""
        }
        try Task.checkCancellation()
        throw RewriteError.emptyResponse
    }
}
