import XCTest

final class SmokeTests: XCTestCase {
    func testProbeListRenders() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-probe-smoke"]
        app.launch()

        XCTAssertTrue(app.navigationBars["Form Studio"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["report"].waitForExistence(timeout: 5))
    }
}
