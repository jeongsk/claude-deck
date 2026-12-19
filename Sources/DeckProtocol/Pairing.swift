import Foundation

/// A host and port, e.g. `100.64.1.2:8787` or `[fd7a::1]:8787`.
public struct HostPort: Sendable, Equatable, Codable, CustomStringConvertible {
    public var host: String
    public var port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    /// Parses `host:port`. IPv6 hosts must be bracketed.
    public init?(_ text: String) {
        let s = text.trimmingCharacters(in: .whitespaces)
        let host: Substring
        let portText: Substring
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            host = s[s.index(after: s.startIndex)..<close]
            let rest = s[s.index(after: close)...]
            guard rest.hasPrefix(":") else { return nil }
            portText = rest.dropFirst()
        } else {
            guard let colon = s.lastIndex(of: ":") else { return nil }
            host = s[..<colon]
            portText = s[s.index(after: colon)...]
            if host.contains(":") { return nil }
        }
        guard !host.isEmpty, let port = Int(portText), (1...65535).contains(port) else { return nil }
        self.host = String(host)
        self.port = port
    }

    public var description: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}

/// What the agent's QR code carries:
/// `claudedeck://pair?v=1&agent=…&name=…&ts=host:port&cf=host&code=…`
public struct PairingLink: Sendable, Equatable {
    public static let scheme = "claudedeck"

    public var agentId: String
    public var agentName: String
    /// Tailscale endpoint (plain `ws://`).
    public var tailscale: HostPort?
    /// Cloudflare Tunnel hostname (`wss://<host>/ws`).
    public var tunnelHost: String?
    /// One-time pairing code.
    public var code: String

    public init(agentId: String, agentName: String, tailscale: HostPort?, tunnelHost: String?, code: String) {
        self.agentId = agentId
        self.agentName = agentName
        self.tailscale = tailscale
        self.tunnelHost = tunnelHost
        self.code = code
    }

    public enum ParseError: Error, Equatable {
        case notAPairingLink
        case unsupportedVersion
        case missing(String)
        case invalid(String)
    }

    public var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme
        c.host = "pair"
        var items = [
            URLQueryItem(name: "v", value: String(deckProtocolVersion)),
            URLQueryItem(name: "agent", value: agentId),
            URLQueryItem(name: "name", value: agentName),
        ]
        if let tailscale { items.append(URLQueryItem(name: "ts", value: tailscale.description)) }
        if let tunnelHost { items.append(URLQueryItem(name: "cf", value: tunnelHost)) }
        items.append(URLQueryItem(name: "code", value: code))
        c.queryItems = items
        return c.url!
    }

    public init(parsing text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: trimmed),
              c.scheme?.lowercased() == Self.scheme,
              c.host?.lowercased() == "pair"
        else { throw ParseError.notAPairingLink }
        var q: [String: String] = [:]
        for item in c.queryItems ?? [] {
            if let v = item.value { q[item.name] = v }
        }
        guard q["v"] == String(deckProtocolVersion) else { throw ParseError.unsupportedVersion }
        guard let agent = q["agent"], !agent.isEmpty else { throw ParseError.missing("agent") }
        guard let code = q["code"], !code.isEmpty else { throw ParseError.missing("code") }
        var ts: HostPort?
        if let raw = q["ts"], !raw.isEmpty {
            guard let hp = HostPort(raw) else { throw ParseError.invalid("ts") }
            ts = hp
        }
        var cf: String?
        if let raw = q["cf"], !raw.isEmpty {
            guard Self.isValidHostname(raw) else { throw ParseError.invalid("cf") }
            cf = raw.lowercased()
        }
        guard ts != nil || cf != nil else { throw ParseError.missing("ts or cf") }
        self.init(agentId: agent, agentName: q["name"] ?? agent, tailscale: ts, tunnelHost: cf, code: code)
    }

    static func isValidHostname(_ s: String) -> Bool {
        guard s.count <= 253, s.contains(".") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.")
        guard s.unicodeScalars.allSatisfy(allowed.contains) else { return false }
        return s.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
        }
    }
}

public enum Endpoints {
    public static let path = "/ws"

    public static func tailscaleURL(_ hp: HostPort) -> URL {
        URL(string: "ws://\(hp.description)\(path)")!
    }

    public static func tunnelURL(_ host: String) -> URL {
        URL(string: "wss://\(host)\(path)")!
    }
}
