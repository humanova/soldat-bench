package bot

import "core:math"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

K_GREN_V2            :: #config(K_GREN_V2, 2)
K_GREN_GUARD         :: #config(K_GREN_GUARD, 1)
K_GREN_CARRY_ALLOW   :: #config(K_GREN_CARRY_ALLOW, 0)
K_GREN_LOS_GUARD     :: f32(#config(K_GREN_LOS_GUARD, 260))
K_GREN_ABORT_PX      :: f32(#config(K_GREN_ABORT_PX, 180))

GREN_ANGLES          :: 11
GREN_MIN_RANGE       :: f32(90.0)
GREN_MAX_RANGE       :: f32(430.0)
GREN_FRIENDLY_SAFE_R :: f32(105.0)
GREN_CONTACT_TICKS   :: i32(65)
GREN_FUEL_MARGIN     :: i64(2_000_000)

@(rodata)
GREN_ANGLE_OFFSETS := [GREN_ANGLES]f32 {
	-1.00, -0.80, -0.60, -0.40, -0.20, 0.0, 0.20, 0.40, 0.60, 0.80, 1.00,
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
	hand := me.arsenal.throw_hand
	if hand.x == 0 && hand.y == 0 do hand = game.soldier_pose(g.resources.animations, me, move.next_pos)[14]

	// Case A: Already winding up a grenade throw (body.id == .Throw)
	if body.id == .Throw {
		frame := body.frame

		// Target died mid-windup: try to retarget another enemy in reach, else abort cleanly if < frame 15
		if ns.target_slot < 0 || !b.threat.enemies[ns.target_slot].active {
			new_tgt := pick_gren_target(b, g, slot, order, move.next_pos)
			if new_tgt >= 0 {
				ns.target_slot = new_tgt
			} else if frame < 15 {
				ns.planned_score = 0
				ns.target_slot = -1
				return true, cur_buttons - {.Throw, .Fire}, cur_aim
			}
		}

		if frame < 15 {
			// Free < frame 15 abort (0 grenades lost) if a close enemy pops into LOS while we have gun ammo
			when K_GREN_ABORT_PX > 0 {
				if me.arsenal.primary.ammo > 0 {
					my_chest := move.next_pos + hitbox_center_offset(me.controls.stance)
					for ei in 0 ..< game.MAX_PLAYERS {
						if !b.threat.enemies[ei].active do continue
						e := &w.soldiers[ei]
						if e.vitals.cease_fire > 4 do continue
						ec := e.body.pos + hitbox_center_offset(e.controls.stance)
						if utils.length(ec - my_chest) < K_GREN_ABORT_PX && !ray_blocked(&g.polymap, my_chest, ec, me.team) {
							ns.planned_score = 0
							ns.target_slot = -1
							return true, cur_buttons - {.Throw, .Fire}, cur_aim
						}
					}
				}
			}
			dir := ns.planned_dir
			if ns.target_slot >= 0 && b.threat.enemies[ns.target_slot].active {
				_, ec := enemy_pred_pos_at(b, g, ns.target_slot, 24)
				if d := utils.normalize(ec - hand); d != {} do dir = d
			}
			if dir.x == 0 && dir.y == 0 do dir = {f32(me.body.direction), -0.35}
			return true, (cur_buttons - {.Fire}) + {.Throw}, hand + dir * 3000.0 - move.next_vel
		}

		// Frame >= 24 (full speed, not 0.65x slow lob): solve full 11-angle fan at current frame
		if frame >= 24 {
			tgt := ns.target_slot
			if tgt >= 0 && b.threat.enemies[tgt].active && lib.instructions_left() > order.hard_stop_fuel + 600_000 {
				best_sc, best_dir, best_safe := solve_contact_fan(b, g, slot, move, hand, tgt, frame, 0)
				e_hp := w.soldiers[tgt].vitals.health
				if best_safe && (best_sc >= min(e_hp, f32(100.0)) || frame >= 35) {
					ns.planned_score = 0
					ns.target_slot = -1
					return true, cur_buttons - {.Throw, .Fire}, hand + best_dir * 3000.0 - move.next_vel
				}
				if best_safe && best_sc > 0 {
					ns.planned_dir = best_dir
				}
			}
			// Fallback at frame >= 35: check any other enemy in reach before releasing
			if frame >= 35 {
				alt_sc: f32 = 0
				alt_dir := ns.planned_dir
				alt_safe := false
				if lib.instructions_left() > order.hard_stop_fuel + 600_000 {
					for ei in 0 ..< game.MAX_PLAYERS {
						if !b.threat.enemies[ei].active || i32(ei) == tgt do continue
						if utils.length(w.soldiers[ei].body.pos - move.next_pos) > GREN_MAX_RANGE + 80.0 do continue
						sc, dr, sf := solve_contact_fan(b, g, slot, move, hand, i32(ei), frame, 0)
						if sf && sc > alt_sc {
							alt_sc, alt_dir, alt_safe = sc, dr, true
						}
					}
				}
				rel_dir := alt_dir if alt_safe else ns.planned_dir
				if rel_dir.x == 0 && rel_dir.y == 0 do rel_dir = {f32(me.body.direction) * 0.5, -0.86}
				ns.planned_score = 0
				ns.target_slot = -1
				return true, cur_buttons - {.Throw, .Fire}, hand + rel_dir * 3000.0 - move.next_vel
			}
		}

		dir := ns.planned_dir
		if dir.x == 0 && dir.y == 0 do dir = {f32(me.body.direction), -0.35}
		return true, (cur_buttons - {.Fire}) + {.Throw}, hand + dir * 3000.0 - move.next_vel
	}

	// Case B: Not yet throwing
	if !me.arsenal.grenade_can_throw || lib.instructions_left() <= order.hard_stop_fuel + GREN_FUEL_MARGIN {
		return false, cur_buttons, cur_aim
	}
	// Do not start a throw while lying down or getting up (would cancel before frame 15)
	when K_GREN_GUARD > 0 {
		l_id := me.pose.legs.id
		if body.id == .Prone || body.id == .Prone_Move || body.id == .Get_Up ||
		   l_id == .Prone || l_id == .Prone_Move || l_id == .Get_Up || l_id == .Roll_Back {
			return false, cur_buttons, cur_aim
		}
	}
	if order.role == .Retriever && utils.length(order.goal_pos - move.next_pos) < 220.0 {
		return false, cur_buttons, cur_aim
	}

	// Staggered scan every 4 ticks across our 3 soldiers (cheap & fast)
	if (w.tick + u32(slot)) % 4 != 0 {
		return false, cur_buttons, cur_aim
	}
	ns.last_scan_tick = w.tick

	// Scan all enemies in 90-430 px range, prioritizing enemy carrier and avoiding teammate double-throws
	ours := lib.flag_of(w, b.team)
	my_chest := move.next_pos + hitbox_center_offset(me.controls.stance)
	reloading := me.arsenal.primary.ammo == 0

	// LOS duel guard: if we have gun ammo and a close live enemy is in direct LOS, keep shooting Deagles
	// instead of locking ourselves in a 35-tick throw windup (unless we're reloading)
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

	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		if e.vitals.cease_fire > 30 do continue
		d := utils.length(e.body.pos - move.next_pos)
		if d < GREN_MIN_RANGE || d > GREN_MAX_RANGE do continue

		// Skip if a teammate is already winding up a throw at this same enemy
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

		if lib.instructions_left() <= order.hard_stop_fuel + 1_000_000 do break
		sc, dr, safe := solve_contact_fan(b, g, slot, move, hand, i32(ei), 36, 0)
		if !safe || sc < 60.0 do continue

		// Priority: enemy carrier > lethal > higher damage
		prio := sc
		if holder, held := ours.holder.?; held && int(holder) == ei do prio += 120.0
		if sc >= e.vitals.health do prio += 40.0
		if order.focus_target == i32(ei) do prio += 25.0
		if prio > best_score {
			best_score, best_dir, best_tgt = prio, dr, i32(ei)
		}
	}

	if best_tgt >= 0 {
		ns.planned_dir = best_dir
		ns.target_frame = 36
		ns.planned_score = best_score
		ns.target_slot = best_tgt
		return true, (cur_buttons - {.Fire}) + {.Throw}, hand + best_dir * 3000.0 - move.next_vel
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
		if e.vitals.cease_fire > 25 do continue
		d := utils.length(e.body.pos - my_pos)
		if d < GREN_MIN_RANGE || d > GREN_MAX_RANGE do continue
		p := 500.0 - d
		if holder, held := ours.holder.?; held && int(holder) == ei do p += 300.0
		if order.focus_target == i32(ei) do p += 80.0
		if p > best_p { best_p, best_tgt = p, i32(ei) }
	}
	return best_tgt
}

@(private = "file")
solve_contact_fan :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, move: ^Move_Plan, hand: Vec2, target_slot, release_frame, delay_ticks: i32,
) -> (best_dmg: f32, best_dir: Vec2, ok: bool) {
	_, pred_c := enemy_pred_pos_at(b, g, target_slot, 20)
	to_e := pred_c - hand
	base_ang := math.atan2(to_e.y, to_e.x)
	tgt_hp := g.world.soldiers[target_slot].vitals.health

	for i in 0 ..< GREN_ANGLES {
		off := GREN_ANGLE_OFFSETS[i]
		ang := base_ang - off if to_e.x < 0 else base_ang + off
		cdir := Vec2{math.cos(ang), math.sin(ang)}
		dmg, safe := eval_grenade_contact(b, g, slot, move, hand, cdir, target_slot, release_frame, delay_ticks)
		if safe && dmg > best_dmg {
			best_dmg, best_dir, ok = dmg, cdir, true
			if best_dmg >= tgt_hp do break
		}
	}
	return
}

@(private = "file")
eval_grenade_contact :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, move: ^Move_Plan, hand_now, aim_dir: Vec2, target_slot, release_frame, delay_ticks: i32,
) -> (dmg: f32, safe: bool) {
	w, pm := &g.world, &g.polymap
	me := &w.soldiers[slot]
	frag := &g.resources.weapons[.Frag_Grenade].stats

	proj_vel := move.next_vel
	proj_pos := move.next_pos
	hand := hand_now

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
	safe_r2 := GREN_FRIENDLY_SAFE_R * GREN_FRIENDLY_SAFE_R

	for t in i32(0) ..< GREN_CONTACT_TICKS {
		if abs(pos.x) > bound || abs(pos.y) > bound do return 0, false
		next_p := pos + vel
		total_t := delay_ticks + t

		// Check direct contact against target (and any active enemy)
		for ei in 0 ..< game.MAX_PLAYERS {
			if !b.threat.enemies[ei].active || w.soldiers[ei].vitals.cease_fire > total_t do continue
			ep, ec := enemy_pred_pos_at(b, g, i32(ei), total_t)
			// Quick bounding-sphere reject before segment tests
			dx := pos.x - ec.x
			dy := pos.y - ec.y
			if dx * dx + dy * dy > 1600.0 do continue

			legs_p := ep + Vec2{-2.0, -3.0}
			hit_pos: Vec2
			mod: f32 = 0.0
			if seg_circle_hit(pos, next_p, legs_p, game.PART_RADIUS + 1.0) {
				hit_pos, mod = legs_p, 1.0
			} else if seg_circle_hit(pos, next_p, ec, game.PART_RADIUS + 1.0) {
				hit_pos, mod = ec, 0.63
			}
			if mod > 0.0 {
				// Strict 105 px friendly & self blast veto (eliminates ringzero's self-nade suicides!)
				for k in i32(0) ..< b.my_count {
					fs := &w.soldiers[b.my_slots[k]]
					if !fs.active || fs.vitals.dead do continue
					fp := fs.body.pos + fs.body.velocity * f32(min(total_t, i32(24))) + Vec2{0, -9.0}
					fd := hit_pos - fp
					if fd.x * fd.x + fd.y * fd.y < safe_r2 do return 0, false
				}
				return (frag.damage / 9.0) * mod, true
			}
		}

		frag_bounce_step(pm, me.team, &pos, &vel)
		if t > 2 {
			if _, ok := hit_any_collider(pm, pos, pos + vel); ok do return 0, false
		}
		vel.y += grav
		pos += vel
		vel *= game.BULLET_DAMPING
	}
	return 0, false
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
