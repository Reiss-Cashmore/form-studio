import Foundation
import SwiftUI

// MARK: - Kinds and options

/// The four picked features the popover offers (docs/plans/ipad/14-native-client-phase3-pencil.md §3A.3), as
/// `POST /api/projects/<id>/model` names them in `kind`.
enum PencilFeatureKind: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case fillet
    case chamfer
    case hole
    case shell

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fillet:
            return "Fillet"
        case .chamfer:
            return "Chamfer"
        case .hole:
            return "Hole"
        case .shell:
            return "Shell"
        }
    }

    var systemImage: String {
        switch self {
        case .fillet:
            return "circle.bottomright.quarter"
        case .chamfer:
            return "triangle"
        case .hole:
            return "circle.dashed.inset.filled"
        case .shell:
            return "square.on.square.dashed"
        }
    }

    /// Whether the pick point is read as "near an edge" (fillet, chamfer) or "on a face" (hole, shell).
    var picksEdges: Bool {
        self == .fillet || self == .chamfer
    }

    /// Whether the pick must lie on a plane (the kernel refuses a hole on a curved face).
    var needsFlatFace: Bool {
        self == .hole
    }
}

/// `standard` of a picked hole (form/modelling.py `hole_options`): `plain` is a bare diameter.
enum PencilHoleStandard: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case plain
    case clearance
    case tapped
    case iso286

    var id: String { rawValue }

    var label: String {
        switch self {
        case .plain:
            return "Plain Ø"
        case .clearance:
            return "Clearance"
        case .tapped:
            return "Tap drill"
        case .iso286:
            return "ISO 286"
        }
    }
}

/// `style` of a picked hole.
enum PencilHoleStyle: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case plain
    case counterbore
    case countersink

    var id: String { rawValue }

    var label: String {
        switch self {
        case .plain:
            return "Plain"
        case .counterbore:
            return "Counterbore"
        case .countersink:
            return "Countersink"
        }
    }
}

// MARK: - Request and response shapes (form/modelling_api.py `route_post`, action "model")

/// One pick: a point in design millimetres (`{"at": [x, y, z]}`).
struct PencilFeaturePick: Encodable, Equatable, Sendable {
    let at: [Double]
}

/// The body of `POST /api/projects/<id>/model`. Only the keys a kind reads are set, so nothing is sent that the
/// engine would refuse as unread; `expectHead` is left out of a preview (it is read on a commit only).
struct PencilFeatureRequest: Encodable, Equatable, Sendable {
    let kind: PencilFeatureKind
    let picks: [PencilFeaturePick]
    var radius: Double?
    var length: Double?
    var thickness: Double?
    var standard: String?
    var size: String?
    var style: String?
    var depth: Double?
    var d: Double?
    var fit: String?
    var nominal: Double?
    var expectHead: Int?
    let preview: Bool

    enum CodingKeys: String, CodingKey {
        case kind
        case picks
        case radius
        case length
        case thickness
        case standard
        case size
        case style
        case depth
        case d
        case fit
        case nominal
        case expectHead = "expect_head"
        case preview
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind.rawValue, forKey: .kind)
        try c.encode(picks, forKey: .picks)
        try c.encodeIfPresent(radius, forKey: .radius)
        try c.encodeIfPresent(length, forKey: .length)
        try c.encodeIfPresent(thickness, forKey: .thickness)
        try c.encodeIfPresent(standard, forKey: .standard)
        try c.encodeIfPresent(size, forKey: .size)
        try c.encodeIfPresent(style, forKey: .style)
        try c.encodeIfPresent(depth, forKey: .depth)
        try c.encodeIfPresent(d, forKey: .d)
        try c.encodeIfPresent(fit, forKey: .fit)
        try c.encodeIfPresent(nominal, forKey: .nominal)
        try c.encodeIfPresent(expectHead, forKey: .expectHead)
        try c.encode(preview, forKey: .preview)
    }

    /// The request for the popover's parameters at this moment.
    static func make(
        kind: PencilFeatureKind,
        at point: PencilVec3,
        parameters: PencilFeatureParameters,
        expectHead: Int?,
        preview: Bool
    ) -> PencilFeatureRequest {
        var request = PencilFeatureRequest(
            kind: kind,
            picks: [PencilFeaturePick(at: point.array)],
            preview: preview
        )
        request.expectHead = expectHead
        switch kind {
        case .fillet:
            request.radius = parameters.radius
        case .chamfer:
            request.length = parameters.length
        case .hole:
            request.standard = parameters.holeStandard.rawValue
            // The keys each standard reads (form/handfeat.py `_hole_size`): plain takes d; clearance and tapped take
            // size (clearance also its fit); ISO 286 takes nominal and a fit code such as H7.
            switch parameters.holeStandard {
            case .plain:
                request.d = parameters.holeDiameter
            case .clearance:
                request.size = parameters.holeSize.isEmpty ? "M3" : parameters.holeSize
                request.fit = parameters.holeFit.isEmpty ? "normal" : parameters.holeFit
            case .tapped:
                request.size = parameters.holeSize.isEmpty ? "M3" : parameters.holeSize
            case .iso286:
                request.nominal = parameters.holeNominal
                request.fit = parameters.holeISOFit.isEmpty ? "H7" : parameters.holeISOFit
            }
            request.style = parameters.holeStyle.rawValue
            request.depth = parameters.holeDepth
        case .shell:
            request.thickness = parameters.thickness
        }
        return request
    }
}

/// The parameters the popover edits, one set for all kinds; a kind reads its own. Every value is the person's.
struct PencilFeatureParameters: Equatable, Sendable {
    var radius: Double = 2.0
    var length: Double = 1.0
    var thickness: Double = 2.0
    var holeStandard: PencilHoleStandard = .plain
    var holeDiameter: Double = 3.0
    var holeSize: String = "M3"
    /// Clearance fit (`normal`, `close`, `free`).
    var holeFit: String = "normal"
    /// The ISO 286 hole tolerance code, with the nominal diameter in `holeNominal`.
    var holeISOFit: String = "H7"
    var holeNominal: Double = 3.0
    var holeStyle: PencilHoleStyle = .plain
    var holeDepth: Double = 0.0

    /// The one number that cannot be left out for this kind, and whether it is valid (finite and positive; a hole
    /// depth may be 0, which means through).
    var isValid: Bool {
        switch kindInUse {
        case .fillet:
            return radius.isFinite && (0.05...200).contains(radius)
        case .chamfer:
            return length.isFinite && (0.05...200).contains(length)
        case .hole:
            let depthOK = holeDepth.isFinite && (0...1000).contains(holeDepth)
            let diameterOK = holeStandard != .plain || (holeDiameter.isFinite && holeDiameter > 0.3)
            return depthOK && diameterOK
        case .shell:
            return thickness.isFinite && (0.1...100).contains(thickness)
        }
    }

    /// Set by the view to the kind being edited, for `isValid`.
    var kindInUse: PencilFeatureKind = .fillet
}

/// The `preview` object of a `preview: true` answer (form/modelling.py `preview`): `ok`, and when refused the words
/// `refused` and `next`; when built, the draft's `view` (`mesh`, `edges` as base64) and its computed impact.
struct PencilFeaturePreviewResult: Decodable, Equatable {
    let ok: Bool
    let refused: String?
    let next: String?
    let hint: String?
    let feature: String?
    let view: JSONValue?
    let volumeMm3: JSONValue?
    let bboxMm: JSONValue?
    let faces: JSONValue?
    let buildLog: [JSONValue]?
    /// Lists the engine may send as strings or as objects: read loosely, shown as text.
    let craftNotes: JSONValue?
    let warnings: JSONValue?
    let evidence: String?
    let reusedSolid: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case refused
        case next
        case hint
        case feature
        case view
        case volumeMm3 = "volume_mm3"
        case bboxMm = "bbox_mm"
        case faces
        case buildLog = "build_log"
        case craftNotes = "craft_notes"
        case warnings
        case evidence
        case reusedSolid = "reused_solid"
    }

    init(
        ok: Bool,
        refused: String? = nil,
        next: String? = nil,
        hint: String? = nil,
        feature: String? = nil,
        view: JSONValue? = nil,
        volumeMm3: JSONValue? = nil,
        bboxMm: JSONValue? = nil,
        faces: JSONValue? = nil,
        buildLog: [JSONValue]? = nil,
        craftNotes: JSONValue? = nil,
        warnings: JSONValue? = nil,
        evidence: String? = nil,
        reusedSolid: String? = nil
    ) {
        self.ok = ok
        self.refused = refused
        self.next = next
        self.hint = hint
        self.feature = feature
        self.view = view
        self.volumeMm3 = volumeMm3
        self.bboxMm = bboxMm
        self.faces = faces
        self.buildLog = buildLog
        self.craftNotes = craftNotes
        self.warnings = warnings
        self.evidence = evidence
        self.reusedSolid = reusedSolid
    }
}

/// The answer to `preview: true`: the feature the op would add, and the preview itself.
struct PencilFeaturePreviewResponse: Decodable {
    let feature: String?
    let label: String?
    let summary: String?
    let params: [JSONValue]?
    let picked: JSONValue?
    let preview: PencilFeaturePreviewResult
}

/// The answer to a commit (`preview: false`): the new head, what was said, and the pipeline job it started.
struct PencilFeatureCommitResponse: Decodable {
    let head: Int?
    let feature: String?
    let said: String?
    let job: String?
}

/// The engine's error body: `{"error": {"message", "hint", ...}}`. A stale `expect_head` (409) may carry the head to
/// build on; a refused commit (422) carries `kind: "refused"`.
struct PencilFeatureErrorEnvelope: Decodable {
    struct Body: Decodable {
        let message: String
        let hint: String?
        let head: Int?
        let kind: String?
        let feature: String?
        let movedBy: String?

        enum CodingKeys: String, CodingKey {
            case message
            case hint
            case head
            case kind
            case feature
            case movedBy = "moved_by"
        }
    }

    let error: Body
}

/// The engine's refusal in one value, for the view to show.
struct PencilFeatureFailure: Error, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// HTTP 409: the design moved on (stale `expect_head`), or it is a built-in recipe, not a FeatureDesign.
        case conflict
        /// The engine refused the op (a 4xx with the reason).
        case refused
        case transport
    }

    let kind: Kind
    let status: Int?
    let message: String
    let hint: String?
    /// The head the engine says to build on, when a 409 named it.
    let suggestedHead: Int?

    var isConflict: Bool {
        kind == .conflict
    }

    var displayMessage: String {
        if let status {
            return "HTTP \(status): \(message)"
        }
        return message
    }
}

// MARK: - The model

/// Preview and commit of one picked feature through `POST /api/projects/<id>/model` (form/modelling_api.py): the
/// preview (`preview: true`) builds the draft and saves nothing, and its `preview.view` is handed to the viewport
/// through `onPreviewView`; the commit (`preview: false`, `expect_head`) makes one revision and says the new head
/// through `onCommitted`. A 409 (stale head, or a built-in recipe that has no feature tree) is surfaced as a
/// conflict with the engine's words, never retried in silence; a refused preview keeps the head view and shows
/// `refused` and `next`.
@MainActor
final class PencilQuickFeatureModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case previewing
        case previewed
        case refused
        case committing
        case committed
        case conflict
        case failed
    }

    /// The pick the feature goes on: a face point or an edge point, design mm.
    let pick: PencilHitInfo
    let projectID: String
    let engine: Engine
    /// The head the popover opened on; `currentHead` is asked at commit time for the one to expect.
    let openingHead: Int?
    let currentHead: @MainActor () -> Int?

    /// `preview.view` of a built draft, re-serialised, for the viewport's own `/view` decoder.
    let onPreviewView: (Data) -> Void
    /// The draft must leave the viewport: the head `/view` mesh again (cancel, a failed commit, a changed preview).
    let onPreviewDiscarded: () -> Void

    @Published var kind: PencilFeatureKind
    @Published var parameters = PencilFeatureParameters()
    @Published private(set) var phase = Phase.idle
    @Published private(set) var preview: PencilFeaturePreviewResult?
    @Published private(set) var previewLabel: String?
    @Published private(set) var previewSummary: String?
    @Published private(set) var pickedSummary: String?
    @Published private(set) var failure: PencilFeatureFailure?
    @Published private(set) var committedHead: Int?
    @Published private(set) var committedSaid: String?

    private var showingDraft = false
    private var lastPreviewWasOK = false

    init(
        pick: PencilHitInfo,
        projectID: String,
        engine: Engine,
        openingHead: Int?,
        currentHead: @escaping @MainActor () -> Int?,
        onPreviewView: @escaping (Data) -> Void = { _ in },
        onPreviewDiscarded: @escaping () -> Void = {}
    ) {
        self.pick = pick
        self.projectID = projectID
        self.engine = engine
        self.openingHead = openingHead
        self.currentHead = currentHead
        self.onPreviewView = onPreviewView
        self.onPreviewDiscarded = onPreviewDiscarded
        // An edge pick opens on Fillet; a face pick on a Hole, since that is what each is for.
        self.kind = pick.isEdge ? .fillet : .hole
        self.parameters.kindInUse = pick.isEdge ? .fillet : .hole
    }

    var isBusy: Bool {
        phase == .previewing || phase == .committing
    }

    var hasKnownHead: Bool {
        currentHead() != nil
    }

    var canCommit: Bool {
        lastPreviewWasOK && !isBusy && phase != .committed && phase != .conflict && hasKnownHead
    }

    var isSmokeMode: Bool {
        ProcessInfo.processInfo.arguments.contains("-ui-smoke")
    }

    func setKind(_ newKind: PencilFeatureKind) {
        guard kind != newKind else { return }
        kind = newKind
        parameters.kindInUse = newKind
        discardDraft()
        phase = .idle
    }

    func setParameters(_ update: (inout PencilFeatureParameters) -> Void) {
        var next = parameters
        update(&next)
        next.kindInUse = kind
        guard next != parameters else { return }
        parameters = next
        discardDraft()
        phase = .idle
    }

    /// A note when the pick does not suit the kind (the engine still decides): a hole needs a plane, a fillet an edge.
    var suitabilityNote: String? {
        if kind.needsFlatFace, let faceKind = pick.faceKind, !pick.isEdge, faceKind != "plane" {
            return "A hole goes into a flat face; this one is \(faceKind)."
        }
        if kind.picksEdges, !pick.isEdge, pick.faceKind == "plane" {
            return "Fillet and Chamfer take the edge nearest the picked point."
        }
        return nil
    }

    // MARK: Preview

    func preview() async {
        guard !isBusy, parameters.isValid else { return }
        discardDraft()
        phase = .previewing
        let request = PencilFeatureRequest.make(
            kind: kind,
            at: pick.worldPoint,
            parameters: parameters,
            expectHead: nil,
            preview: true
        )
        do {
            let body = try JSONEncoder().encode(request)
            let response = try await engine.rawRequest(
                "/api/projects/\(projectID)/model",
                method: "POST",
                body: body,
                headers: ["Content-Type": "application/json"]
            )
            let status = response.response.statusCode
            guard (200..<300).contains(status) else {
                throw PencilFeatureFailure(
                    kind: status == 409 ? .conflict : .refused,
                    status: status,
                    message: Self.errorMessage(from: response.data) ?? "The engine refused the preview.",
                    hint: Self.errorHint(from: response.data),
                    suggestedHead: Self.errorHead(from: response.data)
                )
            }
            let decoded: PencilFeaturePreviewResponse
            do {
                decoded = try JSONDecoder().decode(PencilFeaturePreviewResponse.self, from: response.data)
            } catch {
                throw PencilFeatureFailure(
                    kind: .transport,
                    status: status,
                    message: "The preview answer could not be read: \(error.localizedDescription)",
                    hint: nil,
                    suggestedHead: nil
                )
            }
            apply(decoded, raw: response.data)
        } catch let failure as PencilFeatureFailure {
            self.failure = failure
            phase = failure.isConflict ? .conflict : .failed
            ProbeLog.shared.log("pencil-feature", "Preview \(kind.rawValue) failed: \(failure.displayMessage)")
        } catch {
            self.failure = PencilFeatureFailure(
                kind: .transport,
                status: nil,
                message: error.localizedDescription,
                hint: nil,
                suggestedHead: nil
            )
            phase = .failed
            ProbeLog.shared.log("pencil-feature", "Preview \(kind.rawValue) failed: \(error.localizedDescription)")
        }
    }

    private func apply(_ decoded: PencilFeaturePreviewResponse, raw: Data) {
        let result = decoded.preview
        preview = result
        previewLabel = decoded.label
        previewSummary = decoded.summary
        pickedSummary = Self.summarizePicked(decoded.picked)
        failure = nil
        if result.ok {
            phase = .previewed
            lastPreviewWasOK = true
            if let viewData = Self.viewObject(from: raw) {
                showingDraft = true
                onPreviewView(viewData)
                ProbeLog.shared.log(
                    "pencil-feature",
                    "Preview \(kind.rawValue) ok: \(decoded.summary ?? "") (\(viewData.count) B view)"
                )
            } else {
                // Built, but no view came: the head stays on screen and the summary is still worth showing.
                ProbeLog.shared.log("pencil-feature", "Preview \(kind.rawValue) ok without a view: \(decoded.summary ?? "")")
            }
        } else {
            phase = .refused
            lastPreviewWasOK = false
            ProbeLog.shared.log(
                "pencil-feature",
                "Preview \(kind.rawValue) refused: \(result.refused ?? "no reason given")"
            )
        }
    }

    // MARK: Commit

    func commit() async {
        guard !isBusy, lastPreviewWasOK, phase != .committed else { return }
        guard let head = currentHead() else {
            failure = PencilFeatureFailure(
                kind: .refused,
                status: nil,
                message: "Current revision is unknown; reload project before committing.",
                hint: nil,
                suggestedHead: nil
            )
            phase = .failed
            discardDraft()
            return
        }
        phase = .committing
        failure = nil
        let request = PencilFeatureRequest.make(
            kind: kind,
            at: pick.worldPoint,
            parameters: parameters,
            expectHead: head,
            preview: false
        )
        do {
            let body = try JSONEncoder().encode(request)
            let response = try await engine.rawRequest(
                "/api/projects/\(projectID)/model",
                method: "POST",
                body: body,
                headers: ["Content-Type": "application/json"]
            )
            let status = response.response.statusCode
            if status == 409 {
                // Stale expect_head, or a built-in recipe that has no feature tree: nothing was saved.
                throw PencilFeatureFailure(
                    kind: .conflict,
                    status: status,
                    message: Self.errorMessage(from: response.data)
                        ?? "The design moved on, or it is not written as features.",
                    hint: Self.errorHint(from: response.data),
                    suggestedHead: Self.errorHead(from: response.data)
                )
            }
            guard (200..<300).contains(status) else {
                throw PencilFeatureFailure(
                    kind: .refused,
                    status: status,
                    message: Self.errorMessage(from: response.data) ?? "The engine refused the commit.",
                    hint: Self.errorHint(from: response.data),
                    suggestedHead: nil
                )
            }
            let decoded = try? JSONDecoder().decode(PencilFeatureCommitResponse.self, from: response.data)
            committedHead = decoded?.head ?? (head + 1)
            committedSaid = decoded?.said
            showingDraft = false
            phase = .committed
            ProbeLog.shared.log(
                "pencil-feature",
                "Committed \(kind.rawValue) on r\(head) -> r\(committedHead ?? head): \(decoded?.said ?? "")"
            )
        } catch let failure as PencilFeatureFailure {
            self.failure = failure
            phase = failure.isConflict ? .conflict : .failed
            // Nothing was saved: the viewport goes back to the head.
            discardDraft()
            ProbeLog.shared.log("pencil-feature", "Commit \(kind.rawValue) failed: \(failure.displayMessage)")
        } catch {
            self.failure = PencilFeatureFailure(
                kind: .transport,
                status: nil,
                message: error.localizedDescription,
                hint: nil,
                suggestedHead: nil
            )
            phase = .failed
            discardDraft()
            ProbeLog.shared.log("pencil-feature", "Commit \(kind.rawValue) failed: \(error.localizedDescription)")
        }
    }

    /// Leaves the popover: the draft, if one is on screen, is replaced by the head view.
    func cancel() {
        discardDraft()
    }

    /// A conflict is settled by reloading the project; the popover then closes.
    func settleConflict() {
        phase = .idle
        failure = nil
        lastPreviewWasOK = false
        discardDraft()
    }

    private func discardDraft() {
        guard showingDraft else { return }
        showingDraft = false
        lastPreviewWasOK = false
        onPreviewDiscarded()
    }

    // MARK: - Reading the engine's words

    /// `preview.view` re-serialised as its own JSON document, for the viewer's existing `/view` decoder.
    nonisolated static func viewObject(from raw: Data) -> Data? {
        guard let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let previewObject = root["preview"] as? [String: Any],
              let view = previewObject["view"], JSONSerialization.isValidJSONObject(view) else {
            return nil
        }
        return try? JSONSerialization.data(withJSONObject: view)
    }

    nonisolated static func errorBody(from data: Data) -> PencilFeatureErrorEnvelope.Body? {
        (try? JSONDecoder().decode(PencilFeatureErrorEnvelope.self, from: data))?.error
    }

    nonisolated static func errorMessage(from data: Data) -> String? {
        if let body = errorBody(from: data) {
            return body.hint.map { "\(body.message) \($0)" } ?? body.message
        }
        let raw = String(data: data.prefix(256), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw?.isEmpty == false ? raw : nil
    }

    nonisolated static func errorHint(from data: Data) -> String? {
        errorBody(from: data)?.hint
    }

    nonisolated static func errorHead(from data: Data) -> Int? {
        errorBody(from: data)?.head
    }

    /// One line on what the kernel read from the pick: how many edges, or which face and what size of hole.
    nonisolated static func summarizePicked(_ picked: JSONValue?) -> String? {
        guard case .object(let dict)? = picked else { return nil }
        var parts: [String] = []
        if case .array(let edges)? = dict["edges"] {
            parts.append("\(edges.count) edge\(edges.count == 1 ? "" : "s")")
        }
        if case .object(let face)? = dict["face"] {
            if case .number(let area)? = face["area_mm2"] {
                parts.append("face \(String(format: "%.1f", area)) mm²")
            } else {
                parts.append("a face")
            }
        }
        if case .object(let size)? = dict["size"] {
            if case .string(let standard)? = size["standard"] {
                parts.append(standard == "plain" ? "plain hole" : standard)
            }
            if case .number(let d)? = size["d"] {
                parts.append("Ø\(String(format: "%.2f", d)) mm")
            }
        }
        if case .number(let shortest)? = dict["shortest_mm"] {
            parts.append("shortest edge \(String(format: "%.1f", shortest)) mm")
        }
        if case .number(let through)? = dict["through_mm"] {
            parts.append("\(String(format: "%.1f", through)) mm to break through")
        }
        return parts.isEmpty ? nil : "Picked: " + parts.joined(separator: ", ")
    }
}

// MARK: - The popover

/// The quick feature sheet on a pick (docs/plans/ipad/14-native-client-phase3-pencil.md §3A.3): Fillet, Chamfer, Hole
/// and Shell, previewed first and committed explicitly. Present it from a `.sheet` (with `presentationDetents([.medium,
/// .large])`) or a `.popover`; `onCommitted` is where the integrator reloads the project.
struct QuickFeaturePopover: View {
    @ObservedObject var appState: AppState
    let pick: PencilHitInfo
    let projectID: String
    let expectHead: Int?
    var onPreviewView: ((Data) -> Void)? = nil
    var onPreviewDiscarded: (() -> Void)? = nil
    /// One revision was made (the new head): the integrator reloads the project (`AppState.reloadSelectedProject()`).
    var onCommitted: ((Int) -> Void)? = nil
    /// A 409 was settled: the integrator reloads the head (`onReload` of `ViewerContainerView`).
    var onReload: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: PencilQuickFeatureModel

    @MainActor
    init(
        appState: AppState,
        pick: PencilHitInfo,
        projectID: String,
        expectHead: Int?,
        onPreviewView: ((Data) -> Void)? = nil,
        onPreviewDiscarded: (() -> Void)? = nil,
        onCommitted: ((Int) -> Void)? = nil,
        onReload: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.appState = appState
        self.pick = pick
        self.projectID = projectID
        self.expectHead = expectHead
        self.onPreviewView = onPreviewView
        self.onPreviewDiscarded = onPreviewDiscarded
        self.onCommitted = onCommitted
        self.onReload = onReload
        self.onDismiss = onDismiss
        let engine = appState.engine
        let openingHead = expectHead
        _model = StateObject(wrappedValue: PencilQuickFeatureModel(
            pick: pick,
            projectID: projectID,
            engine: engine,
            openingHead: openingHead,
            currentHead: { @MainActor in
                if let detail = appState.selectedProjectDetail, detail.project?.id == projectID {
                    return detail.project?.head ?? openingHead
                }
                return openingHead
            },
            onPreviewView: { data in onPreviewView?(data) },
            onPreviewDiscarded: { onPreviewDiscarded?() }
        ))
    }

    var body: some View {
        NavigationStack {
            Form {
                pickSection
                kindSection
                parametersSection
                previewSection
                statusSection
            }
            .navigationTitle("Quick Feature")
            .pencilInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        closeAfterCancel()
                    }
                    .disabled(model.isBusy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Commit") {
                        Task { await model.commit() }
                    }
                    .disabled(!model.canCommit)
                    .accessibilityIdentifier("pencil-feature-commit")
                }
            }
            .onDisappear {
                // Swiped away: the draft, if any, must not stay on screen.
                model.cancel()
            }
            .onChange(of: model.phase) { _, newPhase in
                guard newPhase == .committed else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(0.6))
                    if let head = model.committedHead ?? expectHead {
                        onCommitted?(head)
                    }
                    dismiss()
                }
            }
        }
    }

    // MARK: Sections

    @ViewBuilder
    private var pickSection: some View {
        Section {
            LabeledContent("Feature") {
                Text(verbatim: pick.feature)
            }
            LabeledContent("On") {
                Text(verbatim: pick.targetLabel)
            }
            LabeledContent("Point") {
                Text(verbatim: "\(Self.coordinate(pick.worldPoint)) mm")
                    .font(.caption.monospacedDigit())
            }
            if let normal = pick.normal {
                LabeledContent("Normal") {
                    Text(verbatim: "\(Self.normal(normal))")
                        .font(.caption.monospacedDigit())
                }
            }
        } header: {
            Text(verbatim: "Picked")
        } footer: {
            Text(verbatim: "computed from the head's B-rep; nothing is measured")
        }
    }

    @ViewBuilder
    private var kindSection: some View {
        Section("Kind") {
            Picker("Kind", selection: Binding(
                get: { model.kind },
                set: { model.setKind($0) }
            )) {
                ForEach(PencilFeatureKind.allCases) { kind in
                    Label(kind.title, systemImage: kind.systemImage)
                        .tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("pencil-feature-kind")
            if let note = model.suitabilityNote {
                Label(note, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
    }

    @ViewBuilder
    private var parametersSection: some View {
        Section {
            switch model.kind {
            case .fillet:
                numberField("Radius") { value in
                    model.setParameters { $0.radius = value }
                }
            case .chamfer:
                numberField("Length") { value in
                    model.setParameters { $0.length = value }
                }
            case .hole:
                Picker("Standard", selection: Binding(
                    get: { model.parameters.holeStandard },
                    set: { standard in model.setParameters { $0.holeStandard = standard } }
                )) {
                    ForEach(PencilHoleStandard.allCases) { standard in
                        Text(verbatim: standard.label).tag(standard)
                    }
                }
                if model.parameters.holeStandard == .plain {
                    numberField("Diameter") { value in
                        model.setParameters { $0.holeDiameter = value }
                    }
                } else {
                    TextField("Size", text: Binding(
                        get: { model.parameters.holeSize },
                        set: { text in model.setParameters { $0.holeSize = text } }
                    ))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    if model.parameters.holeStandard == .iso286 {
                        numberField("Nominal Ø") { value in
                            model.setParameters { $0.holeNominal = value }
                        }
                        TextField("Fit", text: Binding(
                            get: { model.parameters.holeISOFit },
                            set: { text in model.setParameters { $0.holeISOFit = text.uppercased() } }
                        ))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    }
                }
                Picker("Style", selection: Binding(
                    get: { model.parameters.holeStyle },
                    set: { style in model.setParameters { $0.holeStyle = style } }
                )) {
                    ForEach(PencilHoleStyle.allCases) { style in
                        Text(verbatim: style.label).tag(style)
                    }
                }
                numberField("Depth (0 = through)") { value in
                    model.setParameters { $0.holeDepth = value }
                }
            case .shell:
                numberField("Wall thickness") { value in
                    model.setParameters { $0.thickness = value }
                }
            }
        } header: {
            Text(verbatim: "Parameters")
        } footer: {
            Text(verbatim: "Millimetres. These are your values; the preview builds the draft and saves nothing.")
        }
    }

    /// A decimal field bound to a parameter of the model: every edit resets the preview (the draft on screen goes).
    private func numberField(_ title: String, set: @escaping (Double) -> Void) -> some View {
        HStack {
            Text(verbatim: title)
            Spacer()
            PencilNumberField(title: title, value: modelParameterValue(title), commit: set)
                .frame(maxWidth: 140)
        }
    }

    /// The number the field shows, by the title it was given (the model's current parameters).
    private func modelParameterValue(_ title: String) -> Double {
        switch title {
        case "Radius":
            return model.parameters.radius
        case "Length":
            return model.parameters.length
        case "Diameter":
            return model.parameters.holeDiameter
        case "Nominal Ø":
            return model.parameters.holeNominal
        case "Depth (0 = through)":
            return model.parameters.holeDepth
        case "Wall thickness":
            return model.parameters.thickness
        default:
            return 0
        }
    }

    @ViewBuilder
    private var previewSection: some View {
        Section {
            Button {
                Task { await model.preview() }
            } label: {
                Label("Preview", systemImage: "eye")
            }
            .disabled(model.isBusy || !model.parameters.isValid)
            .accessibilityIdentifier("pencil-feature-preview")

            if let picked = model.pickedSummary {
                Text(verbatim: picked)
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
            if let summary = model.previewSummary {
                Text(verbatim: summary)
                    .font(.subheadline.weight(.medium))
            }
            if let result = model.preview, result.ok {
                impactRows(result)
                if result.view == nil {
                    Label("Built, but the engine sent no view to draw.", systemImage: "rectangle.slash")
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                }
                if let reused = result.reusedSolid {
                    Text(verbatim: reused)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
        } header: {
            Text(verbatim: "Preview")
        } footer: {
            if let note = model.suitabilityNote {
                Text(verbatim: note)
            }
        }
    }

    @ViewBuilder
    private func impactRows(_ result: PencilFeaturePreviewResult) -> some View {
        if case .object(let volume)? = result.volumeMm3 {
            LabeledContent("Volume") {
                Text(verbatim: "\(Self.trim(volume["before"])) → \(Self.trim(volume["after"])) mm³ (\(Self.signed(volume["change"])) mm³)")
                    .font(.caption.monospacedDigit())
            }
        }
        if case .object(let faces)? = result.faces {
            LabeledContent("Faces") {
                Text(verbatim: "\(Self.trim(faces["before"])) → \(Self.trim(faces["after"]))")
                    .font(.caption.monospacedDigit())
            }
        }
        if case .array(let warnings)? = result.warnings {
            ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                Label(warning.displayText, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(Color.orange)
            }
        }
        if let evidence = result.evidence {
            Text(verbatim: "Evidence: \(evidence)")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        if model.isBusy {
            Section {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(verbatim: model.phase == .committing ? "Committing one revision…" : "Building the preview…")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
        }

        if let result = model.preview, !result.ok {
            Section {
                PencilRefusalView(
                    title: "Refused",
                    message: result.refused ?? "The engine refused the preview.",
                    next: result.next,
                    hint: result.hint,
                    feature: result.feature
                )
            }
        }

        if !model.hasKnownHead {
            Section {
                Label("Reload project before committing", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(Color.orange)
                if let onReload {
                    Button("Reload Project") {
                        model.settleConflict()
                        onReload()
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }

        if let failure = model.failure {
            Section {
                PencilRefusalView(
                    title: failure.isConflict ? "Revision Conflict (409)" : "Not Applied",
                    message: failure.displayMessage,
                    next: nil,
                    hint: failure.hint,
                    feature: nil
                )
                if failure.isConflict {
                    Button("Reload Latest Revision") {
                        model.settleConflict()
                        onReload?()
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("pencil-feature-reload")
                }
            }
        }

        if model.phase == .committed {
            Section {
                Label(
                    model.committedSaid.map { "Saved: \($0)" } ?? "Saved.",
                    systemImage: "checkmark.circle.fill"
                )
                .foregroundStyle(Color.green)
                if let head = model.committedHead {
                    Text(verbatim: "Head r\(head)")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
        }
    }

    // MARK: Helpers

    private func closeAfterCancel() {
        model.cancel()
        onDismiss?()
        dismiss()
    }

    private static func coordinate(_ v: PencilVec3) -> String {
        "(\(two(v.x)), \(two(v.y)), \(two(v.z)))"
    }

    private static func normal(_ v: PencilVec3) -> String {
        "(\(three(v.x)), \(three(v.y)), \(three(v.z)))"
    }

    private static func two(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private static func three(_ value: Double) -> String {
        String(format: "%.3f", value)
    }

    private static func trim(_ value: JSONValue?) -> String {
        guard case .number(let number)? = value else { return "—" }
        return String(format: "%.2f", number)
    }

    private static func signed(_ value: JSONValue?) -> String {
        guard case .number(let number)? = value else { return "—" }
        let text = String(format: "%.2f", number)
        return number > 0 ? "+\(text)" : text
    }
}

// MARK: - A refusal, in the engine's words

/// A decimal text field over a model parameter: the text is the person's while they type, and every value it parses
/// to is committed at once, so the preview behind it is reset as soon as the parameter moves.
private struct PencilNumberField: View {
    let title: String
    let value: Double
    let commit: (Double) -> Void

    @State private var text: String = ""

    var body: some View {
        TextField(title, text: $text)
            .keyboardType(.decimalPad)
            .multilineTextAlignment(.trailing)
            .accessibilityIdentifier("pencil-feature-value")
            .onAppear {
                text = Self.format(value)
            }
            .onChange(of: value) { _, newValue in
                // Changed elsewhere (a kind switch, a reload): show it, unless this field's own edit produced it.
                if let parsed = Self.parse(text), abs(parsed - newValue) < 1e-9 { return }
                text = Self.format(newValue)
            }
            .onChange(of: text) { _, newText in
                guard let parsed = Self.parse(newText) else { return }
                commit(parsed)
            }
    }

    private static func parse(_ text: String) -> Double? {
        let parsed = Double(text.replacingOccurrences(of: ",", with: "."))
        guard let parsed, parsed.isFinite else { return nil }
        return parsed
    }

    private static func format(_ value: Double) -> String {
        value.rounded(.toNearestOrAwayFromZero) == value
            ? String(Int(value))
            : String(format: "%.2f", value)
    }
}

private struct PencilRefusalView: View {
    let title: String
    let message: String
    let next: String?
    let hint: String?
    let feature: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "xmark.octagon.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.red)
            Text(verbatim: message)
                .font(.caption)
                .foregroundStyle(Color.primary)
            if let hint, !hint.isEmpty {
                Text(verbatim: hint)
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
            if let next, !next.isEmpty {
                Text(verbatim: "Next: \(next)")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
            if let feature, !feature.isEmpty {
                Text(verbatim: "Feature: \(feature)")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("pencil-feature-refusal")
    }
}

private extension View {
    func pencilInlineTitle() -> some View {
        #if os(iOS)
        return self.navigationBarTitleDisplayMode(.inline)
        #else
        return self
        #endif
    }
}
