# claude-deck 설계 (v1)

작성일: 2026-12-18. 상태: 초안. 11절 질문은 2026-12-19에 결정됨.

iPhone 앱 하나로 여러 Mac의 Claude Code 세션 상태를 실시간으로 보고, Mac에 미리 등록한 버튼(단축키, 앱/URL 열기, 등록 명령)을 누른다.

## 1. 범위

| 1차 (이번) | 2차 (안 함) |
|---|---|
| Mac별 Claude Code 세션 카드: 프로젝트, 상태, 마지막 프롬프트, 권한 대기 여부, 실시간 | 폰에서 권한 승인 |
| 스트림덱식 버튼 그리드. 버튼 정의는 Mac 설정 파일, 폰은 버튼 ID만 보냄 | 백그라운드 푸시, Live Activity |
| QR 페어링, 여러 Mac 등록, 기기별 키 인증 | 폰에서 버튼 편집 |
| 연결: Tailscale 우선, 실패하면 Cloudflare Tunnel(wss) | Windows/Linux 에이전트 |

이벤트 소스는 CodeIsland의 웹훅 전달(설정 → Behavior → Webhook)만 쓴다. `~/.claude/settings.json`과 CodeIsland 훅은 건드리지 않는다.

## 2. 구성

```
iPhone (ClaudeDeck, SwiftUI)
   │  WebSocket, JSON 텍스트 프레임
   │  ① ws://<tailnet IP>:8787          (Tailscale, WireGuard 암호화)
   │  ② wss://deck-<mac>.<도메인>/ws     (Cloudflare Tunnel → cloudflared → 127.0.0.1:8788)
   ▼
Mac 메뉴 막대 에이전트 (ClaudeDeckAgent)
   ├─ 웹훅 수신 HTTP  127.0.0.1:8786  POST /hook/<token>   ← CodeIsland
   ├─ 세션 상태 저장소 (메모리)
   ├─ WebSocket 서버  tailnet IP:8787 (+ 터널용 127.0.0.1:8788)
   ├─ 페어링(QR) · 기기 등록부
   └─ 버튼 실행기 (buttons.json에 등록된 것만)
```

- 웹훅은 CodeIsland가 도는 Mac("섬")에서만 나온다. 섬이 SSH 원격 호스트로 모으는 다른 Mac의 세션도 같은 웹훅으로 온다(소스 확인). 그래서 한 에이전트가 여러 호스트의 세션을 가질 수 있고, 세션마다 `host`를 붙여 보낸다. 폰은 Mac 카드 안에서 호스트별로 묶는다.
- 버튼은 그 Mac에서만 실행된다. 세션 상태가 없는 Mac(섬이 아닌 Mac)도 버튼 그리드용으로 등록할 수 있다.

## 3. 폴더 구조

```
Package.swift                 SwiftPM. 로직은 전부 여기, `swift test`로 검증
Sources/
  DeckProtocol/               메시지 형식, 페어링 URL, 서명 인증 (iOS+macOS)
  DeckAgentCore/              웹훅 파서, 세션 상태, HTTP/WebSocket 서버, 페어링, 버튼 (macOS)
  DeckClientCore/             Mac 목록, 연결(경로 선택·재접속), 키 저장 추상화 (iOS+macOS)
  deck-agent/                 헤드리스 에이전트 CLI (개발·통합 테스트용)
Tests/
  DeckProtocolTests/  DeckAgentCoreTests/  DeckClientCoreTests/  IntegrationTests/
  DeckAgentCoreTests/Fixtures/codeisland/   가짜 웹훅 본문 (소스에서 유도, 실측 아님)
Apps/
  project.yml                 XcodeGen. ClaudeDeckAgent(macOS), ClaudeDeck(iOS)
  ClaudeDeckAgent/            MenuBarExtra 껍데기
  ClaudeDeck/                 SwiftUI 껍데기
docs/
  DESIGN.md  SETUP.md         SETUP.md: 주인님이 할 설정 절차
```

앱 타깃은 얇게 두고, 테스트할 로직은 패키지에 둔다. `.xcodeproj`는 커밋하지 않고 `xcodegen generate`로 만든다. 팀 ID·번들 서명 정보는 커밋하지 않는다(`Apps/Local.xcconfig`, gitignore).

## 4. 웹훅 수신 (CodeIsland → 에이전트)

### 4.1 입력 형식

CodeIsland `HookServer.forwardEventToWebhook` 기준(소스 확인, 실측 아님):

```json
{ "event": "UserPromptSubmit",        // 정규화된 이름
  "raw_event": "UserPromptSubmit",
  "session_id": "…", "source": "claude", "cwd": "/Users/x/proj",
  "tool_name": "", "timestamp": "2026-12-18T12:00:00.123Z",
  "raw": { "hook_event_name": "…", "prompt": "…", "_source": "claude",
           "_remote_host_id": "…", "_remote_host_name": "…",
           "session_title": "…", "last_user_message": "…", "last_assistant_message": "…",
           "notification_type": "…", "message": "…", "tool_input": { … } } }
```

- 헤더는 `Content-Type`, `User-Agent: CodeIsland-Webhook/1.0`뿐이고 사용자 헤더를 붙일 수 없다. 그래서 **토큰을 URL 경로에 넣는다**: `http://127.0.0.1:8786/hook/<32바이트 base64url>`. 경로가 틀리면 404.
- 기본은 127.0.0.1에만 바인드. 섬이 다른 Mac이면 그 Mac에도 에이전트를 두는 것을 추천한다(질문 Q2).
- 본문 1MB 제한, `POST`만, 응답은 즉시 204. 전송은 이벤트마다 독립된 fire-and-forget이라 순서·재전송 보장이 없다.
- 모든 키는 없어도 동작하게 파싱한다. 모르는 이벤트는 `updatedAt`만 갱신한다.
- `source`(없으면 `raw._source`, 그것도 없으면 `claude`)가 `claude`인 것만 받는다. 다른 에이전트(Codex, Gemini 등)는 설정 `acceptSources`로 켤 수 있다.

### 4.2 세션 키와 호스트

- 키: `(hostId, session_id)`. `hostId`는 `raw._remote_host_id`, 없으면 `"local"`(섬 Mac 자신).
- 호스트 이름: `raw._remote_host_name`, 없으면 에이전트 Mac 이름.
- 역전 방지: 봉투의 `timestamp`가 세션의 마지막 이벤트 시각보다 이르면 상태 전이는 하지 않고 누락된 필드(프롬프트 등)만 채운다.

### 4.3 이벤트 → 상태 매핑

상태: `idle`(입력 대기) · `working` · `waitingPermission` · `waitingQuestion` · `compacting` · `ended`.

| 이벤트(`event`) | 상태 | 그 밖에 |
|---|---|---|
| SessionStart | idle | 세션 생성, `cwd`·`title`·`startedAt` |
| UserPromptSubmit | working | `lastPrompt = raw.prompt`, 대기 정보 지움 |
| PermissionRequest (`tool_name != AskUserQuestion`) | waitingPermission | `pending = {tool, 요약}`. 요약은 `tool_input.command` / `file_path` / `url` / `description` 중 첫 값, 200자 |
| PermissionRequest (`AskUserQuestion`) | waitingQuestion | 첫 질문 문구 |
| Notification `notification_type=permission_prompt` | waitingPermission | 이미 pending이 있으면 유지 |
| Notification `idle_prompt` | idle | `notice = message` |
| Notification (그 밖) | 변화 없음 | `notice = message` |
| PreCompact | compacting | 이전 상태 기억 |
| PostCompact | 이전 상태 | |
| PreToolUse / PostToolUse (켜져 있을 때만) | working | pending 지움 |
| Stop | idle | `lastAssistant = raw.last_assistant_message`, pending 지움 |
| SessionEnd | ended | 10분 뒤 목록에서 제거 |

알려진 한계와 규칙:

- **웹훅은 CodeIsland 자동 승인 판단보다 먼저 나간다.** 그래서 `PermissionRequest`가 왔다고 꼭 사람이 기다리는 것은 아니다. 카드에는 "승인 요청됨"으로 보인다.
- **승인 뒤 해제 신호가 없다**(PostToolUse 미등록). 대기는 다음 이벤트(UserPromptSubmit, Stop, PreToolUse/PostToolUse, PreCompact)가 오면 풀린다. 그 전까지는 "승인 대기"로 남고, 카드에 경과 시간을 보여 준다. 10분이 지나면 `stalePending=true`로 흐리게 표시한다(상태는 그대로).
- SessionEnd를 놓친 세션: 마지막 이벤트 뒤 6시간이 지나면 `ended`, 그 뒤 10분에 제거.
- 도구 단위 진행(어떤 명령을 실행 중인지)은 보이지 않는다.

## 5. 연결 프로토콜 (폰 ↔ 에이전트)

### 5.1 엔드포인트와 경로 선택

| 경로 | 주소 | 에이전트 리스너 |
|---|---|---|
| Tailscale | `ws://<tailnet IPv4 또는 MagicDNS>:8787/ws` | 감지한 tailnet 주소(100.64.0.0/10)에만 바인드. 0.0.0.0 금지. tailnet 주소가 없으면 열지 않음 |
| Cloudflare Tunnel | `wss://<터널 호스트>/ws` | `127.0.0.1:8788`. 설정 `tunnel.enabled`일 때만. cloudflared가 이 포트로 넣어 준다 |

두 WebSocket 리스너는 BSD 소켓(커널 TCP)과 직접 구현한 RFC 6455 핸드셰이크·프레임으로 돈다. Network.framework `NWListener`를 tailnet 주소에 묶으면 Tailscale의 utun으로 들어온 SYN은 받지만 핸드셰이크를 끝내지 못해 연결이 `preparing`에 머물렀다(Q6). 같은 Mac에서 자기 tailnet 주소로 붙는 패킷도 utun을 거쳐 들어오므로(인터페이스 패킷 수로 확인) 원격 기기도 같은 경로로 본다. 웹훅 HTTP 리스너(루프백)는 Network.framework 그대로다.

폰의 선택 규칙 (`RouteSelector`):

1. Tailscale 주소로 연결을 시도한다. 3초 안에 `hello`를 못 받으면 실패로 본다.
2. 실패하면 그 Mac에 터널 호스트가 등록돼 있을 때 터널로 시도한다(8초).
3. 둘 다 실패하면 오프라인. 1, 2, 4, 8 … 최대 30초 간격으로 1번부터 다시.
4. 터널로 붙어 있는 동안 60초마다 Tailscale을 몰래 다시 시도해, 닿으면 갈아탄다.
5. 지금 경로(`tailscale` / `cloudflare`)는 Mac 카드와 세션 카드 머리에 표시한다.

### 5.2 메시지 형식

WebSocket 텍스트 프레임 하나에 JSON 하나:

```json
{ "v": 1, "type": "session.update", "id": "선택: 요청 ID", "body": { … } }
```

`v`가 다르면 `error{code:"version"}` 뒤 닫는다. 프레임 최대 256KB.

| 방향 | type | body |
|---|---|---|
| A→P | `hello` | `agentId, agentName, nonce(32B base64), serverTime` |
| P→A | `pair.request` | `code, deviceId, deviceName, publicKey(P-256 raw base64)` |
| A→P | `pair.ok` | `deviceId, agentId, agentName` |
| P→A | `auth` | `deviceId, signature` |
| A→P | `auth.ok` | `deviceId` |
| A→P | `sessions.snapshot` | `sessions: [Session]`, `hosts: [Host]` |
| A→P | `session.update` | `session: Session` |
| A→P | `session.remove` | `hostId, sessionId` |
| A→P | `buttons.list` | `columns, buttons: [{id, title, symbol, color}]` (동작 내용은 보내지 않음) |
| P→A | `button.press` | `buttonId` (`id`에 요청 ID) |
| A→P | `button.result` | `buttonId, ok, message` (`id`는 요청 ID) |
| 양방향 | `ping` / `pong` | 빈 body. 폰이 20초마다 보내고, 에이전트는 60초 무응답이면 닫음 |
| A→P | `error` | `code, message` 뒤 연결 닫음(인증 관련일 때) |

`Session`: `hostId, hostName, sessionId, source, cwd, project, title, status, lastPrompt, lastAssistant, notice, pending{kind, tool, summary, since, stale}, startedAt, updatedAt`. 문자열은 각 2KB에서 자른다.

### 5.3 페어링 (QR)

1. 메뉴 막대 → "iPhone 연결…"을 누르면 에이전트가 **1회용 코드**(16바이트, base64url)를 만든다. 5분 만료, 한 번 쓰면 폐기, 틀린 코드 5회면 폐기.
2. QR 내용(URL):
   ```
   claudedeck://pair?v=1&agent=<agentId>&name=<Mac 이름>&ts=<tailnet 주소>:8787
                    &cf=<터널 호스트, 선택>&code=<1회용 코드>
   ```
   비밀값은 1회용 코드뿐이다. 시뮬레이터에는 카메라가 없으므로 같은 문자열을 **붙여 넣는 입력**도 둔다.
3. 폰은 Mac마다 **P-256 서명 키쌍**을 새로 만든다(실기기는 Secure Enclave, 안 되면 Keychain 일반 키). 개인키는 폰 밖으로 나가지 않는다.
4. 폰이 연결해 `hello`를 받고 `pair.request{code, deviceId(UUID), deviceName, publicKey}`를 보낸다. 페어링은 QR에 적힌 경로 아무거나로 할 수 있다.
5. 에이전트는 코드를 확인하고 `devices.json`에 `{deviceId, name, publicKey, pairedAt, lastSeen}`를 저장한 뒤 `pair.ok`. Mac에는 폰의 비밀값이 남지 않는다. 이어서 같은 연결에서 바로 `auth`를 진행한다.
6. 기기 해제: 메뉴 막대의 기기 목록에서 제거하면 그 기기의 연결을 끊고 다시 못 붙는다.

### 5.4 매 연결 인증

- 에이전트가 `hello`에 새 nonce를 넣는다.
- 폰은 `signature = ECDSA-P256-SHA256(개인키, "claude-deck/auth/v1\n" + agentId + "\n" + deviceId + "\n" + nonce + "\n" + route)`를 보낸다. `route`는 `tailscale` 또는 `cloudflare`라 한 경로의 서명을 다른 경로에 쓸 수 없다.
- 에이전트는 등록된 공개키로 검증한다. 인증 전에는 `pair.request`, `auth`, `ping` 말고는 모두 거부하고, 10초 안에 인증이 없으면 닫는다.
- 리스너는 상대 주소도 본다: Tailscale 리스너는 100.64.0.0/10과 `fd7a:115c:a1e0::/48`만, 터널 리스너는 루프백만 받는다.

### 5.5 Cloudflare Tunnel 앞단 보호 (권장안)

터널을 쓰면 주소가 인터넷에 공개된다. 기기 서명만으로도 명령 실행은 막히지만, 아무나 핸드셰이크·페어링 코드 추측을 시도할 수 있다. 그래서 앞단을 하나 더 둔다.

**권장: Cloudflare Access 애플리케이션 + 서비스 토큰(Service Auth 정책).**

- 터널 호스트(`deck-<mac>.<도메인>`)를 Access 앱으로 등록하고, 정책은 "Service Auth — 이 서비스 토큰만 허용" 하나만 둔다.
- 폰은 WebSocket 업그레이드 요청에 `CF-Access-Client-Id`, `CF-Access-Client-Secret` 헤더를 붙인다. 토큰이 없으면 Cloudflare 가장자리에서 403이 나서 에이전트까지 오지 않는다.
- 서비스 토큰은 폰 Keychain에 둔다. 넣는 방법은 질문 Q3(추천: 폰 앱에서 직접 붙여 넣기, Mac에는 저장하지 않음).
- Access JWT(`Cf-Access-Jwt-Assertion`) 검증은 **cloudflared가 한다**: ingress 규칙에 `originRequest.access: {required: true, teamName, audTag}`를 넣으면 cloudflared가 서명·aud를 확인하고 통과한 요청만 127.0.0.1:8788로 넘긴다. Access 정책이 빠져도 터널에서 막힌다.
  - 에이전트에서 헤더를 보는 방식은 쓰지 않는다. 처음 구현(Network.framework)에서는 업그레이드를 거부(400)한 뒤에도 연결이 이어져 리스너 수준의 헤더 검사로 막지 못했다. 지금의 BSD 소켓 리스너는 업그레이드가 아닌 요청을 400으로 닫지만, JWT 검증은 그대로 cloudflared에 둔다(에이전트에 Access 키를 두지 않기 위해).
- 사람 로그인(이메일 OTP 등) 정책은 iOS 앱의 WebSocket에서 쓰기 어려워 추천하지 않는다.
- 대안: mTLS(Access 클라이언트 인증서)는 보호는 더 강하지만 iPhone에 인증서를 설치·관리해야 해서 1차엔 과하다.

실제 터널·DNS·Access 생성과 cloudflared 설치는 주인님 승인 뒤에 한다. 절차는 `docs/SETUP.md`에 적는다.

## 6. 버튼

`~/Library/Application Support/ClaudeDeck/buttons.json` (없으면 예시로 만들어 둠):

```json
{ "columns": 3,
  "buttons": [
    { "id": "terminal", "title": "터미널", "symbol": "terminal", "color": "#2D2D2D",
      "action": { "type": "openApp", "bundleId": "com.apple.Terminal" } },
    { "id": "pr-list", "title": "PR 목록", "symbol": "arrow.triangle.pull",
      "action": { "type": "openURL", "url": "https://github.com/pulls" } },
    { "id": "spotlight", "title": "Spotlight", "symbol": "magnifyingglass",
      "action": { "type": "shortcut", "key": "space", "modifiers": ["cmd"] } },
    { "id": "say-done", "title": "알림음", "symbol": "speaker.wave.2",
      "action": { "type": "command", "executable": "/usr/bin/say", "arguments": ["done"], "timeoutSeconds": 10 } } ] }
```

- 폰은 `buttonId`만 보낸다. 모르는 ID는 `button.result{ok:false}`.
- `command`는 셸 없이 `executable + arguments`로 직접 실행한다(셸이 필요하면 설정에 `/bin/zsh -lc …`를 직접 적는다). 타임아웃(기본 30초, 최대 300초) 넘으면 종료. 출력은 마지막 500자만 결과에 담는다.
- `shortcut`은 CGEvent로 보내므로 손쉬운 사용 권한이 필요하다. 권한이 없으면 실패로 돌려주고 메뉴 막대에 안내.
- 파일이 그룹·전체 쓰기 가능하거나 내 소유가 아니면 읽지 않는다(`devices.json`, `config.json`도 같다, 0600).
- 같은 버튼은 실행 중이면 다시 누르지 못한다(1초 디바운스 + 실행 중 잠금).
- 파일이 바뀌면 다시 읽고 연결된 폰에 `buttons.list`를 다시 보낸다.

## 7. 에이전트 설정과 저장 위치

`~/Library/Application Support/ClaudeDeck/` (모두 0600):

| 파일 | 내용 |
|---|---|
| `config.json` | `agentId, agentName, wsPort(8787), webhookPort(8786), webhookToken, acceptSources, advertiseHost, tunnel{enabled, port(8788), hostname}` |
| `devices.json` | 페어링된 폰의 공개키 목록 |
| `buttons.json` | 버튼 정의 |

로그에는 토큰·코드·서명을 남기지 않는다.

## 8. iOS 앱

- **Mac 목록**: 이름, 연결 경로 배지, 세션 수, 주의 배지(권한/질문 대기 수). `+` → 페어링(QR 스캔 또는 붙여 넣기).
- **Mac 화면**: 탭 두 개. *세션*: 호스트별 묶음, 카드에 프로젝트·상태·제목·마지막 프롬프트·대기 정보·경과 시간·경로. *버튼*: `LazyVGrid`, 누르면 진행 표시 후 결과 토스트.
- **저장**: Mac 목록(JSON, 앱 컨테이너), 서명 키와 서비스 토큰(Keychain).
- **연결**: `URLSessionWebSocketTask`. 포그라운드에서만 유지하고 백그라운드로 가면 닫는다(2차에서 푸시).
- **ATS**: 평문 `ws://`는 Tailscale에서만 쓴다. IP 주소 연결은 ATS 대상이 아니지만 MagicDNS(`*.ts.net`)는 대상이라 `NSExceptionDomains`에 `ts.net`(하위 도메인 포함, 평문 허용)을 넣는다. 터널은 `wss://`라 예외 불필요. 실기기에서 확인할 항목으로 남긴다.

## 9. 테스트 계획

| 층 | 무엇을 | 어떻게 |
|---|---|---|
| DeckProtocol | 메시지 인코딩/디코딩 왕복, 알 수 없는 type·버전 거부, 페어링 URL 파싱(필수값 누락·잘못된 포트), 서명 생성·검증(다른 nonce·route·기기로는 실패) | `swift test` |
| DeckAgentCore 파서·상태 | 가짜 CodeIsland 웹훅 픽스처로 4.3 표의 모든 전이, AskUserQuestion 분리, 원격 호스트 키, 타임스탬프 역전, 만료 규칙(시계 주입), 소스 필터 | `swift test`, `Tests/Fixtures/codeisland/*.json` |
| DeckAgentCore 서버 | 웹훅 HTTP: 잘못된 토큰 404, 큰 본문 413, GET 405. 페어링 코드 1회용·만료·5회 실패. 미인증 메시지 거부. 버튼: 미등록 ID 거부, 권한 느슨한 파일 거부 | 임시 디렉터리, 임시 포트, 가짜 버튼 실행기. 실제 CGEvent·앱 열기·셸·Keychain은 테스트에서 쓰지 않음 |
| DeckClientCore | 경로 선택: 가짜 Tailscale 주소(닿지 않는 포트) → 터널 주소로 넘어가고 경로 표시가 `cloudflare`, Tailscale 복구 시 갈아타기. 재접속 백오프, 스냅샷/업데이트 반영 | `swift test`, 가짜 전송 계층 |
| 통합 | 헤드리스 에이전트(루프백) + 클라이언트: 페어링 → 인증 → 가짜 웹훅 POST → 폰 쪽 세션 카드 상태 변화 → 버튼 누름 → 가짜 실행기 호출 확인. 재연결 인증, 해제된 기기 거부 | `swift test --filter IntegrationTests` |
| 빌드 | iOS 시뮬레이터 빌드, macOS 앱 빌드 | `xcodebuild … CODE_SIGNING_ALLOWED=NO` |

CI는 아직 없다(비공개 저장소의 macOS 러너는 유료라 질문 Q4로 남김). 각 PR 본문에 로컬 테스트·빌드 결과를 붙인다.

## 10. PR 순서

1. 이 문서 (초안, 병합하지 않음)
2. DeckProtocol + Mac 에이전트(웹훅 서버, 세션 상태, WebSocket, QR 페어링, 버튼) + 메뉴 막대 앱
3. iOS 앱(Mac 목록, 페어링, 세션 카드, 버튼 그리드, 경로 선택)
4. 통합 테스트, `docs/SETUP.md`

앞 PR이 병합되지 않으므로 뒤 PR은 앞 브랜치를 base로 쌓는다.

## 11. 결정 사항 (2026-12-19 결정됨)

열린 질문 Q1~Q6은 모두 추천안으로 결정됐다.

- **Q1. 세션은 섬 Mac 한 곳에서 모인다. 결정됨: (가) 이대로.** 웹훅은 섬에서만 나오므로 원격 호스트 세션도 섬 Mac 에이전트 카드에 호스트별로 묶여 나온다. (기각: (나) 폰이 `hostName`이 같은 등록 Mac 카드로 옮겨 보여 주기.)
- **Q2. 섬과 에이전트가 다른 Mac이면? 결정됨: (가) 섬 Mac에도 에이전트를 둔다.** 웹훅이 127.0.0.1을 벗어나지 않는다. (기각: (나) 웹훅을 tailnet 주소로 받기, 평문 HTTP에 경로 토큰만 보호.)
- **Q3. Cloudflare Access 서비스 토큰을 폰에 넣는 방법. 결정됨: (가) 폰 앱 설정에 붙여 넣기.** Mac에는 저장하지 않는다. (기각: (나) Mac 설정에 넣고 QR에 같이 담기.)
- **Q4. CI. 결정됨: (가) 지금은 로컬 테스트 결과만 PR에 붙인다.** 비공개 저장소의 GitHub macOS 러너가 유료이기 때문이다. (기각: (나) GitHub Actions macOS 워크플로 추가.)
- **Q5. 기기 키 보관. 결정됨: 이대로 Secure Enclave 키를 쓴다.** 기기 백업으로 옮겨지지 않으므로 폰을 바꾸면 Mac마다 다시 페어링한다.
- **Q6. Tailscale 리스너. 결정됨: tailnet 주소에서 Network.framework 리스너가 연결을 끝내지 못하면 BSD 소켓 리스너로 바꾼다.** 구현 중 이 Mac에서 자기 tailnet 주소로 붙으면 `NWListener` 쪽 연결이 `preparing`에 머물렀다(같은 주소의 Python HTTP 서버는 정상). 원인 조사 결과 utun으로 들어온 SYN에 핸드셰이크가 끝나지 않아 원격에서도 실패할 가능성이 높다고 보고, 통합 PR 위의 후속 PR에서 BSD 소켓 리스너로 바꿨다(5.1절).
