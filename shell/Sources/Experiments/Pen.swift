import Foundation
#if os(iOS)
import UIKit
#endif

struct PenHoverExperiment: Experiment {
    let id = "pen-hover"
    let question = "Does the pen hover, and how often?"
    let needs: Set<ExperimentNeed> = [.pen, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await PenCaptureRunner.run(
            id: id,
            question: question,
            modeName: "hover",
            instruction: "Hover Apple Pencil above the canvas for 5 seconds, then touch the canvas with the Pencil."
        )
        span.end("status=\(result.status.rawValue)")
        return result
    }
}

struct PenSamplingExperiment: Experiment {
    let id = "pen-sampling"
    let question = "How fast is the pen sampled?"
    let needs: Set<ExperimentNeed> = [.pen, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await PenCaptureRunner.run(
            id: id,
            question: question,
            modeName: "sampling",
            instruction: "Draw continuously on the canvas with Apple Pencil for 5 seconds."
        )
        span.end("status=\(result.status.rawValue)")
        return result
    }
}

struct PenPalmExperiment: Experiment {
    let id = "pen-palm"
    let question = "What does palm rejection look like to the app?"
    let needs: Set<ExperimentNeed> = [.pen, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await PenCaptureRunner.run(
            id: id,
            question: question,
            modeName: "palm",
            instruction: "Rest your palm on the canvas and draw with Apple Pencil for 5 seconds."
        )
        span.end("status=\(result.status.rawValue)")
        return result
    }
}

struct PenLatencyExperiment: Experiment {
    let id = "pen-latency"
    let question = "Touch to photon"
    let needs: Set<ExperimentNeed> = [.pen, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await PenCaptureRunner.run(
            id: id,
            question: question,
            modeName: "latency",
            instruction: "Draw a brisk stroke on the canvas with Apple Pencil for 5 seconds."
        )
        span.end("status=\(result.status.rawValue)")
        return result
    }
}

private enum PenCaptureRunner {
    static func run(
        id: String,
        question: String,
        modeName: String,
        instruction: String
    ) async -> ExperimentResult {
        #if !os(iOS) || targetEnvironment(simulator)
        return skippedResult(id: id, question: question)
        #else
        let mode: PenProbeMode
        switch modeName {
        case "hover":
            mode = .hover
        case "sampling":
            mode = .sampling
        case "palm":
            mode = .palm
        case "latency":
            mode = .latency
        default:
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: 0,
                metrics: [:],
                samples: [],
                notes: "Unknown pen mode: \(modeName)"
            )
        }

        return await presentAndCapture(
            id: id,
            question: question,
            mode: mode,
            instruction: instruction
        )
        #endif
    }

    private static func skippedResult(id: String, question: String) -> ExperimentResult {
        ExperimentResult(
            id: id,
            question: question,
            status: .skipped,
            durationMs: 0,
            metrics: [:],
            samples: [],
            notes: "needs pen and hand"
        )
    }

    #if os(iOS)
    @MainActor
    private static func presentAndCapture(
        id: String,
        question: String,
        mode: PenProbeMode,
        instruction: String
    ) async -> ExperimentResult {
        guard UIDevice.current.userInterfaceIdiom == .pad,
              let presenter = topViewController() else {
            return skippedResult(id: id, question: question)
        }

        return await withCheckedContinuation { continuation in
            var hasResumed = false
            let finish: (ExperimentResult) -> Void = { result in
                guard !hasResumed else { return }
                hasResumed = true
                continuation.resume(returning: result)
            }

            let controller = PenCaptureViewController(
                experimentID: id,
                question: question,
                mode: mode,
                instruction: instruction,
                onResult: { result in
                    presenter.dismiss(animated: true) {
                        finish(result)
                    }
                }
            )
            controller.modalPresentationStyle = .fullScreen
            presenter.present(controller, animated: true)
        }
    }

    @MainActor
    private static func topViewController() -> UIViewController? {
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
}

#if os(iOS)
private final class PenCaptureViewController: UIViewController {
    private let experimentID: String
    private let question: String
    private let mode: PenProbeMode
    private let instruction: String
    private let onResult: (ExperimentResult) -> Void

    private let canvas: InkCanvas
    private let statusLabel = UILabel()
    private var didFinish = false

    init(
        experimentID: String,
        question: String,
        mode: PenProbeMode,
        instruction: String,
        onResult: @escaping (ExperimentResult) -> Void
    ) {
        self.experimentID = experimentID
        self.question = question
        self.mode = mode
        self.instruction = instruction
        self.onResult = onResult
        self.canvas = InkCanvas(mode: mode)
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
        titleLabel.text = experimentID
        titleLabel.font = .preferredFont(forTextStyle: .headline)

        let skipButton = UIButton(type: .system)
        skipButton.setTitle("Skip (needs pen & hand)", for: .normal)
        skipButton.addTarget(self, action: #selector(skipTapped), for: .touchUpInside)
        skipButton.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        let headerRow = UIStackView(arrangedSubviews: [titleLabel, UIView(), skipButton])
        headerRow.axis = .horizontal
        headerRow.alignment = .center

        let instructionLabel = UILabel()
        instructionLabel.text = instruction
        instructionLabel.font = .preferredFont(forTextStyle: .body)
        instructionLabel.numberOfLines = 0
        instructionLabel.setContentHuggingPriority(.required, for: .vertical)

        statusLabel.text = "Waiting for Apple Pencil..."
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        statusLabel.setContentHuggingPriority(.required, for: .vertical)

        canvas.setContentHuggingPriority(.defaultLow, for: .vertical)

        let stack = UIStackView(arrangedSubviews: [headerRow, instructionLabel, statusLabel, canvas])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16)
        ])

        canvas.onStatusUpdate = { [weak self] text in
            self?.statusLabel.text = text
        }
        canvas.onComplete = { [weak self] outcome in
            guard let self, !self.didFinish else { return }
            self.didFinish = true
            let result = ExperimentResult(
                id: self.experimentID,
                question: self.question,
                status: outcome.status,
                durationMs: outcome.durationMs,
                metrics: outcome.metrics,
                samples: outcome.samples,
                notes: outcome.notes
            )
            self.onResult(result)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        canvas.invalidate()
    }

    @objc private func skipTapped() {
        guard !didFinish else { return }
        didFinish = true
        canvas.invalidate()
        let result = ExperimentResult(
            id: experimentID,
            question: question,
            status: .skipped,
            durationMs: 0,
            metrics: [:],
            samples: [],
            notes: "needs pen and hand"
        )
        onResult(result)
    }
}
#endif
