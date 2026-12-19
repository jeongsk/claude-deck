# claude-deck 설치·설정 절차

이 문서의 단계는 모두 **주인님이 직접 하거나 승인한 뒤에** 진행합니다. 저장소의 코드·테스트는 이 Mac의 설정을 바꾸지 않습니다.

`<…>`는 자리 표시자입니다. 실제 키·토큰·도메인은 커밋하지 마세요.

## 0. 준비

- Xcode 26 이상, XcodeGen(`brew install xcodegen`)
- 서명용 팀 ID: `Apps/Local.xcconfig`를 만들고 한 줄 적습니다(이 파일은 .gitignore 대상).
  ```
  DEVELOPMENT_TEAM = <팀 ID>
  ```
- 프로젝트 만들기: `cd Apps && xcodegen generate` → `ClaudeDeck.xcodeproj`

## 1. Mac 에이전트 (각 Mac)

1. Xcode에서 `ClaudeDeckAgent` 스킴을 Release로 빌드해 `/Applications`에 복사하고 실행합니다. 메뉴 막대에 격자 아이콘이 생깁니다.
2. 처음 실행하면 `~/Library/Application Support/ClaudeDeck/`에 다음 파일이 생깁니다(모두 0600).
   - `config.json`: 에이전트 ID, 포트, 웹훅 토큰
   - `buttons.json`: 예시 버튼 4개
   - `devices.json`: 페어링한 iPhone의 공개키(페어링 후)
3. 메뉴에 "Tailscale 100.x.x.x:8787"이 보이면 정상입니다. 안 보이면 Tailscale이 켜져 있는지 확인하세요.
4. 단축키 버튼을 쓰려면 메뉴의 "손쉬운 사용 권한 요청…" → 시스템 설정 → 개인정보 보호 및 보안 → 손쉬운 사용에서 Claude Deck Agent를 켭니다.
5. 로그인 시 자동 실행(승인 필요): 시스템 설정 → 일반 → 로그인 항목 → `+` → Claude Deck Agent.
6. macOS 방화벽(시스템 설정 → 네트워크 → 방화벽)이 켜져 있으면 처음 실행할 때 "들어오는 네트워크 연결을 허용하겠습니까?"가 뜹니다. **허용**을 누르세요. 놓쳤으면 방화벽 → 옵션에서 Claude Deck Agent를 "들어오는 연결 허용"으로 둡니다. 앱을 다시 빌드해 서명이 바뀌면 다시 물을 수 있습니다.
7. 포트를 바꾸려면 앱을 끄고 `config.json`의 `wsPort`(8787), `webhookPort`(8786), `tunnel.port`(8788)를 고친 뒤 다시 켭니다.

개발용 헤드리스 실행: `swift run deck-agent --pair --dry-run` (`--dry-run`이면 버튼을 실제로 실행하지 않고 로그만 남깁니다).

## 2. CodeIsland 웹훅 켜기 (CodeIsland가 도는 Mac, 승인 필요)

CodeIsland 훅이나 `~/.claude/settings.json`은 건드리지 않습니다. CodeIsland 앱 설정 하나만 바꿉니다.

1. 그 Mac에도 1번의 에이전트를 실행합니다(웹훅이 127.0.0.1을 벗어나지 않게).
2. 에이전트 메뉴 → "웹훅 URL 복사". 형태: `http://127.0.0.1:8786/hook/<토큰>`
3. CodeIsland → 설정 → Behavior → Webhook
   - 켜기
   - URL: 복사한 값 붙여 넣기
   - 이벤트 필터: 비워 두거나 `SessionStart,UserPromptSubmit,Notification,PermissionRequest,PreCompact,PostCompact,Stop,SessionEnd`
4. Claude Code에서 아무 프롬프트나 보내고, 에이전트 메뉴의 "마지막 웹훅" 시각이 바뀌는지 봅니다.

### 실제 웹훅 본문 1건 캡처 (선택, 권장)

테스트 픽스처는 CodeIsland 소스에서 유도한 것이라 실측 본문과 다를 수 있습니다. 한 번만 확인하면 좋습니다.

```sh
nc -l 127.0.0.1 9999 > /tmp/codeisland-webhook-sample.txt
```
1. 위 명령을 켜 둔 채 CodeIsland 웹훅 URL을 잠시 `http://127.0.0.1:9999/capture`로 바꿉니다.
2. Claude Code에 프롬프트를 하나 보냅니다(nc는 첫 요청 하나를 받고 끝납니다).
3. 웹훅 URL을 에이전트 주소로 되돌립니다.
4. 파일에서 프롬프트·경로·호스트 이름 같은 개인 정보를 지운 뒤 공유해 주시면 픽스처(`Tests/DeckAgentCoreTests/Fixtures/codeisland/`)에 추가합니다. 특히 원격 호스트 이벤트의 `raw._remote_host_name` 유무를 확인하고 싶습니다.

## 3. iPhone 앱 설치 (승인 필요)

1. iPhone에서 Tailscale 앱을 켜고 같은 tailnet에 로그인합니다.
2. Xcode에서 `ClaudeDeck` 스킴, 대상 기기 iPhone → Run(개발자 서명). 또는 Archive → TestFlight 내부 테스트.
3. 처음 실행 시 카메라·로컬 네트워크 권한을 허용합니다.

## 4. 페어링 (Mac마다 한 번)

1. Mac 메뉴 → "iPhone 연결…" → QR 표시(5분, 1회용).
2. iPhone 앱 `+` → QR 스캔(또는 시스템 카메라로 찍어 링크 열기, 또는 "링크 복사"한 값을 붙여 넣기) → 페어링.
3. Mac 메뉴의 iPhone 목록에 기기가 나타나고, 앱에서 경로 배지가 "Tailscale"이 되면 끝입니다.
4. 해제: Mac 메뉴의 기기 옆 `−`. iPhone 앱에서는 Mac 화면 → 톱니 → 이 Mac 삭제.

## 5. 버튼 편집

`~/Library/Application Support/ClaudeDeck/buttons.json`을 편집하면 15초 안에 다시 읽고 연결된 iPhone에 반영합니다. 형식은 `docs/DESIGN.md` 6절을 보세요.

- 파일 권한은 0600을 유지하세요. 그룹·전체 쓰기 가능하면 읽지 않습니다(`chmod 600 buttons.json`).
- `command`는 셸 없이 실행합니다. 셸 기능이 필요하면 `"executable": "/bin/zsh", "arguments": ["-lc", "…"]`처럼 직접 적습니다.

## 6. 맥미니 이벤트를 받으려면

조사 결과 맥미니는 CodeIsland의 **SSH 원격 호스트**이고, 11/24부터 터널이 끊겨 맥미니의 훅 이벤트가 버려지고 있습니다. 이번 작업에서는 그대로 두었습니다. 받으려면 다음이 필요합니다.

- **(추천) 섬 Mac에서 원격 연결을 다시 잇기**: 섬 Mac(MacBook Pro로 추정)의 CodeIsland → 설정 → Remote에서 맥미니 호스트를 다시 연결합니다. 그러면 맥미니 이벤트가 섬의 웹훅을 거쳐 섬 Mac 에이전트로 오고, 앱에서는 섬 Mac 카드 안에 `macmini` 호스트 묶음으로 보입니다. 섬 Mac이 깨어 있고 SSH 터널이 살아 있어야 합니다.
- 맥미니 자체의 버튼 그리드는 맥미니에 에이전트를 따로 실행해 페어링하면 됩니다(세션 카드 없이 버튼만).
- (대안) 맥미니를 섬으로 바꾸는 방법은 기존 원격 훅과의 공존을 시험해야 해서 이번 범위에서 제외했습니다.

## 7. Cloudflare Tunnel 대체 경로 (선택, 승인 필요)

Tailscale을 쓸 수 없을 때를 위한 경로입니다. 아래 명령은 **실행하지 않았습니다**.

### 7.1 Cloudflare Zero Trust (대시보드)

1. Access → Service Auth → Service Tokens → Create: 이름 `claude-deck-iphone`. Client ID와 Client Secret을 복사해 둡니다(Secret은 한 번만 보입니다).
2. Access → Applications → Add → Self-hosted
   - 도메인: `deck-<mac>.<도메인>`
   - 정책: Action **Service Auth**, Include **Service Token = claude-deck-iphone**. 다른 정책은 두지 않습니다.
   - 저장 후 개요의 **Application Audience (AUD) Tag**와 팀 이름(`<team>.cloudflareaccess.com`의 `<team>`)을 적어 둡니다.

### 7.2 cloudflared (해당 Mac)

```sh
brew install cloudflared
cloudflared tunnel login                       # 브라우저에서 도메인 선택
cloudflared tunnel create claude-deck-<mac>    # ~/.cloudflared/<TUNNEL-UUID>.json 생성
cloudflared tunnel route dns claude-deck-<mac> deck-<mac>.<도메인>
```

`~/.cloudflared/config.yml`:

```yaml
tunnel: <TUNNEL-UUID>
credentials-file: /Users/<사용자>/.cloudflared/<TUNNEL-UUID>.json
ingress:
  - hostname: deck-<mac>.<도메인>
    service: http://127.0.0.1:8788
    originRequest:
      access:            # cloudflared가 Access JWT를 검증하고 통과한 요청만 넘김
        required: true
        teamName: <team>
        audTag:
          - <AUD 태그>
  - service: http_status:404
```

확인 후 상시 실행(LaunchAgent 등록):

```sh
cloudflared tunnel run claude-deck-<mac>     # 먼저 전경에서 확인
cloudflared service install                  # ~/Library/LaunchAgents에 등록
```

### 7.3 에이전트 설정

`config.json`(앱 종료 후 편집, 권한 0600 유지):

```json
"tunnel": { "enabled": true, "port": 8788, "hostname": "deck-<mac>.<도메인>" }
```

앱을 다시 켜면 메뉴에 "터널 127.0.0.1:8788 → deck-<mac>.<도메인>"이 보입니다.

### 7.4 iPhone

- 이미 페어링한 Mac은 터널 주소를 모르므로 **한 번 다시 페어링**합니다(새 QR에 `cf=`가 들어감).
- 페어링 화면이나 Mac 화면 → 톱니에서 서비스 토큰(Client ID/Secret)을 넣습니다. 이 값은 iPhone Keychain에만 저장됩니다.
- 확인: iPhone에서 Tailscale VPN을 끄고 앱을 열면 경로 배지가 "Cloudflare"가 됩니다. 다시 켜면 1분 안에 "Tailscale"로 돌아옵니다.

## 8. 문제 해결

| 증상 | 확인 |
|---|---|
| 앱이 계속 "오프라인" | iPhone Tailscale 켜짐, Mac 메뉴에 Tailscale 주소 표시, `config.json`의 `wsPort`가 다른 앱과 겹치지 않는지. 아래 "tailnet 경로 점검" |
| "다시 페어링 필요" | Mac에서 기기를 해제했거나 iPhone 키가 없어짐 → 다시 페어링 |
| 세션이 안 보임 | CodeIsland 웹훅 켜짐·URL 일치, 메뉴의 "마지막 웹훅" 시각 |
| 승인 요청이 안 사라짐 | 웹훅에 승인 완료 신호가 없어 다음 이벤트가 올 때까지 남습니다(10분 뒤 흐리게 표시). DESIGN 4.3절 |
| 단축키 버튼 실패 | 손쉬운 사용 권한 |

### tailnet 경로 점검 (처음 한 번 권장)

WebSocket 리스너는 BSD 소켓으로 돕니다(DESIGN 5.1절, Q6). 처음 구현한 Network.framework 리스너는 tailnet 주소로 들어온 연결을 `preparing`에서 끝내지 못했습니다. 지금 리스너는 같은 Mac에서 자기 tailnet 주소로 붙는 연결(utun 경유)에서 `101`과 `hello`를 돌려주는 것까지 확인했습니다. **다른 tailnet 기기**에서 한 번 더 확인해 주세요.

```sh
# Mac A: 에이전트 실행 중 (메뉴에 "Tailscale 100.x.x.x:8787" 표시)
# 다른 tailnet 기기에서 (zsh·bash):
curl -s -i -m 5 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' http://<Mac A의 tailnet 주소>:8787/ws | grep -a -o -E 'HTTP/1\.1 [0-9]{3} [A-Za-z ]+|"type":"hello"'
```

정상이면 약 5초 뒤(연결이 열린 채라 `-m 5`에서 끝남) 두 줄이 나옵니다.

```
HTTP/1.1 101 Switching Protocols
"type":"hello"
```

| 결과 | 뜻 |
|---|---|
| 두 줄 | 정상 |
| `HTTP/1.1 400 Bad Request` | 업그레이드 헤더가 빠짐(명령을 다시 복사) |
| 아무것도 없음 | 대개 Mac A의 macOS 방화벽입니다(1절 6번). 허용하지 않은 앱은 TCP 연결은 맺어지지만 앱에 전달되지 않아 `nc -z`는 성공하고 응답만 없습니다. 루프백(127.0.0.1)은 방화벽 대상이 아니라 그쪽 테스트로는 드러나지 않습니다. 방화벽을 허용했는데도 그대로면 에이전트·Tailscale이 켜져 있는지 확인 |
