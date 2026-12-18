import SwiftUI

/// The window: the web client, with one button to name the engine.
struct ContentView: View {
    @State private var url = ServerSettings.engineURL
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            WebView(url: url)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Form Studio")
                .inlineTitle()
                .toolbar {
                    ToolbarItem(placement: .automatic) {
                        Button("Server") { showSettings = true }
                    }
                }
                .sheet(isPresented: $showSettings) {
                    ServerSheet(url: $url)
                }
        }
    }
}

/// Where the engine is. A URL, validated by hand: the first cut has no pairing yet (module K2 brings the link).
struct ServerSheet: View {
    @Binding var url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://formstudio.local:8443", text: $text)
                        .urlField()
                        .focused($fieldFocused)
                        .accessibilityIdentifier("engine-url")
                } header: {
                    Text("Engine")
                } footer: {
                    Text("The Form Studio engine this device talks to, on your own network. Pairing comes with the "
                         + "next build; this one only opens its page.")
                }
            }
            .navigationTitle("Server")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if let u = ServerSheet.parse(text) {
                            ServerSettings.engineURL = u
                            url = u
                        }
                        dismiss()
                    }
                }
            }
            .onAppear {
                text = url.absoluteString
                fieldFocused = true
            }
        }
    }

    /// The text as a web address, or nil when it is not one (no scheme, no host, a scheme the app will not use).
    static func parse(_ text: String) -> URL? {
        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: candidate), let host = u.host, !host.isEmpty,
              let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return u
    }
}

private extension View {
    /// A small title in the bar (iOS only; a Mac's window has its own).
    func inlineTitle() -> some View {
        #if os(iOS)
        return self.navigationBarTitleDisplayMode(.inline)
        #else
        return self
        #endif
    }

    /// A URL field's keyboard: no capitals, no corrections (iOS only; the same view on a Mac has neither modifier).
    func urlField() -> some View {
        #if os(iOS)
        return self.textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        return self
        #endif
    }
}
