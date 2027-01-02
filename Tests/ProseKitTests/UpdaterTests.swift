import XCTest
@testable import ProseKit

final class UpdaterTests: XCTestCase {
    func testComparesVersionsByNumber() {
        XCTAssertTrue(Updater.isNewer("0.10.0", than: "0.9.9"))
        XCTAssertTrue(Updater.isNewer("v1.0.0", than: "0.9.9"))
        XCTAssertFalse(Updater.isNewer("0.4.0", than: "0.4.0"))
        XCTAssertFalse(Updater.isNewer("0.3.9", than: "0.4.0"))
        XCTAssertFalse(Updater.isNewer("latest", than: "0.4.0"))
    }
}
