import Foundation
import os

/// A single entry recorded in the process-wide probe log ring buffer.
struct ProbeLogEntry: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let domain: String
    let message: String
    let thread: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        domain: String,
        message: String,
        thread: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.domain = domain
        self.message = message
        self.thread = thread
    }

    func formattedLine(timestampString: String) -> String {
        "\(timestampString) [\(domain)] [\(thread)] \(message)"
    }
}

/// Scoped span for timing an operation and logging its start and end.
struct ProbeSpan: Sendable {
    let domain: String
    let name: String
    let startedAt: Date

    func end(_ note: String = "") {
        let elapsedMs = max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
        if note.isEmpty {
            ProbeLog.shared.log(domain, "END \(name) (\(elapsedMs) ms)")
        } else {
            ProbeLog.shared.log(domain, "END \(name) (\(elapsedMs) ms): \(note)")
        }
    }
}

/// Snapshot of a server-trust challenge evaluation captured by `FormEngine`.
struct TLSTrustChallengeRecord: Codable, Equatable, Sendable {
    let timestamp: Date
    let host: String
    let evaluatedTrusted: Bool
    let evaluationError: String?
    let trustResultSummary: String?
    let policySummary: String?
    let chain: [TLSCertificateSummary]
}

/// Summary of one certificate in a TLS trust chain.
struct TLSCertificateSummary: Codable, Equatable, Sendable {
    let index: Int
    let subject: String
    let serialHex: String
    let sha256Hex: String
    let isAnchor: Bool?
}

/// Diagnostic summary of network, TLS, and recent log lines.
struct ReportDiagnostics: Codable, Equatable, Sendable {
    let logTail: [String]
    let lastTLSFailure: String?
    let protocolsSeen: [String]
    let addressesSeen: [String]
    let caddyRootTrusted: Bool?

    enum CodingKeys: String, CodingKey {
        case logTail = "log_tail"
        case lastTLSFailure = "last_tls_failure"
        case protocolsSeen = "protocols_seen"
        case addressesSeen = "addresses_seen"
        case caddyRootTrusted = "caddy_root_trusted"
    }
}

/// Process-wide, thread-safe logger backed by an in-memory ring, `os.Logger`, and a per-launch log file.
final class ProbeLog: @unchecked Sendable {
    static let shared = ProbeLog()

    private let lock = NSLock()
    private let maxEntries = 20_000
    private let maxLogFiles = 10
    private var ring: [ProbeLogEntry] = []
    private var loggers: [String: Logger] = [:]
    private let isoFormatter: ISO8601DateFormatter

    private let logFileURL: URL?
    private var fileHandle: FileHandle?

    // Diagnostics state accumulated across the launch for Report.diagnostics and DiagnosticsView.
    private var lastTLSFailureText: String?
    private var lastTLSChallenge: TLSTrustChallengeRecord?
    private var protocolsSeen: Set<String> = []
    private var addressesSeen: Set<String> = []
    private var altSvcByHost: [String: String] = [:]
    private var caddyRootTrustedState: Bool?

    private init() {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = formatter

        let fileManager = FileManager.default
        if let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first {
            let logsDir = docs.appendingPathComponent("Logs", isDirectory: true)
            if !fileManager.fileExists(atPath: logsDir.path) {
                try? fileManager.createDirectory(at: logsDir, withIntermediateDirectories: true)
            }
            Self.pruneOldLogs(in: logsDir, keeping: maxLogFiles - 1, fileManager: fileManager)

            let nameFormatter = DateFormatter()
            nameFormatter.locale = Locale(identifier: "en_US_POSIX")
            nameFormatter.timeZone = TimeZone(secondsFromGMT: 0)
            nameFormatter.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = nameFormatter.string(from: Date())
            let fileURL = logsDir.appendingPathComponent("probe-\(stamp).log", isDirectory: false)
            if fileManager.createFile(atPath: fileURL.path, contents: nil) {
                self.logFileURL = fileURL
                self.fileHandle = try? FileHandle(forWritingTo: fileURL)
                _ = try? self.fileHandle?.seekToEnd()
            } else {
                self.logFileURL = nil
                self.fileHandle = nil
            }
        } else {
            self.logFileURL = nil
            self.fileHandle = nil
        }
    }

    var currentLogFileURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return logFileURL
    }

    func log(_ domain: String, _ message: String) {
        let now = Date()
        let threadLabel = Self.currentThreadLabel()
        let entry = ProbeLogEntry(timestamp: now, domain: domain, message: message, thread: threadLabel)

        let logger: Logger
        let line: String
        let handle: FileHandle?

        lock.lock()
        if ring.count >= maxEntries {
            ring.removeFirst(ring.count - maxEntries + 1)
        }
        ring.append(entry)

        if let existing = loggers[domain] {
            logger = existing
        } else {
            let created = Logger(subsystem: "form.studio.probe", category: domain)
            loggers[domain] = created
            logger = created
        }

        let ts = isoFormatter.string(from: now)
        line = entry.formattedLine(timestampString: ts)
        handle = fileHandle
        lock.unlock()

        logger.info("\(message, privacy: .public)")

        if let handle, let data = (line + "\n").data(using: .utf8) {
            lock.lock()
            _ = try? handle.write(contentsOf: data)
            lock.unlock()
        }
    }

    func begin(_ domain: String, _ name: String) -> ProbeSpan {
        log(domain, "BEGIN \(name)")
        return ProbeSpan(domain: domain, name: name, startedAt: Date())
    }

    func entries(since date: Date) -> [ProbeLogEntry] {
        lock.lock()
        let snapshot = ring
        lock.unlock()
        return snapshot.filter { $0.timestamp >= date }
    }

    @discardableResult
    func write(to url: URL) -> Bool {
        lock.lock()
        let snapshot = ring
        let formatter = isoFormatter
        let text = snapshot.map { $0.formattedLine(timestampString: formatter.string(from: $0.timestamp)) }
            .joined(separator: "\n")
        lock.unlock()

        do {
            try (text + (text.isEmpty ? "" : "\n")).write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    func tail(_ lines: Int) -> String {
        guard lines > 0 else { return "" }
        lock.lock()
        let slice = ring.suffix(lines)
        let formatter = isoFormatter
        let rendered = slice.map { $0.formattedLine(timestampString: formatter.string(from: $0.timestamp)) }
        lock.unlock()
        return rendered.joined(separator: "\n")
    }

    // MARK: - Diagnostics metadata helpers

    func recordNetworkObservation(
        host: String,
        protocolName: String?,
        remoteAddress: String?,
        localAddress: String?,
        altSvc: String?
    ) {
        lock.lock()
        if let protocolName, !protocolName.isEmpty {
            protocolsSeen.insert(protocolName)
        }
        if let remoteAddress, !remoteAddress.isEmpty {
            addressesSeen.insert("remote:\(remoteAddress)")
        }
        if let localAddress, !localAddress.isEmpty {
            addressesSeen.insert("local:\(localAddress)")
        }
        if let altSvc, !altSvc.isEmpty {
            altSvcByHost[host] = altSvc
        }
        lock.unlock()
    }

    func recordTLSChallenge(_ record: TLSTrustChallengeRecord, failureSummary: String?) {
        lock.lock()
        lastTLSChallenge = record
        caddyRootTrustedState = record.evaluatedTrusted
        if let failureSummary, !failureSummary.isEmpty {
            lastTLSFailureText = failureSummary
        }
        lock.unlock()
    }

    func recordTLSFailureSummary(_ summary: String) {
        lock.lock()
        lastTLSFailureText = summary
        lock.unlock()
    }

    func latestTLSChallenge() -> TLSTrustChallengeRecord? {
        lock.lock()
        defer { lock.unlock() }
        return lastTLSChallenge
    }

    func cachedAltSvc(for host: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return altSvcByHost[host]
    }

    func isCaddyRootTrusted() -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        return caddyRootTrustedState
    }

    func diagnosticsSnapshot(tailLines: Int = 200) -> ReportDiagnostics {
        lock.lock()
        let slice = ring.suffix(max(0, tailLines))
        let formatter = isoFormatter
        let lines = slice.map { $0.formattedLine(timestampString: formatter.string(from: $0.timestamp)) }
        let failure = lastTLSFailureText
        let protos = protocolsSeen.sorted()
        let addrs = addressesSeen.sorted()
        let trusted = caddyRootTrustedState
        lock.unlock()

        return ReportDiagnostics(
            logTail: lines,
            lastTLSFailure: failure,
            protocolsSeen: protos,
            addressesSeen: addrs,
            caddyRootTrusted: trusted
        )
    }

    private static func currentThreadLabel() -> String {
        if Thread.isMainThread {
            return "main"
        }
        return String(format: "t-%x", pthread_mach_thread_np(pthread_self()))
    }

    private static func pruneOldLogs(in directory: URL, keeping count: Int, fileManager: FileManager) {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let logFiles = entries.filter {
            $0.lastPathComponent.hasPrefix("probe-") && $0.pathExtension.lowercased() == "log"
        }
        guard logFiles.count > count else { return }

        let sorted = logFiles.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lDate != rDate {
                return lDate > rDate
            }
            return lhs.lastPathComponent > rhs.lastPathComponent
        }
        for file in sorted.dropFirst(max(0, count)) {
            try? fileManager.removeItem(at: file)
        }
    }
}
