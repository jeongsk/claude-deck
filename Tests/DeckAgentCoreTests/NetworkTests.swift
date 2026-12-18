#if os(macOS)
import Foundation
import Network
import Testing
@testable import DeckAgentCore
import DeckProtocol

@Suite struct PeerFilterTests {
    func ep(_ host: String) -> NWEndpoint { .hostPort(host: NWEndpoint.Host(host), port: 1) }

    @Test func tailnet() {
        let f = PeerFilter.tailnet(allowLoopback: false)
        #expect(f.allows(ep("100.64.0.1")))
        #expect(f.allows(ep("100.127.255.254")))
        #expect(!f.allows(ep("100.128.0.1")))
        #expect(!f.allows(ep("100.63.255.255")))
        #expect(!f.allows(ep("192.168.0.10")))
        #expect(!f.allows(ep("127.0.0.1")))
        #expect(f.allows(ep("fd7a:115c:a1e0::1234")))
        #expect(!f.allows(ep("fd7a:115c:a1e1::1")))
        #expect(f.allows(ep("::ffff:100.100.1.1")))
        #expect(PeerFilter.tailnet(allowLoopback: true).allows(ep("127.0.0.1")))
    }

    @Test func loopbackOnly() {
        let f = PeerFilter.loopbackOnly
        #expect(f.allows(ep("127.0.0.1")))
        #expect(f.allows(ep("::1")))
        #expect(!f.allows(ep("100.64.0.1")))
        #expect(!f.allows(ep("10.0.0.1")))
    }
}

/// Real sockets on loopback with ephemeral ports. No system actions run:
/// the button executor is a fake.
@Suite(.serialized) struct LoopbackServerTests {
    func runtime(tunnel: Bool = false) async throws -> (AgentRuntime, FakeExecutor) {
        let paths = AgentPaths(directory: tempDir())
        var cfg = try AgentConfigStore.loadOrCreate(paths, defaultName: "Test Mac")
        cfg.tunnel = TunnelConfig(enabled: tunnel, port: 0, hostname: "deck-test.example.com")
        try AgentConfigStore.save(cfg, paths)
        let exec = FakeExecutor()
        let rt = try AgentRuntime(
            options: .init(paths: paths, defaultName: "Test Mac", tailscaleBind: "127.0.0.1",
                           allowLoopbackOnTailscale: true, portOverride: (0, 0, 0)),
            executor: exec
        )
        try await rt.start()
        return (rt, exec)
    }

    func post(_ port: Int, path: String, body: Data, method: String = "POST") async throws -> Int {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.httpMethod = method
        req.httpBody = method == "POST" ? body : nil
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, resp) = try await URLSession.shared.data(for: req)
        return (resp as! HTTPURLResponse).statusCode
    }

    @Test func tailscaleListenerComesUpWhenAddressAppears() async throws {
        let paths = AgentPaths(directory: tempDir())
        let address = AddressBox()
        let rt = try AgentRuntime(
            options: .init(paths: paths, defaultName: "Test Mac", allowLoopbackOnTailscale: true,
                           portOverride: (0, 0, 0), detectTailscale: { address.value }),
            executor: FakeExecutor()
        )
        try await rt.start()
        defer { rt.stop() }
        #expect(rt.ports.tailscale == nil)
        #expect(rt.problems.contains(AgentRuntime.noTailscale))

        address.value = "127.0.0.1"  // Tailscale came up after login
        await rt.refreshTailscaleListener()
        let port = try #require(rt.ports.tailscale)
        #expect(rt.tailscaleHost == "127.0.0.1")
        #expect(!rt.problems.contains(AgentRuntime.noTailscale))
        let ws = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/ws")!)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }
        guard case .string(let s) = try await ws.receive(), case .hello = try DeckCodec.decode(s).message else {
            Issue.record("no hello")
            return
        }

        address.value = nil  // Tailscale went away
        await rt.refreshTailscaleListener()
        #expect(rt.ports.tailscale == nil)
        #expect((await rt.startPairing()).tailscale == nil)
    }

    @Test func webhookOverHTTP() async throws {
        let (rt, _) = try await runtime()
        defer { rt.stop() }
        let body = try Fixture.data("user-prompt")
        #expect(try await post(rt.ports.webhook, path: "/hook/nope", body: body) == 404)
        #expect(try await post(rt.ports.webhook, path: rt.config.webhookPath, body: Data(), method: "GET") == 405)
        #expect(try await post(rt.ports.webhook, path: rt.config.webhookPath, body: body) == 204)
        #expect(await rt.hub.status.sessions.first?.status == .working)
    }

    @Test func pairAndAuthOverWebSocket() async throws {
        let (rt, exec) = try await runtime()
        defer { rt.stop() }
        let link = await rt.startPairing()
        #expect(link.tailscale?.host == "127.0.0.1")
        let phone = Phone()

        let ws = URLSession.shared.webSocketTask(with: Endpoints.tailscaleURL(link.tailscale!))
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }
        func next() async throws -> DeckEnvelope {
            switch try await ws.receive() {
            case .string(let s): return try DeckCodec.decode(s)
            case .data(let d): return try DeckCodec.decode(d)
            @unknown default: throw CancellationError()
            }
        }
        func send(_ d: Data) async throws { try await ws.send(.string(String(decoding: d, as: UTF8.self))) }

        guard case .hello(let hello) = try await next().message else { Issue.record("no hello"); return }
        #expect(hello.agentId == rt.config.agentId)
        try await send(phone.pairRequest(code: link.code))
        guard case .pairOK = try await next().message else { Issue.record("no pair.ok"); return }
        try await send(phone.auth(agentId: hello.agentId, nonce: hello.nonce, route: .tailscale))
        guard case .authOK = try await next().message else { Issue.record("no auth.ok"); return }
        guard case .sessionsSnapshot = try await next().message else { Issue.record("no snapshot"); return }
        guard case .buttonsList(let buttons) = try await next().message else { Issue.record("no buttons"); return }
        #expect(!buttons.buttons.isEmpty)

        #expect(try await post(rt.ports.webhook, path: rt.config.webhookPath, body: try Fixture.data("permission-bash")) == 204)
        guard case .sessionUpdate(let u) = try await next().message else { Issue.record("no update"); return }
        #expect(u.session.status == .waitingPermission)

        try await send(encode(.buttonPress(ButtonPressBody(buttonId: buttons.buttons[0].id)), id: "r1"))
        let result = try await next()
        guard case .buttonResult(let r) = result.message else { Issue.record("no result"); return }
        #expect(result.id == "r1")
        #expect(r.ok)
        #expect(exec.performed.count == 1)
    }

    @Test func tunnelListenerUsesCloudflareRoute() async throws {
        let (rt, _) = try await runtime(tunnel: true)
        defer { rt.stop() }
        let port = try #require(rt.ports.tunnel)
        let link = await rt.startPairing()
        #expect(link.tunnelHost == "deck-test.example.com")
        let phone = Phone()

        let ws = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/ws")!)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }
        func next() async throws -> DeckEnvelope {
            guard case .string(let s) = try await ws.receive() else { throw CancellationError() }
            return try DeckCodec.decode(s)
        }
        func send(_ d: Data) async throws { try await ws.send(.string(String(decoding: d, as: UTF8.self))) }

        guard case .hello(let hello) = try await next().message else { Issue.record("no hello"); return }
        try await send(phone.pairRequest(code: link.code))
        guard case .pairOK = try await next().message else { Issue.record("no pair.ok"); return }
        // A signature for the other route is refused on the tunnel listener.
        try await send(phone.auth(agentId: hello.agentId, nonce: hello.nonce, route: .tailscale))
        guard case .error(let e) = try await next().message else { Issue.record("expected error"); return }
        #expect(e.code == "auth_failed")
    }
}

final class AddressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var v: String?
    var value: String? {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}
#endif
