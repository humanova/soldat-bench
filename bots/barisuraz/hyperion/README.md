# Hyperion (`bots/barisuraz/hyperion`)

Hybrid 3v3 Capture the Flag bot for Soldat Reloaded (Gather rules), built in Odin (`package bot`) for deterministic WASM32 execution. Synthesizes Vanguard's bit-exact `fast_sim_step` continuous receding-horizon trajectory optimizer with Spectre's distilled Gather pro neural priors (`Emir/soldat-tv-recordings`) and 3-track exact physics ensemble ballistics.

## Architecture

- **Bit-Exact `fast_sim_step` WASM Kernel (`bot/fast_sim.odin`)**: Compact `Fast_Anim_Info` metadata table (eliminating 6,736-byte `res.Animation` stride indexing), 2-tier `air_safe` bitmask (`|v| <= 8.0` and `|v| <= 11.5` for `480+ px/s` backflip O(1) collision skip), team-polygon tracking (`has_team_polys`), and shared enemy forward rollouts (`fast_enemy_can_use`, `fast_state_load`, `fast_enemy_step`).
- **8 px Segment-Tested Fields + O(1) `roof_clear[]` (`bot/nav_field.odin`)**: Precomputes polygon AABBs, segment-tested 8-direction Dijkstra fields, per-field jet-climb fuel reserves (`climbs[]`), midfield standoff perches, and a top-to-bottom column scan (`roof_clear[]`) capturing even 1-px thin triangle ceilings.
- **Pro-Guided `H = 104` Continuous Tape-Mutation Planner (`bot/nav_plan.odin`)**: Combines pre-flipped `431.7 px/s` `Backflip`, O(1) `roof_clear < 44 px` auto-`Skim_Backflip`, `Jet_Backflip`, gated mid-air `Superman` with universal unprone recovery, exact `cease_fire <= 0` grab-and-escape (`16.5 px` / `15.5 px`, `j7 < 26 px` skeleton capture), and raw `.Jet`/boundary tape mutations with `Pro_Micro_Net` calibrated lift priors.
- **3-Track Exact Physics Predictor & Ensemble Ballistics (`bot/combat.odin`, `bot/grenades.odin`)**:
  - Lazy `6t`/`36t` 3-track enemy rollout (`Held` / `Release` / `Reverse`) with 6-tick online EMA weighting, tick-0 `p..p+v` discrete `bullet_fly` + 4-candidate `PART_RADIUS = 7.0` ensemble solver (dual Desert Eagles + spread inversion + `polymap.colliders` + wall/friendly checks), projectile hazard tracking (`Frag_Grenade`/`Rocket_M79`/`Fast_Bullet`), anti-overkill damage tracking, CTF target multipliers, and friendly standing `.Melee` crouch guard.
  - 11-angle bounce-simulated grenade solver (`85..500 px`, `105 px` friendly blast veto, `< 560 px` LOS duel guard, `Pro_Micro_Net` `2t/4t` cadence, free `< frame 15` close-LOS abort).
- **Hybrid `Pro_Macro_Net` + High-Tempo CTF Macro (`bot/macro.odin`, `bot/pro_net.odin`, `bot/pro_weights.odin`, `bot/bot.odin`)**: Embedded `@(rodata)` int8 neural weights (`17.3 KB`) for role tie-breaking and `safety_weight` tempo modulation; floor-level pole-blocker camping; 65 px Hunter cutoff lead; 240t standoff perch rotation; forward-only `Flag_Throw` relays; dual real-WASM + shadow-bank governor (`8,600–11,000` steps/tick); and `lib.role` + `lib.plan` workshop debug recording.

## Verified Benchmarks

- **Precheck & WASM Build**: `node tools/check.mjs --dir bots/barisuraz/hyperion` -> `ok` (`226,454 B` / 256 KB across 10 `.odin` files); `build/hyperion.wasm` = **636 KB** (`<= 4 MB`).
- **Metered WASM Gate 1 vs `flagrun-v2-max` (4 maps, seed 1, alpha): `4W-0D-0L` (`40:12`)**:

| Map | Res | Caps | Kills | Mean | Peak | MapLoad | Ovr/Trp |
|---|---|---:|---:|---:|---:|---:|---:|
| `ctf_Guardian` | W | `10-3` | `92-86` | `35.05 M` | `101.77 M` | `0.64 G` | `0/0` |
| `ctf_Mint` | W | `10-2` | `197-187` | `34.68 M` | `97.76 M` | `1.27 G` | `0/0` |
| `ctf_Rotten` | W | `10-4` | `82-80` | `35.48 M` | `102.68 M` | `0.75 G` | `0/0` |
| `ctf_Ash` | W | `10-3` | `72-62` | `38.88 M` | `121.40 M` | `1.19 G` | `0/0` |

- **Full 24-Map Native Pool vs `house/flagrun-v2-max` (48 × 10-min matches, seed 1, both sides)**:
  - **Total: `31W-7D-10L` (`34.5 / 48`), captures `308:208` (`+100`)**
  - Validation 6 maps: `7W-2D-3L`, captures `98:67`
  - 2-0 sweeps (10 maps): Guardian, Rotten, Mint, Triumph, Blade, Death, Flash, Hormone, Omen, oldLava.
- **Metered WASM H2H (3 maps × 2 sides, seed 1, `0` overruns / `0` traps)**:
  - vs `ringzero.wasm`: **`4W-0D-2L`**, captures **`53:36` (`+17`)** (Guardian `10-6` / `10-5`, Rotten `10-6` / `10-4`, Mint `7-8` / `6-7`)
  - vs `vanguard.wasm`: **`3W-0D-3L`**, captures **`53:44` (`+9`)** (Guardian `8-10` / `10-4`, Rotten `10-6` / `10-6`, Mint `8-10` / `7-8`)
- **CI Smoke (`tools/smoke.mjs`, 24 × 3-min metered WASM matches)**:
  - `starter` `4-0-0` (`40:0`) | `stock-aimbot` `4-0-0` (`40:0`) | `fr-nav` `4-0-0` (`39:0`) | `flagrun-v2` `3-1-0` (`16:2`) | `flagrun-v2-mid` `3-1-0` (`12:0`) | `flagrun-v2-max` `1-2-1` (`8:6`)
  - Compute: mean **34.9 M**, peak **106.8 M**, mapLoad **684.7 M**, **0 overruns**, **0 traps**.
