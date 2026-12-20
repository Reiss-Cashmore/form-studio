import XCTest
@testable import FormShell

final class ReportTests: XCTestCase {
    func testReportRoundTripAndMarkdownCounts() throws {
        let results = [
            ExperimentResult(
                id: "exp-pass-1",
                question: "Pass 1",
                status: .pass,
                durationMs: 10,
                metrics: ["bytes": .number(128)],
                samples: [.string("ok")],
                notes: ""
            ),
            ExperimentResult(
                id: "exp-pass-2",
                question: "Pass 2",
                status: .pass,
                durationMs: 20
            ),
            ExperimentResult(
                id: "exp-fail-1",
                question: "Fail 1",
                status: .fail,
                durationMs: 5,
                notes: "timeout"
            ),
            ExperimentResult(
                id: "exp-skip-1",
                question: "Skip 1",
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            ),
        ]

        let report = Report(
            name: "build-7472",
            device: "iPad Pro 13-inch (M4)",
            model: "iPad18,3",
            os: "iPadOS 27.0",
            app: "1.2.1 (7473)",
            screen: ScreenInfo(points: [1032, 1376], scale: 2, maxFPS: 120),
            results: results
        )

        let data = try report.jsonData(prettyPrinted: false)
        let decoded = try Report.fromJSONData(data)
        XCTAssertEqual(decoded, report)

        let summary = decoded.markdownSummary()
        XCTAssertTrue(summary.contains("2 pass, 1 fail, 1 skipped (4 total)"))
        XCTAssertTrue(summary.contains("exp-pass-1"))
        XCTAssertTrue(summary.contains("exp-fail-1"))
        XCTAssertTrue(summary.contains("exp-skip-1"))
    }

    func testExperimentStatusEncodesToExpectedStrings() throws {
        let statuses: [ExperimentStatus] = [.pass, .fail, .skipped]
        let data = try JSONEncoder().encode(statuses)
        let encodedStrings = try JSONDecoder().decode([String].self, from: data)
        XCTAssertEqual(encodedStrings, ["pass", "fail", "skipped"])
    }

    func testJSONValueAllCasesRoundTrip() throws {
        let original: [String: JSONValue] = [
            "null": .null,
            "bool_true": .bool(true),
            "bool_false": .bool(false),
            "number": .number(42.5),
            "string": .string("hello"),
            "array": .array([.null, .bool(true), .number(7), .string("item")]),
            "object": .object(["nested": .string("value"), "count": .number(3)]),
        ]

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: data)
        XCTAssertEqual(decoded, original)
    }
}
