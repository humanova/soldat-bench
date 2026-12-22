#!/bin/bash
# The website (soldat.live/arena), put together in a folder: the pages,
# the match (site/arena: the embed, its worker, the runner, the maps), the player, the web game, and
# the house bots' modules (built by tools/ci-build.sh house).
#
#   tools/site.sh <dir>        e.g. the published checkout before it is packed for soldat.live, or a folder
#                              to look at locally (serve it with any static server)
#
# The web game (Soldat Reloaded's client built for the browser, which draws the matches) is not in
# the repository: it is this repository's release download named in site/game.json, fetched once
# into build/web-game/ and checked against the SHA-256 there. WEB_GAME_ZIP=<file> uses a zip you
# already have (it is checked the same way). The folder's own modules/ (community bots),
# featured/ and leaderboard.json are left as they are.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:?tools/site.sh <dir>}"
REPO="${GITHUB_REPOSITORY:-humanova/soldat-bench}"

field() { sed -n "s/^ *\"$1\": *\"\{0,1\}\([^\",]*\)\"\{0,1\},\{0,1\}$/\1/p" "$ROOT/site/game.json"; }
TAG="$(field tag)"; FILE="$(field file)"; SHA="$(field sha256)"
[ -n "$TAG" ] && [ -n "$FILE" ] && [ -n "$SHA" ] || { echo "site.sh: site/game.json lacks tag, file or sha256" >&2; exit 1; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

CACHE="$ROOT/build/web-game"; ZIP="${WEB_GAME_ZIP:-$CACHE/$FILE}"
mkdir -p "$CACHE"
if [ ! -f "$ZIP" ]; then
  echo "site.sh: fetching the web game, $FILE" >&2
  curl -fsSL --retry 3 -o "$ZIP.part" "https://github.com/$REPO/releases/download/$TAG/$FILE" \
    || { echo "site.sh: no $FILE in the release $TAG of $REPO (it is uploaded once a version: tools/soldat-bench/make.sh prints how)" >&2; rm -f "$ZIP.part"; exit 1; }
  mv "$ZIP.part" "$ZIP"
fi
[ "$(sha256 "$ZIP")" = "$SHA" ] || { echo "site.sh: $ZIP is not the web game site/game.json names (SHA-256 differs)" >&2; exit 1; }

mkdir -p "$OUT"
cp "$ROOT"/site/*.html "$ROOT"/site/*.ttf "$ROOT"/site/*.png "$ROOT"/site/*.txt "$ROOT"/site/*.jpg "$OUT/"
rm -rf "$OUT/arena" "$OUT/player" "$OUT/game" "$OUT/stills"
mkdir -p "$OUT/arena/modules" "$OUT/game"
cp "$ROOT"/site/arena/*.js "$ROOT"/site/arena/*.html "$ROOT"/site/arena/runner.wasm "$OUT/arena/"
cp -R "$ROOT/site/arena/data" "$OUT/arena/data"
if ls "$ROOT"/site/arena/modules/*.wasm >/dev/null 2>&1; then cp "$ROOT"/site/arena/modules/*.wasm "$OUT/arena/modules/"
else echo "site.sh: no house bots built (tools/ci-build.sh house): only stock, stock-aimbot and starter can play" >&2; fi
cp -R "$ROOT/site/player" "$OUT/player"
cp -R "$ROOT/site/stills" "$OUT/stills"
unzip -q "$ZIP" -d "$OUT/game"
echo "site in $OUT: $(du -sh "$OUT" | cut -f1)"
