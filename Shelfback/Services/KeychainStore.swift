import Foundation
import Security

/// Minimal Keychain wrapper for storing the Claude API key on device.
enum KeychainStore {
    // Kept from the app's earlier name so saved keys and sign-ins survive the rename.
    private static let service = "com.andreiharwell.shelfmark"

    static func set(_ value: String, for account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

enum AppSettings {
    static let apiKeyAccount = "anthropic-api-key"

    static var apiKey: String {
        get { KeychainStore.get(apiKeyAccount) ?? "" }
        set { KeychainStore.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), for: apiKeyAccount) }
    }

    /// Claude model used to read spines. Stored in UserDefaults so it can be changed in Settings.
    static var model: String {
        get { UserDefaults.standard.string(forKey: "claudeModel") ?? "claude-opus-5-5" }
        set { UserDefaults.standard.set(newValue, forKey: "claudeModel") }
    }

    /// Read the objects on shelves that hold no books, and draw them in the books' style.
    static var drawObjects: Bool {
        get { UserDefaults.standard.bool(forKey: "drawShelfObjects") }
        set { UserDefaults.standard.set(newValue, forKey: "drawShelfObjects") }
    }

    /// Smaller, cheaper model for simple jobs: bookcase descriptions, class-number suggestions and
    /// interpreting catalog questions. Spine reading and catalog research use `model`.
    static var fastModel: String {
        get { UserDefaults.standard.string(forKey: "claudeFastModel") ?? "claude-haiku-5-5" }
        set { UserDefaults.standard.set(newValue, forKey: "claudeFastModel") }
    }

    /// Reasoning effort for spine identification: low / medium / high.
    static var effort: String {
        get { UserDefaults.standard.string(forKey: "claudeEffort") ?? "medium" }
        set { UserDefaults.standard.set(newValue, forKey: "claudeEffort") }
    }

    /// Effort for reading shelf spines: low (fast, the default), medium or high. Kept apart from
    /// `effort` so earlier choices of medium don't carry over to scans.
    static var spineEffort: String {
        get { UserDefaults.standard.string(forKey: "spineEffort") ?? "low" }
        set { UserDefaults.standard.set(newValue, forKey: "spineEffort") }
    }

    /// Read spine text on the device first and pass it to Claude as hints. Off by default:
    /// it adds a slow step, and Claude reads the spines well without it.
    static var readTextOnDevice: Bool {
        get { UserDefaults.standard.bool(forKey: "spineOCR") }
        set { UserDefaults.standard.set(newValue, forKey: "spineOCR") }
    }

    /// After the fast catalog sources, research unmatched books with Claude and web search.
    static var deepCatalogSearch: Bool {
        get { UserDefaults.standard.object(forKey: "deepCatalogSearch") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "deepCatalogSearch") }
    }
}
