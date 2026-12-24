import SwiftUI

/// The Bench tab of the workspace: the live parameters editor and the Bench (every study, route and document) of
/// one design. For `ContentView.swift`:
///
///     case .bench:
///         BenchTabView(appState: appState, projectID: projectID)
///
/// A commit or a finished run reloads the project and the studio list, as the pipeline bar does.
struct BenchTabView: View {
    @ObservedObject var appState: AppState
    let projectID: String

    @State private var tab: BenchTab = .parameters
    @State private var refreshToken = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Picker("Bench", selection: $tab) {
                    ForEach(BenchTab.allCases) { item in
                        Text(verbatim: item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("bench-tab-picker")

                switch tab {
                case .parameters:
                    ParametersView(
                        engine: appState.engine,
                        projectID: projectID,
                        detail: appState.selectedProjectDetail,
                        isLoading: appState.isLoadingProject,
                        onCommitted: { _ in
                            refreshToken += 1
                            Task { await reloadProject() }
                        },
                        onNeedsReload: {
                            Task { await reloadProject() }
                        }
                    )
                case .studies:
                    StudiesView(
                        engine: appState.engine,
                        projectID: projectID,
                        headRevision: appState.selectedProjectDetail?.project?.head,
                        refreshToken: refreshToken,
                        onStudyFinished: {
                            refreshToken += 1
                            Task { await reloadProject() }
                        }
                    )
                }
            }
            .padding()
        }
        .task(id: projectID) {
            let loaded = appState.selectedProjectDetail?.project?.id == projectID
            if !loaded, !appState.isLoadingProject {
                await reloadProject()
            }
        }
    }

    @MainActor
    private func reloadProject() async {
        guard !appState.isSmokeMode else { return }
        await appState.loadProject(id: projectID)
        await appState.refreshStudio()
    }
}

/// The two halves of the Bench tab.
enum BenchTab: String, CaseIterable, Identifiable {
    case parameters = "Parameters"
    case studies = "Studies"

    var id: String { rawValue }
}
