import SwiftUI

/// The live parameters editor for the head revision (max 50 rows per page): every parameter of the recipe with
/// its value, unit and provenance badge. A draft (the changed values) is previewed with `POST /api/projects/<id>/preview`
/// (saves nothing) for its impact or the server's refusal, and committed with `POST /api/projects/<id>/commit` carrying
/// `expect_head` (AGENTS.md rule 2); a 409, or a head that moved since, is shown with a way forward and never retried
/// on its own. Nothing here marks a value measured: a changed value becomes `assumed` on the server (rule 3).
struct ParametersView: View {
    let engine: any Engine
    let projectID: String
    let detail: ProjectDetail?
    let isLoading: Bool
    var onCommitted: ((BenchCommitResponse) -> Void)?
    var onNeedsReload: (() -> Void)?

    @State private var rows: [BenchParameterRow] = []
    @State private var draftValues: [String: Double] = [:]
    @State private var draftText: [String: String] = [:]
    @State private var draftBaseHead: Int?
    @State private var note = ""
    @State private var groupFilter = BenchParameterGroup.all
    @State private var searchText = ""
    @State private var page = 0

    @State private var previewTask: Task<Void, Never>?
    @State private var previewSequence = 0
    @State private var isPreviewing = false
    @State private var preview: BenchPreviewResponse?
    @State private var previewedValues: [String: Double]?
    @State private var previewError: BenchRequestError?

    @State private var isCommitting = false
    @State private var commitResult: BenchCommitResponse?
    @State private var commitError: BenchRequestError?
    @State private var conflict: BenchRequestError?

    private let pageSize = 50
    private let previewDebounceNanoseconds: UInt64 = 500_000_000

    // MARK: - Derived

    private var groups: [String] {
        var seen: [String] = []
        for row in rows {
            if let group = row.param.group, !group.isEmpty, !seen.contains(group) {
                seen.append(group)
            }
        }
        return seen
    }

    private var filteredRows: [BenchParameterRow] {
        var out = rows
        if case .named(let group) = groupFilter {
            out = out.filter { $0.param.group == group }
        }
        if !searchText.isEmpty {
            let needle = searchText.lowercased()
            out = out.filter {
                $0.displayLabel.lowercased().contains(needle) || $0.key.lowercased().contains(needle)
            }
        }
        return out
    }

    private var pageCount: Int {
        max(1, Int(ceil(Double(filteredRows.count) / Double(pageSize))))
    }

    private var pageRows: [BenchParameterRow] {
        let start = min(page, pageCount - 1) * pageSize
        return Array(filteredRows.dropFirst(start).prefix(pageSize))
    }

    private var nextRevision: Int? {
        BenchRevision.next(after: detail)
    }

    private var hasDraft: Bool {
        !draftValues.isEmpty
    }

    private var canCommit: Bool {
        hasDraft
            && !isPreviewing
            && previewedValues == draftValues
            && previewError == nil
            && commitError == nil
            && conflict == nil
            && !isCommitting
    }

    private var revisionOfDetail: Int? {
        detail?.project?.head
    }

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            filtersRow

            if let conflict {
                conflictCard(conflict)
            }

            listSection
            draftSection
        }
        .padding()
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .onChange(of: detail, initial: true) { _, newDetail in
            apply(detail: newDetail)
        }
        .onChange(of: projectID) { _, _ in
            reset()
        }
        .onChange(of: filteredRows.count) { _, _ in
            clampPage()
        }
        .onChange(of: groupFilter) { _, _ in
            page = 0
        }
        .onChange(of: searchText) { _, _ in
            page = 0
        }
        .onDisappear {
            previewTask?.cancel()
            previewTask = nil
        }
    }

    // MARK: - Header and filters

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Parameters")
                    .font(.headline)
                if let head = revisionOfDetail {
                    Text(verbatim: "\(rows.count) parameters · head \(BenchFormat.revision(head))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    Text(verbatim: "\(rows.count) parameters")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if hasDraft {
                Text(verbatim: "\(draftValues.count) drafted")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .foregroundStyle(.orange)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }
        }
    }

    @ViewBuilder
    private var filtersRow: some View {
        let known = groups
        if !known.isEmpty || !rows.isEmpty {
            HStack(spacing: 10) {
                Picker("Group", selection: $groupFilter) {
                    Text("All").tag(BenchParameterGroup.all)
                    ForEach(known, id: \.self) { group in
                        Text(verbatim: group).tag(BenchParameterGroup.named(group))
                    }
                }
                .pickerStyle(.menu)

                TextField("Filter by name", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
            }
        }
    }

    // MARK: - List

    @ViewBuilder
    private var listSection: some View {
        if rows.isEmpty {
            if isLoading {
                ProgressView("Loading parameters…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                Text("No parameters yet. Open a design with a recipe or a design written as code.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
            }
        } else if pageRows.isEmpty {
            Text("No parameter matches this filter.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 12)
        } else {
            VStack(spacing: 8) {
                ForEach(pageRows) { row in
                    BenchParameterRowView(
                        row: row,
                        text: textBinding(for: row),
                        isChanged: draftValues[row.key] != nil,
                        draftValue: draftValues[row.key],
                        isRefused: previewError?.namedParameters.contains(row.key) == true
                            || commitError?.namedParameters.contains(row.key) == true
                    )
                }
            }

            if pageCount > 1 {
                BenchPager(page: $page, pageCount: pageCount, total: filteredRows.count, pageSize: pageSize)
            }
        }
    }

    // MARK: - Draft, impact, refusal, commit

    @ViewBuilder
    private var draftSection: some View {
        if hasDraft || isPreviewing || previewError != nil || commitError != nil || commitResult != nil {
            VStack(alignment: .leading, spacing: 10) {
                draftHeader

                if let previewError {
                    BenchRefusalView(
                        error: previewError,
                        footnote: "The head is unchanged and nothing has been saved. The last version that built still shows."
                    )
                }

                if let preview {
                    BenchImpactView(impact: preview.impact)
                }

                if let commitError {
                    BenchRefusalView(
                        error: commitError,
                        footnote: "Nothing was committed. The head is unchanged."
                    )
                }

                if let commitResult {
                    commitBanner(commitResult)
                }

                if hasDraft {
                    TextField("Why this change? (optional, kept in history)", text: $note, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...3)

                    HStack(spacing: 10) {
                        Button {
                            commit()
                        } label: {
                            if isCommitting {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text(verbatim: "Committing…")
                                }
                            } else {
                                Text(verbatim: "Commit as \(BenchFormat.revision(nextRevision))")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canCommit)
                        .accessibilityIdentifier("bench-commit-button")

                        Button(role: .destructive) {
                            discard()
                        } label: {
                            Text("Discard")
                        }
                        .buttonStyle(.bordered)
                        .disabled(isCommitting)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var draftHeader: some View {
        HStack(spacing: 8) {
            Text(verbatim: hasDraft ? "Draft change" : "Preview")
                .font(.subheadline.weight(.semibold))
            if let base = draftBaseHead {
                Text(verbatim: "against \(BenchFormat.revision(base))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if isPreviewing {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Rebuilding…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let preview, let millis = BenchFormat.milliseconds(preview.totalSeconds) {
                Text(verbatim: "rebuilt in \(millis)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Button {
                previewTask?.cancel()
                Task { await runPreview() }
            } label: {
                Label("Preview", systemImage: "eye")
            }
            .buttonStyle(.bordered)
            .disabled(!hasDraft || isPreviewing || isCommitting || conflict != nil)
            .accessibilityIdentifier("bench-preview-button")
        }
    }

    private func commitBanner(_ result: BenchCommitResponse) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Committed as \(BenchFormat.revision(result.head))")
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: result.job == nil
                    ? "Auto-regenerate is off: the outputs are now stale until the pipeline runs."
                    : "Regenerating the solid, exports, checks and slice.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private func conflictCard(_ conflict: BenchRequestError) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("The design moved on", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text(verbatim: conflict.displayMessage)
                .font(.subheadline)
            if let hint = conflict.displayHint {
                Text(verbatim: hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button {
                    discard()
                    onNeedsReload?()
                } label: {
                    Text("Reload values")
                }
                .buttonStyle(.bordered)

                if let newHead = conflict.head {
                    Button {
                        keepEdit(on: newHead)
                    } label: {
                        Text(verbatim: "Keep my edit on \(BenchFormat.revision(newHead))")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Editing

    private func textBinding(for row: BenchParameterRow) -> Binding<String> {
        Binding(
            get: { draftText[row.key] ?? BenchFormat.trim(row.value) },
            set: { text in
                setText(text, for: row)
            }
        )
    }

    private func setText(_ text: String, for row: BenchParameterRow) {
        draftText[row.key] = text
        commitResult = nil
        guard let number = BenchFormat.parseNumber(text), abs(number - row.value) >= 1e-9 else {
            if draftValues.removeValue(forKey: row.key) != nil {
                schedulePreview()
            }
            return
        }
        draftValues[row.key] = number
        schedulePreview()
    }

    private func schedulePreview() {
        previewTask?.cancel()
        previewTask = nil
        guard hasDraft else {
            previewSequence += 1
            isPreviewing = false
            preview = nil
            previewedValues = nil
            previewError = nil
            return
        }
        previewTask = Task {
            do {
                try await Task.sleep(nanoseconds: previewDebounceNanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await runPreview()
        }
    }

    // MARK: - Preview (saves nothing)

    @MainActor
    private func runPreview() async {
        let values = draftValues
        guard !values.isEmpty else {
            previewSequence += 1
            isPreviewing = false
            preview = nil
            previewedValues = nil
            previewError = nil
            return
        }

        previewSequence += 1
        let sequence = previewSequence
        isPreviewing = true
        defer {
            if sequence == previewSequence {
                isPreviewing = false
            }
        }

        do {
            let (statusCode, data) = try await BenchHTTP.post(
                engine,
                path: "/api/projects/\(projectID)/preview",
                body: BenchPreviewRequestBody(values: values)
            )
            guard sequence == previewSequence else { return }
            if (200..<300).contains(statusCode) {
                preview = try JSONDecoder().decode(BenchPreviewResponse.self, from: data)
                previewedValues = values
                previewError = nil
            } else {
                previewError = BenchHTTP.error(statusCode: statusCode, data: data)
                preview = nil
                previewedValues = nil
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, sequence == previewSequence else { return }
            previewError = BenchRequestError(
                statusCode: 0,
                message: error.localizedDescription,
                hint: nil,
                head: nil,
                movedBy: nil,
                refined: [],
                feature: nil,
                params: [],
                kind: nil
            )
            preview = nil
            previewedValues = nil
        }
    }

    // MARK: - Commit (with expect_head)

    private func commit() {
        guard canCommit else { return }
        previewTask?.cancel()
        previewTask = nil
        isCommitting = true
        commitError = nil
        Task { await performCommit() }
    }

    @MainActor
    private func performCommit() async {
        defer { isCommitting = false }

        let values = draftValues
        let base = draftBaseHead

        // The head the draft was built on, read once more before anything is written. The commit carries expect_head
        // too (Studio.commit refuses a moved head with 409), so a refusal is the server's either way.
        if let base {
            do {
                let (statusCode, data) = try await BenchHTTP.get(engine, path: "/api/projects/\(projectID)/stamp")
                if (200..<300).contains(statusCode),
                   let stamp = try? JSONDecoder().decode(BenchStamp.self, from: data),
                   stamp.head != base {
                    conflict = BenchRequestError(
                        statusCode: 409,
                        message: "The design moved on: head is \(BenchFormat.revision(stamp.head)), not \(BenchFormat.revision(base)).",
                        hint: "Your draft was built on \(BenchFormat.revision(base)). Reload its values, or keep your edit against \(BenchFormat.revision(stamp.head)) and preview it again.",
                        head: stamp.head,
                        movedBy: nil,
                        refined: [],
                        feature: nil,
                        params: [],
                        kind: nil
                    )
                    return
                }
            } catch {
                ProbeLog.shared.log("bench", "GET /stamp before commit failed: \(error.localizedDescription)")
            }
        }

        do {
            let (statusCode, data) = try await BenchHTTP.post(
                engine,
                path: "/api/projects/\(projectID)/commit",
                body: BenchCommitRequestBody(values: values, note: note, origin: "user", expectHead: base)
            )
            if (200..<300).contains(statusCode) {
                let result = try JSONDecoder().decode(BenchCommitResponse.self, from: data)
                commitResult = result
                clearDraft()
                onCommitted?(result)
            } else {
                let refusal = BenchHTTP.error(statusCode: statusCode, data: data)
                if refusal.isHeadConflict {
                    conflict = refusal
                } else {
                    commitError = refusal
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            commitError = BenchRequestError(
                statusCode: 0,
                message: error.localizedDescription,
                hint: nil,
                head: nil,
                movedBy: nil,
                refined: [],
                feature: nil,
                params: [],
                kind: nil
            )
        }
    }

    // MARK: - Draft bookkeeping

    private func discard() {
        clearDraft()
        conflict = nil
    }

    private func clearDraft() {
        previewTask?.cancel()
        previewTask = nil
        previewSequence += 1
        draftValues = [:]
        draftText = [:]
        note = ""
        isPreviewing = false
        preview = nil
        previewedValues = nil
        previewError = nil
        commitError = nil
    }

    private func keepEdit(on newHead: Int) {
        draftBaseHead = newHead
        conflict = nil
        preview = nil
        previewedValues = nil
        previewError = nil
        commitError = nil
        onNeedsReload?()
        schedulePreview()
    }

    private func reset() {
        clearDraft()
        conflict = nil
        commitResult = nil
        rows = []
        draftBaseHead = nil
        page = 0
    }

    /// Joins the recipe's parameters with the head's values; a draft against an older head is said, never dropped.
    /// A detail of another design (the selection just changed) reads as none.
    private func apply(detail: ProjectDetail?) {
        let mine: ProjectDetail? = (detail?.project?.id == projectID) ? detail : nil
        let newRows = mine.map { BenchParameterRow.rows(from: $0) } ?? []
        let newHead = mine?.project?.head
        let headChanged = newHead != draftBaseHead

        if headChanged, hasDraft, let base = draftBaseHead, let newHead {
            conflict = BenchRequestError(
                statusCode: 409,
                message: "The design moved on: head is \(BenchFormat.revision(newHead)), not \(BenchFormat.revision(base)).",
                hint: "Your draft was built on \(BenchFormat.revision(base)). Reload its values, or keep your edit against \(BenchFormat.revision(newHead)) and preview it again.",
                head: newHead,
                movedBy: nil,
                refined: [],
                feature: nil,
                params: [],
                kind: nil
            )
        }

        if headChanged {
            draftBaseHead = newHead
            previewTask?.cancel()
            previewTask = nil
            previewSequence += 1
            isPreviewing = false
            preview = nil
            previewedValues = nil
            previewError = nil
        }

        rows = newRows

        if !draftValues.isEmpty {
            let keys = Set(newRows.map(\.key))
            for key in draftValues.keys where !keys.contains(key) {
                draftValues.removeValue(forKey: key)
                draftText.removeValue(forKey: key)
            }
        }

        clampPage()
    }

    private func clampPage() {
        page = min(max(0, page), pageCount - 1)
    }
}

// MARK: - Group filter

/// The parameters editor's group filter: every group, or one of the recipe's (`brief`, `interface`, `form`, `process`).
private enum BenchParameterGroup: Hashable {
    case all
    case named(String)
}

// MARK: - Pager

/// Previous / Next with "page N of M" (max `pageSize` rows per page).
struct BenchPager: View {
    @Binding var page: Int
    let pageCount: Int
    let total: Int
    let pageSize: Int

    var body: some View {
        HStack {
            Button {
                if page > 0 {
                    page -= 1
                }
            } label: {
                Label("Previous", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)
            .disabled(page <= 0)

            Spacer()

            Text(verbatim: "Page \(page + 1) of \(pageCount) · \(total) rows · \(pageSize) per page")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)

            Spacer()

            Button {
                if page < pageCount - 1 {
                    page += 1
                }
            } label: {
                Label("Next", systemImage: "chevron.right")
            }
            .buttonStyle(.bordered)
            .disabled(page >= pageCount - 1)
        }
        .padding(.top, 4)
        .labelStyle(.titleAndIcon)
    }
}

// MARK: - One parameter row

private struct BenchParameterRowView: View {
    let row: BenchParameterRow
    let text: Binding<String>
    let isChanged: Bool
    let draftValue: Double?
    let isRefused: Bool

    private var unit: String { row.unitLabel }

    private var currentValue: Double {
        draftValue ?? row.value
    }

    private var isOutOfRange: Bool {
        guard isChanged else { return false }
        if let min = row.param.min, currentValue < min - 1e-9 {
            return true
        }
        if let max = row.param.max, currentValue > max + 1e-9 {
            return true
        }
        return false
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: row.displayLabel)
                        .font(.subheadline.weight(.medium))
                    BenchProvenanceBadge(word: row.provenance)
                    if isChanged {
                        Text("DRAFT")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .foregroundStyle(.orange)
                            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                    }
                    if row.isMeasured, isChanged {
                        Text("becomes assumed")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }

                if let doc = row.param.doc, !doc.isEmpty {
                    Text(verbatim: doc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 6) {
                    Text(verbatim: rangeLine)
                        .font(.caption2.monospaced())
                        .foregroundStyle(isOutOfRange ? Color.red : Color.secondary)
                    if let feature = row.param.feature, !feature.isEmpty {
                        Text(verbatim: "· \(feature)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if isChanged {
                    Text(verbatim: "head value \(BenchFormat.trim(row.value))\(unitSuffix)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 4) {
                if let choices = row.param.choices, choices.count > 1 {
                    Picker(row.displayLabel, selection: choiceBinding) {
                        ForEach(choices, id: \.self) { choice in
                            Text(verbatim: choice).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 160)
                } else {
                    TextField("value", text: text)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                        .foregroundStyle(isOutOfRange || isRefused ? Color.red : Color.primary)
                        .accessibilityIdentifier("bench-param-value-\(row.key)")
                }
                if !unit.isEmpty {
                    Text(verbatim: unit)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(
            (isRefused ? Color.red : (isChanged ? Color.orange : Color.clear)).opacity(isChanged || isRefused ? 0.08 : 0),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isRefused ? Color.red.opacity(0.6) : Color.clear, lineWidth: 1)
        }
    }

    private var unitSuffix: String {
        unit.isEmpty ? "" : " \(unit)"
    }

    private var rangeLine: String {
        var parts: [String] = []
        if let group = row.param.group, !group.isEmpty {
            parts.append(group)
        }
        if let min = row.param.min, let max = row.param.max {
            let range = "\(BenchFormat.trim(min))–\(BenchFormat.trim(max))"
            parts.append(unit.isEmpty ? range : range + " " + unit)
        }
        if let step = row.param.step {
            parts.append("step \(BenchFormat.trim(step))")
        }
        return parts.joined(separator: " · ")
    }

    private var choiceBinding: Binding<String> {
        Binding(
            get: {
                if let draftValue {
                    let match = row.param.choices?.first { BenchFormat.parseNumber($0) == draftValue }
                    if let match {
                        return match
                    }
                }
                return row.param.choices?.first { BenchFormat.parseNumber($0) == row.value }
                    ?? row.param.choices?.first ?? ""
            },
            set: { choice in
                guard let number = BenchFormat.parseNumber(choice) else { return }
                text.wrappedValue = BenchFormat.trim(number)
            }
        )
    }
}

// MARK: - Badges

/// The provenance badge of a value (AGENTS.md rule 3): `measured` only when the head's revision says so.
private struct BenchProvenanceBadge: View {
    let word: String

    var body: some View {
        Text(verbatim: BenchEvidence.provenanceLabel(word))
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(BenchEvidence.color(word))
            .background(BenchEvidence.color(word).opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityIdentifier("bench-provenance-\(word)")
    }
}

// MARK: - Impact (what committing would touch)

private struct BenchImpactView: View {
    let impact: BenchImpact?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let impact, impact.hasContent {
                parameterDeltas(impact)
                features(impact)
                interfaces(impact)
                consequences(impact)
                invalidates(impact)
            } else {
                Text("No impact reported: the candidate built without a change to record.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func parameterDeltas(_ impact: BenchImpact) -> some View {
        if let params = impact.params, !params.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "Parameters (\(params.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(params) { delta in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: delta.label ?? delta.key)
                            .font(.caption.weight(.medium))
                        Spacer()
                        Text(verbatim: fromText(delta.from))
                            .font(.caption.monospaced())
                            .strikethrough()
                            .foregroundStyle(.secondary)
                        Image(systemName: "arrow.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(verbatim: toText(delta.to, unit: delta.unit))
                            .font(.caption.monospaced().weight(.semibold))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func features(_ impact: BenchImpact) -> some View {
        if let features = impact.features, !features.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "Features touched (\(features.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(features) { feature in
                    HStack(spacing: 6) {
                        Text(verbatim: feature.label ?? feature.id)
                            .font(.caption)
                        Text(verbatim: feature.change ?? "changed")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .foregroundStyle(.purple)
                            .background(Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                        if let role = feature.role, !role.isEmpty {
                            Text(verbatim: role)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func interfaces(_ impact: BenchImpact) -> some View {
        let derived = impact.derived ?? []
        let touching = derived.filter { $0.interface == true }
        if !touching.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Label("Interface dimensions change", systemImage: "ruler")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                ForEach(touching) { delta in
                    deltaLine(label: delta.label ?? delta.key, from: delta.from, to: delta.to, unit: delta.unit)
                }
            }
        } else if !(impact.params ?? []).isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Interfaces")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("No interface dimension changes. Fit is unaffected by this draft.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func consequences(_ impact: BenchImpact) -> some View {
        let others = (impact.derived ?? []).filter { $0.interface != true }
        if !others.isEmpty || !(impact.metrics ?? []).isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Consequences")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(others) { delta in
                    deltaLine(label: delta.label ?? delta.key, from: delta.from, to: delta.to, unit: delta.unit)
                }
                ForEach(impact.metrics ?? []) { metric in
                    deltaLine(label: metric.label ?? metric.key, from: metric.from, to: metric.to, unit: metric.unit)
                }
            }
        }
    }

    private func deltaLine(label: String, from: Double?, to: Double?, unit: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label)
                .font(.caption)
            Spacer()
            Text(verbatim: fromText(from))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            Image(systemName: "arrow.right")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(verbatim: toText(to, unit: unit))
                .font(.caption.monospaced())
        }
    }

    @ViewBuilder
    private func invalidates(_ impact: BenchImpact) -> some View {
        let nodes = impact.invalidates ?? []
        let nodeList = nodes.joined(separator: ", ")
        if !nodes.isEmpty || impact.revokesApproval == true {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "Committing makes \(nodeList) stale; they are regenerated for the next revision.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if impact.revokesApproval == true {
                    Text("The release of the approved revision will no longer describe the current design.")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func fromText(_ value: Double?) -> String {
        BenchFormat.trim(value)
    }

    private func toText(_ value: Double?, unit: String?) -> String {
        let number = BenchFormat.trim(value)
        guard let unit, !unit.isEmpty else { return number }
        return "\(number) \(unit)"
    }
}

// MARK: - A refusal, in the server's words

private struct BenchRefusalView: View {
    let error: BenchRequestError
    let footnote: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: error.isHeadConflict ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(error.isHeadConflict ? Color.orange : Color.red)
                Text(verbatim: error.displayMessage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(error.isHeadConflict ? Color.orange : Color.red)
            }
            if let hint = error.displayHint {
                Text(verbatim: hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let feature = error.feature, !feature.isEmpty {
                Text(verbatim: "Feature: \(feature)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !error.namedParameters.isEmpty {
                let named = error.namedParameters.sorted().joined(separator: ", ")
                Text(verbatim: "Parameter(s): \(named)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: footnote)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            (error.isHeadConflict ? Color.orange : Color.red).opacity(0.1),
            in: RoundedRectangle(cornerRadius: 8)
        )
    }
}
