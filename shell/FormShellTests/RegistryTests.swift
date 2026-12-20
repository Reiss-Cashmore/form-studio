import XCTest
@testable import FormShell

final class RegistryTests: XCTestCase {
    func testRegistryExperimentsHaveUniqueIDsQuestionsAndNeeds() {
        XCTAssertFalse(Registry.all.isEmpty, "Registry.all must not be empty")

        var seenIDs = Set<String>()
        for experiment in Registry.all {
            let trimmedID = experiment.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedQuestion = experiment.question.trimmingCharacters(in: .whitespacesAndNewlines)

            XCTAssertFalse(trimmedID.isEmpty, "Experiment id must not be empty")
            XCTAssertTrue(seenIDs.insert(experiment.id).inserted, "Duplicate experiment id: \(experiment.id)")
            XCTAssertFalse(trimmedQuestion.isEmpty, "Experiment \(experiment.id) must have a non-empty question")
            XCTAssertFalse(experiment.needs.isEmpty, "Experiment \(experiment.id) must declare at least one need")
        }
    }

    func testCurrentReportPopulatesDeviceAndScreenMetadata() async {
        let report = await Report.current()

        XCTAssertFalse(report.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertFalse(report.device.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertFalse(report.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertFalse(report.os.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertFalse(report.app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        XCTAssertEqual(report.screen.points.count, 2)
        XCTAssertGreaterThan(report.screen.points[0], 0)
        XCTAssertGreaterThan(report.screen.points[1], 0)
        XCTAssertGreaterThan(report.screen.scale, 0)
        XCTAssertGreaterThan(report.screen.maxFPS, 0)
    }
}
