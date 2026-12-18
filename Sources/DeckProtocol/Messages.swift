import Foundation

// MARK: - Bodies

public struct HelloBody: Codable, Sendable, Equatable {
    public var agentId: String
    public var agentName: String
    public var nonce: String
    public var serverTime: Date

    public init(agentId: String, agentName: String, nonce: String, serverTime: Date) {
        self.agentId = agentId
        self.agentName = agentName
        self.nonce = nonce
        self.serverTime = serverTime
    }
}

public struct PairRequestBody: Codable, Sendable, Equatable {
    public var code: String
    public var deviceId: String
    public var deviceName: String
    /// P-256 public key, raw representation, base64.
    public var publicKey: String

    public init(code: String, deviceId: String, deviceName: String, publicKey: String) {
        self.code = code
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.publicKey = publicKey
    }
}

public struct PairOKBody: Codable, Sendable, Equatable {
    public var deviceId: String
    public var agentId: String
    public var agentName: String

    public init(deviceId: String, agentId: String, agentName: String) {
        self.deviceId = deviceId
        self.agentId = agentId
        self.agentName = agentName
    }
}

public struct AuthBody: Codable, Sendable, Equatable {
    public var deviceId: String
    /// ECDSA P-256 SHA-256 signature, DER, base64.
    public var signature: String

    public init(deviceId: String, signature: String) {
        self.deviceId = deviceId
        self.signature = signature
    }
}

public struct AuthOKBody: Codable, Sendable, Equatable {
    public var deviceId: String
    public init(deviceId: String) { self.deviceId = deviceId }
}

public struct SnapshotBody: Codable, Sendable, Equatable {
    public var sessions: [SessionInfo]
    public var hosts: [HostInfo]

    public init(sessions: [SessionInfo], hosts: [HostInfo]) {
        self.sessions = sessions
        self.hosts = hosts
    }
}

public struct SessionUpdateBody: Codable, Sendable, Equatable {
    public var session: SessionInfo
    public init(session: SessionInfo) { self.session = session }
}

public struct SessionRemoveBody: Codable, Sendable, Equatable {
    public var hostId: String
    public var sessionId: String

    public init(hostId: String, sessionId: String) {
        self.hostId = hostId
        self.sessionId = sessionId
    }
}

public struct ButtonsListBody: Codable, Sendable, Equatable {
    public var columns: Int
    public var buttons: [ButtonInfo]

    public init(columns: Int, buttons: [ButtonInfo]) {
        self.columns = columns
        self.buttons = buttons
    }
}

public struct ButtonPressBody: Codable, Sendable, Equatable {
    public var buttonId: String
    public init(buttonId: String) { self.buttonId = buttonId }
}

public struct ButtonResultBody: Codable, Sendable, Equatable {
    public var buttonId: String
    public var ok: Bool
    public var message: String?

    public init(buttonId: String, ok: Bool, message: String?) {
        self.buttonId = buttonId
        self.ok = ok
        self.message = message
    }
}

public struct ErrorBody: Codable, Sendable, Equatable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public struct EmptyBody: Codable, Sendable, Equatable {
    public init() {}
}

// MARK: - Message

/// One WebSocket text frame: `{"v":1,"type":"…","id":"…","body":{…}}`.
public enum DeckMessage: Sendable, Equatable {
    case hello(HelloBody)
    case pairRequest(PairRequestBody)
    case pairOK(PairOKBody)
    case auth(AuthBody)
    case authOK(AuthOKBody)
    case sessionsSnapshot(SnapshotBody)
    case sessionUpdate(SessionUpdateBody)
    case sessionRemove(SessionRemoveBody)
    case buttonsList(ButtonsListBody)
    case buttonPress(ButtonPressBody)
    case buttonResult(ButtonResultBody)
    case ping
    case pong
    case error(ErrorBody)

    public var type: String {
        switch self {
        case .hello: "hello"
        case .pairRequest: "pair.request"
        case .pairOK: "pair.ok"
        case .auth: "auth"
        case .authOK: "auth.ok"
        case .sessionsSnapshot: "sessions.snapshot"
        case .sessionUpdate: "session.update"
        case .sessionRemove: "session.remove"
        case .buttonsList: "buttons.list"
        case .buttonPress: "button.press"
        case .buttonResult: "button.result"
        case .ping: "ping"
        case .pong: "pong"
        case .error: "error"
        }
    }
}

public struct DeckEnvelope: Sendable, Equatable {
    public var id: String?
    public var message: DeckMessage

    public init(_ message: DeckMessage, id: String? = nil) {
        self.message = message
        self.id = id
    }
}

public enum DeckCodecError: Error, Equatable {
    case unsupportedVersion(Int)
    case unknownType(String)
    case tooLarge(Int)
    case malformed(String)
}

public enum DeckCodec {
    /// Largest frame either side accepts.
    public static let maxFrameBytes = 256 * 1024

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }

    private struct Head: Decodable {
        var v: Int
        var type: String
        var id: String?
    }

    private struct Frame<Body: Encodable>: Encodable {
        var v: Int
        var type: String
        var id: String?
        var body: Body
    }

    private struct BodyOf<Body: Decodable>: Decodable {
        var body: Body
    }

    public static func encode(_ envelope: DeckEnvelope) throws -> Data {
        let enc = makeEncoder()
        let m = envelope.message
        func frame<B: Encodable>(_ body: B) throws -> Data {
            try enc.encode(Frame(v: deckProtocolVersion, type: m.type, id: envelope.id, body: body))
        }
        switch m {
        case .hello(let b): return try frame(b)
        case .pairRequest(let b): return try frame(b)
        case .pairOK(let b): return try frame(b)
        case .auth(let b): return try frame(b)
        case .authOK(let b): return try frame(b)
        case .sessionsSnapshot(let b): return try frame(b)
        case .sessionUpdate(let b): return try frame(b)
        case .sessionRemove(let b): return try frame(b)
        case .buttonsList(let b): return try frame(b)
        case .buttonPress(let b): return try frame(b)
        case .buttonResult(let b): return try frame(b)
        case .ping, .pong: return try frame(EmptyBody())
        case .error(let b): return try frame(b)
        }
    }

    public static func encodeString(_ envelope: DeckEnvelope) throws -> String {
        String(decoding: try encode(envelope), as: UTF8.self)
    }

    public static func decode(_ data: Data) throws -> DeckEnvelope {
        guard data.count <= maxFrameBytes else { throw DeckCodecError.tooLarge(data.count) }
        let dec = makeDecoder()
        let head: Head
        do {
            head = try dec.decode(Head.self, from: data)
        } catch {
            throw DeckCodecError.malformed("missing v/type")
        }
        guard head.v == deckProtocolVersion else { throw DeckCodecError.unsupportedVersion(head.v) }
        func body<B: Decodable>(_: B.Type) throws -> B {
            do {
                return try dec.decode(BodyOf<B>.self, from: data).body
            } catch {
                throw DeckCodecError.malformed("bad body for \(head.type)")
            }
        }
        let message: DeckMessage
        switch head.type {
        case "hello": message = .hello(try body(HelloBody.self))
        case "pair.request": message = .pairRequest(try body(PairRequestBody.self))
        case "pair.ok": message = .pairOK(try body(PairOKBody.self))
        case "auth": message = .auth(try body(AuthBody.self))
        case "auth.ok": message = .authOK(try body(AuthOKBody.self))
        case "sessions.snapshot": message = .sessionsSnapshot(try body(SnapshotBody.self))
        case "session.update": message = .sessionUpdate(try body(SessionUpdateBody.self))
        case "session.remove": message = .sessionRemove(try body(SessionRemoveBody.self))
        case "buttons.list": message = .buttonsList(try body(ButtonsListBody.self))
        case "button.press": message = .buttonPress(try body(ButtonPressBody.self))
        case "button.result": message = .buttonResult(try body(ButtonResultBody.self))
        case "ping": message = .ping
        case "pong": message = .pong
        case "error": message = .error(try body(ErrorBody.self))
        default: throw DeckCodecError.unknownType(head.type)
        }
        return DeckEnvelope(message, id: head.id)
    }

    public static func decode(_ string: String) throws -> DeckEnvelope {
        try decode(Data(string.utf8))
    }
}
