#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import DeckAgentCore
import DeckProtocol

/// Client frame as a browser/URLSession would send it (masked).
func clientFrame(_ opcode: WebSocketFrame.Opcode, _ payload: Data, fin: Bool = true, mask: [UInt8]? = [1, 2, 3, 4]) -> Data {
    var out = Data([(fin ? 0x80 : 0) | opcode.rawValue])
    let maskBit: UInt8 = mask == nil ? 0 : 0x80
    let n = payload.count
    if n < 126 {
        out.append(maskBit | UInt8(n))
    } else if n <= 0xFFFF {
        out.append(maskBit | 126)
        out.append(contentsOf: [UInt8(n >> 8), UInt8(n & 0xFF)])
    } else {
        out.append(maskBit | 127)
        out.append(contentsOf: (0..<8).reversed().map { UInt8((UInt64(n) >> (8 * UInt64($0))) & 0xFF) })
    }
    guard let mask else { return out + payload }
    out.append(contentsOf: mask)
    out.append(contentsOf: payload.enumerated().map { $0.element ^ mask[$0.offset & 3] })
    return out
}

let upgradeRequest = Data((
    "GET /ws HTTP/1.1\r\nHost: 100.100.1.2:8787\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\n"
    + "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
).utf8)

@Suite struct WebSocketCodecTests {
    @Test func acceptKeyMatchesRFC6455Example() {
        #expect(WebSocketHandshake.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    @Test func upgradeAndRejections() {
        guard case .upgrade(let resp, let consumed) = WebSocketHandshake.parse(upgradeRequest + Data([0x81]), path: "/ws") else {
            Issue.record("expected upgrade")
            return
        }
        #expect(consumed == upgradeRequest.count)
        #expect(String(decoding: resp, as: UTF8.self).hasPrefix("HTTP/1.1 101 "))
        #expect(String(decoding: resp, as: UTF8.self).contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"))

        #expect(WebSocketHandshake.parse(upgradeRequest.prefix(20), path: "/ws") == .incomplete)
        func status(_ req: String) -> String? {
            guard case .reject(let r) = WebSocketHandshake.parse(Data(req.utf8), path: "/ws") else { return nil }
            return String(String(decoding: r, as: UTF8.self).prefix(12))
        }
        let req = String(decoding: upgradeRequest, as: UTF8.self)
        #expect(status("GET /ws HTTP/1.1\r\nHost: x\r\n\r\n") == "HTTP/1.1 400")  // plain HTTP, no upgrade
        #expect(status(req.replacingOccurrences(of: "GET /ws", with: "GET /other")) == "HTTP/1.1 404")
        #expect(status(req.replacingOccurrences(of: "GET /ws", with: "POST /ws")) == "HTTP/1.1 405")
        #expect(status(req.replacingOccurrences(of: "Version: 13", with: "Version: 8")) == "HTTP/1.1 426")
        #expect(status(req.replacingOccurrences(of: "dGhlIHNhbXBsZSBub25jZQ==", with: "short")) == "HTTP/1.1 400")
        #expect(status(String(repeating: "x", count: 17 * 1024)) == "HTTP/1.1 431")
    }

    @Test func readerJoinsFragmentsAndSplitsAcrossFeeds() {
        var r = WebSocketFrameReader(maxMessage: 1024)
        let bytes = clientFrame(.text, Data("hel".utf8), fin: false)
            + clientFrame(.ping, Data("p".utf8))  // control frames may sit between fragments
            + clientFrame(.continuation, Data("lo".utf8))
        var events: [WebSocketFrameReader.Event] = []
        for b in bytes { events += r.feed(Data([b])) }  // one byte at a time
        #expect(events == [.ping(Data("p".utf8)), .message(Data("hello".utf8))])

        let big = Data(repeating: 0x41, count: 70_000)
        var r2 = WebSocketFrameReader(maxMessage: 100_000)
        #expect(r2.feed(clientFrame(.binary, big)) == [.message(big)])
        #expect(r2.feed(clientFrame(.close, Data([0x03, 0xE8]))) == [.closed])
        #expect(r2.feed(clientFrame(.text, Data("after close".utf8))) == [])
    }

    @Test func manyEmptyFragmentsInOneReadDoNotRecurse() {
        var r = WebSocketFrameReader(maxMessage: 1024)
        var bytes = clientFrame(.text, Data(), fin: false)
        let empty = clientFrame(.continuation, Data(), fin: false)
        for _ in 0..<100_000 { bytes.append(empty) }
        bytes.append(clientFrame(.continuation, Data("x".utf8)))
        #expect(r.feed(bytes) == [.message(Data("x".utf8))])
    }

    @Test func readerRejectsProtocolViolations() {
        func first(_ d: Data, max: Int = 1024) -> WebSocketFrameReader.Event? {
            var r = WebSocketFrameReader(maxMessage: max)
            return r.feed(d).first
        }
        #expect(first(clientFrame(.text, Data("x".utf8), mask: nil)) == .fail(code: 1002))  // unmasked
        #expect(first(clientFrame(.text, Data(count: 2000))) == .fail(code: 1009))  // too large
        #expect(first(clientFrame(.text, Data(count: 600), fin: false) + clientFrame(.continuation, Data(count: 600))) == .fail(code: 1009))
        #expect(first(clientFrame(.ping, Data(count: 126))) == .fail(code: 1002))  // control > 125
        #expect(first(clientFrame(.ping, Data(), fin: false)) == .fail(code: 1002))  // fragmented control
        #expect(first(clientFrame(.continuation, Data("x".utf8))) == .fail(code: 1002))  // nothing to continue
        #expect(first(Data([0x83, 0x80, 0, 0, 0, 0])) == .fail(code: 1002))  // reserved opcode
        #expect(first(Data([0xC1, 0x80, 0, 0, 0, 0])) == .fail(code: 1002))  // RSV1 without extension
    }

    @Test func serverFramesAreUnmasked() {
        #expect(WebSocketFrame.encode(.text, Data("hi".utf8)) == Data([0x81, 0x02, 0x68, 0x69]))
        let mid = WebSocketFrame.encode(.binary, Data(count: 300))
        #expect(Array(mid.prefix(4)) == [0x82, 126, 0x01, 0x2C])
        let big = WebSocketFrame.encode(.binary, Data(count: 70_000))
        #expect(Array(big.prefix(10)) == [0x82, 127, 0, 0, 0, 0, 0, 0x01, 0x11, 0x70])
        #expect(WebSocketFrame.close(1009) == Data([0x88, 0x02, 0x03, 0xF1]))
    }
}

/// Raw TCP client for poking the listener with bytes URLSession would never send.
final class RawClient {
    let fd: Int32

    init(port: Int) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var sa = sockaddr_in()
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = UInt16(port).bigEndian
        sa.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard rc == 0 else { throw SocketAddress.Failure(call: "connect", code: errno) }
    }

    deinit { close(fd) }

    func send(_ d: Data) { _ = d.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } }

    /// Reads until the peer closes or `until` matches; nil on timeout.
    func read(until: (Data) -> Bool = { _ in false }) -> Data {
        var all = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while !until(all) {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            all.append(contentsOf: buf[0..<n])
        }
        return all
    }

    /// Server frames after the 101 response: (opcode, payload).
    static func frames(_ d: Data) -> [(UInt8, Data)] {
        guard let r = d.range(of: Data("\r\n\r\n".utf8)) else { return [] }
        var b = [UInt8](d[r.upperBound...])
        var out: [(UInt8, Data)] = []
        while b.count >= 2 {
            var len = Int(b[1] & 0x7F), off = 2
            if len == 126 { len = Int(b[2]) << 8 | Int(b[3]); off = 4 }
            guard b.count >= off + len else { break }
            out.append((b[0] & 0x0F, Data(b[off..<(off + len)])))
            b.removeFirst(off + len)
        }
        return out
    }
}

@Suite(.serialized) struct SocketListenerTests {
    func listener() async throws -> (DeckWebSocketListener, Int, AgentHub) {
        let paths = AgentPaths(directory: tempDir())
        let cfg = try AgentConfigStore.loadOrCreate(paths, defaultName: "Test Mac")
        let hub = AgentHub(config: cfg, devices: try DeviceRegistry(file: paths.devices), buttons: .empty, executor: FakeExecutor())
        let l = try DeckWebSocketListener(hub: hub, route: .tailscale, bindHost: "127.0.0.1", port: 0, filter: .tailnet(allowLoopback: true))
        return (l, try await l.start(), hub)
    }

    @Test func plainHTTPIsRefusedAndClosed() async throws {
        let (l, port, hub) = try await listener()
        defer { l.stop() }
        let c = try RawClient(port: port)
        c.send(Data("GET /ws HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
        let resp = String(decoding: c.read(), as: UTF8.self)  // returns when the server closes
        #expect(resp.hasPrefix("HTTP/1.1 400 "))
        #expect(!resp.contains("hello"))
        #expect(await hub.connectionIds().isEmpty)
    }

    @Test func peerOutsideFilterIsDropped() async throws {
        let paths = AgentPaths(directory: tempDir())
        let cfg = try AgentConfigStore.loadOrCreate(paths, defaultName: "Test Mac")
        let hub = AgentHub(config: cfg, devices: try DeviceRegistry(file: paths.devices), buttons: .empty, executor: FakeExecutor())
        let l = try DeckWebSocketListener(hub: hub, route: .tailscale, bindHost: "127.0.0.1", port: 0, filter: .tailnet(allowLoopback: false))
        let port = try await l.start()
        defer { l.stop() }
        let c = try RawClient(port: port)
        c.send(upgradeRequest)
        #expect(c.read().isEmpty)  // closed without a response
    }

    @Test func pingFragmentsAndClose() async throws {
        let (l, port, hub) = try await listener()
        defer { l.stop() }
        let c = try RawClient(port: port)
        // Upgrade and a fragmented ping message in one write.
        let ping = try DeckCodec.encode(DeckEnvelope(.ping))
        c.send(upgradeRequest + clientFrame(.ping, Data("ka".utf8))
               + clientFrame(.text, ping.prefix(5), fin: false) + clientFrame(.continuation, ping.dropFirst(5)))
        let got = c.read { RawClient.frames($0).count >= 3 }
        #expect(String(decoding: got, as: UTF8.self).hasPrefix("HTTP/1.1 101 "))
        let frames = RawClient.frames(got)
        #expect(frames.map(\.0).contains(0xA))  // WebSocket pong
        let texts = frames.filter { $0.0 == 0x1 }.compactMap { try? DeckCodec.decode($0.1).message.type }
        #expect(texts == ["hello", "pong"])
        #expect(await hub.connectionIds().count == 1)

        c.send(clientFrame(.close, Data([0x03, 0xE8])))
        let rest = c.read()  // close frame, then EOF
        #expect(rest.first == 0x88)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(await hub.connectionIds().isEmpty)
    }

    @Test func unmaskedFrameClosesWith1002() async throws {
        let (l, port, _) = try await listener()
        defer { l.stop() }
        let c = try RawClient(port: port)
        c.send(upgradeRequest)
        _ = c.read { RawClient.frames($0).count >= 1 }  // hello
        c.send(clientFrame(.text, Data("{}".utf8), mask: nil))
        let rest = c.read()
        #expect(Array(rest.prefix(4)) == [0x88, 0x02, 0x03, 0xEA])
    }

    @Test func stopFreesThePortAndClosesConnections() async throws {
        let (l, port, hub) = try await listener()
        let c = try RawClient(port: port)
        c.send(upgradeRequest)
        _ = c.read { RawClient.frames($0).count >= 1 }
        l.stop()
        #expect(c.read().isEmpty)  // EOF
        let again = try DeckWebSocketListener(hub: hub, route: .tailscale, bindHost: "127.0.0.1", port: port, filter: .loopbackOnly)
        #expect(try await again.start() == port)
        again.stop()
    }
}
#endif
