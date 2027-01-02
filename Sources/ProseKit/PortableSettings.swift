import Foundation

/// Moves settings (Rules, Preferences, backend, hotkeys, Live Coach) between
/// Macs as one JSON file. API keys never leave the Keychain.
public enum PortableSettings {
    public static let defaultFileName = "prose-settings.json"

    public enum ImportError: LocalizedError, Equatable {
        case notSettings
        case invalid(String)
        case writeFailed

        public var errorDescription: String? {
            switch self {
            case .notSettings: return "This file does not contain Prose settings."
            case .invalid(let why): return "The settings file is not valid: \(why)"
            case .writeFailed: return "Prose could not write its config file."
            }
        }
    }

    public static func export(_ config: ProseConfig) throws -> Data {
        var portable = config
        portable.apiKey = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(portable)
        // Leave out the built-in prompt, so the other Mac keeps getting updates to it.
        guard config.systemPrompt == ProseConfig.defaultSystemPrompt,
              var object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return data }
        object["systemPrompt"] = nil
        return try JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Strict, unlike `ConfigLoader.load`: a wrong file must not silently turn
    /// into defaults and wipe the user's Rules.
    public static func parse(_ data: Data) throws -> ProseConfig {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["provider"] != nil || object["rules"] != nil || object["preferences"] != nil
        else { throw ImportError.notSettings }
        do {
            var config = try JSONDecoder().decode(ProseConfig.self, from: data)
            config.apiKey = nil
            return config
        } catch {
            throw ImportError.invalid(String(describing: error))
        }
    }

    /// Validate, back up the current file to `config.json.bak`, then replace it.
    @discardableResult
    public static func install(_ data: Data, at path: URL = ConfigLoader.defaultPath) throws -> ProseConfig {
        let config = try parse(data)
        if let current = try? Data(contentsOf: path) {
            let backup = path.appendingPathExtension("bak")
            try current.write(to: backup, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        }
        guard ConfigLoader.save(config, to: path) else { throw ImportError.writeFailed }
        return config
    }
}

/// Settings move between Macs, but CLI logins and API keys do not. This says
/// what the current Mac still needs.
public enum BackendCheck {
    /// Like `problem`, and then sends one short request, so a missing sign-in shows up too.
    public static func liveProblem(with config: ProseConfig) async -> String? {
        if let problem = await problem(with: config) { return problem }
        do {
            _ = try await makeComposerSuggester(config: config).read("Write a short test message", context: PromptContext())
            return nil
        } catch { return error.localizedDescription }
    }

    /// nil when the backend looks usable. Does not test the login itself.
    public static func problem(with config: ProseConfig) async -> String? {
        switch config.provider {
        case .claudeSubscription:
            return await CLIEnvironment.resolve("claude") == nil
                ? "The `claude` CLI is not installed on this Mac. Install it and sign in, or choose another AI in Settings." : nil
        case .codexSubscription:
            return await CLIEnvironment.resolve("codex") == nil
                ? "The `codex` CLI is not installed on this Mac. Install it and run `codex login`, or choose another AI in Settings." : nil
        case .ollama where !config.normalizedBaseURL.contains("ollama.com"):
            return nil  // a local Ollama needs no key
        case .anthropicAPI, .openai, .ollama:
            return config.apiKey?.isEmpty ?? true
                ? "No API key for \(config.provider.displayName) on this Mac. Add it in Settings." : nil
        }
    }
}
