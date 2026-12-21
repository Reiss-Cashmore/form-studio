import Foundation
import Metal
import MetalKit
import QuartzCore
import UIKit
import simd

/// Bare Metal (`MTKView`) benchmark experiment with one depth-tested indexed draw call.
struct MetalRenderExperiment: Experiment {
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
            return "render-metal-view"
        }
    }

    var question: String {
        switch target {
        case .synthetic(_, _, let label):
            return "Metal (MTKView) at \(label) synthetic triangles: first frame, draw callbacks/s, memory?"
        case .realView:
            return "Metal (MTKView) on the real design view: first frame, draw callbacks/s, memory?"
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

        let probeResult = await runMetalProbe(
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
            if let firstDrawMs = measurement.firstDrawMs {
                extraMetrics["first_frame_ms"] = .number(RenderingSupport.round2(firstDrawMs))
            }
            if let firstGpuMs = measurement.firstGpuCompletedMs {
                extraMetrics["first_gpu_completed_ms"] = .number(RenderingSupport.round2(firstGpuMs))
            }
            if let drawRate = measurement.drawCallbacksPerSecond {
                extraMetrics["draw_callbacks_per_s"] = .number(RenderingSupport.round2(drawRate))
            }
            extraMetrics["draw_callbacks"] = .number(Double(measurement.drawCount))
            extraMetrics["gpu_completed_frames"] = .number(Double(measurement.gpuCompletedCount))

            let samples: [JSONValue] = [
                .object([
                    "orbit_seconds": .number(RenderingSupport.round2(measurement.orbitDurationSeconds)),
                    "draw_callbacks": .number(Double(measurement.drawCount)),
                    "gpu_completed_frames": .number(Double(measurement.gpuCompletedCount))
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
    private func runMetalProbe(
        positions: [SIMD3<Float>],
        normals: [SIMD3<Float>],
        indices: [UInt32]
    ) async -> MetalOutcome {
        guard let device = MTLCreateSystemDefaultDevice() else {
            return .failure("MTLCreateSystemDefaultDevice returned nil")
        }
        guard let commandQueue = device.makeCommandQueue() else {
            return .failure("Could not create MTLCommandQueue")
        }
        guard let host = RenderingSupport.makeOverlayHost() else {
            return .failure("No active UIWindowScene")
        }
        defer { RenderingSupport.tearDownOverlayHost(host.window) }

        do {
            var vertices = [MetalVertex]()
            vertices.reserveCapacity(positions.count)
            var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
            for i in 0..<positions.count {
                let p = positions[i]
                let n = i < normals.count ? normals[i] : SIMD3<Float>(0, 0, 1)
                vertices.append(MetalVertex(position: p, normal: n))
                minP = simd_min(minP, p)
                maxP = simd_max(maxP, p)
            }

            let vertexBytes = vertices.count * MemoryLayout<MetalVertex>.stride
            let indexBytes = indices.count * MemoryLayout<UInt32>.size
            guard let vertexBuffer = vertices.withUnsafeBytes({ ptr -> MTLBuffer? in
                guard let base = ptr.baseAddress else { return nil }
                return device.makeBuffer(bytes: base, length: vertexBytes, options: .storageModeShared)
            }),
            let indexBuffer = indices.withUnsafeBytes({ ptr -> MTLBuffer? in
                guard let base = ptr.baseAddress else { return nil }
                return device.makeBuffer(bytes: base, length: indexBytes, options: .storageModeShared)
            }) else {
                return .failure("Could not allocate Metal vertex or index buffer")
            }

            let library = try await device.makeLibrary(source: Self.metalShaderSource, options: nil)
            guard let vertexFunc = library.makeFunction(name: "probeVertex"),
                  let fragmentFunc = library.makeFunction(name: "probeFragment") else {
                return .failure("Could not find Metal shader functions")
            }

            let vertexDescriptor = MTLVertexDescriptor()
            vertexDescriptor.attributes[0].format = .float3
            vertexDescriptor.attributes[0].offset = 0
            vertexDescriptor.attributes[0].bufferIndex = 0
            vertexDescriptor.attributes[1].format = .float3
            vertexDescriptor.attributes[1].offset = MemoryLayout<MetalVertex>.offset(of: \.normal) ?? 16
            vertexDescriptor.attributes[1].bufferIndex = 0
            vertexDescriptor.layouts[0].stride = MemoryLayout<MetalVertex>.stride

            let pipelineDescriptor = MTLRenderPipelineDescriptor()
            pipelineDescriptor.vertexFunction = vertexFunc
            pipelineDescriptor.fragmentFunction = fragmentFunc
            pipelineDescriptor.vertexDescriptor = vertexDescriptor
            pipelineDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipelineDescriptor.depthAttachmentPixelFormat = .depth32Float

            let pipelineState = try await device.makeRenderPipelineState(descriptor: pipelineDescriptor)

            let depthDescriptor = MTLDepthStencilDescriptor()
            depthDescriptor.depthCompareFunction = .less
            depthDescriptor.isDepthWriteEnabled = true
            guard let depthState = device.makeDepthStencilState(descriptor: depthDescriptor) else {
                return .failure("Could not create MTLDepthStencilState")
            }

            let mtkView = MTKView(frame: host.rootView.bounds, device: device)
            mtkView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            mtkView.colorPixelFormat = .bgra8Unorm
            mtkView.depthStencilPixelFormat = .depth32Float
            mtkView.clearColor = MTLClearColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)
            mtkView.preferredFramesPerSecond = 120
            mtkView.isPaused = false
            mtkView.enableSetNeedsDisplay = false

            let center = (minP + maxP) * 0.5
            let radius = max(Float(10.0), simd_length(maxP - minP) * 0.5)

            let coordinator = MetalOrbitCoordinator(
                commandQueue: commandQueue,
                pipelineState: pipelineState,
                depthState: depthState,
                vertexBuffer: vertexBuffer,
                indexBuffer: indexBuffer,
                indexCount: indices.count,
                center: center,
                orbitDistance: radius * 2.2
            )
            mtkView.delegate = coordinator
            host.rootView.addSubview(mtkView)

            let measurement = await coordinator.runOrbit(view: mtkView, durationSeconds: 5.0)
            mtkView.isPaused = true
            mtkView.delegate = nil
            mtkView.removeFromSuperview()
            return .success(measurement)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexIn {
        float3 position [[attribute(0)]];
        float3 normal [[attribute(1)]];
    };

    struct VertexOut {
        float4 position [[position]];
        float3 normal;
    };

    struct Uniforms {
        float4x4 mvp;
    };

    vertex VertexOut probeVertex(VertexIn in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
        VertexOut out;
        out.position = u.mvp * float4(in.position, 1.0);
        out.normal = in.normal;
        return out;
    }

    fragment float4 probeFragment(VertexOut in [[stage_in]]) {
        float3 lightDir = normalize(float3(-0.4, -0.6, 0.8));
        float ndotl = max(0.2, abs(dot(normalize(in.normal), lightDir)));
        return float4(float3(0.82, 0.80, 0.76) * ndotl, 1.0);
    }
    """
}

private struct MetalVertex {
    var position: SIMD3<Float>
    var normal: SIMD3<Float>
}

private enum MetalOutcome {
    case success(MetalMeasurement)
    case failure(String)
}

private struct MetalMeasurement {
    let firstDrawMs: Double?
    let firstGpuCompletedMs: Double?
    let drawCallbacksPerSecond: Double?
    let drawCount: Int
    let gpuCompletedCount: Int
    let orbitDurationSeconds: Double
}

private final class LockedMetalGPUCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var firstGpuTimestamp: CFTimeInterval?
    private var gpuCompletedCount = 0

    func recordCompletion(at now: CFTimeInterval) {
        lock.lock()
        if firstGpuTimestamp == nil {
            firstGpuTimestamp = now
        }
        gpuCompletedCount += 1
        lock.unlock()
    }

    func snapshot() -> (firstGpu: CFTimeInterval?, gpuCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (firstGpuTimestamp, gpuCompletedCount)
    }
}

@MainActor
private final class MetalOrbitCoordinator: NSObject, MTKViewDelegate {
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState
    private let vertexBuffer: MTLBuffer
    private let indexBuffer: MTLBuffer
    private let indexCount: Int
    private let center: SIMD3<Float>
    private let orbitDistance: Float

    private let gpuCounters = LockedMetalGPUCounters()
    private var startTimestamp: CFTimeInterval = 0
    private var firstDrawTimestamp: CFTimeInterval?
    private var drawCount = 0
    private var durationSeconds: TimeInterval = 5.0
    private var continuation: CheckedContinuation<MetalMeasurement, Never>?
    private var timeoutTask: Task<Void, Never>?

    init(
        commandQueue: MTLCommandQueue,
        pipelineState: MTLRenderPipelineState,
        depthState: MTLDepthStencilState,
        vertexBuffer: MTLBuffer,
        indexBuffer: MTLBuffer,
        indexCount: Int,
        center: SIMD3<Float>,
        orbitDistance: Float
    ) {
        self.commandQueue = commandQueue
        self.pipelineState = pipelineState
        self.depthState = depthState
        self.vertexBuffer = vertexBuffer
        self.indexBuffer = indexBuffer
        self.indexCount = indexCount
        self.center = center
        self.orbitDistance = orbitDistance
    }

    func runOrbit(view: MTKView, durationSeconds: TimeInterval) async -> MetalMeasurement {
        self.durationSeconds = durationSeconds
        self.startTimestamp = CACurrentMediaTime()
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.timeoutTask = Task { @MainActor [weak self, weak view] in
                try? await Task.sleep(nanoseconds: UInt64((durationSeconds + 2.0) * 1_000_000_000))
                guard let self else { return }
                view?.isPaused = true
                let elapsed = CACurrentMediaTime() - self.startTimestamp
                self.finish(elapsed: elapsed)
            }
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let elapsed = now - startTimestamp

        if firstDrawTimestamp == nil {
            firstDrawTimestamp = now
        }
        drawCount += 1

        guard let renderPassDescriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            if elapsed >= durationSeconds {
                view.isPaused = true
                finish(elapsed: elapsed)
            }
            return
        }

        let size = view.drawableSize
        let aspect = Float(max(1.0, size.width) / max(1.0, size.height))
        let angle = Float(elapsed * 1.2)
        let eye = center + SIMD3<Float>(
            cos(angle) * orbitDistance,
            sin(angle) * orbitDistance,
            orbitDistance * 0.55
        )
        var mvp = Self.perspective(fovYRadians: Float.pi / 4.0, aspect: aspect, nearZ: 0.5, farZ: orbitDistance * 10.0)
            * Self.lookAt(eye: eye, target: center, up: SIMD3<Float>(0, 0, 1))

        encoder.setRenderPipelineState(pipelineState)
        encoder.setDepthStencilState(depthState)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&mvp, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        encoder.drawIndexedPrimitives(
            type: .triangle,
            indexCount: indexCount,
            indexType: .uint32,
            indexBuffer: indexBuffer,
            indexBufferOffset: 0
        )
        encoder.endEncoding()

        commandBuffer.present(drawable)
        let counters = gpuCounters
        commandBuffer.addCompletedHandler { _ in
            counters.recordCompletion(at: CACurrentMediaTime())
        }
        commandBuffer.commit()

        if elapsed >= durationSeconds {
            view.isPaused = true
            finish(elapsed: elapsed)
        }
    }

    private func finish(elapsed: TimeInterval) {
        timeoutTask?.cancel()
        timeoutTask = nil

        let (firstGpu, gpuCount) = gpuCounters.snapshot()

        let firstDrawMs = firstDrawTimestamp.map { max(0.0, ($0 - startTimestamp) * 1000.0) }
        let firstGpuMs = firstGpu.map { max(0.0, ($0 - startTimestamp) * 1000.0) }
        let safeElapsed = max(0.001, elapsed)

        let measurement = MetalMeasurement(
            firstDrawMs: firstDrawMs,
            firstGpuCompletedMs: firstGpuMs,
            drawCallbacksPerSecond: Double(drawCount) / safeElapsed,
            drawCount: drawCount,
            gpuCompletedCount: gpuCount,
            orbitDurationSeconds: elapsed
        )
        let cont = continuation
        continuation = nil
        cont?.resume(returning: measurement)
    }

    private static func perspective(fovYRadians: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        let yScale = 1.0 / tan(fovYRadians * 0.5)
        let xScale = yScale / aspect
        let zRange = farZ - nearZ
        let zScale = -(farZ + nearZ) / zRange
        let wzScale = -2.0 * farZ * nearZ / zRange
        return simd_float4x4(columns: (
            SIMD4<Float>(xScale, 0, 0, 0),
            SIMD4<Float>(0, yScale, 0, 0),
            SIMD4<Float>(0, 0, zScale, -1),
            SIMD4<Float>(0, 0, wzScale, 0)
        ))
    }

    private static func lookAt(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let z = simd_normalize(eye - target)
        let x = simd_normalize(simd_cross(up, z))
        let y = simd_cross(z, x)
        let t = SIMD3<Float>(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye))
        return simd_float4x4(columns: (
            SIMD4<Float>(x.x, y.x, z.x, 0),
            SIMD4<Float>(x.y, y.y, z.y, 0),
            SIMD4<Float>(x.z, y.z, z.z, 0),
            SIMD4<Float>(t.x, t.y, t.z, 1)
        ))
    }
}
