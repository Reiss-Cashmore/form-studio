import Foundation
import SceneKit
import UIKit
import simd

/// Decoded per-feature mesh from `/api/projects/<id>/view`.
struct DecodedFeatureMesh: Sendable {
    let feature: String
    let part: String?
    let positions: [SIMD3<Float>]
    let normals: [SIMD3<Float>]
    let indices: [UInt32]
    let vertexCount: Int
    let triangleCount: Int
}

/// Decoded design `/view` payload preserving per-feature nodes and overall bounds.
struct DecodedDesignView: Sendable {
    let projectID: String
    let payloadBytes: Int
    let decodeMs: Double
    let features: [DecodedFeatureMesh]
    let boundsMin: SIMD3<Float>
    let boundsMax: SIMD3<Float>
    let totalVertices: Int
    let totalTriangles: Int
}

/// Named orthographic/isometric camera presets for the design viewer.
enum NamedCameraView: String, CaseIterable, Sendable {
    case front
    case top
    case isometric
}

/// Result of hit-testing a rendered feature node in `DesignViewer`.
struct DesignHitResult: Sendable {
    let feature: String
    let faceIndex: Int
    let worldCoordinates: SIMD3<Float>
    let localCoordinates: SIMD3<Float>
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
}

private struct DesignViewMeshPayload: Decodable {
    let feature: String?
    let part: String?
    let positions: String
    let indices: String
}

/// Fetches and decodes `/api/projects/<id>/view` into per-feature meshes.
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

    static func load(projectID: String, engine: Engine) async throws -> DecodedDesignView {
        let response = try await engine.rawRequest("/api/projects/\(projectID)/view")
        guard (200...299).contains(response.response.statusCode) else {
            throw DesignViewLoaderError.httpStatus(response.response.statusCode)
        }
        return try decode(data: response.data, projectID: projectID)
    }

    static func decode(data: Data, projectID: String) throws -> DecodedDesignView {
        let start = CFAbsoluteTimeGetCurrent()
        let payload = try JSONDecoder().decode(DesignViewPayload.self, from: data)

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
            var positions = [SIMD3<Float>]()
            positions.reserveCapacity(vertexCount)

            for i in 0..<vertexCount {
                let base = i * 3
                let p = SIMD3<Float>(floats[base], floats[base + 1], floats[base + 2])
                positions.append(p)
                minPos = simd_min(minPos, p)
                maxPos = simd_max(maxPos, p)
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
                    triangleCount: triangleCount
                )
            )
        }

        guard totalVertices > 0, totalTriangles > 0 else {
            throw DesignViewLoaderError.emptyDesign(projectID)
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
            totalTriangles: totalTriangles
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

/// SCNView-based 3D viewer for a decoded design's `/view` payload with per-feature nodes, orbit, and hit-testing.
@MainActor
final class DesignViewer: UIView {
    let scnView: SCNView
    let scene = SCNScene()
    let modelRootNode = SCNNode()
    let cameraNode = SCNNode()
    let lightNode = SCNNode()

    private(set) var featureNodes: [String: SCNNode] = [:]
    private(set) var boundsMin: SIMD3<Float> = .zero
    private(set) var boundsMax: SIMD3<Float> = .zero
    private(set) var boundsCenter: SCNVector3 = SCNVector3Zero
    private(set) var boundingRadius: Float = 25.0
    private(set) var highlightedFeature: String?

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
        constantLighting: Bool = false
    ) {
        for child in modelRootNode.childNodes {
            child.removeFromParentNode()
        }
        featureNodes.removeAll()
        highlightedFeature = nil

        boundsMin = design.boundsMin
        boundsMax = design.boundsMax
        let center = (boundsMin + boundsMax) * 0.5
        boundsCenter = SCNVector3(center.x, center.y, center.z)
        let extent = boundsMax - boundsMin
        boundingRadius = max(5.0, simd_length(extent) * 0.5)
        orbitDistance = boundingRadius * 2.4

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
            modelRootNode.addChildNode(node)
            featureNodes[feature.feature] = node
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

        setNamedView(.isometric)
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
        let hits = scnView.hitTest(point, options: nil)
        for hit in hits {
            if let feature = resolveFeatureName(from: hit.node) {
                return DesignHitResult(
                    feature: feature,
                    faceIndex: hit.faceIndex,
                    worldCoordinates: SIMD3<Float>(
                        hit.worldCoordinates.x,
                        hit.worldCoordinates.y,
                        hit.worldCoordinates.z
                    ),
                    localCoordinates: SIMD3<Float>(
                        hit.localCoordinates.x,
                        hit.localCoordinates.y,
                        hit.localCoordinates.z
                    )
                )
            }
        }
        return nil
    }

    func highlight(feature: String?, color: UIColor = .systemBlue) {
        if let previous = highlightedFeature, let prevNode = featureNodes[previous] {
            prevNode.geometry?.firstMaterial?.emission.contents = UIColor.black
        }
        highlightedFeature = feature
        if let feature, let node = featureNodes[feature] {
            node.geometry?.firstMaterial?.emission.contents = color
        }
    }

    private func resolveFeatureName(from node: SCNNode) -> String? {
        var current: SCNNode? = node
        while let candidate = current, candidate !== modelRootNode {
            if let name = candidate.name, !name.isEmpty, featureNodes[name] != nil {
                return name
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
