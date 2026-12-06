# Spectre (`bots/barisuraz/spectre`)

An original, from-scratch 3v3 Capture the Flag bot for Soldat Reloaded combining **int8 neural distillation from real competitive Gather matches**, **zero-clone direct engine forward simulation**, **prior-guided 3-stage PUCT/Beam/Splice search**, and **exact spread-cancelled ballistic combat**.

## Pro-Match Dataset Credit

Spectre's macro and micro neural policy priors (`bot/pro_weights.odin`, 16.9 KB `@(rodata)` int8 weights) were distilled from real competitive 6-player Soldat Reloaded Gather recordings published in:

- **[`Emir/soldat-tv-recordings`](https://huggingface.co/datasets/Emir/soldat-tv-recordings)** (56 full 6p matches covering all 24/24 benchmark maps; **1,455,055 alive human player-ticks** and **42,346 server rulings**).

Two compact MLPs were trained on a match-level 80/20 split (44 train / 12 validation matches) and per-row symmetric int8 quantized with < 0.4% accuracy delta:

| Network | Architecture | Parameters | Val Accuracy (int8) | Purpose |
|---|---|---:|---:|---|
| `Pro_Macro_Net` | `24 → 32 (ReLU) → 16 (ReLU) → 7` | 1,447 | 84.67% role / 61.84% `V(s)` sign | 6 CTF role priors + next-capture state value `V(s) ∈ [-1, 1]` |
| `Pro_Micro_Net` | `28 → 40 (ReLU) → 24 (ReLU) → 10` | 2,394 | 70.27% top-1 / 92.26% top-2 | Calibrated priors over 10 movement/combat micro-primitives |

## Architecture

- **`bot/types.odin` & `bot/bot.odin`**: Self-contained state, deterministic shadow-bank compute governor (`<= 35.6 M/tick` WASM mean, `0` overruns), role-priority sorted soldier loop, and zero-extra-sim live debug visualization (`lib.role` + `lib.plan`).
- **`bot/pro_weights.odin` & `bot/pro_net.odin`**: `@(rodata)` int8 weights and exact 24-input / 28-input feature extractors for `Pro_Macro_Net` and `Pro_Micro_Net`.
- **`bot/macro.odin`**: Exhaustive joint evaluation over all `6^3 = 216` 3-soldier role assignments combining tempered `Pro_Macro_Net` log-priors, geodesic ETA, hard CTF invariants, exact flag-pole body-blocking, predictive carrier cut-off leads, active standoff kiting, opportunistic medikit pickups, and safe relay / `Only_Flaggers` gate flag throws.
- **`bot/potential.odin`**: Adaptive kinematic tile graph (`POT_DIAL_MOD` zero-alloc circular Dial bucket solver) supporting all 24 benchmark maps (including `Only_Flaggers` / `Not_Flaggers` gates on `ctf_Catch`), map `jet_fuel` climb-height caps, 4 static + 2 throttled dynamic Eikonal potential fields, standoff perches, and continuous bilinear sub-tile interpolation.
- **`bot/planner.odin`**: Zero-clone direct engine physics (`spectre_sim_step` invoking public `sr:core/game` & `sr:core/resources` procedures directly on a heap `^game.World` with `armed = false` and `tick % 10 != 0` cover-check skip) powering a 96-tick (`1.60 s`) 3-stage PUCT → Beam → Splice search over frame-exact Soldat movement primitives (`Backflip`, `Skim_Backflip`, `Superman` prone-jet, `BHop`, `JumpJet`, `SideJumpJet`, `CrouchFight`, `Dodge`) with blast/bullet dodging and grab exit-momentum.
- **`bot/combat.odin`**: 3-track exact physics enemy predictor (`Held`, `Release`, `Reverse`) with 6-tick EMA weights, lazy 6/36-tick rollout gating, exact tick-0 `bullet_fly` lead + deterministic `lowbias32` spread/movement-inaccuracy/bink cancellation, ensemble hit-circle maximization, map `Collider` (sandbag) checks, friendly-pierce + standing melee guards, and `Pro_Micro_Net`-gated 65-tick simulated grenade arcs.

## Verified Benchmarks

- **Build & Compliance**: `node tools/check.mjs --dir bots/barisuraz/spectre` (`ok`, 0 problems); `build/spectre.wasm` = **545 KB** (`<= 4 MB` limit).
- **Compute & Reliability**: **0 overruns, 0 traps** across all 68 metered WASM matches (`tools/smoke.mjs` mean **35.6 M / 40 M**, peak 117.5 M, mapLoad **212.1 M / 10,000 M**).
- **`tools/smoke.mjs` (3-min metered WASM, 24 matches)**: **PASS** — `starter` 4-0-0 (40:0), `stock-aimbot` 4-0-0 (34:0), `fr-nav` 4-0-0 (35:0), `flagrun-v2` 2-2-0 (6:1), `flagrun-v2-mid` 1-0-3 (6:8), `flagrun-v2-max` 1-1-2 (5:8).
- **`runner/gauntlet.mjs --quick` (10-min metered WASM, 36 matches)**: **Platinum** — `starter` 6-0-0 (60:0), `stock-aimbot` 6-0-0 (60:0), `fr-nav` 6-0-0 (60:1), `flagrun-v2` 5-1-0 (45:26), `flagrun-v2-mid` 2-1-3 (37:41), `flagrun-v2-max` 0-2-4 (35:43).
- **Full 24-Map Native Pool vs `house/flagrun-v2-max` (48 × 10-min matches, seed 1, both sides)**: **19-7-22 (250:262)**, including **12-6-6 (101:72, +29)** on Pool 12 (2-0 sweeps on `ctf_Flash`, `ctf_Hormone`, `ctf_Nuubia`, `ctf_Voland`, `ctf_redshep`).
- **Metered WASM H2H vs `bots/humanova/ringzero` (seed 1, alpha)**: **1-0-3 (18:33)** including a **7-6 WIN** on `ctf_Rotten` (0 overruns, 0 traps).
