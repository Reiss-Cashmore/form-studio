import CoreGraphics
import Foundation
import QuartzCore
import SceneKit
import UIKit
import simd

/// All A8 real-design viewer and pen-pointer experiments, for convenience when registering in `Registry.all`.
enum ViewerExperiments {
    static let all: [Experiment] = [
        RealViewerExperiment(target: .bin),
        RealViewerExperiment(target: .coupon),
        OverlaysExperiment(),
        PickRealExperiment(),
        PenPointerExperiment(),
        CameraViewsExperiment()
    ]
}

// MARK: - 1 & 2. viewer & viewer-coupon

struct RealViewerExperiment: Experiment {
    enum Target: Sendable {
        case bin
        case coupon

        var id: String {
            switch self {
            case .bin: return "viewer"
            case .coupon: return "viewer-coupon"
            }
        }

        var preferredNames: [String] {
            switch self {
            case .bin: return ["bin", "gridfinity"]
            case .coupon: return ["coupon"]
            }
        }

        var label: String {
            switch self {
            case .bin: return "bin"
            case .coupon: return "coupon"
            }
        }
    }

    let target: Target

    var id: String { target.id }

    var question: String {
        switch target {
        case .bin:
            return "On the real bin design: first frame, phys_footprint delta, 5 s orbit render callbacks/s, feature and triangle counts?"
        case .coupon:
            return "On the real coupon design: first frame, phys_footprint delta, 5 s orbit render callbacks/s, feature and triangle counts?"
        }
    }

    let needs: Set<ExperimentNeed> = [.engine, .design]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let start = CFAbsoluteTimeGetCurrent()

        guard let engine else {
            span.end("skipped: no engine")
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        let baselineFootprint = RenderingSupport.physFootprintBytes()

        do {
            guard let projectID = try await DesignViewLoader.findProjectID(
                preferredNames: target.preferredNames,
                fallbackToFirst: target == .bin,
                engine: engine
            ) else {
                span.end("skipped: no \(target.label) design")
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: start),
                    notes: "no \(target.label) design"
                )
            }

            let design = try await DesignViewLoader.load(projectID: projectID, engine: engine)
            ProbeLog.shared.log(
                id,
                "Loaded \(design.projectID): \(design.features.count) features, \(design.totalTriangles) triangles, \(design.payloadBytes) B"
            )

            let measurement = await runOrbitProbe(design: design)
            let peakFootprint = RenderingSupport.physFootprintBytes()

            var metrics: [String: JSONValue] = [
                "payload_bytes": .number(Double(design.payloadBytes)),
                "decode_ms": .number(RenderingSupport.round2(design.decodeMs)),
                "feature_count": .number(Double(design.features.count)),
                "vertex_count": .number(Double(design.totalVertices)),
                "triangle_count": .number(Double(design.totalTriangles))
            ]
            RenderingSupport.addMemoryMetrics(
                to: &metrics,
                baselineBytes: baselineFootprint,
                peakBytes: peakFootprint
            )

            switch measurement {
            case .failure(let message):
                span.end("fail: \(message)")
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .fail,
                    durationMs: elapsedMs(since: start),
                    metrics: metrics,
                    notes: message
                )
            case .success(let orbit):
                if let firstFrameMs = orbit.firstFrameMs {
                    metrics["first_frame_ms"] = .number(RenderingSupport.round2(firstFrameMs))
                }
                if let renderRate = orbit.renderCallbacksPerSecond {
                    metrics["render_callbacks_per_s"] = .number(RenderingSupport.round2(renderRate))
                }
                if let displayRate = orbit.displayLinkCallbacksPerSecond {
                    metrics["display_link_callbacks_per_s"] = .number(RenderingSupport.round2(displayRate))
                }
                metrics["render_callbacks"] = .number(Double(orbit.renderCallbackCount))
                metrics["display_link_callbacks"] = .number(Double(orbit.displayLinkCount))

                let samples: [JSONValue] = design.features.prefix(12).map { feature in
                    .object([
                        "feature": .string(feature.feature),
                        "vertices": .number(Double(feature.vertexCount)),
                        "triangles": .number(Double(feature.triangleCount))
                    ])
                }

                span.end("pass: \(design.projectID)")
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .pass,
                    durationMs: elapsedMs(since: start),
                    metrics: metrics,
                    samples: samples,
                    notes: "project=\(design.projectID)"
                )
            }
        } catch {
            span.end("fail: \(error.localizedDescription)")
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                notes: error.localizedDescription
            )
        }
    }

    @MainActor
    private func runOrbitProbe(design: DecodedDesignView) async -> ViewerOrbitOutcome {
        guard let host = RenderingSupport.makeOverlayHost() else {
            return .failure("No active UIWindowScene")
        }
        defer { RenderingSupport.tearDownOverlayHost(host.window) }

        let viewer = DesignViewer(frame: host.rootView.bounds)
        viewer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        viewer.load(design: design)
        viewer.scnView.isPlaying = true

        let coordinator = ViewerOrbitCoordinator(viewer: viewer)
        viewer.scnView.delegate = coordinator
        host.rootView.addSubview(viewer)

        let result = await coordinator.runOrbit(durationSeconds: 5.0)
        viewer.scnView.delegate = nil
        viewer.scnView.isPlaying = false
        viewer.removeFromSuperview()
        return .success(result)
    }

    private func elapsedMs(since start: CFAbsoluteTime) -> Int {
        max(0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
    }
}

private enum ViewerOrbitOutcome {
    case success(ViewerOrbitMeasurement)
    case failure(String)
}

private struct ViewerOrbitMeasurement {
    let firstFrameMs: Double?
    let renderCallbacksPerSecond: Double?
    let displayLinkCallbacksPerSecond: Double?
    let renderCallbackCount: Int
    let displayLinkCount: Int
    let orbitDurationSeconds: Double
}

private final class LockedRenderCounters: @unchecked Sendable {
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
private final class ViewerOrbitCoordinator: NSObject, SCNSceneRendererDelegate {
    private let viewer: DesignViewer
    private let counters = LockedRenderCounters()
    private var startTimestamp: CFTimeInterval = 0
    private var displayLinkCount = 0
    private var displayLink: CADisplayLink?
    private var continuation: CheckedContinuation<ViewerOrbitMeasurement, Never>?
    private var durationSeconds: TimeInterval = 5.0

    init(viewer: DesignViewer) {
        self.viewer = viewer
    }

    func runOrbit(durationSeconds: TimeInterval) async -> ViewerOrbitMeasurement {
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

        viewer.setOrbitAngles(azimuth: Float(elapsed * 1.2), elevation: 0.55)

        if elapsed >= durationSeconds {
            finish(elapsed: elapsed)
        }
    }

    private func finish(elapsed: TimeInterval) {
        displayLink?.invalidate()
        displayLink = nil

        let (firstRender, renders) = counters.snapshot()
        let firstMs = firstRender.map { max(0.0, ($0 - startTimestamp) * 1000.0) }
        let safeElapsed = max(0.001, elapsed)
        let measurement = ViewerOrbitMeasurement(
            firstFrameMs: firstMs,
            renderCallbacksPerSecond: Double(renders) / safeElapsed,
            displayLinkCallbacksPerSecond: Double(displayLinkCount) / safeElapsed,
            renderCallbackCount: renders,
            displayLinkCount: displayLinkCount,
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

// MARK: - 3. overlays

struct OverlaysExperiment: Experiment {
    let id = "overlays"
    let question = "Do per-vertex z-gradient and per-feature scalar fields render via SCNShaderModifier on the real bin?"
    let needs: Set<ExperimentNeed> = [.engine, .design]

    private static let surfaceModifier =
        "_surface.diffuse = vec4(_surface.diffuseTexcoord.x, 0.0, 1.0 - _surface.diffuseTexcoord.x, 1.0);"

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let start = CFAbsoluteTimeGetCurrent()

        guard let engine else {
            span.end("skipped: no engine")
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        do {
            guard let projectID = try await DesignViewLoader.findProjectID(
                preferredNames: ["bin", "gridfinity"],
                fallbackToFirst: true,
                engine: engine
            ) else {
                span.end("skipped: no bin design")
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: start),
                    notes: "no bin design"
                )
            }

            let design = try await DesignViewLoader.load(projectID: projectID, engine: engine)
            let outcome = await runOverlayProbe(design: design)
            let elapsed = elapsedMs(since: start)

            switch outcome {
            case .failure(let message):
                span.end("fail: \(message)")
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .fail,
                    durationMs: elapsed,
                    notes: message
                )
            case .success(let report):
                let dr = abs(Int(report.highPixel.r) - Int(report.lowPixel.r))
                let dg = abs(Int(report.highPixel.g) - Int(report.lowPixel.g))
                let db = abs(Int(report.highPixel.b) - Int(report.lowPixel.b))
                let channelDelta = dr + dg + db
                let differs = channelDelta > 30

                let metrics: [String: JSONValue] = [
                    "feature_count": .number(Double(design.features.count)),
                    "triangle_count": .number(Double(design.totalTriangles)),
                    "bounds_min_z": .number(RenderingSupport.round2(Double(design.boundsMin.z))),
                    "bounds_max_z": .number(RenderingSupport.round2(Double(design.boundsMax.z))),
                    "channel_delta": .number(Double(channelDelta)),
                    "differs": .bool(differs)
                ]

                let samples: [JSONValue] = [
                    .object([
                        "field": .string("uniform_0_vs_1"),
                        "attribute_0_rgba": report.lowPixel.jsonArray,
                        "attribute_1_rgba": report.highPixel.jsonArray
                    ]),
                    .object([
                        "field": .string("z_gradient"),
                        "sample_point_a_rgba": report.zLowPixel.jsonArray,
                        "sample_point_b_rgba": report.zHighPixel.jsonArray
                    ]),
                    .object([
                        "field": .string("per_feature"),
                        "sample_point_a_rgba": report.featurePixelA.jsonArray,
                        "sample_point_b_rgba": report.featurePixelB.jsonArray
                    ])
                ]

                let note = "Engine serves no result fields yet (12-native-client.md §1); synthetic z-gradient and per-feature fields tested on \(design.projectID)."
                span.end(differs ? "pass" : "fail")
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: differs ? .pass : .fail,
                    durationMs: elapsed,
                    metrics: metrics,
                    samples: samples,
                    notes: note
                )
            }
        } catch {
            span.end("fail: \(error.localizedDescription)")
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                notes: error.localizedDescription
            )
        }
    }

    @MainActor
    private func runOverlayProbe(design: DecodedDesignView) async -> OverlayOutcome {
        let size = CGSize(width: 256, height: 256)
        let viewer = DesignViewer(frame: CGRect(origin: .zero, size: size))
        viewer.scnView.backgroundColor = .black

        let modifiers: [SCNShaderModifierEntryPoint: String] = [
            .surface: Self.surfaceModifier
        ]

        // 1. Uniform 0.0 vs 1.0 on the real bin geometry
        viewer.load(
            design: design,
            perVertexAttributeProvider: { feature, _, _ in
                [Float](repeating: 0.0, count: feature.vertexCount)
            },
            shaderModifiers: modifiers,
            constantLighting: true
        )
        let lowImage = viewer.scnView.snapshot()
        let samplePoint = findMeshScreenPoint(in: viewer, size: size) ?? CGPoint(x: size.width * 0.5, y: size.height * 0.5)

        viewer.load(
            design: design,
            perVertexAttributeProvider: { feature, _, _ in
                [Float](repeating: 1.0, count: feature.vertexCount)
            },
            shaderModifiers: modifiers,
            constantLighting: true
        )
        let highImage = viewer.scnView.snapshot()

        // 2. Z-gradient from bounds min.z to max.z
        viewer.load(
            design: design,
            perVertexAttributeProvider: { feature, _, d in
                let spanZ = max(1e-5, d.boundsMax.z - d.boundsMin.z)
                return feature.positions.map { pos in
                    max(0.0, min(1.0, (pos.z - d.boundsMin.z) / spanZ))
                }
            },
            shaderModifiers: modifiers,
            constantLighting: true
        )
        let zImage = viewer.scnView.snapshot()

        // 3. Per-feature scalar field
        viewer.load(
            design: design,
            perVertexAttributeProvider: { feature, index, d in
                let denom = Float(max(1, d.features.count - 1))
                let value = Float(index) / denom
                return [Float](repeating: value, count: feature.vertexCount)
            },
            shaderModifiers: modifiers,
            constantLighting: true
        )
        let featureImage = viewer.scnView.snapshot()

        let pointA = samplePoint
        let pointB = CGPoint(x: size.width * 0.45, y: size.height * 0.55)

        guard let lowPixel = readPixel(in: lowImage, at: pointA),
              let highPixel = readPixel(in: highImage, at: pointA),
              let zLowPixel = readPixel(in: zImage, at: pointA),
              let zHighPixel = readPixel(in: zImage, at: pointB),
              let featurePixelA = readPixel(in: featureImage, at: pointA),
              let featurePixelB = readPixel(in: featureImage, at: pointB) else {
            return .failure("Could not read RGBA pixels from SCNView.snapshot()")
        }

        return .success(OverlayReport(
            lowPixel: lowPixel,
            highPixel: highPixel,
            zLowPixel: zLowPixel,
            zHighPixel: zHighPixel,
            featurePixelA: featurePixelA,
            featurePixelB: featurePixelB
        ))
    }

    @MainActor
    private func findMeshScreenPoint(in viewer: DesignViewer, size: CGSize) -> CGPoint? {
        let candidates = [
            CGPoint(x: size.width * 0.5, y: size.height * 0.5),
            CGPoint(x: size.width * 0.45, y: size.height * 0.5),
            CGPoint(x: size.width * 0.55, y: size.height * 0.5),
            CGPoint(x: size.width * 0.5, y: size.height * 0.45),
            CGPoint(x: size.width * 0.5, y: size.height * 0.55)
        ]
        for pt in candidates where viewer.hitTestFeature(at: pt) != nil {
            return pt
        }
        return nil
    }

    private func readPixel(in image: UIImage, at point: CGPoint) -> OverlayRGBAPixel? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let scale = image.scale
        let px = max(0, min(width - 1, Int((point.x * scale).rounded())))
        let py = max(0, min(height - 1, Int((point.y * scale).rounded())))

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
        context.draw(cgImage, in: CGRect(x: -px, y: -(height - 1 - py), width: width, height: height))
        return OverlayRGBAPixel(r: pixel[0], g: pixel[1], b: pixel[2], a: pixel[3])
    }

    private func elapsedMs(since start: CFAbsoluteTime) -> Int {
        max(0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
    }
}

private struct OverlayRGBAPixel {
    let r: UInt8
    let g: UInt8
    let b: UInt8
    let a: UInt8

    var jsonArray: JSONValue {
        .array([
            .number(Double(r)),
            .number(Double(g)),
            .number(Double(b)),
            .number(Double(a))
        ])
    }
}

private struct OverlayReport {
    let lowPixel: OverlayRGBAPixel
    let highPixel: OverlayRGBAPixel
    let zLowPixel: OverlayRGBAPixel
    let zHighPixel: OverlayRGBAPixel
    let featurePixelA: OverlayRGBAPixel
    let featurePixelB: OverlayRGBAPixel
}

private enum OverlayOutcome {
    case success(OverlayReport)
    case failure(String)
}

// MARK: - 4. pick-real

struct PickRealExperiment: Experiment {
    let id = "pick-real"
    let question = "Does hitTest on the real design at centre and four offsets return face index, feature name, world and local coordinates?"
    let needs: Set<ExperimentNeed> = [.engine, .design]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let start = CFAbsoluteTimeGetCurrent()

        guard let engine else {
            span.end("skipped: no engine")
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        do {
            guard let projectID = try await DesignViewLoader.findProjectID(
                preferredNames: ["bin", "gridfinity"],
                fallbackToFirst: true,
                engine: engine
            ) else {
                span.end("skipped: no bin design")
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: start),
                    notes: "no bin design"
                )
            }

            let design = try await DesignViewLoader.load(projectID: projectID, engine: engine)
            let samples = await runPickProbe(design: design)
            let hits = samples.filter { $0.hit != nil }
            let uniqueFeatures = Set(hits.compactMap { $0.hit?.feature })

            let metrics: [String: JSONValue] = [
                "points_tested": .number(Double(samples.count)),
                "hits_found": .number(Double(hits.count)),
                "unique_features_hit": .number(Double(uniqueFeatures.count))
            ]

            let jsonSamples: [JSONValue] = samples.map { entry in
                var obj: [String: JSONValue] = [
                    "label": .string(entry.label),
                    "point": .array([
                        .number(RenderingSupport.round2(Double(entry.point.x))),
                        .number(RenderingSupport.round2(Double(entry.point.y)))
                    ])
                ]
                if let hit = entry.hit {
                    obj["hit"] = .bool(true)
                    obj["feature"] = .string(hit.feature)
                    obj["face_index"] = .number(Double(hit.faceIndex))
                    obj["world"] = .array([
                        .number(RenderingSupport.round2(Double(hit.worldCoordinates.x))),
                        .number(RenderingSupport.round2(Double(hit.worldCoordinates.y))),
                        .number(RenderingSupport.round2(Double(hit.worldCoordinates.z)))
                    ])
                    obj["local"] = .array([
                        .number(RenderingSupport.round2(Double(hit.localCoordinates.x))),
                        .number(RenderingSupport.round2(Double(hit.localCoordinates.y))),
                        .number(RenderingSupport.round2(Double(hit.localCoordinates.z)))
                    ])
                } else {
                    obj["hit"] = .bool(false)
                }
                return .object(obj)
            }

            let passed = !hits.isEmpty
            span.end(passed ? "pass: \(hits.count)/\(samples.count) hits" : "fail: 0 hits")
            return ExperimentResult(
                id: id,
                question: question,
                status: passed ? .pass : .fail,
                durationMs: elapsedMs(since: start),
                metrics: metrics,
                samples: jsonSamples,
                notes: passed ? "project=\(design.projectID)" : "No hitTest hits on \(design.projectID)"
            )
        } catch {
            span.end("fail: \(error.localizedDescription)")
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                notes: error.localizedDescription
            )
        }
    }

    @MainActor
    private func runPickProbe(design: DecodedDesignView) -> [PickSampleEntry] {
        let size = CGSize(width: 400, height: 400)
        let viewer = DesignViewer(frame: CGRect(origin: .zero, size: size))
        viewer.load(design: design)
        _ = viewer.scnView.snapshot()

        let cx = size.width * 0.5
        let cy = size.height * 0.5
        let dx = size.width * 0.1
        let dy = size.height * 0.1

        let probes: [(String, CGPoint)] = [
            ("centre", CGPoint(x: cx, y: cy)),
            ("left", CGPoint(x: cx - dx, y: cy)),
            ("right", CGPoint(x: cx + dx, y: cy)),
            ("up", CGPoint(x: cx, y: cy - dy)),
            ("down", CGPoint(x: cx, y: cy + dy))
        ]

        return probes.map { label, pt in
            PickSampleEntry(label: label, point: pt, hit: viewer.hitTestFeature(at: pt))
        }
    }

    private func elapsedMs(since start: CFAbsoluteTime) -> Int {
        max(0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
    }
}

private struct PickSampleEntry {
    let label: String
    let point: CGPoint
    let hit: DesignHitResult?
}

// MARK: - 5. pen-pointer

struct PenPointerExperiment: Experiment {
    let id = "pen-pointer"
    let question = "On the real viewer: hover count and latency over 5 s, tap-to-select, 3 s orbit drag, and squeeze tool toggle?"
    let needs: Set<ExperimentNeed> = [.engine, .design, .pen, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let start = CFAbsoluteTimeGetCurrent()

        #if !os(iOS) || targetEnvironment(simulator)
        span.end("skipped: simulator or non-iOS")
        return ExperimentResult(
            id: id,
            question: question,
            status: .skipped,
            durationMs: 0,
            notes: "needs pen and hand"
        )
        #else
        guard let engine else {
            span.end("skipped: no engine")
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        do {
            guard let projectID = try await DesignViewLoader.findProjectID(
                preferredNames: ["bin", "gridfinity"],
                fallbackToFirst: true,
                engine: engine
            ) else {
                span.end("skipped: no bin design")
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: start),
                    notes: "no bin design"
                )
            }

            let design = try await DesignViewLoader.load(projectID: projectID, engine: engine)
            let result = await presentAndCapture(design: design, start: start)
            span.end("status=\(result.status.rawValue)")
            return result
        } catch {
            span.end("fail: \(error.localizedDescription)")
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                notes: error.localizedDescription
            )
        }
        #endif
    }

    #if os(iOS)
    @MainActor
    private func presentAndCapture(design: DecodedDesignView, start: CFAbsoluteTime) async -> ExperimentResult {
        guard UIDevice.current.userInterfaceIdiom == .pad,
              let presenter = topViewController() else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs(since: start),
                notes: "needs pen and hand"
            )
        }

        return await withCheckedContinuation { continuation in
            var hasResumed = false
            let finish: (ExperimentResult) -> Void = { result in
                guard !hasResumed else { return }
                hasResumed = true
                continuation.resume(returning: result)
            }

            weak var presentedController: UIViewController?
            let controller = PenPointerViewController(
                experimentID: id,
                question: question,
                design: design,
                onResult: { result in
                    if let presented = presentedController, presented.presentingViewController != nil {
                        presented.dismiss(animated: true) {
                            finish(result)
                        }
                    } else {
                        finish(result)
                    }
                }
            )
            presentedController = controller
            controller.modalPresentationStyle = .fullScreen
            presenter.present(controller, animated: true)
        }
    }

    @MainActor
    private func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = activeScene?.windows.first { $0.isKeyWindow } ?? activeScene?.windows.first
        guard var top = window?.rootViewController else {
            return nil
        }
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }
    #endif

    private func elapsedMs(since start: CFAbsoluteTime) -> Int {
        max(0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
    }
}

#if os(iOS)
private final class PenPointerViewController: UIViewController {
    private let experimentID: String
    private let question: String
    private let design: DecodedDesignView
    private let onResult: (ExperimentResult) -> Void

    private let viewer = DesignViewer(frame: .zero)
    private let pointer = PenPointer()
    private let statusLabel = UILabel()
    private let startedAt = CFAbsoluteTimeGetCurrent()
    private var didFinish = false

    init(
        experimentID: String,
        question: String,
        design: DecodedDesignView,
        onResult: @escaping (ExperimentResult) -> Void
    ) {
        self.experimentID = experimentID
        self.question = question
        self.design = design
        self.onResult = onResult
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let titleLabel = UILabel()
        titleLabel.text = "\(experimentID) (\(design.projectID))"
        titleLabel.font = .preferredFont(forTextStyle: .headline)

        let skipButton = UIButton(type: .system)
        skipButton.setTitle("Skip (needs pen & hand)", for: .normal)
        skipButton.addTarget(self, action: #selector(skipTapped), for: .touchUpInside)

        let doneButton = UIButton(type: .system)
        doneButton.setTitle("Done", for: .normal)
        doneButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        doneButton.addTarget(self, action: #selector(doneTapped), for: .touchUpInside)

        let headerRow = UIStackView(arrangedSubviews: [titleLabel, UIView(), skipButton, doneButton])
        headerRow.axis = .horizontal
        headerRow.spacing = 16
        headerRow.alignment = .center

        let instructionLabel = UILabel()
        instructionLabel.text = "1. Hover Pencil over model for 5 s.  2. Tap a feature with Pencil to select.  3. Drag for 3 s to orbit.  4. Squeeze or double-tap Pencil to switch tool, then tap Done."
        instructionLabel.font = .preferredFont(forTextStyle: .body)
        instructionLabel.numberOfLines = 0

        statusLabel.text = "Waiting for Apple Pencil..."
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0

        viewer.layer.cornerRadius = 12
        viewer.clipsToBounds = true
        viewer.load(design: design)
        viewer.scnView.isPlaying = true

        pointer.onStateChanged = { [weak self] m in
            self?.updateStatus(metrics: m)
        }
        pointer.attach(to: viewer)

        let stack = UIStackView(arrangedSubviews: [headerRow, instructionLabel, statusLabel, viewer])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12)
        ])
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        pointer.detach()
        viewer.scnView.isPlaying = false
    }

    private func updateStatus(metrics m: PenPointerMetrics) {
        let selected = m.selectedFeature ?? "none"
        let lat = m.hoverLatencyMedianMs.map { String(format: "%.2f ms", $0) } ?? "n/a"
        statusLabel.text = "hover=\(m.hoverCount) (med \(lat))  tap=\(m.tapCount) (selected=\(selected))  orbit=\(m.orbitEventCount) (\(String(format: "%.1fs", m.orbitDurationSeconds)))  squeeze=\(m.squeezeCount)  doubleTap=\(m.doubleTapCount)  tool=\(m.currentTool.rawValue)"
    }

    @objc private func doneTapped() {
        guard !didFinish else { return }
        didFinish = true
        let m = pointer.snapshotMetrics()
        pointer.detach()
        viewer.scnView.isPlaying = false

        let durationMs = max(0, Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0))
        var metrics: [String: JSONValue] = [
            "hover_count": .number(Double(m.hoverCount)),
            "tap_count": .number(Double(m.tapCount)),
            "orbit_event_count": .number(Double(m.orbitEventCount)),
            "orbit_duration_s": .number(RenderingSupport.round2(m.orbitDurationSeconds)),
            "squeeze_count": .number(Double(m.squeezeCount)),
            "double_tap_count": .number(Double(m.doubleTapCount)),
            "tool_switches": .number(Double(m.toolSwitches)),
            "current_tool": .string(m.currentTool.rawValue),
            "prefers_pencil_only_drawing": .bool(m.prefersPencilOnlyDrawing),
            "hover_latency_samples": .number(Double(m.hoverLatencySampleCount))
        ]
        if let selected = m.selectedFeature {
            metrics["selected_feature"] = .string(selected)
        }
        if let zMin = m.zOffsetMin {
            metrics["z_offset_min"] = .number(RenderingSupport.round2(zMin))
        }
        if let zMax = m.zOffsetMax {
            metrics["z_offset_max"] = .number(RenderingSupport.round2(zMax))
        }
        if let median = m.hoverLatencyMedianMs {
            metrics["hover_to_highlight_median_ms"] = .number(RenderingSupport.round2(median))
        }
        if let p95 = m.hoverLatencyP95Ms {
            metrics["hover_to_highlight_p95_ms"] = .number(RenderingSupport.round2(p95))
        }
        if let maxLat = m.hoverLatencyMaxMs {
            metrics["hover_to_highlight_max_ms"] = .number(RenderingSupport.round2(maxLat))
        }

        let hadInteraction = m.hoverCount > 0 || m.tapCount > 0 || m.orbitEventCount > 0 || m.toolSwitches > 0
        let result = ExperimentResult(
            id: experimentID,
            question: question,
            status: hadInteraction ? .pass : .fail,
            durationMs: durationMs,
            metrics: metrics,
            samples: [
                .object([
                    "project": .string(design.projectID),
                    "tool": .string(m.currentTool.rawValue),
                    "selected_feature": m.selectedFeature.map { .string($0) } ?? .null
                ])
            ],
            notes: hadInteraction ? "project=\(design.projectID)" : "No pen or orbit events recorded"
        )
        onResult(result)
    }

    @objc private func skipTapped() {
        guard !didFinish else { return }
        didFinish = true
        pointer.detach()
        viewer.scnView.isPlaying = false
        onResult(ExperimentResult(
            id: experimentID,
            question: question,
            status: .skipped,
            durationMs: 0,
            notes: "needs pen and hand"
        ))
    }
}
#endif

// MARK: - 6. camera

struct CameraViewsExperiment: Experiment {
    let id = "camera"
    let question = "How long does switching to front, top, and isometric named views take to the first rendered frame?"
    let needs: Set<ExperimentNeed> = [.engine, .design]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let start = CFAbsoluteTimeGetCurrent()

        guard let engine else {
            span.end("skipped: no engine")
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        do {
            guard let projectID = try await DesignViewLoader.findProjectID(
                preferredNames: ["bin", "gridfinity"],
                fallbackToFirst: true,
                engine: engine
            ) else {
                span.end("skipped: no bin design")
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: start),
                    notes: "no bin design"
                )
            }

            let design = try await DesignViewLoader.load(projectID: projectID, engine: engine)
            let outcome = await runCameraViewsProbe(design: design)
            let elapsed = elapsedMs(since: start)

            switch outcome {
            case .failure(let message):
                span.end("fail: \(message)")
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .fail,
                    durationMs: elapsed,
                    notes: message
                )
            case .success(let timings):
                var metrics: [String: JSONValue] = [:]
                var samples: [JSONValue] = []
                for entry in timings {
                    metrics["\(entry.view.rawValue)_first_frame_ms"] = .number(RenderingSupport.round2(entry.firstFrameMs))
                    samples.append(.object([
                        "view": .string(entry.view.rawValue),
                        "first_frame_ms": .number(RenderingSupport.round2(entry.firstFrameMs))
                    ]))
                }
                span.end("pass: \(design.projectID)")
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .pass,
                    durationMs: elapsed,
                    metrics: metrics,
                    samples: samples,
                    notes: "project=\(design.projectID)"
                )
            }
        } catch {
            span.end("fail: \(error.localizedDescription)")
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                notes: error.localizedDescription
            )
        }
    }

    @MainActor
    private func runCameraViewsProbe(design: DecodedDesignView) async -> CameraProbeOutcome {
        guard let host = RenderingSupport.makeOverlayHost() else {
            return .failure("No active UIWindowScene")
        }
        defer { RenderingSupport.tearDownOverlayHost(host.window) }

        let viewer = DesignViewer(frame: host.rootView.bounds)
        viewer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        viewer.load(design: design)
        viewer.scnView.isPlaying = true

        let waiter = NextFrameWaiter()
        viewer.scnView.delegate = waiter
        host.rootView.addSubview(viewer)

        // Ensure the initial frame renders before timing view switches.
        _ = await waiter.waitForNextRender(timeoutSeconds: 2.0)

        var timings: [CameraViewTiming] = []
        for view in NamedCameraView.allCases {
            let t0 = CACurrentMediaTime()
            viewer.setNamedView(view)
            viewer.scnView.setNeedsDisplay()
            guard let renderedAt = await waiter.waitForNextRender(timeoutSeconds: 2.0) else {
                viewer.scnView.delegate = nil
                viewer.scnView.isPlaying = false
                viewer.removeFromSuperview()
                return .failure("Timed out waiting for rendered frame on \(view.rawValue) view")
            }
            let ms = max(0.0, (renderedAt - t0) * 1000.0)
            timings.append(CameraViewTiming(view: view, firstFrameMs: ms))
        }

        viewer.scnView.delegate = nil
        viewer.scnView.isPlaying = false
        viewer.removeFromSuperview()
        return .success(timings)
    }

    private func elapsedMs(since start: CFAbsoluteTime) -> Int {
        max(0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
    }
}

private struct CameraViewTiming {
    let view: NamedCameraView
    let firstFrameMs: Double
}

private enum CameraProbeOutcome {
    case success([CameraViewTiming])
    case failure(String)
}

private final class NextFrameWaiter: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CFTimeInterval?, Never>?
    private var timeoutWorkItem: DispatchWorkItem?

    @MainActor
    func waitForNextRender(timeoutSeconds: TimeInterval) async -> CFTimeInterval? {
        await withCheckedContinuation { cont in
            lock.lock()
            continuation = cont
            let item = DispatchWorkItem { [weak self] in
                self?.complete(with: nil)
            }
            timeoutWorkItem = item
            lock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: item)
        }
    }

    private func complete(with timestamp: CFTimeInterval?) {
        lock.lock()
        let cont = continuation
        let item = timeoutWorkItem
        continuation = nil
        timeoutWorkItem = nil
        lock.unlock()

        item?.cancel()
        cont?.resume(returning: timestamp)
    }

    func renderer(
        _ renderer: SCNSceneRenderer,
        didRenderScene scene: SCNScene,
        atTime time: TimeInterval
    ) {
        complete(with: CACurrentMediaTime())
    }
}
