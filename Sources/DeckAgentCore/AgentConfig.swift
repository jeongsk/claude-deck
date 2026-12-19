#if os(macOS)
import DeckProtocol
import Foundation

public struct TunnelConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    /// Loopback port cloudflared forwards to.
    public var port: Int
    /// Public hostname, e.g. `deck-studio.example.com`. Goes into the QR.
    /// Cloudflare Access JWTs are checked by cloudflared (`originRequest.access`),
    /// not here: see docs/DESIGN.md §5.5.
    public var hostname: String?

    public init(enabled: Bool = false, port: Int = 8788, hostname: String? = nil) {
        self.enabled = enabled
        self.port = port
        self.hostname = hostname
    }
}

public struct AgentConfig: Codable, Sendable, Equatable {
    public var agentId: String
    public var agentName: String
    public var wsPort: Int
    public var webhookPort: Int
    public var webhookToken: String
    public var acceptSources: [String]
    /// Overrides the detected Tailscale address in the QR (e.g. a MagicDNS name).
    public var advertiseHost: String?
    public var tunnel: TunnelConfig

    public init(
        agentId: String = UUID().uuidString.lowercased(),
        agentName: String,
        wsPort: Int = 8787,
        webhookPort: Int = 8786,
        webhookToken: String = DeckAuth.randomToken(bytes: 32),
        acceptSources: [String] = ["claude"],
        advertiseHost: String? = nil,
        tunnel: TunnelConfig = TunnelConfig()
    ) {
        self.agentId = agentId
        self.agentName = agentName
        self.wsPort = wsPort
        self.webhookPort = webhookPort
        self.webhookToken = webhookToken
        self.acceptSources = acceptSources
        self.advertiseHost = advertiseHost
        self.tunnel = tunnel
    }

    public var webhookPath: String { "/hook/\(webhookToken)" }

    public func webhookURL(port: Int? = nil) -> String {
        "http://127.0.0.1:\(port ?? webhookPort)\(webhookPath)"
    }
}

/// `~/Library/Application Support/ClaudeDeck/` or a test directory.
public struct AgentPaths: Sendable {
    public var directory: URL

    public init(directory: URL) { self.directory = directory }

    public static var standard: AgentPaths {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return AgentPaths(directory: base.appendingPathComponent("ClaudeDeck", isDirectory: true))
    }

    public var config: URL { directory.appendingPathComponent("config.json") }
    public var devices: URL { directory.appendingPathComponent("devices.json") }
    public var buttons: URL { directory.appendingPathComponent("buttons.json") }
}

public enum AgentConfigStore {
    /// Loads the config, creating one with fresh secrets on first run.
    public static func loadOrCreate(_ paths: AgentPaths, defaultName: String) throws -> AgentConfig {
        if let data = try SecureFile.read(paths.config) {
            return try SecureFile.decoder.decode(AgentConfig.self, from: data)
        }
        let config = AgentConfig(agentName: defaultName)
        try save(config, paths)
        return config
    }

    public static func save(_ config: AgentConfig, _ paths: AgentPaths) throws {
        try SecureFile.write(try SecureFile.encoder.encode(config), to: paths.config)
    }
}
#endif
