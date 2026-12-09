# Kronos (v6 Matrix Edition)

A pure-Odin 3v3 CTF Soldat bot (building on `bots/barisuraz/hyperion` and `bots/humanova/ringzero`), engineered through systematic controlled ablations across native and metered WebAssembly (`40 M` inst/tick).

## Core Architecture & Verified Innovations

1. **Real-Time 36-Tick Ballistic Bullet, Frag & Rocket Evasion (`bot/combat.odin`, `bot/grenades.odin`, `bot/nav_plan.odin`)**
   - Precomputes exact wall-clipped 36-tick gravity+damping flight tables (`Hazard.pts[36]`) for every threatening enemy bullet, bouncing frag grenade, and M79/LAW rocket covering all alive teammates.
   - Evaluates incoming projectile segments inside the fast-sim MPC rollout against exact stance-dependent hitboxes (Stand 3-point head/torso/legs, Crouch 2-point low profile, Prone 1-point), skipping dodge penalties while spawn-protected (`cease_fire >= 0`).
   - Triggers immediate `full_replan` whenever the cached plan intersects an incoming volley, injecting `.Crouch_Hold`, `.Crouch_Roll_Fwd`, and `.Dodge_Up_Jet` into both candidate seeds and mutation windows to micro-dodge incoming bullets and mid-air bounce frags without breaking backflip flag tempo.

2. **Exact Pre-Collision 7-Bone Ballistics & 4-Hypothesis Ensemble (`bot/combat.odin`)**
   - Bit-exact pre-collision `make_shooter` replication (`soldier_integrate`, `next_push`, `hit_spray`, `.Jet -> .Fall` transition, 2-pass `round_half_even` muzzle origin) cancelling 100% of deterministic `bullet_spread`, `movement_accuracy`, and `bink` across all Gather weapons.
   - Cached 7-circle `game.HIT_PARTS` skeleton hit scoring across 4 motion hypotheses (`.Held`, `.Release`, `.Reverse`, `.Jet` toggle), 3-offset alignment for `Desert_Eagles` (`mean`, `bullet0`, `bullet1`), headshot-bias scoring for bonus-head weapons, and exact `cease_fire` expiry pre-firing.

3. **Combined-Arms Squad Composition (`bot/macro.odin`)**
   - **`1× Ruger 77 + 2× Desert Eagles` (`USSOCOM` secondary):** Pairs `Ruger 77`'s zero-spread `31 px/t` piercing `89`-dmg burst with `2× Desert Eagles`' `62.7`-dmg backflip-cadence burst (`89 + 63 = 152 > 150 HP` instant 1+1 team kills, lethal long-range carrier finishes, and lower WASM compute than `3× Deagles`).

4. **180-Tick Bounce + Splash + Leg-Hit Grenade Engine (`bot/grenades.odin`)**
   - Uses exact pre-collision throw kinematics, a `420 px` active-duel open-LoS guard (with `< 280 px` free abort and early emergency release), multi-cook scanning, and full `180`-tick bounce + leg (`1.0×` 167-dmg 1-shot) / chest (`0.63×`) / multi-enemy splash evaluation with a `108 px` self/friendly safety radius.

5. **Pure-Odin Metered WASM Compliance (`8` files, `221,529 B` / `256 KB` source)**
   - Passes `tools/check.mjs` (`ok`, `0` problems) and runs cleanly under the `40 M` inst/tick metered WASI sandbox with `0` overruns and `0` traps.
