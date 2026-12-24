import Combine
import Foundation

/// Progress snapshot emitted while uploading bytes to the Form Studio engine.
struct UploadProgress: Equatable, Sendable {
    let bytesSent: Int64
    let totalBytes: Int64

    var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesSent) / Double(totalBytes)))
    }
}

/// Handle allowing an in-flight upload to be cancelled explicitly.
final class UploadCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private weak var task: URLSessionUploadTask?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ task: URLSessionUploadTask) {
        lock.lock()
        let shouldCancel = cancelled
        self.task = task
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let activeTask = task
        lock.unlock()
        activeTask?.cancel()
    }
}

/// Result of a completed raw upload to the engine.
struct EngineUploadResult {
    let data: Data
    let response: HTTPURLResponse
    let bytesSent: Int64
    let durationMs: Int
}

/// Metadata for a file attached to a conversation via `POST /api/conversations/<id>/attach`.
struct ConversationAttachment: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let kind: String?
    let size: Int64?
    let file: String?
    let placed: String?
    let converted: String?
    let warning: String?
    let mesh: JSONValue?
    let source: JSONValue?
}

/// Response from `POST /api/conversations/<id>/attach`.
struct UploadAttachmentResponse: Codable, Equatable, Sendable {
    let attachments: [ConversationAttachment]
}

/// Tracks files opened via `.onOpenURL` (Files app, AirDrop, or document hand-off) for Phase 1 ingestion.
@MainActor
final class IncomingFileInbox: ObservableObject {
    @Published private(set) var pendingURLs: [URL] = []

    var latestURL: URL? {
        pendingURLs.last
    }

    func receive(_ url: URL) {
        if !pendingURLs.contains(url) {
            pendingURLs.append(url)
        }
        ProbeLog.shared.log("files", "Received incoming URL: \(url.lastPathComponent)")
    }

    func consumeLatest() -> URL? {
        guard !pendingURLs.isEmpty else { return nil }
        return pendingURLs.removeLast()
    }

    func remove(_ url: URL) {
        pendingURLs.removeAll { $0 == url }
    }
}

/// Raw `application/octet-stream` uploader matching `form/web/core.js`'s `upload(path, bytes, onProgress)`.
///
/// The web client posts raw bytes to `/api/conversations/<session>/attach?name=<encoded>` (or any `/api/...`
/// upload route) with `Content-Type: application/octet-stream` and `Authorization: Bearer <token>`.
final class EngineUploader {
    private let engine: Engine

    init(engine: Engine) {
        self.engine = engine
    }

    /// Uploads raw bytes to `path` (e.g. `/api/conversations/<id>/attach?name=file.png`), reporting
    /// `(bytesSent, totalBytes)` progress and supporting both `Task` cancellation and `cancellationToken`.
    func upload(
        to path: String,
        data: Data,
        cancellationToken: UploadCancellationToken? = nil,
        onProgress: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> EngineUploadResult {
        let url = try makeURL(for: path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if let bearer = engine.bearerToken, !bearer.isEmpty {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }

        let token = cancellationToken ?? UploadCancellationToken()
        let safeURL = FormEngine.redactedURLString(url)
        let startedAt = Date()
        ProbeLog.shared.log("upload", "POST \(safeURL) (\(data.count) B)")

        let config = URLSessionConfiguration.default
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        config.httpCookieStorage = engine.cookieStorage
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300

        let totalExpected = Int64(data.count)
        let delegate = UploadDelegate(totalExpected: totalExpected, onProgress: onProgress)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if token.isCancelled || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                delegate.setContinuation(continuation, startedAt: startedAt, safeURL: safeURL)
                let task = session.uploadTask(with: request, from: data)
                token.attach(task)
                task.resume()
            }
        } onCancel: {
            token.cancel()
        }
    }

    /// Convenience helper matching `form/web/talk.js`'s `attachFile`:
    /// `POST /api/conversations/<session>/attach?name=<url-encoded filename>`.
    func attachToConversation(
        sessionID: String,
        filename: String,
        data: Data,
        cancellationToken: UploadCancellationToken? = nil,
        onProgress: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> EngineUploadResult {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?")
        let encodedName = filename.addingPercentEncoding(withAllowedCharacters: allowed) ?? filename
        let path = "/api/conversations/\(sessionID)/attach?name=\(encodedName)"
        return try await upload(
            to: path,
            data: data,
            cancellationToken: cancellationToken,
            onProgress: onProgress
        )
    }

    private func makeURL(for path: String) throws -> URL {
        guard var components = URLComponents(url: engine.baseURL, resolvingAgainstBaseURL: false) else {
            throw FormEngineError.invalidURL(engine.baseURL.absoluteString)
        }
        let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(parts[0])
        let normalizedPath = rawPath.hasPrefix("/") ? rawPath : "/\(rawPath)"
        let basePath = components.path == "/" ? "" : components.path
        components.path = basePath + normalizedPath
        if parts.count == 2 {
            components.percentEncodedQuery = String(parts[1])
        }
        guard let url = components.url else {
            throw FormEngineError.invalidURL(path)
        }
        return url
    }
}

private final class UploadDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    private let lock = NSLock()
    private let totalExpected: Int64
    private let onProgress: (@Sendable (UploadProgress) -> Void)?
    private var continuation: CheckedContinuation<EngineUploadResult, Error>?
    private var startedAt = Date()
    private var safeURL = ""
    private var receivedData = Data()
    private var completed = false

    init(totalExpected: Int64, onProgress: (@Sendable (UploadProgress) -> Void)?) {
        self.totalExpected = totalExpected
        self.onProgress = onProgress
    }

    func setContinuation(
        _ continuation: CheckedContinuation<EngineUploadResult, Error>,
        startedAt: Date,
        safeURL: String
    ) {
        lock.lock()
        self.continuation = continuation
        self.startedAt = startedAt
        self.safeURL = safeURL
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let total = totalBytesExpectedToSend > 0 ? totalBytesExpectedToSend : totalExpected
        onProgress?(UploadProgress(bytesSent: totalBytesSent, totalBytes: total))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        receivedData.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !completed, let cont = continuation else {
            lock.unlock()
            return
        }
        completed = true
        continuation = nil
        let body = receivedData
        let start = startedAt
        let urlLabel = safeURL
        lock.unlock()

        let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))

        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                ProbeLog.shared.log("upload", "POST \(urlLabel) cancelled after \(elapsedMs) ms")
                cont.resume(throwing: CancellationError())
                return
            }
            ProbeLog.shared.log("upload", "POST \(urlLabel) FAILED: \(error.localizedDescription)")
            cont.resume(throwing: error)
            return
        }

        guard let http = task.response as? HTTPURLResponse else {
            cont.resume(throwing: FormEngineError.nonHTTPResponse)
            return
        }

        ProbeLog.shared.log("upload", "POST \(urlLabel) -> \(http.statusCode) (\(body.count) B, \(elapsedMs) ms)")
        guard (200..<300).contains(http.statusCode) else {
            let preview = String(data: body.prefix(256), encoding: .utf8) ?? ""
            cont.resume(throwing: FormEngineError.httpStatus(http.statusCode, preview))
            return
        }

        let sent = max(task.countOfBytesSent, totalExpected)
        cont.resume(returning: EngineUploadResult(
            data: body,
            response: http,
            bytesSent: sent,
            durationMs: elapsedMs
        ))
    }
}
