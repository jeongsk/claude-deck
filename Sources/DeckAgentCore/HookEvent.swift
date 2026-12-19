#if os(macOS)
import Foundation

/// One CodeIsland webhook delivery, reduced to the fields claude-deck uses.
///
/// Envelope (CodeIsland `HookServer.forwardEventToWebhook`):
/// `{event, raw_event, session_id, source, cwd, tool_name, timestamp, raw}`.
/// Every field is optional on the wire; parsing never fails on a missing key.
public struct HookEvent: Sendable, Equatable {
    public var name: String
    public var sessionId: String
    public var source: String
    public var cwd: String?
    public var toolName: String?
    public var timestamp: Date?
    public var hostId: String?
    public var hostName: String?
    public var prompt: String?
    public var sessionTitle: String?
    public var lastUserMessage: String?
    public var lastAssistantMessage: String?
    public var notificationType: String?
    public var message: String?
    /// Short description of what the tool wants to do (command, path, …).
    public var toolSummary: String?
    /// First question text for AskUserQuestion.
    public var question: String?

    public init(
        name: String,
        sessionId: String,
        source: String = "claude",
        cwd: String? = nil,
        toolName: String? = nil,
        timestamp: Date? = nil,
        hostId: String? = nil,
        hostName: String? = nil,
        prompt: String? = nil,
        sessionTitle: String? = nil,
        lastUserMessage: String? = nil,
        lastAssistantMessage: String? = nil,
        notificationType: String? = nil,
        message: String? = nil,
        toolSummary: String? = nil,
        question: String? = nil
    ) {
        self.name = name
        self.sessionId = sessionId
        self.source = source
        self.cwd = cwd
        self.toolName = toolName
        self.timestamp = timestamp
        self.hostId = hostId
        self.hostName = hostName
        self.prompt = prompt
        self.sessionTitle = sessionTitle
        self.lastUserMessage = lastUserMessage
        self.lastAssistantMessage = lastAssistantMessage
        self.notificationType = notificationType
        self.message = message
        self.toolSummary = toolSummary
        self.question = question
    }
}

public enum HookEventParseError: Error, Equatable {
    case notJSONObject
    case missingEvent
    case missingSessionId
}

public enum HookEventParser {
    /// Longest text kept from any field.
    public static let maxText = 2000

    public static func parse(_ data: Data) throws -> HookEvent {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HookEventParseError.notJSONObject
        }
        let raw = obj["raw"] as? [String: Any] ?? [:]

        guard let name = str(obj["event"]) ?? str(raw["hook_event_name"]) ?? str(obj["raw_event"]) else {
            throw HookEventParseError.missingEvent
        }
        guard let sessionId = str(obj["session_id"]) ?? str(raw["session_id"]) ?? str(raw["sessionId"]) else {
            throw HookEventParseError.missingSessionId
        }
        let source = (str(obj["source"]) ?? str(raw["_source"]) ?? "claude").lowercased()
        let toolName = str(obj["tool_name"]) ?? str(raw["tool_name"])
        let toolInput = raw["tool_input"] as? [String: Any]

        var event = HookEvent(
            name: name,
            sessionId: sessionId,
            source: source,
            cwd: str(obj["cwd"]) ?? str(raw["cwd"]),
            toolName: toolName,
            timestamp: str(obj["timestamp"]).flatMap(parseDate),
            hostId: str(raw["_remote_host_id"]),
            hostName: str(raw["_remote_host_name"]),
            prompt: clip(str(raw["prompt"])),
            sessionTitle: clip(str(raw["session_title"])),
            lastUserMessage: clip(str(raw["last_user_message"])),
            lastAssistantMessage: clip(str(raw["last_assistant_message"])),
            notificationType: str(raw["notification_type"]),
            message: clip(str(raw["message"]))
        )
        if toolName == "AskUserQuestion" {
            event.question = clip(firstQuestion(toolInput))
        } else {
            event.toolSummary = summarize(toolInput)
        }
        // Remote edges carry host facts inside `_edge` too.
        if event.hostName == nil, let edge = raw["_edge"] as? [String: Any],
           let host = edge["host"] as? [String: Any] {
            event.hostId = event.hostId ?? str(host["id"])
            event.hostName = str(host["name"])
        }
        return event
    }

    static func summarize(_ input: [String: Any]?) -> String? {
        guard let input else { return nil }
        for key in ["command", "file_path", "path", "url", "pattern", "description", "prompt"] {
            if let s = str(input[key]) { return clip(s, limit: 200) }
        }
        return nil
    }

    static func firstQuestion(_ input: [String: Any]?) -> String? {
        guard let input else { return nil }
        if let qs = input["questions"] as? [[String: Any]], let first = qs.first {
            return str(first["question"]) ?? str(first["header"])
        }
        return str(input["question"])
    }

    static func str(_ any: Any?) -> String? {
        guard let s = any as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    static func clip(_ s: String?, limit: Int = maxText) -> String? {
        guard let s else { return nil }
        return s.count > limit ? String(s.prefix(limit)) + "…" : s
    }

    static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}
#endif
