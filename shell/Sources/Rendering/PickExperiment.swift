import Foundation
import SceneKit
import UIKit

/// Verifies SceneKit `hitTest` (face index, world point, local coordinates) and `unprojectPoint`.
struct PickExperiment: Experiment {
    let id = "pick"
    let question = "Does hitTest at the view centre return face index, world point, local coordinates, and unprojectPoint?"
    let needs: Set<ExperimentNeed> = [.nothing]

    func run(engine: Engine?) async -> ExperimentResult {
        let start = CFAbsoluteTimeGetCurrent()
        let outcome = await runPickProbe()
        let elapsedMs = max(0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))

        switch outcome {
        case .failure(let message):
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs,
                notes: message
            )
        case .success(let info):
            let valid = info.faceIndex >= 0
                && info.world.x.isFinite && info.world.y.isFinite && info.world.z.isFinite
                && info.local.x.isFinite && info.local.y.isFinite && info.local.z.isFinite
                && info.unprojected.x.isFinite && info.unprojected.y.isFinite && info.unprojected.z.isFinite

            let metrics: [String: JSONValue] = [
                "hit_count": .number(Double(info.hitCount)),
                "face_index": .number(Double(info.faceIndex)),
                "world_x": .number(RenderingSupport.round2(Double(info.world.x))),
                "world_y": .number(RenderingSupport.round2(Double(info.world.y))),
                "world_z": .number(RenderingSupport.round2(Double(info.world.z))),
                "local_x": .number(RenderingSupport.round2(Double(info.local.x))),
                "local_y": .number(RenderingSupport.round2(Double(info.local.y))),
                "local_z": .number(RenderingSupport.round2(Double(info.local.z))),
                "unproject_x": .number(RenderingSupport.round2(Double(info.unprojected.x))),
                "unproject_y": .number(RenderingSupport.round2(Double(info.unprojected.y))),
                "unproject_z": .number(RenderingSupport.round2(Double(info.unprojected.z)))
            ]

            let samples: [JSONValue] = [
                .object([
                    "face_index": .number(Double(info.faceIndex)),
                    "world": .array([
                        .number(Double(info.world.x)),
                        .number(Double(info.world.y)),
                        .number(Double(info.world.z))
                    ]),
                    "local": .array([
                        .number(Double(info.local.x)),
                        .number(Double(info.local.y)),
                        .number(Double(info.local.z))
                    ]),
                    "unprojected": .array([
                        .number(Double(info.unprojected.x)),
                        .number(Double(info.unprojected.y)),
                        .number(Double(info.unprojected.z))
                    ])
                ])
            ]

            return ExperimentResult(
                id: id,
                question: question,
                status: valid ? .pass : .fail,
                durationMs: elapsedMs,
                metrics: metrics,
                samples: samples,
                notes: valid ? "" : "Hit or unprojected coordinates were invalid"
            )
        }
    }

    @MainActor
    private func runPickProbe() async -> PickOutcome {
        let size = CGSize(width: 256, height: 256)
        let scnView = SCNView(frame: CGRect(origin: .zero, size: size))
        let scene = SCNScene()

        let box = SCNBox(width: 20, height: 20, length: 20, chamferRadius: 0)
        let boxNode = SCNNode(geometry: box)
        boxNode.position = SCNVector3(5, -3, 2)
        scene.rootNode.addChildNode(boxNode)

        let cameraNode = SCNNode()
        let camera = SCNCamera()
        camera.zNear = 0.5
        camera.zFar = 500.0
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(5, -3, 60)
        cameraNode.look(at: boxNode.position)
        scene.rootNode.addChildNode(cameraNode)

        scnView.scene = scene
        scnView.pointOfView = cameraNode
        _ = scnView.snapshot()

        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        let hits = scnView.hitTest(center, options: nil)
        guard let first = hits.first else {
            return .failure("hitTest at view centre returned 0 hits")
        }

        let unprojected = scnView.unprojectPoint(SCNVector3(Float(center.x), Float(center.y), 0.5))
        return .success(PickInfo(
            hitCount: hits.count,
            faceIndex: first.faceIndex,
            world: first.worldCoordinates,
            local: first.localCoordinates,
            unprojected: unprojected
        ))
    }
}

private struct PickInfo {
    let hitCount: Int
    let faceIndex: Int
    let world: SCNVector3
    let local: SCNVector3
    let unprojected: SCNVector3
}

private enum PickOutcome {
    case success(PickInfo)
    case failure(String)
}
