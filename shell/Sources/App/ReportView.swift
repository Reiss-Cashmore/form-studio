import SwiftUI

struct ReportView: View {
    let report: Report
    let fileURL: URL

    var body: some View {
        List {
            Section("Device & Build") {
                LabeledContent("Report", value: report.name)
                LabeledContent("Device", value: report.device)
                LabeledContent("Model", value: report.model)
                LabeledContent("OS", value: report.os)
                LabeledContent("App", value: report.app)
                LabeledContent(
                    "Screen",
                    value: "\(report.screen.points.map(String.init).joined(separator: "x")) @\(report.screen.scale)x, \(report.screen.maxFPS) fps"
                )
            }

            Section("Share") {
                ShareLink("Share Report JSON", item: fileURL)
            }

            Section("Results (\(report.results.count))") {
                ForEach(report.results) { result in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(result.id)
                                .font(.headline)
                            if !result.notes.isEmpty {
                                Text(result.notes)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Text("\(result.durationMs) ms")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        StatusBadge(status: result.status)
                    }
                }
            }

            Section("Markdown Summary") {
                Text(report.markdownSummary())
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
            }
        }
        .navigationTitle(report.name)
    }
}
