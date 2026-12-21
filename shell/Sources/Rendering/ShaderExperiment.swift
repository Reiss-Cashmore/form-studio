import CoreGraphics
import Foundation
import SceneKit
import UIKit

/// Verifies that SceneKit `SCNShaderModifier` geometry entry point reads a per-vertex float attribute.
struct ShaderExperiment: Experiment {
    let id = "shader"
    let question = "Does a SceneKit SCNShaderModifier read a per-vertex float attribute and alter snapshot pixels?"
    let needs: Set<ExperimentNeed> = [.nothing]

    func run(engine: Engine?) async -> ExperimentResult {
        let start = CFAbsoluteTimeGetCurrent()
        let outcome = await runShaderProbe()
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
        case .success(let lowPixel, let highPixel):
            let dr = abs(Int(highPixel.r) - Int(lowPixel.r))
            let dg = abs(Int(highPixel.g) - Int(lowPixel.g))
            let db = abs(Int(highPixel.b) - Int(lowPixel.b))
            let differs = (dr + dg + db) > 30

            let metrics: [String: JSONValue] = [
                "low_r": .number(Double(lowPixel.r)),
                "low_g": .number(Double(lowPixel.g)),
                "low_b": .number(Double(lowPixel.b)),
                "high_r": .number(Double(highPixel.r)),
                "high_g": .number(Double(highPixel.g)),
                "high_b": .number(Double(highPixel.b)),
                "channel_delta": .number(Double(dr + dg + db)),
                "differs": .bool(differs)
            ]
            let samples: [JSONValue] = [
                .object([
                    "attribute_value": .number(0.0),
                    "rgba": .array([
                        .number(Double(lowPixel.r)),
                        .number(Double(lowPixel.g)),
                        .number(Double(lowPixel.b)),
                        .number(Double(lowPixel.a))
                    ])
                ]),
                .object([
                    "attribute_value": .number(1.0),
                    "rgba": .array([
                        .number(Double(highPixel.r)),
                        .number(Double(highPixel.g)),
                        .number(Double(highPixel.b)),
                        .number(Double(highPixel.a))
                    ])
                ])
            ]

            return ExperimentResult(
                id: id,
                question: question,
                status: differs ? .pass : .fail,
                durationMs: elapsedMs,
                metrics: metrics,
                samples: samples,
                notes: differs ? "" : "Snapshot center pixels did not differ across attribute values"
            )
        }
    }

    @MainActor
    private func runShaderProbe() async -> ShaderOutcome {
        let size = CGSize(width: 128, height: 128)
        let scnView = SCNView(frame: CGRect(origin: .zero, size: size))
        scnView.backgroundColor = .black

        let scene = SCNScene()
        let cameraNode = SCNNode()
        let camera = SCNCamera()
        camera.usesOrthographicProjection = true
        camera.orthographicScale = 1.0
        camera.zNear = 0.1
        camera.zFar = 10.0
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0, 2)
        scene.rootNode.addChildNode(cameraNode)

        scnView.scene = scene
        scnView.pointOfView = cameraNode

        let lowNode = makeQuadNode(attributeValue: 0.0)
        scene.rootNode.addChildNode(lowNode)
        let lowImage = scnView.snapshot()
        lowNode.removeFromParentNode()

        let highNode = makeQuadNode(attributeValue: 1.0)
        scene.rootNode.addChildNode(highNode)
        let highImage = scnView.snapshot()
        highNode.removeFromParentNode()

        guard let lowPixel = centerPixel(of: lowImage),
              let highPixel = centerPixel(of: highImage) else {
            return .failure("Could not read RGBA pixel from SCNView.snapshot()")
        }
        return .success(lowPixel, highPixel)
    }

    @MainActor
    private func makeQuadNode(attributeValue: Float) -> SCNNode {
        let vertices: [Float] = [
            -1, -1, 0,
             1, -1, 0,
             1,  1, 0,
            -1,  1, 0
        ]
        let attributes: [Float] = [
            attributeValue, 0,
            attributeValue, 0,
            attributeValue, 0,
            attributeValue, 0
        ]
        let indices: [UInt16] = [0, 1, 2, 0, 2, 3]

        let vertexSource = SCNGeometrySource(
            data: vertices.withUnsafeBytes { Data($0) },
            semantic: .vertex,
            vectorCount: 4,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        let attrSource = SCNGeometrySource(
            data: attributes.withUnsafeBytes { Data($0) },
            semantic: .texcoord,
            vectorCount: 4,
            usesFloatComponents: true,
            componentsPerVector: 2,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 2
        )
        let element = SCNGeometryElement(
            data: indices.withUnsafeBytes { Data($0) },
            primitiveType: .triangles,
            primitiveCount: 2,
            bytesPerIndex: MemoryLayout<UInt16>.size
        )

        let geometry = SCNGeometry(sources: [vertexSource, attrSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.isDoubleSided = true
        material.shaderModifiers = [
            .surface: "_surface.diffuse = vec4(_surface.diffuseTexcoord.x, 0.0, 1.0 - _surface.diffuseTexcoord.x, 1.0);"
        ]
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }

    private func centerPixel(of image: UIImage) -> RGBAPixel? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let cx = width / 2
        let cy = height / 2
        var pixel: [UInt8] = [0, 0, 0, 0]
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(cgImage, in: CGRect(x: -cx, y: -(height - 1 - cy), width: width, height: height))
        return RGBAPixel(r: pixel[0], g: pixel[1], b: pixel[2], a: pixel[3])
    }
}

private struct RGBAPixel {
    let r: UInt8
    let g: UInt8
    let b: UInt8
    let a: UInt8
}

private enum ShaderOutcome {
    case success(RGBAPixel, RGBAPixel)
    case failure(String)
}
