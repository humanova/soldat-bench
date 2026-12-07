# Kronos

A 3v3 CTF Soldat bot built on `bots/barisuraz/hyperion` (with combat/flight concepts inspired by `bots/humanova/ringzero`), focused on high-efficiency fundamentals across movement, grenades, full-range ballistics, and metered WASM compute headroom.

## Key Improvements

1. **Contact-First Lethal Grenade Engine (`bot/grenades.odin`)**
   - Replaces the expensive bounce-table scan with a fast 65-tick contact-first ballistic fan (`11` angles, `90–430 px`) with a `105 px` self/friendly blast veto, carrier-first target prioritization, anti-double-throw coordination, and throw-windup movement guards.
   - Keeps a `260 px` LOS duel guard and `<15`-frame free abort (`180 px`) so close-range Deagle duels are never sacrificed, while always throwing when reloading or over cover.
   - Achieves **21–30% kills per throw** (`16.4–23.1` grenade kills/match vs `6.6–9.1` for opponents) while cutting self-suicides roughly in half (`1.15–1.77` vs `2.19–2.94`).

2. **Restored Superman Prone-Jet Flight (`bot/nav_plan.odin`)**
   - Fixes the airborne unprone bug (`legs.frame > 23` immediately exiting prone mid-flight) so Superman glides stay airborne until approaching the floor (`<= 28 px`) or running low on fuel (`<= 4`), lifting Superman usage from `0.0%` to `~13.6%` and speeding up flag carries across all map types.

3. **Full-Range Ready-Tick Ensemble Deagles (`bot/combat.odin`)**
   - Extends `Desert_Eagles` engagement envelope to `1,250 px` with lazy `36`/`56`-tick 3-track spread-cancelled rollouts (computing 56-tick tracks only when an enemy is at `560–1,250 px` and an ally is ready to fire).
   - Allows all three soldiers — including flag Carriers (`520 px` self-defense pin, `950 px` non-carrier pin) — to fire on ready ticks without silencing shots during pre-flip movement lock, yielding both higher kill output and faster median flag carries by neutralizing pursuers cleanly.

4. **Lean Compute Footprint (`8` files, `203 KB` source, `618 KB` WASM)**
   - Removes the bundled `pro_net` / `pro_weights` overhead, running at **`36.5 M` inst/tick mean**, **`129.7 M` peak**, **`1,014 M` map load**, with **`0` overruns** and **`0` traps**.

## Benchmarks

### Native — All 24 Public Maps × 2 Sides × 2 Fresh Seeds (96 Paired Matches Each, 288 Total)

| Matchup | W-D-L (Non-Draw WR) | Captures (Net) | Cap Diff (Mean ± SE) | Kills (Net) |
| --- | :---: | :---: | :---: | :---: |
| **kronos vs vanguard** | **62-16-18 (77.5%)** | **624 : 454 (+170)** | **+1.77 ± 0.33** | 14,207 : 13,657 (+550) |
| **kronos vs ringzero** | **57-16-23 (71.2%)** | **559 : 423 (+136)** | **+1.42 ± 0.32** | 14,853 : 15,232 (-379) |
| **kronos vs hyperion** | **51-14-31 (62.2%)** | **587 : 493 (+94)** | **+0.98 ± 0.35** | 14,255 : 13,931 (+324) |
| **Total (288 matches)** | **170-46-72 (70.2%)** | **1,770 : 1,370 (+400)** | **+1.39 ± 0.19 (7.2σ)** | **43,315 : 42,820 (+495)** |

### Metered WASM — 6 Diverse Maps × 2 Sides (12 Matches/Opponent, 36 Total, Seed 6)

- Compute: `36.50 M` inst/tick mean (max `39.38 M`), `129.7 M` peak, `1,013.7 M` map load, **`0` overruns**, **`0` traps**.
- **vs hyperion:** `6-1-5` (`106 : 90`, **`+1.33 ± 1.18`** caps/match, kills `1444 : 1368`)
- **vs vanguard:** `8-0-4` (`105 : 91`, **`+1.17 ± 1.17`** caps/match, kills `1275 : 1197`)
- **vs ringzero:** `6-0-6` (`93 : 86`, **`+0.58 ± 1.48`** caps/match, kills `1412 : 1434`)
- **Combined (36 matches):** `20-1-15` (`304 : 267`, **`+1.03`** caps/match).
