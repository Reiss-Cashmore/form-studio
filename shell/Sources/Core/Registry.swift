import Foundation

/// Ordered catalogue of probe experiments. Adding a new experiment is a one-line addition to `all`.
enum Registry {
    static let all: [Experiment] = [
        ReportRoundTripExperiment(),
    ]
}

/// Logic-only experiment verifying that the harness assembles, round-trips, and summarizes a Report.
struct ReportRoundTripExperiment: Experiment {
    let id = "report"
    let question = "Does the harness assemble and round-trip a report?"
    let needs: Set<ExperimentNeed> = [.nothing]

    func run(engine: Engine?) async -> ExperimentResult {
        let start = Date()
        do {
            let sampleResult = ExperimentResult(
                id: "sample",
                question: "Sample round-trip row",
                status: .pass,
                durationMs: 1,
                metrics: ["count": .number(1), "ok": .bool(true)],
                samples: [.string("ok")],
                notes: "synthetic"
            )
            let original = await Report.current(name: "roundtrip-check", results: [sampleResult])
            let encoded = try original.jsonData(prettyPrinted: false)
            let decoded = try Report.fromJSONData(encoded)
            let summary = decoded.markdownSummary()
            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))

            guard decoded == original, !summary.isEmpty else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .fail,
                    durationMs: elapsedMs,
                    metrics: ["json_bytes": .number(Double(encoded.count))],
                    samples: [],
                    notes: "Decoded report did not equal original or summary was empty"
                )
            }

            return ExperimentResult(
                id: id,
                question: question,
                status: .pass,
                durationMs: elapsedMs,
                metrics: [
                    "json_bytes": .number(Double(encoded.count)),
                    "summary_chars": .number(Double(summary.count))
                ],
                samples: [.string(summary)],
                notes: ""
            )
        } catch {
            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs,
                metrics: [:],
                samples: [],
                notes: error.localizedDescription
            )
        }
    }
}
