import Foundation

/// Persists probe reports in the app's Documents directory and records in-flight steps for crash recovery.
final class ReportStore {
    static let shared = ReportStore()

    private let fileManager: FileManager
    private let defaults: UserDefaults
    private let baseDirectory: URL?

    private let pendingFileKey = "probe.pendingRunFile"
    private let pendingExpIDKey = "probe.pendingExperimentID"
    private let pendingExpQuestionKey = "probe.pendingExperimentQuestion"

    init(
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard,
        baseDirectory: URL? = nil
    ) {
        self.fileManager = fileManager
        self.defaults = defaults
        self.baseDirectory = baseDirectory
    }

    private func reportsDirectory() throws -> URL {
        let root: URL
        if let baseDirectory {
            root = baseDirectory
        } else {
            guard let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
                throw CocoaError(.fileNoSuchFile)
            }
            root = docs.appendingPathComponent("Reports", isDirectory: true)
        }
        if !fileManager.fileExists(atPath: root.path) {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        }
        return root
    }

    private static func sanitizedFilename(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let scalars = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let cleaned = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned.isEmpty ? "report" : cleaned
    }

    func url(forFilename filename: String) throws -> URL {
        try reportsDirectory().appendingPathComponent(filename, isDirectory: false)
    }

    @discardableResult
    func save(_ report: Report, filename: String? = nil) throws -> URL {
        let file = filename ?? "\(Self.sanitizedFilename(report.name)).json"
        let destination = try url(forFilename: file)
        let data = try report.jsonData(prettyPrinted: true)
        try data.write(to: destination, options: .atomic)
        if let probeLogURL = try? url(forFilename: "probe.log") {
            ProbeLog.shared.write(to: probeLogURL)
        }
        return destination
    }

    func loadAll() -> [(url: URL, report: Report)] {
        guard let dir = try? reportsDirectory(),
              let entries = try? fileManager.contentsOfDirectory(
                  at: dir,
                  includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        let jsonFiles = entries.filter { $0.pathExtension.lowercased() == "json" }
        let sorted = jsonFiles.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lDate != rDate {
                return lDate > rDate
            }
            return lhs.lastPathComponent > rhs.lastPathComponent
        }

        return sorted.compactMap { fileURL in
            guard let data = try? Data(contentsOf: fileURL),
                  let report = try? Report.fromJSONData(data) else {
                return nil
            }
            return (url: fileURL, report: report)
        }
    }

    func beginRun(_ report: Report) throws -> (url: URL, filename: String) {
        let stamp = Int(Date().timeIntervalSince1970)
        let filename = "\(stamp)-\(Self.sanitizedFilename(report.name)).json"
        let fileURL = try save(report, filename: filename)
        defaults.set(filename, forKey: pendingFileKey)
        defaults.removeObject(forKey: pendingExpIDKey)
        defaults.removeObject(forKey: pendingExpQuestionKey)
        return (fileURL, filename)
    }

    func markExperimentStarted(id: String, question: String) {
        defaults.set(id, forKey: pendingExpIDKey)
        defaults.set(question, forKey: pendingExpQuestionKey)
    }

    @discardableResult
    func commitStep(_ report: Report, filename: String) throws -> URL {
        let fileURL = try save(report, filename: filename)
        defaults.removeObject(forKey: pendingExpIDKey)
        defaults.removeObject(forKey: pendingExpQuestionKey)
        return fileURL
    }

    @discardableResult
    func finishRun(_ report: Report, filename: String) throws -> URL {
        var updated = report
        if updated.diagnostics == nil {
            updated.diagnostics = ProbeLog.shared.diagnosticsSnapshot(tailLines: 200)
        }
        let fileURL = try save(updated, filename: filename)
        clearPendingState()
        return fileURL
    }

    @discardableResult
    func finalizeCrashedRunIfNeeded() -> Report? {
        guard let filename = defaults.string(forKey: pendingFileKey), !filename.isEmpty else {
            return nil
        }
        defer { clearPendingState() }

        guard let fileURL = try? url(forFilename: filename),
              let data = try? Data(contentsOf: fileURL),
              var report = try? Report.fromJSONData(data) else {
            return nil
        }

        if let crashedID = defaults.string(forKey: pendingExpIDKey),
           !crashedID.isEmpty,
           !report.results.contains(where: { $0.id == crashedID }) {
            let question = defaults.string(forKey: pendingExpQuestionKey) ?? crashedID
            report.results.append(
                ExperimentResult(
                    id: crashedID,
                    question: question,
                    status: .fail,
                    durationMs: 0,
                    metrics: [:],
                    samples: [],
                    notes: "crashed"
                )
            )
            _ = try? save(report, filename: filename)
        }
        return report
    }

    private func clearPendingState() {
        defaults.removeObject(forKey: pendingFileKey)
        defaults.removeObject(forKey: pendingExpIDKey)
        defaults.removeObject(forKey: pendingExpQuestionKey)
    }
}
