import Foundation
import SwiftUI

/// Shared application state for the Phase 1 iPad client (Home, Viewer, Talk, Checks & Make, Outputs).
@MainActor
final class AppState: ObservableObject {
    @Published var engineURL: URL
    @Published private(set) var engine: FormEngine
    @Published var studio: StudioSnapshot?
    @Published var selectedProjectID: String?
    @Published var selectedProjectDetail: ProjectDetail?
    @Published var selectedDesignView: DecodedDesignView?
    @Published var isLoadingStudio = false
    @Published var isLoadingProject = false
    @Published var errorMessage: String?

    let inbox = IncomingFileInbox()
    let isSmokeMode: Bool

    init(
        engineURL: URL = ServerSettings.engineURL,
        isSmokeMode: Bool = ProcessInfo.processInfo.arguments.contains("-ui-smoke")
    ) {
        self.engineURL = engineURL
        self.isSmokeMode = isSmokeMode
        let token = try? Keychain.read(
            service: Keychain.defaultService,
            account: Keychain.bearerAccount
        )
        self.engine = FormEngine(baseURL: engineURL, bearerToken: token)
    }

    func configureEngine(url: URL) {
        engineURL = url
        let token = try? Keychain.read(
            service: Keychain.defaultService,
            account: Keychain.bearerAccount
        )
        engine = FormEngine(baseURL: url, bearerToken: token)
    }

    func handleIncomingURL(_ url: URL) {
        inbox.receive(url)
    }

    func refreshStudio() async {
        guard !isSmokeMode else { return }
        guard !isLoadingStudio else { return }
        isLoadingStudio = true
        errorMessage = nil
        defer { isLoadingStudio = false }

        do {
            let snapshot: StudioSnapshot = try await engine.request("/api/studio")
            studio = snapshot
            if let selected = selectedProjectID,
               !snapshot.projects.contains(where: { $0.id == selected }) {
                selectedProjectID = nil
                selectedProjectDetail = nil
                selectedDesignView = nil
            }
        } catch {
            errorMessage = error.localizedDescription
            ProbeLog.shared.log("studio", "GET /api/studio failed: \(error.localizedDescription)")
        }
    }

    func selectProject(_ id: String?) async {
        selectedProjectID = id
        selectedProjectDetail = nil
        selectedDesignView = nil
        guard let id, !isSmokeMode else { return }
        await loadProject(id: id)
    }

    func loadProject(id: String) async {
        isLoadingProject = true
        errorMessage = nil
        defer { isLoadingProject = false }

        do {
            async let detailTask: ProjectDetail = engine.request("/api/projects/\(id)")
            async let viewResult: DecodedDesignView? = {
                do {
                    return try await DesignViewLoader.load(projectID: id, engine: engine, pick: true)
                } catch {
                    ProbeLog.shared.log("project", "View load \(id) failed: \(error.localizedDescription)")
                    return nil
                }
            }()
            let (detail, view) = try await (detailTask, viewResult)
            guard selectedProjectID == id else { return }
            selectedProjectDetail = detail
            selectedDesignView = view
        } catch {
            guard selectedProjectID == id else { return }
            errorMessage = error.localizedDescription
            ProbeLog.shared.log("project", "Load \(id) failed: \(error.localizedDescription)")
        }
    }

    func reloadSelectedProject() async {
        guard let id = selectedProjectID, !isSmokeMode else { return }
        await loadProject(id: id)
        if !isLoadingStudio {
            do {
                let snapshot: StudioSnapshot = try await engine.request("/api/studio")
                if selectedProjectID == id || selectedProjectID == nil {
                    studio = snapshot
                }
            } catch {
                ProbeLog.shared.log("studio", "Background studio refresh failed: \(error.localizedDescription)")
            }
        }
    }
}
