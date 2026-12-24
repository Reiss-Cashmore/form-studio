import SwiftUI

/// Make-mode release approval sheet (AGENTS.md rule 6 & D11):
/// - Shows checks summary, open items, warnings (requiring explicit acknowledgement), and failures.
/// - NEVER auto-approves; calls `POST /api/projects/<id>/approve` only on explicit user tap.
/// - Cleanly displays `409` gate refusals (`error.message` + `error.hint`) and `200` release manifest.
struct ReleaseApprovalSheet: View {
    @ObservedObject var appState: AppState
    let projectID: String

    @Environment(\.dismiss) private var dismiss

    @State private var acknowledgedWarnings: Set<String> = []
    @State private var overriddenFailures: Set<String> = []
    @State private var releaseNote = ""
    @State private var isSubmitting = false
    @State private var refusalError: GateRefusalError?
    @State private var approveResult: ApproveResult?

    var body: some View {
        NavigationStack {
            Form {
                if let result = approveResult {
                    successSection(result: result)
                } else if let detail = appState.selectedProjectDetail {
                    gateStatusSection(detail: detail)
                    checksSummarySection(detail: detail)

                    if let warnings = detail.gate?.warnings, !warnings.isEmpty {
                        warningsSection(warnings: warnings)
                    }

                    if let failures = detail.gate?.failures, !failures.isEmpty {
                        failuresSection(
                            failures: failures,
                            canOverride: detail.gate?.canOverride == true
                        )
                    }

                    noteAndSubmitSection(detail: detail)
                } else {
                    Text("Project details are not loaded.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Release & Approve")
            .inlineSheetTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(approveResult == nil ? "Cancel" : "Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func successSection(result: ApproveResult) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label("Release Approved", systemImage: "checkmark.seal.fill")
                    .font(.headline)
                    .foregroundStyle(.green)

                LabeledContent("Release ID") {
                    Text(verbatim: result.release)
                        .font(.body.monospaced())
                }

                if let manifest = result.manifest {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Manifest Summary")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(verbatim: manifest.displayText)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func gateStatusSection(detail: ProjectDetail) -> some View {
        Section("Release Gate") {
            HStack {
                Text("Verify Status")
                Spacer()
                Text(detail.isDone ? "Done" : "Not Done")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(detail.isDone ? Color.green : Color.orange)
            }

            if let head = detail.project?.head {
                LabeledContent("Head Revision") {
                    Text(verbatim: String(format: "r%02d", head))
                        .font(.body.monospaced())
                }
            }

            if let level = detail.gate?.evidenceLevel, !level.isEmpty {
                LabeledContent("Evidence") {
                    Text(verbatim: level)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !detail.openItems.isEmpty {
                ForEach(detail.openItems, id: \.self) { reason in
                    Label {
                        Text(verbatim: reason)
                            .font(.subheadline)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func checksSummarySection(detail: ProjectDetail) -> some View {
        if let checks = detail.checks {
            Section("Checks Summary") {
                if let rollup = checks.rollup {
                    let pass = rollup["PASS"] ?? 0
                    let warn = rollup["WARN"] ?? 0
                    let fail = rollup["FAIL"] ?? 0
                    Text(verbatim: "\(pass) PASS · \(warn) WARN · \(fail) FAIL")
                        .font(.subheadline.monospaced())
                }

                ForEach(checks.checks.prefix(15)) { check in
                    HStack {
                        Text(verbatim: check.label)
                            .font(.subheadline)
                        Spacer()
                        if let evidence = check.evidence, !evidence.isEmpty {
                            Text(verbatim: evidence)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(verbatim: check.status.uppercased())
                            .font(.caption.weight(.semibold).monospaced())
                            .foregroundStyle(checkStatusColor(check.status))
                    }
                }

                if checks.checks.count > 15 {
                    Text(verbatim: "And \(checks.checks.count - 15) more checks in Checks & Verify.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func warningsSection(warnings: [GateItem]) -> some View {
        Section("Acknowledge Warnings") {
            ForEach(warnings) { warning in
                Toggle(isOn: Binding(
                    get: { acknowledgedWarnings.contains(warning.id) },
                    set: { isOn in
                        if isOn {
                            acknowledgedWarnings.insert(warning.id)
                        } else {
                            acknowledgedWarnings.remove(warning.id)
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: warning.label)
                            .font(.subheadline.weight(.medium))
                        if let val = warning.value, !val.isEmpty {
                            Text(verbatim: val)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func failuresSection(failures: [GateItem], canOverride: Bool) -> some View {
        Section(canOverride ? "Failures (Override Requires Note)" : "Blocking Failures") {
            ForEach(failures) { failure in
                if canOverride {
                    Toggle(isOn: Binding(
                        get: { overriddenFailures.contains(failure.id) },
                        set: { isOn in
                            if isOn {
                                overriddenFailures.insert(failure.id)
                            } else {
                                overriddenFailures.remove(failure.id)
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: failure.label)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.red)
                            if let val = failure.value, !val.isEmpty {
                                Text(verbatim: val)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: failure.label)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.red)
                        if let val = failure.value, !val.isEmpty {
                            Text(verbatim: val)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func noteAndSubmitSection(detail: ProjectDetail) -> some View {
        let warnings = detail.gate?.warnings ?? []
        let allWarningsAcknowledged = warnings.allSatisfy { acknowledgedWarnings.contains($0.id) }
        let trimmedNote = releaseNote.trimmingCharacters(in: .whitespacesAndNewlines)
        let overrideNeedsNote = !overriddenFailures.isEmpty && trimmedNote.count < 3

        Section("Release Note & Approval") {
            TextField(
                overriddenFailures.isEmpty ? "Release note (optional)" : "Override reason (min 3 characters)",
                text: $releaseNote,
                axis: .vertical
            )
            .lineLimit(2...4)

            if let refusalError {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: refusalError.message)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                    if let hint = refusalError.hint, !hint.isEmpty {
                        Text(verbatim: hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Button {
                Task { await submitApproval() }
            } label: {
                if isSubmitting {
                    HStack {
                        ProgressView()
                            .controlSize(.small)
                        Text("Approving…")
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Text("Approve & Release")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isSubmitting || !allWarningsAcknowledged || overrideNeedsNote || appState.isSmokeMode)
        }
    }

    private func submitApproval() async {
        isSubmitting = true
        refusalError = nil
        defer { isSubmitting = false }

        let payload = ApproveRequestBody(
            acknowledged: Array(acknowledgedWarnings).sorted(),
            note: releaseNote.trimmingCharacters(in: .whitespacesAndNewlines),
            overrideFailures: overriddenFailures.isEmpty ? nil : Array(overriddenFailures).sorted()
        )

        do {
            let bodyData = try JSONEncoder().encode(payload)
            let response = try await appState.engine.rawRequest(
                "/api/projects/\(projectID)/approve",
                method: "POST",
                body: bodyData,
                headers: ["Content-Type": "application/json"]
            )

            if (200..<300).contains(response.response.statusCode) {
                let decoded = try JSONDecoder().decode(ApproveResult.self, from: response.data)
                approveResult = decoded
                await appState.loadProject(id: projectID)
                await appState.refreshStudio()
            } else {
                refusalError = parseGateRefusal(data: response.data, statusCode: response.response.statusCode)
            }
        } catch {
            refusalError = GateRefusalError(message: error.localizedDescription, hint: nil)
        }
    }

    private func parseGateRefusal(data: Data, statusCode: Int) -> GateRefusalError {
        if let envelope = try? JSONDecoder().decode(ApproveErrorEnvelope.self, from: data) {
            return GateRefusalError(
                message: envelope.error.message,
                hint: envelope.error.hint
            )
        }
        if let stringEnvelope = try? JSONDecoder().decode(ApproveStringErrorEnvelope.self, from: data) {
            return GateRefusalError(message: stringEnvelope.error, hint: nil)
        }
        let preview = String(data: data.prefix(256), encoding: .utf8) ?? ""
        return GateRefusalError(
            message: preview.isEmpty ? "Release blocked (HTTP \(statusCode))." : preview,
            hint: nil
        )
    }

    private func checkStatusColor(_ status: String) -> Color {
        switch status.uppercased() {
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
}

private struct ApproveRequestBody: Encodable {
    let acknowledged: [String]
    let note: String
    let overrideFailures: [String]?

    enum CodingKeys: String, CodingKey {
        case acknowledged
        case note
        case overrideFailures = "override_failures"
    }
}

private struct ApproveErrorEnvelope: Decodable {
    let error: ApproveErrorDetail
}

private struct ApproveErrorDetail: Decodable {
    let message: String
    let hint: String?
}

private struct ApproveStringErrorEnvelope: Decodable {
    let error: String
}

private struct GateRefusalError: Equatable {
    let message: String
    let hint: String?
}

private extension View {
    func inlineSheetTitle() -> some View {
        #if os(iOS)
        return self.navigationBarTitleDisplayMode(.inline)
        #else
        return self
        #endif
    }
}
