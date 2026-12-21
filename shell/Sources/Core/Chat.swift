import Foundation

/// Outcome emitted when `/api/chat` polling reaches a terminal state (`state != "running"`).
struct ChatOutcome: Equatable, Sendable {
    let jobID: String
    let state: String
    let session: String?
    let conversation: String?
    let agent: String?
    let model: String?
    let error: String?
    let fullText: String
    let chunkCount: Int
    let totalMs: Int
    let timeToFirstChunkMs: Int?
}

/// Stream event yielded by `ChatClient.send(...)` while polling `/api/chat/<job>?from=<next>`.
enum ChatStreamEvent: Equatable, Sendable {
    case started(jobID: String)
    case chunk(text: String, isLive: Bool)
    case event(JSONValue)
    case done(ChatOutcome)
}

/// Client for `/api/chat` matching `form/web/talk.js`:
/// - `POST /api/chat` with `{"message": ..., "project": ..., "session": ...}` -> `{"id": "<job>"}`
/// - `GET /api/chat/<job>?from=<next>` starting at `from=1`, polling every 700 ms while `state == "running"`
///   (and retrying after 1500 ms on transient poll errors), stopping when `state != "running"`.
final class ChatClient: @unchecked Sendable {
    private let engine: Engine
    private let pollIntervalNs: UInt64 = 700_000_000
    private let retryIntervalNs: UInt64 = 1_500_000_000
    private let maxConsecutivePollErrors = 5

    init(engine: Engine) {
        self.engine = engine
    }

    func send(
        message: String,
        project: String? = nil,
        session: String? = nil
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let worker = Task {
                do {
                    try await self.runSend(
                        message: message,
                        project: project,
                        session: session,
                        continuation: continuation
                    )
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }

    private func runSend(
        message: String,
        project: String?,
        session: String?,
        continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
    ) async throws {
        let start = Date()
        var payload: [String: JSONValue] = ["message": .string(message)]
        if let project, !project.isEmpty {
            payload["project"] = .string(project)
        }
        if let session, !session.isEmpty {
            payload["session"] = .string(session)
        }

        let bodyData = try JSONEncoder().encode(payload)
        ProbeLog.shared.log("chat", "POST /api/chat (chars=\(message.count))")
        let startResp: StartResponse = try await engine.request("/api/chat", method: "POST", body: bodyData)
        let jobID = startResp.id
        continuation.yield(.started(jobID: jobID))

        var nextCursor = 1
        var consecutiveErrors = 0
        var chunkCount = 0
        var firstChunkMs: Int?
        var accumulatedChunks: [String] = []
        var lastLiveText = ""
        var latestSession = session
        var latestConversation: String?
        var latestAgent: String?
        var latestModel: String?

        while !Task.isCancelled {
            let pollPath = "/api/chat/\(jobID)?from=\(nextCursor)"
            let poll: PollResponse
            do {
                poll = try await engine.request(pollPath)
                consecutiveErrors = 0
            } catch {
                consecutiveErrors += 1
                ProbeLog.shared.log("chat", "Poll \(pollPath) error #\(consecutiveErrors): \(error.localizedDescription)")
                if consecutiveErrors >= maxConsecutivePollErrors {
                    throw error
                }
                try await Task.sleep(nanoseconds: retryIntervalNs)
                continue
            }

            if let s = poll.session, !s.isEmpty { latestSession = s }
            if let c = poll.conversation, !c.isEmpty { latestConversation = c }
            if let a = poll.agent, !a.isEmpty { latestAgent = a }
            if let m = poll.model, !m.isEmpty { latestModel = m }

            for ev in poll.events {
                if case .object(let obj) = ev {
                    let eventType = obj["t"]?.stringValue ?? ""
                    if eventType == "start" {
                        continue
                    }
                    continuation.yield(.event(ev))
                    if eventType == "text", let text = obj["text"]?.stringValue, !text.isEmpty {
                        chunkCount += 1
                        if firstChunkMs == nil {
                            firstChunkMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
                        }
                        accumulatedChunks.append(text)
                        continuation.yield(.chunk(text: text, isLive: false))
                    }
                } else {
                    continuation.yield(.event(ev))
                }
            }

            if let liveObj = poll.live?.objectValue,
               liveObj["kind"]?.stringValue == "text",
               let liveText = liveObj["text"]?.stringValue,
               !liveText.isEmpty,
               liveText != lastLiveText {
                let delta: String
                if liveText.hasPrefix(lastLiveText) {
                    delta = String(liveText.dropFirst(lastLiveText.count))
                } else {
                    delta = liveText
                }
                lastLiveText = liveText
                if !delta.isEmpty {
                    chunkCount += 1
                    if firstChunkMs == nil {
                        firstChunkMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
                    }
                    continuation.yield(.chunk(text: delta, isLive: true))
                }
            }

            nextCursor = poll.next

            if poll.state != "running" {
                let totalMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
                let fullText: String
                if !accumulatedChunks.isEmpty {
                    fullText = accumulatedChunks.joined(separator: "\n\n")
                } else {
                    fullText = lastLiveText
                }
                let outcome = ChatOutcome(
                    jobID: jobID,
                    state: poll.state,
                    session: latestSession,
                    conversation: latestConversation,
                    agent: latestAgent,
                    model: latestModel,
                    error: poll.error,
                    fullText: fullText,
                    chunkCount: chunkCount,
                    totalMs: totalMs,
                    timeToFirstChunkMs: firstChunkMs
                )
                ProbeLog.shared.log(
                    "chat",
                    "Chat \(jobID) ended state=\(poll.state) chunks=\(chunkCount) total_ms=\(totalMs)"
                )
                continuation.yield(.done(outcome))
                continuation.finish()
                return
            }

            try await Task.sleep(nanoseconds: pollIntervalNs)
        }

        throw CancellationError()
    }

    private struct StartResponse: Decodable {
        let id: String
    }

    private struct PollResponse: Decodable {
        let id: String?
        let state: String
        let session: String?
        let conversation: String?
        let agent: String?
        let model: String?
        let events: [JSONValue]
        let next: Int
        let error: String?
        let live: JSONValue?
    }
}

private extension JSONValue {
    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}
