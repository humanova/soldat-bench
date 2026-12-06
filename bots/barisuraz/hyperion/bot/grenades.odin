package bot

import "core:math"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

GREN_ANGLES          :: 11
GREN_MIN_RANGE       :: f32(85.0)
GREN_MAX_RANGE       :: f32(500.0)
GREN_LOS_DUEL_GUARD  :: f32(560.0)
GREN_FRIENDLY_SAFE_R :: f32(105.0)
GREN_MAX_SIM_TICKS   :: i32(160)
GREN_FUEL_MARGIN     :: i64(2_000_000)

@(rodata)
GREN_ANGLE_OFFSETS := [GREN_ANGLES]f32 {
	-0.96, -0.78, -0.60, -0.44, -0.28, -0.14, 0.0, 0.14, 0.28, 0.44, 0.62,
}

grenade_decide :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, order: ^Tactical_Order, move: ^Move_Plan, cur_buttons: game.Buttons, cur_aim: Vec2,
) -> (override: bool, buttons: game.Buttons, aim: Vec2) {
	w := &g.world
	me := &w.soldiers[slot]
	if !me.active || me.vitals.dead || me.arsenal.grenades <= 0 || me.vitals.cease_fire >= 0 {
		return false, cur_buttons, cur_aim
	}
	if is_rolling(&me.pose.body) || me.pose.body.id == .Change || me.pose.body.id == .Melee {
		return false, cur_buttons, cur_aim
	}

	// Running Carriers must never start a 36-tick .Throw windup that blocks backflips and guns!
	if order.carrying_flag {
		if !order.hold_ground && me.pose.body.id != .Throw do return false, cur_buttons, cur_aim
		if utils.length(move.next_pos - lib.base_of(g, b.team)) < 260.0 do return false, cur_buttons, cur_aim
	}

	ns := &b.combat.nade[slot]
	body := &me.pose.body
	my_chest := move.next_pos + hitbox_center_offset(me.controls.stance)

	// Case A: Already winding up a grenade throw (body.id == .Throw)
	if body.id == .Throw {
		frame := body.frame
		hand := me.arsenal.throw_hand

		// Free < frame 15 abort: spends 0 grenades and restores gun instantly if close enemy enters LOS!
		if frame < 15 {
			if me.arsenal.primary.ammo > 0 {
				for ei in 0 ..< game.MAX_PLAYERS {
					if !b.threat.enemies[ei].active do continue
					e := &w.soldiers[ei]
					if e.vitals.cease_fire > 4 do continue
					ec := e.body.pos + hitbox_center_offset(e.controls.stance)
					if utils.length(ec - my_chest) < 300.0 && !ray_blocked(&g.polymap, my_chest, ec, me.team) {
						ns.planned_score = 0
						return true, cur_buttons - {.Throw, .Fire}, cur_aim
					}
				}
			}
			dir := ns.planned_dir
			if dir.x == 0 && dir.y == 0 do dir = {f32(me.body.direction), -0.35}
			return true, (cur_buttons - {.Fire}) + {.Throw}, hand + dir * 3000.0 - move.next_vel
		}

		// Frame >= 15: check < 340 px LOS emergency release
		enemy_close_los := false
		for ei in 0 ..< game.MAX_PLAYERS {
			if !b.threat.enemies[ei].active do continue
			e := &w.soldiers[ei]
			if e.vitals.cease_fire > 10 do continue
			ec := e.body.pos + hitbox_center_offset(e.controls.stance)
			if utils.length(ec - my_chest) < 340.0 && !ray_blocked(&g.polymap, my_chest, ec, me.team) {
				enemy_close_los = true
				break
			}
		}

		best_now_score: f32 = -1e9
		best_now_safe := false
		best_now_dir := ns.planned_dir
		if best_now_dir.x == 0 && best_now_dir.y == 0 do best_now_dir = {f32(me.body.direction), -0.35}

		if lib.instructions_left() > order.hard_stop_fuel + 600_000 {
			base_ang := math.atan2(best_now_dir.y, best_now_dir.x)
			for da in ([5]f32{0.0, -0.10, 0.10, -0.22, 0.22}) {
				ang := base_ang + da
				cdir := Vec2{math.cos(ang), math.sin(ang)}
				sc, safe := eval_grenade_throw(b, g, slot, move, hand, cdir, frame, 0)
				if safe && sc > best_now_score do best_now_score, best_now_dir, best_now_safe = sc, cdir, true
			}
		}

		if enemy_close_los {
			rel_dir := best_now_dir if best_now_safe else Vec2{f32(me.body.direction) * 0.4, -0.92}
			ns.planned_score = 0
			return true, cur_buttons - {.Throw, .Fire}, hand + rel_dir * 3000.0 - move.next_vel
		}

		best_later := best_now_score
		if frame < 36 && lib.instructions_left() > order.hard_stop_fuel + 900_000 {
			nf := min(frame + 5, i32(36))
			if sc_l, ok_l := eval_grenade_throw(b, g, slot, move, hand, best_now_dir, nf, nf - frame); ok_l && sc_l > best_later + 12.0 {
				best_later = sc_l
			}
		}

		if frame >= 36 || (best_now_safe && best_now_score >= 45.0 && (frame >= ns.target_frame || best_now_score >= best_later)) {
			rel_dir := best_now_dir if best_now_safe else Vec2{f32(me.body.direction) * 0.5, -0.86}
			ns.planned_score = 0
			return true, cur_buttons - {.Throw, .Fire}, hand + rel_dir * 3000.0 - move.next_vel
		}

		ns.planned_dir = best_now_dir
		return true, (cur_buttons - {.Fire}) + {.Throw}, hand + best_now_dir * 3000.0 - move.next_vel
	}

	// Case B: Not yet throwing — duel/role guards + Pro_Micro_Net cadence
	if !me.arsenal.grenade_can_throw || lib.instructions_left() <= order.hard_stop_fuel + GREN_FUEL_MARGIN {
		return false, cur_buttons, cur_aim
	}
	if order.role == .Retriever && utils.length(order.goal_pos - move.next_pos) < 260.0 {
		return false, cur_buttons, cur_aim
	}

	gren_prior := move.micro_priors[int(Pro_Micro_Action.Grenade)]
	scan_period: u32 = 2 if gren_prior >= 0.08 else 4
	if w.tick - ns.last_scan_tick < scan_period && (w.tick + u32(slot)) % scan_period != 0 {
		return false, cur_buttons, cur_aim
	}
	ns.last_scan_tick = w.tick

	// < 560 px Cooldown LOS Duel Guard
	ours := lib.flag_of(w, b.team)
	best_tgt, best_prio := -1, f32(-1e9)
	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		if e.vitals.cease_fire > 20 do continue
		ec := e.body.pos + hitbox_center_offset(e.controls.stance)
		d := utils.length(ec - my_chest)
		if d < GREN_LOS_DUEL_GUARD && e.vitals.cease_fire <= 10 && !ray_blocked(&g.polymap, my_chest, ec, me.team) {
			return false, cur_buttons, cur_aim
		}
		if d >= GREN_MIN_RANGE && d <= GREN_MAX_RANGE {
			p := 100.0 - abs(d - 260.0) * 0.22
			if holder, held := ours.holder.?; held && int(holder) == ei do p += 75.0
			if order.focus_target == i32(ei) do p += 30.0
			if p > best_prio do best_prio, best_tgt = p, ei
		}
	}
	if best_tgt < 0 do return false, cur_buttons, cur_aim

	hand := me.arsenal.throw_hand
	if hand.x == 0 && hand.y == 0 do hand = game.soldier_pose(g.resources.animations, me, move.next_pos)[14]

	_, pred_c := enemy_pred_pos_at(b, g, i32(best_tgt), 26)
	to_e := pred_c - hand
	base_ang := math.atan2(to_e.y, to_e.x)

	best_score: f32 = 0.0
	best_dir: Vec2
	best_frame: i32 = 28

	for hf in ([3]i32{20, 28, 36}) {
		if lib.instructions_left() <= order.hard_stop_fuel + 1_000_000 do break
		for i in 0 ..< GREN_ANGLES {
			if lib.instructions_left() <= order.hard_stop_fuel + 800_000 do break
			ang := base_ang + GREN_ANGLE_OFFSETS[i]
			cdir := Vec2{math.cos(ang), math.sin(ang)}
			if sc, safe := eval_grenade_throw(b, g, slot, move, hand, cdir, hf, hf); safe && sc > best_score {
				best_score, best_dir, best_frame = sc, cdir, hf
			}
		}
	}

	threshold: f32 = 58.0 if gren_prior >= 0.08 else 65.0
	te := &w.soldiers[best_tgt]
	if holder, held := ours.holder.?; held && int(holder) == best_tgt {
		threshold = 45.0
	} else if utils.length(te.body.pos - lib.base_of(g, lib.enemy_of(b.team))) < 160.0 ||
	          utils.length(te.body.pos - lib.base_of(g, b.team)) < 160.0 {
		threshold = 45.0
	}

	if best_score >= threshold {
		ns.planned_dir, ns.target_frame, ns.planned_score, ns.target_slot = best_dir, best_frame, best_score, i32(best_tgt)
		return true, (cur_buttons - {.Fire}) + {.Throw}, hand + best_dir * 3000.0 - move.next_vel
	}
	return false, cur_buttons, cur_aim
}

@(private = "file")
eval_grenade_throw :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, move: ^Move_Plan, hand_now, aim_dir: Vec2, release_frame, delay_ticks: i32,
) -> (score: f32, safe: bool) {
	w, pm := &g.world, &g.polymap
	me := &w.soldiers[slot]
	frag := &g.resources.weapons[.Frag_Grenade].stats

	proj_vel := move.next_vel
	proj_pos := move.next_pos + proj_vel * f32(delay_ticks) * 0.6
	hand := hand_now + proj_vel * f32(delay_ticks) * 0.6

	// Exact Soldat grenade arc warp (soldier_combat.odin:500-513)
	dir := utils.normalize(aim_dir)
	if dir == {} do return 0, false
	sx: f32 = 1.0 if dir.x > 0 else (-1.0 if dir.x < 0 else 0.0)
	arc := sx / 8.0 * (1.0 - abs(dir.y))
	dir = utils.normalize(Vec2{dir.x + math.sin(dir.y * game.PI / 2.0) * arc, dir.y - math.sin(dir.x * game.PI / 2.0) * arc})

	vel := dir * (f32(release_frame) / frag.speed)
	if release_frame < 24 do vel *= 0.65
	vel += proj_vel * frag.inherited_velocity

	origin := Vec2{hand.x + vel.x * 3.0, hand.y - 2.0 + vel.y * 3.0}
	if _, inside := res.inside_solid(pm, origin, false); inside do return 0, false
	if _, blk := res.ray_cast(pm, Vec2{proj_pos.x, proj_pos.y - 12.0}, origin, 50.0, res.Ray_Filter{bullet = true, team = me.team}); blk {
		return 0, false
	}

	pos := origin
	grav := w.gravity * game.BULLET_GRAVITY
	bound := f32(pm.sector_reach * pm.sector_size - 10)
	exp_pos, exp_tick, direct_enemy, direct_legs := pos, GREN_MAX_SIM_TICKS, -1, false

	for t in i32(0) ..< GREN_MAX_SIM_TICKS {
		if abs(pos.x) > bound || abs(pos.y) > bound do return 0, false
		next_p := pos + vel
		total_t := delay_ticks + t

		hit_e := false
		for ei in 0 ..< game.MAX_PLAYERS {
			if !b.threat.enemies[ei].active || w.soldiers[ei].vitals.cease_fire > total_t do continue
			ep, ec := enemy_pred_pos_at(b, g, i32(ei), total_t)
			legs_p := ep + Vec2{-2.0, -3.0}
			if seg_circle_hit(pos, next_p, legs_p, 8.0) {
				exp_pos, exp_tick, direct_enemy, direct_legs, hit_e = legs_p, t, ei, true, true
				break
			}
			if seg_circle_hit(pos, next_p, ec, 8.0) {
				exp_pos, exp_tick, direct_enemy, direct_legs, hit_e = ec, t, ei, false, true
				break
			}
		}
		if hit_e do break

		frag_bounce_step(pm, me.team, &pos, &vel)
		if t > 2 {
			if p, ok := hit_any_collider(pm, pos, pos + vel); ok {
				exp_pos, exp_tick = p, t
				break
			}
		}
		if t + 1 == GREN_MAX_SIM_TICKS {
			exp_pos, exp_tick = pos, t
			break
		}
		vel.y += grav
		pos += vel
		vel *= game.BULLET_DAMPING
	}

	total_exp_t := delay_ticks + exp_tick

	// Strict 105 px friendly blast veto
	safe_r2 := GREN_FRIENDLY_SAFE_R * GREN_FRIENDLY_SAFE_R
	for k in i32(0) ..< b.my_count {
		fs := &w.soldiers[b.my_slots[k]]
		if !fs.active || fs.vitals.dead do continue
		fp := fs.body.pos + fs.body.velocity * f32(min(total_exp_t, i32(30))) + Vec2{0, -9.0}
		d := exp_pos - fp
		if d.x * d.x + d.y * d.y < safe_r2 do return 0, false
	}

	blast_r2 := game.FRAG_EXPLOSION_RADIUS * game.FRAG_EXPLOSION_RADIUS
	total_dmg: f32 = 0.0
	ours := lib.flag_of(w, b.team)
	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active || w.soldiers[ei].vitals.cease_fire > total_exp_t do continue
		_, ec := enemy_pred_pos_at(b, g, i32(ei), total_exp_t)
		d := exp_pos - ec
		d2 := d.x * d.x + d.y * d.y
		if d2 >= blast_r2 do continue

		dist := math.sqrt(d2)
		mod: f32 = 0.63
		if ei == direct_enemy {
			mod = 1.0 if direct_legs else 0.63
			dist = 8.0
		}
		tf := clamp(1.15 - f32(total_exp_t) * 0.0045, 0.45, 1.0)
		if holder, held := ours.holder.?; held && int(holder) == ei do tf *= 1.5
		total_dmg += min((1.0 / (dist + 1.0)) * frag.damage * mod, w.soldiers[ei].vitals.health + 20.0) * tf
	}
	return total_dmg, true
}

frag_bounce_step :: proc(pm: ^res.Poly_Map, team: res.Team, pos, vel: ^Vec2) {
	steps := max(int(max(abs(vel.x), abs(vel.y)) / 3.0), 1)
	step := vel^ * (1.0 / f32(steps))
	for k in 0 ..< steps {
		probe := pos^ + step * f32(k)
		for idx in res.polygons_near(pm, probe) {
			poly := &pm.polygons[idx]
			if !bullet_poly_solid(poly.type, team) do continue
			if res.point_in_polygon_edges(probe, poly) {
				normal, dist, _ := res.closest_edge(poly, pos^)
				pos^ = probe
				vel^ = (vel^ - utils.normalize(normal) * dist) * game.GRENADE_SURFACE_COEFFICIENT
				return
			}
		}
	}
}

sim_active_frag :: proc(b: ^Bots, g: ^game.Game, blt: ^game.Bullet, oteam: res.Team, is_ours: bool, grav, bound: f32) {
	w, pm := &g.world, &g.polymap
	pos, vel := blt.pos, blt.velocity
	timeout := min(blt.timeout, i32(180))
	exp_pos, ticks_left, direct_slot := pos, timeout, -1

	for t in i32(0) ..< timeout {
		if abs(pos.x) > bound || abs(pos.y) > bound {
			ticks_left = -1
			break
		}
		next_p := pos + vel
		direct := false
		for si in 0 ..< game.MAX_PLAYERS {
			s := &w.soldiers[si]
			if !s.active || s.vitals.dead || s.team == .Spectator || s.vitals.cease_fire >= 0 do continue
			if game.Soldier_Id(si) == blt.owner && (blt.timeout - t) >= game.GRENADE_TIMEOUT - 50 do continue
			sp := s.body.pos + s.body.velocity * f32(min(t, i32(30))) + Vec2{-2.0, -9.0}
			if seg_circle_hit(pos, next_p, sp, 11.0) {
				exp_pos, ticks_left, direct_slot, direct = sp, t, si, true
				break
			}
		}
		if direct do break
		frag_bounce_step(pm, oteam, &pos, &vel)
		if (blt.timeout - t) < game.GRENADE_TIMEOUT - 2 {
			if p, ok := hit_any_collider(pm, pos, pos + vel); ok {
				exp_pos, ticks_left = p, t
				break
			}
		}
		if t + 1 == timeout {
			exp_pos, ticks_left = pos, t
			break
		}
		vel.y += grav
		pos += vel
		vel *= game.BULLET_DAMPING
	}
	if ticks_left < 0 do return

	frag_dmg := g.resources.weapons[.Frag_Grenade].stats.damage
	if b.threat.hazard_count < MAX_HAZARDS {
		b.threat.hazards[b.threat.hazard_count] = Hazard{
			kind = .Frag_Grenade, owner = blt.owner, pos = blt.pos, vel = blt.velocity,
			explode_pos = exp_pos, ticks_left = ticks_left, blast_radius = game.FRAG_EXPLOSION_RADIUS, peak_damage = frag_dmg / 9.0,
		}
		b.threat.hazard_count += 1
	}
	if is_ours {
		r2 := game.FRAG_EXPLOSION_RADIUS * game.FRAG_EXPLOSION_RADIUS
		for ei in 0 ..< game.MAX_PLAYERS {
			if !b.threat.enemies[ei].active || w.soldiers[ei].vitals.cease_fire >= 0 do continue
			_, ep := enemy_pred_pos_at(b, g, i32(ei), ticks_left)
			d := exp_pos - ep
			d2 := d.x * d.x + d.y * d.y
			if d2 < r2 {
				mod: f32 = 0.85 if ei == direct_slot else 0.63
				b.incoming_damage[ei] += (1.0 / (math.sqrt(d2) + 1.0)) * frag_dmg * mod * 0.75
			}
		}
	}
}
