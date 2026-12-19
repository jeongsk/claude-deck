import DeckProtocol
import Foundation

/// One open WebSocket. Abstracted so tests can swap in fakes.
public protocol TransportConnection: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close()
}

public protocol Transport: Sendable {
    func connect(url: URL, headers: [String: String]) async throws -> TransportConnection
}

public struct TransportClosed: Error {}

public struct TimeoutError: Error, Equatable {}

/// Receives one message, closing the connection if nothing arrives in time.
/// (Closing is what unblocks a pending receive; task cancellation may not.)
func receive(_ conn: TransportConnection, within seconds: TimeInterval) async throws -> DeckEnvelope {
    let fired = Flag()
    let timer = Task {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        fired.set()
        conn.close()
    }
    defer { timer.cancel() }
    do {
        return try DeckCodec.decode(try await conn.receive())
    } catch {
        if fired.value { throw TimeoutError() }
        throw error
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    func set() { lock.lock(); v = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
}

// MARK: - URLSession

public final class URLSessionTransport: Transport, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    public func connect(url: URL, headers: [String: String]) async throws -> TransportConnection {
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = DeckCodec.maxFrameBytes
        task.resume()
        return URLSessionConnection(task: task)
    }
}

final class URLSessionConnection: TransportConnection, @unchecked Sendable {
    let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) { self.task = task }

    func send(_ text: String) async throws { try await task.send(.string(text)) }

    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let s): return s
        case .data(let d): return String(decoding: d, as: UTF8.self)
        @unknown default: throw TransportClosed()
        }
    }

    func close() { task.cancel(with: .normalClosure, reason: nil) }
}

// MARK: - Framed channel

/// Typed send/receive over a transport connection.
struct Channel: Sendable {
    let conn: TransportConnection

    func send(_ m: DeckMessage, id: String? = nil) async throws {
        try await conn.send(try DeckCodec.encodeString(DeckEnvelope(m, id: id)))
    }

    func next() async throws -> DeckEnvelope {
        try DeckCodec.decode(try await conn.receive())
    }
}
