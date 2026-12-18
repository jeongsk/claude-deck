import DeckProtocol
import Foundation
import Observation

public enum ConnectionState: Equatable, Sendable {
    case offline(String?)
    case connecting(Route)
    case connected(Route)
    /// The Mac no longer knows this phone (removed or key lost). Re-pair.
    case unpaired

    public var route: Route? {
        switch self {
        case .connected(let r), .connecting(let r): r
        default: nil
        }
    }

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

public struct ConnectionTiming: Sendable {
    public var tailscaleHello: TimeInterval = 3
    public var tunnelHello: TimeInterval = 8
    public var ping: TimeInterval = 20
    /// While on the tunnel, how often to check whether Tailscale is back.
    public var probe: TimeInterval = 60
    public var backoff: [TimeInterval] = [1, 2, 4, 8, 16, 30]
    public var buttonTimeout: TimeInterval = 35

    public init() {}
}

/// One way to reach a Mac.
public struct RoutePlan: Sendable, Equatable {
    public var route: Route
    public var url: URL
    public var headers: [String: String]
    public var helloTimeout: TimeInterval

    /// Tailscale first, then the Cloudflare tunnel (DESIGN §5.1).
    public static func plans(for mac: MacRecord, accessToken: AccessToken?, timing: ConnectionTiming) -> [RoutePlan] {
        var out: [RoutePlan] = []
        if let ts = mac.tailscale {
            out.append(RoutePlan(route: .tailscale, url: Endpoints.tailscaleURL(ts), headers: [:], helloTimeout: timing.tailscaleHello))
        }
        if let host = mac.tunnelHost {
            out.append(RoutePlan(route: .cloudflare, url: Endpoints.tunnelURL(host), headers: accessToken?.headers ?? [:],
                                 helloTimeout: timing.tunnelHello))
        }
        return out
    }
}

struct AuthRejected: Error { let message: String }
struct UnexpectedMessage: Error { let type: String }

/// Live connection to one Mac agent: picks a route, authenticates, keeps
/// session cards and buttons up to date.
@MainActor
@Observable
public final class MacConnection {
    public let record: MacRecord
    public private(set) var state: ConnectionState = .offline(nil)
    public private(set) var sessions: [SessionInfo] = []
    public private(set) var hosts: [HostInfo] = []
    public private(set) var buttons: [ButtonInfo] = []
    public private(set) var columns = 3
    public private(set) var lastError: String?

    @ObservationIgnored private let transport: Transport
    @ObservationIgnored private let keyStore: KeyStore
    @ObservationIgnored private let accessToken: @Sendable () -> AccessToken?
    @ObservationIgnored public var timing: ConnectionTiming
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var current: TransportConnection?
    @ObservationIgnored private var waiters: [String: CheckedContinuation<ButtonResultBody, Never>] = [:]

    public init(record: MacRecord, transport: Transport, keyStore: KeyStore,
                accessToken: @escaping @Sendable () -> AccessToken? = { nil }, timing: ConnectionTiming = ConnectionTiming()) {
        self.record = record
        self.transport = transport
        self.keyStore = keyStore
        self.accessToken = accessToken
        self.timing = timing
    }

    public var attentionCount: Int { sessions.filter { $0.status.needsAttention }.count }

    /// Sessions grouped by the host they run on (one island may relay several).
    public var sessionsByHost: [(host: HostInfo, sessions: [SessionInfo])] {
        let groups = Dictionary(grouping: sessions, by: \.hostId)
        let names = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0.name) })
        return groups.keys.sorted { a, b in a == "local" ? true : (b == "local" ? false : a < b) }.map { id in
            (HostInfo(id: id, name: names[id] ?? groups[id]?.first?.hostName ?? id), groups[id] ?? [])
        }
    }

    // MARK: Lifecycle

    public func start() {
        guard runTask == nil else { return }
        if state == .unpaired { return }
        runTask = Task { [weak self] in await self?.run() }
    }

    public func stop() {
        runTask?.cancel()
        runTask = nil
        current?.close()
        current = nil
        failWaiters("연결 끊김")
        if state != .unpaired { state = .offline(nil) }
    }

    /// Drops the current link and starts over from Tailscale.
    public func reconnect() {
        stop()
        start()
    }

    private func run() async {
        var attempt = 0
        while !Task.isCancelled {
            let plans = RoutePlan.plans(for: record, accessToken: accessToken(), timing: timing)
            var hadSession = false
            for plan in plans {
                if Task.isCancelled { return }
                state = .connecting(plan.route)
                do {
                    try await session(plan)
                    hadSession = true
                    break
                } catch let e as AuthRejected {
                    lastError = e.message
                    state = .unpaired
                    runTask = nil
                    return
                } catch {
                    lastError = "\(plan.route.rawValue): \(Self.describe(error))"
                }
            }
            if Task.isCancelled { return }
            if hadSession {
                attempt = 0
                continue
            }
            state = .offline(lastError)
            let delay = timing.backoff[min(attempt, timing.backoff.count - 1)]
            attempt += 1
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    /// Connects and authenticates (throws on failure), then serves until the link drops.
    private func session(_ plan: RoutePlan) async throws {
        let conn = try await transport.connect(url: plan.url, headers: plan.headers)
        do {
            guard case .hello(let hello) = try await receive(conn, within: plan.helloTimeout).message else {
                throw UnexpectedMessage(type: "not hello")
            }
            guard hello.agentId == record.agentId else { throw UnexpectedMessage(type: "different agent") }
            guard let key = try keyStore.key(for: record.agentId) else { throw AuthRejected(message: "이 Mac의 키가 없음") }
            let challenge = DeckAuth.challenge(agentId: record.agentId, deviceId: record.deviceId, nonce: hello.nonce, route: plan.route)
            let sig = try DeckAuth.sign(challenge: challenge) { try key.signature(for: $0) }
            try await Channel(conn: conn).send(.auth(AuthBody(deviceId: record.deviceId, signature: sig)))
            let reply = try await receive(conn, within: plan.helloTimeout)
            switch reply.message {
            case .authOK: break
            case .error(let e) where e.code == "auth_failed": throw AuthRejected(message: e.message)
            default: throw UnexpectedMessage(type: reply.message.type)
            }
        } catch {
            conn.close()
            throw error
        }

        current = conn
        state = .connected(plan.route)
        lastError = nil
        let pinger = startPinger(conn)
        let prober = plan.route == .cloudflare ? startProber(conn) : nil
        defer {
            pinger.cancel()
            prober?.cancel()
            conn.close()
            if current as AnyObject? === conn as AnyObject? { current = nil }
            failWaiters("연결 끊김")
        }
        while !Task.isCancelled {
            let env: DeckEnvelope
            do {
                env = try DeckCodec.decode(try await conn.receive())
            } catch is DeckCodecError {
                continue
            } catch {
                return
            }
            handle(env)
        }
    }

    private func startPinger(_ conn: TransportConnection) -> Task<Void, Never> {
        let interval = timing.ping
        return Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                do { try await Channel(conn: conn).send(.ping) } catch { conn.close(); return }
            }
        }
    }

    /// On the tunnel, periodically checks Tailscale; when it answers, drops
    /// the tunnel so the run loop reconnects over Tailscale.
    private func startProber(_ conn: TransportConnection) -> Task<Void, Never>? {
        guard let ts = RoutePlan.plans(for: record, accessToken: nil, timing: timing).first(where: { $0.route == .tailscale }) else {
            return nil
        }
        let interval = timing.probe
        let transport = transport
        let agentId = record.agentId
        return Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                guard let probe = try? await transport.connect(url: ts.url, headers: [:]) else { continue }
                let hello = try? await receive(probe, within: ts.helloTimeout)
                probe.close()
                if case .hello(let h)? = hello?.message, h.agentId == agentId {
                    conn.close()
                    return
                }
            }
        }
    }

    private func handle(_ env: DeckEnvelope) {
        switch env.message {
        case .sessionsSnapshot(let b):
            sessions = Self.sorted(b.sessions)
            hosts = b.hosts
        case .sessionUpdate(let b):
            var list = sessions.filter { $0.id != b.session.id }
            list.append(b.session)
            sessions = Self.sorted(list)
        case .sessionRemove(let b):
            sessions.removeAll { $0.hostId == b.hostId && $0.sessionId == b.sessionId }
        case .buttonsList(let b):
            buttons = b.buttons
            columns = max(1, min(b.columns, 8))
        case .buttonResult(let b):
            if let id = env.id, let w = waiters.removeValue(forKey: id) { w.resume(returning: b) }
        case .error(let e):
            lastError = e.message
        default:
            break
        }
    }

    /// Attention first, then most recent.
    static func sorted(_ list: [SessionInfo]) -> [SessionInfo] {
        list.sorted { a, b in
            if a.status.needsAttention != b.status.needsAttention { return a.status.needsAttention }
            return a.updatedAt > b.updatedAt
        }
    }

    // MARK: Buttons

    public func press(_ buttonId: String) async -> ButtonResultBody {
        guard let conn = current, state.isConnected else {
            return ButtonResultBody(buttonId: buttonId, ok: false, message: "연결 안 됨")
        }
        let requestId = UUID().uuidString
        let timeout = timing.buttonTimeout
        return await withCheckedContinuation { (cont: CheckedContinuation<ButtonResultBody, Never>) in
            waiters[requestId] = cont
            Task {
                do {
                    try await Channel(conn: conn).send(.buttonPress(ButtonPressBody(buttonId: buttonId)), id: requestId)
                } catch {
                    self.resolve(requestId, ButtonResultBody(buttonId: buttonId, ok: false, message: "보내지 못함"))
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.resolve(requestId, ButtonResultBody(buttonId: buttonId, ok: false, message: "응답 없음"))
            }
        }
    }

    private func resolve(_ requestId: String, _ result: ButtonResultBody) {
        waiters.removeValue(forKey: requestId)?.resume(returning: result)
    }

    private func failWaiters(_ message: String) {
        let pending = waiters
        waiters.removeAll()
        for w in pending.values { w.resume(returning: ButtonResultBody(buttonId: "", ok: false, message: message)) }
    }

    nonisolated static func describe(_ error: Error) -> String {
        switch error {
        case is TimeoutError: "응답 없음"
        case let e as UnexpectedMessage: "예상 밖 응답(\(e.type))"
        default: (error as NSError).localizedDescription
        }
    }
}
