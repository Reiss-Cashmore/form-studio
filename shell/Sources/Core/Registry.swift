import Foundation

/// Ordered catalogue of probe experiments. Adding a new experiment is a one-line addition to `all`.
enum Registry {
    static let all: [Experiment] = [
        ReportRoundTripExperiment(),
        GeometryDecodeExperiment(),
        DNSExperiment(),
        TLSExperiment(),
        PairExperiment(),
        KeychainExperiment(),
        StudioDecodeExperiment(),
        ViewDecodeExperiment(),
        DownloadExperiment(),
        ApproveGuardExperiment(),
        BackgroundPollingExperiment(),
        LongJobExperiment(),
        SceneKitRenderExperiment(target: .synthetic(id: "render-scenekit-1m", triangles: 1_000_000, label: "1M")),
        SceneKitRenderExperiment(target: .synthetic(id: "render-scenekit-2m", triangles: 2_000_000, label: "2M")),
        SceneKitRenderExperiment(target: .synthetic(id: "render-scenekit-5m", triangles: 5_000_000, label: "5M")),
        SceneKitRenderExperiment(target: .realView),
        RealityKitRenderExperiment(target: .synthetic(id: "render-realitykit-1m", triangles: 1_000_000, label: "1M")),
        RealityKitRenderExperiment(target: .synthetic(id: "render-realitykit-2m", triangles: 2_000_000, label: "2M")),
        RealityKitRenderExperiment(target: .synthetic(id: "render-realitykit-5m", triangles: 5_000_000, label: "5M")),
        RealityKitRenderExperiment(target: .realView),
        MetalRenderExperiment(target: .synthetic(id: "render-metal-1m", triangles: 1_000_000, label: "1M")),
        MetalRenderExperiment(target: .synthetic(id: "render-metal-2m", triangles: 2_000_000, label: "2M")),
        MetalRenderExperiment(target: .synthetic(id: "render-metal-5m", triangles: 5_000_000, label: "5M")),
        MetalRenderExperiment(target: .realView),
        WebRenderExperiment(),
        ShaderExperiment(),
        PickExperiment(),
        PenHoverExperiment(),
        PenSamplingExperiment(),
        PenPalmExperiment(),
        PenLatencyExperiment(),
        ListScrollExperiment(),
        CollectionScrollExperiment(),
        MarkdownExperiment(),
        LayoutExperiment(),
        DisplayExperiment(),
        KeyboardExperiment(),
        ShareExperiment(),
        TrustStoreExperiment(),
        TLSDetailExperiment(),
        H3Experiment(),
        PairDetailExperiment(),
        ResolveExperiment(),
        RealViewerExperiment(target: .bin),
        RealViewerExperiment(target: .coupon),
        OverlaysExperiment(),
        PickRealExperiment(),
        PenPointerExperiment(),
        CameraViewsExperiment(),
        TalkFlowExperiment(),
        ChecksFlowExperiment(),
        OutputsFlowExperiment(),
        UploadFlowExperiment(),
        RunFlowExperiment(),
        RevisionsFlowExperiment(),
        ApproveReleaseFlowExperiment(),
        KeyShortcutsExperiment(),
        SplitViewExperiment(),
        FilesInExperiment(),
        PasteboardExperiment(),
        NotificationsExperiment(),
        RelaunchExperiment(),
        PromotionExperiment(),
        PencilSqueezeExperiment(),
        TextInputExperiment(),
    ]
}

/// Logic-only experiment verifying that the harness assembles, round-trips, and summarizes a Report.
struct ReportRoundTripExperiment: Experiment {
    let id = "report"
    let question = "Does the harness assemble and round-trip a report?"
    let needs: Set<ExperimentNeed> = [.nothing, .cloud]

    func run(engine: Engine?) async -> ExperimentResult {
        let start = Date()
        do {
            let sampleResult = ExperimentResult(
                id: "sample",
                question: "Sample round-trip row",
                status: .pass,
                durationMs: 1,
                metrics: ["count": .number(1), "ok": .bool(true)],
                samples: [.string("ok")],
                notes: "synthetic"
            )
            let original = await Report.current(name: "roundtrip-check", results: [sampleResult])
            let encoded = try original.jsonData(prettyPrinted: false)
            let decoded = try Report.fromJSONData(encoded)
            let summary = decoded.markdownSummary()
            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))

            guard decoded == original, !summary.isEmpty else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .fail,
                    durationMs: elapsedMs,
                    metrics: ["json_bytes": .number(Double(encoded.count))],
                    samples: [],
                    notes: "Decoded report did not equal original or summary was empty"
                )
            }

            return ExperimentResult(
                id: id,
                question: question,
                status: .pass,
                durationMs: elapsedMs,
                metrics: [
                    "json_bytes": .number(Double(encoded.count)),
                    "summary_chars": .number(Double(summary.count))
                ],
                samples: [.string(summary)],
                notes: ""
            )
        } catch {
            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs,
                metrics: [:],
                samples: [],
                notes: error.localizedDescription
            )
        }
    }
}
