import SwiftUI

/// Paginated revision history (`GET /api/projects/<id>/revisions`, max 50 per page)
/// showing head badge, summary, and timestamp.
struct RevisionsView: View {
    let engine: any Engine
    let projectID: String
    let refreshToken: Int

    @State private var response: ProjectRevisionsResponse?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var visibleCount = 50

    private let pageSize = 50

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Revisions")
                    .font(.headline)
                Spacer()
                if let response {
                    Text(verbatim: String(format: "%d total · head r%02d", response.revisions.count, response.head))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            if let errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                    Button("Retry") {
                        Task { await loadRevisions() }
                    }
                    .buttonStyle(.bordered)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else if isLoading && response == nil {
                ProgressView("Loading revisions…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else if let response {
                let sorted = response.revisions.sorted { $0.n > $1.n }
                let displayed = Array(sorted.prefix(visibleCount))

                if displayed.isEmpty {
                    Text("No revisions yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    LazyVStack(spacing: 8) {
                        ForEach(displayed) { rev in
                            RevisionRowView(
                                revision: rev,
                                isHead: rev.n == response.head || rev.head == true
                            )
                        }
                    }

                    if visibleCount < sorted.count {
                        Button {
                            visibleCount = min(sorted.count, visibleCount + pageSize)
                        } label: {
                            Text(verbatim: "Show more (\(sorted.count - visibleCount) older)")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .padding(.top, 4)
                    }
                }
            }
        }
        .padding()
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .task(id: "\(projectID)-\(refreshToken)") {
            visibleCount = pageSize
            await loadRevisions()
        }
    }

    private func loadRevisions() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let loaded: ProjectRevisionsResponse = try await engine.request("/api/projects/\(projectID)/revisions")
            response = loaded
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct RevisionRowView: View {
    let revision: ProjectRevision
    let isHead: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(verbatim: String(format: "r%02d", revision.n))
                .font(.caption.weight(.bold).monospaced())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .foregroundStyle(isHead ? Color.white : Color.primary)
                .background(isHead ? Color.accentColor : Color.secondary.opacity(0.16), in: Capsule())

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: displaySummary)
                        .font(.subheadline.weight(.medium))
                    if isHead {
                        Text("HEAD")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .foregroundStyle(.blue)
                            .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    }
                    Spacer()
                    if let ts = revision.ts {
                        Text(verbatim: formattedTimestamp(ts))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if let meta = metadataLine {
                    Text(verbatim: meta)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }

    private var displaySummary: String {
        if let summary = revision.summary, !summary.isEmpty {
            return summary
        }
        if let note = revision.note, !note.isEmpty {
            return note
        }
        return "Revision \(revision.n)"
    }

    private var metadataLine: String? {
        var parts: [String] = []
        if let origin = revision.origin, !origin.isEmpty {
            parts.append(origin)
        }
        if let by = revision.by, !by.isEmpty {
            parts.append("by \(by)")
        }
        if let parent = revision.parent {
            parts.append(String(format: "from r%02d", parent))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func formattedTimestamp(_ ts: Double) -> String {
        let date = Date(timeIntervalSince1970: ts)
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
