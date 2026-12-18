#if os(macOS)
import DeckProtocol
import Foundation

public enum SessionChange: Sendable, Equatable {
    case updated(SessionInfo)
    case removed(hostId: String, sessionId: String)
}

/// Builds Claude Code session state from CodeIsland webhook events.
/// Pure value logic: time is always passed in, so tests drive the clock.
/// See docs/DESIGN.md §4.3 for the mapping.
public struct SessionStore: Sendable {
    public struct Policy: Sendable {
        /// After this long waiting on a permission, the wait is marked stale.
        public var pendingStaleAfter: TimeInterval = 10 * 60
        /// A session with no event for this long is treated as ended.
        public var idleEndAfter: TimeInterval = 6 * 60 * 60
        /// Ended sessions leave the list after this long.
        public var removeEndedAfter: TimeInterval = 10 * 60
        /// Late events for a removed session are ignored for this long.
        public var tombstoneFor: TimeInterval = 60 * 60
        public var acceptSources: Set<String> = ["claude"]

        public init() {}
    }

    struct Record: Sendable {
        var info: SessionInfo
        var lastEventAt: Date
        var endedAt: Date?
        var statusBeforeCompact: SessionStatus?
    }

    public static let localHostId = "local"

    public var policy: Policy
    public var localHostName: String
    private var records: [String: Record] = [:]
    private var tombstones: [String: Date] = [:]

    public init(localHostName: String, policy: Policy = Policy()) {
        self.localHostName = localHostName
        self.policy = policy
    }

    public var sessions: [SessionInfo] {
        records.values.map(\.info).sorted { $0.updatedAt > $1.updatedAt }
    }

    public var hosts: [HostInfo] {
        var seen: [String: String] = [Self.localHostId: localHostName]
        for r in records.values { seen[r.info.hostId] = r.info.hostName }
        return seen.map { HostInfo(id: $0.key, name: $0.value) }.sorted { $0.id < $1.id }
    }

    public func session(hostId: String, sessionId: String) -> SessionInfo? {
        records[SessionInfo.key(hostId: hostId, sessionId: sessionId)]?.info
    }

    // MARK: Events

    @discardableResult
    public mutating func apply(_ event: HookEvent, now: Date) -> [SessionChange] {
        guard policy.acceptSources.contains(event.source) else { return [] }
        let hostId = event.hostId ?? Self.localHostId
        let hostName = event.hostName ?? (hostId == Self.localHostId ? localHostName : hostId)
        let key = SessionInfo.key(hostId: hostId, sessionId: event.sessionId)
        let eventTime = event.timestamp ?? now

        if let deadAt = tombstones[key] {
            if eventTime <= deadAt { return [] }
            tombstones[key] = nil
        }

        var record = records[key] ?? Record(
            info: SessionInfo(
                hostId: hostId, hostName: hostName, sessionId: event.sessionId,
                source: event.source, status: .idle, startedAt: eventTime, updatedAt: eventTime
            ),
            lastEventAt: .distantPast
        )
        let before = record.info

        fillFacts(&record.info, from: event)
        record.info.hostName = hostName

        if eventTime >= record.lastEventAt {
            transition(&record, event: event, at: eventTime)
            record.lastEventAt = eventTime
            record.info.updatedAt = max(record.info.updatedAt, eventTime)
        }

        records[key] = record
        return record.info == before ? [] : [.updated(record.info)]
    }

    private func fillFacts(_ info: inout SessionInfo, from e: HookEvent) {
        if let cwd = e.cwd {
            info.cwd = cwd
            let last = (cwd as NSString).lastPathComponent
            info.project = last.isEmpty ? cwd : last
        }
        if let t = e.sessionTitle { info.title = t }
        if let a = e.lastAssistantMessage { info.lastAssistant = a }
        if info.lastPrompt == nil, let u = e.lastUserMessage { info.lastPrompt = u }
    }

    private func transition(_ r: inout Record, event e: HookEvent, at t: Date) {
        if r.info.status == .ended, e.name != "SessionEnd" {
            // A new event after an end: the session came back (resume).
            r.endedAt = nil
        }
        switch e.name {
        case "SessionStart":
            r.info.status = .idle
            r.info.pending = nil
            r.info.startedAt = min(r.info.startedAt, t)
        case "UserPromptSubmit":
            r.info.status = .working
            r.info.pending = nil
            r.info.notice = nil
            if let p = e.prompt ?? e.lastUserMessage { r.info.lastPrompt = p }
        case "PermissionRequest":
            if e.toolName == "AskUserQuestion" {
                r.info.status = .waitingQuestion
                r.info.pending = PendingInfo(kind: .question, tool: e.toolName, summary: e.question, since: t)
            } else {
                r.info.status = .waitingPermission
                r.info.pending = PendingInfo(kind: .permission, tool: e.toolName, summary: e.toolSummary, since: t)
            }
        case "Notification":
            r.info.notice = e.message
            switch e.notificationType {
            case "permission_prompt":
                if r.info.pending == nil {
                    r.info.pending = PendingInfo(kind: .permission, tool: nil, summary: e.message, since: t)
                }
                if r.info.pending?.kind == .permission { r.info.status = .waitingPermission }
            case "idle_prompt":
                r.info.status = .idle
                r.info.pending = nil
            default:
                break
            }
        case "PreCompact":
            if r.info.status != .compacting { r.statusBeforeCompact = r.info.status }
            r.info.status = .compacting
            r.info.pending = nil
        case "PostCompact":
            r.info.status = r.statusBeforeCompact ?? .working
            r.statusBeforeCompact = nil
        case "PreToolUse", "PostToolUse", "PostToolUseFailure":
            r.info.status = .working
            r.info.pending = nil
        case "Stop", "TaskRoundComplete":
            r.info.status = .idle
            r.info.pending = nil
        case "SessionEnd":
            r.info.status = .ended
            r.info.pending = nil
            r.endedAt = t
        default:
            break
        }
        if r.info.status != .ended { r.endedAt = nil }
    }

    // MARK: Time

    /// Applies time-based rules: stale waits, silent sessions, removal.
    @discardableResult
    public mutating func tick(now: Date) -> [SessionChange] {
        var changes: [SessionChange] = []
        for (key, var r) in records {
            let before = r.info
            if let p = r.info.pending, !p.stale, now.timeIntervalSince(p.since) >= policy.pendingStaleAfter {
                r.info.pending?.stale = true
            }
            if r.info.status != .ended, now.timeIntervalSince(r.lastEventAt) >= policy.idleEndAfter {
                r.info.status = .ended
                r.info.pending = nil
                r.endedAt = now
            }
            if r.info.status == .ended, let endedAt = r.endedAt,
               now.timeIntervalSince(endedAt) >= policy.removeEndedAfter {
                records[key] = nil
                tombstones[key] = r.lastEventAt
                changes.append(.removed(hostId: r.info.hostId, sessionId: r.info.sessionId))
                continue
            }
            records[key] = r
            if r.info != before { changes.append(.updated(r.info)) }
        }
        tombstones = tombstones.filter { now.timeIntervalSince($0.value) < policy.tombstoneFor + policy.idleEndAfter }
        return changes
    }
}
#endif
