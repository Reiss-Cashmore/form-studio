import SwiftUI

/// Top-level Outputs tab wrapper for `ContentView.swift`.
struct OutputsTabView: View {
    @ObservedObject var appState: AppState
    let projectID: String

    var body: some View {
        ScrollView {
            OutputsView(
                engine: appState.engine,
                projectID: projectID,
                headRevision: appState.selectedProjectDetail?.project?.head
            )
            .padding()
        }
    }
}

/// Lists head-revision `output_files` (`GET /api/projects/<id>/outputs`, rule 9 — never caches or history),
/// downloads files via `engine.download(...)` to a clean temporary URL showing size & transfer speed,
/// and presents native `ShareLink` so the owner saves to Files (rule 7).
struct OutputsView: View {
    let engine: any Engine
    let projectID: String
    let headRevision: Int?

    @State private var outputs: ProjectOutputsResponse?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var downloads: [String: DownloadedOutput] = [:]
    @State private var downloadingFiles: Set<String> = []
    @State private var downloadErrors: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Head Outputs")
                        .font(.headline)
                    if let rev = outputs?.revision ?? headRevision {
                        Text(verbatim: String(format: "outputs/ at r%02d", rev))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("outputs/ at head revision")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    Task { await loadOutputs() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(isLoading)
            }

            if let errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                    Button("Retry") {
                        Task { await loadOutputs() }
                    }
                    .buttonStyle(.bordered)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else if isLoading && outputs == nil {
                ProgressView("Loading head outputs…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else if let files = outputs?.files, !files.isEmpty {
                LazyVStack(spacing: 8) {
                    ForEach(files) { file in
                        OutputFileRowView(
                            file: file,
                            downloaded: downloads[file.file],
                            isDownloading: downloadingFiles.contains(file.file),
                            errorMessage: downloadErrors[file.file],
                            onDownload: {
                                Task { await downloadFile(file) }
                            }
                        )
                    }
                }
            } else {
                ContentUnavailableView(
                    "No Output Files",
                    systemImage: "doc.zipper",
                    description: Text("No files in outputs/ for the head revision yet. Run the pipeline first.")
                )
                .frame(maxWidth: .infinity)
            }
        }
        .padding()
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .task(id: "\(projectID)-\(headRevision ?? -1)") {
            await loadOutputs()
        }
    }

    private func loadOutputs() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let response: ProjectOutputsResponse = try await engine.request("/api/projects/\(projectID)/outputs")
            outputs = response
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func downloadFile(_ file: ProjectOutputFile) async {
        downloadingFiles.insert(file.file)
        downloadErrors[file.file] = nil
        defer { downloadingFiles.remove(file.file) }

        do {
            let result = try await engine.download(file.url)
            let tempURL = try writeTemporaryOutput(data: result.data, fileName: file.file)
            downloads[file.file] = DownloadedOutput(
                tempURL: tempURL,
                bytes: result.bytes,
                durationMs: result.durationMs
            )
        } catch {
            downloadErrors[file.file] = error.localizedDescription
        }
    }

    private func writeTemporaryOutput(data: Data, fileName: String) throws -> URL {
        let safeName = URL(fileURLWithPath: fileName).lastPathComponent
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("form-outputs", isDirectory: true)
            .appendingPathComponent(projectID, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let targetURL = dir.appendingPathComponent(safeName.isEmpty ? "output.bin" : safeName)
        try data.write(to: targetURL, options: .atomic)
        return targetURL
    }
}

private struct DownloadedOutput: Equatable {
    let tempURL: URL
    let bytes: Int64
    let durationMs: Int

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var formattedSpeed: String {
        let seconds = max(Double(durationMs) / 1000.0, 0.001)
        let bytesPerSec = Double(bytes) / seconds
        let speedText = ByteCountFormatter.string(fromByteCount: Int64(bytesPerSec), countStyle: .file)
        return "\(speedText)/s"
    }
}

private struct OutputFileRowView: View {
    let file: ProjectOutputFile
    let downloaded: DownloadedOutput?
    let isDownloading: Bool
    let errorMessage: String?
    let onDownload: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: file.file)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 6) {
                        if let kind = file.kind, !kind.isEmpty {
                            Text(verbatim: kind)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let bytes = file.bytes {
                            Text(verbatim: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()

                if isDownloading {
                    ProgressView()
                } else if let downloaded {
                    ShareLink(item: downloaded.tempURL) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        onDownload()
                    } label: {
                        Label("Download", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let downloaded {
                Text(verbatim: "Ready (\(downloaded.formattedSize) at \(downloaded.formattedSpeed))")
                    .font(.caption2)
                    .foregroundStyle(.green)
            }

            if let errorMessage {
                Text(verbatim: errorMessage)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }
}
