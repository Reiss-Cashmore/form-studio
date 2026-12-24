import Foundation
import SwiftUI
import UIKit

/// Read-only 2D sketch preview fetched from `GET /api/projects/<id>/sketch?feature=<fid>`.
///
/// Decodes the canonical sketch entities, constraints, solver output and `<fid>_` parameter values,
/// then draws them in a pan/zoomable SwiftUI `Canvas` with CAD Y-up coordinates flipped to screen Y-down.
struct SketchPreviewView: View {
    @ObservedObject var appState: AppState
    let projectID: String
    let featureID: String

    @State private var payload: SketchPayload?
    @State private var drawing: SketchDrawingModel = .empty
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var zoom: CGFloat = 1
    @State private var baseZoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var basePan: CGSize = .zero

    init(appState: AppState, projectID: String, featureID: String) {
        self.appState = appState
        self.projectID = projectID
        self.featureID = featureID
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            GeometryReader { proxy in
                if proxy.size.width >= 640 {
                    HStack(spacing: 0) {
                        canvasArea
                        Divider()
                        metadataPanel
                            .frame(width: 236)
                    }
                } else {
                    VStack(spacing: 0) {
                        canvasArea
                        Divider()
                        metadataPanel
                            .frame(maxHeight: 190)
                    }
                }
            }
        }
        .background(Color(uiColor: .systemBackground))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(projectID)|\(featureID)") {
            await loadSketch()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: featureID)
                    .font(.headline)
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)

                if let kind = nonEmpty(payload?.kind) {
                    Text(verbatim: "Sketch · \(kind)")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                } else {
                    Text(verbatim: "Sketch preview")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }

            Spacer(minLength: 8)

            if let solved = payload?.solved, solved.ok {
                badge(
                    solved.fullyConstrained ? "fully constrained" : "DOF \(solved.dof)",
                    color: solved.fullyConstrained ? Color.green : Color.orange
                )
                .accessibilityIdentifier("sketch-constraint-status")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Canvas

    private var canvasArea: some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                Color(uiColor: .secondarySystemBackground)
                Canvas { context, size in
                    drawSketch(in: &context, size: size)
                }
                .contentShape(Rectangle())
                .gesture(panGesture)
                .simultaneousGesture(zoomGesture)
                .accessibilityIdentifier("sketch-canvas")

                statusOverlay
            }

            Button("Fit") {
                resetView()
            }
            .font(.caption2)
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .padding(8)
            .accessibilityIdentifier("sketch-fit")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    @ViewBuilder
    private var statusOverlay: some View {
        if isLoading {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(verbatim: "Loading sketch…")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
            .padding(8)
            .background(
                Color(uiColor: .systemBackground).opacity(0.88),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .allowsHitTesting(false)
        } else if let loadError, !loadError.isEmpty {
            VStack(spacing: 8) {
                Text(verbatim: loadError)
                    .font(.caption)
                    .foregroundStyle(Color.red)
                    .multilineTextAlignment(.center)
                Button("Retry") {
                    Task {
                        await loadSketch()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(12)
            .frame(maxWidth: 300)
            .background(
                Color(uiColor: .systemBackground).opacity(0.92),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .padding(12)
        } else if let solved = payload?.solved, !solved.ok {
            VStack(spacing: 6) {
                Text(verbatim: "Sketch did not solve")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.red)
                if let error = nonEmpty(solved.error) {
                    Text(verbatim: error)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                }
                if let hint = nonEmpty(solved.hint) {
                    Text(verbatim: hint)
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(12)
            .frame(maxWidth: 300)
            .background(
                Color(uiColor: .systemBackground).opacity(0.92),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .padding(12)
            .allowsHitTesting(false)
        } else if drawing.isEmpty && payload == nil && !isLoading {
            Text(verbatim: "No sketch loaded")
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .allowsHitTesting(false)
        } else if drawing.isEmpty && !isLoading {
            Text(verbatim: "No sketch geometry")
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .allowsHitTesting(false)
        }
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                pan = CGSize(
                    width: basePan.width + value.translation.width,
                    height: basePan.height + value.translation.height
                )
            }
            .onEnded { _ in
                basePan = pan
            }
    }

    private var zoomGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let next = baseZoom * value.magnification
                zoom = min(max(next, 0.25), 20)
            }
            .onEnded { _ in
                baseZoom = zoom
            }
    }

    private func resetView() {
        zoom = 1
        baseZoom = 1
        pan = .zero
        basePan = .zero
    }

    private func drawSketch(in context: inout GraphicsContext, size: CGSize) {
        let model = drawing
        guard !model.isEmpty, !model.bounds.isEmpty, size.width > 1, size.height > 1 else {
            return
        }

        let padding: CGFloat = 28
        let availableWidth = max(size.width - padding * 2, 1)
        let availableHeight = max(size.height - padding * 2, 1)
        let spanX = max(CGFloat(model.bounds.maxX - model.bounds.minX), 1e-6)
        let spanY = max(CGFloat(model.bounds.maxY - model.bounds.minY), 1e-6)
        let baseScale = min(availableWidth / spanX, availableHeight / spanY)
        let scale = max(baseScale * zoom, 1e-6)
        let centerX = CGFloat((model.bounds.minX + model.bounds.maxX) * 0.5)
        let centerY = CGFloat((model.bounds.minY + model.bounds.maxY) * 0.5)
        let originX = size.width * 0.5 + pan.width
        let originY = size.height * 0.5 + pan.height

        func project(_ point: SketchVec2) -> CGPoint {
            CGPoint(
                x: originX + (CGFloat(point.x) - centerX) * scale,
                y: originY - (CGFloat(point.y) - centerY) * scale
            )
        }

        for shape in model.lines {
            var path = Path()
            path.move(to: project(shape.a))
            path.addLine(to: project(shape.b))
            strokeMeasurePath(&context, path: path, construction: shape.construction)
        }

        for shape in model.circles {
            let center = project(shape.center)
            let radius = CGFloat(shape.radius) * scale
            let rect = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            var path = Path()
            path.addEllipse(in: rect)
            strokeMeasurePath(&context, path: path, construction: shape.construction)
        }

        for shape in model.arcs {
            guard let first = shape.points.first else { continue }
            var path = Path()
            path.move(to: project(first))
            for point in shape.points.dropFirst() {
                path.addLine(to: project(point))
            }
            strokeMeasurePath(&context, path: path, construction: shape.construction)
        }
    }

    private func strokeMeasurePath(
        _ context: inout GraphicsContext,
        path: Path,
        construction: Bool
    ) {
        let color: Color = construction ? Color.orange : Color.primary
        let style = StrokeStyle(
            lineWidth: construction ? 1.2 : 1.8,
            lineCap: .round,
            lineJoin: .round,
            dash: construction ? [CGFloat(5), CGFloat(4)] : []
        )
        context.stroke(path, with: .color(color), style: style)
    }

    // MARK: - Metadata panel

    private var metadataPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let payload {
                    headerMetadata(payload)
                    Divider()
                    solvedMetadata(payload)
                    let params = parameterRows(payload.values)
                    if !params.isEmpty {
                        Divider()
                        sectionTitle("Parameters")
                        ForEach(params) { row in
                            parameterRow(row)
                        }
                    }
                    Divider()
                    evidenceMetadata(payload.evidence)
                } else if isLoading {
                    Text(verbatim: "Loading sketch…")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                } else if let loadError, !loadError.isEmpty {
                    Text(verbatim: loadError)
                        .font(.caption)
                        .foregroundStyle(Color.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(verbatim: "No sketch loaded")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(uiColor: .systemBackground))
    }

    @ViewBuilder
    private func headerMetadata(_ payload: SketchPayload) -> some View {
        metaRow("Feature", payload.feature ?? featureID)
        if let kind = nonEmpty(payload.kind) {
            metaRow("Kind", kind)
        }
        if let planeName = payload.sketch.plane?.displayName {
            metaRow("Plane", planeName)
        }
        if let head = payload.head {
            metaRow("Revision", "r\(head)")
        }
    }

    @ViewBuilder
    private func solvedMetadata(_ payload: SketchPayload) -> some View {
        let solved = payload.solved
        if solved.ok {
            metaRow("DOF", "\(solved.dof)")
            metaRow(
                "Constraints",
                "\(geometricConstraintCount(payload)) geometric · \(solved.dims.count) dimensions"
            )
            if let closed = solved.closed {
                metaRow("Profile", closed ? "closed" : "open")
            }
            if let loops = solved.loops {
                metaRow("Loops", "\(loops)")
            }
            if let solveMs = solved.solveMs, solveMs.isFinite {
                metaRow("Solve", String(format: "%.2f ms", solveMs))
            }
            if let open = nonEmpty(solved.open) {
                Text(verbatim: open)
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !solved.dims.isEmpty {
                sectionTitle("Dimensions")
                ForEach(Array(solved.dims.enumerated()), id: \.offset) { _, dim in
                    dimensionRow(dim)
                }
            }
        } else {
            badge("not solved", color: Color.red)
            if let error = nonEmpty(solved.error) {
                Text(verbatim: error)
                    .font(.caption)
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let hint = nonEmpty(solved.hint) {
                Text(verbatim: hint)
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func parameterRow(_ row: SketchParameterRow) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: row.key)
                .font(.caption2.monospaced())
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 4)
            Text(verbatim: row.value)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Color.primary)
                .lineLimit(1)
        }
    }

    private func dimensionRow(_ dim: SketchSolvedDimension) -> some View {
        let label = nonEmpty(dim.label)
            ?? nonEmpty(dim.name)
            ?? nonEmpty(dim.kind)
            ?? "dimension"
        return HStack(spacing: 6) {
            Text(verbatim: label)
                .font(.caption2)
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(verbatim: formatDimensionValue(dim))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Color.primary)
                .lineLimit(1)
        }
    }

    private func evidenceMetadata(_ evidence: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: "Evidence")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Text(verbatim: "computed")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .foregroundStyle(Color.blue)
                    .background(Color.blue.opacity(0.12), in: Capsule())
            }
            Text(verbatim: evidenceText(evidence))
                .font(.caption2.monospaced())
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func metaRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: title)
                .font(.caption2)
                .foregroundStyle(Color.secondary)
            Spacer(minLength: 4)
            Text(verbatim: value)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(verbatim: title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.secondary)
            .padding(.top, 2)
    }

    private func badge(_ title: String, color: Color) -> some View {
        Text(verbatim: title)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(color.opacity(0.35), lineWidth: 0.5)
            }
    }

    private func geometricConstraintCount(_ payload: SketchPayload) -> Int {
        payload.sketch.constraints.filter { !$0.isDimension }.count
    }

    private func parameterRows(_ values: [String: JSONValue]) -> [SketchParameterRow] {
        let prefix = featureID + "_"
        return values.keys.sorted().compactMap { key in
            guard key.hasPrefix(prefix), let value = values[key] else { return nil }
            return SketchParameterRow(key: key, value: value.displayText)
        }
    }

    private func formatDimensionValue(_ dim: SketchSolvedDimension) -> String {
        guard let value = dim.value, value.isFinite else { return "—" }
        let unit = dim.kind == "angle" ? "°" : " mm"
        return String(format: "%.2f", value) + unit
    }

    private func evidenceText(_ evidence: String?) -> String {
        guard let evidence, !evidence.isEmpty else { return "solved by form.sketch2d" }
        return evidence
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    // MARK: - Fetch

    @MainActor
    private func loadSketch() async {
        resetView()
        payload = nil
        drawing = .empty
        loadError = nil

        if appState.isSmokeMode {
            isLoading = false
            return
        }

        isLoading = true
        let encodedProject = encodedComponent(projectID)
        let encodedFeature = encodedComponent(featureID)
        let path = "/api/projects/\(encodedProject)/sketch?feature=\(encodedFeature)"

        do {
            let response: SketchPayload = try await appState.engine.request(path)
            guard !Task.isCancelled else { return }
            payload = response
            drawing = SketchDrawingModel.build(from: response)
            isLoading = false
            ProbeLog.shared.log(
                "sketch",
                "Loaded sketch \(featureID) for \(projectID): \(drawing.primitiveCount) primitives, evidence=\(response.evidence ?? "unknown")"
            )
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
            payload = nil
            drawing = .empty
            isLoading = false
            ProbeLog.shared.log(
                "sketch",
                "GET /sketch \(featureID) failed: \(error.localizedDescription)"
            )
        }
    }

    private func encodedComponent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

// MARK: - Lenient Codable payloads

private struct SketchPlane: Decodable, Sendable {
    let datum: String?
    let offset: Double?
    let face: String?
    let ref: String?

    enum CodingKeys: String, CodingKey {
        case datum
        case offset
        case face
        case ref
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.datum = try? container.decode(String.self, forKey: .datum)
        self.offset = try? container.decode(Double.self, forKey: .offset)
        self.face = try? container.decode(String.self, forKey: .face)
        self.ref = try? container.decode(String.self, forKey: .ref)
    }

    var displayName: String? {
        if let datum, !datum.isEmpty {
            if let offset, offset.isFinite, abs(offset) > 1e-9 {
                return "\(datum) @ \(String(format: "%.2f", offset)) mm"
            }
            return datum
        }
        if let ref, !ref.isEmpty {
            return "datum plane \(ref)"
        }
        if let face, !face.isEmpty {
            return "face \(face)"
        }
        return nil
    }
}

private struct SketchEntity: Decodable, Sendable {
    let kind: String
    let pointIndices: [Int]
    let radius: Double?
    let construction: Bool

    enum CodingKeys: String, CodingKey {
        case k
        case type
        case kind
        case p
        case points
        case pts
        case a
        case b
        case p1
        case p2
        case from
        case to
        case start
        case end
        case center
        case centre
        case c
        case r
        case radius
        case d
        case diameter
        case construction
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawKind = (try? container.decode(String.self, forKey: .k))
            ?? (try? container.decode(String.self, forKey: .type))
            ?? (try? container.decode(String.self, forKey: .kind))
            ?? ""
        let resolvedKind = rawKind.lowercased()
        self.kind = resolvedKind

        if let list = try? container.decode([Int].self, forKey: .p) {
            self.pointIndices = list
        } else if let doubles = try? container.decode([Double].self, forKey: .p) {
            self.pointIndices = doubles.map { Int($0) }
        } else if let list = try? container.decode([Int].self, forKey: .points) {
            self.pointIndices = list
        } else if let doubles = try? container.decode([Double].self, forKey: .points) {
            self.pointIndices = doubles.map { Int($0) }
        } else if let list = try? container.decode([Int].self, forKey: .pts) {
            self.pointIndices = list
        } else if let a = try? container.decode(Int.self, forKey: .a),
                  let b = try? container.decode(Int.self, forKey: .b) {
            self.pointIndices = [a, b]
        } else if let a = try? container.decode(Int.self, forKey: .p1),
                  let b = try? container.decode(Int.self, forKey: .p2) {
            self.pointIndices = [a, b]
        } else if let a = try? container.decode(Int.self, forKey: .from),
                  let b = try? container.decode(Int.self, forKey: .to) {
            self.pointIndices = [a, b]
        } else if let start = try? container.decode(Int.self, forKey: .start),
                  let end = try? container.decode(Int.self, forKey: .end) {
            if resolvedKind == "arc", let center = try? container.decode(Int.self, forKey: .center) {
                self.pointIndices = [center, start, end]
            } else {
                self.pointIndices = [start, end]
            }
        } else if let center = try? container.decode(Int.self, forKey: .center) {
            self.pointIndices = [center]
        } else if let center = try? container.decode(Int.self, forKey: .centre) {
            self.pointIndices = [center]
        } else if let center = try? container.decode(Int.self, forKey: .c) {
            self.pointIndices = [center]
        } else {
            self.pointIndices = []
        }

        if let r = try? container.decode(Double.self, forKey: .r) {
            self.radius = r
        } else if let r = try? container.decode(Double.self, forKey: .radius) {
            self.radius = r
        } else if let d = try? container.decode(Double.self, forKey: .diameter) {
            self.radius = d / 2.0
        } else if let d = try? container.decode(Double.self, forKey: .d) {
            self.radius = d / 2.0
        } else {
            self.radius = nil
        }

        if let flag = try? container.decode(Bool.self, forKey: .construction) {
            self.construction = flag
        } else if let number = try? container.decode(Int.self, forKey: .construction) {
            self.construction = number != 0
        } else {
            self.construction = false
        }
    }
}

private struct SketchConstraintRecord: Decodable, Sendable {
    let kind: String
    let entityIndices: [Int]
    let pointIndices: [Int]
    let value: Double?
    let name: String?
    let label: String?

    private static let dimensionKinds: Set<String> = [
        "length", "distance", "hdist", "vdist", "radius", "diameter", "angle"
    ]

    var isDimension: Bool {
        Self.dimensionKinds.contains(kind)
    }

    enum CodingKeys: String, CodingKey {
        case k
        case type
        case kind
        case e
        case entities
        case entity
        case p
        case points
        case point
        case value
        case name
        case label
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawKind = (try? container.decode(String.self, forKey: .k))
            ?? (try? container.decode(String.self, forKey: .type))
            ?? (try? container.decode(String.self, forKey: .kind))
            ?? ""
        self.kind = rawKind.lowercased()

        if let list = try? container.decode([Int].self, forKey: .e) {
            self.entityIndices = list
        } else if let list = try? container.decode([Int].self, forKey: .entities) {
            self.entityIndices = list
        } else if let list = try? container.decode([Int].self, forKey: .entity) {
            self.entityIndices = list
        } else if let single = try? container.decode(Int.self, forKey: .e) {
            self.entityIndices = [single]
        } else if let single = try? container.decode(Int.self, forKey: .entities) {
            self.entityIndices = [single]
        } else if let single = try? container.decode(Int.self, forKey: .entity) {
            self.entityIndices = [single]
        } else {
            self.entityIndices = []
        }

        if let list = try? container.decode([Int].self, forKey: .p) {
            self.pointIndices = list
        } else if let list = try? container.decode([Int].self, forKey: .points) {
            self.pointIndices = list
        } else if let list = try? container.decode([Int].self, forKey: .point) {
            self.pointIndices = list
        } else if let single = try? container.decode(Int.self, forKey: .p) {
            self.pointIndices = [single]
        } else if let single = try? container.decode(Int.self, forKey: .points) {
            self.pointIndices = [single]
        } else if let single = try? container.decode(Int.self, forKey: .point) {
            self.pointIndices = [single]
        } else {
            self.pointIndices = []
        }

        self.value = try? container.decode(Double.self, forKey: .value)
        self.name = try? container.decode(String.self, forKey: .name)
        self.label = try? container.decode(String.self, forKey: .label)
    }
}

private struct SketchDocument: Decodable, Sendable {
    let plane: SketchPlane?
    let points: [[Double]]
    let entities: [SketchEntity]
    let constraints: [SketchConstraintRecord]

    static let empty = SketchDocument(
        plane: nil,
        points: [],
        entities: [],
        constraints: []
    )

    init(
        plane: SketchPlane? = nil,
        points: [[Double]] = [],
        entities: [SketchEntity] = [],
        constraints: [SketchConstraintRecord] = []
    ) {
        self.plane = plane
        self.points = points
        self.entities = entities
        self.constraints = constraints
    }

    enum CodingKeys: String, CodingKey {
        case plane
        case points
        case entities
        case constraints
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.plane = try? container.decode(SketchPlane.self, forKey: .plane)
        self.points = (try? container.decode([[Double]].self, forKey: .points)) ?? []
        self.entities = (try? container.decode([SketchEntity].self, forKey: .entities)) ?? []
        self.constraints = (try? container.decode([SketchConstraintRecord].self, forKey: .constraints)) ?? []
    }
}

private struct SketchSolvedEdge: Decodable, Sendable {
    let kind: String
    let a: [Double]?
    let b: [Double]?
    let c: [Double]?
    let r: Double?
    let a0: Double?
    let a1: Double?

    enum CodingKeys: String, CodingKey {
        case kind
        case a
        case b
        case c
        case r
        case a0
        case a1
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = ((try? container.decode(String.self, forKey: .kind)) ?? "").lowercased()
        self.a = try? container.decode([Double].self, forKey: .a)
        self.b = try? container.decode([Double].self, forKey: .b)
        self.c = try? container.decode([Double].self, forKey: .c)
        self.r = try? container.decode(Double.self, forKey: .r)
        self.a0 = try? container.decode(Double.self, forKey: .a0)
        self.a1 = try? container.decode(Double.self, forKey: .a1)
    }
}

private struct SketchSolvedDimension: Decodable, Sendable {
    let name: String?
    let kind: String?
    let value: Double?
    let label: String?
    let index: Int?

    enum CodingKeys: String, CodingKey {
        case name
        case kind
        case k
        case value
        case label
        case index
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try? container.decode(String.self, forKey: .name)
        let rawKind = (try? container.decode(String.self, forKey: .kind))
            ?? (try? container.decode(String.self, forKey: .k))
        self.kind = rawKind?.lowercased()
        self.value = try? container.decode(Double.self, forKey: .value)
        self.label = try? container.decode(String.self, forKey: .label)
        self.index = try? container.decode(Int.self, forKey: .index)
    }
}

private struct SketchSolvedState: Decodable, Sendable {
    let ok: Bool
    let error: String?
    let hint: String?
    let points: [[Double]]
    let edges: [SketchSolvedEdge]
    let dof: Int
    let fullyConstrained: Bool
    let dims: [SketchSolvedDimension]
    let closed: Bool?
    let loops: Int?
    let open: String?
    let solveMs: Double?

    static let empty = SketchSolvedState()

    init(
        ok: Bool = false,
        error: String? = nil,
        hint: String? = nil,
        points: [[Double]] = [],
        edges: [SketchSolvedEdge] = [],
        dof: Int = 0,
        fullyConstrained: Bool = false,
        dims: [SketchSolvedDimension] = [],
        closed: Bool? = nil,
        loops: Int? = nil,
        open: String? = nil,
        solveMs: Double? = nil
    ) {
        self.ok = ok
        self.error = error
        self.hint = hint
        self.points = points
        self.edges = edges
        self.dof = dof
        self.fullyConstrained = fullyConstrained
        self.dims = dims
        self.closed = closed
        self.loops = loops
        self.open = open
        self.solveMs = solveMs
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case error
        case hint
        case points
        case edges
        case dof
        case fullyConstrained = "fully_constrained"
        case dims
        case closed
        case loops
        case open
        case solveMs = "solve_ms"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? container.decode(Bool.self, forKey: .ok)) ?? false
        self.error = try? container.decode(String.self, forKey: .error)
        self.hint = try? container.decode(String.self, forKey: .hint)
        self.points = (try? container.decode([[Double]].self, forKey: .points)) ?? []
        self.edges = (try? container.decode([SketchSolvedEdge].self, forKey: .edges)) ?? []

        if let dofValue = try? container.decode(Int.self, forKey: .dof) {
            self.dof = dofValue
        } else if let dofDouble = try? container.decode(Double.self, forKey: .dof) {
            self.dof = Int(dofDouble)
        } else {
            self.dof = 0
        }

        self.fullyConstrained = (try? container.decode(Bool.self, forKey: .fullyConstrained)) ?? false
        self.dims = (try? container.decode([SketchSolvedDimension].self, forKey: .dims)) ?? []

        if let closedValue = try? container.decode(Bool.self, forKey: .closed) {
            self.closed = closedValue
        } else {
            self.closed = nil
        }

        if let loopsValue = try? container.decode(Int.self, forKey: .loops) {
            self.loops = loopsValue
        } else if let loopsDouble = try? container.decode(Double.self, forKey: .loops) {
            self.loops = Int(loopsDouble)
        } else {
            self.loops = nil
        }

        self.open = try? container.decode(String.self, forKey: .open)
        self.solveMs = try? container.decode(Double.self, forKey: .solveMs)
    }
}

private struct SketchPayload: Decodable, Sendable {
    let project: String?
    let head: Int?
    let feature: String?
    let kind: String?
    let sketch: SketchDocument
    let solved: SketchSolvedState
    let values: [String: JSONValue]
    let evidence: String?

    enum CodingKeys: String, CodingKey {
        case project
        case head
        case feature
        case kind
        case sketch
        case solved
        case values
        case evidence
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.project = try? container.decode(String.self, forKey: .project)
        if let headValue = try? container.decode(Int.self, forKey: .head) {
            self.head = headValue
        } else if let headDouble = try? container.decode(Double.self, forKey: .head) {
            self.head = Int(headDouble)
        } else {
            self.head = nil
        }
        self.feature = try? container.decode(String.self, forKey: .feature)
        self.kind = try? container.decode(String.self, forKey: .kind)
        self.sketch = (try? container.decode(SketchDocument.self, forKey: .sketch)) ?? SketchDocument.empty
        self.solved = (try? container.decode(SketchSolvedState.self, forKey: .solved)) ?? SketchSolvedState.empty
        self.values = (try? container.decode([String: JSONValue].self, forKey: .values)) ?? [:]
        self.evidence = try? container.decode(String.self, forKey: .evidence)
    }
}

private struct SketchParameterRow: Identifiable, Sendable {
    let id: String
    let key: String
    let value: String

    init(key: String, value: String) {
        self.id = key
        self.key = key
        self.value = value
    }
}

// MARK: - 2D drawing model

private struct SketchVec2: Equatable, Sendable {
    let x: Double
    let y: Double
}

private struct SketchBounds: Equatable, Sendable {
    var minX: Double
    var minY: Double
    var maxX: Double
    var maxY: Double

    static let empty = SketchBounds(
        minX: Double.infinity,
        minY: Double.infinity,
        maxX: -Double.infinity,
        maxY: -Double.infinity
    )

    var isEmpty: Bool {
        !minX.isFinite || !minY.isFinite || !maxX.isFinite || !maxY.isFinite || maxX < minX || maxY < minY
    }

    mutating func include(_ point: SketchVec2) {
        minX = min(minX, point.x)
        minY = min(minY, point.y)
        maxX = max(maxX, point.x)
        maxY = max(maxY, point.y)
    }

    mutating func includeCircle(center: SketchVec2, radius: Double) {
        minX = min(minX, center.x - radius)
        minY = min(minY, center.y - radius)
        maxX = max(maxX, center.x + radius)
        maxY = max(maxY, center.y + radius)
    }
}

private struct SketchLineShape: Equatable, Sendable {
    let a: SketchVec2
    let b: SketchVec2
    let construction: Bool
}

private struct SketchCircleShape: Equatable, Sendable {
    let center: SketchVec2
    let radius: Double
    let construction: Bool
}

private struct SketchArcShape: Equatable, Sendable {
    let points: [SketchVec2]
    let construction: Bool
}

private struct SketchDrawingModel: Equatable, Sendable {
    let lines: [SketchLineShape]
    let circles: [SketchCircleShape]
    let arcs: [SketchArcShape]
    let bounds: SketchBounds

    static let empty = SketchDrawingModel(
        lines: [],
        circles: [],
        arcs: [],
        bounds: SketchBounds.empty
    )

    var isEmpty: Bool {
        lines.isEmpty && circles.isEmpty && arcs.isEmpty
    }

    var primitiveCount: Int {
        lines.count + circles.count + arcs.count
    }

    static func build(from payload: SketchPayload) -> SketchDrawingModel {
        let document = payload.sketch
        let solved = payload.solved

        let initialPoints = parsePoints(document.points)
        let solvedPoints = parsePoints(solved.points)
        let points: [SketchVec2]
        if solved.ok, !solvedPoints.isEmpty, solvedPoints.count >= initialPoints.count {
            points = solvedPoints
        } else if !initialPoints.isEmpty {
            points = initialPoints
        } else {
            points = solvedPoints
        }

        let dimensionRadii = radiusDimensions(solved: solved, document: document)

        var lines: [SketchLineShape] = []
        var circles: [SketchCircleShape] = []
        var arcs: [SketchArcShape] = []
        var bounds = SketchBounds.empty

        var edgeCursor = 0
        for (entityIndex, entity) in document.entities.enumerated() {
            var matchedEdge: SketchSolvedEdge?
            if !entity.construction {
                if edgeCursor < solved.edges.count {
                    matchedEdge = solved.edges[edgeCursor]
                }
                edgeCursor += 1
            }

            switch entity.kind {
            case "line":
                guard entity.pointIndices.count >= 2,
                      let a = point(at: entity.pointIndices[0], in: points),
                      let b = point(at: entity.pointIndices[1], in: points) else {
                    continue
                }
                guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { continue }
                lines.append(SketchLineShape(a: a, b: b, construction: entity.construction))
                bounds.include(a)
                bounds.include(b)

            case "circle":
                guard let centerIndex = entity.pointIndices.first,
                      let center = point(at: centerIndex, in: points) else {
                    continue
                }
                let radius = circleRadius(
                    entity: entity,
                    entityIndex: entityIndex,
                    matchedEdge: matchedEdge,
                    dimensionRadii: dimensionRadii
                )
                guard radius.isFinite, radius > 1e-6 else { continue }
                circles.append(
                    SketchCircleShape(
                        center: center,
                        radius: radius,
                        construction: entity.construction
                    )
                )
                bounds.includeCircle(center: center, radius: radius)

            case "arc":
                guard entity.pointIndices.count >= 3,
                      let center = point(at: entity.pointIndices[0], in: points),
                      let start = point(at: entity.pointIndices[1], in: points),
                      let end = point(at: entity.pointIndices[2], in: points) else {
                    continue
                }
                guard center.x.isFinite, center.y.isFinite,
                      start.x.isFinite, start.y.isFinite,
                      end.x.isFinite, end.y.isFinite else {
                    continue
                }
                let startAngle = atan2(start.y - center.y, start.x - center.x)
                var endAngle = atan2(end.y - center.y, end.x - center.x)
                while endAngle <= startAngle + 1e-9 {
                    endAngle += 2 * Double.pi
                }
                let radius = max(hypot(start.x - center.x, start.y - center.y), 1e-6)
                let sweep = endAngle - startAngle
                let segments = max(12, Int(ceil(sweep / (Double.pi / 36.0))))
                var arcPoints: [SketchVec2] = []
                arcPoints.reserveCapacity(segments + 1)
                for step in 0...segments {
                    let t = startAngle + sweep * Double(step) / Double(segments)
                    let arcPoint = SketchVec2(
                        x: center.x + radius * cos(t),
                        y: center.y + radius * sin(t)
                    )
                    arcPoints.append(arcPoint)
                    bounds.include(arcPoint)
                }
                if arcPoints.count >= 2 {
                    arcs.append(SketchArcShape(points: arcPoints, construction: entity.construction))
                }

            default:
                continue
            }
        }

        if lines.isEmpty && circles.isEmpty && arcs.isEmpty && !solved.edges.isEmpty {
            for edge in solved.edges {
                switch edge.kind {
                case "line":
                    guard let rawA = edge.a, let rawB = edge.b,
                          rawA.count >= 2, rawB.count >= 2 else { continue }
                    let a = SketchVec2(x: rawA[0], y: rawA[1])
                    let b = SketchVec2(x: rawB[0], y: rawB[1])
                    lines.append(SketchLineShape(a: a, b: b, construction: false))
                    bounds.include(a)
                    bounds.include(b)

                case "circle":
                    guard let rawCenter = edge.c, rawCenter.count >= 2,
                          let radius = edge.r, radius.isFinite, radius > 1e-6 else { continue }
                    let center = SketchVec2(x: rawCenter[0], y: rawCenter[1])
                    circles.append(SketchCircleShape(center: center, radius: radius, construction: false))
                    bounds.includeCircle(center: center, radius: radius)

                case "arc":
                    guard let rawCenter = edge.c, rawCenter.count >= 2,
                          let radius = edge.r, radius.isFinite, radius > 1e-6 else { continue }
                    let center = SketchVec2(x: rawCenter[0], y: rawCenter[1])
                    let startAngle = edge.a0 ?? 0.0
                    var endAngle = edge.a1 ?? (startAngle + 2 * Double.pi)
                    while endAngle <= startAngle + 1e-9 {
                        endAngle += 2 * Double.pi
                    }
                    let sweep = endAngle - startAngle
                    let segments = max(12, Int(ceil(sweep / (Double.pi / 36.0))))
                    var arcPoints: [SketchVec2] = []
                    arcPoints.reserveCapacity(segments + 1)
                    for step in 0...segments {
                        let t = startAngle + sweep * Double(step) / Double(segments)
                        let arcPoint = SketchVec2(
                            x: center.x + radius * cos(t),
                            y: center.y + radius * sin(t)
                        )
                        arcPoints.append(arcPoint)
                        bounds.include(arcPoint)
                    }
                    if arcPoints.count >= 2 {
                        arcs.append(SketchArcShape(points: arcPoints, construction: false))
                    }

                default:
                    continue
                }
            }
        }

        return SketchDrawingModel(lines: lines, circles: circles, arcs: arcs, bounds: bounds)
    }

    private static func parsePoints(_ raw: [[Double]]) -> [SketchVec2] {
        raw.compactMap { coordinates in
            guard coordinates.count >= 2,
                  coordinates[0].isFinite,
                  coordinates[1].isFinite else {
                return nil
            }
            return SketchVec2(x: coordinates[0], y: coordinates[1])
        }
    }

    private static func point(at index: Int, in points: [SketchVec2]) -> SketchVec2? {
        guard index >= 0, index < points.count else { return nil }
        return points[index]
    }

    private static func radiusDimensions(
        solved: SketchSolvedState,
        document: SketchDocument
    ) -> [Int: Double] {
        var byConstraintIndex: [Int: SketchSolvedDimension] = [:]
        for dim in solved.dims {
            if let index = dim.index {
                byConstraintIndex[index] = dim
            }
        }
        var result: [Int: Double] = [:]
        for (index, constraint) in document.constraints.enumerated() {
            guard constraint.kind == "radius" || constraint.kind == "diameter" else { continue }
            let value = byConstraintIndex[index]?.value ?? constraint.value
            guard let value, value.isFinite, value > 0 else { continue }
            let radius = constraint.kind == "diameter" ? value / 2.0 : value
            if constraint.entityIndices.count == 1, let entityIndex = constraint.entityIndices.first {
                result[entityIndex] = radius
            } else {
                for entityIndex in constraint.entityIndices {
                    result[entityIndex] = radius
                }
            }
        }
        return result
    }

    private static func circleRadius(
        entity: SketchEntity,
        entityIndex: Int,
        matchedEdge: SketchSolvedEdge?,
        dimensionRadii: [Int: Double]
    ) -> Double {
        if let radius = matchedEdge?.r, radius.isFinite, radius > 0 {
            return radius
        }
        if let radius = dimensionRadii[entityIndex], radius.isFinite, radius > 0 {
            return radius
        }
        if let radius = entity.radius, radius.isFinite, radius > 0 {
            return radius
        }
        return 0
    }
}
