import SwiftUI

/// Home / Projects sidebar listing `appState.studio?.projects` with pagination, search, pull-to-refresh,
/// purpose badges, quick New Project creation, and empty/unpaired states.
struct ProjectsSidebarView: View {
    @ObservedObject var appState: AppState
    var onOpenSettings: (() -> Void)? = nil
    var onOpenDiagnostics: (() -> Void)? = nil

    @State private var searchText = ""
    @State private var displayLimit = 50
    @State private var showNewProjectSheet = false

    private static let pageSize = 50

    private var allProjects: [ProjectSummary] {
        appState.studio?.projects ?? []
    }

    private var filteredProjects: [ProjectSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return allProjects }
        let needle = query.lowercased()
        return allProjects.filter { project in
            if project.name.lowercased().contains(needle) { return true }
            if project.id.lowercased().contains(needle) { return true }
            if let recipe = project.recipe, recipe.lowercased().contains(needle) { return true }
            if let purpose = project.purpose, purpose.lowercased().contains(needle) { return true }
            return false
        }
    }

    private var visibleProjects: [ProjectSummary] {
        Array(filteredProjects.prefix(displayLimit))
    }

    private var hasMoreProjects: Bool {
        filteredProjects.count > displayLimit
    }

    var body: some View {
        List(selection: Binding(
            get: { appState.selectedProjectID },
            set: { newID in
                Task { await appState.selectProject(newID) }
            }
        )) {
            if let errorMessage = appState.errorMessage {
                Section {
                    Label {
                        Text(verbatim: errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }

            if appState.studio == nil && !appState.isLoadingStudio {
                Section {
                    unpairedStateView
                }
            } else if allProjects.isEmpty {
                Section {
                    emptyProjectsView
                }
            } else if filteredProjects.isEmpty {
                Section {
                    ContentUnavailableView.search(text: searchText)
                }
            } else {
                Section {
                    ForEach(visibleProjects) { project in
                        WorkspaceProjectRow(project: project)
                            .tag(project.id)
                    }

                    if hasMoreProjects {
                        Button {
                            displayLimit += Self.pageSize
                        } label: {
                            HStack {
                                Spacer()
                                Text(verbatim: "Show more (\(filteredProjects.count - displayLimit) remaining)")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                            }
                        }
                    }
                } header: {
                    Text(verbatim: "Projects (\(filteredProjects.count))")
                }
            }
        }
        .navigationTitle("Form Studio")
        .searchable(text: $searchText, placement: .sidebar, prompt: "Filter projects")
        .refreshable {
            await appState.refreshStudio()
        }
        .onChange(of: searchText) { _, _ in
            displayLimit = Self.pageSize
        }
        .toolbar {
            if let onOpenSettings {
                ToolbarItem(placement: .automatic) {
                    Button(action: onOpenSettings) {
                        Label("Server", systemImage: "server.rack")
                    }
                    .accessibilityIdentifier("server-button")
                }
            }
            if let onOpenDiagnostics {
                ToolbarItem(placement: .automatic) {
                    Button(action: onOpenDiagnostics) {
                        Label("Diagnostics", systemImage: "stethoscope")
                    }
                    .accessibilityIdentifier("diagnostics-button")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showNewProjectSheet = true
                } label: {
                    Label("New Project", systemImage: "plus")
                }
                .disabled(appState.studio == nil || appState.isSmokeMode)
                .accessibilityIdentifier("new-project-button")
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    Task { await appState.refreshStudio() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(appState.isLoadingStudio || appState.isSmokeMode)
                .accessibilityIdentifier("refresh-studio")
            }
        }
        .sheet(isPresented: $showNewProjectSheet) {
            NewProjectSheet(appState: appState)
        }
    }

    private var unpairedStateView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Not Connected", systemImage: "bolt.slash")
                .font(.headline)
            Text("Pair with your Form Studio engine to load projects and 3D views.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if let onOpenSettings {
                    Button("Pair Server", action: onOpenSettings)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                Button("Retry") {
                    Task { await appState.refreshStudio() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(appState.isLoadingStudio || appState.isSmokeMode)
            }
        }
        .padding(.vertical, 8)
    }

    private var emptyProjectsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("No Projects Yet", systemImage: "cube.transparent")
                .font(.headline)
            Text("Create a new design or refresh to load projects from the engine.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                showNewProjectSheet = true
            } label: {
                Label("New Project", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(appState.isSmokeMode)
        }
        .padding(.vertical, 8)
    }
}

private struct WorkspaceProjectRow: View {
    let project: ProjectSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: project.name)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let head = project.head {
                    Text(verbatim: String(format: "r%02d", head))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 6) {
                if let purpose = project.purpose, !purpose.isEmpty {
                    PurposeBadge(purpose: purpose)
                }

                if let recipe = project.recipe, !recipe.isEmpty {
                    Text(verbatim: recipe)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let checks = project.checks {
                    Text(verbatim: "\(checks.pass)P · \(checks.warn)W · \(checks.fail)F")
                        .font(.caption2.monospaced())
                        .foregroundStyle(checks.fail > 0 ? Color.red : Color.secondary)
                }
            }

            if let error = project.error, !error.isEmpty {
                Label {
                    Text(verbatim: error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            } else if let updated = project.updated {
                Text(Date(timeIntervalSince1970: updated), style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
    }
}

private struct PurposeBadge: View {
    let purpose: String

    private var isModel: Bool {
        purpose.lowercased() == "model"
    }

    var body: some View {
        Text(verbatim: purpose.uppercased())
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                (isModel ? Color.indigo : Color.teal).opacity(0.16),
                in: Capsule()
            )
            .foregroundStyle(isModel ? Color.indigo : Color.teal)
    }
}

private struct NewProjectSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var recipe = ""
    @State private var purpose = "print"
    @State private var brief = ""
    @State private var isCreating = false
    @State private var createError: String?

    private var availableRecipes: [(id: String, title: String)] {
        let titles = appState.studio?.recipeTitles ?? [:]
        var ids: [String] = []
        if let rawRecipes = appState.studio?.recipes {
            for entry in rawRecipes {
                switch entry {
                case .string(let str):
                    if !str.isEmpty { ids.append(str) }
                case .object(let dict):
                    if case .string(let id)? = dict["id"], !id.isEmpty {
                        ids.append(id)
                    }
                default:
                    break
                }
            }
        }
        if ids.isEmpty {
            ids = Array(titles.keys).sorted()
        }
        if ids.isEmpty {
            ids = ["coupon", "gridfinity_bin", "enclosure"]
        }
        return ids.map { id in
            (id: id, title: titles[id] ?? id)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Project Details") {
                    TextField("Name", text: $name)
                    Picker("Purpose", selection: $purpose) {
                        Text("Print").tag("print")
                        Text("Model").tag("model")
                    }
                    .pickerStyle(.segmented)

                    Picker("Recipe", selection: $recipe) {
                        ForEach(availableRecipes, id: \.id) { item in
                            Text(verbatim: item.title).tag(item.id)
                        }
                    }
                }

                Section("Brief (Optional)") {
                    TextField("Describe what this part should do", text: $brief, axis: .vertical)
                        .lineLimit(3...6)
                }

                if let createError {
                    Section {
                        Text(verbatim: createError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("New Project")
            .inlineSheetTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isCreating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        Task { await createProject() }
                    }
                    .disabled(isCreating || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || recipe.isEmpty)
                }
            }
            .onAppear {
                if recipe.isEmpty, let first = availableRecipes.first {
                    recipe = first.id
                }
            }
        }
    }

    private func createProject() async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !recipe.isEmpty else { return }

        isCreating = true
        createError = nil
        defer { isCreating = false }

        do {
            var payload: [String: String] = [
                "name": trimmedName,
                "recipe": recipe,
                "purpose": purpose
            ]
            let trimmedBrief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedBrief.isEmpty {
                payload["brief"] = trimmedBrief
            }
            let body = try JSONEncoder().encode(payload)
            let created: CreatedProjectResponse = try await appState.engine.request(
                "/api/projects",
                method: "POST",
                body: body
            )
            ProbeLog.shared.log("studio", "Created project \(created.id) (job=\(created.job))")
            await appState.refreshStudio()
            await appState.selectProject(created.id)
            dismiss()
        } catch {
            createError = error.localizedDescription
            ProbeLog.shared.log("studio", "POST /api/projects failed: \(error.localizedDescription)")
        }
    }
}

private struct CreatedProjectResponse: Decodable {
    let id: String
    let job: String
}

private extension View {
    func inlineSheetTitle() -> some View {
        #if os(iOS)
        return self.navigationBarTitleDisplayMode(.inline)
        #else
        return self
        #endif
    }
}
