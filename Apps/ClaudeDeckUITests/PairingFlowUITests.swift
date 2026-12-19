import XCTest

/// End-to-end on the simulator against a headless `deck-agent` on this Mac.
/// Run through `scripts/e2e-simulator.sh`, which starts the agent and passes:
///   TEST_RUNNER_DECK_PAIR_LINK   claudedeck://pair?… (Tailscale route = 127.0.0.1)
///   TEST_RUNNER_DECK_WEBHOOK     http://127.0.0.1:<port>/hook/<token>
/// Skipped when they are absent.
final class PairingFlowUITests: XCTestCase {
    var link: String? { ProcessInfo.processInfo.environment["DECK_PAIR_LINK"] }
    var webhook: String? { ProcessInfo.processInfo.environment["DECK_WEBHOOK"] }

    @MainActor
    func testPairSeeSessionAndPressButton() throws {
        guard let link, let webhook else {
            throw XCTSkip("DECK_PAIR_LINK / DECK_WEBHOOK are set by scripts/e2e-simulator.sh")
        }
        continueAfterFailure = false

        let app = XCUIApplication()
        app.launch()

        // Pair by pasting the link (no camera on the simulator).
        app.buttons["addMac"].tap()
        let field = app.textFields["pairLinkField"].firstMatch.exists
            ? app.textFields["pairLinkField"] : app.textViews["pairLinkField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(link)
        app.buttons["usePairLink"].tap()
        app.buttons["pairButton"].tap()

        // The row's label carries the route badge ("E2E Mac, Tailscale") once connected.
        let row = app.buttons.matching(NSPredicate(format: "identifier == 'macRow' AND label CONTAINS 'Tailscale'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "paired and connected over the Tailscale route")
        attach(app, "1-mac-list")
        row.tap()

        // Fake CodeIsland webhooks → session card updates live.
        try post(webhook, fixture: Self.prompt)
        XCTAssertTrue(app.staticTexts["작업 중"].waitForExistence(timeout: 10))
        try post(webhook, fixture: Self.permission)
        XCTAssertTrue(app.staticTexts["승인 요청"].waitForExistence(timeout: 10))
        attach(app, "2-session-card")

        // Button grid → press → result toast.
        app.buttons["버튼"].tap()
        let key = app.buttons["deckKey.terminal"]
        XCTAssertTrue(key.waitForExistence(timeout: 5))
        attach(app, "3-button-grid")
        key.tap()
        XCTAssertTrue(app.staticTexts["터미널 완료"].waitForExistence(timeout: 10))
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private func post(_ url: String, fixture: String) throws {
        var req = URLRequest(url: try XCTUnwrap(URL(string: url)))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(fixture.utf8)
        let done = expectation(description: "webhook")
        var status = 0
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(status, 204)
    }

    // Same shape as Tests/DeckAgentCoreTests/Fixtures/codeisland (derived from source, not captured).
    static let prompt = #"{"event":"UserPromptSubmit","session_id":"ui-1","source":"claude","cwd":"/Users/dev/projects/demo","timestamp":"2026-12-18T10:00:05.000Z","raw":{"prompt":"README에 설치 방법을 추가해 줘","session_title":"README 설치 방법"}}"#
    static let permission = #"{"event":"PermissionRequest","session_id":"ui-1","source":"claude","cwd":"/Users/dev/projects/demo","tool_name":"Bash","timestamp":"2026-12-18T10:00:20.000Z","raw":{"tool_name":"Bash","tool_input":{"command":"npm install --save-dev prettier"}}}"#
}
