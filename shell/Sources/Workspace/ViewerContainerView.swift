import SwiftUI
import UIKit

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

/// SwiftUI `UIViewRepresentable` hosting `DesignViewer` and attaching `PenPointer` for the loaded project view.
struct ViewerContainerView: UIViewRepresentable {
    let design: DecodedDesignView
    @Binding var cameraTrigger: WorkspaceCameraTrigger
    @Binding var selectedFeature: String?
    @Binding var hoveredFeature: String?
    @Binding var activeTool: PenPointerTool
    var overlayPayload: OverlayFieldPayload? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(
            selectedFeature: $selectedFeature,
            hoveredFeature: $hoveredFeature,
            activeTool: $activeTool
        )
    }

    func makeUIView(context: Context) -> DesignViewer {
        let viewer = DesignViewer(frame: .zero)
        context.coordinator.load(design: design, into: viewer)
        context.coordinator.applyCamera(cameraTrigger, to: viewer)
        context.coordinator.syncSelection(selectedFeature, to: viewer)
        context.coordinator.syncOverlay(overlayPayload, to: viewer)
        context.coordinator.attachPen(to: viewer)
        context.coordinator.syncTool(activeTool)
        return viewer
    }

    func updateUIView(_ uiView: DesignViewer, context: Context) {
        let reloaded = context.coordinator.loadIfNeeded(design: design, into: uiView)
        context.coordinator.applyCameraIfNeeded(cameraTrigger, to: uiView)
        context.coordinator.syncSelection(selectedFeature, to: uiView)
        context.coordinator.syncOverlay(overlayPayload, to: uiView, forceReapply: reloaded)
        context.coordinator.syncTool(activeTool)
    }

    static func dismantleUIView(_ uiView: DesignViewer, coordinator: Coordinator) {
        coordinator.detachPen()
    }

    @MainActor
    final class Coordinator {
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

        private var loadedProjectID: String?
        private var loadedPayloadBytes: Int?
        private var loadedTriangles: Int?
        private var lastCameraTrigger: WorkspaceCameraTrigger?
        private var lastSyncedSelection: String?
        private var lastSyncedTool: PenPointerTool?
        private var lastAppliedOverlay: OverlayIdentity?

        private let penPointer = PenPointer()
        private var selectedFeature: Binding<String?>
        private var hoveredFeature: Binding<String?>
        private var activeTool: Binding<PenPointerTool>

        init(
            selectedFeature: Binding<String?>,
            hoveredFeature: Binding<String?>,
            activeTool: Binding<PenPointerTool>
        ) {
            self.selectedFeature = selectedFeature
            self.hoveredFeature = hoveredFeature
            self.activeTool = activeTool
        }

        func load(design: DecodedDesignView, into viewer: DesignViewer) {
            viewer.load(design: design)
            loadedProjectID = design.projectID
            loadedPayloadBytes = design.payloadBytes
            loadedTriangles = design.totalTriangles
            lastSyncedSelection = nil
            ProbeLog.shared.log(
                "viewer",
                "Loaded design \(design.projectID): \(design.features.count) features, \(design.totalTriangles) tris, \(design.payloadBytes) B"
            )
        }

        func loadIfNeeded(design: DecodedDesignView, into viewer: DesignViewer) -> Bool {
            guard loadedProjectID != design.projectID
                || loadedPayloadBytes != design.payloadBytes
                || loadedTriangles != design.totalTriangles else {
                return false
            }
            load(design: design, into: viewer)
            return true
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
            penPointer.syncSelectedFeature(feature)
            if viewer.highlightedFeature != feature {
                viewer.highlight(feature: feature, color: .systemBlue)
            }
        }

        func syncTool(_ tool: PenPointerTool) {
            guard lastSyncedTool != tool else { return }
            lastSyncedTool = tool
            penPointer.syncTool(tool)
        }

        func attachPen(to viewer: DesignViewer) {
            penPointer.onStateChanged = { [weak self, weak penPointer] metrics in
                guard let self else { return }
                let newHovered = penPointer?.hoveredFeature
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.hoveredFeature.wrappedValue != newHovered {
                        self.hoveredFeature.wrappedValue = newHovered
                    }
                    if self.selectedFeature.wrappedValue != metrics.selectedFeature {
                        self.lastSyncedSelection = metrics.selectedFeature
                        self.selectedFeature.wrappedValue = metrics.selectedFeature
                    }
                    if self.activeTool.wrappedValue != metrics.currentTool {
                        self.lastSyncedTool = metrics.currentTool
                        self.activeTool.wrappedValue = metrics.currentTool
                    }
                }
            }
            penPointer.attach(to: viewer)
        }

        func detachPen() {
            penPointer.onStateChanged = nil
            penPointer.detach()
        }
    }
}
