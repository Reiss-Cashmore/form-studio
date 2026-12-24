import Foundation
import SceneKit
import SwiftUI
import UIKit
import simd

/// Perceptually ordered colormaps for scalar result overlays.
enum OverlayColormap {
    private static let viridisStops: [SIMD4<Float>] = [
        SIMD4<Float>(0.176, 0.118, 0.431, 1.0), // deep blue-indigo
        SIMD4<Float>(0.129, 0.569, 0.549, 1.0), // teal
        SIMD4<Float>(0.369, 0.788, 0.384, 1.0), // green
        SIMD4<Float>(0.992, 0.906, 0.145, 1.0)  // yellow
    ]

    private static let divergingStops: [SIMD4<Float>] = [
        SIMD4<Float>(0.145, 0.388, 0.800, 1.0), // blue (negative)
        SIMD4<Float>(0.880, 0.885, 0.895, 1.0), // neutral
        SIMD4<Float>(0.820, 0.180, 0.180, 1.0)  // red (positive)
    ]

    static func stops(for kind: OverlayColormapKind) -> [SIMD4<Float>] {
        switch kind {
        case .viridis:
            return viridisStops
        case .diverging:
            return divergingStops
        }
    }

    static func rgba(normalized t: Float, kind: OverlayColormapKind) -> SIMD4<Float> {
        let clamped: Float
        if t.isFinite {
            clamped = min(1.0, max(0.0, t))
        } else {
            clamped = 0.0
        }
        let palette = stops(for: kind)
        guard palette.count >= 2 else {
            return palette.first ?? SIMD4<Float>(0.5, 0.5, 0.5, 1.0)
        }
        let scaled = clamped * Float(palette.count - 1)
        let idx = min(palette.count - 2, Int(scaled))
        let frac = scaled - Float(idx)
        return simd_mix(palette[idx], palette[idx + 1], SIMD4<Float>(repeating: frac))
    }

    static func swiftUIColors(for kind: OverlayColormapKind) -> [Color] {
        stops(for: kind).map { s in
            Color(red: Double(s.x), green: Double(s.y), blue: Double(s.z))
        }
    }
}

/// Summary of applying an overlay across SceneKit geometry nodes.
struct OverlayApplyReport: Equatable, Sendable {
    let appliedNodes: Int
    let skippedNodes: Int
    let notes: [String]
}

/// Applies and clears per-vertex scalar field overlays on SceneKit `SCNNode` trees.
@MainActor
enum OverlayRenderer {
    private static var savedGeometries: [ObjectIdentifier: SCNGeometry] = [:]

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

        let nodes = collectGeometryNodes(under: rootNode)
        guard !nodes.isEmpty else {
            let msg = "No geometry nodes found under root node for overlay \(payload.id)."
            ProbeLog.shared.log("overlays", msg)
            return OverlayApplyReport(appliedNodes: 0, skippedNodes: 0, notes: [msg])
        }

        if let featureMap = payload.featureValues, !featureMap.isEmpty {
            return applyPerFeatureMap(featureMap, payload: payload, nodes: nodes)
        }

        let scalars: [Float]
        do {
            scalars = try payload.decodeScalars()
        } catch {
            let msg = "Failed to decode scalar buffer for overlay \(payload.id): \(error.localizedDescription)"
            ProbeLog.shared.log("overlays", msg)
            return OverlayApplyReport(appliedNodes: 0, skippedNodes: nodes.count, notes: [msg])
        }

        guard !scalars.isEmpty else {
            let msg = "Overlay \(payload.id) has no scalar values."
            ProbeLog.shared.log("overlays", msg)
            return OverlayApplyReport(appliedNodes: 0, skippedNodes: nodes.count, notes: [msg])
        }

        return applyFlatScalars(scalars, payload: payload, nodes: nodes)
    }

    static func clearOverlay(from viewer: DesignViewer) {
        clearOverlay(from: viewer.modelRootNode)
    }

    static func clearOverlay(from rootNode: SCNNode) {
        let nodes = collectNodes(under: rootNode)
        for node in nodes {
            let key = ObjectIdentifier(node)
            if let original = savedGeometries.removeValue(forKey: key) {
                node.geometry = original
            }
        }
    }

    private static func applyPerFeatureMap(
        _ featureMap: [String: [Float]],
        payload: OverlayFieldPayload,
        nodes: [SCNNode]
    ) -> OverlayApplyReport {
        let allScalars = featureMap.values.flatMap { $0 }
        let (minVal, maxVal) = resolveRange(payload: payload, scalars: allScalars)
        let kind = payload.colormapKind

        var applied = 0
        var skipped = 0
        var notes: [String] = []

        for node in nodes {
            guard let geometry = node.geometry,
                  let vertexSource = geometry.sources(for: .vertex).first else {
                skipped += 1
                continue
            }
            let vertexCount = vertexSource.vectorCount
            guard vertexCount > 0 else {
                skipped += 1
                continue
            }

            let featureName = node.name ?? ""
            guard let rawValues = featureMap[featureName], !rawValues.isEmpty else {
                skipped += 1
                continue
            }

            let nodeScalars: [Float]
            if rawValues.count == vertexCount {
                nodeScalars = rawValues
            } else if rawValues.count == 1 {
                nodeScalars = [Float](repeating: rawValues[0], count: vertexCount)
            } else {
                let msg = "Vertex count mismatch on '\(featureName)': got \(rawValues.count) scalars for \(vertexCount) vertices."
                ProbeLog.shared.log("overlays", msg)
                notes.append(msg)
                skipped += 1
                continue
            }

            if replaceGeometry(
                on: node,
                original: geometry,
                scalars: nodeScalars,
                minVal: minVal,
                maxVal: maxVal,
                kind: kind
            ) {
                applied += 1
            } else {
                skipped += 1
            }
        }

        return OverlayApplyReport(appliedNodes: applied, skippedNodes: skipped, notes: notes)
    }

    private static func applyFlatScalars(
        _ scalars: [Float],
        payload: OverlayFieldPayload,
        nodes: [SCNNode]
    ) -> OverlayApplyReport {
        let totalVertices = nodes.reduce(0) { partial, node in
            let count = node.geometry?.sources(for: .vertex).first?.vectorCount ?? 0
            return partial + count
        }

        guard totalVertices > 0 else {
            let msg = "Target geometry has 0 vertices for overlay \(payload.id)."
            ProbeLog.shared.log("overlays", msg)
            return OverlayApplyReport(appliedNodes: 0, skippedNodes: nodes.count, notes: [msg])
        }

        guard scalars.count == totalVertices else {
            let msg = "Vertex count mismatch for overlay \(payload.id): got \(scalars.count) scalars for \(totalVertices) vertices."
            ProbeLog.shared.log("overlays", msg)
            return OverlayApplyReport(appliedNodes: 0, skippedNodes: nodes.count, notes: [msg])
        }

        let (minVal, maxVal) = resolveRange(payload: payload, scalars: scalars)
        let kind = payload.colormapKind

        var cursor = 0
        var applied = 0
        var skipped = 0

        for node in nodes {
            guard let geometry = node.geometry,
                  let vertexSource = geometry.sources(for: .vertex).first else {
                skipped += 1
                continue
            }
            let vertexCount = vertexSource.vectorCount
            guard vertexCount > 0, cursor + vertexCount <= scalars.count else {
                skipped += 1
                continue
            }

            let slice = Array(scalars[cursor..<(cursor + vertexCount)])
            cursor += vertexCount

            if replaceGeometry(
                on: node,
                original: geometry,
                scalars: slice,
                minVal: minVal,
                maxVal: maxVal,
                kind: kind
            ) {
                applied += 1
            } else {
                skipped += 1
            }
        }

        return OverlayApplyReport(appliedNodes: applied, skippedNodes: skipped, notes: [])
    }

    private static func replaceGeometry(
        on node: SCNNode,
        original: SCNGeometry,
        scalars: [Float],
        minVal: Float,
        maxVal: Float,
        kind: OverlayColormapKind
    ) -> Bool {
        let vertexCount = scalars.count
        guard vertexCount > 0 else { return false }

        let span = maxVal - minVal
        var colors: [SIMD4<Float>] = []
        colors.reserveCapacity(vertexCount)

        for value in scalars {
            let normalized: Float
            if span > 1e-12 && value.isFinite {
                normalized = (value - minVal) / span
            } else {
                normalized = 0.0
            }
            colors.append(OverlayColormap.rgba(normalized: normalized, kind: kind))
        }

        let colorData = colors.withUnsafeBytes { Data($0) }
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

        var newSources = original.sources.filter { $0.semantic != .color }
        newSources.append(colorSource)

        let overlayGeometry = SCNGeometry(sources: newSources, elements: original.elements)
        let material = SCNMaterial()
        material.diffuse.contents = UIColor.white
        material.emission.contents = UIColor.black
        material.shaderModifiers = [.surface: surfaceShaderModifier]
        overlayGeometry.materials = [material]

        let key = ObjectIdentifier(node)
        if savedGeometries[key] == nil {
            savedGeometries[key] = original
        }
        node.geometry = overlayGeometry
        return true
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

    private static func collectGeometryNodes(under root: SCNNode) -> [SCNNode] {
        collectNodes(under: root).filter { $0.geometry != nil }
    }

    private static func collectNodes(under root: SCNNode) -> [SCNNode] {
        var result: [SCNNode] = [root]
        for child in root.childNodes {
            result.append(contentsOf: collectNodes(under: child))
        }
        return result
    }
}
