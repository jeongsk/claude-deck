import Foundation
import Testing
@testable import DeckClientCore
import DeckProtocol

let tsURL = URL(string: "ws://100.100.1.2:8787/ws")!
let cfURL = URL(string: "wss://deck-test.example.com/ws")!

func link(code: String = "code-1", ts: Bool = true, cf: Bool = true) -> PairingLink {
    PairingLink(agentId: "agent-1", agentName: "Fake Mac", tailscale: ts ? HostPort(host: "100.100.1.2", port: 8787) : nil,
                tunnelHost: cf ? "deck-test.example.com" : nil, code: code)
}

func fastTiming() -> ConnectionTiming {
    var t = ConnectionTiming()
    t.tailscaleHello = 0.2
    t.tunnelHello = 0.5
    t.backoff = [0.05]
    t.probe = 0.2
    t.ping = 0.3
    t.buttonTimeout = 1
    return t
}

func session(_ id: String, _ status: SessionStatus, at t: TimeInterval) -> SessionInfo {
    SessionInfo(hostId: "local", hostName: "Fake Mac", sessionId: id, source: "claude", project: id, status: status,
                startedAt: Date(timeIntervalSince1970: t), updatedAt: Date(timeIntervalSince1970: t))
}

@MainActor
@Suite(.serialized) struct RouteSelectionTests {
    let transport = FakeTransport()
    let keys = InMemoryKeyStore()

    /// Pairs against `agent` (reachable at `url`) and returns the record.
    func paired(_ agent: FakeAgent, at url: URL) async throws -> MacRecord {
        agent.pairingCode = "code-1"
        transport.set(url, .agent(agent))
        let record = try await PairingClient(transport: transport, keyStore: keys, deviceName: "Test iPhone", timing: fastTiming())
            .pair(link())
        transport.set(url, .unreachable)
        return record
    }

    @Test func plansPutTailscaleFirst() {
        let r = MacRecord(agentId: "a", name: "M", tailscale: HostPort(host: "100.64.0.1", port: 8787), tunnelHost: "d.example.com",
                          deviceId: "d", pairedAt: Date())
        let plans = RoutePlan.plans(for: r, accessToken: AccessToken(clientId: "id", clientSecret: "s"), timing: ConnectionTiming())
        #expect(plans.map(\.route) == [.tailscale, .cloudflare])
        #expect(plans[0].headers.isEmpty)
        #expect(plans[1].headers["CF-Access-Client-Id"] == "id")
        #expect(plans[1].url.absoluteString == "wss://d.example.com/ws")
    }

    @Test func usesTailscaleWhenReachable() async throws {
        let ts = FakeAgent(agentId: "agent-1", route: .tailscale)
        let record = try await paired(ts, at: tsURL)
        transport.set(tsURL, .agent(ts))
        let c = MacConnection(record: record, transport: transport, keyStore: keys, timing: fastTiming())
        c.start()
        defer { c.stop() }
        #expect(await eventually { c.state == .connected(.tailscale) })
        #expect(c.buttons.map(\.id) == ["b1"])
    }

    @Test func fallsBackToTunnelWhenTailscaleUnreachable() async throws {
        let ts = FakeAgent(agentId: "agent-1", route: .tailscale)
        let record = try await paired(ts, at: tsURL)
        // Same Mac behind the tunnel: it knows the device too.
        let cf = FakeAgent(agentId: "agent-1", route: .cloudflare)
        cf.devices = ts.devices
        transport.set(cfURL, .agent(cf))
        let token = AccessToken(clientId: "cid", clientSecret: "csecret")
        let c = MacConnection(record: record, transport: transport, keyStore: keys, accessToken: { token }, timing: fastTiming())
        let before = transport.attemptLog.count
        c.start()
        defer { c.stop() }
        #expect(await eventually { c.state == .connected(.cloudflare) })
        #expect(Array(transport.attemptLog[before..<before + 2]) == [tsURL.absoluteString, cfURL.absoluteString])
        #expect(cf.headers.last?["CF-Access-Client-Secret"] == "csecret")
    }

    @Test func fallsBackWhenTailscaleStalls() async throws {
        let ts = FakeAgent(agentId: "agent-1", route: .tailscale)
        let record = try await paired(ts, at: tsURL)
        transport.set(tsURL, .silent)
        let cf = FakeAgent(agentId: "agent-1", route: .cloudflare)
        cf.devices = ts.devices
        transport.set(cfURL, .agent(cf))
        let c = MacConnection(record: record, transport: transport, keyStore: keys, timing: fastTiming())
        c.start()
        defer { c.stop() }
        #expect(await eventually { c.state == .connected(.cloudflare) })
    }

    @Test func switchesBackToTailscaleWhenItReturns() async throws {
        let ts = FakeAgent(agentId: "agent-1", route: .tailscale)
        let record = try await paired(ts, at: tsURL)
        let cf = FakeAgent(agentId: "agent-1", route: .cloudflare)
        cf.devices = ts.devices
        transport.set(cfURL, .agent(cf))
        let c = MacConnection(record: record, transport: transport, keyStore: keys, timing: fastTiming())
        c.start()
        defer { c.stop() }
        #expect(await eventually { c.state == .connected(.cloudflare) })
        transport.set(tsURL, .agent(ts))
        #expect(await eventually { c.state == .connected(.tailscale) })
        #expect(cf.liveConns.isEmpty)
    }

    @Test func offlineWhenNothingAnswersThenRecovers() async throws {
        let ts = FakeAgent(agentId: "agent-1", route: .tailscale)
        let record = try await paired(ts, at: tsURL)
        let c = MacConnection(record: record, transport: transport, keyStore: keys, timing: fastTiming())
        c.start()
        defer { c.stop() }
        #expect(await eventually {
            if case .offline(let why) = c.state { return why != nil }
            return false
        })
        transport.set(tsURL, .agent(ts))
        #expect(await eventually { c.state == .connected(.tailscale) })
        // The link drops: it comes back by itself.
        ts.liveConns.forEach { $0.close() }
        #expect(await eventually { c.state == .connected(.tailscale) && ts.liveConns.count == 1 })
    }

    @Test func unknownDeviceStopsRetrying() async throws {
        let ts = FakeAgent(agentId: "agent-1", route: .tailscale)
        let record = try await paired(ts, at: tsURL)
        ts.devices = [:]  // removed on the Mac
        transport.set(tsURL, .agent(ts))
        let c = MacConnection(record: record, transport: transport, keyStore: keys, timing: fastTiming())
        c.start()
        defer { c.stop() }
        #expect(await eventually { c.state == .unpaired })
        let attempts = transport.attemptLog.count
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(transport.attemptLog.count == attempts)
    }
}

@MainActor
@Suite(.serialized) struct LiveStateTests {
    let transport = FakeTransport()
    let keys = InMemoryKeyStore()

    func connected() async throws -> (MacConnection, FakeAgent) {
        let agent = FakeAgent(agentId: "agent-1", route: .tailscale)
        agent.pairingCode = "code-1"
        agent.sessions = [session("old", .idle, at: 100)]
        transport.set(tsURL, .agent(agent))
        let record = try await PairingClient(transport: transport, keyStore: keys, deviceName: "Test iPhone", timing: fastTiming())
            .pair(link(cf: false))
        let c = MacConnection(record: record, transport: transport, keyStore: keys, timing: fastTiming())
        c.start()
        #expect(await eventually { c.state == .connected(.tailscale) && !c.sessions.isEmpty })
        return (c, agent)
    }

    @Test func snapshotUpdateRemove() async throws {
        let (c, agent) = try await connected()
        defer { c.stop() }
        #expect(c.sessions.map(\.sessionId) == ["old"])
        agent.push(.sessionUpdate(SessionUpdateBody(session: session("new", .working, at: 200))))
        #expect(await eventually { c.sessions.map(\.sessionId) == ["new", "old"] })
        agent.push(.sessionUpdate(SessionUpdateBody(session: session("old", .waitingPermission, at: 150))))
        #expect(await eventually { c.sessions.first?.sessionId == "old" && c.attentionCount == 1 })
        agent.push(.sessionRemove(SessionRemoveBody(hostId: "local", sessionId: "old")))
        #expect(await eventually { c.sessions.map(\.sessionId) == ["new"] })
    }

    @Test func buttonPressGetsMatchingResult() async throws {
        let (c, agent) = try await connected()
        defer { c.stop() }
        let ok = await c.press("b1")
        #expect(ok.ok)
        let bad = await c.press("nope")
        #expect(!bad.ok)
        #expect(agent.pressed == ["b1", "nope"])
    }

    @Test func pressWhileOfflineFailsFast() async {
        let record = MacRecord(agentId: "x", name: "X", tailscale: nil, tunnelHost: nil, deviceId: "d", pairedAt: Date())
        let c = MacConnection(record: record, transport: transport, keyStore: keys, timing: fastTiming())
        let r = await c.press("b1")
        #expect(!r.ok)
        #expect(r.message == "연결 안 됨")
    }

    @Test func groupsSessionsByHost() async throws {
        let (c, agent) = try await connected()
        defer { c.stop() }
        var remote = session("r1", .working, at: 300)
        remote.hostId = "host-2"
        remote.hostName = "studio-mini"
        agent.push(.sessionUpdate(SessionUpdateBody(session: remote)))
        #expect(await eventually { c.sessionsByHost.count == 2 })
        #expect(c.sessionsByHost.map(\.host.id) == ["local", "host-2"])
        #expect(c.sessionsByHost[1].host.name == "studio-mini")
    }
}

@MainActor
@Suite(.serialized) struct PairingTests {
    let transport = FakeTransport()
    let keys = InMemoryKeyStore()

    @Test func wrongCodeLeavesNoKey() async throws {
        let agent = FakeAgent(agentId: "agent-1", route: .tailscale)
        agent.pairingCode = "right"
        transport.set(tsURL, .agent(agent))
        await #expect(throws: PairingError.rejected("invalid or expired code")) {
            _ = try await PairingClient(transport: self.transport, keyStore: self.keys, deviceName: "x", timing: fastTiming())
                .pair(link(code: "wrong"))
        }
        #expect(try keys.key(for: "agent-1") == nil)
    }

    @Test func failedRePairingKeepsWorkingKey() async throws {
        let agent = FakeAgent(agentId: "agent-1", route: .tailscale)
        agent.pairingCode = "code-1"
        transport.set(tsURL, .agent(agent))
        let client = PairingClient(transport: transport, keyStore: keys, deviceName: "x", timing: fastTiming())
        let first = try await client.pair(link())
        let before = try #require(try keys.key(for: "agent-1")).publicKeyRaw
        // An expired QR is used to re-pair: refused, and the old key still works.
        await #expect(throws: PairingError.self) { _ = try await client.pair(link(code: "expired")) }
        #expect(try keys.key(for: "agent-1")?.publicKeyRaw == before)
        let c = MacConnection(record: first, transport: transport, keyStore: keys, timing: fastTiming())
        c.start()
        defer { c.stop() }
        #expect(await eventually { c.state == .connected(.tailscale) })
    }

    @Test func differentAgentIsRefused() async {
        let agent = FakeAgent(agentId: "someone-else", route: .tailscale)
        agent.pairingCode = "code-1"
        transport.set(tsURL, .agent(agent))
        await #expect(throws: PairingError.differentAgent) {
            _ = try await PairingClient(transport: self.transport, keyStore: self.keys, deviceName: "x", timing: fastTiming())
                .pair(link())
        }
    }

    @Test func pairsOverTunnelWhenTailscaleIsDown() async throws {
        let agent = FakeAgent(agentId: "agent-1", route: .cloudflare)
        agent.pairingCode = "code-1"
        transport.set(cfURL, .agent(agent))
        let r = try await PairingClient(transport: transport, keyStore: keys, deviceName: "x", timing: fastTiming()).pair(link())
        #expect(r.tunnelHost == "deck-test.example.com")
        #expect(r.tailscale?.host == "100.100.1.2")
        #expect(agent.devices[r.deviceId] != nil)
    }

    @Test func unreachableEverywhere() async {
        await #expect(throws: PairingError.self) {
            _ = try await PairingClient(transport: self.transport, keyStore: self.keys, deviceName: "x", timing: fastTiming()).pair(link())
        }
    }

    @Test func modelPersistsAndRemoves() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deck-client-\(UUID().uuidString)")
        let store = MacStore(file: dir.appendingPathComponent("macs.json"))
        let secrets = InMemorySecretStore()
        let agent = FakeAgent(agentId: "agent-1", route: .tailscale)
        agent.pairingCode = "code-1"
        transport.set(tsURL, .agent(agent))
        let model = DeckModel(store: store, transport: transport, keyStore: keys, secrets: secrets, timing: fastTiming())
        let token = AccessToken(clientId: "i", clientSecret: "s")
        _ = try await model.pair(link(), deviceName: "x", accessToken: token)
        #expect(store.load().map(\.agentId) == ["agent-1"])
        #expect(model.accessToken(for: "agent-1") == token)
        let reloaded = DeckModel(store: store, transport: transport, keyStore: keys, secrets: secrets)
        #expect(reloaded.macs.count == 1)
        #expect(reloaded.connection("agent-1") != nil)
        model.remove("agent-1")
        #expect(store.load().isEmpty)
        #expect(try keys.key(for: "agent-1") == nil)
        #expect(model.accessToken(for: "agent-1") == nil)
    }
}
