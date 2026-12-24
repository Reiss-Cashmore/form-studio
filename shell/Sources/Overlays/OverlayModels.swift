import Foundation
import SwiftUI
import simd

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

/// Legend stop entry from an overlay payload or summary.
struct OverlayLegendStop: Codable, Equatable, Sendable {
    let value: Double?
    let position: Double?
    let label: String?
    let color: String?
    let rgb: [Double]?

    init(
        value: Double? = nil,
        position: Double? = nil,
        label: String? = nil,
        color: String? = nil,
        rgb: [Double]? = nil
    ) {
        self.value = value
        self.position = position
        self.label = label
        self.color = color
        self.rgb = rgb
    }

    private enum CodingKeys: String, CodingKey {
        case value
        case position
        case at
        case label
        case color
        case rgb
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.value = try c.decodeIfPresent(Double.self, forKey: .value)
        self.position = try c.decodeIfPresent(Double.self, forKey: .position)
            ?? c.decodeIfPresent(Double.self, forKey: .at)
        self.label = try c.decodeIfPresent(String.self, forKey: .label)
        self.color = try c.decodeIfPresent(String.self, forKey: .color)
        self.rgb = try c.decodeIfPresent([Double].self, forKey: .rgb)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(value, forKey: .value)
        try c.encodeIfPresent(position, forKey: .position)
        try c.encodeIfPresent(label, forKey: .label)
        try c.encodeIfPresent(color, forKey: .color)
        try c.encodeIfPresent(rgb, forKey: .rgb)
    }

    /// Resolves this stop's color to normalized RGBA floats (`0...1`), if specified.
    var rgbaVector: SIMD4<Float>? {
        if let hex = color, let parsed = Self.parseHexColor(hex) {
            return parsed
        }
        if let rgb, rgb.count >= 3 {
            let maxVal = rgb.prefix(3).max() ?? 1.0
            let scale: Double = maxVal > 1.0 ? 255.0 : 1.0
            let r = Float(min(1.0, max(0.0, rgb[0] / scale)))
            let g = Float(min(1.0, max(0.0, rgb[1] / scale)))
            let b = Float(min(1.0, max(0.0, rgb[2] / scale)))
            let a = rgb.count >= 4 ? Float(min(1.0, max(0.0, rgb[3] / scale))) : 1.0
            return SIMD4<Float>(r, g, b, a)
        }
        return nil
    }

    /// Resolves this stop's color to a SwiftUI `Color`, if specified.
    var swiftUIColor: Color? {
        guard let v = rgbaVector else { return nil }
        return Color(red: Double(v.x), green: Double(v.y), blue: Double(v.z), opacity: Double(v.w))
    }

    private static func parseHexColor(_ raw: String) -> SIMD4<Float>? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard hex.count == 6 || hex.count == 8, let value = UInt64(hex, radix: 16) else {
            return nil
        }
        if hex.count == 6 {
            let r = Float((value >> 16) & 0xFF) / 255.0
            let g = Float((value >> 8) & 0xFF) / 255.0
            let b = Float(value & 0xFF) / 255.0
            return SIMD4<Float>(r, g, b, 1.0)
        } else {
            let r = Float((value >> 24) & 0xFF) / 255.0
            let g = Float((value >> 16) & 0xFF) / 255.0
            let b = Float((value >> 8) & 0xFF) / 255.0
            let a = Float(value & 0xFF) / 255.0
            return SIMD4<Float>(r, g, b, a)
        }
    }
}

/// Legend metadata returned by `overlays_api.py` on both summaries and payloads.
struct OverlayLegend: Codable, Equatable, Sendable {
    let title: String?
    let unit: String?
    let evidence: String?
    let stops: [OverlayLegendStop]?
    let what: String?
    let not: String?

    init(
        title: String? = nil,
        unit: String? = nil,
        evidence: String? = nil,
        stops: [OverlayLegendStop]? = nil,
        what: String? = nil,
        not: String? = nil
    ) {
        self.title = title
        self.unit = unit
        self.evidence = evidence
        self.stops = stops
        self.what = what
        self.not = not
    }
}

/// Summary row returned by `GET /api/projects/<id>/overlays`.
struct OverlaySummary: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: String?
    let title: String?
    let unit: String?
    let min: Double?
    let max: Double?
    let range: [Double]?
    let evidenceClass: String?
    let evidence: String?
    let legend: OverlayLegend?
    let stops: [OverlayLegendStop]?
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

    var effectiveLegendStops: [OverlayLegendStop] {
        if let s = legend?.stops, !s.isEmpty { return s }
        if let s = stops, !s.isEmpty { return s }
        return legendStops ?? []
    }

    init(
        id: String,
        kind: String? = nil,
        title: String? = nil,
        unit: String? = nil,
        min: Double? = nil,
        max: Double? = nil,
        range: [Double]? = nil,
        evidenceClass: String? = nil,
        evidence: String? = nil,
        legend: OverlayLegend? = nil,
        stops: [OverlayLegendStop]? = nil,
        legendStops: [OverlayLegendStop]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.unit = unit
        self.min = min
        self.max = max
        self.range = range
        self.evidenceClass = evidenceClass
        self.evidence = evidence
        self.legend = legend
        self.stops = stops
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
        case range
        case evidenceClass
        case evidence_class
        case evidence
        case legend
        case stops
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
        let decodedRange = try c.decodeIfPresent([Double].self, forKey: .range)
        self.range = decodedRange
        self.min = try c.decodeIfPresent(Double.self, forKey: .min)
            ?? c.decodeIfPresent(Double.self, forKey: .lo)
            ?? (decodedRange?.count == 2 ? decodedRange?.first : nil)
        self.max = try c.decodeIfPresent(Double.self, forKey: .max)
            ?? c.decodeIfPresent(Double.self, forKey: .hi)
            ?? (decodedRange?.count == 2 ? decodedRange?.last : nil)
        self.evidenceClass = try c.decodeIfPresent(String.self, forKey: .evidenceClass)
            ?? c.decodeIfPresent(String.self, forKey: .evidence_class)
        self.evidence = try c.decodeIfPresent(String.self, forKey: .evidence)
        let decodedLegend = try c.decodeIfPresent(OverlayLegend.self, forKey: .legend)
        let decodedStops = try c.decodeIfPresent([OverlayLegendStop].self, forKey: .stops)
        self.legend = decodedLegend
        self.stops = decodedStops
        self.legendStops = try c.decodeIfPresent([OverlayLegendStop].self, forKey: .legendStops)
            ?? c.decodeIfPresent([OverlayLegendStop].self, forKey: .legend_stops)
            ?? decodedLegend?.stops
            ?? decodedStops
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(unit, forKey: .unit)
        try c.encodeIfPresent(min, forKey: .min)
        try c.encodeIfPresent(max, forKey: .max)
        try c.encodeIfPresent(range, forKey: .range)
        try c.encodeIfPresent(evidenceClass, forKey: .evidenceClass)
        try c.encodeIfPresent(evidence, forKey: .evidence)
        try c.encodeIfPresent(legend, forKey: .legend)
        try c.encodeIfPresent(stops, forKey: .stops)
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

/// Errors produced when decoding base64 little-endian binary overlay buffers.
enum OverlayDecodeError: Error, LocalizedError, Equatable, Sendable {
    case invalidBase64
    case unalignedByteCount(Int)

    var errorDescription: String? {
        switch self {
        case .invalidBase64:
            return "Overlay binary buffer is not valid base64."
        case .unalignedByteCount(let count):
            return "Overlay binary buffer byte count (\(count)) has unexpected alignment."
        }
    }
}

/// Full scalar field and standalone mesh payload returned by `GET /api/projects/<id>/overlays/<overlay_id>`.
struct OverlayFieldPayload: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: String?
    let title: String?
    let unit: String?
    let min: Double?
    let max: Double?
    let range: [Double]?
    let evidenceClass: String?
    let evidence: String?
    let valuesBase64: String?
    let positionsBase64: String?
    let indicesBase64: String?
    let colorsBase64: String?
    let vertexCount: Int?
    let triangleCount: Int?
    let order: String?
    let featureValues: [String: [Float]]?
    let inlineValues: [Float]?
    let legend: OverlayLegend?
    let stops: [OverlayLegendStop]?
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

    var effectiveLegendStops: [OverlayLegendStop] {
        if let s = legend?.stops, !s.isEmpty { return s }
        if let s = stops, !s.isEmpty { return s }
        return legendStops ?? []
    }

    init(
        id: String,
        kind: String? = nil,
        title: String? = nil,
        unit: String? = nil,
        min: Double? = nil,
        max: Double? = nil,
        range: [Double]? = nil,
        evidenceClass: String? = nil,
        evidence: String? = nil,
        valuesBase64: String? = nil,
        positionsBase64: String? = nil,
        indicesBase64: String? = nil,
        colorsBase64: String? = nil,
        vertexCount: Int? = nil,
        triangleCount: Int? = nil,
        order: String? = nil,
        featureValues: [String: [Float]]? = nil,
        inlineValues: [Float]? = nil,
        legend: OverlayLegend? = nil,
        stops: [OverlayLegendStop]? = nil,
        legendStops: [OverlayLegendStop]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.unit = unit
        self.min = min
        self.max = max
        self.range = range
        self.evidenceClass = evidenceClass
        self.evidence = evidence
        self.valuesBase64 = valuesBase64
        self.positionsBase64 = positionsBase64
        self.indicesBase64 = indicesBase64
        self.colorsBase64 = colorsBase64
        self.vertexCount = vertexCount
        self.triangleCount = triangleCount
        self.order = order
        self.featureValues = featureValues
        self.inlineValues = inlineValues
        self.legend = legend
        self.stops = stops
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
        case range
        case evidenceClass
        case evidence_class
        case evidence
        case valuesBase64
        case values_b64
        case values_base64
        case featureValues
        case feature_values
        case per_feature_values
        case values
        case positions
        case indices
        case colors
        case vertexCount = "vertex_count"
        case triangleCount = "triangle_count"
        case order
        case legend
        case stops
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
        let decodedRange = try c.decodeIfPresent([Double].self, forKey: .range)
        self.range = decodedRange
        self.min = try c.decodeIfPresent(Double.self, forKey: .min)
            ?? c.decodeIfPresent(Double.self, forKey: .lo)
            ?? (decodedRange?.count == 2 ? decodedRange?.first : nil)
        self.max = try c.decodeIfPresent(Double.self, forKey: .max)
            ?? c.decodeIfPresent(Double.self, forKey: .hi)
            ?? (decodedRange?.count == 2 ? decodedRange?.last : nil)
        self.evidenceClass = try c.decodeIfPresent(String.self, forKey: .evidenceClass)
            ?? c.decodeIfPresent(String.self, forKey: .evidence_class)
        self.evidence = try c.decodeIfPresent(String.self, forKey: .evidence)

        // Backend `overlays_api.py` always emits `"values"` as a base64 Float32 LE string.
        let decodedValuesString = (try? c.decodeIfPresent(String.self, forKey: .values))
            ?? (try? c.decodeIfPresent(String.self, forKey: .valuesBase64))
            ?? (try? c.decodeIfPresent(String.self, forKey: .values_b64))
            ?? (try? c.decodeIfPresent(String.self, forKey: .values_base64))
        self.valuesBase64 = decodedValuesString

        self.positionsBase64 = try c.decodeIfPresent(String.self, forKey: .positions)
        self.indicesBase64 = try c.decodeIfPresent(String.self, forKey: .indices)
        self.colorsBase64 = try c.decodeIfPresent(String.self, forKey: .colors)
        self.vertexCount = try c.decodeIfPresent(Int.self, forKey: .vertexCount)
        self.triangleCount = try c.decodeIfPresent(Int.self, forKey: .triangleCount)
        self.order = try c.decodeIfPresent(String.self, forKey: .order)

        let decodedLegend = try c.decodeIfPresent(OverlayLegend.self, forKey: .legend)
        let decodedStops = try c.decodeIfPresent([OverlayLegendStop].self, forKey: .stops)
        self.legend = decodedLegend
        self.stops = decodedStops
        self.legendStops = try c.decodeIfPresent([OverlayLegendStop].self, forKey: .legendStops)
            ?? c.decodeIfPresent([OverlayLegendStop].self, forKey: .legend_stops)
            ?? decodedLegend?.stops
            ?? decodedStops

        if let map = try? c.decodeIfPresent([String: [Float]].self, forKey: .featureValues) {
            self.featureValues = map
            self.inlineValues = nil
        } else if let map = try? c.decodeIfPresent([String: [Float]].self, forKey: .feature_values) {
            self.featureValues = map
            self.inlineValues = nil
        } else if let map = try? c.decodeIfPresent([String: [Float]].self, forKey: .per_feature_values) {
            self.featureValues = map
            self.inlineValues = nil
        } else if decodedValuesString == nil,
                  let map = try? c.decodeIfPresent([String: [Float]].self, forKey: .values) {
            self.featureValues = map
            self.inlineValues = nil
        } else if decodedValuesString == nil,
                  let scalarMap = try? c.decodeIfPresent([String: Float].self, forKey: .values) {
            self.featureValues = scalarMap.mapValues { [$0] }
            self.inlineValues = nil
        } else if decodedValuesString == nil,
                  let flat = try? c.decodeIfPresent([Float].self, forKey: .values) {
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
        try c.encodeIfPresent(range, forKey: .range)
        try c.encodeIfPresent(evidenceClass, forKey: .evidenceClass)
        try c.encodeIfPresent(evidence, forKey: .evidence)
        try c.encodeIfPresent(valuesBase64, forKey: .values)
        try c.encodeIfPresent(positionsBase64, forKey: .positions)
        try c.encodeIfPresent(indicesBase64, forKey: .indices)
        try c.encodeIfPresent(colorsBase64, forKey: .colors)
        try c.encodeIfPresent(vertexCount, forKey: .vertexCount)
        try c.encodeIfPresent(triangleCount, forKey: .triangleCount)
        try c.encodeIfPresent(order, forKey: .order)
        try c.encodeIfPresent(featureValues, forKey: .featureValues)
        if valuesBase64 == nil {
            try c.encodeIfPresent(inlineValues, forKey: .values)
        }
        try c.encodeIfPresent(legend, forKey: .legend)
        try c.encodeIfPresent(stops, forKey: .stops)
        try c.encodeIfPresent(legendStops, forKey: .legendStops)
    }

    /// Decodes the flat per-vertex scalar buffer (little-endian Float32) if present.
    func decodeScalars() throws -> [Float] {
        if let valuesBase64, !valuesBase64.isEmpty {
            return try Self.decodeFloat32LittleEndian(base64: valuesBase64)
        }
        return inlineValues ?? []
    }

    /// Decodes `positions` (base64 little-endian Float32 xyz) into `[SIMD3<Float>]`.
    func decodePositions() throws -> [SIMD3<Float>] {
        guard let positionsBase64, !positionsBase64.isEmpty else { return [] }
        let floats = try Self.decodeFloat32LittleEndian(base64: positionsBase64)
        guard floats.count % 3 == 0 else {
            throw OverlayDecodeError.unalignedByteCount(floats.count * MemoryLayout<Float>.size)
        }
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(floats.count / 3)
        for i in stride(from: 0, to: floats.count, by: 3) {
            out.append(SIMD3<Float>(floats[i], floats[i + 1], floats[i + 2]))
        }
        return out
    }

    /// Decodes `indices` (base64 little-endian UInt32 triangle indices) into `[UInt32]`.
    func decodeIndices() throws -> [UInt32] {
        guard let indicesBase64, !indicesBase64.isEmpty else { return [] }
        let decoded = try Self.decodeUInt32LittleEndian(base64: indicesBase64)
        guard decoded.count % 3 == 0 else {
            throw OverlayDecodeError.unalignedByteCount(decoded.count * MemoryLayout<UInt32>.size)
        }
        return decoded
    }

    /// Decodes `colors` (base64 UInt8 RGBA) into normalized `[SIMD4<Float>]`, if present.
    func decodeColorBuffer() throws -> [SIMD4<Float>]? {
        guard let colorsBase64, !colorsBase64.isEmpty else { return nil }
        let bytes = try Self.decodeUInt8(base64: colorsBase64)
        guard bytes.count % 4 == 0 else {
            throw OverlayDecodeError.unalignedByteCount(bytes.count)
        }
        var out: [SIMD4<Float>] = []
        out.reserveCapacity(bytes.count / 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            out.append(SIMD4<Float>(
                Float(bytes[i]) / 255.0,
                Float(bytes[i + 1]) / 255.0,
                Float(bytes[i + 2]) / 255.0,
                Float(bytes[i + 3]) / 255.0
            ))
        }
        return out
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

    /// Decodes a base64-encoded little-endian `UInt32` array with byte-alignment validation.
    static func decodeUInt32LittleEndian(base64: String) throws -> [UInt32] {
        guard let data = Data(base64Encoded: base64) else {
            throw OverlayDecodeError.invalidBase64
        }
        let stride = MemoryLayout<UInt32>.size
        guard data.count % stride == 0 else {
            throw OverlayDecodeError.unalignedByteCount(data.count)
        }
        let count = data.count / stride
        var values: [UInt32] = []
        values.reserveCapacity(count)
        let base = data.startIndex
        for i in 0..<count {
            let offset = base + i * stride
            let b0 = UInt32(data[offset])
            let b1 = UInt32(data[offset + 1]) << 8
            let b2 = UInt32(data[offset + 2]) << 16
            let b3 = UInt32(data[offset + 3]) << 24
            values.append(b0 | b1 | b2 | b3)
        }
        return values
    }

    /// Decodes a base64-encoded `UInt8` byte array.
    static func decodeUInt8(base64: String) throws -> [UInt8] {
        guard let data = Data(base64Encoded: base64) else {
            throw OverlayDecodeError.invalidBase64
        }
        return [UInt8](data)
    }
}
