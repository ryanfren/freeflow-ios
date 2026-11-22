import Foundation
import Security

/// Stores the Groq API key in the keychain, shared between the app and the keyboard
/// through the App Group (an App Group ID is a valid keychain access group on iOS).
enum KeychainStore {
    private static let service = "freeflow.groq"
    private static let account = "api-key"

    private static var baseQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        #if !targetEnvironment(simulator)
        query[kSecAttrAccessGroup as String] = AppGroup.identifier
        #endif
        return query
    }

    static func loadAPIKey() -> String {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8) else { return "" }
        return key
    }

    @discardableResult
    static func saveAPIKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        SecItemDelete(baseQuery as CFDictionary)
        guard !trimmed.isEmpty else { return true }
        var attributes = baseQuery
        attributes[kSecValueData as String] = Data(trimmed.utf8)
        // The keyboard must be able to read the key right after a reboot's first unlock.
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }
}
