#if os(macOS)
import DeckProtocol
import Foundation

/// A connected phone, as the hub sees it. The network layer implements it.
public protocol DeckPeer: Sendable {
    func send(_ envelope: DeckEnvelope)
    func close()
}

public struct HubStatus: Sendable, Equatable {
    public var sessions: [SessionInfo]
    public var devices: [PairedDevice]
    public var connectedDevices: [String: Route]
    public var pairing: PairingCodes.Active?
    public var lastWebhookAt: Date?
    /// Sources seen in webhooks but not in `acceptSources` (first-run diagnosis).
    public var ignoredSources: [String]
}

/// The agent's brain: session state, pairing, authentication, buttons.
/// Network-free so tests can drive it with fake peers and a fake clock.
public actor AgentHub {
    public struct Timing: Sendable {
        public var authTimeout: TimeInterval = 10
        public var idleTimeout: TimeInterval = 60
        public init() {}
    }

    struct Conn {
        var peer: DeckPeer
        var route: Route
        var nonce: String
        var deviceId: String?
        var lastSeen: Date
    }

    public nonisolated let agentId: String
    public nonisolated let agentName: String
    private let webhookPath: String
    private var store: SessionStore
    private var devices: DeviceRegistry
    private var pairing = PairingCodes()
    private let buttons: ButtonRunner
    private var buttonList: ButtonsListBody
    private let clock: @Sendable () -> Date
    private let timing: Timing
    private var conns: [UUID: Conn] = [:]
    private var lastWebhookAt: Date?
    private var ignoredSources: Set<String> = []
    private var onChange: (@Sendable (HubStatus) -> Void)?

    public static let maxWebhookBody = 1024 * 1024

    public init(
        config: AgentConfig,
        devices: DeviceRegistry,
        buttons: ButtonConfig,
        executor: ButtonExecutor,
        timing: Timing = Timing(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        agentId = config.agentId
        agentName = config.agentName
        webhookPath = config.webhookPath
        var policy = SessionStore.Policy()
        policy.acceptSources = Set(config.acceptSources.map { $0.lowercased() })
        store = SessionStore(localHostName: config.agentName, policy: policy)
        self.devices = devices
        self.buttons = ButtonRunner(config: buttons, executor: executor)
        buttonList = buttons.list
        self.timing = timing
        self.clock = clock
    }

    public func setOnChange(_ handler: (@Sendable (HubStatus) -> Void)?) {
        onChange = handler
        notify()
    }

    public var status: HubStatus {
        var connected: [String: Route] = [:]
        for c in conns.values { if let d = c.deviceId { connected[d] = c.route } }
        return HubStatus(
            sessions: store.sessions, devices: devices.sorted, connectedDevices: connected,
            pairing: pairing.active, lastWebhookAt: lastWebhookAt, ignoredSources: ignoredSources.sorted()
        )
    }

    private func notify() { onChange?(status) }

    // MARK: Webhook

    /// Handles one HTTP request from CodeIsland. Returns the status code.
    public func ingestWebhook(method: String, path: String, body: Data) -> Int {
        guard DeckAuth.constantTimeEquals(path, webhookPath) else { return 404 }
        guard method == "POST" else { return 405 }
        guard body.count <= Self.maxWebhookBody else { return 413 }
        guard let event = try? HookEventParser.parse(body) else { return 400 }
        let now = clock()
        lastWebhookAt = now
        if !store.policy.acceptSources.contains(event.source) { ignoredSources.insert(event.source) }
        broadcast(store.apply(event, now: now))
        notify()
        return 204
    }

    public func tick() {
        let now = clock()
        broadcast(store.tick(now: now))
        for (id, c) in conns where now.timeIntervalSince(c.lastSeen) >= timing.idleTimeout {
            drop(id, code: "idle", message: "no traffic")
        }
        if let a = pairing.active, now >= a.expiresAt { pairing.cancel() }
        notify()
    }

    private func broadcast(_ changes: [SessionChange]) {
        guard !changes.isEmpty else { return }
        for change in changes {
            let msg: DeckMessage = switch change {
            case .updated(let s): .sessionUpdate(SessionUpdateBody(session: s))
            case .removed(let h, let s): .sessionRemove(SessionRemoveBody(hostId: h, sessionId: s))
            }
            for c in conns.values where c.deviceId != nil { c.peer.send(DeckEnvelope(msg)) }
        }
    }

    // MARK: Pairing & devices

    public func startPairing(tailscale: HostPort?, tunnelHost: String?) -> PairingLink {
        let a = pairing.issue(now: clock())
        notify()
        return PairingLink(agentId: agentId, agentName: agentName, tailscale: tailscale, tunnelHost: tunnelHost, code: a.code)
    }

    public func cancelPairing() {
        pairing.cancel()
        notify()
    }

    public func removeDevice(_ id: String) {
        try? devices.remove(id)
        for (cid, c) in conns where c.deviceId == id { drop(cid, code: "revoked", message: "device removed") }
        notify()
    }

    public func updateButtons(_ config: ButtonConfig) async {
        await buttons.update(config)
        let list = config.list
        buttonList = list
        for c in conns.values where c.deviceId != nil { c.peer.send(DeckEnvelope(.buttonsList(list))) }
    }

    // MARK: Connections

    @discardableResult
    public func connect(_ peer: DeckPeer, route: Route) -> UUID {
        let id = UUID()
        let now = clock()
        let nonce = DeckAuth.makeNonce()
        conns[id] = Conn(peer: peer, route: route, nonce: nonce, deviceId: nil, lastSeen: now)
        peer.send(DeckEnvelope(.hello(HelloBody(agentId: agentId, agentName: agentName, nonce: nonce, serverTime: now))))
        let timeout = timing.authTimeout
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            await self?.expireIfUnauthenticated(id)
        }
        return id
    }

    func connectionIds() -> [UUID] { Array(conns.keys) }

    public func disconnect(_ id: UUID) {
        if conns.removeValue(forKey: id)?.deviceId != nil { notify() }
    }

    private func expireIfUnauthenticated(_ id: UUID) {
        if let c = conns[id], c.deviceId == nil { drop(id, code: "auth_timeout", message: "authenticate first") }
    }

    private func drop(_ id: UUID, code: String, message: String) {
        guard let c = conns.removeValue(forKey: id) else { return }
        c.peer.send(DeckEnvelope(.error(ErrorBody(code: code, message: message))))
        c.peer.close()
    }

    public func receive(_ data: Data, from id: UUID) async {
        guard var c = conns[id] else { return }
        c.lastSeen = clock()
        conns[id] = c
        let env: DeckEnvelope
        do {
            env = try DeckCodec.decode(data)
        } catch DeckCodecError.unsupportedVersion {
            return drop(id, code: "version", message: "unsupported protocol version")
        } catch {
            if c.deviceId == nil { return drop(id, code: "bad_message", message: "malformed") }
            c.peer.send(DeckEnvelope(.error(ErrorBody(code: "bad_message", message: "malformed"))))
            return
        }

        switch env.message {
        case .ping:
            c.peer.send(DeckEnvelope(.pong, id: env.id))
        case .pairRequest(let body) where c.deviceId == nil:
            handlePair(body, id: id)
        case .auth(let body) where c.deviceId == nil:
            handleAuth(body, id: id)
        case .buttonPress(let body) where c.deviceId != nil:
            let runner = buttons
            let peer = c.peer
            Task {
                let outcome = await runner.press(body.buttonId, now: Date())
                peer.send(DeckEnvelope(
                    .buttonResult(ButtonResultBody(buttonId: body.buttonId, ok: outcome.ok, message: outcome.message)),
                    id: env.id
                ))
            }
        default:
            if c.deviceId == nil {
                drop(id, code: "unauthenticated", message: "authenticate first")
            } else {
                c.peer.send(DeckEnvelope(.error(ErrorBody(code: "unexpected", message: env.message.type)), id: env.id))
            }
        }
    }

    private func handlePair(_ body: PairRequestBody, id: UUID) {
        guard let c = conns[id] else { return }
        guard PublicKeyCheck.isValidP256(body.publicKey), !body.deviceId.isEmpty else {
            return drop(id, code: "pair_failed", message: "bad key")
        }
        switch pairing.redeem(body.code, now: clock()) {
        case .accepted:
            let name = String(body.deviceName.prefix(80))
            let device = PairedDevice(id: body.deviceId, name: name, publicKey: body.publicKey, pairedAt: clock())
            do {
                try devices.add(device)
            } catch {
                return drop(id, code: "pair_failed", message: "could not save")
            }
            c.peer.send(DeckEnvelope(.pairOK(PairOKBody(deviceId: device.id, agentId: agentId, agentName: agentName))))
            notify()
        case .rejected, .noActiveCode:
            notify()
            drop(id, code: "pair_failed", message: "invalid or expired code")
        }
    }

    private func handleAuth(_ body: AuthBody, id: UUID) {
        guard var c = conns[id] else { return }
        guard let device = devices.device(body.deviceId) else {
            return drop(id, code: "auth_failed", message: "unknown device")
        }
        let challenge = DeckAuth.challenge(agentId: agentId, deviceId: device.id, nonce: c.nonce, route: c.route)
        guard DeckAuth.verify(signature: body.signature, challenge: challenge, publicKey: device.publicKey) else {
            return drop(id, code: "auth_failed", message: "bad signature")
        }
        c.deviceId = device.id
        c.nonce = ""  // single use
        conns[id] = c
        devices.touch(device.id, at: clock())
        c.peer.send(DeckEnvelope(.authOK(AuthOKBody(deviceId: device.id))))
        c.peer.send(DeckEnvelope(.sessionsSnapshot(SnapshotBody(sessions: store.sessions, hosts: store.hosts))))
        c.peer.send(DeckEnvelope(.buttonsList(buttonList)))
        notify()
    }
}
#endif
