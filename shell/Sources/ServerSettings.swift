import Foundation

/// The engine this iPad talks to. Kept in UserDefaults; A1 adds Keychain storage for the pairing token.
enum ServerSettings {
    private static let urlKey = "engineURL"
    private static let tokenKey = "engineBearerToken"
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

    static var bearerToken: String? {
        get {
            let value = UserDefaults.standard.string(forKey: tokenKey)
            if let value, !value.isEmpty {
                return value
            }
            return nil
        }
        set {
            if let newValue, !newValue.isEmpty {
                UserDefaults.standard.set(newValue, forKey: tokenKey)
            } else {
                UserDefaults.standard.removeObject(forKey: tokenKey)
            }
        }
    }
}
