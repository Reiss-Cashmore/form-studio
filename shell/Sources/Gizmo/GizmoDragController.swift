import Foundation
import Combine
import SceneKit
import UIKit
import simd

/// Response payload from `POST /api/projects/<id>/place`.
struct GizmoPlaceResponse: Decodable, Equatable, Sendable {
    let head: Int?
    let note: String?
    let range: [Double]?
    let job: String?
}

private struct GizmoPlaceRotateBody: Encodable {
    let axis: [Double]
    let deg: Double
    let about: [Double]
}

private struct GizmoPlaceBody: Encodable {
    let part: String
    let move: [Double]?
    let rotate: GizmoPlaceRotateBody?
    let joint: Double?
    let expectHead: Int

    enum CodingKeys: String, CodingKey {
        case part
        case move
        case rotate
        case joint
        case expectHead = "expect_head"
    }
}

private struct GizmoServerErrorEnvelope: Decodable {
    let error: JSONValue?
    let detail: String?
    let message: String?
}

/// Manages 120 fps Apple Pencil drag along 3D gizmo axes, rotation rings, and literal joints,
/// committing via `POST /api/projects/<id>/place` with `expect_head` while leaving finger orbit free.
@MainActor
final class GizmoDragController: NSObject, ObservableObject, UIGestureRecognizerDelegate {
    private static let minCommitEpsilon: Double = 1e-9

    @Published private(set) var targetPartID: String?
    @Published private(set) var targetLabel: String = ""
    @Published private(set) var anchorWorldPosition: SIMD3<Float> = .zero
    @Published private(set) var joint: GizmoJointDescriptor?
    @Published var mode: GizmoMode = .translate {
        didSet {
            if mode == .joint && !canDragJoint {
                mode = .translate
            }
            if oldValue != mode {
                resetPreview()
                gizmoNode.setMode(mode, joint: joint)
            }
        }
    }

    @Published private(set) var activeHandle: GizmoHandle?
    @Published private(set) var isDragging: Bool = false
    @Published private(set) var translationDeltaMM: SIMD3<Float> = .zero
    @Published private(set) var rotationAxis: GizmoAxis = .z
    @Published private(set) var rotationDeltaDeg: Double = 0
    @Published private(set) var jointValue: Double = 0
    @Published private(set) var isCommitting: Bool = false
    @Published var errorMessage: String?
    @Published private(set) var isConflictError: Bool = false

    let gizmoNode = TransformGizmoNode()
    private(set) var pencilPanRecognizer: UIPanGestureRecognizer?

    var onCommitSuccess: ((GizmoPlaceResponse) -> Void)?
    var onDragEnded: (() -> Void)?

    private weak var viewer: DesignViewer?
    private var targetNodes: [SCNNode] = []
    private var initialTransforms: [ObjectIdentifier: simd_float4x4] = [:]

    private var dragStartPoint: CGPoint = .zero
    private var startTranslation: SIMD3<Float> = .zero
    private var startRotationDeg: Double = 0
    private var startJointValue: Double = 0
    private var activeScreenAxis: SIMD2<Float> = SIMD2<Float>(1, 0)
    private var activeMMPerPoint: Float = 0.25
    private var activeRotationCenter2D: CGPoint = .zero
    private var activeRotationStartAngle: Double = 0
    private var activeRotationSign: Double = 1.0

    var hasTarget: Bool {
        !targetNodes.isEmpty
    }

    var canDragJoint: Bool {
        joint?.canDrag ?? false
    }

    var hasPendingChange: Bool {
        switch mode {
        case .translate:
            return abs(Double(translationDeltaMM.x)) >= Self.minCommitEpsilon
                || abs(Double(translationDeltaMM.y)) >= Self.minCommitEpsilon
                || abs(Double(translationDeltaMM.z)) >= Self.minCommitEpsilon
        case .rotate:
            return abs(rotationDeltaDeg) >= Self.minCommitEpsilon
        case .joint:
            return abs(jointValue) >= Self.minCommitEpsilon
        }
    }

    var formattedDelta: String {
        switch mode {
        case .translate:
            return String(
                format: "%+.2f, %+.2f, %+.2f mm",
                translationDeltaMM.x,
                translationDeltaMM.y,
                translationDeltaMM.z
            )
        case .rotate:
            return String(format: "%+.1f° (%@)", rotationDeltaDeg, rotationAxis.label)
        case .joint:
            let unit = joint?.kind.unitSuffix ?? "°"
            return String(format: "%+.2f%@", jointValue, unit)
        }
    }

    // MARK: - Viewer Attachment

    func attach(to viewer: DesignViewer) {
        detach()
        self.viewer = viewer

        if gizmoNode.parent !== viewer.modelRootNode {
            viewer.modelRootNode.addChildNode(gizmoNode)
        }
        gizmoNode.isHidden = !hasTarget
        gizmoNode.setScale(forBoundingRadius: viewer.boundingRadius)
        gizmoNode.setMode(mode, joint: joint)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePencilPan(_:)))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        viewer.scnView.addGestureRecognizer(pan)
        pencilPanRecognizer = pan
    }

    func detach() {
        clearTarget()
        if let scnView = viewer?.scnView, let pencilPanRecognizer {
            scnView.removeGestureRecognizer(pencilPanRecognizer)
        }
        pencilPanRecognizer = nil
        gizmoNode.removeFromParentNode()
        viewer = nil
    }

    /// Returns true if a gizmo handle sits under `point` in `viewer.scnView` coordinates.
    func canBeginDrag(at point: CGPoint) -> Bool {
        hitTestGizmo(at: point) != nil
    }

    // MARK: - Target & Preview Lifecycle

    func setTarget(
        partID: String?,
        label: String,
        nodes: [SCNNode],
        anchor: SIMD3<Float>,
        joint: GizmoJointDescriptor? = nil
    ) {
        resetPreview()
        targetPartID = partID
        targetLabel = label
        targetNodes = nodes
        anchorWorldPosition = anchor
        self.joint = joint

        if let viewer, gizmoNode.parent !== viewer.modelRootNode {
            viewer.modelRootNode.addChildNode(gizmoNode)
        }

        initialTransforms.removeAll(keepingCapacity: true)
        for node in nodes {
            initialTransforms[ObjectIdentifier(node)] = node.simdTransform
        }

        if mode == .joint && !(joint?.canDrag ?? false) {
            mode = .translate
        }

        let effectiveAnchor: SIMD3<Float>
        if mode == .joint, let joint {
            effectiveAnchor = joint.origin
        } else {
            effectiveAnchor = anchor
        }
        gizmoNode.simdPosition = effectiveAnchor
        gizmoNode.isHidden = nodes.isEmpty
        if let viewer {
            gizmoNode.setScale(forBoundingRadius: viewer.boundingRadius)
        }
        gizmoNode.setMode(mode, joint: joint)
    }

    func clearTarget() {
        resetPreview()
        targetPartID = nil
        targetLabel = ""
        targetNodes = []
        initialTransforms.removeAll()
        joint = nil
        gizmoNode.isHidden = true
    }

    func resetPreview() {
        for node in targetNodes {
            if let initial = initialTransforms[ObjectIdentifier(node)] {
                node.simdTransform = initial
            }
        }
        translationDeltaMM = .zero
        rotationDeltaDeg = 0
        jointValue = 0
        activeHandle = nil
        isDragging = false
        errorMessage = nil
        isConflictError = false
        gizmoNode.setActiveHandle(nil)

        let effectiveAnchor: SIMD3<Float>
        if mode == .joint, let joint {
            effectiveAnchor = joint.origin
        } else {
            effectiveAnchor = anchorWorldPosition
        }
        gizmoNode.simdPosition = effectiveAnchor
    }

    // MARK: - UIGestureRecognizerDelegate

    nonisolated func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        MainActor.assumeIsolated {
            guard gestureRecognizer === pencilPanRecognizer, let viewer else {
                return true
            }
            let point = gestureRecognizer.location(in: viewer.scnView)
            return hitTestGizmo(at: point) != nil
        }
    }

    nonisolated func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Allow finger orbit pan (.direct) to run simultaneously while Pencil drags a gizmo handle.
        MainActor.assumeIsolated {
            if let pan = otherGestureRecognizer as? UIPanGestureRecognizer,
               pan !== pencilPanRecognizer {
                let pencilRaw = NSNumber(value: UITouch.TouchType.pencil.rawValue)
                return !pan.allowedTouchTypes.contains(pencilRaw)
            }
            return false
        }
    }

    // MARK: - Pencil Drag Handling

    @objc private func handlePencilPan(_ recognizer: UIPanGestureRecognizer) {
        guard let viewer else { return }
        let location = recognizer.location(in: viewer.scnView)

        switch recognizer.state {
        case .began:
            guard let handle = hitTestGizmo(at: location) else { return }
            beginDrag(handle: handle, at: location, in: viewer)
        case .changed:
            guard isDragging, let activeHandle else { return }
            updateDrag(handle: activeHandle, at: location)
        case .ended:
            let wasDragging = isDragging
            endDrag()
            if wasDragging, hasPendingChange {
                onDragEnded?()
            }
        case .cancelled, .failed:
            endDrag()
            resetPreview()
        default:
            break
        }
    }

    private func hitTestGizmo(at point: CGPoint) -> GizmoHandle? {
        guard hasTarget, !gizmoNode.isHidden, let viewer else { return nil }
        let options: [SCNHitTestOption: Any] = [
            .rootNode: gizmoNode,
            .searchMode: SCNHitTestSearchMode.all.rawValue,
            .ignoreHiddenNodes: true
        ]
        let hits = viewer.scnView.hitTest(point, options: options)
        for hit in hits {
            if let handle = TransformGizmoNode.resolveHandle(from: hit.node) {
                if handle == .joint && !canDragJoint {
                    continue
                }
                return handle
            }
        }
        return nil
    }

    private func beginDrag(handle: GizmoHandle, at point: CGPoint, in viewer: DesignViewer) {
        activeHandle = handle
        isDragging = true
        dragStartPoint = point
        errorMessage = nil
        isConflictError = false
        gizmoNode.setActiveHandle(handle)

        switch handle {
        case .translate(let axis):
            startTranslation = translationDeltaMM
            configureLinearProjection(
                axis: axis.unitVector,
                anchor: anchorWorldPosition + translationDeltaMM,
                in: viewer
            )
        case .rotate(let axis):
            if rotationAxis != axis {
                rotationAxis = axis
                rotationDeltaDeg = 0
                applyPreviewTransform()
            }
            startRotationDeg = rotationDeltaDeg
            configureAngularProjection(
                axis: axis.unitVector,
                pivot: anchorWorldPosition,
                startPoint: point,
                in: viewer
            )
        case .joint:
            guard let joint, joint.canDrag else {
                endDrag()
                return
            }
            startJointValue = jointValue
            if joint.kind.isAngular {
                configureAngularProjection(
                    axis: joint.axis,
                    pivot: joint.origin,
                    startPoint: point,
                    in: viewer
                )
            } else {
                configureLinearProjection(
                    axis: joint.axis,
                    anchor: joint.origin,
                    in: viewer
                )
            }
        }
    }

    private func updateDrag(handle: GizmoHandle, at point: CGPoint) {
        switch handle {
        case .translate(let axis):
            let drag = SIMD2<Float>(Float(point.x - dragStartPoint.x), Float(point.y - dragStartPoint.y))
            let projectedPt = simd_dot(drag, activeScreenAxis)
            let deltaMM = projectedPt * activeMMPerPoint
            translationDeltaMM = startTranslation + axis.unitVector * deltaMM
            gizmoNode.simdPosition = anchorWorldPosition + translationDeltaMM
            applyPreviewTransform()

        case .rotate:
            let angle = atan2(
                Double(point.y - activeRotationCenter2D.y),
                Double(point.x - activeRotationCenter2D.x)
            )
            let deltaRad = normalizedAngleDelta(angle - activeRotationStartAngle)
            rotationDeltaDeg = startRotationDeg + (deltaRad * 180.0 / Double.pi) * activeRotationSign
            applyPreviewTransform()

        case .joint:
            guard let joint, joint.canDrag else { return }
            let rawValue: Double
            if joint.kind.isAngular {
                let angle = atan2(
                    Double(point.y - activeRotationCenter2D.y),
                    Double(point.x - activeRotationCenter2D.x)
                )
                let deltaRad = normalizedAngleDelta(angle - activeRotationStartAngle)
                rawValue = startJointValue + (deltaRad * 180.0 / Double.pi) * activeRotationSign
            } else {
                let drag = SIMD2<Float>(Float(point.x - dragStartPoint.x), Float(point.y - dragStartPoint.y))
                let projectedPt = simd_dot(drag, activeScreenAxis)
                rawValue = startJointValue + Double(projectedPt * activeMMPerPoint)
            }
            jointValue = joint.clamped(rawValue)
            applyPreviewTransform()
        }
    }

    private func endDrag() {
        isDragging = false
        activeHandle = nil
        gizmoNode.setActiveHandle(nil)
    }

    private func configureLinearProjection(
        axis: SIMD3<Float>,
        anchor: SIMD3<Float>,
        in viewer: DesignViewer
    ) {
        let unit = simd_normalize(axis)
        let refStep = max(1.0, viewer.boundingRadius * 0.25)
        let p0 = viewer.scnView.projectPoint(SCNVector3(anchor.x, anchor.y, anchor.z))
        let p1World = anchor + unit * refStep
        let p1 = viewer.scnView.projectPoint(SCNVector3(p1World.x, p1World.y, p1World.z))

        let screenVec = SIMD2<Float>(p1.x - p0.x, p1.y - p0.y)
        let screenLen = simd_length(screenVec)
        if screenLen > 1.0 {
            activeScreenAxis = screenVec / screenLen
            activeMMPerPoint = refStep / screenLen
        } else {
            activeScreenAxis = SIMD2<Float>(1, 0)
            activeMMPerPoint = max(0.05, viewer.boundingRadius * 0.01)
        }
    }

    private func configureAngularProjection(
        axis: SIMD3<Float>,
        pivot: SIMD3<Float>,
        startPoint: CGPoint,
        in viewer: DesignViewer
    ) {
        let projected = viewer.scnView.projectPoint(SCNVector3(pivot.x, pivot.y, pivot.z))
        let center2D = CGPoint(x: CGFloat(projected.x), y: CGFloat(projected.y))
        activeRotationCenter2D = center2D
        activeRotationStartAngle = atan2(
            Double(startPoint.y - center2D.y),
            Double(startPoint.x - center2D.x)
        )

        let camPos = viewer.cameraNode.simdWorldPosition
        let viewToPivot = simd_normalize(pivot - camPos)
        // Screen Y points downward, so right-hand rotation sign follows viewToPivot vs axis.
        activeRotationSign = simd_dot(viewToPivot, simd_normalize(axis)) >= 0 ? 1.0 : -1.0
    }

    private func normalizedAngleDelta(_ raw: Double) -> Double {
        var delta = raw
        while delta > Double.pi { delta -= 2.0 * Double.pi }
        while delta < -Double.pi { delta += 2.0 * Double.pi }
        return delta
    }

    private func applyPreviewTransform() {
        let deltaMatrix: simd_float4x4
        switch mode {
        case .translate:
            deltaMatrix = makeTranslationMatrix(translationDeltaMM)
        case .rotate:
            let rad = Float(rotationDeltaDeg * Double.pi / 180.0)
            deltaMatrix = makeRotationMatrix(axis: rotationAxis.unitVector, angleRad: rad, about: anchorWorldPosition)
        case .joint:
            guard let joint else {
                deltaMatrix = matrix_identity_float4x4
                break
            }
            if joint.kind.isAngular {
                let rad = Float(jointValue * Double.pi / 180.0)
                deltaMatrix = makeRotationMatrix(axis: joint.axis, angleRad: rad, about: joint.origin)
            } else {
                deltaMatrix = makeTranslationMatrix(joint.axis * Float(jointValue))
            }
        }

        for node in targetNodes {
            guard let initial = initialTransforms[ObjectIdentifier(node)] else { continue }
            node.simdTransform = simd_mul(deltaMatrix, initial)
        }
    }

    private func makeTranslationMatrix(_ t: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4<Float>(t.x, t.y, t.z, 1)
        return m
    }

    private func makeRotationMatrix(
        axis: SIMD3<Float>,
        angleRad: Float,
        about pivot: SIMD3<Float>
    ) -> simd_float4x4 {
        let q = simd_quatf(angle: angleRad, axis: simd_normalize(axis))
        let rot = simd_float4x4(q)
        let toOrigin = makeTranslationMatrix(-pivot)
        let fromOrigin = makeTranslationMatrix(pivot)
        return simd_mul(fromOrigin, simd_mul(rot, toOrigin))
    }

    // MARK: - Commit to POST /api/projects/<id>/place

    @discardableResult
    func commit(engine: Engine, projectID: String, expectHead: Int?) async -> Bool {
        guard hasPendingChange else {
            return true
        }
        guard !isCommitting, !isDragging else {
            return false
        }
        guard let expectHead else {
            isConflictError = false
            errorMessage = "Current revision is unknown; reload the project."
            return false
        }

        isCommitting = true
        errorMessage = nil
        isConflictError = false
        defer { isCommitting = false }

        let part = targetPartID ?? ""
        let payload: GizmoPlaceBody
        switch mode {
        case .translate:
            payload = GizmoPlaceBody(
                part: part,
                move: [
                    Double(translationDeltaMM.x),
                    Double(translationDeltaMM.y),
                    Double(translationDeltaMM.z)
                ],
                rotate: nil,
                joint: nil,
                expectHead: expectHead
            )
        case .rotate:
            let ax = rotationAxis.unitVector
            payload = GizmoPlaceBody(
                part: part,
                move: nil,
                rotate: GizmoPlaceRotateBody(
                    axis: [Double(ax.x), Double(ax.y), Double(ax.z)],
                    deg: rotationDeltaDeg,
                    about: [
                        Double(anchorWorldPosition.x),
                        Double(anchorWorldPosition.y),
                        Double(anchorWorldPosition.z)
                    ]
                ),
                joint: nil,
                expectHead: expectHead
            )
        case .joint:
            payload = GizmoPlaceBody(
                part: part,
                move: nil,
                rotate: nil,
                joint: jointValue,
                expectHead: expectHead
            )
        }

        do {
            let bodyData = try JSONEncoder().encode(payload)
            let response = try await engine.rawRequest(
                "/api/projects/\(projectID)/place",
                method: "POST",
                body: bodyData,
                headers: ["Content-Type": "application/json"]
            )
            let status = response.response.statusCode
            guard (200..<300).contains(status) else {
                isConflictError = (status == 409)
                errorMessage = Self.extractErrorMessage(statusCode: status, data: response.data)
                ProbeLog.shared.log("gizmo", "POST /place failed (\(status)): \(errorMessage ?? "")")
                return false
            }

            let decoded = try JSONDecoder().decode(GizmoPlaceResponse.self, from: response.data)
            let committedAnchor = committedAnchorPosition()
            for node in targetNodes {
                initialTransforms[ObjectIdentifier(node)] = node.simdTransform
            }
            anchorWorldPosition = committedAnchor
            translationDeltaMM = .zero
            rotationDeltaDeg = 0
            jointValue = 0
            gizmoNode.simdPosition = (mode == .joint ? (joint?.origin ?? committedAnchor) : committedAnchor)
            ProbeLog.shared.log("gizmo", "POST /place committed head=\(decoded.head ?? -1)")
            onCommitSuccess?(decoded)
            return true
        } catch {
            errorMessage = error.localizedDescription
            ProbeLog.shared.log("gizmo", "POST /place error: \(error.localizedDescription)")
            return false
        }
    }

    private func committedAnchorPosition() -> SIMD3<Float> {
        switch mode {
        case .translate:
            return anchorWorldPosition + translationDeltaMM
        case .rotate:
            return anchorWorldPosition
        case .joint:
            guard let joint else { return anchorWorldPosition }
            let dm: simd_float4x4
            if joint.kind.isAngular {
                let rad = Float(jointValue * Double.pi / 180.0)
                dm = makeRotationMatrix(axis: joint.axis, angleRad: rad, about: joint.origin)
            } else {
                dm = makeTranslationMatrix(joint.axis * Float(jointValue))
            }
            let p = simd_mul(dm, SIMD4<Float>(anchorWorldPosition, 1))
            return SIMD3<Float>(p.x, p.y, p.z)
        }
    }

    private static func extractErrorMessage(statusCode: Int, data: Data) -> String {
        if let envelope = try? JSONDecoder().decode(GizmoServerErrorEnvelope.self, from: data) {
            if let err = envelope.error {
                switch err {
                case .string(let s) where !s.isEmpty:
                    return s
                case .object(let dict):
                    if case .string(let msg)? = dict["message"], !msg.isEmpty {
                        if case .string(let hint)? = dict["hint"], !hint.isEmpty {
                            return "\(msg) \(hint)"
                        }
                        return msg
                    }
                default:
                    break
                }
            }
            if let detail = envelope.detail, !detail.isEmpty {
                return detail
            }
            if let msg = envelope.message, !msg.isEmpty {
                return msg
            }
        }
        let preview = String(data: data.prefix(240), encoding: .utf8) ?? ""
        return preview.isEmpty ? "Place failed (HTTP \(statusCode))" : "HTTP \(statusCode): \(preview)"
    }
}
