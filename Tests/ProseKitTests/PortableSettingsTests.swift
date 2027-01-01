import XCTest
@testable import ProseKit

final class PortableSettingsTests: XCTestCase {
    private var dir: URL!
    private var path: URL { dir.appendingPathComponent("config.json") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("prose-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func sample() -> ProseConfig {
        var c = ProseConfig.default
        c.provider = .codexSubscription
        c.model = "gpt-5.6-sol"
        c.rules = ["R1", "한국어 유지"]
        c.coach.enabled = true
        return c
    }

    func testRoundTripKeepsEverySetting() throws {
        let c = sample()
        XCTAssertEqual(try PortableSettings.install(PortableSettings.export(c), at: path), c)
        XCTAssertEqual(ConfigLoader.load(path: path, environment: [:]), c)
    }

    func testExportLeavesOutKeyAndBuiltInPrompt() throws {
        var c = sample()
        c.apiKey = "SECRET"
        let text = String(decoding: try PortableSettings.export(c), as: UTF8.self)
        XCTAssertFalse(text.contains("SECRET"))
        XCTAssertFalse(text.contains("precise copy editor"))
        c.systemPrompt = "MINE"
        XCTAssertTrue(String(decoding: try PortableSettings.export(c), as: UTF8.self).contains("MINE"))
    }

    func testBadFilesAreRejectedAndLeaveSettingsAlone() throws {
        XCTAssertTrue(ConfigLoader.save(sample(), to: path))
        let before = try Data(contentsOf: path)
        for bad in ["", "[]", "{}", #"{"name":"something-else"}"#, #"{"provider":"nope"}"#, #"{"rules":"text"}"#] {
            XCTAssertThrowsError(try PortableSettings.install(Data(bad.utf8), at: path), bad)
        }
        XCTAssertEqual(try Data(contentsOf: path), before)
    }

    func testImportBacksUpCurrentSettings() throws {
        XCTAssertTrue(ConfigLoader.save(sample(), to: path))
        try PortableSettings.install(Data(#"{"rules":["NEW"]}"#.utf8), at: path)
        XCTAssertEqual(ConfigLoader.load(path: path, environment: [:]).rules, ["NEW"])
        XCTAssertEqual(ConfigLoader.load(path: path.appendingPathExtension("bak"), environment: [:]), sample())
    }

    func testBackendCheckReportsMissingKey() async {
        var c = ProseConfig.default
        c.provider = .anthropicAPI
        c.apiKey = nil
        let missing = await BackendCheck.problem(with: c)
        XCTAssertNotNil(missing)
        c.apiKey = "k"
        let ready = await BackendCheck.problem(with: c)
        XCTAssertNil(ready)
        c = .default  // local Ollama
        let local = await BackendCheck.problem(with: c)
        XCTAssertNil(local)
    }
}
