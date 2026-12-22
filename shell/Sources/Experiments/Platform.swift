import Darwin
import Foundation
import GameController
import QuartzCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications

// A10 · proofs of the iPad platform features the app will use (docs/plans/ipad/12-native-client.md §4, the rows
// after build 8: key-shortcuts, split-view, files-in, pasteboard, notifications, relaunch, promotion,
// pencil-squeeze, text-input). Every experiment fails soft and reports; a number that could not be measured is
// written as missing, never estimated. The views they present live in App/PlatformProbeView.swift.

// MARK: - Shared helpers

/// The scene and the view controller to present a probe on (the same walk A5's Interface.swift does).
@MainActor
enum PlatformScene {
    static func active() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    static func presenter(in scene: UIWindowScene) -> UIViewController? {
        let keyWindow = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
        var current = keyWindow?.rootViewController
        while let presented = current?.presentedViewController {
            current = presented
        }
        return current
    }
}

private func uptimeNow() -> Double {
    ProcessInfo.processInfo.systemUptime
}

private func msSince(_ start: Double) -> Double {
    max(0, (uptimeNow() - start) * 1000)
}

private func medianOf(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let mid = sorted.count / 2
    if sorted.count % 2 == 0 {
        return (sorted[mid - 1] + sorted[mid]) / 2
    }
    return sorted[mid]
}

private func percentile95(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let idx = min(sorted.count - 1, Int(ceil(0.95 * Double(sorted.count))) - 1)
    return sorted[max(0, idx)]
}

/// Cuts everything after `#` and every `token=` value: a pairing link never reaches the report or the log.
func redactSecrets(_ text: String) -> String {
    var s = text
    if let hash = s.firstIndex(of: "#") {
        s = String(s[..<hash]) + "#REDACTED"
    }
    if let tokenRange = s.range(of: "token=") {
        var cut = tokenRange.upperBound
        while cut < s.endIndex, s[cut] != "&", s[cut] != " " {
            cut = s.index(after: cut)
        }
        s = String(s[..<tokenRange.upperBound]) + "REDACTED" + String(s[cut...])
    }
    return s
}

private func isoNow() -> String {
    ISO8601DateFormatter().string(from: Date())
}

private func noPresenterResult(id: String, question: String, start: Double) -> ExperimentResult {
    ExperimentResult(
        id: id,
        question: question,
        status: .fail,
        durationMs: Int(msSince(start)),
        metrics: [:],
        samples: [],
        notes: "No active UIWindowScene or presenter view controller"
    )
}

private func sizeClassName(_ sizeClass: UserInterfaceSizeClass?) -> String {
    switch sizeClass {
    case .compact:
        return "compact"
    case .regular:
        return "regular"
    case nil:
        return "unknown"
    @unknown default:
        return "unknown"
    }
}

private func uiSizeClassName(_ sizeClass: UIUserInterfaceSizeClass) -> String {
    switch sizeClass {
    case .compact:
        return "compact"
    case .regular:
        return "regular"
    case .unspecified:
        return "unspecified"
    @unknown default:
        return "unknown"
    }
}

private func orientationName(_ orientation: UIInterfaceOrientation?) -> String {
    switch orientation {
    case .portrait:
        return "portrait"
    case .portraitUpsideDown:
        return "portraitUpsideDown"
    case .landscapeLeft:
        return "landscapeLeft"
    case .landscapeRight:
        return "landscapeRight"
    default:
        return "unknown"
    }
}

struct FrameClockSummary {
    let callbacks: Int
    let seconds: Double
    let callbacksPerSecond: Double
    let medianDeltaMs: Double?
    let p95DeltaMs: Double?
    let maxDeltaMs: Double?
    let sampleDeltasMs: [Double]
}

/// A CADisplayLink any handler can read for "to the next frame" timings. `start(range:)` sets ProMotion's
/// `preferredFrameRateRange`. Its timestamps are in the `CACurrentMediaTime()` clock, the same as a UIPress's.
final class PlatformFrameClock: NSObject {
    private var link: CADisplayLink?
    private var firstTimestamp: CFTimeInterval?
    private(set) var lastTimestamp: CFTimeInterval = 0
    private(set) var lastTargetTimestamp: CFTimeInterval = 0
    private(set) var callbackCount = 0
    private var deltas: [Double] = []

    var isRunning: Bool { link != nil }

    func start(range: CAFrameRateRange?) {
        guard link == nil else { return }
        firstTimestamp = nil
        lastTimestamp = 0
        lastTargetTimestamp = 0
        callbackCount = 0
        deltas = []
        let created = CADisplayLink(target: self, selector: #selector(tick(_:)))
        if let range {
            created.preferredFrameRateRange = range
        }
        created.add(to: .main, forMode: .common)
        link = created
    }

    @discardableResult
    func stop() -> FrameClockSummary {
        link?.invalidate()
        link = nil
        let elapsed = lastTimestamp - (firstTimestamp ?? lastTimestamp)
        return FrameClockSummary(
            callbacks: callbackCount,
            seconds: elapsed,
            callbacksPerSecond: elapsed > 0 ? Double(callbackCount) / elapsed : 0,
            medianDeltaMs: medianOf(deltas),
            p95DeltaMs: percentile95(deltas),
            maxDeltaMs: deltas.max(),
            sampleDeltasMs: Array(deltas.prefix(20))
        )
    }

    /// Milliseconds from an event (in the display link's clock) to the next frame the link had announced.
    /// Nil when the clock is not running or the two times are not in the same clock (an absurd difference).
    func msToNextFrame(after eventTime: CFTimeInterval) -> Double? {
        guard lastTargetTimestamp > 0, eventTime > 0 else { return nil }
        let ms = (lastTargetTimestamp - eventTime) * 1000
        guard ms.isFinite, ms > -500, ms < 500 else { return nil }
        return ms
    }

    @objc func tick(_ link: CADisplayLink) {
        callbackCount += 1
        if firstTimestamp == nil {
            firstTimestamp = link.timestamp
        }
        if lastTimestamp > 0 {
            deltas.append((link.timestamp - lastTimestamp) * 1000)
        }
        lastTimestamp = link.timestamp
        lastTargetTimestamp = link.targetTimestamp
    }
}

// MARK: - 1. key-shortcuts

/// Names the key commands the probe asks UIKit for: one input under each modifier combination, with its
/// label in `propertyList` so the handler can tell which combination arrived.
enum KeyCommandCatalog {
    static let inputs = ["k", "1"]
    static let modifiers: [(label: String, flags: UIKeyModifierFlags)] = [
        ("cmd", .command),
        ("opt", .alternate),
        ("ctrl", .control),
        ("shift", .shift),
        ("cmd+shift", [.command, .shift]),
        ("cmd+opt", [.command, .alternate]),
        ("cmd+ctrl", [.command, .control]),
        ("ctrl+opt+shift", [.control, .alternate, .shift]),
    ]

    static func commands(action: Selector) -> [UIKeyCommand] {
        var list: [UIKeyCommand] = []
        for input in inputs {
            for entry in modifiers {
                list.append(
                    UIKeyCommand(
                        title: "probe \(entry.label)+\(input)",
                        image: nil,
                        action: action,
                        input: input,
                        modifierFlags: entry.flags,
                        propertyList: entry.label
                    )
                )
            }
        }
        return list
    }

    static func label(for command: UIKeyCommand) -> String {
        let tag = (command.propertyList as? String) ?? "?"
        return "\(tag)+\(command.input ?? "?")"
    }

    static func modifierLabel(_ flags: UIKeyModifierFlags) -> String {
        var parts: [String] = []
        if flags.contains(.alphaShift) { parts.append("caps") }
        if flags.contains(.shift) { parts.append("shift") }
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.alternate) { parts.append("opt") }
        if flags.contains(.command) { parts.append("cmd") }
        if flags.contains(.numericPad) { parts.append("numpad") }
        return parts.isEmpty ? "none" : parts.joined(separator: "+")
    }

    static func keyName(_ usage: UIKeyboardHIDUsage) -> String {
        switch usage {
        case .keyboardA: return "A"
        case .keyboardJ: return "J"
        case .keyboardK: return "K"
        case .keyboard1: return "1"
        case .keyboardLeftGUI, .keyboardRightGUI: return "cmd"
        case .keyboardLeftShift, .keyboardRightShift: return "shift"
        case .keyboardLeftAlt, .keyboardRightAlt: return "opt"
        case .keyboardLeftControl, .keyboardRightControl: return "ctrl"
        case .keyboardCapsLock: return "caps"
        case .keyboardSpacebar: return "space"
        case .keyboardReturnOrEnter: return "return"
        case .keyboardTab: return "tab"
        case .keyboardEscape: return "esc"
        case .keyboardDeleteOrBackspace: return "delete"
        default: return "hid\(usage.rawValue)"
        }
    }
}

private func willPresentMillis(from postUptime: Double, _ events: [NotificationProbeDelegate.Event]) -> Double? {
    guard let willPresent = events.first(where: { $0.kind == "willPresent" }) else { return nil }
    return (willPresent.uptime - postUptime) * 1000
}

/// Everything the key-shortcuts probe saw, read after the view is dismissed. Main-thread only.
final class KeyShortcutRecorder {
    struct Press {
        let uptime: Double
        let keyName: String
        let keyCode: Int
        let modifiers: String
        let characters: String?
        let handlerLatencyMs: Double?
        let toNextFrameMs: Double?
        let textFieldFocused: Bool
    }

    struct Command {
        let label: String
        let source: String
        let uptime: Double
        let afterPressMs: Double?
        let toNextFrameMs: Double?
        let textFieldFocused: Bool
    }

    struct Shortcut {
        let label: String
        let uptime: Double
        let afterPressMs: Double?
    }

    private(set) var presses: [Press] = []
    private(set) var commands: [Command] = []
    private(set) var shortcuts: [Shortcut] = []
    let clock = PlatformFrameClock()
    private var lastPressUptime: Double?
    var onChange: (() -> Void)?

    var eventCount: Int {
        presses.count + commands.count + shortcuts.count
    }

    func recordPress(_ press: UIPress, textFieldFocused: Bool) {
        let now = CACurrentMediaTime()
        var latency: Double?
        var toNext: Double?
        if press.timestamp > 0 {
            let ms = (now - press.timestamp) * 1000
            if ms.isFinite, ms >= 0, ms < 2000 {
                latency = ms
            } else {
                ProbeLog.shared.log("key-shortcuts", "press timestamp not in the CACurrentMediaTime clock (delta \(ms) ms); latency left missing")
            }
            toNext = clock.msToNextFrame(after: press.timestamp)
        }
        let key = press.key
        let sample = Press(
            uptime: uptimeNow(),
            keyName: key.map { KeyCommandCatalog.keyName($0.keyCode) } ?? "no-key",
            keyCode: key?.keyCode.rawValue ?? 0,
            modifiers: key.map { KeyCommandCatalog.modifierLabel($0.modifierFlags) } ?? "no-key",
            characters: key?.characters,
            handlerLatencyMs: latency,
            toNextFrameMs: toNext,
            textFieldFocused: textFieldFocused
        )
        if presses.count < 200 {
            presses.append(sample)
        }
        lastPressUptime = sample.uptime
        onChange?()
    }

    func recordCommand(label: String, source: String, textFieldFocused: Bool) {
        let now = CACurrentMediaTime()
        let after = lastPressUptime.map { msSince($0) }
        if commands.count < 100 {
            commands.append(
                Command(
                    label: label,
                    source: source,
                    uptime: uptimeNow(),
                    afterPressMs: after,
                    toNextFrameMs: clock.msToNextFrame(after: now),
                    textFieldFocused: textFieldFocused
                )
            )
        }
        onChange?()
    }

    func recordShortcut(label: String) {
        let after = lastPressUptime.map { msSince($0) }
        if shortcuts.count < 100 {
            shortcuts.append(Shortcut(label: label, uptime: uptimeNow(), afterPressMs: after))
        }
        onChange?()
    }
}

struct KeyShortcutsExperiment: Experiment {
    let id = "key-shortcuts"
    let question = "Hardware keyboard: which modifier combinations reach UIKeyCommand and SwiftUI keyboardShortcut, the key codes, whether they fire with a text field focused, and key-down to handler time"
    let needs: Set<ExperimentNeed> = [.hand]

    private enum Outcome {
        case done
        case timedOut
        case noKeys
    }

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = uptimeNow()
        guard let scene = PlatformScene.active(), let presenter = PlatformScene.presenter(in: scene) else {
            return noPresenterResult(id: id, question: question, start: start)
        }

        var gcAttached: Bool?
        if #available(iOS 14, *) {
            gcAttached = GCKeyboard.coalesced != nil
        }
        ProbeLog.shared.log(id, "GCKeyboard.coalesced attached=\(gcAttached.map { "\($0)" } ?? "unavailable")")

        let recorder = KeyShortcutRecorder()
        let controller = KeyCommandProbeViewController()
        controller.onPress = { [weak controller] press, _ in
            recorder.recordPress(press, textFieldFocused: controller?.textField.isFirstResponder ?? false)
        }
        controller.onKeyCommand = { [weak controller] source, label in
            recorder.recordCommand(label: label, source: source, textFieldFocused: controller?.textField.isFirstResponder ?? false)
        }
        recorder.clock.start(range: nil)

        let outcome: Outcome = await withCheckedContinuation { continuation in
            var resumed = false
            weak var presentedHost: UIViewController?
            let finish: (Outcome) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                recorder.clock.stop()
                if let host = presentedHost, host.presentingViewController != nil {
                    host.dismiss(animated: false) {
                        continuation.resume(returning: value)
                    }
                } else {
                    continuation.resume(returning: value)
                }
            }
            let view = KeyCommandProbeView(
                controller: controller,
                recorder: recorder,
                onDone: { finish(.done) }
            )
            let host = UIHostingController(rootView: view)
            presentedHost = host
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)

            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if recorder.eventCount == 0 {
                    finish(.noKeys)
                    return
                }
                try? await Task.sleep(nanoseconds: 70_000_000_000)
                finish(.timedOut)
            }
        }

        let elapsedMs = Int(msSince(start))
        if outcome == .noKeys || recorder.eventCount == 0 {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs,
                metrics: [
                    "gc_keyboard_attached": gcAttached.map { JSONValue.bool($0) } ?? .null,
                    "waited_s": .number(20),
                ],
                samples: [],
                notes: "no key event in 20 s (needs a hardware keyboard and a hand; GCKeyboard.coalesced=\(gcAttached.map { "\($0)" } ?? "unavailable"))"
            )
        }

        var byModifiers: [String: Int] = [:]
        for press in recorder.presses {
            byModifiers[press.modifiers, default: 0] += 1
        }
        var commandsByLabel: [String: Int] = [:]
        var commandsBySource: [String: Int] = [:]
        for command in recorder.commands {
            commandsByLabel[command.label, default: 0] += 1
            commandsBySource[command.source, default: 0] += 1
        }
        var shortcutsByLabel: [String: Int] = [:]
        for shortcut in recorder.shortcuts {
            shortcutsByLabel[shortcut.label, default: 0] += 1
        }

        let pressLatencies = recorder.presses.compactMap { $0.handlerLatencyMs }
        let pressToFrame = recorder.presses.compactMap { $0.toNextFrameMs }
        let commandAfterPress = recorder.commands.compactMap { $0.afterPressMs }

        var metrics: [String: JSONValue] = [
            "gc_keyboard_attached": gcAttached.map { JSONValue.bool($0) } ?? .null,
            "presses": .number(Double(recorder.presses.count)),
            "key_commands_fired": .number(Double(recorder.commands.count)),
            "swiftui_shortcut_fires": .number(Double(recorder.shortcuts.count)),
            "presses_while_text_field_focused": .number(Double(recorder.presses.filter { $0.textFieldFocused }.count)),
            "key_commands_while_text_field_focused": .number(Double(recorder.commands.filter { $0.textFieldFocused }.count)),
            "presses_by_modifiers": .object(byModifiers.mapValues { JSONValue.number(Double($0)) }),
            "key_codes_seen": .array(Array(Set(recorder.presses.map { $0.keyName })).sorted().map { JSONValue.string($0) }),
            "key_commands_by_label": .object(commandsByLabel.mapValues { JSONValue.number(Double($0)) }),
            "key_commands_by_source": .object(commandsBySource.mapValues { JSONValue.number(Double($0)) }),
            "swiftui_shortcuts_by_label": .object(shortcutsByLabel.mapValues { JSONValue.number(Double($0)) }),
            "caps_lock_seen": .bool(recorder.presses.contains { $0.keyName == "caps" || $0.modifiers.contains("caps") }),
            "clock_mismatch_presses": .number(Double(recorder.presses.filter { $0.handlerLatencyMs == nil && $0.keyName != "no-key" }.count)),
        ]
        if let median = medianOf(pressLatencies) {
            metrics["press_to_handler_median_ms"] = .number(median)
        }
        if let worst = pressLatencies.max() {
            metrics["press_to_handler_max_ms"] = .number(worst)
        }
        if let median = medianOf(pressToFrame) {
            metrics["press_to_next_frame_median_ms"] = .number(median)
        }
        if let median = medianOf(commandAfterPress) {
            metrics["press_to_key_command_median_ms"] = .number(median)
        }

        var samples: [JSONValue] = recorder.presses.prefix(60).map { press in
            var sample: [String: JSONValue] = [
                "event": .string("press"),
                "key": .string(press.keyName),
                "key_code": .number(Double(press.keyCode)),
                "modifiers": .string(press.modifiers),
                "text_field_focused": .bool(press.textFieldFocused),
            ]
            if let characters = press.characters {
                sample["characters"] = .string(characters)
            }
            sample["handler_latency_ms"] = press.handlerLatencyMs.map { JSONValue.number($0) } ?? .null
            sample["to_next_frame_ms"] = press.toNextFrameMs.map { JSONValue.number($0) } ?? .null
            return .object(sample)
        }
        samples.append(contentsOf: recorder.commands.prefix(40).map { command in
            .object([
                "event": .string("keyCommand"),
                "label": .string(command.label),
                "source": .string(command.source),
                "text_field_focused": .bool(command.textFieldFocused),
                "after_press_ms": command.afterPressMs.map { JSONValue.number($0) } ?? .null,
                "to_next_frame_ms": command.toNextFrameMs.map { JSONValue.number($0) } ?? .null,
            ])
        })
        samples.append(contentsOf: recorder.shortcuts.map { shortcut in
            .object([
                "event": .string("swiftUIKeyboardShortcut"),
                "label": .string(shortcut.label),
                "after_press_ms": shortcut.afterPressMs.map { JSONValue.number($0) } ?? .null,
            ])
        })

        return ExperimentResult(
            id: id,
            question: question,
            status: .pass,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: samples,
            notes: outcome == .timedOut
                ? "finished by the 90 s timeout with the events recorded so far"
                : "finished by Done; latency = CACurrentMediaTime() at pressesBegan minus UIPress.timestamp (software pipeline, not measured on glass)"
        )
    }
}

// MARK: - 2. split-view

/// One snapshot per distinct geometry the split-view probe sees. Main-thread only.
@MainActor
final class SplitViewRecorder {
    private(set) var snapshots: [JSONValue] = []
    private(set) var resizeEvents = 0
    private(set) var transitionCalls = 0
    private var lastKey = ""
    private(set) var lastSummary = "—"
    var onChange: (() -> Void)?

    func noteTransition() {
        transitionCalls += 1
    }

    func record(
        size: CGSize,
        safeArea: EdgeInsets,
        horizontal: UserInterfaceSizeClass?,
        vertical: UserInterfaceSizeClass?,
        columnVisibility: NavigationSplitViewVisibility,
        split: (found: Bool, collapsed: Bool?, displayMode: String?)
    ) {
        let scene = PlatformScene.active()
        let window = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first
        let sceneBounds = scene?.coordinateSpace.bounds ?? .zero
        let screenBounds = scene?.screen.bounds ?? .zero
        let windowBounds = window?.bounds ?? .zero
        let windowSafe = window?.safeAreaInsets ?? .zero
        let orientation = scene?.interfaceOrientation
        let horizontalName = sizeClassName(horizontal)
        let verticalName = sizeClassName(vertical)

        let presentation: String
        if let collapsed = split.collapsed {
            presentation = collapsed ? "stack (UISplitViewController.isCollapsed)" : "columns (UISplitViewController expanded)"
        } else if split.found {
            presentation = "unknown (UISplitViewController found, isCollapsed unreadable)"
        } else {
            presentation = horizontalName == "compact"
                ? "stack (derived from the compact size class; no UISplitViewController under the root)"
                : "columns (derived from the regular size class; no UISplitViewController under the root)"
        }

        let widthFraction = screenBounds.width > 0 ? sceneBounds.width / screenBounds.width : 0
        let key = "\(Int(sceneBounds.width))x\(Int(sceneBounds.height))|\(Int(size.width))x\(Int(size.height))|\(orientationName(orientation))|\(horizontalName)|\(verticalName)|\(split.collapsed.map { "\($0)" } ?? "-")"
        if key != lastKey {
            if !snapshots.isEmpty {
                resizeEvents += 1
            }
            lastKey = key
        }

        var sceneSizes: [String: JSONValue] = [
            "scene_width": .number(Double(sceneBounds.width)),
            "scene_height": .number(Double(sceneBounds.height)),
            "screen_width": .number(Double(screenBounds.width)),
            "screen_height": .number(Double(screenBounds.height)),
            "window_width": .number(Double(windowBounds.width)),
            "window_height": .number(Double(windowBounds.height)),
            "window_fraction_of_screen_width": .number(widthFraction),
            "view_width": .number(Double(size.width)),
            "view_height": .number(Double(size.height)),
            "safe_top": .number(Double(safeArea.top)),
            "safe_bottom": .number(Double(safeArea.bottom)),
            "safe_leading": .number(Double(safeArea.leading)),
            "safe_trailing": .number(Double(safeArea.trailing)),
            "window_safe_top": .number(Double(windowSafe.top)),
            "window_safe_bottom": .number(Double(windowSafe.bottom)),
            "window_safe_left": .number(Double(windowSafe.left)),
            "window_safe_right": .number(Double(windowSafe.right)),
            "horizontal_size_class": .string(horizontalName),
            "vertical_size_class": .string(verticalName),
            "window_horizontal_size_class": .string(uiSizeClassName(window?.traitCollection.horizontalSizeClass ?? .unspecified)),
            "orientation": .string(orientationName(orientation)),
            "column_visibility": .string(columnVisibilityName(columnVisibility)),
            "presentation": .string(presentation),
            "resize_event": .number(Double(resizeEvents)),
            "windows_in_scene": .number(Double(scene?.windows.count ?? 0)),
        ]
        if let displayMode = split.displayMode {
            sceneSizes["split_display_mode"] = .string(displayMode)
        }
        if snapshots.count < 40 {
            snapshots.append(.object(sceneSizes))
        }
        lastSummary = "\(Int(sceneBounds.width))x\(Int(sceneBounds.height)) pt of \(Int(screenBounds.width))x\(Int(screenBounds.height)); \(horizontalName); \(presentation)"
        onChange?()
    }

    private func columnVisibilityName(_ visibility: NavigationSplitViewVisibility) -> String {
        switch visibility {
        case .all:
            return "all"
        case .doubleColumn:
            return "doubleColumn"
        case .detailOnly:
            return "detailOnly"
        case .automatic:
            return "automatic"
        default:
            return "unknown"
        }
    }
}

struct SplitViewExperiment: Experiment {
    let id = "split-view"
    let question = "The app in Split View or Stage Manager: scene sizes, safe areas, size classes and orientation on each resize; what NavigationSplitView shows at each width"
    let needs: Set<ExperimentNeed> = [.hand]

    private enum Outcome {
        case done
        case timedOut
    }

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = uptimeNow()
        guard let scene = PlatformScene.active(), let presenter = PlatformScene.presenter(in: scene) else {
            return noPresenterResult(id: id, question: question, start: start)
        }
        let supportsMultipleScenes = UIApplication.shared.supportsMultipleScenes

        let recorder = SplitViewRecorder()
        let controller = SplitViewProbeViewController()
        controller.onLayout = { recorder.noteTransition() }

        let outcome: Outcome = await withCheckedContinuation { continuation in
            var resumed = false
            weak var presentedHost: UIViewController?
            let finish: (Outcome) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                if let host = presentedHost, host.presentingViewController != nil {
                    host.dismiss(animated: false) {
                        continuation.resume(returning: value)
                    }
                } else {
                    continuation.resume(returning: value)
                }
            }
            let view = SplitViewProbeView(controller: controller, recorder: recorder, onDone: { finish(.done) })
            let host = UIHostingController(rootView: view)
            presentedHost = host
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                finish(.timedOut)
            }
        }

        let elapsedMs = Int(msSince(start))
        let sceneWidths = recorder.snapshots.compactMap { sample -> Double? in
            if case .object(let dict) = sample, case .number(let width)? = dict["scene_width"] {
                return width
            }
            return nil
        }
        let orientations = Set(recorder.snapshots.compactMap { sample -> String? in
            if case .object(let dict) = sample, case .string(let name)? = dict["orientation"] {
                return name
            }
            return nil
        })
        let presentations = Set(recorder.snapshots.compactMap { sample -> String? in
            if case .object(let dict) = sample, case .string(let name)? = dict["presentation"] {
                return name
            }
            return nil
        })
        let compactSeen = recorder.snapshots.contains { sample in
            if case .object(let dict) = sample, case .string(let name)? = dict["horizontal_size_class"] {
                return name == "compact"
            }
            return false
        }
        let splitFound = recorder.snapshots.contains { sample in
            if case .object(let dict) = sample, case .string(let name)? = dict["presentation"] {
                return name.contains("UISplitViewController")
            }
            return false
        }

        var metrics: [String: JSONValue] = [
            "observations": .number(Double(recorder.snapshots.count)),
            "resize_events": .number(Double(recorder.resizeEvents)),
            "layout_or_transition_calls": .number(Double(recorder.transitionCalls)),
            "supports_multiple_scenes": .bool(supportsMultipleScenes),
            "orientations_seen": .array(orientations.sorted().map { JSONValue.string($0) }),
            "presentations_seen": .array(presentations.sorted().map { JSONValue.string($0) }),
            "compact_width_seen": .bool(compactSeen),
            "uisplitviewcontroller_found": .bool(splitFound),
        ]
        if let minWidth = sceneWidths.min() {
            metrics["min_scene_width"] = .number(minWidth)
        }
        if let maxWidth = sceneWidths.max() {
            metrics["max_scene_width"] = .number(maxWidth)
        }

        if recorder.resizeEvents == 0 {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs,
                metrics: metrics,
                samples: recorder.snapshots,
                notes: "needs hand: no resize in 120 s (put the app in Split View or a Stage Manager window and drag its edge; rotate too)"
            )
        }
        return ExperimentResult(
            id: id,
            question: question,
            status: .pass,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: recorder.snapshots,
            notes: outcome == .timedOut ? "finished by the 120 s timeout" : "finished by Done"
        )
    }
}

// MARK: - 3. files-in

/// The URLs SwiftUI's `onOpenURL` hands the app (documents opened from Files, shares, the URL scheme).
/// The integrator adds the one navigation line in FormShellApp: `.onOpenURL { url in FilesInInbox.shared.receive(url) }`.
final class FilesInInbox: ObservableObject {
    static let shared = FilesInInbox()

    struct Received: Identifiable {
        let id: UUID
        let url: URL
        let receivedAt: Date
        let uptime: Double
    }

    @Published private(set) var received: [Received] = []

    func receive(_ url: URL) {
        let item = Received(id: UUID(), url: url, receivedAt: Date(), uptime: uptimeNow())
        received.append(item)
        let safe = FormEngine.redactedURLString(url)
        ProbeLog.shared.log(
            "files-in",
            "onOpenURL \(safe) isFile=\(url.isFileURL) inInbox=\(url.path.contains("/Inbox/")) ext=\(url.pathExtension.lowercased())"
        )
    }
}

struct FilesInExperiment: Experiment {
    let id = "files-in"
    let question = "The app as a target for .step, .stp, .stl, .3mf and .gcode from Files: the URL received, its security scope, the bytes read and the time"
    let needs: Set<ExperimentNeed> = [.hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain(engine: engine)
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain(engine: Engine?) async -> ExperimentResult {
        let start = uptimeNow()
        guard let scene = PlatformScene.active(), let presenter = PlatformScene.presenter(in: scene) else {
            return noPresenterResult(id: id, question: question, start: start)
        }

        let inbox = FilesInInbox.shared
        var samples: [JSONValue] = []
        var handoffs: [String] = []
        var readCount = 0
        var readBytes = 0
        var readErrors = 0
        let before = inbox.received.count

        let outcome: Bool = await withCheckedContinuation { continuation in
            var resumed = false
            weak var presentedHost: UIViewController?
            let finish: (Bool) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                if let host = presentedHost, host.presentingViewController != nil {
                    host.dismiss(animated: false) {
                        continuation.resume(returning: value)
                    }
                } else {
                    continuation.resume(returning: value)
                }
            }
            let view = FilesInLandingView(inbox: inbox, onDone: { finish(true) })
            let host = UIHostingController(rootView: view)
            presentedHost = host
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                finish(false)
            }
        }

        // Read each URL that arrived while the landing view was up.
        for item in inbox.received.dropFirst(before) {
            var sample = await Self.read(item)
            if case .object(var dict) = sample {
                dict["seconds_after_receive_to_read"] = .number(msSince(item.uptime) / 1000)
                sample = .object(dict)
            }
            if case .object(let dict) = sample {
                if case .number(let bytes)? = dict["bytes"] {
                    readCount += 1
                    readBytes += Int(bytes)
                }
                if dict["read_error"] != nil {
                    readErrors += 1
                }
                if case .string(let handoff)? = dict["handoff_to_upload"] {
                    handoffs.append(handoff)
                }
            }
            samples.append(sample)
            ProbeLog.shared.log(id, "read sample=\(sample.displayText)")
        }

        let elapsedMs = Int(msSince(start))
        if samples.isEmpty {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs,
                metrics: [
                    "received": .number(0),
                    "engine_configured": .bool(engine != nil),
                ],
                samples: [],
                notes: "needs hand: no URL reached onOpenURL in 120 s (Files → long-press a .step/.stp/.stl/.3mf/.gcode file → Share → Form Studio, or Open in → Form Studio; needs the integrator's project.yml document types and the .onOpenURL line in FormShellApp)"
            )
        }

        var metrics: [String: JSONValue] = [
            "received": .number(Double(samples.count)),
            "read_ok": .number(Double(readCount)),
            "read_errors": .number(Double(readErrors)),
            "bytes_total": .number(Double(readBytes)),
            "engine_configured": .bool(engine != nil),
            "finished_by_done": .bool(outcome),
        ]
        if let first = inbox.received.dropFirst(before).first {
            metrics["first_receive_to_read_s"] = .number(msSince(first.uptime) / 1000)
        }
        return ExperimentResult(
            id: id,
            question: question,
            status: readErrors == 0 ? .pass : .fail,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: samples,
            notes: samples.count > 1
                ? "\(samples.count) URLs read; hand-off to the uploader: \(handoffs.first ?? "n/a")"
                : "hand-off to the uploader: \(handoffs.first ?? "n/a")"
        )
    }

    private static func read(_ item: FilesInInbox.Received) async -> JSONValue {
        var sample: [String: JSONValue] = [
            "received_uptime": .number(item.uptime),
            "scheme": .string(item.url.scheme ?? "none"),
            "is_file_url": .bool(item.url.isFileURL),
            "last_path_component": .string(redactSecrets(item.url.lastPathComponent)),
            "path_extension": .string(item.url.pathExtension.lowercased()),
            "uti_from_extension": .string(UTType(filenameExtension: item.url.pathExtension)?.identifier ?? "none"),
        ]
        guard item.url.isFileURL else {
            sample["redacted_url"] = .string(FormEngine.redactedURLString(item.url))
            sample["handoff_to_upload"] = .string("not attempted: not a file URL")
            return .object(sample)
        }

        sample["in_inbox"] = .bool(item.url.path.contains("/Inbox/"))
        sample["has_directory_path"] = .bool(item.url.hasDirectoryPath)
        let scopeStarted = item.url.startAccessingSecurityScopedResource()
        sample["security_scope_started"] = .bool(scopeStarted)
        defer {
            if scopeStarted {
                item.url.stopAccessingSecurityScopedResource()
            }
        }

        let keys: Set<URLResourceKey> = [.fileSizeKey, .typeIdentifierKey, .contentModificationDateKey, .isDirectoryKey]
        if let values = try? item.url.resourceValues(forKeys: keys) {
            sample["uti"] = .string(values.typeIdentifier ?? "unknown")
            if let size = values.fileSize {
                sample["file_size"] = .number(Double(size))
            }
            if let modified = values.contentModificationDate {
                sample["modified_at"] = .string(ISO8601DateFormatter().string(from: modified))
            }
            if let isDirectory = values.isDirectory {
                sample["is_directory"] = .bool(isDirectory)
            }
        } else {
            sample["resource_values"] = .string("unreadable")
        }

        let t0 = uptimeNow()
        do {
            let data = try Data(contentsOf: item.url)
            let readMs = msSince(t0)
            sample["bytes"] = .number(Double(data.count))
            sample["read_ms"] = .number(readMs)
            sample["mb_per_s"] = .number(readMs > 0 ? Double(data.count) / 1_048_576 / (readMs / 1000) : 0)
            sample["head_hex"] = .string(data.prefix(16).map { String(format: "%02x", $0) }.joined())
            sample["sniff"] = .string(sniff(data))
        } catch {
            sample["read_ms"] = .number(msSince(t0))
            sample["read_error"] = .string(error.localizedDescription)
        }
        // Core/Upload (A9's EngineUploader) is not on this branch; the integrator adds the upload here once it
        // merges (one call: EngineUploader(engine:).upload(to: data:)). Until then the outcome is written as missing.
        sample["handoff_to_upload"] = .string("not attempted: no uploader in this build (A9's EngineUploader is not on this branch)")
        return .object(sample)
    }

    private static func sniff(_ data: Data) -> String {
        let head = data.prefix(512)
        let text = String(decoding: head, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("ISO-10303-21") {
            return "STEP text (ISO-10303-21 header)"
        }
        if head.starts(with: [0x50, 0x4B]) {
            return "ZIP container (a 3MF is a ZIP)"
        }
        if text.hasPrefix("solid ") || text.contains("facet normal") {
            return "STL text"
        }
        if text.contains("G1 ") || text.hasPrefix(";") || text.contains("M104") {
            return "G-code text (heuristic)"
        }
        if head.prefix(8).allSatisfy({ $0 == 0 }) {
            return "binary (zeros in the head; a binary STL has an 80-byte header)"
        }
        return "unknown"
    }
}

// MARK: - 4. pasteboard

/// What `UIPasteboard` answers without a prompt: `hasStrings`, `hasURLs`, `detectedPatterns`. The integrator
/// calls `captureAtLaunch()` from `FormShellApp.init()` so the first read happens at launch, after the pairing
/// link was copied; the experiment records whether the reading was taken at launch or at run time.
@MainActor
final class PasteboardLaunchCapture {
    static let shared = PasteboardLaunchCapture()

    struct Reading {
        let atLaunch: Bool
        let uptime: Double
        let changeCount: Int
        let hasStrings: Bool?
        let hasStringsMs: Double?
        let hasURLs: Bool?
        let hasURLsMs: Double?
        let patterns: [String]?
        let patternsMs: Double?
        let error: String?
    }

    private(set) var launchReading: Reading?
    private(set) var runReading: Reading?
    private var launchTask: Task<Reading, Never>?

    func captureAtLaunch() {
        guard launchReading == nil, launchTask == nil else { return }
        launchTask = Task { @MainActor [weak self] in
            guard let self else {
                return Reading(
                    atLaunch: true, uptime: uptimeNow(), changeCount: 0,
                    hasStrings: nil, hasStringsMs: nil, hasURLs: nil, hasURLsMs: nil,
                    patterns: nil, patternsMs: nil, error: "deallocated"
                )
            }
            let reading = await self.read(atLaunch: true)
            self.launchReading = reading
            return reading
        }
    }

    func awaitLaunchReading() async -> Reading? {
        if let launchReading { return launchReading }
        return await launchTask?.value
    }

    func captureAtRun() async -> Reading {
        let reading = await read(atLaunch: false)
        runReading = reading
        return reading
    }

    private func read(atLaunch: Bool) async -> Reading {
        let pasteboard = UIPasteboard.general
        let changeCount = pasteboard.changeCount
        let t0 = uptimeNow()
        let hasStrings = pasteboard.hasStrings
        let hasStringsMs = msSince(t0)
        let t1 = uptimeNow()
        let hasURLs = pasteboard.hasURLs
        let hasURLsMs = msSince(t1)

        var patterns: [String]?
        var patternsMs: Double?
        var readError: String?
        if #available(iOS 14, *) {
            let t2 = uptimeNow()
            do {
                let found = try await pasteboard.detectedPatterns(for: [\UIPasteboard.DetectedValues.probableWebURL])
                patternsMs = msSince(t2)
                patterns = found.contains(\.probableWebURL) ? ["probableWebURL"] : []
            } catch let caught {
                patternsMs = msSince(t2)
                readError = caught.localizedDescription
            }
        }
        let reading = Reading(
            atLaunch: atLaunch,
            uptime: uptimeNow(),
            changeCount: changeCount,
            hasStrings: hasStrings,
            hasStringsMs: hasStringsMs,
            hasURLs: hasURLs,
            hasURLsMs: hasURLsMs,
            patterns: patterns,
            patternsMs: patternsMs,
            error: readError
        )
        ProbeLog.shared.log(
            "pasteboard",
            "read atLaunch=\(atLaunch) hasStrings=\(hasStrings) in \(String(format: "%.2f", hasStringsMs)) ms patterns=\(patterns?.joined(separator: ",") ?? "missing") in \(patternsMs.map { String(format: "%.2f", $0) } ?? "n/a") ms changeCount=\(changeCount)"
        )
        return reading
    }
}

/// The one read that may show the paste prompt, done on the owner's tap so the prompt is observed by hand.
@MainActor
final class PasteboardProbeState: ObservableObject {
    struct StringReading {
        let uptime: Double
        let readMs: Double
        let redacted: String
        let characterCount: Int
        let isPairingLink: Bool
    }

    @Published var reading: StringReading?
    @Published var readError: String?
    @Published var promptSeen: Bool?

    static func looksLikePairingLink(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("https://") && lower.contains("/pair") && lower.contains("token=")
    }

    func readString() {
        let t0 = uptimeNow()
        let raw = UIPasteboard.general.string
        let readMs = msSince(t0)
        guard let raw, !raw.isEmpty else {
            readError = "UIPasteboard.general.string is empty (the prompt was denied, or nothing was copied)"
            return
        }
        let pairing = Self.looksLikePairingLink(raw)
        reading = StringReading(
            uptime: t0,
            readMs: readMs,
            redacted: redactSecrets(raw),
            characterCount: raw.count,
            isPairingLink: pairing
        )
        ProbeLog.shared.log("pasteboard", "string read in \(Int(readMs)) ms chars=\(raw.count) pairing_link=\(pairing) (redacted)")
    }
}

struct PasteboardExperiment: Experiment {
    let id = "pasteboard"
    let question = "UIPasteboard at launch: is a pairing link there; do hasStrings and detectedPatterns answer without the paste prompt; the time each call takes"
    let needs: Set<ExperimentNeed> = [.hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = uptimeNow()
        guard let scene = PlatformScene.active(), let presenter = PlatformScene.presenter(in: scene) else {
            return noPresenterResult(id: id, question: question, start: start)
        }

        let capture = PasteboardLaunchCapture.shared
        let reading: PasteboardLaunchCapture.Reading
        let readingSource: String
        if let launch = await capture.awaitLaunchReading() {
            reading = launch
            readingSource = "launch"
        } else {
            reading = await capture.captureAtRun()
            readingSource = "run (FormShellApp.init does not call PasteboardLaunchCapture.shared.captureAtLaunch() yet)"
        }

        let state = PasteboardProbeState()
        let outcome: Bool = await withCheckedContinuation { continuation in
            var resumed = false
            weak var presentedHost: UIViewController?
            let finish: (Bool) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                if let host = presentedHost, host.presentingViewController != nil {
                    host.dismiss(animated: false) {
                        continuation.resume(returning: value)
                    }
                } else {
                    continuation.resume(returning: value)
                }
            }
            let view = PasteboardProbeView(reading: reading, readingSource: readingSource, state: state, onDone: { finish(true) })
            let host = UIHostingController(rootView: view)
            presentedHost = host
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 90_000_000_000)
                finish(false)
            }
        }

        var metrics: [String: JSONValue] = [
            "reading_taken_at": .string(readingSource),
            "pasteboard_change_count": .number(Double(reading.changeCount)),
            "has_strings": reading.hasStrings.map { JSONValue.bool($0) } ?? .null,
            "has_urls": reading.hasURLs.map { JSONValue.bool($0) } ?? .null,
            "probable_web_url_pattern": .bool(reading.patterns?.contains { $0.contains("probableWebURL") } ?? false),
            "string_read": .bool(state.reading != nil),
            "finished_by_done": .bool(outcome),
        ]
        if let ms = reading.hasStringsMs {
            metrics["has_strings_ms"] = .number(ms)
        }
        if let ms = reading.hasURLsMs {
            metrics["has_urls_ms"] = .number(ms)
        }
        if let ms = reading.patternsMs {
            metrics["detected_patterns_ms"] = .number(ms)
        }
        if let patterns = reading.patterns {
            metrics["detected_patterns"] = .array(patterns.map { JSONValue.string($0) })
        }
        if let error = reading.error {
            metrics["detected_patterns_error"] = .string(error)
        }
        if let stringReading = state.reading {
            metrics["string_read_ms"] = .number(stringReading.readMs)
            metrics["string_characters"] = .number(Double(stringReading.characterCount))
            metrics["is_pairing_link"] = .bool(stringReading.isPairingLink)
        }
        if let readError = state.readError {
            metrics["string_read_error"] = .string(readError)
        }
        if let promptSeen = state.promptSeen {
            metrics["paste_prompt_seen_by_hand"] = .bool(promptSeen)
        }

        let elapsedMs = Int(msSince(start))
        guard reading.hasStrings == true else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs,
                metrics: metrics,
                samples: [],
                notes: "needs hand: the clipboard had no string at \(readingSource) (copy the pairing link before launching Form Studio)"
            )
        }
        guard let stringReading = state.reading else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs,
                metrics: metrics,
                samples: [],
                notes: "needs hand: the string was not read (tap Read in the probe; hasStrings and detectedPatterns answered without a prompt)"
            )
        }
        let samples: [JSONValue] = [
            .object([
                "call": .string("hasStrings"),
                "answer": reading.hasStrings.map { JSONValue.bool($0) } ?? .null,
                "ms": reading.hasStringsMs.map { JSONValue.number($0) } ?? .null,
                "prompts": .bool(false),
            ]),
            .object([
                "call": .string("detectedPatterns(.probableWebURL)"),
                "answer": .array((reading.patterns ?? []).map { JSONValue.string($0) }),
                "ms": reading.patternsMs.map { JSONValue.number($0) } ?? .null,
                "prompts": .bool(false),
            ]),
            .object([
                "call": .string("string"),
                "answer": .string(stringReading.redacted),
                "ms": .number(stringReading.readMs),
                "prompt_seen_by_hand": state.promptSeen.map { JSONValue.bool($0) } ?? .null,
            ]),
        ]
        return ExperimentResult(
            id: id,
            question: question,
            status: .pass,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: samples,
            notes: "string read time includes the owner's answer if the paste prompt appeared"
        )
    }
}

// MARK: - 5. notifications

/// Receives `willPresent` and `didReceive`; the system calls these on its own thread, so the events are locked.
final class NotificationProbeDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationProbeDelegate()

    struct Event {
        let kind: String
        let uptime: Double
        let deliveredAt: Date
        let identifier: String
        let badge: Double?
        let hasSound: Bool
        let actionIdentifier: String?
    }

    private let lock = NSLock()
    private var events: [Event] = []
    var onEvent: ((Event) -> Void)?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let event = Event(
            kind: "willPresent",
            uptime: uptimeNow(),
            deliveredAt: notification.date,
            identifier: notification.request.identifier,
            badge: notification.request.content.badge?.doubleValue,
            hasSound: notification.request.content.sound != nil,
            actionIdentifier: nil
        )
        append(event)
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let notification = response.notification
        let event = Event(
            kind: "didReceive",
            uptime: uptimeNow(),
            deliveredAt: notification.date,
            identifier: notification.request.identifier,
            badge: notification.request.content.badge?.doubleValue,
            hasSound: notification.request.content.sound != nil,
            actionIdentifier: response.actionIdentifier
        )
        append(event)
        completionHandler()
    }

    private func append(_ event: Event) {
        lock.lock()
        events.append(event)
        lock.unlock()
        ProbeLog.shared.log("notifications", "\(event.kind) id=\(event.identifier) badge=\(event.badge.map { "\($0)" } ?? "nil") sound=\(event.hasSound)")
        onEvent?(event)
    }

    func events(matching identifier: String) -> [Event] {
        lock.lock()
        defer { lock.unlock() }
        return events.filter { $0.identifier == identifier }
    }

    func reset() {
        lock.lock()
        events.removeAll()
        lock.unlock()
    }
}

/// What the notifications probe view shows and what the owner answers by hand.
final class NotificationProbeState: ObservableObject {
    @Published var phase = "Starting"
    @Published var foregroundResult = "—"
    @Published var badgeSeenOnIcon: Bool?
    @Published var soundHeard: Bool?
    @Published var bannerSeen: Bool?
    var onDone: (() -> Void)?
}

struct NotificationsExperiment: Experiment {
    let id = "notifications"
    let question = "Local notifications: the permission state, a foreground banner through willPresent, one delivered after 5 s in the background and tapped (didReceive), the time each takes, badge and sound"
    let needs: Set<ExperimentNeed> = [.hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = uptimeNow()
        guard let scene = PlatformScene.active(), let presenter = PlatformScene.presenter(in: scene) else {
            return noPresenterResult(id: id, question: question, start: start)
        }

        let center = UNUserNotificationCenter.current()
        let delegate = NotificationProbeDelegate.shared
        delegate.reset()
        center.delegate = delegate

        var settings = await center.notificationSettings()
        let statusBefore: UNAuthorizationStatus? = settings.authorizationStatus
        var prompted = false
        if statusBefore == .notDetermined {
            prompted = true
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            settings = await center.notificationSettings()
        }

        var metrics: [String: JSONValue] = [
            "authorization_before": .string(Self.statusName(statusBefore)),
            "authorization_after": .string(Self.statusName(settings.authorizationStatus)),
            "authorization_prompt_shown": .bool(prompted),
            "alert_setting": .string(Self.settingName(settings.alertSetting)),
            "badge_setting": .string(Self.settingName(settings.badgeSetting)),
            "sound_setting": .string(Self.settingName(settings.soundSetting)),
        ]
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional || settings.authorizationStatus == .ephemeral else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: Int(msSince(start)),
                metrics: metrics,
                samples: [],
                notes: "notifications are not authorized (\(Self.statusName(settings.authorizationStatus))): allow them in Settings › Notifications › Form Studio and run again"
            )
        }

        let state = NotificationProbeState()
        let stamp = Int(Date().timeIntervalSince1970)
        let foregroundID = "probe-fg-\(stamp)"
        let backgroundID = "probe-bg-\(stamp)"
        let record = NotificationRunRecord()

        let outcome: Bool = await withCheckedContinuation { continuation in
            var resumed = false
            var workTask: Task<Void, Never>?
            weak var presentedHost: UIViewController?
            let finish: (Bool) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                workTask?.cancel()
                if let host = presentedHost, host.presentingViewController != nil {
                    host.dismiss(animated: false) {
                        continuation.resume(returning: value)
                    }
                } else {
                    continuation.resume(returning: value)
                }
            }
            state.onDone = { finish(true) }
            let host = UIHostingController(rootView: NotificationProbeView(state: state))
            presentedHost = host
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)

            workTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard !Task.isCancelled else { return }

                // 1. The foreground post: delivered at once, shown as a banner because willPresent asks for it.
                state.phase = "Posting the foreground notification"
                let content = UNMutableNotificationContent()
                content.title = "Form Studio probe"
                content.body = "Foreground post: a banner through willPresent, with a sound and badge 1"
                content.sound = .default
                content.badge = 1
                content.userInfo = ["probe": "foreground"]
                record.foregroundPostUptime = uptimeNow()
                record.foregroundPostDate = Date()
                do {
                    try await center.add(UNNotificationRequest(identifier: foregroundID, content: content, trigger: nil))
                } catch {
                    record.foregroundAddError = error.localizedDescription
                }
                for _ in 0..<40 {
                    guard !Task.isCancelled else { return }
                    if delegate.events(matching: foregroundID).contains(where: { $0.kind == "willPresent" }) {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                guard !Task.isCancelled else { return }
                record.foregroundEvents = delegate.events(matching: foregroundID)
                state.phase = record.foregroundEvents.first(where: { $0.kind == "willPresent" }) != nil
                    ? "Foreground banner shown (willPresent answered). Now the background one."
                    : "No willPresent in 10 s for the foreground post."
                if let willPresentMs = willPresentMillis(from: record.foregroundPostUptime, record.foregroundEvents) {
                    state.foregroundResult = "willPresent in \(Int(willPresentMs)) ms"
                } else {
                    state.foregroundResult = record.foregroundAddError ?? "no willPresent in 10 s"
                }

                // 2. The background post: fires 5 s later; the owner has left the app by then, and taps it.
                let background = UNMutableNotificationContent()
                background.title = "Form Studio probe"
                background.body = "Background post after 5 s: tap this banner. Note the app icon badge and the sound first."
                background.sound = .default
                background.badge = 1
                background.userInfo = ["probe": "background"]
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)
                record.backgroundPostUptime = uptimeNow()
                record.backgroundPostDate = Date()
                do {
                    try await center.add(UNNotificationRequest(identifier: backgroundID, content: background, trigger: trigger))
                } catch {
                    record.backgroundAddError = error.localizedDescription
                }
                state.phase = "Leave the app now (swipe to Home). The notification arrives in 5 s: note the icon badge and the sound, then tap it."
                for _ in 0..<360 {
                    guard !Task.isCancelled else { return }
                    if delegate.events(matching: backgroundID).contains(where: { $0.kind == "didReceive" }) {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                guard !Task.isCancelled else { return }
                record.backgroundEvents = delegate.events(matching: backgroundID)
                state.phase = record.backgroundEvents.contains(where: { $0.kind == "didReceive" })
                    ? "Tapped: didReceive answered. Did the icon show a badge, did you hear the sound, did you see the banner? Then Done."
                    : "No didReceive in 90 s (was the notification tapped?). Answer the questions, then Done."
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled else { return }
                finish(false)
            }
        }

        // Tidy up: clear the delivered ones and the badge the probe set.
        center.removeAllDeliveredNotifications()
        try? await center.setBadgeCount(0)

        if let willPresentMs = willPresentMillis(from: record.foregroundPostUptime, record.foregroundEvents) {
            metrics["foreground_post_to_willPresent_ms"] = .number(willPresentMs)
            if let willPresent = record.foregroundEvents.first(where: { $0.kind == "willPresent" }) {
                metrics["foreground_content_had_sound"] = .bool(willPresent.hasSound)
                metrics["foreground_content_had_badge"] = .number(willPresent.badge ?? 0)
            }
        } else {
            metrics["foreground_post_to_willPresent_ms"] = .null
        }
        if let error = record.foregroundAddError {
            metrics["foreground_add_error"] = .string(error)
        }
        if let didReceive = record.backgroundEvents.first(where: { $0.kind == "didReceive" }) {
            let postToTapMs = (didReceive.uptime - record.backgroundPostUptime) * 1000
            let postToDeliveredMs = didReceive.deliveredAt.timeIntervalSince(record.backgroundPostDate) * 1000
            metrics["background_post_to_didReceive_ms"] = .number(postToTapMs)
            metrics["background_post_to_delivered_ms"] = .number(postToDeliveredMs)
            metrics["background_delivered_to_didReceive_ms"] = .number(postToTapMs - postToDeliveredMs)
            metrics["background_action_identifier"] = .string(didReceive.actionIdentifier ?? "nil")
            metrics["background_content_had_sound"] = .bool(didReceive.hasSound)
        } else {
            metrics["background_post_to_didReceive_ms"] = .null
            metrics["background_post_to_delivered_ms"] = .null
        }
        if let error = record.backgroundAddError {
            metrics["background_add_error"] = .string(error)
        }
        metrics["badge_seen_on_icon_by_hand"] = state.badgeSeenOnIcon.map { JSONValue.bool($0) } ?? .null
        metrics["sound_heard_by_hand"] = state.soundHeard.map { JSONValue.bool($0) } ?? .null
        metrics["banner_seen_by_hand"] = state.bannerSeen.map { JSONValue.bool($0) } ?? .null
        metrics["finished_by_done"] = .bool(outcome)

        let samples: [JSONValue] = (record.foregroundEvents + record.backgroundEvents).map { event in
            .object([
                "event": .string(event.kind),
                "identifier": .string(event.identifier),
                "delivered_at": .string(ISO8601DateFormatter().string(from: event.deliveredAt)),
                "content_badge": event.badge.map { JSONValue.number($0) } ?? .null,
                "content_sound": .bool(event.hasSound),
            ])
        }
        let elapsedMs = Int(msSince(start))
        let sawForeground = record.foregroundEvents.contains { $0.kind == "willPresent" }
        let sawBackground = record.backgroundEvents.contains { $0.kind == "didReceive" }
        let status: ExperimentStatus
        if sawForeground && sawBackground {
            status = .pass
        } else if !sawForeground {
            status = .fail
        } else {
            status = .skipped
        }
        return ExperimentResult(
            id: id,
            question: question,
            status: status,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: samples,
            notes: !sawForeground
                ? "no willPresent for the foreground post (the delegate is not consulted, or the permission is provisional-only)"
                : (sawBackground ? "foreground banner and background tap both measured" : "needs hand: the background notification was not tapped within 90 s")
        )
    }

    private static func statusName(_ status: UNAuthorizationStatus?) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .provisional: return "provisional"
        case .ephemeral: return "ephemeral"
        case nil: return "unknown"
        @unknown default: return "unknown"
        }
    }

    private static func settingName(_ setting: UNNotificationSetting) -> String {
        switch setting {
        case .notSupported: return "notSupported"
        case .disabled: return "disabled"
        case .enabled: return "enabled"
        @unknown default: return "unknown"
        }
    }
}

private final class NotificationRunRecord {
    var foregroundPostUptime: Double = 0
    var foregroundPostDate = Date()
    var foregroundAddError: String?
    var foregroundEvents: [NotificationProbeDelegate.Event] = []
    var backgroundPostUptime: Double = 0
    var backgroundPostDate = Date()
    var backgroundAddError: String?
    var backgroundEvents: [NotificationProbeDelegate.Event] = []
}

// MARK: - 6. relaunch

struct RelaunchExperiment: Experiment {
    let id = "relaunch"
    let question = "ReportStore and UserDefaults: 500 small values written at the end of a run, restored on the next launch: the restore time and the count recovered"
    let needs: Set<ExperimentNeed> = [.nothing]

    static let markerFilename = "relaunch-marker.json"
    static let defaultsValuesKey = "probe.relaunch.values"
    static let defaultsWrittenAtKey = "probe.relaunch.writtenAt"
    static let valueCount = 500

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = uptimeNow()
        let store = ReportStore.shared
        let defaults = UserDefaults.standard

        // 1. Restore: the whole store, as the app loads it at launch, then the marker alone and UserDefaults.
        let loadStart = uptimeNow()
        let all = store.loadAll()
        let loadAllMs = msSince(loadStart)
        let marker = all.first { $0.url.lastPathComponent == Self.markerFilename }
        let markerResult = marker?.report.results.first { $0.id == "relaunch" }
        let recoveredFromStore = markerResult?.samples.count
        let markerWrittenAt = markerResult.flatMap { result -> String? in
            if case .string(let writtenAt)? = result.metrics["written_at"] {
                return writtenAt
            }
            return nil
        }
        let defaultsStart = uptimeNow()
        let defaultsValues = defaults.array(forKey: Self.defaultsValuesKey) as? [Int]
        let defaultsReadMs = msSince(defaultsStart)
        let defaultsWrittenAt = defaults.string(forKey: Self.defaultsWrittenAtKey)
        let recoveredFromDefaults = defaultsValues?.count

        var matches = false
        if let defaultsValues, let markerResult {
            let storeSamples = markerResult.samples
            matches = defaultsValues.count == storeSamples.count
            if matches {
                for (index, value) in defaultsValues.enumerated() {
                    if case .number(let stored) = storeSamples[index], stored != Double(value) {
                        matches = false
                        break
                    }
                }
            }
        }

        // 2. Write: 500 small values through ReportStore (a marker report under a fixed name) and UserDefaults.
        let write = Self.writeMarker(question: question)
        let writtenAt = write.writtenAt
        let storeWriteError = write.error
        let storeWriteMs = write.storeMs
        let defaultsWriteMs = write.defaultsMs

        // The per-launch log file's name is the time ProbeLog first ran (not necessarily launch).
        var sinceLogStartMs: Double?
        if let logURL = ProbeLog.shared.currentLogFileURL, let since = Self.sinceLogFile(logURL) {
            sinceLogStartMs = since * 1000
        }

        var metrics: [String: JSONValue] = [
            "had_marker_from_previous_launch": .bool(marker != nil),
            "reports_loaded": .number(Double(all.count)),
            "load_all_ms": .number(loadAllMs),
            "store_write_ms": .number(storeWriteMs),
            "defaults_write_ms": .number(defaultsWriteMs),
            "values_written": .number(Double(Self.valueCount)),
            "written_at": .string(writtenAt),
        ]
        if let recoveredFromStore {
            metrics["values_recovered_from_store"] = .number(Double(recoveredFromStore))
        } else {
            metrics["values_recovered_from_store"] = .null
        }
        if let markerWrittenAt {
            metrics["marker_written_at"] = .string(markerWrittenAt)
        }
        if let defaultsWrittenAt {
            metrics["defaults_written_at"] = .string(defaultsWrittenAt)
        }
        if let recoveredFromDefaults {
            metrics["values_recovered_from_defaults"] = .number(Double(recoveredFromDefaults))
        } else {
            metrics["values_recovered_from_defaults"] = .null
        }
        metrics["defaults_read_ms"] = .number(defaultsReadMs)
        metrics["defaults_match_store"] = .bool(matches)
        if let sinceLogStartMs {
            metrics["ms_since_first_probe_log_file"] = .number(sinceLogStartMs)
        }
        if let storeWriteError {
            metrics["store_write_error"] = .string(storeWriteError)
        }

        let writeOK = storeWriteError == nil
        let restoreOK = marker == nil ? true : (recoveredFromStore == Self.valueCount && recoveredFromDefaults == Self.valueCount && matches)
        let elapsedMs = Int(msSince(start))
        return ExperimentResult(
            id: id,
            question: question,
            status: (writeOK && restoreOK) ? .pass : .fail,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: [
                .object([
                    "store": .string("Reports/\(Self.markerFilename)"),
                    "load_all_ms": .number(loadAllMs),
                    "recovered": recoveredFromStore.map { JSONValue.number(Double($0)) } ?? .null,
                ]),
                .object([
                    "store": .string("UserDefaults \(Self.defaultsValuesKey)"),
                    "read_ms": .number(defaultsReadMs),
                    "recovered": recoveredFromDefaults.map { JSONValue.number(Double($0)) } ?? .null,
                ]),
            ],
            notes: marker == nil
                ? "first launch with this build: marker written (\(Self.valueCount) values); relaunch and Run all to measure the restore"
                : "restored \(recoveredFromStore.map { "\($0)" } ?? "missing") of \(Self.valueCount) values from the store written at \(markerWrittenAt ?? "?")"
        )
    }

    private struct MarkerWrite {
        let writtenAt: String
        let storeMs: Double
        let defaultsMs: Double
        let error: String?
    }

    /// The marker: a report named `relaunch-marker` under a fixed filename in ReportStore, and the same 500
    /// values in UserDefaults. Called by the experiment, and optionally by the integrator at the end of
    /// `ProbeRunner.runAll` (`RelaunchExperiment.stampMarker()`) so the next launch restores a store written at the
    /// very end of a run.
    @MainActor
    static func stampMarker() {
        _ = writeMarker(question: "ReportStore and UserDefaults marker")
    }

    @MainActor
    private static func writeMarker(question: String) -> MarkerWrite {
        let store = ReportStore.shared
        let defaults = UserDefaults.standard
        let values = (0..<valueCount).map { $0 * 7 }
        let writtenAt = isoNow()
        let markerReport = Report.current(
            name: "relaunch-marker",
            results: [
                ExperimentResult(
                    id: "relaunch",
                    question: question,
                    status: .pass,
                    durationMs: 0,
                    metrics: ["written_at": .string(writtenAt), "values": .number(Double(values.count))],
                    samples: values.map { JSONValue.number(Double($0)) },
                    notes: "marker written at \(writtenAt); the next launch reports the restore"
                ),
            ]
        )
        let storeStart = uptimeNow()
        var storeWriteError: String?
        do {
            try store.save(markerReport, filename: markerFilename)
        } catch {
            storeWriteError = error.localizedDescription
        }
        let storeWriteMs = msSince(storeStart)
        let defaultsStartWrite = uptimeNow()
        defaults.set(values, forKey: defaultsValuesKey)
        defaults.set(writtenAt, forKey: defaultsWrittenAtKey)
        let defaultsWriteMs = msSince(defaultsStartWrite)
        return MarkerWrite(writtenAt: writtenAt, storeMs: storeWriteMs, defaultsMs: defaultsWriteMs, error: storeWriteError)
    }

    private static func sinceLogFile(_ url: URL) -> Double? {
        let name = url.deletingPathExtension().lastPathComponent
        guard name.hasPrefix("probe-") else { return nil }
        let stamp = String(name.dropFirst("probe-".count))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        guard let date = formatter.date(from: stamp) else { return nil }
        return Date().timeIntervalSince(date)
    }
}

// MARK: - 7. promotion

struct PromotionExperiment: Experiment {
    let id = "promotion"
    let question = "CADisplayLink with preferredFrameRateRange at 120, 60 and 30: the achieved callbacks/s over 3 s each, the screen's maximumFramesPerSecond, and 120 while a 5,000-row list scrolls"
    let needs: Set<ExperimentNeed> = [.nothing]

    private static let ranges: [(label: String, rate: Float)] = [("120", 120), ("60", 60), ("30", 30)]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = uptimeNow()
        guard let scene = PlatformScene.active() else {
            return noPresenterResult(id: id, question: question, start: start)
        }
        let screen = scene.screen
        var metrics: [String: JSONValue] = [
            "maximum_frames_per_second": .number(Double(screen.maximumFramesPerSecond)),
            "low_power_mode": .bool(ProcessInfo.processInfo.isLowPowerModeEnabled),
            "screen_scale": .number(Double(screen.scale)),
            "screen_points": .array([.number(Double(screen.bounds.width)), .number(Double(screen.bounds.height))]),
        ]
        var samples: [JSONValue] = []

        for entry in Self.ranges {
            let clock = PlatformFrameClock()
            clock.start(range: CAFrameRateRange(minimum: entry.rate, maximum: entry.rate, preferred: entry.rate))
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let summary = clock.stop()
            metrics["idle_\(entry.label)_callbacks_per_s"] = .number(summary.callbacksPerSecond)
            metrics["idle_\(entry.label)_callbacks"] = .number(Double(summary.callbacks))
            if let median = summary.medianDeltaMs {
                metrics["idle_\(entry.label)_median_frame_ms"] = .number(median)
            }
            if let p95 = summary.p95DeltaMs {
                metrics["idle_\(entry.label)_p95_frame_ms"] = .number(p95)
            }
            samples.append(.object([
                "range": .string(entry.label),
                "callbacks_per_s": .number(summary.callbacksPerSecond),
                "deltas_ms": .array(summary.sampleDeltasMs.map { JSONValue.number($0) }),
            ]))
        }

        guard let presenter = PlatformScene.presenter(in: scene) else {
            return noPresenterResult(id: id, question: question, start: start)
        }
        let scrollClock = PlatformFrameClock()
        let scrollSummary: FrameClockSummary = await withCheckedContinuation { continuation in
            var resumed = false
            weak var presentedHost: UIViewController?
            let finish: () -> Void = {
                guard !resumed else { return }
                resumed = true
                let summary = scrollClock.stop()
                if let host = presentedHost, host.presentingViewController != nil {
                    host.dismiss(animated: false) {
                        continuation.resume(returning: summary)
                    }
                } else {
                    continuation.resume(returning: summary)
                }
            }
            let range = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
            let view = PromotionScrollProbeView(
                onStart: { scrollClock.start(range: range) },
                onComplete: { finish() }
            )
            let host = UIHostingController(rootView: view)
            presentedHost = host
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                finish()
            }
        }

        metrics["scroll_120_callbacks_per_s"] = .number(scrollSummary.callbacksPerSecond)
        metrics["scroll_120_callbacks"] = .number(Double(scrollSummary.callbacks))
        if let median = scrollSummary.medianDeltaMs {
            metrics["scroll_120_median_frame_ms"] = .number(median)
        }
        if let p95 = scrollSummary.p95DeltaMs {
            metrics["scroll_120_p95_frame_ms"] = .number(p95)
        }
        if let worst = scrollSummary.maxDeltaMs {
            metrics["scroll_120_max_frame_ms"] = .number(worst)
        }
        if screen.maximumFramesPerSecond >= 120, scrollSummary.seconds > 0 {
            metrics["scroll_120_held_at_120"] = .bool(scrollSummary.callbacksPerSecond >= 110)
        } else {
            metrics["scroll_120_held_at_120"] = .null
        }
        samples.append(.object([
            "range": .string("120 during a 5,000-row List scroll"),
            "callbacks_per_s": .number(scrollSummary.callbacksPerSecond),
            "deltas_ms": .array(scrollSummary.sampleDeltasMs.map { JSONValue.number($0) }),
        ]))

        return ExperimentResult(
            id: id,
            question: question,
            status: scrollSummary.callbacks > 0 ? .pass : .fail,
            durationMs: Int(msSince(start)),
            metrics: metrics,
            samples: samples,
            notes: "callbacks/s from CADisplayLink timestamps over 3 s each; iPad needs no CADisableMinimumFrameDurationOnPhone key (that is the iPhone's)"
        )
    }
}

// MARK: - 8. pencil-squeeze

/// Every UIPencilInteraction callback with the pen's hover pose and the time to the next frame. Main-thread only.
/// iOS 17.5 renamed the delegate methods (`pencilInteraction(_:didReceiveTap:)`, `pencilInteraction(_:didReceiveSqueeze:)`)
/// and deprecated `pencilInteractionDidTap(_:)`; both are implemented, and the sample's `via` says which fired. The
/// azimuth and altitude are `UIPencilHoverPose`'s (iOS 16.4), read from the Tap or Squeeze object. No public `roll`
/// could be confirmed, so it is read only when an object answers the selector; else it is missing.
@MainActor
final class PencilSqueezeRecorder {
    private(set) var events: [JSONValue] = []
    private(set) var squeezes = 0
    private(set) var doubleTaps = 0
    private(set) var duplicateTapCallbacks = 0
    private(set) var lastSummary = "—"
    var onChange: (() -> Void)?
    let clock = PlatformFrameClock()
    private var lastTapAt: CFTimeInterval = 0

    func record(_ event: PencilProbeEvent) {
        let now = CACurrentMediaTime()
        var countsAsSqueeze = false
        var countsAsTap = false
        var duplicate = false
        if event.kind == "squeeze" {
            countsAsSqueeze = (event.phase ?? "began") == "began"
            if countsAsSqueeze {
                squeezes += 1
            }
        } else {
            if lastTapAt > 0, now - lastTapAt < 0.05 {
                duplicate = true
                duplicateTapCallbacks += 1
            } else {
                countsAsTap = true
                doubleTaps += 1
            }
            lastTapAt = now
        }

        var sample: [String: JSONValue] = [
            "kind": .string(event.kind),
            "via": .string(event.via),
            "uptime": .number(uptimeNow()),
            "counts_as_squeeze": .bool(countsAsSqueeze),
            "counts_as_double_tap": .bool(countsAsTap),
            "duplicate_within_50ms": .bool(duplicate),
            "preferred_tap_action": .string(String(describing: UIPencilInteraction.preferredTapAction)),
        ]
        if let timestamp = event.timestamp {
            let ms = (now - timestamp) * 1000
            sample["event_timestamp_to_handler_ms"] = (ms.isFinite && ms >= 0 && ms < 2000) ? .number(ms) : .null
        } else {
            sample["event_timestamp_to_handler_ms"] = .null
        }
        sample["phase"] = event.phase.map { JSONValue.string($0) } ?? .null
        sample["azimuth_rad"] = event.azimuth.map { JSONValue.number($0) } ?? .null
        sample["altitude_rad"] = event.altitude.map { JSONValue.number($0) } ?? .null
        sample["z_offset"] = event.zOffset.map { JSONValue.number($0) } ?? .null
        sample["roll_rad"] = event.roll.map { JSONValue.number($0) } ?? .null
        sample["roll_source"] = event.rollSource.map { JSONValue.string($0) } ?? .null
        if #available(iOS 17.5, *) {
            sample["preferred_squeeze_action"] = .string(String(describing: UIPencilInteraction.preferredSqueezeAction))
        }
        sample["callback_to_next_frame_ms"] = clock.msToNextFrame(after: now).map { JSONValue.number($0) } ?? .null
        if events.count < 200 {
            events.append(.object(sample))
        }
        let pose = event.azimuth.map { " azimuth \(String(format: "%.2f", $0))" } ?? " no pose"
        let altitude = event.altitude.map { ", altitude \(String(format: "%.2f", $0))" } ?? ""
        lastSummary = "\(event.kind) via \(event.via), phase \(event.phase ?? "n/a")\(pose)\(altitude)"
        onChange?()
    }
}

struct PencilSqueezeExperiment: Experiment {
    let id = "pencil-squeeze"
    let question = "Pencil Pro squeeze and double-tap through UIPencilInteraction: counts, azimuth, altitude, roll, and the time from the callback to the next frame"
    let needs: Set<ExperimentNeed> = [.pen, .hand]

    private enum Outcome {
        case done
        case timedOut
        case noInteraction
    }

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = uptimeNow()
        guard let scene = PlatformScene.active(), let presenter = PlatformScene.presenter(in: scene) else {
            return noPresenterResult(id: id, question: question, start: start)
        }

        let recorder = PencilSqueezeRecorder()
        let canvas = PencilProbeCanvas()
        canvas.onEvent = { event in
            recorder.record(event)
        }
        recorder.clock.start(range: nil)

        let outcome: Outcome = await withCheckedContinuation { continuation in
            var resumed = false
            weak var presentedHost: UIViewController?
            let finish: (Outcome) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                recorder.clock.stop()
                if let host = presentedHost, host.presentingViewController != nil {
                    host.dismiss(animated: false) {
                        continuation.resume(returning: value)
                    }
                } else {
                    continuation.resume(returning: value)
                }
            }
            let view = PencilProbeView(canvas: canvas, recorder: recorder, onDone: { finish(.done) })
            let host = UIHostingController(rootView: view)
            presentedHost = host
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if recorder.events.isEmpty {
                    finish(.noInteraction)
                    return
                }
                try? await Task.sleep(nanoseconds: 40_000_000_000)
                finish(.timedOut)
            }
        }

        let elapsedMs = Int(msSince(start))
        guard !recorder.events.isEmpty else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs,
                metrics: [
                    "squeezes": .number(0),
                    "double_taps": .number(0),
                    "preferred_tap_action": .string(String(describing: UIPencilInteraction.preferredTapAction)),
                ],
                samples: [],
                notes: "no UIPencilInteraction callback in 20 s (needs a Pencil Pro and a hand: hover over the canvas, squeeze, double-tap)"
            )
        }

        let azimuths = recorder.events.compactMap { sample -> Double? in
            if case .object(let dict) = sample, case .number(let value)? = dict["azimuth_rad"] { return value }
            return nil
        }
        let altitudes = recorder.events.compactMap { sample -> Double? in
            if case .object(let dict) = sample, case .number(let value)? = dict["altitude_rad"] { return value }
            return nil
        }
        let rolls = recorder.events.compactMap { sample -> Double? in
            if case .object(let dict) = sample, case .number(let value)? = dict["roll_rad"] { return value }
            return nil
        }
        let toNext = recorder.events.compactMap { sample -> Double? in
            if case .object(let dict) = sample, case .number(let value)? = dict["callback_to_next_frame_ms"] { return value }
            return nil
        }
        var squeezeActions = Set<String>()
        for sample in recorder.events {
            if case .object(let dict) = sample, case .string(let action)? = dict["preferred_squeeze_action"] {
                squeezeActions.insert(action)
            }
        }

        var metrics: [String: JSONValue] = [
            "squeezes": .number(Double(recorder.squeezes)),
            "double_taps": .number(Double(recorder.doubleTaps)),
            "events": .number(Double(recorder.events.count)),
            "preferred_tap_action": .string(String(describing: UIPencilInteraction.preferredTapAction)),
            "roll_readable": .bool(!rolls.isEmpty),
            "preferred_squeeze_actions": .array(squeezeActions.sorted().map { JSONValue.string($0) }),
            "duplicate_tap_callbacks": .number(Double(recorder.duplicateTapCallbacks)),
            "events_with_pose": .number(Double(azimuths.count)),
        ]
        if let min = azimuths.min(), let max = azimuths.max() {
            metrics["azimuth_rad_min"] = .number(min)
            metrics["azimuth_rad_max"] = .number(max)
        }
        if let min = altitudes.min(), let max = altitudes.max() {
            metrics["altitude_rad_min"] = .number(min)
            metrics["altitude_rad_max"] = .number(max)
        }
        if let median = medianOf(toNext) {
            metrics["callback_to_next_frame_median_ms"] = .number(median)
        }

        return ExperimentResult(
            id: id,
            question: question,
            status: .pass,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: recorder.events,
            notes: (outcome == .timedOut ? "finished by the 60 s timeout; " : "") + "squeezes count the began phase of UIPencilInteraction.Squeeze; double_taps dedupe the deprecated and the iOS 17.5 tap callbacks within 50 ms (duplicate_within_50ms says when both fired); azimuth and altitude are UIPencilHoverPose's (nil when the pen was not hovering close enough); callback_to_next_frame_ms = the display link's target timestamp at the callback minus CACurrentMediaTime() then (software pipeline; the visible change is the counter label)"
        )
    }
}

// MARK: - 9. text-input

/// Every text-input event the probe field reports. Main-thread only.
final class TextInputRecorder {
    private(set) var samples: [JSONValue] = []
    private(set) var markedText = "none"
    private(set) var lastSummary = "—"
    var onChange: (() -> Void)?
    let clock = PlatformFrameClock()

    func record(_ sample: [String: JSONValue]) {
        if samples.count < 200 {
            samples.append(.object(sample))
        }
        if case .string(let marked)? = sample["marked_range"] {
            markedText = marked
        }
        if case .string(let event)? = sample["event"] {
            lastSummary = event
        }
        onChange?()
    }
}

struct TextInputExperiment: Experiment {
    let id = "text-input"
    let question = "Text input with the hardware and on-screen keyboards: autocorrect and prediction traits, the marked-text range while composing, the time from input to the model update"
    let needs: Set<ExperimentNeed> = [.hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = uptimeNow()
        guard let scene = PlatformScene.active(), let presenter = PlatformScene.presenter(in: scene) else {
            return noPresenterResult(id: id, question: question, start: start)
        }

        let recorder = TextInputRecorder()
        let field = TextInputProbeField(clock: recorder.clock)
        field.onEvent = { sample in
            recorder.record(sample)
        }
        recorder.clock.start(range: nil)

        let outcome: Bool = await withCheckedContinuation { continuation in
            var resumed = false
            weak var presentedHost: UIViewController?
            let finish: (Bool) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                recorder.clock.stop()
                field.resignFirstResponder()
                if let host = presentedHost, host.presentingViewController != nil {
                    host.dismiss(animated: false) {
                        continuation.resume(returning: value)
                    }
                } else {
                    continuation.resume(returning: value)
                }
            }
            let view = TextInputProbeView(field: field, recorder: recorder, onDone: { finish(true) })
            let host = UIHostingController(rootView: view)
            presentedHost = host
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 180_000_000_000)
                finish(false)
            }
        }

        let elapsedMs = Int(msSince(start))
        let traits: [String: JSONValue] = [
            "autocorrectionType": .string(String(describing: field.autocorrectionType)),
            "spellCheckingType": .string(String(describing: field.spellCheckingType)),
            "smartQuotesType": .string(String(describing: field.smartQuotesType)),
            "smartDashesType": .string(String(describing: field.smartDashesType)),
            "smartInsertDeleteType": .string(String(describing: field.smartInsertDeleteType)),
            "keyboardType": .string(String(describing: field.keyboardType)),
            "input_language_at_end": .string(field.textInputMode?.primaryLanguage ?? "unknown"),
        ]
        if recorder.samples.isEmpty {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs,
                metrics: traits,
                samples: [],
                notes: "needs hand: no text was entered in 180 s (type with the on-screen keyboard, switch to Chinese Pinyin and to Emoji, then the hardware keyboard)"
            )
        }

        var languages = Set<String>()
        var hardwareInserts: [Double] = []
        var modelToFrame: [Double] = []
        var modelToView: [Double] = []
        var markedEvents = 0
        var maxMarkedLength = 0
        for sample in recorder.samples {
            guard case .object(let dict) = sample else { continue }
            if case .string(let language)? = dict["input_language"] {
                languages.insert(language)
            }
            if case .string("insert")? = dict["event"], case .number(let ms)? = dict["press_to_model_ms"] {
                hardwareInserts.append(ms)
            }
            if case .number(let ms)? = dict["model_to_next_frame_ms"] {
                modelToFrame.append(ms)
            }
            if case .number(let ms)? = dict["model_to_view_update_ms"] {
                modelToView.append(ms)
            }
            if case .string("marked")? = dict["event"] {
                markedEvents += 1
                if case .number(let length)? = dict["marked_length"], Int(length) > maxMarkedLength {
                    maxMarkedLength = Int(length)
                }
            }
        }

        var metrics: [String: JSONValue] = traits
        metrics["events"] = .number(Double(recorder.samples.count))
        metrics["input_languages"] = .array(languages.sorted().map { JSONValue.string($0) })
        metrics["marked_text_events"] = .number(Double(markedEvents))
        metrics["max_marked_length"] = .number(Double(maxMarkedLength))
        metrics["hardware_key_inserts"] = .number(Double(hardwareInserts.count))
        metrics["finished_by_done"] = .bool(outcome)
        if let median = medianOf(hardwareInserts) {
            metrics["press_to_model_median_ms"] = .number(median)
        }
        if let worst = hardwareInserts.max() {
            metrics["press_to_model_max_ms"] = .number(worst)
        }
        if let median = medianOf(modelToFrame) {
            metrics["model_to_next_frame_median_ms"] = .number(median)
        }
        if let median = medianOf(modelToView) {
            metrics["model_to_view_update_median_ms"] = .number(median)
        }
        if let worst = modelToView.max() {
            metrics["model_to_view_update_max_ms"] = .number(worst)
        }

        return ExperimentResult(
            id: id,
            question: question,
            status: .pass,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: recorder.samples,
            notes: "press_to_model_ms: a hardware key's UIPress.timestamp to the binding's set; model_to_view_update_ms: the binding's set to SwiftUI's updateUIView; both software pipeline"
        )
    }
}
