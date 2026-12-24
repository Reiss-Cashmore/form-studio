import Foundation
import SceneKit
import UIKit
import simd

/// Coordinate axis for 3D translation and rotation gizmo handles.
enum GizmoAxis: String, CaseIterable, Identifiable, Sendable {
    case x
    case y
    case z

    var id: String { rawValue }

    var label: String {
        rawValue.uppercased()
    }

    var unitVector: SIMD3<Float> {
        switch self {
        case .x:
            return SIMD3<Float>(1, 0, 0)
        case .y:
            return SIMD3<Float>(0, 1, 0)
        case .z:
            return SIMD3<Float>(0, 0, 1)
        }
    }

    var uiColor: UIColor {
        switch self {
        case .x:
            return .systemRed
        case .y:
            return .systemGreen
        case .z:
            return .systemBlue
        }
    }
}

/// Active manipulation mode for the 3D transform gizmo.
enum GizmoMode: String, CaseIterable, Identifiable, Sendable {
    case translate
    case rotate
    case joint

    var id: String { rawValue }

    var label: String {
        switch self {
        case .translate:
            return "Move"
        case .rotate:
            return "Rotate"
        case .joint:
            return "Joint"
        }
    }

    var systemImage: String {
        switch self {
        case .translate:
            return "arrow.up.and.down.and.arrow.left.and.right"
        case .rotate:
            return "rotate.3d"
        case .joint:
            return "arrow.triangle.2.circlepath"
        }
    }
}

/// Joint kind reported by `view.assembly.joints[]`.
enum GizmoJointKind: String, Codable, Equatable, Sendable {
    case hinge
    case slide
    case cylindrical
    case ball
    case other

    init(rawKind: String) {
        switch rawKind.lowercased() {
        case "hinge":
            self = .hinge
        case "slide", "slider":
            self = .slide
        case "cylindrical":
            self = .cylindrical
        case "ball":
            self = .ball
        default:
            self = .other
        }
    }

    var isDraggable: Bool {
        switch self {
        case .hinge, .slide, .cylindrical:
            return true
        case .ball, .other:
            return false
        }
    }

    var isAngular: Bool {
        switch self {
        case .hinge, .cylindrical:
            return true
        case .slide, .ball, .other:
            return false
        }
    }

    var unitSuffix: String {
        isAngular ? "°" : " mm"
    }

    var displayName: String {
        switch self {
        case .hinge:
            return "Hinge"
        case .slide:
            return "Slide"
        case .cylindrical:
            return "Cylindrical"
        case .ball:
            return "Ball"
        case .other:
            return "Joint"
        }
    }
}

/// Descriptor for a single assembly joint attached to the target part.
struct GizmoJointDescriptor: Equatable, Sendable {
    let id: String
    let kind: GizmoJointKind
    let axis: SIMD3<Float>
    let origin: SIMD3<Float>
    let rangeMin: Double?
    let rangeMax: Double?
    let isLiteral: Bool

    init(
        id: String,
        kind: GizmoJointKind,
        axis: SIMD3<Float>,
        origin: SIMD3<Float>,
        rangeMin: Double?,
        rangeMax: Double?,
        isLiteral: Bool = true
    ) {
        self.id = id
        self.kind = kind
        let len = simd_length(axis)
        self.axis = len > 1e-6 ? axis / len : SIMD3<Float>(0, 0, 1)
        self.origin = origin
        self.rangeMin = rangeMin
        self.rangeMax = rangeMax
        self.isLiteral = isLiteral
    }

    /// Only literal `hinge`, `slide`/`slider`, and `cylindrical` joints are draggable on stage.
    var canDrag: Bool {
        kind.isDraggable && isLiteral
    }

    func clamped(_ value: Double) -> Double {
        var result = value
        if let rangeMin {
            result = max(rangeMin, result)
        }
        if let rangeMax {
            result = min(rangeMax, result)
        }
        return result
    }
}

/// Hit-testable gizmo handle identifier mapped to SceneKit node names.
enum GizmoHandle: Equatable, Sendable {
    case translate(GizmoAxis)
    case rotate(GizmoAxis)
    case joint

    var nodeName: String {
        switch self {
        case .translate(let axis):
            return "gizmo.axis.\(axis.rawValue)"
        case .rotate(let axis):
            return "gizmo.rot.\(axis.rawValue)"
        case .joint:
            return "gizmo.joint"
        }
    }

    init?(nodeName: String) {
        switch nodeName {
        case "gizmo.axis.x":
            self = .translate(.x)
        case "gizmo.axis.y":
            self = .translate(.y)
        case "gizmo.axis.z":
            self = .translate(.z)
        case "gizmo.rot.x":
            self = .rotate(.x)
        case "gizmo.rot.y":
            self = .rotate(.y)
        case "gizmo.rot.z":
            self = .rotate(.z)
        case "gizmo.joint":
            self = .joint
        default:
            return nil
        }
    }
}

/// Lightweight SceneKit 3D transform gizmo overlay rendering X/Y/Z translation arrows,
/// orthogonal rotation rings, and an optional joint axis indicator.
final class TransformGizmoNode: SCNNode {
    private static let baseAxisLength: CGFloat = 18.0
    private static let baseRingRadius: CGFloat = 15.0
    private static let gizmoRenderingOrder: Int = 100
    private static let hitProxyNodeName: String = "gizmo.hitProxy"

    private var translateNodes: [GizmoAxis: SCNNode] = [:]
    private var rotateNodes: [GizmoAxis: SCNNode] = [:]
    private var jointNode: SCNNode?
    private var jointArrowNode: SCNNode?
    private var jointRingNode: SCNNode?

    private var activeHandle: GizmoHandle?
    private var currentMode: GizmoMode = .translate
    private var currentJoint: GizmoJointDescriptor?

    override init() {
        super.init()
        name = "gizmo.root"
        buildHandles()
        setMode(.translate, joint: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Resolves a hit-tested `SCNNode` (or any ancestor) to a `GizmoHandle`.
    static func resolveHandle(from hitNode: SCNNode) -> GizmoHandle? {
        var current: SCNNode? = hitNode
        while let candidate = current {
            if let name = candidate.name, let handle = GizmoHandle(nodeName: name) {
                return handle
            }
            current = candidate.parent
        }
        return nil
    }

    /// Updates visible handle groups for the active mode and optional joint descriptor.
    func setMode(_ mode: GizmoMode, joint: GizmoJointDescriptor?) {
        currentMode = mode
        currentJoint = joint

        let showTranslate = (mode == .translate)
        let showRotate = (mode == .rotate)
        let showJoint = (mode == .joint && joint?.canDrag == true)

        for axis in GizmoAxis.allCases {
            translateNodes[axis]?.isHidden = !showTranslate
            rotateNodes[axis]?.isHidden = !showRotate
        }

        if let jointNode {
            jointNode.isHidden = !showJoint
            if showJoint, let joint {
                orientJointNode(jointNode, axis: joint.axis, isAngular: joint.kind.isAngular)
            }
        }
        refreshHighlights()
    }

    /// Highlights the active handle while dragging (or clears highlight when `nil`).
    func setActiveHandle(_ handle: GizmoHandle?) {
        guard activeHandle != handle else { return }
        activeHandle = handle
        refreshHighlights()
    }

    /// Scales the gizmo relative to the target design's bounding radius so handles stay legible.
    func setScale(forBoundingRadius radius: Float) {
        let clamped = max(8.0, radius)
        let factor = clamped / 28.0
        simdScale = SIMD3<Float>(repeating: factor)
    }

    // MARK: - Geometry Construction

    private func buildHandles() {
        for axis in GizmoAxis.allCases {
            let arrow = makeAxisArrowNode(axis: axis)
            addChildNode(arrow)
            translateNodes[axis] = arrow

            let ring = makeRotationRingNode(axis: axis)
            addChildNode(ring)
            rotateNodes[axis] = ring
        }

        let jNode = makeJointIndicatorNode()
        jNode.isHidden = true
        addChildNode(jNode)
        jointNode = jNode
    }

    private func makeAxisArrowNode(axis: GizmoAxis) -> SCNNode {
        let container = SCNNode()
        container.name = GizmoHandle.translate(axis).nodeName

        let shaftLength = Self.baseAxisLength
        let shaft = SCNCylinder(radius: 0.45, height: shaftLength)
        shaft.materials = [makeGizmoMaterial(color: axis.uiColor)]

        let shaftNode = SCNNode(geometry: shaft)
        shaftNode.position = SCNVector3(0, Float(shaftLength * 0.5), 0)
        shaftNode.renderingOrder = Self.gizmoRenderingOrder
        container.addChildNode(shaftNode)

        let tipHeight: CGFloat = 3.6
        let cone = SCNCone(topRadius: 0.0, bottomRadius: 1.35, height: tipHeight)
        cone.materials = [makeGizmoMaterial(color: axis.uiColor)]

        let tipNode = SCNNode(geometry: cone)
        tipNode.position = SCNVector3(0, Float(shaftLength + tipHeight * 0.5), 0)
        tipNode.renderingOrder = Self.gizmoRenderingOrder
        container.addChildNode(tipNode)

        // Invisible wider hit proxy so Apple Pencil picks arrows reliably at 120 fps.
        let hitCylinder = SCNCylinder(radius: 2.2, height: shaftLength + tipHeight)
        let hitMaterial = SCNMaterial()
        hitMaterial.diffuse.contents = UIColor.clear
        hitMaterial.transparency = 0.001
        hitMaterial.readsFromDepthBuffer = false
        hitMaterial.writesToDepthBuffer = false
        hitCylinder.materials = [hitMaterial]

        let hitNode = SCNNode(geometry: hitCylinder)
        hitNode.name = Self.hitProxyNodeName
        hitNode.position = SCNVector3(0, Float((shaftLength + tipHeight) * 0.5), 0)
        hitNode.renderingOrder = Self.gizmoRenderingOrder
        container.addChildNode(hitNode)

        switch axis {
        case .x:
            container.eulerAngles = SCNVector3(0, 0, -Float.pi * 0.5)
        case .y:
            break
        case .z:
            container.eulerAngles = SCNVector3(Float.pi * 0.5, 0, 0)
        }
        return container
    }

    private func makeRotationRingNode(axis: GizmoAxis) -> SCNNode {
        let container = SCNNode()
        container.name = GizmoHandle.rotate(axis).nodeName

        let torus = SCNTorus(ringRadius: Self.baseRingRadius, pipeRadius: 0.48)
        torus.ringSegmentCount = 64
        torus.pipeSegmentCount = 16
        torus.materials = [makeGizmoMaterial(color: axis.uiColor)]

        let ringNode = SCNNode(geometry: torus)
        ringNode.renderingOrder = Self.gizmoRenderingOrder
        container.addChildNode(ringNode)

        let hitTorus = SCNTorus(ringRadius: Self.baseRingRadius, pipeRadius: 2.0)
        hitTorus.ringSegmentCount = 36
        let hitMaterial = SCNMaterial()
        hitMaterial.diffuse.contents = UIColor.clear
        hitMaterial.transparency = 0.001
        hitMaterial.readsFromDepthBuffer = false
        hitMaterial.writesToDepthBuffer = false
        hitTorus.materials = [hitMaterial]

        let hitNode = SCNNode(geometry: hitTorus)
        hitNode.name = Self.hitProxyNodeName
        hitNode.renderingOrder = Self.gizmoRenderingOrder
        container.addChildNode(hitNode)

        switch axis {
        case .x:
            container.eulerAngles = SCNVector3(0, 0, Float.pi * 0.5)
        case .y:
            break
        case .z:
            container.eulerAngles = SCNVector3(Float.pi * 0.5, 0, 0)
        }
        return container
    }

    private func makeJointIndicatorNode() -> SCNNode {
        let container = SCNNode()
        container.name = GizmoHandle.joint.nodeName

        let arrowGroup = SCNNode()
        let shaftLength = Self.baseAxisLength * 1.15
        let shaft = SCNCylinder(radius: 0.5, height: shaftLength)
        shaft.materials = [makeGizmoMaterial(color: .systemOrange)]
        let shaftNode = SCNNode(geometry: shaft)
        shaftNode.position = SCNVector3(0, Float(shaftLength * 0.5), 0)
        shaftNode.renderingOrder = Self.gizmoRenderingOrder
        arrowGroup.addChildNode(shaftNode)

        let cone = SCNCone(topRadius: 0.0, bottomRadius: 1.5, height: 3.8)
        cone.materials = [makeGizmoMaterial(color: .systemOrange)]
        let tipNode = SCNNode(geometry: cone)
        tipNode.position = SCNVector3(0, Float(shaftLength + 1.9), 0)
        tipNode.renderingOrder = Self.gizmoRenderingOrder
        arrowGroup.addChildNode(tipNode)

        let hitCylinder = SCNCylinder(radius: 2.4, height: shaftLength + 3.8)
        let hitMat = SCNMaterial()
        hitMat.diffuse.contents = UIColor.clear
        hitMat.transparency = 0.001
        hitMat.readsFromDepthBuffer = false
        hitMat.writesToDepthBuffer = false
        hitCylinder.materials = [hitMat]
        let hitArrow = SCNNode(geometry: hitCylinder)
        hitArrow.name = Self.hitProxyNodeName
        hitArrow.position = SCNVector3(0, Float((shaftLength + 3.8) * 0.5), 0)
        hitArrow.renderingOrder = Self.gizmoRenderingOrder
        arrowGroup.addChildNode(hitArrow)

        container.addChildNode(arrowGroup)
        jointArrowNode = arrowGroup

        let ringGroup = SCNNode()
        let torus = SCNTorus(ringRadius: Self.baseRingRadius * 1.05, pipeRadius: 0.55)
        torus.ringSegmentCount = 64
        torus.materials = [makeGizmoMaterial(color: .systemOrange)]
        let ringNode = SCNNode(geometry: torus)
        ringNode.renderingOrder = Self.gizmoRenderingOrder
        ringGroup.addChildNode(ringNode)

        let hitTorus = SCNTorus(ringRadius: Self.baseRingRadius * 1.05, pipeRadius: 2.2)
        hitTorus.ringSegmentCount = 36
        hitTorus.materials = [hitMat]
        let hitRing = SCNNode(geometry: hitTorus)
        hitRing.name = Self.hitProxyNodeName
        hitRing.renderingOrder = Self.gizmoRenderingOrder
        ringGroup.addChildNode(hitRing)

        container.addChildNode(ringGroup)
        jointRingNode = ringGroup

        return container
    }

    private func orientJointNode(_ node: SCNNode, axis: SIMD3<Float>, isAngular: Bool) {
        let target = simd_normalize(axis)
        let up = SIMD3<Float>(0, 1, 0)
        let dot = simd_dot(up, target)
        if dot > 0.9999 {
            node.simdOrientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
        } else if dot < -0.9999 {
            node.simdOrientation = simd_quatf(angle: Float.pi, axis: SIMD3<Float>(1, 0, 0))
        } else {
            let rotAxis = simd_normalize(simd_cross(up, target))
            let angle = acos(max(-1, min(1, dot)))
            node.simdOrientation = simd_quatf(angle: angle, axis: rotAxis)
        }
        jointArrowNode?.isHidden = isAngular
        jointRingNode?.isHidden = !isAngular
    }

    private func makeGizmoMaterial(color: UIColor) -> SCNMaterial {
        let material = SCNMaterial()
        material.diffuse.contents = color
        material.emission.contents = color.withAlphaComponent(0.25)
        material.lightingModel = .constant
        material.readsFromDepthBuffer = false
        material.writesToDepthBuffer = false
        return material
    }

    private func refreshHighlights() {
        for axis in GizmoAxis.allCases {
            let tHighlighted = activeHandle == .translate(axis)
            if let tNode = translateNodes[axis] {
                applyHighlight(tHighlighted, baseColor: axis.uiColor, to: tNode)
            }
            let rHighlighted = activeHandle == .rotate(axis)
            if let rNode = rotateNodes[axis] {
                applyHighlight(rHighlighted, baseColor: axis.uiColor, to: rNode)
            }
        }
        if let jointNode {
            applyHighlight(activeHandle == .joint, baseColor: .systemOrange, to: jointNode)
        }
    }

    private func applyHighlight(_ highlighted: Bool, baseColor: UIColor, to container: SCNNode) {
        let displayColor: UIColor = highlighted ? .systemYellow : baseColor
        let emissionColor: UIColor = highlighted ? UIColor.white.withAlphaComponent(0.55) : baseColor.withAlphaComponent(0.25)
        for child in container.childNodes {
            for sub in [child] + child.childNodes {
                if sub.name == Self.hitProxyNodeName {
                    continue
                }
                guard let mat = sub.geometry?.firstMaterial else {
                    continue
                }
                mat.diffuse.contents = displayColor
                mat.emission.contents = emissionColor
            }
        }
    }
}
