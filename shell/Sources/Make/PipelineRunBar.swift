import SwiftUI
import UserNotifications

/// Compact run-pipeline bar calling `POST /api/projects/<id>/run`, polling
/// `GET /api/projects/<id>/job/<id>` every 1 s until completion, refreshing
/// project detail/outputs on done, and scheduling a local notification if authorized.
struct PipelineRunBar: View {
    @ObservedObject var appState: AppState
    let projectID: String
    var onPipelineFinished: (() -> Void)?

    @State private var activeJob: RunJobStatus?
    @State private var isRunning = false
    @State private var errorMessage: String?
    @State private var pollTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Pipeline")
                        .font(.headline)
                    statusSummaryView
                }

                Spacer()

                Button {
                    startPipeline()
                } label: {
                    if isRunning {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Running…")
                        }
                    } else {
                        Label("Run Pipeline", systemImage: "play.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isRunning || appState.isSmokeMode)
            }

            if let job = activeJob {
                jobProgressView(job: job)
            }

            if let errorMessage {
                Text(verbatim: errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding()
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .onChange(of: projectID) { _, _ in
            pollTask?.cancel()
            pollTask = nil
            activeJob = nil
            isRunning = false
            errorMessage = nil
        }
        .onDisappear {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    @ViewBuilder
    private var statusSummaryView: some View {
        if let statusMap = appState.selectedProjectDetail?.status, !statusMap.isEmpty {
            let orderedKeys = ["geometry", "exports", "checks", "slice"].filter { statusMap[$0] != nil }
            let keys = orderedKeys.isEmpty ? statusMap.keys.sorted() : orderedKeys
            HStack(spacing: 8) {
                ForEach(keys, id: \.self) { key in
                    if let node = statusMap[key] {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(nodeColor(node.state))
                                .frame(width: 7, height: 7)
                            Text(verbatim: key)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } else {
            Text("Build geometry, exports, checks, and slice")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func jobProgressView(job: RunJobStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: "Job \(job.id)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: job.state.uppercased())
                    .font(.caption2.weight(.bold).monospaced())
                    .foregroundStyle(nodeColor(job.state))
            }

            if let steps = job.steps, !steps.isEmpty {
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                    if let summary = stepSummary(step) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(nodeColor(summary.state))
                                .frame(width: 6, height: 6)
                            Text(verbatim: summary.label)
                                .font(.caption)
                            Spacer()
                            Text(verbatim: summary.state)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if let jobError = job.errorMessageText, !jobError.isEmpty {
                Text(verbatim: jobError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }

    private func startPipeline() {
        pollTask?.cancel()
        errorMessage = nil
        isRunning = true

        requestNotificationPermissionIfNeeded()

        let currentProjectID = projectID
        pollTask = Task {
            await runAndPoll(projectID: currentProjectID)
        }
    }

    private func runAndPoll(projectID targetProjectID: String) async {
        defer {
            if projectID == targetProjectID {
                isRunning = false
            }
        }

        do {
            let startBody = Data("{}".utf8)
            let response: RunJobResponse = try await appState.engine.request(
                "/api/projects/\(targetProjectID)/run",
                method: "POST",
                body: startBody
            )

            while !Task.isCancelled {
                let status: RunJobStatus = try await appState.engine.request(
                    "/api/projects/\(targetProjectID)/job/\(response.job)"
                )
                guard projectID == targetProjectID else { return }
                activeJob = status

                let lower = status.state.lowercased()
                if lower != "running" && lower != "queued" {
                    await appState.loadProject(id: targetProjectID)
                    await appState.refreshStudio()
                    onPipelineFinished?()
                    await scheduleCompletionNotification(
                        projectID: targetProjectID,
                        succeeded: lower == "done",
                        error: status.errorMessageText
                    )
                    return
                }

                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        } catch is CancellationError {
            return
        } catch {
            if projectID == targetProjectID {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func requestNotificationPermissionIfNeeded() {
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
        }
    }

    private func scheduleCompletionNotification(
        projectID targetProjectID: String,
        succeeded: Bool,
        error: String?
    ) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        let status = settings.authorizationStatus
        guard status == .authorized || status == .provisional else {
            return
        }

        let content = UNMutableNotificationContent()
        let projectName = appState.selectedProjectDetail?.project?.name ?? targetProjectID
        content.title = succeeded ? "Pipeline Complete" : "Pipeline Failed"
        if succeeded {
            content.body = "\(projectName) finished building checks and outputs."
        } else {
            content.body = error ?? "\(projectName) pipeline did not complete."
        }
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "form-pipeline-\(targetProjectID)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try? await center.add(request)
    }

    private func nodeColor(_ state: String) -> Color {
        switch state.lowercased() {
        case "done", "current", "pass":
            return .green
        case "running", "pending":
            return .blue
        case "stale", "warn":
            return .orange
        case "failed", "fail", "error":
            return .red
        default:
            return .secondary
        }
    }

    private func stepSummary(_ value: JSONValue) -> (label: String, state: String)? {
        guard case .object(let dict) = value else {
            return nil
        }
        let label: String
        if case .string(let s)? = dict["label"], !s.isEmpty {
            label = s
        } else if case .string(let n)? = dict["node"], !n.isEmpty {
            label = n
        } else {
            return nil
        }
        let state: String
        if case .string(let st)? = dict["state"] {
            state = st
        } else {
            state = "pending"
        }
        return (label, state)
    }
}
