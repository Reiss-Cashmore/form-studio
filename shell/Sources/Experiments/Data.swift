import Foundation
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Shared Helpers

private struct DecodedGeometrySummary {
    let featureMeshCount: Int
    let vertexCount: Int
    let indexCount: Int
    let triangleCount: Int
    let indicesInRange: Bool
    let edgesFloatCount: Int
    let meshSamples: [JSONValue]
}

private struct ViewMeshPayload: Decodable {
    let feature: String?
    let part: String?
    let positions: String
    let indices: String
}

private struct ViewPayload: Decodable {
    let mesh: [ViewMeshPayload]
    let edges: String?
}

private struct OutputsListingPayload: Decodable {
    struct OutputFile: Decodable {
        let file: String
        let kind: String?
        let bytes: Int64?
        let url: String?
    }
    let files: [OutputFile]
}

private struct RunJobResponse: Decodable {
    let job: String
}

private struct JobStatusResponse: Decodable {
    let id: String?
    let state: String
}

private enum DataProbeError: LocalizedError {
    case invalidBase64(String)
    case invalidByteLength(String)
    case unexpectedStatus(Int, String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidBase64(let detail):
            return "Invalid base64: \(detail)"
        case .invalidByteLength(let detail):
            return "Invalid byte length: \(detail)"
        case .unexpectedStatus(let code, let detail):
            return "HTTP \(code): \(detail)"
        case .invalidResponse(let detail):
            return detail
        }
    }
}

private extension JSONValue {
    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }
}

private func elapsedMilliseconds(since start: CFAbsoluteTime) -> Double {
    max(0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
}

private func decodeFloat32Array(base64: String, label: String) throws -> [Float] {
    guard let data = Data(base64Encoded: base64) else {
        throw DataProbeError.invalidBase64(label)
    }
    let stride = MemoryLayout<Float>.size
    guard data.count % stride == 0 else {
        throw DataProbeError.invalidByteLength("\(label) bytes (\(data.count)) not divisible by \(stride)")
    }
    let count = data.count / stride
    var values = [Float](repeating: 0, count: count)
    if !data.isEmpty {
        values.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                if let d = dst.baseAddress, let s = src.baseAddress {
                    memcpy(d, s, data.count)
                }
            }
        }
    }
    return values
}

private func decodeUInt32Array(base64: String, label: String) throws -> [UInt32] {
    guard let data = Data(base64Encoded: base64) else {
        throw DataProbeError.invalidBase64(label)
    }
    let stride = MemoryLayout<UInt32>.size
    guard data.count % stride == 0 else {
        throw DataProbeError.invalidByteLength("\(label) bytes (\(data.count)) not divisible by \(stride)")
    }
    let count = data.count / stride
    var values = [UInt32](repeating: 0, count: count)
    if !data.isEmpty {
        values.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                if let d = dst.baseAddress, let s = src.baseAddress {
                    memcpy(d, s, data.count)
                }
            }
        }
    }
    return values
}

private func decodeViewGeometry(_ payload: ViewPayload) throws -> DecodedGeometrySummary {
    var totalVertices = 0
    var totalIndices = 0
    var totalTriangles = 0
    var allIndicesInRange = true
    var meshSamples: [JSONValue] = []

    for (idx, mesh) in payload.mesh.enumerated() {
        let featureName = mesh.feature ?? "mesh_\(idx)"
        let positions = try decodeFloat32Array(base64: mesh.positions, label: "\(featureName).positions")
        let indices = try decodeUInt32Array(base64: mesh.indices, label: "\(featureName).indices")

        guard positions.count % 3 == 0 else {
            throw DataProbeError.invalidByteLength("\(featureName).positions float count (\(positions.count)) not divisible by 3")
        }
        guard indices.count % 3 == 0 else {
            throw DataProbeError.invalidByteLength("\(featureName).indices count (\(indices.count)) not divisible by 3")
        }

        let vertexCount = positions.count / 3
        let triangleCount = indices.count / 3
        let inRange = indices.allSatisfy { Int($0) < vertexCount }
        if !inRange {
            allIndicesInRange = false
        }

        totalVertices += vertexCount
        totalIndices += indices.count
        totalTriangles += triangleCount

        if meshSamples.count < 8 {
            meshSamples.append(.object([
                "feature": .string(featureName),
                "vertices": .number(Double(vertexCount)),
                "triangles": .number(Double(triangleCount)),
                "indices_in_range": .bool(inRange),
            ]))
        }
    }

    var edgesFloatCount = 0
    if let edgesB64 = payload.edges, !edgesB64.isEmpty {
        let edges = try decodeFloat32Array(base64: edgesB64, label: "edges")
        edgesFloatCount = edges.count
    }

    return DecodedGeometrySummary(
        featureMeshCount: payload.mesh.count,
        vertexCount: totalVertices,
        indexCount: totalIndices,
        triangleCount: totalTriangles,
        indicesInRange: allIndicesInRange,
        edgesFloatCount: edgesFloatCount,
        meshSamples: meshSamples
    )
}

private func decodeViewData(_ data: Data) throws -> (
    jsonDecoderMs: Double,
    jsonSerializationMs: Double,
    geometryDecodeMs: Double,
    summary: DecodedGeometrySummary
) {
    let t0 = CFAbsoluteTimeGetCurrent()
    let payload = try JSONDecoder().decode(ViewPayload.self, from: data)
    let decoderMs = elapsedMilliseconds(since: t0)

    let t1 = CFAbsoluteTimeGetCurrent()
    _ = try JSONSerialization.jsonObject(with: data, options: [])
    let serializationMs = elapsedMilliseconds(since: t1)

    let t2 = CFAbsoluteTimeGetCurrent()
    let summary = try decodeViewGeometry(payload)
    let geometryMs = elapsedMilliseconds(since: t2)

    return (decoderMs, serializationMs, geometryMs, summary)
}

private func firstProjectID(from engine: Engine) async throws -> String? {
    let projects = try await engine.listProjects()
    for item in projects {
        if let id = item.objectValue?["id"]?.stringValue, !id.isEmpty {
            return id
        }
    }
    return nil
}

private func truncatedBodySnippet(_ data: Data, maxChars: Int = 200) -> String {
    let text = String(data: data, encoding: .utf8) ?? "<binary \(data.count) bytes>"
    if text.count <= maxChars {
        return text
    }
    return String(text.prefix(maxChars)) + "..."
}

private func findRecordedViewSampleURL() -> URL? {
    let names = ["view-sample", "sample-view", "sample_view", "view"]
    let subdirs: [String?] = [nil, "Fixtures", "Samples"]
    let fm = FileManager.default

    if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
        for sub in subdirs {
            let base = sub.map { docs.appendingPathComponent($0, isDirectory: true) } ?? docs
            for name in names {
                let candidate = base.appendingPathComponent("\(name).json", isDirectory: false)
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
    }

    var bundles: [Bundle] = [Bundle.main]
    for b in Bundle.allBundles where !bundles.contains(b) {
        bundles.append(b)
    }
    for bundle in bundles {
        for sub in subdirs {
            for name in names {
                if let url = bundle.url(forResource: name, withExtension: "json", subdirectory: sub) {
                    return url
                }
            }
        }
    }
    return nil
}

// MARK: - 1. geometry

struct GeometryDecodeExperiment: Experiment {
    let id = "geometry"
    let question = "Does the engine's view payload decode?"
    let needs: Set<ExperimentNeed> = [.nothing, .cloud]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        defer { span.end() }
        let start = CFAbsoluteTimeGetCurrent()
        guard let sampleURL = findRecordedViewSampleURL() else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: Int(elapsedMilliseconds(since: start)),
                metrics: [:],
                samples: [],
                notes: "no sample"
            )
        }

        do {
            let data = try Data(contentsOf: sampleURL)
            let decoded = try decodeViewData(data)
            let totalMs = Int(elapsedMilliseconds(since: start))
            let s = decoded.summary

            return ExperimentResult(
                id: id,
                question: question,
                status: s.indicesInRange ? .pass : .fail,
                durationMs: totalMs,
                metrics: [
                    "bytes": .number(Double(data.count)),
                    "json_decoder_ms": .number(decoded.jsonDecoderMs),
                    "json_serialization_ms": .number(decoded.jsonSerializationMs),
                    "geometry_decode_ms": .number(decoded.geometryDecodeMs),
                    "feature_mesh_count": .number(Double(s.featureMeshCount)),
                    "vertex_count": .number(Double(s.vertexCount)),
                    "index_count": .number(Double(s.indexCount)),
                    "triangle_count": .number(Double(s.triangleCount)),
                    "indices_in_range": .bool(s.indicesInRange),
                    "edges_float_count": .number(Double(s.edgesFloatCount)),
                ],
                samples: s.meshSamples,
                notes: s.indicesInRange ? "sample: \(sampleURL.lastPathComponent)" : "index out of range in \(sampleURL.lastPathComponent)"
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: Int(elapsedMilliseconds(since: start)),
                metrics: [:],
                samples: [.string(sampleURL.lastPathComponent)],
                notes: error.localizedDescription
            )
        }
    }
}

// MARK: - 2. studio-decode

struct StudioDecodeExperiment: Experiment {
    let id = "studio-decode"
    let question = "How heavy is the studio state?"
    let needs: Set<ExperimentNeed> = [.engine]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        defer { span.end() }
        let start = CFAbsoluteTimeGetCurrent()
        guard let engine else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        do {
            let res = try await engine.rawRequest("/api/studio")
            guard res.response.statusCode == 200 else {
                throw DataProbeError.unexpectedStatus(res.response.statusCode, truncatedBodySnippet(res.data))
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            let decodedObject = try JSONDecoder().decode([String: JSONValue].self, from: res.data)
            let decoderMs = elapsedMilliseconds(since: t0)

            let t1 = CFAbsoluteTimeGetCurrent()
            let rawObject = try JSONSerialization.jsonObject(with: res.data, options: [])
            let serializationMs = elapsedMilliseconds(since: t1)

            var shapeParts: [String] = []
            var shapeMap: [String: JSONValue] = [:]
            if let dict = rawObject as? [String: Any] {
                for key in dict.keys.sorted() {
                    let desc: String
                    if let arr = dict[key] as? [Any] {
                        desc = "array(\(arr.count))"
                    } else if let obj = dict[key] as? [String: Any] {
                        desc = "object(\(obj.count))"
                    } else if dict[key] is NSNull {
                        desc = "null"
                    } else if dict[key] is String {
                        desc = "string"
                    } else if dict[key] is NSNumber {
                        desc = "number/bool"
                    } else {
                        desc = "other"
                    }
                    shapeParts.append("\(key): \(desc)")
                    shapeMap[key] = .string(desc)
                }
            }

            return ExperimentResult(
                id: id,
                question: question,
                status: .pass,
                durationMs: Int(elapsedMilliseconds(since: start)),
                metrics: [
                    "bytes": .number(Double(res.data.count)),
                    "json_decoder_ms": .number(decoderMs),
                    "json_serialization_ms": .number(serializationMs),
                    "top_level_keys": .number(Double(decodedObject.count)),
                ],
                samples: [.object(shapeMap)],
                notes: shapeParts.joined(separator: ", ")
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: Int(elapsedMilliseconds(since: start)),
                notes: error.localizedDescription
            )
        }
    }
}

// MARK: - 3. view-decode

struct ViewDecodeExperiment: Experiment {
    let id = "view-decode"
    let question = "How heavy is a design's view?"
    let needs: Set<ExperimentNeed> = [.engine, .design]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        defer { span.end() }
        let start = CFAbsoluteTimeGetCurrent()
        guard let engine else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        do {
            guard let pid = try await firstProjectID(from: engine) else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: Int(elapsedMilliseconds(since: start)),
                    notes: "no design"
                )
            }

            let res = try await engine.rawRequest("/api/projects/\(pid)/view")
            guard res.response.statusCode == 200 else {
                throw DataProbeError.unexpectedStatus(res.response.statusCode, truncatedBodySnippet(res.data))
            }

            let decoded = try decodeViewData(res.data)
            let s = decoded.summary

            var samples: [JSONValue] = [.object(["project_id": .string(pid)])]
            samples.append(contentsOf: s.meshSamples)

            return ExperimentResult(
                id: id,
                question: question,
                status: s.indicesInRange ? .pass : .fail,
                durationMs: Int(elapsedMilliseconds(since: start)),
                metrics: [
                    "bytes": .number(Double(res.data.count)),
                    "json_decoder_ms": .number(decoded.jsonDecoderMs),
                    "json_serialization_ms": .number(decoded.jsonSerializationMs),
                    "geometry_decode_ms": .number(decoded.geometryDecodeMs),
                    "feature_mesh_count": .number(Double(s.featureMeshCount)),
                    "vertex_count": .number(Double(s.vertexCount)),
                    "index_count": .number(Double(s.indexCount)),
                    "triangle_count": .number(Double(s.triangleCount)),
                    "indices_in_range": .bool(s.indicesInRange),
                ],
                samples: samples,
                notes: s.indicesInRange ? "project: \(pid)" : "index out of range for project \(pid)"
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: Int(elapsedMilliseconds(since: start)),
                notes: error.localizedDescription
            )
        }
    }
}

// MARK: - 4. download

struct DownloadExperiment: Experiment {
    let id = "download"
    let question = "How fast is the LAN?"
    let needs: Set<ExperimentNeed> = [.engine, .design]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        defer { span.end() }
        let start = CFAbsoluteTimeGetCurrent()
        guard let engine else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        do {
            guard let pid = try await firstProjectID(from: engine) else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: Int(elapsedMilliseconds(since: start)),
                    notes: "no design"
                )
            }

            let outputs: OutputsListingPayload = try await engine.request("/api/projects/\(pid)/outputs")
            let stepFile = outputs.files.first {
                let lower = $0.file.lowercased()
                return lower.hasSuffix(".step") || lower.hasSuffix(".stp")
            }
            let stlFile = outputs.files.first {
                $0.file.lowercased().hasSuffix(".stl")
            }

            guard stepFile != nil || stlFile != nil else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: Int(elapsedMilliseconds(since: start)),
                    samples: [.object(["project_id": .string(pid), "outputs_count": .number(Double(outputs.files.count))])],
                    notes: "no STEP or STL output for \(pid)"
                )
            }

            var metrics: [String: JSONValue] = [:]
            var samples: [JSONValue] = []
            var failures: [String] = []
            var downloadedCount = 0

            let targets: [(label: String, entry: OutputsListingPayload.OutputFile?)] = [
                ("step", stepFile),
                ("stl", stlFile),
            ]

            for (label, entry) in targets {
                guard let entry else { continue }
                let path = entry.url ?? "/api/projects/\(pid)/file/outputs/\(entry.file)"
                let dl = try await engine.download(path)
                let ok = dl.response.statusCode == 200 && dl.bytes > 0
                if ok {
                    downloadedCount += 1
                } else {
                    failures.append("\(label): status \(dl.response.statusCode), bytes \(dl.bytes)")
                }

                let seconds = Double(dl.durationMs) / 1000.0
                metrics["\(label)_bytes"] = .number(Double(dl.bytes))
                metrics["\(label)_seconds"] = .number(seconds)
                var sampleObj: [String: JSONValue] = [
                    "kind": .string(label),
                    "file": .string(entry.file),
                    "status": .number(Double(dl.response.statusCode)),
                    "bytes": .number(Double(dl.bytes)),
                    "duration_ms": .number(Double(dl.durationMs)),
                ]
                if dl.durationMs > 0 {
                    let mbPerSec = (Double(dl.bytes) / (1024.0 * 1024.0)) / seconds
                    metrics["\(label)_mb_per_s"] = .number(mbPerSec)
                    sampleObj["mb_per_s"] = .number(mbPerSec)
                }
                samples.append(.object(sampleObj))
            }

            metrics["files_downloaded"] = .number(Double(downloadedCount))
            var noteParts: [String] = ["project: \(pid)"]
            if stepFile == nil { noteParts.append("STEP missing") }
            if stlFile == nil { noteParts.append("STL missing") }
            if !failures.isEmpty { noteParts.append(contentsOf: failures) }

            return ExperimentResult(
                id: id,
                question: question,
                status: failures.isEmpty ? .pass : .fail,
                durationMs: Int(elapsedMilliseconds(since: start)),
                metrics: metrics,
                samples: samples,
                notes: noteParts.joined(separator: "; ")
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: Int(elapsedMilliseconds(since: start)),
                notes: error.localizedDescription
            )
        }
    }
}

// MARK: - 5. approve-guard

struct ApproveGuardExperiment: Experiment {
    let id = "approve-guard"
    let question = "Does the engine answer an authenticated approve?"
    let needs: Set<ExperimentNeed> = [.engine]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        defer { span.end() }
        let start = CFAbsoluteTimeGetCurrent()
        guard let engine else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        let fakeID = "nonexistent-probe-\(UUID().uuidString.lowercased())"
        let path = "/api/projects/\(fakeID)/approve"
        let body = Data("{}".utf8)

        do {
            let authRes = try await engine.rawRequest(
                path,
                method: "POST",
                body: body,
                headers: ["Content-Type": "application/json"]
            )
            let authStatus = authRes.response.statusCode

            guard var components = URLComponents(url: engine.baseURL, resolvingAgainstBaseURL: false) else {
                throw DataProbeError.invalidResponse("Could not build URLComponents from engine baseURL")
            }
            components.path = path
            components.query = nil
            components.fragment = nil
            guard let targetURL = components.url else {
                throw DataProbeError.invalidResponse("Could not build approve URL")
            }

            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.urlCache = nil
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            var req = URLRequest(url: targetURL)
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let (unauthData, unauthRawResponse) = try await session.data(for: req)
            guard let unauthHTTP = unauthRawResponse as? HTTPURLResponse else {
                throw DataProbeError.invalidResponse("Non-HTTP response for unauthenticated approve check")
            }
            let unauthStatus = unauthHTTP.statusCode

            let passed = (authStatus == 404 && unauthStatus == 401)
            return ExperimentResult(
                id: id,
                question: question,
                status: passed ? .pass : .fail,
                durationMs: Int(elapsedMilliseconds(since: start)),
                metrics: [
                    "authenticated_status": .number(Double(authStatus)),
                    "unauthenticated_status": .number(Double(unauthStatus)),
                ],
                samples: [
                    .object([
                        "call": .string("authenticated"),
                        "path": .string(path),
                        "status": .number(Double(authStatus)),
                        "body": .string(truncatedBodySnippet(authRes.data)),
                    ]),
                    .object([
                        "call": .string("unauthenticated"),
                        "path": .string(path),
                        "status": .number(Double(unauthStatus)),
                        "body": .string(truncatedBodySnippet(unauthData)),
                    ]),
                ],
                notes: passed
                    ? "authenticated 404, unauthenticated 401"
                    : "expected auth=404 and unauth=401, got auth=\(authStatus) unauth=\(unauthStatus)"
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: Int(elapsedMilliseconds(since: start)),
                notes: error.localizedDescription
            )
        }
    }
}

// MARK: - 6. background

struct BackgroundPollingExperiment: Experiment {
    let id = "background"
    let question = "How long does polling continue in the background?"
    let needs: Set<ExperimentNeed> = [.engine, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        defer { span.end() }
        let start = CFAbsoluteTimeGetCurrent()
        guard let engine else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        #if os(iOS)
        let entered = await waitForBackgroundIfNeeded(timeoutSeconds: 60)
        guard entered else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: Int(elapsedMilliseconds(since: start)),
                notes: "app did not enter background within 60s (needs hand)"
            )
        }

        let coordinator = BackgroundPollCoordinator(experimentID: id, question: question)
        return await coordinator.run(engine: engine, experimentStart: start)
        #else
        return ExperimentResult(
            id: id,
            question: question,
            status: .skipped,
            durationMs: Int(elapsedMilliseconds(since: start)),
            notes: "requires iOS"
        )
        #endif
    }
}

#if os(iOS)
@MainActor
private final class BackgroundWaitState {
    private var finished = false
    var observer: NSObjectProtocol?
    private let continuation: CheckedContinuation<Bool, Never>

    init(continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func finish(_ value: Bool) {
        guard !finished else { return }
        finished = true
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        continuation.resume(returning: value)
    }
}

@MainActor
private func waitForBackgroundIfNeeded(timeoutSeconds: UInt64) async -> Bool {
    if UIApplication.shared.applicationState == .background {
        return true
    }

    return await withCheckedContinuation { continuation in
        let state = BackgroundWaitState(continuation: continuation)
        state.observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                state.finish(true)
            }
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
            state.finish(UIApplication.shared.applicationState == .background)
        }
    }
}

@MainActor
private final class BackgroundPollCoordinator {
    private let experimentID: String
    private let question: String
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var expired = false
    private var endedBy = "completed"
    private var pollTask: Task<Void, Never>?
    private var samples: [JSONValue] = []
    private var pollsTotal = 0
    private var pollsOK = 0

    nonisolated init(experimentID: String, question: String) {
        self.experimentID = experimentID
        self.question = question
    }

    func run(engine: Engine, experimentStart: CFAbsoluteTime) async -> ExperimentResult {
        let bgStart = CFAbsoluteTimeGetCurrent()

        taskID = UIApplication.shared.beginBackgroundTask(withName: "probe-background-healthz") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.expired = true
                self.endedBy = "expirationHandler"
                self.pollTask?.cancel()
                if self.taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(self.taskID)
                    self.taskID = .invalid
                }
            }
        }

        let task = Task { @MainActor in
            let maxPolls = 180
            for seq in 1...maxPolls {
                if Task.isCancelled || self.expired {
                    break
                }

                let tSec = max(0, CFAbsoluteTimeGetCurrent() - bgStart)
                let remaining = UIApplication.shared.backgroundTimeRemaining
                var statusCode = 0
                var ok = false
                var errText: String?

                do {
                    let res = try await engine.rawRequest("/healthz")
                    statusCode = res.response.statusCode
                    ok = (statusCode == 200)
                } catch {
                    errText = error.localizedDescription
                }

                self.pollsTotal += 1
                if ok { self.pollsOK += 1 }

                var sampleObj: [String: JSONValue] = [
                    "seq": .number(Double(seq)),
                    "t_s": .number(tSec),
                    "status": .number(Double(statusCode)),
                    "ok": .bool(ok),
                ]
                if remaining.isFinite && remaining < 1_000_000 {
                    sampleObj["bg_time_remaining_s"] = .number(remaining)
                }
                if let errText {
                    sampleObj["error"] = .string(errText)
                }
                self.samples.append(.object(sampleObj))

                let partial = ExperimentResult(
                    id: self.experimentID,
                    question: self.question,
                    status: self.pollsOK > 0 ? .pass : .fail,
                    durationMs: Int(elapsedMilliseconds(since: experimentStart)),
                    metrics: [
                        "polls_total": .number(Double(self.pollsTotal)),
                        "polls_ok": .number(Double(self.pollsOK)),
                        "background_duration_s": .number(tSec),
                        "ended_by": .string(self.endedBy),
                    ],
                    samples: self.samples,
                    notes: "running in background (\(self.pollsOK)/\(self.pollsTotal) ok)"
                )
                self.persistPartialResult(partial)

                if Task.isCancelled || self.expired {
                    break
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        self.pollTask = task
        await task.value

        if taskID != .invalid {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }

        let bgDuration = max(0, CFAbsoluteTimeGetCurrent() - bgStart)
        let passed = pollsOK > 0
        let finalResult = ExperimentResult(
            id: experimentID,
            question: question,
            status: passed ? .pass : .fail,
            durationMs: Int(elapsedMilliseconds(since: experimentStart)),
            metrics: [
                "polls_total": .number(Double(pollsTotal)),
                "polls_ok": .number(Double(pollsOK)),
                "background_duration_s": .number(bgDuration),
                "ended_by": .string(endedBy),
            ],
            samples: samples,
            notes: String(format: "Ended by %@ after %.1fs (%d/%d polls ok)", endedBy, bgDuration, pollsOK, pollsTotal)
        )
        persistPartialResult(finalResult)
        return finalResult
    }

    private func persistPartialResult(_ result: ExperimentResult) {
        let pendingFileKey = "probe.pendingRunFile"
        guard let filename = UserDefaults.standard.string(forKey: pendingFileKey),
              !filename.isEmpty,
              let fileURL = try? ReportStore.shared.url(forFilename: filename),
              let data = try? Data(contentsOf: fileURL),
              var report = try? Report.fromJSONData(data) else {
            return
        }

        if let idx = report.results.firstIndex(where: { $0.id == result.id }) {
            report.results[idx] = result
        } else {
            report.results.append(result)
        }
        _ = try? ReportStore.shared.save(report, filename: filename)
    }
}
#endif

// MARK: - 7. long-job

struct LongJobExperiment: Experiment {
    let id = "long-job"
    let question = "A pipeline run from the iPad, to a notification"
    let needs: Set<ExperimentNeed> = [.engine, .design, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        defer { span.end() }
        let start = CFAbsoluteTimeGetCurrent()
        guard let engine else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        let center = UNUserNotificationCenter.current()
        let notificationAuthorized = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false

        do {
            guard let pid = try await firstProjectID(from: engine) else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: Int(elapsedMilliseconds(since: start)),
                    notes: "no design"
                )
            }

            let runResp: RunJobResponse = try await engine.request(
                "/api/projects/\(pid)/run",
                method: "POST",
                body: Data("{}".utf8)
            )
            let jobID = runResp.job

            var polls = 0
            var finalState = "running"
            var samples: [JSONValue] = []
            let maxPolls = 300

            for seq in 1...maxPolls {
                polls = seq
                let jobStatus: JobStatusResponse = try await engine.request("/api/projects/\(pid)/job/\(jobID)")
                finalState = jobStatus.state
                let tSec = max(0, CFAbsoluteTimeGetCurrent() - start)

                if samples.count < 50 || finalState != "running" {
                    samples.append(.object([
                        "seq": .number(Double(seq)),
                        "t_s": .number(tSec),
                        "state": .string(finalState),
                    ]))
                }

                if finalState != "running" {
                    break
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }

            let totalMs = Int(elapsedMilliseconds(since: start))
            let totalSec = Double(totalMs) / 1000.0
            var notificationScheduled = false

            if notificationAuthorized && finalState != "running" {
                let content = UNMutableNotificationContent()
                content.title = "Form Studio"
                content.body = "Job \(jobID) finished with state: \(finalState)"
                content.sound = .default

                let request = UNNotificationRequest(
                    identifier: "probe-long-job-\(jobID)",
                    content: content,
                    trigger: nil
                )
                do {
                    try await center.add(request)
                    notificationScheduled = true
                } catch {
                    notificationScheduled = false
                }
            }

            let passed = (finalState == "done")
            return ExperimentResult(
                id: id,
                question: question,
                status: passed ? .pass : .fail,
                durationMs: totalMs,
                metrics: [
                    "total_ms": .number(Double(totalMs)),
                    "total_s": .number(totalSec),
                    "polls": .number(Double(polls)),
                    "notification_authorized": .bool(notificationAuthorized),
                    "notification_scheduled": .bool(notificationScheduled),
                ],
                samples: samples,
                notes: "project=\(pid) job=\(jobID) state=\(finalState)"
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: Int(elapsedMilliseconds(since: start)),
                metrics: [
                    "notification_authorized": .bool(notificationAuthorized),
                ],
                notes: error.localizedDescription
            )
        }
    }
}
