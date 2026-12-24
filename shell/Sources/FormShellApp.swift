// Form Studio iPad native client (docs/plans/ipad/12-native-client.md).
import SwiftUI

@main
struct FormShellApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView(appState: appState)
                .onOpenURL { url in
                    appState.handleIncomingURL(url)
                }
        }
    }
}
