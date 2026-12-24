import Foundation
import simd

// MARK: - Points
//
// The engine's `picking.faces` and `picking.edges` records carry points as `[x, y, z]` in design millimetres, and the
// viewport hands back `SIMD3<Float>`. One small value type keeps both Codable, Equatable and Sendable (docs/plans/ipad/
// 14-native-client-phase3-pencil.md §2: the picking payload; §3A: the hit readout).

/// A point or direction in design millimetres: Codable where `SIMD3` is not, and convertible both ways.
struct PencilVec3: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var z: Double

    init(x: Double, y: Double, z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }

    init(_ v: SIMD3<Float>) {
        self.init(x: Double(v.x), y: Double(v.y), z: Double(v.z))
    }

    init(_ v: SIMD3<Double>) {
        self.init(x: v.x, y: v.y, z: v.z)
    }

    /// `[x, y, z]` as the engine writes a pick (`picks: [{"at": [x, y, z]}]`).
    var array: [Double] {
        [x, y, z]
    }

    var simd: SIMD3<Float> {
        SIMD3<Float>(Float(x), Float(y), Float(z))
    }

    var simdDouble: SIMD3<Double> {
        SIMD3<Double>(x, y, z)
    }

    var length: Double {
        simd_length(simdDouble)
    }

    var normalized: PencilVec3 {
        let len = length
        guard len > 1e-12 else { return self }
        return PencilVec3(simdDouble / len)
    }

    static func - (lhs: PencilVec3, rhs: PencilVec3) -> PencilVec3 {
        PencilVec3(lhs.simdDouble - rhs.simdDouble)
    }

    static func + (lhs: PencilVec3, rhs: PencilVec3) -> PencilVec3 {
        PencilVec3(lhs.simdDouble + rhs.simdDouble)
    }

    static func * (lhs: PencilVec3, scalar: Double) -> PencilVec3 {
        PencilVec3(lhs.simdDouble * scalar)
    }

    /// A point on the segment `a`→`b` at parameter `t`, clamped to the segment.
    static func lerp(_ a: PencilVec3, _ b: PencilVec3, t: Double) -> PencilVec3 {
        let clamped = max(0.0, min(1.0, t))
        return a + (b - a) * clamped
    }

    /// An array of exactly three numbers; anything else is `nil` (never a guessed point).
    init?(array: [Double]?) {
        guard let array, array.count == 3 else { return nil }
        self.init(x: array[0], y: array[1], z: array[2])
    }
}

/// Optional-point decoding shared by the face and edge records: absent is `nil`, present-but-malformed is refused.
private enum PencilPointCoding {
    static func decodeIfPresent<S: KeyedDecodingContainerProtocol>(
        _ container: S,
        _ key: S.Key,
        record: String
    ) throws -> PencilVec3? {
        let raw = try container.decodeIfPresent([Double].self, forKey: key)
        guard let raw else { return nil }
        guard raw.count == 3 else {
            throw DecodingError.dataCorruptedError(
                forKey: key,
                in: container,
                debugDescription: "\(record).\(key) must be [x, y, z] (got \(raw.count) numbers)"
            )
        }
        return PencilVec3(x: raw[0], y: raw[1], z: raw[2])
    }
}

// MARK: - Picking payload (`GET /view?pick=1`, the `picking` object)

/// One B-rep face of the head, keyed in `picking.faces` by its string face id (the ids are sparse, so the payload is
/// an object, never a dense array). `normal` and `center` are in design mm: exact for `kind == "plane"`, representative
/// at `center` for curved faces.
struct PencilPickedFace: Codable, Equatable, Sendable {
    let id: Int
    let feature: String?
    let part: String?
    let normal: PencilVec3?
    let center: PencilVec3?
    let kind: String?
    let area: Double?

    enum CodingKeys: String, CodingKey {
        case id
        case feature
        case part
        case normal
        case center
        case kind
        case area
    }

    init(
        id: Int,
        feature: String? = nil,
        part: String? = nil,
        normal: PencilVec3? = nil,
        center: PencilVec3? = nil,
        kind: String? = nil,
        area: Double? = nil
    ) {
        self.id = id
        self.feature = feature
        self.part = part
        self.normal = normal
        self.center = center
        self.kind = kind
        self.area = area
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let idValue = try c.decode(Int.self, forKey: .id)
        let record = "picking.faces[\(idValue)]"
        let featureValue = try c.decodeIfPresent(String.self, forKey: .feature)
        let partValue = try c.decodeIfPresent(String.self, forKey: .part)
        let normalValue = try PencilPointCoding.decodeIfPresent(c, .normal, record: record)
        let centerValue = try PencilPointCoding.decodeIfPresent(c, .center, record: record)
        let kindValue = try c.decodeIfPresent(String.self, forKey: .kind)
        let areaValue = try c.decodeIfPresent(Double.self, forKey: .area)
        self.init(
            id: idValue,
            feature: featureValue,
            part: partValue,
            normal: normalValue,
            center: centerValue,
            kind: kindValue,
            area: areaValue
        )
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(feature, forKey: .feature)
        try c.encodeIfPresent(part, forKey: .part)
        try c.encodeIfPresent(normal, forKey: .normal)
        try c.encodeIfPresent(center, forKey: .center)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encodeIfPresent(area, forKey: .area)
    }

    /// Only a plane's `normal` holds at every point of the face.
    var isPlanar: Bool {
        kind == "plane"
    }
}

/// One B-rep edge of the head in design mm. `id` is the 0-based edge index, distinct from the face ids. A closed curve
/// (a circle) has `p0 == p1`, which makes `mid` the point that is surely on it.
struct PencilPickedEdge: Codable, Equatable, Identifiable, Sendable {
    let id: Int
    let feature: String?
    let part: String?
    let p0: PencilVec3
    let p1: PencilVec3
    let mid: PencilVec3
    let kind: String?

    enum CodingKeys: String, CodingKey {
        case id
        case feature
        case part
        case p0
        case p1
        case mid
        case kind
    }

    init(
        id: Int,
        feature: String? = nil,
        part: String? = nil,
        p0: PencilVec3,
        p1: PencilVec3,
        mid: PencilVec3,
        kind: String? = nil
    ) {
        self.id = id
        self.feature = feature
        self.part = part
        self.p0 = p0
        self.p1 = p1
        self.mid = mid
        self.kind = kind
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let idValue = try c.decode(Int.self, forKey: .id)
        let featureValue = try c.decodeIfPresent(String.self, forKey: .feature)
        let partValue = try c.decodeIfPresent(String.self, forKey: .part)
        // p0, p1 and mid are the record; one that is missing or malformed is refused as a whole (never a guessed point).
        let record = "picking.edges[\(idValue)]"
        guard let p0Value = try PencilPointCoding.decodeIfPresent(c, .p0, record: record),
              let p1Value = try PencilPointCoding.decodeIfPresent(c, .p1, record: record),
              let midValue = try PencilPointCoding.decodeIfPresent(c, .mid, record: record) else {
            throw DecodingError.dataCorruptedError(
                forKey: .mid,
                in: c,
                debugDescription: "\(record): p0, p1 and mid must each be [x, y, z]"
            )
        }
        let kindValue = try c.decodeIfPresent(String.self, forKey: .kind)
        self.init(
            id: idValue,
            feature: featureValue,
            part: partValue,
            p0: p0Value,
            p1: p1Value,
            mid: midValue,
            kind: kindValue
        )
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(feature, forKey: .feature)
        try c.encodeIfPresent(part, forKey: .part)
        try c.encode(p0, forKey: .p0)
        try c.encode(p1, forKey: .p1)
        try c.encode(mid, forKey: .mid)
        try c.encodeIfPresent(kind, forKey: .kind)
    }

    /// A straight edge: any point between `p0` and `p1` is on it. A closed curve (`p0 == p1`) snaps to `mid`.
    var isLine: Bool {
        kind == "line" && p0 != p1
    }

    var isClosed: Bool {
        p0 == p1
    }
}

/// The `picking` object of `GET /api/projects/<id>/view?pick=1`: every attributed face of the head keyed by string face
/// id, and its B-rep edges. Default `/view` carries neither; `edges` and `faces` decode as empty when the engine omits
/// them, so a mesh-textured design (faces it cannot attribute) still gets a working edge list or an honest empty one.
struct PencilPickingPayload: Codable, Equatable, Sendable {
    var faces: [String: PencilPickedFace]
    var edges: [PencilPickedEdge]

    init(faces: [String: PencilPickedFace] = [:], edges: [PencilPickedEdge] = []) {
        self.faces = faces
        self.edges = edges
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        faces = try c.decodeIfPresent([String: PencilPickedFace].self, forKey: .faces) ?? [:]
        edges = try c.decodeIfPresent([PencilPickedEdge].self, forKey: .edges) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case faces
        case edges
    }

    /// The face record for an OCCT face id, or `nil` when the head does not attribute that face.
    func face(id: Int) -> PencilPickedFace? {
        faces[String(id)]
    }
}

// MARK: - Hit resolution

/// Where a hit's normal came from, so the readout can say so (AGENTS.md rules 3 and 5: say which one you report).
enum PencilNormalSource: String, Codable, Equatable, Sendable {
    /// The B-rep normal of a plane: exact at every point of the face.
    case brepExact = "brep_exact"
    /// The B-rep normal of a curved face at its centre: representative, not this point's.
    case brepCenter = "brep_center"
    /// The hit triangle's own normal (the viewport mesh), for a face the engine did not attribute or a curved face
    /// where the local normal is wanted.
    case hitTriangle = "hit_triangle"
    /// No normal: an edge pick, or a hit with nothing to take one from.
    case none
}

/// A resolved hover or tap on the head: which mesh node, feature, part, OCCT face and (for an edge snap) B-rep edge it
/// landed on, the point in design mm, and the unit normal with its provenance.
struct PencilHitInfo: Codable, Equatable, Sendable {
    /// Index into `DecodedDesignView.features`, which is the order `DesignViewer` built its nodes in.
    let meshIndex: Int
    /// The assembly part, when the design has more than one.
    let part: String?
    /// The feature method the hit geometry was built by (the node's name).
    let feature: String
    /// The triangle index within the feature node (`SCNHitTestResult.faceIndex`).
    let faceIndex: Int
    /// The OCCT face id from `face_ids[faceIndex]`, or `nil` when the mesh carries no face map.
    let occtFaceID: Int?
    /// The hit point (or the snapped point on an edge), design mm.
    let worldPoint: PencilVec3
    /// Unit normal at the point, or `nil` for an edge.
    let normal: PencilVec3?
    /// The OCCT surface kind (`plane`, `cylinder`, `cone`, `sphere`, `torus`, `bspline`, ...), when attributed.
    let faceKind: String?
    /// The face's area in mm² as the engine reports it, when attributed.
    let area: Double?
    /// Set when the hit snapped to a B-rep edge: the edge record. The point is then on that edge.
    let edge: PencilPickedEdge?
    let normalSource: PencilNormalSource

    init(
        meshIndex: Int,
        part: String?,
        feature: String,
        faceIndex: Int,
        occtFaceID: Int?,
        worldPoint: PencilVec3,
        normal: PencilVec3?,
        faceKind: String?,
        area: Double?,
        edge: PencilPickedEdge? = nil,
        normalSource: PencilNormalSource = .none
    ) {
        self.meshIndex = meshIndex
        self.part = part
        self.feature = feature
        self.faceIndex = faceIndex
        self.occtFaceID = occtFaceID
        self.worldPoint = worldPoint
        self.normal = normal
        self.faceKind = faceKind
        self.area = area
        self.edge = edge
        self.normalSource = normalSource
    }

    var isEdge: Bool {
        edge != nil
    }

    /// `picks: [{"at": [x, y, z]}]` for `POST /api/projects/<id>/model`.
    var pickArray: [Double] {
        worldPoint.array
    }

    /// "Face 12" or "Edge 4" for a readout; the mesh triangle when neither is attributed.
    var targetLabel: String {
        if let edge {
            return "Edge \(edge.id)"
        }
        if let occtFaceID {
            return "Face \(occtFaceID)"
        }
        return "Triangle \(faceIndex)"
    }

    /// Whether the feature id names a sketch-based feature (`extrude`, `cut`, `revolve`, `groove`), whose sketch
    /// `GET /sketch?feature=<fid>` can show. Feature ids are `<kind>_<n>`; the integrator may prefer the tree's kind.
    var isSketchBasedFeature: Bool {
        PencilHitInfo.sketchKinds.contains { feature == $0 || feature.hasPrefix($0 + "_") }
    }

    static let sketchKinds: [String] = ["extrude", "cut", "revolve", "groove"]
}

// MARK: - Tool mode

/// The unified Pencil tool (docs/plans/ipad/14-native-client-phase3-pencil.md §3A.4): the radial palette's four
/// segments. `PenPointerTool` (P8-I) carries the same cases; this enum is the palette's own, Codable value.
enum PencilToolMode: String, CaseIterable, Codable, Equatable, Identifiable, Sendable {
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

    /// A short line under the segment name in the palette.
    var hint: String {
        switch self {
        case .select:
            return "Tap a face"
        case .orbit:
            return "Drag to turn"
        case .measure:
            return "Two points"
        case .feature:
            return "Fillet, hole…"
        }
    }

    /// Whether this tool picks faces and edges on a pencil tap (the picker controller's business).
    var picksOnTap: Bool {
        self == .select || self == .feature
    }

    /// The double-tap cycle of Pencil Pro: Select and Orbit trade places, the other two are kept (the palette is
    /// the way to them).
    func doubleTapToggled() -> PencilToolMode {
        self == .select ? .orbit : .select
    }

    /// Clockwise placement around the palette, starting at the top.
    static let radialOrder: [PencilToolMode] = [.select, .feature, .orbit, .measure]
}

// MARK: - face_ids decoding

/// Decodes `mesh[i].face_ids` from `GET /view?pick=1`: a base64 string of little-endian `UInt32`, one per triangle,
/// mapping `SCNHitTestResult.faceIndex` to the OCCT face id. Mesh-textured designs omit the key, so an absent value is
/// `nil` and the caller falls back to the hit triangle; a malformed value is `nil` too, logged, never a wrong id.
enum PencilFaceIDDecoder {
    static func decode(_ base64: String?) -> [UInt32]? {
        guard let base64, !base64.isEmpty else { return nil }
        do {
            return try decodeStrict(base64)
        } catch {
            ProbeLog.shared.log("pencil-pick", "face_ids ignored: \(error.localizedDescription)")
            return nil
        }
    }

    static func decodeStrict(_ base64: String) throws -> [UInt32] {
        guard let data = Data(base64Encoded: base64) else {
            throw PencilFaceIDDecodeError.invalidBase64
        }
        let stride = MemoryLayout<UInt32>.size
        guard data.count % stride == 0 else {
            throw PencilFaceIDDecodeError.invalidByteLength(data.count)
        }
        let count = data.count / stride
        var values = [UInt32](repeating: 0, count: count)
        guard count > 0 else { return values }
        // Assembled byte by byte as little-endian, so the result does not depend on the host's byte order.
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<count {
                let b0 = UInt32(raw[i * 4])
                let b1 = UInt32(raw[i * 4 + 1])
                let b2 = UInt32(raw[i * 4 + 2])
                let b3 = UInt32(raw[i * 4 + 3])
                values[i] = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
            }
        }
        return values
    }
}

enum PencilFaceIDDecodeError: Error, LocalizedError, Equatable {
    case invalidBase64
    case invalidByteLength(Int)

    var errorDescription: String? {
        switch self {
        case .invalidBase64:
            return "face_ids is not valid base64"
        case .invalidByteLength(let bytes):
            return "face_ids has \(bytes) bytes, not a multiple of 4"
        }
    }
}

// MARK: - Whole-payload decoding

/// Decodes the `picking` object of a `/view?pick=1` response body without touching the mesh arrays (the viewer's own
/// loader does that), so the integrator can hand both to the viewer and to `PencilPickerController`.
enum PencilPickingPayloadDecoder {
    static func decode(from viewBody: Data) throws -> PencilPickingPayload? {
        let envelope = try JSONDecoder().decode(PencilViewPickingEnvelope.self, from: viewBody)
        return envelope.picking
    }
}

private struct PencilViewPickingEnvelope: Decodable {
    let picking: PencilPickingPayload?
}
