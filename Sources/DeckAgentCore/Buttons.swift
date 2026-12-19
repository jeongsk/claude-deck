#if os(macOS)
import DeckProtocol
import Foundation

public enum ButtonAction: Codable, Sendable, Equatable {
    case openApp(bundleId: String?, path: String?)
    case openURL(String)
    case shortcut(key: String, modifiers: [String])
    case command(executable: String, arguments: [String], timeoutSeconds: Int?)

    private enum CodingKeys: String, CodingKey {
        case type, bundleId, path, url, key, modifiers, executable, arguments, timeoutSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "openApp":
            let b = try c.decodeIfPresent(String.self, forKey: .bundleId)
            let p = try c.decodeIfPresent(String.self, forKey: .path)
            guard b != nil || p != nil else {
                throw DecodingError.dataCorruptedError(forKey: .bundleId, in: c, debugDescription: "openApp needs bundleId or path")
            }
            self = .openApp(bundleId: b, path: p)
        case "openURL":
            self = .openURL(try c.decode(String.self, forKey: .url))
        case "shortcut":
            self = .shortcut(
                key: try c.decode(String.self, forKey: .key),
                modifiers: try c.decodeIfPresent([String].self, forKey: .modifiers) ?? []
            )
        case "command":
            let exe = try c.decode(String.self, forKey: .executable)
            guard exe.hasPrefix("/") else {
                throw DecodingError.dataCorruptedError(forKey: .executable, in: c, debugDescription: "executable must be an absolute path")
            }
            self = .command(
                executable: exe,
                arguments: try c.decodeIfPresent([String].self, forKey: .arguments) ?? [],
                timeoutSeconds: try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds)
            )
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown action type \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .openApp(let b, let p):
            try c.encode("openApp", forKey: .type)
            try c.encodeIfPresent(b, forKey: .bundleId)
            try c.encodeIfPresent(p, forKey: .path)
        case .openURL(let u):
            try c.encode("openURL", forKey: .type)
            try c.encode(u, forKey: .url)
        case .shortcut(let k, let m):
            try c.encode("shortcut", forKey: .type)
            try c.encode(k, forKey: .key)
            try c.encode(m, forKey: .modifiers)
        case .command(let e, let a, let t):
            try c.encode("command", forKey: .type)
            try c.encode(e, forKey: .executable)
            try c.encode(a, forKey: .arguments)
            try c.encodeIfPresent(t, forKey: .timeoutSeconds)
        }
    }
}

public struct ButtonDefinition: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var symbol: String?
    public var color: String?
    public var action: ButtonAction

    public init(id: String, title: String, symbol: String? = nil, color: String? = nil, action: ButtonAction) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.color = color
        self.action = action
    }

    public var info: ButtonInfo { ButtonInfo(id: id, title: title, symbol: symbol, color: color) }
}

public struct ButtonConfig: Codable, Sendable, Equatable {
    public var columns: Int
    public var buttons: [ButtonDefinition]

    public init(columns: Int, buttons: [ButtonDefinition]) {
        self.columns = columns
        self.buttons = buttons
    }

    public enum ValidationError: Error, Equatable {
        case duplicateId(String)
        case badColumns(Int)
        case emptyId
    }

    public func validated() throws -> ButtonConfig {
        guard (1...8).contains(columns) else { throw ValidationError.badColumns(columns) }
        var seen = Set<String>()
        for b in buttons {
            guard !b.id.isEmpty else { throw ValidationError.emptyId }
            guard seen.insert(b.id).inserted else { throw ValidationError.duplicateId(b.id) }
        }
        return self
    }

    public var list: ButtonsListBody { ButtonsListBody(columns: columns, buttons: buttons.map(\.info)) }

    public func definition(_ id: String) -> ButtonDefinition? { buttons.first { $0.id == id } }

    public static let empty = ButtonConfig(columns: 3, buttons: [])

    public static let example = ButtonConfig(columns: 3, buttons: [
        ButtonDefinition(id: "terminal", title: "터미널", symbol: "terminal", color: "#2D2D2D",
                         action: .openApp(bundleId: "com.apple.Terminal", path: nil)),
        ButtonDefinition(id: "pr-list", title: "PR 목록", symbol: "arrow.triangle.pull", color: "#24292F",
                         action: .openURL("https://github.com/pulls")),
        ButtonDefinition(id: "spotlight", title: "Spotlight", symbol: "magnifyingglass", color: "#3A6EA5",
                         action: .shortcut(key: "space", modifiers: ["cmd"])),
        ButtonDefinition(id: "say-done", title: "알림음", symbol: "speaker.wave.2", color: "#6B4FA0",
                         action: .command(executable: "/usr/bin/say", arguments: ["done"], timeoutSeconds: 10)),
    ])
}

public enum ButtonConfigStore {
    /// Loads buttons.json; writes the example on first run.
    public static func loadOrCreate(_ url: URL) throws -> ButtonConfig {
        if let data = try SecureFile.read(url) {
            return try SecureFile.decoder.decode(ButtonConfig.self, from: data).validated()
        }
        try SecureFile.write(try SecureFile.encoder.encode(ButtonConfig.example), to: url)
        return ButtonConfig.example
    }
}

// MARK: - Running

public struct ButtonOutcome: Sendable, Equatable {
    public var ok: Bool
    public var message: String?

    public init(ok: Bool, message: String? = nil) {
        self.ok = ok
        self.message = message
    }
}

/// Performs actions. The real one touches the system; tests inject a fake.
public protocol ButtonExecutor: Sendable {
    func perform(_ action: ButtonAction) async -> ButtonOutcome
}

/// Runs only configured buttons, one at a time per button.
public actor ButtonRunner {
    private var config: ButtonConfig
    private let executor: ButtonExecutor
    private var running: Set<String> = []
    private var lastPress: [String: Date] = [:]
    public var debounce: TimeInterval = 1

    public init(config: ButtonConfig, executor: ButtonExecutor) {
        self.config = config
        self.executor = executor
    }

    public func update(_ config: ButtonConfig) { self.config = config }

    public var list: ButtonsListBody { config.list }

    public func press(_ id: String, now: Date = Date()) async -> ButtonOutcome {
        guard let def = config.definition(id) else {
            return ButtonOutcome(ok: false, message: "등록되지 않은 버튼")
        }
        guard !running.contains(id) else { return ButtonOutcome(ok: false, message: "이미 실행 중") }
        if let last = lastPress[id], now.timeIntervalSince(last) < debounce {
            return ButtonOutcome(ok: false, message: "너무 빠름")
        }
        lastPress[id] = now
        running.insert(id)
        defer { running.remove(id) }
        return await executor.perform(def.action)
    }
}
#endif
