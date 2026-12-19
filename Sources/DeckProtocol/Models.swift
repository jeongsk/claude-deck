import Foundation

/// Protocol version carried in every envelope (`v`).
public let deckProtocolVersion = 1

/// Which network path a phone used to reach an agent.
public enum Route: String, Codable, Sendable, CaseIterable {
    case tailscale
    case cloudflare
}

public enum SessionStatus: String, Codable, Sendable {
    case idle
    case working
    case waitingPermission
    case waitingQuestion
    case compacting
    case ended

    /// Whether a person is (probably) being waited on.
    public var needsAttention: Bool {
        self == .waitingPermission || self == .waitingQuestion
    }
}

public struct PendingInfo: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case permission
        case question
    }

    public var kind: Kind
    public var tool: String?
    public var summary: String?
    public var since: Date
    /// Set once the wait has lasted long enough that the approval probably
    /// happened in the terminal without a follow-up event.
    public var stale: Bool

    public init(kind: Kind, tool: String?, summary: String?, since: Date, stale: Bool = false) {
        self.kind = kind
        self.tool = tool
        self.summary = summary
        self.since = since
        self.stale = stale
    }
}

public struct SessionInfo: Codable, Sendable, Equatable, Identifiable {
    public var hostId: String
    public var hostName: String
    public var sessionId: String
    public var source: String
    public var cwd: String?
    public var project: String?
    public var title: String?
    public var status: SessionStatus
    public var lastPrompt: String?
    public var lastAssistant: String?
    public var notice: String?
    public var pending: PendingInfo?
    public var startedAt: Date
    public var updatedAt: Date

    public var id: String { SessionInfo.key(hostId: hostId, sessionId: sessionId) }

    public static func key(hostId: String, sessionId: String) -> String {
        "\(hostId)/\(sessionId)"
    }

    public init(
        hostId: String,
        hostName: String,
        sessionId: String,
        source: String,
        cwd: String? = nil,
        project: String? = nil,
        title: String? = nil,
        status: SessionStatus,
        lastPrompt: String? = nil,
        lastAssistant: String? = nil,
        notice: String? = nil,
        pending: PendingInfo? = nil,
        startedAt: Date,
        updatedAt: Date
    ) {
        self.hostId = hostId
        self.hostName = hostName
        self.sessionId = sessionId
        self.source = source
        self.cwd = cwd
        self.project = project
        self.title = title
        self.status = status
        self.lastPrompt = lastPrompt
        self.lastAssistant = lastAssistant
        self.notice = notice
        self.pending = pending
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }
}

public struct HostInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// What a phone may know about a button: never the action itself.
public struct ButtonInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var symbol: String?
    public var color: String?

    public init(id: String, title: String, symbol: String? = nil, color: String? = nil) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.color = color
    }
}
