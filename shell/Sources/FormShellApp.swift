// Form Studio's iPad probe harness (docs/plans/ipad/12-native-client.md).
import SwiftUI

@main
struct FormShellApp: App {
    init() {
        PasteboardLaunchCapture.shared.captureAtLaunch()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onOpenURL { url in
                    FilesInInbox.shared.receive(url)
                }
        }
    }
}
