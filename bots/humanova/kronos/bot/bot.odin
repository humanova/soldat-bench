package bot

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

BANK_CAP           :: i64(2_400_000_000)
TICK_INCOME        :: i64(40_000_000)
POST_CMD_RESERVE   :: i64(6_500_000)
SOLDIER_FUEL_GUARD :: i64(3_800_000)
TICK_FIXED_DEBIT   :: i64(6_800_000)
STEP_VIRTUAL_COST  :: i64(2_500)
SOLDIER_BASE_COST  :: i64(900_000)
K_STEP_SCALE       :: #config(K_STEP_SCALE, 100)

bots_init :: proc(b: ^Bots, seed: u64) {
	rng_seed(&b.rng, seed)
	for i in 0 ..< game.MAX_PLAYERS {
		b.macro.slot_index[i] = -1
	}
	b.budget.virtual_bank = BANK_CAP
	b.budget.last_tick = 0
	b.budget.tick_fuel_start = BANK_CAP
	b.budget.tick_step_pool = 8600
	b.budget.high_leverage = false
	nav_init(b)
	combat_init(b, seed)
}

bots_attach :: proc(b: ^Bots, slot: game.Soldier_Id, team: res.Team) {
	b.team = team
	idx := int(slot)
	if idx < 0 || idx >= game.MAX_PLAYERS do return
	if !b.mine[idx] {
		b.mine[idx] = true
		if b.my_count < TEAM_SLOTS {
			b.my_slots[b.my_count] = slot
			b.macro.slot_index[idx] = b.my_count
			b.my_count += 1
		}
	}
}

bots_new_round :: proc(b: ^Bots, g: ^game.Game) {
	b.budget.virtual_bank = BANK_CAP
	b.budget.last_tick = g.world.tick
	b.budget.tick_fuel_start = BANK_CAP
	b.budget.tick_step_pool = 8600
	b.budget.high_leverage = false
	b.threat = {}
	b.incoming_damage = {}
	b.dyn_req = {}
	b.plans = {}
	nav_new_round(b, g)
	combat_new_round(b, g)
	macro_new_round(b, g)
}

bots_loadout :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout {
	return macro_loadout(b, g, slot)
}

bots_hear :: proc(b: ^Bots, g: ^game.Game) {
	if lib.instructions_left() < 2_000_000 do return
	macro_hear(b, g)
	combat_hear(b, g, 1_500_000)
}

bots_commands :: proc(b: ^Bots, g: ^game.Game, names: ^[game.MAX_PLAYERS]string, commands: ^[game.MAX_PLAYERS]game.Command) {
	_ = names
	budget_begin_tick(b, g)

	combat_floor := POST_CMD_RESERVE + 10_000_000
	if lib.instructions_left() <= combat_floor + 2_000_000 {
		combat_floor = POST_CMD_RESERVE + 1_500_000
	}
	combat_begin_tick(b, g, combat_floor)

	macro_assign_orders(b, g)

	alive_slots: [TEAM_SLOTS]game.Soldier_Id
	alive_count: i32 = 0
	for k in 0 ..< b.my_count {
		slot := b.my_slots[k]
		if lib.alive(&g.world, slot) {
			alive_slots[alive_count] = slot
			alive_count += 1
		}
	}

	// Insertion sort descending by role execution priority
	for i in 1 ..< alive_count {
		key := alive_slots[i]
		key_prio := role_exec_priority(b.macro.orders[key].role)
		j := i - 1
		for j >= 0 && role_exec_priority(b.macro.orders[alive_slots[j]].role) < key_prio {
			alive_slots[j + 1] = alive_slots[j]
			j -= 1
		}
		alive_slots[j + 1] = key
	}

	nav_field_floor := POST_CMD_RESERVE + i64(alive_count) * 4_500_000
	if lib.instructions_left() > nav_field_floor + 1_000_000 {
		nav_update_fields(b, g, nav_field_floor)
	}

	// Pole-camper / hold-ground step cap (unless local blast hazard)
	for i in 0 ..< alive_count {
		s_id := alive_slots[i]
		ord := &b.macro.orders[s_id]
		if ord.hold_ground && ord.step_budget > 900 {
			s_pos := g.world.soldiers[s_id].body.pos
			local_blast := false
			for hi in i32(0) ..< b.threat.hazard_count {
				hz := &b.threat.hazards[hi]
				if (hz.kind == .Frag_Grenade || hz.kind == .Rocket_M79) && utils.length(s_pos - hz.explode_pos) < 200.0 {
					local_blast = true
					break
				}
			}
			if !local_blast {
				ord.step_budget = 900
			}
		}
	}

	rem_steps := b.budget.tick_step_pool
	for i in 0 ..< alive_count {
		slot := alive_slots[i]
		rem := alive_count - 1 - i
		order := &b.macro.orders[slot]
		order.hard_stop_fuel = POST_CMD_RESERVE + i64(rem) * SOLDIER_FUEL_GUARD

		future_planned: i32 = 0
		for j in i + 1 ..< alive_count {
			future_planned += b.macro.orders[alive_slots[j]].step_budget
		}
		avail := rem_steps - future_planned
		if avail > order.step_budget {
			order.step_budget = avail
		}
		if order.step_budget > rem_steps {
			order.step_budget = rem_steps
		}
		if order.step_budget > 5600 {
			order.step_budget = 5600
		}
		if order.step_budget < 0 {
			order.step_budget = 0
		}

		if lib.instructions_left() <= order.hard_stop_fuel + 600_000 {
			order.step_budget = 0
		}

		hint := combat_pre_positioning(b, g, slot, order)
		move := nav_plan_move(b, g, slot, order, &hint)
		commands[slot] = combat_decide_action(b, g, slot, order, &move)

		if lib.debug_on() {
			title, goal := macro_role_label(order)
			lib.role(slot, title, goal)
			pl := &b.plans[slot]
			if pl.len > 0 {
				n := min(int(pl.len), NAV_PLAN_MAX_LEN)
				lib.plan(slot, pl.btns[:n], nil, pl.exp_pos[:n])
			}
		}

		rem_steps -= move.steps_spent
		if rem_steps < 0 {
			rem_steps = 0
		}

		debit := i64(move.steps_spent) * STEP_VIRTUAL_COST + SOLDIER_BASE_COST
		if b.budget.virtual_bank > debit {
			b.budget.virtual_bank -= debit
		} else {
			b.budget.virtual_bank = 0
		}
	}
}

@(private = "file")
role_exec_priority :: proc(r: Role) -> i32 {
	switch r {
	case .Carrier:   return 6
	case .Retriever: return 5
	case .Hunter:    return 4
	case .Breaker:   return 3
	case .Escort:    return 2
	case .Blocker:   return 1
	}
	return 0
}

@(private = "file")
budget_begin_tick :: proc(b: ^Bots, g: ^game.Game) {
	w := &g.world
	tick := w.tick
	if tick > b.budget.last_tick {
		delta := i64(tick - b.budget.last_tick)
		if delta > 60 do delta = 60
		b.budget.virtual_bank += delta * TICK_INCOME
		if b.budget.virtual_bank > BANK_CAP {
			b.budget.virtual_bank = BANK_CAP
		}
	}
	b.budget.last_tick = tick

	if b.budget.virtual_bank > TICK_FIXED_DEBIT {
		b.budget.virtual_bank -= TICK_FIXED_DEBIT
	} else {
		b.budget.virtual_bank = 0
	}

	fuel_now := lib.instructions_left()
	b.budget.tick_fuel_start = fuel_now
	effective_bank := b.budget.virtual_bank
	if fuel_now < effective_bank {
		effective_bank = fuel_now
	}

	ours := lib.flag_of(w, b.team)
	theirs := lib.flag_of(w, lib.enemy_of(b.team))

	high_lev := !ours.home || !theirs.home
	if !high_lev && ours.found {
		for &s in w.soldiers {
			if !s.active || s.vitals.dead || s.team == b.team || s.team == .Spectator do continue
			if utils.length(s.body.pos - ours.pos) < 450.0 {
				high_lev = true
				break
			}
		}
	}
	if !high_lev {
		in_los_count: i32 = 0
		for i in 0 ..< b.my_count {
			slot := b.my_slots[i]
			if !lib.alive(w, slot) do continue
			me := &w.soldiers[slot]
			my_chest := lib.chest(me)
			for &e in w.soldiers {
				if !e.active || e.vitals.dead || e.team == b.team || e.team == .Spectator do continue
				if utils.length(e.body.pos - me.body.pos) < 650.0 && lib.shot_clear(g, my_chest, lib.chest(&e)) {
					in_los_count += 1
					break
				}
			}
			if in_los_count >= 2 {
				high_lev = true
				break
			}
		}
	}
	b.budget.high_leverage = high_lev

	pool: i32 = 8600
	if effective_bank < 35_000_000 {
		pool = 300
	} else if effective_bank < 100_000_000 {
		pool = 800
	} else if effective_bank < 250_000_000 {
		pool = 1200
	} else if effective_bank < 500_000_000 {
		pool = 2800
	} else if effective_bank < 750_000_000 {
		pool = 5400
	} else if high_lev && effective_bank > 750_000_000 {
		excess := effective_bank - 750_000_000
		if excess > 1_200_000_000 do excess = 1_200_000_000
		pool = 9400 + i32((excess * 1600) / 1_200_000_000)
	}
	b.budget.tick_step_pool = max(i32(150), (pool * i32(K_STEP_SCALE)) / 100)
}
