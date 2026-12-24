import XCTest

final class SmokeTests: XCTestCase {
    func testPhase1NavigationShellRendersCleanly() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-smoke"]
        app.launch()

        XCTAssertTrue(app.navigationBars["Form Studio"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["server-button"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["diagnostics-button"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Select a Project"].waitForExistence(timeout: 5))
    }

    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            let app = XCUIApplication()
            app.launchArguments = ["-ui-smoke"]
            app.launch()
        }
    }
}
