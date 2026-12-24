import Foundation
import SceneKit
import SwiftUI
import UIKit
import simd

/// A picked 3D point on the part, in design millimetres, with optional face metadata.
struct MeasurePoint: Equatable, Sendable {
    let position: SIMD3<Float>
    let normal: SIMD3<Float>?
    let feature: String?
    let part: String?

    init(
        position: SIMD3<Float>,
        normal: SIMD3<Float>? = nil,
        feature: String? = nil,
        part: String? = nil
    ) {
        self.position = position
        self.normal = normal
        self.feature = feature
        self.part = part
    }
}

/// Holds 0, 1, or 2 picked points and derives Euclidean distance, axis deltas and normal angle.
///
/// Every value is computed from the CAD view data, never a physical result: the HUD badges it `computed`.
@MainActor
final class MeasureController: ObservableObject {
    @Published private(set) var points: [MeasurePoint] = []

    var pointA: MeasurePoint? {
        points.first
    }

    var pointB: MeasurePoint? {
        points.count > 1 ? points[1] : nil
    }

    /// Euclidean distance between the two picked points in millimetres.
    var distanceMM: Double? {
        guard points.count == 2 else { return nil }
        let delta = points[1].position - points[0].position
        let distance = Double(simd_length(delta))
        return distance.isFinite ? distance : nil
    }

    /// Signed X component (B minus A) in millimetres.
    var deltaXMM: Double? {
        guard points.count == 2 else { return nil }
        let value = Double(points[1].position.x - points[0].position.x)
        return value.isFinite ? value : nil
    }

    /// Signed Y component (B minus A) in millimetres.
    var deltaYMM: Double? {
        guard points.count == 2 else { return nil }
        let value = Double(points[1].position.y - points[0].position.y)
        return value.isFinite ? value : nil
    }

    /// Signed Z component (B minus A) in millimetres.
    var deltaZMM: Double? {
        guard points.count == 2 else { return nil }
        let value = Double(points[1].position.z - points[0].position.z)
        return value.isFinite ? value : nil
    }

    /// Angle between the two face normals in degrees, when both picks carry a valid normal.
    var angleDegrees: Double? {
        guard points.count == 2,
              let normalA = points[0].normal,
              let normalB = points[1].normal else {
            return nil
        }
        let lengthA = simd_length(normalA)
        let lengthB = simd_length(normalB)
        guard lengthA.isFinite, lengthB.isFinite, lengthA > 1e-6, lengthB > 1e-6 else {
            return nil
        }
        let dot = Double(simd_dot(normalA, normalB))
        let denominator = Double(lengthA) * Double(lengthB)
        guard dot.isFinite, denominator.isFinite, denominator > 1e-12 else {
            return nil
        }
        let cosine = max(-1.0, min(1.0, dot / denominator))
        let radians = acos(cosine)
        let degrees = radians * 180.0 / Double.pi
        return degrees.isFinite ? degrees : nil
    }

    /// Adds a picked point. With two points present a new tap starts a fresh measurement.
    func addPick(_ point: MeasurePoint) {
        if points.count >= 2 {
            points = [point]
        } else {
            points.append(point)
        }
        ProbeLog.shared.log(
            "measure",
            "Pick \(points.count) at (\(formatCoordinate(point.position.x)), \(formatCoordinate(point.position.y)), \(formatCoordinate(point.position.z))) mm"
        )
    }

    /// Adds a picked point from its raw coordinates and optional metadata.
    func addPick(
        position: SIMD3<Float>,
        normal: SIMD3<Float>? = nil,
        feature: String? = nil,
        part: String? = nil
    ) {
        addPick(MeasurePoint(position: position, normal: normal, feature: feature, part: part))
    }

    /// Convenience adapter for a `DesignViewer` hit resolved by `PenPointer` / P8-I picking.
    func handleHit(
        _ hit: DesignHitResult,
        normal: SIMD3<Float>? = nil,
        part: String? = nil
    ) {
        addPick(
            MeasurePoint(
                position: hit.worldCoordinates,
                normal: normal,
                feature: hit.feature,
                part: part
            )
        )
    }

    /// Convenience adapter for a Pencil tap routed in `.measure` mode without picking metadata.
    @discardableResult
    func handleTap(
        at screenPoint: CGPoint,
        in viewer: DesignViewer,
        normal: SIMD3<Float>? = nil,
        part: String? = nil
    ) -> Bool {
        guard let hit = viewer.hitTestFeature(at: screenPoint) else {
            ProbeLog.shared.log("measure", "Pencil tap missed the part mesh")
            return false
        }
        handleHit(hit, normal: normal, part: part)
        return true
    }

    /// Clears the measurement and any points.
    func clear() {
        guard !points.isEmpty else { return }
        points.removeAll()
        ProbeLog.shared.log("measure", "Cleared measurement")
    }

    /// Swaps point A and point B when two points are present.
    func swap() {
        guard points.count == 2 else { return }
        points.swapAt(0, 1)
        ProbeLog.shared.log("measure", "Swapped measurement endpoints")
    }

    private func formatCoordinate(_ value: Float) -> String {
        String(format: "%.2f", Double(value))
    }
}

/// Builds and updates the SceneKit line and endpoint markers for a measurement, cleanly removable from a node.
enum MeasureOverlayBuilder {
    static let overlayNodeName = "measure-overlay"
    static let defaultMarkerRadius: CGFloat = 1.2

    /// Creates a fresh overlay node for the picked points in design millimetres.
    static func makeNode(
        for points: [MeasurePoint],
        markerRadius: CGFloat = defaultMarkerRadius
    ) -> SCNNode {
        let root = SCNNode()
        root.name = overlayNodeName

        for (index, point) in points.enumerated() {
            let sphere = SCNSphere(radius: markerRadius)
            sphere.segmentCount = 16
            let material = SCNMaterial()
            material.lightingModel = .constant
            let tint: UIColor = index == 0 ? .systemGreen : .systemYellow
            material.diffuse.contents = tint
            material.emission.contents = tint
            sphere.materials = [material]

            let marker = SCNNode(geometry: sphere)
            marker.name = index == 0 ? "measure-marker-a" : "measure-marker-b"
            marker.position = SCNVector3(
                point.position.x,
                point.position.y,
                point.position.z
            )
            root.addChildNode(marker)
        }

        if points.count == 2 {
            let lineNode = makeLineNode(from: points[0].position, to: points[1].position)
            root.addChildNode(lineNode)
        }

        return root
    }

    /// Replaces any existing measurement overlay under `parent` with a node for `points`.
    static func update(
        _ parent: SCNNode,
        points: [MeasurePoint],
        markerRadius: CGFloat = defaultMarkerRadius
    ) {
        remove(from: parent)
        let overlay = makeNode(for: points, markerRadius: markerRadius)
        parent.addChildNode(overlay)
    }

    /// Removes the measurement overlay from `parent`, if present.
    static func remove(from parent: SCNNode) {
        if let existing = parent.childNode(withName: overlayNodeName, recursively: true) {
            existing.removeFromParentNode()
        }
    }

    private static func makeLineNode(from start: SIMD3<Float>, to end: SIMD3<Float>) -> SCNNode {
        let vertices: [SIMD3<Float>] = [start, end]
        let vertexData = vertices.withUnsafeBytes { Data($0) }
        let vertexSource = SCNGeometrySource(
            data: vertexData,
            semantic: .vertex,
            vectorCount: 2,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD3<Float>>.stride
        )
        let indices: [UInt32] = [0, 1]
        let indexData = indices.withUnsafeBytes { Data($0) }
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .line,
            primitiveCount: 1,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )
        let geometry = SCNGeometry(sources: [vertexSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = UIColor.systemYellow
        material.emission.contents = UIColor.systemYellow
        geometry.materials = [material]

        let node = SCNNode(geometry: geometry)
        node.name = "measure-line"
        return node
    }
}
