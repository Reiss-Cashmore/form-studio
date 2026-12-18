import Foundation

/// The engine this iPad talks to. One URL, kept in the app's defaults; the pairing token and the Keychain are K2.
enum ServerSettings {
    private static let urlKey = "engineURL"
    static let defaultURL = URL(string: "https://formstudio.local:8443")!

    static var engineURL: URL {
        get {
            if let s = UserDefaults.standard.string(forKey: urlKey), let u = URL(string: s), u.host != nil {
                return u
            }
            return defaultURL
        }
        set {
            UserDefaults.standard.set(newValue.absoluteString, forKey: urlKey)
        }
    }
}
