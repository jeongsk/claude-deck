import CryptoKit
import DeckProtocol
import Foundation
import Security

/// A paired Mac, as the phone remembers it. No secrets here.
public struct MacRecord: Codable, Sendable, Equatable, Identifiable {
    public var agentId: String
    public var name: String
    public var tailscale: HostPort?
    public var tunnelHost: String?
    public var deviceId: String
    public var pairedAt: Date

    public var id: String { agentId }

    public init(agentId: String, name: String, tailscale: HostPort?, tunnelHost: String?, deviceId: String, pairedAt: Date) {
        self.agentId = agentId
        self.name = name
        self.tailscale = tailscale
        self.tunnelHost = tunnelHost
        self.deviceId = deviceId
        self.pairedAt = pairedAt
    }
}

/// The list of paired Macs, saved as JSON.
public struct MacStore: Sendable {
    public let file: URL?

    public init(file: URL?) { self.file = file }

    public static var standard: MacStore {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return MacStore(file: dir.appendingPathComponent("macs.json"))
    }

    public func load() -> [MacRecord] {
        guard let file, let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([MacRecord].self, from: data)) ?? []
    }

    public func save(_ macs: [MacRecord]) throws {
        guard let file else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(macs).write(to: file, options: [.atomic, .completeFileProtection])
    }
}

// MARK: - Keys

/// A per-Mac signing key. The private half never leaves the phone.
public protocol DeviceKey: Sendable {
    var publicKeyRaw: Data { get }
    func signature(for data: Data) throws -> P256.Signing.ECDSASignature
    /// What the Keychain stores: a kind byte, then the key (or Secure Enclave handle).
    var storageBlob: Data { get }
}

extension P256.Signing.PrivateKey: DeviceKey {
    public var publicKeyRaw: Data { publicKey.rawRepresentation }
    public var storageBlob: Data { Data([0]) + rawRepresentation }
}

#if !os(macOS) || targetEnvironment(macCatalyst)
extension SecureEnclave.P256.Signing.PrivateKey: @retroactive @unchecked Sendable {}
extension SecureEnclave.P256.Signing.PrivateKey: DeviceKey {
    public var publicKeyRaw: Data { publicKey.rawRepresentation }
    public var storageBlob: Data { Data([1]) + dataRepresentation }
}
#endif

/// Keys per Mac. A new key is only saved once the Mac accepted it, so a
/// failed re-pairing never destroys a working key.
public protocol KeyStore: Sendable {
    func key(for agentId: String) throws -> DeviceKey?
    func newKey() throws -> DeviceKey
    func save(_ key: DeviceKey, for agentId: String) throws
    func deleteKey(for agentId: String) throws
}

/// For tests and previews.
public final class InMemoryKeyStore: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String: DeviceKey] = [:]

    public init() {}

    public func key(for agentId: String) throws -> DeviceKey? {
        lock.withLock { keys[agentId] }
    }

    public func newKey() throws -> DeviceKey { P256.Signing.PrivateKey() }

    public func save(_ key: DeviceKey, for agentId: String) throws {
        lock.withLock { keys[agentId] = key }
    }

    public func deleteKey(for agentId: String) throws {
        lock.withLock { keys[agentId] = nil }
    }
}

/// Keychain-backed keys. Uses the Secure Enclave when the device has one
/// (the stored item is then only an opaque handle), else a software key.
/// Items are this-device-only, so they are not restored onto a new phone.
public struct KeychainKeyStore: KeyStore {
    public let service: String

    public init(service: String = "dev.claudedeck.device-key") { self.service = service }

    public func key(for agentId: String) throws -> DeviceKey? {
        guard let blob = try Keychain.read(service: service, account: agentId) else { return nil }
        let kind = blob.first
        let body = blob.dropFirst()
        #if !os(macOS) || targetEnvironment(macCatalyst)
        if kind == 1 { return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: Data(body)) }
        #endif
        if kind == 0 { return try P256.Signing.PrivateKey(rawRepresentation: Data(body)) }
        return nil
    }

    public func newKey() throws -> DeviceKey {
        #if !os(macOS) || targetEnvironment(macCatalyst)
        if SecureEnclave.isAvailable { return try SecureEnclave.P256.Signing.PrivateKey() }
        #endif
        return P256.Signing.PrivateKey()
    }

    public func save(_ key: DeviceKey, for agentId: String) throws {
        try Keychain.write(key.storageBlob, service: service, account: agentId)
    }

    public func deleteKey(for agentId: String) throws {
        try Keychain.delete(service: service, account: agentId)
    }
}

/// Small secret values (Cloudflare Access service token).
public protocol SecretStore: Sendable {
    func secret(_ name: String) -> String?
    func setSecret(_ value: String?, name: String) throws
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    public init() {}
    public func secret(_ name: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[name] }
    public func setSecret(_ value: String?, name: String) throws { lock.lock(); values[name] = value; lock.unlock() }
}

public struct KeychainSecretStore: SecretStore {
    public let service: String
    public init(service: String = "dev.claudedeck.secret") { self.service = service }

    public func secret(_ name: String) -> String? {
        (try? Keychain.read(service: service, account: name)).flatMap { $0 }.map { String(decoding: $0, as: UTF8.self) }
    }

    public func setSecret(_ value: String?, name: String) throws {
        if let value, !value.isEmpty {
            try Keychain.write(Data(value.utf8), service: service, account: name)
        } else {
            try Keychain.delete(service: service, account: name)
        }
    }
}

/// Cloudflare Access service token headers for one Mac's tunnel.
public struct AccessToken: Sendable, Equatable {
    public var clientId: String
    public var clientSecret: String

    public init(clientId: String, clientSecret: String) {
        self.clientId = clientId
        self.clientSecret = clientSecret
    }

    public var headers: [String: String] {
        ["CF-Access-Client-Id": clientId, "CF-Access-Client-Secret": clientSecret]
    }

    public static func load(_ store: SecretStore, agentId: String) -> AccessToken? {
        guard let id = store.secret("cf-id.\(agentId)"), let secret = store.secret("cf-secret.\(agentId)") else { return nil }
        return AccessToken(clientId: id, clientSecret: secret)
    }

    public static func save(_ token: AccessToken?, _ store: SecretStore, agentId: String) throws {
        try store.setSecret(token?.clientId, name: "cf-id.\(agentId)")
        try store.setSecret(token?.clientSecret, name: "cf-secret.\(agentId)")
    }
}

enum Keychain {
    struct Failure: Error, CustomStringConvertible {
        let status: OSStatus
        var description: String { "Keychain 오류 (\(status))" }
    }

    static func read(service: String, account: String) throws -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        return out as? Data
    }

    static func write(_ data: Data, service: String, account: String) throws {
        try delete(service: service, account: account)
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    static func delete(service: String, account: String) throws {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(q as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
