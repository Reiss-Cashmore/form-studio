import Foundation

/// All A3 renderer bake-off experiments, grouped for convenience or individual registration in `Registry.all`.
enum RendererExperiments {
    static let all: [Experiment] = [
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
    ]
}
