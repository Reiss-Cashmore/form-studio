import Darwin
import Foundation
import UIKit
import simd

/// Shared geometry, memory, window-hosting, and view-payload helpers for the A3 renderer experiments.
enum RenderingSupport {
    struct GeneratedMesh: Sendable {
        let positions: [SIMD3<Float>]
        let normals: [SIMD3<Float>]
        let indices: [UInt32]
        let vertexCount: Int
        let triangleCount: Int
        let generationMs: Int
    }

    struct DecodedViewMesh: Sendable {
        let positions: [SIMD3<Float>]
        let normals: [SIMD3<Float>]
        let indices: [UInt32]
        let vertexCount: Int
        let triangleCount: Int
        let partCount: Int
        let decodeMs: Int
        let payloadBytes: Int
        let projectID: String
    }

    enum ViewLoadOutcome {
        case loaded(DecodedViewMesh)
        case skipped(String)
        case failed(String)
    }

    /// Generates an (n+1)^2 vertex, 2n^2 triangle grid with gentle 3D relief so lighting and orbiting are visible.
    static func generateGrid(targetTriangles: Int) -> GeneratedMesh {
        let start = CFAbsoluteTimeGetCurrent()
        let n = max(1, Int(ceil(sqrt(Double(targetTriangles) / 2.0))))
        let side = n + 1
        let vertexCount = side * side
        let triangleCount = 2 * n * n

        var positions = [SIMD3<Float>]()
        positions.reserveCapacity(vertexCount)
        var normals = [SIMD3<Float>]()
        normals.reserveCapacity(vertexCount)

        let span: Float = 100.0
        let halfSpan: Float = span * 0.5
        let step = span / Float(n)

        for row in 0..<side {
            let y = -halfSpan + Float(row) * step
            for col in 0..<side {
                let x = -halfSpan + Float(col) * step
                let z = sin(x * 0.15) * cos(y * 0.15) * 4.0
                positions.append(SIMD3<Float>(x, y, z))

                let dzdx = 0.15 * cos(x * 0.15) * cos(y * 0.15) * 4.0
                let dzdy = -0.15 * sin(x * 0.15) * sin(y * 0.15) * 4.0
                let normal = simd_normalize(SIMD3<Float>(-dzdx, -dzdy, 1.0))
                normals.append(normal)
            }
        }

        var indices = [UInt32]()
        indices.reserveCapacity(triangleCount * 3)
        let uSide = UInt32(side)
        for row in 0..<n {
            let rowBase = UInt32(row) * uSide
            let nextRowBase = UInt32(row + 1) * uSide
            for col in 0..<n {
                let uCol = UInt32(col)
                let i0 = rowBase + uCol
                let i1 = i0 + 1
                let i2 = nextRowBase + uCol
                let i3 = i2 + 1

                indices.append(i0)
                indices.append(i1)
                indices.append(i2)

                indices.append(i1)
                indices.append(i3)
                indices.append(i2)
            }
        }

        let elapsedMs = max(0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
        return GeneratedMesh(
            positions: positions,
            normals: normals,
            indices: indices,
            vertexCount: vertexCount,
            triangleCount: triangleCount,
            generationMs: elapsedMs
        )
    }

    /// Reads the current process physical footprint in bytes via Mach `task_vm_info`.
    static func physFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        let initialCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        var count = initialCount
        let status: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(initialCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard status == KERN_SUCCESS else {
            return nil
        }
        return info.phys_footprint
    }

    static func megabytes(_ bytes: UInt64) -> Double {
        Double(bytes) / (1024.0 * 1024.0)
    }

    static func addMemoryMetrics(
        to metrics: inout [String: JSONValue],
        baselineBytes: UInt64?,
        peakBytes: UInt64?
    ) {
        if let baselineBytes {
            metrics["baseline_phys_footprint_mb"] = .number(round2(megabytes(baselineBytes)))
        }
        if let peakBytes {
            metrics["phys_footprint_mb"] = .number(round2(megabytes(peakBytes)))
        }
        if let baselineBytes, let peakBytes {
            let delta = peakBytes >= baselineBytes ? peakBytes - baselineBytes : 0
            metrics["delta_phys_footprint_mb"] = .number(round2(megabytes(delta)))
        }
    }

    static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    /// Picks the first usable project ID from `Engine.listProjects()`.
    static func firstProjectID(engine: Engine) async throws -> String? {
        let projects = try await engine.listProjects()
        for item in projects {
            guard case .object(let dict) = item else { continue }
            if let err = dict["error"], err != .null {
                continue
            }
            if case .string(let id) = dict["id"], !id.isEmpty {
                return id
            }
        }
        return nil
    }

    /// Fetches and decodes `/api/projects/<id>/view` into flat position, normal, and index arrays.
    static func loadRealView(engine: Engine?) async -> ViewLoadOutcome {
        guard let engine else {
            return .skipped("no engine")
        }

        do {
            guard let projectID = try await firstProjectID(engine: engine) else {
                return .skipped("no design")
            }

            let response = try await engine.rawRequest("/api/projects/\(projectID)/view")
            guard (200...299).contains(response.response.statusCode) else {
                return .failed("GET /api/projects/\(projectID)/view returned HTTP \(response.response.statusCode)")
            }

            let decodeStart = CFAbsoluteTimeGetCurrent()
            let payload = try JSONDecoder().decode(EngineViewPayload.self, from: response.data)

            var allPositions = [SIMD3<Float>]()
            var allNormals = [SIMD3<Float>]()
            var allIndices = [UInt32]()

            for part in payload.mesh {
                guard let posData = Data(base64Encoded: part.positions),
                      let idxData = Data(base64Encoded: part.indices) else {
                    return .failed("Invalid base64 in view mesh part")
                }

                let floats = decodeFloat32Array(posData)
                let rawIndices = decodeUInt32Array(idxData)
                guard floats.count % 3 == 0, rawIndices.count % 3 == 0 else {
                    return .failed("Misaligned vertex or index buffer in view payload")
                }

                let baseVertex = UInt32(allPositions.count)
                let partVertexCount = floats.count / 3
                var partPositions = [SIMD3<Float>]()
                partPositions.reserveCapacity(partVertexCount)
                for i in 0..<partVertexCount {
                    let offset = i * 3
                    partPositions.append(SIMD3<Float>(floats[offset], floats[offset + 1], floats[offset + 2]))
                }

                var accumNormals = [SIMD3<Float>](repeating: .zero, count: partVertexCount)
                var partIndices = [UInt32]()
                partIndices.reserveCapacity(rawIndices.count)

                for t in stride(from: 0, to: rawIndices.count, by: 3) {
                    let i0 = Int(rawIndices[t])
                    let i1 = Int(rawIndices[t + 1])
                    let i2 = Int(rawIndices[t + 2])
                    guard i0 < partVertexCount, i1 < partVertexCount, i2 < partVertexCount else {
                        return .failed("View payload index out of bounds")
                    }

                    let e1 = partPositions[i1] - partPositions[i0]
                    let e2 = partPositions[i2] - partPositions[i0]
                    let faceNormal = simd_cross(e1, e2)
                    accumNormals[i0] += faceNormal
                    accumNormals[i1] += faceNormal
                    accumNormals[i2] += faceNormal

                    partIndices.append(baseVertex + rawIndices[t])
                    partIndices.append(baseVertex + rawIndices[t + 1])
                    partIndices.append(baseVertex + rawIndices[t + 2])
                }

                for i in 0..<partVertexCount {
                    let n = accumNormals[i]
                    let len = simd_length(n)
                    allNormals.append(len > 1e-6 ? n / len : SIMD3<Float>(0, 0, 1))
                }
                allPositions.append(contentsOf: partPositions)
                allIndices.append(contentsOf: partIndices)
            }

            let decodeMs = max(0, Int((CFAbsoluteTimeGetCurrent() - decodeStart) * 1000.0))
            return .loaded(
                DecodedViewMesh(
                    positions: allPositions,
                    normals: allNormals,
                    indices: allIndices,
                    vertexCount: allPositions.count,
                    triangleCount: allIndices.count / 3,
                    partCount: payload.mesh.count,
                    decodeMs: decodeMs,
                    payloadBytes: response.data.count,
                    projectID: projectID
                )
            )
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func decodeFloat32Array(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<UInt32>.size
        var result = [Float]()
        result.reserveCapacity(count)
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let offset = i * 4
                let bits = UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24)
                result.append(Float(bitPattern: bits))
            }
        }
        return result
    }

    private static func decodeUInt32Array(_ data: Data) -> [UInt32] {
        let count = data.count / MemoryLayout<UInt32>.size
        var result = [UInt32]()
        result.reserveCapacity(count)
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let offset = i * 4
                let value = UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24)
                result.append(value)
            }
        }
        return result
    }

    /// Presents a temporary full-screen host window on the active UIWindowScene so renderers receive display-link ticks.
    @MainActor
    static func makeOverlayHost() -> (window: UIWindow, rootView: UIView)? {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let activeScene = windowScenes.first(where: { $0.activationState == .foregroundActive })
            ?? windowScenes.first else {
            return nil
        }
        let window = UIWindow(windowScene: activeScene)
        window.frame = activeScene.coordinateSpace.bounds
        window.windowLevel = UIWindow.Level.normal + 1
        let controller = UIViewController()
        controller.view.backgroundColor = .black
        window.rootViewController = controller
        window.isHidden = false
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return (window, controller.view)
    }

    @MainActor
    static func tearDownOverlayHost(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }
}

private struct EngineViewPayload: Decodable {
    let mesh: [EngineMeshPart]
}

private struct EngineMeshPart: Decodable {
    let feature: String?
    let part: String?
    let positions: String
    let indices: String
}
