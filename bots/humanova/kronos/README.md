# Kronos

A 3v3 CTF Soldat bot built on `bots/barisuraz/hyperion` (with combat/flight concepts inspired by `bots/humanova/ringzero`), focused on clean high-efficiency fundamentals across movement, grenades, ballistics, and metered WASM compute headroom.

## Key Improvements

1. **Contact-First Lethal Grenade Engine (`bot/grenades.odin`)**
   - Replaces the expensive bounce-table scan with a fast 65-tick contact-first ballistic fan (`11` angles, `90–430 px`) with a `105 px` self/friendly blast veto, carrier-first target prioritization, anti-double-throw coordination, and throw-windup movement guards.
   - Keeps a `260 px` LOS duel guard and `<15`-frame free abort (`180 px`) so close-range Deagle duels are never sacrificed, while always throwing when reloading or over cover.
   - Achieves **22–30% kills per throw** (`16–22.5` grenade kills/match vs `6.4–8.3` for opponents) while cutting self-suicides roughly in half (`1.4–2.1` vs `2.5–2.7`).

2. **Restored Superman Prone-Jet Flight (`bot/nav_plan.odin`)**
   - Fixes the airborne unprone bug (`legs.frame > 23` immediately exiting prone mid-flight) so Superman glides stay airborne until approaching the floor (`<= 28 px`) or running low on fuel (`<= 4`), raising Superman usage from `0.0%` to `13.7–14.0%` and speeding up vertical/downhill flag carries.

3. **Ready-Tick Ensemble Deagles (`bot/combat.odin`)**
   - Keeps `Desert_Eagles` in the effective `<= 760 px` damage envelope (`1.70+` hits/shot) with 3-track spread-cancelled ballistics and unbroken backflip `aim_lock_strict`.
   - Fixes `combat_pre_positioning` to filter out spawn-protected (`cease_fire > 2`) blockers and pin aim cleanly on the exact ready firing tick (`580 px` non-carrier, `280 px` carrier self-defense), letting `nav_plan_move` simulate exact movement around the shot.

4. **Lean Compute Footprint (`8` files, `202 KB` source, `617 KB` WASM)**
   - Removes the bundled `pro_net` / `pro_weights` overhead, running at **`36.2 M` inst/tick mean**, **`118.5 M` peak**, **`1,014 M` map load**, with **`0` overruns** and **`0` traps**.

## Benchmarks

### Native — All 24 Public Maps × 2 Sides (48 Paired Matches Each, Fresh Seed 6)

| Matchup | W-D-L | Captures | Cap Diff (Mean ± SE) | Kills (K/D) | Nade K/m (Eff) | Suicides/m | Median Cap Ticks |
| --- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **kronos vs vanguard** | **29-6-13** | **304 : 247** | **+1.19 ± 0.52** | 6923 : 6762 (1.014) | 17.4 : 8.3 (23.6% : 10.0%) | 1.40 : 2.60 | 327 : 332 |
| **kronos vs hyperion** | **28-7-13** | **285 : 250** | **+0.73 ± 0.53** | 6964 : 6771 (1.017) | 16.0 : 6.4 (21.6% : 9.4%) | 1.62 : 2.73 | 334 : 351 |
| **kronos vs ringzero** | **20-10-18** | **263 : 237** | **+0.54 ± 0.44** | 7340 : 7554 (0.959) | 22.5 : 7.6 (29.7% : 17.1%) | 2.06 : 2.52 | 323 : 378 |
| **Total (144 matches)** | **77-23-44** | **852 : 734** | **+0.82 ± 0.29** | — | — | — | — |

### Metered WASM — 6 Diverse Maps × 2 Sides × 2 Seeds (24 Matches/Opponent, 72 Total)

- Compute: `36.21 M` inst/tick mean (max `39.12 M`), `118.5 M` peak, `1,013.7 M` map load, **`0` overruns**, **`0` traps**.
- **vs vanguard:** `14-2-8` (`208 : 182`, `+1.08` caps/match)
- **vs ringzero:** `13-0-11` (`206 : 192`, `+0.58` caps/match)
- **vs hyperion:** `14-0-10` (`201 : 190`, `+0.46` caps/match)
