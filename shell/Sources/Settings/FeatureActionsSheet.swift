import Foundation
import SwiftUI

/// Compact action sheet for a selected feature (`Suppress`, `Restore`, `Rename`)
/// calling `POST /api/projects/<id>/tree` with `expect_head` and handling 409 head conflicts.
struct FeatureActionsSheet: View {
    @ObservedObject var appState: AppState
    let projectID: String
    let featureID: String
    let featureLabel: String?
    let isSuppressed: Bool
    let expectHead: Int
    let onCompleted: ((Int?) -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var renameText: String = ""
    @State private var isSubmitting = false
    @State private var conflictMessage: String?
    @State private var errorMessage: String?
    @State private var isReloading = false

    init(
        appState: AppState,
        projectID: String,
        featureID: String,
        featureLabel: String? = nil,
        isSuppressed: Bool = false,
        expectHead: Int,
        onCompleted: ((Int?) -> Void)? = nil
    ) {
        self.appState = appState
        self.projectID = projectID
        self.featureID = featureID
        self.featureLabel = featureLabel
        self.isSuppressed = isSuppressed
        self.expectHead = expectHead
        self.onCompleted = onCompleted
    }

    var body: some View {
        NavigationStack {
            Form {
                featureInfoSection
                visibilityActionsSection
                renameSection
                statusSection
            }
            .navigationTitle("Feature Actions")
            .inlineSheetTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSubmitting || isReloading)
                }
            }
            .onAppear {
                renameText = featureLabel ?? featureID
            }
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var featureInfoSection: some View {
        Section {
            HStack {
                Text("Feature")
                Spacer()
                Text(verbatim: featureLabel ?? featureID)
                    .foregroundStyle(.secondary)
            }
            if let featureLabel, featureLabel != featureID {
                HStack {
                    Text("Identifier")
                    Spacer()
                    Text(verbatim: featureID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("Base Revision")
                Spacer()
                Text(verbatim: "r\(currentHead)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var visibilityActionsSection: some View {
        Section("Build State") {
            if isSuppressed {
                Button {
                    Task {
                        await submitTreeOp(FeatureTreeOpPayload(
                            op: "restore",
                            feature: featureID,
                            label: nil
                        ))
                    }
                } label: {
                    Label("Restore Feature", systemImage: "eye")
                }
                .disabled(isSubmitting || isReloading || conflictMessage != nil)
            } else {
                Button(role: .destructive) {
                    Task {
                        await submitTreeOp(FeatureTreeOpPayload(
                            op: "suppress",
                            feature: featureID,
                            label: nil
                        ))
                    }
                } label: {
                    Label("Suppress Feature", systemImage: "eye.slash")
                }
                .disabled(isSubmitting || isReloading || conflictMessage != nil)
            }
        }
    }

    @ViewBuilder
    private var renameSection: some View {
        Section("Rename") {
            TextField("Feature name", text: $renameText)
                .disabled(isSubmitting || isReloading || conflictMessage != nil)

            Button("Rename Feature") {
                let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                Task {
                    await submitTreeOp(FeatureTreeOpPayload(
                        op: "rename",
                        feature: featureID,
                        label: trimmed
                    ))
                }
            }
            .disabled(
                isSubmitting
                    || isReloading
                    || conflictMessage != nil
                    || renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        if isSubmitting || isReloading {
            Section {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(isReloading ? "Reloading project…" : "Applying change…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        if let conflictMessage {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Revision Conflict (409)", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(verbatim: conflictMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Reload Latest Revision") {
                        Task {
                            await reloadProjectForConflict()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isReloading)
                }
                .padding(.vertical, 4)
            }
        }

        if let errorMessage {
            Section {
                Text(verbatim: errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - Networking

    private var currentHead: Int {
        if let detail = appState.selectedProjectDetail,
           detail.project?.id == projectID,
           let head = detail.project?.head {
            return head
        }
        return expectHead
    }

    private func submitTreeOp(_ op: FeatureTreeOpPayload) async {
        guard !appState.isSmokeMode else { return }
        isSubmitting = true
        conflictMessage = nil
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            let requestBody = FeatureTreeRequestPayload(
                ops: [op],
                expectHead: currentHead,
                preview: false
            )
            let data = try JSONEncoder().encode(requestBody)
            let response = try await appState.engine.rawRequest(
                "/api/projects/\(projectID)/tree",
                method: "POST",
                body: data,
                headers: ["Content-Type": "application/json"]
            )

            if response.response.statusCode == 409 {
                conflictMessage = parseErrorMessage(from: response.data)
                    ?? "Another revision landed after r\(currentHead). Reload the project to continue."
                return
            }

            guard (200..<300).contains(response.response.statusCode) else {
                let message = parseErrorMessage(from: response.data)
                    ?? "Request failed with HTTP \(response.response.statusCode)."
                errorMessage = message
                return
            }

            let decoded = try? JSONDecoder().decode(FeatureTreeCommitResponse.self, from: response.data)
            await appState.loadProject(id: projectID)
            onCompleted?(decoded?.head)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            ProbeLog.shared.log("settings", "POST /api/projects/\(projectID)/tree failed: \(error.localizedDescription)")
        }
    }

    private func reloadProjectForConflict() async {
        isReloading = true
        defer { isReloading = false }
        let before = currentHead
        await appState.loadProject(id: projectID)
        if appState.selectedProjectID == projectID,
           let detail = appState.selectedProjectDetail,
           detail.project?.id == projectID,
           let head = detail.project?.head,
           head != before {
            conflictMessage = nil
            errorMessage = nil
        } else {
            errorMessage = appState.errorMessage
                ?? "Reload did not update project \(projectID); the conflict is still open."
        }
    }

    private func parseErrorMessage(from data: Data) -> String? {
        guard let envelope = try? JSONDecoder().decode(FeatureTreeErrorEnvelope.self, from: data) else {
            let raw = String(data: data.prefix(256), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return raw?.isEmpty == false ? raw : nil
        }
        if let hint = envelope.error.hint, !hint.isEmpty {
            return "\(envelope.error.message) \(hint)"
        }
        return envelope.error.message
    }
}

// MARK: - Private Models & Extensions

private struct FeatureTreeOpPayload: Encodable {
    let op: String
    let feature: String
    let label: String?
}

private struct FeatureTreeRequestPayload: Encodable {
    let ops: [FeatureTreeOpPayload]
    let expectHead: Int
    let preview: Bool

    enum CodingKeys: String, CodingKey {
        case ops
        case expectHead = "expect_head"
        case preview
    }
}

private struct FeatureTreeCommitResponse: Decodable {
    let head: Int?
    let said: String?
}

private struct FeatureTreeErrorBody: Decodable {
    let message: String
    let hint: String?
}

private struct FeatureTreeErrorEnvelope: Decodable {
    let error: FeatureTreeErrorBody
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
