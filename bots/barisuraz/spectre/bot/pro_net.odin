package bot

import "core:math"

import "sr:core/game"
import "sr:core/utils"
import lib "sdk:lib"

// Encapsulates the 24-input Pro_Macro_Net and 28-input Pro_Micro_Net feature extractors
// with exact feature parity against the distilled int8 Gather weights in pro_weights.odin.

pro_eval_macro :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id) -> (eval: Macro_Eval) {
	w := &g.world
	me := &w.soldiers[slot]
	pos := me.body.pos

	enemy_team := lib.enemy_of(b.team)
	own_base := lib.base_of(g, b.team)
	enemy_base := lib.base_of(g, enemy_team)
	ours := lib.flag_of(w, b.team)
	theirs := lib.flag_of(w, enemy_team)

	flip: f32 = 1.0 if enemy_base.x >= own_base.x else -1.0
	S: f32 = 1000.0

	carrying_flag := false
	ally_carrier_pos := pos
	has_ally_carrier := false
	if holder, held := theirs.holder.?; held {
		if holder == slot {
			carrying_flag = true
		}
		if lib.alive(w, holder) {
			has_ally_carrier = true
			ally_carrier_pos = w.soldiers[holder].body.pos
		}
	}

	own_home := ours.home
	own_carried := ours.holder != nil
	own_loose := !own_home && !own_carried

	enemy_home := theirs.home
	enemy_carried := theirs.holder != nil
	enemy_loose := !enemy_home && !enemy_carried
	standoff := own_carried && enemy_carried

	my_own_d := utils.length(ours.pos - pos)
	my_enemy_d := utils.length(theirs.pos - pos)
	my_base_d := utils.length(own_base - pos)

	ally_alive: i32 = 0
	enemy_alive: i32 = 0
	own_rank: i32 = 0
	enemy_rank: i32 = 0
	enemies_near: i32 = 0
	has_los_enemy := false
	my_chest := lib.chest(me)

	for i in 0 ..< game.MAX_PLAYERS {
		id := game.Soldier_Id(i)
		if !lib.alive(w, id) do continue
		s := &w.soldiers[i]
		if s.team == b.team {
			ally_alive += 1
			if id != slot {
				if utils.length(ours.pos - s.body.pos) < my_own_d {
					own_rank += 1
				}
				if utils.length(theirs.pos - s.body.pos) < my_enemy_d {
					enemy_rank += 1
				}
			}
		} else if s.team == enemy_team {
			enemy_alive += 1
			d := utils.length(s.body.pos - pos)
			if d <= 400.0 {
				enemies_near += 1
			}
			if !has_los_enemy && d <= 900.0 {
				if lib.shot_clear(g, my_chest, lib.chest(s)) {
					has_los_enemy = true
				}
			}
		}
	}

	x: [24]f32
	x[0] = 1.0 if carrying_flag else 0.0
	x[1] = 1.0 if own_home else 0.0
	x[2] = 1.0 if own_carried else 0.0
	x[3] = 1.0 if own_loose else 0.0
	x[4] = 1.0 if enemy_home else 0.0
	x[5] = 1.0 if enemy_carried else 0.0
	x[6] = 1.0 if enemy_loose else 0.0
	x[7] = 1.0 if standoff else 0.0

	x[8] = clamp(me.vitals.health / 150.0, 0.0, 1.5)
	x[9] = f32(min(ally_alive, 3)) / 3.0
	x[10] = f32(min(enemy_alive, 3)) / 3.0

	x[11] = clamp(flip * (ours.pos.x - pos.x) / S, -2.0, 2.0)
	x[12] = clamp((ours.pos.y - pos.y) / S, -2.0, 2.0)
	x[13] = clamp(my_own_d / S, 0.0, 2.0)

	x[14] = clamp(flip * (theirs.pos.x - pos.x) / S, -2.0, 2.0)
	x[15] = clamp((theirs.pos.y - pos.y) / S, -2.0, 2.0)
	x[16] = clamp(my_enemy_d / S, 0.0, 2.0)

	x[17] = clamp(flip * (own_base.x - pos.x) / S, -2.0, 2.0)
	x[18] = clamp(my_base_d / S, 0.0, 2.0)

	x[19] = f32(min(own_rank, 2)) / 2.0
	x[20] = f32(min(enemy_rank, 2)) / 2.0

	x[21] = f32(min(enemies_near, 3)) / 3.0
	x[22] = 1.0 if has_los_enemy else 0.0
	x[23] = clamp(utils.length(ally_carrier_pos - pos) / S, 0.0, 2.0) if has_ally_carrier else 2.0

	eval.role_logits, eval.state_value = pro_macro_eval(&x)
	return
}

pro_eval_micro :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	order: ^Macro_Order,
	hint: ^Duel_Pose_Hint,
	pot_grad: Vec2,
) -> (eval: Micro_Eval) {
	w := &g.world
	me := &w.soldiers[slot]
	pos := me.body.pos
	vel := me.body.velocity

	enemy_team := lib.enemy_of(b.team)
	own_base := lib.base_of(g, b.team)
	ours := lib.flag_of(w, b.team)
	theirs := lib.flag_of(w, enemy_team)
	standoff := ours.holder != nil && theirs.holder != nil

	// Goal direction (gdx, gdy): prefer kinematic potential descent direction when valid.
	gdx, gdy: f32
	grad_len := utils.length(pot_grad)
	if grad_len > 0.01 {
		gdx = (pot_grad.x / grad_len) * 100.0
		gdy = (pot_grad.y / grad_len) * 100.0
	} else {
		to := order.target_pos - pos
		gdx = to.x
		gdy = to.y
	}
	gdist := math.hypot(gdx, gdy)

	facing: f32 = 1.0 if me.body.direction >= 0 else -1.0
	gdir: f32 = facing
	if abs(gdx) > 8.0 {
		gdir = 1.0 if gdx >= 0.0 else -1.0
	}

	gux: f32 = 1.0
	guy: f32 = 0.0
	if gdist > 4.0 {
		inv_g := 1.0 / max(gdist, 1.0)
		gux = gdir * gdx * inv_g
		guy = gdy * inv_g
	}

	// Scan alive enemies and closest ally.
	my_chest := lib.chest(me)
	has_los_enemy := false
	incoming_fire := false
	enemies_near: i32 = 0

	best_los_id: i32 = -1
	best_los_d: f32 = 1e9
	best_any_id: i32 = -1
	best_any_d: f32 = 1e9

	best_ally_id: i32 = -1
	best_ally_d: f32 = 1e9

	for i in 0 ..< game.MAX_PLAYERS {
		id := game.Soldier_Id(i)
		if !lib.alive(w, id) do continue
		s := &w.soldiers[i]
		if s.team == b.team {
			if id != slot {
				d := utils.length(s.body.pos - pos)
				if d < best_ally_d {
					best_ally_d = d
					best_ally_id = i32(i)
				}
			}
		} else if s.team == enemy_team {
			d := utils.length(s.body.pos - pos)
			if d <= 400.0 {
				enemies_near += 1
			}
			if d < best_any_d {
				best_any_d = d
				best_any_id = i32(i)
			}
			los := false
			if hint != nil && hint.nearest_enemy == i32(i) {
				los = hint.has_los
			} else if d <= 850.0 {
				los = lib.shot_clear(g, my_chest, lib.chest(s))
			}
			if los {
				has_los_enemy = true
				if d < best_los_d {
					best_los_d = d
					best_los_id = i32(i)
				}
				if (.Fire in s.controls.buttons) || s.arsenal.fired {
					aim_v := s.controls.aim - s.body.pos
					to_me := pos - s.body.pos
					al := utils.length(aim_v)
					tl := utils.length(to_me)
					if al > 1.0 && tl > 1.0 {
						cos_a := (aim_v.x * to_me.x + aim_v.y * to_me.y) / (al * tl)
						if cos_a > 0.88 {
							incoming_fire = true
						}
					}
				}
			}
		}
	}

	ene_id := best_los_id if has_los_enemy else best_any_id
	ene_dx: f32 = 0.0
	ene_dy: f32 = 0.0
	ene_dist: f32 = 1200.0
	ene_vx: f32 = 0.0
	ene_vy: f32 = 0.0
	if ene_id >= 0 {
		es := &w.soldiers[ene_id]
		ene_dx = es.body.pos.x - pos.x
		ene_dy = es.body.pos.y - pos.y
		ene_dist = math.hypot(ene_dx, ene_dy)
		ene_vx = es.body.velocity.x
		ene_vy = es.body.velocity.y
	}

	ally_dx: f32 = 0.0
	ally_dist: f32 = 1200.0
	if best_ally_id >= 0 {
		al := &w.soldiers[best_ally_id]
		ally_dx = al.body.pos.x - pos.x
		ally_dist = best_ally_d
	}

	max_jet := max(f32(g.polymap.jet_fuel), 1.0)
	max_ammo := max(f32(g.resources.weapons[me.arsenal.primary.weapon].stats.ammo), 1.0)

	x: [28]f32
	x[0] = gux
	x[1] = guy
	x[2] = clamp(gdir * vel.x / 10.0, -2.0, 2.0)
	x[3] = clamp(vel.y / 10.0, -2.0, 2.0)
	x[4] = clamp(utils.length(vel) / 10.0, 0.0, 2.0)
	x[5] = 1.0 if me.body.on_ground else 0.0
	x[6] = 1.0 if facing * gdir > 0.0 else -1.0
	x[7] = clamp(f32(me.body.jet_fuel) / max_jet, 0.0, 1.0)
	x[8] = 1.0 if me.controls.stance == .Crouch else 0.0
	x[9] = 1.0 if me.controls.stance == .Prone else 0.0
	x[10] = 1.0 if order.carrying_flag else 0.0
	x[11] = clamp(me.vitals.health / 150.0, 0.0, 1.5)
	x[12] = clamp(f32(me.arsenal.primary.ammo) / max_ammo, 0.0, 1.0)
	x[13] = 1.0 if me.arsenal.primary.reload_count > 0 else 0.0
	x[14] = 1.0 if me.arsenal.primary.fire_count == 0 else 0.0
	x[15] = f32(min(me.arsenal.grenades, 2)) / 2.0
	x[16] = 1.0 if has_los_enemy else 0.0
	x[17] = clamp(gdir * ene_dx / 600.0, -2.0, 2.0)
	x[18] = clamp(ene_dy / 600.0, -2.0, 2.0)
	x[19] = clamp(ene_dist / 600.0, 0.0, 2.0)
	x[20] = clamp(gdir * ene_vx / 10.0, -2.0, 2.0)
	x[21] = clamp(ene_vy / 10.0, -2.0, 2.0)
	x[22] = f32(min(enemies_near, 3)) / 3.0
	x[23] = 1.0 if incoming_fire else 0.0
	x[24] = clamp(gdir * ally_dx / 600.0, -2.0, 2.0)
	x[25] = clamp(ally_dist / 600.0, 0.0, 2.0)
	x[26] = clamp(utils.length(own_base - pos) / 1000.0, 0.0, 2.0)
	x[27] = 1.0 if standoff else 0.0

	logits := pro_micro_eval(&x)
	eval.logits = logits

	max_l := logits[0]
	for i in 1 ..< MICRO_COUNT {
		if logits[i] > max_l do max_l = logits[i]
	}
	sum: f32 = 0.0
	for i in 0 ..< MICRO_COUNT {
		e := math.exp(logits[i] - max_l)
		eval.priors[i] = e
		sum += e
	}
	inv := 1.0 / max(sum, 1e-6)
	for i in 0 ..< MICRO_COUNT {
		eval.priors[i] *= inv
	}
	return
}
