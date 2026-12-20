import Foundation

/// Raw HTTP response paired with optional URLSession transaction metrics.
struct EngineResponse {
    let data: Data
    let response: HTTPURLResponse
    let metrics: URLSessionTaskTransactionMetrics?
}

/// Measured file download from the engine.
struct EngineDownload {
    let data: Data
    let bytes: Int64
    let durationMs: Int
    let response: HTTPURLResponse
}

/// Contract between the probe harness / native client and the Form Studio engine (implemented in unit A1).
protocol Engine {
    var baseURL: URL { get }
    var bearerToken: String? { get }
    var cookieStorage: HTTPCookieStorage { get }

    func request<T: Decodable>(_ path: String, method: String, body: Data?) async throws -> T
    func rawRequest(
        _ path: String,
        method: String,
        body: Data?,
        headers: [String: String]
    ) async throws -> EngineResponse
    func download(_ path: String) async throws -> EngineDownload
    @discardableResult
    func postProbe(_ report: Report, name: String) async throws -> EngineResponse
    func listProjects() async throws -> [JSONValue]
}

extension Engine {
    func request<T: Decodable>(_ path: String) async throws -> T {
        try await request(path, method: "GET", body: nil)
    }

    func rawRequest(_ path: String) async throws -> EngineResponse {
        try await rawRequest(path, method: "GET", body: nil, headers: [:])
    }
}

enum FormEngineError: Error, LocalizedError {
    case invalidURL(String)
    case nonHTTPResponse
    case httpStatus(Int, String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let detail):
            return "Invalid engine URL: \(detail)"
        case .nonHTTPResponse:
            return "Response was not an HTTP response."
        case .httpStatus(let code, let preview):
            if preview.isEmpty {
                return "HTTP \(code)"
            }
            return "HTTP \(code): \(preview)"
        }
    }
}

private final class MetricsCollector: NSObject, URLSessionTaskDelegate {
    var transactionMetrics: URLSessionTaskTransactionMetrics?

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        transactionMetrics =
            metrics.transactionMetrics.last(where: { $0.resourceFetchType == .networkLoad })
            ?? metrics.transactionMetrics.last
    }
}

/// URLSession-backed implementation of Engine talking only to the user's configured Form Studio server.
final class FormEngine: Engine {
    let baseURL: URL
    let bearerToken: String?
    let cookieStorage: HTTPCookieStorage
    private let session: URLSession

    init(
        baseURL: URL,
        bearerToken: String? = nil,
        cookieStorage: HTTPCookieStorage = .shared
    ) {
        self.baseURL = baseURL
        if let bearerToken, !bearerToken.isEmpty {
            self.bearerToken = bearerToken
        } else {
            self.bearerToken = nil
        }
        self.cookieStorage = cookieStorage

        let config = URLSessionConfiguration.default
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        config.httpCookieStorage = cookieStorage
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        self.session = URLSession(configuration: config)
    }

    func request<T: Decodable>(_ path: String, method: String, body: Data?) async throws -> T {
        var headers: [String: String] = [:]
        if body != nil {
            headers["Content-Type"] = "application/json"
        }
        let res = try await rawRequest(path, method: method, body: body, headers: headers)
        guard (200..<300).contains(res.response.statusCode) else {
            let preview = String(data: res.data.prefix(256), encoding: .utf8) ?? ""
            throw FormEngineError.httpStatus(res.response.statusCode, preview)
        }
        return try JSONDecoder().decode(T.self, from: res.data)
    }

    func rawRequest(
        _ path: String,
        method: String,
        body: Data?,
        headers: [String: String]
    ) async throws -> EngineResponse {
        let url = try makeURL(for: path)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        for (key, value) in headers {
            req.setValue(value, forHTTPHeaderField: key)
        }
        if req.value(forHTTPHeaderField: "Authorization") == nil, let bearerToken {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }

        let collector = MetricsCollector()
        let (data, response) = try await session.data(for: req, delegate: collector)
        guard let http = response as? HTTPURLResponse else {
            throw FormEngineError.nonHTTPResponse
        }
        return EngineResponse(data: data, response: http, metrics: collector.transactionMetrics)
    }

    func download(_ path: String) async throws -> EngineDownload {
        let start = Date()
        let res = try await rawRequest(path, method: "GET", body: nil, headers: [:])
        let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
        guard (200..<300).contains(res.response.statusCode) else {
            let preview = String(data: res.data.prefix(256), encoding: .utf8) ?? ""
            throw FormEngineError.httpStatus(res.response.statusCode, preview)
        }
        return EngineDownload(
            data: res.data,
            bytes: Int64(res.data.count),
            durationMs: elapsedMs,
            response: res.response
        )
    }

    @discardableResult
    func postProbe(_ report: Report, name: String) async throws -> EngineResponse {
        let safeName = Self.sanitizedProbeName(name)
        let data = try report.jsonData(prettyPrinted: false)
        return try await rawRequest(
            "/api/probe/\(safeName)",
            method: "POST",
            body: data,
            headers: ["Content-Type": "application/json"]
        )
    }

    func listProjects() async throws -> [JSONValue] {
        let decoded: JSONValue = try await request("/api/projects")
        switch decoded {
        case .array(let items):
            return items
        case .object(let dict):
            if case .array(let items)? = dict["projects"] {
                return items
            }
            return []
        default:
            return []
        }
    }

    private func makeURL(for path: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw FormEngineError.invalidURL(baseURL.absoluteString)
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

    private static func sanitizedProbeName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let cleaned = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        let limited = String(cleaned.prefix(40))
        return limited.isEmpty ? "probe" : limited
    }
}
