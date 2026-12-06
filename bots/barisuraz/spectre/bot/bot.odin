package bot

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

BANK_CAP_INSTR      :: i64(2_400_000_000)
TICK_INCOME_INSTR   :: i64(40_000_000)
WASM_REAL_THRESHOLD :: i64(10_000_000_000)

bots_init :: proc(b: ^Bots, seed: u64) {
	rng_init(&b.rng, seed)
	b.gov = {
		shadow_bank = BANK_CAP_INSTR,
		last_tick   = 0,
		step_pool   = 7600,
	}
	potential_init(b)
	planner_init(b)
	combat_init(b, seed)
}

bots_attach :: proc(b: ^Bots, slot: game.Soldier_Id, team: res.Team) {
	b.team = team
	b.mine[slot] = true
	for i in 0 ..< b.n_slots {
		if b.slots[i] == slot do return
	}
	if b.n_slots < SPECTRE_SLOTS {
		b.slots[b.n_slots] = slot
		b.n_slots += 1
	}
}

bots_new_round :: proc(b: ^Bots, g: ^game.Game) {
	b.gov = {
		shadow_bank = BANK_CAP_INSTR,
		last_tick   = g.world.tick,
		step_pool   = 7600,
	}
	b.threats = {}
	b.orders = {}
	b.dyn_reqs = {}

	macro_new_round(b, g)
	potential_build_round(b, g)
	planner_new_round(b, g)
	combat_new_round(b, g)
}

bots_loadout :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout {
	return macro_loadout(b, g, slot)
}

@(private = "file")
role_priority :: proc(r: Macro_Role) -> i32 {
	switch r {
	case .Carrier_Score:
		return 0
	case .Carrier_Kite:
		return 1
	case .Retriever:
		return 2
	case .Interceptor:
		return 3
	case .Attacker:
		return 4
	case .Support_Guard:
		return 5
	}
	return 6
}

@(private = "file")
role_step_weight :: proc(r: Macro_Role) -> f32 {
	switch r {
	case .Carrier_Score:
		return 1.50
	case .Carrier_Kite:
		return 1.40
	case .Retriever:
		return 1.25
	case .Interceptor:
		return 1.20
	case .Attacker:
		return 1.00
	case .Support_Guard:
		return 0.85
	}
	return 1.00
}

@(private = "file")
governor_begin_tick :: proc(b: ^Bots, g: ^game.Game) {
	actual := lib.instructions_left()
	if actual < WASM_REAL_THRESHOLD {
		b.gov.shadow_bank = actual
	} else {
		// Deterministic shadow-bank tracking on native so native matches WASM throttling.
		dt := i64(g.world.tick - b.gov.last_tick) if g.world.tick >= b.gov.last_tick else i64(1)
		b.gov.shadow_bank = min(b.gov.shadow_bank + dt * TICK_INCOME_INSTR, BANK_CAP_INSTR)
	}
	b.gov.last_tick = g.world.tick

	w := &g.world
	enemy_team := lib.enemy_of(b.team)
	ours := lib.flag_of(w, b.team)
	theirs := lib.flag_of(w, enemy_team)
	contested := !ours.home || !theirs.home

	if !contested {
		outer: for k in 0 ..< b.n_slots {
			sid := b.slots[k]
			if !lib.alive(w, sid) do continue
			p := w.soldiers[sid].body.pos
			for i in 0 ..< game.MAX_PLAYERS {
				eid := game.Soldier_Id(i)
				if !lib.alive(w, eid) || w.soldiers[i].team != enemy_team do continue
				if utils.length(w.soldiers[i].body.pos - p) < 560.0 {
					contested = true
					break outer
				}
			}
		}
	}

	pool: i32 = 6300 if contested else 4600
	bank := b.gov.shadow_bank
	if bank < 250_000_000 {
		pool = 2000
	} else if bank < 550_000_000 {
		pool = min(pool, 3400)
	} else if bank < 1_000_000_000 {
		pool = min(pool, 4800)
	} else if bank < 1_600_000_000 {
		pool = min(pool, 5600)
	}
	b.gov.step_pool = pool
}

bots_commands :: proc(
	b: ^Bots,
	g: ^game.Game,
	names: ^[game.MAX_PLAYERS]string,
	commands: ^[game.MAX_PLAYERS]game.Command,
) {
	governor_begin_tick(b, g)

	// 1. Update enemy motion hypotheses and incoming blast hazards.
	combat_sense_tick(b, g, 15_000_000)

	// 2. Joint 6^3 = 216 3-soldier role assignment + dynamic potential requests.
	macro_assign(b, g)

	// 3. Solve active dynamic potential fields (POT_DYN_0 / POT_DYN_1).
	potential_refresh_dynamic(b, g, 17_000_000)

	// 4. Collect alive friendly slots and sort by CTF role priority.
	w := &g.world
	ordered: [SPECTRE_SLOTS]game.Soldier_Id
	n_alive: i32 = 0
	for k in 0 ..< b.n_slots {
		slot := b.slots[k]
		if lib.alive(w, slot) {
			ordered[n_alive] = slot
			n_alive += 1
		}
	}

	for i in 1 ..< n_alive {
		key := ordered[i]
		key_p := role_priority(b.orders[key].role)
		j := i - 1
		for j >= 0 && role_priority(b.orders[ordered[j]].role) > key_p {
			ordered[j + 1] = ordered[j]
			j -= 1
		}
		ordered[j + 1] = key
	}

	// Distribute team forward-sim step pool proportionally by role weight, rolling unused steps forward.
	rem_weight: f32 = 0.0
	for i in 0 ..< n_alive {
		rem_weight += role_step_weight(b.orders[ordered[i]].role)
	}
	rem_pool := b.gov.step_pool
	total_steps: i32 = 0

	debug_active := lib.debug_on()

	for i in 0 ..< n_alive {
		slot := ordered[i]
		order := &b.orders[slot]
		rem_after := i64(n_alive - 1 - i)
		w_i := role_step_weight(order.role)

		share := f32(rem_pool) * (w_i / max(rem_weight, 1e-3))
		order.step_cap = clamp(i32(share), 750, 2700)
		order.fuel_floor = 7_500_000 + rem_after * 4_200_000

		hint := combat_duel_hint(b, g, slot, order)
		plan: Plan_Result
		if lib.instructions_left() > order.fuel_floor {
			plan = planner_search(b, g, slot, order, &hint)
		} else {
			me := &w.soldiers[slot]
			plan.pred_pos = me.body.pos + me.body.velocity
			plan.pred_vel = me.body.velocity
			to := order.target_pos - me.body.pos
			if abs(to.x) > 8.0 {
				plan.move_buttons += {.Right} if to.x > 0.0 else {.Left}
			}
			if to.y < -28.0 {
				plan.move_buttons += {.Jet}
			}
		}

		used := max(plan.steps_used, 0)
		total_steps += used
		rem_pool = max(rem_pool - used, 0)
		rem_weight = max(rem_weight - w_i, 0.0)

		commands[slot] = combat_finalize_command(b, g, slot, order, &plan)

		if debug_active {
			title, goal := macro_role_label(order.role)
			lib.role(slot, title, goal)
			if plan.plan_len > 0 {
				n := min(int(plan.plan_len), PLAN_HORIZON)
				lib.plan(slot, plan.plan_buttons[:n], nil, plan.plan_path[:n])
			}
		}
	}

	if lib.instructions_left() >= WASM_REAL_THRESHOLD {
		debit := i64(total_steps) * 4200 + 6_500_000
		b.gov.shadow_bank = max(b.gov.shadow_bank - debit, 0)
	}
}

bots_hear :: proc(b: ^Bots, g: ^game.Game) {
	macro_hear(b, g)
	combat_hear(b, g, 2_000_000)
}
