#if os(macOS)
import CryptoKit
import Foundation
import Testing
@testable import DeckAgentCore
import DeckProtocol

enum Fixture {
    static func data(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/codeisland"))
        return try Data(contentsOf: url)
    }

    static func event(_ name: String) throws -> HookEvent {
        try HookEventParser.parse(try data(name))
    }
}

func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("claude-deck-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

final class FakePeer: DeckPeer, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [DeckEnvelope] = []
    private var _closed = false

    func send(_ envelope: DeckEnvelope) {
        lock.lock(); _sent.append(envelope); lock.unlock()
    }

    func close() {
        lock.lock(); _closed = true; lock.unlock()
    }

    var sent: [DeckEnvelope] { lock.lock(); defer { lock.unlock() }; return _sent }
    var closed: Bool { lock.lock(); defer { lock.unlock() }; return _closed }
    var types: [String] { sent.map(\.message.type) }

    var hello: HelloBody? {
        for e in sent { if case .hello(let h) = e.message { return h } }
        return nil
    }

    var lastError: ErrorBody? {
        for e in sent.reversed() { if case .error(let b) = e.message { return b } }
        return nil
    }

    func waitFor(_ type: String, count: Int = 1, timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if types.filter({ $0 == type }).count >= count { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }
}

final class FakeExecutor: ButtonExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var _performed: [ButtonAction] = []
    var delay: UInt64 = 0

    func perform(_ action: ButtonAction) async -> ButtonOutcome {
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        lock.withLock { _performed.append(action) }
        return ButtonOutcome(ok: true, message: "fake")
    }

    var performed: [ButtonAction] { lock.lock(); defer { lock.unlock() }; return _performed }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Date
    init(_ t: Date = Date(timeIntervalSince1970: 1_800_000_000)) { self.t = t }
    var now: Date { lock.lock(); defer { lock.unlock() }; return t }
    func advance(_ s: TimeInterval) { lock.lock(); t = t.addingTimeInterval(s); lock.unlock() }
}

struct Phone {
    let key = P256.Signing.PrivateKey()
    let deviceId = UUID().uuidString
    var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }

    func pairRequest(code: String) -> Data {
        try! DeckCodec.encode(DeckEnvelope(.pairRequest(PairRequestBody(code: code, deviceId: deviceId, deviceName: "Test iPhone", publicKey: publicKey))))
    }

    func auth(agentId: String, nonce: String, route: Route) -> Data {
        let c = DeckAuth.challenge(agentId: agentId, deviceId: deviceId, nonce: nonce, route: route)
        let sig = try! DeckAuth.sign(challenge: c) { try key.signature(for: $0) }
        return try! DeckCodec.encode(DeckEnvelope(.auth(AuthBody(deviceId: deviceId, signature: sig))))
    }
}

func encode(_ m: DeckMessage, id: String? = nil) -> Data {
    try! DeckCodec.encode(DeckEnvelope(m, id: id))
}
#endif
