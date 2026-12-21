import Foundation
import QuartzCore
import SceneKit
import UIKit
import simd

/// SceneKit benchmark experiment for synthetic 1M/2M/5M grids and the engine's `/view` mesh.
struct SceneKitRenderExperiment: Experiment {
    enum Target: Sendable {
        case synthetic(id: String, triangles: Int, label: String)
        case realView
    }

    let target: Target

    var id: String {
        switch target {
        case .synthetic(let id, _, _):
            return id
        case .realView:
            return "render-scenekit-view"
        }
    }

    var question: String {
        switch target {
        case .synthetic(_, _, let label):
            return "SceneKit at \(label) synthetic triangles: first frame, callbacks/s, memory?"
        case .realView:
            return "SceneKit on the real design view: first frame, callbacks/s, memory?"
        }
    }

    var needs: Set<ExperimentNeed> {
        switch target {
        case .synthetic:
            return [.nothing]
        case .realView:
            return [.engine, .design]
        }
    }

    func run(engine: Engine?) async -> ExperimentResult {
        let overallStart = CFAbsoluteTimeGetCurrent()
        let baselineFootprint = RenderingSupport.physFootprintBytes()

        let positions: [SIMD3<Float>]
        let normals: [SIMD3<Float>]
        let indices: [UInt32]
        let vertexCount: Int
        let triangleCount: Int
        var extraMetrics: [String: JSONValue] = [:]
        var notes = ""

        switch target {
        case .synthetic(_, let targetTriangles, _):
            let mesh = await Task.detached(priority: .userInitiated) {
                RenderingSupport.generateGrid(targetTriangles: targetTriangles)
            }.value
            positions = mesh.positions
            normals = mesh.normals
            indices = mesh.indices
            vertexCount = mesh.vertexCount
            triangleCount = mesh.triangleCount
            extraMetrics["geometry_gen_ms"] = .number(Double(mesh.generationMs))
        case .realView:
            let outcome = await RenderingSupport.loadRealView(engine: engine)
            switch outcome {
            case .skipped(let reason):
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: overallStart),
                    notes: reason
                )
            case .failed(let message):
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .fail,
                    durationMs: elapsedMs(since: overallStart),
                    notes: message
                )
            case .loaded(let decoded):
                positions = decoded.positions
                normals = decoded.normals
                indices = decoded.indices
                vertexCount = decoded.vertexCount
                triangleCount = decoded.triangleCount
                extraMetrics["decode_ms"] = .number(Double(decoded.decodeMs))
                extraMetrics["payload_bytes"] = .number(Double(decoded.payloadBytes))
                extraMetrics["mesh_parts"] = .number(Double(decoded.partCount))
                notes = "project=\(decoded.projectID)"
            }
        }

        extraMetrics["vertices"] = .number(Double(vertexCount))
        extraMetrics["triangles"] = .number(Double(triangleCount))

        guard triangleCount > 0, vertexCount > 0 else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: overallStart),
                metrics: extraMetrics,
                notes: "Empty geometry"
            )
        }

        let probeResult = await runSceneKitProbe(
            positions: positions,
            normals: normals,
            indices: indices,
            vertexCount: vertexCount,
            triangleCount: triangleCount
        )

        let peakFootprint = RenderingSupport.physFootprintBytes()
        RenderingSupport.addMemoryMetrics(
            to: &extraMetrics,
            baselineBytes: baselineFootprint,
            peakBytes: peakFootprint
        )

        switch probeResult {
        case .failure(let message):
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: overallStart),
                metrics: extraMetrics,
                notes: message
            )
        case .success(let measurement):
            if let firstFrameMs = measurement.firstFrameMs {
                extraMetrics["first_frame_ms"] = .number(RenderingSupport.round2(firstFrameMs))
            }
            if let renderRate = measurement.renderCallbacksPerSecond {
                extraMetrics["render_callbacks_per_s"] = .number(RenderingSupport.round2(renderRate))
            }
            if let displayRate = measurement.displayLinkCallbacksPerSecond {
                extraMetrics["display_link_callbacks_per_s"] = .number(RenderingSupport.round2(displayRate))
            }
            extraMetrics["render_callbacks"] = .number(Double(measurement.renderCallbackCount))
            extraMetrics["display_link_callbacks"] = .number(Double(measurement.displayLinkCount))

            let samples: [JSONValue] = [
                .object([
                    "orbit_seconds": .number(RenderingSupport.round2(measurement.orbitDurationSeconds)),
                    "render_callbacks": .number(Double(measurement.renderCallbackCount)),
                    "display_link_callbacks": .number(Double(measurement.displayLinkCount))
                ])
            ]

            return ExperimentResult(
                id: id,
                question: question,
                status: .pass,
                durationMs: elapsedMs(since: overallStart),
                metrics: extraMetrics,
                samples: samples,
                notes: notes
            )
        }
    }

    private func elapsedMs(since start: CFAbsoluteTime) -> Int {
        max(0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
    }

    @MainActor
    private func runSceneKitProbe(
        positions: [SIMD3<Float>],
        normals: [SIMD3<Float>],
        indices: [UInt32],
        vertexCount: Int,
        triangleCount: Int
    ) async -> ProbeOutcome {
        guard let host = RenderingSupport.makeOverlayHost() else {
            return .failure("No active UIWindowScene")
        }
        defer { RenderingSupport.tearDownOverlayHost(host.window) }

        let vertexData = positions.withUnsafeBytes { Data($0) }
        let normalData = normals.withUnsafeBytes { Data($0) }
        let indexData = indices.withUnsafeBytes { Data($0) }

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
        let normalSource = SCNGeometrySource(
            data: normalData,
            semantic: .normal,
            vectorCount: vertexCount,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD3<Float>>.stride
        )
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: triangleCount,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: [vertexSource, normalSource], elements: [element])
        let material = SCNMaterial()
        material.diffuse.contents = UIColor(white: 0.85, alpha: 1.0)
        geometry.materials = [material]

        let meshNode = SCNNode(geometry: geometry)
        let (minBound, maxBound) = meshNode.boundingBox
        let center = SCNVector3(
            (minBound.x + maxBound.x) * 0.5,
            (minBound.y + maxBound.y) * 0.5,
            (minBound.z + maxBound.z) * 0.5
        )
        let dx = maxBound.x - minBound.x
        let dy = maxBound.y - minBound.y
        let dz = maxBound.z - minBound.z
        let radius = max(Float(10.0), sqrt(dx * dx + dy * dy + dz * dz) * 0.5)
        let orbitDistance = radius * 2.2

        let scene = SCNScene()
        scene.rootNode.addChildNode(meshNode)

        let cameraNode = SCNNode()
        let camera = SCNCamera()
        camera.zNear = 0.5
        camera.zFar = Double(orbitDistance * 10.0)
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(center.x, center.y - orbitDistance, center.z + orbitDistance * 0.6)
        cameraNode.look(at: center)
        scene.rootNode.addChildNode(cameraNode)

        let scnView = SCNView(frame: host.rootView.bounds)
        scnView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scnView.backgroundColor = .black
        scnView.scene = scene
        scnView.pointOfView = cameraNode
        scnView.autoenablesDefaultLighting = true
        scnView.allowsCameraControl = false
        scnView.isPlaying = true
        scnView.preferredFramesPerSecond = 120

        let coordinator = SceneKitOrbitCoordinator(
            cameraNode: cameraNode,
            center: center,
            orbitDistance: orbitDistance
        )
        scnView.delegate = coordinator
        host.rootView.addSubview(scnView)

        let measurement = await coordinator.runOrbit(durationSeconds: 5.0)
        scnView.delegate = nil
        scnView.isPlaying = false
        scnView.removeFromSuperview()
        return .success(measurement)
    }
}

private enum ProbeOutcome {
    case success(SceneKitMeasurement)
    case failure(String)
}

private struct SceneKitMeasurement {
    let firstFrameMs: Double?
    let renderCallbacksPerSecond: Double?
    let displayLinkCallbacksPerSecond: Double?
    let renderCallbackCount: Int
    let displayLinkCount: Int
    let orbitDurationSeconds: Double
}

private final class LockedSceneKitCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var firstRenderTimestamp: CFTimeInterval?
    private var renderCount = 0

    func recordRender(at now: CFTimeInterval) {
        lock.lock()
        if firstRenderTimestamp == nil {
            firstRenderTimestamp = now
        }
        renderCount += 1
        lock.unlock()
    }

    func snapshot() -> (firstRender: CFTimeInterval?, renderCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (firstRenderTimestamp, renderCount)
    }
}

@MainActor
private final class SceneKitOrbitCoordinator: NSObject, SCNSceneRendererDelegate {
    private let cameraNode: SCNNode
    private let center: SCNVector3
    private let orbitDistance: Float

    private let counters = LockedSceneKitCounters()
    private var startTimestamp: CFTimeInterval = 0
    private var displayLinkCount = 0
    private var displayLink: CADisplayLink?
    private var continuation: CheckedContinuation<SceneKitMeasurement, Never>?
    private var durationSeconds: TimeInterval = 5.0

    init(cameraNode: SCNNode, center: SCNVector3, orbitDistance: Float) {
        self.cameraNode = cameraNode
        self.center = center
        self.orbitDistance = orbitDistance
    }

    func runOrbit(durationSeconds: TimeInterval) async -> SceneKitMeasurement {
        self.durationSeconds = durationSeconds
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            self.displayLink = link
            self.startTimestamp = CACurrentMediaTime()
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        if startTimestamp == 0 {
            startTimestamp = link.timestamp
        }
        let elapsed = link.timestamp - startTimestamp
        displayLinkCount += 1

        let angle = Float(elapsed * 1.2)
        let x = center.x + cos(angle) * orbitDistance
        let y = center.y + sin(angle) * orbitDistance
        let z = center.z + orbitDistance * 0.55
        cameraNode.position = SCNVector3(x, y, z)
        cameraNode.look(at: center)

        if elapsed >= durationSeconds {
            finish(elapsed: elapsed)
        }
    }

    private func finish(elapsed: TimeInterval) {
        displayLink?.invalidate()
        displayLink = nil

        let (firstRender, renders) = counters.snapshot()
        let start = startTimestamp
        let ticks = displayLinkCount

        let firstMs = firstRender.map { max(0.0, ($0 - start) * 1000.0) }
        let safeElapsed = max(0.001, elapsed)
        let measurement = SceneKitMeasurement(
            firstFrameMs: firstMs,
            renderCallbacksPerSecond: Double(renders) / safeElapsed,
            displayLinkCallbacksPerSecond: Double(ticks) / safeElapsed,
            renderCallbackCount: renders,
            displayLinkCount: ticks,
            orbitDurationSeconds: elapsed
        )
        let cont = continuation
        continuation = nil
        cont?.resume(returning: measurement)
    }

    nonisolated func renderer(
        _ renderer: SCNSceneRenderer,
        didRenderScene scene: SCNScene,
        atTime time: TimeInterval
    ) {
        counters.recordRender(at: CACurrentMediaTime())
    }
}
