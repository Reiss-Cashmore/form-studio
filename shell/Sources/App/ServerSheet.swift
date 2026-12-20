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
                    TextField("https://formstudio.local:8443 or pairing link", text: $text)
                        .urlField()
                        .focused($fieldFocused)
                        .accessibilityIdentifier("engine-url")
                        .onChange(of: text) { _, newValue in
                            if let parsed = ServerSheet.parsePairingLink(newValue),
                               let extractedToken = parsed.token {
                                token = extractedToken
                                text = parsed.url.absoluteString
                            }
                        }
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
                        guard let parsed = ServerSheet.parsePairingLink(text) else { return }
                        ServerSettings.engineURL = parsed.url
                        url = parsed.url
                        let finalToken = (parsed.token ?? token).trimmingCharacters(in: .whitespacesAndNewlines)
                        if finalToken.isEmpty {
                            try? Keychain.delete(
                                service: Keychain.defaultService,
                                account: Keychain.bearerAccount
                            )
                        } else {
                            try? Keychain.save(
                                finalToken,
                                service: Keychain.defaultService,
                                account: Keychain.bearerAccount
                            )
                        }
                        dismiss()
                    }
                    .disabled(ServerSheet.parse(text) == nil)
                }
            }
            .onAppear {
                text = url.absoluteString
                token = (try? Keychain.read(
                    service: Keychain.defaultService,
                    account: Keychain.bearerAccount
                )) ?? ""
                fieldFocused = true
            }
        }
    }

    static func parse(_ text: String) -> URL? {
        parsePairingLink(text)?.url
    }

    static func parsePairingLink(_ text: String) -> (url: URL, token: String?)? {
        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: candidate),
              let host = components.host, !host.isEmpty,
              let scheme = components.scheme?.lowercased(),
              scheme == "https" else {
            return nil
        }

        var extractedToken: String?
        if let fragment = components.fragment, !fragment.isEmpty {
            var fragmentQuery = URLComponents()
            fragmentQuery.percentEncodedQuery = fragment
            if let tokenValue = fragmentQuery.queryItems?.first(where: { $0.name == "token" })?.value,
               !tokenValue.isEmpty {
                extractedToken = tokenValue
            }
        }

        if extractedToken != nil || components.path == "/pair" {
            if components.path == "/pair" {
                components.path = ""
            } else if components.path.hasSuffix("/pair") {
                components.path = String(components.path.dropLast("/pair".count))
            }
            components.query = nil
            components.fragment = nil
        }

        guard let baseURL = components.url else {
            return nil
        }
        return (url: baseURL, token: extractedToken)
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
