import Foundation
import SwiftUI

/// Studio Settings view: Engine info, chat backend selector (`POST /api/chat/defaults`),
/// and navigation to Server Connection and Diagnostics.
struct StudioSettingsView: View {
    @ObservedObject var appState: AppState

    @State private var healthz: SettingsHealthzPayload?
    @State private var isLoadingHealthz = false
    @State private var healthzError: String?

    @State private var selectedAgentID: String = ""
    @State private var isSavingAgent = false
    @State private var saveMessage: String?
    @State private var saveError: String?

    @State private var showServerSheet = false

    var body: some View {
        Form {
            engineSection
            chatBackendSection
            connectionAndDiagnosticsSection
        }
        .navigationTitle("Studio Settings")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button("Refresh") {
                    Task {
                        await loadAll()
                    }
                }
                .disabled(isLoadingHealthz || appState.isLoadingStudio)
            }
        }
        .sheet(isPresented: $showServerSheet, onDismiss: {
            appState.configureEngine(url: appState.engineURL)
            Task {
                await loadAll()
            }
        }) {
            ServerSheet(url: $appState.engineURL)
        }
        .task {
            syncSelectedAgentFromStudio()
            await loadAll()
        }
        .onChange(of: appState.studio) { _, _ in
            syncSelectedAgentFromStudio()
        }
    }

    // MARK: - Engine Info

    @ViewBuilder
    private var engineSection: some View {
        Section {
            LabeledRow(title: "Version", value: engineVersionText)
            LabeledRow(title: "Remote Mode", value: remoteModeText)
            if let machineFactor = machineFactorText {
                LabeledRow(title: "Machine Factor", value: machineFactor)
            }
            if let uptime = healthz?.uptimeSeconds {
                LabeledRow(title: "Uptime", value: SettingsFormatting.durationText(seconds: uptime))
            }
            if let kernelSummary = kernelStatusText {
                LabeledRow(title: "Kernel", value: kernelSummary)
            }
            if let healthzError {
                Text(verbatim: healthzError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Engine")
        } footer: {
            Text(verbatim: appState.engineURL.absoluteString)
        }
    }

    // MARK: - Chat Backend Selector

    @ViewBuilder
    private var chatBackendSection: some View {
        Section {
            if chatAgents.isEmpty {
                Text("No chat agents reported by engine.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Active Agent", selection: $selectedAgentID) {
                    ForEach(chatAgents) { agent in
                        Text(verbatim: agentPickerLabel(agent))
                            .tag(agent.id)
                    }
                }
                .disabled(isSavingAgent)
                .onChange(of: selectedAgentID) { oldValue, newValue in
                    guard !newValue.isEmpty,
                          newValue != oldValue,
                          newValue != currentDefaultAgentID else {
                        return
                    }
                    Task {
                        await updateChatDefault(agentID: newValue)
                    }
                }

                if let active = chatAgents.first(where: { $0.id == selectedAgentID }) {
                    LabeledRow(
                        title: "Status",
                        value: active.available ? "Ready" : "Unavailable"
                    )
                    if let model = currentDefaultModel, !model.isEmpty {
                        LabeledRow(title: "Default Model", value: model)
                    }
                }
            }

            if let note = chatBlockerOrNote {
                Text(verbatim: note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if isSavingAgent {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Updating chat default…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let saveMessage {
                Text(verbatim: saveMessage)
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            if let saveError {
                Text(verbatim: saveError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Chat Backend")
        } footer: {
            Text("Applies to new conversations on this Form Studio engine.")
        }
    }

    // MARK: - Connection & Diagnostics

    @ViewBuilder
    private var connectionAndDiagnosticsSection: some View {
        Section("Connection & Diagnostics") {
            Button {
                showServerSheet = true
            } label: {
                HStack {
                    Label("Server Connection", systemImage: "network")
                    Spacer()
                    Text(verbatim: appState.engineURL.host ?? appState.engineURL.absoluteString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            NavigationLink {
                DiagnosticsView()
            } label: {
                Label("Diagnostics", systemImage: "waveform.path.ecg")
            }
        }
    }

    // MARK: - Derived Values

    private var envDict: [String: JSONValue] {
        appState.studio?.env ?? [:]
    }

    private var chatDict: [String: JSONValue] {
        if case .object(let dict)? = appState.studio?.chat {
            return dict
        }
        return [:]
    }

    private var chatAgents: [SettingsChatAgent] {
        guard case .array(let items)? = chatDict["agents"] else {
            return []
        }
        return items.compactMap { item in
            guard case .object(let obj) = item,
                  case .string(let id)? = obj["id"] else {
                return nil
            }
            let label: String
            if case .string(let lbl)? = obj["label"], !lbl.isEmpty {
                label = lbl
            } else {
                label = id
            }
            let available: Bool
            if case .bool(let flag)? = obj["available"] {
                available = flag
            } else {
                available = false
            }
            let cli: String?
            if case .string(let cliName)? = obj["cli"] {
                cli = cliName
            } else {
                cli = nil
            }
            return SettingsChatAgent(id: id, label: label, available: available, cli: cli)
        }
    }

    private var currentDefaultAgentID: String {
        if case .object(let def)? = chatDict["default"],
           case .string(let agent)? = def["agent"] {
            return agent
        }
        return ""
    }

    private var currentDefaultModel: String? {
        if case .object(let def)? = chatDict["default"],
           case .string(let model)? = def["model"] {
            return model
        }
        if case .string(let model)? = chatDict["model"] {
            return model
        }
        return nil
    }

    private var chatBlockerOrNote: String? {
        if case .string(let note)? = chatDict["note"], !note.isEmpty {
            return note
        }
        if case .object(let blocker)? = chatDict["blocker"],
           case .string(let text)? = blocker["text"], !text.isEmpty {
            return text
        }
        return nil
    }

    private var engineVersionText: String {
        if let version = healthz?.version, !version.isEmpty {
            return version
        }
        if case .string(let version)? = envDict["version"], !version.isEmpty {
            return version
        }
        return "Unknown"
    }

    private var remoteModeText: String {
        guard let remote = healthz?.remote else {
            return "Unknown"
        }
        return remote ? "Enabled" : "Local only"
    }

    private var machineFactorText: String? {
        if let factor = envDict["machine_factor"] ?? envDict["machineFactor"] {
            return factor.displayText
        }
        if let factor = healthz?.machineFactor {
            return factor.displayText
        }
        return nil
    }

    private var kernelStatusText: String? {
        if let kernel = healthz?.kernel {
            return kernel.displayText
        }
        if let kernel = envDict["kernel"] {
            return kernel.displayText
        }
        return nil
    }

    private func agentPickerLabel(_ agent: SettingsChatAgent) -> String {
        if agent.available {
            return agent.label
        }
        return "\(agent.label) (unavailable)"
    }

    private func syncSelectedAgentFromStudio() {
        let current = currentDefaultAgentID
        if !current.isEmpty {
            selectedAgentID = current
        } else if selectedAgentID.isEmpty, let first = chatAgents.first {
            selectedAgentID = first.id
        }
    }

    // MARK: - Networking

    private func loadAll() async {
        await appState.refreshStudio()
        await loadHealthz()
    }

    private func loadHealthz() async {
        guard !appState.isSmokeMode else { return }
        guard !isLoadingHealthz else { return }
        isLoadingHealthz = true
        healthzError = nil
        defer { isLoadingHealthz = false }

        do {
            let payload: SettingsHealthzPayload = try await appState.engine.request("/healthz")
            healthz = payload
        } catch {
            healthzError = error.localizedDescription
            ProbeLog.shared.log("settings", "GET /healthz failed: \(error.localizedDescription)")
        }
    }

    private func updateChatDefault(agentID: String) async {
        guard !appState.isSmokeMode else { return }
        isSavingAgent = true
        saveMessage = nil
        saveError = nil
        defer { isSavingAgent = false }

        do {
            let body = try JSONEncoder().encode(
                SettingsChatDefaultUpdate(agent: agentID, model: "default", effort: "")
            )
            let response: SettingsChatDefaultResponse = try await appState.engine.request(
                "/api/chat/defaults",
                method: "POST",
                body: body
            )
            if let note = response.note, !note.isEmpty {
                saveMessage = note
            } else if response.saved {
                saveMessage = "Saved default agent: \(response.defaultValue.agent)"
            } else {
                saveMessage = "Updated default agent for this session: \(response.defaultValue.agent)"
            }
            await appState.refreshStudio()
        } catch {
            saveError = error.localizedDescription
            syncSelectedAgentFromStudio()
            ProbeLog.shared.log("settings", "POST /api/chat/defaults failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Private Helpers & Models

private struct LabeledRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack {
            Text(verbatim: title)
            Spacer()
            Text(verbatim: value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

private struct SettingsChatAgent: Identifiable, Equatable {
    let id: String
    let label: String
    let available: Bool
    let cli: String?
}

private struct SettingsHealthzPayload: Codable, Equatable {
    let ok: Bool
    let version: String?
    let remote: Bool?
    let uptimeSeconds: Int?
    let kernel: JSONValue?
    let machineFactor: JSONValue?

    enum CodingKeys: String, CodingKey {
        case ok
        case version
        case remote
        case uptimeSeconds = "uptime_s"
        case kernel
        case machineFactor = "machine_factor"
    }
}

private struct SettingsChatDefaultUpdate: Encodable {
    let agent: String
    let model: String
    let effort: String
}

private struct SettingsChatDefaultState: Codable, Equatable {
    let agent: String
    let model: String?
    let effort: String?
}

private struct SettingsChatDefaultResponse: Codable, Equatable {
    let defaultValue: SettingsChatDefaultState
    let saved: Bool
    let path: String?
    let note: String?

    enum CodingKeys: String, CodingKey {
        case defaultValue = "default"
        case saved
        case path
        case note
    }
}

private enum SettingsFormatting {
    static func durationText(seconds: Int) -> String {
        if seconds < 60 {
            return "\(seconds)s"
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes)m \(seconds % 60)s"
        }
        let hours = minutes / 60
        return "\(hours)h \(minutes % 60)m"
    }
}
