#!/bin/sh
# Rebuilds docs/assets/deck-sans.woff2, the font subset the GitHub Pages site uses.
# Run it after adding Hangul text to docs/ that the current subset lacks.
# Needs: pip install fonttools brotli, and PretendardVariable.woff2 from
# https://github.com/orioncactus/pretendard (SIL OFL 1.1). The subset is renamed
# "Deck Sans" because the license reserves the name for unmodified fonts.
set -eu
src="${1:?usage: scripts/site-font.sh path/to/PretendardVariable.woff2}"
cd "$(dirname "$0")/.."
chars=$(mktemp)
cat docs/index.html docs/assets/app.js docs/assets/style.css | python3 -c '
import sys
t = sys.stdin.read()
cs = set(t) | {chr(c) for c in range(0x20, 0x7f)} | set("·…→←▶◀✦“”‘’›−")
sys.stdout.write("".join(sorted(c for c in cs if ord(c) >= 0x20)))' > "$chars"
pyftsubset "$src" --text-file="$chars" --flavor=woff2 --layout-features='*' --output-file=docs/assets/deck-sans.woff2
python3 - <<'PY'
from fontTools.ttLib import TTFont
f = TTFont("docs/assets/deck-sans.woff2")
for r in f["name"].names:
    try:
        s = r.toUnicode()
    except Exception:
        continue
    if "Pretendard" in s:
        r.string = s.replace("Pretendard", "Deck Sans")
f.flavor = "woff2"
f.save("docs/assets/deck-sans.woff2")
PY
rm -f "$chars"
echo "wrote docs/assets/deck-sans.woff2"
