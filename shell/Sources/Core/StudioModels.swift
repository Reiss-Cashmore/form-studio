import Foundation

// MARK: - /api/studio

/// Top-level workspace snapshot returned by `GET /api/studio`.
struct StudioSnapshot: Codable, Equatable, Sendable {
    let env: [String: JSONValue]?
    let projects: [ProjectSummary]
    let chat: JSONValue?
    let trash: Int?
    let recipes: [JSONValue]?
    let recipeTitles: [String: String]?
    let assistant: JSONValue?
    let featureKinds: [JSONValue]?

    enum CodingKeys: String, CodingKey {
        case env
        case projects
        case chat
        case trash
        case recipes
        case recipeTitles = "recipe_titles"
        case assistant
        case featureKinds = "feature_kinds"
    }
}

/// Summary of head checks on a project row in `StudioSnapshot.projects`.
struct ProjectChecksSummary: Codable, Equatable, Sendable {
    let pass: Int
    let warn: Int
    let fail: Int
    let rev: Int?
}

/// Project row returned inside `GET /api/studio` (`projects`).
struct ProjectSummary: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let recipe: String?
    let head: Int?
    let revisions: Int?
    let updated: Double?
    let approvedRev: Int?
    let purpose: String?
    let concept: JSONValue?
    let lineage: JSONValue?
    let alternative: JSONValue?
    let origin: JSONValue?
    let checks: ProjectChecksSummary?
    let parts: [String]?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case recipe
        case head
        case revisions
        case updated
        case approvedRev = "approved_rev"
        case purpose
        case concept
        case lineage
        case alternative
        case origin
        case checks
        case parts
        case error
    }
}

// MARK: - /api/projects/<id>

/// Full project state returned by `GET /api/projects/<id>`.
struct ProjectDetail: Codable, Equatable, Sendable {
    let purpose: PurposeDescription?
    let project: ProjectRecord?
    let recipe: RecipePublic?
    let status: [String: NodeStatus]?
    let approval: JSONValue?
    let gate: GateState?
    let fit: JSONValue?
    let actions: [JSONValue]?
    let costs: JSONValue?
    let calibration: JSONValue?
    let printer: JSONValue?
    let checks: ChecksPayload?
    let slice: JSONValue?
    let exports: JSONValue?
    let releases: [String]?
    let documents: [JSONValue]?
    let presets: JSONValue?
    let proof: ProofPayload?

    /// Whether the project is ready for release according to the server's `gate.ready`.
    var isDone: Bool {
        gate?.ready ?? false
    }

    /// Blocking or failed reasons reported by the server's `gate`.
    var openItems: [String] {
        gate?.reasons ?? []
    }
}

/// Purpose metadata returned inside `ProjectDetail.purpose`.
struct PurposeDescription: Codable, Equatable, Sendable {
    let purpose: String?
    let kind: String?
    let label: String?
    let isModel: Bool?
    let process: String?

    var effectiveKind: String? {
        purpose ?? kind
    }

    enum CodingKeys: String, CodingKey {
        case purpose
        case kind
        case label
        case isModel = "is_model"
        case process
    }
}

/// Core project record returned inside `ProjectDetail.project`.
struct ProjectRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let recipe: String?
    let head: Int
    let created: Double?
    let updated: Double?
    let revisions: [JSONValue]?
    let approvals: [JSONValue]?
    let annotations: [JSONValue]?
    let features: [JSONValue]?
    let parameters: [String: JSONValue]?
}

/// Public recipe metadata returned inside `ProjectDetail.recipe`.
struct RecipePublic: Codable, Equatable, Sendable {
    let id: String?
    let title: String?
    let parameters: [JSONValue]?
    let features: [JSONValue]?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case parameters = "params"
        case features
    }
}

/// Pipeline node status (`geometry`, `exports`, `checks`, `slice`) inside `ProjectDetail.status`.
struct NodeStatus: Codable, Equatable, Sendable {
    let state: String
    let key: String?
    let lastRev: Int?
    let unavailable: String?
    let off: JSONValue?

    enum CodingKeys: String, CodingKey {
        case state
        case key
        case lastRev = "last_rev"
        case unavailable
        case off
    }
}

/// Release gate state returned inside `ProjectDetail.gate`.
struct GateState: Codable, Equatable, Sendable {
    let ready: Bool
    let reasons: [String]
    let warnings: [GateItem]
    let failures: [GateItem]
    let blocking: [String]
    let canOverride: Bool?
    let evidenceLevel: String?
    let physical: Int?

    enum CodingKeys: String, CodingKey {
        case ready
        case reasons
        case warnings
        case failures
        case blocking
        case canOverride = "can_override"
        case evidenceLevel = "evidence_level"
        case physical
    }
}

/// A single warning or failure item inside `GateState`.
struct GateItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let value: String?
}

/// Checks artifact payload returned inside `ProjectDetail.checks`.
struct ChecksPayload: Codable, Equatable, Sendable {
    let rev: Int?
    let rollup: [String: Int]?
    let checks: [CheckItem]
}

/// Individual check row inside `ChecksPayload.checks`.
struct CheckItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let status: String
    let value: String?
    let detail: String?
    let evidence: String?
}

/// Contract proof summary returned inside `ProjectDetail.proof`.
struct ProofPayload: Codable, Equatable, Sendable {
    let summary: JSONValue?
    let green: Bool?
    let rows: [JSONValue]?
}

// MARK: - /api/projects/<id>/outputs, /revisions, /run, /job, /approve

/// Head output file entry returned by `GET /api/projects/<id>/outputs`.
struct ProjectOutputFile: Codable, Equatable, Identifiable, Sendable {
    let file: String
    let kind: String?
    let bytes: Int64?
    let url: String

    var id: String { file }
}

/// Response from `GET /api/projects/<id>/outputs`.
struct ProjectOutputsResponse: Codable, Equatable, Sendable {
    let folder: String?
    let revision: Int?
    let files: [ProjectOutputFile]
    let history: [JSONValue]?
}

/// Single revision entry returned by `GET /api/projects/<id>/revisions`.
struct ProjectRevision: Codable, Equatable, Identifiable, Sendable {
    let n: Int
    let ts: Double?
    let by: String?
    let origin: String?
    let note: String?
    let summary: String?
    let parent: Int?
    let head: Bool?
    let stamp: String?
    let changed: [String]?

    var id: Int { n }
}

/// Response from `GET /api/projects/<id>/revisions`.
struct ProjectRevisionsResponse: Codable, Equatable, Sendable {
    let head: Int
    let revisions: [ProjectRevision]
}

/// Response from `POST /api/projects/<id>/run`.
struct RunJobResponse: Codable, Equatable, Sendable {
    let job: String
}

/// Status of a background pipeline job returned by `GET /api/projects/<id>/job/<id>`.
struct RunJobStatus: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let project: String?
    let state: String
    let started: Double?
    let finished: Double?
    let head: Int?
    let error: JSONValue?
    let steps: [JSONValue]?

    var errorMessageText: String? {
        guard let error, error != .null else { return nil }
        switch error {
        case .string(let s):
            return s.isEmpty ? nil : s
        case .object(let dict):
            if case .string(let msg)? = dict["message"], !msg.isEmpty {
                if case .string(let hint)? = dict["hint"], !hint.isEmpty {
                    return "\(msg) \(hint)"
                }
                return msg
            }
            return error.displayText
        default:
            return error.displayText
        }
    }
}

/// Response from `POST /api/projects/<id>/approve`.
struct ApproveResult: Codable, Equatable, Sendable {
    let release: String
    let manifest: JSONValue?
}

// MARK: - /api/conversations & /api/conversations/<id>

/// Conversation row returned in `GET /api/conversations` and `POST /api/conversations`.
struct ConversationSummary: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String?
    let titleAuto: Bool?
    let thread: String?
    let project: String?
    let agent: String?
    let model: String?
    let effort: String?
    let created: Double?
    let updated: Double?
    let pinned: Bool?
    let preview: String?
    let state: String?
    let messages: Int?
    let events: Int?
    let draft: Bool?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case titleAuto = "title_auto"
        case thread
        case project
        case agent
        case model
        case effort
        case created
        case updated
        case pinned
        case preview
        case state
        case messages
        case events
        case draft
    }
}

/// Response from `GET /api/conversations`.
struct ConversationsListResponse: Codable, Equatable, Sendable {
    let conversations: [ConversationSummary]
    let running: Int?
}

/// Full conversation payload returned by `GET /api/conversations/<id>`.
///
/// Note: The server's `Conversations.get()` merges `meta` (where `events` is an integer event count)
/// with `events_from`, `items` (the actual event objects), and `next`.
struct ConversationDetail: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String?
    let project: String?
    let agent: String?
    let model: String?
    let effort: String?
    let session: String?
    let resolvedModel: String?
    let resolvedAgent: String?
    let resolvedLabel: String?
    let created: Double?
    let updated: Double?
    let pinned: Bool?
    let preview: String?
    let messages: Int?
    let events: Int?
    let eventsFrom: Int?
    let next: Int?
    let items: [JSONValue]?
    let designs: [JSONValue]?
    let state: String?
    let live: JSONValue?
    let job: String?
    let seconds: Double?
    let asking: JSONValue?
    let progress: JSONValue?
    let attachments: [ConversationAttachment]?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case project
        case agent
        case model
        case effort
        case session
        case resolvedModel = "resolved_model"
        case resolvedAgent = "resolved_agent"
        case resolvedLabel = "resolved_label"
        case created
        case updated
        case pinned
        case preview
        case messages
        case events
        case eventsFrom = "events_from"
        case next
        case items
        case designs
        case state
        case live
        case job
        case seconds
        case asking
        case progress
        case attachments
    }
}
