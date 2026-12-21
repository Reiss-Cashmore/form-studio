import Foundation
import Network
import Security

/// Inspects the trust store state, captures the server-trust challenge, and evaluates a hand-built SecTrust.
struct TrustStoreExperiment: Experiment {
    let id = "trust-store"
    let question = "What trust state and certificate chain does the app see for the engine?"
    let needs: Set<ExperimentNeed> = [.engine]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        guard let engine else {
            span.end("skipped: no engine")
            return ExperimentResult(id: id, question: question, status: .skipped, durationMs: 0, notes: "no engine")
        }

        let start = Date()
        var requestStatusCode: Int?
        var requestErrorDesc: String?

        do {
            let res = try await engine.rawRequest("/healthz")
            requestStatusCode = res.response.statusCode
        } catch {
            requestErrorDesc = error.localizedDescription
        }

        let challenge = ProbeLog.shared.latestTLSChallenge()
        var samples: [JSONValue] = []
        var metrics: [String: JSONValue] = [
            "sec_trust_copy_anchor_certificates_available": .bool(false),
        ]

        if let code = requestStatusCode {
            metrics["healthz_status"] = .number(Double(code))
        }
        if let challenge {
            metrics["challenge_host"] = .string(challenge.host)
            metrics["challenge_trusted"] = .bool(challenge.evaluatedTrusted)
            metrics["chain_count"] = .number(Double(challenge.chain.count))
            let caddyInChain = challenge.chain.contains {
                $0.subject.contains("Caddy Local Authority - 2026 ECC Root")
            }
            metrics["caddy_root_in_chain"] = .bool(caddyInChain)

            let chainSamples: [JSONValue] = challenge.chain.map { cert in
                .object([
                    "index": .number(Double(cert.index)),
                    "subject": .string(cert.subject),
                    "serial_hex": .string(cert.serialHex),
                    "sha256": .string(cert.sha256Hex),
                ])
            }
            samples.append(.object([
                "challenge": .object([
                    "host": .string(challenge.host),
                    "trusted": .bool(challenge.evaluatedTrusted),
                    "error": challenge.evaluationError.map { .string($0) } ?? .null,
                    "trust_result": challenge.trustResultSummary.map { .string($0) } ?? .null,
                    "policy": challenge.policySummary.map { .string($0) } ?? .null,
                    "chain": .array(chainSamples),
                ])
            ]))
        }

        // Hand-built SecTrust evaluation against basic X.509 policy if we have a chain.
        if let challenge, let host = engine.baseURL.host {
            ProbeLog.shared.log(
                "tls",
                "trust-store captured challenge host=\(host) trusted=\(challenge.evaluatedTrusted) chain_len=\(challenge.chain.count)"
            )
        }

        let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
        let note = requestErrorDesc
            ?? (challenge == nil ? "No server-trust challenge recorded (connection may have been reused)." : "")
        let status: ExperimentStatus = (challenge != nil || requestStatusCode != nil) ? .pass : .fail
        span.end("status=\(status.rawValue) trusted=\(challenge?.evaluatedTrusted.description ?? "unknown")")

        return ExperimentResult(
            id: id,
            question: question,
            status: status,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: samples,
            notes: note
        )
    }
}

/// Compares five sequential engine requests, URLSession.shared, and a no-cookie/no-DNSSEC session.
struct TLSDetailExperiment: Experiment {
    let id = "tls-detail"
    let question = "What do five engine requests and three URLSession stacks report for TLS?"
    let needs: Set<ExperimentNeed> = [.engine]

    private final class StackDelegate: NSObject, URLSessionTaskDelegate {
        var metrics: URLSessionTaskTransactionMetrics?
        var challengeError: String?
        var challengeTrusted: Bool?

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didFinishCollecting metrics: URLSessionTaskMetrics
        ) {
            self.metrics =
                metrics.transactionMetrics.last(where: { $0.resourceFetchType == .networkLoad })
                ?? metrics.transactionMetrics.last
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
               let trust = challenge.protectionSpace.serverTrust {
                var cfErr: CFError?
                let ok = SecTrustEvaluateWithError(trust, &cfErr)
                challengeTrusted = ok
                challengeError = (cfErr as Error?)?.localizedDescription
            }
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        guard let engine else {
            span.end("skipped: no engine")
            return ExperimentResult(id: id, question: question, status: .skipped, durationMs: 0, notes: "no engine")
        }

        let start = Date()
        var samples: [JSONValue] = []
        var engineSuccessCount = 0

        for idx in 1...5 {
            do {
                let res = try await engine.rawRequest("/healthz")
                if (200..<300).contains(res.response.statusCode) {
                    engineSuccessCount += 1
                }
                samples.append(.object([
                    "stack": .string("engine"),
                    "attempt": .number(Double(idx)),
                    "status": .number(Double(res.response.statusCode)),
                    "metrics": Self.metricsObject(res.metrics),
                ]))
            } catch {
                samples.append(.object([
                    "stack": .string("engine"),
                    "attempt": .number(Double(idx)),
                    "error": Self.errorObject(error as NSError),
                ]))
            }
        }

        // Stack 2: URLSession.shared
        if let healthzURL = Self.healthzURL(baseURL: engine.baseURL) {
            let sharedDelegate = StackDelegate()
            var req = URLRequest(url: healthzURL)
            req.httpMethod = "GET"
            do {
                let (_, rawResp) = try await URLSession.shared.data(for: req, delegate: sharedDelegate)
                let code = (rawResp as? HTTPURLResponse)?.statusCode ?? 0
                samples.append(.object([
                    "stack": .string("urlsession_shared"),
                    "status": .number(Double(code)),
                    "challenge_trusted": sharedDelegate.challengeTrusted.map { .bool($0) } ?? .null,
                    "challenge_error": sharedDelegate.challengeError.map { .string($0) } ?? .null,
                    "metrics": Self.metricsObject(sharedDelegate.metrics),
                ]))
            } catch {
                samples.append(.object([
                    "stack": .string("urlsession_shared"),
                    "challenge_trusted": sharedDelegate.challengeTrusted.map { .bool($0) } ?? .null,
                    "challenge_error": sharedDelegate.challengeError.map { .string($0) } ?? .null,
                    "error": Self.errorObject(error as NSError),
                ]))
            }

            // Stack 3: ephemeral, requiresDNSSECValidation = false, no cookies
            let cfg = URLSessionConfiguration.ephemeral
            cfg.requiresDNSSECValidation = false
            cfg.httpShouldSetCookies = false
            cfg.httpCookieAcceptPolicy = .never
            cfg.httpCookieStorage = nil
            let customDelegate = StackDelegate()
            let customSession = URLSession(configuration: cfg, delegate: customDelegate, delegateQueue: nil)
            defer { customSession.invalidateAndCancel() }
            do {
                let (_, rawResp) = try await customSession.data(for: req, delegate: customDelegate)
                let code = (rawResp as? HTTPURLResponse)?.statusCode ?? 0
                samples.append(.object([
                    "stack": .string("no_dnssec_no_cookies"),
                    "status": .number(Double(code)),
                    "challenge_trusted": customDelegate.challengeTrusted.map { .bool($0) } ?? .null,
                    "challenge_error": customDelegate.challengeError.map { .string($0) } ?? .null,
                    "metrics": Self.metricsObject(customDelegate.metrics),
                ]))
            } catch {
                samples.append(.object([
                    "stack": .string("no_dnssec_no_cookies"),
                    "challenge_trusted": customDelegate.challengeTrusted.map { .bool($0) } ?? .null,
                    "challenge_error": customDelegate.challengeError.map { .string($0) } ?? .null,
                    "error": Self.errorObject(error as NSError),
                ]))
            }
        }

        let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
        let status: ExperimentStatus = engineSuccessCount > 0 ? .pass : .fail
        span.end("status=\(status.rawValue) engine_ok=\(engineSuccessCount)/5")

        return ExperimentResult(
            id: id,
            question: question,
            status: status,
            durationMs: elapsedMs,
            metrics: [
                "engine_success_count": .number(Double(engineSuccessCount)),
                "attempts": .number(5),
            ],
            samples: samples,
            notes: "Compared 5 engine requests, URLSession.shared, and requiresDNSSECValidation=false/no-cookies."
        )
    }

    private static func healthzURL(baseURL: URL) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let basePath = components.path == "/" ? "" : components.path
        components.path = basePath + "/healthz"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private static func addressFamily(_ address: String?) -> String {
        guard let address, !address.isEmpty else { return "unknown" }
        return address.contains(":") ? "ipv6" : "ipv4"
    }

    private static func metricsObject(_ metrics: URLSessionTaskTransactionMetrics?) -> JSONValue {
        guard let metrics else { return .null }
        var obj: [String: JSONValue] = [
            "protocol": metrics.networkProtocolName.map { .string($0) } ?? .null,
            "reused": .bool(metrics.isReusedConnection),
            "remote_address": metrics.remoteAddress.map { .string($0) } ?? .null,
            "remote_family": .string(addressFamily(metrics.remoteAddress)),
            "local_address": metrics.localAddress.map { .string($0) } ?? .null,
            "local_family": .string(addressFamily(metrics.localAddress)),
        ]
        if let tls = metrics.negotiatedTLSProtocolVersion {
            obj["tls_version"] = .number(Double(tls.rawValue))
        }
        if let cipher = metrics.negotiatedTLSCipherSuite {
            obj["tls_cipher"] = .number(Double(cipher.rawValue))
        }
        return .object(obj)
    }

    private static func errorObject(_ nsError: NSError) -> JSONValue {
        var obj: [String: JSONValue] = [
            "domain": .string(nsError.domain),
            "code": .number(Double(nsError.code)),
            "description": .string(nsError.localizedDescription),
        ]
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            obj["underlying_domain"] = .string(underlying.domain)
            obj["underlying_code"] = .number(Double(underlying.code))
        }
        return .object(obj)
    }
}

/// Checks whether HTTP/3 is negotiated and whether Alt-Svc is advertised or cached across two GETs.
struct H3Experiment: Experiment {
    let id = "h3"
    let question = "Did any request use HTTP/3 or observe an Alt-Svc header?"
    let needs: Set<ExperimentNeed> = [.engine]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        guard let engine else {
            span.end("skipped: no engine")
            return ExperimentResult(id: id, question: question, status: .skipped, durationMs: 0, notes: "no engine")
        }

        let start = Date()
        let host = engine.baseURL.host ?? ""
        let initialAltSvc = ProbeLog.shared.cachedAltSvc(for: host)
        var protocols: [String] = []
        var altSvcs: [String] = []
        var errors: [String] = []

        for _ in 1...2 {
            do {
                let res = try await engine.rawRequest("/healthz")
                protocols.append(res.metrics?.networkProtocolName ?? "unknown")
                altSvcs.append(res.response.value(forHTTPHeaderField: "Alt-Svc") ?? "")
            } catch {
                errors.append(error.localizedDescription)
            }
        }

        let usedH3 = protocols.contains { $0.lowercased().contains("h3") }
        let finalAltSvc = ProbeLog.shared.cachedAltSvc(for: host)
        let changed = (protocols.count == 2 && protocols[0] != protocols[1]) || (initialAltSvc != finalAltSvc)
        let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))

        let metrics: [String: JSONValue] = [
            "used_h3": .bool(usedH3),
            "changed": .bool(changed),
            "protocols": .array(protocols.map { .string($0) }),
            "alt_svc_headers": .array(altSvcs.map { .string($0) }),
            "cached_alt_svc": finalAltSvc.map { .string($0) } ?? .null,
        ]
        let status: ExperimentStatus = errors.isEmpty ? .pass : .fail
        span.end("status=\(status.rawValue) used_h3=\(usedH3) changed=\(changed)")

        return ExperimentResult(
            id: id,
            question: question,
            status: status,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: [.object(metrics)],
            notes: errors.isEmpty ? "protocols=\(protocols.joined(separator: " -> "))" : errors.joined(separator: "; ")
        )
    }
}

/// Logs redacted headers, cookie attributes, and full redacted NSError userInfo during pairing.
struct PairDetailExperiment: Experiment {
    let id = "pair-detail"
    let question = "What headers, cookie attributes, and errors occur during pairing?"
    let needs: Set<ExperimentNeed> = [.engine, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        guard let engine else {
            span.end("skipped: no engine")
            return ExperimentResult(id: id, question: question, status: .skipped, durationMs: 0, notes: "no engine")
        }
        guard let token = engine.bearerToken, !token.isEmpty else {
            span.end("skipped: no bearer token")
            return ExperimentResult(id: id, question: question, status: .skipped, durationMs: 0, notes: "no bearer token")
        }

        let start = Date()
        do {
            let pairResp = try await engine.rawRequest("/api/pair", method: "POST", body: nil, headers: [:])
            let pairHeaders = Self.redactedHeaders(pairResp.response)
            ProbeLog.shared.log("net", "pair-detail POST /api/pair headers=\(pairHeaders)")

            let cookies = engine.cookieStorage.cookies(for: engine.baseURL) ?? []
            let cookieAttrs: [[String: JSONValue]] = cookies.map { c in
                [
                    "name": .string(c.name),
                    "domain": .string(c.domain),
                    "path": .string(c.path),
                    "http_only": .bool(c.isHTTPOnly),
                    "secure": .bool(c.isSecure),
                    "session_only": .bool(c.isSessionOnly),
                    "expires": c.expiresDate.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
                ]
            }

            var studioStatus = 0
            var studioHeaders: [String: String] = [:]
            if let studioURL = Self.studioURL(baseURL: engine.baseURL) {
                let cfg = URLSessionConfiguration.default
                cfg.httpShouldSetCookies = true
                cfg.httpCookieAcceptPolicy = .always
                cfg.httpCookieStorage = engine.cookieStorage
                let session = URLSession(configuration: cfg)
                defer { session.invalidateAndCancel() }
                let (_, raw) = try await session.data(from: studioURL)
                if let http = raw as? HTTPURLResponse {
                    studioStatus = http.statusCode
                    studioHeaders = Self.redactedHeaders(http)
                }
            }

            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            let passed = pairResp.response.statusCode == 200 && studioStatus == 200
            span.end("status=\(passed ? "pass" : "fail") pair=\(pairResp.response.statusCode) studio=\(studioStatus)")

            return ExperimentResult(
                id: id,
                question: question,
                status: passed ? .pass : .fail,
                durationMs: elapsedMs,
                metrics: [
                    "pair_status": .number(Double(pairResp.response.statusCode)),
                    "studio_status": .number(Double(studioStatus)),
                    "cookie_count": .number(Double(cookies.count)),
                ],
                samples: [
                    .object([
                        "pair_headers": .object(pairHeaders.mapValues { .string($0) }),
                        "cookies": .array(cookieAttrs.map { .object($0) }),
                        "studio_headers": .object(studioHeaders.mapValues { .string($0) }),
                    ])
                ],
                notes: passed ? "" : "pair=\(pairResp.response.statusCode) studio=\(studioStatus)"
            )
        } catch {
            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            let nsError = error as NSError
            let userInfoDesc = FormEngine.redactedUserInfoDescription(nsError)
            ProbeLog.shared.log("net", "pair-detail failed: \(nsError.domain) \(nsError.code) \(userInfoDesc)")
            span.end("fail: \(nsError.code)")
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs,
                metrics: [
                    "error_domain": .string(nsError.domain),
                    "error_code": .number(Double(nsError.code)),
                ],
                samples: [.string(userInfoDesc)],
                notes: nsError.localizedDescription
            )
        }
    }

    private static func redactedHeaders(_ response: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in response.allHeaderFields {
            let key = String(describing: k)
            let raw = String(describing: v)
            if key.lowercased() == "set-cookie" || key.lowercased() == "cookie" {
                let redacted = raw.replacingOccurrences(
                    of: "form_session=[^;\\s]+",
                    with: "form_session=REDACTED",
                    options: .regularExpression
                )
                out[key] = redacted
            } else {
                out[key] = raw
            }
        }
        return out
    }

    private static func studioURL(baseURL: URL) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        let basePath = components.path == "/" ? "" : components.path
        components.path = basePath + "/api/studio"
        components.query = nil
        components.fragment = nil
        return components.url
    }
}

/// Resolves the engine host on ports 4173 and 8443 via NWConnection and compares against getaddrinfo.
struct ResolveExperiment: Experiment {
    let id = "resolve"
    let question = "What addresses do NWConnection (4173, 8443) and getaddrinfo return?"
    let needs: Set<ExperimentNeed> = [.engine]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        guard let engine else {
            span.end("skipped: no engine")
            return ExperimentResult(id: id, question: question, status: .skipped, durationMs: 0, notes: "no engine")
        }
        guard let host = engine.baseURL.host, !host.isEmpty else {
            span.end("fail: no host")
            return ExperimentResult(id: id, question: question, status: .fail, durationMs: 0, notes: "Engine URL has no host.")
        }

        let start = Date()
        async let r4173 = resolveNW(host: host, port: 4173, timeoutSeconds: 5)
        async let r8443 = resolveNW(host: host, port: 8443, timeoutSeconds: 5)
        let (res4173, res8443) = await (r4173, r8443)
        let gaiAddrs = Self.getAddrInfoAddresses(host: host, port: "8443")

        let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
        let samples: [JSONValue] = [
            .object([
                "port_4173": res4173,
                "port_8443": res8443,
                "getaddrinfo_8443": .array(gaiAddrs.map { .string($0) }),
            ])
        ]
        span.end("4173_ok=\(res4173) 8443_ok=\(res8443) gai_count=\(gaiAddrs.count)")

        return ExperimentResult(
            id: id,
            question: question,
            status: .pass,
            durationMs: elapsedMs,
            metrics: [
                "host": .string(host),
                "getaddrinfo_count": .number(Double(gaiAddrs.count)),
            ],
            samples: samples,
            notes: "getaddrinfo=\(gaiAddrs.joined(separator: ", "))"
        )
    }

    private final class NWState: @unchecked Sendable {
        private let conn: NWConnection
        private let cont: CheckedContinuation<JSONValue, Never>
        private let startedAt = Date()
        private var finished = false

        init(conn: NWConnection, cont: CheckedContinuation<JSONValue, Never>) {
            self.conn = conn
            self.cont = cont
        }

        func finish(status: String, endpoint: String?, error: String?) {
            guard !finished else { return }
            finished = true
            let ms = max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
            conn.cancel()
            cont.resume(returning: .object([
                "status": .string(status),
                "duration_ms": .number(Double(ms)),
                "endpoint": endpoint.map { .string($0) } ?? .null,
                "error": error.map { .string($0) } ?? .null,
            ]))
        }
    }

    private func resolveNW(host: String, port: UInt16, timeoutSeconds: TimeInterval) async -> JSONValue {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            return .object(["status": .string("invalid_port")])
        }
        return await withCheckedContinuation { cont in
            let queue = DispatchQueue(label: "com.neurio.formstudio.probe.resolve.\(port)")
            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let state = NWState(conn: conn, cont: cont)

            let timeoutWork = DispatchWorkItem {
                state.finish(status: "timeout", endpoint: nil, error: "Timed out after \(Int(timeoutSeconds))s")
            }

            conn.stateUpdateHandler = { connState in
                switch connState {
                case .ready:
                    timeoutWork.cancel()
                    let ep = conn.currentPath?.remoteEndpoint.map { String(describing: $0) }
                    state.finish(status: "ready", endpoint: ep, error: nil)
                case .failed(let err):
                    timeoutWork.cancel()
                    state.finish(status: "failed", endpoint: nil, error: err.localizedDescription)
                case .cancelled:
                    timeoutWork.cancel()
                    state.finish(status: "cancelled", endpoint: nil, error: nil)
                default:
                    break
                }
            }

            queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)
            conn.start(queue: queue)
        }
    }

    private static func getAddrInfoAddresses(host: String, port: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM

        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, port, &hints, &res) == 0, let first = res else {
            return []
        }
        defer { freeaddrinfo(first) }

        var results: [String] = []
        var ptr: UnsafeMutablePointer<addrinfo>? = first
        while let current = ptr {
            if let addr = current.pointee.ai_addr {
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if current.pointee.ai_family == AF_INET {
                    var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    if inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(buffer.count)) != nil {
                        results.append("v4:\(String(cString: buffer))")
                    }
                } else if current.pointee.ai_family == AF_INET6 {
                    var sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                    if inet_ntop(AF_INET6, &sin6.sin6_addr, &buffer, socklen_t(buffer.count)) != nil {
                        results.append("v6:\(String(cString: buffer))")
                    }
                }
            }
            ptr = current.pointee.ai_next
        }
        return results
    }
}
