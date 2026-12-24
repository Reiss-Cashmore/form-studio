import SwiftUI

enum WorkspaceTab: String, CaseIterable, Identifiable {
    case viewer = "Viewer"
    case talk = "Talk"
    case bench = "Bench"
    case checks = "Checks & Make"
    case printSetup = "Print"
    case outputs = "Outputs"

    var id: String { rawValue }
}

struct ContentView: View {
    @ObservedObject var appState: AppState
    @State private var selectedTab: WorkspaceTab = .viewer
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var showSettings = false
    @State private var showStudioSettings = false
    @State private var showDiagnostics = false

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            ProjectsSidebarView(
                appState: appState,
                onOpenSettings: { showSettings = true },
                onOpenDiagnostics: { showDiagnostics = true }
            )
        } detail: {
            detailContent
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            appState.configureEngine(url: appState.engineURL)
            Task { await appState.refreshStudio() }
        }) {
            ServerSheet(url: $appState.engineURL)
        }
        .sheet(isPresented: $showStudioSettings) {
            NavigationStack {
                StudioSettingsView(appState: appState)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showStudioSettings = false }
                        }
                    }
            }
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

    // MARK: - Detail Workspace

    private func isPrintPurpose(project: ProjectSummary?) -> Bool {
        if let purpose = appState.selectedProjectDetail?.purpose {
            if purpose.isModel == true {
                return false
            }
            if let kind = purpose.effectiveKind, !kind.isEmpty {
                return kind == "print"
            }
        }
        if let summaryPurpose = project?.purpose, !summaryPurpose.isEmpty {
            return summaryPurpose == "print"
        }
        return false
    }

    private func visibleTabs(for project: ProjectSummary?) -> [WorkspaceTab] {
        let showPrint = isPrintPurpose(project: project)
        return WorkspaceTab.allCases.filter { tab in
            tab != .printSetup || showPrint
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        if let projectID = appState.selectedProjectID {
            let selectedProject = appState.studio?.projects.first(where: { $0.id == projectID })
            let tabs = visibleTabs(for: selectedProject)
            VStack(spacing: 0) {
                Picker("Workspace", selection: $selectedTab) {
                    ForEach(tabs) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .accessibilityIdentifier("workspace-tab-picker")

                Divider()

                switch selectedTab {
                case .viewer:
                    if let selectedProject {
                        WorkspaceView(appState: appState, project: selectedProject)
                    } else {
                        WorkspaceView(appState: appState, projectID: projectID)
                    }
                case .talk:
                    TalkView(appState: appState, projectID: projectID)
                case .bench:
                    BenchTabView(appState: appState, projectID: projectID)
                case .checks:
                    MakeTabView(appState: appState, projectID: projectID)
                case .printSetup:
                    PrintSetupView(appState: appState, projectDetail: appState.selectedProjectDetail)
                case .outputs:
                    OutputsTabView(appState: appState, projectID: projectID)
                }
            }
            .navigationTitle(appState.selectedProjectDetail?.project?.name ?? selectedProject?.name ?? projectID)
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Button {
                        showStudioSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .accessibilityIdentifier("studio-settings-button")
                }
            }
            .onChange(of: appState.selectedProjectID) { _, _ in
                if selectedTab == .printSetup && !isPrintPurpose(project: selectedProject) {
                    selectedTab = .viewer
                }
            }
            .onChange(of: appState.selectedProjectDetail?.purpose) { _, _ in
                if selectedTab == .printSetup && !isPrintPurpose(project: selectedProject) {
                    selectedTab = .viewer
                }
            }
        } else if selectedTab == .talk {
            TalkView(appState: appState, projectID: nil)
                .navigationTitle("Talk")
                .inlineTitle()
                .toolbar {
                    ToolbarItem(placement: .automatic) {
                        Button("Projects") {
                            selectedTab = .viewer
                        }
                    }
                    ToolbarItem(placement: .automatic) {
                        Button {
                            showStudioSettings = true
                        } label: {
                            Label("Settings", systemImage: "gearshape")
                        }
                        .accessibilityIdentifier("studio-settings-button")
                    }
                }
        } else {
            ContentUnavailableView {
                Label("Select a Project", systemImage: "cube.transparent")
            } description: {
                Text("Choose a design from the sidebar, configure your Form Studio server, or start a conversation in Talk.")
            } actions: {
                Button {
                    selectedTab = .talk
                } label: {
                    Label("Open Talk", systemImage: "bubble.left.and.bubble.right")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("open-talk-button")
            }
            .navigationTitle("Form Studio")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Button {
                        showStudioSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .accessibilityIdentifier("studio-settings-button")
                }
            }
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
