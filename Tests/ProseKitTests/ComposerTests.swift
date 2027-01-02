import XCTest
import AppKit
@testable import ProseKit

private final class FakeSuggester: ComposerSuggesting, @unchecked Sendable {
    var lines: [String] = []
    var error: Error?
    private(set) var drafts: [String] = []
    private(set) var prepared = 0, released = 0
    func prepare() { prepared += 1 }
    func release() { released += 1 }
    func suggest(for draft: String) async throws -> [String] {
        drafts.append(draft)
        if let error { throw error }
        return lines
    }
}

final class ComposerParseTests: XCTestCase {
    private func parse(_ s: String, draft: String = "write a launch email") -> [String] { ComposerSuggestions.parse(s, draft: draft) }

    func testNoneMeansSilence() {
        XCTAssertEqual(parse("NONE"), [])
        XCTAssertEqual(parse("None."), [])
        XCTAssertEqual(parse(""), [])
    }

    func testKeepsAtMostThreeCleanLines() {
        XCTAssertEqual(parse("1. Keep it under 120 words.\n- \"Use one call to action.\"\n\nNo hype words.\nFourth line."),
                       ["Keep it under 120 words.", "Use one call to action.", "No hype words."])
    }

    func testDropsQuestionsPlaceholdersLongLinesAndRepeats() {
        let long = String(repeating: "long ", count: 30)
        XCTAssertEqual(parse("Who is it for?\n누구에게 보내나요？\nHere are some ideas:\nMention [product].\n\(long)\nwrite a launch email\nNo hype.\nno hype."), ["No hype."])
    }

    func testInsertionStartsANewLine() {
        XCTAssertEqual(ComposerSuggestions.insertion(of: "B", after: "A"), "\nB")
        XCTAssertEqual(ComposerSuggestions.insertion(of: "B", after: "A\n"), "B")
        XCTAssertEqual(ComposerSuggestions.insertion(of: "B", after: ""), "B")
    }

    func testConfigWithoutComposerGetsDefaultsAndRoundTrips() throws {
        let old = try JSONDecoder().decode(ProseConfig.self, from: Data(#"{"model":"opus"}"#.utf8))
        XCTAssertEqual(old.composer, .default)
        var c = old
        c.composer.model = "haiku"
        c.composer.suggestions = false
        XCTAssertEqual(try JSONDecoder().decode(ProseConfig.self, from: JSONEncoder().encode(c)).composer, c.composer)
    }
}

@MainActor
final class ComposerPanelTests: XCTestCase {
    private var fake: FakeSuggester!
    private var panel: ComposerPanel!
    private var delivered: [String] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        fake = FakeSuggester()
        panel = ComposerPanel(suggester: fake)
        delivered = []
        panel.deliver = { [unowned self] in self.delivered.append($0); return true }
    }

    override func tearDown() async throws { panel.hide() }

    private func type(_ s: String) {
        panel.textView.insertText(s, replacementRange: NSRange(location: (panel.draft as NSString).length, length: 0))
    }
    private func press(_ s: Selector) { _ = panel.textView(panel.textView, doCommandBy: s) }
    private func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    func testSuggestsAtAPauseAndTabAddsTheLine() async {
        fake.lines = ["Keep it under 120 words.", "No hype words."]
        panel.show()
        type("write a launch email")
        for _ in 0..<50 where panel.suggestions.isEmpty { await wait(0.1) }
        XCTAssertEqual(fake.drafts, ["write a launch email"])
        XCTAssertEqual(panel.suggestions.count, 2)
        press(#selector(NSResponder.moveDown(_:)))
        press(#selector(NSResponder.moveDown(_:)))
        press(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(panel.draft, "write a launch email\nNo hype words.")
        XCTAssertEqual(panel.suggestions, ["Keep it under 120 words."])
    }

    private func showLines() async {
        fake.lines = ["Keep it under 120 words.", "No hype words."]
        panel.show()
        type("write a launch email")
        for _ in 0..<50 where panel.suggestions.isEmpty { await wait(0.1) }
    }

    func testReturnSendsThePickedLine() async {
        await showLines()
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(panel.selected, 0)
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(delivered, ["write a launch email\nKeep it under 120 words."])
    }

    func testReturnWithoutAPickSendsOnlyTheDraft() async {
        await showLines()
        XCTAssertNil(panel.selected)
        press(#selector(NSResponder.moveDown(_:)))
        press(#selector(NSResponder.moveUp(_:)))
        XCTAssertNil(panel.selected)
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(delivered, ["write a launch email"])
    }

    func testShortDraftNeverAsks() async {
        panel.show()
        type("yes, go")
        await wait(0.9)
        XCTAssertEqual(fake.drafts, [])
    }

    func testReturnDeliversTheTextAndClears() {
        panel.show()
        type("  I approve the current plan \n")
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(delivered, ["I approve the current plan"])
        XCTAssertEqual(panel.draft, "")
        XCTAssertFalse(panel.isVisible)
    }

    func testEmptyReturnDoesNothing() {
        panel.show()
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(delivered, [])
        XCTAssertTrue(panel.isVisible)
    }

    func testEscapeKeepsTheDraftAndReleasesTheModel() {
        panel.show()
        type("half a thought")
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(panel.isVisible)
        XCTAssertGreaterThan(fake.released, 0)
        panel.show()
        XCTAssertEqual(panel.draft, "half a thought")
    }

    func testModelFailureStaysSilent() async {
        fake.error = RewriteError.emptyResponse
        panel.show()
        type("write a launch email")
        await wait(0.9)
        XCTAssertEqual(panel.suggestions, [])
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(delivered, ["write a launch email"])
    }
}

/// Real model. Run with PROSE_LIVE_COMPOSER=1.
final class ComposerLiveTests: XCTestCase {
    func testQuickTurnsStaySilent() async throws {
        try await check(["I approve the current", "I approve the current plan, go ahead", "what does this error mean?",
                         "go, merge it and publish v0.3.0", "네 좋아요, 그대로 진행해주세요", "can you make the thing that",
                         "looks good, ship it", "now run the tests again", "why did you pick that color?", "Now, let's work on"], silent: true)
    }

    func testTasksGetLines() async throws {
        try await check(["write a launch email for users who stopped paying", "refactor the billing service from node to go",
                         "split this migration across 4 agents", "이탈한 유료 고객한테 보낼 복귀 메일 써줘"], silent: false)
    }

    func testVagueWorkGetsLines() async throws {
        try await check(["Now, let's work on taking this to the next level.", "make this landing page better",
                         "let's improve the onboarding", "이제 이걸 한 단계 더 발전시켜 보자"], silent: false)
    }

    private func check(_ drafts: [String], silent: Bool) async throws {
        guard ProcessInfo.processInfo.environment["PROSE_LIVE_COMPOSER"] == "1" else { throw XCTSkip("set PROSE_LIVE_COMPOSER=1") }
        let suggester = WarmClaudeSuggester(model: "sonnet")
        suggester.prepare()
        defer { suggester.release() }
        for draft in drafts {
            try await Task.sleep(for: .seconds(1))
            let start = Date()
            let lines = try await suggester.suggest(for: draft)
            print("LIVE \(Int(Date().timeIntervalSince(start) * 1000))ms \(draft) → \(lines)")
            XCTAssertEqual(lines.isEmpty, silent, draft)
        }
    }
}
