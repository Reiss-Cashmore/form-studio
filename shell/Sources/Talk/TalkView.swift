import SwiftUI

/// Top-level Talk workspace combining `ConversationListView`, paginated transcript, live `ChatClient` streaming,
/// `AttachmentDocumentPicker` / `IncomingFileInbox` uploads via `EngineUploader`, and `ComposerView`.
struct TalkView: View {
    @ObservedObject var appState: AppState
    let projectID: String?

    @StateObject private var controller = TalkController()
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var showConversationSidebar = true
    @State private var showConversationSheet = false
    @State private var showDocumentPicker = false

    init(appState: AppState, projectID: String? = nil) {
        self.appState = appState
        self.projectID = projectID
    }

    var body: some View {
        HStack(spacing: 0) {
            if horizontalSizeClass == .regular && showConversationSidebar {
                ConversationListView(
                    conversations: controller.visibleConversations,
                    selectedConversationID: conversationSelectionBinding,
                    isLoading: controller.isLoadingConversations,
                    isCreating: controller.isCreatingConversation,
                    hasMore: controller.hasMoreConversations,
                    onNewConversation: {
                        Task { await controller.createConversation(using: appState, projectID: projectID) }
                    },
                    onLoadMore: {
                        controller.loadMoreConversations()
                    },
                    onRefresh: {
                        Task { await controller.loadConversations(using: appState) }
                    }
                )
                .frame(width: 270)

                Divider()
            }

            chatWorkspace
        }
        .task(id: appState.engine.baseURL) {
            await controller.loadConversations(using: appState)
        }
        .sheet(isPresented: $showConversationSheet) {
            NavigationStack {
                ConversationListView(
                    conversations: controller.visibleConversations,
                    selectedConversationID: Binding(
                        get: { controller.selectedConversationID },
                        set: { newID in
                            showConversationSheet = false
                            Task { await controller.selectConversation(newID, using: appState) }
                        }
                    ),
                    isLoading: controller.isLoadingConversations,
                    isCreating: controller.isCreatingConversation,
                    hasMore: controller.hasMoreConversations,
                    onNewConversation: {
                        showConversationSheet = false
                        Task { await controller.createConversation(using: appState, projectID: projectID) }
                    },
                    onLoadMore: {
                        controller.loadMoreConversations()
                    },
                    onRefresh: {
                        Task { await controller.loadConversations(using: appState) }
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showConversationSheet = false }
                    }
                }
            }
        }
        .sheet(isPresented: $showDocumentPicker) {
            AttachmentDocumentPicker(
                onPick: { urls in
                    showDocumentPicker = false
                    if let first = urls.first {
                        Task { await controller.attachFile(url: first, using: appState, projectID: projectID) }
                    }
                },
                onCancel: {
                    showDocumentPicker = false
                }
            )
        }
    }

    private var conversationSelectionBinding: Binding<String?> {
        Binding(
            get: { controller.selectedConversationID },
            set: { newID in
                Task { await controller.selectConversation(newID, using: appState) }
            }
        )
    }

    private var chatWorkspace: some View {
        VStack(spacing: 0) {
            chatHeader

            Divider()

            transcriptScrollView

            AttachmentStatusBar(
                inbox: appState.inbox,
                activeUpload: controller.activeUpload,
                stagedAttachments: controller.stagedAttachments,
                onCancelUpload: {
                    controller.cancelActiveUpload()
                },
                onAttachIncomingURL: { url in
                    appState.inbox.remove(url)
                    Task { await controller.attachFile(url: url, using: appState, projectID: projectID) }
                },
                onRemoveStaged: { attachment in
                    controller.removeStagedAttachment(attachment)
                }
            )
            .padding(.top, 4)

            ComposerView(
                text: $controller.composerText,
                placeholder: composerPlaceholder,
                isStreaming: controller.isStreaming,
                isUploading: controller.activeUpload != nil,
                liveStatusText: controller.liveStatusText,
                onAttach: {
                    showDocumentPicker = true
                },
                onSend: {
                    Task { await controller.sendMessage(using: appState, projectID: projectID) }
                },
                onStop: {
                    Task { await controller.stopStreaming(using: appState) }
                }
            )
        }
    }

    private var chatHeader: some View {
        HStack(spacing: 10) {
            Button {
                if horizontalSizeClass == .regular {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showConversationSidebar.toggle()
                    }
                } else {
                    showConversationSheet = true
                }
            } label: {
                Image(systemName: "sidebar.left")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("Toggle conversations")

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: controller.activeConversationTitle)
                    .font(.headline)
                    .lineLimit(1)

                if let subtitle = controller.agentSubtitle(from: appState.studio) {
                    Text(verbatim: subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if controller.isLoadingTranscript {
                ProgressView()
                    .controlSize(.small)
            }

            Button("New Chat") {
                controller.startFreshChat()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(controller.isStreaming)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var transcriptScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if controller.hasEarlierMessages {
                        Button {
                            controller.loadEarlierMessages()
                        } label: {
                            HStack {
                                Spacer()
                                Text("Load earlier messages")
                                    .font(.caption.weight(.medium))
                                Spacer()
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.bottom, 4)
                    }

                    if controller.visibleItems.isEmpty && !controller.isLoadingTranscript && !controller.isStreaming {
                        emptyTranscriptPrompt
                    } else {
                        ForEach(controller.visibleItems) { item in
                            MessageBubbleView(item: item)
                                .id(item.id)
                        }

                        if !controller.streamingLiveText.isEmpty {
                            MessageBubbleView(
                                item: TalkTranscriptItem(
                                    id: "live-streaming-bubble",
                                    kind: .assistant(text: controller.streamingLiveText, isStreaming: true)
                                )
                            )
                            .id("live-streaming-bubble")
                        }
                    }

                    Color.clear
                        .frame(height: 1)
                        .id("talk-bottom-anchor")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .onChange(of: controller.scrollTrigger) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo("talk-bottom-anchor", anchor: .bottom)
                }
            }
        }
    }

    private var emptyTranscriptPrompt: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Describe the part you need.")
                .font(.title3.weight(.semibold))
            Text("Ask about this design or describe something new. Attach photos, STEP, STL, or PDFs below.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var composerPlaceholder: String {
        if let projectName = appState.selectedProjectDetail?.project?.name, !projectName.isEmpty {
            return "Ask about \(projectName), or describe something new…"
        }
        return "Describe what you want to design…"
    }
}

// MARK: - Talk Controller

@MainActor
private final class TalkController: ObservableObject {
    @Published var conversations: [ConversationSummary] = []
    @Published var selectedConversationID: String?
    @Published var selectedConversationDetail: ConversationDetail?
    @Published var transcriptItems: [TalkTranscriptItem] = []
    @Published var stagedAttachments: [ConversationAttachment] = []
    @Published var activeUpload: ActiveAttachmentUpload?
    @Published var composerText = ""

    @Published var isLoadingConversations = false
    @Published var isCreatingConversation = false
    @Published var isLoadingTranscript = false
    @Published var isStreaming = false
    @Published var streamingLiveText = ""
    @Published var liveStatusText: String?
    @Published var scrollTrigger = 0

    @Published private var conversationPageLimit = 50
    @Published private var transcriptWindowLimit = 50

    private var streamTask: Task<Void, Never>?
    private var activeJobID: String?
    private var uploadCancellationToken: UploadCancellationToken?

    var visibleConversations: [ConversationSummary] {
        Array(conversations.prefix(conversationPageLimit))
    }

    var hasMoreConversations: Bool {
        conversations.count > conversationPageLimit
    }

    var visibleItems: [TalkTranscriptItem] {
        if transcriptItems.count <= transcriptWindowLimit {
            return transcriptItems
        }
        return Array(transcriptItems.suffix(transcriptWindowLimit))
    }

    var hasEarlierMessages: Bool {
        transcriptItems.count > transcriptWindowLimit
    }

    var activeConversationTitle: String {
        if let title = selectedConversationDetail?.title, !title.isEmpty {
            return title
        }
        if let id = selectedConversationID,
           let match = conversations.first(where: { $0.id == id }),
           let title = match.title, !title.isEmpty {
            return title
        }
        return "Talk"
    }

    func agentSubtitle(from studio: StudioSnapshot?) -> String? {
        if let label = selectedConversationDetail?.resolvedLabel, !label.isEmpty {
            if let model = selectedConversationDetail?.resolvedModel, !model.isEmpty {
                return "\(label) · \(model)"
            }
            return label
        }
        guard case .object(let chatObj)? = studio?.chat else { return nil }
        let label = chatObj["label"]?.talkString
        let model = chatObj["model"]?.talkString
        switch (label, model) {
        case (.some(let l), .some(let m)) where !l.isEmpty && !m.isEmpty:
            return "\(l) · \(m)"
        case (.some(let l), _) where !l.isEmpty:
            return l
        default:
            return nil
        }
    }

    func loadMoreConversations() {
        conversationPageLimit += 50
    }

    func loadEarlierMessages() {
        transcriptWindowLimit += 50
    }

    func startFreshChat() {
        streamTask?.cancel()
        streamTask = nil
        activeJobID = nil
        isStreaming = false
        streamingLiveText = ""
        liveStatusText = nil
        selectedConversationID = nil
        selectedConversationDetail = nil
        transcriptItems = []
        stagedAttachments = []
        transcriptWindowLimit = 50
    }

    func loadConversations(using appState: AppState) async {
        guard !appState.isSmokeMode else { return }
        guard !isLoadingConversations else { return }
        isLoadingConversations = true
        defer { isLoadingConversations = false }

        do {
            let response: ConversationsListResponse = try await appState.engine.request("/api/conversations")
            conversations = response.conversations
        } catch {
            ProbeLog.shared.log("talk", "GET /api/conversations failed: \(error.localizedDescription)")
        }
    }

    func createConversation(using appState: AppState, projectID: String?) async {
        guard !appState.isSmokeMode else { return }
        guard !isCreatingConversation else { return }
        isCreatingConversation = true
        defer { isCreatingConversation = false }

        do {
            var payload: [String: JSONValue] = [:]
            if let projectID, !projectID.isEmpty {
                payload["project"] = .string(projectID)
            }
            let body = try JSONEncoder().encode(payload)
            let created: ConversationSummary = try await appState.engine.request(
                "/api/conversations",
                method: "POST",
                body: body
            )
            conversations.removeAll { $0.id == created.id }
            conversations.insert(created, at: 0)
            selectedConversationID = created.id
            selectedConversationDetail = nil
            transcriptItems = []
            stagedAttachments = []
            transcriptWindowLimit = 50
        } catch {
            appendError("Could not create conversation: \(error.localizedDescription)")
        }
    }

    func selectConversation(_ id: String?, using appState: AppState) async {
        selectedConversationID = id
        selectedConversationDetail = nil
        transcriptItems = []
        stagedAttachments = []
        transcriptWindowLimit = 50

        guard let id, !appState.isSmokeMode else { return }
        isLoadingTranscript = true
        defer { isLoadingTranscript = false }

        do {
            let detail: ConversationDetail = try await appState.engine.request("/api/conversations/\(id)?from=0")
            guard selectedConversationID == id else { return }
            selectedConversationDetail = detail
            transcriptItems = parseItems(detail.items ?? [])
            scrollTrigger += 1
        } catch {
            guard selectedConversationID == id else { return }
            appendError("Could not load conversation: \(error.localizedDescription)")
        }
    }

    func attachFile(url: URL, using appState: AppState, projectID: String?) async {
        guard !appState.isSmokeMode else { return }
        let filename = url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
        let token = UploadCancellationToken()
        uploadCancellationToken = token
        activeUpload = ActiveAttachmentUpload(
            filename: filename,
            progress: UploadProgress(bytesSent: 0, totalBytes: 0)
        )

        defer {
            activeUpload = nil
            uploadCancellationToken = nil
        }

        do {
            let data = try await TalkFileReader.readData(from: url)
            let sessionID = try await ensureConversationID(using: appState, projectID: projectID, draft: true)
            let uploader = EngineUploader(engine: appState.engine)
            let result = try await uploader.attachToConversation(
                sessionID: sessionID,
                filename: filename,
                data: data,
                cancellationToken: token,
                onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.activeUpload?.progress = progress
                    }
                }
            )
            let decoded = try JSONDecoder().decode(UploadAttachmentResponse.self, from: result.data)
            for attachment in decoded.attachments {
                stagedAttachments.append(attachment)
                transcriptItems.append(
                    TalkTranscriptItem(
                        id: "act-\(UUID().uuidString)",
                        kind: .activity(by: "you", text: "attached \(attachment.name)")
                    )
                )
            }
            scrollTrigger += 1
        } catch is CancellationError {
            ProbeLog.shared.log("upload", "Attachment upload cancelled by user")
        } catch {
            appendError("Upload failed: \(error.localizedDescription)")
        }
    }

    func cancelActiveUpload() {
        uploadCancellationToken?.cancel()
    }

    func removeStagedAttachment(_ attachment: ConversationAttachment) {
        stagedAttachments.removeAll { $0.id == attachment.id }
    }

    func sendMessage(using appState: AppState, projectID: String?) async {
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isStreaming else { return }

        let attachmentsToSend = stagedAttachments
        composerText = ""
        stagedAttachments = []
        isStreaming = true
        streamingLiveText = ""
        liveStatusText = "Sending…"

        transcriptItems.append(
            TalkTranscriptItem(
                id: "user-\(UUID().uuidString)",
                kind: .user(text: trimmed, attachments: attachmentsToSend.map(\.name))
            )
        )
        scrollTrigger += 1

        if appState.isSmokeMode {
            isStreaming = false
            liveStatusText = nil
            return
        }

        streamTask?.cancel()
        streamTask = Task { [weak self] in
            guard let self else { return }
            if !attachmentsToSend.isEmpty {
                await self.sendWithAttachments(
                    message: trimmed,
                    attachments: attachmentsToSend,
                    using: appState,
                    projectID: projectID
                )
            } else {
                await self.sendViaChatClient(
                    message: trimmed,
                    using: appState,
                    projectID: projectID
                )
            }
        }
    }

    func stopStreaming(using appState: AppState) async {
        let jobID = activeJobID
        streamTask?.cancel()
        streamTask = nil
        activeJobID = nil
        isStreaming = false
        streamingLiveText = ""
        liveStatusText = nil

        if let jobID, !jobID.isEmpty, !appState.isSmokeMode {
            let emptyBody = Data("{}".utf8)
            let _: StopResponse? = try? await appState.engine.request(
                "/api/chat/\(jobID)/stop",
                method: "POST",
                body: emptyBody
            )
        }
    }

    // MARK: - Streaming Paths

    private func sendViaChatClient(message: String, using appState: AppState, projectID: String?) async {
        let client = ChatClient(engine: appState.engine)
        let stream = client.send(message: message, project: projectID, session: selectedConversationID)

        do {
            for try await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .started(let jobID):
                    activeJobID = jobID
                    liveStatusText = "Thinking…"
                case .chunk(let text, let isLive):
                    if isLive {
                        streamingLiveText += text
                        liveStatusText = "Writing…"
                    } else {
                        streamingLiveText = ""
                        transcriptItems.append(
                            TalkTranscriptItem(
                                id: "assistant-\(UUID().uuidString)",
                                kind: .assistant(text: text, isStreaming: false)
                            )
                        )
                    }
                    scrollTrigger += 1
                case .event(let ev):
                    applyStreamEvent(ev)
                case .done(let outcome):
                    finishStreaming(
                        conversationID: outcome.conversation ?? outcome.session,
                        state: outcome.state,
                        error: outcome.error,
                        using: appState,
                        projectID: projectID
                    )
                }
            }
        } catch is CancellationError {
            isStreaming = false
            streamingLiveText = ""
            liveStatusText = nil
        } catch {
            appendError(error.localizedDescription)
            isStreaming = false
            streamingLiveText = ""
            liveStatusText = nil
        }
    }

    private func sendWithAttachments(
        message: String,
        attachments: [ConversationAttachment],
        using appState: AppState,
        projectID: String?
    ) async {
        do {
            let sessionID = try await ensureConversationID(using: appState, projectID: projectID, draft: true)
            var payload: [String: JSONValue] = [
                "message": .string(message),
                "attachments": .array(attachments.map { .string($0.id) })
            ]
            if let projectID, !projectID.isEmpty {
                payload["project"] = .string(projectID)
            }
            let body = try JSONEncoder().encode(payload)
            let startResp: ConversationSendResponse = try await appState.engine.request(
                "/api/conversations/\(sessionID)/send",
                method: "POST",
                body: body
            )
            let jobID = startResp.id
            activeJobID = jobID
            try await pollChatJob(jobID: jobID, using: appState, projectID: projectID)
        } catch is CancellationError {
            isStreaming = false
            streamingLiveText = ""
            liveStatusText = nil
        } catch {
            appendError(error.localizedDescription)
            isStreaming = false
            streamingLiveText = ""
            liveStatusText = nil
        }
    }

    private func pollChatJob(jobID: String, using appState: AppState, projectID: String?) async throws {
        var nextCursor = 1
        var consecutiveErrors = 0
        var lastLiveText = ""

        while !Task.isCancelled {
            let poll: ChatPollResponse
            do {
                poll = try await appState.engine.request("/api/chat/\(jobID)?from=\(nextCursor)")
                consecutiveErrors = 0
            } catch {
                consecutiveErrors += 1
                if consecutiveErrors >= 5 {
                    throw error
                }
                try await Task.sleep(nanoseconds: 1_500_000_000)
                continue
            }

            for ev in poll.events {
                if case .object(let obj) = ev, obj["t"]?.talkString == "text", let text = obj["text"]?.talkString, !text.isEmpty {
                    streamingLiveText = ""
                    transcriptItems.append(
                        TalkTranscriptItem(
                            id: "assistant-\(UUID().uuidString)",
                            kind: .assistant(text: text, isStreaming: false)
                        )
                    )
                    scrollTrigger += 1
                } else {
                    applyStreamEvent(ev)
                }
            }

            if case .object(let liveObj)? = poll.live,
               liveObj["kind"]?.talkString == "text",
               let liveText = liveObj["text"]?.talkString,
               liveText != lastLiveText {
                lastLiveText = liveText
                streamingLiveText = liveText
                liveStatusText = "Writing…"
                scrollTrigger += 1
            }

            nextCursor = poll.next

            if poll.state != "running" {
                finishStreaming(
                    conversationID: poll.conversation ?? poll.session,
                    state: poll.state,
                    error: poll.error,
                    using: appState,
                    projectID: projectID
                )
                return
            }

            try await Task.sleep(nanoseconds: 700_000_000)
        }
    }

    private func finishStreaming(
        conversationID: String?,
        state: String,
        error: String?,
        using appState: AppState,
        projectID: String?
    ) {
        activeJobID = nil
        isStreaming = false
        streamingLiveText = ""
        liveStatusText = nil

        if let conversationID, !conversationID.isEmpty {
            selectedConversationID = conversationID
        }
        if state == "failed" {
            appendError(error ?? "Agent stopped with an error.")
        }
        scrollTrigger += 1

        Task {
            await loadConversations(using: appState)
            await appState.refreshStudio()
            if let projectID {
                await appState.loadProject(id: projectID)
            }
        }
    }

    // MARK: - Helpers

    private func ensureConversationID(using appState: AppState, projectID: String?, draft: Bool) async throws -> String {
        if let existing = selectedConversationID, !existing.isEmpty {
            return existing
        }
        var payload: [String: JSONValue] = ["draft": .bool(draft)]
        if let projectID, !projectID.isEmpty {
            payload["project"] = .string(projectID)
        }
        let body = try JSONEncoder().encode(payload)
        let created: ConversationSummary = try await appState.engine.request(
            "/api/conversations",
            method: "POST",
            body: body
        )
        selectedConversationID = created.id
        conversations.removeAll { $0.id == created.id }
        conversations.insert(created, at: 0)
        return created.id
    }

    private func applyStreamEvent(_ ev: JSONValue) {
        guard case .object(let obj) = ev else { return }
        let kind = obj["t"]?.talkString ?? ""
        switch kind {
        case "start", "text":
            break
        case "tool":
            let toolID = obj["id"]?.talkString ?? UUID().uuidString
            let name = obj["name"]?.talkString ?? "tool"
            let input = obj["input"]?.talkString
            liveStatusText = "Running \(name)…"
            transcriptItems.append(
                TalkTranscriptItem(
                    id: "tool-\(toolID)",
                    kind: .tool(id: toolID, name: name, input: input, ok: nil, statusText: "…")
                )
            )
            scrollTrigger += 1
        case "result":
            let toolID = obj["id"]?.talkString ?? ""
            let ok = obj["ok"]?.talkBool ?? true
            let hasImage = obj["image"] != nil
            let statusText = ok ? (hasImage ? "looked" : "done") : "error"
            if let idx = transcriptItems.lastIndex(where: {
                if case .tool(let id, _, _, _, _) = $0.kind { return id == toolID }
                return false
            }), case .tool(let id, let name, let input, _, _) = transcriptItems[idx].kind {
                transcriptItems[idx] = TalkTranscriptItem(
                    id: transcriptItems[idx].id,
                    kind: .tool(id: id, name: name, input: input, ok: ok, statusText: statusText)
                )
            }
        case "act":
            let by = obj["by"]?.talkString ?? "agent"
            let text = obj["text"]?.talkString ?? ""
            if !text.isEmpty {
                transcriptItems.append(
                    TalkTranscriptItem(id: "act-\(UUID().uuidString)", kind: .activity(by: by, text: text))
                )
                scrollTrigger += 1
            }
        case "end":
            let turns = obj["turns"]?.talkInt
            let model = obj["model"]?.talkString
            var parts: [String] = []
            if let turns { parts.append("\(turns) steps") }
            if let model, !model.isEmpty { parts.append(model) }
            if !parts.isEmpty {
                transcriptItems.append(
                    TalkTranscriptItem(
                        id: "end-\(UUID().uuidString)",
                        kind: .summary(text: parts.joined(separator: " · "))
                    )
                )
            }
        case "error":
            if let text = obj["text"]?.talkString, !text.isEmpty {
                appendError(text)
            }
        default:
            break
        }
    }

    private func parseItems(_ rawItems: [JSONValue]) -> [TalkTranscriptItem] {
        var result: [TalkTranscriptItem] = []
        var toolIndices: [String: Int] = [:]

        for (offset, raw) in rawItems.enumerated() {
            guard case .object(let obj) = raw else { continue }
            let kind = obj["t"]?.talkString ?? ""
            switch kind {
            case "user":
                let text = obj["text"]?.talkString ?? ""
                var attachmentNames: [String] = []
                if case .array(let arr)? = obj["attachments"] {
                    for entry in arr {
                        if let name = entry.talkString {
                            attachmentNames.append(name)
                        } else if case .object(let aObj) = entry, let name = aObj["name"]?.talkString {
                            attachmentNames.append(name)
                        }
                    }
                }
                result.append(
                    TalkTranscriptItem(
                        id: "hist-\(offset)",
                        kind: .user(text: text, attachments: attachmentNames)
                    )
                )
            case "text":
                if let text = obj["text"]?.talkString, !text.isEmpty {
                    result.append(
                        TalkTranscriptItem(
                            id: "hist-\(offset)",
                            kind: .assistant(text: text, isStreaming: false)
                        )
                    )
                }
            case "tool":
                let toolID = obj["id"]?.talkString ?? "tool-\(offset)"
                let name = obj["name"]?.talkString ?? "tool"
                let input = obj["input"]?.talkString
                toolIndices[toolID] = result.count
                result.append(
                    TalkTranscriptItem(
                        id: "hist-tool-\(toolID)-\(offset)",
                        kind: .tool(id: toolID, name: name, input: input, ok: nil, statusText: nil)
                    )
                )
            case "result":
                let toolID = obj["id"]?.talkString ?? ""
                let ok = obj["ok"]?.talkBool ?? true
                let hasImage = obj["image"] != nil
                let statusText = ok ? (hasImage ? "looked" : "done") : "error"
                if let idx = toolIndices[toolID],
                   case .tool(let id, let name, let input, _, _) = result[idx].kind {
                    result[idx] = TalkTranscriptItem(
                        id: result[idx].id,
                        kind: .tool(id: id, name: name, input: input, ok: ok, statusText: statusText)
                    )
                }
            case "act":
                let by = obj["by"]?.talkString ?? "agent"
                let text = obj["text"]?.talkString ?? ""
                if !text.isEmpty {
                    result.append(
                        TalkTranscriptItem(
                            id: "hist-\(offset)",
                            kind: .activity(by: by, text: text)
                        )
                    )
                }
            case "end":
                let turns = obj["turns"]?.talkInt
                let model = obj["model"]?.talkString
                var parts: [String] = []
                if let turns { parts.append("\(turns) steps") }
                if let model, !model.isEmpty { parts.append(model) }
                if !parts.isEmpty {
                    result.append(
                        TalkTranscriptItem(
                            id: "hist-\(offset)",
                            kind: .summary(text: parts.joined(separator: " · "))
                        )
                    )
                }
            case "error":
                if let text = obj["text"]?.talkString, !text.isEmpty {
                    result.append(
                        TalkTranscriptItem(
                            id: "hist-\(offset)",
                            kind: .error(text: text)
                        )
                    )
                }
            default:
                break
            }
        }
        return result
    }

    private func appendError(_ text: String) {
        transcriptItems.append(
            TalkTranscriptItem(id: "err-\(UUID().uuidString)", kind: .error(text: text))
        )
        scrollTrigger += 1
    }
}

private struct ConversationSendResponse: Decodable {
    let id: String
    let conversation: String?
}

private struct ChatPollResponse: Decodable {
    let id: String?
    let state: String
    let session: String?
    let conversation: String?
    let events: [JSONValue]
    let next: Int
    let error: String?
    let live: JSONValue?
}

private struct StopResponse: Decodable {
    let ok: Bool?
}

private extension JSONValue {
    var talkString: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var talkBool: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var talkInt: Int? {
        if case .number(let value) = self, value.isFinite {
            return Int(value)
        }
        return nil
    }
}
