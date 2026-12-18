import Foundation
@testable import DeckClientCore
import DeckProtocol

/// A blocking message queue that `close()` unblocks.
final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    private var waiter: CheckedContinuation<String, Error>?
    private(set) var closed = false

    func push(_ s: String) {
        lock.lock()
        if let w = waiter {
            waiter = nil
            lock.unlock()
            w.resume(returning: s)
            return
        }
        items.append(s)
        lock.unlock()
    }

    func close() {
        lock.lock()
        closed = true
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume(throwing: TransportClosed())
    }

    func next() async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if !items.isEmpty {
                let s = items.removeFirst()
                lock.unlock()
                cont.resume(returning: s)
            } else if closed {
                lock.unlock()
                cont.resume(throwing: TransportClosed())
            } else {
                waiter = cont
                lock.unlock()
            }
        }
    }
}

/// Scripted stand-in for a Mac agent, speaking the real protocol.
final class FakeAgent: @unchecked Sendable {
    let agentId: String
    let route: Route
    private let lock = NSLock()
    var pairingCode: String?
    var devices: [String: String] = [:]  // deviceId -> publicKey
    var sessions: [SessionInfo] = []
    var buttons = ButtonsListBody(columns: 3, buttons: [ButtonInfo(id: "b1", title: "One")])
    private(set) var conns: [FakeAgentConn] = []
    private(set) var pressed: [String] = []
    private(set) var seenHeaders: [[String: String]] = []

    init(agentId: String, route: Route) {
        self.agentId = agentId
        self.route = route
    }

    func open(headers: [String: String]) -> FakeAgentConn {
        let c = FakeAgentConn(agent: self)
        lock.lock(); conns.append(c); seenHeaders.append(headers); lock.unlock()
        c.reply(.hello(HelloBody(agentId: agentId, agentName: "Fake Mac", nonce: c.nonce, serverTime: Date())))
        return c
    }

    var liveConns: [FakeAgentConn] { lock.lock(); defer { lock.unlock() }; return conns.filter { !$0.inbox.closed } }
    var headers: [[String: String]] { lock.lock(); defer { lock.unlock() }; return seenHeaders }

    func push(_ m: DeckMessage) {
        for c in liveConns where c.authed { c.reply(m) }
    }

    func handle(_ env: DeckEnvelope, on c: FakeAgentConn) {
        switch env.message {
        case .pairRequest(let p):
            lock.lock()
            let ok = pairingCode != nil && p.code == pairingCode
            if ok { pairingCode = nil; devices[p.deviceId] = p.publicKey }
            lock.unlock()
            c.reply(ok ? .pairOK(PairOKBody(deviceId: p.deviceId, agentId: agentId, agentName: "Fake Mac"))
                       : .error(ErrorBody(code: "pair_failed", message: "invalid or expired code")))
        case .auth(let a):
            lock.lock(); let key = devices[a.deviceId]; lock.unlock()
            let challenge = DeckAuth.challenge(agentId: agentId, deviceId: a.deviceId, nonce: c.nonce, route: route)
            guard let key, DeckAuth.verify(signature: a.signature, challenge: challenge, publicKey: key) else {
                c.reply(.error(ErrorBody(code: "auth_failed", message: key == nil ? "unknown device" : "bad signature")))
                c.close()
                return
            }
            c.authed = true
            c.reply(.authOK(AuthOKBody(deviceId: a.deviceId)))
            c.reply(.sessionsSnapshot(SnapshotBody(sessions: sessions, hosts: [HostInfo(id: "local", name: "Fake Mac")])))
            c.reply(.buttonsList(buttons))
        case .buttonPress(let b):
            lock.lock(); pressed.append(b.buttonId); lock.unlock()
            c.reply(.buttonResult(ButtonResultBody(buttonId: b.buttonId, ok: b.buttonId == "b1", message: nil)), id: env.id)
        case .ping:
            c.reply(.pong, id: env.id)
        default:
            break
        }
    }
}

final class FakeAgentConn: TransportConnection, @unchecked Sendable {
    let inbox = Inbox()
    let nonce = DeckAuth.makeNonce()
    weak var agent: FakeAgent?
    var authed = false

    init(agent: FakeAgent) { self.agent = agent }

    func reply(_ m: DeckMessage, id: String? = nil) {
        inbox.push(try! DeckCodec.encodeString(DeckEnvelope(m, id: id)))
    }

    func send(_ text: String) async throws {
        guard !inbox.closed else { throw TransportClosed() }
        agent?.handle(try DeckCodec.decode(text), on: self)
    }

    func receive() async throws -> String { try await inbox.next() }
    func close() { inbox.close() }
}

/// Connects but never says anything (a host that accepts TCP and stalls).
final class SilentConn: TransportConnection, @unchecked Sendable {
    let inbox = Inbox()
    func send(_ text: String) async throws {}
    func receive() async throws -> String { try await inbox.next() }
    func close() { inbox.close() }
}

struct Unreachable: Error {}

/// Routes URLs to fake agents; anything else is unreachable.
final class FakeTransport: Transport, @unchecked Sendable {
    enum Behavior { case unreachable, silent, agent(FakeAgent) }
    private let lock = NSLock()
    private var table: [String: Behavior] = [:]
    private(set) var attempts: [String] = []

    func set(_ url: URL, _ b: Behavior) { lock.lock(); table[url.absoluteString] = b; lock.unlock() }

    var attemptLog: [String] { lock.lock(); defer { lock.unlock() }; return attempts }

    func connect(url: URL, headers: [String: String]) async throws -> TransportConnection {
        let b = lock.withLock {
            attempts.append(url.absoluteString)
            return table[url.absoluteString] ?? .unreachable
        }
        switch b {
        case .unreachable: throw Unreachable()
        case .silent: return SilentConn()
        case .agent(let a): return a.open(headers: headers)
        }
    }
}

@MainActor
func eventually(_ timeout: TimeInterval = 3, _ cond: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return cond()
}
