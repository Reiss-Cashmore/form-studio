import SwiftUI

/// Growing multi-line message composer with attach button, send/stop controls, and live streaming indicator.
struct ComposerView: View {
    @Binding var text: String
    let placeholder: String
    let isStreaming: Bool
    let isUploading: Bool
    let liveStatusText: String?
    let onAttach: () -> Void
    let onSend: () -> Void
    let onStop: () -> Void

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isStreaming && !isUploading
    }

    var body: some View {
        VStack(spacing: 8) {
            if isStreaming {
                streamingBar
            }

            HStack(alignment: .bottom, spacing: 10) {
                Button(action: onAttach) {
                    Image(systemName: "paperclip")
                        .font(.title3)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.bordered)
                .disabled(isStreaming || isUploading)
                .accessibilityLabel("Attach file")
                .accessibilityIdentifier("talk-attach-button")

                TextField(placeholder, text: $text, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    }
                    .disabled(isStreaming)
                    .accessibilityIdentifier("talk-composer-field")

                Button(action: onSend) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.4))
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel("Send message")
                .accessibilityIdentifier("talk-send-button")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
        .safeAreaPadding(.bottom, 2)
    }

    private var streamingBar: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)

            Text(verbatim: liveStatusText ?? "Agent is working…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer()

            Button("Stop", role: .destructive, action: onStop)
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityIdentifier("talk-stop-button")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
