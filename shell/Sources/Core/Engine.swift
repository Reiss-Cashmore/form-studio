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
