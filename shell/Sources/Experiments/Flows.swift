import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
import UniformTypeIdentifiers
#endif

// MARK: - Shared Helpers

private struct FlowsProjectMatch {
    let id: String
    let name: String
}

private func findSampleProject(named target: String, in projects: [JSONValue]) -> FlowsProjectMatch? {
    let needle = target.lowercased()
    var fallback: FlowsProjectMatch?

    for item in projects {
        guard case .object(let dict) = item,
              dict["error"] == nil || dict["error"] == .null,
              case .string(let pid)? = dict["id"],
              !pid.isEmpty else {
            continue
        }
        let name: String
        if case .string(let n)? = dict["name"], !n.isEmpty {
            name = n
        } else {
            name = pid
        }
        let recipe: String
        if case .string(let r)? = dict["recipe"] {
            recipe = r.lowercased()
        } else {
            recipe = ""
        }

        if pid.lowercased() == needle || recipe == needle {
            return FlowsProjectMatch(id: pid, name: name)
        }
        if fallback == nil {
            if pid.lowercased().contains(needle)
                || name.lowercased().contains(needle)
                || recipe.contains(needle) {
                fallback = FlowsProjectMatch(id: pid, name: name)
            }
        }
    }
    return fallback
}

private func elapsedMs(since start: CFAbsoluteTime) -> Int {
    max(0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
}

private func elapsedDoubleMs(since start: CFAbsoluteTime) -> Double {
    max(0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
}

private func redactedPreview(_ data: Data, maxChars: Int = 400) -> String {
    var text = String(data: data, encoding: .utf8) ?? "<binary \(data.count) bytes>"
    text = text.replacingOccurrences(
        of: "(?i)(bearer\\s+|form_session=|token=)[A-Za-z0-9_\\-\\.]+",
        with: "$1REDACTED",
        options: .regularExpression
    )
    if text.count <= maxChars {
        return text
    }
    return String(text.prefix(maxChars)) + "..."
}

private extension JSONValue {
    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

#if canImport(UIKit)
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
#endif

// MARK: - 1. talk

struct TalkFlowExperiment: Experiment {
    let id = "talk"
    let question = "Two-turn /api/chat flow with streaming poll and Markdown parse"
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

        let client = ChatClient(engine: engine)
        var metrics: [String: JSONValue] = [:]
        var samples: [JSONValue] = []

        do {
            let outcome1 = try await consumeChat(
                client: client,
                message: "Say hello in one sentence.",
                session: nil
            )
            metrics["turn1_total_ms"] = .number(Double(outcome1.totalMs))
            metrics["turn1_chunk_count"] = .number(Double(outcome1.chunkCount))
            metrics["turn1_state"] = .string(outcome1.state)
            if let ttfc = outcome1.timeToFirstChunkMs {
                metrics["turn1_ttfc_ms"] = .number(Double(ttfc))
            }
            if let err = outcome1.error, !err.isEmpty {
                metrics["turn1_error"] = .string(err)
            }

            var mdParseMs: Double?
            if !outcome1.fullText.isEmpty {
                let mdStart = CFAbsoluteTimeGetCurrent()
                _ = try? AttributedString(markdown: outcome1.fullText)
                mdParseMs = elapsedDoubleMs(since: mdStart)
                metrics["markdown_parse_ms"] = .number(mdParseMs ?? 0)
            }

            samples.append(.object([
                "turn": .number(1),
                "state": .string(outcome1.state),
                "session": outcome1.session.map(JSONValue.string) ?? .null,
                "agent": outcome1.agent.map(JSONValue.string) ?? .null,
                "model": outcome1.model.map(JSONValue.string) ?? .null,
                "chunks": .number(Double(outcome1.chunkCount)),
                "reply_preview": .string(String(outcome1.fullText.prefix(200))),
                "error": outcome1.error.map(JSONValue.string) ?? .null,
            ]))

            let outcome2 = try await consumeChat(
                client: client,
                message: "What did you just say? Reply in one short sentence.",
                session: outcome1.session
            )
            metrics["turn2_total_ms"] = .number(Double(outcome2.totalMs))
            metrics["turn2_chunk_count"] = .number(Double(outcome2.chunkCount))
            metrics["turn2_state"] = .string(outcome2.state)
            if let ttfc2 = outcome2.timeToFirstChunkMs {
                metrics["turn2_ttfc_ms"] = .number(Double(ttfc2))
            }
            if let err2 = outcome2.error, !err2.isEmpty {
                metrics["turn2_error"] = .string(err2)
            }

            samples.append(.object([
                "turn": .number(2),
                "state": .string(outcome2.state),
                "session": outcome2.session.map(JSONValue.string) ?? .null,
                "chunks": .number(Double(outcome2.chunkCount)),
                "reply_preview": .string(String(outcome2.fullText.prefix(200))),
                "error": outcome2.error.map(JSONValue.string) ?? .null,
            ]))

            let totalMs = elapsedMs(since: start)
            let ok = outcome1.state == "done" && outcome2.state == "done"
            let note = "turn1=\(outcome1.state) (\(outcome1.chunkCount) chunks, \(outcome1.totalMs) ms); turn2=\(outcome2.state) (\(outcome2.chunkCount) chunks, \(outcome2.totalMs) ms)"
            ProbeLog.shared.log(id, note)

            return ExperimentResult(
                id: id,
                question: question,
                status: ok ? .pass : .fail,
                durationMs: totalMs,
                metrics: metrics,
                samples: samples,
                notes: note
            )
        } catch let FormEngineError.httpStatus(code, preview) {
            let totalMs = elapsedMs(since: start)
            metrics["http_status"] = .number(Double(code))
            samples.append(.object([
                "http_status": .number(Double(code)),
                "body": .string(preview),
            ]))
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: totalMs,
                metrics: metrics,
                samples: samples,
                notes: "HTTP \(code): \(preview)"
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                metrics: metrics,
                samples: samples,
                notes: error.localizedDescription
            )
        }
    }

    private func consumeChat(
        client: ChatClient,
        message: String,
        session: String?
    ) async throws -> ChatOutcome {
        var finalOutcome: ChatOutcome?
        for try await event in client.send(message: message, session: session) {
            if case .done(let outcome) = event {
                finalOutcome = outcome
            }
        }
        guard let finalOutcome else {
            throw FormEngineError.nonHTTPResponse
        }
        return finalOutcome
    }
}

// MARK: - 2. checks

struct ChecksFlowExperiment: Experiment {
    let id = "checks"
    let question = "Project state checks, gate, and done/open for coupon and bin"
    let needs: Set<ExperimentNeed> = [.engine, .design]

    private struct StatePayload: Decodable {
        struct CheckRow: Decodable {
            let id: String?
            let label: String?
            let status: String?
            let value: String?
            let detail: String?
        }
        struct ChecksBlock: Decodable {
            let rev: Int?
            let checks: [CheckRow]?
        }
        struct GateBlock: Decodable {
            let ready: Bool?
            let reasons: [String]?
            let warnings: [JSONValue]?
            let failures: [JSONValue]?
        }
        let checks: ChecksBlock?
        let gate: GateBlock?
        let done: Bool?
        let open: [JSONValue]?
    }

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
            let projects = try await engine.listProjects()
            let targets = ["coupon", "bin"].compactMap { label -> (String, FlowsProjectMatch)? in
                guard let match = findSampleProject(named: label, in: projects) else { return nil }
                return (label, match)
            }

            guard !targets.isEmpty else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: start),
                    notes: "no coupon or bin design found"
                )
            }

            var metrics: [String: JSONValue] = [:]
            var samples: [JSONValue] = []
            var notesParts: [String] = []

            for (label, match) in targets {
                // form/server.py serves st.state(pid) at GET /api/projects/<id> (not /state).
                let res = try await engine.rawRequest("/api/projects/\(match.id)")
                guard (200..<300).contains(res.response.statusCode) else {
                    throw FormEngineError.httpStatus(res.response.statusCode, redactedPreview(res.data))
                }
                let t0 = CFAbsoluteTimeGetCurrent()
                let state = try JSONDecoder().decode(StatePayload.self, from: res.data)
                let decodeMs = elapsedDoubleMs(since: t0)

                let rows = state.checks?.checks ?? []
                metrics["\(label)_bytes"] = .number(Double(res.data.count))
                metrics["\(label)_decode_ms"] = .number(decodeMs)
                metrics["\(label)_checks_count"] = .number(Double(rows.count))
                if let ready = state.gate?.ready {
                    metrics["\(label)_gate_ready"] = .bool(ready)
                }
                if let done = state.done {
                    metrics["\(label)_done"] = .bool(done)
                }

                let checkSamples: [JSONValue] = rows.map { row in
                    .object([
                        "id": row.id.map(JSONValue.string) ?? .null,
                        "label": row.label.map(JSONValue.string) ?? .null,
                        "status": row.status.map(JSONValue.string) ?? .null,
                        "value": row.value.map(JSONValue.string) ?? .null,
                        "detail": row.detail.map(JSONValue.string) ?? .null,
                    ])
                }

                samples.append(.object([
                    "design": .string(label),
                    "project_id": .string(match.id),
                    "done": state.done.map(JSONValue.bool) ?? .null,
                    "open": state.open.map(JSONValue.array) ?? .null,
                    "gate_ready": state.gate?.ready.map(JSONValue.bool) ?? .null,
                    "gate_reasons": .array((state.gate?.reasons ?? []).map(JSONValue.string)),
                    "checks": .array(checkSamples),
                ]))

                notesParts.append("\(label)(\(match.id)): \(rows.count) checks, gate_ready=\(state.gate?.ready.map(String.init) ?? "missing")")
                ProbeLog.shared.log(id, "\(label) decoded \(res.data.count) B in \(String(format: "%.2f", decodeMs)) ms (\(rows.count) checks)")
            }

            return ExperimentResult(
                id: id,
                question: question,
                status: .pass,
                durationMs: elapsedMs(since: start),
                metrics: metrics,
                samples: samples,
                notes: notesParts.joined(separator: "; ")
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                notes: error.localizedDescription
            )
        }
    }
}

// MARK: - 3. outputs

struct OutputsFlowExperiment: Experiment {
    let id = "outputs"
    let question = "Outputs list and download per type for coupon/bin, plus ShareLink Save to Files"
    let needs: Set<ExperimentNeed> = [.engine, .design, .hand]

    private struct OutputsPayload: Decodable {
        struct Entry: Decodable {
            let file: String
            let kind: String?
            let bytes: Int64?
            let url: String?
        }
        let files: [Entry]
    }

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

        let targetExtensions: Set<String> = ["step", "stp", "stl", "gcode", "3mf", "glb", "obj"]

        do {
            let projects = try await engine.listProjects()
            let targets = ["coupon", "bin"].compactMap { label -> (String, FlowsProjectMatch)? in
                guard let match = findSampleProject(named: label, in: projects) else { return nil }
                return (label, match)
            }

            guard !targets.isEmpty else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: start),
                    notes: "no coupon or bin design found"
                )
            }

            var metrics: [String: JSONValue] = [:]
            var samples: [JSONValue] = []
            var downloadedCount = 0
            var stlToShare: (url: URL, bytes: Int64)?

            for (label, match) in targets {
                let listing: OutputsPayload = try await engine.request("/api/projects/\(match.id)/outputs")
                metrics["\(label)_output_count"] = .number(Double(listing.files.count))

                var fileSamples: [JSONValue] = []
                for entry in listing.files {
                    let ext = URL(fileURLWithPath: entry.file).pathExtension.lowercased()
                    let kind = (entry.kind ?? ext).lowercased()
                    var row: [String: JSONValue] = [
                        "file": .string(entry.file),
                        "kind": .string(kind),
                        "listed_bytes": entry.bytes.map { .number(Double($0)) } ?? .null,
                    ]

                    if targetExtensions.contains(ext) || targetExtensions.contains(kind) {
                        let path = entry.url ?? "/api/projects/\(match.id)/file/outputs/\(entry.file)"
                        let dl = try await engine.download(path)
                        downloadedCount += 1
                        let seconds = Double(dl.durationMs) / 1000.0
                        let mbPerSec = seconds > 0 ? (Double(dl.bytes) / (1024.0 * 1024.0)) / seconds : 0
                        row["downloaded_bytes"] = .number(Double(dl.bytes))
                        row["seconds"] = .number(seconds)
                        row["mb_per_s"] = .number(mbPerSec)

                        if stlToShare == nil && ext == "stl" {
                            let filename = URL(fileURLWithPath: entry.file).lastPathComponent
                            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(
                                filename.isEmpty ? "probe-output.stl" : filename
                            )
                            try dl.data.write(to: tempURL, options: .atomic)
                            stlToShare = (tempURL, dl.bytes)
                        }
                    }

                    fileSamples.append(.object(row))
                }

                samples.append(.object([
                    "design": .string(label),
                    "project_id": .string(match.id),
                    "files": .array(fileSamples),
                ]))
            }

            metrics["downloaded_count"] = .number(Double(downloadedCount))

            var shareConfirmed = false
            var shareNote = "no STL file available to share"
            #if canImport(UIKit)
            if let stl = stlToShare {
                shareConfirmed = await presentSTLShareSheet(fileURL: stl.url, fileBytes: stl.bytes)
                shareNote = shareConfirmed
                    ? "STL \(stl.url.lastPathComponent) (\(stl.bytes) B) shared via ShareLink"
                    : "STL share cancelled or failed"
                metrics["shared_stl_bytes"] = .number(Double(stl.bytes))
                metrics["share_confirmed"] = .bool(shareConfirmed)
            }
            #else
            shareNote = "requires iOS UIKit for ShareLink presentation"
            #endif

            let passed = downloadedCount > 0 && shareConfirmed
            return ExperimentResult(
                id: id,
                question: question,
                status: passed ? .pass : .fail,
                durationMs: elapsedMs(since: start),
                metrics: metrics,
                samples: samples,
                notes: "downloaded=\(downloadedCount); \(shareNote)"
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                notes: error.localizedDescription
            )
        }
    }

    #if canImport(UIKit)
    @MainActor
    private func presentSTLShareSheet(fileURL: URL, fileBytes: Int64) async -> Bool {
        guard let scene = activeWindowScene(), let presenter = topViewController(in: scene) else {
            return false
        }
        return await withCheckedContinuation { continuation in
            var resumed = false
            weak var presentedHost: UIViewController?
            let finish: (Bool) -> Void = { ok in
                guard !resumed else { return }
                resumed = true
                if let host = presentedHost, host.presentingViewController != nil {
                    host.dismiss(animated: false) {
                        continuation.resume(returning: ok)
                    }
                } else {
                    continuation.resume(returning: ok)
                }
            }
            let view = OutputsShareProbeView(fileURL: fileURL, fileBytes: fileBytes, onComplete: finish)
            let host = UIHostingController(rootView: view)
            presentedHost = host
            host.modalPresentationStyle = .formSheet
            host.isModalInPresentation = true
            presenter.present(host, animated: false)
        }
    }
    #endif
}

private struct OutputsShareProbeView: View {
    let fileURL: URL
    let fileBytes: Int64
    let onComplete: (Bool) -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("STL Output Ready")
                    .font(.headline)
                Text("\(fileURL.lastPathComponent) (\(fileBytes) bytes)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                ShareLink("Share STL to Files", item: fileURL)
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
            .navigationTitle("Outputs Share")
        }
    }
}

// MARK: - 4. upload

struct UploadFlowExperiment: Experiment {
    let id = "upload"
    let question = "Pick a file with UIDocumentPickerViewController, upload via Core/Upload, and verify state"
    let needs: Set<ExperimentNeed> = [.engine, .design, .hand]

    private final class ProgressBox: @unchecked Sendable {
        private let lock = NSLock()
        private var updates = 0
        private var lastSent: Int64 = 0

        func record(_ bytesSent: Int64) {
            lock.lock()
            updates += 1
            lastSent = bytesSent
            lock.unlock()
        }

        func snapshot() -> (updates: Int, lastSent: Int64) {
            lock.lock()
            defer { lock.unlock() }
            return (updates, lastSent)
        }
    }

    private struct CreateConversationResponse: Decodable {
        let id: String
    }

    private struct AttachResponse: Decodable {
        struct Attachment: Decodable {
            let id: String?
            let name: String?
            let size: Int64?
        }
        let attachments: [Attachment]?
    }

    private struct ConversationResponse: Decodable {
        struct EventItem: Decodable {
            let t: String?
            let name: String?
        }
        let id: String?
        let attachments: [JSONValue]?
        let events: [EventItem]?
    }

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

        #if canImport(UIKit)
        guard let pickedURL = await pickDocument(timeoutSeconds: 60) else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs(since: start),
                notes: "no file picked within 60s"
            )
        }

        let accessed = pickedURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                pickedURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let fileData = try Data(contentsOf: pickedURL)
            let filename = pickedURL.lastPathComponent.isEmpty ? "upload.bin" : pickedURL.lastPathComponent

            let projects = try await engine.listProjects()
            let projectID = findSampleProject(named: "coupon", in: projects)?.id
                ?? projects.first?.objectValue?["id"]?.stringValue

            var convBody: [String: JSONValue] = ["draft": .bool(true)]
            if let projectID {
                convBody["project"] = .string(projectID)
            }
            let convData = try JSONEncoder().encode(convBody)
            let conv: CreateConversationResponse = try await engine.request(
                "/api/conversations",
                method: "POST",
                body: convData
            )

            let progressBox = ProgressBox()

            let uploader = EngineUploader(engine: engine)
            let uploadResult = try await uploader.attachToConversation(
                sessionID: conv.id,
                filename: filename,
                data: fileData
            ) { progress in
                progressBox.record(progress.bytesSent)
            }

            let seconds = Double(uploadResult.durationMs) / 1000.0
            let mbPerSec = seconds > 0 ? (Double(uploadResult.bytesSent) / (1024.0 * 1024.0)) / seconds : 0
            let attachDecoded = try? JSONDecoder().decode(AttachResponse.self, from: uploadResult.data)
            let attachedCount = attachDecoded?.attachments?.count ?? 0

            let convAfter: ConversationResponse = try await engine.request("/api/conversations/\(conv.id)")
            let appearsInConversation = (convAfter.attachments?.isEmpty == false) || (attachedCount > 0)

            var projectReachable = false
            if let projectID {
                let projRes = try await engine.rawRequest("/api/projects/\(projectID)")
                projectReachable = (200..<300).contains(projRes.response.statusCode)
            }

            let (callbacks, sentSeen) = progressBox.snapshot()

            return ExperimentResult(
                id: id,
                question: question,
                status: appearsInConversation ? .pass : .fail,
                durationMs: elapsedMs(since: start),
                metrics: [
                    "bytes": .number(Double(uploadResult.bytesSent)),
                    "seconds": .number(seconds),
                    "mb_per_s": .number(mbPerSec),
                    "progress_callbacks": .number(Double(callbacks)),
                    "last_progress_bytes": .number(Double(sentSeen)),
                    "attached_count": .number(Double(attachedCount)),
                    "appears_in_conversation": .bool(appearsInConversation),
                    "project_state_ok": .bool(projectReachable),
                ],
                samples: [
                    .object([
                        "filename": .string(filename),
                        "conversation_id": .string(conv.id),
                        "engine_answer": .string(redactedPreview(uploadResult.data)),
                    ])
                ],
                notes: "uploaded \(filename) (\(uploadResult.bytesSent) B) in \(String(format: "%.2f", seconds)) s"
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                notes: error.localizedDescription
            )
        }
        #else
        return ExperimentResult(
            id: id,
            question: question,
            status: .skipped,
            durationMs: elapsedMs(since: start),
            notes: "requires iOS UIKit"
        )
        #endif
    }

    #if canImport(UIKit)
    @MainActor
    private func pickDocument(timeoutSeconds: UInt64) async -> URL? {
        guard let scene = activeWindowScene(), let presenter = topViewController(in: scene) else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            let coordinator = DocumentPickerCoordinator { url in
                continuation.resume(returning: url)
            }
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
            picker.allowsMultipleSelection = false
            picker.delegate = coordinator
            coordinator.retainSelf(picker: picker)
            presenter.present(picker, animated: true)

            Task { @MainActor in
                try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                coordinator.timeout(from: presenter)
            }
        }
    }
    #endif
}

#if canImport(UIKit)
@MainActor
private final class DocumentPickerCoordinator: NSObject, UIDocumentPickerDelegate {
    private var completion: ((URL?) -> Void)?
    private weak var picker: UIDocumentPickerViewController?
    private var selfRetain: DocumentPickerCoordinator?

    init(completion: @escaping (URL?) -> Void) {
        self.completion = completion
    }

    func retainSelf(picker: UIDocumentPickerViewController) {
        self.picker = picker
        self.selfRetain = self
    }

    func timeout(from presenter: UIViewController) {
        guard completion != nil else { return }
        if let picker, picker.presentingViewController != nil {
            picker.dismiss(animated: false) { [weak self] in
                self?.finish(with: nil)
            }
        } else {
            finish(with: nil)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish(with: urls.first)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(with: nil)
    }

    private func finish(with url: URL?) {
        guard let cb = completion else { return }
        completion = nil
        selfRetain = nil
        cb(url)
    }
}
#endif

// MARK: - 5. run

struct RunFlowExperiment: Experiment {
    let id = "run"
    let question = "POST /api/projects/vase/run and poll job to completion"
    let needs: Set<ExperimentNeed> = [.engine, .design]

    private struct RunResponse: Decodable {
        let job: String
    }

    private struct JobResponse: Decodable {
        let id: String?
        let state: String
    }

    private struct StateHeadPayload: Decodable {
        struct ProjectInfo: Decodable {
            let head: Int?
        }
        let project: ProjectInfo?
    }

    private struct OutputsCountPayload: Decodable {
        let files: [JSONValue]
    }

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
            let projects = try await engine.listProjects()
            guard let vase = findSampleProject(named: "vase", in: projects) else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: start),
                    notes: "no vase design found"
                )
            }

            let beforeState: StateHeadPayload = try await engine.request("/api/projects/\(vase.id)")
            let beforeOutputs: OutputsCountPayload = try await engine.request("/api/projects/\(vase.id)/outputs")

            let runResp: RunResponse = try await engine.request(
                "/api/projects/\(vase.id)/run",
                method: "POST",
                body: Data("{}".utf8)
            )
            let jobID = runResp.job

            var statesSeen: [String] = []
            var finalState = "running"
            var polls = 0
            let maxPolls = 300

            for seq in 1...maxPolls {
                polls = seq
                let job: JobResponse = try await engine.request("/api/projects/\(vase.id)/job/\(jobID)")
                finalState = job.state
                if statesSeen.last != finalState {
                    statesSeen.append(finalState)
                }
                if finalState != "running" {
                    break
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }

            let afterState: StateHeadPayload = try await engine.request("/api/projects/\(vase.id)")
            let afterOutputs: OutputsCountPayload = try await engine.request("/api/projects/\(vase.id)/outputs")

            let totalMs = elapsedMs(since: start)
            let totalSec = Double(totalMs) / 1000.0
            let outputsBefore = beforeOutputs.files.count
            let outputsAfter = afterOutputs.files.count
            let outputsGrew = outputsAfter > outputsBefore

            return ExperimentResult(
                id: id,
                question: question,
                status: finalState == "done" ? .pass : .fail,
                durationMs: totalMs,
                metrics: [
                    "total_s": .number(totalSec),
                    "polls": .number(Double(polls)),
                    "revision_before": beforeState.project?.head.map { .number(Double($0)) } ?? .null,
                    "revision_after": afterState.project?.head.map { .number(Double($0)) } ?? .null,
                    "outputs_before": .number(Double(outputsBefore)),
                    "outputs_after": .number(Double(outputsAfter)),
                    "outputs_grew": .bool(outputsGrew),
                ],
                samples: [
                    .object([
                        "project_id": .string(vase.id),
                        "job_id": .string(jobID),
                        "states_seen": .array(statesSeen.map(JSONValue.string)),
                    ])
                ],
                notes: "project=\(vase.id) job=\(jobID) states=\(statesSeen.joined(separator: "->")) outputs=\(outputsBefore)->\(outputsAfter)"
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                notes: error.localizedDescription
            )
        }
    }
}

// MARK: - 6. revisions

struct RevisionsFlowExperiment: Experiment {
    let id = "revisions"
    let question = "GET /api/projects/coupon/revisions count, head, and decode ms"
    let needs: Set<ExperimentNeed> = [.engine, .design]

    private struct RevisionsPayload: Decodable {
        let head: Int
        let revisions: [JSONValue]
    }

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
            let projects = try await engine.listProjects()
            guard let coupon = findSampleProject(named: "coupon", in: projects) else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: start),
                    notes: "no coupon design found"
                )
            }

            let res = try await engine.rawRequest("/api/projects/\(coupon.id)/revisions")
            guard (200..<300).contains(res.response.statusCode) else {
                throw FormEngineError.httpStatus(res.response.statusCode, redactedPreview(res.data))
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            let decoded = try JSONDecoder().decode(RevisionsPayload.self, from: res.data)
            let decodeMs = elapsedDoubleMs(since: t0)

            return ExperimentResult(
                id: id,
                question: question,
                status: .pass,
                durationMs: elapsedMs(since: start),
                metrics: [
                    "bytes": .number(Double(res.data.count)),
                    "decode_ms": .number(decodeMs),
                    "count": .number(Double(decoded.revisions.count)),
                    "head": .number(Double(decoded.head)),
                ],
                samples: Array(decoded.revisions.prefix(5)),
                notes: "project=\(coupon.id) count=\(decoded.revisions.count) head=\(decoded.head)"
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                notes: error.localizedDescription
            )
        }
    }
}

// MARK: - 7. approve-release

struct ApproveReleaseFlowExperiment: Experiment {
    let id = "approve-release"
    let question = "Interactive approve on coupon (200) and un-overridden bin (409) over remote mode"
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

        #if canImport(UIKit)
        let confirmed = await presentConfirmSheet()
        guard confirmed else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs(since: start),
                notes: "cancelled by user"
            )
        }
        #else
        return ExperimentResult(
            id: id,
            question: question,
            status: .skipped,
            durationMs: elapsedMs(since: start),
            notes: "requires iOS UIKit confirm tap"
        )
        #endif

        do {
            let projects = try await engine.listProjects()
            guard let coupon = findSampleProject(named: "coupon", in: projects),
                  let bin = findSampleProject(named: "bin", in: projects) else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: start),
                    notes: "requires both coupon and bin sample designs"
                )
            }

            let approveBody = Data("{\"acknowledged\":[],\"note\":\"A9 probe approve-release\"}".utf8)
            let headers = ["Content-Type": "application/json"]

            let couponStart = CFAbsoluteTimeGetCurrent()
            let couponRes = try await engine.rawRequest(
                "/api/projects/\(coupon.id)/approve",
                method: "POST",
                body: approveBody,
                headers: headers
            )
            let couponMs = elapsedMs(since: couponStart)
            let couponPreview = redactedPreview(couponRes.data)
            ProbeLog.shared.log(id, "coupon approve -> HTTP \(couponRes.response.statusCode) (\(couponMs) ms): \(couponPreview)")

            var releaseKeys: [String] = []
            if let json = try? JSONSerialization.jsonObject(with: couponRes.data) as? [String: Any] {
                releaseKeys = json.keys.sorted()
            }

            let binStart = CFAbsoluteTimeGetCurrent()
            let binRes = try await engine.rawRequest(
                "/api/projects/\(bin.id)/approve",
                method: "POST",
                body: approveBody,
                headers: headers
            )
            let binMs = elapsedMs(since: binStart)
            let binPreview = redactedPreview(binRes.data)
            ProbeLog.shared.log(id, "bin approve -> HTTP \(binRes.response.statusCode) (\(binMs) ms): \(binPreview)")

            let couponOK = (200..<300).contains(couponRes.response.statusCode)
            let binBlocked = binRes.response.statusCode == 409
            let passed = couponOK && binBlocked

            return ExperimentResult(
                id: id,
                question: question,
                status: passed ? .pass : .fail,
                durationMs: elapsedMs(since: start),
                metrics: [
                    "coupon_status": .number(Double(couponRes.response.statusCode)),
                    "coupon_ms": .number(Double(couponMs)),
                    "bin_status": .number(Double(binRes.response.statusCode)),
                    "bin_ms": .number(Double(binMs)),
                ],
                samples: [
                    .object([
                        "project": .string(coupon.id),
                        "status": .number(Double(couponRes.response.statusCode)),
                        "release_keys": .array(releaseKeys.map(JSONValue.string)),
                        "body_preview": .string(couponPreview),
                    ]),
                    .object([
                        "project": .string(bin.id),
                        "status": .number(Double(binRes.response.statusCode)),
                        "body_preview": .string(binPreview),
                    ]),
                ],
                notes: "coupon=\(couponRes.response.statusCode), bin=\(binRes.response.statusCode)"
            )
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: start),
                notes: error.localizedDescription
            )
        }
    }

    #if canImport(UIKit)
    @MainActor
    private func presentConfirmSheet() async -> Bool {
        guard let scene = activeWindowScene(), let presenter = topViewController(in: scene) else {
            return false
        }
        return await withCheckedContinuation { continuation in
            var resumed = false
            weak var presentedHost: UIViewController?
            let finish: (Bool) -> Void = { ok in
                guard !resumed else { return }
                resumed = true
                if let host = presentedHost, host.presentingViewController != nil {
                    host.dismiss(animated: false) {
                        continuation.resume(returning: ok)
                    }
                } else {
                    continuation.resume(returning: ok)
                }
            }
            let view = ApproveReleaseConfirmView(onConfirm: { finish(true) }, onCancel: { finish(false) })
            let host = UIHostingController(rootView: view)
            presentedHost = host
            host.modalPresentationStyle = .formSheet
            host.isModalInPresentation = true
            presenter.present(host, animated: false)
        }
    }
    #endif
}

private struct ApproveReleaseConfirmView: View {
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("Confirm Approve-Release Probe")
                    .font(.headline)
                Text("This will POST /approve on the coupon design (expected 200) and on the bin design without override (expected 409).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 16) {
                    Button("Cancel", role: .cancel, action: onCancel)
                        .buttonStyle(.bordered)
                    Button("Confirm Approve-Release", action: onConfirm)
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding()
            .navigationTitle("Approve Release")
        }
    }
}
