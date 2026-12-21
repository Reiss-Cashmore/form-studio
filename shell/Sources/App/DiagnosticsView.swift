import SwiftUI

/// Live diagnostics view showing the Caddy root trust state, shareable log file, and filtered log entries.
struct DiagnosticsView: View {
    @State private var selectedDomain = "all"
    @State private var entries: [ProbeLogEntry] = []
    @State private var caddyTrusted: Bool?
    @State private var lastTLSFailure: String?
    @State private var logFileURL: URL?

    private let domains = ["all", "net", "tls", "probe"]
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var body: some View {
        List {
            Section("Trust State") {
                HStack {
                    Text("Caddy Root in Anchors")
                    Spacer()
                    Text(trustLabel)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(trustColor)
                }
                if let lastTLSFailure, !lastTLSFailure.isEmpty {
                    Text(lastTLSFailure)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let logFileURL {
                    ShareLink("Share log", item: logFileURL)
                }
            }

            Section("Filter") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(domains, id: \.self) { domain in
                            if selectedDomain == domain {
                                Button(domain) {
                                    selectedDomain = domain
                                }
                                .buttonStyle(.borderedProminent)
                            } else {
                                Button(domain) {
                                    selectedDomain = domain
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section("Log (\(filteredEntries.count))") {
                if filteredEntries.isEmpty {
                    Text("No entries recorded yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredEntries.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(entry.domain)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(entry.thread)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                Spacer()
                                Text(Self.timeFormatter.string(from: entry.timestamp))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Text(entry.message)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("Diagnostics")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button("Refresh") {
                    reload()
                }
            }
        }
        .onAppear {
            reload()
        }
    }

    private var filteredEntries: [ProbeLogEntry] {
        let recent = Array(entries.suffix(300))
        switch selectedDomain {
        case "all":
            return recent
        case "net", "tls":
            return recent.filter { $0.domain == selectedDomain }
        case "probe":
            return recent.filter { $0.domain != "net" && $0.domain != "tls" }
        default:
            return recent
        }
    }

    private var trustLabel: String {
        switch caddyTrusted {
        case .some(true):
            return "Trusted"
        case .some(false):
            return "Untrusted"
        case .none:
            return "Not checked"
        }
    }

    private var trustColor: Color {
        switch caddyTrusted {
        case .some(true):
            return .green
        case .some(false):
            return .red
        case .none:
            return .secondary
        }
    }

    private func reload() {
        entries = ProbeLog.shared.entries(since: .distantPast)
        let snapshot = ProbeLog.shared.diagnosticsSnapshot(tailLines: 1)
        caddyTrusted = snapshot.caddyRootTrusted
        lastTLSFailure = snapshot.lastTLSFailure
        logFileURL = ProbeLog.shared.currentLogFileURL
    }
}
