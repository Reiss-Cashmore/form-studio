import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Display geometry and refresh capability of the host device.
struct ScreenInfo: Codable, Equatable, Sendable {
    let points: [Int]
    let scale: Int
    let maxFPS: Int

    enum CodingKeys: String, CodingKey {
        case points
        case scale
        case maxFPS = "max_fps"
    }
}

/// Diagnostic summary attached to a probe report.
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

/// Top-level probe report matching docs/plans/ipad/12-native-client.md §2.1.
struct Report: Codable, Equatable, Identifiable, Sendable {
    let name: String
    let device: String
    let model: String
    let os: String
    let app: String
    let screen: ScreenInfo
    var results: [ExperimentResult]
    var diagnostics: ReportDiagnostics?

    var id: String { name }

    init(
        name: String,
        device: String,
        model: String,
        os: String,
        app: String,
        screen: ScreenInfo,
        results: [ExperimentResult],
        diagnostics: ReportDiagnostics? = nil
    ) {
        self.name = name
        self.device = device
        self.model = model
        self.os = os
        self.app = app
        self.screen = screen
        self.results = results
        self.diagnostics = diagnostics
    }

    func jsonData(prettyPrinted: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            encoder.outputFormatting = [.sortedKeys]
        }
        return try encoder.encode(self)
    }

    static func fromJSONData(_ data: Data) throws -> Report {
        try JSONDecoder().decode(Report.self, from: data)
    }

    func markdownSummary() -> String {
        let passCount = results.filter { $0.status == .pass }.count
        let failCount = results.filter { $0.status == .fail }.count
        let skipCount = results.filter { $0.status == .skipped }.count

        var lines: [String] = [
            "# Probe Report: \(name)",
            "",
            "- Device: \(device) (\(model))",
            "- OS: \(os)",
            "- App: \(app)",
            "- Screen: \(screen.points.map(String.init).joined(separator: "x")) @\(screen.scale)x, max \(screen.maxFPS) fps",
            "- Summary: \(passCount) pass, \(failCount) fail, \(skipCount) skipped (\(results.count) total)",
            ""
        ]

        for item in results {
            var row = "- `\(item.id)`: **\(item.status.rawValue)** (\(item.durationMs) ms)"
            if !item.notes.isEmpty {
                row += " — \(item.notes)"
            }
            lines.append(row)
        }
        return lines.joined(separator: "\n")
    }

    @MainActor
    static func current(name: String? = nil, results: [ExperimentResult] = []) -> Report {
        let info = Bundle.main.infoDictionary
        let shortVersion = (info?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
        let buildNumber = (info?["CFBundleVersion"] as? String) ?? "0"
        let appString = "\(shortVersion) (\(buildNumber))"
        let reportName = name ?? "build-\(buildNumber)"

        var systemInfo = utsname()
        uname(&systemInfo)
        let machineCapacity = MemoryLayout.size(ofValue: systemInfo.machine)
        let machineModel = withUnsafePointer(to: &systemInfo.machine) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: machineCapacity) { cStr in
                String(cString: cStr)
            }
        }

        #if os(iOS)
        let uiDevice = UIDevice.current
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = windowScenes.first { $0.activationState == .foregroundActive } ?? windowScenes.first
        let uiScreen = activeScene?.screen ?? UIScreen.main
        let bounds = uiScreen.bounds.size
        let screenInfo = ScreenInfo(
            points: [Int(bounds.width), Int(bounds.height)],
            scale: Int(uiScreen.scale),
            maxFPS: uiScreen.maximumFramesPerSecond
        )
        return Report(
            name: reportName,
            device: uiDevice.name,
            model: machineModel,
            os: "\(uiDevice.systemName) \(uiDevice.systemVersion)",
            app: appString,
            screen: screenInfo,
            results: results
        )
        #else
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        return Report(
            name: reportName,
            device: Host.current().localizedName ?? "Mac",
            model: machineModel,
            os: osVersion,
            app: appString,
            screen: ScreenInfo(points: [0, 0], scale: 1, maxFPS: 60),
            results: results
        )
        #endif
    }
}
