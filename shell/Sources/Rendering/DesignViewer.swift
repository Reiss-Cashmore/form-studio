import Foundation
import SceneKit
import UIKit
import simd

/// Decoded per-feature mesh from `/api/projects/<id>/view` (and `/view?pick=1`).
struct DecodedFeatureMesh: Sendable {
    let feature: String
    let part: String?
    let positions: [SIMD3<Float>]
    let normals: [SIMD3<Float>]
    let indices: [UInt32]
    let vertexCount: Int
    let triangleCount: Int
    let faceIDs: [UInt32]?

    init(
        feature: String,
        part: String?,
        positions: [SIMD3<Float>],
        normals: [SIMD3<Float>],
        indices: [UInt32],
        vertexCount: Int,
        triangleCount: Int,
        faceIDs: [UInt32]? = nil
    ) {
        self.feature = feature
        self.part = part
        self.positions = positions
        self.normals = normals
        self.indices = indices
        self.vertexCount = vertexCount
        self.triangleCount = triangleCount
        self.faceIDs = faceIDs
    }
}

/// Assembled-frame transform (`t`, `q`, `m`) from `view.assembly.parts[].placement`.
struct DesignAssemblyPlacement: Codable, Equatable, Sendable {
    let t: [Double]
    let q: [Double]
    let m: [[Double]]

    init(t: [Double] = [0, 0, 0], q: [Double] = [1, 0, 0, 0], m: [[Double]] = []) {
        self.t = t
        self.q = q
        self.m = m
    }

    var simdMatrix: simd_float4x4 {
        if m.count >= 3, m[0].count >= 4, m[1].count >= 4, m[2].count >= 4 {
            var mat = matrix_identity_float4x4
            mat.columns.0 = SIMD4<Float>(Float(m[0][0]), Float(m[1][0]), Float(m[2][0]), 0)
            mat.columns.1 = SIMD4<Float>(Float(m[0][1]), Float(m[1][1]), Float(m[2][1]), 0)
            mat.columns.2 = SIMD4<Float>(Float(m[0][2]), Float(m[1][2]), Float(m[2][2]), 0)
            mat.columns.3 = SIMD4<Float>(Float(m[0][3]), Float(m[1][3]), Float(m[2][3]), 1)
            return mat
        }
        var mat = matrix_identity_float4x4
        if q.count == 4 {
            let quat = simd_quatf(ix: Float(q[1]), iy: Float(q[2]), iz: Float(q[3]), r: Float(q[0]))
            mat = simd_float4x4(quat)
        }
        if t.count == 3 {
            mat.columns.3 = SIMD4<Float>(Float(t[0]), Float(t[1]), Float(t[2]), 1)
        }
        return mat
    }

    func transformPoint(_ v: PencilVec3) -> PencilVec3 {
        let p = simd_mul(simdMatrix, SIMD4<Float>(v.simd, 1))
        return PencilVec3(SIMD3<Float>(p.x, p.y, p.z))
    }

    func transformNormal(_ n: PencilVec3) -> PencilVec3 {
        let mat = simdMatrix
        let r = simd_float3x3(
            SIMD3<Float>(mat.columns.0.x, mat.columns.0.y, mat.columns.0.z),
            SIMD3<Float>(mat.columns.1.x, mat.columns.1.y, mat.columns.1.z),
            SIMD3<Float>(mat.columns.2.x, mat.columns.2.y, mat.columns.2.z)
        )
        return PencilVec3(simd_mul(r, n.simd)).normalized
    }
}

/// One part record from `view.assembly.parts[]`.
struct DesignAssemblyPart: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String?
    let placement: DesignAssemblyPlacement?
    let bbox: [[Double]]?
    let printBbox: [[Double]]?
    let parent: String?
    let joint: String?
    let attach: String?

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case placement
        case bbox
        case printBbox = "print_bbox"
        case parent
        case joint
        case attach
    }

    var centerPoint: SIMD3<Float>? {
        if let bbox, bbox.count == 2, bbox[0].count == 3, bbox[1].count == 3 {
            return SIMD3<Float>(
                Float((bbox[0][0] + bbox[1][0]) * 0.5),
                Float((bbox[0][1] + bbox[1][1]) * 0.5),
                Float((bbox[0][2] + bbox[1][2]) * 0.5)
            )
        }
        if let t = placement?.t, t.count == 3 {
            return SIMD3<Float>(Float(t[0]), Float(t[1]), Float(t[2]))
        }
        return nil
    }
}

/// One joint record from `view.assembly.joints[]`.
struct DesignAssemblyJoint: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String?
    let part: String
    let kind: String
    let axis: [Double]
    let origin: [Double]
    let range: [Double]
    let range2: [Double]?
    let parent: String?
    let step: Double?
    let moves: [String]?

    func toGizmoDescriptor() -> GizmoJointDescriptor {
        let ax: SIMD3<Float> = axis.count == 3
            ? SIMD3<Float>(Float(axis[0]), Float(axis[1]), Float(axis[2]))
            : SIMD3<Float>(0, 0, 1)
        let orig: SIMD3<Float> = origin.count == 3
            ? SIMD3<Float>(Float(origin[0]), Float(origin[1]), Float(origin[2]))
            : .zero
        return GizmoJointDescriptor(
            id: id,
            kind: GizmoJointKind(rawKind: kind),
            axis: ax,
            origin: orig,
            rangeMin: range.first,
            rangeMax: range.count > 1 ? range[1] : nil,
            isLiteral: true
        )
    }
}

/// Top-level `assembly` object from `/view` or `/view?pick=1`.
struct DesignAssemblyPayload: Codable, Equatable, Sendable {
    let error: String?
    let derived: Bool?
    let anchor: String?
    let parts: [DesignAssemblyPart]
    let joints: [DesignAssemblyJoint]
    let bbox: [[Double]]?

    enum CodingKeys: String, CodingKey {
        case error
        case derived
        case anchor
        case parts
        case joints
        case bbox
    }

    init(
        error: String? = nil,
        derived: Bool? = nil,
        anchor: String? = nil,
        parts: [DesignAssemblyPart] = [],
        joints: [DesignAssemblyJoint] = [],
        bbox: [[Double]]? = nil
    ) {
        self.error = error
        self.derived = derived
        self.anchor = anchor
        self.parts = parts
        self.joints = joints
        self.bbox = bbox
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        derived = try c.decodeIfPresent(Bool.self, forKey: .derived)
        anchor = try c.decodeIfPresent(String.self, forKey: .anchor)
        parts = try c.decodeIfPresent([DesignAssemblyPart].self, forKey: .parts) ?? []
        joints = try c.decodeIfPresent([DesignAssemblyJoint].self, forKey: .joints) ?? []
        bbox = try c.decodeIfPresent([[Double]].self, forKey: .bbox)
    }

    var isValid: Bool {
        (error == nil || error?.isEmpty == true) && !parts.isEmpty
    }
}

/// Decoded design `/view` (or `/view?pick=1`) payload preserving per-feature nodes, picking metadata, and assembly placements.
struct DecodedDesignView: Sendable {
    let loadID: UUID
    let projectID: String
    let payloadBytes: Int
    let decodeMs: Double
    let features: [DecodedFeatureMesh]
    let boundsMin: SIMD3<Float>
    let boundsMax: SIMD3<Float>
    let totalVertices: Int
    let totalTriangles: Int
    let picking: PencilPickingPayload?
    let assembly: DesignAssemblyPayload?

    init(
        loadID: UUID = UUID(),
        projectID: String,
        payloadBytes: Int,
        decodeMs: Double,
        features: [DecodedFeatureMesh],
        boundsMin: SIMD3<Float>,
        boundsMax: SIMD3<Float>,
        totalVertices: Int,
        totalTriangles: Int,
        picking: PencilPickingPayload? = nil,
        assembly: DesignAssemblyPayload? = nil
    ) {
        self.loadID = loadID
        self.projectID = projectID
        self.payloadBytes = payloadBytes
        self.decodeMs = decodeMs
        self.features = features
        self.boundsMin = boundsMin
        self.boundsMax = boundsMax
        self.totalVertices = totalVertices
        self.totalTriangles = totalTriangles
        self.picking = picking
        self.assembly = assembly
    }
}

/// Named orthographic/isometric camera presets for the design viewer.
enum NamedCameraView: String, CaseIterable, Sendable {
    case front
    case top
    case isometric
}

/// Result of hit-testing a rendered feature node in `DesignViewer`.
struct DesignHitResult {
    let meshIndex: Int
    let part: String?
    let feature: String
    let faceIndex: Int
    let worldPoint: SIMD3<Float>
    let localPoint: SIMD3<Float>
    let node: SCNNode

    var worldCoordinates: SIMD3<Float> { worldPoint }
    var localCoordinates: SIMD3<Float> { localPoint }
}

enum DesignViewLoaderError: LocalizedError {
    case httpStatus(Int)
    case invalidBase64(String)
    case invalidByteLength(String)
    case indexOutOfRange(String)
    case emptyDesign(String)

    var errorDescription: String? {
        switch self {
        case .httpStatus(let code):
            return "GET /view returned HTTP \(code)"
        case .invalidBase64(let label):
            return "Invalid base64 in \(label)"
        case .invalidByteLength(let detail):
            return "Invalid byte length: \(detail)"
        case .indexOutOfRange(let detail):
            return "Index out of range: \(detail)"
        case .emptyDesign(let id):
            return "Design \(id) has no mesh geometry"
        }
    }
}

private struct DesignViewPayload: Decodable {
    let mesh: [DesignViewMeshPayload]
    let edges: String?
    let picking: PencilPickingPayload?
    let assembly: DesignAssemblyPayload?
}

private struct DesignViewMeshPayload: Decodable {
    let feature: String?
    let part: String?
    let positions: String
    let indices: String
    let faceIDs: String?

    enum CodingKeys: String, CodingKey {
        case feature
        case part
        case positions
        case indices
        case faceIDs = "face_ids"
    }
}

/// Fetches and decodes `/api/projects/<id>/view` (or `/view?pick=1`) into per-feature meshes.
enum DesignViewLoader {
    static func findProjectID(
        preferredNames: [String],
        fallbackToFirst: Bool,
        engine: Engine
    ) async throws -> String? {
        let projects = try await engine.listProjects()
        var validIDs: [(id: String, name: String)] = []

        for item in projects {
            guard case .object(let dict) = item else { continue }
            if let err = dict["error"], err != .null {
                continue
            }
            guard case .string(let id) = dict["id"], !id.isEmpty else { continue }
            let name: String
            if case .string(let n) = dict["name"] {
                name = n
            } else {
                name = id
            }
            validIDs.append((id: id, name: name))
        }

        for preferred in preferredNames {
            let needle = preferred.lowercased()
            if let exact = validIDs.first(where: {
                $0.id.lowercased() == needle || $0.name.lowercased() == needle
            }) {
                return exact.id
            }
            if let partial = validIDs.first(where: {
                $0.id.lowercased().contains(needle) || $0.name.lowercased().contains(needle)
            }) {
                return partial.id
            }
        }

        return fallbackToFirst ? validIDs.first?.id : nil
    }

    static func load(projectID: String, engine: Engine, pick: Bool = true) async throws -> DecodedDesignView {
        let path = pick ? "/api/projects/\(projectID)/view?pick=1" : "/api/projects/\(projectID)/view"
        let response = try await engine.rawRequest(path)
        guard (200...299).contains(response.response.statusCode) else {
            throw DesignViewLoaderError.httpStatus(response.response.statusCode)
        }
        return try decode(data: response.data, projectID: projectID)
    }

    static func decode(data: Data, projectID: String) throws -> DecodedDesignView {
        let start = CFAbsoluteTimeGetCurrent()
        let payload = try JSONDecoder().decode(DesignViewPayload.self, from: data)

        var partTransforms: [String: simd_float4x4] = [:]
        if let assembly = payload.assembly, assembly.isValid {
            for part in assembly.parts {
                if let placement = part.placement {
                    partTransforms[part.id] = placement.simdMatrix
                }
            }
        }

        var features: [DecodedFeatureMesh] = []
        features.reserveCapacity(payload.mesh.count)

        var minPos = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
        var maxPos = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)
        var totalVertices = 0
        var totalTriangles = 0

        for (index, item) in payload.mesh.enumerated() {
            let featureName = item.feature ?? item.part ?? "feature_\(index)"
            let floats = try decodeFloat32Array(base64: item.positions, label: "\(featureName).positions")
            let rawIndices = try decodeUInt32Array(base64: item.indices, label: "\(featureName).indices")

            guard floats.count % 3 == 0 else {
                throw DesignViewLoaderError.invalidByteLength("\(featureName).positions not divisible by 3")
            }
            guard rawIndices.count % 3 == 0 else {
                throw DesignViewLoaderError.invalidByteLength("\(featureName).indices not divisible by 3")
            }

            let vertexCount = floats.count / 3
            let triangleCount = rawIndices.count / 3
            let partMatrix = item.part.flatMap { partTransforms[$0] }

            var positions = [SIMD3<Float>]()
            positions.reserveCapacity(vertexCount)

            for i in 0..<vertexCount {
                let base = i * 3
                let p = SIMD3<Float>(floats[base], floats[base + 1], floats[base + 2])
                positions.append(p)
                if let partMatrix {
                    let wp = simd_mul(partMatrix, SIMD4<Float>(p, 1))
                    let w3 = SIMD3<Float>(wp.x, wp.y, wp.z)
                    minPos = simd_min(minPos, w3)
                    maxPos = simd_max(maxPos, w3)
                } else {
                    minPos = simd_min(minPos, p)
                    maxPos = simd_max(maxPos, p)
                }
            }

            var accumNormals = [SIMD3<Float>](repeating: .zero, count: vertexCount)
            for t in stride(from: 0, to: rawIndices.count, by: 3) {
                let i0 = Int(rawIndices[t])
                let i1 = Int(rawIndices[t + 1])
                let i2 = Int(rawIndices[t + 2])
                guard i0 < vertexCount, i1 < vertexCount, i2 < vertexCount else {
                    throw DesignViewLoaderError.indexOutOfRange("\(featureName) index exceeds \(vertexCount)")
                }
                let e1 = positions[i1] - positions[i0]
                let e2 = positions[i2] - positions[i0]
                let faceNormal = simd_cross(e1, e2)
                accumNormals[i0] += faceNormal
                accumNormals[i1] += faceNormal
                accumNormals[i2] += faceNormal
            }

            var normals = [SIMD3<Float>]()
            normals.reserveCapacity(vertexCount)
            for n in accumNormals {
                let len = simd_length(n)
                normals.append(len > 1e-6 ? n / len : SIMD3<Float>(0, 0, 1))
            }

            var decodedFaceIDs = PencilFaceIDDecoder.decode(item.faceIDs)
            if let ids = decodedFaceIDs, ids.count != triangleCount {
                ProbeLog.shared.log(
                    "pencil-pick",
                    "face_ids length \(ids.count) != triangles \(triangleCount) on \(featureName); falling back"
                )
                decodedFaceIDs = nil
            }

            totalVertices += vertexCount
            totalTriangles += triangleCount
            features.append(
                DecodedFeatureMesh(
                    feature: featureName,
                    part: item.part,
                    positions: positions,
                    normals: normals,
                    indices: rawIndices,
                    vertexCount: vertexCount,
                    triangleCount: triangleCount,
                    faceIDs: decodedFaceIDs
                )
            )
        }

        guard totalVertices > 0, totalTriangles > 0 else {
            throw DesignViewLoaderError.emptyDesign(projectID)
        }

        if let asmBBox = payload.assembly?.isValid == true ? payload.assembly?.bbox : nil,
           asmBBox.count == 2, asmBBox[0].count == 3, asmBBox[1].count == 3 {
            minPos = SIMD3<Float>(Float(asmBBox[0][0]), Float(asmBBox[0][1]), Float(asmBBox[0][2]))
            maxPos = SIMD3<Float>(Float(asmBBox[1][0]), Float(asmBBox[1][1]), Float(asmBBox[1][2]))
        }

        let decodeMs = max(0.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        return DecodedDesignView(
            projectID: projectID,
            payloadBytes: data.count,
            decodeMs: decodeMs,
            features: features,
            boundsMin: minPos,
            boundsMax: maxPos,
            totalVertices: totalVertices,
            totalTriangles: totalTriangles,
            picking: payload.picking,
            assembly: payload.assembly
        )
    }

    private static func decodeFloat32Array(base64: String, label: String) throws -> [Float] {
        guard let data = Data(base64Encoded: base64) else {
            throw DesignViewLoaderError.invalidBase64(label)
        }
        let stride = MemoryLayout<Float>.size
        guard data.count % stride == 0 else {
            throw DesignViewLoaderError.invalidByteLength("\(label) bytes (\(data.count)) not divisible by \(stride)")
        }
        let count = data.count / stride
        var values = [Float](repeating: 0, count: count)
        if !data.isEmpty {
            values.withUnsafeMutableBytes { dst in
                data.withUnsafeBytes { src in
                    if let d = dst.baseAddress, let s = src.baseAddress {
                        memcpy(d, s, data.count)
                    }
                }
            }
        }
        return values
    }

    private static func decodeUInt32Array(base64: String, label: String) throws -> [UInt32] {
        guard let data = Data(base64Encoded: base64) else {
            throw DesignViewLoaderError.invalidBase64(label)
        }
        let stride = MemoryLayout<UInt32>.size
        guard data.count % stride == 0 else {
            throw DesignViewLoaderError.invalidByteLength("\(label) bytes (\(data.count)) not divisible by \(stride)")
        }
        let count = data.count / stride
        var values = [UInt32](repeating: 0, count: count)
        if !data.isEmpty {
            values.withUnsafeMutableBytes { dst in
                data.withUnsafeBytes { src in
                    if let d = dst.baseAddress, let s = src.baseAddress {
                        memcpy(d, s, data.count)
                    }
                }
            }
        }
        return values
    }
}

/// SCNView-based 3D viewer for a decoded design's `/view` (and `/view?pick=1`) payload with per-feature and per-part nodes, orbit, hit-testing, and draft preview.
@MainActor
final class DesignViewer: UIView {
    let scnView: SCNView
    let scene = SCNScene()
    let modelRootNode = SCNNode()
    let cameraNode = SCNNode()
    let lightNode = SCNNode()

    private(set) var featureNodes: [String: SCNNode] = [:]
    private(set) var meshNodes: [SCNNode] = []
    private(set) var partNodes: [String: SCNNode] = [:]
    private(set) var loadedDesign: DecodedDesignView?
    private(set) var committedDesign: DecodedDesignView?
    private(set) var isShowingDraft: Bool = false

    private var designRootNodes: [SCNNode] = []
    private var featureNodeGroups: [String: [SCNNode]] = [:]
    private var nodeToMeshIndex: [ObjectIdentifier: Int] = [:]
    private var nodeToPartID: [ObjectIdentifier: String] = [:]

    private(set) var boundsMin: SIMD3<Float> = .zero
    private(set) var boundsMax: SIMD3<Float> = .zero
    private(set) var boundsCenter: SCNVector3 = SCNVector3Zero
    private(set) var boundingRadius: Float = 25.0
    private(set) var highlightedFeature: String?
    private(set) var highlightedMeshIndex: Int?

    private var azimuth: Float = 0.7854
    private var elevation: Float = 0.55
    private var orbitDistance: Float = 80.0
    private var builtInPanRecognizer: UIPanGestureRecognizer?

    var builtInOrbitEnabled: Bool = true {
        didSet {
            builtInPanRecognizer?.isEnabled = builtInOrbitEnabled
        }
    }

    override init(frame: CGRect) {
        self.scnView = SCNView(frame: CGRect(origin: .zero, size: frame.size))
        super.init(frame: frame)
        configureScene()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureScene() {
        scnView.frame = bounds
        scnView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scnView.backgroundColor = .black
        scnView.scene = scene
        scnView.autoenablesDefaultLighting = true
        scnView.allowsCameraControl = false
        scnView.preferredFramesPerSecond = 120
        addSubview(scnView)

        scene.rootNode.addChildNode(modelRootNode)

        let camera = SCNCamera()
        camera.zNear = 0.1
        camera.zFar = 5000.0
        cameraNode.camera = camera
        scene.rootNode.addChildNode(cameraNode)
        scnView.pointOfView = cameraNode

        let light = SCNLight()
        light.type = .directional
        light.intensity = 900
        lightNode.light = light
        lightNode.position = SCNVector3(50, 80, 100)
        lightNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(lightNode)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleBuiltInPan(_:)))
        scnView.addGestureRecognizer(pan)
        builtInPanRecognizer = pan
    }

    func load(
        design: DecodedDesignView,
        perVertexAttributeProvider: ((DecodedFeatureMesh, Int, DecodedDesignView) -> [Float])? = nil,
        shaderModifiers: [SCNShaderModifierEntryPoint: String]? = nil,
        constantLighting: Bool = false,
        preserveCamera: Bool = false,
        isDraft: Bool = false
    ) {
        for node in designRootNodes {
            node.removeFromParentNode()
        }
        designRootNodes.removeAll()
        featureNodes.removeAll()
        featureNodeGroups.removeAll()
        meshNodes.removeAll()
        partNodes.removeAll()
        nodeToMeshIndex.removeAll()
        nodeToPartID.removeAll()
        highlightedFeature = nil
        highlightedMeshIndex = nil

        loadedDesign = design
        if !isDraft {
            committedDesign = design
            isShowingDraft = false
        } else {
            isShowingDraft = true
        }

        boundsMin = design.boundsMin
        boundsMax = design.boundsMax
        let center = (boundsMin + boundsMax) * 0.5
        boundsCenter = SCNVector3(center.x, center.y, center.z)
        let extent = boundsMax - boundsMin
        boundingRadius = max(5.0, simd_length(extent) * 0.5)
        if !preserveCamera {
            orbitDistance = boundingRadius * 2.4
        }

        if let assembly = design.assembly, assembly.isValid {
            for part in assembly.parts {
                let partNode = SCNNode()
                partNode.name = "part:\(part.id)"
                partNode.simdTransform = part.placement?.simdMatrix ?? matrix_identity_float4x4
                modelRootNode.addChildNode(partNode)
                partNodes[part.id] = partNode
                designRootNodes.append(partNode)
            }
        }

        for (featureIndex, feature) in design.features.enumerated() {
            let geometry = makeGeometry(
                for: feature,
                featureIndex: featureIndex,
                design: design,
                perVertexAttributeProvider: perVertexAttributeProvider,
                shaderModifiers: shaderModifiers,
                constantLighting: constantLighting
            )
            let node = SCNNode(geometry: geometry)
            node.name = feature.feature

            meshNodes.append(node)
            nodeToMeshIndex[ObjectIdentifier(node)] = featureIndex
            if let partID = feature.part, !partID.isEmpty {
                nodeToPartID[ObjectIdentifier(node)] = partID
            }
            if featureNodes[feature.feature] == nil {
                featureNodes[feature.feature] = node
            }
            featureNodeGroups[feature.feature, default: []].append(node)

            if let partID = feature.part, let partNode = partNodes[partID] {
                partNode.addChildNode(node)
            } else {
                modelRootNode.addChildNode(node)
                designRootNodes.append(node)
            }
        }

        if let camera = cameraNode.camera {
            camera.zNear = Double(max(0.05, boundingRadius * 0.01))
            camera.zFar = Double(max(500.0, orbitDistance * 12.0))
        }
        lightNode.position = SCNVector3(
            boundsCenter.x + orbitDistance,
            boundsCenter.y + orbitDistance * 1.2,
            boundsCenter.z + orbitDistance
        )
        lightNode.look(at: boundsCenter)

        if preserveCamera {
            applyCameraOrbit()
        } else {
            setNamedView(.isometric)
        }
    }

    /// Loads `QuickFeaturePopover`'s `preview.view` JSON (`mesh` + `edges`) without overwriting `committedDesign`.
    @discardableResult
    func loadDraftViewData(_ data: Data) -> Bool {
        let projectID = committedDesign?.projectID ?? loadedDesign?.projectID ?? "draft"
        do {
            let draft = try DesignViewLoader.decode(data: data, projectID: projectID)
            load(design: draft, preserveCamera: true, isDraft: true)
            ProbeLog.shared.log("pencil-feature", "Loaded draft preview (\(draft.totalTriangles) tris)")
            return true
        } catch {
            ProbeLog.shared.log("pencil-feature", "Draft preview decode failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Restores the committed head view after a draft preview is cancelled or discarded.
    func restoreCommittedView() {
        guard isShowingDraft, let committedDesign else { return }
        load(design: committedDesign, preserveCamera: true, isDraft: false)
        ProbeLog.shared.log("pencil-feature", "Restored committed view \(committedDesign.projectID)")
    }

    /// Projects a world point (design mm) into `scnView` screen coordinates, returning `nil` if behind the camera.
    func projectPoint(_ world: SIMD3<Float>) -> CGPoint? {
        let camPos = cameraNode.simdWorldPosition
        let worldTransform = cameraNode.simdWorldTransform
        let camForward = -simd_normalize(SIMD3<Float>(
            worldTransform.columns.2.x,
            worldTransform.columns.2.y,
            worldTransform.columns.2.z
        ))
        guard simd_dot(world - camPos, camForward) > 0 else {
            return nil
        }
        let projected = scnView.projectPoint(SCNVector3(world.x, world.y, world.z))
        guard projected.x.isFinite, projected.y.isFinite, projected.z.isFinite,
              projected.z >= 0, projected.z <= 1 else {
            return nil
        }
        return CGPoint(x: CGFloat(projected.x), y: CGFloat(projected.y))
    }

    /// Computes the hit triangle's world-space unit normal for fallback or curved-face readouts.
    func worldNormal(for hit: DesignHitResult) -> SIMD3<Float>? {
        guard let features = loadedDesign?.features, features.indices.contains(hit.meshIndex),
              let localNormal = PencilPickerController.triangleNormal(mesh: features[hit.meshIndex], faceIndex: hit.faceIndex) else {
            return nil
        }
        let wt = hit.node.simdWorldTransform
        let rot = simd_float3x3(
            SIMD3<Float>(wt.columns.0.x, wt.columns.0.y, wt.columns.0.z),
            SIMD3<Float>(wt.columns.1.x, wt.columns.1.y, wt.columns.1.z),
            SIMD3<Float>(wt.columns.2.x, wt.columns.2.y, wt.columns.2.z)
        )
        let world = simd_mul(rot, localNormal)
        let len = simd_length(world)
        return len > 1e-6 ? world / len : nil
    }

    /// Picking metadata transformed into the assembled frame so B-rep normals and edge points match rendered part nodes.
    func assembledPickingPayload(for design: DecodedDesignView) -> PencilPickingPayload? {
        guard let raw = design.picking else { return nil }
        guard let assembly = design.assembly, assembly.isValid else { return raw }

        var placements: [String: DesignAssemblyPlacement] = [:]
        for part in assembly.parts {
            if let placement = part.placement {
                placements[part.id] = placement
            }
        }
        guard !placements.isEmpty else { return raw }

        var transformedFaces: [String: PencilPickedFace] = [:]
        transformedFaces.reserveCapacity(raw.faces.count)
        for (key, face) in raw.faces {
            if let partID = face.part, let placement = placements[partID] {
                transformedFaces[key] = PencilPickedFace(
                    id: face.id,
                    feature: face.feature,
                    part: face.part,
                    normal: face.normal.map { placement.transformNormal($0) },
                    center: face.center.map { placement.transformPoint($0) },
                    kind: face.kind,
                    area: face.area
                )
            } else {
                transformedFaces[key] = face
            }
        }

        let transformedEdges: [PencilPickedEdge] = raw.edges.map { edge in
            guard let partID = edge.part, let placement = placements[partID] else {
                return edge
            }
            return PencilPickedEdge(
                id: edge.id,
                feature: edge.feature,
                part: edge.part,
                p0: placement.transformPoint(edge.p0),
                p1: placement.transformPoint(edge.p1),
                mid: placement.transformPoint(edge.mid),
                kind: edge.kind
            )
        }

        return PencilPickingPayload(faces: transformedFaces, edges: transformedEdges)
    }

    /// Target nodes for `GizmoDragController`: `[partNode]` for an assembly part, or all mesh nodes for a single body.
    func nodes(forPart partID: String?) -> [SCNNode] {
        if let partID, let partNode = partNodes[partID] {
            return [partNode]
        }
        return meshNodes
    }

    func partID(forFeature feature: String?) -> String? {
        guard let feature else { return nil }
        return loadedDesign?.features.first(where: { $0.feature == feature })?.part
    }

    private func makeGeometry(
        for feature: DecodedFeatureMesh,
        featureIndex: Int,
        design: DecodedDesignView,
        perVertexAttributeProvider: ((DecodedFeatureMesh, Int, DecodedDesignView) -> [Float])?,
        shaderModifiers: [SCNShaderModifierEntryPoint: String]?,
        constantLighting: Bool
    ) -> SCNGeometry {
        let vertexData = feature.positions.withUnsafeBytes { Data($0) }
        let normalData = feature.normals.withUnsafeBytes { Data($0) }
        let indexData = feature.indices.withUnsafeBytes { Data($0) }

        let vertexSource = SCNGeometrySource(
            data: vertexData,
            semantic: .vertex,
            vectorCount: feature.vertexCount,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD3<Float>>.stride
        )
        let normalSource = SCNGeometrySource(
            data: normalData,
            semantic: .normal,
            vectorCount: feature.vertexCount,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD3<Float>>.stride
        )

        var sources: [SCNGeometrySource] = [vertexSource, normalSource]

        if let provider = perVertexAttributeProvider {
            let scalars = provider(feature, featureIndex, design)
            var texcoords = [Float]()
            texcoords.reserveCapacity(feature.vertexCount * 2)
            for i in 0..<feature.vertexCount {
                let u = i < scalars.count ? scalars[i] : 0.0
                texcoords.append(u)
                texcoords.append(0.0)
            }
            let attrData = texcoords.withUnsafeBytes { Data($0) }
            let attrSource = SCNGeometrySource(
                data: attrData,
                semantic: .texcoord,
                vectorCount: feature.vertexCount,
                usesFloatComponents: true,
                componentsPerVector: 2,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<Float>.size * 2
            )
            sources.append(attrSource)
        }

        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: feature.triangleCount,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: sources, elements: [element])
        let material = SCNMaterial()
        material.diffuse.contents = UIColor(white: 0.82, alpha: 1.0)
        material.emission.contents = UIColor.black
        if constantLighting {
            material.lightingModel = .constant
            material.isDoubleSided = true
        }
        if let shaderModifiers {
            material.shaderModifiers = shaderModifiers
        }
        geometry.materials = [material]
        return geometry
    }

    func setNamedView(_ view: NamedCameraView) {
        switch view {
        case .front:
            azimuth = 0.0
            elevation = 0.0
        case .top:
            azimuth = 0.0
            elevation = 1.48
        case .isometric:
            azimuth = 0.7854
            elevation = 0.6155
        }
        applyCameraOrbit()
    }

    func setOrbitAngles(azimuth: Float, elevation: Float) {
        self.azimuth = azimuth
        self.elevation = max(-1.48, min(1.48, elevation))
        applyCameraOrbit()
    }

    func orbitBy(deltaX: CGFloat, deltaY: CGFloat) {
        let sensitivity: Float = 0.008
        azimuth -= Float(deltaX) * sensitivity
        elevation = max(-1.48, min(1.48, elevation + Float(deltaY) * sensitivity))
        applyCameraOrbit()
    }

    private func applyCameraOrbit() {
        let cosEl = cos(elevation)
        let x = boundsCenter.x + orbitDistance * cosEl * sin(azimuth)
        let y = boundsCenter.y + orbitDistance * sin(elevation)
        let z = boundsCenter.z + orbitDistance * cosEl * cos(azimuth)
        cameraNode.position = SCNVector3(x, y, z)
        cameraNode.look(at: boundsCenter)
    }

    func hitTestFeature(at point: CGPoint) -> DesignHitResult? {
        let options: [SCNHitTestOption: Any] = [
            .searchMode: SCNHitTestSearchMode.all.rawValue,
            .ignoreHiddenNodes: true
        ]
        let hits = scnView.hitTest(point, options: options)
        for hit in hits {
            if let resolved = resolveMeshHit(from: hit.node) {
                return DesignHitResult(
                    meshIndex: resolved.meshIndex,
                    part: resolved.part,
                    feature: resolved.feature,
                    faceIndex: hit.faceIndex,
                    worldPoint: SIMD3<Float>(
                        hit.worldCoordinates.x,
                        hit.worldCoordinates.y,
                        hit.worldCoordinates.z
                    ),
                    localPoint: SIMD3<Float>(
                        hit.localCoordinates.x,
                        hit.localCoordinates.y,
                        hit.localCoordinates.z
                    ),
                    node: resolved.node
                )
            }
        }
        return nil
    }

    func highlight(feature: String?, color: UIColor = .systemBlue) {
        clearAllHighlights()
        highlightedFeature = feature
        highlightedMeshIndex = nil
        if let feature, let nodes = featureNodeGroups[feature] {
            for node in nodes {
                node.geometry?.firstMaterial?.emission.contents = color
            }
        }
    }

    func highlight(meshIndex: Int?, feature: String? = nil, color: UIColor = .systemBlue) {
        clearAllHighlights()
        highlightedMeshIndex = meshIndex
        if let meshIndex, meshNodes.indices.contains(meshIndex) {
            let node = meshNodes[meshIndex]
            highlightedFeature = feature ?? node.name
            node.geometry?.firstMaterial?.emission.contents = color
        } else if let feature {
            highlight(feature: feature, color: color)
        } else {
            highlightedFeature = nil
        }
    }

    private func clearAllHighlights() {
        for node in meshNodes {
            node.geometry?.firstMaterial?.emission.contents = UIColor.black
        }
    }

    private func resolveMeshHit(from node: SCNNode) -> (meshIndex: Int, part: String?, feature: String, node: SCNNode)? {
        var current: SCNNode? = node
        while let candidate = current, candidate !== modelRootNode {
            let key = ObjectIdentifier(candidate)
            if let meshIndex = nodeToMeshIndex[key], let feature = candidate.name, !feature.isEmpty {
                return (
                    meshIndex: meshIndex,
                    part: nodeToPartID[key],
                    feature: feature,
                    node: candidate
                )
            }
            current = candidate.parent
        }
        return nil
    }

    @objc private func handleBuiltInPan(_ recognizer: UIPanGestureRecognizer) {
        guard builtInOrbitEnabled else { return }
        if recognizer.state == .changed {
            let translation = recognizer.translation(in: scnView)
            orbitBy(deltaX: translation.x, deltaY: translation.y)
            recognizer.setTranslation(.zero, in: scnView)
        }
    }
}
