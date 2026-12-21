import QuartzCore
import SwiftUI
import UIKit

// The views the A10 platform experiments present (Experiments/Platform.swift). The integrator adds only the
// navigation lines named in that unit's report: `Registry.all`, `.onOpenURL` and `FormShellApp.init`.

// MARK: - key-shortcuts

/// A first responder that draws nothing and answers UIKeyCommand while it holds focus. Its key commands are the
/// first ones UIKit consults; the probe controller's identical list is consulted when the text field has focus.
final class KeyCommandResponderView: UIView {
    var onKeyCommand: ((UIKeyCommand) -> Void)?

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        KeyCommandCatalog.commands(action: #selector(handleKeyCommand(_:)))
    }

    @objc private func handleKeyCommand(_ command: UIKeyCommand) {
        onKeyCommand?(command)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(handleKeyCommand(_:)) {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }
}

/// The probe's UIKit half: the hidden responder (first responder unless the text field has focus), a text field
/// to focus, and the same key commands one level up the chain so they are found in both states. Presses are
/// recorded here: the responder and the text field forward theirs up the chain.
final class KeyCommandProbeViewController: UIViewController, UITextFieldDelegate {
    let responderView = KeyCommandResponderView()
    let textField = UITextField()
    var onPress: ((UIPress, UIPressesEvent?) -> Void)?
    var onKeyCommand: ((String, String) -> Void)?

    init() {
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        responderView.backgroundColor = .clear
        responderView.onKeyCommand = { [weak self] command in
            self?.onKeyCommand?("responder", KeyCommandCatalog.label(for: command))
        }
        textField.placeholder = "Tap here, then press the same keys"
        textField.borderStyle = .roundedRect
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.autocapitalizationType = .none
        textField.returnKeyType = .done
        textField.delegate = self
        view.addSubview(responderView)
        view.addSubview(textField)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        responderView.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 1)
        textField.frame = CGRect(x: 0, y: 4, width: view.bounds.width, height: max(0, view.bounds.height - 4))
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        focusResponder()
    }

    func focusResponder() {
        _ = responderView.becomeFirstResponder()
    }

    override var keyCommands: [UIKeyCommand]? {
        KeyCommandCatalog.commands(action: #selector(handleKeyCommand(_:)))
    }

    @objc private func handleKeyCommand(_ command: UIKeyCommand) {
        onKeyCommand?("controller", KeyCommandCatalog.label(for: command))
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(handleKeyCommand(_:)) {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            onPress?(press, event)
        }
        super.pressesBegan(presses, with: event)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        focusResponder()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return false
    }
}

struct KeyCommandResponderRepresentable: UIViewControllerRepresentable {
    let controller: KeyCommandProbeViewController

    func makeUIViewController(context: Context) -> KeyCommandProbeViewController {
        controller
    }

    func updateUIViewController(_ uiViewController: KeyCommandProbeViewController, context: Context) {}
}

struct KeyCommandProbeView: View {
    let controller: KeyCommandProbeViewController
    let recorder: KeyShortcutRecorder
    let onDone: () -> Void
    @State private var tick = 0

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("Hardware keyboard probe")
                    .font(.headline)
                Text("Press K with ⌘, ⌥, ⌃ and ⇧ and in pairs; then 1 the same way; tap Caps Lock; then tap the field and repeat. ⌘J and ⌘⌥J below are SwiftUI keyboardShortcut buttons. Tap Done when finished.")
                    .font(.subheadline)
                KeyCommandResponderRepresentable(controller: controller)
                    .frame(height: 48)
                HStack {
                    Button("⌘J") {
                        recorder.recordShortcut(label: "cmd+j")
                        tick += 1
                    }
                    .keyboardShortcut("j", modifiers: .command)
                    Button("⌘⌥J") {
                        recorder.recordShortcut(label: "cmd+opt+j")
                        tick += 1
                    }
                    .keyboardShortcut("j", modifiers: [.command, .option])
                    Button("Focus hidden responder") {
                        controller.focusResponder()
                    }
                }
                Text("Presses: \(recorder.presses.count), key commands: \(recorder.commands.count), SwiftUI shortcuts: \(recorder.shortcuts.count), text field focused: \(controller.textField.isFirstResponder) · #\(tick)")
                    .font(.caption.monospaced())
                Text(lastLine)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") {
                    onDone()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding()
            .navigationTitle("Key Shortcuts")
            .onAppear {
                recorder.onChange = { tick += 1 }
            }
        }
    }

    private var lastLine: String {
        let press = recorder.presses.last.map { sample in
            "press \(sample.keyName) [\(sample.modifiers)] latency \(sample.handlerLatencyMs.map { String(format: "%.1f ms", $0) } ?? "missing")"
        }
        let command = recorder.commands.last.map { "key command \($0.label) via \($0.source)" }
        return [press, command].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - split-view

/// UIKit's view of the split: the UISplitViewController under the window's root, if SwiftUI's
/// NavigationSplitView is backed by one, and a call whenever the window lays out or transitions.
final class SplitViewProbeViewController: UIViewController {
    var onLayout: (() -> Void)?
    private var lastWindowSize = CGSize.zero

    typealias SplitState = (found: Bool, collapsed: Bool?, displayMode: String?)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.window?.bounds.size ?? .zero
        if size != lastWindowSize {
            lastWindowSize = size
            onLayout?()
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        onLayout?()
    }

    func splitState() -> SplitState {
        guard let window = view.window, let root = window.rootViewController else {
            return (false, nil, nil)
        }
        if let split = Self.findSplitViewController(from: root, depth: 0) {
            return (true, split.isCollapsed, Self.displayModeName(split.displayMode))
        }
        return (false, nil, nil)
    }

    private static func findSplitViewController(from controller: UIViewController, depth: Int) -> UISplitViewController? {
        if let split = controller as? UISplitViewController {
            return split
        }
        guard depth < 14 else { return nil }
        for child in controller.children {
            if let split = findSplitViewController(from: child, depth: depth + 1) {
                return split
            }
        }
        if let presented = controller.presentedViewController,
           let split = findSplitViewController(from: presented, depth: depth + 1) {
            return split
        }
        return nil
    }

    private static func displayModeName(_ mode: UISplitViewController.DisplayMode) -> String {
        switch mode {
        case .unspecified: return "unspecified"
        case .secondaryOnly: return "secondaryOnly"
        case .oneBesideSecondary: return "oneBesideSecondary"
        case .oneAboveSecondary: return "oneAboveSecondary"
        case .twoBesideSecondary: return "twoBesideSecondary"
        case .twoDisplaceSecondary: return "twoDisplaceSecondary"
        @unknown default: return "unknown"
        }
    }
}

struct SplitViewProbeRepresentable: UIViewControllerRepresentable {
    let controller: SplitViewProbeViewController

    func makeUIViewController(context: Context) -> SplitViewProbeViewController {
        controller
    }

    func updateUIViewController(_ uiViewController: SplitViewProbeViewController, context: Context) {}
}

/// A NavigationSplitView at the current width: the content column records a snapshot per resize; the sidebar and
/// detail say what is on screen at each width.
struct SplitViewProbeView: View {
    let controller: SplitViewProbeViewController
    let recorder: SplitViewRecorder
    let onDone: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var tick = 0

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List {
                Text("Sidebar")
                Text("Resizes: \(recorder.resizeEvents) · #\(tick)")
                Button("Done") {
                    onDone()
                }
            }
            .navigationTitle("Split View")
        } content: {
            GeometryReader { proxy in
                VStack(spacing: 10) {
                    Text(recorder.lastSummary)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    Text("Put the app in Split View (a third, half) or a Stage Manager window and drag its edge; rotate too. Regular widths show columns, a compact width a stack. Done when finished.")
                        .font(.subheadline)
                    Button("Done") {
                        onDone()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear {
                    record(proxy)
                }
                .onChange(of: proxy.size) { _, _ in
                    record(proxy)
                }
                .onChange(of: horizontalSizeClass) { _, _ in
                    record(proxy)
                }
                .onChange(of: verticalSizeClass) { _, _ in
                    record(proxy)
                }
                .onChange(of: columnVisibility) { _, _ in
                    record(proxy)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
                    record(proxy)
                }
            }
        } detail: {
            VStack(spacing: 10) {
                Text("Detail column")
                    .font(.headline)
                Text(recorder.lastSummary)
                    .font(.caption.monospaced())
                Button("Toggle columns") {
                    withAnimation {
                        columnVisibility = columnVisibility == .all ? .detailOnly : .all
                    }
                }
                Button("Done") {
                    onDone()
                }
            }
        }
        .background(SplitViewProbeRepresentable(controller: controller))
        .onAppear {
            recorder.onChange = { tick += 1 }
        }
    }

    private func record(_ proxy: GeometryProxy) {
        recorder.record(
            size: proxy.size,
            safeArea: proxy.safeAreaInsets,
            horizontal: horizontalSizeClass,
            vertical: verticalSizeClass,
            columnVisibility: columnVisibility,
            split: controller.splitState()
        )
    }
}

// MARK: - files-in

/// Where a file opened from Files lands; each arrival is read and measured by the experiment.
struct FilesInLandingView: View {
    @ObservedObject var inbox: FilesInInbox
    let onDone: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("How") {
                    Text("In Files, long-press a .step, .stp, .stl, .3mf or .gcode file → Share → Form Studio, or Open in → Form Studio. Each file is read and measured as it arrives.")
                    Text("A link to this app's URL scheme lands here too (the scheme is the integrator's project.yml entry).")
                }
                Section("Received (\(inbox.received.count))") {
                    if inbox.received.isEmpty {
                        Text("Nothing yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(inbox.received) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(redactSecrets(item.url.lastPathComponent))
                                .font(.headline)
                            Text(Self.describe(item.url))
                                .font(.caption.monospaced())
                        }
                    }
                }
                Section {
                    Button("Done") {
                        onDone()
                    }
                }
            }
            .navigationTitle("Files In")
        }
    }

    private static func describe(_ url: URL) -> String {
        if url.isFileURL {
            return "\(url.pathExtension.lowercased()) · \(url.path.contains("/Inbox/") ? "Inbox copy" : "in place")"
        }
        return FormEngine.redactedURLString(url)
    }
}

// MARK: - pasteboard

struct PasteboardProbeView: View {
    let reading: PasteboardLaunchCapture.Reading
    let readingSource: String
    @ObservedObject var state: PasteboardProbeState
    let onDone: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("Read at \(readingSource) (no prompt expected)") {
                    LabeledContent("hasStrings", value: reading.hasStrings.map { "\($0)" } ?? "missing")
                    LabeledContent("hasStrings ms", value: Self.millis(reading.hasStringsMs))
                    LabeledContent("hasURLs", value: reading.hasURLs.map { "\($0)" } ?? "missing")
                    LabeledContent("hasURLs ms", value: Self.millis(reading.hasURLsMs))
                    LabeledContent("detectedPatterns(.probableWebURL)", value: reading.patterns?.joined(separator: ", ") ?? "missing")
                    LabeledContent("detectedPatterns ms", value: Self.millis(reading.patternsMs))
                    LabeledContent("changeCount", value: "\(reading.changeCount)")
                    if let error = reading.error {
                        Text(error)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Read the string (may show the paste prompt)") {
                    Button("Read UIPasteboard.general.string") {
                        state.readString()
                    }
                    if let current = state.reading {
                        Text("\"\(current.redacted)\"")
                            .font(.body.monospaced())
                        LabeledContent("read ms (includes any prompt)", value: Self.millis(current.readMs))
                        LabeledContent("characters", value: "\(current.characterCount)")
                        LabeledContent("pairing link shape (https://…/pair…token=)", value: current.isPairingLink ? "yes" : "no")
                    }
                    if let readError = state.readError {
                        Text(readError)
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Prompt appeared") {
                            state.promptSeen = true
                        }
                        Button("No prompt") {
                            state.promptSeen = false
                        }
                    }
                    if let seen = state.promptSeen {
                        Text(seen ? "Recorded: the paste prompt appeared" : "Recorded: no prompt")
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button("Done") {
                        onDone()
                    }
                }
            }
            .navigationTitle("Pasteboard")
        }
    }

    private static func millis(_ ms: Double?) -> String {
        ms.map { String(format: "%.2f ms", $0) } ?? "missing"
    }
}

// MARK: - notifications

struct NotificationProbeView: View {
    @ObservedObject var state: NotificationProbeState

    var body: some View {
        NavigationStack {
            List {
                Section("Now") {
                    Text(state.phase)
                    LabeledContent("Foreground post", value: state.foregroundResult)
                }
                Section("The background notification (answer by hand)") {
                    Text("When it arrived: did the app icon show a badge (1)? Did you hear the sound? Did a banner show? Leave the app now, then tap the notification to come back.")
                    HStack {
                        Text("Icon badge")
                        Spacer()
                        Button("Seen") {
                            state.badgeSeenOnIcon = true
                        }
                        Button("Not seen") {
                            state.badgeSeenOnIcon = false
                        }
                    }
                    HStack {
                        Text("Sound")
                        Spacer()
                        Button("Heard") {
                            state.soundHeard = true
                        }
                        Button("Not heard") {
                            state.soundHeard = false
                        }
                    }
                    HStack {
                        Text("Banner")
                        Spacer()
                        Button("Seen") {
                            state.bannerSeen = true
                        }
                        Button("Not seen") {
                            state.bannerSeen = false
                        }
                    }
                }
                Section {
                    Button("Done") {
                        state.onDone?()
                    }
                }
            }
            .navigationTitle("Notifications")
        }
    }
}

// MARK: - promotion

/// A 5,000-row List scrolled programmatically for 3 s while a display link at the 120 range counts.
struct PromotionScrollProbeView: View {
    let onStart: () -> Void
    let onComplete: () -> Void
    @State private var targetRow = 0

    var body: some View {
        ScrollViewReader { proxy in
            List(0..<5000, id: \.self) { index in
                Text("Row \(index): ProMotion scroll probe payload \(index % 7)")
                    .id(index)
            }
            .listStyle(.plain)
            .task {
                onStart()
                let deadline = Date().addingTimeInterval(3.0)
                while Date() < deadline && !Task.isCancelled {
                    targetRow = (targetRow + 45) % 5000
                    proxy.scrollTo(targetRow, anchor: .top)
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if !Task.isCancelled {
                    onComplete()
                }
            }
        }
    }
}

// MARK: - pencil-squeeze

/// One callback from UIPencilInteraction, normalised across the iOS 12.1 and iOS 17.5 delegate methods.
struct PencilProbeEvent {
    let kind: String
    let via: String
    let timestamp: Double?
    let phase: String?
    let azimuth: Double?
    let altitude: Double?
    let zOffset: Double?
    let roll: Double?
    let rollSource: String?
}

/// The canvas the pencil hovers over. iOS 17.5 renamed the delegate methods and deprecated `pencilInteractionDidTap`;
/// both are implemented so the probe learns which one iPadOS calls. The pose is `UIPencilHoverPose`'s (iOS 16.4),
/// carried by the iOS 17.5 Tap and Squeeze objects; the deprecated tap carries none. No public `roll` could be
/// confirmed, so it is read only when an object answers the selector, else written as missing.
final class PencilProbeCanvas: UIView, UIPencilInteractionDelegate {
    var onEvent: ((PencilProbeEvent) -> Void)?

    init() {
        super.init(frame: .zero)
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 12
        clipsToBounds = true
        isMultipleTouchEnabled = true
        let interaction = UIPencilInteraction(view: self)
        interaction.delegate = self
        addInteraction(interaction)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        onEvent?(Self.event(kind: "double-tap", via: "pencilInteractionDidTap", timestamp: nil, phase: nil, pose: nil, interaction: interaction))
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        onEvent?(Self.event(kind: "double-tap", via: "pencilInteraction(_:didReceiveTap:)", timestamp: nil, phase: nil, pose: tap.hoverPose, interaction: interaction))
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        onEvent?(Self.event(
            kind: "squeeze",
            via: "pencilInteraction(_:didReceiveSqueeze:)",
            timestamp: squeeze.timestamp,
            phase: String(describing: squeeze.phase),
            pose: squeeze.hoverPose,
            interaction: interaction
        ))
    }

    private static func event(
        kind: String,
        via: String,
        timestamp: Double?,
        phase: String?,
        pose: UIPencilHoverPose?,
        interaction: UIPencilInteraction
    ) -> PencilProbeEvent {
        var roll: Double?
        var rollSource: String?
        if let poseRoll = rollIfReadable(pose) {
            roll = poseRoll
            rollSource = "UIPencilHoverPose"
        } else if let interactionRoll = rollIfReadable(interaction) {
            roll = interactionRoll
            rollSource = "UIPencilInteraction"
        }
        return PencilProbeEvent(
            kind: kind,
            via: via,
            timestamp: timestamp,
            phase: phase,
            azimuth: pose.map { Double($0.azimuthAngle) },
            altitude: pose.map { Double($0.altitudeAngle) },
            zOffset: pose.map { Double($0.zOffset) },
            roll: roll,
            rollSource: rollSource
        )
    }

    /// `roll` is read only when the object answers the selector: its declaration could not be confirmed without a
    /// compiler, so a missing selector is written as missing, never guessed.
    private static func rollIfReadable(_ object: NSObject?) -> Double? {
        guard let object, object.responds(to: Selector("roll")) else { return nil }
        guard let value = object.value(forKey: "roll") else { return nil }
        return (value as? NSNumber)?.doubleValue
    }
}

struct PencilProbeRepresentable: UIViewRepresentable {
    let canvas: PencilProbeCanvas

    func makeUIView(context: Context) -> PencilProbeCanvas {
        canvas
    }

    func updateUIView(_ uiView: PencilProbeCanvas, context: Context) {}
}

struct PencilProbeView: View {
    let canvas: PencilProbeCanvas
    let recorder: PencilSqueezeRecorder
    let onDone: () -> Void
    @State private var tick = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Text("Pencil Pro probe")
                    .font(.headline)
                Text("Hover the pencil over the canvas, squeeze it and double-tap it (several times each), then tap Done.")
                    .font(.subheadline)
                PencilProbeRepresentable(canvas: canvas)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Text("Squeezes: \(recorder.squeezes), double-taps: \(recorder.doubleTaps) · \(recorder.lastSummary) · #\(tick)")
                    .font(.caption.monospaced())
                Button("Done") {
                    onDone()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding()
            .navigationTitle("Pencil Squeeze")
            .onAppear {
                recorder.onChange = { tick += 1 }
            }
        }
    }
}

// MARK: - text-input

/// A UITextField that reports every input event with its timing: presses (hardware), inserts, marked text
/// (composition), unmarks, deletes, and the model-to-view update measured by its representable.
final class TextInputProbeField: UITextField {
    var onEvent: (([String: JSONValue]) -> Void)?
    var onTextChange: ((String) -> Void)?
    let clock: PlatformFrameClock
    private(set) var lastPressTimestamp: CFTimeInterval?
    private(set) var lastModelSetAt: CFTimeInterval?

    init(clock: PlatformFrameClock) {
        self.clock = clock
        super.init(frame: .zero)
        borderStyle = .roundedRect
        placeholder = "Type here"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func insertText(_ text: String) {
        let entered = CACurrentMediaTime()
        super.insertText(text)
        let modelSet = CACurrentMediaTime()
        lastModelSetAt = modelSet
        var sample: [String: JSONValue] = [
            "event": .string("insert"),
            "inserted": .string(text),
            "text_len": .number(Double(self.text?.count ?? 0)),
            "model_set_ms": .number((modelSet - entered) * 1000),
        ]
        if let press = lastPressTimestamp, entered - press >= 0, entered - press < 1.0 {
            sample["press_to_model_ms"] = .number((modelSet - press) * 1000)
            sample["input_source"] = .string("hardware-key")
        } else {
            sample["input_source"] = .string("on-screen-or-unknown")
        }
        if let toNext = clock.msToNextFrame(after: modelSet) {
            sample["model_to_next_frame_ms"] = .number(toNext)
        }
        emit(sample)
    }

    override func deleteBackward() {
        super.deleteBackward()
        emit(["event": .string("delete"), "text_len": .number(Double(text?.count ?? 0))])
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        super.setMarkedText(markedText, selectedRange: selectedRange)
        emit([
            "event": .string("marked"),
            "marked_text": .string(markedText ?? ""),
            "selected_location": .number(Double(selectedRange.location)),
            "selected_length": .number(Double(selectedRange.length)),
        ])
    }

    override func unmarkText() {
        super.unmarkText()
        emit(["event": .string("unmark"), "text_len": .number(Double(text?.count ?? 0))])
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            if let key = press.key {
                lastPressTimestamp = press.timestamp
                emit([
                    "event": .string("press"),
                    "key": .string(KeyCommandCatalog.keyName(key.keyCode)),
                    "modifiers": .string(KeyCommandCatalog.modifierLabel(key.modifierFlags)),
                ])
            }
        }
        super.pressesBegan(presses, with: event)
    }

    /// Called by the representable when SwiftUI re-renders after a model update: the model-to-view time.
    func noteViewUpdate() {
        guard let modelSet = lastModelSetAt else { return }
        let delta = (CACurrentMediaTime() - modelSet) * 1000
        guard delta >= 0, delta < 1000 else { return }
        onEvent?(["event": .string("view_update"), "model_to_view_update_ms": .number(delta)])
        lastModelSetAt = nil
    }

    private func emit(_ sample: [String: JSONValue]) {
        var withMarks = sample
        withMarks["input_language"] = .string(textInputMode?.primaryLanguage ?? "unknown")
        let (location, length) = markedOffsets()
        withMarks["marked_range"] = .string(location < 0 ? "none" : "\(location)+\(length)")
        withMarks["marked_length"] = .number(Double(max(0, length)))
        onEvent?(withMarks)
        onTextChange?(text ?? "")
    }

    private func markedOffsets() -> (Int, Int) {
        guard let range = markedTextRange else { return (-1, 0) }
        return (offset(from: beginningOfDocument, to: range.start), offset(from: range.start, to: range.end))
    }
}

struct TextInputProbeRepresentable: UIViewRepresentable {
    @Binding var text: String
    let field: TextInputProbeField

    func makeUIView(context: Context) -> TextInputProbeField {
        field.onTextChange = { newText in
            text = newText
        }
        return field
    }

    func updateUIView(_ uiView: TextInputProbeField, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
        uiView.noteViewUpdate()
    }
}

struct TextInputProbeView: View {
    let field: TextInputProbeField
    let recorder: TextInputRecorder
    let onDone: () -> Void
    @State private var text = ""
    @State private var tick = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Text input probe")
                        .font(.headline)
                    Text("1. On-screen keyboard: type the quick brown fox (autocorrect). 2. Switch to Chinese Pinyin: type nihao and pick 你好. 3. Switch to Emoji: insert one. 4. Hardware keyboard: type world. Then Done.")
                        .font(.subheadline)
                    TextInputProbeRepresentable(text: $text, field: field)
                        .frame(height: 44)
                    Text("Model (\(text.count)): \(text)")
                        .font(.caption.monospaced())
                    LabeledContent("input language", value: field.textInputMode?.primaryLanguage ?? "unknown")
                    LabeledContent("marked range", value: recorder.markedText)
                    LabeledContent("last event", value: "\(recorder.lastSummary) · #\(tick)")
                    LabeledContent("autocorrectionType", value: String(describing: field.autocorrectionType))
                    LabeledContent("spellCheckingType", value: String(describing: field.spellCheckingType))
                    LabeledContent("smartQuotesType", value: String(describing: field.smartQuotesType))
                    LabeledContent("smartDashesType", value: String(describing: field.smartDashesType))
                    LabeledContent("smartInsertDeleteType", value: String(describing: field.smartInsertDeleteType))
                    LabeledContent("keyboardType", value: String(describing: field.keyboardType))
                    Button("Done") {
                        onDone()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
            }
            .navigationTitle("Text Input")
            .onAppear {
                recorder.onChange = { tick += 1 }
                _ = field.becomeFirstResponder()
            }
        }
    }
}
