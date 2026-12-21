import Combine
import Foundation
import QuartzCore
import RealityKit
import UIKit
import simd

/// RealityKit benchmark experiment using a non-AR `ARView` and `MeshDescriptor`.
struct RealityKitRenderExperiment: Experiment {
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
            return "render-realitykit-view"
        }
    }

    var question: String {
        switch target {
        case .synthetic(_, _, let label):
            return "RealityKit at \(label) synthetic triangles: first frame, update callbacks/s, memory?"
        case .realView:
            return "RealityKit on the real design view: first frame, update callbacks/s, memory?"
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

        let probeResult = await runRealityKitProbe(
            positions: positions,
            normals: normals,
            indices: indices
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
            if let firstFrameMs = measurement.firstUpdateMs {
                extraMetrics["first_update_ms"] = .number(RenderingSupport.round2(firstFrameMs))
            }
            if let updateRate = measurement.sceneUpdatesPerSecond {
                extraMetrics["scene_update_callbacks_per_s"] = .number(RenderingSupport.round2(updateRate))
            }
            if let displayRate = measurement.displayLinkCallbacksPerSecond {
                extraMetrics["display_link_callbacks_per_s"] = .number(RenderingSupport.round2(displayRate))
            }
            extraMetrics["scene_update_callbacks"] = .number(Double(measurement.sceneUpdateCount))
            extraMetrics["display_link_callbacks"] = .number(Double(measurement.displayLinkCount))

            let samples: [JSONValue] = [
                .object([
                    "orbit_seconds": .number(RenderingSupport.round2(measurement.orbitDurationSeconds)),
                    "scene_update_callbacks": .number(Double(measurement.sceneUpdateCount)),
                    "display_link_callbacks": .number(Double(measurement.displayLinkCount))
                ])
            ]

            let notePrefix = notes.isEmpty ? "" : "\(notes); "
            let finalNotes = "\(notePrefix)RealityKit reports SceneEvents.Update callbacks, not post-GPU frames"
            return ExperimentResult(
                id: id,
                question: question,
                status: .pass,
                durationMs: elapsedMs(since: overallStart),
                metrics: extraMetrics,
                samples: samples,
                notes: finalNotes
            )
        }
    }

    private func elapsedMs(since start: CFAbsoluteTime) -> Int {
        max(0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
    }

    @MainActor
    private func runRealityKitProbe(
        positions: [SIMD3<Float>],
        normals: [SIMD3<Float>],
        indices: [UInt32]
    ) async -> RealityKitOutcome {
        guard let host = RenderingSupport.makeOverlayHost() else {
            return .failure("No active UIWindowScene")
        }
        defer { RenderingSupport.tearDownOverlayHost(host.window) }

        do {
            var descriptor = MeshDescriptor(name: "probe-grid")
            descriptor.positions = MeshBuffer(positions)
            descriptor.normals = MeshBuffer(normals)
            descriptor.primitives = .triangles(indices)

            let mesh = try MeshResource.generate(from: [descriptor])
            let material = SimpleMaterial(color: .lightGray, isMetallic: false)
            let modelEntity = ModelEntity(mesh: mesh, materials: [material])

            let bounds = modelEntity.visualBounds(relativeTo: nil)
            let center = bounds.center
            let radius = max(Float(10.0), simd_length(bounds.extents) * 0.5)
            let orbitDistance = radius * 2.2

            let arView = ARView(
                frame: host.rootView.bounds,
                cameraMode: .nonAR,
                automaticallyConfigureSession: false
            )
            arView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            arView.environment.background = .color(.black)

            let anchor = AnchorEntity(world: .zero)
            anchor.addChild(modelEntity)

            let light = DirectionalLight()
            light.light.intensity = 2000
            light.look(at: center, from: center + SIMD3<Float>(-orbitDistance, -orbitDistance, orbitDistance), relativeTo: nil)
            anchor.addChild(light)

            let camera = PerspectiveCamera()
            camera.look(at: center, from: center + SIMD3<Float>(orbitDistance, 0, orbitDistance * 0.55), relativeTo: nil)
            anchor.addChild(camera)

            arView.scene.addAnchor(anchor)
            host.rootView.addSubview(arView)

            let coordinator = RealityKitOrbitCoordinator(
                arView: arView,
                camera: camera,
                center: center,
                orbitDistance: orbitDistance
            )
            let measurement = await coordinator.runOrbit(durationSeconds: 5.0)
            arView.removeFromSuperview()
            return .success(measurement)
        } catch {
            return .failure(error.localizedDescription)
        }
    }
}

private enum RealityKitOutcome {
    case success(RealityKitMeasurement)
    case failure(String)
}

private struct RealityKitMeasurement {
    let firstUpdateMs: Double?
    let sceneUpdatesPerSecond: Double?
    let displayLinkCallbacksPerSecond: Double?
    let sceneUpdateCount: Int
    let displayLinkCount: Int
    let orbitDurationSeconds: Double
}

@MainActor
private final class RealityKitOrbitCoordinator: NSObject {
    private let arView: ARView
    private let camera: PerspectiveCamera
    private let center: SIMD3<Float>
    private let orbitDistance: Float

    private var startTimestamp: CFTimeInterval = 0
    private var firstUpdateTimestamp: CFTimeInterval?
    private var updateCount = 0
    private var displayLinkCount = 0
    private var updateSubscription: AnyCancellable?
    private var displayLink: CADisplayLink?
    private var continuation: CheckedContinuation<RealityKitMeasurement, Never>?
    private var durationSeconds: TimeInterval = 5.0

    init(arView: ARView, camera: PerspectiveCamera, center: SIMD3<Float>, orbitDistance: Float) {
        self.arView = arView
        self.camera = camera
        self.center = center
        self.orbitDistance = orbitDistance
    }

    func runOrbit(durationSeconds: TimeInterval) async -> RealityKitMeasurement {
        self.durationSeconds = durationSeconds
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.startTimestamp = CACurrentMediaTime()

            self.updateSubscription = arView.scene.subscribe(to: SceneEvents.Update.self) { [weak self] _ in
                guard let self else { return }
                if self.firstUpdateTimestamp == nil {
                    self.firstUpdateTimestamp = CACurrentMediaTime()
                }
                self.updateCount += 1
            }

            let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            self.displayLink = link
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        let elapsed = link.timestamp - startTimestamp
        displayLinkCount += 1

        let angle = Float(elapsed * 1.2)
        let eye = center + SIMD3<Float>(
            cos(angle) * orbitDistance,
            sin(angle) * orbitDistance,
            orbitDistance * 0.55
        )
        camera.look(at: center, from: eye, relativeTo: nil)

        if elapsed >= durationSeconds {
            finish(elapsed: elapsed)
        }
    }

    private func finish(elapsed: TimeInterval) {
        displayLink?.invalidate()
        displayLink = nil
        updateSubscription?.cancel()
        updateSubscription = nil

        let firstMs = firstUpdateTimestamp.map { max(0.0, ($0 - startTimestamp) * 1000.0) }
        let safeElapsed = max(0.001, elapsed)
        let measurement = RealityKitMeasurement(
            firstUpdateMs: firstMs,
            sceneUpdatesPerSecond: Double(updateCount) / safeElapsed,
            displayLinkCallbacksPerSecond: Double(displayLinkCount) / safeElapsed,
            sceneUpdateCount: updateCount,
            displayLinkCount: displayLinkCount,
            orbitDurationSeconds: elapsed
        )
        let cont = continuation
        continuation = nil
        cont?.resume(returning: measurement)
    }
}
