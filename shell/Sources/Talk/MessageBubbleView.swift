import SwiftUI

/// Normalized transcript entry rendered inside `TalkView`.
struct TalkTranscriptItem: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case user(text: String, attachments: [String])
        case assistant(text: String, isStreaming: Bool)
        case tool(id: String, name: String, input: String?, ok: Bool?, statusText: String?)
        case activity(by: String, text: String)
        case summary(text: String)
        case error(text: String)
    }

    let id: String
    let kind: Kind
}

/// Renders user and assistant turns, tool-call status chips, attachment chips, and error banners.
struct MessageBubbleView: View {
    let item: TalkTranscriptItem

    var body: some View {
        switch item.kind {
        case .user(let text, let attachments):
            userBubble(text: text, attachments: attachments)
        case .assistant(let text, let isStreaming):
            assistantBubble(text: text, isStreaming: isStreaming)
        case .tool(_, let name, let input, let ok, let statusText):
            toolChip(name: name, input: input, ok: ok, statusText: statusText)
        case .activity(let by, let text):
            activityChip(by: by, text: text)
        case .summary(let text):
            summaryChip(text: text)
        case .error(let text):
            errorBanner(text: text)
        }
    }

    private func userBubble(text: String, attachments: [String]) -> some View {
        HStack {
            Spacer(minLength: 48)

            VStack(alignment: .trailing, spacing: 6) {
                if !attachments.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(attachments, id: \.self) { name in
                            attachmentChip(name: name, onTint: true)
                        }
                    }
                }

                if !text.isEmpty {
                    Text(verbatim: text)
                        .font(.body)
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func assistantBubble(text: String, isStreaming: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                markdownText(text)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)

                if isStreaming {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Streaming…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
            }

            Spacer(minLength: 48)
        }
    }

    private func toolChip(name: String, input: String?, ok: Bool?, statusText: String?) -> some View {
        HStack(spacing: 8) {
            if let ok {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(ok ? Color.green : Color.red)
            } else {
                ProgressView()
                    .controlSize(.mini)
            }

            Text(verbatim: name)
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(.primary)

            if let input, !input.isEmpty {
                Text(verbatim: input)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if let statusText, !statusText.isEmpty {
                Text(verbatim: statusText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ok == false ? Color.red : Color.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func activityChip(by: String, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "paperclip")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(verbatim: by)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            Text(verbatim: text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: Capsule())
    }

    private func summaryChip(text: String) -> some View {
        HStack {
            Text(verbatim: text)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 6)
    }

    private func errorBanner(text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.subheadline)
            Text(verbatim: text)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.red.opacity(0.35), lineWidth: 1)
        }
    }

    private func attachmentChip(name: String, onTint: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "doc")
                .font(.caption2)
            Text(verbatim: name)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            onTint ? Color.white.opacity(0.2) : Color.secondary.opacity(0.15),
            in: Capsule()
        )
        .foregroundStyle(onTint ? Color.white : Color.primary)
    }

    @ViewBuilder
    private func markdownText(_ raw: String) -> some View {
        if let attributed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            Text(attributed)
        } else {
            Text(verbatim: raw)
        }
    }
}
