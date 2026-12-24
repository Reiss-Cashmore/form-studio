import SwiftUI

/// Top-level Make & Prove tab embedding pipeline execution, checks/verify gate,
/// revision history, and the owner release approval sheet.
struct MakeTabView: View {
    @ObservedObject var appState: AppState
    let projectID: String

    @State private var showApprovalSheet = false
    @State private var refreshRevisionToken = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PipelineRunBar(
                    appState: appState,
                    projectID: projectID,
                    onPipelineFinished: {
                        refreshRevisionToken += 1
                    }
                )

                ChecksView(
                    detail: appState.selectedProjectDetail,
                    isLoading: appState.isLoadingProject,
                    onOpenReleaseSheet: {
                        showApprovalSheet = true
                    }
                )

                RevisionsView(
                    engine: appState.engine,
                    projectID: projectID,
                    refreshToken: refreshRevisionToken
                )
            }
            .padding()
        }
        .sheet(isPresented: $showApprovalSheet) {
            ReleaseApprovalSheet(
                appState: appState,
                projectID: projectID
            )
        }
    }
}

/// Displays the project's `verify` status (`done` vs every `open` item per AGENTS.md rule 8),
/// paginated check rows (max 50 per page), and evidence-class labels per rule 5.
struct ChecksView: View {
    let detail: ProjectDetail?
    let isLoading: Bool
    let onOpenReleaseSheet: () -> Void

    @State private var visibleCount = 50
    private let pageSize = 50

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow

            if let detail {
                verifyBanner(detail: detail)

                if let checksPayload = detail.checks {
                    checksList(payload: checksPayload)
                } else {
                    noChecksCard(detail: detail)
                }
            } else if isLoading {
                ProgressView("Loading checks…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                Text("No project details loaded.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }

    private var headerRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Checks & Verify")
                    .font(.headline)
                if let level = detail?.gate?.evidenceLevel, !level.isEmpty {
                    Text(verbatim: level)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                onOpenReleaseSheet()
            } label: {
                Label("Release & Approve…", systemImage: "checkmark.seal")
            }
            .buttonStyle(.borderedProminent)
            .disabled(detail == nil)
        }
    }

    @ViewBuilder
    private func verifyBanner(detail: ProjectDetail) -> some View {
        let isDone = detail.isDone
        let openItems = detail.openItems
        let warnings = detail.gate?.warnings ?? []

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: isDone ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(isDone ? Color.green : Color.orange)
                Text(isDone ? "Done: Ready for Release" : "Not Done: Open Items Remain")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let rev = detail.project?.head {
                    Text(verbatim: String(format: "r%02d", rev))
                        .font(.caption.monospaced())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                }
            }

            if !openItems.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(openItems, id: \.self) { item in
                        HStack(alignment: .top, spacing: 6) {
                            Text("•")
                                .foregroundStyle(.orange)
                            Text(verbatim: item)
                                .font(.caption)
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }

            if !warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "Warnings (\(warnings.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    ForEach(warnings) { warning in
                        HStack(alignment: .top, spacing: 6) {
                            Text("!")
                                .font(.caption.bold())
                                .foregroundStyle(.orange)
                            Text(verbatim: warning.value.map { "\(warning.label): \($0)" } ?? warning.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            (isDone ? Color.green : Color.orange).opacity(0.1),
            in: RoundedRectangle(cornerRadius: 10)
        )
    }

    @ViewBuilder
    private func checksList(payload: ChecksPayload) -> some View {
        let allChecks = payload.checks
        let displayedChecks = Array(allChecks.prefix(visibleCount))

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let rev = payload.rev {
                    Text(verbatim: String(format: "Checks for r%02d", rev))
                        .font(.subheadline.weight(.medium))
                } else {
                    Text("Checks")
                        .font(.subheadline.weight(.medium))
                }
                Spacer()
                if let rollup = payload.rollup {
                    let pass = rollup["PASS"] ?? 0
                    let warn = rollup["WARN"] ?? 0
                    let fail = rollup["FAIL"] ?? 0
                    Text(verbatim: "\(pass) pass · \(warn) warn · \(fail) fail")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            if displayedChecks.isEmpty {
                Text("No checks recorded for this revision.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(displayedChecks) { check in
                        CheckRowView(check: check)
                    }
                }

                if visibleCount < allChecks.count {
                    Button {
                        visibleCount = min(allChecks.count, visibleCount + pageSize)
                    } label: {
                        Text(verbatim: "Show more (\(allChecks.count - visibleCount) remaining)")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 4)
                }
            }
        }
    }

    @ViewBuilder
    private func noChecksCard(detail: ProjectDetail) -> some View {
        let checksNode = detail.status?["checks"]
        let message: String = {
            guard let node = checksNode else {
                return "Checks have not been produced for this revision yet."
            }
            if node.state == "stale", let lastRev = node.lastRev {
                return String(format: "Last checks were for r%02d and do not describe the current revision.", lastRev)
            }
            if node.state == "failed" {
                return "Checks failed. Run the pipeline to recompute."
            }
            return "Checks have not been produced for this revision yet."
        }()

        Text(verbatim: message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HierarchicalShapeStyle.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct CheckRowView: View {
    let check: CheckItem

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(verbatim: check.status.uppercased())
                .font(.caption2.weight(.bold).monospaced())
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .foregroundStyle(statusColor)
                .background(statusColor.opacity(0.14), in: Capsule())

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: check.label)
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if let value = check.value, !value.isEmpty {
                        Text(verbatim: value)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 6) {
                    if let evidence = check.evidence, !evidence.isEmpty {
                        Text(verbatim: evidenceLabel(evidence))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .foregroundStyle(evidenceColor(evidence))
                            .background(evidenceColor(evidence).opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    }

                    if let detail = check.detail, !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }

    private var statusColor: Color {
        switch check.status.uppercased() {
        case "PASS":
            return .green
        case "WARN":
            return .orange
        case "FAIL":
            return .red
        default:
            return .secondary
        }
    }

    private func evidenceLabel(_ evidence: String) -> String {
        switch evidence.lowercased() {
        case "simulated":
            return "simulation"
        default:
            return evidence.lowercased()
        }
    }

    private func evidenceColor(_ evidence: String) -> Color {
        switch evidence.lowercased() {
        case "computed":
            return .blue
        case "heuristic":
            return .purple
        case "model":
            return .teal
        case "simulated":
            return .indigo
        case "physical":
            return .green
        default:
            return .secondary
        }
    }
}
