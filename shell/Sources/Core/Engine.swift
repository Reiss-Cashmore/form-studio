import CryptoKit
import Foundation
import Security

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
    private static let anchorCheckLock = NSLock()
    private static var loggedAnchorAvailability = false
    private static let caddyRootSubject = "Caddy Local Authority - 2026 ECC Root"

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        transactionMetrics =
            metrics.transactionMetrics.last(where: { $0.resourceFetchType == .networkLoad })
            ?? metrics.transactionMetrics.last
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        defer { completionHandler(.performDefaultHandling, nil) }

        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return
        }

        Self.logAnchorSupportOnce()

        let host = challenge.protectionSpace.host
        var cfError: CFError?
        let evaluatedTrusted = SecTrustEvaluateWithError(trust, &cfError)
        let evalErrorDesc = (cfError as Error?)?.localizedDescription

        let trustResultSummary = Self.describeTrustResult(trust)
        let policySummary = Self.describePolicies(trust, challengeHost: host)
        let chainSummaries = Self.describeChain(trust)

        let chainLine = chainSummaries.map { cert in
            "[\(cert.index)] subj=\"\(cert.subject)\" serial=\(cert.serialHex) sha256=\(cert.sha256Hex.prefix(12))"
        }.joined(separator: " | ")

        let caddyInChain = chainSummaries.contains { $0.subject.contains(Self.caddyRootSubject) }
        let summary = "host=\(host) trusted=\(evaluatedTrusted) err=\(evalErrorDesc ?? "none") result=\(trustResultSummary ?? "none") policy=\(policySummary ?? "unknown") caddyInChain=\(caddyInChain) chain=[\(chainLine)]"

        ProbeLog.shared.log("tls", "ServerTrust challenge: \(summary)")
        ProbeLog.shared.recordTLSChallenge(
            TLSTrustChallengeRecord(
                timestamp: Date(),
                host: host,
                evaluatedTrusted: evaluatedTrusted,
                evaluationError: evalErrorDesc,
                trustResultSummary: trustResultSummary,
                policySummary: policySummary,
                chain: chainSummaries
            ),
            failureSummary: evaluatedTrusted ? nil : summary
        )
    }

    private static func logAnchorSupportOnce() {
        anchorCheckLock.lock()
        let shouldLog = !loggedAnchorAvailability
        loggedAnchorAvailability = true
        anchorCheckLock.unlock()
        if shouldLog {
            ProbeLog.shared.log(
                "tls",
                "Anchor check: SecTrustCopyAnchorCertificates is macOS-only (unavailable on iOS 17); evaluating '\(caddyRootSubject)' via SecTrustEvaluateWithError."
            )
        }
    }

    private static func describeTrustResult(_ trust: SecTrust) -> String? {
        guard let dict = SecTrustCopyResult(trust) as? [String: Any] else {
            return nil
        }
        var parts: [String] = []
        if let val = dict[kSecTrustResultValue as String] {
            parts.append("value=\(val)")
        }
        if let details = dict["TrustResultDetails"] as? [[String: Any]], !details.isEmpty {
            let detailText = details.map { item in
                item.keys.sorted().compactMap { k in
                    item[k].map { "\(k)=\($0)" }
                }.joined(separator: ",")
            }.joined(separator: ";")
            parts.append("details=[\(detailText)]")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private static func describePolicies(_ trust: SecTrust, challengeHost: String) -> String? {
        var policiesRef: CFArray?
        let status = SecTrustCopyPolicies(trust, &policiesRef)
        guard status == errSecSuccess, let policies = policiesRef as? [SecPolicy] else {
            return nil
        }
        let descriptions = policies.compactMap { policy -> String? in
            guard let props = SecPolicyCopyProperties(policy) as? [String: Any] else {
                return nil
            }
            let name = props[kSecPolicyName as String] as? String ?? "policy"
            let server = props[kSecPolicyClient as String].map { "client=\($0)" } ?? "server"
            return "\(name)(\(server), host=\(challengeHost))"
        }
        return descriptions.isEmpty ? nil : descriptions.joined(separator: ", ")
    }

    private static func describeChain(_ trust: SecTrust) -> [TLSCertificateSummary] {
        guard let certs = SecTrustCopyCertificateChain(trust) as? [SecCertificate] else {
            return []
        }
        return certs.enumerated().map { idx, cert in
            let subject = (SecCertificateCopySubjectSummary(cert) as String?) ?? "<unknown>"
            var serialErr: Unmanaged<CFError>?
            let serialData = SecCertificateCopySerialNumberData(cert, &serialErr) as Data?
            serialErr?.release()
            let serialHex = serialData.map { $0.map { String(format: "%02x", $0) }.joined() } ?? "unknown"
            let derData = SecCertificateCopyData(cert) as Data
            let digest = SHA256.hash(data: derData)
            let sha256Hex = digest.map { String(format: "%02x", $0) }.joined()
            return TLSCertificateSummary(
                index: idx,
                subject: subject,
                serialHex: serialHex,
                sha256Hex: sha256Hex,
                isAnchor: nil
            )
        }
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
        let safeURL = Self.redactedURLString(url)
        do {
            let (data, response) = try await session.data(for: req, delegate: collector)
            guard let http = response as? HTTPURLResponse else {
                ProbeLog.shared.log("net", "\(method) \(safeURL) -> non-HTTP response")
                throw FormEngineError.nonHTTPResponse
            }
            let metrics = collector.transactionMetrics
            let proto = metrics?.networkProtocolName ?? "unknown"
            let reused = metrics?.isReusedConnection ?? false
            let remote = metrics?.remoteAddress ?? "unknown"
            let local = metrics?.localAddress ?? "unknown"
            let negotiationMs: String
            if let s = metrics?.secureConnectionStartDate, let e = metrics?.secureConnectionEndDate {
                negotiationMs = String(format: "%.2f", max(0, e.timeIntervalSince(s) * 1000))
            } else {
                negotiationMs = "n/a"
            }
            let altSvc = http.value(forHTTPHeaderField: "Alt-Svc")
            let host = url.host ?? ""
            ProbeLog.shared.recordNetworkObservation(
                host: host,
                protocolName: metrics?.networkProtocolName,
                remoteAddress: metrics?.remoteAddress,
                localAddress: metrics?.localAddress,
                altSvc: altSvc
            )
            let altSvcNote = altSvc.map { " alt-svc=\($0)" } ?? ""
            ProbeLog.shared.log(
                "net",
                "\(method) \(safeURL) -> \(http.statusCode) (\(data.count) B) proto=\(proto) reused=\(reused) remote=\(remote) local=\(local) tls_ms=\(negotiationMs)\(altSvcNote)"
            )
            return EngineResponse(data: data, response: http, metrics: metrics)
        } catch {
            let nsError = error as NSError
            let userInfoDesc = Self.redactedUserInfoDescription(nsError)
            ProbeLog.shared.log(
                "net",
                "\(method) \(safeURL) FAILED domain=\(nsError.domain) code=\(nsError.code) desc=\(nsError.localizedDescription) userInfo=\(userInfoDesc)"
            )
            throw error
        }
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
        let decoded: JSONValue = try await request("/api/studio")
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

    static func redactedURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        if let items = components.queryItems, !items.isEmpty {
            components.queryItems = items.map { item in
                if item.name.lowercased() == "token" {
                    return URLQueryItem(name: item.name, value: "REDACTED")
                }
                return item
            }
        }
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    static func redactedUserInfoDescription(_ nsError: NSError) -> String {
        var parts: [String] = []
        for key in nsError.userInfo.keys.sorted() {
            let value = nsError.userInfo[key]
            if let urlVal = value as? URL {
                parts.append("\(key)=\(redactedURLString(urlVal))")
            } else if let strVal = value as? String {
                let redacted = strVal.replacingOccurrences(
                    of: "token=[^&\\s]+",
                    with: "token=REDACTED",
                    options: .regularExpression
                )
                parts.append("\(key)=\(redacted)")
            } else if let subErr = value as? NSError {
                parts.append("\(key)={\(subErr.domain):\(subErr.code) \(subErr.localizedDescription)}")
            } else if let val = value {
                parts.append("\(key)=\(String(describing: val))")
            }
        }
        return "[\(parts.joined(separator: ", "))]"
    }
}
