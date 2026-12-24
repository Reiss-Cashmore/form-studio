import Foundation
import SceneKit
import SwiftUI
import UIKit
import simd

/// Perceptually ordered colormaps for scalar result overlays.
enum OverlayColormap {
    // Matches `overlays_api.py` `_RAMP_LOW` / `_RAMP_MID` / `_RAMP_HIGH` (`#d8d3c8` -> `#3ee6ff` -> `#ffffff`).
    private static let fieldStops: [SIMD4<Float>] = [
        SIMD4<Float>(0.847, 0.827, 0.784, 1.0),
        SIMD4<Float>(0.243, 0.902, 1.000, 1.0),
        SIMD4<Float>(1.000, 1.000, 1.000, 1.0)
    ]

    // Matches `overlays_api.py` `_SCAN_LOW` / `_SCAN_MID` / `_SCAN_HIGH` (`#4f8fe8` -> `#d8d3c8` -> `#ff8a4c`).
    private static let divergingStops: [SIMD4<Float>] = [
        SIMD4<Float>(0.310, 0.561, 0.910, 1.0),
        SIMD4<Float>(0.847, 0.827, 0.784, 1.0),
        SIMD4<Float>(1.000, 0.541, 0.298, 1.0)
    ]

    static func stops(for kind: OverlayColormapKind) -> [SIMD4<Float>] {
        switch kind {
        case .viridis:
            return fieldStops
        case .diverging:
            return divergingStops
        }
    }

    static func rgba(normalized t: Float, kind: OverlayColormapKind) -> SIMD4<Float> {
        let palette = stops(for: kind)
        return interpolateUniform(normalized: t, palette: palette)
    }

    /// Interpolates a normalized scalar `[0, 1]` using server-provided legend stops when available,
    /// falling back to the built-in colormap ramp.
    static func rgba(
        normalized t: Float,
        legendStops: [OverlayLegendStop],
        fallbackKind: OverlayColormapKind
    ) -> SIMD4<Float> {
        let parsed: [(pos: Float?, color: SIMD4<Float>)] = legendStops.compactMap { stop in
            guard let vec = stop.rgbaVector else { return nil }
            let pos = stop.position.map { Float($0) }
            return (pos, vec)
        }
        guard parsed.count >= 2 else {
            return rgba(normalized: t, kind: fallbackKind)
        }

        let clamped: Float = t.isFinite ? min(1.0, max(0.0, t)) : 0.0
        let positioned = parsed.compactMap { item -> (Float, SIMD4<Float>)? in
            guard let p = item.pos, p.isFinite else { return nil }
            return (min(1.0, max(0.0, p)), item.color)
        }

        if positioned.count == parsed.count {
            let sorted = positioned.sorted { $0.0 < $1.0 }
            if let first = sorted.first, clamped <= first.0 {
                return first.1
            }
            if let last = sorted.last, clamped >= last.0 {
                return last.1
            }
            for i in 0..<(sorted.count - 1) {
                let a = sorted[i]
                let b = sorted[i + 1]
                if clamped >= a.0 && clamped <= b.0 {
                    let span = b.0 - a.0
                    let frac = span > 1e-6 ? (clamped - a.0) / span : 0.0
                    return simd_mix(a.1, b.1, SIMD4<Float>(repeating: frac))
                }
            }
        }

        return interpolateUniform(normalized: clamped, palette: parsed.map(\.color))
    }

    static func swiftUIColors(for kind: OverlayColormapKind) -> [Color] {
        stops(for: kind).map { s in
            Color(red: Double(s.x), green: Double(s.y), blue: Double(s.z), opacity: Double(s.w))
        }
    }

    static func swiftUIColors(
        legendStops: [OverlayLegendStop],
        fallbackKind: OverlayColormapKind
    ) -> [Color] {
        let serverColors = legendStops.compactMap(\.swiftUIColor)
        if serverColors.count >= 2 {
            return serverColors
        }
        return swiftUIColors(for: fallbackKind)
    }

    private static func interpolateUniform(normalized t: Float, palette: [SIMD4<Float>]) -> SIMD4<Float> {
        let clamped: Float = t.isFinite ? min(1.0, max(0.0, t)) : 0.0
        guard palette.count >= 2 else {
            return palette.first ?? SIMD4<Float>(0.5, 0.5, 0.5, 1.0)
        }
        let scaled = clamped * Float(palette.count - 1)
        let idx = min(palette.count - 2, Int(scaled))
        let frac = scaled - Float(idx)
        return simd_mix(palette[idx], palette[idx + 1], SIMD4<Float>(repeating: frac))
    }
}

/// Summary of applying an overlay in SceneKit.
struct OverlayApplyReport: Equatable, Sendable {
    let appliedNodes: Int
    let skippedNodes: Int
    let notes: [String]
}

/// Renders standalone result overlay meshes as a named SceneKit child node under `modelRootNode`.
@MainActor
enum OverlayRenderer {
    private static let overlayNodeName = "form.result.overlay.mesh"

    /// Verified `.surface` modifier (build 8 & build 10): keeps vertex-color diffuse opaque
    /// without touching `_geometry.color` in a `.geometry` modifier.
    private static let surfaceShaderModifier = """
    #pragma body
    _surface.diffuse.a = 1.0;
    """

    @discardableResult
    static func applyOverlay(_ payload: OverlayFieldPayload, to viewer: DesignViewer) -> OverlayApplyReport {
        applyOverlay(payload, toRootNode: viewer.modelRootNode)
    }

    @discardableResult
    static func applyOverlay(_ payload: OverlayFieldPayload, toRootNode rootNode: SCNNode) -> OverlayApplyReport {
        clearOverlay(from: rootNode)

        guard let positionsB64 = payload.positionsBase64, !positionsB64.isEmpty,
              let indicesB64 = payload.indicesBase64, !indicesB64.isEmpty else {
            let msg = "Overlay \(payload.id) has no standalone mesh (positions/indices)."
            ProbeLog.shared.log("overlays", msg)
            return OverlayApplyReport(appliedNodes: 0, skippedNodes: 1, notes: [msg])
        }

        do {
            let positions = try payload.decodePositions()
            let indices = try payload.decodeIndices()
            let vertexCount = positions.count
            let triangleCount = indices.count / 3

            guard vertexCount > 0, triangleCount > 0 else {
                let msg = "Overlay \(payload.id) has an empty mesh."
                ProbeLog.shared.log("overlays", msg)
                return OverlayApplyReport(appliedNodes: 0, skippedNodes: 1, notes: [msg])
            }
            if let declared = payload.vertexCount, declared != vertexCount {
                let msg = "Overlay \(payload.id) vertex_count \(declared) != decoded \(vertexCount)."
                ProbeLog.shared.log("overlays", msg)
                return OverlayApplyReport(appliedNodes: 0, skippedNodes: 1, notes: [msg])
            }
            if let declared = payload.triangleCount, declared != triangleCount {
                let msg = "Overlay \(payload.id) triangle_count \(declared) != decoded \(triangleCount)."
                ProbeLog.shared.log("overlays", msg)
                return OverlayApplyReport(appliedNodes: 0, skippedNodes: 1, notes: [msg])
            }
            if let maxIndex = indices.max(), Int(maxIndex) >= vertexCount {
                let msg = "Overlay \(payload.id) triangle index \(maxIndex) out of bounds for \(vertexCount) vertices."
                ProbeLog.shared.log("overlays", msg)
                return OverlayApplyReport(appliedNodes: 0, skippedNodes: 1, notes: [msg])
            }

            let colorFloats: [SIMD4<Float>]
            if let decodedColors = try payload.decodeColorBuffer() {
                guard decodedColors.count == vertexCount else {
                    let msg = "Overlay \(payload.id) colors count \(decodedColors.count) != vertices \(vertexCount)."
                    ProbeLog.shared.log("overlays", msg)
                    return OverlayApplyReport(appliedNodes: 0, skippedNodes: 1, notes: [msg])
                }
                colorFloats = decodedColors
            } else {
                let scalars = try payload.decodeScalars()
                guard scalars.count == vertexCount else {
                    let msg = "Overlay \(payload.id) has \(scalars.count) scalars for \(vertexCount) mesh vertices."
                    ProbeLog.shared.log("overlays", msg)
                    return OverlayApplyReport(appliedNodes: 0, skippedNodes: 1, notes: [msg])
                }
                let (lo, hi) = resolveRange(payload: payload, scalars: scalars)
                let span = max(hi - lo, 1e-12)
                let kind = payload.colormapKind
                let stops = payload.effectiveLegendStops
                colorFloats = scalars.map { value in
                    let t = value.isFinite ? (value - lo) / span : 0.0
                    return OverlayColormap.rgba(normalized: t, legendStops: stops, fallbackKind: kind)
                }
            }

            let vertexData = positions.withUnsafeBytes { Data($0) }
            let vertexSource = SCNGeometrySource(
                data: vertexData,
                semantic: .vertex,
                vectorCount: vertexCount,
                usesFloatComponents: true,
                componentsPerVector: 3,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<SIMD3<Float>>.stride
            )

            let normalSource = makeNormalSource(positions: positions, indices: indices)

            let colorData = colorFloats.withUnsafeBytes { Data($0) }
            let colorSource = SCNGeometrySource(
                data: colorData,
                semantic: .color,
                vectorCount: vertexCount,
                usesFloatComponents: true,
                componentsPerVector: 4,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<SIMD4<Float>>.stride
            )

            let indexData = indices.withUnsafeBytes { Data($0) }
            let element = SCNGeometryElement(
                data: indexData,
                primitiveType: .triangles,
                primitiveCount: triangleCount,
                bytesPerIndex: MemoryLayout<UInt32>.size
            )

            let geometry = SCNGeometry(sources: [vertexSource, normalSource, colorSource], elements: [element])
            let material = SCNMaterial()
            material.diffuse.contents = UIColor.white
            material.emission.contents = UIColor.black
            material.isDoubleSided = true
            material.shaderModifiers = [.surface: surfaceShaderModifier]
            geometry.materials = [material]

            for child in rootNode.childNodes where !isPreservedOverlaySibling(child) {
                child.isHidden = true
            }

            let overlayNode = SCNNode(geometry: geometry)
            overlayNode.name = overlayNodeName
            rootNode.addChildNode(overlayNode)

            return OverlayApplyReport(appliedNodes: 1, skippedNodes: 0, notes: [])
        } catch {
            let msg = "Failed to decode overlay \(payload.id): \(error.localizedDescription)"
            ProbeLog.shared.log("overlays", msg)
            return OverlayApplyReport(appliedNodes: 0, skippedNodes: 1, notes: [msg])
        }
    }

    static func clearOverlay(from viewer: DesignViewer) {
        clearOverlay(from: viewer.modelRootNode)
    }

    static func clearOverlay(from rootNode: SCNNode) {
        for child in rootNode.childNodes {
            if child.name == overlayNodeName {
                child.removeFromParentNode()
            } else if !isPreservedOverlaySibling(child) {
                child.isHidden = false
            }
        }
    }

    private static func isPreservedOverlaySibling(_ node: SCNNode) -> Bool {
        guard let name = node.name else { return false }
        return name == overlayNodeName
            || name == MeasureOverlayBuilder.overlayNodeName
            || name == "gizmo.root"
    }

    private static func makeNormalSource(positions: [SIMD3<Float>], indices: [UInt32]) -> SCNGeometrySource {
        var normals = [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, 0), count: positions.count)
        for i in stride(from: 0, to: indices.count, by: 3) {
            let i0 = Int(indices[i])
            let i1 = Int(indices[i + 1])
            let i2 = Int(indices[i + 2])
            let p0 = positions[i0]
            let p1 = positions[i1]
            let p2 = positions[i2]
            let faceNormal = simd_cross(p1 - p0, p2 - p0)
            normals[i0] += faceNormal
            normals[i1] += faceNormal
            normals[i2] += faceNormal
        }

        for idx in normals.indices {
            let n = normals[idx]
            let lenSq = simd_length_squared(n)
            if lenSq > 1e-12 && lenSq.isFinite {
                normals[idx] = n / sqrt(lenSq)
            } else {
                normals[idx] = SIMD3<Float>(0, 0, 1)
            }
        }

        let normalData = normals.withUnsafeBytes { Data($0) }
        return SCNGeometrySource(
            data: normalData,
            semantic: .normal,
            vectorCount: positions.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD3<Float>>.stride
        )
    }

    private static func resolveRange(payload: OverlayFieldPayload, scalars: [Float]) -> (Float, Float) {
        if let lo = payload.min, let hi = payload.max, lo.isFinite, hi.isFinite, hi > lo {
            return (Float(lo), Float(hi))
        }
        let finite = scalars.filter(\.isFinite)
        let lo = finite.min() ?? 0.0
        let hi = finite.max() ?? 1.0
        return (lo, hi > lo ? hi : lo + 1.0)
    }
}
