import Foundation
import Security

/// Where the secrets of a Yapper ID are kept.
public protocol YapperSecretStoring: Sendable {
    /// Nil only when there is no such secret. Not being able to tell is an error.
    func secret(_ account: String) throws -> Data?
    /// Puts it in the place of one that is there.
    func save(_ secret: Data, _ account: String) throws
    func remove(_ account: String) throws
    func accounts() throws -> [String]
}

/// The Keychain of this device: readable once it has been unlocked since it was started, never in a
/// backup that another device can open, and never in iCloud.
public struct YapperKeychain: YapperSecretStoring {
    public struct Failure: Error, Equatable {
        public let status: OSStatus
    }

    private let service: String

    public init(service: String = "com.yap-dictate.yapper-id") { self.service = service }

    private func query(_ account: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    public func secret(_ account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data { return data }
        if Self.isUnsignedSimulator(status) { return Self.standIn(service)[account] }
        guard status == errSecItemNotFound else { throw Failure(status: status) }
        return nil
    }

    public func save(_ secret: Data, _ account: String) throws {
        let values: [String: Any] = [
            kSecValueData as String: secret,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(query(account) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let label = [kSecAttrLabel as String: "Yapper ID"]
            status = SecItemAdd(
                query(account).merging(values) { $1 }.merging(label) { $1 } as CFDictionary, nil)
        }
        if Self.isUnsignedSimulator(status) {
            var kept = Self.standIn(service)
            kept[account] = secret
            return Self.setStandIn(kept, service)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    public func remove(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        if Self.isUnsignedSimulator(status) {
            var kept = Self.standIn(service)
            kept[account] = nil
            return Self.setStandIn(kept, service)
        }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }

    public func accounts() throws -> [String] {
        var query = query(nil)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var items: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        if Self.isUnsignedSimulator(status) { return Self.standIn(service).keys.sorted() }
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let found = items as? [[String: Any]] else { throw Failure(status: status) }
        return found.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    // An unsigned Simulator build has no Keychain at all. There, and in no build for a device, the
    // app's own defaults stand in, as they do for the pairing tokens.
    private static func isUnsignedSimulator(_ status: OSStatus) -> Bool {
        #if os(iOS) && targetEnvironment(simulator)
        return status == errSecMissingEntitlement
        #else
        return false
        #endif
    }

    private static func standIn(_ service: String) -> [String: Data] {
        #if os(iOS) && targetEnvironment(simulator)
        return UserDefaults.standard.dictionary(forKey: "simulator.\(service)") as? [String: Data] ?? [:]
        #else
        return [:]
        #endif
    }

    private static func setStandIn(_ kept: [String: Data], _ service: String) {
        #if os(iOS) && targetEnvironment(simulator)
        UserDefaults.standard.set(kept, forKey: "simulator.\(service)")
        #endif
    }
}

/// Secrets that are gone with the process: for tests.
public final class YapperMemorySecrets: YapperSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String: Data] = [:]
    private var problem: Error?

    public init() {}

    /// What the next calls throw, as a Keychain that is locked would.
    func fail(with problem: Error?) { lock.withLock { self.problem = problem } }

    private func run<T>(_ body: (inout [String: Data]) -> T) throws -> T {
        try lock.withLock {
            if let problem { throw problem }
            return body(&kept)
        }
    }

    public func secret(_ account: String) throws -> Data? { try run { $0[account] } }
    public func save(_ secret: Data, _ account: String) throws { try run { $0[account] = secret } }
    public func remove(_ account: String) throws { try run { $0[account] = nil } }
    public func accounts() throws -> [String] { try run { $0.keys.sorted() } }
}
