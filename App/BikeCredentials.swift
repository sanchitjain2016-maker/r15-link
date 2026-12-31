import Foundation
import Security

// The bike ID and passkey belong to one rider. They are entered in Settings and
// never ship in the source or the app bundle.
enum BikeCredentials {
    private static let idKey = "r15link.ccuId"
    private static let registeredPrefix = "r15link.sccu.registered."
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.sanchit.r15link.bike",
        kSecAttrAccount as String: "passkey"
    ]

    static func clean(_ id: String) -> String { id.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
    static func validID(_ id: String) -> Bool {
        id.utf8.count == 14 && id.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) }
    }
    static func validKey(_ key: String) -> Bool { key.utf8.count == 6 && key.utf8.allSatisfy { (48...57).contains($0) } }

    static func loadID() -> String {
        if let saved = UserDefaults.standard.string(forKey: idKey) { return saved }
        // Updating from 0.9.x: the bike this phone is already registered with is on record.
        let known = UserDefaults.standard.dictionaryRepresentation().keys
            .filter { $0.hasPrefix(registeredPrefix) && UserDefaults.standard.bool(forKey: $0) }
            .map { String($0.dropFirst(registeredPrefix.count)) }.filter(validID)
        guard known.count == 1, let id = known.first else { return "" }
        UserDefaults.standard.set(id, forKey: idKey)
        return id
    }
    static func loadKey() -> String {
        var query = item
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess, let data = value as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    static func save(id: String, key: String) -> Bool {
        UserDefaults.standard.set(id, forKey: idKey)
        // Readable after the first unlock, so a locked phone can still register with the bike.
        let attrs: [String: Any] = [kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(item as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            return SecItemAdd(item.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }
}
