import SwiftUI
import UIKit
import SceneKit

/// Named camera trigger supported by `CameraBarView` and `ViewerContainerView`.
enum WorkspaceCameraPreset: String, CaseIterable, Identifiable, Sendable {
    case front
    case top
    case isometric
    case fit

    var id: String { rawValue }

    var label: String {
        switch self {
        case .front:
            return "Front"
        case .top:
            return "Top"
        case .isometric:
            return "Iso"
        case .fit:
            return "Fit"
        }
    }

    var systemImage: String {
        switch self {
        case .front:
            return "square.on.square"
        case .top:
            return "arrow.down.to.line"
        case .isometric:
            return "cube"
        case .fit:
            return "viewfinder"
        }
    }
}

/// Value-type trigger so repeated taps on the same camera preset (e.g. `Fit`) still fire `updateUIView`.
struct WorkspaceCameraTrigger: Equatable, Sendable {
    let preset: WorkspaceCameraPreset
    let sequence: Int

    init(preset: WorkspaceCameraPreset, sequence: Int = 0) {
        self.preset = preset
        self.sequence = sequence
    }
}

/// SwiftUI `UIViewRepresentable` hosting `DesignViewer` and wiring `PenPointer`, `PencilPickerController`,
/// `GizmoDragController`, `MeasureController`, `MeasureOverlayBuilder`, and `OverlayRenderer`.
struct ViewerContainerView: UIViewRepresentable {
    let design: DecodedDesignView
    let engine: Engine
    let projectID: String
    let currentHead: Int?
    @Binding var cameraTrigger: WorkspaceCameraTrigger
    @Binding var selectedFeature: String?
    @Binding var hoveredFeature: String?
    @Binding var activeTool: PenPointerTool
    @Binding var isGizmoActive: Bool
    var overlayPayload: OverlayFieldPayload? = nil
    @ObservedObject var pickerController: PencilPickerController
    @ObservedObject var gizmoController: GizmoDragController
    @ObservedObject var measureController: MeasureController
    var draftPreviewData: Data? = nil
    var draftPreviewSequence: Int = 0
    var onSqueezeStateChanged: ((PencilSqueezeState) -> Void)? = nil
    var onFeaturePickForPopover: ((PencilHitInfo) -> Void)? = nil
    var onReload: (() async -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(
            engine: engine,
            projectID: projectID,
            currentHead: currentHead,
            selectedFeature: $selectedFeature,
            hoveredFeature: $hoveredFeature,
            activeTool: $activeTool,
            isGizmoActive: $isGizmoActive,
            pickerController: pickerController,
            gizmoController: gizmoController,
            measureController: measureController,
            onSqueezeStateChanged: onSqueezeStateChanged,
            onFeaturePickForPopover: onFeaturePickForPopover,
            onReload: onReload
        )
    }

    func makeUIView(context: Context) -> DesignViewer {
        let viewer = DesignViewer(frame: .zero)
        let coordinator = context.coordinator
        coordinator.load(design: design, into: viewer, preserveCamera: false)
        coordinator.schedulePickingMetadata(design: design, viewer: viewer)
        coordinator.applyCamera(cameraTrigger, to: viewer)
        coordinator.syncSelection(selectedFeature, to: viewer)
        coordinator.syncOverlay(overlayPayload, to: viewer)
        coordinator.attachControllers(to: viewer)
        coordinator.syncTool(activeTool)
        coordinator.syncGizmoTarget(design: design, isActive: isGizmoActive, to: viewer, force: true)
        coordinator.syncMeasureOverlay(points: measureController.points, to: viewer, force: true)
        return viewer
    }

    func updateUIView(_ uiView: DesignViewer, context: Context) {
        let coordinator = context.coordinator
        coordinator.updateContext(
            engine: engine,
            projectID: projectID,
            currentHead: currentHead,
            selectedFeature: $selectedFeature,
            hoveredFeature: $hoveredFeature,
            activeTool: $activeTool,
            isGizmoActive: $isGizmoActive,
            pickerController: pickerController,
            gizmoController: gizmoController,
            measureController: measureController,
            onSqueezeStateChanged: onSqueezeStateChanged,
            onFeaturePickForPopover: onFeaturePickForPopover,
            onReload: onReload
        )

        let reloaded = coordinator.loadIfNeeded(design: design, into: uiView)
        if reloaded {
            coordinator.schedulePickingMetadata(design: design, viewer: uiView)
        }
        let draftTransition = coordinator.syncDraftIfNeeded(
            data: draftPreviewData,
            sequence: draftPreviewSequence,
            design: design,
            to: uiView
        )
        coordinator.applyCameraIfNeeded(cameraTrigger, to: uiView)
        coordinator.syncSelection(selectedFeature, to: uiView)
        coordinator.syncOverlay(
            overlayPayload,
            to: uiView,
            forceReapply: reloaded || draftTransition != .none
        )
        coordinator.syncTool(activeTool)
        coordinator.syncGizmoTarget(
            design: design,
            isActive: isGizmoActive,
            to: uiView,
            force: reloaded || draftTransition == .restoredCommitted
        )
        coordinator.syncMeasureOverlay(
            points: measureController.points,
            to: uiView,
            force: reloaded || draftTransition != .none
        )
    }

    static func dismantleUIView(_ uiView: DesignViewer, coordinator: Coordinator) {
        coordinator.detachControllers(from: uiView)
    }

    @MainActor
    final class Coordinator {
        enum DraftTransition {
            case none
            case enteredDraft
            case restoredCommitted
        }

        private struct OverlayIdentity: Equatable {
            let id: String
            let vertexCount: Int?
            let valuesBase64: String?
            let colorsBase64: String?

            init(_ payload: OverlayFieldPayload) {
                self.id = payload.id
                self.vertexCount = payload.vertexCount
                self.valuesBase64 = payload.valuesBase64
                self.colorsBase64 = payload.colorsBase64
            }
        }

        private struct GizmoTargetKey: Equatable {
            let loadID: UUID
            let isActive: Bool
            let partID: String?
        }

        private var loadedDesignID: UUID?
        private var loadedProjectID: String?
        private var lastCameraTrigger: WorkspaceCameraTrigger?
        private var lastSyncedSelection: String?
        private var lastSyncedTool: PenPointerTool?
        private var lastAppliedOverlay: OverlayIdentity?
        private var lastDraftSequence: Int = 0
        private var lastGizmoTargetKey: GizmoTargetKey?
        private var lastMeasurePoints: [MeasurePoint] = []
        private var pickedMeshIndex: Int?
        private var lastPickedPartID: String?

        private var pickingSyncGeneration: UInt64 = 0
        private var toolSyncGeneration: UInt64 = 0
        private var gizmoSyncGeneration: UInt64 = 0

        private let penPointer = PenPointer()
        private(set) var engine: Engine
        private(set) var projectID: String
        private(set) var currentHead: Int?
        private var selectedFeature: Binding<String?>
        private var hoveredFeature: Binding<String?>
        private var activeTool: Binding<PenPointerTool>
        private var isGizmoActive: Binding<Bool>
        private weak var pickerController: PencilPickerController?
        private weak var gizmoController: GizmoDragController?
        private weak var measureController: MeasureController?
        private var onSqueezeStateChanged: ((PencilSqueezeState) -> Void)?
        private var onFeaturePickForPopover: ((PencilHitInfo) -> Void)?
        private var onReload: (() async -> Void)?

        init(
            engine: Engine,
            projectID: String,
            currentHead: Int?,
            selectedFeature: Binding<String?>,
            hoveredFeature: Binding<String?>,
            activeTool: Binding<PenPointerTool>,
            isGizmoActive: Binding<Bool>,
            pickerController: PencilPickerController,
            gizmoController: GizmoDragController,
            measureController: MeasureController,
            onSqueezeStateChanged: ((PencilSqueezeState) -> Void)?,
            onFeaturePickForPopover: ((PencilHitInfo) -> Void)?,
            onReload: (() async -> Void)?
        ) {
            self.engine = engine
            self.projectID = projectID
            self.currentHead = currentHead
            self.selectedFeature = selectedFeature
            self.hoveredFeature = hoveredFeature
            self.activeTool = activeTool
            self.isGizmoActive = isGizmoActive
            self.pickerController = pickerController
            self.gizmoController = gizmoController
            self.measureController = measureController
            self.onSqueezeStateChanged = onSqueezeStateChanged
            self.onFeaturePickForPopover = onFeaturePickForPopover
            self.onReload = onReload
        }

        func updateContext(
            engine: Engine,
            projectID: String,
            currentHead: Int?,
            selectedFeature: Binding<String?>,
            hoveredFeature: Binding<String?>,
            activeTool: Binding<PenPointerTool>,
            isGizmoActive: Binding<Bool>,
            pickerController: PencilPickerController,
            gizmoController: GizmoDragController,
            measureController: MeasureController,
            onSqueezeStateChanged: ((PencilSqueezeState) -> Void)?,
            onFeaturePickForPopover: ((PencilHitInfo) -> Void)?,
            onReload: (() async -> Void)?
        ) {
            self.engine = engine
            self.projectID = projectID
            self.currentHead = currentHead
            self.selectedFeature = selectedFeature
            self.hoveredFeature = hoveredFeature
            self.activeTool = activeTool
            self.isGizmoActive = isGizmoActive
            self.pickerController = pickerController
            self.gizmoController = gizmoController
            self.measureController = measureController
            self.onSqueezeStateChanged = onSqueezeStateChanged
            self.onFeaturePickForPopover = onFeaturePickForPopover
            self.onReload = onReload
        }

        func load(design: DecodedDesignView, into viewer: DesignViewer, preserveCamera: Bool) {
            viewer.load(design: design, preserveCamera: preserveCamera)
            loadedDesignID = design.loadID
            loadedProjectID = design.projectID
            lastSyncedSelection = nil
            pickedMeshIndex = nil
            lastPickedPartID = nil
            ProbeLog.shared.log(
                "viewer",
                "Loaded design \(design.projectID): \(design.features.count) features, \(design.totalTriangles) tris, \(design.payloadBytes) B"
            )
        }

        func loadIfNeeded(design: DecodedDesignView, into viewer: DesignViewer) -> Bool {
            guard loadedDesignID != design.loadID else {
                return false
            }
            let sameProject = (loadedProjectID == design.projectID)
            load(design: design, into: viewer, preserveCamera: sameProject)
            return true
        }

        func schedulePickingMetadata(design: DecodedDesignView, viewer: DesignViewer) {
            let picking = viewer.assembledPickingPayload(for: design)
            let faceIDs = design.features.map(\.faceIDs)
            schedulePickingUpdate(picking: picking, faceIDs: faceIDs)
        }

        private func schedulePickingUpdate(picking: PencilPickingPayload?, faceIDs: [[UInt32]?]) {
            pickingSyncGeneration &+= 1
            let gen = pickingSyncGeneration
            Task { @MainActor [weak self] in
                guard let self, self.pickingSyncGeneration == gen else { return }
                self.pickerController?.update(picking: picking, faceIDs: faceIDs)
            }
        }

        func syncDraftIfNeeded(
            data: Data?,
            sequence: Int,
            design: DecodedDesignView,
            to viewer: DesignViewer
        ) -> DraftTransition {
            guard lastDraftSequence != sequence else { return .none }
            lastDraftSequence = sequence
            if let data {
                guard viewer.loadDraftViewData(data) else {
                    return .none
                }
                lastAppliedOverlay = nil
                lastGizmoTargetKey = nil
                scheduleClearGizmoTarget()
                schedulePickingUpdate(picking: nil, faceIDs: [])
                return .enteredDraft
            } else {
                let wasDraft = viewer.isShowingDraft
                viewer.restoreCommittedView()
                guard wasDraft else { return .none }
                lastAppliedOverlay = nil
                lastGizmoTargetKey = nil
                schedulePickingMetadata(design: viewer.committedDesign ?? design, viewer: viewer)
                return .restoredCommitted
            }
        }

        func syncOverlay(
            _ payload: OverlayFieldPayload?,
            to viewer: DesignViewer,
            forceReapply: Bool = false
        ) {
            if let payload {
                let identity = OverlayIdentity(payload)
                guard forceReapply || lastAppliedOverlay != identity else { return }
                lastAppliedOverlay = identity
                OverlayRenderer.applyOverlay(payload, to: viewer)
            } else if lastAppliedOverlay != nil {
                lastAppliedOverlay = nil
                OverlayRenderer.clearOverlay(from: viewer)
            }
        }

        func applyCamera(_ trigger: WorkspaceCameraTrigger, to viewer: DesignViewer) {
            lastCameraTrigger = trigger
            switch trigger.preset {
            case .front:
                viewer.setNamedView(.front)
            case .top:
                viewer.setNamedView(.top)
            case .isometric, .fit:
                viewer.setNamedView(.isometric)
            }
        }

        func applyCameraIfNeeded(_ trigger: WorkspaceCameraTrigger, to viewer: DesignViewer) {
            guard lastCameraTrigger != trigger else { return }
            applyCamera(trigger, to: viewer)
        }

        func syncSelection(_ feature: String?, to viewer: DesignViewer) {
            guard lastSyncedSelection != feature else { return }
            lastSyncedSelection = feature
            pickedMeshIndex = nil
            penPointer.syncSelectedFeature(feature)
            viewer.highlight(feature: feature, color: .systemBlue)
        }

        func syncTool(_ tool: PenPointerTool) {
            guard lastSyncedTool != tool else { return }
            lastSyncedTool = tool
            penPointer.syncTool(tool)
            toolSyncGeneration &+= 1
            let gen = toolSyncGeneration
            let mode = PencilToolMode(penPointerTool: tool)
            Task { @MainActor [weak self] in
                guard let self, self.toolSyncGeneration == gen else { return }
                self.pickerController?.setTool(mode)
            }
        }

        func syncGizmoTarget(
            design: DecodedDesignView,
            isActive: Bool,
            to viewer: DesignViewer,
            force: Bool = false
        ) {
            guard let gizmo = gizmoController else { return }
            if gizmo.isDragging || gizmo.isCommitting {
                return
            }

            if viewer.isShowingDraft {
                if force || lastGizmoTargetKey != nil {
                    lastGizmoTargetKey = nil
                    scheduleClearGizmoTarget()
                }
                return
            }

            guard isActive else {
                let key = GizmoTargetKey(loadID: design.loadID, isActive: false, partID: nil)
                if force || lastGizmoTargetKey != key {
                    lastGizmoTargetKey = key
                    scheduleClearGizmoTarget()
                }
                return
            }

            if let assembly = design.assembly, assembly.isValid {
                let candidatePartID = resolveTargetPartID(in: assembly, viewer: viewer)
                let key = GizmoTargetKey(loadID: design.loadID, isActive: true, partID: candidatePartID)
                guard force || lastGizmoTargetKey != key else { return }
                lastGizmoTargetKey = key

                guard let partID = candidatePartID,
                      let part = assembly.parts.first(where: { $0.id == partID }) else {
                    scheduleClearGizmoTarget()
                    return
                }
                let nodes = viewer.nodes(forPart: partID)
                let anchor = part.centerPoint ?? ((design.boundsMin + design.boundsMax) * 0.5)
                let joint = assembly.joints.first(where: { $0.part == partID })?.toGizmoDescriptor()
                let label = (part.label?.isEmpty == false ? part.label : nil) ?? partID
                scheduleSetGizmoTarget(
                    partID: partID,
                    label: label,
                    nodes: nodes,
                    anchor: anchor,
                    joint: joint,
                    viewer: viewer
                )
            } else {
                let key = GizmoTargetKey(loadID: design.loadID, isActive: true, partID: nil)
                guard force || lastGizmoTargetKey != key else { return }
                lastGizmoTargetKey = key
                let nodes = viewer.nodes(forPart: nil)
                let anchor = (design.boundsMin + design.boundsMax) * 0.5
                scheduleSetGizmoTarget(
                    partID: nil,
                    label: "Body",
                    nodes: nodes,
                    anchor: anchor,
                    joint: nil,
                    viewer: viewer
                )
            }
        }

        private func scheduleClearGizmoTarget() {
            gizmoSyncGeneration &+= 1
            let gen = gizmoSyncGeneration
            Task { @MainActor [weak self] in
                guard let self, self.gizmoSyncGeneration == gen else { return }
                guard let gizmo = self.gizmoController, !gizmo.isDragging, !gizmo.isCommitting else { return }
                gizmo.clearTarget()
            }
        }

        private func scheduleSetGizmoTarget(
            partID: String?,
            label: String,
            nodes: [SCNNode],
            anchor: SIMD3<Float>,
            joint: GizmoJointDescriptor?,
            viewer: DesignViewer
        ) {
            gizmoSyncGeneration &+= 1
            let gen = gizmoSyncGeneration
            Task { @MainActor [weak self, weak viewer] in
                guard let self, self.gizmoSyncGeneration == gen else { return }
                guard let viewer, !viewer.isShowingDraft else { return }
                guard let gizmo = self.gizmoController, !gizmo.isDragging, !gizmo.isCommitting else { return }
                gizmo.setTarget(
                    partID: partID,
                    label: label,
                    nodes: nodes,
                    anchor: anchor,
                    joint: joint
                )
            }
        }

        private func resolveTargetPartID(
            in assembly: DesignAssemblyPayload,
            viewer: DesignViewer
        ) -> String? {
            if let pickedPart = lastPickedPartID,
               assembly.parts.contains(where: { $0.id == pickedPart }) {
                return pickedPart
            }
            if let pickerPart = pickerController?.picked?.part,
               assembly.parts.contains(where: { $0.id == pickerPart }) {
                return pickerPart
            }
            if let featurePart = viewer.partID(forFeature: selectedFeature.wrappedValue),
               assembly.parts.contains(where: { $0.id == featurePart }) {
                return featurePart
            }
            return assembly.parts.first?.id
        }

        func syncMeasureOverlay(
            points: [MeasurePoint],
            to viewer: DesignViewer,
            force: Bool = false
        ) {
            guard force || lastMeasurePoints != points else { return }
            lastMeasurePoints = points
            if points.isEmpty {
                MeasureOverlayBuilder.remove(from: viewer.modelRootNode)
            } else {
                let radius = CGFloat(max(0.6, min(2.4, viewer.boundingRadius * 0.025)))
                MeasureOverlayBuilder.update(viewer.modelRootNode, points: points, markerRadius: radius)
            }
        }

        func attachControllers(to viewer: DesignViewer) {
            if let gizmo = gizmoController {
                gizmo.onCommitSuccess = { [weak self] _ in
                    Task { @MainActor [weak self] in
                        await self?.onReload?()
                    }
                }
                gizmo.onDragEnded = { [weak self, weak gizmo] in
                    guard let self, let gizmo else { return }
                    Task { @MainActor [weak self, weak gizmo] in
                        guard let self, let gizmo else { return }
                        await gizmo.commit(
                            engine: self.engine,
                            projectID: self.projectID,
                            expectHead: self.currentHead
                        )
                    }
                }
                Task { @MainActor [weak gizmo, weak viewer] in
                    guard let gizmo, let viewer else { return }
                    gizmo.attach(to: viewer)
                }
            }

            penPointer.shouldYieldToGizmo = { [weak self] point in
                self?.gizmoController?.canBeginDrag(at: point) ?? false
            }

            penPointer.onHoverHit = { [weak self, weak viewer] hit, _ in
                guard let self, let viewer else { return }
                guard let hit else {
                    self.pickerController?.handleHover(hit: nil)
                    viewer.highlight(
                        meshIndex: self.pickedMeshIndex,
                        feature: self.selectedFeature.wrappedValue,
                        color: .systemBlue
                    )
                    return
                }
                let worldNormal = viewer.worldNormal(for: hit)
                if let picker = self.pickerController {
                    let info = picker.resolve(
                        meshIndex: hit.meshIndex,
                        part: hit.part,
                        feature: hit.feature,
                        faceIndex: hit.faceIndex,
                        worldPoint: hit.worldPoint,
                        worldNormal: worldNormal
                    )
                    picker.handleHover(hit: info)
                }
                viewer.highlight(meshIndex: hit.meshIndex, feature: hit.feature, color: .systemOrange)
            }

            penPointer.onPencilTap = { [weak self, weak viewer] point, hit in
                guard let self, let viewer else { return }
                if self.gizmoController?.canBeginDrag(at: point) == true {
                    return
                }
                guard let picker = self.pickerController else { return }
                guard let hit else {
                    picker.handleTap(at: point, hit: nil)
                    self.pickedMeshIndex = nil
                    self.lastPickedPartID = nil
                    self.lastSyncedSelection = nil
                    self.penPointer.syncSelectedFeature(nil)
                    self.selectedFeature.wrappedValue = nil
                    viewer.highlight(feature: nil)
                    return
                }
                let worldNormal = viewer.worldNormal(for: hit)
                let rawHit = picker.resolve(
                    meshIndex: hit.meshIndex,
                    part: hit.part,
                    feature: hit.feature,
                    faceIndex: hit.faceIndex,
                    worldPoint: hit.worldPoint,
                    worldNormal: worldNormal
                )
                let picked = picker.handleTap(
                    at: point,
                    hit: rawHit,
                    project: { [weak viewer] world in
                        viewer?.projectPoint(world.simd)
                    }
                )
                if let picked {
                    self.pickedMeshIndex = picked.meshIndex
                    self.lastPickedPartID = picked.part
                    self.lastSyncedSelection = picked.feature
                    self.penPointer.syncSelectedFeature(picked.feature)
                    self.selectedFeature.wrappedValue = picked.feature
                    viewer.highlight(meshIndex: picked.meshIndex, feature: picked.feature, color: .systemBlue)
                    if self.isGizmoActive.wrappedValue, let design = viewer.loadedDesign {
                        self.syncGizmoTarget(design: design, isActive: true, to: viewer)
                    }
                    if self.activeTool.wrappedValue == .feature {
                        self.onFeaturePickForPopover?(picked)
                    }
                }
            }

            penPointer.onMeasureTap = { [weak self, weak viewer] point, hit in
                guard let self, let viewer, let measure = self.measureController else { return }
                if self.gizmoController?.canBeginDrag(at: point) == true {
                    return
                }
                if let hit {
                    if let picker = self.pickerController,
                       let snap = picker.nearestEdge(to: point, project: { [weak viewer] world in
                           viewer?.projectPoint(world.simd)
                       }) {
                        measure.addPick(
                            position: snap.point.simd,
                            normal: nil,
                            feature: snap.edge.feature ?? hit.feature,
                            part: snap.edge.part ?? hit.part
                        )
                    } else {
                        let worldNormal = viewer.worldNormal(for: hit)
                        let resolved = self.pickerController?.resolve(
                            meshIndex: hit.meshIndex,
                            part: hit.part,
                            feature: hit.feature,
                            faceIndex: hit.faceIndex,
                            worldPoint: hit.worldPoint,
                            worldNormal: worldNormal
                        )
                        measure.addPick(
                            position: resolved?.worldPoint.simd ?? hit.worldPoint,
                            normal: resolved?.normal?.simd ?? worldNormal,
                            feature: resolved?.feature ?? hit.feature,
                            part: resolved?.part ?? hit.part
                        )
                    }
                } else if let picker = self.pickerController,
                          let snap = picker.nearestEdge(to: point, project: { [weak viewer] world in
                              viewer?.projectPoint(world.simd)
                          }) {
                    measure.addPick(
                        position: snap.point.simd,
                        normal: nil,
                        feature: snap.edge.feature,
                        part: snap.edge.part
                    )
                } else {
                    ProbeLog.shared.log("measure", "Pencil tap missed the part mesh")
                }
            }

            penPointer.onSqueezeStateChanged = { [weak self] state in
                Task { @MainActor [weak self] in
                    self?.onSqueezeStateChanged?(state)
                }
            }

            penPointer.onStateChanged = { [weak self, weak penPointer] metrics in
                guard let self else { return }
                let newHovered = penPointer?.hoveredFeature
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.hoveredFeature.wrappedValue != newHovered {
                        self.hoveredFeature.wrappedValue = newHovered
                    }
                    if self.activeTool.wrappedValue != metrics.currentTool {
                        self.lastSyncedTool = metrics.currentTool
                        self.activeTool.wrappedValue = metrics.currentTool
                        self.pickerController?.setTool(PencilToolMode(penPointerTool: metrics.currentTool))
                    }
                }
            }

            penPointer.attach(to: viewer)
        }

        func detachControllers(from viewer: DesignViewer) {
            pickingSyncGeneration &+= 1
            toolSyncGeneration &+= 1
            gizmoSyncGeneration &+= 1

            penPointer.onStateChanged = nil
            penPointer.onHoverHit = nil
            penPointer.onPencilTap = nil
            penPointer.onMeasureTap = nil
            penPointer.onSqueezeStateChanged = nil
            penPointer.shouldYieldToGizmo = nil
            penPointer.detach()

            if let gizmo = gizmoController {
                gizmo.onCommitSuccess = nil
                gizmo.onDragEnded = nil
                let expectedView = viewer.scnView
                Task { @MainActor [weak gizmo, weak expectedView] in
                    guard let gizmo, let expectedView else { return }
                    if gizmo.pencilPanRecognizer?.view === expectedView || gizmo.gizmoNode.parent != nil {
                        gizmo.detach()
                    }
                }
            }
        }
    }
}
