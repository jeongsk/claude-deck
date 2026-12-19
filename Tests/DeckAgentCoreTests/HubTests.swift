#if os(macOS)
import CryptoKit
import Foundation
import Testing
@testable import DeckAgentCore
import DeckProtocol

@Suite struct PairingCodeTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func singleUse() {
        var p = PairingCodes()
        let a = p.issue(now: t0)
        #expect(p.redeem(a.code, now: t0) == .accepted)
        #expect(p.redeem(a.code, now: t0) == .noActiveCode)
    }

    @Test func expires() {
        var p = PairingCodes()
        let a = p.issue(now: t0)
        #expect(p.redeem(a.code, now: t0.addingTimeInterval(301)) == .noActiveCode)
    }

    @Test func fiveMissesRevoke() {
        var p = PairingCodes()
        let a = p.issue(now: t0)
        for _ in 0..<5 { #expect(p.redeem("wrong", now: t0) == .rejected) }
        #expect(p.redeem(a.code, now: t0) == .noActiveCode)
    }
}

@Suite struct ButtonTests {
    @Test func configParsesAllActionTypes() throws {
        let json = """
        {"columns":4,"buttons":[
          {"id":"a","title":"A","action":{"type":"openApp","bundleId":"com.apple.Terminal"}},
          {"id":"b","title":"B","action":{"type":"openURL","url":"https://example.com"}},
          {"id":"c","title":"C","action":{"type":"shortcut","key":"space","modifiers":["cmd"]}},
          {"id":"d","title":"D","action":{"type":"command","executable":"/usr/bin/true","arguments":[]}}
        ]}
        """
        let cfg = try JSONDecoder().decode(ButtonConfig.self, from: Data(json.utf8)).validated()
        #expect(cfg.buttons.count == 4)
        #expect(cfg.list.buttons.map(\.id) == ["a", "b", "c", "d"])
        // Round trip through our own encoder.
        let again = try JSONDecoder().decode(ButtonConfig.self, from: try JSONEncoder().encode(cfg))
        #expect(again == cfg)
    }

    @Test func listNeverExposesActions() throws {
        let data = try DeckCodec.encode(DeckEnvelope(.buttonsList(ButtonConfig.example.list)))
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("/usr/bin/say"))
        #expect(!text.contains("com.apple.Terminal"))
        #expect(!text.contains("action"))
    }

    @Test func rejectsBadConfigs() {
        let rel = #"{"columns":3,"buttons":[{"id":"x","title":"X","action":{"type":"command","executable":"say"}}]}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ButtonConfig.self, from: Data(rel.utf8)) }
        let unknown = #"{"columns":3,"buttons":[{"id":"x","title":"X","action":{"type":"shell","cmd":"ls"}}]}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ButtonConfig.self, from: Data(unknown.utf8)) }
        let dup = ButtonConfig(columns: 3, buttons: [
            ButtonDefinition(id: "x", title: "1", action: .openURL("https://a")),
            ButtonDefinition(id: "x", title: "2", action: .openURL("https://b")),
        ])
        #expect(throws: ButtonConfig.ValidationError.duplicateId("x")) { try dup.validated() }
        #expect(throws: ButtonConfig.ValidationError.badColumns(0)) { try ButtonConfig(columns: 0, buttons: []).validated() }
    }

    @Test func runnerOnlyRunsRegisteredButtons() async {
        let exec = FakeExecutor()
        let runner = ButtonRunner(config: .example, executor: exec)
        let bad = await runner.press("rm-rf")
        #expect(!bad.ok)
        #expect(exec.performed.isEmpty)
        let good = await runner.press("terminal")
        #expect(good.ok)
        #expect(exec.performed == [.openApp(bundleId: "com.apple.Terminal", path: nil)])
    }

    @Test func runnerDebouncesAndLocks() async {
        let exec = FakeExecutor()
        exec.delay = 200_000_000
        let runner = ButtonRunner(config: .example, executor: exec)
        let t = Date()
        async let first = runner.press("terminal", now: t)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let second = await runner.press("terminal", now: t.addingTimeInterval(2))
        #expect(second.message == "이미 실행 중")
        #expect(await first.ok)
        // The refused press did not count; the next one within 1s of the first does.
        let third = await runner.press("terminal", now: t.addingTimeInterval(0.5))
        #expect(third.message == "너무 빠름")
    }

    @Test func commandRunnerRunsWithoutShellAndTimesOut() async {
        // Only harmless binaries: /bin/echo and /bin/sleep.
        let ok = await CommandRunner.run(executable: "/bin/echo", arguments: ["hello; rm -rf /"], timeout: 5)
        #expect(ok.ok)
        #expect(ok.message == "hello; rm -rf /")
        let slow = await CommandRunner.run(executable: "/bin/sleep", arguments: ["5"], timeout: 0.3)
        #expect(!slow.ok)
        #expect(slow.message == "시간 초과")
        let missing = await CommandRunner.run(executable: "/nonexistent/x", arguments: [], timeout: 1)
        #expect(!missing.ok)
    }

    @Test func keyCodes() {
        #expect(KeyCodes.code(for: "space") == 0x31)
        #expect(KeyCodes.code(for: "A") == 0x00)
        #expect(KeyCodes.code(for: "nope") == nil)
    }
}

@Suite struct SecureFileTests {
    @Test func refusesGroupWritableFiles() throws {
        let dir = tempDir()
        let url = dir.appendingPathComponent("buttons.json")
        try SecureFile.write(try JSONEncoder().encode(ButtonConfig.example), to: url)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try ButtonConfigStore.loadOrCreate(url) == .example)
        chmod(url.path, 0o666)
        #expect(throws: SecureFileError.writableByOthers("buttons.json")) { try ButtonConfigStore.loadOrCreate(url) }
    }

    @Test func refusesSymlinks() throws {
        let dir = tempDir()
        let real = dir.appendingPathComponent("real.json")
        try SecureFile.write(Data("{}".utf8), to: real)
        let link = dir.appendingPathComponent("devices.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(throws: SecureFileError.notRegularFile("devices.json")) { try SecureFile.read(link) }
    }

    @Test func configCreatedOnceWithSecrets() throws {
        let paths = AgentPaths(directory: tempDir())
        let a = try AgentConfigStore.loadOrCreate(paths, defaultName: "Studio")
        let b = try AgentConfigStore.loadOrCreate(paths, defaultName: "Other")
        #expect(a == b)
        #expect(a.webhookToken.count == 43)
        #expect(a.webhookURL().hasPrefix("http://127.0.0.1:8786/hook/"))
    }
}

@Suite struct AgentHubTests {
    let clock = TestClock()

    func makeHub(devicesFile: URL? = nil, timing: AgentHub.Timing = .init()) throws -> (AgentHub, FakeExecutor, AgentConfig) {
        let config = AgentConfig(agentId: "agent-1", agentName: "Studio", webhookToken: "tok")
        let exec = FakeExecutor()
        let clock = clock
        let hub = AgentHub(config: config, devices: try DeviceRegistry(file: devicesFile), buttons: .example,
                           executor: exec, timing: timing, clock: { clock.now })
        return (hub, exec, config)
    }

    /// Pairs a phone and returns the authenticated peer.
    func pairAndAuth(_ hub: AgentHub, phone: Phone, route: Route = .tailscale) async throws -> FakePeer {
        let link = await hub.startPairing(tailscale: HostPort(host: "100.64.0.1", port: 8787), tunnelHost: nil)
        let peer = FakePeer()
        let id = await hub.connect(peer, route: route)
        let nonce = try #require(peer.hello?.nonce)
        await hub.receive(phone.pairRequest(code: link.code), from: id)
        #expect(peer.types.contains("pair.ok"))
        await hub.receive(phone.auth(agentId: "agent-1", nonce: nonce, route: route), from: id)
        #expect(peer.types.suffix(3) == ["auth.ok", "sessions.snapshot", "buttons.list"])
        return peer
    }

    @Test func webhookRequiresTokenPathAndPost() async throws {
        let (hub, _, _) = try makeHub()
        let body = try Fixture.data("user-prompt")
        #expect(await hub.ingestWebhook(method: "POST", path: "/hook/wrong", body: body) == 404)
        #expect(await hub.ingestWebhook(method: "GET", path: "/hook/tok", body: Data()) == 405)
        #expect(await hub.ingestWebhook(method: "POST", path: "/hook/tok", body: Data("nope".utf8)) == 400)
        #expect(await hub.ingestWebhook(method: "POST", path: "/hook/tok", body: Data(count: AgentHub.maxWebhookBody + 1)) == 413)
        #expect(await hub.ingestWebhook(method: "POST", path: "/hook/tok", body: body) == 204)
        #expect(await hub.status.sessions.count == 1)
    }

    @Test func reportsIgnoredSources() async throws {
        let (hub, _, _) = try makeHub()
        #expect(await hub.ingestWebhook(method: "POST", path: "/hook/tok", body: try Fixture.data("codex-prompt")) == 204)
        #expect(await hub.status.ignoredSources == ["codex"])
        #expect(await hub.status.sessions.isEmpty)
    }

    @Test func pairAuthThenReceiveLiveUpdates() async throws {
        let (hub, _, _) = try makeHub()
        let phone = Phone()
        let peer = try await pairAndAuth(hub, phone: phone)
        #expect(await hub.ingestWebhook(method: "POST", path: "/hook/tok", body: try Fixture.data("permission-bash")) == 204)
        guard case .sessionUpdate(let u) = peer.sent.last?.message else {
            Issue.record("expected session.update")
            return
        }
        #expect(u.session.status == .waitingPermission)
        #expect(await hub.status.connectedDevices[phone.deviceId] == .tailscale)
    }

    @Test func unauthenticatedPeersGetNothing() async throws {
        let (hub, _, _) = try makeHub()
        let peer = FakePeer()
        let id = await hub.connect(peer, route: .tailscale)
        _ = await hub.ingestWebhook(method: "POST", path: "/hook/tok", body: try Fixture.data("user-prompt"))
        #expect(peer.types == ["hello"])
        await hub.receive(encode(.buttonPress(ButtonPressBody(buttonId: "terminal"))), from: id)
        #expect(peer.closed)
        #expect(peer.lastError?.code == "unauthenticated")
    }

    @Test func wrongCodeFails() async throws {
        let (hub, _, _) = try makeHub()
        _ = await hub.startPairing(tailscale: nil, tunnelHost: "deck.example.com")
        let peer = FakePeer()
        let id = await hub.connect(peer, route: .cloudflare)
        await hub.receive(Phone().pairRequest(code: "guess"), from: id)
        #expect(peer.closed)
        #expect(peer.lastError?.code == "pair_failed")
        #expect(await hub.status.devices.isEmpty)
    }

    @Test func authFailures() async throws {
        let (hub, _, _) = try makeHub()
        let phone = Phone()
        _ = try await pairAndAuth(hub, phone: phone)

        // Replayed/wrong nonce.
        let p1 = FakePeer()
        let id1 = await hub.connect(p1, route: .tailscale)
        await hub.receive(phone.auth(agentId: "agent-1", nonce: "old-nonce", route: .tailscale), from: id1)
        #expect(p1.lastError?.code == "auth_failed")
        #expect(p1.closed)

        // Signature made for the other route.
        let p2 = FakePeer()
        let id2 = await hub.connect(p2, route: .cloudflare)
        await hub.receive(phone.auth(agentId: "agent-1", nonce: p2.hello!.nonce, route: .tailscale), from: id2)
        #expect(p2.lastError?.code == "auth_failed")

        // Unknown device.
        let p3 = FakePeer()
        let id3 = await hub.connect(p3, route: .tailscale)
        await hub.receive(Phone().auth(agentId: "agent-1", nonce: p3.hello!.nonce, route: .tailscale), from: id3)
        #expect(p3.lastError?.message == "unknown device")

        // Correct reconnect works over the tunnel too.
        let p4 = FakePeer()
        let id4 = await hub.connect(p4, route: .cloudflare)
        await hub.receive(phone.auth(agentId: "agent-1", nonce: p4.hello!.nonce, route: .cloudflare), from: id4)
        #expect(p4.types.contains("auth.ok"))
    }

    @Test func buttonPressRunsOnlyRegisteredIds() async throws {
        let (hub, exec, _) = try makeHub()
        let peer = try await pairAndAuth(hub, phone: Phone())
        let id = await hub.connectionIds().first!
        await hub.receive(encode(.buttonPress(ButtonPressBody(buttonId: "say-done")), id: "r1"), from: id)
        await hub.receive(encode(.buttonPress(ButtonPressBody(buttonId: "not-there")), id: "r2"), from: id)
        #expect(await peer.waitFor("button.result", count: 2))
        let results = peer.sent.compactMap { e -> (String?, ButtonResultBody)? in
            if case .buttonResult(let b) = e.message { return (e.id, b) }
            return nil
        }
        #expect(results.first { $0.0 == "r1" }?.1.ok == true)
        #expect(results.first { $0.0 == "r2" }?.1.ok == false)
        #expect(exec.performed == [.command(executable: "/usr/bin/say", arguments: ["done"], timeoutSeconds: 10)])
    }

    @Test func removingDeviceDisconnectsAndBlocks() async throws {
        let dir = tempDir()
        let (hub, _, _) = try makeHub(devicesFile: dir.appendingPathComponent("devices.json"))
        let phone = Phone()
        let peer = try await pairAndAuth(hub, phone: phone)
        // Persisted: a fresh registry sees the device, public key only.
        let saved = try String(contentsOf: dir.appendingPathComponent("devices.json"), encoding: .utf8)
        #expect(saved.contains(phone.publicKey))
        await hub.removeDevice(phone.deviceId)
        #expect(peer.closed)
        let p2 = FakePeer()
        let id2 = await hub.connect(p2, route: .tailscale)
        await hub.receive(phone.auth(agentId: "agent-1", nonce: p2.hello!.nonce, route: .tailscale), from: id2)
        #expect(p2.lastError?.code == "auth_failed")
    }

    @Test func authTimeoutAndIdleTimeout() async throws {
        var timing = AgentHub.Timing()
        timing.authTimeout = 0.1
        let (hub, _, _) = try makeHub(timing: timing)
        let lazy = FakePeer()
        await hub.connect(lazy, route: .tailscale)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(lazy.closed)
        #expect(lazy.lastError?.code == "auth_timeout")

        let peer = try await pairAndAuth(hub, phone: Phone())
        clock.advance(61)
        await hub.tick()
        #expect(peer.closed)
    }

    @Test func versionMismatchCloses() async throws {
        let (hub, _, _) = try makeHub()
        let peer = FakePeer()
        let id = await hub.connect(peer, route: .tailscale)
        await hub.receive(Data(#"{"v":2,"type":"ping","body":{}}"#.utf8), from: id)
        #expect(peer.lastError?.code == "version")
        #expect(peer.closed)
    }

    @Test func buttonsReloadIsPushed() async throws {
        let (hub, _, _) = try makeHub()
        let peer = try await pairAndAuth(hub, phone: Phone())
        await hub.updateButtons(ButtonConfig(columns: 2, buttons: [ButtonDefinition(id: "x", title: "X", action: .openURL("https://example.com"))]))
        guard case .buttonsList(let l) = peer.sent.last?.message else {
            Issue.record("expected buttons.list")
            return
        }
        #expect(l.columns == 2)
        #expect(l.buttons.map(\.id) == ["x"])
    }
}

@Suite struct HTTPParserTests {
    func parse(_ s: String, maxBody: Int = 100) -> HTTPRequestParser.Result {
        HTTPRequestParser.parse(Data(s.utf8), maxBody: maxBody, maxHeader: 1024)
    }

    @Test func cases() {
        #expect(parse("POST /hook/x HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}") == .request(method: "POST", path: "/hook/x", body: Data("{}".utf8)))
        #expect(parse("POST /hook/x HTTP/1.1\r\nContent-Length: 5\r\n\r\n{}") == .incomplete)
        #expect(parse("POST /hook/x HTTP/1.1\r\nContent-Le") == .incomplete)
        #expect(parse("POST /x HTTP/1.1\r\nContent-Length: 500\r\n\r\n") == .failure(413))
        #expect(parse("POST /x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n") == .failure(501))
        #expect(parse("garbage\r\n\r\n") == .failure(400))
        #expect(parse(String(repeating: "a", count: 2000)) == .failure(431))
    }
}
#endif
