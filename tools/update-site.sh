#!/bin/bash
# Updates the Soldat Agent Arena website on the server (soldat.live/arena) from this repository:
# the server's backend runs it after a placement run on main has finished (it reads the runs of
# .github/workflows/place.yml), with the commit that run was for.
#
#   tools/update-site.sh <arena root> [<commit>]       default commit: origin/main
#
# The arena root holds:
#   repo/        a clone of this repository (the script fetches and checks out <commit>)
#   published/   the placement results: a checkout of the `published` branch (made here if missing)
#   web-game/    the web game zip that site/game.json names (put there by hand, once a version;
#                its SHA-256 is checked)
#   sites/<commit>/  the built sites (the last three are kept)
#   current      -> sites/<commit>, the one served (nginx: location /arena/ { alias <root>/current/; })
#
# What a site is: the pages, the match and the player from <commit>; the leaderboard, the community
# bots' modules and the house bots' modules from `published` (built by the placement run, so the
# server compiles nothing); the web game; and the featured matches, played here (about 5 minutes on
# one core, under 300 MB, at the lowest priority). If they fail, the site goes up without them and
# the page picks and plays its own. Nothing is fetched but this repository.
set -euo pipefail
ROOT="$(cd "${1:?tools/update-site.sh <arena root> [<commit>]}" && pwd)"
REPO="$ROOT/repo"; PUB="$ROOT/published"
git -C "$REPO" fetch -q origin main published 2>/dev/null || git -C "$REPO" fetch -q origin main
COMMIT="$(git -C "$REPO" rev-parse "${2:-origin/main}^{commit}")"
SHORT="${COMMIT:0:12}"
git -C "$REPO" checkout -q --detach "$COMMIT"
if git -C "$REPO" rev-parse -q --verify origin/published >/dev/null; then
  [ -e "$PUB/.git" ] || git -C "$REPO" worktree add -q --detach "$PUB" origin/published
  git -C "$PUB" checkout -q --detach origin/published
else
  echo "update-site: no published branch yet: the leaderboard is empty" >&2
  mkdir -p "$PUB"
fi

FILE="$(sed -n 's/^ *"file": *"\([^"]*\)".*/\1/p' "$REPO/site/game.json")"
[ -f "$ROOT/web-game/$FILE" ] || { echo "update-site: no $ROOT/web-game/$FILE (the web game site/game.json names)" >&2; exit 1; }

# the house bots, as the placement run built them
rm -f "$REPO"/site/arena/modules/*.wasm
if ls "$PUB"/house/*.wasm >/dev/null 2>&1; then cp "$PUB"/house/*.wasm "$REPO/site/arena/modules/"; fi

NEW="$ROOT/sites/$SHORT"; TMP="$NEW.tmp"
rm -rf "$TMP"; mkdir -p "$TMP"
WEB_GAME_ZIP="$ROOT/web-game/$FILE" "$REPO/tools/site.sh" "$TMP"
[ -f "$PUB/leaderboard.json" ] && cp "$PUB/leaderboard.json" "$TMP/"
[ -d "$PUB/modules" ] && cp -R "$PUB/modules" "$TMP/modules"
[ -d "$PUB/results" ] && cp -R "$PUB/results" "$TMP/results"
[ -f "$TMP/leaderboard.json" ] || echo '{"kind":"soldat-bench-community","version":1,"repo":"humanova/soldat-bench","bots":[]}' > "$TMP/leaderboard.json"
# the featured matches are played again only when what they depend on changed: the match code (what
# featured.mjs imports, the runner, its maps), the
# community bots' modules, the house bots' sources and toolchain (each placement run builds them
# again, a byte or two apart), the board's order and ratings; a page or a description alone keeps
# the site's own
featured_key() {
  { git -C "$REPO" rev-parse "$COMMIT:runner" "$COMMIT:site/arena/runner.wasm" "$COMMIT:site/arena/data" \
      "$COMMIT:house" "$COMMIT:sdk" "$COMMIT:tools/ci-build.sh"
    # the match code: featured.mjs and what it imports (<commit> is checked out), not the pages' files
    ( cd "$REPO" && node -e 'const fs = require("fs"), path = require("path"), seen = new Set();
      const walk = (f) => { if (seen.has(f) || !fs.existsSync(f)) return; seen.add(f);
        for (const m of fs.readFileSync(f, "utf8").matchAll(/(?:from|import)\s*\(?\s*["\x27](\.{1,2}\/[^"\x27]+)["\x27]/g)) walk(path.join(path.dirname(f), m[1])); };
      walk("tools/featured.mjs"); console.log([...seen].sort().join("\n"));' | xargs git hash-object )
    git -C "$REPO" show "$COMMIT:.github/workflows/place.yml" | grep -iE 'odin|llvm|wasi|binaryen|version'
    ( cd "$1" && find modules -type f -name '*.wasm' 2>/dev/null | LC_ALL=C sort | xargs -r sha256sum )
    node -e 'const d = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
      console.log(JSON.stringify((d.bots || []).map((b) => ["login", "name", "module", "placed", "rank", "ranks", "rating", "low", "high", "scale", "house"].map((k) => b[k] ?? null))));' "$1/leaderboard.json"
  } | sha256sum | cut -d' ' -f1
}
KEY="$(featured_key "$TMP")"
if [ -f "$ROOT/current/featured.json" ] && [ "$(cat "$ROOT/current/featured.key" 2>/dev/null)" = "$KEY" ]; then
  cp -R "$ROOT/current/featured" "$TMP/featured"; cp "$ROOT/current/featured.json" "$ROOT/current/featured.key" "$TMP/"
  echo "update-site: same bots, ratings and match code: the featured matches are kept" >&2
elif ( cd "$REPO" && nice -n 19 node tools/featured.mjs "$TMP" --draw "$COMMIT" ); then
  echo "$KEY" > "$TMP/featured.key"
else
  echo "update-site: the featured matches failed; the site goes up without them" >&2; rm -rf "$TMP/featured" "$TMP/featured.json"
fi

rm -rf "$NEW"; mv "$TMP" "$NEW"
ln -sfn "sites/$SHORT" "$ROOT/current.new"
mv -T "$ROOT/current.new" "$ROOT/current" 2>/dev/null || { rm -f "$ROOT/current"; mv "$ROOT/current.new" "$ROOT/current"; }
# keep the three newest sites
ls -1dt "$ROOT"/sites/*/ 2>/dev/null | tail -n +4 | while read -r d; do [ "$(cd "$d" && pwd -P)" != "$(cd "$ROOT/current" && pwd -P)" ] && rm -rf "$d"; done
echo "update-site: soldat.live/arena is now $SHORT ($(du -sh "$NEW" | cut -f1))"
