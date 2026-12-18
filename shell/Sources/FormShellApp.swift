// Form Studio's iPad shell: a window that holds the web client (form/web) and nothing more.
// docs/plans/ipad/11-native-shell.md. This first cut proves the pipeline: it opens the engine's page and lets the
// person name the engine. Pairing, the Keychain and downloads come with module K2.
import SwiftUI

@main
struct FormShellApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
