import SwiftUI

enum WorkspaceTab: String, CaseIterable, Identifiable {
    case viewer = "Viewer"
    case talk = "Talk"
    case checks = "Checks & Make"
    case outputs = "Outputs"

    var id: String { rawValue }
}

struct ContentView: View {
    @ObservedObject var appState: AppState
    @State private var selectedTab: WorkspaceTab = .viewer
    @State private var showSettings = false
    @State private var showDiagnostics = false
    @State private var cameraPreset: NamedCameraView = .isometric
    @State private var selectedFeature: String?
    @State private var activeTool: PenPointerTool = .select

    var body: some View {
        NavigationSplitView {
            sidebarContent
        } detail: {
            detailContent
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            appState.configureEngine(url: appState.engineURL)
            Task { await appState.refreshStudio() }
        }) {
            ServerSheet(url: $appState.engineURL)
        }
        .sheet(isPresented: $showDiagnostics) {
            NavigationStack {
                DiagnosticsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showDiagnostics = false }
                        }
                    }
            }
        }
        .task {
            await appState.refreshStudio()
        }
    }

    // MARK: - Sidebar (Phase 1A Home extension point)

    private var sidebarContent: some View {
        List(selection: Binding(
            get: { appState.selectedProjectID },
            set: { newID in
                Task { await appState.selectProject(newID) }
            }
        )) {
            if let errorMessage = appState.errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Projects") {
                let projects = appState.studio?.projects ?? []
                if projects.isEmpty {
                    Text(appState.isLoadingStudio ? "Loading projects…" : "No projects loaded")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(projects) { project in
                        ProjectSidebarRow(project: project)
                            .tag(project.id)
                    }
                }
            }
        }
        .navigationTitle("Form Studio")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    showSettings = true
                } label: {
                    Label("Server", systemImage: "server.rack")
                }
                .accessibilityIdentifier("server-button")
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    showDiagnostics = true
                } label: {
                    Label("Diagnostics", systemImage: "stethoscope")
                }
                .accessibilityIdentifier("diagnostics-button")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await appState.refreshStudio() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(appState.isLoadingStudio || appState.isSmokeMode)
                .accessibilityIdentifier("refresh-studio")
            }
        }
    }

    // MARK: - Detail Workspace

    @ViewBuilder
    private var detailContent: some View {
        if let projectID = appState.selectedProjectID {
            VStack(spacing: 0) {
                Picker("Workspace", selection: $selectedTab) {
                    ForEach(WorkspaceTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                Divider()

                switch selectedTab {
                case .viewer:
                    viewerTab(projectID: projectID)
                case .talk:
                    talkPlaceholder(projectID: projectID)
                case .checks:
                    checksPlaceholder(projectID: projectID)
                case .outputs:
                    outputsPlaceholder(projectID: projectID)
                }
            }
            .navigationTitle(appState.selectedProjectDetail?.project?.name ?? projectID)
            .inlineTitle()
        } else {
            ContentUnavailableView(
                "Select a Project",
                systemImage: "cube.transparent",
                description: Text("Choose a design from the sidebar or configure your Form Studio server.")
            )
            .navigationTitle("Form Studio")
            .inlineTitle()
        }
    }

    @ViewBuilder
    private func viewerTab(projectID: String) -> some View {
        if let designView = appState.selectedDesignView {
            ZStack(alignment: .bottomLeading) {
                DesignViewerRepresentable(
                    design: designView,
                    cameraPreset: $cameraPreset,
                    selectedFeature: $selectedFeature,
                    activeTool: $activeTool
                )
                .ignoresSafeArea(edges: .bottom)

                HStack(spacing: 12) {
                    ForEach(NamedCameraView.allCases, id: \.self) { preset in
                        Button(preset.rawValue.capitalized) {
                            cameraPreset = preset
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(cameraPreset == preset ? .accentColor : .secondary.opacity(0.6))
                    }

                    Spacer()

                    if let selectedFeature {
                        Text("Feature: \(selectedFeature)")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }

                    Text("Pen: \(activeTool.rawValue)")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .padding()
            }
        } else if appState.isLoadingProject {
            ProgressView("Loading \(projectID)…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(
                "Viewer Unavailable",
                systemImage: "cube",
                description: Text(appState.errorMessage ?? "No geometry loaded for \(projectID).")
            )
        }
    }

    // MARK: - Phase 1B / 1C Extension Points

    private func talkPlaceholder(projectID: String) -> some View {
        ContentUnavailableView(
            "Talk",
            systemImage: "bubble.left.and.bubble.right",
            description: Text("Phase 1B Talk & Uploads workspace for \(projectID).")
        )
    }

    private func checksPlaceholder(projectID: String) -> some View {
        List {
            if let detail = appState.selectedProjectDetail {
                Section("Release Gate") {
                    LabeledContent("Done", value: detail.isDone ? "Yes" : "No")
                    if let level = detail.gate?.evidenceLevel {
                        Text(level)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(detail.openItems, id: \.self) { reason in
                        Text(reason)
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    }
                }
                if let checks = detail.checks?.checks, !checks.isEmpty {
                    Section("Checks (\(checks.count))") {
                        ForEach(checks) { check in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(check.label)
                                        .font(.subheadline)
                                    if let value = check.value {
                                        Text(value)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Text(check.status)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(checkColor(check.status))
                            }
                        }
                    }
                }
            } else {
                Text("Phase 1C Checks & Make workspace for \(projectID).")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func outputsPlaceholder(projectID: String) -> some View {
        ContentUnavailableView(
            "Outputs",
            systemImage: "doc.zipper",
            description: Text("Phase 1C head outputs & ShareLink workspace for \(projectID).")
        )
    }

    private func checkColor(_ status: String) -> Color {
        switch status.uppercased() {
        case "PASS":
            return .green
        case "FAIL":
            return .red
        case "WARN":
            return .orange
        default:
            return .secondary
        }
    }
}

private struct ProjectSidebarRow: View {
    let project: ProjectSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(project.name)
                    .font(.headline)
                Spacer()
                if let head = project.head {
                    Text("r\(String(format: "%02d", head))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                if let purpose = project.purpose {
                    Text(purpose)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let checks = project.checks {
                    Text("\(checks.pass)P · \(checks.warn)W · \(checks.fail)F")
                        .font(.caption2.monospaced())
                        .foregroundStyle(checks.fail > 0 ? .red : .secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct DesignViewerRepresentable: UIViewRepresentable {
    let design: DecodedDesignView
    @Binding var cameraPreset: NamedCameraView
    @Binding var selectedFeature: String?
    @Binding var activeTool: PenPointerTool

    func makeCoordinator() -> Coordinator {
        Coordinator(selectedFeature: $selectedFeature, activeTool: $activeTool)
    }

    func makeUIView(context: Context) -> DesignViewer {
        let viewer = DesignViewer(frame: .zero)
        viewer.load(design: design)
        viewer.setNamedView(cameraPreset)
        context.coordinator.loadedProjectID = design.projectID
        context.coordinator.lastCameraPreset = cameraPreset
        context.coordinator.attachPen(to: viewer)
        return viewer
    }

    func updateUIView(_ uiView: DesignViewer, context: Context) {
        if context.coordinator.loadedProjectID != design.projectID {
            uiView.load(design: design)
            context.coordinator.loadedProjectID = design.projectID
        }
        if context.coordinator.lastCameraPreset != cameraPreset {
            uiView.setNamedView(cameraPreset)
            context.coordinator.lastCameraPreset = cameraPreset
        }
    }

    @MainActor
    final class Coordinator {
        var loadedProjectID: String?
        var lastCameraPreset: NamedCameraView?
        private let penPointer = PenPointer()
        private var selectedFeature: Binding<String?>
        private var activeTool: Binding<PenPointerTool>

        init(selectedFeature: Binding<String?>, activeTool: Binding<PenPointerTool>) {
            self.selectedFeature = selectedFeature
            self.activeTool = activeTool
        }

        func attachPen(to viewer: DesignViewer) {
            penPointer.onStateChanged = { [weak self] metrics in
                guard let self else { return }
                if self.selectedFeature.wrappedValue != metrics.selectedFeature {
                    self.selectedFeature.wrappedValue = metrics.selectedFeature
                }
                if self.activeTool.wrappedValue != metrics.currentTool {
                    self.activeTool.wrappedValue = metrics.currentTool
                }
            }
            penPointer.attach(to: viewer)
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
