import CryptoKit
import Foundation
import Testing
@testable import DeckProtocol

@Suite struct CodecTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func roundTrip(_ m: DeckMessage, id: String? = nil) throws {
        let env = DeckEnvelope(m, id: id)
        let decoded = try DeckCodec.decode(try DeckCodec.encode(env))
        #expect(decoded == env)
    }

    @Test func everyMessageRoundTrips() throws {
        let session = SessionInfo(
            hostId: "local", hostName: "Studio", sessionId: "s1", source: "claude", cwd: "/tmp/x",
            project: "x", title: "t", status: .waitingPermission, lastPrompt: "p",
            pending: PendingInfo(kind: .permission, tool: "Bash", summary: "ls", since: now),
            startedAt: now, updatedAt: now
        )
        try roundTrip(.hello(HelloBody(agentId: "a", agentName: "Mac", nonce: "n", serverTime: now)))
        try roundTrip(.pairRequest(PairRequestBody(code: "c", deviceId: "d", deviceName: "iPhone", publicKey: "k")))
        try roundTrip(.pairOK(PairOKBody(deviceId: "d", agentId: "a", agentName: "Mac")))
        try roundTrip(.auth(AuthBody(deviceId: "d", signature: "s")))
        try roundTrip(.authOK(AuthOKBody(deviceId: "d")))
        try roundTrip(.sessionsSnapshot(SnapshotBody(sessions: [session], hosts: [HostInfo(id: "local", name: "Studio")])))
        try roundTrip(.sessionUpdate(SessionUpdateBody(session: session)))
        try roundTrip(.sessionRemove(SessionRemoveBody(hostId: "local", sessionId: "s1")))
        try roundTrip(.buttonsList(ButtonsListBody(columns: 3, buttons: [ButtonInfo(id: "b", title: "B", symbol: "star", color: "#fff")])))
        try roundTrip(.buttonPress(ButtonPressBody(buttonId: "b")), id: "r1")
        try roundTrip(.buttonResult(ButtonResultBody(buttonId: "b", ok: true, message: nil)), id: "r1")
        try roundTrip(.ping, id: "p")
        try roundTrip(.pong)
        try roundTrip(.error(ErrorBody(code: "x", message: "y")))
    }

    @Test func wireFormatHasEnvelopeFields() throws {
        let data = try DeckCodec.encode(DeckEnvelope(.buttonPress(ButtonPressBody(buttonId: "b1")), id: "r9"))
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj["v"] as? Int == 1)
        #expect(obj["type"] as? String == "button.press")
        #expect(obj["id"] as? String == "r9")
        #expect((obj["body"] as? [String: Any])?["buttonId"] as? String == "b1")
    }

    @Test func rejectsOtherVersion() {
        #expect(throws: DeckCodecError.unsupportedVersion(2)) {
            try DeckCodec.decode(#"{"v":2,"type":"ping","body":{}}"#)
        }
    }

    @Test func rejectsUnknownType() {
        #expect(throws: DeckCodecError.unknownType("shell.exec")) {
            try DeckCodec.decode(#"{"v":1,"type":"shell.exec","body":{"cmd":"rm -rf /"}}"#)
        }
    }

    @Test func rejectsMalformed() {
        #expect(throws: DeckCodecError.self) { try DeckCodec.decode("not json") }
        #expect(throws: DeckCodecError.self) { try DeckCodec.decode(#"{"v":1,"type":"auth","body":{}}"#) }
    }

    @Test func rejectsOversizedFrame() {
        let big = Data(repeating: 0x20, count: DeckCodec.maxFrameBytes + 1)
        #expect(throws: DeckCodecError.tooLarge(big.count)) { try DeckCodec.decode(big) }
    }
}

@Suite struct PairingLinkTests {
    @Test func roundTripsBothRoutes() throws {
        let link = PairingLink(agentId: "agent-1", agentName: "Studio Mac", tailscale: HostPort(host: "100.101.102.103", port: 8787),
                               tunnelHost: "deck-studio.example.com", code: "abc_DEF-123")
        let parsed = try PairingLink(parsing: link.url.absoluteString)
        #expect(parsed == link)
    }

    @Test func tailscaleOnlyAndTunnelOnly() throws {
        let a = try PairingLink(parsing: "claudedeck://pair?v=1&agent=a&ts=100.64.0.1:8787&code=c")
        #expect(a.tailscale == HostPort(host: "100.64.0.1", port: 8787))
        #expect(a.tunnelHost == nil)
        #expect(a.agentName == "a")
        let b = try PairingLink(parsing: "claudedeck://pair?v=1&agent=a&cf=Deck.Example.com&code=c")
        #expect(b.tailscale == nil)
        #expect(b.tunnelHost == "deck.example.com")
    }

    @Test func ipv6AndMagicDNS() throws {
        let a = try PairingLink(parsing: "claudedeck://pair?v=1&agent=a&ts=%5Bfd7a:115c:a1e0::1%5D:8787&code=c")
        #expect(a.tailscale?.host == "fd7a:115c:a1e0::1")
        let b = try PairingLink(parsing: "claudedeck://pair?v=1&agent=a&ts=studio.tail-net.ts.net:8787&code=c")
        #expect(b.tailscale?.host == "studio.tail-net.ts.net")
        #expect(Endpoints.tailscaleURL(a.tailscale!).absoluteString == "ws://[fd7a:115c:a1e0::1]:8787/ws")
        #expect(Endpoints.tunnelURL("deck.example.com").absoluteString == "wss://deck.example.com/ws")
    }

    @Test func rejectsBadLinks() {
        #expect(throws: PairingLink.ParseError.notAPairingLink) { try PairingLink(parsing: "https://example.com/pair?v=1") }
        #expect(throws: PairingLink.ParseError.unsupportedVersion) { try PairingLink(parsing: "claudedeck://pair?v=9&agent=a&ts=1.2.3.4:1&code=c") }
        #expect(throws: PairingLink.ParseError.missing("code")) { try PairingLink(parsing: "claudedeck://pair?v=1&agent=a&ts=1.2.3.4:1") }
        #expect(throws: PairingLink.ParseError.missing("agent")) { try PairingLink(parsing: "claudedeck://pair?v=1&ts=1.2.3.4:1&code=c") }
        #expect(throws: PairingLink.ParseError.missing("ts or cf")) { try PairingLink(parsing: "claudedeck://pair?v=1&agent=a&code=c") }
        #expect(throws: PairingLink.ParseError.invalid("ts")) { try PairingLink(parsing: "claudedeck://pair?v=1&agent=a&ts=host:99999&code=c") }
        #expect(throws: PairingLink.ParseError.invalid("cf")) { try PairingLink(parsing: "claudedeck://pair?v=1&agent=a&cf=evil.com/path&code=c") }
        #expect(throws: PairingLink.ParseError.invalid("cf")) { try PairingLink(parsing: "claudedeck://pair?v=1&agent=a&cf=localhost&code=c") }
    }
}

@Suite struct AuthTests {
    let key = P256.Signing.PrivateKey()
    var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }

    func sign(_ c: Data) throws -> String { try DeckAuth.sign(challenge: c) { try key.signature(for: $0) } }

    @Test func validSignatureVerifies() throws {
        let c = DeckAuth.challenge(agentId: "a", deviceId: "d", nonce: "n", route: .tailscale)
        #expect(DeckAuth.verify(signature: try sign(c), challenge: c, publicKey: publicKey))
    }

    @Test func signatureIsBoundToNonceRouteDeviceAgent() throws {
        let sig = try sign(DeckAuth.challenge(agentId: "a", deviceId: "d", nonce: "n", route: .tailscale))
        for other in [
            DeckAuth.challenge(agentId: "a", deviceId: "d", nonce: "n2", route: .tailscale),
            DeckAuth.challenge(agentId: "a", deviceId: "d", nonce: "n", route: .cloudflare),
            DeckAuth.challenge(agentId: "a", deviceId: "d2", nonce: "n", route: .tailscale),
            DeckAuth.challenge(agentId: "a2", deviceId: "d", nonce: "n", route: .tailscale),
        ] {
            #expect(!DeckAuth.verify(signature: sig, challenge: other, publicKey: publicKey))
        }
    }

    @Test func otherKeyFails() throws {
        let c = DeckAuth.challenge(agentId: "a", deviceId: "d", nonce: "n", route: .tailscale)
        let otherKey = P256.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        #expect(!DeckAuth.verify(signature: try sign(c), challenge: c, publicKey: otherKey))
        #expect(!DeckAuth.verify(signature: "garbage", challenge: c, publicKey: publicKey))
        #expect(!DeckAuth.verify(signature: try sign(c), challenge: c, publicKey: "garbage"))
    }

    @Test func noncesAreRandomAndURLSafe() {
        let a = DeckAuth.makeNonce(), b = DeckAuth.makeNonce()
        #expect(a != b)
        #expect(a.count == 43)
        #expect(!a.contains("+") && !a.contains("/") && !a.contains("="))
    }

    @Test func constantTimeEquals() {
        #expect(DeckAuth.constantTimeEquals("abc", "abc"))
        #expect(!DeckAuth.constantTimeEquals("abc", "abd"))
        #expect(!DeckAuth.constantTimeEquals("abc", "abcd"))
    }
}
