import Foundation

/// Outcome of a single probe experiment.
enum ExperimentStatus: String, Codable, Equatable, Sendable {
    case pass
    case fail
    case skipped
}

/// Recorded result of running one experiment in the probe harness.
struct ExperimentResult: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let question: String
    let status: ExperimentStatus
    let durationMs: Int
    let metrics: [String: JSONValue]
    let samples: [JSONValue]
    let notes: String

    enum CodingKeys: String, CodingKey {
        case id
        case question
        case status
        case durationMs = "duration_ms"
        case metrics
        case samples
        case notes
    }

    init(
        id: String,
        question: String,
        status: ExperimentStatus,
        durationMs: Int,
        metrics: [String: JSONValue] = [:],
        samples: [JSONValue] = [],
        notes: String = ""
    ) {
        self.id = id
        self.question = question
        self.status = status
        self.durationMs = durationMs
        self.metrics = metrics
        self.samples = samples
        self.notes = notes
    }
}
