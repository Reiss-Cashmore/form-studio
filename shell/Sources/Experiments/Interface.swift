import Darwin
import Foundation
import QuartzCore
import SwiftUI
import UIKit

// MARK: - Shared Helpers

private func currentPhysFootprintBytes() -> UInt64? {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
        infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
        }
    }
    guard kerr == KERN_SUCCESS else {
        return nil
    }
    return info.phys_footprint
}

private func bytesToMB(_ bytes: UInt64) -> Double {
    Double(bytes) / (1024.0 * 1024.0)
}

private func percentile95(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let idx = min(sorted.count - 1, Int(ceil(0.95 * Double(sorted.count))) - 1)
    return sorted[max(0, idx)]
}

@MainActor
private func activeWindowScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
}

@MainActor
private func topViewController(in scene: UIWindowScene) -> UIViewController? {
    let keyWindow = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
    var current = keyWindow?.rootViewController
    while let presented = current?.presentedViewController {
        current = presented
    }
    return current
}

private struct FrameMetrics {
    let callbacks: Int
    let durationSeconds: Double
    let callbacksPerSecond: Double
    let droppedFrames: Int
    let maxDeltaMs: Double?
    let p95DeltaMs: Double?
    let sampleDeltasMs: [Double]
}

private final class DisplayLinkTracker: NSObject {
    private var displayLink: CADisplayLink?
    private var firstTimestamp: CFTimeInterval?
    private var lastTimestamp: CFTimeInterval?
    private var callbackCount = 0
    private var droppedFrames = 0
    private var deltasMs: [Double] = []

    func start() {
        _ = stop()
        firstTimestamp = nil
        lastTimestamp = nil
        callbackCount = 0
        droppedFrames = 0
        deltasMs = []

        let link = CADisplayLink(target: self, selector: #selector(handleTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func stop() -> FrameMetrics {
        displayLink?.invalidate()
        displayLink = nil

        let elapsed: Double
        if let first = firstTimestamp, let last = lastTimestamp, last > first {
            elapsed = last - first
        } else {
            elapsed = 0
        }
        let fps = elapsed > 0 ? Double(callbackCount) / elapsed : 0
        return FrameMetrics(
            callbacks: callbackCount,
            durationSeconds: elapsed,
            callbacksPerSecond: fps,
            droppedFrames: droppedFrames,
            maxDeltaMs: deltasMs.max(),
            p95DeltaMs: percentile95(deltasMs),
            sampleDeltasMs: Array(deltasMs.prefix(20))
        )
    }

    @objc private func handleTick(_ link: CADisplayLink) {
        callbackCount += 1
        if firstTimestamp == nil {
            firstTimestamp = link.timestamp
        }
        if let prev = lastTimestamp {
            let dt = link.timestamp - prev
            if dt > 0 {
                deltasMs.append(dt * 1000.0)
                let expected = (link.targetTimestamp - link.timestamp) > 0
                    ? (link.targetTimestamp - link.timestamp)
                    : (link.duration > 0 ? link.duration : (1.0 / 60.0))
                if dt > expected * 1.5 {
                    let missed = max(1, Int((dt / expected).rounded()) - 1)
                    droppedFrames += missed
                }
            }
        }
        lastTimestamp = link.timestamp
    }
}

private struct RichRowData {
    let index: Int
    let title: String
    let subtitle: String
    let badge: String
    let tint: UIColor

    static func make(index: Int) -> RichRowData {
        let palette: [UIColor] = [.systemBlue, .systemTeal, .systemIndigo, .systemOrange, .systemGreen]
        return RichRowData(
            index: index,
            title: "Row \(index) — Feature",
            subtitle: "Measured probe payload item #\(index) for scroll comparison",
            badge: index % 3 == 0 ? "PASS" : "ITEM",
            tint: palette[index % palette.count]
        )
    }
}

// MARK: - 1. list-scroll

struct ListScrollExperiment: Experiment {
    let id = "list-scroll"
    let question = "A long feed in SwiftUI List: 5,000 rich rows, 5 s programmatic scroll"
    let needs: Set<ExperimentNeed> = [.nothing]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = ProcessInfo.processInfo.systemUptime
        guard let scene = activeWindowScene(), let presenter = topViewController(in: scene) else {
            let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs,
                notes: "No active UIWindowScene or presenter view controller"
            )
        }

        let memBefore = currentPhysFootprintBytes()
        let tracker = DisplayLinkTracker()

        let frameMetrics: FrameMetrics = await withCheckedContinuation { continuation in
            var resumed = false
            let finish: () -> Void = {
                guard !resumed else { return }
                resumed = true
                let metrics = tracker.stop()
                presenter.dismiss(animated: false) {
                    continuation.resume(returning: metrics)
                }
            }

            let view = ListScrollProbeView(onStart: {
                tracker.start()
            }, onComplete: {
                finish()
            })
            let host = UIHostingController(rootView: view)
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)
        }

        let memAfter = currentPhysFootprintBytes()
        let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))

        var metrics: [String: JSONValue] = [
            "row_count": .number(5000),
            "display_link_callbacks": .number(Double(frameMetrics.callbacks)),
            "scroll_duration_s": .number(frameMetrics.durationSeconds),
            "display_link_callbacks_per_s": .number(frameMetrics.callbacksPerSecond),
            "dropped_frames": .number(Double(frameMetrics.droppedFrames)),
        ]
        if let maxDelta = frameMetrics.maxDeltaMs {
            metrics["max_frame_delta_ms"] = .number(maxDelta)
        }
        if let p95Delta = frameMetrics.p95DeltaMs {
            metrics["p95_frame_delta_ms"] = .number(p95Delta)
        }
        if let memBefore {
            metrics["phys_footprint_before_mb"] = .number(bytesToMB(memBefore))
        }
        if let memAfter {
            metrics["phys_footprint_after_mb"] = .number(bytesToMB(memAfter))
        }
        if let memBefore, let memAfter {
            let delta = Int64(memAfter) - Int64(memBefore)
            metrics["phys_footprint_delta_mb"] = .number(Double(delta) / (1024.0 * 1024.0))
        }

        let samples: [JSONValue] = frameMetrics.sampleDeltasMs.map { .number($0) }
        return ExperimentResult(
            id: id,
            question: question,
            status: frameMetrics.callbacks > 0 ? .pass : .fail,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: samples,
            notes: "display link callbacks/s; dropped frames counted from CADisplayLink timestamp gaps > 1.5x frame interval"
        )
    }
}

private struct ListScrollProbeView: View {
    let onStart: () -> Void
    let onComplete: () -> Void

    @State private var targetRow = 0

    var body: some View {
        ScrollViewReader { proxy in
            List(0..<5000, id: \.self) { index in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(uiColor: RichRowData.make(index: index).tint))
                        .frame(width: 32, height: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Row \(index) — Feature")
                            .font(.headline)
                            .lineLimit(1)
                        Text("Measured probe payload item #\(index) for scroll comparison")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(index % 3 == 0 ? "PASS" : "ITEM")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.15))
                        .clipShape(Capsule())
                }
                .id(index)
            }
            .listStyle(.plain)
            .task {
                onStart()
                let deadline = Date().addingTimeInterval(5.0)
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

// MARK: - 2. collection-scroll

struct CollectionScrollExperiment: Experiment {
    let id = "collection-scroll"
    let question = "The same 5,000 rich rows in UICollectionView with compositional layout and prefetching"
    let needs: Set<ExperimentNeed> = [.nothing]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = ProcessInfo.processInfo.systemUptime
        guard let scene = activeWindowScene(), let presenter = topViewController(in: scene) else {
            let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs,
                notes: "No active UIWindowScene or presenter view controller"
            )
        }

        let memBefore = currentPhysFootprintBytes()
        let tracker = DisplayLinkTracker()

        let (frameMetrics, prefetchedCount): (FrameMetrics, Int) = await withCheckedContinuation { continuation in
            var resumed = false
            let finish: (Int) -> Void = { prefetched in
                guard !resumed else { return }
                resumed = true
                let metrics = tracker.stop()
                presenter.dismiss(animated: false) {
                    continuation.resume(returning: (metrics, prefetched))
                }
            }

            let view = CollectionScrollRepresentable(
                onStart: { tracker.start() },
                onComplete: { prefetched in finish(prefetched) }
            )
            let host = UIHostingController(rootView: view)
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)
        }

        let memAfter = currentPhysFootprintBytes()
        let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))

        var metrics: [String: JSONValue] = [
            "row_count": .number(5000),
            "prefetched_items": .number(Double(prefetchedCount)),
            "display_link_callbacks": .number(Double(frameMetrics.callbacks)),
            "scroll_duration_s": .number(frameMetrics.durationSeconds),
            "display_link_callbacks_per_s": .number(frameMetrics.callbacksPerSecond),
            "dropped_frames": .number(Double(frameMetrics.droppedFrames)),
        ]
        if let maxDelta = frameMetrics.maxDeltaMs {
            metrics["max_frame_delta_ms"] = .number(maxDelta)
        }
        if let p95Delta = frameMetrics.p95DeltaMs {
            metrics["p95_frame_delta_ms"] = .number(p95Delta)
        }
        if let memBefore {
            metrics["phys_footprint_before_mb"] = .number(bytesToMB(memBefore))
        }
        if let memAfter {
            metrics["phys_footprint_after_mb"] = .number(bytesToMB(memAfter))
        }
        if let memBefore, let memAfter {
            let delta = Int64(memAfter) - Int64(memBefore)
            metrics["phys_footprint_delta_mb"] = .number(Double(delta) / (1024.0 * 1024.0))
        }

        let samples: [JSONValue] = frameMetrics.sampleDeltasMs.map { .number($0) }
        return ExperimentResult(
            id: id,
            question: question,
            status: frameMetrics.callbacks > 0 ? .pass : .fail,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: samples,
            notes: "display link callbacks/s; dropped frames counted from CADisplayLink timestamp gaps > 1.5x frame interval"
        )
    }
}

private struct CollectionScrollRepresentable: UIViewControllerRepresentable {
    let onStart: () -> Void
    let onComplete: (Int) -> Void

    func makeUIViewController(context: Context) -> CollectionScrollViewController {
        CollectionScrollViewController(onStart: onStart, onComplete: onComplete)
    }

    func updateUIViewController(_ uiViewController: CollectionScrollViewController, context: Context) {}
}

private final class CollectionScrollViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDataSourcePrefetching {
    private let onStart: () -> Void
    private let onComplete: (Int) -> Void
    private var collectionView: UICollectionView?
    private var timer: Timer?
    private var targetRow = 0
    private var cache: [Int: RichRowData] = [:]
    private var prefetchedCount = 0

    init(onStart: @escaping () -> Void, onComplete: @escaping (Int) -> Void) {
        self.onStart = onStart
        self.onComplete = onComplete
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let itemSize = NSCollectionLayoutSize(
            widthDimension: .fractionalWidth(1.0),
            heightDimension: .estimated(64)
        )
        let item = NSCollectionLayoutItem(layoutSize: itemSize)
        let groupSize = NSCollectionLayoutSize(
            widthDimension: .fractionalWidth(1.0),
            heightDimension: .estimated(64)
        )
        let group = NSCollectionLayoutGroup.vertical(layoutSize: groupSize, subitems: [item])
        let section = NSCollectionLayoutSection(group: group)
        let layout = UICollectionViewCompositionalLayout(section: section)

        let cv = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        cv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cv.backgroundColor = .systemBackground
        cv.dataSource = self
        cv.prefetchDataSource = self
        cv.register(RichCollectionCell.self, forCellWithReuseIdentifier: RichCollectionCell.reuseID)
        view.addSubview(cv)
        collectionView = cv
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard timer == nil else { return }
        onStart()
        let deadline = Date().addingTimeInterval(5.0)
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else {
                    t.invalidate()
                    return
                }
                if Date() >= deadline {
                    t.invalidate()
                    self.onComplete(self.prefetchedCount)
                    return
                }
                self.targetRow = (self.targetRow + 45) % 5000
                let indexPath = IndexPath(item: self.targetRow, section: 0)
                self.collectionView?.scrollToItem(at: indexPath, at: .top, animated: false)
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        timer?.invalidate()
        timer = nil
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        5000
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        guard let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: RichCollectionCell.reuseID,
            for: indexPath
        ) as? RichCollectionCell else {
            return UICollectionViewCell()
        }
        let row = cache[indexPath.item] ?? RichRowData.make(index: indexPath.item)
        cell.configure(with: row)
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            if cache[indexPath.item] == nil {
                cache[indexPath.item] = RichRowData.make(index: indexPath.item)
                prefetchedCount += 1
            }
        }
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            cache.removeValue(forKey: indexPath.item)
        }
    }
}

private final class RichCollectionCell: UICollectionViewCell {
    static let reuseID = "RichCollectionCell"

    private let swatch = UIView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let badgeLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)

        swatch.layer.cornerRadius = 6
        swatch.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.numberOfLines = 1
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = .preferredFont(forTextStyle: .subheadline)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 1
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        badgeLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        badgeLabel.textColor = .systemBlue
        badgeLabel.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.15)
        badgeLabel.layer.cornerRadius = 8
        badgeLabel.clipsToBounds = true
        badgeLabel.textAlignment = .center
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(swatch)
        contentView.addSubview(textStack)
        contentView.addSubview(badgeLabel)

        NSLayoutConstraint.activate([
            swatch.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            swatch.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            swatch.widthAnchor.constraint(equalToConstant: 32),
            swatch.heightAnchor.constraint(equalToConstant: 32),

            textStack.leadingAnchor.constraint(equalTo: swatch.trailingAnchor, constant: 12),
            textStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            textStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),

            badgeLabel.leadingAnchor.constraint(greaterThanOrEqualTo: textStack.trailingAnchor, constant: 8),
            badgeLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            badgeLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            badgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            badgeLabel.heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(with row: RichRowData) {
        swatch.backgroundColor = row.tint
        titleLabel.text = row.title
        subtitleLabel.text = row.subtitle
        badgeLabel.text = row.badge
    }
}

// MARK: - 3. markdown

struct MarkdownExperiment: Experiment {
    let id = "markdown"
    let question = "Reply text: 1,000 Markdown blocks parsed with AttributedString and laid out in Text"
    let needs: Set<ExperimentNeed> = [.nothing]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let start = ProcessInfo.processInfo.systemUptime
        let result = await MainActor.run {
            let memBefore = currentPhysFootprintBytes()
            let blocks = Self.makeBlocks(count: 1000)

            var parseTimesMs: [Double] = []
            var layoutTimesMs: [Double] = []
            var combinedTimesMs: [Double] = []
            parseTimesMs.reserveCapacity(blocks.count)
            layoutTimesMs.reserveCapacity(blocks.count)
            combinedTimesMs.reserveCapacity(blocks.count)

            let host = UIHostingController(rootView: Text(""))
            let layoutBounds = CGSize(width: 340, height: CGFloat.greatestFiniteMagnitude)
            var parseFailures = 0

            for block in blocks {
                let t0 = ProcessInfo.processInfo.systemUptime
                let attributed: AttributedString
                do {
                    attributed = try AttributedString(markdown: block)
                } catch {
                    parseFailures += 1
                    attributed = AttributedString(block)
                }
                let t1 = ProcessInfo.processInfo.systemUptime

                host.rootView = Text(attributed)
                _ = host.sizeThatFits(in: layoutBounds)
                let t2 = ProcessInfo.processInfo.systemUptime

                let pMs = (t1 - t0) * 1000.0
                let lMs = (t2 - t1) * 1000.0
                parseTimesMs.append(pMs)
                layoutTimesMs.append(lMs)
                combinedTimesMs.append(pMs + lMs)
            }

            let memAfter = currentPhysFootprintBytes()
            let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))

            let parseTotal = parseTimesMs.reduce(0, +)
            let layoutTotal = layoutTimesMs.reduce(0, +)
            let combinedTotal = combinedTimesMs.reduce(0, +)

            var metrics: [String: JSONValue] = [
                "block_count": .number(Double(blocks.count)),
                "parse_failures": .number(Double(parseFailures)),
                "parse_total_ms": .number(parseTotal),
                "layout_total_ms": .number(layoutTotal),
                "combined_total_ms": .number(combinedTotal),
            ]
            if let p95Parse = percentile95(parseTimesMs) {
                metrics["parse_p95_ms"] = .number(p95Parse)
            }
            if let p95Layout = percentile95(layoutTimesMs) {
                metrics["layout_p95_ms"] = .number(p95Layout)
            }
            if let p95Combined = percentile95(combinedTimesMs) {
                metrics["combined_p95_ms"] = .number(p95Combined)
            }
            if let memBefore, let memAfter {
                let delta = Int64(memAfter) - Int64(memBefore)
                metrics["phys_footprint_delta_mb"] = .number(Double(delta) / (1024.0 * 1024.0))
            }

            let samples: [JSONValue] = combinedTimesMs.prefix(10).enumerated().map { idx, ms in
                .object([
                    "block": .number(Double(idx)),
                    "parse_ms": .number(parseTimesMs[idx]),
                    "layout_ms": .number(layoutTimesMs[idx]),
                    "total_ms": .number(ms),
                ])
            }

            return ExperimentResult(
                id: id,
                question: question,
                status: parseFailures == 0 ? .pass : .fail,
                durationMs: elapsedMs,
                metrics: metrics,
                samples: samples,
                notes: "AttributedString(markdown:) + UIHostingController<Text>.sizeThatFits(width: 340)"
            )
        }
        span.end("status=\(result.status.rawValue)")
        return result
    }

    private static func makeBlocks(count: Int) -> [String] {
        let templates = [
            "**Step %d:** Verify wall thickness `>= 1.8 mm` and export [STEP](https://formstudio.local:8443/file/out.step).",
            "### Check %d\n- Safety factor: *3.2* (target >= 2.5)\n- Mass: `142.4 g`",
            "Design revision %d passed `verify(project)` with **0 open items** and `done == true`.",
            "Note %d: Chamfer `1.0 mm` along the outer rim before slicing with *PrusaSlicer*.",
        ]
        return (0..<count).map { idx in
            String(format: templates[idx % templates.count], idx)
        }
    }
}

// MARK: - 4. layout

struct LayoutExperiment: Experiment {
    let id = "layout"
    let question = "NavigationSplitView columns, size classes, safe areas, and scene sizes on resize/rotation"
    let needs: Set<ExperimentNeed> = [.nothing, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = ProcessInfo.processInfo.systemUptime
        guard let scene = activeWindowScene(), let presenter = topViewController(in: scene) else {
            let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs,
                notes: "No active UIWindowScene or presenter view controller"
            )
        }

        let snapshots: [JSONValue] = await withCheckedContinuation { continuation in
            var resumed = false
            let finish: ([JSONValue]) -> Void = { recorded in
                guard !resumed else { return }
                resumed = true
                presenter.dismiss(animated: false) {
                    continuation.resume(returning: recorded)
                }
            }

            let view = LayoutProbeView(onDone: finish)
            let host = UIHostingController(rootView: view)
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)
        }

        let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
        let metrics: [String: JSONValue] = [
            "observations": .number(Double(snapshots.count)),
        ]
        return ExperimentResult(
            id: id,
            question: question,
            status: snapshots.isEmpty ? .fail : .pass,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: snapshots,
            notes: "Rotate through all four orientations and tap Done"
        )
    }
}

private struct LayoutProbeView: View {
    let onDone: ([JSONValue]) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var snapshots: [JSONValue] = []

    var body: some View {
        GeometryReader { proxy in
            NavigationSplitView(columnVisibility: $columnVisibility) {
                List {
                    Text("Sidebar")
                    Text("Observations: \(snapshots.count)")
                }
                .navigationTitle("Layout")
            } content: {
                VStack(spacing: 12) {
                    Text("Size: \(Int(proxy.size.width)) x \(Int(proxy.size.height))")
                    Text("Horizontal: \(sizeClassName(horizontalSizeClass))")
                    Text("Vertical: \(sizeClassName(verticalSizeClass))")
                    Text("Safe Area T/B/L/R: \(Int(proxy.safeAreaInsets.top))/\(Int(proxy.safeAreaInsets.bottom))/\(Int(proxy.safeAreaInsets.leading))/\(Int(proxy.safeAreaInsets.trailing))")
                    Button("Done") {
                        onDone(snapshots)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
                .navigationTitle("Content")
            } detail: {
                VStack(spacing: 12) {
                    Text("Rotate the iPad to record all 4 orientations, then tap Done.")
                        .multilineTextAlignment(.center)
                    Button("Done") {
                        onDone(snapshots)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
                .navigationTitle("Detail")
            }
            .onAppear {
                recordSnapshot(size: proxy.size, safeArea: proxy.safeAreaInsets)
            }
            .onChange(of: proxy.size) { _, newSize in
                recordSnapshot(size: newSize, safeArea: proxy.safeAreaInsets)
            }
            .onChange(of: horizontalSizeClass) { _, _ in
                recordSnapshot(size: proxy.size, safeArea: proxy.safeAreaInsets)
            }
            .onChange(of: columnVisibility) { _, _ in
                recordSnapshot(size: proxy.size, safeArea: proxy.safeAreaInsets)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
                recordSnapshot(size: proxy.size, safeArea: proxy.safeAreaInsets)
            }
        }
    }

    private func recordSnapshot(size: CGSize, safeArea: EdgeInsets) {
        let scene = activeWindowScene()
        let sceneSize = scene?.coordinateSpace.bounds.size ?? .zero
        let orientation = orientationName(scene?.interfaceOrientation)
        let columns: String
        switch columnVisibility {
        case .all:
            columns = "all"
        case .doubleColumn:
            columns = "doubleColumn"
        case .detailOnly:
            columns = "detailOnly"
        default:
            columns = "automatic"
        }

        let entry: JSONValue = .object([
            "width": .number(Double(size.width)),
            "height": .number(Double(size.height)),
            "scene_width": .number(Double(sceneSize.width)),
            "scene_height": .number(Double(sceneSize.height)),
            "horizontal_size_class": .string(sizeClassName(horizontalSizeClass)),
            "vertical_size_class": .string(sizeClassName(verticalSizeClass)),
            "column_visibility": .string(columns),
            "orientation": .string(orientation),
            "safe_top": .number(Double(safeArea.top)),
            "safe_bottom": .number(Double(safeArea.bottom)),
            "safe_leading": .number(Double(safeArea.leading)),
            "safe_trailing": .number(Double(safeArea.trailing)),
        ])
        snapshots.append(entry)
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
}

// MARK: - 5. display

struct DisplayExperiment: Experiment {
    let id = "display"
    let question = "What is the maximumFramesPerSecond of the screen the view is on?"
    let needs: Set<ExperimentNeed> = [.nothing]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let start = ProcessInfo.processInfo.systemUptime
        let result = await MainActor.run {
            let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            guard let scene = activeWindowScene() else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .fail,
                    durationMs: elapsedMs,
                    metrics: [:],
                    samples: [],
                    notes: "No active UIWindowScene; did not fall back to UIScreen.main"
                )
            }

            let maxFPS = scene.screen.maximumFramesPerSecond
            return ExperimentResult(
                id: id,
                question: question,
                status: .pass,
                durationMs: elapsedMs,
                metrics: [
                    "maximum_frames_per_second": .number(Double(maxFPS)),
                ],
                samples: [],
                notes: "UIWindowScene.screen.maximumFramesPerSecond; no gesture-performance API exists"
            )
        }
        span.end("status=\(result.status.rawValue)")
        return result
    }
}

// MARK: - 6. keyboard

struct KeyboardExperiment: Experiment {
    let id = "keyboard"
    let question = "Growing composer with TextField(..., axis: .vertical) and on-screen keyboard"
    let needs: Set<ExperimentNeed> = [.hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        let result = await runOnMain()
        span.end("status=\(result.status.rawValue)")
        return result
    }

    @MainActor
    private func runOnMain() async -> ExperimentResult {
        let start = ProcessInfo.processInfo.systemUptime
        guard let scene = activeWindowScene(), let presenter = topViewController(in: scene) else {
            let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs,
                notes: "No active UIWindowScene or presenter view controller"
            )
        }

        let outcome: KeyboardProbeOutcome = await withCheckedContinuation { continuation in
            var resumed = false
            let finish: (KeyboardProbeOutcome) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                presenter.dismiss(animated: false) {
                    continuation.resume(returning: value)
                }
            }

            let view = KeyboardProbeView(onFinish: finish)
            let host = UIHostingController(rootView: view)
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: false)
        }

        let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
        if !outcome.keyboardAppeared {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs,
                metrics: [:],
                samples: outcome.samples,
                notes: "missing: no on-screen keyboard appeared within 5 s (hardware keyboard attached)"
            )
        }

        var metrics: [String: JSONValue] = [
            "keyboard_height": .number(outcome.keyboardHeight),
            "safe_area_bottom_before": .number(outcome.safeAreaBottomBefore),
            "safe_area_bottom_after": .number(outcome.safeAreaBottomAfter),
            "safe_area_bottom_delta": .number(outcome.safeAreaBottomAfter - outcome.safeAreaBottomBefore),
            "scroll_bounce_delta_pt": .number(outcome.scrollBounceDelta),
        ]
        if let animMs = outcome.animationDurationMs {
            metrics["keyboard_animation_ms"] = .number(animMs)
        }

        return ExperimentResult(
            id: id,
            question: question,
            status: .pass,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: outcome.samples,
            notes: ""
        )
    }
}

private struct KeyboardProbeOutcome {
    let keyboardAppeared: Bool
    let keyboardHeight: Double
    let safeAreaBottomBefore: Double
    let safeAreaBottomAfter: Double
    let scrollBounceDelta: Double
    let animationDurationMs: Double?
    let samples: [JSONValue]
}

private struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct KeyboardProbeView: View {
    let onFinish: (KeyboardProbeOutcome) -> Void

    @State private var text = ""
    @FocusState private var isFocused: Bool
    @State private var safeAreaBefore: Double = 0
    @State private var safeAreaAfter: Double = 0
    @State private var keyboardHeight: Double = 0
    @State private var animDurationMs: Double?
    @State private var keyboardAppeared = false
    @State private var baselineOffset: CGFloat?
    @State private var maxBounceDelta: CGFloat = 0
    @State private var samples: [JSONValue] = []
    @State private var timeoutTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { outer in
            VStack(spacing: 0) {
                HStack {
                    Text("Keyboard Probe")
                        .font(.headline)
                    Spacer()
                    Button("Done") {
                        timeoutTask?.cancel()
                        onFinish(KeyboardProbeOutcome(
                            keyboardAppeared: keyboardAppeared,
                            keyboardHeight: keyboardHeight,
                            safeAreaBottomBefore: safeAreaBefore,
                            safeAreaBottomAfter: safeAreaAfter,
                            scrollBounceDelta: Double(maxBounceDelta),
                            animationDurationMs: animDurationMs,
                            samples: samples
                        ))
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        GeometryReader { marker in
                            Color.clear
                                .preference(key: ScrollOffsetKey.self, value: marker.frame(in: .named("kb-scroll")).minY)
                        }
                        .frame(height: 1)

                        ForEach(0..<30, id: \.self) { idx in
                            Text("Message #\(idx): tap or type to observe keyboard safe-area and scroll bounce.")
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.secondary.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .padding()
                }
                .coordinateSpace(name: "kb-scroll")
                .onPreferenceChange(ScrollOffsetKey.self) { offset in
                    if baselineOffset == nil {
                        baselineOffset = offset
                    } else if let base = baselineOffset {
                        let delta = abs(offset - base)
                        if delta > maxBounceDelta {
                            maxBounceDelta = delta
                        }
                    }
                }

                TextField("Type a multi-line message...", text: $text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...6)
                    .focused($isFocused)
                    .padding()
            }
            .onAppear {
                safeAreaBefore = Double(outer.safeAreaInsets.bottom)
                safeAreaAfter = safeAreaBefore
                isFocused = true

                timeoutTask = Task {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if !Task.isCancelled && !keyboardAppeared {
                        await MainActor.run {
                            onFinish(KeyboardProbeOutcome(
                                keyboardAppeared: false,
                                keyboardHeight: 0,
                                safeAreaBottomBefore: safeAreaBefore,
                                safeAreaBottomAfter: safeAreaAfter,
                                scrollBounceDelta: Double(maxBounceDelta),
                                animationDurationMs: nil,
                                samples: samples
                            ))
                        }
                    }
                }
            }
            .onChange(of: outer.safeAreaInsets.bottom) { _, newBottom in
                safeAreaAfter = Double(newBottom)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { note in
                let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
                let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double
                let height = Double(frame.height)
                if height > 0 {
                    keyboardAppeared = true
                    keyboardHeight = height
                    if let duration {
                        animDurationMs = duration * 1000.0
                    }
                    safeAreaAfter = Double(outer.safeAreaInsets.bottom)
                    samples.append(.object([
                        "event": .string("keyboardDidShow"),
                        "height": .number(height),
                        "safe_bottom": .number(safeAreaAfter),
                        "bounce_delta": .number(Double(maxBounceDelta)),
                    ]))
                }
            }
            .onDisappear {
                timeoutTask?.cancel()
            }
        }
    }
}

// MARK: - 7. share

struct ShareExperiment: Experiment {
    let id = "share"
    let question = "The downloaded STEP through ShareLink to Save to Files"
    let needs: Set<ExperimentNeed> = [.engine, .design, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        defer { span.end() }
        let start = ProcessInfo.processInfo.systemUptime
        guard let engine else {
            let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs,
                metrics: [:],
                samples: [],
                notes: "no engine"
            )
        }

        do {
            let projects = try await engine.listProjects()
            guard let stepPath = try await Self.findSTEPOutputPath(in: projects, engine: engine) else {
                let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs,
                    metrics: [:],
                    samples: [],
                    notes: "no STEP output file found in projects"
                )
            }

            let download = try await engine.download(stepPath)
            let filename = URL(fileURLWithPath: stepPath).lastPathComponent
            let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(
                filename.isEmpty ? "probe-part.step" : filename
            )
            try download.data.write(to: fileURL, options: .atomic)

            let confirmed = await presentShareSheet(fileURL: fileURL, fileBytes: download.bytes)

            let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            return ExperimentResult(
                id: id,
                question: question,
                status: confirmed ? .pass : .fail,
                durationMs: elapsedMs,
                metrics: [
                    "file_bytes": .number(Double(download.bytes)),
                    "download_ms": .number(Double(download.durationMs)),
                ],
                samples: [.string(fileURL.absoluteString)],
                notes: confirmed ? "Saved via ShareLink" : "Share cancelled or failed"
            )
        } catch {
            let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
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

    @MainActor
    private func presentShareSheet(fileURL: URL, fileBytes: Int64) async -> Bool {
        guard let scene = activeWindowScene(), let presenter = topViewController(in: scene) else {
            return false
        }
        return await withCheckedContinuation { continuation in
            var resumed = false
            let finish: (Bool) -> Void = { ok in
                guard !resumed else { return }
                resumed = true
                presenter.dismiss(animated: false) {
                    continuation.resume(returning: ok)
                }
            }
            let view = ShareProbeView(fileURL: fileURL, fileBytes: fileBytes, onComplete: finish)
            let host = UIHostingController(rootView: view)
            host.modalPresentationStyle = .formSheet
            host.isModalInPresentation = true
            presenter.present(host, animated: false)
        }
    }

    private struct ShareOutputsPayload: Decodable {
        struct Entry: Decodable {
            let file: String
            let url: String?
        }
        let files: [Entry]
    }

    private static func findSTEPOutputPath(in projects: [JSONValue], engine: Engine) async throws -> String? {
        for project in projects {
            guard case .object(let dict) = project,
                  dict["error"] == nil || dict["error"] == .null,
                  case .string(let pid) = dict["id"], !pid.isEmpty else { continue }
            let outputs: ShareOutputsPayload = try await engine.request("/api/projects/\(pid)/outputs")
            if let entry = outputs.files.first(where: {
                let lower = $0.file.lowercased()
                return lower.hasSuffix(".step") || lower.hasSuffix(".stp")
            }) {
                return entry.url ?? "/api/projects/\(pid)/file/outputs/\(entry.file)"
            }
        }
        return nil
    }
}

private struct ShareProbeView: View {
    let fileURL: URL
    let fileBytes: Int64
    let onComplete: (Bool) -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("STEP File Ready")
                    .font(.headline)
                Text("\(fileURL.lastPathComponent) (\(fileBytes) bytes)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                ShareLink("Share STEP to Files", item: fileURL)
                    .buttonStyle(.borderedProminent)
                HStack(spacing: 16) {
                    Button("Saved to Files (Pass)") {
                        onComplete(true)
                    }
                    .buttonStyle(.bordered)
                    Button("Cancel (Fail)") {
                        onComplete(false)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding()
            .navigationTitle("Share Probe")
        }
    }
}
