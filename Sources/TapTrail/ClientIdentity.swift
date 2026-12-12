import Foundation
import Security

struct ClientIdentity: Codable, Equatable, Sendable {
    let clientID: UUID
    let installationID: UUID
    let reinstallCount: Int
}

protocol ClientIdentityStore: Sendable {
    func read() throws -> ClientIdentity?
    func save(_ identity: ClientIdentity) throws
    func clear() throws
}

/// The dispatcher performs all Keychain operations off the main actor, under the queue's writer lock.
struct KeychainIdentityStore: ClientIdentityStore {
    let namespace: String

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "app") + ".TapTrail",
            kSecAttrAccount as String: namespace,
            kSecAttrSynchronizable as String: false,
        ]
    }

    func read() throws -> ClientIdentity? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        // Locked or otherwise inaccessible items must never be mistaken for new clients.
        guard status == errSecSuccess, let data = result as? Data else { throw TapTrailError.storageUnavailable }
        return try JSONDecoder().decode(ClientIdentity.self, from: data)
    }

    func save(_ identity: ClientIdentity) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(identity),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query.merging(attributes) { _, value in value }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw TapTrailError.storageUnavailable }
    }

    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TapTrailError.storageUnavailable }
    }
}
