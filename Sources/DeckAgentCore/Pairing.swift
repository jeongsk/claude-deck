#if os(macOS)
import CryptoKit
import DeckProtocol
import Foundation

public struct PairedDevice: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// P-256 public key, raw representation, base64.
    public var publicKey: String
    public var pairedAt: Date
    public var lastSeen: Date?

    public init(id: String, name: String, publicKey: String, pairedAt: Date, lastSeen: Date? = nil) {
        self.id = id
        self.name = name
        self.publicKey = publicKey
        self.pairedAt = pairedAt
        self.lastSeen = lastSeen
    }
}

/// Paired phones, persisted to `devices.json` (public keys only).
public struct DeviceRegistry: Sendable {
    public private(set) var devices: [String: PairedDevice] = [:]
    private let file: URL?

    public init(file: URL?) throws {
        self.file = file
        if let file, let data = try SecureFile.read(file) {
            let list = try SecureFile.decoder.decode([PairedDevice].self, from: data)
            devices = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        }
    }

    public func device(_ id: String) -> PairedDevice? { devices[id] }

    public var sorted: [PairedDevice] { devices.values.sorted { $0.pairedAt < $1.pairedAt } }

    public mutating func add(_ device: PairedDevice) throws {
        devices[device.id] = device
        try persist()
    }

    public mutating func remove(_ id: String) throws {
        devices[id] = nil
        try persist()
    }

    public mutating func touch(_ id: String, at date: Date) {
        devices[id]?.lastSeen = date
        try? persist()
    }

    private func persist() throws {
        guard let file else { return }
        try SecureFile.write(try SecureFile.encoder.encode(sorted), to: file)
    }
}

/// One-time pairing codes: 5-minute lifetime, single use, 5 wrong tries.
public struct PairingCodes: Sendable {
    public struct Active: Sendable, Equatable {
        public var code: String
        public var expiresAt: Date
        public var failures: Int
    }

    public var lifetime: TimeInterval = 5 * 60
    public var maxFailures = 5
    public private(set) var active: Active?

    public init() {}

    @discardableResult
    public mutating func issue(now: Date) -> Active {
        let a = Active(code: DeckAuth.randomToken(bytes: 16), expiresAt: now.addingTimeInterval(lifetime), failures: 0)
        active = a
        return a
    }

    public mutating func cancel() { active = nil }

    public enum Outcome: Equatable {
        case accepted
        case rejected
        case noActiveCode
    }

    /// Checks a code; a match consumes it, too many misses revoke it.
    public mutating func redeem(_ code: String, now: Date) -> Outcome {
        guard var a = active else { return .noActiveCode }
        guard now < a.expiresAt else {
            active = nil
            return .noActiveCode
        }
        if DeckAuth.constantTimeEquals(code, a.code) {
            active = nil
            return .accepted
        }
        a.failures += 1
        active = a.failures >= maxFailures ? nil : a
        return .rejected
    }
}

public enum PublicKeyCheck {
    public static func isValidP256(_ base64: String) -> Bool {
        guard let data = Data(base64Encoded: base64) else { return false }
        return (try? P256.Signing.PublicKey(rawRepresentation: data)) != nil
    }
}
#endif
