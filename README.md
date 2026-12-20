# claude-deck

Stream Deck 같은 iPhone 앱으로 여러 Mac의 Claude Code 진행 상황을 보고, Mac에 미리 등록한 버튼을 누릅니다.

- **iPhone 앱** (SwiftUI): 페어링한 Mac 목록, Mac별 Claude Code 세션 카드(실시간), 버튼 그리드
- **Mac 에이전트** (메뉴 막대): CodeIsland 웹훅으로 세션 상태를 모으고, iPhone과 WebSocket으로 연결
- **연결**: Tailscale 우선, 안 되면 Cloudflare Tunnel(wss). QR 페어링, 기기별 P-256 키 서명 인증

설계는 [docs/DESIGN.md](docs/DESIGN.md), 설치·설정 절차는 [docs/SETUP.md](docs/SETUP.md)에 있습니다.

홈페이지: https://jeongsk.github.io/claude-deck/ (GitHub Pages, `main` 브랜치의 `docs/`. 글꼴 subset은 `scripts/site-font.sh`로 다시 만듭니다.)

## 개발

```sh
swift test                          # 프로토콜·에이전트·클라이언트·통합 테스트 (macOS)
cd Apps && xcodegen generate        # ClaudeDeck.xcodeproj 생성
xcodebuild -project Apps/ClaudeDeck.xcodeproj -scheme ClaudeDeck \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' CODE_SIGNING_ALLOWED=NO build
./scripts/e2e-simulator.sh          # 헤드리스 에이전트 + 시뮬레이터 UI 테스트
swift run deck-agent --pair --dry-run   # 헤드리스 에이전트
```

| 경로 | 내용 |
|---|---|
| `Sources/DeckProtocol` | 메시지 형식, 페어링 링크, 서명 인증 |
| `Sources/DeckAgentCore` | 웹훅 파서, 세션 상태, HTTP/WebSocket 서버, 페어링, 버튼 (macOS) |
| `Sources/DeckClientCore` | 경로 선택, 재접속, 키 저장, 페어링 클라이언트 |
| `Apps/` | XcodeGen 프로젝트: `ClaudeDeckAgent`(macOS), `ClaudeDeck`(iOS), UI 테스트 |
