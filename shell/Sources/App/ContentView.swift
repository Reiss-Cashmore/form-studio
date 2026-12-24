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
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var showSettings = false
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

    @ViewBuilder
    private var detailContent: some View {
        if let projectID = appState.selectedProjectID {
            let selectedProject = appState.studio?.projects.first(where: { $0.id == projectID })
            VStack(spacing: 0) {
                Picker("Workspace", selection: $selectedTab) {
                    ForEach(WorkspaceTab.allCases) { tab in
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
                case .checks:
                    MakeTabView(appState: appState, projectID: projectID)
                case .outputs:
                    OutputsTabView(appState: appState, projectID: projectID)
                }
            }
            .navigationTitle(appState.selectedProjectDetail?.project?.name ?? selectedProject?.name ?? projectID)
            .inlineTitle()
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
