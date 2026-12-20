import XCTest
@testable import FormShell

final class ScaffoldTests: XCTestCase {
    func testReportJSONRoundTrip() throws {
        let result = ExperimentResult(
            id: "report",
            question: "Does the harness assemble and round-trip a report?",
            status: .pass,
            durationMs: 12,
            metrics: [
                "protocol": .string("h3"),
                "count": .number(1),
                "ok": .bool(true),
            ],
            samples: [.string("ok")],
            notes: ""
        )
        let original = Report(
            name: "build-7472",
            device: "iPad Pro 13-inch (M4)",
            model: "iPad18,3",
            os: "iPadOS 27.0",
            app: "1.2.1 (7473)",
            screen: ScreenInfo(points: [1032, 1376], scale: 2, maxFPS: 120),
            results: [result]
        )

        let data = try original.jsonData(prettyPrinted: false)
        let decoded = try Report.fromJSONData(data)

        XCTAssertEqual(decoded, original)
        XCTAssertFalse(decoded.markdownSummary().isEmpty)
    }
}
