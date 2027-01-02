import XCTest
@testable import ProseKit

@MainActor
final class SettingsTests: XCTestCase {
    private func model(_ c: ProseConfig = ProseConfig(provider: .claudeSubscription, model: "opus")) -> (SettingsModel, () -> [ProseConfig]) {
        let m = SettingsModel(config: c)
        var saved: [ProseConfig] = []
        m.onChange = { saved.append($0) }
        return (m, { saved })
    }

    func testTypingSavesOnceAtAPause() async {
        let (m, saved) = model()
        m.config.rules = ["a"]; m.config.rules = ["ab"]; m.config.rules = ["abc"]
        XCTAssertEqual(saved().count, 0)
        for _ in 0..<30 where saved().isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(saved().map(\.rules), [["abc"]])
        m.flush()
        XCTAssertEqual(saved().count, 1)
    }

    func testClosingSavesTheLastEditAtOnce() {
        let (m, saved) = model()
        m.config.rules = ["new"]
        m.flush()
        XCTAssertEqual(saved().map(\.rules), [["new"]])
    }

    func testOutsideChangesAreNotSavedBack() async {
        let (m, saved) = model()
        var other = m.config
        other.coach.enabled = true
        m.adopt(other)
        try? await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(saved().count, 0)
        XCTAssertTrue(m.config.coach.enabled)
    }

    func testSwitchingTheAIAndBackKeepsTheModels() {
        let (m, _) = model()
        m.config.composer.model = "haiku"
        m.provider = .ollama
        XCTAssertEqual(m.config.model, LLMProvider.ollama.defaultModel)
        XCTAssertNil(m.config.composer.model)
        m.provider = .claudeSubscription
        XCTAssertEqual(m.config.model, "opus")
        XCTAssertEqual(m.config.composer.model, "haiku")
    }

    func testStyleReachesThePopup() {
        let s = PromptReader.systemPrompt(rules: ["RULE ONE"], preferences: ["PREF ONE"])
        XCTAssertTrue(s.contains("- RULE ONE") && s.contains("- PREF ONE") && s.contains("GOAL:"))
        XCTAssertFalse(PromptReader.systemPrompt(rules: [], preferences: []).contains("person's rules"))
    }
}
