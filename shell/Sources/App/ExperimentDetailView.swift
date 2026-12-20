import SwiftUI

struct ExperimentDetailView: View {
    let experiment: Experiment
    let result: ExperimentResult?

    var body: some View {
        List {
            Section("Experiment") {
                LabeledContent("ID", value: experiment.id)
                Text(experiment.question)
                LabeledContent(
                    "Needs",
                    value: experiment.needs.map(\.rawValue).sorted().joined(separator: ", ")
                )
            }

            if let result {
                Section("Result") {
                    HStack {
                        Text("Status")
                        Spacer()
                        StatusBadge(status: result.status)
                    }
                    LabeledContent("Duration", value: "\(result.durationMs) ms")
                    if !result.notes.isEmpty {
                        Text(result.notes)
                    }
                }

                if !result.metrics.isEmpty {
                    Section("Metrics") {
                        ForEach(result.metrics.keys.sorted(), id: \.self) { key in
                            if let val = result.metrics[key] {
                                LabeledContent(key, value: val.displayText)
                            }
                        }
                    }
                }

                if !result.samples.isEmpty {
                    Section("Samples (\(result.samples.count))") {
                        ForEach(Array(result.samples.enumerated()), id: \.offset) { index, sample in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Sample \(index + 1)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(sample.displayText)
                                    .font(.footnote)
                            }
                        }
                    }
                }
            } else {
                Section("Result") {
                    Text("Not run yet.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(experiment.id)
    }
}
