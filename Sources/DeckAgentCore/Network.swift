#if os(macOS)
import DeckProtocol
import Foundation
import Network

/// Which remote addresses a listener accepts.
public enum PeerFilter: Sendable {
    /// 100.64.0.0/10, fd7a:115c:a1e0::/48 (and loopback when allowed).
    case tailnet(allowLoopback: Bool)
    case loopbackOnly

    public func allows(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a):
            let b = [UInt8](a.rawValue)
            let loop = b.first == 127
            switch self {
            case .loopbackOnly: return loop
            case .tailnet(let allowLoopback): return Self.isTailnetV4(b) || (allowLoopback && loop)
            }
        case .ipv6(let a):
            let b = [UInt8](a.rawValue)
            let loop = a == IPv6Address.loopback
            // IPv4-mapped (::ffff:a.b.c.d)
            if b.count == 16, b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff {
                let v4 = Array(b[12..<16])
                switch self {
                case .loopbackOnly: return v4[0] == 127
                case .tailnet(let allowLoopback): return Self.isTailnetV4(v4) || (allowLoopback && v4[0] == 127)
                }
            }
            switch self {
            case .loopbackOnly: return loop
            case .tailnet(let allowLoopback):
                let ts = b.count == 16 && b[0] == 0xfd && b[1] == 0x7a && b[2] == 0x11 && b[3] == 0x5c && b[4] == 0xa1 && b[5] == 0xe0
                return ts || (allowLoopback && loop)
            }
        default:
            return false
        }
    }

    static func isTailnetV4(_ b: [UInt8]) -> Bool {
        b.count == 4 && b[0] == 100 && (b[1] & 0xC0) == 64
    }
}

/// Finds this Mac's Tailscale IPv4 address (100.64.0.0/10) from the interfaces.
public enum TailscaleAddress {
    public static func detect() -> String? {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let bytes = withUnsafeBytes(of: &addr) { Array($0) }
            if PeerFilter.isTailnetV4(bytes) {
                return bytes.map(String.init).joined(separator: ".")
            }
        }
        return nil
    }
}

// MARK: - WebSocket

final class WebSocketPeer: DeckPeer, @unchecked Sendable {
    let connection: NWConnection

    init(_ connection: NWConnection) { self.connection = connection }

    func send(_ envelope: DeckEnvelope) {
        guard let data = try? DeckCodec.encode(envelope) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "deck", metadata: [meta])
        connection.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    func close() {
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        meta.closeCode = .protocolCode(.normalClosure)
        let ctx = NWConnection.ContentContext(identifier: "close", metadata: [meta])
        connection.send(content: nil, contentContext: ctx, isComplete: true, completion: .contentProcessed { [connection] _ in
            connection.cancel()
        })
    }
}

/// Serves the deck protocol over WebSocket on one local address.
public final class DeckWebSocketListener: @unchecked Sendable {
    public let route: Route
    private let listener: NWListener
    private let hub: AgentHub
    private let filter: PeerFilter
    private let queue = DispatchQueue(label: "claude-deck.ws")

    /// - Parameters:
    ///   - bindHost: local address to bind (tailnet IP, or 127.0.0.1).
    ///   - port: 0 for any free port.
    public init(hub: AgentHub, route: Route, bindHost: String, port: Int, filter: PeerFilter) throws {
        self.hub = hub
        self.route = route
        self.filter = filter
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = DeckCodec.maxFrameBytes
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(
            host: NWEndpoint.Host(bindHost),
            port: port == 0 ? .any : NWEndpoint.Port(rawValue: UInt16(port))!
        )
        listener = try NWListener(using: params)
    }

    /// Starts listening; returns the bound port.
    public func start() async throws -> Int {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
            let once = Once()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    once.run { cont.resume(returning: Int(listener.port?.rawValue ?? 0)) }
                case .failed(let e):
                    once.run { cont.resume(throwing: e) }
                case .cancelled:
                    once.run { cont.resume(throwing: CancellationError()) }
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            listener.start(queue: queue)
        }
    }

    public func stop() { listener.cancel() }

    private func accept(_ conn: NWConnection) {
        guard filter.allows(conn.endpoint) else {
            conn.cancel()
            return
        }
        let peer = WebSocketPeer(conn)
        let hub = hub
        let route = route
        let box = ConnIdBox()
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                Task {
                    let id = await hub.connect(peer, route: route)
                    box.set(id)
                    self.receive(conn, id: id)
                }
            case .failed, .waiting:
                conn.cancel()
            case .cancelled:
                if let id = box.get() { Task { await hub.disconnect(id) } }
            default: break
            }
        }
        conn.start(queue: queue)
        // A refused or stalled upgrade never becomes ready: drop it.
        queue.asyncAfter(deadline: .now() + 3) {
            if case .ready = conn.state { return }
            conn.cancel()
        }
    }

    private func receive(_ conn: NWConnection, id: UUID) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if error != nil {
                conn.cancel()
                return
            }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if meta?.opcode == .close {
                conn.cancel()
                return
            }
            let hub = self.hub
            Task {
                if let data, meta?.opcode == .text || meta?.opcode == .binary {
                    await hub.receive(data, from: id)
                }
                self.receive(conn, id: id)
            }
        }
    }
}

// MARK: - Webhook HTTP

/// Minimal HTTP/1.1 server for CodeIsland's webhook POSTs.
public final class WebhookHTTPListener: @unchecked Sendable {
    private let listener: NWListener
    private let hub: AgentHub
    private let queue = DispatchQueue(label: "claude-deck.http")
    static let maxHeader = 16 * 1024

    public init(hub: AgentHub, bindHost: String = "127.0.0.1", port: Int) throws {
        self.hub = hub
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(
            host: NWEndpoint.Host(bindHost),
            port: port == 0 ? .any : NWEndpoint.Port(rawValue: UInt16(port))!
        )
        listener = try NWListener(using: params)
    }

    public func start() async throws -> Int {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
            let once = Once()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: once.run { cont.resume(returning: Int(listener.port?.rawValue ?? 0)) }
                case .failed(let e): once.run { cont.resume(throwing: e) }
                case .cancelled: once.run { cont.resume(throwing: CancellationError()) }
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            listener.start(queue: queue)
        }
    }

    public func stop() { listener.cancel() }

    private func accept(_ conn: NWConnection) {
        guard PeerFilter.loopbackOnly.allows(conn.endpoint) else {
            conn.cancel()
            return
        }
        conn.start(queue: queue)
        read(conn, buffer: Data())
        queue.asyncAfter(deadline: .now() + 10) { conn.cancel() }
    }

    private func read(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let chunk { buf.append(chunk) }
            switch HTTPRequestParser.parse(buf, maxBody: AgentHub.maxWebhookBody, maxHeader: Self.maxHeader) {
            case .incomplete:
                if done || error != nil { conn.cancel() } else { self.read(conn, buffer: buf) }
            case .failure(let status):
                self.respond(conn, status: status)
            case .request(let method, let path, let body):
                let hub = self.hub
                Task {
                    let status = await hub.ingestWebhook(method: method, path: path, body: body)
                    self.respond(conn, status: status)
                }
            }
        }
    }

    private func respond(_ conn: NWConnection, status: Int) {
        let reason = HTTPRequestParser.reason(status)
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8), isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
    }
}

public enum HTTPRequestParser {
    public enum Result: Equatable {
        case incomplete
        case failure(Int)
        case request(method: String, path: String, body: Data)
    }

    public static func parse(_ buf: Data, maxBody: Int, maxHeader: Int) -> Result {
        let sep = Data("\r\n\r\n".utf8)
        guard let range = buf.range(of: sep) else {
            return buf.count > maxHeader ? .failure(431) : .incomplete
        }
        guard range.lowerBound <= maxHeader else { return .failure(431) }
        let head = String(decoding: buf[buf.startIndex..<range.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return .failure(400) }
        var length = 0
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "content-length" {
                guard let n = Int(value), n >= 0 else { return .failure(400) }
                length = n
            } else if name == "transfer-encoding" {
                return .failure(501)
            }
        }
        guard length <= maxBody else { return .failure(413) }
        let bodyStart = range.upperBound
        guard buf.count - (bodyStart - buf.startIndex) >= length else { return .incomplete }
        let body = buf[bodyStart..<(bodyStart + length)]
        return .request(method: String(parts[0]), path: String(parts[1]), body: Data(body))
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 204: "No Content"
        case 400: "Bad Request"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Payload Too Large"
        case 431: "Request Header Fields Too Large"
        case 501: "Not Implemented"
        default: "Error"
        }
    }
}

// MARK: - Small helpers

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}

final class ConnIdBox: @unchecked Sendable {
    private let lock = NSLock()
    private var id: UUID?
    func set(_ v: UUID) { lock.lock(); id = v; lock.unlock() }
    func get() -> UUID? { lock.lock(); defer { lock.unlock() }; return id }
}

#endif
