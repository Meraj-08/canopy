import Foundation
import Security
import LocalAuthentication

public protocol SecretStoring: Sendable {
    func setSecret(_ value: String, for account: String) throws
    func getSecret(for account: String) throws -> String?
    func deleteSecret(for account: String) throws
    func configuredAccounts(_ accounts: [String]) -> [String]
    func keyRevision(for account: String) -> UUID?
    /// Nonsecret item metadata stable across launches, independent of session reply proofs.
    func setupKeyVersion(for account: String) -> String?
}

public extension SecretStoring {
    /// Stores without revision tracking cannot attest that a proof is current.
    func keyRevision(for account: String) -> UUID? { nil }
    func setupKeyVersion(for account: String) -> String? { nil }
}

/// Proofs are session-only. All handles to the same Keychain service share
/// invalidations, without persisting a fingerprint or reading the key.
private final class KeyRevisions: @unchecked Sendable {
    private let lock = NSLock()
    private var versions: [String: [String: UUID]] = [:]

    func revision(service: String, account: String, changed: Bool = false) -> UUID {
        lock.withLock {
            if !changed, let version = versions[service]?[account] { return version }
            let version = UUID()
            versions[service, default: [:]][account] = version
            return version
        }
    }
}

public enum KeychainError: Error, LocalizedError, Sendable, Equatable {
    case unhandledStatus(OSStatus)
    case invalidData

    public var errorDescription: String? {
        switch self {
        case .unhandledStatus(let status): "Keychain error (OSStatus \(status))."
        case .invalidData: "Stored Keychain item could not be decoded as UTF-8."
        }
    }
}

/// Stores provider API keys securely in the user's macOS login Keychain (never written to disk files).
public struct KeychainStore: SecretStoring, Sendable {
    private static let revisions = KeyRevisions()
    public let service: String

    public func keyRevision(for account: String) -> UUID? {
        Self.revisions.revision(service: service, account: account)
    }

    private func invalidate(_ account: String) {
        _ = Self.revisions.revision(service: service, account: account, changed: true)
    }

    public init(service: String = "com.canopy.brain.apikeys") {
        self.service = service
    }

    public func setSecret(_ value: String, for account: String) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // Rotate atomically with the secret, even for two writes in the same second.
        let update = [kSecValueData as String: data, kSecAttrGeneric as String: Data(UUID().uuidString.utf8)]
        let updated = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updated == errSecSuccess { invalidate(account); return }
        guard updated == errSecItemNotFound else { throw KeychainError.unhandledStatus(updated) }
        var addQuery = query
        addQuery.merge(update) { _, new in new }
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.unhandledStatus(status) }
        invalidate(account)
    }

    public func getSecret(for account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.unhandledStatus(status) }
        guard let data = result as? Data, let text = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        return text
    }

    public func deleteSecret(for account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unhandledStatus(status)
        }
        invalidate(account)
    }

    public func setupKeyVersion(for account: String) -> String? {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
            kSecReturnAttributes as String: true,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let attributes = result as? [String: Any],
              let modified = attributes[kSecAttrModificationDate as String] as? Date else { return nil }
        // Older items predate the write tag. Their first explicit check records the modification date.
        let tag = (attributes[kSecAttrGeneric as String] as? Data)
            .flatMap { UUID(uuidString: String(decoding: $0, as: UTF8.self)) }
        return (tag?.uuidString ?? "legacy") + ":" + String(modified.timeIntervalSinceReferenceDate.bitPattern)
    }

    /// nil means access was denied or the Keychain could not answer without UI.
    public func containsAccount(_ account: String) -> Bool? {
        presence(for: account) { SecItemCopyMatching($0 as CFDictionary, nil) }
    }

    func presence(for account: String, lookup: ([String: Any]) -> OSStatus) -> Bool? {
        let context = LAContext()
        context.interactionNotAllowed = true
        let status = lookup([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ])
        switch status {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: return nil
        }
    }

    public func configuredAccounts(_ accounts: [String]) -> [String] {
        accounts.filter { containsAccount($0) == true }
    }

    /// Returns a redacted display mask (e.g. "sk-••••••abcd") so raw keys never appear in UI logs.
    public static func maskedPreview(_ secret: String) -> String {
        guard secret.count > 8 else { return String(repeating: "•", count: max(4, secret.count)) }
        let prefix = secret.prefix(3)
        let suffix = secret.suffix(4)
        return "\(prefix)••••••\(suffix)"
    }
}

/// Thread-safe in-memory secret store for deterministic unit tests and offline demos.
public final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    private var revisions: [String: UUID] = [:]

    public func keyRevision(for account: String) -> UUID? {
        lock.withLock { revisions[account] }
    }

    public func setupKeyVersion(for account: String) -> String? {
        keyRevision(for: account)?.uuidString
    }

    public init() {}

    public func setSecret(_ value: String, for account: String) throws {
        lock.withLock {
            storage[account] = value
            revisions[account] = UUID()
        }
    }

    public func getSecret(for account: String) throws -> String? {
        lock.withLock { storage[account] }
    }

    public func deleteSecret(for account: String) throws {
        lock.withLock {
            storage[account] = nil
            revisions[account] = nil
        }
    }

    public func configuredAccounts(_ accounts: [String]) -> [String] {
        lock.withLock { accounts.filter { !(storage[$0]?.isEmpty ?? true) } }
    }
}
