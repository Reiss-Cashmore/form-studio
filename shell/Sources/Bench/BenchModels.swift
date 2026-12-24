import Foundation
import SwiftUI

// MARK: - The Bench listing (`GET /api/projects/<id>/bench`, form/studies.py `listing`)

/// Every study, route and document of a design with its state for the head, as `form/studies.py` `listing` serves it.
/// Every field but `id` is optional so an unknown or missing key never fails decoding.
struct BenchListing: Codable, Equatable, Sendable {
    let project: String?
    let head: Int?
    let groups: [BenchGroup]?
    let entries: [BenchEntry]?
    let counts: [String: Int]?
    let rule: String?
}

/// One group of the Bench: `study`, `route` or `document`.
struct BenchGroup: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String?
    let stage: String?
}

/// One Bench entry as `form/studies.py` `entry()` (listing) and `show()` (full) build it.
struct BenchEntry: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let group: String?
    let groupLabel: String?
    let stage: String?
    let chapter: String?
    let label: String?
    let doc: String?
    let evidence: String?
    let by: String?
    let app: String?
    let tool: String?
    let heavy: Bool?
    let needs: [String]?
    let inputs: [String]?
    let head: Int?
    let headline: String?
    let rev: Int?
    let state: String?
    let why: String?
    let note: String?
    let row: String?
    let detail: String?
    let files: [JSONValue]?
    let ran: Double?
    let seconds: Double?
    let key: String?
    let job: String?
    let since: Double?
    let staleKey: String?
    let stateBefore: String?
    let error: BenchEntryError?
    let card: BenchCard?
    let start: BenchStarter?
    let next: BenchNextStep?
    let log: [BenchLogEntry]?
    let data: JSONValue?
    let live: Bool?
    let setup: String?
    let empty: Bool?
    let studies: [JSONValue]?
    let edit: JSONValue?
    let extra: JSONValue?

    enum CodingKeys: String, CodingKey {
        case id, group, stage, chapter, label, doc, evidence, by, app, tool, heavy, needs, inputs, head, headline
        case rev, state, why, note, row, detail, files, ran, seconds, key, job, since, error, card, start, next, log
        case data, live, setup, empty, studies, edit, extra
        case groupLabel = "group_label"
        case staleKey = "stale_key"
        case stateBefore = "state_before"
    }

    /// The display name: the label, else the id.
    var displayName: String {
        if let label, !label.isEmpty {
            return label
        }
        return id
    }

    /// The lower-cased state word (`never`, `current`, `stale`, `failed`, `running`, `unavailable`, `n/a`).
    var stateWord: String { (state ?? "").lowercased() }
}

/// A failure recorded on an entry: `{message, hint, feature, params, kind, remedy}` as `StudioError.public()` and
/// `RecipeError.public()` give it. Accepts a bare string too, so a different shape never fails the whole listing.
struct BenchEntryError: Decodable, Encodable, Equatable, Sendable {
    let message: String?
    let hint: String?
    let feature: String?
    let params: [String]?
    let kind: String?
    let remedy: JSONValue?

    init(
        message: String?,
        hint: String? = nil,
        feature: String? = nil,
        params: [String]? = nil,
        kind: String? = nil,
        remedy: JSONValue? = nil
    ) {
        self.message = message
        self.hint = hint
        self.feature = feature
        self.params = params
        self.kind = kind
        self.remedy = remedy
    }

    init(from decoder: Decoder) throws {
        let raw = try JSONValue(from: decoder)
        switch raw {
        case .string(let text):
            self.init(message: text)
        case .object(let dict):
            self.init(
                message: BenchJSON.string(dict["message"]),
                hint: BenchJSON.string(dict["hint"]),
                feature: BenchJSON.string(dict["feature"]),
                params: BenchJSON.strings(dict["params"]),
                kind: BenchJSON.string(dict["kind"]),
                remedy: dict["remedy"]
            )
        case .null:
            self.init(message: nil)
        default:
            self.init(message: raw.displayText)
        }
    }

    func encode(to encoder: Encoder) throws {
        var dict: [String: JSONValue] = [:]
        if let message { dict["message"] = .string(message) }
        if let hint { dict["hint"] = .string(hint) }
        if let feature { dict["feature"] = .string(feature) }
        if let params { dict["params"] = .array(params.map { .string($0) }) }
        if let kind { dict["kind"] = .string(kind) }
        if let remedy { dict["remedy"] = remedy }
        var container = encoder.singleValueContainer()
        try container.encode(JSONValue.object(dict))
    }
}

/// The opened row of an entry (`form/benchcards.py` `card`): works on, you give, you get, needs, an example.
struct BenchCard: Codable, Equatable, Sendable {
    let worksOn: String?
    let youGive: String?
    let youGet: String?
    let needs: [BenchCardNeed]?
    let example: BenchCardExample?

    enum CodingKeys: String, CodingKey {
        case needs, example
        case worksOn = "works_on"
        case youGive = "you_give"
        case youGet = "you_get"
    }
}

/// Something an entry needs installed (`{label, size}`).
struct BenchCardNeed: Codable, Equatable, Sendable {
    let label: String?
    let size: String?
}

/// The example picture of an entry's card.
struct BenchCardExample: Codable, Equatable, Sendable {
    let image: String?
    let caption: String?
    let result: Bool?
    let sample: String?
}

/// The starter brief for a design an entry would work on (`form/benchcards.py` `starter`).
struct BenchStarter: Codable, Equatable, Sendable {
    let text: String?
    let need: String?
    let label: String?
}

/// Heap-allocated box that breaks recursive value-type cycles while preserving `Codable`, `Equatable` and `Sendable`.
final class BenchBox<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        self.value = try Value(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
    }

    static func == (lhs: BenchBox<Value>, rhs: BenchBox<Value>) -> Bool {
        lhs.value == rhs.value
    }
}

/// What the row's button does now (`form/benchcards.py` `next_step`): `run`, `running`, `agent`, `release`, `setup`,
/// `install`, `settings`, `start`, `open` or `none`, with the words that go with it.
struct BenchNextStep: Codable, Equatable, Sendable {
    let kind: String?
    let label: String?
    let why: String?
    let id: String?
    let page: String?
    let module: String?
    let setup: String?
    let layers: Bool?
    private let thenBox: BenchBox<BenchNextStep>?
    let edit: JSONValue?

    var then: BenchNextStep? { thenBox?.value }

    init(
        kind: String? = nil,
        label: String? = nil,
        why: String? = nil,
        id: String? = nil,
        page: String? = nil,
        module: String? = nil,
        setup: String? = nil,
        layers: Bool? = nil,
        then: BenchNextStep? = nil,
        edit: JSONValue? = nil
    ) {
        self.kind = kind
        self.label = label
        self.why = why
        self.id = id
        self.page = page
        self.module = module
        self.setup = setup
        self.layers = layers
        self.thenBox = then.map(BenchBox.init)
        self.edit = edit
    }

    enum CodingKeys: String, CodingKey {
        case kind, label, why, id, page, module, setup, layers, edit
        case thenBox = "then"
    }
}

/// One line of an entry's run log (`{key, rev, ts, ok}`).
struct BenchLogEntry: Codable, Equatable, Sendable {
    let key: String?
    let rev: Int?
    let ts: Double?
    let ok: Bool?
}

// MARK: - Running one entry (`POST /api/projects/<id>/study`)

/// What `studies.start` answers: `{"job": id}`, `{"job": id, "running": true}`, `{"entry", "cached": true}`,
/// or for an agent-run or person-run entry `{id, by, state, tool, next, why}`.
struct BenchRunResponse: Decodable, Equatable, Sendable {
    let job: JSONValue?
    let entry: BenchEntry?
    let cached: Bool?
    let running: Bool?
    let id: String?
    let by: String?
    let state: String?
    let tool: String?
    let next: JSONValue?
    let why: String?

    /// The job to follow, whether the server wrote it as an id or as the job object.
    var jobID: String? {
        guard let job else { return nil }
        if case .string(let text) = job {
            return text.isEmpty ? nil : text
        }
        if case .object(let dict) = job, let id = BenchJSON.string(dict["id"]) {
            return id
        }
        return nil
    }

    var nextText: String? {
        guard let next else { return nil }
        if case .string(let text) = next {
            return text
        }
        return next.displayText
    }
}

/// Request body of `POST /api/projects/<id>/study`.
struct BenchStudyRequestBody: Encodable, Equatable, Sendable {
    let id: String
    let force: Bool
}

/// Request body of `POST /api/projects/<id>/job_cancel`.
struct BenchJobCancelRequestBody: Encodable, Equatable, Sendable {
    let job: String
}

// MARK: - Draft preview (`POST /api/projects/<id>/preview`)

/// The uncommitted candidate as `Studio.preview` serves it: the head's view payload (mesh, values, derived, ...) with
/// `impact` (what committing would touch), `fit` and `round_trip_s`. Only the numbers the editor shows are typed;
/// the mesh stays undecoded.
struct BenchPreviewResponse: Decodable, Equatable, Sendable {
    let impact: BenchImpact?
    let timing: JSONValue?
    let values: [String: Double]?
    let derived: [JSONValue]?
    let fit: JSONValue?
    let rev: Int?
    let volumeMm3: Double?
    let roundTripS: Double?

    enum CodingKeys: String, CodingKey {
        case impact, timing, values, derived, fit, rev
        case volumeMm3 = "volume_mm3"
        case roundTripS = "round_trip_s"
    }

    /// The build's wall time as the server measured it: `round_trip_s`, else `timing.total_s`.
    var totalSeconds: Double? {
        if let roundTripS {
            return roundTripS
        }
        guard case .object(let dict)? = timing else {
            return nil
        }
        return BenchJSON.double(dict["total_s"])
    }
}

/// What a change touches (`Studio.impact`): parameters, features, derived dimensions, metrics, and what it
/// invalidates or revokes.
struct BenchImpact: Decodable, Equatable, Sendable {
    let params: [BenchParamDelta]?
    let features: [BenchFeatureDelta]?
    let derived: [BenchDerivedDelta]?
    let metrics: [BenchMetricDelta]?
    let interfacesTouched: [String]?
    let geometryChanges: Bool?
    let invalidates: [String]?
    let revokesApproval: Bool?

    enum CodingKeys: String, CodingKey {
        case params, features, derived, metrics, invalidates
        case interfacesTouched = "interfaces_touched"
        case geometryChanges = "geometry_changes"
        case revokesApproval = "revokes_approval"
    }

    var hasContent: Bool {
        !(params?.isEmpty ?? true) || !(features?.isEmpty ?? true) || !(derived?.isEmpty ?? true)
            || !(metrics?.isEmpty ?? true) || !(invalidates?.isEmpty ?? true)
    }
}

/// A changed parameter: `{key, label, unit, from, to, group}`.
struct BenchParamDelta: Decodable, Equatable, Identifiable, Sendable {
    let key: String
    let label: String?
    let unit: String?
    let from: Double?
    let to: Double?
    let group: String?

    var id: String { key }
}

/// A feature the draft touches: `{id, label, role, change, area_delta}`; `change` is `added`, `removed`, `moved`,
/// `trimmed` or `resized`.
struct BenchFeatureDelta: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String?
    let role: String?
    let change: String?
    let areaDelta: Double?

    enum CodingKeys: String, CodingKey {
        case id, label, role, change
        case areaDelta = "area_delta"
    }
}

/// A derived dimension that follows from the change: `{key, label, unit, from, to, interface}`.
struct BenchDerivedDelta: Decodable, Equatable, Identifiable, Sendable {
    let key: String
    let label: String?
    let unit: String?
    let from: Double?
    let to: Double?
    let interface: Bool?

    var id: String { key }
}

/// A consequence in other words (material volume, statics, fit yield): `{key, label, unit, from, to}`.
struct BenchMetricDelta: Decodable, Equatable, Identifiable, Sendable {
    let key: String
    let label: String?
    let unit: String?
    let from: Double?
    let to: Double?

    var id: String { key }
}

/// Request body of `POST /api/projects/<id>/preview`.
struct BenchPreviewRequestBody: Encodable, Equatable, Sendable {
    let values: [String: Double]
}

// MARK: - Commit (`POST /api/projects/<id>/commit`)

/// Request body of `POST /api/projects/<id>/commit`: the changed values, the note, who commits, and the head the
/// draft was built on (`expect_head`, AGENTS.md rule 2) so nobody overwrites a newer revision. No provenance is sent:
/// a changed value becomes `assumed` on the server unless a person records how it was measured (rule 3).
struct BenchCommitRequestBody: Encodable, Equatable, Sendable {
    let values: [String: Double]
    let note: String
    let origin: String
    let expectHead: Int?

    enum CodingKeys: String, CodingKey {
        case values, note, origin
        case expectHead = "expect_head"
    }
}

/// `{"head": n, "job": id | null}` as the commit route answers; `job` is null when auto-regenerate is off.
struct BenchCommitResponse: Decodable, Equatable, Sendable {
    let head: Int
    let job: String?
}

// MARK: - The head stamp (`GET /api/projects/<id>/stamp`)

/// `{"head", "updated", "last": {n, origin, note}}`: what the web client polls to notice another writer.
struct BenchStamp: Decodable, Equatable, Sendable {
    let head: Int
    let updated: Double?
    let last: BenchStampLast?
}

struct BenchStampLast: Decodable, Equatable, Sendable {
    let n: Int?
    let origin: String?
    let note: String?
}

// MARK: - A job (`GET /api/projects/<id>/job/<job>`)

/// A job as `Studio.jobs` serves it: its id, its state (`running`, `done`, `failed`, `cancelled`, and `blocked` for a
/// pipeline with a step that waited), its steps, and an error the server writes as `{message, hint}`.
struct BenchJobStatus: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let project: String?
    let state: String?
    let started: Double?
    let finished: Double?
    let head: Int?
    let kind: String?
    let study: String?
    let cancelled: Bool?
    let error: JSONValue?
    let steps: [BenchJobStep]?

    var stateWord: String { (state ?? "").lowercased() }

    /// `done`, `failed`, `cancelled` or `blocked`: nothing more will change in this job.
    var isTerminal: Bool {
        ["done", "failed", "cancelled", "blocked"].contains(stateWord)
    }

    var errorMessage: String? { BenchJSON.errorText(error).message }
    var errorHint: String? { BenchJSON.errorText(error).hint }
}

/// One step of a job: `{node, label, state, started?, seconds?, error?}`.
struct BenchJobStep: Decodable, Equatable, Sendable {
    let node: String?
    let label: String?
    let state: String?
    let started: Double?
    let seconds: Double?
    let error: JSONValue?

    var errorMessage: String? { BenchJSON.errorText(error).message }
    var errorHint: String? { BenchJSON.errorText(error).hint }
}

// MARK: - What a Bench row's button does

/// The row's button, resolved from the entry's `next` (`form/benchcards.py` `next_step`) so that no button is a
/// silent no-op: Run starts the entry (or the entry `next.id` names first), Running follows the job, and a step the
/// native client cannot take (a setup, an install, a Settings page, the agent, a person's approval) is a disabled
/// button with its label and its `why`.
struct BenchEntryAction: Equatable, Sendable {
    let title: String
    let systemImage: String
    let isEnabled: Bool
    let isRunning: Bool
    let runID: String?
    let why: String?

    static func resolve(for entry: BenchEntry) -> BenchEntryAction {
        let kind = entry.next?.kind ?? ""
        if entry.stateWord == "running" || kind == "running" {
            return BenchEntryAction(
                title: "Running…",
                systemImage: "arrow.triangle.2.circlepath",
                isEnabled: false,
                isRunning: true,
                runID: nil,
                why: entry.why
            )
        }
        if kind == "run" {
            let id = entry.next?.id ?? entry.id
            let title = id == entry.id ? "Run" : (entry.next?.label ?? "Run \(id)")
            return BenchEntryAction(
                title: title,
                systemImage: "play.fill",
                isEnabled: true,
                isRunning: false,
                runID: id,
                why: entry.why
            )
        }
        if ["agent", "release", "setup", "install", "settings", "start", "open", "none"].contains(kind) {
            return BenchEntryAction(
                title: entry.next?.label ?? "Not available here",
                systemImage: "hand.raised",
                isEnabled: false,
                isRunning: false,
                runID: nil,
                why: entry.next?.why ?? entry.why
            )
        }
        let byEngine = (entry.by ?? "engine") == "engine"
        return BenchEntryAction(
            title: byEngine ? "Run" : "Ask your agent",
            systemImage: byEngine ? "play.fill" : "hand.raised",
            isEnabled: byEngine,
            isRunning: false,
            runID: byEngine ? entry.id : nil,
            why: entry.why
        )
    }

    /// A run can be asked again with `force`: the result is rebuilt under the same key.
    var canForceRerun: Bool {
        isEnabled && runID != nil
    }
}

// MARK: - Refusals

/// A refusal as `form/server.py` writes it: `{"error": {message, hint, head, moved_by, refined, feature, params,
/// kind}}` with the HTTP status, or `{"error": "text"}` for the plain ones.
struct BenchErrorEnvelope: Decodable, Equatable, Sendable {
    let error: BenchErrorDetail?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        error = try container.decodeIfPresent(BenchErrorDetail.self, forKey: .error)
    }

    enum CodingKeys: String, CodingKey {
        case error
    }
}

struct BenchErrorDetail: Decodable, Encodable, Equatable, Sendable {
    let message: String?
    let hint: String?
    let head: Int?
    let movedBy: String?
    let refined: [Int]?
    let feature: String?
    let params: [String]?
    let kind: String?
    let code: String?

    init(
        message: String?,
        hint: String? = nil,
        head: Int? = nil,
        movedBy: String? = nil,
        refined: [Int]? = nil,
        feature: String? = nil,
        params: [String]? = nil,
        kind: String? = nil,
        code: String? = nil
    ) {
        self.message = message
        self.hint = hint
        self.head = head
        self.movedBy = movedBy
        self.refined = refined
        self.feature = feature
        self.params = params
        self.kind = kind
        self.code = code
    }

    init(from decoder: Decoder) throws {
        let raw = try JSONValue(from: decoder)
        switch raw {
        case .string(let text):
            self.init(message: text)
        case .object(let dict):
            self.init(
                message: BenchJSON.string(dict["message"]),
                hint: BenchJSON.string(dict["hint"]),
                head: BenchJSON.int(dict["head"]),
                movedBy: BenchJSON.string(dict["moved_by"]),
                refined: BenchJSON.ints(dict["refined"]),
                feature: BenchJSON.string(dict["feature"]),
                params: BenchJSON.strings(dict["params"]),
                kind: BenchJSON.string(dict["kind"]),
                code: BenchJSON.string(dict["code"])
            )
        case .null:
            self.init(message: nil)
        default:
            self.init(message: raw.displayText)
        }
    }

    func encode(to encoder: Encoder) throws {
        var dict: [String: JSONValue] = [:]
        if let message { dict["message"] = .string(message) }
        if let hint { dict["hint"] = .string(hint) }
        if let head { dict["head"] = .number(Double(head)) }
        if let movedBy { dict["moved_by"] = .string(movedBy) }
        if let refined { dict["refined"] = .array(refined.map { .number(Double($0)) }) }
        if let feature { dict["feature"] = .string(feature) }
        if let params { dict["params"] = .array(params.map { .string($0) }) }
        if let kind { dict["kind"] = .string(kind) }
        if let code { dict["code"] = .string(code) }
        var container = encoder.singleValueContainer()
        try container.encode(JSONValue.object(dict))
    }
}

/// A refusal the Bench views show: the status, the server's words, and the fields they act on.
struct BenchRequestError: Error, Equatable, Sendable {
    let statusCode: Int
    let message: String
    let hint: String?
    let head: Int?
    let movedBy: String?
    let refined: [Int]
    let feature: String?
    let params: [String]
    let kind: String?

    /// 409: the design moved on from the head the draft was built on (`studio.moved_on`).
    var isHeadConflict: Bool { statusCode == 409 }

    /// 422: the candidate did not build (a `RecipeError` the kernel reported).
    var isBuildFailure: Bool { statusCode == 422 || kind == "recipe" }

    /// 400 with parameter names: keys the design does not have (`studio.unknown_params`).
    var isUnknownParameter: Bool { statusCode == 400 && !params.isEmpty }

    var displayMessage: String {
        message.isEmpty ? "Refused (HTTP \(statusCode))." : message
    }

    var displayHint: String? {
        guard let hint, !hint.isEmpty else { return nil }
        return hint
    }

    /// The parameters this refusal names, for marking rows.
    var namedParameters: Set<String> { Set(params) }
}

// MARK: - Parameters (the recipe's spec, the head's values and provenance)

/// One parameter of the recipe as `Param.public()` serves it (`form/recipes/base.py`): key, label, default, min, max,
/// step, unit, group, feature, doc, provenance. `choices` is read leniently for a design that offers them.
struct BenchRecipeParam: Decodable, Equatable, Identifiable, Sendable {
    let key: String
    let label: String?
    let defaultValue: Double?
    let min: Double?
    let max: Double?
    let step: Double?
    let unit: String?
    let group: String?
    let feature: String?
    let doc: String?
    let provenance: String?
    let choices: [String]?

    enum CodingKeys: String, CodingKey {
        case key, label, min, max, step, unit, group, feature, doc, provenance, choices
        case defaultValue = "default"
    }

    var id: String { key }

    var displayLabel: String {
        if let label, !label.isEmpty {
            return label
        }
        return key
    }

    var unitLabel: String {
        guard let unit, !unit.isEmpty else { return "" }
        return unit
    }
}

/// One row of the parameters editor: the recipe's spec joined with the head's value and its provenance.
struct BenchParameterRow: Identifiable, Equatable, Sendable {
    let param: BenchRecipeParam
    let value: Double
    let provenance: String

    var id: String { param.key }
    var key: String { param.key }
    var displayLabel: String { param.displayLabel }
    var unitLabel: String { param.unitLabel }

    /// `true` only when the head's revision records this value as `measured` (AGENTS.md rule 3).
    var isMeasured: Bool { provenance == "measured" }

    /// Joins the recipe's parameters with the head revision's `values` and `provenance` (`GET /api/projects/<id>`).
    static func rows(from detail: ProjectDetail) -> [BenchParameterRow] {
        let specs: [BenchRecipeParam] = (detail.recipe?.parameters ?? []).compactMap { raw in
            BenchJSON.decode(BenchRecipeParam.self, raw)
        }
        guard !specs.isEmpty else { return [] }

        let head = detail.project?.head
        var values: [String: Double] = [:]
        var provenance: [String: String] = [:]
        for raw in detail.project?.revisions ?? [] {
            guard case .object(let rev) = raw, BenchJSON.int(rev["n"]) == head else { continue }
            if case .object(let vals)? = rev["values"] {
                for (key, value) in vals {
                    if let number = BenchJSON.double(value) {
                        values[key] = number
                    }
                }
            }
            if case .object(let prov)? = rev["provenance"] {
                for (key, value) in prov {
                    if case .object(let entry) = value, let source = BenchJSON.string(entry["source"]) {
                        provenance[key] = source
                    }
                }
            }
        }

        return specs.map { spec in
            BenchParameterRow(
                param: spec,
                value: values[spec.key] ?? spec.defaultValue ?? 0,
                provenance: provenance[spec.key] ?? spec.provenance ?? "assumed"
            )
        }
    }
}

/// The next revision's number: one past the highest revision on record (what the web client's "Commit as" shows).
enum BenchRevision {
    static func next(after detail: ProjectDetail?) -> Int? {
        guard let detail else { return nil }
        var highest = detail.project?.head ?? 0
        for raw in detail.project?.revisions ?? [] {
            if case .object(let rev) = raw, let n = BenchJSON.int(rev["n"]), n > highest {
                highest = n
            }
        }
        return highest > 0 ? highest + 1 : nil
    }
}

// MARK: - JSON helpers (no extension on JSONValue: nothing here is a top-level name outside Bench*)

enum BenchJSON {
    static func object(_ value: JSONValue?) -> [String: JSONValue]? {
        guard case .object(let dict)? = value else { return nil }
        return dict
    }

    static func string(_ value: JSONValue?) -> String? {
        guard case .string(let text)? = value else { return nil }
        return text
    }

    static func strings(_ value: JSONValue?) -> [String]? {
        guard case .array(let items)? = value else { return nil }
        return items.compactMap { string($0) }
    }

    static func double(_ value: JSONValue?) -> Double? {
        guard case .number(let number)? = value, number.isFinite else { return nil }
        return number
    }

    static func int(_ value: JSONValue?) -> Int? {
        guard let number = double(value), number.rounded(.towardZero) == number,
              number >= Double(Int.min), number < Double(Int.max) else { return nil }
        return Int(number)
    }

    static func ints(_ value: JSONValue?) -> [Int]? {
        guard case .array(let items)? = value else { return nil }
        return items.compactMap { int($0) }
    }

    static func bool(_ value: JSONValue?) -> Bool? {
        guard case .bool(let flag)? = value else { return nil }
        return flag
    }

    static func array(_ value: JSONValue?) -> [JSONValue]? {
        guard case .array(let items)? = value else { return nil }
        return items
    }

    /// An error the server writes as `{message, hint}`, or as a bare string.
    static func errorText(_ value: JSONValue?) -> (message: String?, hint: String?) {
        guard let value else { return (nil, nil) }
        switch value {
        case .string(let text):
            return (text, nil)
        case .object(let dict):
            return (string(dict["message"]), string(dict["hint"]))
        case .null:
            return (nil, nil)
        default:
            return (value.displayText, nil)
        }
    }

    /// Decodes one `JSONValue` into a typed model, or `nil` when its shape differs (nothing here throws on).
    static func decode<T: Decodable>(_ type: T.Type, _ value: JSONValue?) -> T? {
        guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

// MARK: - HTTP (the engine, with the refusal read in full)

/// On the main actor like the views that call it, so the engine reference (`any Engine`, not `Sendable`) never
/// crosses an actor boundary on the way in; the network wait happens inside the engine's own async call.
@MainActor
enum BenchHTTP {
    /// POSTs a JSON body and returns the status with the whole answer, so a refusal is read as the server wrote it.
    static func post<Body: Encodable>(_ engine: any Engine, path: String, body: Body) async throws -> (statusCode: Int, data: Data) {
        let encoded = try JSONEncoder().encode(body)
        let response = try await engine.rawRequest(
            path,
            method: "POST",
            body: encoded,
            headers: ["Content-Type": "application/json"]
        )
        return (response.response.statusCode, response.data)
    }

    /// GETs a path and returns the status with the whole answer.
    static func get(_ engine: any Engine, path: String) async throws -> (statusCode: Int, data: Data) {
        let response = try await engine.rawRequest(path)
        return (response.response.statusCode, response.data)
    }

    /// The refusal in a non-2xx answer: the error envelope when there is one, else the status and a preview.
    static func error(statusCode: Int, data: Data) -> BenchRequestError {
        if let envelope = try? JSONDecoder().decode(BenchErrorEnvelope.self, from: data), let detail = envelope.error {
            return BenchRequestError(
                statusCode: statusCode,
                message: detail.message ?? "",
                hint: detail.hint,
                head: detail.head,
                movedBy: detail.movedBy,
                refined: detail.refined ?? [],
                feature: detail.feature,
                params: detail.params ?? [],
                kind: detail.kind
            )
        }
        let preview = String(data: data.prefix(256), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return BenchRequestError(
            statusCode: statusCode,
            message: preview.isEmpty ? "Refused (HTTP \(statusCode))." : preview,
            hint: nil,
            head: nil,
            movedBy: nil,
            refined: [],
            feature: nil,
            params: [],
            kind: nil
        )
    }
}

// MARK: - Words and colours (rule 5: the evidence class is named as the server names it)

/// The state of a Bench entry, as `form/studies.py` `STATES` names it.
enum BenchState {
    static func label(_ state: String) -> String {
        let word = state.lowercased()
        return word == "n/a" ? word : word.uppercased()
    }

    static func color(_ state: String) -> Color {
        switch state.lowercased() {
        case "current":
            return .green
        case "running":
            return .blue
        case "stale":
            return .orange
        case "failed":
            return .red
        case "unavailable":
            return .purple
        default:
            return .secondary
        }
    }

    static func symbol(_ state: String) -> String {
        switch state.lowercased() {
        case "current":
            return "checkmark.circle.fill"
        case "running":
            return "arrow.triangle.2.circlepath"
        case "stale":
            return "clock.badge.exclamationmark"
        case "failed":
            return "xmark.octagon.fill"
        case "unavailable":
            return "lock.circle"
        case "never":
            return "circle.dashed"
        default:
            return "minus.circle"
        }
    }

    /// The counts line, "N current · N stale …", with only the states that have entries.
    static func summary(_ counts: [String: Int]?) -> String {
        guard let counts else { return "" }
        let order = ["current", "running", "stale", "never", "failed", "unavailable", "n/a"]
        let parts = order.compactMap { state -> String? in
            guard let n = counts[state], n > 0 else { return nil }
            return "\(n) \(label(state).lowercased())"
        }
        return parts.joined(separator: " · ")
    }
}

/// The evidence class of a headline (AGENTS.md rule 5): computed, heuristic, model, simulation; a provenance word
/// for a value (rule 3): measured, specified, assumed, from photo.
enum BenchEvidence {
    static func label(_ word: String?) -> String {
        guard let word, !word.isEmpty else { return "" }
        switch word.lowercased() {
        case "simulated":
            return "simulation"
        default:
            return word.lowercased()
        }
    }

    static func color(_ word: String?) -> Color {
        switch (word ?? "").lowercased() {
        case "computed", "specified":
            return .blue
        case "heuristic":
            return .purple
        case "model":
            return .teal
        case "simulated":
            return .indigo
        case "physical", "measured", "sourced":
            return .green
        case "assumed":
            return .orange
        default:
            return .secondary
        }
    }

    static func provenanceLabel(_ word: String) -> String {
        switch word.lowercased() {
        case "measured":
            return "Measured"
        case "specified":
            return "Specified"
        case "assumed":
            return "Assumed"
        case "photo":
            return "From photo"
        default:
            return word.isEmpty ? "Assumed" : word
        }
    }

    /// Who runs an entry (`form/studies.py` `BY`), as a row says it.
    static func byLabel(_ word: String?) -> String {
        switch (word ?? "").lowercased() {
        case "agent":
            return "your agent"
        case "person":
            return "you"
        default:
            return "engine"
        }
    }
}

// MARK: - Numbers as the web client writes them (`form/web/core.js` `fmt` and `trim`)

enum BenchFormat {
    /// A number with up to `digits` decimals and no trailing zeros ("—" when there is none).
    static func trim(_ value: Double?, digits: Int = 3) -> String {
        guard let value, value.isFinite else { return "—" }
        var text = String(format: "%.\(digits)f", value)
        while text.hasSuffix("0") {
            text.removeLast()
        }
        if text.hasSuffix(".") {
            text.removeLast()
        }
        if text == "-0" {
            text = "0"
        }
        return text
    }

    /// A number with exactly `digits` decimals ("—" when there is none).
    static func fixed(_ value: Double?, digits: Int = 2) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.\(digits)f", value)
    }

    /// A change "from → to", with the sign the numbers carry.
    static func delta(from: Double?, to: Double?, unit: String?, digits: Int = 3) -> String {
        let left = trim(from, digits: digits)
        let right = trim(to, digits: digits)
        let suffix = (unit?.isEmpty == false) ? " \(unit ?? "")" : ""
        return "\(left) → \(right)\(suffix)"
    }

    /// "r05".
    static func revision(_ n: Int?) -> String {
        guard let n else { return "r—" }
        return String(format: "r%02d", n)
    }

    /// A timestamp as a date and time.
    static func timestamp(_ ts: Double?) -> String? {
        guard let ts, ts.isFinite else { return nil }
        return Date(timeIntervalSince1970: ts).formatted(date: .abbreviated, time: .shortened)
    }

    /// "3 min ago", "just now" (never "in …": a time ahead of the clock reads as now).
    static func ago(_ ts: Double?) -> String? {
        guard let ts, ts.isFinite else { return nil }
        let date = Date(timeIntervalSince1970: min(ts, Date().timeIntervalSince1970))
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.dateTimeStyle = .named
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    /// A duration in seconds as a person reads it.
    static func duration(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        if seconds < 60 {
            return "\(trim(seconds, digits: 1)) s"
        }
        let minutes = Int(seconds / 60)
        if minutes < 60 {
            return "\(minutes) min"
        }
        return "\(minutes / 60) h \(String(format: "%02d", minutes % 60)) min"
    }

    /// A build time in milliseconds, as the web client's draft header says it.
    static func milliseconds(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        return "\(Int((seconds * 1000).rounded())) ms"
    }

    /// Parses a typed number (a comma is a decimal point too).
    static func parseNumber(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard !cleaned.isEmpty else { return nil }
        let value = Double(cleaned)
        guard let value, value.isFinite else { return nil }
        return value
    }
}
