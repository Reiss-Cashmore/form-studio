import Foundation

/// Preconditions an experiment declares before it can run.
enum ExperimentNeed: String, Codable, Equatable, CaseIterable, Sendable {
    case nothing
    case engine
    case design
    case hand
    case pen
    case cloud
}

/// A single self-contained probe experiment that always fails soft and returns a result.
protocol Experiment {
    var id: String { get }
    var question: String { get }
    var needs: Set<ExperimentNeed> { get }

    /// Runs the experiment and returns a structured result; implementations must catch all errors.
    func run(engine: Engine?) async -> ExperimentResult
}
