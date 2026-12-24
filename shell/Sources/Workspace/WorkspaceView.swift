import SwiftUI

private struct QuickFeatureSheetItem: Identifiable {
    let id = UUID()
    let pick: PencilHitInfo
}

private struct SketchSheetItem: Identifiable {
    let id: String
}

/// Top-level 3D Workspace view combining `ViewerContainerView`, `CameraBarView`,
/// `FaceNormalHUD`, `QuickFeaturePopover`, `PencilToolPalettePresenter`,
/// `GizmoHUD`, `MeasureHUD`, and a collapsible `FeatureTreeView` inspector panel.
struct WorkspaceView: View {
    @ObservedObject var appState: AppState
    let projectID: String
    let projectName: String

    @State private var cameraTrigger = WorkspaceCameraTrigger(preset: .isometric, sequence: 0)
    @State private var selectedFeature: String?
    @State private var hoveredFeature: String?
    @State private var activeTool: PenPointerTool = .select
    @State private var isGizmoActive = false
    @State private var showInspector = true
    @State private var selectedOverlayID: String?
    @State private var activeOverlayPayload: OverlayFieldPayload?

    @StateObject private var pickerController = PencilPickerController()
    @StateObject private var gizmoController = GizmoDragController()
    @StateObject private var measureController = MeasureController()

    @State private var quickFeatureItem: QuickFeatureSheetItem?
    @State private var sketchSheetItem: SketchSheetItem?
    @State private var draftPreviewData: Data?
    @State private var draftPreviewSequence: Int = 0
    @State private var squeezeState = PencilSqueezeState()
    @State private var showManualToolPalette = false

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
                    ZStack {
                        ViewerContainerView(
                            design: designView,
                            engine: appState.engine,
                            projectID: projectID,
                            currentHead: appState.selectedProjectDetail?.project?.head,
                            cameraTrigger: $cameraTrigger,
                            selectedFeature: $selectedFeature,
                            hoveredFeature: $hoveredFeature,
                            activeTool: $activeTool,
                            isGizmoActive: $isGizmoActive,
                            overlayPayload: activeOverlayPayload,
                            pickerController: pickerController,
                            gizmoController: gizmoController,
                            measureController: measureController,
                            draftPreviewData: draftPreviewData,
                            draftPreviewSequence: draftPreviewSequence,
                            onSqueezeStateChanged: { next in
                                squeezeState = next
                            },
                            onFeaturePickForPopover: { pick in
                                quickFeatureItem = QuickFeatureSheetItem(pick: pick)
                            },
                            onReload: {
                                await appState.reloadSelectedProject()
                            }
                        )
                        .ignoresSafeArea(edges: .bottom)

                        viewportOverlays(designView: designView)
                    }

                    if showInspector {
                        Divider()
                        FeatureTreeView(
                            appState: appState,
                            projectID: projectID,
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
        .sheet(item: $quickFeatureItem) { item in
            QuickFeaturePopover(
                appState: appState,
                pick: item.pick,
                projectID: projectID,
                expectHead: appState.selectedProjectDetail?.project?.head,
                onPreviewView: { data in
                    draftPreviewData = data
                    draftPreviewSequence += 1
                },
                onPreviewDiscarded: {
                    draftPreviewData = nil
                    draftPreviewSequence += 1
                },
                onCommitted: { _ in
                    draftPreviewData = nil
                    draftPreviewSequence += 1
                    Task { await appState.reloadSelectedProject() }
                },
                onReload: {
                    draftPreviewData = nil
                    draftPreviewSequence += 1
                    Task { await appState.reloadSelectedProject() }
                },
                onDismiss: {
                    draftPreviewData = nil
                    draftPreviewSequence += 1
                }
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $sketchSheetItem) { item in
            NavigationStack {
                SketchPreviewView(
                    appState: appState,
                    projectID: projectID,
                    featureID: item.id
                )
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { sketchSheetItem = nil }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .onChange(of: projectID) { _, _ in
            resetProjectState()
        }
    }

    @ViewBuilder
    private func viewportOverlays(designView: DecodedDesignView) -> some View {
        let isAssembly = designView.assembly?.isValid == true
        ZStack {
            VStack(spacing: 8) {
                OverlayPickerBar(
                    appState: appState,
                    projectID: projectID,
                    selectedOverlayID: $selectedOverlayID
                ) { payload in
                    activeOverlayPayload = payload
                }
                .padding(.horizontal)
                .padding(.top, 8)

                HStack(alignment: .top, spacing: 12) {
                    if (pickerController.hovered != nil || pickerController.picked != nil),
                       activeTool != .measure {
                        FaceNormalHUD(
                            pick: pickerController.picked,
                            hovered: pickerController.hovered,
                            isAssembly: isAssembly,
                            onAddFeature: {
                                if let pick = pickerController.picked {
                                    quickFeatureItem = QuickFeatureSheetItem(pick: pick)
                                }
                            },
                            onViewSketch: { fid in
                                sketchSheetItem = SketchSheetItem(id: fid)
                            },
                            onClear: {
                                pickerController.clearPick()
                                selectedFeature = nil
                            }
                        )
                    }

                    Spacer(minLength: 0)

                    VStack(alignment: .trailing, spacing: 8) {
                        if activeTool == .measure || !measureController.points.isEmpty {
                            MeasureHUD(controller: measureController)
                                .frame(maxWidth: 300)
                        }

                        if isGizmoActive && gizmoController.hasTarget {
                            GizmoHUD(
                                controller: gizmoController,
                                engine: appState.engine,
                                projectID: projectID,
                                expectHead: appState.selectedProjectDetail?.project?.head,
                                onCancel: {
                                    isGizmoActive = false
                                }
                            )
                        }
                    }
                }
                .padding(.horizontal)

                Spacer(minLength: 0)

                CameraBarView(
                    cameraTrigger: $cameraTrigger,
                    activeTool: $activeTool,
                    hoveredFeature: hoveredFeature,
                    selectedFeature: $selectedFeature,
                    isGizmoActive: $isGizmoActive,
                    canShowGizmo: !appState.isSmokeMode,
                    onOpenPalette: {
                        showManualToolPalette.toggle()
                    }
                )
                .padding()
            }

            if squeezeState.isVisible || showManualToolPalette {
                GeometryReader { proxy in
                    let defaultAnchor = CGPoint(x: proxy.size.width * 0.5, y: proxy.size.height * 0.5)
                    PencilToolPalettePresenter(
                        currentTool: PencilToolMode(penPointerTool: activeTool),
                        anchor: squeezeState.anchor ?? defaultAnchor,
                        isHeld: squeezeState.isHeld,
                        hoverLocation: squeezeState.hoverLocation,
                        onSelect: { mode in
                            if let tool = mode.penPointerTool {
                                activeTool = tool
                            }
                            squeezeState = PencilSqueezeState()
                            showManualToolPalette = false
                        },
                        onCancel: {
                            squeezeState = PencilSqueezeState()
                            showManualToolPalette = false
                        }
                    )
                }
                .allowsHitTesting(!squeezeState.isHeld)
            }
        }
    }

    private func resetProjectState() {
        selectedFeature = nil
        hoveredFeature = nil
        isGizmoActive = false
        selectedOverlayID = nil
        activeOverlayPayload = nil
        pickerController.clearPick()
        measureController.clear()
        gizmoController.clearTarget()
        quickFeatureItem = nil
        sketchSheetItem = nil
        draftPreviewData = nil
        draftPreviewSequence += 1
        squeezeState = PencilSqueezeState()
        showManualToolPalette = false
        cameraTrigger = WorkspaceCameraTrigger(preset: .isometric, sequence: cameraTrigger.sequence + 1)
    }
}
