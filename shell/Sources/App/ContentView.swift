import SwiftUI

@MainActor
final class ProbeRunner: ObservableObject {
    @Published var resultsByID: [String: ExperimentResult] = [:]
    @Published var savedReports: [(url: URL, report: Report)] = []
    @Published var latestReportURL: URL?
    @Published var latestReport: Report?
    @Published var isRunning = false

    /// Populated by unit A1 when the Engine implementation is wired in.
    var engine: Engine?

    func configureEngine(url: URL = ServerSettings.engineURL) {
        let token = try? Keychain.read(
            service: Keychain.defaultService,
            account: Keychain.bearerAccount
        )
        engine = FormEngine(baseURL: url, bearerToken: token)
    }

    func loadSavedReports() {
        _ = ReportStore.shared.finalizeCrashedRunIfNeeded()
        savedReports = ReportStore.shared.loadAll()
        if latestReport == nil, let first = savedReports.first {
            latestReport = first.report
            latestReportURL = first.url
            for result in first.report.results where resultsByID[result.id] == nil {
                resultsByID[result.id] = result
            }
        }
    }

    func runAll(onlyLogic: Bool = false) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }

        var report = Report.current(results: [])
        let started = try? ReportStore.shared.beginRun(report)

        let experiments: [Experiment]
        if onlyLogic {
            experiments = Registry.all.filter { $0.needs.contains(.cloud) }
        } else {
            experiments = Registry.all
        }

        for experiment in experiments {
            ReportStore.shared.markExperimentStarted(id: experiment.id, question: experiment.question)
            let result = await experiment.run(engine: engine)
            resultsByID[experiment.id] = result
            report.results.append(result)
            if let started {
                latestReportURL = try? ReportStore.shared.commitStep(report, filename: started.filename)
            }
        }

        report.diagnostics = ProbeLog.shared.diagnosticsSnapshot(tailLines: 200)

        if !onlyLogic, let engine {
            let postStart = Date()
            do {
                let response = try await engine.postProbe(report, name: report.name)
                let elapsedMs = max(0, Int(Date().timeIntervalSince(postStart) * 1000))
                let ok = (200..<300).contains(response.response.statusCode)
                let postResult = ExperimentResult(
                    id: "post-probe",
                    question: "Did the harness post the report to the engine?",
                    status: ok ? .pass : .fail,
                    durationMs: elapsedMs,
                    metrics: ["status_code": .number(Double(response.response.statusCode))],
                    samples: [],
                    notes: "POST /api/probe/\(report.name) -> HTTP \(response.response.statusCode)"
                )
                report.results.append(postResult)
            } catch {
                let elapsedMs = max(0, Int(Date().timeIntervalSince(postStart) * 1000))
                let postResult = ExperimentResult(
                    id: "post-probe",
                    question: "Did the harness post the report to the engine?",
                    status: .fail,
                    durationMs: elapsedMs,
                    metrics: [:],
                    samples: [],
                    notes: "POST /api/probe/\(report.name) failed: \(error.localizedDescription)"
                )
                report.results.append(postResult)
            }
        }

        if let started {
            latestReportURL = try? ReportStore.shared.finishRun(report, filename: started.filename)
        } else {
            latestReportURL = try? ReportStore.shared.save(report)
        }
        latestReport = report
        savedReports = ReportStore.shared.loadAll()
    }
}

struct ContentView: View {
    @StateObject private var runner = ProbeRunner()
    @State private var engineURL = ServerSettings.engineURL
    @State private var showSettings = false
    @State private var didRunSmoke = false

    var body: some View {
        NavigationStack {
            List {
                if let report = runner.latestReport, let url = runner.latestReportURL {
                    Section("Latest Report") {
                        NavigationLink {
                            ReportView(report: report, fileURL: url)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(report.name)
                                    .font(.headline)
                                Text("\(report.results.count) results")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ShareLink("Share Report JSON", item: url)
                    }
                }

                Section {
                    NavigationLink("Diagnostics") { DiagnosticsView() }
                }

                Section("Experiments") {
                    ForEach(Registry.all, id: \.id) { experiment in
                        let result = runner.resultsByID[experiment.id]
                        NavigationLink {
                            ExperimentDetailView(experiment: experiment, result: result)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(experiment.id)
                                        .font(.headline)
                                    Text(experiment.question)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                StatusBadge(status: result?.status)
                            }
                        }
                    }
                }

                if !runner.savedReports.isEmpty {
                    Section("Saved Reports") {
                        ForEach(runner.savedReports, id: \.url) { item in
                            NavigationLink {
                                ReportView(report: item.report, fileURL: item.url)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.report.name)
                                        .font(.body)
                                    Text(item.url.lastPathComponent)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Form Studio")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Button("Server") {
                        showSettings = true
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(runner.isRunning ? "Running..." : "Run all") {
                        Task {
                            await runner.runAll()
                        }
                    }
                    .disabled(runner.isRunning)
                    .accessibilityIdentifier("run-all")
                }
            }
            .sheet(isPresented: $showSettings, onDismiss: {
                runner.configureEngine(url: engineURL)
            }) {
                ServerSheet(url: $engineURL)
            }
            .task {
                runner.configureEngine(url: engineURL)
                runner.loadSavedReports()
                if ProcessInfo.processInfo.arguments.contains("-probe-smoke") && !didRunSmoke {
                    didRunSmoke = true
                    await runner.runAll(onlyLogic: true)
                }
            }
        }
    }
}

struct StatusBadge: View {
    let status: ExperimentStatus?

    var body: some View {
        Text(label)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    private var label: String {
        status?.rawValue ?? "pending"
    }

    private var color: Color {
        switch status {
        case .pass:
            return .green
        case .fail:
            return .red
        case .skipped:
            return .orange
        case nil:
            return .secondary
        }
    }
}

private extension View {
    func inlineTitle() -> some View {
        #if os(iOS)
        return self.navigationBarTitleDisplayMode(.inline)
        #else
        return self
        #endif
    }
}
