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

/// Reads a draft with the user's backend.
protocol ComposerSuggesting: AnyObject, Sendable {
    /// Called when the popup opens and closes, to start and drop a waiting process.
    func prepare()
    func release()
    func read(_ draft: String, context: PromptContext) async throws -> PromptReading
}

func makeComposerSuggester(config: ProseConfig) -> ComposerSuggesting {
    config.provider == .claudeSubscription
        ? WarmClaudeSuggester(model: config.composer.model ?? "sonnet", system: PromptReader.systemPrompt(rules: config.rules, preferences: config.preferences))
        : BackendSuggester(config: config)
}

/// Any backend, through the same `Rewriting` protocol as rewrites.
final class BackendSuggester: ComposerSuggesting {
    private let rewriter: Rewriting

    init(config: ProseConfig) {
        var c = config
        c.systemPrompt = PromptReader.systemPrompt(rules: config.rules, preferences: config.preferences)
        c.rules = []
        c.preferences = []
        if let model = config.composer.model { c.model = model }
        rewriter = c.provider == .codexSubscription
            ? CodexSubscriptionRewriter(config: c, instruction: "Reply as described above. Do not run commands or use tools.")
            : makeRewriter(config: c)
    }

    func prepare() {}
    func release() {}
    func read(_ draft: String, context: PromptContext) async throws -> PromptReading {
        try PromptReader.parse(try await rewriter.rewrite(PromptReader.message(for: draft, context: context)), draft: draft)
    }
}

/// The signed-in `claude` CLI, started before it is needed. Starting the CLI
/// costs more time than the short answer, so one process waits on stdin while
/// the popup is open. Each process answers once, and nothing waits when it is closed.
final class WarmClaudeSuggester: ComposerSuggesting, @unchecked Sendable {
    private let model: String
    private let system: String
    private let lock = NSLock()
    private var open = false
    private var waiting: ClaudeStreamProcess?

    init(model: String, system: String = PromptReader.systemPrompt(rules: [], preferences: [])) {
        self.model = model
        self.system = system
    }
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
        return try ClaudeStreamProcess(executable: claude, model: model, system: system, environment: env)
    }

    func read(_ draft: String, context: PromptContext) async throws -> PromptReading {
        let ready: ClaudeStreamProcess? = lock.withLock { defer { waiting = nil }; return waiting }
        let process: ClaudeStreamProcess
        if let ready, ready.isRunning { process = ready } else { process = try await start() }
        Task { await refill() }
        return try await withTaskCancellationHandler {
            try PromptReader.parse(try await process.ask(PromptReader.message(for: draft, context: context)), draft: draft)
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

    func ask(_ text: String, timeout: TimeInterval = 40) async throws -> String {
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
