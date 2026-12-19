import DeckProtocol
import Foundation
import Observation

public enum PairingError: Error, Equatable, CustomStringConvertible {
    case unreachable(String)
    case differentAgent
    case rejected(String)

    public var description: String {
        switch self {
        case .unreachable(let why): "Mac에 연결하지 못했습니다: \(why)"
        case .differentAgent: "QR의 Mac과 응답한 Mac이 다릅니다."
        case .rejected(let why): "페어링이 거부됐습니다: \(why)"
        }
    }
}

/// Redeems a pairing link: makes a key pair for that Mac and registers the public key.
public struct PairingClient: Sendable {
    public var transport: Transport
    public var keyStore: KeyStore
    public var deviceName: String
    public var timing: ConnectionTiming

    public init(transport: Transport, keyStore: KeyStore, deviceName: String, timing: ConnectionTiming = ConnectionTiming()) {
        self.transport = transport
        self.keyStore = keyStore
        self.deviceName = deviceName
        self.timing = timing
    }

    public func pair(_ link: PairingLink, accessToken: AccessToken? = nil, now: Date = Date()) async throws -> MacRecord {
        let deviceId = UUID().uuidString
        let record = MacRecord(agentId: link.agentId, name: link.agentName, tailscale: link.tailscale,
                               tunnelHost: link.tunnelHost, deviceId: deviceId, pairedAt: now)
        var lastFailure = "경로 없음"
        for plan in RoutePlan.plans(for: record, accessToken: accessToken, timing: timing) {
            let conn: TransportConnection
            do {
                conn = try await transport.connect(url: plan.url, headers: plan.headers)
            } catch {
                lastFailure = "\(plan.route.rawValue): \(MacConnection.describe(error))"
                continue
            }
            defer { conn.close() }
            let hello: HelloBody
            do {
                guard case .hello(let h) = try await receive(conn, within: plan.helloTimeout).message else {
                    lastFailure = "\(plan.route.rawValue): hello 아님"
                    continue
                }
                hello = h
            } catch {
                lastFailure = "\(plan.route.rawValue): \(MacConnection.describe(error))"
                continue
            }
            guard hello.agentId == link.agentId else { throw PairingError.differentAgent }

            // The new key is kept only if the Mac accepts it; an existing key
            // for this Mac stays untouched on any failure.
            let key = try keyStore.newKey()
            do {
                try await Channel(conn: conn).send(.pairRequest(PairRequestBody(
                    code: link.code, deviceId: deviceId, deviceName: deviceName,
                    publicKey: key.publicKeyRaw.base64EncodedString()
                )))
                let reply = try await receive(conn, within: max(plan.helloTimeout, 5))
                switch reply.message {
                case .pairOK(let ok):
                    try keyStore.save(key, for: link.agentId)
                    var r = record
                    r.name = ok.agentName
                    return r
                case .error(let e):
                    throw PairingError.rejected(e.message)
                default:
                    throw PairingError.rejected("예상 밖 응답 \(reply.message.type)")
                }
            } catch {
                if let e = error as? PairingError { throw e }
                throw PairingError.rejected(MacConnection.describe(error))
            }
        }
        throw PairingError.unreachable(lastFailure)
    }
}

/// App-level state: the paired Macs and their live connections.
@MainActor
@Observable
public final class DeckModel {
    public private(set) var macs: [MacRecord]
    public private(set) var connections: [String: MacConnection] = [:]

    @ObservationIgnored private let store: MacStore
    @ObservationIgnored private let transport: Transport
    @ObservationIgnored private let keyStore: KeyStore
    @ObservationIgnored private let secrets: SecretStore
    @ObservationIgnored public var timing: ConnectionTiming
    @ObservationIgnored private var active = false

    public init(store: MacStore, transport: Transport, keyStore: KeyStore, secrets: SecretStore, timing: ConnectionTiming = ConnectionTiming()) {
        self.store = store
        self.transport = transport
        self.keyStore = keyStore
        self.secrets = secrets
        self.timing = timing
        macs = store.load()
        for m in macs { connections[m.agentId] = makeConnection(m) }
    }

    private func makeConnection(_ m: MacRecord) -> MacConnection {
        let secrets = secrets
        let agentId = m.agentId
        return MacConnection(record: m, transport: transport, keyStore: keyStore,
                             accessToken: { AccessToken.load(secrets, agentId: agentId) }, timing: timing)
    }

    public func connection(_ agentId: String) -> MacConnection? { connections[agentId] }

    /// Foreground: connect everything. Background: close everything (DESIGN §8).
    public func setActive(_ on: Bool) {
        active = on
        for c in connections.values { on ? c.start() : c.stop() }
    }

    public func pair(_ link: PairingLink, deviceName: String, accessToken: AccessToken?) async throws -> MacRecord {
        let client = PairingClient(transport: transport, keyStore: keyStore, deviceName: deviceName, timing: timing)
        let record = try await client.pair(link, accessToken: accessToken)
        if let accessToken { try AccessToken.save(accessToken, secrets, agentId: record.agentId) }
        connections[record.agentId]?.stop()
        macs.removeAll { $0.agentId == record.agentId }
        macs.append(record)
        try store.save(macs)
        let c = makeConnection(record)
        connections[record.agentId] = c
        if active { c.start() }
        return record
    }

    public func remove(_ agentId: String) {
        connections.removeValue(forKey: agentId)?.stop()
        macs.removeAll { $0.agentId == agentId }
        try? store.save(macs)
        try? keyStore.deleteKey(for: agentId)
        try? AccessToken.save(nil, secrets, agentId: agentId)
    }

    public func accessToken(for agentId: String) -> AccessToken? { AccessToken.load(secrets, agentId: agentId) }

    public func setAccessToken(_ token: AccessToken?, for agentId: String) throws {
        try AccessToken.save(token, secrets, agentId: agentId)
        if active { connections[agentId]?.reconnect() }
    }
}
