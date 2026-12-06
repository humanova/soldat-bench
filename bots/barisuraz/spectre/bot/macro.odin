package bot

import "core:math"

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

Macro_Memory :: struct {
	respawn_eta:    [game.MAX_PLAYERS]u32,
	last_role:      [game.MAX_PLAYERS]Macro_Role,
	has_last_role:  [game.MAX_PLAYERS]bool,
	standoff_ticks: i32,
	last_pass_tick: u32,
}

macro_new_round :: proc(b: ^Bots, g: ^game.Game) {
	b.macro = {}
}

// High-DPS mobile Gather loadout: Desert Eagles (0 movement inaccuracy, 46t TTK,
// 22t backflip window) + USSOCOM (39t mobile finisher), respecting guns_off.
macro_loadout :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout {
	off := g.world.rules.guns_off
	primaries := [5]res.Weapon{.Desert_Eagles, .MP5, .AK74, .Ruger77, .Steyr_AUG}
	secondaries := [3]res.Weapon{.USSOCOM, .LAW, .Knife}

	primary := res.Weapon.Desert_Eagles
	for w in primaries {
		if !(w in off) {
			primary = w
			break
		}
	}
	secondary := res.Weapon.USSOCOM
	for w in secondaries {
		if !(w in off) {
			secondary = w
			break
		}
	}
	return {primary = primary, secondary = secondary}
}

macro_hear :: proc(b: ^Bots, g: ^game.Game) {
	tick := g.world.tick
	rulings := g.output.rulings.data[:g.output.rulings.len]
	for r in rulings {
		switch ev in r {
		case game.Kill:
			b.macro.respawn_eta[ev.target] = tick + u32(max(ev.respawn, 0))
		case game.Respawn:
			b.macro.respawn_eta[ev.target] = 0
		case game.Flag_Capture:
			b.macro.standoff_ticks = 0
		case game.Flag_Return:
			b.macro.standoff_ticks = 0
		case game.Flag_Throw:
			if b.mine[ev.soldier] {
				b.macro.last_pass_tick = tick
			}
		case game.Damage, game.Gun_Drop, game.Knife_Land, game.Flag_Grab, game.Pickup, game.Thing_Respawn:
		}
	}
}

macro_role_label :: proc(r: Macro_Role) -> (title: string, goal: string) {
	switch r {
	case .Carrier_Score:
		return "Carrier", "bring enemy flag home"
	case .Carrier_Kite:
		return "Kiter", "hold flag and survive standoff"
	case .Attacker:
		return "Attacker", "break enemy base and take flag"
	case .Interceptor:
		return "Hunter", "intercept enemy flag carrier"
	case .Retriever:
		return "Retriever", "touch-return our loose flag"
	case .Support_Guard:
		return "Guard", "protect flag and escort carrier"
	}
	return "Guard", "hold position"
}

@(private = "file")
log_softmax_6 :: proc(logits: [MACRO_COUNT]f32) -> (out: [MACRO_COUNT]f32) {
	m := logits[0]
	for i in 1 ..< MACRO_COUNT {
		if logits[i] > m do m = logits[i]
	}
	sum: f32 = 0.0
	for i in 0 ..< MACRO_COUNT {
		sum += math.exp(logits[i] - m)
	}
	log_z := m + math.ln(max(sum, 1e-6))
	for i in 0 ..< MACRO_COUNT {
		out[i] = logits[i] - log_z
	}
	return
}

@(private = "file")
point_seg_dist :: proc(p, a, b: Vec2) -> f32 {
	ab := b - a
	ab2 := ab.x * ab.x + ab.y * ab.y
	if ab2 <= 1e-4 do return utils.length(p - a)
	ap := p - a
	t := clamp((ap.x * ab.x + ap.y * ab.y) / ab2, 0.0, 1.0)
	proj := a + ab * t
	return utils.length(p - proj)
}

@(private = "file")
choose_standoff_perch :: proc(b: ^Bots, g: ^game.Game, carrier_pos: Vec2, own_base: Vec2) -> Vec2 {
	w := &g.world
	enemy_team := lib.enemy_of(b.team)
	perches := potential_perches(b.pot)
	if len(perches) == 0 do return own_base

	best_pos := perches[0]
	best_score: f32 = -1e9
	for p in perches {
		min_enemy_d: f32 = 1200.0
		for i in 0 ..< game.MAX_PLAYERS {
			id := game.Soldier_Id(i)
			if !lib.alive(w, id) || w.soldiers[i].team != enemy_team do continue
			d := utils.length(w.soldiers[i].body.pos - p)
			if d < min_enemy_d do min_enemy_d = d
		}
		d_me := utils.length(p - carrier_pos)
		d_base := utils.length(p - own_base)
		score := min(min_enemy_d, 700.0) * 1.3 - d_me * 0.35 - d_base * 0.25
		if score > best_score {
			best_score = score
			best_pos = p
		}
	}
	return best_pos
}

@(private = "file")
check_flag_throw :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	own_home: bool,
) -> (do_throw: bool, aim: Vec2) {
	w := &g.world
	me := &w.soldiers[slot]
	if me.carrying.flag_grab_cooldown > 0 do return false, {}
	if w.tick <= b.macro.last_pass_tick + 25 do return false, {}

	pos := me.body.pos
	my_chest := lib.chest(me)
	enemy_team := lib.enemy_of(b.team)

	my_eta, grad := potential_sample(b.pot, POT_HOME_CARRIER, pos)

	// (a) Clean Ally Relay: healthy teammate >= 55 ticks closer to home with clear lane & no interceptor.
	if own_home && my_eta < POT_INF * 0.5 {
		best_ally: i32 = -1
		best_gain: f32 = 55.0
		for i in 0 ..< b.n_slots {
			aid := b.slots[i]
			if aid == slot || !lib.alive(w, aid) do continue
			ally := &w.soldiers[aid]
			if ally.vitals.cease_fire > 0 || ally.vitals.health < 90.0 do continue

			d := utils.length(ally.body.pos - pos)
			if d < 90.0 || d > 300.0 do continue

			ally_eta, _ := potential_sample(b.pot, POT_HOME_CARRIER, ally.body.pos)
			gain := my_eta - ally_eta
			if gain < best_gain do continue

			if !lib.shot_clear(g, my_chest, lib.chest(ally)) do continue
			if !lib.walk_clear(g, b.team, pos + Vec2{0, -8}, ally.body.pos + Vec2{0, -8}, false) do continue

			// Reject if any alive enemy is within 170 px of the pass segment.
			seg_safe := true
			for k in 0 ..< game.MAX_PLAYERS {
				eid := game.Soldier_Id(k)
				if !lib.alive(w, eid) || w.soldiers[k].team != enemy_team do continue
				if point_seg_dist(w.soldiers[k].body.pos, pos, ally.body.pos) < 170.0 {
					seg_safe = false
					break
				}
			}
			if !seg_safe do continue

			best_gain = gain
			best_ally = i32(aid)
		}

		if best_ally >= 0 {
			ally := &w.soldiers[best_ally]
			lead := ally.body.pos + ally.body.velocity * 8.0 + Vec2{0, -26}
			return true, lead
		}
	}

	// (b) Only_Flaggers Gate Toss (ctf_Catch): descent ray blocked with flag=true yet open with flag=false.
	gl := utils.length(grad)
	if gl > 0.1 {
		gdir := grad / gl
		a := pos + Vec2{0, -8}
		ahead := a + gdir * 42.0
		if !lib.walk_clear(g, b.team, a, ahead, true) && lib.walk_clear(g, b.team, a, ahead, false) {
			check_pt := pos + gdir * 75.0
			gate_safe := true
			for k in 0 ..< game.MAX_PLAYERS {
				eid := game.Soldier_Id(k)
				if !lib.alive(w, eid) || w.soldiers[k].team != enemy_team do continue
				if utils.length(w.soldiers[k].body.pos - check_pt) < 150.0 {
					gate_safe = false
					break
				}
			}
			if gate_safe {
				return true, pos + gdir * 220.0 + Vec2{0, -24}
			}
		}
	}

	return false, {}
}

@(private = "file")
find_opportunistic_medikit :: proc(b: ^Bots, g: ^game.Game, pos: Vec2, carrying: bool) -> (found: bool, kit_pos: Vec2) {
	w := &g.world
	best_d: f32 = 170.0
	a := pos + Vec2{0, -8}
	for &th in w.things {
		if th.kind != .Medical_Kit do continue
		kp := th.points[0]
		d := utils.length(kp - pos)
		if d >= best_d do continue
		if !lib.walk_clear(g, b.team, a, kp + Vec2{0, -8}, carrying) do continue
		best_d = d
		kit_pos = kp
		found = true
	}
	return
}

// Evaluates all 6^3 = 216 joint 3-soldier role assignments combining tempered Pro_Macro_Net
// log-priors, geodesic ETA from Potential_Map, and offensive Gather CTF invariants.
macro_assign :: proc(b: ^Bots, g: ^game.Game) {
	w := &g.world
	enemy_team := lib.enemy_of(b.team)
	own_base := lib.base_of(g, b.team)
	enemy_base := lib.base_of(g, enemy_team)
	ours := lib.flag_of(w, b.team)
	theirs := lib.flag_of(w, enemy_team)

	own_home := ours.home
	own_carried := ours.holder != nil
	own_loose := !own_home && !own_carried

	enemy_home := theirs.home
	enemy_carried := theirs.holder != nil
	enemy_loose := !enemy_home && !enemy_carried
	standoff := own_carried && enemy_carried

	if standoff {
		b.macro.standoff_ticks += 1
	} else {
		b.macro.standoff_ticks = 0
	}

	enemy_carrier_id: i32 = -1
	enemy_carrier_pos := ours.pos
	enemy_carrier_vel: Vec2
	if h, ok := ours.holder.?; ok && lib.alive(w, h) {
		enemy_carrier_id = i32(h)
		enemy_carrier_pos = w.soldiers[h].body.pos
		enemy_carrier_vel = w.soldiers[h].body.velocity
	}

	ally_carrier_id: i32 = -1
	ally_carrier_pos := theirs.pos
	if h, ok := theirs.holder.?; ok && lib.alive(w, h) {
		ally_carrier_id = i32(h)
		ally_carrier_pos = w.soldiers[h].body.pos
	}

	// Dynamic potential requests for potential_refresh_dynamic.
	intercept_cutoff := enemy_carrier_pos
	if own_carried && enemy_carrier_id >= 0 {
		if utils.length(enemy_carrier_pos - enemy_base) > 220.0 {
			intercept_cutoff = enemy_carrier_pos * 0.75 + enemy_base * 0.25 + enemy_carrier_vel * 8.0
		} else {
			intercept_cutoff = enemy_carrier_pos + enemy_carrier_vel * 8.0
		}
	}

	b.dyn_reqs = {}
	if own_carried {
		b.dyn_reqs[0] = {
			active   = true,
			target   = intercept_cutoff,
			carrying = false,
		}
	} else if own_loose {
		b.dyn_reqs[0] = {
			active   = true,
			target   = ours.pos,
			carrying = false,
		}
	}

	escort_pos := own_base * 0.65 + theirs.pos * 0.35
	if enemy_loose {
		b.dyn_reqs[1] = {
			active   = true,
			target   = theirs.pos,
			carrying = false,
		}
	} else if ally_carrier_id >= 0 {
		to_home := ours.pos - ally_carrier_pos
		hl := utils.length(to_home)
		if hl > 140.0 {
			escort_pos = ally_carrier_pos + (to_home / hl) * 140.0
		} else {
			escort_pos = ours.pos if own_home else own_base
		}
		b.dyn_reqs[1] = {
			active   = true,
			target   = escort_pos,
			carrying = false,
		}
	}

	// Tight pole threat: alive enemy (cease_fire <= 15) within 310 px of actual home flag pole (ours.pos).
	pole_threat := false
	pole_threat_enemy: i32 = -1
	if own_home {
		best_ed: f32 = 310.0
		for i in 0 ..< game.MAX_PLAYERS {
			id := game.Soldier_Id(i)
			if !lib.alive(w, id) || w.soldiers[i].team != enemy_team do continue
			if w.soldiers[i].vitals.cease_fire > 15 do continue
			d := utils.length(w.soldiers[i].body.pos - ours.pos)
			if d < best_ed {
				best_ed = d
				pole_threat = true
				pole_threat_enemy = i32(i)
			}
		}
	}

	// Evaluate Pro_Macro_Net + geodesic ETAs for each alive friendly soldier.
	alive_flag: [SPECTRE_SLOTS]bool
	is_carrier: [SPECTRE_SLOTS]bool
	evals: [SPECTRE_SLOTS]Macro_Eval
	log_p: [SPECTRE_SLOTS][MACRO_COUNT]f32
	eta_enemy: [SPECTRE_SLOTS]f32
	eta_home: [SPECTRE_SLOTS]f32
	eta_intercept: [SPECTRE_SLOTS]f32
	eta_retrieve: [SPECTRE_SLOTS]f32
	eta_support: [SPECTRE_SLOTS]f32

	alive_count: i32 = 0
	val_sum: f32 = 0.0
	for k in 0 ..< b.n_slots {
		slot := b.slots[k]
		if !lib.alive(w, slot) do continue
		alive_flag[k] = true
		alive_count += 1
		is_carrier[k] = (i32(slot) == ally_carrier_id)

		evals[k] = pro_eval_macro(b, g, slot)
		log_p[k] = log_softmax_6(evals[k].role_logits)
		val_sum += evals[k].state_value

		pos := w.soldiers[slot].body.pos
		e_enemy, _ := potential_sample(b.pot, POT_ENEMY_FREE, pos)
		e_home, _ := potential_sample(b.pot, POT_HOME_FREE, pos)
		if e_enemy >= POT_INF * 0.5 {
			e_enemy = utils.length(theirs.pos - pos) / 3.2
		}
		if e_home >= POT_INF * 0.5 {
			e_home = utils.length(ours.pos - pos) / 3.2
		}
		eta_enemy[k] = utils.length(theirs.pos - pos) / 3.2 if enemy_loose else e_enemy
		eta_home[k] = e_home
		eta_intercept[k] = utils.length(enemy_carrier_pos - pos) / 3.2
		eta_retrieve[k] = utils.length(ours.pos - pos) / 3.2
		if pole_threat {
			eta_support[k] = utils.length(ours.pos - pos) / 3.2
		} else {
			eta_support[k] = utils.length(escort_pos - pos) / 3.2
		}
	}

	if alive_count == 0 do return
	team_value := val_sum / f32(alive_count)

	// Per-slot per-role individual utility (tempered Pro_Macro_Net + hard CTF invariants).
	NEG_INF :: f32(-1e9)
	indiv: [SPECTRE_SLOTS][MACRO_COUNT]f32
	for k in 0 ..< SPECTRE_SLOTS {
		for r in 0 ..< MACRO_COUNT {
			indiv[k][r] = NEG_INF
		}
		if i32(k) >= b.n_slots || !alive_flag[k] {
			indiv[k][int(Macro_Role.Attacker)] = 0.0
			continue
		}
		slot := b.slots[k]
		for r_idx in 0 ..< MACRO_COUNT {
			role := Macro_Role(r_idx)

			if is_carrier[k] {
				if own_home && role != .Carrier_Score do continue
				if !own_home && role != .Carrier_Kite do continue
			} else {
				if role == .Carrier_Score || role == .Carrier_Kite do continue
				if role == .Retriever && !own_loose do continue
				if role == .Interceptor && !own_carried do continue
			}

			// Tempered pro prior so spawn-half location bias never traps respawners in Support_Guard.
			score := 0.55 * clamp(log_p[k][r_idx], -2.2, 0.0)
			switch role {
			case .Carrier_Score, .Carrier_Kite:
				score += 5.0
			case .Attacker:
				score -= 0.008 * min(eta_enemy[k], 800.0)
			case .Interceptor:
				score -= 0.010 * min(eta_intercept[k], 800.0)
			case .Retriever:
				score -= 0.012 * min(eta_retrieve[k], 800.0)
			case .Support_Guard:
				score -= 0.008 * min(eta_support[k], 800.0)
			}

			if b.macro.has_last_role[slot] && b.macro.last_role[slot] == role {
				score += 0.30
			}
			indiv[k][r_idx] = score
		}
	}

	// Exhaustive joint search over all 6^3 = 216 assignments.
	best_total := NEG_INF
	best_roles: [SPECTRE_SLOTS]Macro_Role = {.Attacker, .Attacker, .Attacker}

	for r0 in 0 ..< MACRO_COUNT {
		s0 := indiv[0][r0]
		if s0 <= NEG_INF * 0.5 do continue
		for r1 in 0 ..< MACRO_COUNT {
			s1 := indiv[1][r1]
			if s1 <= NEG_INF * 0.5 do continue
			for r2 in 0 ..< MACRO_COUNT {
				s2 := indiv[2][r2]
				if s2 <= NEG_INF * 0.5 do continue

				tuple := [SPECTRE_SLOTS]Macro_Role{Macro_Role(r0), Macro_Role(r1), Macro_Role(r2)}
				cnt: [MACRO_COUNT]i32
				for k in 0 ..< b.n_slots {
					if alive_flag[k] {
						cnt[int(tuple[k])] += 1
					}
				}

				syn: f32 = 0.0
				n_att := cnt[int(Macro_Role.Attacker)]
				n_int := cnt[int(Macro_Role.Interceptor)]
				n_ret := cnt[int(Macro_Role.Retriever)]
				n_grd := cnt[int(Macro_Role.Support_Guard)]

				if own_loose {
					if n_ret == 1 {
						syn += 7.0
					} else if n_ret == 2 {
						syn += 4.0
					} else if n_ret >= 3 {
						syn += 1.0
					} else {
						syn -= 7.0
					}
					if n_grd >= 1 {
						syn -= 6.0
					}
				} else if standoff {
					// 1 Carrier_Kite + 2 Interceptors pincer.
					if n_int >= 2 {
						syn += 10.0
					} else if n_int == 1 {
						syn += 6.0
					} else {
						syn -= 6.0
					}
					if n_att >= 1 {
						syn -= 4.0
					}
					if n_grd >= 2 {
						syn -= 10.0
					}
				} else if own_carried {
					// Enemy-only carry: 2 Interceptors + 1 Attacker counter-grab.
					if n_int == 2 && n_att == 1 {
						syn += 9.0
					} else if n_int >= 2 {
						syn += 7.0
					} else if n_int == 1 && n_att >= 1 {
						syn += 5.5
					} else if n_int == 1 {
						syn += 4.0
					} else {
						syn -= 8.0
					}
					if n_grd >= 1 {
						syn -= 6.0
					}
				} else if enemy_carried && own_home {
					// We carry and own flag is home.
					if pole_threat {
						if n_grd == 1 {
							syn += 8.0
						} else if n_grd > 1 {
							syn -= 10.0
						} else {
							syn -= 5.0
						}
					} else {
						if n_grd == 1 {
							syn += 4.0
						} else if n_grd >= 2 {
							syn -= 10.0
						}
					}
					if n_att >= 1 {
						syn += 2.5
					}
				} else if enemy_loose {
					if pole_threat {
						if n_grd == 1 {
							syn += 8.0
						} else if n_grd > 1 {
							syn -= 10.0
						} else {
							syn -= 4.0
						}
					} else if n_grd >= 1 {
						syn -= 4.0
					}
					if n_att >= 2 {
						syn += 6.5
					} else if n_att == 1 {
						syn += 4.5
					} else {
						syn -= 6.0
					}
				} else {
					// Neutral (own_home && enemy_home).
					if pole_threat {
						if n_grd == 1 {
							syn += 8.0
						} else if n_grd > 1 {
							syn -= 10.0
						} else {
							syn -= 5.0
						}
						if n_att >= 2 {
							syn += 4.5
						}
					} else {
						// Offensive push: 3 Attackers by default; 2 Att + 1 mid-choke Guard only when losing state_value.
						if n_att >= 3 || (alive_count < 3 && n_att == alive_count) {
							syn += 8.0
						} else if n_att == 2 && n_grd == 1 {
							syn += 5.5 if team_value < -0.20 else 2.5
						}
						if n_grd >= 2 {
							syn -= 12.0
						}
					}
				}

				total := s0 + s1 + s2 + syn
				if total > best_total {
					best_total = total
					best_roles = tuple
				}
			}
		}
	}

	// Materialize Macro_Order for each alive friendly soldier.
	for k in 0 ..< b.n_slots {
		slot := b.slots[k]
		if !alive_flag[k] {
			b.orders[slot] = {}
			continue
		}
		role := best_roles[k]
		b.macro.last_role[slot] = role
		b.macro.has_last_role[slot] = true

		me := &w.soldiers[slot]
		pos := me.body.pos
		ord := Macro_Order{
			role        = role,
			focus_enemy = -1,
			macro_value = evals[k].state_value,
		}

		switch role {
		case .Carrier_Score:
			ord.pot_id = POT_HOME_CARRIER
			ord.target_pos = ours.pos if ours.home else own_base
			ord.arrive_radius = 12.0
			ord.carrying_flag = true
			ord.urgency = 1.65
			ord.caution = 0.65
			ord.do_flag_throw, ord.flag_throw_aim = check_flag_throw(b, g, slot, true)

		case .Carrier_Kite:
			perch := choose_standoff_perch(b, g, pos, own_base)
			min_enemy_d: f32 = 1e9
			for ei in 0 ..< game.MAX_PLAYERS {
				eid := game.Soldier_Id(ei)
				if !lib.alive(w, eid) || w.soldiers[ei].team != enemy_team do continue
				d := utils.length(w.soldiers[ei].body.pos - pos)
				if d < min_enemy_d do min_enemy_d = d
			}
			ord.pot_id = POT_STANDOFF
			ord.target_pos = perch
			ord.arrive_radius = 28.0
			ord.carrying_flag = true
			ord.anchor_hold = (utils.length(pos - perch) < 44.0 && min_enemy_d > 380.0)
			ord.urgency = 1.35 if min_enemy_d <= 380.0 else 0.90
			ord.caution = 1.40
			ord.do_flag_throw, ord.flag_throw_aim = check_flag_throw(b, g, slot, false)

		case .Attacker:
			ord.pot_id = POT_DYN_1 if enemy_loose else POT_ENEMY_FREE
			ord.target_pos = theirs.pos
			ord.arrive_radius = 14.0
			ord.goal_is_enemy_flag = !enemy_carried
			ord.urgency = 1.40 if enemy_loose else 1.25
			ord.caution = 0.40

		case .Interceptor:
			ord.pot_id = POT_DYN_0
			ord.target_pos = enemy_carrier_pos if utils.length(pos - enemy_carrier_pos) < 220.0 else intercept_cutoff
			ord.target_vel = enemy_carrier_vel
			ord.arrive_radius = 18.0
			ord.focus_enemy = enemy_carrier_id
			ord.urgency = 1.60
			ord.caution = 0.30

		case .Retriever:
			ord.pot_id = POT_DYN_0
			ord.target_pos = ours.pos
			ord.arrive_radius = 14.0
			ord.urgency = 1.70
			ord.caution = 0.35

		case .Support_Guard:
			if pole_threat {
				// Exact flag pole body-block (< 4 px).
				ord.pot_id = POT_HOME_FREE
				ord.target_pos = ours.pos
				ord.arrive_radius = 4.0
				ord.anchor_hold = true
				ord.focus_enemy = pole_threat_enemy
				ord.urgency = 1.50
				ord.caution = 0.40
			} else if ally_carrier_id >= 0 {
				ord.pot_id = POT_DYN_1
				ord.target_pos = escort_pos
				ord.arrive_radius = 44.0
				ord.urgency = 1.20
				ord.caution = 0.45
			} else {
				// Mid/choke patrol — never camp spawn.
				ord.pot_id = POT_ENEMY_FREE
				ord.target_pos = escort_pos
				ord.arrive_radius = 48.0
				ord.anchor_hold = false
				ord.urgency = 1.00
				ord.caution = 0.50
			}
		}

		// Opportunistic medikit pickup for wounded non-pole-blocking soldiers.
		pole_blocking := (ord.role == .Support_Guard && pole_threat)
		hp_thresh: f32 = 115.0 if ord.role == .Carrier_Kite else 85.0
		if !pole_blocking && me.carrying.medikit_cooldown <= 0 && me.vitals.health <= hp_thresh {
			if found_kit, kit_pos := find_opportunistic_medikit(b, g, pos, ord.carrying_flag); found_kit {
				ord.target_pos = kit_pos
				ord.arrive_radius = 10.0
				ord.anchor_hold = false
			}
		}

		b.orders[slot] = ord
	}
}
