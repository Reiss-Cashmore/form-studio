#if os(iOS)
import QuartzCore
import UIKit

enum PenPointerTool: String, CaseIterable, Identifiable, Sendable {
    case select
    case orbit
    case measure
    case feature

    var id: String { rawValue }

    var label: String {
        switch self {
        case .select:
            return "Select"
        case .orbit:
            return "Orbit"
        case .measure:
            return "Measure"
        case .feature:
            return "Feature"
        }
    }

    var systemImage: String {
        switch self {
        case .select:
            return "pencil.tip"
        case .orbit:
            return "rotate.3d"
        case .measure:
            return "ruler"
        case .feature:
            return "wand.and.stars"
        }
    }

    mutating func toggle() {
        self = (self == .select) ? .orbit : .select
    }
}

struct PencilSqueezeState: Equatable, Sendable {
    var isVisible: Bool = false
    var isHeld: Bool = false
    var anchor: CGPoint? = nil
    var hoverLocation: CGPoint? = nil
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

/// Pen-as-pointer controller for `DesignViewer` (hover highlight, unified `.pencil` tap dispatch,
/// finger-always-orbits vs pencil-pan/gizmo arbitration, and Pencil Pro squeeze/double-tap tool switch).
@MainActor
final class PenPointer: NSObject, UIGestureRecognizerDelegate, UIPencilInteractionDelegate {
    private static let maxLatencySamples = 500

    private weak var viewer: DesignViewer?
    private var hoverRecognizer: UIHoverGestureRecognizer?
    private var tapRecognizer: UITapGestureRecognizer?
    private var fingerPanRecognizer: UIPanGestureRecognizer?
    private var pencilPanRecognizer: UIPanGestureRecognizer?
    private var pencilInteraction: UIPencilInteraction?
    private var displayLink: CADisplayLink?

    private(set) var currentTool: PenPointerTool = .select
    private(set) var selectedFeature: String?
    private(set) var hoveredFeature: String?
    private(set) var lastHoverLocation: CGPoint?
    private(set) var squeezeState = PencilSqueezeState()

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
    var onHoverHit: ((DesignHitResult?, CGPoint?) -> Void)?
    var onPencilTap: ((CGPoint, DesignHitResult?) -> Void)?
    var onMeasureTap: ((CGPoint, DesignHitResult?) -> Void)?
    var onSqueezeStateChanged: ((PencilSqueezeState) -> Void)?
    var shouldYieldToGizmo: ((CGPoint) -> Bool)?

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

        let fingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleOrbitPan(_:)))
        fingerPan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        fingerPan.delegate = self
        scnView.addGestureRecognizer(fingerPan)
        fingerPanRecognizer = fingerPan

        let pencilPan = UIPanGestureRecognizer(target: self, action: #selector(handleOrbitPan(_:)))
        pencilPan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        pencilPan.maximumNumberOfTouches = 1
        pencilPan.delegate = self
        scnView.addGestureRecognizer(pencilPan)
        pencilPanRecognizer = pencilPan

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

    func dismissSqueezePalette() {
        guard squeezeState.isVisible || squeezeState.isHeld else { return }
        squeezeState.isHeld = false
        squeezeState.isVisible = false
        onSqueezeStateChanged?(squeezeState)
    }

    func detach() {
        displayLink?.invalidate()
        displayLink = nil

        if let scnView = viewer?.scnView {
            if let hoverRecognizer { scnView.removeGestureRecognizer(hoverRecognizer) }
            if let tapRecognizer { scnView.removeGestureRecognizer(tapRecognizer) }
            if let fingerPanRecognizer { scnView.removeGestureRecognizer(fingerPanRecognizer) }
            if let pencilPanRecognizer { scnView.removeGestureRecognizer(pencilPanRecognizer) }
            if let pencilInteraction { scnView.removeInteraction(pencilInteraction) }
        }
        viewer?.builtInOrbitEnabled = true
        hoverRecognizer = nil
        tapRecognizer = nil
        fingerPanRecognizer = nil
        pencilPanRecognizer = nil
        pencilInteraction = nil
        lastHoverLocation = nil
        squeezeState = PencilSqueezeState()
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

    // MARK: - UIGestureRecognizerDelegate

    nonisolated func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        MainActor.assumeIsolated {
            if gestureRecognizer === pencilPanRecognizer {
                guard currentTool == .orbit else { return false }
                if let viewer, let shouldYieldToGizmo {
                    let point = gestureRecognizer.location(in: viewer.scnView)
                    if shouldYieldToGizmo(point) {
                        return false
                    }
                }
                return true
            }
            return true
        }
    }

    nonisolated func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        MainActor.assumeIsolated {
            // Finger pan (.direct) always stays independent so the user can orbit while dragging a gizmo with Pencil.
            if gestureRecognizer === fingerPanRecognizer,
               let otherPan = otherGestureRecognizer as? UIPanGestureRecognizer,
               otherPan !== pencilPanRecognizer {
                let pencilRaw = NSNumber(value: UITouch.TouchType.pencil.rawValue)
                return otherPan.allowedTouchTypes.contains(pencilRaw)
            }
            return false
        }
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
            lastHoverLocation = point
            if squeezeState.isVisible {
                squeezeState.hoverLocation = point
                onSqueezeStateChanged?(squeezeState)
            }
            let hit = viewer.hitTestFeature(at: point)
            hoveredFeature = hit?.feature
            if let onHoverHit {
                onHoverHit(hit, point)
            } else if let hoveredFeature {
                viewer.highlight(feature: hoveredFeature, color: .systemOrange)
            } else {
                viewer.highlight(feature: selectedFeature, color: .systemBlue)
            }
            pendingHoverTimestamps.append(now)
            notifyStateChanged()
        case .ended, .cancelled:
            hoveredFeature = nil
            lastHoverLocation = nil
            if squeezeState.isVisible {
                squeezeState.hoverLocation = nil
                onSqueezeStateChanged?(squeezeState)
            }
            if let onHoverHit {
                onHoverHit(nil, nil)
            } else {
                viewer.highlight(feature: selectedFeature, color: .systemBlue)
            }
            notifyStateChanged()
        default:
            break
        }
    }

    @objc private func handlePencilTap(_ recognizer: UITapGestureRecognizer) {
        guard let viewer, recognizer.state == .ended else { return }
        tapCount += 1
        let point = recognizer.location(in: viewer.scnView)
        let hit = viewer.hitTestFeature(at: point)

        switch currentTool {
        case .select, .feature:
            if let onPencilTap {
                onPencilTap(point, hit)
            } else if let hit {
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
        case .measure:
            onMeasureTap?(point, hit)
        case .orbit:
            ProbeLog.shared.log("pen-pointer", "Pencil tap ignored in orbit mode")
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

    nonisolated func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        MainActor.assumeIsolated {
            doubleTapCount += 1
            switchTool(source: "double_tap_legacy")
        }
    }

    @available(iOS 17.5, *)
    nonisolated func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        MainActor.assumeIsolated {
            doubleTapCount += 1
            switchTool(source: "double_tap")
        }
    }

    @available(iOS 17.5, *)
    nonisolated func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        MainActor.assumeIsolated {
            handleSqueezePhase(squeeze.phase)
        }
    }

    @available(iOS 17.5, *)
    private func handleSqueezePhase(_ phase: UIPencilInteraction.Squeeze.Phase) {
        switch phase {
        case .began:
            squeezeState = PencilSqueezeState(
                isVisible: true,
                isHeld: true,
                anchor: lastHoverLocation,
                hoverLocation: lastHoverLocation
            )
            onSqueezeStateChanged?(squeezeState)
        case .changed:
            if !squeezeState.isVisible {
                squeezeState.anchor = lastHoverLocation
            }
            squeezeState.isVisible = true
            squeezeState.isHeld = true
            squeezeState.hoverLocation = lastHoverLocation
            onSqueezeStateChanged?(squeezeState)
        case .ended:
            squeezeCount += 1
            squeezeState.isHeld = false
            squeezeState.hoverLocation = lastHoverLocation
            onSqueezeStateChanged?(squeezeState)
            ProbeLog.shared.log("pen-pointer", "Pencil squeeze ended -> radial tool palette")
            notifyStateChanged()
        case .cancelled:
            squeezeState.isHeld = false
            squeezeState.isVisible = false
            onSqueezeStateChanged?(squeezeState)
        @unknown default:
            break
        }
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
