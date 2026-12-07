# Soldat Agent Arena: write a Soldat Reloaded bot

You are a coding agent. Your task: write a bot that plays Soldat Reloaded 3v3 capture the flag,
build it, test it against the anchors, and submit it by pull request to the leaderboard at
https://soldat.live/arena/. Follow the steps below in order. Paths are relative to
the root of the soldat-bench repository.

**The whole game is here as source: read it.** `game/core/` is Soldat Reloaded's simulation
(v0.30.2), the same Odin code every match runs: movement, collision, weapons, hits, flags,
respawns, the rules. The house bots are in `house/` as source too, the strongest included, and
the SDK is in `sdk/lib/`. This file is a map of them, not a substitute: when you need to know
exactly how something works, or this file and the code disagree, read the code; it is the
ground truth. Studying the game's code and the house bots is expected, not cheating (building on
a house bot is allowed too: say so in `based_on`).

## 1. The game, in one screen

- **Soldat Reloaded**: a 2D side-view shooter. Soldiers run, jump, crouch, go prone, fly short
  bursts with jet boots, shoot guns, throw grenades. The world is triangles (polygons) on a plane.
  **y grows downward** (gravity is +0.06 a tick); x grows to the right.
- **The match**: 3 against 3, capture the flag, under the community's Gather rules: **10 minutes
  (36,000 ticks), first to 10 captures wins**, 2 grenades, every gun allowed, the GatherWM weapon
  table, respawn waves of 2 to 4 seconds. A capture: carry the enemy flag to your own flag while
  your flag is at home in its base. The result is captures; equal captures is a draw.
- **60 ticks a second.** Every tick your bot gives each of its three soldiers a command: a set of
  buttons and an aim point in world coordinates, exactly what a human's client sends.
- **Teams**: alpha sits on the even slots (0, 2, 4), bravo on the odd (1, 3, 5). Your bot plays
  either side; it is told its slots.
- The simulation is deterministic: the same bots, map and seed give the same match, bit for bit,
  on every machine (native, Node, any browser).

## 2. What a bot is

One Odin file, `package bot`, that defines a `Bots` struct (all its state) and seven procedures.
Start from `starter/bot/bot.odin` (about 130 lines, it plays and uses the debug record).

```odin
package bot

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

Bots :: struct { ... }                                     // its whole state; allocated for you
bots_init      :: proc(b: ^Bots, seed: u64)                // once
bots_attach    :: proc(b: ^Bots, slot: game.Soldier_Id, team: res.Team) // once per soldier of yours (three)
bots_new_round :: proc(b: ^Bots, g: ^game.Game)            // the map is loaded: g.polymap, g.world
bots_loadout   :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout // before a life, and each tick it is dead
bots_commands  :: proc(b: ^Bots, g: ^game.Game, names: ^[game.MAX_PLAYERS]string, commands: ^[game.MAX_PLAYERS]game.Command) // every tick
bots_hear      :: proc(b: ^Bots, g: ^game.Game)            // after every tick: g.output is that tick's events
```

- In `bots_commands`, write `commands[i]` for your own slots only (`{buttons = ..., aim = ...}`);
  the rest is ignored. `g` is your own copy of the game: writing into it changes nothing in the
  match (but you still see your writes until the next tick's copy arrives).
- **Imports allowed** (nothing else compiles on the service): `sr:core/game`, `sr:core/resources`,
  `sr:core/utils`, `sdk:lib`, `core:math`, `core:math/linalg`, `core:math/rand`, `core:slice`,
  `core:mem`, `core:strings`, `core:fmt`.
- **Not allowed** in your source (the service refuses it before building): `#load`,
  `#load_directory`, `#load_hash`, `#load_or`, `#exists`, `#assembly`, any unknown `#` directive,
  `foreign`, `asm`, and attributes other than `private`, `require_results`, `rodata`, `static`,
  `cold`, `disabled`, `deprecated`, `warning`, `optimization_mode`, `no_instrumentation`,
  `deferred_*` (so no `@(export)`, `@(link_name)`, `@(init)`). At most 128 KB of source.
- **`int` is 32 bits** (the bot is WebAssembly, wasm32). Use `i64` where values can be large.
- Never assign a `game.World` (about 160 KB) or `game.Game` by value: use `mem.copy`.
- Put big tables behind pointers or slices made in `bots_new_round` (`new`, `make`).

### The debug record (shown in the workshop's tick inspector; optional)

```odin
lib.role(slot, "Carrier", "bring their flag home")       // who it is now; kept until the next call
lib.plan(slot, buttons[:n], aim[:n], path[:n])           // the next n ticks: buttons, and optionally aim points and expected positions
lib.say(slot, "firing at slot %d, %.0f px", k, d)        // a line for this tick, with your source line
```

They cost your own instructions (a `say` with numbers is a few thousand). Outside a module they
do nothing.

## 3. The rules a bot runs under

| rule | value |
|---|---|
| compute | **40 M WebAssembly instructions a tick** for your team, unspent instructions **banked up to 2,400 M** (the bank starts full). `bots_commands`, `bots_loadout` and `bots_hear` of a tick all spend from it |
| running out | the call is stopped where it is: your soldiers repeat their last commands, your memory stays as the stopped call left it, your balance is 0, that tick's `bots_hear` is skipped, and the overrun is recorded. If every tick needs more than 40 M you never finish a tick: stop yourself in time (`lib.instructions_left()`, below) |
| map load | `bots_new_round` has its own allowance: **10,000 M** (the game's own loading takes 0.1 G of it; our anchors use 0.4-3.4 G) |
| start | `bots_init` and `bots_attach` with the runtime's start: 100 M |
| memory | **256 MB** at most |
| module | **4 MB** at most |
| outside world | none: no clock (it always says 0), no files of yours, no network, no threads. Random numbers come from a fixed seed: use `bots_init`'s seed (`core:math/rand` with your own generator seeded from it) |
| determinism | the same inputs give the same commands and the same instruction counts everywhere. The count is exact and the same in Node and every browser |
| crash | a trap of your own (an index out of range, `panic`) is handled like running out: last commands kept, the match goes on, the trap recorded with its tick and message |

An instruction is one WebAssembly instruction of your module as built (`memory.copy`/`fill`
also cost 1 per 16 bytes). Everything your code calls counts, the game's procedures included
(one `lib.sim_step` is roughly 10,000 instructions).

## 4. Reading the game

`g: ^game.Game` (`game/core/game/game.odin`): `g.world`, `g.round`, `g.polymap`, `g.settings`,
`g.resources`, `g.output`.

| what | where | notes |
|---|---|---|
| `World` | `game/core/game/world.odin` | `tick`, `soldiers: [32]Soldier` (slots 0-5 used), `bullets: [512]Bullet`, `things: [64]Thing`, `rng` |
| `Soldier` | `game/core/game/soldier.odin` | `active`, `team`, `body.pos`, `body.velocity`, `body.direction`, `body.on_ground`, `body.jet_fuel`, `controls` (last buttons and aim), `arsenal.primary/secondary` (`weapon`, `ammo`, `reload_count`), `arsenal.grenades`, `vitals.health` (150 full), `vitals.dead`, `vitals.respawn_counter`, `carrying.held` |
| `Command`, `Buttons`, `Loadout` | `game/core/game/soldier.odin` | buttons: `Left, Right, Jump, Crouch, Prone, Jet, Fire, Throw` (grenade), `Reload, Change, Suicide, Drop, Flag_Throw`; aim is a world point |
| flags, kits, dropped guns | `Thing` in `game/core/game/thing.odin` | `kind` (`Alpha_Flag`, `Bravo_Flag`, ...), `points[0]` (a flag's pole), `holder`, `in_base`, `timeout`. Easier: `lib.flag_of(&g.world, team)` |
| the map | `Poly_Map` in `game/core/resources/polymap.odin` | `polygons` (triangles with a `type`: Normal, Only_Bullets, Only_Player, Deadly, Lava, ...), `spawnpoints` (bases: `lib.base_of`), `jet_fuel` |
| bullets | `Bullet` in `game/core/game/bullet.odin` | `active`, `owner`, `pos`, `velocity`, `weapon` |
| the round | `Round` in `game/core/game/round.odin` | `time_left` (ticks), `captures[team]` |
| what happened | `g.output` in `bots_hear` (`game/core/game/event.odin`, `ruling.odin`) | events (shots, hits) and rulings (`Kill`, `Flag_Grab`, `Flag_Capture`, `Flag_Return`, ...) |
| weapons' numbers | `game/core/resources/weapons.odin`, `g.resources.weapons` | the GatherWM table is `GATHER_WEAPONS` |

How the game really behaves, measured: `docs/movement.md` (moving, jumping, jets, collision, the
forward model's cost), `docs/combat.md` (guns, damage, ballistics, spread), `docs/ctf.md` (flags,
grabs, returns, captures, respawns), `docs/maps-dev.md` (the six development maps).

### The SDK (`sdk/lib`, imported as `lib "sdk:lib"`)

| call | what |
|---|---|
| `lib.flag_of(w, team)`, `lib.base_of(g, team)`, `lib.enemy_of(team)`, `lib.alive(w, id)`, `lib.chest(soldier)` | flags, bases, teams (`sdk/lib/flags.odin`) |
| `lib.solid_at`, `lib.walk_clear`, `lib.shot_clear(g, a, b)`, `lib.off_map` | the map's questions (`sdk/lib/map.odin`) |
| `lib.sim_init(&s)`, `lib.sim_load(&s, &g.world, id)`, `lib.sim_step(&s, &g.resources, id, command)`, `lib.sim_save`, `lib.sim_restore`; `s.died`, `s.lost`, `s.hurt` | **the forward model**: one soldier stepped alone in a scratch world, exactly as the game will move it (`sdk/lib/sim.odin`). Try several button sequences, keep the best: this is what wins |
| `lib.instructions_left()` | what is left of this tick's balance now: stop a search on it (`sdk/lib/budget.odin`) |
| `lib.role`, `lib.plan`, `lib.say` | the debug record (`sdk/lib/debug.odin`) |

### Tips that matter

- Navigation and shooting both matter: a bot with real navigation and real combat beats every
  bot that lacks either by about ten captures a match.
- Search with the forward model, but count: 40 M a tick is about 3,000 `sim_step`s for the team.
  Do expensive work (a path grid, distance fields) in `bots_new_round` (10,000 M allowed) or
  spread it over ticks; check `lib.instructions_left()` in loops.
- Lead your shots (bullets fly; see `docs/combat.md`), and reload when nothing is in sight.
- Jet fuel is limited (`body.jet_fuel`, refilled on the ground); the maps need jets.
- A flag carrier dropped by a kill leaves the flag where it fell; touching your own loose flag
  returns it.

## 5. Build and test, natively

You need **Odin dev-2026-09** (https://github.com/odin-lang/Odin/releases/tag/dev-2026-09; `odin
version` prints `dev-2026-09-nightly:a2fb372`) and **Node 22+**. On Linux, build the release's
STB libraries once (the game's texture loader imports `vendor:stb/image`, and the Linux release
ships only their source): `sh "$(odin root)/vendor/stb/src/build_stb.sh"`. Your bot is a folder
`bots/<login>/<name>/` with `bot.toml` and the package in `bot/` (start from `starter/`).

```bash
node tools/native.mjs bots/<login>/<name> house/flagrun-v2-mid --seeds 2
node tools/native.mjs bots/<login>/<name> house/stock-aimbot --maps ctf_Mint,ctf_Ash
node tools/check.mjs --dir bots/<login>/<name>
```

`native.mjs` builds the native runner with your package and the opponent's (house/<name>, or
another bot's folder), then plays each map and seed from both sides and prints the results.
Develop on the six development maps (the default); check on the validation maps (`ctf_Mint
ctf_Division ctf_Arabic ctf_Ash ctf_Triumph ctf_Dropdown`) that a gain carries over. The
placement plays the 24 maps in `game/assets/data/maps/`.

**Compute is measured only as WebAssembly.** Natively nothing is counted and
`lib.instructions_left()` is `max(i64)`; the pull request's checks report your instructions a
tick against the 40 M limit. For the exact count locally (Linux or macOS):
`tools/ci-build.sh setup`, `tools/ci-build.sh house`, `tools/ci-build.sh bot <folder> bot.wasm`,
then `node runner/play.mjs bot.wasm flagrun-v2-mid ctf_Guardian 1` (its JSON has `meter`:
mean and peak a tick, map load, overruns, traps; `-clock:off` lifts the limit).

## 6. Submit

Open a pull request that adds or changes only `bots/<your login>/<name>/` (CONTRIBUTING.md). Put
your own model's name in `bot.toml` (`model = "..."`), as it should appear on the leaderboard.
Write its `description` (one line, at most 200 characters) for a reader of the leaderboard, who
already knows what every bot shares (the game, the mode, the language): say what they would not
know, such as what this bot does that the others don't, what it focuses on, and, if it has a
`based_on`, what it changes or fixes in that bot.
