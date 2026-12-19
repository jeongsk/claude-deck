#if os(macOS)
import DeckProtocol
import Darwin
import Foundation
import Network

/// Serves the deck protocol over WebSocket on one local address, using BSD sockets.
///
/// Network.framework is not used here: an `NWListener` bound to this Mac's tailnet
/// address receives the SYN (inbound through Tailscale's utun) but never completes the
/// TCP handshake, so connections stay in `preparing`. BSD sockets go through the
/// kernel TCP stack, which handles the same path (see DESIGN §5.1).
public final class DeckWebSocketListener: @unchecked Sendable {
    public let route: Route
    private let hub: AgentHub
    private let filter: PeerFilter
    private let fd: Int32
    private let queue = DispatchQueue(label: "claude-deck.ws")
    private var source: DispatchSourceRead?
    /// The listening descriptor was handed to `source` (which closes it on cancel) or closed.
    private var fdOwnedElsewhere = false
    private var connections: [ObjectIdentifier: SocketWebSocketConnection] = [:]
    /// Time allowed for the HTTP upgrade after accept.
    static let handshakeTimeout: TimeInterval = 3

    /// - Parameters:
    ///   - bindHost: local numeric address to bind (tailnet IP, or 127.0.0.1).
    ///   - port: 0 for any free port.
    public init(hub: AgentHub, route: Route, bindHost: String, port: Int, filter: PeerFilter) throws {
        self.hub = hub
        self.route = route
        self.filter = filter
        fd = try SocketAddress.listen(host: bindHost, port: port)
    }

    deinit {
        if let source { source.cancel() } else if !fdOwnedElsewhere { Darwin.close(fd) }
    }

    /// Starts accepting; returns the bound port.
    public func start() async throws -> Int {
        let port = try SocketAddress.boundPort(fd)
        queue.sync {
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.acceptPending() }
            src.setCancelHandler { [fd] in Darwin.close(fd) }
            source = src
            fdOwnedElsewhere = true
            src.resume()
        }
        return port
    }

    /// Stops accepting and closes open connections. The port is free when this returns,
    /// so a new listener can bind it right away. Do not call on the listener's queue.
    public func stop() {
        let closed = DispatchSemaphore(value: 0)
        queue.sync {
            for c in connections.values { c.shutdown() }
            connections.removeAll()
            guard let src = source else { closed.signal(); return }
            source = nil
            src.setCancelHandler { [fd] in
                Darwin.close(fd)
                _ = closed.signal()
            }
            src.cancel()
        }
        closed.wait()
    }

    private func acceptPending() {
        while true {
            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let c = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(fd, $0, &len) }
            }
            guard c >= 0 else { return }  // EAGAIN: drained
            guard let peer = SocketAddress.endpoint(storage), filter.allows(peer) else {
                Darwin.close(c)
                continue
            }
            let conn = SocketWebSocketConnection(fd: c, queue: queue, hub: hub, route: route)
            let key = ObjectIdentifier(conn)
            connections[key] = conn
            conn.onClose = { [weak self] in self?.connections[key] = nil }
            conn.start()
        }
    }
}

/// One accepted socket: HTTP upgrade, then WebSocket frames. All state lives on `queue`.
final class SocketWebSocketConnection: DeckPeer, @unchecked Sendable {
    private let fd: Int32
    private let queue: DispatchQueue
    private let hub: AgentHub
    private let route: Route
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeSuspended = true
    private var outbox = Data()
    private var inbox = Data()
    private var upgraded = false
    private var closing = false
    private var closed = false
    private var reader = WebSocketFrameReader(maxMessage: DeckCodec.maxFrameBytes)
    private var messages: AsyncStream<Data>.Continuation?
    var onClose: (() -> Void)?

    init(fd: Int32, queue: DispatchQueue, hub: AgentHub, route: Route) {
        self.fd = fd
        self.queue = queue
        self.hub = hub
        self.route = route
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Called on `queue`.
    func start() {
        let rs = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        rs.setEventHandler { [weak self] in self?.readAvailable() }
        let ws = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        ws.setEventHandler { [weak self] in self?.flush() }
        // Both sources must be cancelled before the descriptor is closed.
        let group = DispatchGroup()
        group.enter()
        group.enter()
        rs.setCancelHandler { group.leave() }
        ws.setCancelHandler { group.leave() }
        group.notify(queue: queue) { [fd] in Darwin.close(fd) }
        readSource = rs
        writeSource = ws
        rs.resume()
        queue.asyncAfter(deadline: .now() + DeckWebSocketListener.handshakeTimeout) { [weak self] in
            guard let self, !self.upgraded else { return }
            self.shutdown()
        }
    }

    // MARK: DeckPeer (any thread)

    func send(_ envelope: DeckEnvelope) {
        guard let data = try? DeckCodec.encode(envelope) else { return }
        queue.async { [self] in
            guard upgraded, !closing else { return }
            write(WebSocketFrame.encode(.text, data))
        }
    }

    func close() {
        queue.async { [self] in closeWith(1000) }
    }

    // MARK: Queue-confined

    private func readAvailable() {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if n < 0, errno == EAGAIN || errno == EINTR { return }
        guard n > 0 else { return shutdown() }  // EOF or error
        let bytes = Data(chunk[0..<n])
        if upgraded { return handleFrames(bytes) }

        inbox.append(bytes)
        switch WebSocketHandshake.parse(inbox, path: Endpoints.path) {
        case .incomplete:
            return
        case .reject(let response):
            closing = true
            write(response)
        case .upgrade(let response, let consumed):
            let rest = inbox.dropFirst(consumed)
            inbox = Data()
            upgraded = true
            write(response)
            startSession()
            if !rest.isEmpty { handleFrames(Data(rest)) }
        }
    }

    private func startSession() {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        messages = continuation
        let hub = hub, route = route
        Task {
            let id = await hub.connect(self, route: route)
            for await message in stream { await hub.receive(message, from: id) }
            await hub.disconnect(id)
        }
    }

    private func handleFrames(_ bytes: Data) {
        for event in reader.feed(bytes) {
            switch event {
            case .message(let data): messages?.yield(data)
            case .ping(let data): if !closing { write(WebSocketFrame.encode(.pong, data)) }
            case .pong: break
            case .closed: closeWith(1000)
            case .fail(let code): closeWith(code)
            }
        }
    }

    private func closeWith(_ code: UInt16) {
        guard upgraded, !closing, !closed else { return shutdown() }
        closing = true
        write(WebSocketFrame.close(code))
    }

    private func write(_ data: Data) {
        guard !closed else { return }
        outbox.append(data)
        flush()
    }

    private func flush() {
        while !outbox.isEmpty {
            let n = outbox.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EAGAIN || errno == EINTR { break }
                return shutdown()
            }
            outbox.removeFirst(n)
        }
        if outbox.isEmpty {
            if !writeSuspended { writeSource?.suspend(); writeSuspended = true }
            if closing { shutdown() }
        } else if writeSuspended {
            writeSource?.resume()
            writeSuspended = false
        }
    }

    /// Closes the socket now. Safe to call more than once. Called on `queue`.
    func shutdown() {
        guard !closed else { return }
        closed = true
        outbox = Data()
        messages?.finish()
        messages = nil
        readSource?.cancel()
        if writeSuspended { writeSource?.resume() }  // a suspended source cannot finish cancelling
        writeSource?.cancel()
        Darwin.shutdown(fd, SHUT_RDWR)
        onClose?()
        onClose = nil
    }
}

enum SocketAddress {
    struct Failure: Error, CustomStringConvertible {
        let call: String
        let code: Int32
        var description: String { "\(call): \(String(cString: strerror(code)))" }
    }

    /// Creates a non-blocking listening socket on a numeric IPv4/IPv6 address.
    static func listen(host: String, port: Int) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV | AI_PASSIVE
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, String(port), &hints, &info)
        guard rc == 0, let ai = info else { throw Failure(call: "getaddrinfo \(host)", code: EINVAL) }
        defer { freeaddrinfo(info) }
        let fd = socket(ai.pointee.ai_family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw Failure(call: "socket", code: errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if ai.pointee.ai_family == AF_INET6 {
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        guard bind(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else {
            let e = errno
            Darwin.close(fd)
            throw Failure(call: "bind \(host):\(port)", code: e)
        }
        guard Darwin.listen(fd, 16) == 0 else {
            let e = errno
            Darwin.close(fd)
            throw Failure(call: "listen", code: e)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        return fd
    }

    static func boundPort(_ fd: Int32) throws -> Int {
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let rc = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard rc == 0 else { throw Failure(call: "getsockname", code: errno) }
        return Int(port(storage) ?? 0)
    }

    static func port(_ s: sockaddr_storage) -> UInt16? {
        var s = s
        switch Int32(s.ss_family) {
        case AF_INET: return withUnsafePointer(to: &s) { $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) } }
        case AF_INET6: return withUnsafePointer(to: &s) { $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) } }
        default: return nil
        }
    }

    /// The peer address as an endpoint, for `PeerFilter`.
    static func endpoint(_ s: sockaddr_storage) -> NWEndpoint? {
        var s = s
        guard let p = port(s), let nwPort = NWEndpoint.Port(rawValue: p) else { return nil }
        switch Int32(s.ss_family) {
        case AF_INET:
            let raw = withUnsafePointer(to: &s) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Data($0) } }
            }
            return IPv4Address(raw).map { .hostPort(host: .ipv4($0), port: nwPort) }
        case AF_INET6:
            let raw = withUnsafePointer(to: &s) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Data($0) } }
            }
            return IPv6Address(raw).map { .hostPort(host: .ipv6($0), port: nwPort) }
        default:
            return nil
        }
    }
}
#endif
