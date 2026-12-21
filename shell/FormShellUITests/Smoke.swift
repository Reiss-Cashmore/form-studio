import XCTest

final class SmokeTests: XCTestCase {
    func testProbeSmokeRunAndResultsView() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-probe-smoke"]
        app.launch()

        XCTAssertTrue(app.navigationBars["Form Studio"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["report"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["pass"].waitForExistence(timeout: 10))

        let resultsPredicate = NSPredicate(format: "label CONTAINS 'results'")
        let latestReportSummary = app.descendants(matching: .any).matching(resultsPredicate).firstMatch
        XCTAssertTrue(latestReportSummary.waitForExistence(timeout: 10))
        latestReportSummary.tap()

        XCTAssertTrue(app.staticTexts["Device"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Model"].waitForExistence(timeout: 5))
    }

    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            let app = XCUIApplication()
            app.launchArguments = ["-probe-smoke"]
            app.launch()
        }
    }
}
