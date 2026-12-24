import SwiftUI

/// Paginated list of Form Studio conversations (`GET /api/conversations`), capped at 50 items per page.
struct ConversationListView: View {
    let conversations: [ConversationSummary]
    @Binding var selectedConversationID: String?
    let isLoading: Bool
    let isCreating: Bool
    let hasMore: Bool
    let onNewConversation: () -> Void
    let onLoadMore: () -> Void
    let onRefresh: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Divider()

            if conversations.isEmpty && !isLoading {
                ContentUnavailableView(
                    "No Conversations",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Start a new conversation to design or ask about a part.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selectedConversationID) {
                    ForEach(conversations) { conversation in
                        ConversationRow(conversation: conversation)
                            .tag(conversation.id)
                    }

                    if hasMore {
                        Section {
                            Button(action: onLoadMore) {
                                HStack {
                                    Spacer()
                                    Text("Load more")
                                        .font(.subheadline.weight(.medium))
                                    Spacer()
                                }
                            }
                            .accessibilityIdentifier("load-more-conversations")
                        }
                    }
                }
                .listStyle(.sidebar)
                .refreshable {
                    onRefresh()
                }
            }
        }
        .accessibilityIdentifier("conversation-list")
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text("Conversations")
                .font(.headline)

            Spacer()

            if isLoading {
                ProgressView()
                    .controlSize(.small)
            }

            Button(action: onNewConversation) {
                Label("New Conversation", systemImage: "square.and.pencil")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isCreating)
            .help("New Conversation")
            .accessibilityIdentifier("new-conversation-button")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

private struct ConversationRow: View {
    let conversation: ConversationSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if conversation.pinned == true {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                Text(verbatim: displayTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)

                Spacer()

                if conversation.state == "running" {
                    ProgressView()
                        .controlSize(.mini)
                }
            }

            if let preview = conversation.preview, !preview.isEmpty, preview != displayTitle {
                Text(verbatim: preview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 6) {
                if let project = conversation.project, !project.isEmpty {
                    Text(verbatim: project)
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }

                if let count = conversation.messages, count > 0 {
                    Text(verbatim: "\(count) msg")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                if let updated = conversation.updated, updated > 0 {
                    Text(Date(timeIntervalSince1970: updated), style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var displayTitle: String {
        if let title = conversation.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        if let preview = conversation.preview, !preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return preview
        }
        return "New conversation"
    }
}
