#if os(macOS)
import Foundation
import Testing
@testable import DeckAgentCore
import DeckProtocol

@Suite struct HookEventParserTests {
    @Test func parsesPromptFixture() throws {
        let e = try Fixture.event("user-prompt")
        #expect(e.name == "UserPromptSubmit")
        #expect(e.sessionId == "11111111-2222-3333-4444-555555555555")
        #expect(e.source == "claude")
        #expect(e.cwd == "/Users/dev/projects/demo")
        #expect(e.prompt == "README에 설치 방법을 추가해 줘")
        #expect(e.sessionTitle == "README 설치 방법")
        #expect(e.hostId == nil)
        #expect(e.timestamp != nil)
    }

    @Test func parsesPermissionSummaryAndQuestion() throws {
        let p = try Fixture.event("permission-bash")
        #expect(p.toolName == "Bash")
        #expect(p.toolSummary == "npm install --save-dev prettier")
        let q = try Fixture.event("ask-question")
        #expect(q.toolName == "AskUserQuestion")
        #expect(q.question == "어느 패키지 매니저를 쓸까요?")
        #expect(q.toolSummary == nil)
    }

    @Test func parsesRemoteHost() throws {
        let e = try Fixture.event("remote-prompt")
        #expect(e.hostId == "host-uuid-mini")
        #expect(e.hostName == "studio-mini")
    }

    @Test func toleratesMissingKeys() throws {
        let e = try Fixture.event("minimal")
        #expect(e.name == "Stop")
        #expect(e.source == "claude")
        #expect(e.cwd == nil && e.timestamp == nil)
    }

    @Test func rejectsGarbage() {
        #expect(throws: HookEventParseError.notJSONObject) { try HookEventParser.parse(Data("[1]".utf8)) }
        #expect(throws: HookEventParseError.missingEvent) { try HookEventParser.parse(Data(#"{"session_id":"x"}"#.utf8)) }
        #expect(throws: HookEventParseError.missingSessionId) { try HookEventParser.parse(Data(#"{"event":"Stop"}"#.utf8)) }
    }

    @Test func clipsLongText() throws {
        let long = String(repeating: "가", count: 5000)
        let body = try JSONSerialization.data(withJSONObject: ["event": "UserPromptSubmit", "session_id": "s", "raw": ["prompt": long]])
        let e = try HookEventParser.parse(body)
        #expect(e.prompt!.count == HookEventParser.maxText + 1)
    }
}

@Suite struct SessionStoreTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let sid = "11111111-2222-3333-4444-555555555555"

    func store() -> SessionStore { SessionStore(localHostName: "Studio") }

    func status(_ s: SessionStore, host: String = "local") -> SessionStatus? {
        s.session(hostId: host, sessionId: sid)?.status
    }

    @Test func fullLifecycle() throws {
        var s = store()
        s.apply(try Fixture.event("session-start"), now: t0)
        let started = try #require(s.session(hostId: "local", sessionId: sid))
        #expect(started.status == .idle)
        #expect(started.project == "demo")
        #expect(started.hostName == "Studio")

        s.apply(try Fixture.event("user-prompt"), now: t0)
        #expect(status(s) == .working)
        #expect(s.session(hostId: "local", sessionId: sid)?.lastPrompt == "README에 설치 방법을 추가해 줘")
        #expect(s.session(hostId: "local", sessionId: sid)?.title == "README 설치 방법")

        s.apply(try Fixture.event("permission-bash"), now: t0)
        let waiting = try #require(s.session(hostId: "local", sessionId: sid))
        #expect(waiting.status == .waitingPermission)
        #expect(waiting.pending?.kind == .permission)
        #expect(waiting.pending?.tool == "Bash")
        #expect(waiting.pending?.summary == "npm install --save-dev prettier")

        // The Notification that follows keeps the richer pending info.
        s.apply(try Fixture.event("notification-permission"), now: t0)
        #expect(s.session(hostId: "local", sessionId: sid)?.pending?.tool == "Bash")
        #expect(status(s) == .waitingPermission)

        s.apply(try Fixture.event("ask-question"), now: t0)
        #expect(status(s) == .waitingQuestion)
        #expect(s.session(hostId: "local", sessionId: sid)?.pending?.kind == .question)
        #expect(s.session(hostId: "local", sessionId: sid)?.pending?.summary == "어느 패키지 매니저를 쓸까요?")

        s.apply(try Fixture.event("pre-compact"), now: t0)
        #expect(status(s) == .compacting)
        #expect(s.session(hostId: "local", sessionId: sid)?.pending == nil)

        s.apply(try Fixture.event("stop"), now: t0)
        #expect(status(s) == .idle)
        #expect(s.session(hostId: "local", sessionId: sid)?.lastAssistant == "README에 설치 절을 추가했습니다.")

        s.apply(try Fixture.event("notification-idle"), now: t0)
        #expect(status(s) == .idle)
        #expect(s.session(hostId: "local", sessionId: sid)?.notice == "Claude is waiting for your input")

        s.apply(try Fixture.event("session-end"), now: t0)
        #expect(status(s) == .ended)
    }

    @Test func permissionWaitClearsOnlyOnNextEvent() throws {
        var s = store()
        s.apply(try Fixture.event("user-prompt"), now: t0)
        let perm = try Fixture.event("permission-bash")
        s.apply(perm, now: t0)
        let asked = perm.timestamp!
        // Nothing else arrives: still waiting, and marked stale after 10 minutes.
        #expect(s.tick(now: asked.addingTimeInterval(9 * 60)).isEmpty)
        #expect(s.session(hostId: "local", sessionId: sid)?.pending?.stale == false)
        let changes = s.tick(now: asked.addingTimeInterval(10 * 60))
        #expect(changes.count == 1)
        #expect(s.session(hostId: "local", sessionId: sid)?.pending?.stale == true)
        #expect(status(s) == .waitingPermission)
        // A later Stop releases it.
        var stop = try Fixture.event("stop")
        stop.timestamp = asked.addingTimeInterval(20 * 60)
        s.apply(stop, now: t0)
        #expect(status(s) == .idle)
        #expect(s.session(hostId: "local", sessionId: sid)?.pending == nil)
    }

    @Test func toolEventsReleaseWait() throws {
        var s = store()
        s.apply(try Fixture.event("permission-bash"), now: t0)
        s.apply(HookEvent(name: "PostToolUse", sessionId: sid, timestamp: t0.addingTimeInterval(3600)), now: t0)
        #expect(status(s) == .working)
        #expect(s.session(hostId: "local", sessionId: sid)?.pending == nil)
    }

    @Test func compactRestoresPreviousStatus() throws {
        var s = store()
        s.apply(try Fixture.event("user-prompt"), now: t0)
        s.apply(try Fixture.event("pre-compact"), now: t0)
        s.apply(HookEvent(name: "PostCompact", sessionId: sid, timestamp: t0.addingTimeInterval(3600)), now: t0)
        #expect(status(s) == .working)
    }

    @Test func outOfOrderEventDoesNotRegressState() throws {
        var s = store()
        s.apply(try Fixture.event("stop"), now: t0)  // 10:02
        s.apply(try Fixture.event("user-prompt"), now: t0)  // 10:00:05, arrives late
        #expect(status(s) == .idle)
        // …but it still fills a missing prompt.
        #expect(s.session(hostId: "local", sessionId: sid)?.title == "README 설치 방법")
    }

    @Test func remoteHostSessionsAreKeyedSeparately() throws {
        var s = store()
        s.apply(try Fixture.event("user-prompt"), now: t0)
        s.apply(try Fixture.event("remote-prompt"), now: t0)
        #expect(s.sessions.count == 2)
        let remote = try #require(s.session(hostId: "host-uuid-mini", sessionId: sid))
        #expect(remote.hostName == "studio-mini")
        #expect(remote.project == "server")
        #expect(Set(s.hosts.map(\.id)) == ["local", "host-uuid-mini"])
    }

    @Test func sourceFilter() throws {
        var s = store()
        #expect(s.apply(try Fixture.event("codex-prompt"), now: t0).isEmpty)
        #expect(s.sessions.isEmpty)
        s.policy.acceptSources = ["claude", "codex"]
        s.apply(try Fixture.event("codex-prompt"), now: t0)
        #expect(s.sessions.count == 1)
    }

    @Test func endedSessionsAreRemovedAndTombstoned() throws {
        var s = store()
        s.apply(try Fixture.event("user-prompt"), now: t0)
        s.apply(try Fixture.event("session-end"), now: t0)
        let endTime = try Fixture.event("session-end").timestamp!
        #expect(s.tick(now: endTime.addingTimeInterval(5 * 60)).isEmpty)
        let changes = s.tick(now: endTime.addingTimeInterval(10 * 60))
        #expect(changes == [.removed(hostId: "local", sessionId: sid)])
        #expect(s.sessions.isEmpty)
        // A late event from before the end does not bring it back.
        s.apply(try Fixture.event("stop"), now: t0)
        #expect(s.sessions.isEmpty)
    }

    @Test func silentSessionsEndAfterSixHours() throws {
        var s = store()
        s.apply(try Fixture.event("user-prompt"), now: t0)
        let last = try Fixture.event("user-prompt").timestamp!
        s.tick(now: last.addingTimeInterval(5 * 3600))
        #expect(status(s) == .working)
        s.tick(now: last.addingTimeInterval(6 * 3600))
        #expect(status(s) == .ended)
        s.tick(now: last.addingTimeInterval(6 * 3600 + 600))
        #expect(s.sessions.isEmpty)
    }

    @Test func resumeAfterEnd() throws {
        var s = store()
        s.apply(try Fixture.event("session-end"), now: t0)
        s.apply(HookEvent(name: "SessionStart", sessionId: sid, timestamp: t0.addingTimeInterval(86400)), now: t0)
        #expect(status(s) == .idle)
    }

    @Test func eventWithoutTimestampUsesArrivalTime() {
        var s = store()
        s.apply(HookEvent(name: "UserPromptSubmit", sessionId: "x", prompt: "a"), now: t0)
        s.apply(HookEvent(name: "Stop", sessionId: "x"), now: t0.addingTimeInterval(1))
        #expect(s.session(hostId: "local", sessionId: "x")?.status == .idle)
        #expect(s.session(hostId: "local", sessionId: "x")?.updatedAt == t0.addingTimeInterval(1))
    }

    @Test func unchangedEventReportsNoChange() throws {
        var s = store()
        let e = try Fixture.event("stop")
        #expect(s.apply(e, now: t0).count == 1)
        #expect(s.apply(e, now: t0).isEmpty)
    }
}
#endif
