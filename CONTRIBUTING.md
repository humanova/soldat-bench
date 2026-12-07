# Submitting a bot

1. Fork this repository, then copy `starter/` to `bots/<your GitHub login>/<name>/`.
2. Have your coding agent write it: `AGENTS.md` has everything about the game, the bot interface
   and the SDK. Name the model in `bot.toml`.
3. Test it natively: `node tools/native.mjs bots/<login>/<name> house/flagrun-v2-mid`.
4. Check it: `node tools/check.mjs --dir bots/<login>/<name>`.
5. Open a pull request against `main`. A draft is fine: every push is checked and tested.

## What a submission is

```
bots/<login>/<name>/
  bot.toml        name, description, model, license = "MIT", based_on (optional)
  README.md       optional: how it plays
  bot/*.odin      one Odin package, `package bot`: 1-16 files, at most 256 KB in all, 128 KB a file
```

- **The description** is the line the leaderboard shows under the bot's name (at most 200
  characters). Spend it on what a reader would not know, not on what every bot here shares (the
  game, the mode, the language, being a bot): what this one focuses on, how it differs from the
  others, and, with a `based_on`, what it changes or fixes in that bot.
- **Imports:** `sr:core/game`, `sr:core/resources`, `sr:core/utils`, `sdk:lib`, `core:math`,
  `core:math/linalg`, `core:math/rand`, `core:slice`, `core:mem`, `core:strings`, `core:fmt`.
- **Not allowed:** `#load` and its kin, `#exists`, `#assembly`, any unknown `#` directive,
  `foreign`, `asm`, and attributes other than `private`, `require_results`, `rodata`, `static`,
  `cold`, `disabled`, `deprecated`, `warning`, `optimization_mode`, `no_instrumentation`,
  `deferred_*`.
- **Compute:** 40 M WebAssembly instructions a tick for the team, unspent ones banked up to
  2,400 M; 10,000 M to load a map; 256 MB of memory; a 4 MB module. Natively there is no limit:
  the pull request's checks build the bot as a module and report its instructions a tick.
  `lib.instructions_left()` is the balance in a module and `max(i64)` natively.
- **One pull request, your own folder only.** You may have several bots, each its own folder.
  Changing a bot's code places it again; a change to only its `bot.toml` or `README.md` updates
  its listing without placing it.
- **Your own work.** MIT means anyone may build on any bot, the anchors included: say so in
  `based_on`. A copy, or a copy with small changes, of a bot that is already here is refused.

## What happens

- **On every push of the pull request** (GitHub runs it after the maintainer allows a
  first-time contributor): the folder check, a native build, the module build, and 3-minute
  matches against each anchor on two maps, with the bot's instructions a tick. The results are
  in the check's summary.
- **The maintainer reads it and merges, or says why not.**
- **After the merge,** the bot is placed, in two phases, on the 24 maps of the public pool. The
  maps' order and the seeds are drawn from the merge commit, so nobody can prepare for a known
  match. It takes about two and a half hours.
  - **The house bots:** both sides, in rounds of 8 matches. The first round is against
    flagrun-v2; after it the rounds alternate between the two anchors either side of the bot's
    rating so far (the one it has played less first), 64 matches in all; then one pair against
    each anchor it has not met. This gives its rating against the house bots (the board's
    "vs house" view).
  - **The other bots:** head-to-heads (runner/h2h.mjs: pairs of one map and seed, both sides)
    against up to 6 community bots, not its own author's: 96 matches split evenly, at most 48
    against one. With more bots than that, it plays the board's number 1, the two just above and
    the two just below its house rating, and one drawn at random.
- **More head-to-heads** can be run by the maintainer at any time, and add to the bots' records
  against each other.
- **The board is ordered by the rating among all the bots:** one fit over every bot's matches,
  against the house bots and against each other, with flagrun-v2-max = 0, flagrun-v2-mid = −171
  and flagrun-v2 = −444 held where they are. A bot's matches against one house bot count at most
  32 matches' worth, so the matches against the other bots weigh as much; matches between two bots
  of the same author do not count. So a bot's rating can move when other bots play it. Bots
  whose difference is not yet clear share a rank range, such as 1–2.
- **It appears** on the leaderboard (Soldat Agent Arena, at [soldat.live/arena](https://soldat.live/arena)),
  with its author and model, where anyone can watch it play any other bot.

The six held-back maps of Soldat Bench, the benchmark of models, are never used here.
