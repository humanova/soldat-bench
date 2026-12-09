package bot

import "core:math"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

K_GREN_V2          :: #config(K_GREN_V2, 2)
K_GREN_GUARD       :: #config(K_GREN_GUARD, 1)
K_GREN_CARRY_ALLOW :: #config(K_GREN_CARRY_ALLOW, 0)
K_GREN_LOS_GUARD   :: f32(#config(K_GREN_LOS_GUARD, 420))
K_GREN_ABORT_PX    :: f32(#config(K_GREN_ABORT_PX, 280))

GREN_ANGLES          :: 11
GREN_MIN_RANGE       :: f32(88.0)
GREN_MAX_RANGE       :: f32(520.0)
GREN_FRIENDLY_SAFE_R :: f32(108.0)
GREN_SIM_TICKS       :: i32(180)
GREN_FUEL_MARGIN     :: i64(2_200_000)

@(rodata)
GREN_ANGLE_OFFSETS := [GREN_ANGLES]f32 {
	-1.15, -0.92, -0.70, -0.48, -0.24, 0.0, 0.24, 0.48, 0.70, 0.92, 1.15,
}

@(private = "file")
pre_collision_throw_kinematics :: #force_inline proc(w: ^game.World, me: ^game.Soldier) -> (pos, vel: Vec2) {
	v := me.body.velocity + me.body.forces + Vec2{0, w.gravity}
	pos = me.body.pos + v
	vel = v * game.SOLDIER_DAMPING + me.body.next_push
	return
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
	when K_GREN_CARRY_ALLOW == 0 {
		if order.carrying_flag {
			if !order.hold_ground && me.pose.body.id != .Throw do return false, cur_buttons, cur_aim
			if utils.length(move.next_pos - lib.base_of(g, b.team)) < 260.0 do return false, cur_buttons, cur_aim
		}
	}
	ns := &b.combat.nade[slot]
	body := &me.pose.body
	p_pos, p_vel := pre_collision_throw_kinematics(w, me)
	hand := me.arsenal.throw_hand
	if hand.x == 0 && hand.y == 0 do hand = game.soldier_pose(g.resources.animations, me, p_pos)[14]

	if body.id == .Throw {
		frame := body.frame
		if ns.target_slot < 0 || !b.threat.enemies[ns.target_slot].active {
			new_tgt := pick_gren_target(b, g, slot, order, p_pos)
			if new_tgt >= 0 {
				ns.target_slot = new_tgt
			} else if frame < 15 {
				ns.planned_score = 0
				ns.target_slot = -1
				return true, cur_buttons - {.Throw, .Fire}, cur_aim
			}
		}
		// Check if an enemy popped into close open gunfight while we are cooking
		close_los_enemy := false
		if me.arsenal.primary.ammo > 0 {
			my_chest := p_pos + hitbox_center_offset(me.controls.stance)
			for ei in 0 ..< game.MAX_PLAYERS {
				if !b.threat.enemies[ei].active do continue
				e := &w.soldiers[ei]
				if e.vitals.cease_fire > 4 do continue
				ec := e.body.pos + hitbox_center_offset(e.controls.stance)
				if utils.length(ec - my_chest) < K_GREN_ABORT_PX && !ray_blocked(&g.polymap, my_chest, ec, me.team) {
					close_los_enemy = true
					break
				}
			}
		}
		if frame < 15 {
			if close_los_enemy {
				ns.planned_score = 0
				ns.target_slot = -1
				return true, cur_buttons - {.Throw, .Fire}, cur_aim
			}
			dir := ns.planned_dir
			if ns.target_slot >= 0 && b.threat.enemies[ns.target_slot].active {
				_, ec := enemy_pred_pos_at(b, g, ns.target_slot, 24)
				if d := utils.normalize(ec - hand); d != {} do dir = d
			}
			if dir.x == 0 && dir.y == 0 do dir = {f32(me.body.direction), -0.35}
			return true, (cur_buttons - {.Fire}) + {.Throw}, hand + dir * 3000.0 - p_vel
		}
		// Past frame 15: release early if enemy rushes into open LoS, or at optimal cook frame (18..35)
		check_now := frame >= 24 || frame == 18 || frame == 21 || close_los_enemy
		if check_now {
			tgt := ns.target_slot
			if tgt >= 0 && b.threat.enemies[tgt].active && lib.instructions_left() > order.hard_stop_fuel + 700_000 {
				best_sc, best_dir, best_safe := solve_gren_fan(b, g, slot, p_pos, p_vel, hand, tgt, frame, 0)
				e_hp := w.soldiers[tgt].vitals.health
				thresh := min(e_hp, f32(92.0)) if !close_los_enemy else f32(45.0)
				if best_safe && (best_sc >= thresh || frame >= 35 || (close_los_enemy && frame >= 20)) {
					ns.planned_score = 0
					ns.target_slot = -1
					return true, cur_buttons - {.Throw, .Fire}, hand + best_dir * 3000.0 - p_vel
				}
				if best_safe && best_sc > 0 {
					ns.planned_dir = best_dir
				}
			}
			if frame >= 35 || (close_los_enemy && frame >= 22) {
				alt_sc: f32 = 0
				alt_dir := ns.planned_dir
				alt_safe := false
				if lib.instructions_left() > order.hard_stop_fuel + 600_000 {
					for ei in 0 ..< game.MAX_PLAYERS {
						if !b.threat.enemies[ei].active || i32(ei) == tgt do continue
						if utils.length(w.soldiers[ei].body.pos - p_pos) > GREN_MAX_RANGE + 80.0 do continue
						sc, dr, sf := solve_gren_fan(b, g, slot, p_pos, p_vel, hand, i32(ei), frame, 0)
						if sf && sc > alt_sc {
							alt_sc, alt_dir, alt_safe = sc, dr, true
						}
					}
				}
				if alt_safe || frame >= 35 {
					rel_dir := alt_dir if alt_safe else ns.planned_dir
					if rel_dir.x == 0 && rel_dir.y == 0 do rel_dir = {f32(me.body.direction) * 0.5, -0.86}
					ns.planned_score = 0
					ns.target_slot = -1
					return true, cur_buttons - {.Throw, .Fire}, hand + rel_dir * 3000.0 - p_vel
				}
			}
		}
		dir := ns.planned_dir
		if dir.x == 0 && dir.y == 0 do dir = {f32(me.body.direction), -0.35}
		return true, (cur_buttons - {.Fire}) + {.Throw}, hand + dir * 3000.0 - p_vel
	}

	if !me.arsenal.grenade_can_throw || lib.instructions_left() <= order.hard_stop_fuel + GREN_FUEL_MARGIN {
		return false, cur_buttons, cur_aim
	}
	when K_GREN_GUARD > 0 {
		l_id := me.pose.legs.id
		if body.id == .Prone || body.id == .Prone_Move || body.id == .Get_Up ||
		   l_id == .Prone || l_id == .Prone_Move || l_id == .Get_Up || l_id == .Roll_Back {
			return false, cur_buttons, cur_aim
		}
	}
	if order.role == .Retriever && utils.length(order.goal_pos - p_pos) < 220.0 {
		return false, cur_buttons, cur_aim
	}
	if (w.tick + u32(slot)) % 4 != 0 {
		return false, cur_buttons, cur_aim
	}
	ns.last_scan_tick = w.tick
	ours := lib.flag_of(w, b.team)
	my_chest := p_pos + hitbox_center_offset(me.controls.stance)
	reloading := me.arsenal.primary.ammo == 0

	// Never stop shooting in an open gunfight (< 540px LoS) while we have ammo!
	if K_GREN_LOS_GUARD > 0 && !reloading {
		for ei in 0 ..< game.MAX_PLAYERS {
			if !b.threat.enemies[ei].active do continue
			e := &w.soldiers[ei]
			if e.vitals.cease_fire > 10 do continue
			ec := e.body.pos + hitbox_center_offset(e.controls.stance)
			if utils.length(ec - my_chest) < K_GREN_LOS_GUARD && !ray_blocked(&g.polymap, my_chest, ec, me.team) {
				return false, cur_buttons, cur_aim
			}
		}
	}

	best_tgt: i32 = -1
	best_score: f32 = 0.0
	best_dir: Vec2
	best_frame: i32 = 36
	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		if e.vitals.cease_fire > 36 do continue
		d := utils.length(e.body.pos - p_pos)
		if d < GREN_MIN_RANGE || d > GREN_MAX_RANGE do continue
		mate_throwing := false
		for k in i32(0) ..< b.my_count {
			aid := b.my_slots[k]
			if aid == slot || !lib.alive(w, aid) do continue
			if w.soldiers[aid].pose.body.id == .Throw && b.combat.nade[aid].target_slot == i32(ei) {
				mate_throwing = true
				break
			}
		}
		if mate_throwing do continue
		if lib.instructions_left() <= order.hard_stop_fuel + 1_200_000 do break

		// Test 2 smart cook frames based on distance (saves fuel while covering close banks + long throws!)
		cook_frames := [2]i32{22, 30} if d < 240.0 else [2]i32{36, 28}
		sc: f32 = 0
		dr: Vec2
		safe := false
		chosen_f: i32 = cook_frames[0]
		for cf in cook_frames {
			c_sc, c_dr, c_sf := solve_gren_fan(b, g, slot, p_pos, p_vel, hand, i32(ei), cf, 0)
			if c_sf && c_sc > sc {
				sc, dr, safe, chosen_f = c_sc, c_dr, true, cf
				if sc >= e.vitals.health do break
			}
		}
		if !safe || sc < 62.0 do continue
		prio := sc
		if holder, held := ours.holder.?; held && int(holder) == ei do prio += 130.0
		if sc >= e.vitals.health do prio += 45.0
		if order.focus_target == i32(ei) do prio += 25.0
		if prio > best_score {
			best_score, best_dir, best_tgt, best_frame = prio, dr, i32(ei), chosen_f
		}
	}
	if best_tgt >= 0 {
		ns.planned_dir = best_dir
		ns.target_frame = best_frame
		ns.planned_score = best_score
		ns.target_slot = best_tgt
		return true, (cur_buttons - {.Fire}) + {.Throw}, hand + best_dir * 3000.0 - p_vel
	}
	return false, cur_buttons, cur_aim
}

@(private = "file")
pick_gren_target :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, order: ^Tactical_Order, my_pos: Vec2) -> i32 {
	w := &g.world
	ours := lib.flag_of(w, b.team)
	best_tgt: i32 = -1
	best_p: f32 = -1e9
	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		if e.vitals.cease_fire > 30 do continue
		d := utils.length(e.body.pos - my_pos)
		if d < GREN_MIN_RANGE || d > GREN_MAX_RANGE do continue
		p := 560.0 - d
		if holder, held := ours.holder.?; held && int(holder) == ei do p += 300.0
		if order.focus_target == i32(ei) do p += 80.0
		if p > best_p { best_p, best_tgt = p, i32(ei) }
	}
	return best_tgt
}

@(private = "file")
solve_gren_fan :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, p_pos, p_vel, hand: Vec2, target_slot, release_frame, delay_ticks: i32,
) -> (best_dmg: f32, best_dir: Vec2, ok: bool) {
	_, pred_c := enemy_pred_pos_at(b, g, target_slot, min(delay_ticks + 22, i32(55)))
	to_e := pred_c - hand
	base_ang := math.atan2(to_e.y, to_e.x)
	tgt_hp := g.world.soldiers[target_slot].vitals.health
	for i in 0 ..< GREN_ANGLES {
		off := GREN_ANGLE_OFFSETS[i]
		ang := base_ang - off if to_e.x < 0 else base_ang + off
		cdir := Vec2{math.cos(ang), math.sin(ang)}
		dmg, safe := eval_grenade_full(b, g, slot, p_pos, p_vel, hand, cdir, target_slot, release_frame, delay_ticks)
		if safe && dmg > best_dmg {
			best_dmg, best_dir, ok = dmg, cdir, true
			if best_dmg >= max(tgt_hp, f32(150.0)) do break
		}
	}
	return
}

// Simulates full 180t bounce physics + direct leg (1.0x = 167 dmg) / chest (0.63x) contact + timed/collider splash!
@(private = "file")
eval_grenade_full :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, proj_pos, proj_vel, hand_now, aim_dir: Vec2, target_slot, release_frame, delay_ticks: i32,
) -> (dmg: f32, safe: bool) {
	w, pm := &g.world, &g.polymap
	me := &w.soldiers[slot]
	frag := &g.resources.weapons[.Frag_Grenade].stats
	hand := hand_now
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
	safe_r2 := GREN_FRIENDLY_SAFE_R * GREN_FRIENDLY_SAFE_R
	blast_r2 := game.FRAG_EXPLOSION_RADIUS * game.FRAG_EXPLOSION_RADIUS

	exp_pos: Vec2
	exp_t: i32 = -1
	direct_slot: i32 = -1
	direct_mod: f32 = 0.0

	for t in i32(0) ..< GREN_SIM_TICKS {
		if abs(pos.x) > bound || abs(pos.y) > bound do return 0, false
		next_p := pos + vel
		total_t := delay_ticks + t
		// Direct body contact check (first 80t where motion prediction is sharp)
		if t < 80 {
			for ei in 0 ..< game.MAX_PLAYERS {
				if !b.threat.enemies[ei].active || w.soldiers[ei].vitals.cease_fire > total_t do continue
				ep, ec := enemy_pred_pos_at(b, g, i32(ei), total_t)
				dx := pos.x - ec.x
				dy := pos.y - ec.y
				if dx * dx + dy * dy > 1600.0 do continue
				legs_p := ep + Vec2{-2.0, -3.0}
				if seg_circle_hit(pos, next_p, legs_p, game.PART_RADIUS + 1.0) {
					exp_pos, exp_t, direct_slot, direct_mod = legs_p, t, i32(ei), 1.0
					break
				} else if seg_circle_hit(pos, next_p, ec, game.PART_RADIUS + 1.0) {
					exp_pos, exp_t, direct_slot, direct_mod = ec, t, i32(ei), 0.63
					break
				}
			}
			if exp_t >= 0 do break
		}
		frag_bounce_step(pm, me.team, &pos, &vel)
		if t > 2 {
			if cp, ok := hit_any_collider(pm, pos, pos + vel); ok {
				exp_pos, exp_t = cp, t
				break
			}
		}
		if t + 1 == GREN_SIM_TICKS {
			exp_pos, exp_t = pos, t
			break
		}
		vel.y += grav
		pos += vel
		vel *= game.BULLET_DAMPING
	}
	if exp_t < 0 do return 0, false

	// Check safety against self and ALL friendly soldiers
	total_exp_t := delay_ticks + exp_t
	for k in i32(0) ..< b.my_count {
		aid := b.my_slots[k]
		fs := &w.soldiers[aid]
		if !fs.active || fs.vitals.dead do continue
		fp := fs.body.pos + fs.body.velocity * f32(min(total_exp_t, i32(28))) + Vec2{0, -9.0}
		fd := exp_pos - fp
		if fd.x * fd.x + fd.y * fd.y < safe_r2 do return 0, false
		// Also check current pos of thrower in case standing still / bouncing back
		if aid == slot {
			fd0 := exp_pos - (proj_pos + Vec2{0, -9.0})
			if fd0.x * fd0.x + fd0.y * fd0.y < safe_r2 do return 0, false
		}
	}

	// Score total expected damage across ALL enemies caught in blast (discounted for late timed blasts)
	time_conf: f32 = 1.0 if direct_slot >= 0 else clamp(1.0 - f32(exp_t) * 0.0038, 0.35, 0.85)
	tot_score: f32 = 0.0
	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active || w.soldiers[ei].vitals.cease_fire > total_exp_t do continue
		if i32(ei) == direct_slot {
			dm := (frag.damage / 9.0) * direct_mod
			tot_score += dm
			continue
		}
		ep, ec := enemy_pred_pos_at(b, g, i32(ei), min(total_exp_t, i32(55)))
		// For timed explosions (> 80t), only credit splash if enemy is relatively slow / holding near area
		if direct_slot < 0 && exp_t > 80 {
			espd := utils.length(w.soldiers[ei].body.velocity)
			if espd > 3.2 do continue
		}
		legs_p := ep + Vec2{-2.0, -3.0}
		dl := exp_pos - legs_p
		dc := exp_pos - ec
		d2l := dl.x * dl.x + dl.y * dl.y
		d2c := dc.x * dc.x + dc.y * dc.y
		best_d2 := min(d2l, d2c)
		if best_d2 < blast_r2 {
			mod: f32 = 1.0 if d2l <= d2c else 0.63
			dm := min((frag.damage / (math.sqrt(best_d2) + 1.0)) * mod, 167.0)
			tot_score += dm * time_conf
		}
	}
	_ = target_slot
	return tot_score, tot_score > 0.0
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
	pts: [HAZARD_TRACK_LEN]Vec2
	pts[0] = pos
	tlen: i32 = 1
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
				if t + 1 < HAZARD_TRACK_LEN {
					pts[t + 1] = sp
					tlen = t + 2
				}
				break
			}
		}
		if direct do break
		frag_bounce_step(pm, oteam, &pos, &vel)
		if (blt.timeout - t) < game.GRENADE_TIMEOUT - 2 {
			if p, ok := hit_any_collider(pm, pos, pos + vel); ok {
				exp_pos, ticks_left = p, t
				if t + 1 < HAZARD_TRACK_LEN {
					pts[t + 1] = p
					tlen = t + 2
				}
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
		if t + 1 < HAZARD_TRACK_LEN {
			pts[t + 1] = pos
			tlen = t + 2
		}
	}
	if ticks_left < 0 do return
	frag_dmg := g.resources.weapons[.Frag_Grenade].stats.damage
	if b.threat.hazard_count < MAX_HAZARDS {
		b.threat.hazards[b.threat.hazard_count] = Hazard{
			kind = .Frag_Grenade, owner = blt.owner, pos = blt.pos, vel = blt.velocity,
			explode_pos = exp_pos, ticks_left = ticks_left, track_len = tlen, pts = pts,
			blast_radius = game.FRAG_EXPLOSION_RADIUS, peak_damage = frag_dmg / 9.0,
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
