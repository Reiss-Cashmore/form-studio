import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Document picker wrapping `UIDocumentPickerViewController` for selecting files to attach to a conversation.
struct AttachmentDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: ([URL]) -> Void
        private let onCancel: () -> Void

        init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

/// Active upload state displayed as an inline progress/cancel pill.
struct ActiveAttachmentUpload: Equatable, Sendable {
    let filename: String
    var progress: UploadProgress
}

/// Displays incoming Files `.onOpenURL` hand-offs, active upload progress/cancel pill, and staged attachment chips.
struct AttachmentStatusBar: View {
    @ObservedObject var inbox: IncomingFileInbox
    let activeUpload: ActiveAttachmentUpload?
    let stagedAttachments: [ConversationAttachment]
    let onCancelUpload: () -> Void
    let onAttachIncomingURL: (URL) -> Void
    let onRemoveStaged: (ConversationAttachment) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let incomingURL = inbox.latestURL {
                incomingFileBanner(url: incomingURL)
            }

            if activeUpload != nil || !stagedAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if let activeUpload {
                            uploadProgressPill(activeUpload)
                        }

                        ForEach(stagedAttachments) { attachment in
                            stagedChip(attachment)
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
        }
    }

    private func incomingFileBanner(url: URL) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.badge.plus")
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 1) {
                Text("File from Files")
                    .font(.caption.weight(.semibold))
                Text(verbatim: url.lastPathComponent)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button("Attach") {
                onAttachIncomingURL(url)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button {
                inbox.remove(url)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("Dismiss incoming file")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 12)
    }

    private func uploadProgressPill(_ upload: ActiveAttachmentUpload) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: upload.progress.fractionCompleted)
                .progressViewStyle(.circular)
                .controlSize(.small)

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: upload.filename)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text(verbatim: "\(Int((upload.progress.fractionCompleted * 100).rounded()))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Button(action: onCancelUpload) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel upload")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
        .overlay {
            Capsule().strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
        }
    }

    private func stagedChip(_ attachment: ConversationAttachment) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "paperclip")
                .font(.caption2)
                .foregroundStyle(Color.accentColor)

            Text(verbatim: attachment.name)
                .font(.caption.weight(.medium))
                .lineLimit(1)

            Button {
                onRemoveStaged(attachment)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove attachment")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
        .overlay {
            Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        }
    }
}

/// Safely reads bytes from a picked or `.onOpenURL` file URL with security-scoped resource cleanup.
enum TalkFileReader {
    static func readData(from url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            return try Data(contentsOf: url)
        }.value
    }
}
