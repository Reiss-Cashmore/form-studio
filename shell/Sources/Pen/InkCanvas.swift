#if os(iOS)
import UIKit

enum PenProbeMode: Sendable {
    case hover
    case sampling
    case palm
    case latency
}

struct PenProbeOutcome: Sendable {
    let status: ExperimentStatus
    let durationMs: Int
    let metrics: [String: JSONValue]
    let samples: [JSONValue]
    let notes: String
}

/// UIView that records Apple Pencil hover, coalesced sampling, palm touches, and display-link ink latency.
final class InkCanvas: UIView {
    private static let recordDurationSeconds: TimeInterval = 5.0
    private static let maxStoredSamples = 200

    let mode: PenProbeMode
    var onComplete: ((PenProbeOutcome) -> Void)?
    var onStatusUpdate: ((String) -> Void)?

    private var didFinish = false
    private var recordingStartUptime: TimeInterval?
    private var completionTimer: Timer?

    // Ink trace rendering
    private var strokes: [[CGPoint]] = []
    private var currentStroke: [CGPoint] = []
    private var activePencilTouches: Set<ObjectIdentifier> = []

    // Hover state
    private var hoverRecognizer: UIHoverGestureRecognizer?
    private var hoverStartUptime: TimeInterval?
    private var hoverWindowEnded = false
    private var hoverEventCount = 0
    private var hoverRegionEnters = 0
    private var hoverRegionExits = 0
    private var lastHoverTimestamp: TimeInterval?
    private var hoverEndedBeforeTouch = false
    private var zOffsetMin: Double?
    private var zOffsetMax: Double?
    private var hoverSamples: [JSONValue] = []

    // Sampling state
    private var samplingCallbacks = 0
    private var coalescedTotal = 0
    private var coalescedPerCallbackMin: Int?
    private var coalescedPerCallbackMax: Int?
    private var forceMin: Double?
    private var forceMax: Double?
    private var maxPossibleForceSeen: Double?
    private var azimuthMin: Double?
    private var azimuthMax: Double?
    private var altitudeMin: Double?
    private var altitudeMax: Double?
    private var samplingSamples: [JSONValue] = []

    // Palm state
    private struct TrackedFingerTouch {
        let startTimestamp: TimeInterval
        var lastTimestamp: TimeInterval
        var initialMajorRadius: Double
        var maxMajorRadius: Double
        var moveCount: Int
        let pencilActiveAtStart: Bool
        var outcome: String?
    }

    private var trackedFingers: [ObjectIdentifier: TrackedFingerTouch] = [:]
    private var completedFingers: [TrackedFingerTouch] = []

    // Latency state
    private var displayLink: CADisplayLink?
    private var pendingTouchTimestamps: [TimeInterval] = []
    private var latencySamplesMs: [Double] = []
    private var latencyRawSamples: [JSONValue] = []

    init(mode: PenProbeMode) {
        self.mode = mode
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 12
        layer.borderWidth = 1
        layer.borderColor = UIColor.separator.cgColor

        if mode == .hover {
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
            addGestureRecognizer(hover)
            hoverRecognizer = hover
        }

        if mode == .latency {
            let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func invalidate() {
        completionTimer?.invalidate()
        completionTimer = nil
        displayLink?.invalidate()
        displayLink = nil
    }

    // MARK: - Drawing

    override func draw(_ rect: CGRect) {
        super.draw(rect)
        UIColor.systemBlue.setStroke()
        for stroke in strokes {
            drawPath(points: stroke)
        }
        drawPath(points: currentStroke)
    }

    private func drawPath(points: [CGPoint]) {
        guard points.count >= 2 else { return }
        let path = UIBezierPath()
        path.lineWidth = 2.5
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.move(to: points[0])
        for point in points.dropFirst() {
            path.addLine(to: point)
        }
        path.stroke()
    }

    // MARK: - Hover

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        guard !didFinish, mode == .hover else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let point = recognizer.location(in: self)

        let z = Double(recognizer.zOffset)
        let zOffsetValue: Double? = z
        zOffsetMin = zOffsetMin.map { min($0, z) } ?? z
        zOffsetMax = zOffsetMax.map { max($0, z) } ?? z

        switch recognizer.state {
        case .began:
            hoverRegionEnters += 1
            hoverEventCount += 1
            lastHoverTimestamp = now
            beginHoverTimerIfNeeded(now: now)
            appendHoverSample(event: "began", point: point, zOffset: zOffsetValue, uptime: now)
        case .changed:
            hoverEventCount += 1
            lastHoverTimestamp = now
            beginHoverTimerIfNeeded(now: now)
            appendHoverSample(event: "changed", point: point, zOffset: zOffsetValue, uptime: now)
        case .ended, .cancelled:
            hoverRegionExits += 1
            lastHoverTimestamp = now
            hoverEndedBeforeTouch = true
            appendHoverSample(
                event: recognizer.state == .ended ? "ended" : "cancelled",
                point: point,
                zOffset: zOffsetValue,
                uptime: now
            )
        default:
            break
        }
    }

    private func beginHoverTimerIfNeeded(now: TimeInterval) {
        guard hoverStartUptime == nil else { return }
        hoverStartUptime = now
        recordingStartUptime = now
        onStatusUpdate?("Hovering... keep Pencil above canvas for 5 s")
        completionTimer = Timer.scheduledTimer(withTimeInterval: Self.recordDurationSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hoverWindowEnded = true
                self.onStatusUpdate?("Hover recorded. Now touch the canvas with Apple Pencil.")
            }
        }
    }

    private func appendHoverSample(event: String, point: CGPoint, zOffset: Double?, uptime: TimeInterval) {
        guard hoverSamples.count < Self.maxStoredSamples else { return }
        var obj: [String: JSONValue] = [
            "event": .string(event),
            "x": .number(Double(point.x)),
            "y": .number(Double(point.y)),
            "t": .number(uptime)
        ]
        if let zOffset {
            obj["z_offset"] = .number(zOffset)
        }
        hoverSamples.append(.object(obj))
    }

    // MARK: - Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !didFinish else { return }
        let pencilTouches = touches.filter { $0.type == .pencil }
        let fingerTouches = touches.filter { $0.type == .direct }

        if mode != .palm && !fingerTouches.isEmpty {
            super.touchesBegan(fingerTouches, with: event)
        }

        for touch in pencilTouches {
            activePencilTouches.insert(ObjectIdentifier(touch))
            let loc = touch.location(in: self)
            currentStroke = [loc]
            setNeedsDisplay()

            if mode == .hover {
                if hoverWindowEnded {
                    finishHover(touchTimestamp: touch.timestamp)
                    return
                } else {
                    onStatusUpdate?("Hover for 5 s first, then touch.")
                }
            } else if mode == .sampling || mode == .palm || mode == .latency {
                beginStrokeTimerIfNeeded(now: touch.timestamp)
                if mode == .latency {
                    let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
                    for ct in coalesced {
                        pendingTouchTimestamps.append(ct.timestamp)
                    }
                }
            }
        }

        if mode == .palm {
            for touch in fingerTouches {
                let key = ObjectIdentifier(touch)
                trackedFingers[key] = TrackedFingerTouch(
                    startTimestamp: touch.timestamp,
                    lastTimestamp: touch.timestamp,
                    initialMajorRadius: Double(touch.majorRadius),
                    maxMajorRadius: Double(touch.majorRadius),
                    moveCount: 0,
                    pencilActiveAtStart: !activePencilTouches.isEmpty,
                    outcome: nil
                )
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !didFinish else { return }
        let pencilTouches = touches.filter { $0.type == .pencil }
        let fingerTouches = touches.filter { $0.type == .direct }

        if mode != .palm && !fingerTouches.isEmpty {
            super.touchesMoved(fingerTouches, with: event)
        }

        for touch in pencilTouches {
            let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
            for ct in coalesced {
                currentStroke.append(ct.location(in: self))
            }
            setNeedsDisplay()

            if mode == .sampling {
                beginStrokeTimerIfNeeded(now: touch.timestamp)
                recordSampling(coalesced: coalesced)
            } else if mode == .latency {
                beginStrokeTimerIfNeeded(now: touch.timestamp)
                for ct in coalesced {
                    pendingTouchTimestamps.append(ct.timestamp)
                }
            } else if mode == .palm {
                beginStrokeTimerIfNeeded(now: touch.timestamp)
            }
        }

        if mode == .palm {
            for touch in fingerTouches {
                let key = ObjectIdentifier(touch)
                if var entry = trackedFingers[key] {
                    entry.lastTimestamp = touch.timestamp
                    entry.maxMajorRadius = max(entry.maxMajorRadius, Double(touch.majorRadius))
                    entry.moveCount += 1
                    trackedFingers[key] = entry
                }
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let pencilTouches = touches.filter { $0.type == .pencil }
        let fingerTouches = touches.filter { $0.type == .direct }

        if mode != .palm && !fingerTouches.isEmpty {
            super.touchesEnded(fingerTouches, with: event)
        }

        for touch in pencilTouches {
            activePencilTouches.remove(ObjectIdentifier(touch))
            if !currentStroke.isEmpty {
                strokes.append(currentStroke)
                currentStroke = []
                setNeedsDisplay()
            }
        }

        if mode == .palm {
            for touch in fingerTouches {
                let key = ObjectIdentifier(touch)
                if var entry = trackedFingers.removeValue(forKey: key) {
                    entry.lastTimestamp = touch.timestamp
                    entry.maxMajorRadius = max(entry.maxMajorRadius, Double(touch.majorRadius))
                    entry.outcome = "ended"
                    completedFingers.append(entry)
                }
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        let pencilTouches = touches.filter { $0.type == .pencil }
        let fingerTouches = touches.filter { $0.type == .direct }

        if mode != .palm && !fingerTouches.isEmpty {
            super.touchesCancelled(fingerTouches, with: event)
        }

        for touch in pencilTouches {
            activePencilTouches.remove(ObjectIdentifier(touch))
            if !currentStroke.isEmpty {
                strokes.append(currentStroke)
                currentStroke = []
                setNeedsDisplay()
            }
        }

        if mode == .palm {
            for touch in fingerTouches {
                let key = ObjectIdentifier(touch)
                if var entry = trackedFingers.removeValue(forKey: key) {
                    entry.lastTimestamp = touch.timestamp
                    entry.maxMajorRadius = max(entry.maxMajorRadius, Double(touch.majorRadius))
                    entry.outcome = "cancelled"
                    completedFingers.append(entry)
                }
            }
        }
    }

    // MARK: - Recording & DisplayLink

    private func beginStrokeTimerIfNeeded(now: TimeInterval) {
        guard recordingStartUptime == nil else { return }
        recordingStartUptime = now
        onStatusUpdate?("Recording for 5 s...")
        completionTimer = Timer.scheduledTimer(withTimeInterval: Self.recordDurationSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.finishStrokeMode()
            }
        }
    }

    private func recordSampling(coalesced: [UITouch]) {
        samplingCallbacks += 1
        let count = coalesced.count
        coalescedTotal += count
        coalescedPerCallbackMin = coalescedPerCallbackMin.map { min($0, count) } ?? count
        coalescedPerCallbackMax = coalescedPerCallbackMax.map { max($0, count) } ?? count

        for ct in coalesced {
            let f = Double(ct.force)
            let mf = Double(ct.maximumPossibleForce)
            let az = Double(ct.azimuthAngle(in: self))
            let alt = Double(ct.altitudeAngle)

            forceMin = forceMin.map { min($0, f) } ?? f
            forceMax = forceMax.map { max($0, f) } ?? f
            maxPossibleForceSeen = maxPossibleForceSeen.map { max($0, mf) } ?? mf
            azimuthMin = azimuthMin.map { min($0, az) } ?? az
            azimuthMax = azimuthMax.map { max($0, az) } ?? az
            altitudeMin = altitudeMin.map { min($0, alt) } ?? alt
            altitudeMax = altitudeMax.map { max($0, alt) } ?? alt

            if samplingSamples.count < Self.maxStoredSamples {
                samplingSamples.append(.object([
                    "t": .number(ct.timestamp),
                    "coalesced_in_callback": .number(Double(count)),
                    "force": .number(f),
                    "max_force": .number(mf),
                    "azimuth_rad": .number(az),
                    "altitude_rad": .number(alt)
                ]))
            }
        }
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        guard !didFinish, mode == .latency, !pendingTouchTimestamps.isEmpty else { return }
        let frameTarget = link.targetTimestamp
        for t in pendingTouchTimestamps {
            let latencyMs = (frameTarget - t) * 1000.0
            latencySamplesMs.append(latencyMs)
            if latencyRawSamples.count < Self.maxStoredSamples {
                latencyRawSamples.append(.object([
                    "touch_timestamp": .number(t),
                    "frame_target_timestamp": .number(frameTarget),
                    "latency_ms": .number(latencyMs)
                ]))
            }
        }
        pendingTouchTimestamps.removeAll(keepingCapacity: true)
        setNeedsDisplay()
    }

    // MARK: - Finishers

    private func finishHover(touchTimestamp: TimeInterval) {
        guard !didFinish else { return }
        didFinish = true
        invalidate()

        let elapsedSec = max(0.001, (hoverStartUptime.map { ProcessInfo.processInfo.systemUptime - $0 }) ?? Self.recordDurationSeconds)
        let durationMs = Int(elapsedSec * 1000.0)
        let hoverPerSec = Double(hoverEventCount) / elapsedSec
        let handoffGapMs = lastHoverTimestamp.map { (touchTimestamp - $0) * 1000.0 }

        var metrics: [String: JSONValue] = [
            "hover_events_total": .number(Double(hoverEventCount)),
            "hover_events_per_sec": .number(hoverPerSec),
            "region_enters": .number(Double(hoverRegionEnters)),
            "region_exits": .number(Double(hoverRegionExits)),
            "hover_ended_before_touch": .bool(hoverEndedBeforeTouch),
            "handoff_gap_ms": handoffGapMs.map { .number($0) } ?? .null
        ]
        if let zOffsetMin, let zOffsetMax {
            metrics["z_offset_min"] = .number(zOffsetMin)
            metrics["z_offset_max"] = .number(zOffsetMax)
        } else {
            metrics["z_offset_min"] = .null
            metrics["z_offset_max"] = .null
        }

        let outcome = PenProbeOutcome(
            status: .pass,
            durationMs: durationMs,
            metrics: metrics,
            samples: hoverSamples,
            notes: Self.pencilPolicyNote()
        )
        onComplete?(outcome)
    }

    private func finishStrokeMode() {
        guard !didFinish else { return }
        didFinish = true
        invalidate()

        let elapsedSec = Self.recordDurationSeconds
        let durationMs = Int(elapsedSec * 1000.0)

        switch mode {
        case .hover:
            break
        case .sampling:
            let meanPerCallback = samplingCallbacks > 0 ? Double(coalescedTotal) / Double(samplingCallbacks) : 0.0
            let metrics: [String: JSONValue] = [
                "callbacks_total": .number(Double(samplingCallbacks)),
                "callbacks_per_sec": .number(Double(samplingCallbacks) / elapsedSec),
                "coalesced_total": .number(Double(coalescedTotal)),
                "coalesced_per_sec": .number(Double(coalescedTotal) / elapsedSec),
                "coalesced_per_callback_min": coalescedPerCallbackMin.map { .number(Double($0)) } ?? .null,
                "coalesced_per_callback_max": coalescedPerCallbackMax.map { .number(Double($0)) } ?? .null,
                "coalesced_per_callback_mean": .number(meanPerCallback),
                "force_min": forceMin.map { .number($0) } ?? .null,
                "force_max": forceMax.map { .number($0) } ?? .null,
                "maximum_possible_force": maxPossibleForceSeen.map { .number($0) } ?? .null,
                "azimuth_min_rad": azimuthMin.map { .number($0) } ?? .null,
                "azimuth_max_rad": azimuthMax.map { .number($0) } ?? .null,
                "altitude_min_rad": altitudeMin.map { .number($0) } ?? .null,
                "altitude_max_rad": altitudeMax.map { .number($0) } ?? .null
            ]
            onComplete?(PenProbeOutcome(
                status: .pass,
                durationMs: durationMs,
                metrics: metrics,
                samples: samplingSamples,
                notes: Self.pencilPolicyNote()
            ))

        case .palm:
            var allFingers = completedFingers
            for (_, active) in trackedFingers {
                var copy = active
                copy.outcome = "still_active"
                allFingers.append(copy)
            }
            let cancelledCount = allFingers.filter { $0.outcome == "cancelled" }.count
            let endedCount = allFingers.filter { $0.outcome == "ended" }.count
            let duringPencilCount = allFingers.filter { $0.pencilActiveAtStart }.count
            let durationsMs = allFingers.map { max(0.0, ($0.lastTimestamp - $0.startTimestamp) * 1000.0) }
            let radii = allFingers.map { $0.maxMajorRadius }

            let samples: [JSONValue] = Array(allFingers.prefix(Self.maxStoredSamples)).map { entry in
                let durMs = max(0.0, (entry.lastTimestamp - entry.startTimestamp) * 1000.0)
                return .object([
                    "touch_type": .string("direct"),
                    "outcome": .string(entry.outcome ?? "unknown"),
                    "initial_major_radius": .number(entry.initialMajorRadius),
                    "max_major_radius": .number(entry.maxMajorRadius),
                    "duration_ms": .number(durMs),
                    "moves": .number(Double(entry.moveCount)),
                    "pencil_active_at_start": .bool(entry.pencilActiveAtStart)
                ])
            }

            let metrics: [String: JSONValue] = [
                "finger_touches_total": .number(Double(allFingers.count)),
                "finger_touches_ended": .number(Double(endedCount)),
                "finger_touches_cancelled": .number(Double(cancelledCount)),
                "finger_touches_during_pencil": .number(Double(duringPencilCount)),
                "major_radius_min": radii.min().map { .number($0) } ?? .null,
                "major_radius_max": radii.max().map { .number($0) } ?? .null,
                "duration_ms_min": durationsMs.min().map { .number($0) } ?? .null,
                "duration_ms_max": durationsMs.max().map { .number($0) } ?? .null
            ]
            onComplete?(PenProbeOutcome(
                status: .pass,
                durationMs: durationMs,
                metrics: metrics,
                samples: samples,
                notes: Self.pencilPolicyNote()
            ))

        case .latency:
            let sorted = latencySamplesMs.sorted()
            let median: Double?
            let p95: Double?
            if sorted.isEmpty {
                median = nil
                p95 = nil
            } else {
                let n = sorted.count
                if n % 2 == 1 {
                    median = sorted[n / 2]
                } else {
                    median = (sorted[n / 2 - 1] + sorted[n / 2]) / 2.0
                }
                let p95Index = min(n - 1, Int((Double(n - 1) * 0.95).rounded()))
                p95 = sorted[p95Index]
            }

            let metrics: [String: JSONValue] = [
                "samples_count": .number(Double(latencySamplesMs.count)),
                "median_ms": median.map { .number($0) } ?? .null,
                "p95_ms": p95.map { .number($0) } ?? .null,
                "touch_to_photon_ms": .null,
                "latency_label": .string("software pipeline latency (touch timestamp to the frame that drew it), not touch-to-photon")
            ]
            let notes = "software pipeline latency (touch timestamp to the frame that drew it), not touch-to-photon; touch-to-photon needs an external camera and is missing. " + Self.pencilPolicyNote()
            onComplete?(PenProbeOutcome(
                status: .pass,
                durationMs: durationMs,
                metrics: metrics,
                samples: latencyRawSamples,
                notes: notes
            ))
        }
    }

    static func pencilPolicyNote() -> String {
        let tapAction: String
        switch UIPencilInteraction.preferredTapAction {
        case .ignore:
            tapAction = "ignore"
        case .switchEraser:
            tapAction = "switchEraser"
        case .switchPrevious:
            tapAction = "switchPrevious"
        case .showColorPalette:
            tapAction = "showColorPalette"
        case .showInkAttributes:
            tapAction = "showInkAttributes"
        @unknown default:
            tapAction = "unknown(\(UIPencilInteraction.preferredTapAction.rawValue))"
        }
        let pencilOnly = UIPencilInteraction.prefersPencilOnlyDrawing
        return "UIPencilInteraction.preferredTapAction=\(tapAction), prefersPencilOnlyDrawing=\(pencilOnly)"
    }
}
#endif
