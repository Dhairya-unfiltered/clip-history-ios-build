import Foundation
import Security

enum SarvamKeyStore {
    static let consent = "Sarvam receives your voice over the internet. Uses your own API credits (pay-as-you-go ₹0.50/min before tax; check your balance). No background recording."
    static func valid(_ key: String) -> Bool {
        (8...512).contains(key.utf8.count) && key.unicodeScalars.allSatisfy { (0x21...0x7e).contains($0.value) }
    }
    /// Exact byte comparison only; never suppress unrelated clipboard material.
    static func matchesSavedKey(_ text: String) -> Bool {
        guard text.utf8.count <= 512, let key = load() else { return false }
        return text.utf8.elementsEqual(key.utf8)
    }
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "ClipHistory.Sarvam.personal",
         kSecAttrAccount as String: "BYOK",
         kSecAttrSynchronizable as String: false]
    }
    static func load() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8), valid(key) else { return nil }
        return key
    }
    /// Default private access group; never assumes app/extension keychain sharing.
    static func save(_ key: String) -> Bool {
        guard valid(key) else { return false }
        let bytes = Data(key.utf8)
        let updates = [kSecValueData as String: bytes]
        let updated = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = bytes
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
    @discardableResult static func remove() -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
