#!/bin/zsh
# End-to-end check on the iOS simulator against a headless agent on this Mac.
#
# - Starts deck-agent with a throwaway config dir, loopback "Tailscale" listener,
#   free ports, and --dry-run (buttons are logged, never performed).
# - Runs the ClaudeDeck UI test, which pairs, receives fake CodeIsland webhooks
#   and presses a button.
# Touches nothing outside a temp dir and the simulator.
# The app is ad-hoc signed ("-"): unsigned simulator builds cannot use the Keychain.
set -euo pipefail

ROOT=${0:A:h:h}
SIM=${SIM:-"iPhone 18 Pro"}
WORK=$(mktemp -d /tmp/claude-deck-e2e.XXXXXX)
DIR="$WORK/agent"
mkdir -p "$DIR"

cd "$ROOT"
swift build --product deck-agent >/dev/null

# Free ports: write a config with port 0 everywhere before the first start.
cat > "$DIR/config.json" <<EOF
{"agentId":"e2e-agent","agentName":"E2E Mac","wsPort":0,"webhookPort":0,
 "webhookToken":"$(openssl rand -hex 24)","acceptSources":["claude"],
 "tunnel":{"enabled":false,"port":0}}
EOF
chmod 600 "$DIR/config.json"

.build/debug/deck-agent --dir "$DIR" --bind 127.0.0.1 --allow-loopback --dry-run --pair > "$WORK/agent.log" 2>&1 &
AGENT=$!
trap 'kill $AGENT 2>/dev/null || true' EXIT

for _ in {1..50}; do grep -q '^claudedeck://' "$WORK/agent.log" 2>/dev/null && break; sleep 0.2; done
LINK=$(grep '^claudedeck://' "$WORK/agent.log" | head -1)
PORT=$(sed -n 's/^webhook: listening on 127.0.0.1:\([0-9]*\).*/\1/p' "$WORK/agent.log")
TOKEN=$(/usr/bin/plutil -extract webhookToken raw "$DIR/config.json")
[[ -n "$LINK" && -n "$PORT" ]] || { cat "$WORK/agent.log"; exit 1; }

cd Apps
xcodegen generate >/dev/null
TEST_RUNNER_DECK_PAIR_LINK="$LINK" \
TEST_RUNNER_DECK_WEBHOOK="http://127.0.0.1:$PORT/hook/$TOKEN" \
xcodebuild test -project ClaudeDeck.xcodeproj -scheme ClaudeDeck \
  -destination "platform=iOS Simulator,name=$SIM" \
  -derivedDataPath "$WORK/dd" -resultBundlePath "$WORK/result.xcresult" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= 2>&1 | grep -E 'Test Case|error:|TEST (SUCCEEDED|FAILED)'

echo "agent log:     $WORK/agent.log"
echo "result bundle: $WORK/result.xcresult"
