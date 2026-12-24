import Foundation

/// Colormap family used to render a scalar result overlay.
enum OverlayColormapKind: String, Codable, Equatable, Sendable {
    case viridis
    case diverging

    static func inferred(kind: String?, title: String?) -> OverlayColormapKind {
        let haystack = "\(kind ?? "") \(title ?? "")".lowercased()
        let divergingKeywords = ["scan", "deviation", "diverg", "signed", "tolerance", "error", "warp"]
        if divergingKeywords.contains(where: { haystack.contains($0) }) {
            return .diverging
        }
        return .viridis
    }
}

/// Optional legend stop entry from an overlay payload.
struct OverlayLegendStop: Codable, Equatable, Sendable {
    let value: Double?
    let position: Double?
    let label: String?
    let color: String?
    let rgb: [Double]?
}

/// Summary row returned by `GET /api/projects/<id>/overlays`.
struct OverlaySummary: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: String?
    let title: String?
    let unit: String?
    let min: Double?
    let max: Double?
    let evidenceClass: String?
    let legendStops: [OverlayLegendStop]?

    var displayTitle: String {
        if let title, !title.isEmpty {
            return title
        }
        if let kind, !kind.isEmpty {
            return kind
        }
        return id
    }

    var colormapKind: OverlayColormapKind {
        OverlayColormapKind.inferred(kind: kind, title: title)
    }

    init(
        id: String,
        kind: String? = nil,
        title: String? = nil,
        unit: String? = nil,
        min: Double? = nil,
        max: Double? = nil,
        evidenceClass: String? = nil,
        legendStops: [OverlayLegendStop]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.unit = unit
        self.min = min
        self.max = max
        self.evidenceClass = evidenceClass
        self.legendStops = legendStops
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case title
        case unit
        case min
        case max
        case lo
        case hi
        case evidenceClass
        case evidence_class
        case legendStops
        case legend_stops
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decodeIfPresent(String.self, forKey: .id)
        let decodedKind = try c.decodeIfPresent(String.self, forKey: .kind)
        let decodedTitle = try c.decodeIfPresent(String.self, forKey: .title)

        self.id = decodedID ?? decodedKind ?? decodedTitle ?? "overlay"
        self.kind = decodedKind
        self.title = decodedTitle
        self.unit = try c.decodeIfPresent(String.self, forKey: .unit)
        self.min = try c.decodeIfPresent(Double.self, forKey: .min)
            ?? c.decodeIfPresent(Double.self, forKey: .lo)
        self.max = try c.decodeIfPresent(Double.self, forKey: .max)
            ?? c.decodeIfPresent(Double.self, forKey: .hi)
        self.evidenceClass = try c.decodeIfPresent(String.self, forKey: .evidenceClass)
            ?? c.decodeIfPresent(String.self, forKey: .evidence_class)
        self.legendStops = try c.decodeIfPresent([OverlayLegendStop].self, forKey: .legendStops)
            ?? c.decodeIfPresent([OverlayLegendStop].self, forKey: .legend_stops)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(unit, forKey: .unit)
        try c.encodeIfPresent(min, forKey: .min)
        try c.encodeIfPresent(max, forKey: .max)
        try c.encodeIfPresent(evidenceClass, forKey: .evidenceClass)
        try c.encodeIfPresent(legendStops, forKey: .legendStops)
    }
}

/// Response wrapper for `GET /api/projects/<id>/overlays`, accepting either an object or a bare array.
struct OverlayListResponse: Codable, Equatable, Sendable {
    let overlays: [OverlaySummary]

    init(overlays: [OverlaySummary]) {
        self.overlays = overlays
    }

    private enum CodingKeys: String, CodingKey {
        case overlays
    }

    init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: CodingKeys.self),
           let list = try container.decodeIfPresent([OverlaySummary].self, forKey: .overlays) {
            self.overlays = list
            return
        }
        let single = try decoder.singleValueContainer()
        if let list = try? single.decode([OverlaySummary].self) {
            self.overlays = list
            return
        }
        self.overlays = []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(overlays, forKey: .overlays)
    }
}

/// Errors produced when decoding base64 little-endian Float32 scalar buffers.
enum OverlayDecodeError: Error, LocalizedError, Equatable, Sendable {
    case invalidBase64
    case unalignedByteCount(Int)

    var errorDescription: String? {
        switch self {
        case .invalidBase64:
            return "Overlay scalar buffer is not valid base64."
        case .unalignedByteCount(let count):
            return "Overlay scalar buffer byte count (\(count)) is not a multiple of 4."
        }
    }
}

/// Full scalar field payload returned by `GET /api/projects/<id>/overlays/<overlay_id>`.
struct OverlayFieldPayload: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: String?
    let title: String?
    let unit: String?
    let min: Double?
    let max: Double?
    let evidenceClass: String?
    let valuesBase64: String?
    let featureValues: [String: [Float]]?
    let inlineValues: [Float]?
    let legendStops: [OverlayLegendStop]?

    var displayTitle: String {
        if let title, !title.isEmpty {
            return title
        }
        if let kind, !kind.isEmpty {
            return kind
        }
        return id
    }

    var colormapKind: OverlayColormapKind {
        OverlayColormapKind.inferred(kind: kind, title: title)
    }

    init(
        id: String,
        kind: String? = nil,
        title: String? = nil,
        unit: String? = nil,
        min: Double? = nil,
        max: Double? = nil,
        evidenceClass: String? = nil,
        valuesBase64: String? = nil,
        featureValues: [String: [Float]]? = nil,
        inlineValues: [Float]? = nil,
        legendStops: [OverlayLegendStop]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.unit = unit
        self.min = min
        self.max = max
        self.evidenceClass = evidenceClass
        self.valuesBase64 = valuesBase64
        self.featureValues = featureValues
        self.inlineValues = inlineValues
        self.legendStops = legendStops
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case title
        case unit
        case min
        case max
        case lo
        case hi
        case evidenceClass
        case evidence_class
        case valuesBase64
        case values_b64
        case values_base64
        case featureValues
        case feature_values
        case per_feature_values
        case values
        case legendStops
        case legend_stops
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decodeIfPresent(String.self, forKey: .id)
        let decodedKind = try c.decodeIfPresent(String.self, forKey: .kind)
        let decodedTitle = try c.decodeIfPresent(String.self, forKey: .title)

        self.id = decodedID ?? decodedKind ?? decodedTitle ?? "overlay"
        self.kind = decodedKind
        self.title = decodedTitle
        self.unit = try c.decodeIfPresent(String.self, forKey: .unit)
        self.min = try c.decodeIfPresent(Double.self, forKey: .min)
            ?? c.decodeIfPresent(Double.self, forKey: .lo)
        self.max = try c.decodeIfPresent(Double.self, forKey: .max)
            ?? c.decodeIfPresent(Double.self, forKey: .hi)
        self.evidenceClass = try c.decodeIfPresent(String.self, forKey: .evidenceClass)
            ?? c.decodeIfPresent(String.self, forKey: .evidence_class)
        self.valuesBase64 = try c.decodeIfPresent(String.self, forKey: .valuesBase64)
            ?? c.decodeIfPresent(String.self, forKey: .values_b64)
            ?? c.decodeIfPresent(String.self, forKey: .values_base64)
        self.legendStops = try c.decodeIfPresent([OverlayLegendStop].self, forKey: .legendStops)
            ?? c.decodeIfPresent([OverlayLegendStop].self, forKey: .legend_stops)

        if let map = try? c.decodeIfPresent([String: [Float]].self, forKey: .featureValues) {
            self.featureValues = map
            self.inlineValues = nil
        } else if let map = try? c.decodeIfPresent([String: [Float]].self, forKey: .feature_values) {
            self.featureValues = map
            self.inlineValues = nil
        } else if let map = try? c.decodeIfPresent([String: [Float]].self, forKey: .per_feature_values) {
            self.featureValues = map
            self.inlineValues = nil
        } else if let map = try? c.decodeIfPresent([String: [Float]].self, forKey: .values) {
            self.featureValues = map
            self.inlineValues = nil
        } else if let scalarMap = try? c.decodeIfPresent([String: Float].self, forKey: .values) {
            self.featureValues = scalarMap.mapValues { [$0] }
            self.inlineValues = nil
        } else if let flat = try? c.decodeIfPresent([Float].self, forKey: .values) {
            self.featureValues = nil
            self.inlineValues = flat
        } else {
            self.featureValues = nil
            self.inlineValues = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(unit, forKey: .unit)
        try c.encodeIfPresent(min, forKey: .min)
        try c.encodeIfPresent(max, forKey: .max)
        try c.encodeIfPresent(evidenceClass, forKey: .evidenceClass)
        try c.encodeIfPresent(valuesBase64, forKey: .valuesBase64)
        try c.encodeIfPresent(featureValues, forKey: .featureValues)
        try c.encodeIfPresent(inlineValues, forKey: .values)
        try c.encodeIfPresent(legendStops, forKey: .legendStops)
    }

    /// Decodes the flat per-vertex scalar buffer (little-endian Float32) if present.
    func decodeScalars() throws -> [Float] {
        if let valuesBase64, !valuesBase64.isEmpty {
            return try Self.decodeFloat32LittleEndian(base64: valuesBase64)
        }
        return inlineValues ?? []
    }

    /// Decodes a base64-encoded little-endian IEEE 754 `Float32` array with byte-alignment validation.
    static func decodeFloat32LittleEndian(base64: String) throws -> [Float] {
        guard let data = Data(base64Encoded: base64) else {
            throw OverlayDecodeError.invalidBase64
        }
        let stride = MemoryLayout<UInt32>.size
        guard data.count % stride == 0 else {
            throw OverlayDecodeError.unalignedByteCount(data.count)
        }
        let count = data.count / stride
        var values: [Float] = []
        values.reserveCapacity(count)
        let base = data.startIndex
        for i in 0..<count {
            let offset = base + i * stride
            let b0 = UInt32(data[offset])
            let b1 = UInt32(data[offset + 1]) << 8
            let b2 = UInt32(data[offset + 2]) << 16
            let b3 = UInt32(data[offset + 3]) << 24
            values.append(Float(bitPattern: b0 | b1 | b2 | b3))
        }
        return values
    }
}
