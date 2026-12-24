import SwiftUI

/// Top-level 3D Workspace view combining `ViewerContainerView`, `CameraBarView`,
/// and a collapsible `FeatureTreeView` inspector panel.
struct WorkspaceView: View {
    @ObservedObject var appState: AppState
    let projectID: String
    let projectName: String

    @State private var cameraTrigger = WorkspaceCameraTrigger(preset: .isometric, sequence: 0)
    @State private var selectedFeature: String?
    @State private var hoveredFeature: String?
    @State private var activeTool: PenPointerTool = .select
    @State private var showInspector = true

    init(appState: AppState, project: ProjectSummary) {
        self.appState = appState
        self.projectID = project.id
        self.projectName = project.name
    }

    init(appState: AppState, projectID: String) {
        self.appState = appState
        self.projectID = projectID
        self.projectName = appState.studio?.projects.first(where: { $0.id == projectID })?.name ?? projectID
    }

    var body: some View {
        Group {
            if let designView = appState.selectedDesignView, designView.projectID == projectID {
                HStack(spacing: 0) {
                    ZStack(alignment: .bottom) {
                        ViewerContainerView(
                            design: designView,
                            cameraTrigger: $cameraTrigger,
                            selectedFeature: $selectedFeature,
                            hoveredFeature: $hoveredFeature,
                            activeTool: $activeTool
                        )
                        .ignoresSafeArea(edges: .bottom)

                        CameraBarView(
                            cameraTrigger: $cameraTrigger,
                            activeTool: $activeTool,
                            hoveredFeature: hoveredFeature,
                            selectedFeature: $selectedFeature
                        )
                        .padding()
                    }

                    if showInspector {
                        Divider()
                        FeatureTreeView(
                            designView: designView,
                            projectDetail: appState.selectedProjectDetail,
                            selectedFeature: $selectedFeature,
                            hoveredFeature: hoveredFeature
                        )
                        .frame(width: 280)
                    }
                }
            } else if appState.isLoadingProject {
                ProgressView {
                    Text(verbatim: "Loading \(projectName)…")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("Viewer Unavailable", systemImage: "cube")
                } description: {
                    Text(verbatim: appState.errorMessage ?? "No geometry loaded for \(projectName).")
                } actions: {
                    Button("Reload View") {
                        Task { await appState.loadProject(id: projectID) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(appState.isSmokeMode)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showInspector.toggle()
                    }
                } label: {
                    Label(
                        showInspector ? "Hide Features" : "Show Features",
                        systemImage: "sidebar.right"
                    )
                }
                .accessibilityIdentifier("toggle-feature-inspector")
            }
        }
        .onChange(of: projectID) { _, _ in
            selectedFeature = nil
            hoveredFeature = nil
            cameraTrigger = WorkspaceCameraTrigger(preset: .isometric, sequence: cameraTrigger.sequence + 1)
        }
    }
}
