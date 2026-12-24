import SwiftUI

/// The Bench (`GET /api/projects/<id>/bench`, form/studies.py): every study, route and document of the design,
/// paginated (max 50 rows per page) with state badges and evidence-class labels (AGENTS.md rule 5). Run does what
/// the row's `next` says (`POST /api/projects/<id>/study`) and follows the job (`GET /api/projects/<id>/job/<job>`)
/// until it ends; a row opens its detail sheet (`GET /api/projects/<id>/bench/<id>`). Nothing here is marked current
/// by hand: a row's state is the server's, for the head's inputs.
struct StudiesView: View {
    let engine: any Engine
    let projectID: String
    let headRevision: Int?
    let refreshToken: Int
    var onStudyFinished: (() -> Void)?

    @State private var listing: BenchListing?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var groupFilter = ""
    @State private var searchText = ""
    @State private var page = 0
    @State private var selectedEntry: BenchEntry?
    @State private var notice: String?
    @State private var runError: String?
    @State private var jobStates: [String: BenchJobStatus] = [:]
    @State private var pollTasks: [String: Task<Void, Never>] = [:]
    @State private var finishedJobs: Set<String> = []
    @State private var cancellingJobs: Set<String> = []

    private let pageSize = 50
    private let pollNanoseconds: UInt64 = 1_000_000_000

    // MARK: - Derived

    private var groups: [BenchGroup] {
        listing?.groups ?? []
    }

    private var entries: [BenchEntry] {
        listing?.entries ?? []
    }

    private var filteredEntries: [BenchEntry] {
        var out = entries
        if !groupFilter.isEmpty {
            out = out.filter { $0.group == groupFilter }
        }
        if !searchText.isEmpty {
            let needle = searchText.lowercased()
            out = out.filter {
                $0.displayName.lowercased().contains(needle)
                    || ($0.id.lowercased().contains(needle))
                    || (($0.headline ?? "").lowercased().contains(needle))
            }
        }
        return out
    }

    private var pageCount: Int {
        max(1, Int(ceil(Double(filteredEntries.count) / Double(pageSize))))
    }

    private var pageEntries: [BenchEntry] {
        let start = min(page, pageCount - 1) * pageSize
        return Array(filteredEntries.dropFirst(start).prefix(pageSize))
    }

    private var taskKey: String {
        "\(projectID)-\(refreshToken)-\(headRevision ?? -1)"
    }

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            filtersRow

            if let notice {
                noticeCard(notice)
            }
            if let runError {
                runErrorCard(runError)
            }

            listSection
        }
        .padding()
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .task(id: taskKey) {
            page = 0
            await load()
        }
        .onChange(of: projectID) { _, _ in
            cancelAllPolls()
            listing = nil
            jobStates = [:]
            finishedJobs = []
            notice = nil
            runError = nil
            selectedEntry = nil
        }
        .onChange(of: filteredEntries.count) { _, _ in
            clampPage()
        }
        .onChange(of: groupFilter) { _, _ in
            page = 0
        }
        .onChange(of: searchText) { _, _ in
            page = 0
        }
        .onDisappear {
            cancelAllPolls()
        }
        .sheet(item: $selectedEntry) { entry in
            NavigationStack {
                BenchStudyDetailSheet(
                    engine: engine,
                    projectID: projectID,
                    entry: entry,
                    onRun: { runID, force in
                        selectedEntry = nil
                        run(entryID: entry.id, runID: runID, force: force)
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            selectedEntry = nil
                        }
                    }
                }
            }
        }
    }

    // MARK: - Header and filters

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Studies, Routes & Documents")
                    .font(.headline)
                Text(verbatim: summaryText)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                Task { await load() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(isLoading)
        }
    }

    private var summaryText: String {
        let head = listing?.head ?? headRevision
        let counts = BenchState.summary(listing?.counts)
        let headText = head.map { " · head \(BenchFormat.revision($0))" } ?? ""
        let countsText = counts.isEmpty ? "" : " · \(counts)"
        return "\(entries.count) entries\(headText)\(countsText)"
    }

    @ViewBuilder
    private var filtersRow: some View {
        if !groups.isEmpty || !entries.isEmpty {
            HStack(spacing: 10) {
                Picker("Group", selection: $groupFilter) {
                    Text("All").tag("")
                    ForEach(groups) { group in
                        Text(verbatim: group.label ?? group.id).tag(group.id)
                    }
                }
                .pickerStyle(.menu)

                TextField("Filter by name", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
            }
        }
    }

    private func noticeCard(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.blue)
            Text(verbatim: text)
                .font(.caption)
            Spacer()
            Button {
                notice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func runErrorCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                Text(verbatim: text)
                    .font(.caption)
                    .foregroundStyle(.red)
                Spacer()
                Button {
                    runError = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.plain)
            }
            Button("Reload the Bench") {
                runError = nil
                Task { await load() }
            }
            .buttonStyle(.bordered)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - List

    @ViewBuilder
    private var listSection: some View {
        if let listing, listing.entries?.isEmpty != false {
            if isLoading {
                ProgressView("Loading the Bench…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                Text("The Bench is empty for this design: nothing is registered to run, route or document it.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
            }
        } else if listing == nil {
            if isLoading {
                ProgressView("Loading the Bench…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else if errorMessage == nil {
                Text("The Bench has not been read yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
            }
        } else if pageEntries.isEmpty {
            Text("No entry matches this filter.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 12)
        } else {
            VStack(spacing: 8) {
                ForEach(pageEntries) { entry in
                    BenchStudyRowView(
                        entry: entry,
                        job: entry.job.flatMap { jobStates[$0] },
                        action: BenchEntryAction.resolve(for: entry),
                        isCancelling: entry.job.map { cancellingJobs.contains($0) } ?? false,
                        onRun: { force in
                            run(entry: entry, force: force)
                        },
                        onCancel: {
                            cancel(entry: entry)
                        },
                        onOpen: {
                            selectedEntry = entry
                        }
                    )
                }
            }

            if pageCount > 1 {
                BenchPager(page: $page, pageCount: pageCount, total: filteredEntries.count, pageSize: pageSize)
            }

            if let rule = listing?.rule, !rule.isEmpty {
                Text(verbatim: rule)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }

        if let errorMessage {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: errorMessage)
                    .font(.subheadline)
                    .foregroundStyle(.red)
                Button("Retry") {
                    Task { await load() }
                }
                .buttonStyle(.bordered)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: - Loading

    @MainActor
    private func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let loaded: BenchListing = try await engine.request("/api/projects/\(projectID)/bench")
            listing = loaded
            clampPage()
            followRunningJobs(in: loaded)
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            ProbeLog.shared.log("bench", "GET /bench failed: \(error.localizedDescription)")
        }
    }

    private func clampPage() {
        page = min(max(0, page), pageCount - 1)
    }

    /// An entry the server says is running is followed, never started a second time (form/studies.py).
    private func followRunningJobs(in listing: BenchListing) {
        for entry in listing.entries ?? [] where entry.stateWord == "running" {
            if let job = entry.job {
                follow(job: job)
            }
        }
    }

    private func follow(job: String) {
        guard pollTasks[job] == nil, !finishedJobs.contains(job) else { return }
        pollTasks[job] = Task {
            await poll(job: job)
        }
    }

    @MainActor
    private func poll(job: String) async {
        defer { pollTasks[job] = nil }

        while !Task.isCancelled {
            do {
                let status: BenchJobStatus = try await engine.request("/api/projects/\(projectID)/job/\(job)")
                jobStates[job] = status
                if status.isTerminal {
                    cancellingJobs.remove(job)
                    // known finished: a listing that still says running (the marker is unlinked a moment after the
                    // job's state is written) never starts a second follow
                    finishedJobs.insert(job)
                    if let message = status.errorMessage, status.stateWord != "done" {
                        runError = message
                    }
                    await load()
                    onStudyFinished?()
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                runError = "The job \(job) could not be followed: \(error.localizedDescription)"
                return
            }
            try? await Task.sleep(nanoseconds: pollNanoseconds)
        }
    }

    private func cancelAllPolls() {
        for (_, task) in pollTasks {
            task.cancel()
        }
        pollTasks = [:]
    }

    // MARK: - Running

    private func run(entry: BenchEntry, force: Bool) {
        let action = BenchEntryAction.resolve(for: entry)
        guard action.isEnabled, let runID = action.runID else { return }
        run(entryID: entry.id, runID: runID, force: force)
    }

    private func run(entryID: String, runID: String, force: Bool) {
        notice = nil
        runError = nil
        Task {
            await startAndFollow(entryID: entryID, runID: runID, force: force)
        }
    }

    @MainActor
    private func startAndFollow(entryID: String, runID: String, force: Bool) async {
        do {
            let (statusCode, data) = try await BenchHTTP.post(
                engine,
                path: "/api/projects/\(projectID)/study",
                body: BenchStudyRequestBody(id: runID, force: force)
            )
            guard (200..<300).contains(statusCode) else {
                let refusal = BenchHTTP.error(statusCode: statusCode, data: data)
                runError = refusal.displayHint.map { "\(refusal.displayMessage) \($0)" } ?? refusal.displayMessage
                await load()
                return
            }

            let response = try JSONDecoder().decode(BenchRunResponse.self, from: data)
            if let job = response.jobID {
                follow(job: job)
                if response.running == true {
                    notice = "\(runID) is already running; following its job."
                }
                await load()
            } else if response.cached == true {
                let rev = response.entry?.rev ?? listing?.head ?? headRevision
                let revText = rev.map { " for \(BenchFormat.revision($0))" } ?? ""
                notice = "\(runID) is already current\(revText); nothing to run."
                await load()
            } else if let by = response.by, by != "engine" {
                let who = by == "agent" ? "your agent" : "a person"
                notice = response.why ?? "Only \(who) can do this; nothing was run."
                await load()
            } else {
                await load()
                onStudyFinished?()
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            runError = "Running \(runID) failed: \(error.localizedDescription)"
            await load()
        }
    }

    private func cancel(entry: BenchEntry) {
        guard let job = entry.job, !cancellingJobs.contains(job) else { return }
        cancellingJobs.insert(job)
        Task {
            await requestCancel(job: job)
        }
    }

    @MainActor
    private func requestCancel(job: String) async {
        defer { cancellingJobs.remove(job) }
        do {
            let (statusCode, data) = try await BenchHTTP.post(
                engine,
                path: "/api/projects/\(projectID)/job_cancel",
                body: BenchJobCancelRequestBody(job: job)
            )
            guard (200..<300).contains(statusCode) else {
                let refusal = BenchHTTP.error(statusCode: statusCode, data: data)
                runError = refusal.displayMessage
                return
            }
            notice = "Asked to stop job \(job); it finishes the step it is on."
        } catch {
            runError = "Could not stop job \(job): \(error.localizedDescription)"
        }
    }
}

// MARK: - One Bench row

private struct BenchStudyRowView: View {
    let entry: BenchEntry
    let job: BenchJobStatus?
    let action: BenchEntryAction
    let isCancelling: Bool
    let onRun: (Bool) -> Void
    let onCancel: () -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                badgesLine

                Text(verbatim: entry.displayName)
                    .font(.subheadline.weight(.medium))

                headlineLine

                metaLine

                if let job {
                    BenchJobProgressView(job: job)
                }

                if let error = entry.error, let message = error.message, !message.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "xmark.octagon.fill")
                            .font(.caption2)
                            .foregroundStyle(.red)
                        Text(verbatim: message)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 6) {
                runButton
                    .contextMenu {
                    if action.canForceRerun {
                        Button {
                            onRun(true)
                        } label: {
                            Label("Run again (force)", systemImage: "arrow.clockwise")
                        }
                    }
                    Button {
                        onOpen()
                    } label: {
                        Label("Details", systemImage: "doc.text")
                    }
                }
                .accessibilityIdentifier("bench-run-\(entry.id)")

                if action.isRunning, entry.job != nil {
                    Button {
                        onCancel()
                    } label: {
                        if isCancelling {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label("Stop", systemImage: "stop.fill")
                                .font(.caption)
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isCancelling)
                }

                Button {
                    onOpen()
                } label: {
                    Text("Details")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture {
            onOpen()
        }
    }

    @ViewBuilder
    private var runButton: some View {
        if action.isEnabled {
            Button {
                onRun(false)
            } label: {
                Label {
                    Text(verbatim: action.title)
                } icon: {
                    Image(systemName: action.systemImage)
                }
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button {
                onOpen()
            } label: {
                Label {
                    Text(verbatim: action.title)
                } icon: {
                    Image(systemName: action.systemImage)
                }
            }
            .buttonStyle(.bordered)
        }
    }

    private var badgesLine: some View {
        HStack(spacing: 6) {
            BenchStateBadge(state: entry.state ?? "", rev: entry.rev)

            if let evidence = entry.evidence, !evidence.isEmpty {
                Text(verbatim: BenchEvidence.label(evidence))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .foregroundStyle(BenchEvidence.color(evidence))
                    .background(BenchEvidence.color(evidence).opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
            }

            if let by = entry.by, by != "engine" {
                Label {
                    Text(verbatim: BenchEvidence.byLabel(by))
                } icon: {
                    Image(systemName: by == "agent" ? "brain" : "person")
                }
                .font(.caption2.weight(.semibold))
                    .labelStyle(.titleAndIcon)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .foregroundStyle(.secondary)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
            }

            if entry.heavy == true {
                Label("minutes", systemImage: "clock")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon)
            }

            Spacer()
        }
    }

    @ViewBuilder
    private var headlineLine: some View {
        if let headline = entry.headline, !headline.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let row = entry.row, !row.isEmpty {
                    Text(verbatim: row)
                        .font(.caption.weight(.semibold).monospaced())
                        .foregroundStyle(.primary)
                }
                Text(verbatim: headline)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        } else if let why = entry.why, !why.isEmpty {
            Text(verbatim: why)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        } else if let doc = entry.doc, !doc.isEmpty {
            Text(verbatim: doc)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private var metaLine: some View {
        var parts: [String] = []
        if let groupLabel = entry.groupLabel, !groupLabel.isEmpty {
            parts.append(groupLabel)
        } else if let group = entry.group, !group.isEmpty {
            parts.append(group)
        }
        if let stage = entry.stage, !stage.isEmpty {
            parts.append(stage)
        }
        if let ran = entry.ran, let ago = BenchFormat.ago(ran) {
            parts.append("ran \(ago)")
        }
        if let seconds = entry.seconds, let duration = BenchFormat.duration(seconds) {
            parts.append("in \(duration)")
        }
        return Text(verbatim: parts.joined(separator: " · "))
            .font(.caption2)
            .foregroundStyle(.secondary)
    }
}

// MARK: - Badges and progress

/// The state badge of an entry, with the revision a stale or current result describes (`r05`).
private struct BenchStateBadge: View {
    let state: String
    let rev: Int?

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: BenchState.symbol(state))
                .font(.caption2)
            Text(verbatim: BenchState.label(state))
                .font(.caption2.weight(.bold).monospaced())
            if let rev, state.lowercased() == "current" || state.lowercased() == "stale" {
                Text(verbatim: BenchFormat.revision(rev))
                    .font(.caption2.monospaced())
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .foregroundStyle(BenchState.color(state))
        .background(BenchState.color(state).opacity(0.14), in: Capsule())
        .accessibilityIdentifier("bench-state-\(state)")
    }
}

/// A followed job: its state and steps as the server reports them.
private struct BenchJobProgressView: View {
    let job: BenchJobStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: "job \(job.id)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: BenchState.label(job.state ?? ""))
                    .font(.caption2.weight(.bold).monospaced())
                    .foregroundStyle(BenchState.color(job.state ?? ""))
            }
            ForEach(Array((job.steps ?? []).enumerated()), id: \.offset) { _, step in
                HStack(spacing: 6) {
                    Circle()
                        .fill(BenchState.color(step.state ?? ""))
                        .frame(width: 6, height: 6)
                    Text(verbatim: step.label ?? step.node ?? "")
                        .font(.caption2)
                        .lineLimit(1)
                    Spacer()
                    Text(verbatim: (step.state ?? "").lowercased())
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            if let message = job.errorMessage {
                Text(verbatim: message)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(8)
        .background(HierarchicalShapeStyle.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Detail sheet (`GET /api/projects/<id>/bench/<id>`)

private struct BenchStudyDetailSheet: View {
    let engine: any Engine
    let projectID: String
    let entry: BenchEntry
    var onRun: ((String, Bool) -> Void)?

    @State private var full: BenchEntry?
    @State private var isLoading = false
    @State private var errorMessage: String?

    private var shown: BenchEntry { full ?? entry }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if isLoading && full == nil {
                    ProgressView("Loading the entry…")
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 24)
                }

                headerSection
                statusSection
                textSection
                errorSection
                cardSection
                requirementsSection
                resultsSection
                dataSection
                runSection
            }
            .padding()
        }
        .task {
            await load()
        }
    }

    private var resolvedAction: BenchEntryAction {
        BenchEntryAction.resolve(for: shown)
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                BenchStateBadge(state: shown.state ?? "", rev: shown.rev)
                if let evidence = shown.evidence, !evidence.isEmpty {
                    Text(verbatim: BenchEvidence.label(evidence))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .foregroundStyle(BenchEvidence.color(evidence))
                        .background(BenchEvidence.color(evidence).opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                }
                Spacer()
            }
            Text(verbatim: shown.displayName)
                .font(.title3.weight(.semibold))
            Text(verbatim: metaText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var metaText: String {
        var parts: [String] = []
        parts.append(shown.groupLabel ?? shown.group ?? "")
        if let stage = shown.stage, !stage.isEmpty {
            parts.append("stage \(stage)")
        }
        if let chapter = shown.chapter, !chapter.isEmpty {
            parts.append("chapter \(chapter)")
        }
        parts.append("run by \(BenchEvidence.byLabel(shown.by))")
        if let head = shown.head {
            parts.append("head \(BenchFormat.revision(head))")
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder
    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let rev = shown.rev {
                detailRow("Describes", BenchFormat.revision(rev))
            }
            if let ran = shown.ran, let when = BenchFormat.timestamp(ran) {
                detailRow("Last run", "\(when) (\(BenchFormat.ago(ran) ?? ""))")
            }
            if let seconds = shown.seconds, let duration = BenchFormat.duration(seconds) {
                detailRow("Took", duration)
            }
            if let key = shown.key, !key.isEmpty {
                detailRow("Result key", key)
            }
            if let job = shown.job {
                detailRow("Job", job)
            }
            if shown.heavy == true {
                detailRow("Weight", "minutes, not seconds")
            }
        }
    }

    @ViewBuilder
    private var textSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let headline = shown.headline, !headline.isEmpty {
                Text(verbatim: headline)
                    .font(.body.weight(.medium))
            }
            if let doc = shown.doc, !doc.isEmpty, doc != shown.headline {
                Text(verbatim: doc)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let detail = shown.detail, !detail.isEmpty, detail != shown.headline {
                Text(verbatim: detail)
                    .font(.subheadline)
            }
            if let note = shown.note, !note.isEmpty {
                Label {
                    Text(verbatim: note)
                } icon: {
                    Image(systemName: "info.circle")
                }
                .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let why = shown.why, !why.isEmpty {
                Label {
                    Text(verbatim: why)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder
    private var errorSection: some View {
        if let error = shown.error {
            VStack(alignment: .leading, spacing: 4) {
                if let message = error.message, !message.isEmpty {
                    Text(verbatim: message)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                }
                if let hint = error.hint, !hint.isEmpty {
                    Text(verbatim: hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let feature = error.feature, !feature.isEmpty {
                    detailRow("Feature", feature)
                }
                if let params = error.params, !params.isEmpty {
                    detailRow("Parameters", params.joined(separator: ", "))
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder
    private var cardSection: some View {
        if let card = shown.card {
            VStack(alignment: .leading, spacing: 6) {
                Text("What it is")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let works = card.worksOn, !works.isEmpty {
                    detailRow("Works on", works)
                }
                if let give = card.youGive, !give.isEmpty {
                    detailRow("You give", give)
                }
                if let get = card.youGet, !get.isEmpty {
                    detailRow("You get", get)
                }
                let needs = card.needs ?? []
                if !needs.isEmpty {
                    Text(verbatim: needs.map { item in
                        let label = item.label ?? ""
                        return item.size?.isEmpty == false ? "\(label) · \(item.size ?? "")" : label
                    }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let example = card.example, let caption = example.caption, !caption.isEmpty {
                    Label {
                        Text(verbatim: caption)
                    } icon: {
                        Image(systemName: example.result == true ? "checkmark.circle" : "photo")
                    }
                    .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HierarchicalShapeStyle.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder
    private var requirementsSection: some View {
        let needs = shown.needs ?? []
        let inputs = shown.inputs ?? []
        if !needs.isEmpty || !inputs.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if !needs.isEmpty {
                    chips("Applies when", needs)
                }
                if !inputs.isEmpty {
                    chips("Keyed on", inputs)
                }
                if let tool = shown.tool, !tool.isEmpty {
                    detailRow("Same work, more options", tool)
                }
                if let app = shown.app, !app.isEmpty {
                    detailRow("Opens in the Mac app", app)
                }
            }
        }
    }

    @ViewBuilder
    private var resultsSection: some View {
        let files = fileNames(shown.files)
        let log = shown.log ?? []
        if !files.isEmpty || !log.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if !files.isEmpty {
                    Text("Files")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(files, id: \.self) { file in
                        Label {
                            Text(verbatim: file)
                        } icon: {
                            Image(systemName: "doc")
                        }
                        .font(.caption.monospaced())
                    }
                }
                if !log.isEmpty {
                    Text(verbatim: "Runs (\(log.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(Array(log.enumerated()), id: \.offset) { _, item in
                        HStack(spacing: 6) {
                            Image(systemName: item.ok == true ? "checkmark.circle" : "xmark.circle")
                                .foregroundStyle(item.ok == true ? Color.green : Color.red)
                                .font(.caption2)
                            Text(verbatim: BenchFormat.revision(item.rev))
                                .font(.caption.monospaced())
                            Text(verbatim: BenchFormat.timestamp(item.ts) ?? "")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let key = item.key, !key.isEmpty {
                                Text(verbatim: String(key.prefix(12)))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var dataSection: some View {
        if let data = shown.data, case .object = data {
            let text = data.displayText
            let limit = 6000
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "Result")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(verbatim: text.count > limit ? String(text.prefix(limit)) : text)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if text.count > limit {
                    Text(verbatim: "… \(text.count - limit) more characters")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HierarchicalShapeStyle.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder
    private var runSection: some View {
        let action = resolvedAction
        VStack(alignment: .leading, spacing: 6) {
            if let errorMessage {
                Text(verbatim: errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if action.runID != nil || action.isRunning {
                HStack(spacing: 10) {
                    Button {
                        if let runID = action.runID {
                            onRun?(runID, false)
                        }
                    } label: {
                        Label {
                            Text(verbatim: action.title)
                        } icon: {
                            Image(systemName: action.systemImage)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!action.isEnabled)

                    if action.canForceRerun, let runID = action.runID {
                        Button {
                            onRun?(runID, true)
                        } label: {
                            Label("Run again (force)", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                if let why = action.why, !action.isEnabled, !why.isEmpty {
                    Text(verbatim: why)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("A run is a study of the head: its result is current only under the key of the head's inputs, and is never marked current by hand.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .font(.caption.monospaced())
                .multilineTextAlignment(.trailing)
        }
    }

    private func chips(_ label: String, _ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: items.joined(separator: " · "))
                .font(.caption)
        }
    }

    private func fileNames(_ files: [JSONValue]?) -> [String] {
        (files ?? []).compactMap { file in
            if case .string(let name) = file {
                return name
            }
            if case .object(let dict) = file {
                return BenchJSON.string(dict["file"]) ?? BenchJSON.string(dict["name"]) ?? file.displayText
            }
            return nil
        }
    }

    @MainActor
    private func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let loaded: BenchEntry = try await engine.request("/api/projects/\(projectID)/bench/\(entry.id)")
            full = loaded
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = "The full entry could not be read: \(error.localizedDescription). The listing's row is shown."
        }
    }
}
