import XCTest
@testable import ProseKit

// MARK: - Pause detection

final class TypingPauseDetectorTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
    private let long = "please refactor the auth module so tokens refresh"

    func testFiresOnceAfterPause() {
        var d = TypingPauseDetector(pause: 1.5, minCharacters: 10)
        XCTAssertNil(d.observe(draft: "please", field: 1, at: at(0)))      // baseline
        XCTAssertNil(d.observe(draft: long, field: 1, at: at(0.4)))        // typed
        XCTAssertNil(d.observe(draft: long, field: 1, at: at(1.0)))        // too soon
        XCTAssertEqual(d.observe(draft: long, field: 1, at: at(2.0)), long) // paused
        XCTAssertNil(d.observe(draft: long, field: 1, at: at(5.0)))        // once only
    }

    func testExistingTextOnFocusIsNotTyping() {
        var d = TypingPauseDetector(pause: 1.5, minCharacters: 10)
        XCTAssertNil(d.observe(draft: long, field: 7, at: at(0)))
        XCTAssertNil(d.observe(draft: long, field: 7, at: at(10)))
    }

    func testTypingAgainResetsTheTimer() {
        var d = TypingPauseDetector(pause: 1.5, minCharacters: 10)
        _ = d.observe(draft: "a", field: 1, at: at(0))
        _ = d.observe(draft: long, field: 1, at: at(0.5))
        _ = d.observe(draft: long + " now", field: 1, at: at(1.8))
        XCTAssertNil(d.observe(draft: long + " now", field: 1, at: at(2.5)))
        XCTAssertEqual(d.observe(draft: long + " now", field: 1, at: at(3.4)), long + " now")
    }

    func testShortDraftIgnored() {
        var d = TypingPauseDetector(pause: 1, minCharacters: 25)
        _ = d.observe(draft: "a", field: 1, at: at(0))
        _ = d.observe(draft: "fix it", field: 1, at: at(0.2))
        XCTAssertNil(d.observe(draft: "fix it", field: 1, at: at(5)))
    }

    func testFieldChangeTakesNewBaseline() {
        var d = TypingPauseDetector(pause: 1, minCharacters: 5)
        _ = d.observe(draft: "a", field: 1, at: at(0))
        _ = d.observe(draft: long, field: 1, at: at(0.2))
        XCTAssertNil(d.observe(draft: long, field: 2, at: at(5)))  // other field, same text
    }

    func testAcknowledgedTextIsNotCoached() {
        var d = TypingPauseDetector(pause: 1, minCharacters: 5)
        _ = d.observe(draft: "a", field: 1, at: at(0))
        d.acknowledge(long)
        XCTAssertNil(d.observe(draft: long, field: 1, at: at(0.5)))
        XCTAssertNil(d.observe(draft: long, field: 1, at: at(5)))
    }

    func testNilDraftResets() {
        var d = TypingPauseDetector(pause: 1, minCharacters: 5)
        _ = d.observe(draft: "a", field: 1, at: at(0))
        _ = d.observe(draft: long, field: 1, at: at(0.2))
        XCTAssertNil(d.observe(draft: nil, field: nil, at: at(0.5)))
        // Back in the field: a new baseline, so no fire without a new change.
        XCTAssertNil(d.observe(draft: long, field: 1, at: at(0.6)))
        XCTAssertNil(d.observe(draft: long, field: 1, at: at(5)))
    }
}

// MARK: - Draft extraction

final class DraftExtractorTests: XCTestCase {
    func testWholeValueForShortField() {
        let d = DraftExtractor.extract(value: "  hello world  ", caret: 3, terminal: false, maxCharacters: 100)
        XCTAssertEqual(d, Draft(text: "hello world", isWholeValue: true))
    }

    func testEmptyFieldIsNil() {
        XCTAssertNil(DraftExtractor.extract(value: " \n ", caret: 0, terminal: false, maxCharacters: 100))
    }

    func testLongFieldWindowEndsAtCaret() {
        let value = String(repeating: "a", count: 50) + "TARGET" + String(repeating: "b", count: 50)
        let d = DraftExtractor.extract(value: value, caret: 56, terminal: false, maxCharacters: 10)
        XCTAssertEqual(d, Draft(text: "aaaaTARGET", isWholeValue: false))
    }

    func testClaudeCodePromptBox() {
        let buffer = """
        ⏺ Done. All 18 tests pass.

        ────────────────────────────────────────
        > add a live coach that reads the focused
          field and suggests a better prompt
        ────────────────────────────────────────
          ? for shortcuts
        """
        let d = DraftExtractor.extract(value: buffer, caret: nil, terminal: true, maxCharacters: 4000)
        XCTAssertEqual(d?.text, "add a live coach that reads the focused\nfield and suggests a better prompt")
        XCTAssertEqual(d?.isWholeValue, false)
    }

    func testBoxedPromptStyle() {
        let buffer = """
        ╭──────────────────────────────╮
        │ > explain the auth flow      │
        ╰──────────────────────────────╯
        """
        let d = DraftExtractor.extract(value: buffer, caret: nil, terminal: true, maxCharacters: 4000)
        XCTAssertEqual(d?.text, "explain the auth flow")
    }

    func testShellPromptIsNotADraft() {
        let buffer = """
        ~/moxordo/prose main
        ❯ git status --short --branch and more words here
        """
        XCTAssertNil(DraftExtractor.extract(value: buffer, caret: nil, terminal: true, maxCharacters: 4000))
    }

    func testPlaceholderIsNotADraft() {
        let buffer = """
        ────────────────
        > Try "fix lint errors"
        ────────────────
        """
        XCTAssertNil(DraftExtractor.extract(value: buffer, caret: nil, terminal: true, maxCharacters: 4000))
    }

    func testUsesLastPromptBox() {
        let buffer = """
        ────────────
        > old prompt from scrollback
        ────────────
        ⏺ answer
        ────────────
        > the new one
        ────────────
        """
        XCTAssertEqual(DraftExtractor.extract(value: buffer, caret: nil, terminal: true, maxCharacters: 4000)?.text,
                       "the new one")
    }
}

// MARK: - Response parsing

final class CoachSuggestionTests: XCTestCase {
    func testFullFormat() {
        let raw = """
        INTENT: Get a refactor plan
        MISSING: scope, done criteria
        ---
        Refactor `auth/` so tokens refresh. Done when tests pass.
        """
        XCTAssertEqual(CoachSuggestion.parse(raw),
                       .improved(intent: "Get a refactor plan", missing: "scope, done criteria",
                                 text: "Refactor `auth/` so tokens refresh. Done when tests pass."))
    }

    func testLGTM() {
        XCTAssertEqual(CoachSuggestion.parse("LGTM"), .noChange)
        XCTAssertEqual(CoachSuggestion.parse("  lgtm.\n"), .noChange)
    }

    func testBodyOnlyFallback() {
        XCTAssertEqual(CoachSuggestion.parse("Just the improved text."),
                       .improved(intent: nil, missing: nil, text: "Just the improved text."))
    }

    func testFencedBodyIsUnwrapped() {
        let raw = "INTENT: x\n---\n```\nline one\nline two\n```"
        XCTAssertEqual(CoachSuggestion.parse(raw)?.improvedText, "line one\nline two")
    }

    func testEmptyIsNil() {
        XCTAssertNil(CoachSuggestion.parse("  \n"))
        XCTAssertNil(CoachSuggestion.parse("INTENT: x\n---\n   "))
    }

    func testLongTextStartingWithLGTMIsNotNoChange() {
        let raw = "LGTM is what reviewers write when a pull request looks good to merge."
        XCTAssertNotNil(CoachSuggestion.parse(raw)?.improvedText)
    }
}

// MARK: - Config + request

final class CoachConfigTests: XCTestCase {
    func testDefaultsWhenAbsent() throws {
        let config = try JSONDecoder().decode(ProseConfig.self, from: Data(#"{"model":"m"}"#.utf8))
        XCTAssertEqual(config.coach, .default)
        XCTAssertFalse(config.coach.enabled)
        XCTAssertTrue(config.coach.isAllowed("com.mitchellh.ghostty"))
        XCTAssertFalse(config.coach.isAllowed("com.google.Chrome"))
    }

    func testPartialCoachJSON() throws {
        let json = #"{"coach":{"enabled":true,"provider":"anthropic","pauseSeconds":2}}"#
        let coach = try JSONDecoder().decode(ProseConfig.self, from: Data(json.utf8)).coach
        XCTAssertTrue(coach.enabled)
        XCTAssertEqual(coach.provider, .anthropicAPI)
        XCTAssertEqual(coach.pauseSeconds, 2)
        XCTAssertEqual(coach.minCharacters, CoachConfig.default.minCharacters)
        XCTAssertEqual(coach.applyHotkey, CoachConfig.defaultApplyHotkey)
    }

    func testRoundTrip() throws {
        var config = ProseConfig()
        config.coach.enabled = true
        config.coach.model = "haiku"
        let data = try JSONEncoder().encode(config)
        XCTAssertEqual(try JSONDecoder().decode(ProseConfig.self, from: data).coach, config.coach)
    }

    func testBackendInheritsProviderAndDropsPreferences() {
        var config = ProseConfig(provider: .codexSubscription, model: "gpt-5.6-sol")
        config.rules = ["Keep the original language."]
        let backend = config.coachBackendConfig(keyLookup: { _ in XCTFail("no lookup for same provider"); return nil })
        XCTAssertEqual(backend.provider, .codexSubscription)
        XCTAssertEqual(backend.model, "gpt-5.6-sol")
        XCTAssertTrue(backend.preferences.isEmpty)
        XCTAssertTrue(backend.composedSystemPrompt.hasPrefix("You are a writing coach."))
        XCTAssertTrue(backend.composedSystemPrompt.contains("Keep the original language."))
    }

    func testBackendSwitchesProviderWithItsKeyAndDefaultModel() {
        var config = ProseConfig(provider: .codexSubscription, model: "gpt-5.6-sol")
        config.coach.provider = .anthropicAPI
        let backend = config.coachBackendConfig(keyLookup: { $0 == .anthropicAPI ? "sk-test" : nil })
        XCTAssertEqual(backend.provider, .anthropicAPI)
        XCTAssertEqual(backend.apiKey, "sk-test")
        XCTAssertEqual(backend.model, LLMProvider.anthropicAPI.defaultModel)
    }

    func testRequestMessage() {
        let ctx = CoachContext(appName: "Ghostty", bundleID: "com.mitchellh.ghostty",
                               windowTitle: "✳ prose", isTerminal: true)
        let msg = CoachRequest.message(draft: "fix the build", context: ctx)
        XCTAssertTrue(msg.hasPrefix("App: Ghostty (com.mitchellh.ghostty)\nWindow: ✳ prose\n"))
        XCTAssertTrue(msg.contains("terminal AI agent"))
        XCTAssertTrue(msg.hasSuffix("Draft:\n<<<\nfix the build\n>>>"))
    }

    func testCoachRequestThroughStubBackend() async throws {
        // The coach reuses the Rewriting protocol: any backend works unchanged.
        let stub = StubRewriter { _ in "INTENT: a\n---\nbetter" }
        let raw = try await stub.rewrite(CoachRequest.message(
            draft: "x", context: CoachContext(appName: "Notes", bundleID: "com.apple.Notes")))
        XCTAssertEqual(CoachSuggestion.parse(raw)?.improvedText, "better")
    }
}
