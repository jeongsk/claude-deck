#if os(macOS)
import CryptoKit
import Foundation

/// Server side of the RFC 6455 opening handshake. Pure, so it is unit-tested.
public enum WebSocketHandshake {
    public enum Result: Equatable {
        case incomplete
        /// Send `response` and switch to frames; `consumed` bytes of the buffer were the request.
        case upgrade(response: Data, consumed: Int)
        /// Send `response` and close.
        case reject(response: Data)
    }

    static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    public static func acceptKey(for key: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((key + guid).utf8))).base64EncodedString()
    }

    /// - Parameter path: the only request path served (others get 404).
    public static func parse(_ buf: Data, path: String, maxHeader: Int = 16 * 1024) -> Result {
        let sep = Data("\r\n\r\n".utf8)
        guard let range = buf.range(of: sep) else {
            return buf.count > maxHeader ? .reject(response: status(431)) : .incomplete
        }
        guard range.lowerBound - buf.startIndex <= maxHeader else { return .reject(response: status(431)) }
        let head = String(decoding: buf[buf.startIndex..<range.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.1") else { return .reject(response: status(400)) }
        guard parts[0] == "GET" else { return .reject(response: status(405)) }
        let target = parts[1].split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
        guard target == path else { return .reject(response: status(404)) }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        func tokens(_ name: String) -> [String] {
            (headers[name] ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        guard tokens("upgrade").contains("websocket"), tokens("connection").contains("upgrade") else {
            return .reject(response: status(400))
        }
        guard headers["sec-websocket-version"] == "13" else {
            return .reject(response: status(426, extra: "Sec-WebSocket-Version: 13\r\n"))
        }
        guard let key = headers["sec-websocket-key"], Data(base64Encoded: key)?.count == 16 else {
            return .reject(response: status(400))
        }
        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(acceptKey(for: key))\r\n\r\n"
        return .upgrade(response: Data(response.utf8), consumed: range.upperBound - buf.startIndex)
    }

    static func status(_ code: Int, extra: String = "") -> Data {
        let reason: String = switch code {
        case 400: "Bad Request"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 426: "Upgrade Required"
        case 431: "Request Header Fields Too Large"
        default: "Error"
        }
        return Data("HTTP/1.1 \(code) \(reason)\r\n\(extra)Content-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
}

/// RFC 6455 frames, server side: reads masked client frames, writes unmasked frames.
public enum WebSocketFrame {
    public enum Opcode: UInt8, Sendable {
        case continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xA
    }

    public static func encode(_ opcode: Opcode, _ payload: Data = Data()) -> Data {
        var out = Data([0x80 | opcode.rawValue])
        let n = payload.count
        if n < 126 {
            out.append(UInt8(n))
        } else if n <= 0xFFFF {
            out.append(126)
            out.append(contentsOf: [UInt8(n >> 8), UInt8(n & 0xFF)])
        } else {
            out.append(127)
            out.append(contentsOf: (0..<8).reversed().map { UInt8((UInt64(n) >> (8 * UInt64($0))) & 0xFF) })
        }
        out.append(payload)
        return out
    }

    public static func close(_ code: UInt16) -> Data {
        encode(.close, Data([UInt8(code >> 8), UInt8(code & 0xFF)]))
    }
}

/// Incremental reader for client frames. Feed bytes, act on the events.
public struct WebSocketFrameReader {
    public enum Event: Equatable {
        /// A complete text or binary message (fragments joined).
        case message(Data)
        case ping(Data)
        case pong
        /// Peer sent close: answer with a close frame and shut down.
        case closed
        /// Protocol violation: send `close(code)` and shut down.
        case fail(code: UInt16)
    }

    public let maxMessage: Int
    private var buffer = Data()
    private var fragments: Data?
    private var failed = false

    public init(maxMessage: Int) { self.maxMessage = maxMessage }

    public mutating func feed(_ bytes: Data) -> [Event] {
        guard !failed else { return [] }
        buffer.append(bytes)
        var events: [Event] = []
        while let event = next() {
            events.append(event)
            if case .fail = event { failed = true; buffer = Data(); break }
            if case .closed = event { failed = true; buffer = Data(); break }
        }
        return events
    }

    /// Parses frames from the buffer until one yields an event; nil when more bytes are needed.
    /// A loop, not recursion: a peer can send any number of non-final fragments in one read.
    private mutating func next() -> Event? {
        while true {
            let b = [UInt8](buffer.prefix(14))
            guard b.count >= 2 else { return nil }
            let fin = b[0] & 0x80 != 0
            guard b[0] & 0x70 == 0 else { return .fail(code: 1002) }  // no extensions negotiated
            guard let opcode = WebSocketFrame.Opcode(rawValue: b[0] & 0x0F) else { return .fail(code: 1002) }
            guard b[1] & 0x80 != 0 else { return .fail(code: 1002) }  // clients must mask
            var length = UInt64(b[1] & 0x7F)
            var offset = 2
            if length == 126 {
                guard b.count >= 4 else { return nil }
                length = UInt64(b[2]) << 8 | UInt64(b[3])
                offset = 4
            } else if length == 127 {
                guard b.count >= 10 else { return nil }
                length = b[2..<10].reduce(0) { $0 << 8 | UInt64($1) }
                offset = 10
            }
            let isControl = opcode.rawValue & 0x08 != 0
            if isControl, !fin || length > 125 { return .fail(code: 1002) }
            let pending = UInt64(fragments?.count ?? 0)
            if !isControl, length > UInt64(maxMessage) || pending + length > UInt64(maxMessage) { return .fail(code: 1009) }
            guard b.count >= offset + 4 else { return nil }
            let mask = Array(b[offset..<(offset + 4)])
            offset += 4
            let total = offset + Int(length)
            guard buffer.count >= total else { return nil }

            var payload = [UInt8](buffer[(buffer.startIndex + offset)..<(buffer.startIndex + total)])
            for i in payload.indices { payload[i] ^= mask[i & 3] }
            buffer.removeFirst(total)
            let data = Data(payload)

            switch opcode {
            case .ping: return .ping(data)
            case .pong: return .pong
            case .close: return .closed
            case .text, .binary:
                guard fragments == nil else { return .fail(code: 1002) }
                if fin { return .message(data) }
                fragments = data
            case .continuation:
                guard var f = fragments else { return .fail(code: 1002) }
                f.append(data)
                if fin {
                    fragments = nil
                    return .message(f)
                }
                fragments = f
            }
        }
    }
}
#endif
