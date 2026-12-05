import Foundation
import LocalAuthentication
import Security

struct SavedConnection: Codable, Equatable {
    let eventID: Int64?
    let refreshToken: String

}

struct ConnectionStore {
    private static let currentService = "net.festapp.live-widget.delegated-connection.v2"
    private static let legacyService = "net.festapp.live-widget.delegated-connection"
    let service: String

    init(service: String? = nil) {
        self.service = service ?? Self.currentService
    }

    func read() throws -> SavedConnection? {
        if let connection = try readItem() { return connection }
        guard service == Self.currentService else { return nil }
        return try ConnectionStore(service: Self.legacyService).readItem()
    }

    private func readItem() throws -> SavedConnection? {
        var attributes = query
        attributes[kSecMatchLimit] = kSecMatchLimitOne
        attributes[kSecReturnData] = true
        let context = LAContext()
        context.interactionNotAllowed = true
        attributes[kSecUseAuthenticationContext] = context
        try check(SecKeychainSetUserInteractionAllowed(false))
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = item as? Data else { throw ConnectionStoreError() }
        return try JSONDecoder().decode(SavedConnection.self, from: data)
    }

    func write(_ value: SavedConnection) throws {
        try check(SecKeychainSetUserInteractionAllowed(false))
        let data = try JSONEncoder().encode(value)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData] = data
            try check(SecItemAdd(attributes as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    func clear() throws {
        try check(SecKeychainSetUserInteractionAllowed(false))
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "festapp-account"]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw ConnectionStoreError() }
    }
}

private struct ConnectionStoreError: LocalizedError {
    var errorDescription: String? { "Propojení se nepodařilo uložit do Klíčenky." }
}
