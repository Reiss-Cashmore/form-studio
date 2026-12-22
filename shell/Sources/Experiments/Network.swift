import Foundation
import Network
import Security

/// Resolves the engine's host over NWConnection and notes whether the Local Network prompt appeared.
struct DNSExperiment: Experiment {
    let id = "dns"
    let question = "Does a native app resolve formstudio.local?"
    let needs: Set<ExperimentNeed> = [.engine, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        var spanNote = "done"
        defer { span.end(spanNote) }
        guard let engine else {
            spanNote = "skipped: no engine"
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        let start = Date()
        guard let host = engine.baseURL.host, !host.isEmpty else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: 0,
                notes: "Engine URL has no host."
            )
        }

        let rawPort = engine.baseURL.port ?? 443
        guard let portNumber = UInt16(exactly: rawPort),
              let nwPort = NWEndpoint.Port(rawValue: portNumber) else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: 0,
                notes: "Invalid port \(rawPort)."
            )
        }

        let outcome = await resolve(host: host, port: nwPort, timeoutSeconds: 10)
        let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))

        var metrics: [String: JSONValue] = [
            "host": .string(host),
            "port": .number(Double(portNumber)),
        ]
        if let resolved = outcome.resolvedEndpoint {
            metrics["resolved_endpoint"] = .string(resolved)
        }
        if !outcome.interfaces.isEmpty {
            metrics["interfaces"] = .array(outcome.interfaces.map { .string($0) })
        }
        if let errorText = outcome.error {
            metrics["error"] = .string(errorText)
        }

        let handNote = "Owner to observe whether the Local Network prompt appeared (needs hand)."
        let notes = outcome.error.map { "\($0) — \(handNote)" } ?? handNote
        spanNote = "status=\(outcome.succeeded ? "pass" : "fail") endpoint=\(outcome.resolvedEndpoint ?? "none")"

        return ExperimentResult(
            id: id,
            question: question,
            status: outcome.succeeded ? .pass : .fail,
            durationMs: elapsedMs,
            metrics: metrics,
            samples: outcome.samples,
            notes: notes
        )
    }

    private struct ResolutionOutcome: Sendable {
        let succeeded: Bool
        let resolvedEndpoint: String?
        let interfaces: [String]
        let error: String?
        let samples: [JSONValue]
    }

    private final class ResolutionState: @unchecked Sendable {
        private let connection: NWConnection
        private let continuation: CheckedContinuation<ResolutionOutcome, Never>
        private var finished = false
        private var lastWaitingError: String?
        private var samples: [JSONValue] = []

        init(connection: NWConnection, continuation: CheckedContinuation<ResolutionOutcome, Never>) {
            self.connection = connection
            self.continuation = continuation
        }

        func recordWaiting(_ message: String) {
            lastWaitingError = message
            samples.append(.string("waiting: \(message)"))
        }

        func finishSuccess(endpoint: String?, interfaces: [String]) {
            if let endpoint {
                samples.append(.string("ready: \(endpoint)"))
            }
            finish(ResolutionOutcome(
                succeeded: true,
                resolvedEndpoint: endpoint,
                interfaces: interfaces,
                error: nil,
                samples: samples
            ))
        }

        func finishTimeout(seconds: TimeInterval) {
            let message = lastWaitingError ?? "Timed out after \(Int(seconds))s"
            samples.append(.string("timeout: \(message)"))
            finish(ResolutionOutcome(
                succeeded: false,
                resolvedEndpoint: nil,
                interfaces: [],
                error: message,
                samples: samples
            ))
        }

        func finishFailure(_ error: String?, prefix: String? = nil) {
            let message = error ?? lastWaitingError ?? "Connection cancelled"
            if let prefix {
                samples.append(.string("\(prefix): \(message)"))
            }
            finish(ResolutionOutcome(
                succeeded: false,
                resolvedEndpoint: nil,
                interfaces: [],
                error: message,
                samples: samples
            ))
        }

        private func finish(_ outcome: ResolutionOutcome) {
            guard !finished else { return }
            finished = true
            connection.cancel()
            continuation.resume(returning: outcome)
        }
    }

    private func resolve(host: String, port: NWEndpoint.Port, timeoutSeconds: TimeInterval) async -> ResolutionOutcome {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "com.neurio.formstudio.probe.dns")
            let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            let state = ResolutionState(connection: connection, continuation: continuation)

            let timeoutWork = DispatchWorkItem {
                state.finishTimeout(seconds: timeoutSeconds)
            }

            connection.stateUpdateHandler = { connState in
                switch connState {
                case .ready:
                    timeoutWork.cancel()
                    let path = connection.currentPath
                    let endpointString = path?.remoteEndpoint.map { Self.describeEndpoint($0) }
                    let interfaces = (path?.availableInterfaces ?? []).map { Self.describeInterface($0.type) }
                    state.finishSuccess(endpoint: endpointString, interfaces: interfaces)
                case .waiting(let error):
                    state.recordWaiting(error.localizedDescription)
                case .failed(let error):
                    timeoutWork.cancel()
                    state.finishFailure(error.localizedDescription, prefix: "failed")
                case .cancelled:
                    timeoutWork.cancel()
                    state.finishFailure(nil)
                default:
                    break
                }
            }

            queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)
            connection.start(queue: queue)
        }
    }

    private static func describeEndpoint(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, let port):
            return "\(String(describing: host)):\(port.rawValue)"
        default:
            return String(describing: endpoint)
        }
    }

    private static func describeInterface(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi:
            return "wifi"
        case .cellular:
            return "cellular"
        case .wiredEthernet:
            return "wiredEthernet"
        case .loopback:
            return "loopback"
        case .other:
            return "other"
        @unknown default:
            return "unknown"
        }
    }
}

/// Verifies TLS trust, ATS acceptance, negotiated protocol, TLS version, and TTFB via GET /healthz.
struct TLSExperiment: Experiment {
    let id = "tls"
    let question = "Is the private CA trusted, and does ATS accept it?"
    let needs: Set<ExperimentNeed> = [.engine]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        var spanNote = "done"
        defer { span.end(spanNote) }
        guard let engine else {
            spanNote = "skipped: no engine"
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        let start = Date()
        do {
            let response = try await engine.rawRequest("/healthz")
            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            let statusCode = response.response.statusCode

            var metrics: [String: JSONValue] = [
                "status_code": .number(Double(statusCode)),
            ]
            if let proto = response.metrics?.networkProtocolName {
                metrics["protocol"] = .string(proto)
            }
            if let tlsVersion = response.metrics?.negotiatedTLSProtocolVersion {
                metrics["tls_version"] = .string(Self.describeTLSVersion(tlsVersion))
            }
            if let reqStart = response.metrics?.requestStartDate,
               let respStart = response.metrics?.responseStartDate {
                let ttfbMs = max(0, respStart.timeIntervalSince(reqStart) * 1000.0)
                metrics["ttfb_ms"] = .number(ttfbMs)
            }

            let bodyText = String(data: response.data.prefix(2048), encoding: .utf8) ?? ""
            let samples: [JSONValue] = bodyText.isEmpty ? [] : [.string(bodyText)]
            let ok = (200..<300).contains(statusCode)
            spanNote = "status=\(ok ? "pass" : "fail") http=\(statusCode)"

            return ExperimentResult(
                id: id,
                question: question,
                status: ok ? .pass : .fail,
                durationMs: elapsedMs,
                metrics: metrics,
                samples: samples,
                notes: ok ? "" : "Unexpected HTTP status \(statusCode)"
            )
        } catch {
            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            let nsError = error as NSError
            let metrics: [String: JSONValue] = [
                "error_domain": .string(nsError.domain),
                "error_code": .number(Double(nsError.code)),
            ]
            let untrustedHint = (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorServerCertificateUntrusted)
                ? "Untrusted server certificate (-1202): install/trust the private CA on iPadOS."
                : nsError.localizedDescription
            spanNote = "fail: \(nsError.domain) \(nsError.code)"
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs,
                metrics: metrics,
                samples: [.string(nsError.localizedDescription)],
                notes: untrustedHint
            )
        }
    }

    private static func describeTLSVersion(_ version: tls_protocol_version_t) -> String {
        switch version {
        case .TLSv10:
            return "TLSv1.0"
        case .TLSv11:
            return "TLSv1.1"
        case .TLSv12:
            return "TLSv1.2"
        case .TLSv13:
            return "TLSv1.3"
        case .DTLSv10:
            return "DTLSv1.0"
        case .DTLSv12:
            return "DTLSv1.2"
        @unknown default:
            return "unknown(\(version.rawValue))"
        }
    }
}

/// Tests POST /api/pair, form_session cookie attributes, cookie-only /api/studio, and unauthenticated /api/studio.
struct PairExperiment: Experiment {
    let id = "pair"
    let question = "Does pairing work end to end?"
    let needs: Set<ExperimentNeed> = [.engine, .hand]

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        var spanNote = "done"
        defer { span.end(spanNote) }
        guard let engine else {
            spanNote = "skipped: no engine"
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }
        guard let token = engine.bearerToken, !token.isEmpty else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no bearer token"
            )
        }

        let start = Date()
        do {
            // Remove any prior form_session cookie so we observe a fresh Set-Cookie from /api/pair.
            if let existing = engine.cookieStorage.cookies(for: engine.baseURL) {
                for cookie in existing where cookie.name == "form_session" {
                    engine.cookieStorage.deleteCookie(cookie)
                }
            }

            let pairResponse = try await engine.rawRequest("/api/pair", method: "POST", body: nil, headers: [:])
            let pairStatus = pairResponse.response.statusCode

            let cookies = engine.cookieStorage.cookies(for: engine.baseURL) ?? []
            let sessionCookie = cookies.first(where: { $0.name == "form_session" })
            let isHTTPOnly = sessionCookie?.isHTTPOnly ?? false
            let isSecure = sessionCookie?.isSecure ?? false
            let hasExpiry = sessionCookie?.expiresDate != nil

            let studioURL = try studioEndpointURL(baseURL: engine.baseURL)

            // Cookie-only GET /api/studio (no Authorization header).
            let cookieConfig = URLSessionConfiguration.default
            cookieConfig.httpShouldSetCookies = true
            cookieConfig.httpCookieAcceptPolicy = .always
            cookieConfig.httpCookieStorage = engine.cookieStorage
            let cookieSession = URLSession(configuration: cookieConfig)
            let (_, cookieRawResp) = try await cookieSession.data(from: studioURL)
            let cookieStudioStatus = (cookieRawResp as? HTTPURLResponse)?.statusCode ?? 0

            // Unauthenticated GET /api/studio (no cookie, no Authorization header).
            let unauthConfig = URLSessionConfiguration.ephemeral
            unauthConfig.httpShouldSetCookies = false
            unauthConfig.httpCookieAcceptPolicy = .never
            unauthConfig.httpCookieStorage = nil
            let unauthSession = URLSession(configuration: unauthConfig)
            let (_, unauthRawResp) = try await unauthSession.data(from: studioURL)
            let unauthStudioStatus = (unauthRawResp as? HTTPURLResponse)?.statusCode ?? 0

            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            var metrics: [String: JSONValue] = [
                "pair_status": .number(Double(pairStatus)),
                "has_form_session_cookie": .bool(sessionCookie != nil),
                "cookie_http_only": .bool(isHTTPOnly),
                "cookie_secure": .bool(isSecure),
                "cookie_has_max_age_expiry": .bool(hasExpiry),
                "cookie_only_studio_status": .number(Double(cookieStudioStatus)),
                "unauth_studio_status": .number(Double(unauthStudioStatus)),
            ]
            if let expiresDate = sessionCookie?.expiresDate {
                metrics["cookie_expires_at"] = .string(ISO8601DateFormatter().string(from: expiresDate))
            }

            let passed =
                pairStatus == 200
                && sessionCookie != nil
                && isHTTPOnly
                && isSecure
                && hasExpiry
                && cookieStudioStatus == 200
                && unauthStudioStatus == 401

            var failures: [String] = []
            if pairStatus != 200 { failures.append("POST /api/pair -> \(pairStatus)") }
            if sessionCookie == nil { failures.append("form_session cookie missing") }
            if sessionCookie != nil && !isHTTPOnly { failures.append("cookie not HttpOnly") }
            if sessionCookie != nil && !isSecure { failures.append("cookie not Secure") }
            if sessionCookie != nil && !hasExpiry { failures.append("cookie has no Max-Age/Expires") }
            if cookieStudioStatus != 200 { failures.append("cookie-only /api/studio -> \(cookieStudioStatus)") }
            if unauthStudioStatus != 401 { failures.append("unauth /api/studio -> \(unauthStudioStatus)") }

            let pairPreview = String(data: pairResponse.data.prefix(512), encoding: .utf8) ?? ""
            let samples: [JSONValue] = pairPreview.isEmpty ? [] : [.string(pairPreview)]
            spanNote = "status=\(passed ? "pass" : "fail") pair=\(pairStatus) studio=\(cookieStudioStatus)"

            return ExperimentResult(
                id: id,
                question: question,
                status: passed ? .pass : .fail,
                durationMs: elapsedMs,
                metrics: metrics,
                samples: samples,
                notes: failures.joined(separator: "; ")
            )
        } catch {
            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            let nsError = error as NSError
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs,
                metrics: [
                    "error_domain": .string(nsError.domain),
                    "error_code": .number(Double(nsError.code)),
                ],
                samples: [.string(nsError.localizedDescription)],
                notes: nsError.localizedDescription
            )
        }
    }

    private func studioEndpointURL(baseURL: URL) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw FormEngineError.invalidURL(baseURL.absoluteString)
        }
        let basePath = components.path == "/" ? "" : components.path
        components.path = basePath + "/api/studio"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw FormEngineError.invalidURL("/api/studio")
        }
        return url
    }
}

/// Writes a probe token to the Keychain, reads it back, and verifies persistence across launches.
struct KeychainExperiment: Experiment {
    let id = "keychain"
    let question = "Is the token kept?"
    let needs: Set<ExperimentNeed> = [.engine]

    private static let writtenAtKey = "probe.keychain.writtenAt"

    func run(engine: Engine?) async -> ExperimentResult {
        let span = ProbeLog.shared.begin(id, "run")
        var spanNote = "done"
        defer { span.end(spanNote) }
        guard engine != nil else {
            spanNote = "skipped: no engine"
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: 0,
                notes: "no engine"
            )
        }

        let start = Date()
        let defaults = UserDefaults.standard
        let formatter = ISO8601DateFormatter()

        do {
            let previousWrittenAt = defaults.string(forKey: Self.writtenAtKey)
            let previousItem = try Keychain.read(
                service: Keychain.defaultService,
                account: Keychain.probeAccount
            )
            let persistedFromPreviousLaunch: Bool? = previousWrittenAt != nil ? (previousItem != nil) : nil

            let probeValue = "probe-\(UUID().uuidString)"
            try Keychain.save(
                probeValue,
                service: Keychain.defaultService,
                account: Keychain.probeAccount
            )
            let readBack = try Keychain.read(
                service: Keychain.defaultService,
                account: Keychain.probeAccount
            )
            let addAndReadOK = (readBack == probeValue)

            let nowString = formatter.string(from: Date())
            if addAndReadOK {
                defaults.set(nowString, forKey: Self.writtenAtKey)
            }

            let bearerPresent = (try? Keychain.read(
                service: Keychain.defaultService,
                account: Keychain.bearerAccount
            )) != nil

            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            var metrics: [String: JSONValue] = [
                "add_and_read_ok": .bool(addAndReadOK),
                "had_previous_marker": .bool(previousWrittenAt != nil),
                "bearer_token_in_keychain": .bool(bearerPresent),
                "written_at": .string(nowString),
            ]
            if let previousWrittenAt {
                metrics["previous_written_at"] = .string(previousWrittenAt)
            }
            if let persistedFromPreviousLaunch {
                metrics["persisted_from_previous_launch"] = .bool(persistedFromPreviousLaunch)
            }

            let passed = addAndReadOK && (persistedFromPreviousLaunch ?? true)
            spanNote = "status=\(passed ? "pass" : "fail") add_and_read=\(addAndReadOK)"
            let note: String
            if let persistedFromPreviousLaunch {
                note = persistedFromPreviousLaunch
                    ? "Persisted from previous launch (\(previousWrittenAt ?? ""))."
                    : "Previous marker existed (\(previousWrittenAt ?? "")), but Keychain item was missing."
            } else {
                note = "Added and read back; relaunch app to verify cross-launch persistence."
            }

            return ExperimentResult(
                id: id,
                question: question,
                status: passed ? .pass : .fail,
                durationMs: elapsedMs,
                metrics: metrics,
                samples: [],
                notes: note
            )
        } catch {
            let elapsedMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs,
                metrics: [:],
                samples: [],
                notes: error.localizedDescription
            )
        }
    }
}
