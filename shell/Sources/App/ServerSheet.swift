import SwiftUI

struct ServerSheet: View {
    @Binding var url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var token = ""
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
                    Text("The Form Studio engine this device talks to, on your own network.")
                }

                Section {
                    SecureField("Bearer token (optional)", text: $token)
                        .urlField()
                        .accessibilityIdentifier("engine-token")
                } header: {
                    Text("Credentials")
                } footer: {
                    Text("Token or pairing link credentials used by the probe experiments.")
                }
            }
            .navigationTitle("Server")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        guard let parsed = ServerSheet.parse(text) else { return }
                        ServerSettings.engineURL = parsed
                        url = parsed
                        ServerSettings.bearerToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
                        dismiss()
                    }
                    .disabled(ServerSheet.parse(text) == nil)
                }
            }
            .onAppear {
                text = url.absoluteString
                token = ServerSettings.bearerToken ?? ""
                fieldFocused = true
            }
        }
    }

    static func parse(_ text: String) -> URL? {
        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: candidate),
              let host = u.host, !host.isEmpty,
              let scheme = u.scheme?.lowercased(),
              scheme == "https" else {
            return nil
        }
        return u
    }
}

private extension View {
    func urlField() -> some View {
        #if os(iOS)
        return self.textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        return self
        #endif
    }
}
