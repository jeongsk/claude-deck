#if os(macOS)
import DeckAgentCore
import DeckClientCore
import DeckProtocol
import Foundation
import Testing

/// Real agent (loopback sockets, temp config dir, fake button executor)
/// talking to the real client stack (URLSession WebSocket).
///
/// Routes on a dev machine:
/// - "Tailscale" = the agent's tailnet listener bound to 127.0.0.1.
/// - "Cloudflare" = the agent's tunnel listener; `TunnelTransport` plays
///   cloudflared by mapping `wss://<tunnel host>/ws` to `ws://127.0.0.1:<port>/ws`.

enum Fixtures {
    static let dir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("DeckAgentCoreTests/Fixtures/codeisland")

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: dir.appendingPathComponent("\(name).json"))
    }
}

final class RecordingExecutor: ButtonExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [ButtonAction] = []

    func perform(_ action: ButtonAction) async -> ButtonOutcome {
        lock.withLock { log.append(action) }
        return ButtonOutcome(ok: true, message: "recorded")
    }

    var performed: [ButtonAction] { lock.withLock { log } }
}

/// Stands in for cloudflared + Cloudflare's edge: forwards the tunnel host
/// to the local tunnel port and records the Access headers it was given.
final class TunnelTransport: Transport, @unchecked Sendable {
    let inner = URLSessionTransport()
    let tunnelHost: String
    var tunnelPort: Int
    private let lock = NSLock()
    private var headersSeen: [[String: String]] = []

    init(tunnelHost: String, tunnelPort: Int) {
        self.tunnelHost = tunnelHost
        self.tunnelPort = tunnelPort
    }

    var accessHeaders: [[String: String]] { lock.withLock { headersSeen } }

    func connect(url: URL, headers: [String: String]) async throws -> TransportConnection {
        if url.host == tunnelHost {
            lock.withLock { headersSeen.append(headers) }
            let local = URL(string: "ws://127.0.0.1:\(tunnelPort)\(url.path)")!
            return try await inner.connect(url: local, headers: [:])
        }
        return try await inner.connect(url: url, headers: headers)
    }
}

@MainActor
func eventually(_ timeout: TimeInterval = 5, _ cond: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return cond()
}

func fastTiming() -> ConnectionTiming {
    var t = ConnectionTiming()
    t.tailscaleHello = 1
    t.tunnelHello = 2
    t.backoff = [0.1]
    t.probe = 0.3
    return t
}

@MainActor
@Suite(.serialized) struct EndToEndTests {
    let tunnelHost = "deck-e2e.example.com"

    func startAgent(tunnel: Bool = true) async throws -> (AgentRuntime, RecordingExecutor) {
        let paths = AgentPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent("deck-e2e-\(UUID().uuidString)"))
        var cfg = try AgentConfigStore.loadOrCreate(paths, defaultName: "E2E Mac")
        cfg.tunnel = TunnelConfig(enabled: tunnel, port: 0, hostname: tunnelHost)
        try AgentConfigStore.save(cfg, paths)
        let exec = RecordingExecutor()
        let rt = try AgentRuntime(
            options: .init(paths: paths, defaultName: "E2E Mac", tailscaleBind: "127.0.0.1",
                           allowLoopbackOnTailscale: true, portOverride: (0, 0, 0)),
            executor: exec
        )
        try await rt.start()
        return (rt, exec)
    }

    func webhook(_ rt: AgentRuntime, _ fixture: String) async throws -> Int {
        var req = URLRequest(url: URL(string: rt.config.webhookURL(port: rt.ports.webhook))!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("CodeIsland-Webhook/1.0", forHTTPHeaderField: "User-Agent")
        req.httpBody = try Fixtures.data(fixture)
        let (_, resp) = try await URLSession.shared.data(for: req)
        return (resp as! HTTPURLResponse).statusCode
    }

    func model(_ transport: Transport, keys: KeyStore = InMemoryKeyStore()) -> DeckModel {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deck-e2e-phone-\(UUID().uuidString)")
        return DeckModel(store: MacStore(file: dir.appendingPathComponent("macs.json")), transport: transport,
                         keyStore: keys, secrets: InMemorySecretStore(), timing: fastTiming())
    }

    @Test func pairWatchSessionsAndPressButtonsOverTailscale() async throws {
        let (rt, exec) = try await startAgent()
        defer { rt.stop() }
        let transport = TunnelTransport(tunnelHost: tunnelHost, tunnelPort: rt.ports.tunnel!)
        let phone = model(transport)
        phone.setActive(true)
        defer { phone.setActive(false) }

        // QR → pair.
        let link = try PairingLink(parsing: await rt.startPairing().url.absoluteString)
        let mac = try await phone.pair(link, deviceName: "E2E iPhone", accessToken: nil)
        #expect(await rt.hub.status.devices.map(\.id) == [mac.deviceId])
        let conn = try #require(phone.connection(mac.agentId))
        #expect(await eventually { conn.state == .connected(.tailscale) })
        #expect(await eventually { !conn.buttons.isEmpty })

        // Fake CodeIsland webhooks drive the session card on the phone.
        #expect(try await webhook(rt, "session-start") == 204)
        #expect(await eventually { conn.sessions.first?.status == .idle })
        #expect(try await webhook(rt, "user-prompt") == 204)
        #expect(await eventually { conn.sessions.first?.status == .working })
        #expect(conn.sessions.first?.lastPrompt == "README에 설치 방법을 추가해 줘")
        #expect(conn.sessions.first?.project == "demo")
        #expect(try await webhook(rt, "permission-bash") == 204)
        #expect(await eventually { conn.sessions.first?.status == .waitingPermission })
        #expect(conn.sessions.first?.pending?.summary == "npm install --save-dev prettier")
        #expect(conn.attentionCount == 1)
        #expect(try await webhook(rt, "stop") == 204)
        #expect(await eventually { conn.sessions.first?.status == .idle && conn.attentionCount == 0 })

        // A remote host relayed by the island gets its own group.
        #expect(try await webhook(rt, "remote-prompt") == 204)
        #expect(await eventually { conn.sessionsByHost.count == 2 })

        // Buttons: only registered IDs run; the phone never sees actions.
        let first = try #require(conn.buttons.first)
        let ok = await conn.press(first.id)
        #expect(ok.ok)
        let bad = await conn.press("not-registered")
        #expect(!bad.ok)
        #expect(exec.performed.count == 1)
    }

    @Test func fallsBackToCloudflareTunnelAndCarriesAccessToken() async throws {
        let (rt, _) = try await startAgent()
        defer { rt.stop() }
        let transport = TunnelTransport(tunnelHost: tunnelHost, tunnelPort: rt.ports.tunnel!)
        let keys = InMemoryKeyStore()
        let phone = model(transport, keys: keys)

        // Pair while Tailscale works.
        let link = await rt.startPairing()
        let token = AccessToken(clientId: "client-id.access", clientSecret: "not-a-real-secret")
        var mac = try await phone.pair(link, deviceName: "E2E iPhone", accessToken: token)

        // Now Tailscale is unreachable (a closed local port), only the tunnel works.
        mac.tailscale = HostPort(host: "127.0.0.1", port: 9)
        let conn = MacConnection(record: mac, transport: transport, keyStore: keys,
                                 accessToken: { token }, timing: fastTiming())
        conn.start()
        defer { conn.stop() }
        #expect(await eventually { conn.state == .connected(.cloudflare) })
        #expect(transport.accessHeaders.last?["CF-Access-Client-Id"] == "client-id.access")
        #expect(await rt.hub.status.connectedDevices[mac.deviceId] == .cloudflare)

        // Live updates arrive over the tunnel as well.
        #expect(try await webhook(rt, "user-prompt") == 204)
        #expect(await eventually { conn.sessions.first?.status == .working })
    }

    @Test func revokedPhoneStopsReconnecting() async throws {
        let (rt, _) = try await startAgent(tunnel: false)
        defer { rt.stop() }
        let phone = model(URLSessionTransport())
        phone.setActive(true)
        defer { phone.setActive(false) }
        let mac = try await phone.pair(await rt.startPairing(), deviceName: "E2E iPhone", accessToken: nil)
        let conn = try #require(phone.connection(mac.agentId))
        #expect(await eventually { conn.state.isConnected })
        await rt.hub.removeDevice(mac.deviceId)
        #expect(await eventually { conn.state == .unpaired })
    }

    @Test func reusedPairingCodeIsRefused() async throws {
        let (rt, _) = try await startAgent(tunnel: false)
        defer { rt.stop() }
        let link = await rt.startPairing()
        _ = try await model(URLSessionTransport()).pair(link, deviceName: "first", accessToken: nil)
        await #expect(throws: PairingError.self) {
            _ = try await self.model(URLSessionTransport()).pair(link, deviceName: "second", accessToken: nil)
        }
        #expect(await rt.hub.status.devices.count == 1)
    }
}
#endif
