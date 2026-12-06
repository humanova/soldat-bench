package bot

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

macro_new_round :: proc(b: ^Bots, g: ^game.Game) {
	_ = g
	for i in 0 ..< game.MAX_PLAYERS {
		b.macro.orders[i] = {}
		b.macro.prev_roles[i] = .Breaker
		b.macro.enemy_respawn_ticks[i] = 0
	}
	b.macro.standoff_ticks = 0
	b.macro.last_pass_tick = 0
	b.macro.team_value = 0.0
}

macro_loadout :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout {
	_ = b
	_ = slot
	w := &g.world
	prim := [4]res.Weapon{.Desert_Eagles, .MP5, .AK74, .Steyr_AUG}
	sec := [3]res.Weapon{.USSOCOM, .LAW, .Knife}
	return {primary = pick_allowed_weapon(w, prim[:], .Desert_Eagles), secondary = pick_allowed_weapon(w, sec[:], .USSOCOM)}
}

macro_hear :: proc(b: ^Bots, g: ^game.Game) {
	for &r in g.output.rulings.data[:g.output.rulings.len] {
		switch v in r {
		case game.Kill:
			if t := int(v.target); t >= 0 && t < game.MAX_PLAYERS && !b.mine[t] do b.macro.enemy_respawn_ticks[t] = v.respawn
		case game.Respawn:
			if t := int(v.target); t >= 0 && t < game.MAX_PLAYERS do b.macro.enemy_respawn_ticks[t] = 0
		case game.Flag_Throw:
			if s := int(v.soldier); s >= 0 && s < game.MAX_PLAYERS && b.mine[s] do b.macro.last_pass_tick = g.world.tick
		case game.Damage, game.Gun_Drop, game.Knife_Land, game.Flag_Grab, game.Flag_Return, game.Flag_Capture, game.Pickup, game.Thing_Respawn:
		}
	}
}

macro_role_label :: proc(order: ^Tactical_Order) -> (title: string, goal: string) {
	switch order.role {
	case .Carrier:
		if order.hold_ground do return "Carrier", "hold standoff perch"
		if order.goal_kind == .Dynamic_Field do return "Carrier", "kite / return flag"
		return "Carrier", "score enemy flag"
	case .Blocker:
		return "Blocker", ("body-block own pole" if order.hold_ground else "guard own flag")
	case .Retriever: return "Retriever", "return loose flag"
	case .Hunter:    return "Hunter", "intercept enemy carrier"
	case .Escort:    return "Escort", "screen friendly carrier"
	case .Breaker:   return "Breaker", "grab enemy flag"
	}
	return "Soldier", "advance"
}

macro_assign_orders :: proc(b: ^Bots, g: ^game.Game) {
	w := &g.world
	enemy_team := lib.enemy_of(b.team)
	ours := lib.flag_of(w, b.team)
	theirs := lib.flag_of(w, enemy_team)
	own_base := lib.base_of(g, b.team)
	enemy_base := lib.base_of(g, enemy_team)

	for &s, k in w.soldiers {
		if !s.active || s.team == b.team || s.team == .Spectator {
			b.macro.enemy_respawn_ticks[k] = 0
		} else {
			b.macro.enemy_respawn_ticks[k] = s.vitals.respawn_counter if s.vitals.dead else 0
		}
	}
	for k in 0 ..< NAV_DYN_FIELDS do b.dyn_req[k] = {}

	alive_slots: [TEAM_SLOTS]game.Soldier_Id
	alive_count: i32 = 0
	for k in 0 ..< b.my_count {
		slot := b.my_slots[k]
		b.macro.orders[slot] = {focus_target = -1, goal_radius = 16.5, urgency = 2.0, safety_weight = 0.14}
		if lib.alive(w, slot) {
			alive_slots[alive_count] = slot
			alive_count += 1
		}
	}
	if alive_count == 0 {
		b.macro.team_value = 0.0
		return
	}

	evals: [game.MAX_PLAYERS]Macro_Eval
	val_sum: f32 = 0.0
	for i in 0 ..< alive_count {
		slot := alive_slots[i]
		ev := pro_eval_macro(b, g, slot)
		evals[slot] = ev
		val_sum += ev.state_value
	}
	b.macro.team_value = val_sum / f32(alive_count)

	carrier_slot: i32 = -1
	if holder, ok := theirs.holder.?; ok && b.mine[holder] && lib.alive(w, holder) do carrier_slot = i32(holder)
	enemy_carrier_slot: i32 = -1
	if holder, ok := ours.holder.?; ok && !b.mine[holder] && lib.alive(w, holder) do enemy_carrier_slot = i32(holder)

	standoff := carrier_slot >= 0 && enemy_carrier_slot >= 0
	b.macro.standoff_ticks = (b.macro.standoff_ticks + 1) if standoff else 0

	// Floor-level own pole center
	own_pole_pos := own_base
	if ours.found {
		th := &w.things[ours.id]
		own_pole_pos = Vec2{(th.points[0].x + th.points[1].x) * 0.5, th.points[0].y}
	}

	// FIELD_DYN_0: cutoff-led enemy carrier OR loose enemy flag OR Carrier escort screen
	dyn0_goal := enemy_base
	escort_pt := own_base
	loose_theirs_field := FIELD_DYN_0
	if enemy_carrier_slot >= 0 {
		ec := &w.soldiers[enemy_carrier_slot]
		min_hd: f32 = 1e9
		for i in 0 ..< alive_count {
			slot := alive_slots[i]
			if i32(slot) == carrier_slot do continue
			d := utils.length(w.soldiers[slot].body.pos - ec.body.pos)
			if d < min_hd do min_hd = d
		}
		used_cutoff := false
		if min_hd > 220.0 {
			to_eb := enemy_base - ec.body.pos
			if utils.length(to_eb) > 1.0 {
				cutoff := ec.body.pos + utils.normalize(to_eb) * 65.0
				if lib.walk_clear(g, b.team, ec.body.pos + {0, -8}, cutoff + {0, -8}, false) {
					dyn0_goal = cutoff
					used_cutoff = true
				}
			}
		}
		if !used_cutoff {
			lead := ec.body.pos + ec.body.velocity * 8.0
			dyn0_goal = lead if lib.walk_clear(g, b.team, ec.body.pos + {0, -8}, lead + {0, -8}, false) else ec.body.pos
		}
		b.dyn_req[0] = {active = true, goal_pos = dyn0_goal, carrying_flag = false}
	} else if theirs.found && !theirs.home && theirs.holder == nil {
		dyn0_goal = theirs.pos
		b.dyn_req[0] = {active = true, goal_pos = dyn0_goal, carrying_flag = false}
	} else if carrier_slot >= 0 {
		c_pos := w.soldiers[carrier_slot].body.pos
		near_e := nearest_enemy_slot(w, b.team, c_pos, 600.0)
		dir := (w.soldiers[near_e].body.pos - c_pos) if near_e >= 0 else (own_base - c_pos)
		dlen := utils.length(dir)
		escort_pt = c_pos + (dir / dlen) * 45.0 if dlen > 1.0 else c_pos
		b.dyn_req[0] = {active = true, goal_pos = escort_pt, carrying_flag = false}
	}

	// FIELD_DYN_1: our loose flag OR standoff perch OR loose enemy flag
	standoff_pos := own_base
	if carrier_slot >= 0 && !ours.home {
		standoff_pos = pick_standoff_spot(b, g, w.soldiers[carrier_slot].body.pos, w.soldiers[carrier_slot].vitals.health)
	}

	carrier_self_returns := false
	retriever_slot: i32 = -1
	best_mate_to_loose: f32 = NAV_UNREACHABLE

	if ours.found && !ours.home && ours.holder == nil {
		b.dyn_req[1] = {active = true, goal_pos = ours.pos, carrying_flag = false}
		best_ret_score: f32 = NAV_UNREACHABLE
		for i in 0 ..< alive_count {
			slot := alive_slots[i]
			if i32(slot) == carrier_slot do continue
			d_ticks := est_ticks_to_pos(b, FIELD_DYN_1, w.soldiers[slot].body.pos, ours.pos, false)
			sticky := d_ticks - (20.0 if b.macro.prev_roles[slot] == .Retriever else 0.0) - nn_role_bias(&evals, slot, .Retriever)
			if sticky < best_ret_score {
				best_ret_score, best_mate_to_loose, retriever_slot = sticky, d_ticks, i32(slot)
			}
		}
		if carrier_slot >= 0 {
			c_sol := &w.soldiers[carrier_slot]
			c_to_loose := est_ticks_to_pos(b, FIELD_DYN_1, c_sol.body.pos, ours.pos, true)
			if (c_sol.vitals.health > 60.0 || nearest_enemy_dist(w, b.team, ours.pos) >= 260.0) &&
			   (retriever_slot < 0 || c_to_loose + 20.0 < best_mate_to_loose) {
				carrier_self_returns = true
				b.dyn_req[1].carrying_flag = true
			}
		}
	} else if carrier_slot >= 0 && !ours.home {
		b.dyn_req[1] = {active = true, goal_pos = standoff_pos, carrying_flag = true}
	} else if enemy_carrier_slot >= 0 && theirs.found && !theirs.home && theirs.holder == nil {
		b.dyn_req[1] = {active = true, goal_pos = theirs.pos, carrying_flag = false}
		loose_theirs_field = FIELD_DYN_1
	}

	assigned: [game.MAX_PLAYERS]bool

	// 1. Carrier
	carrier_home_ticks: f32 = NAV_UNREACHABLE
	if carrier_slot >= 0 {
		c_sol := &w.soldiers[carrier_slot]
		carrier_home_ticks = nav_travel_ticks(b, FIELD_OWN_BASE_FLAGGER, c_sol.body.pos, true)
		if carrier_home_ticks >= NAV_UNREACHABLE * 0.5 {
			carrier_home_ticks = utils.length(c_sol.body.pos - own_base) / 4.2
		}
		order := &b.macro.orders[carrier_slot]
		order.role = .Carrier
		order.carrying_flag = true
		order.focus_target = -1

		if ours.home {
			order.goal_kind, order.field_idx, order.goal_pos = .Base_Field, FIELD_OWN_BASE_FLAGGER, (ours.pos if ours.found else own_base)
			order.goal_radius, order.urgency, order.safety_weight = 14.0, 2.5, 0.35
		} else if carrier_self_returns {
			order.goal_kind, order.field_idx, order.goal_pos = .Dynamic_Field, FIELD_DYN_1, ours.pos
			order.goal_radius, order.urgency, order.safety_weight = 14.0, 2.5, 0.35
		} else if ours.found && ours.holder == nil && retriever_slot >= 0 && best_mate_to_loose <= carrier_home_ticks + 30.0 {
			order.goal_kind, order.field_idx, order.goal_pos = .Base_Field, FIELD_OWN_BASE_FLAGGER, own_base
			order.goal_radius, order.urgency, order.safety_weight = 14.0, 2.1, 0.45
		} else {
			hold := utils.length(c_sol.body.pos - standoff_pos) < 90.0 && nearest_enemy_dist(w, b.team, c_sol.body.pos) >= 420.0
			order.field_idx, order.goal_pos, order.goal_radius = FIELD_DYN_1, standoff_pos, 22.0
			order.goal_kind, order.hold_ground, order.prefer_crouch = (.Hold_Point if hold else .Dynamic_Field), hold, hold
			order.urgency, order.safety_weight = 1.7, 0.90
		}
		evaluate_flag_relay(b, g, game.Soldier_Id(carrier_slot), ours, carrier_home_ticks, order)
		assigned[carrier_slot] = true
	}

	// 2. Flag-Pole Body Blocker
	if ours.home {
		blocker_slot, hold := pick_pole_blocker(b, g, alive_slots[:alive_count], &assigned, own_pole_pos, carrier_slot >= 0, carrier_home_ticks)
		if blocker_slot >= 0 {
			o := &b.macro.orders[blocker_slot]
			o.role, o.field_idx, o.goal_pos = .Blocker, FIELD_OWN_BASE_NORMAL, own_pole_pos
			o.goal_kind, o.goal_radius, o.hold_ground, o.prefer_crouch = (.Hold_Point if hold else .Base_Field), (2.5 if hold else 36.0), hold, hold
			o.urgency, o.safety_weight = (2.2 if hold else 2.0), (0.20 if hold else 0.25)
			o.focus_target = nearest_enemy_slot(w, b.team, own_pole_pos, 750.0)
			assigned[blocker_slot] = true
		}
	}

	// 3. Retriever (and 2nd Retriever on contested loose own flag)
	if ours.found && !ours.home && ours.holder == nil && !carrier_self_returns {
		loose_threat := nearest_enemy_slot(w, b.team, ours.pos, 450.0)
		if retriever_slot >= 0 && !assigned[retriever_slot] {
			set_retriever_order(b, game.Soldier_Id(retriever_slot), ours.pos, loose_threat, &assigned)
		}
		for i in 0 ..< alive_count {
			slot := alive_slots[i]
			if assigned[slot] do continue
			s_pos := w.soldiers[slot].body.pos
			if theirs.found && utils.length(s_pos - theirs.pos) <= 200.0 do continue
			if est_ticks_to_pos(b, FIELD_DYN_1, s_pos, ours.pos, false) < 85.0 {
				set_retriever_order(b, slot, ours.pos, loose_threat, &assigned)
				break
			}
		}
	}

	// 4. Escort / Hunters when enemy holds our flag
	if enemy_carrier_slot >= 0 {
		ec := &w.soldiers[enemy_carrier_slot]
		ec_pos, ec_vel := ec.body.pos, ec.body.velocity
		if standoff {
			c_sol := &w.soldiers[carrier_slot]
			c_pos := c_sol.body.pos
			if c_sol.vitals.health < 110.0 {
				if threat := nearest_enemy_slot(w, b.team, c_pos, 220.0); threat >= 0 {
					if es, bd := pick_escort_candidate(w, alive_slots[:alive_count], &assigned, &evals, c_pos, 700.0); es >= 0 {
						o := &b.macro.orders[es]
						o.role, o.goal_kind = .Escort, (.Hold_Point if bd < 160.0 else .Dynamic_Field)
						o.field_idx, o.goal_pos, o.goal_vel = FIELD_DYN_1, c_pos, c_sol.body.velocity
						o.goal_radius, o.urgency, o.safety_weight, o.focus_target = 40.0, 1.8, 0.25, threat
						assigned[es] = true
					}
				}
			}
			for i in 0 ..< alive_count {
				if slot := alive_slots[i]; !assigned[slot] do set_hunter_order(b, slot, ec_pos, ec_vel, enemy_carrier_slot, &assigned)
			}
		} else {
			unassigned_n: i32 = 0
			for i in 0 ..< alive_count {
				if !assigned[alive_slots[i]] do unassigned_n += 1
			}
			primary_hunter, fallback_hunter: i32 = -1, -1
			best_h, best_fb: f32 = NAV_UNREACHABLE, NAV_UNREACHABLE
			for i in 0 ..< alive_count {
				slot := alive_slots[i]
				if assigned[slot] do continue
				s_pos := w.soldiers[slot].body.pos
				t := est_ticks_to_pos(b, FIELD_DYN_0, s_pos, dyn0_goal, false)
				sticky := t - (20.0 if b.macro.prev_roles[slot] == .Hunter else 0.0) - nn_role_bias(&evals, slot, .Hunter)
				if sticky < best_fb { best_fb, fallback_hunter = sticky, i32(slot) }
				if unassigned_n >= 2 && theirs.found && utils.length(s_pos - theirs.pos) < 180.0 do continue
				if sticky < best_h { best_h, primary_hunter = sticky, i32(slot) }
			}
			if primary_hunter < 0 do primary_hunter = fallback_hunter
			if primary_hunter >= 0 {
				set_hunter_order(b, game.Soldier_Id(primary_hunter), ec_pos, ec_vel, enemy_carrier_slot, &assigned)
			}
			for i in 0 ..< alive_count {
				slot := alive_slots[i]
				if assigned[slot] do continue
				s_pos := w.soldiers[slot].body.pos
				if utils.length(s_pos - ec_pos) < 200.0 && (!theirs.found || utils.length(s_pos - theirs.pos) > 260.0) {
					set_hunter_order(b, slot, ec_pos, ec_vel, enemy_carrier_slot, &assigned)
					break
				}
			}
		}
	}

	// 5. At most ONE Escort when we hold their flag and enemy does not hold ours
	if carrier_slot >= 0 && enemy_carrier_slot < 0 {
		c_sol := &w.soldiers[carrier_slot]
		if es, _ := pick_escort_candidate(w, alive_slots[:alive_count], &assigned, &evals, c_sol.body.pos, 650.0); es >= 0 {
			o := &b.macro.orders[es]
			o.role, o.goal_kind, o.field_idx = .Escort, .Dynamic_Field, FIELD_DYN_0
			o.goal_pos, o.goal_vel, o.goal_radius = escort_pt, c_sol.body.velocity, 36.0
			o.urgency, o.safety_weight, o.focus_target = 2.2, 0.25, nearest_enemy_slot(w, b.team, c_sol.body.pos, 600.0)
			assigned[es] = true
		}
	}

	// 6. All remaining unassigned teammates push as Breakers
	breaker_safety := clamp(0.14 + 0.08 * b.macro.team_value, f32(0.06), f32(0.24))
	for i in 0 ..< alive_count {
		slot := alive_slots[i]
		if assigned[slot] do continue
		o := &b.macro.orders[slot]
		o.role, o.goal_radius = .Breaker, 16.5
		if theirs.found && !theirs.home && theirs.holder == nil {
			o.goal_kind, o.field_idx, o.goal_pos, o.urgency = .Dynamic_Field, loose_theirs_field, theirs.pos, 2.5
			o.safety_weight = clamp(0.08 + 0.04 * b.macro.team_value, f32(0.05), f32(0.14))
		} else {
			o.goal_kind, o.field_idx = .Base_Field, FIELD_ENEMY_BASE_NORMAL
			o.goal_pos = theirs.pos if (theirs.found && theirs.home) else enemy_base
			o.urgency, o.safety_weight = 2.1, breaker_safety
		}
		assigned[slot] = true
	}

	// 7. Opportunistic Medikit & Grenade-Kit Detours
	apply_kit_detours(b, g, alive_slots[:alive_count], ours, standoff)

	// 8. Split tick_step_pool by role weight
	total_weight: i32 = 0
	weights: [TEAM_SLOTS]i32
	for i in 0 ..< alive_count {
		wt := role_budget_weight(b.macro.orders[alive_slots[i]].role)
		weights[i] = wt
		total_weight += wt
	}
	if total_weight <= 0 do total_weight = 1
	pool := b.budget.tick_step_pool
	for i in 0 ..< alive_count {
		slot := alive_slots[i]
		share := (pool * weights[i]) / total_weight
		if share < 120 && pool >= 360 do share = 120
		b.macro.orders[slot].step_budget = share
		b.macro.prev_roles[slot] = b.macro.orders[slot].role
	}
}

@(private = "file")
nn_role_bias :: proc(evals: ^[game.MAX_PLAYERS]Macro_Eval, slot: game.Soldier_Id, role: Pro_Macro_Role) -> f32 {
	return 6.0 * (evals[slot].role_logits[int(role)] - evals[slot].role_logits[int(Pro_Macro_Role.Breaker)])
}

@(private = "file")
set_retriever_order :: proc(b: ^Bots, slot: game.Soldier_Id, flag_pos: Vec2, threat: i32, assigned: ^[game.MAX_PLAYERS]bool) {
	o := &b.macro.orders[slot]
	o.role, o.goal_kind, o.field_idx = .Retriever, .Dynamic_Field, FIELD_DYN_1
	o.goal_pos, o.goal_radius, o.urgency, o.safety_weight, o.focus_target = flag_pos, 15.5, 2.5, 0.10, threat
	assigned[slot] = true
}

@(private = "file")
set_hunter_order :: proc(b: ^Bots, slot: game.Soldier_Id, ec_pos, ec_vel: Vec2, ec_slot: i32, assigned: ^[game.MAX_PLAYERS]bool) {
	o := &b.macro.orders[slot]
	o.role, o.goal_kind, o.field_idx = .Hunter, .Dynamic_Field, FIELD_DYN_0
	o.goal_pos, o.goal_vel, o.goal_radius = ec_pos, ec_vel, 22.0
	o.urgency, o.safety_weight, o.focus_target = 2.3, 0.10, ec_slot
	assigned[slot] = true
}

@(private = "file")
pick_escort_candidate :: proc(
	w: ^game.World,
	alive_slots: []game.Soldier_Id,
	assigned: ^[game.MAX_PLAYERS]bool,
	evals: ^[game.MAX_PLAYERS]Macro_Eval,
	c_pos: Vec2,
	max_dist: f32,
) -> (best_slot: i32, best_d: f32) {
	best_slot, best_d = -1, 1e9
	best_sc: f32 = 1e9
	for slot in alive_slots {
		if assigned[slot] do continue
		d := utils.length(w.soldiers[slot].body.pos - c_pos)
		if d >= max_dist do continue
		sc := d / 4.2 - nn_role_bias(evals, slot, .Defender_Escort)
		if sc < best_sc {
			best_sc, best_d, best_slot = sc, d, i32(slot)
		}
	}
	return
}

@(private = "file")
pick_allowed_weapon :: proc(w: ^game.World, prefs: []res.Weapon, fallback: res.Weapon) -> res.Weapon {
	for p in prefs {
		if p not_in w.rules.guns_off do return p
	}
	return fallback
}

@(private = "file")
role_budget_weight :: proc(r: Role) -> i32 {
	switch r {
	case .Carrier:   return 42
	case .Hunter:    return 34
	case .Retriever: return 32
	case .Breaker:   return 30
	case .Blocker:   return 28
	case .Escort:    return 24
	}
	return 24
}

@(private = "file")
est_ticks_to_pos :: proc(b: ^Bots, field_idx: i32, from, to: Vec2, carrying: bool) -> f32 {
	if nav_field_goal_ok(b, field_idx, to, 64.0) {
		t := nav_travel_ticks(b, field_idx, from, carrying)
		if t < NAV_UNREACHABLE * 0.5 do return t
	}
	return utils.length(to - from) / 4.2
}

@(private = "file")
is_alive_enemy :: proc(s: ^game.Soldier, my_team: res.Team) -> bool {
	return s.active && !s.vitals.dead && s.team != my_team && s.team != .Spectator
}

@(private = "file")
nearest_enemy_dist :: proc(w: ^game.World, my_team: res.Team, pos: Vec2) -> f32 {
	best: f32 = 1e9
	for &s in w.soldiers {
		if !is_alive_enemy(&s, my_team) do continue
		d := utils.length(s.body.pos - pos)
		if d < best do best = d
	}
	return best
}

@(private = "file")
nearest_enemy_slot :: proc(w: ^game.World, my_team: res.Team, pos: Vec2, max_dist: f32) -> i32 {
	best_d := max_dist
	best_slot: i32 = -1
	for &s, k in w.soldiers {
		if !is_alive_enemy(&s, my_team) do continue
		d := utils.length(s.body.pos - pos)
		if d < best_d { best_d, best_slot = d, i32(k) }
	}
	return best_slot
}

@(private = "file")
pick_standoff_spot :: proc(b: ^Bots, g: ^game.Game, carrier_pos: Vec2, carrier_hp: f32) -> Vec2 {
	w := &g.world
	metrics := &b.metrics
	if metrics.standoff_count <= 0 do return lib.base_of(g, b.team)

	rot_idx := (b.macro.standoff_ticks / 240) % metrics.standoff_count
	best_score: f32 = -1e9
	best_pos := metrics.standoff_spots[0]
	for i in 0 ..< metrics.standoff_count {
		spot := metrics.standoff_spots[i]
		e_dist := nearest_enemy_dist(w, b.team, spot)
		c_dist := utils.length(spot - carrier_pos)
		score := min(e_dist, 950.0) * 1.8 - c_dist * 0.20
		if e_dist < 420.0 {
			score -= (420.0 - e_dist) * 3.0
		} else if metrics.standoff_count > 1 && i == rot_idx {
			score += 120.0
		}
		if carrier_hp < 120.0 {
			for &th in w.things {
				if th.kind == .Medical_Kit && th.holder == nil && utils.length(th.points[0] - spot) < 180.0 {
					score += 180.0
					break
				}
			}
		}
		if score > best_score { best_score, best_pos = score, spot }
	}
	return best_pos
}

@(private = "file")
pick_pole_blocker :: proc(
	b: ^Bots,
	g: ^game.Game,
	alive_slots: []game.Soldier_Id,
	assigned: ^[game.MAX_PLAYERS]bool,
	own_pole_pos: Vec2,
	have_carrier: bool,
	carrier_home_ticks: f32,
) -> (slot: i32, hold_pole: bool) {
	w := &g.world
	min_enemy_ticks: f32 = NAV_UNREACHABLE
	need_blocker := false

	for &e in w.soldiers {
		if !is_alive_enemy(&e, b.team) do continue
		d := utils.length(e.body.pos - own_pole_pos)
		e_ticks := nav_travel_ticks(b, FIELD_OWN_BASE_NORMAL, e.body.pos, false)
		if e_ticks >= NAV_UNREACHABLE * 0.5 do e_ticks = d / 4.2
		if e_ticks < min_enemy_ticks do min_enemy_ticks = e_ticks
		if have_carrier {
			if d < 360.0 || e_ticks < 88.0 || (carrier_home_ticks < 95.0 && e_ticks < 135.0) do need_blocker = true
		} else if e.vitals.cease_fire <= 10 && d < 165.0 && e_ticks < 34.0 {
			need_blocker = true
		}
	}
	if !need_blocker do return -1, false

	best_slot: i32 = -1
	best_ticks: f32 = NAV_UNREACHABLE
	for s_id in alive_slots {
		if assigned[s_id] do continue
		s := &w.soldiers[s_id]
		t := nav_travel_ticks(b, FIELD_OWN_BASE_NORMAL, s.body.pos, false)
		if t >= NAV_UNREACHABLE * 0.5 do t = utils.length(s.body.pos - own_pole_pos) / 4.2
		if t < best_ticks { best_ticks, best_slot = t, i32(s_id) }
	}
	if best_slot < 0 do return -1, false
	if have_carrier {
		if best_ticks > min_enemy_ticks + 12.0 || best_ticks > carrier_home_ticks + 10.0 do return -1, false
	} else if best_ticks > min_enemy_ticks + 4.0 {
		return -1, false
	}

	b_sol := &w.soldiers[best_slot]
	return best_slot, utils.length(b_sol.body.pos - own_pole_pos) < 12.0 && b_sol.body.on_ground
}

@(private = "file")
evaluate_flag_relay :: proc(
	b: ^Bots,
	g: ^game.Game,
	carrier_id: game.Soldier_Id,
	ours: lib.Flag_View,
	my_home_ticks: f32,
	order: ^Tactical_Order,
) {
	w := &g.world
	me := &w.soldiers[carrier_id]
	if me.pose.body.id == .Roll || me.pose.body.id == .Roll_Back do return
	if w.tick < b.macro.last_pass_tick + 20 && b.macro.last_pass_tick > 0 do return

	eff_hp := me.vitals.health - b.incoming_damage[carrier_id]
	imminent_death := eff_hp < 38.0 && has_clear_enemy_within(g, b.team, me, 360.0)
	hand_pos := me.body.pos + {0, -10}

	best_mate: i32 = -1
	best_score: f32 = -1e9
	best_aim: Vec2

	for k in 0 ..< b.my_count {
		mate_id := b.my_slots[k]
		if mate_id == carrier_id || !lib.alive(w, mate_id) do continue
		mate := &w.soldiers[mate_id]
		if mate.vitals.cease_fire > 0 || mate.carrying.flag_grab_cooldown > 0 || mate.carrying.held != nil do continue

		mate_chest := lib.chest(mate)
		dist := utils.length(mate_chest - hand_pos)
		if dist < 45.0 || dist > 130.0 do continue

		_, blocked := res.ray_cast(&g.polymap, hand_pos, mate_chest, 140.0, res.Ray_Filter{flag = true})
		if blocked do continue

		mate_home_ticks := nav_travel_ticks(b, FIELD_OWN_BASE_FLAGGER, mate.body.pos, true)
		if mate_home_ticks >= NAV_UNREACHABLE * 0.5 {
			mate_home_ticks = utils.length(mate.body.pos - lib.base_of(g, b.team)) / 4.2
		}

		e_near_mate := nearest_enemy_dist(w, b.team, mate.body.pos)
		valid := false
		score: f32 = 0
		if ours.home && ours.found && utils.length(mate.body.pos - ours.pos) < 22.0 && dist <= 130.0 && e_near_mate > 100.0 {
			valid, score = true, 400.0 - dist
		} else if imminent_death && dist <= 115.0 && mate.vitals.health > 80.0 && mate_home_ticks + 12.0 < my_home_ticks && e_near_mate > 120.0 {
			valid, score = true, e_near_mate - mate_home_ticks * 2.0
		}

		if valid && score > best_score {
			best_score, best_mate = score, i32(mate_id)
			dt := clamp(dist / game.FLAG_THROW_POWER, f32(8.0), f32(22.0))
			rel := (mate_chest + mate.body.velocity * dt - hand_pos) - me.body.velocity * dt
			rel.y -= 0.25 * w.gravity * dt * dt
			best_aim = (hand_pos + utils.normalize(rel) * 200.0) if utils.length(rel) > 1.0 else mate_chest
		}
	}
	if best_mate >= 0 {
		order.want_flag_throw = true
		order.flag_throw_aim = best_aim
	}
}

@(private = "file")
has_clear_enemy_within :: proc(g: ^game.Game, my_team: res.Team, me: ^game.Soldier, max_dist: f32) -> bool {
	my_chest := lib.chest(me)
	for &e in g.world.soldiers {
		if is_alive_enemy(&e, my_team) && utils.length(e.body.pos - me.body.pos) < max_dist && lib.shot_clear(g, my_chest, lib.chest(&e)) do return true
	}
	return false
}

@(private = "file")
apply_kit_detours :: proc(b: ^Bots, g: ^game.Game, alive_slots: []game.Soldier_Id, ours: lib.Flag_View, standoff: bool) {
	w := &g.world
	enemy_base := lib.base_of(g, lib.enemy_of(b.team))
	for slot in alive_slots {
		order := &b.macro.orders[slot]
		if order.role == .Blocker do continue
		me := &w.soldiers[slot]
		if order.role == .Carrier && ours.home && ours.found && utils.length(me.body.pos - ours.pos) < 150.0 do continue

		want_med := false
		max_detour: f32 = 0
		if me.carrying.medikit_cooldown <= 0 {
			if order.role == .Carrier && me.vitals.health < (120.0 if standoff else 95.0) {
				want_med, max_detour = true, (130.0 if standoff else 32.0)
			} else if order.role != .Carrier && me.vitals.health < 105.0 {
				want_med, max_detour = true, 50.0
			}
		}

		if want_med {
			direct_t := est_ticks_to_pos(b, order.field_idx, me.body.pos, order.goal_pos, order.carrying_flag)
			best_net := max_detour
			best_kit: Vec2
			found_kit := false
			for &th in w.things {
				if th.kind != .Medical_Kit || th.holder != nil do continue
				kp := th.points[0]
				if order.role == .Carrier && utils.length(kp - enemy_base) < 280.0 do continue
				dk := utils.length(kp - me.body.pos)
				kt := dk / 4.0
				if kt > max_detour + 40.0 || dk >= 220.0 || abs(kp.y - me.body.pos.y) >= 70.0 do continue
				kg := est_ticks_to_pos(b, order.field_idx, kp, order.goal_pos, order.carrying_flag)
				if order.role == .Carrier && !standoff && kg > direct_t + 10.0 do continue
				net := kt + kg - direct_t
				if net >= best_net || !lib.walk_clear(g, b.team, me.body.pos + {0, -8}, kp + {0, -8}, order.carrying_flag) do continue
				best_net, best_kit, found_kit = net, kp, true
			}
			if found_kit {
				order.goal_kind, order.goal_pos, order.goal_radius, order.hold_ground = .Hold_Point, best_kit, 9.0, false
				continue
			}
		}

		if order.role != .Carrier && me.arsenal.grenades == 0 && nearest_enemy_dist(w, b.team, me.body.pos) > 220.0 {
			best_d: f32 = 90.0
			best_kit: Vec2
			found := false
			for &th in w.things {
				if th.kind != .Grenade_Kit || th.holder != nil do continue
				kp := th.points[0]
				if abs(kp.y - me.body.pos.y) >= 55.0 do continue
				d := utils.length(kp - me.body.pos)
				if d < best_d && lib.walk_clear(g, b.team, me.body.pos + {0, -8}, kp + {0, -8}, false) {
					best_d, best_kit, found = d, kp, true
				}
			}
			if found {
				order.goal_kind, order.goal_pos, order.goal_radius, order.hold_ground = .Hold_Point, best_kit, 9.0, false
			}
		}
	}
}
