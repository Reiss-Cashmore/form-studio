#if os(iOS)
import QuartzCore
import UIKit

enum PenPointerTool: String, Sendable {
    case select
    case orbit

    mutating func toggle() {
        self = (self == .select) ? .orbit : .select
    }
}

struct PenPointerMetrics: Sendable {
    let hoverCount: Int
    let tapCount: Int
    let orbitEventCount: Int
    let orbitDurationSeconds: Double
    let squeezeCount: Int
    let doubleTapCount: Int
    let toolSwitches: Int
    let currentTool: PenPointerTool
    let selectedFeature: String?
    let zOffsetMin: Double?
    let zOffsetMax: Double?
    let hoverLatencyMedianMs: Double?
    let hoverLatencyP95Ms: Double?
    let hoverLatencyMaxMs: Double?
    let hoverLatencySampleCount: Int
    let prefersPencilOnlyDrawing: Bool
}

/// Pen-as-pointer controller for `DesignViewer` (D10: hover highlight, pencil tap select, pan orbit, squeeze/double-tap tool switch).
@MainActor
final class PenPointer: NSObject, UIPencilInteractionDelegate {
    private static let maxLatencySamples = 500

    private weak var viewer: DesignViewer?
    private var hoverRecognizer: UIHoverGestureRecognizer?
    private var tapRecognizer: UITapGestureRecognizer?
    private var panRecognizer: UIPanGestureRecognizer?
    private var pencilInteraction: UIPencilInteraction?
    private var displayLink: CADisplayLink?

    private(set) var currentTool: PenPointerTool = .select
    private(set) var selectedFeature: String?
    private(set) var hoveredFeature: String?

    private var hoverCount = 0
    private var tapCount = 0
    private var orbitEventCount = 0
    private var orbitActiveStart: CFTimeInterval?
    private var orbitAccumulatedSeconds: Double = 0
    private var squeezeCount = 0
    private var doubleTapCount = 0
    private var toolSwitches = 0

    private var zOffsetMin: Double?
    private var zOffsetMax: Double?

    private var pendingHoverTimestamps: [CFTimeInterval] = []
    private var hoverLatenciesMs: [Double] = []

    var onStateChanged: ((PenPointerMetrics) -> Void)?

    func attach(to viewer: DesignViewer) {
        detach()
        self.viewer = viewer
        viewer.builtInOrbitEnabled = false

        let scnView = viewer.scnView

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        scnView.addGestureRecognizer(hover)
        hoverRecognizer = hover

        let tap = UITapGestureRecognizer(target: self, action: #selector(handlePencilTap(_:)))
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        scnView.addGestureRecognizer(tap)
        tapRecognizer = tap

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleOrbitPan(_:)))
        pan.allowedTouchTypes = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.pencil.rawValue)
        ]
        scnView.addGestureRecognizer(pan)
        panRecognizer = pan

        let interaction = UIPencilInteraction()
        interaction.delegate = self
        scnView.addInteraction(interaction)
        pencilInteraction = interaction

        let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link

        notifyStateChanged()
    }

    func setTool(_ tool: PenPointerTool) {
        guard currentTool != tool else { return }
        currentTool = tool
        toolSwitches += 1
        ProbeLog.shared.log("pen-pointer", "Tool switched via UI -> \(currentTool.rawValue)")
        notifyStateChanged()
    }

    func syncSelectedFeature(_ feature: String?) {
        selectedFeature = feature
    }

    func syncTool(_ tool: PenPointerTool) {
        guard currentTool != tool else { return }
        currentTool = tool
        toolSwitches += 1
        ProbeLog.shared.log("pen-pointer", "Tool synced via UI -> \(currentTool.rawValue)")
    }

    func detach() {
        displayLink?.invalidate()
        displayLink = nil

        if let scnView = viewer?.scnView {
            if let hoverRecognizer { scnView.removeGestureRecognizer(hoverRecognizer) }
            if let tapRecognizer { scnView.removeGestureRecognizer(tapRecognizer) }
            if let panRecognizer { scnView.removeGestureRecognizer(panRecognizer) }
            if let pencilInteraction { scnView.removeInteraction(pencilInteraction) }
        }
        viewer?.builtInOrbitEnabled = true
        hoverRecognizer = nil
        tapRecognizer = nil
        panRecognizer = nil
        pencilInteraction = nil
        viewer = nil
    }

    func snapshotMetrics() -> PenPointerMetrics {
        let sorted = hoverLatenciesMs.sorted()
        let median: Double? = sorted.isEmpty ? nil : sorted[sorted.count / 2]
        let p95: Double? = sorted.isEmpty ? nil : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let maxLat: Double? = sorted.last

        return PenPointerMetrics(
            hoverCount: hoverCount,
            tapCount: tapCount,
            orbitEventCount: orbitEventCount,
            orbitDurationSeconds: orbitAccumulatedSeconds,
            squeezeCount: squeezeCount,
            doubleTapCount: doubleTapCount,
            toolSwitches: toolSwitches,
            currentTool: currentTool,
            selectedFeature: selectedFeature,
            zOffsetMin: zOffsetMin,
            zOffsetMax: zOffsetMax,
            hoverLatencyMedianMs: median,
            hoverLatencyP95Ms: p95,
            hoverLatencyMaxMs: maxLat,
            hoverLatencySampleCount: hoverLatenciesMs.count,
            prefersPencilOnlyDrawing: UIPencilInteraction.prefersPencilOnlyDrawing
        )
    }

    // MARK: - Gesture Handlers

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        guard let viewer else { return }
        let now = CACurrentMediaTime()

        if #available(iOS 16.4, *) {
            let z = Double(recognizer.zOffset)
            zOffsetMin = zOffsetMin.map { min($0, z) } ?? z
            zOffsetMax = zOffsetMax.map { max($0, z) } ?? z
        }

        switch recognizer.state {
        case .began, .changed:
            hoverCount += 1
            let point = recognizer.location(in: viewer.scnView)
            let hit = viewer.hitTestFeature(at: point)
            hoveredFeature = hit?.feature
            if let hoveredFeature {
                viewer.highlight(feature: hoveredFeature, color: .systemOrange)
            } else {
                viewer.highlight(feature: selectedFeature, color: .systemBlue)
            }
            pendingHoverTimestamps.append(now)
            notifyStateChanged()
        case .ended, .cancelled:
            hoveredFeature = nil
            viewer.highlight(feature: selectedFeature, color: .systemBlue)
            notifyStateChanged()
        default:
            break
        }
    }

    @objc private func handlePencilTap(_ recognizer: UITapGestureRecognizer) {
        guard let viewer, recognizer.state == .ended else { return }
        tapCount += 1
        let point = recognizer.location(in: viewer.scnView)
        if let hit = viewer.hitTestFeature(at: point) {
            selectedFeature = hit.feature
            viewer.highlight(feature: hit.feature, color: .systemBlue)
            ProbeLog.shared.log(
                "pen-pointer",
                "Pencil tap selected feature=\(hit.feature) face=\(hit.faceIndex)"
            )
        } else {
            selectedFeature = nil
            viewer.highlight(feature: nil)
            ProbeLog.shared.log("pen-pointer", "Pencil tap missed mesh")
        }
        notifyStateChanged()
    }

    @objc private func handleOrbitPan(_ recognizer: UIPanGestureRecognizer) {
        guard let viewer else { return }
        let now = CACurrentMediaTime()

        switch recognizer.state {
        case .began:
            orbitActiveStart = now
            orbitEventCount += 1
        case .changed:
            orbitEventCount += 1
            let translation = recognizer.translation(in: viewer.scnView)
            viewer.orbitBy(deltaX: translation.x, deltaY: translation.y)
            recognizer.setTranslation(.zero, in: viewer.scnView)
            if let start = orbitActiveStart {
                orbitAccumulatedSeconds += max(0, now - start)
                orbitActiveStart = now
            }
            notifyStateChanged()
        case .ended, .cancelled:
            if let start = orbitActiveStart {
                orbitAccumulatedSeconds += max(0, now - start)
                orbitActiveStart = nil
            }
            notifyStateChanged()
        default:
            break
        }
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        guard !pendingHoverTimestamps.isEmpty else { return }
        let target = link.targetTimestamp
        for ts in pendingHoverTimestamps {
            let latencyMs = max(0.0, (target - ts) * 1000.0)
            if hoverLatenciesMs.count < Self.maxLatencySamples {
                hoverLatenciesMs.append(latencyMs)
            }
        }
        pendingHoverTimestamps.removeAll(keepingCapacity: true)
    }

    // MARK: - UIPencilInteractionDelegate

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        doubleTapCount += 1
        switchTool(source: "double_tap_legacy")
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        doubleTapCount += 1
        switchTool(source: "double_tap")
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended else { return }
        squeezeCount += 1
        switchTool(source: "squeeze")
    }

    private func switchTool(source: String) {
        currentTool.toggle()
        toolSwitches += 1
        ProbeLog.shared.log("pen-pointer", "Tool switched via \(source) -> \(currentTool.rawValue)")
        notifyStateChanged()
    }

    private func notifyStateChanged() {
        onStateChanged?(snapshotMetrics())
    }
}
#endif
