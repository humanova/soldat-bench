package bot

import "core:math"
import "core:math/linalg"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

HYP_COUNT      :: 4
TRACK_LEN      :: 56
TRACK_SHORT    :: 36
PRED_RING_LEN  :: 8
PRED_LAG_TICKS :: 6

Enemy_Track_Pt :: struct {
	pos:       Vec2,
	aim:       Vec2,
	legs:      res.Animation_State,
	body_anim: res.Animation_State,
	stance:    game.Stance,
	dir:       i8,
	cease:     i32,
}

Enemy_Motion_Model :: struct {
	initialized: bool,
	valid_track: bool,
	track_len:   i32,
	last_tick:   u32,
	last_life:   u8,
	weights:     [HYP_COUNT]f32,
	ring_tick:   [PRED_RING_LEN]u32,
	ring_pred:   [PRED_RING_LEN][HYP_COUNT]Vec2,
	pts:         [HYP_COUNT][TRACK_LEN]Enemy_Track_Pt,
	center:      [HYP_COUNT][TRACK_LEN]Vec2,
}

Nade_Slot_State :: struct {
	last_scan_tick: u32,
	target_frame:   i32,
	planned_dir:    Vec2,
	planned_score:  f32,
	target_slot:    i32,
}

Combat_State :: struct {
	sim:            ^lib.Sim,
	scratch:        game.Soldier,
	rng:            Bot_Rng,
	claimed_damage: [game.MAX_PLAYERS]f32,
	enemy_models:   [game.MAX_PLAYERS]Enemy_Motion_Model,
	nade:           [game.MAX_PLAYERS]Nade_Slot_State,
	last_fire_tick: [game.MAX_PLAYERS]u32,
	last_hit_tick:  [game.MAX_PLAYERS]u32,
	fire_held:      [game.MAX_PLAYERS]bool,
	last_target:    [game.MAX_PLAYERS]i32,
	last_tick:      u32,
}

Shooter_State :: struct {
	s:        game.Soldier,
	id:       game.Soldier_Id,
	vel:      Vec2,
	weapon:   res.Weapon,
	info:     ^game.Weapon_Info,
	dev:      Vec2,
	bullets:  int,
	offsets:  [6]Vec2,
	mean:     Vec2,
	beside:   bool,
	can_fire: bool,
	grav:     f32,
}

combat_init :: proc(b: ^Bots, seed: u64) {
	b.combat = {}
	b.combat.sim = new(lib.Sim)
	lib.sim_init(b.combat.sim)
	rng_seed(&b.combat.rng, seed ~ 0xC0B47A1D5EED1234)
	for i in 0 ..< game.MAX_PLAYERS {
		b.combat.nade[i].target_slot = -1
		b.combat.last_target[i] = -1
	}
}

combat_new_round :: proc(b: ^Bots, g: ^game.Game) {
	saved_rng, saved_sim := b.combat.rng, b.combat.sim
	b.combat = {}
	b.combat.rng, b.combat.sim = saved_rng, saved_sim
	if b.combat.sim == nil {
		b.combat.sim = new(lib.Sim)
		lib.sim_init(b.combat.sim)
	}
	for i in 0 ..< game.MAX_PLAYERS {
		b.combat.nade[i].target_slot = -1
		b.combat.last_target[i] = -1
	}
	b.incoming_damage = {}
	b.threat = {}
	_ = g
}

combat_hear :: proc(b: ^Bots, g: ^game.Game, hard_stop_fuel: i64) {
	if lib.instructions_left() <= hard_stop_fuel do return
	tick := g.world.tick
	for &ev in g.output.events.data[:g.output.events.len] {
		#partial switch e in ev {
		case game.Fired:
			idx := int(e.soldier)
			if idx >= 0 && idx < game.MAX_PLAYERS do b.combat.last_fire_tick[idx] = tick
		case game.Hit:
			idx := int(e.target)
			if e.amount > 0 && idx >= 0 && idx < game.MAX_PLAYERS do b.combat.last_hit_tick[idx] = tick
		}
	}
}

hitbox_center_offset :: proc(stance: game.Stance) -> Vec2 {
	switch stance {
	case .Stand:  return {-2.2, -11.2}
	case .Crouch: return {-2.4, -4.8}
	case .Prone:  return {-2.0, -2.8}
	}
	return {-2.2, -11.2}
}

// Exact 7-circle skeleton hitboxes matching bullet_collision.odin body_collide.
@(private = "file")
track_hit_circles :: proc(b: ^Bots, g: ^game.Game, enemy_id: i32, pt: ^Enemy_Track_Pt) -> (centres: [7]Vec2) {
	s := &b.combat.scratch
	s^ = g.world.soldiers[enemy_id]
	s.body.pos = pt.pos
	s.body.direction = pt.dir
	s.controls.aim = pt.aim
	s.controls.stance = pt.stance
	s.pose.legs = pt.legs
	s.pose.body = pt.body_anim
	joints := game.soldier_pose(g.resources.animations, s, pt.pos)
	parts := game.HIT_PARTS
	for k, i in parts {
		centres[i] = joints[k] - {2.0, 0.0}
	}
	return
}

@(private = "file")
circles_body_centre :: #force_inline proc(c: ^[7]Vec2) -> Vec2 {
	sum := c[0] + c[1] + c[2] + c[3] + c[4] + c[5] + c[6]
	return sum * (1.0 / 7.0)
}

@(private = "file")
circles_head_bias :: #force_inline proc(c: ^[7]Vec2) -> Vec2 {
	return c[0] * 0.55 + c[1] * 0.25 + c[2] * 0.20
}

@(private = "file")
enemy_model_update_and_rollout :: proc(b: ^Bots, g: ^game.Game, enemy_id, rollout_len: i32, hard_stop_fuel: i64) {
	w := &g.world
	m := &b.combat.enemy_models[enemy_id]
	s := &w.soldiers[enemy_id]
	tick := w.tick
	pos := s.body.pos
	if !m.initialized || m.last_life != s.vitals.life || tick <= m.last_tick || tick - m.last_tick > 12 {
		m.initialized = true
		m.last_life = s.vitals.life
		m.last_tick = tick
		m.weights = {0.50, 0.17, 0.17, 0.16}
		m.ring_tick = {}
	} else {
		if tick >= PRED_LAG_TICKS {
			past := tick - PRED_LAG_TICKS
			idx := past & (PRED_RING_LEN - 1)
			if m.ring_tick[idx] == past {
				w_sum: f32 = 0
				for h in 0 ..< HYP_COUNT {
					d := pos - m.ring_pred[idx][h]
					m.weights[h] = 0.80 * m.weights[h] + 0.20 / (18.0 + d.x * d.x + d.y * d.y)
					w_sum += m.weights[h]
				}
				if w_sum > 1e-6 {
					inv := 1.0 / w_sum
					nsum: f32 = 0
					for h in 0 ..< HYP_COUNT {
						min_w: f32 = 0.42 if h == 0 else 0.10
						m.weights[h] = max(m.weights[h] * inv, min_w)
						nsum += m.weights[h]
					}
					inv2 := 1.0 / nsum
					for h in 0 ..< HYP_COUNT do m.weights[h] *= inv2
				}
			}
		}
		m.last_tick = tick
	}
	m.valid_track = false
	m.track_len = 0
	if lib.instructions_left() <= hard_stop_fuel do return

	held := s.controls.buttons & {.Left, .Right, .Jump, .Crouch, .Jet}
	aim_rel := s.controls.aim - s.body.pos
	if aim_rel == {} do aim_rel = {f32(s.body.direction) * 200.0, 0}

	rev := held - {.Left, .Right}
	if .Left in held {
		rev += {.Right}
	} else if .Right in held {
		rev += {.Left}
	} else if s.body.velocity.x > 0.25 {
		rev += {.Left}
	} else if s.body.velocity.x < -0.25 {
		rev += {.Right}
	}

	jet_tog := held ~ {.Jet}
	if s.body.on_ground && .Jet not_in held && .Jump not_in held {
		jet_tog = held + {.Jump}
	}

	hyp_btns := [HYP_COUNT]game.Buttons{held, {}, rev, jet_tog}
	steps := clamp(rollout_len, PRED_LAG_TICKS, TRACK_LEN)
	eid := game.Soldier_Id(enemy_id)
	use_fast := fast_enemy_can_use(b, s)
	completed: i32 = 0
	for h in i32(0) ..< HYP_COUNT {
		if lib.instructions_left() <= hard_stop_fuel {
			if completed == 0 do return
			m.pts[h] = m.pts[0]
			m.center[h] = m.center[0]
			continue
		}
		if use_fast {
			fs: Fast_State
			fast_state_load(&fs, w, eid)
			for k in i32(0) ..< steps {
				fast_enemy_step(b, g, &fs, hyp_btns[h], fs.body.pos + aim_rel - fs.body.velocity)
				m.pts[h][k] = {
					pos       = fs.body.pos,
					aim       = fs.aim,
					legs      = fs.legs,
					body_anim = fs.body_anim,
					stance    = fs.stance,
					dir       = fs.body.direction,
					cease     = fs.cease_fire,
				}
				m.center[h][k] = fs.body.pos + hitbox_center_offset(fs.stance)
			}
		} else {
			sim := b.combat.sim
			lib.sim_load(sim, w, eid)
			sim.world.soldiers[eid].remote = true
			for k in i32(0) ..< steps {
				cur := &sim.world.soldiers[eid]
				lib.sim_step(sim, &g.resources, eid, game.Command{buttons = hyp_btns[h], aim = cur.body.pos + aim_rel - cur.body.velocity})
				sol := &sim.world.soldiers[eid]
				m.pts[h][k] = {
					pos       = sol.body.pos,
					aim       = sol.controls.aim,
					legs      = sol.pose.legs,
					body_anim = sol.pose.body,
					stance    = sol.controls.stance,
					dir       = sol.body.direction,
					cease     = sol.vitals.cease_fire,
				}
				m.center[h][k] = sol.body.pos + hitbox_center_offset(sol.controls.stance)
			}
		}
		completed += 1
	}
	m.track_len = steps
	m.valid_track = (steps >= TRACK_SHORT)
	slot_idx := tick & (PRED_RING_LEN - 1)
	m.ring_tick[slot_idx] = tick
	for h in 0 ..< HYP_COUNT do m.ring_pred[slot_idx][h] = m.pts[h][PRED_LAG_TICKS - 1].pos
}

enemy_pred_pos_at :: proc(b: ^Bots, g: ^game.Game, enemy_id, ticks: i32) -> (pos, center: Vec2) {
	m := &b.combat.enemy_models[enemy_id]
	e := &g.world.soldiers[enemy_id]
	if m.track_len > 0 {
		bh: i32 = 0
		for h in i32(1) ..< HYP_COUNT do if m.weights[h] > m.weights[bh] do bh = h
		if ticks < m.track_len {
			k := max(ticks, i32(0))
			return m.pts[bh][k].pos, m.center[bh][k]
		}
		last := m.track_len - 1
		vel := m.pts[bh][last].pos - m.pts[bh][max(last - 1, i32(0))].pos
		p := m.pts[bh][last].pos + vel * f32(min(ticks - last, i32(18)))
		return p, p + hitbox_center_offset(m.pts[bh][last].stance)
	}
	p := e.body.pos + e.body.velocity * f32(clamp(ticks, i32(0), i32(30)))
	return p, p + hitbox_center_offset(e.controls.stance)
}

combat_begin_tick :: proc(b: ^Bots, g: ^game.Game, hard_stop_fuel: i64) {
	b.incoming_damage = {}
	b.combat.claimed_damage = {}
	b.combat.last_tick = g.world.tick
	b.threat.hazard_count = 0
	b.threat.enemies = {}
	w := &g.world
	enemy_team := lib.enemy_of(b.team)

	any_ready := false
	for k in i32(0) ..< b.my_count {
		sid := b.my_slots[k]
		ally := &w.soldiers[sid]
		if !ally.active || ally.vitals.dead || ally.vitals.cease_fire >= 0 do continue
		wpn := ally.arsenal.primary.weapon
		info := &g.resources.weapons[wpn]
		spinning := wpn == .Minigun && b.combat.fire_held[sid] && ally.arsenal.primary.startup_count == 0
		gun_ok := ally.arsenal.primary.ammo > 0 && (ally.arsenal.primary.fire_count <= 2 || (info.stats.start_up_time > 0 && ally.arsenal.primary.fire_count == 0) || spinning)
		nade_ok := ally.arsenal.grenades > 0 && (ally.pose.body.id == .Throw || (ally.arsenal.grenade_can_throw && (w.tick + u32(sid)) % 2 == 0))
		if gun_ok || nade_ok {
			any_ready = true
			break
		}
	}

	for i in 0 ..< game.MAX_PLAYERS {
		s := &w.soldiers[i]
		if !s.active || s.team != enemy_team || s.vitals.dead {
			if b.combat.enemy_models[i].initialized {
				b.combat.enemy_models[i].initialized = false
				b.combat.enemy_models[i].valid_track = false
				b.combat.enemy_models[i].track_len = 0
			}
			continue
		}
		e_len: i32 = PRED_LAG_TICKS
		if any_ready {
			min_d: f32 = 1e9
			need_long := false
			for k in i32(0) ..< b.my_count {
				sid := b.my_slots[k]
				ally := &w.soldiers[sid]
				if !ally.active || ally.vitals.dead || ally.vitals.cease_fire >= 0 do continue
				d := utils.length(s.body.pos - ally.body.pos)
				if d < min_d do min_d = d
				mr := weapon_max_range(ally.arsenal.primary.weapon)
				if d <= 560.0 {
					if e_len < TRACK_SHORT do e_len = TRACK_SHORT
				} else if d <= mr && ally.arsenal.primary.ammo > 0 && ally.arsenal.primary.fire_count <= 2 {
					need_long = true
				}
			}
			if need_long {
				est_len := clamp(i32(min_d / 16.0) + 12, TRACK_SHORT, TRACK_LEN)
				if est_len > e_len do e_len = est_len
			}
		}
		enemy_model_update_and_rollout(b, g, i32(i), e_len, hard_stop_fuel)
		wpn := s.arsenal.primary.weapon
		reloading := s.arsenal.primary.ammo <= 0 || s.pose.body.id == .Reload || s.pose.body.id == .Clip_Out || s.pose.body.id == .Clip_In
		b.threat.enemies[i] = Enemy_Sight{
			active       = true,
			slot         = game.Soldier_Id(i),
			pos          = s.body.pos,
			vel          = s.body.velocity,
			weapon       = wpn,
			ammo_est     = s.arsenal.primary.ammo,
			reloading    = reloading,
			cease_fire   = s.vitals.cease_fire,
			health       = s.vitals.health,
			danger_score = combat_weapon_danger(wpn, reloading, s.vitals.cease_fire, s.arsenal.primary.fire_count),
		}
	}
	if lib.instructions_left() <= hard_stop_fuel do return
	sim_active_projectiles(b, g, hard_stop_fuel)
}

@(private = "file")
combat_weapon_danger :: proc(wpn: res.Weapon, reloading: bool, cease_fire, fire_count: i32) -> f32 {
	if cease_fire > 10 do return 0.15
	base: f32 = 1.0
	#partial switch wpn {
	case .Barrett:                  base = 2.0 if fire_count <= 20 else 0.45
	case .LAW:                      base = 1.9
	case .Minigun:                  base = 1.75
	case .Ruger77:                  base = 1.55
	case .M79:                      base = 1.5
	case .MP5:                      base = 1.35
	case .Desert_Eagles:            base = 1.3
	case .Spas12:                   base = 1.25
	case .AK74, .Steyr_AUG, .Minimi: base = 1.2
	case .USSOCOM:                  base = 0.9
	case .Punch, .Knife:            base = 0.5
	}
	return base * 0.25 if reloading else base
}

@(private = "file")
sim_active_projectiles :: proc(b: ^Bots, g: ^game.Game, hard_stop_fuel: i64) {
	w := &g.world
	pm := &g.polymap
	grav := w.gravity * game.BULLET_GRAVITY
	bound := f32(pm.sector_reach * pm.sector_size - 10)
	for &blt in w.bullets {
		if !blt.active do continue
		if lib.instructions_left() <= hard_stop_fuel do break
		oi := int(blt.owner)
		if oi < 0 || oi >= game.MAX_PLAYERS do continue
		oteam := w.soldiers[oi].team
		ours := oteam == b.team
		#partial switch blt.style {
		case .Frag_Grenade:    sim_active_frag(b, g, &blt, oteam, ours, grav, bound)
		case .M79, .LAW:       sim_active_rocket(b, g, &blt, oteam, ours, grav, bound)
		case .Plain, .Shotgun: sim_active_bullet(b, g, &blt, oteam, ours, grav, bound)
		}
	}
}

@(private = "file")
sim_active_rocket :: proc(b: ^Bots, g: ^game.Game, blt: ^game.Bullet, oteam: res.Team, is_ours: bool, grav, bound: f32) {
	w, pm := &g.world, &g.polymap
	pos, vel := blt.pos, blt.velocity
	max_t := min(blt.timeout, i32(45))
	exp_pos, ticks_left := pos, max_t
	pts: [HAZARD_TRACK_LEN]Vec2
	pts[0] = pos
	tlen: i32 = 1
	for t in i32(0) ..< max_t {
		if abs(pos.x) > bound || abs(pos.y) > bound {
			ticks_left = -1
			break
		}
		next_p := pos + vel
		if hit, blocked := res.ray_cast(pm, pos, next_p, utils.length(vel) + 1.0, res.Ray_Filter{bullet = true, team = oteam}); blocked {
			exp_pos, ticks_left = hit.point, t
			if t + 1 < HAZARD_TRACK_LEN { pts[t + 1] = hit.point; tlen = t + 2 }
			break
		}
		if p, ok := hit_any_collider(pm, pos, next_p); ok {
			exp_pos, ticks_left = p, t
			if t + 1 < HAZARD_TRACK_LEN { pts[t + 1] = p; tlen = t + 2 }
			break
		}
		hit_s := false
		for si in 0 ..< game.MAX_PLAYERS {
			s := &w.soldiers[si]
			if !s.active || s.vitals.dead || s.team == .Spectator || s.vitals.cease_fire >= 0 do continue
			if game.Soldier_Id(si) == blt.owner && t < 3 do continue
			sp := s.body.pos + s.body.velocity * f32(t) + Vec2{-2.0, -9.0}
			if seg_circle_hit(pos, next_p, sp, 10.0) {
				exp_pos, ticks_left, hit_s = sp, t, true
				if t + 1 < HAZARD_TRACK_LEN { pts[t + 1] = sp; tlen = t + 2 }
				break
			}
		}
		if hit_s do break
		vel.y += grav
		pos += vel
		vel *= game.BULLET_DAMPING
		if t + 1 < HAZARD_TRACK_LEN { pts[t + 1] = pos; tlen = t + 2 }
	}
	if ticks_left < 0 do return
	if !is_ours && b.threat.hazard_count < MAX_HAZARDS {
		b.threat.hazards[b.threat.hazard_count] = Hazard{
			kind = .Rocket_M79, owner = blt.owner, pos = blt.pos, vel = blt.velocity,
			explode_pos = exp_pos, ticks_left = ticks_left, track_len = tlen, pts = pts,
			blast_radius = game.M79_EXPLOSION_RADIUS, peak_damage = 160.0,
		}
		b.threat.hazard_count += 1
	}
	if is_ours {
		r2 := game.M79_EXPLOSION_RADIUS * game.M79_EXPLOSION_RADIUS
		m79_dmg := g.resources.weapons[.M79].stats.damage
		for ei in 0 ..< game.MAX_PLAYERS {
			if !b.threat.enemies[ei].active || w.soldiers[ei].vitals.cease_fire > ticks_left do continue
			_, ep := enemy_pred_pos_at(b, g, i32(ei), ticks_left)
			d := exp_pos - ep
			d2 := d.x * d.x + d.y * d.y
			if d2 < r2 do b.incoming_damage[ei] += min((1.0 / (math.sqrt(d2) + 1.0)) * m79_dmg, 160.0) * 0.85
		}
	}
}

@(private = "file")
sim_active_bullet :: proc(b: ^Bots, g: ^game.Game, blt: ^game.Bullet, oteam: res.Team, is_ours: bool, grav, bound: f32) {
	w := &g.world
	spd := utils.length(blt.velocity)
	if spd < 2.0 do return
	if !is_ours {
		if b.threat.hazard_count < MAX_HAZARDS {
			// Exact wall-clipped 35-tick ballistic trajectory table covering all alive allies
			max_bt := min(blt.timeout, i32(HAZARD_TRACK_LEN - 1))
			bp, bv := blt.pos, blt.velocity
			pts: [HAZARD_TRACK_LEN]Vec2
			pts[0] = bp
			hit_t: i32 = -1
			hit_p: Vec2
			tlen: i32 = 1
			chunk_start := bp
			for bt in i32(0) ..< max_bt {
				if abs(bp.x) > bound || abs(bp.y) > bound do break
				bn := bp + bv
				if (bt % 4 == 3) || (bt + 1 == max_bt) {
					if _, blk := res.ray_cast(&g.polymap, chunk_start, bn, utils.length(bn - chunk_start) + 0.5, res.Ray_Filter{bullet = true, team = oteam}); blk {
						break
					}
					chunk_start = bn
				}
				pts[bt + 1] = bn
				tlen = bt + 2
				for k in i32(0) ..< b.my_count {
					fs := &w.soldiers[b.my_slots[k]]
					if !fs.active || fs.vitals.dead || fs.vitals.cease_fire > bt + 1 do continue
					ap0 := fs.body.pos + Vec2{-2.0, -9.0}
					ap1 := ap0 + fs.body.velocity * f32(bt + 1)
					if seg_circle_hit(bp, bn, ap0, 42.0) || seg_circle_hit(bp, bn, ap1, 48.0) {
						hit_t = bt + 1
						hit_p = bn
					}
				}
				bv.y += grav
				bp += bv
				bv *= game.BULLET_DAMPING
			}
			if hit_t >= 0 {
				dmg := spd * blt.damage
				df := utils.length(hit_p - blt.fired_from)
				if blt.weapon != .Barrett && blt.weapon != .M79 && blt.weapon != .LAW {
					if df > 900.0 && blt.degrade_count < 2 do dmg *= 0.25
					else if df > 500.0 && blt.degrade_count < 1 do dmg *= 0.5
				}
				b.threat.hazards[b.threat.hazard_count] = Hazard{
					kind = .Fast_Bullet, owner = blt.owner, pos = blt.pos, vel = blt.velocity,
					explode_pos = hit_p, ticks_left = hit_t, track_len = min(tlen, hit_t + 3), pts = pts,
					blast_radius = 16.0, peak_damage = dmg,
				}
				b.threat.hazard_count += 1
			}
		}
		return
	}
	pos, vel := blt.pos, blt.velocity
	max_t := min(blt.timeout, i32(25))
	stats := &g.resources.weapons[blt.weapon].stats
	for t in i32(0) ..< max_t {
		if abs(pos.x) > bound || abs(pos.y) > bound do break
		next_p := pos + vel
		for ei in 0 ..< game.MAX_PLAYERS {
			if !b.threat.enemies[ei].active || w.soldiers[ei].vitals.cease_fire > t do continue
			if last, has := blt.last_hit.?; has && int(last) == ei do continue
			_, ep := enemy_pred_pos_at(b, g, i32(ei), t)
			if seg_circle_hit(pos, next_p, ep, 9.5) {
				if !ray_blocked(&g.polymap, blt.pos, ep, oteam) {
					dmg := utils.length(vel) * blt.damage * stats.chest_modifier
					df := utils.length(pos - blt.fired_from)
					if blt.weapon != .Barrett && blt.weapon != .M79 && blt.weapon != .LAW {
						if df > 900 && blt.degrade_count < 2 do dmg *= 0.25
						else if df > 500 && blt.degrade_count < 1 do dmg *= 0.5
					}
					b.incoming_damage[ei] += dmg * 0.85
				}
				return
			}
		}
		vel.y += grav
		pos += vel
		vel *= game.BULLET_DAMPING
	}
}

combat_pre_positioning :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, order: ^Tactical_Order) -> Position_Hint {
	hint := Position_Hint{nearest_enemy = -1}
	w := &g.world
	me := &w.soldiers[slot]
	if !me.active || me.vitals.dead do return hint
	mc := me.body.pos + hitbox_center_offset(me.controls.stance)
	wpn, sec := me.arsenal.primary.weapon, me.arsenal.secondary.weapon
	mr := weapon_max_range(wpn)
	be, bd, nmd := -1, f32(1e9), f32(1e9)
	nmp: Vec2
	los := false
	for i in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[i].active do continue
		e := &w.soldiers[i]
		d := utils.length(e.body.pos - me.body.pos)
		if d < nmd do nmd, nmp = d, e.body.pos
		if d > mr do continue
		blk := ray_blocked(&g.polymap, mc, e.body.pos + hitbox_center_offset(e.controls.stance), me.team)
		if !blk && (!los || d < bd) {
			bd, be, los = d, i, true
		} else if !los && d < bd {
			bd, be = d, i
		}
	}
	if be < 0 do return hint
	tgt := &w.soldiers[be]
	hint.active, hint.nearest_enemy, hint.has_los, hint.anchor_pos = true, i32(be), los, tgt.body.pos
	info := &g.resources.weapons[wpn]
	ready := (me.arsenal.primary.fire_count == 0 && me.arsenal.burst_count == 0) ||
		(!info.semi_auto && me.arsenal.primary.fire_count <= 1) ||
		(info.stats.start_up_time > 0 && me.arsenal.primary.fire_count == 0 && me.arsenal.primary.startup_count <= 4)
	pin_max_d: f32 = 520.0 if order.carrying_flag else 950.0
	lt := i32(clamp(bd / max(info.stats.speed, 18.0), 0.0, f32(TRACK_LEN - 1)))
	if los && bd < pin_max_d && me.vitals.cease_fire < 2 && me.arsenal.primary.ammo > 0 && tgt.vitals.cease_fire <= lt + 2 && ready {
		_, pc := enemy_pred_pos_at(b, g, i32(be), lt)
		hint.combat_aim_active, hint.combat_aim = true, pc
	}
	if nmd < 30.0 && me.vitals.cease_fire < 0 do hint.evade_melee, hint.evade_melee_pos = true, nmp
	if wpn == .LAW && me.arsenal.primary.ammo > 0 && los && bd < 580.0 && bd >= 165.0 {
		hint.must_ground_crouch, hint.ideal_dist, hint.weight = true, 320.0, 0.10 if order.hold_ground else 0.0
		return hint
	}
	reloading := me.arsenal.primary.ammo == 0 && !(sec == .USSOCOM && me.arsenal.secondary.ammo > 0)
	if order.hold_ground && reloading && me.vitals.health < 45.0 && los && bd < 550.0 {
		hint.want_cover, hint.weight, hint.ideal_dist = true, 0.10, 450.0
		return hint
	}
	if order.hold_ground && los && bd >= 90.0 && bd <= 340.0 && me.body.on_ground do hint.crouch_duel = true
	hint.weight = 0.10 if order.hold_ground else 0.0
	#partial switch wpn {
	case .Spas12:                             hint.ideal_dist = 130.0
	case .MP5, .Desert_Eagles, .USSOCOM:      hint.ideal_dist = 250.0
	case .AK74, .Steyr_AUG, .Minimi, .Minigun: hint.ideal_dist = 320.0
	case .Ruger77:                            hint.ideal_dist = 420.0
	case .Barrett:                            hint.ideal_dist = 580.0
	case .M79:                                hint.ideal_dist = 300.0
	case:                                     hint.ideal_dist = 260.0
	}
	return hint
}

combat_decide_action :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, order: ^Tactical_Order, move: ^Move_Plan) -> game.Command {
	w := &g.world
	me := &w.soldiers[slot]
	if !me.active || me.vitals.dead {
		b.combat.fire_held[slot] = false
		b.combat.last_target[slot] = -1
		return game.Command{aim = me.body.pos}
	}
	btns := move.buttons - {.Fire, .Throw, .Reload, .Change, .Flag_Throw, .Drop, .Suicide}
	face: f32 = f32(me.body.direction)
	if abs(move.next_vel.x) > 0.3 do face = 1.0 if move.next_vel.x > 0 else -1.0
	def_aim := move.next_pos + Vec2{face * 300.0, -10.0} - move.next_vel
	sync_aim := move.locked_aim if (move.locked_aim.x != 0 || move.locked_aim.y != 0) else def_aim

	finish_cmd :: proc(b: ^Bots, slot: game.Soldier_Id, cmd: game.Command, tgt: i32 = -1) -> game.Command {
		b.combat.fire_held[slot] = .Fire in cmd.buttons
		b.combat.last_target[slot] = tgt
		return cmd
	}

	if order.want_flag_throw && !is_rolling(&me.pose.body) && me.carrying.held != nil {
		return finish_cmd(b, slot, game.Command{buttons = btns + {.Flag_Throw}, aim = order.flag_throw_aim - move.next_vel})
	}
	wpn, sec := me.arsenal.primary.weapon, me.arsenal.secondary.weapon
	info, pri := &g.resources.weapons[wpn], &me.arsenal.primary
	windup := info.stats.start_up_time > 0
	spinning := wpn == .Minigun && b.combat.fire_held[slot] && pri.startup_count == 0

	strict_hold := move.aim_lock_strict && me.pose.body.id != .Throw &&
		(is_rolling(&me.pose.body) || pri.ammo <= 0 || (pri.fire_count > 0 && !spinning) || me.vitals.cease_fire >= 0)
	if strict_hold do return finish_cmd(b, slot, game.Command{buttons = btns, aim = move.locked_aim})

	if me.pose.body.id == .Throw {
		when K_GREN_GUARD > 0 {
			btns -= {.Prone}
			if me.pose.legs.id == .Jump_Side do btns -= {.Jet}
		}
		if ov, gb, ga := grenade_decide(b, g, slot, order, move, btns, sync_aim); ov {
			return finish_cmd(b, slot, game.Command{buttons = gb, aim = ga})
		}
	}

	me_id, md := -1, f32(1e9)
	for i in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[i].active do continue
		d := utils.length(move.next_pos - w.soldiers[i].body.pos)
		if d < md do md, me_id = d, i
	}
	if me_id >= 0 && md < 18.0 {
		e := &w.soldiers[me_id]
		butt := me.controls.stance == .Stand && e.controls.stance == .Stand && me.vitals.cease_fire < 0 && e.vitals.cease_fire < 0 &&
			wpn != .Punch && wpn != .Knife && wpn != .Chainsaw && !is_rolling(&me.pose.body)
		if md < game.MELEE_DISTANCE && butt && e.vitals.health <= 150.0 {
			return finish_cmd(b, slot, game.Command{buttons = btns + {.Fire}, aim = e.body.pos + Vec2{0, -9.0} - move.next_vel}, i32(me_id))
		}
		if e.controls.stance == .Stand && e.vitals.cease_fire < 0 && !order.carrying_flag do btns += {.Crouch}
	}

	if !is_rolling(&me.pose.body) && me.pose.body.id != .Change {
		if wpn == .LAW && pri.ammo == 0 {
			return finish_cmd(b, slot, game.Command{buttons = btns + {.Change}, aim = sync_aim})
		}
		if wpn == .Punch && sec != .Punch && me.arsenal.secondary.ammo > 0 {
			return finish_cmd(b, slot, game.Command{buttons = btns + {.Change}, aim = sync_aim})
		}
		if wpn == .USSOCOM && game.weapon_is_primary(sec) {
			if pri.ammo == 0 || (me.arsenal.secondary.ammo > 0 && md > 260.0) {
				return finish_cmd(b, slot, game.Command{buttons = btns + {.Change}, aim = sync_aim})
			}
		}
		if wpn == .Knife && game.weapon_is_primary(sec) {
			if md > 260.0 || !has_close_los_enemy(b, g, me, move.next_pos, 300.0) {
				return finish_cmd(b, slot, game.Command{buttons = btns + {.Change}, aim = sync_aim})
			}
		}
		if pri.ammo == 0 && pri.reload_count > 36 && sec == .USSOCOM && me.arsenal.secondary.ammo > 0 &&
		   has_close_los_enemy(b, g, me, move.next_pos, 420.0) {
			return finish_cmd(b, slot, game.Command{buttons = btns + {.Change}, aim = sync_aim})
		}
		if pri.ammo == 0 && pri.reload_count > 40 && sec == .Knife && has_close_los_enemy(b, g, me, move.next_pos, 240.0) {
			return finish_cmd(b, slot, game.Command{buttons = btns + {.Change}, aim = sync_aim})
		}
		if sec == .LAW && me.arsenal.secondary.ammo > 0 && wpn != .LAW &&
		   (me.body.on_ground || me.body.on_ground_permanent || me.body.on_ground_for_law) && has_law_opportunity(b, g, me, move.next_pos) {
			return finish_cmd(b, slot, game.Command{buttons = btns + {.Change}, aim = sync_aim})
		}
	}

	if wpn == .LAW && pri.ammo > 0 {
		if ok, lb, la := solve_law_shot(b, g, slot, order, move, btns); ok {
			return finish_cmd(b, slot, game.Command{buttons = lb, aim = la})
		}
		if md < 160.0 && game.weapon_is_primary(sec) && me.pose.body.id != .Change {
			return finish_cmd(b, slot, game.Command{buttons = btns + {.Change}, aim = sync_aim})
		}
	}

	if wpn == .Knife && me.vitals.cease_fire < 0 && !is_rolling(&me.pose.body) && me.pose.body.id != .Change {
		if me.pose.body.id == .Throw_Weapon {
			if ok, ka := solve_knife_throw(b, g, slot, me, move, btns); ok {
				if me.pose.body.frame >= 14 {
					return finish_cmd(b, slot, game.Command{buttons = btns, aim = ka})
				}
				return finish_cmd(b, slot, game.Command{buttons = btns + {.Drop}, aim = ka})
			}
			return finish_cmd(b, slot, game.Command{buttons = btns + {.Fire}, aim = sync_aim})
		}
		if md > 26.0 && md < 250.0 {
			if ok, ka := solve_knife_throw(b, g, slot, me, move, btns); ok {
				return finish_cmd(b, slot, game.Command{buttons = btns + {.Drop}, aim = ka})
			}
		}
	}

	sh := make_shooter(g, slot, btns, me)
	btns_fire := btns
	if !sh.can_fire && me.pose.legs.id == .Jump_Side && .Jet in btns {
		sh_noj := make_shooter(g, slot, btns - {.Jet}, me)
		if sh_noj.can_fire {
			sh = sh_noj
			btns_fire = btns - {.Jet}
		}
	}

	gun_fires_now := sh.can_fire && pri.ammo > 0 && pri.fire_count == 0 && (!windup || pri.startup_count == 0)
	if info.semi_auto && me.arsenal.burst_count > 0 do gun_fires_now = false
	can_windup := sh.can_fire && pri.ammo > 0 && windup && pri.fire_count == 0 && pri.startup_count > 0
	can_eval := sh.can_fire && pri.ammo > 0 && wpn != .LAW && (gun_fires_now || can_windup || spinning)

	any_650 := false
	mc := move.next_pos + hitbox_center_offset(me.controls.stance)
	for i in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[i].active do continue
		e := &w.soldiers[i]
		ec := e.body.pos + hitbox_center_offset(e.controls.stance)
		if utils.length(ec - mc) < 650.0 && !ray_blocked(&g.polymap, mc, ec, me.team) {
			any_650 = true
			break
		}
	}

	bslot, bscore, baim, bdmg, bprob := -1, f32(0), sync_aim, f32(0), f32(0)
	if can_eval && lib.instructions_left() > order.hard_stop_fuel + 1_000_000 {
		bslot, bscore, baim, bdmg, bprob = solve_best_gun_shot(b, g, slot, &sh, order, move, btns_fire)
	}

	when K_GREN_V2 == 1 {
		lethal_gun := bslot >= 0 && gun_fires_now && bscore > 0.0 && bdmg >= w.soldiers[bslot].vitals.health
		if !lethal_gun && me.arsenal.grenades > 0 && me.vitals.cease_fire < 0 && md > 85.0 {
			if ov, gb, ga := grenade_decide(b, g, slot, order, move, btns, sync_aim); ov {
				when K_GREN_GUARD > 0 {
					gb -= {.Prone}
					if me.pose.legs.id == .Jump_Side do gb -= {.Jet}
				}
				return finish_cmd(b, slot, game.Command{buttons = gb, aim = ga})
			}
		}
	}

	if bslot >= 0 && bscore > 0.0 {
		fire_ok := gun_fires_now || (can_windup && bprob >= 0.12) || spinning
		if fire_ok {
			if me.controls.stance == .Stand && wpn != .Punch && wpn != .Knife && wpn != .Chainsaw {
				for k in i32(0) ..< b.my_count {
					aid := b.my_slots[k]
					if aid == slot do continue
					al := &w.soldiers[aid]
					if al.active && !al.vitals.dead && al.controls.stance == .Stand && utils.length(move.next_pos - al.body.pos) < 14.0 {
						btns_fire += {.Crouch}
						break
					}
				}
			}
			if gun_fires_now {
				b.combat.claimed_damage[bslot] += bdmg * 0.75
			}
			return finish_cmd(b, slot, game.Command{buttons = btns_fire + {.Fire}, aim = baim}, i32(bslot))
		}
	} else if can_windup && b.combat.fire_held[slot] && pri.startup_count < info.stats.start_up_time {
		if any_650 || (wpn == .Barrett && md < 1150.0) {
			return finish_cmd(b, slot, game.Command{buttons = btns_fire + {.Fire}, aim = sync_aim})
		}
	}

	if move.aim_lock_strict && me.pose.body.id != .Throw {
		return finish_cmd(b, slot, game.Command{buttons = btns, aim = move.locked_aim})
	}

	when K_GREN_V2 != 1 {
		if me.arsenal.grenades > 0 && me.vitals.cease_fire < 0 && md > 85.0 {
			if ov, gb, ga := grenade_decide(b, g, slot, order, move, btns, sync_aim); ov {
				when K_GREN_GUARD > 0 {
					gb -= {.Prone}
					if me.pose.legs.id == .Jump_Side do gb -= {.Jet}
				}
				return finish_cmd(b, slot, game.Command{buttons = gb, aim = ga})
			}
		}
	}

	rth: i32 = 2 if wpn == .Desert_Eagles else max(info.stats.ammo / 3, i32(1))
	car_ok := !order.carrying_flag || (pri.ammo <= max(i32(1), info.stats.ammo / 6) && md > 600.0)
	if !any_650 && md > 420.0 && utils.length(move.next_pos - order.goal_pos) > 220.0 && car_ok &&
	   pri.ammo > 0 && pri.ammo < info.stats.ammo && pri.ammo <= rth &&
	   me.pose.body.id != .Change && me.pose.body.id != .Throw && me.pose.body.id != .Reload && !is_rolling(&me.pose.body) &&
	   wpn != .LAW && wpn != .Punch && wpn != .Knife && wpn != .Chainsaw {
		return finish_cmd(b, slot, game.Command{buttons = btns + {.Reload}, aim = sync_aim})
	}
	return finish_cmd(b, slot, game.Command{buttons = btns, aim = sync_aim})
}

@(private = "file")
shot_random :: #force_inline proc(key, index: u32) -> f32 {
	x := key * 2654435761 + index * 40503
	x ~= x >> 16
	x *= 0x7FEB352D
	x ~= x >> 15
	x *= 0x846CA68B
	x ~= x >> 16
	return f32(x >> 8) / f32(1 << 24) * 2.0 - 1.0
}

@(private = "file")
shot_key :: #force_inline proc(id: game.Soldier_Id, count: u32) -> u32 {
	return (u32(id) + 1) << 16 | (count & 0xFFFF)
}

@(private = "file")
make_shooter :: proc(g: ^game.Game, id: game.Soldier_Id, buttons: game.Buttons, from: ^game.Soldier) -> (sh: Shooter_State) {
	sh.s = from^
	sh.id = id
	s := &sh.s
	b := &s.body
	anims := g.resources.animations
	sh.grav = g.world.gravity * game.BULLET_GRAVITY

	v := b.velocity + b.forces + Vec2{0, g.world.gravity}
	b.pos += v
	sh.vel = v * game.SOLDIER_DAMPING + b.next_push
	b.velocity = sh.vel
	b.forces = {}
	b.next_push = {}
	if s.aim.hit_spray > 0 do s.aim.hit_spray -= 1
	s.controls.buttons = buttons

	legs, body := &s.pose.legs, &s.pose.body
	left, right := .Left in buttons, .Right in buttons
	dir := b.direction
	against := legs.id == .Jump_Side && ((dir == -1 && right) || (dir == 1 && left) || (left && right))
	jet := .Jet in buttons
	backflip := jet && (against || (legs.id == .Roll_Back && .Jump in buttons))
	if backflip {
		res.animation_switch(anims, body, .Roll_Back)
		if legs.id != .Prone && legs.id != .Prone_Move do res.animation_switch(anims, legs, .Roll_Back)
	} else if jet && b.jet_fuel > 0 {
		if legs.id != .Get_Up && body.id != .Roll && body.id != .Roll_Back && legs.id != .Prone && legs.id != .Prone_Move {
			res.animation_switch(anims, legs, .Fall)
		}
		b.jet_fuel -= 1
		if b.jet_fuel == 1 do b.jet_fuel = 0
	}

	wpn := s.arsenal.primary.weapon
	sh.weapon = wpn
	sh.info = &g.resources.weapons[wpn]
	stats := &sh.info.stats
	busy := body.id == .Roll || body.id == .Roll_Back || body.id == .Melee || body.id == .Change
	sh.can_fire = !busy && (body.id != .Hands_Up_Aim || body.frame == 11) && s.vitals.cease_fire < 0

	inac := f32(s.aim.hit_spray) * 0.01 + game.movement_inaccuracy(&g.resources, s)
	if wpn != .Desert_Eagles && wpn != .Spas12 && sh.info.bullet_style != .Shotgun && stats.bullet_spread > 0 {
		if legs.id == .Prone_Move || (legs.id == .Prone && legs.frame > 23) {
			inac += stats.bullet_spread / 1.625
		} else if legs.id == .Crouch_Run || legs.id == .Crouch_Run_Back || (legs.id == .Crouch && legs.frame > 13) {
			inac += stats.bullet_spread / 1.3
		} else {
			inac += stats.bullet_spread
		}
	}
	inac = min(inac * 0.25, game.MAX_INACCURACY)
	max_dev := game.MAX_INACCURACY * math.sin(inac / game.MAX_INACCURACY * (game.PI / 2.0))
	key := shot_key(id, s.arsenal.shot_count)
	sh.dev = {shot_random(key, 0) * max_dev, shot_random(key, 1) * max_dev}

	key2 := shot_key(id, s.arsenal.shot_count + 1)
	sh.bullets = 1
	if wpn == .Desert_Eagles || sh.info.bullet_style == .Shotgun {
		sh.bullets = 2 if wpn == .Desert_Eagles else 6
		sh.beside = wpn == .Desert_Eagles
		for i in 0 ..< sh.bullets {
			sh.offsets[i] = {shot_random(key2, 2 + 2 * u32(i)), shot_random(key2, 3 + 2 * u32(i))} * stats.bullet_spread
			sh.mean += sh.offsets[i]
		}
		sh.mean /= f32(sh.bullets)
	}
	return
}

@(private = "file")
invert_spread_dir :: #force_inline proc(u, dev: Vec2) -> Vec2 {
	if dev == {} do return u
	ud := linalg.dot(u, dev)
	disc := ud * ud + 1.0 - linalg.dot(dev, dev)
	if disc <= 1e-6 do return utils.normalize(u - dev)
	return utils.normalize(u * (ud + math.sqrt(disc)) - dev)
}

@(private = "file")
shooter_origin_for_aim :: proc(g: ^game.Game, sh: ^Shooter_State, world_aim: Vec2) -> (origin, hand, a: Vec2) {
	sh.s.controls.aim = {f32(utils.round_half_even(world_aim.x)), f32(utils.round_half_even(world_aim.y))}
	joints := game.soldier_pose(g.resources.animations, &sh.s, sh.s.body.pos)
	hand = joints[14]
	a = utils.normalize(sh.s.controls.aim - hand)
	origin = {hand.x - a.x * 4.0, hand.y - a.y * 4.0 - 2.0}
	if _, inside := res.inside_solid(&g.polymap, origin, false); inside do origin.y += 2.5
	return
}

@(private = "file")
shooter_cmd_aim :: proc(g: ^game.Game, sh: ^Shooter_State, m_dir: Vec2) -> (cmd_aim, origin: Vec2) {
	a := invert_spread_dir(m_dir, sh.dev)
	w := sh.s.body.pos + Vec2{0, -10.0} + a * 3000.0
	for _ in 0 ..< 2 {
		_, hand, _ := shooter_origin_for_aim(g, sh, w)
		w = hand + a * 3000.0
	}
	origin, _, _ = shooter_origin_for_aim(g, sh, w)
	return w - sh.vel, origin
}

@(private = "file")
eval_bullet_vs_point_track :: proc(origin, v0: Vec2, ag: f32, m: ^Enemy_Motion_Model, h: i32, offset: Vec2, n_steps: i32) -> (best_dist: f32, best_k: i32, best_q: Vec2) {
	best_dist, best_k, best_q = 1e9, 0, origin
	p, v := origin, v0
	lim := min(n_steps, i32(TRACK_LEN))
	for k in i32(0) ..< lim {
		tgt := m.pts[h][k].pos + offset
		q := closest_point_on_seg(p, p + v, tgt)
		d := utils.length(tgt - q)
		if d < best_dist {
			best_dist, best_k, best_q = d, k, q
		} else if k > best_k + 4 && d > best_dist + 25.0 {
			break
		}
		v.y += ag
		p += v
		v *= game.BULLET_DAMPING
	}
	return
}

// Fast 7-circle skeleton hit test using cached relative bone offsets (zero inner-loop soldier_pose calls!).
@(private = "file")
eval_shot_skeleton_cached :: proc(
	sh: ^Shooter_State, origin, m_dir: Vec2, m: ^Enemy_Motion_Model, h: i32, rel_circles: ^[7]Vec2, max_k: i32,
) -> (dmg_sum: f32, soft_bonus: f32, hits: i32, hit_k: i32) {
	stats := &sh.info.stats
	ag := sh.grav
	base_vel := m_dir * stats.speed + sh.vel * stats.inherited_velocity
	no_falloff := sh.weapon == .Barrett || sh.weapon == .M79 || sh.weapon == .LAW
	lim := min(max_k, m.track_len)
	pr2 := game.PART_RADIUS * game.PART_RADIUS
	for bi in 0 ..< sh.bullets {
		p := origin
		if sh.beside && bi == 1 {
			n := utils.normalize(base_vel)
			p = {origin.x - sign_of(base_vel.x) * abs(n.y) * 3.0, origin.y + sign_of(base_vel.y) * abs(n.x) * 3.0}
		}
		v := base_vel + sh.offsets[bi] if sh.bullets > 1 else base_vel
		dmg_mult := stats.damage
		degraded := 0
		best_soft := f32(1e9)
		for k in i32(0) ..< lim {
			pt := &m.pts[h][k]
			q := p + v
			c_approx := pt.pos + Vec2{-2.0, -9.0}
			near := closest_point_on_seg(p, q, c_approx)
			d_ap := near - c_approx
			d2_ap := d_ap.x * d_ap.x + d_ap.y * d_ap.y
			if d2_ap < best_soft do best_soft = d2_ap
			if d2_ap < 26.0 * 26.0 {
				best_d2 := f32(1e18)
				met := false
				part := 0
				for ci in 0 ..< 7 {
					cc := pt.pos + rel_circles[ci]
					np := closest_point_on_seg(p, q, cc)
					dd := np - cc
					if dd.x * dd.x + dd.y * dd.y <= pr2 {
						dp := np - p
						d2 := dp.x * dp.x + dp.y * dp.y
						if d2 < best_d2 {
							best_d2, part, met = d2, ci, true
						}
					}
				}
				if met {
					if pt.cease >= 0 do break
					hits += 1
					hit_k = k
					if sh.weapon == .M79 {
						dmg_sum += 155.0
					} else {
						mod := stats.chest_modifier
						if part == 0 do mod = stats.head_modifier
						else if part >= 5 do mod = stats.leg_modifier
						dmg_sum += utils.length(v) * dmg_mult * mod
					}
					best_soft = 0
					break
				}
			}
			v.y += ag
			p += v
			v *= game.BULLET_DAMPING
			if !no_falloff && (k + 1) % 6 == 0 {
				dist := utils.length(p - origin)
				if (degraded == 0 && dist > 500.0) || (degraded == 1 && dist > 900.0) {
					dmg_mult *= 0.5
					degraded += 1
				}
			}
		}
		if best_soft > 0 && best_soft < 14.0 * 14.0 {
			soft_bonus += (1.0 - math.sqrt(best_soft) / 14.0) * 1.5
		}
	}
	return
}

@(private = "file")
arc_wall_clear :: proc(g: ^game.Game, origin, v0: Vec2, hit_k: i32, team: res.Team) -> bool {
	ag := g.world.gravity * game.BULLET_GRAVITY
	p, v, chunk_start := origin, v0, origin
	max_k := max(hit_k, i32(0))
	for k in i32(0) ..= max_k {
		q_end := p + v
		seg_end := q_end
		if k == max_k {
			seg := q_end - p
			slen := utils.length(seg)
			seg_end = q_end - seg * (4.0 / slen) if slen > 4.5 else p
		}
		if _, hc := hit_any_collider(&g.polymap, p, seg_end); hc do return false
		if k % 6 == 0 || k == max_k {
			if _, blk := res.ray_cast(&g.polymap, chunk_start, seg_end, 100000, res.Ray_Filter{bullet = true, team = team}); blk do return false
			chunk_start = seg_end
		}
		v.y += ag
		p += v
		v *= game.BULLET_DAMPING
	}
	return true
}

@(private = "file")
hits_friendly_along_arc :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, origin, v0: Vec2, hit_k: i32, explosive: bool, weapon: res.Weapon) -> bool {
	// Barrett pierces straight through teammates with 183+ remaining damage (still 1-shot kill!)
	if weapon == .Barrett do return false
	ag := g.world.gravity * game.BULLET_GRAVITY
	// Exact engine rule: bullets with speed/stats.speed >= 0.9 (~9 ticks) pierce through teammates!
	min_k: i32 = 0 if explosive else 9
	max_k: i32 = hit_k + 1 if explosive else hit_k - 1
	if max_k < min_k do return false
	guard_r: f32 = 72.0 if explosive else 9.5
	p, v := origin, v0
	for k in i32(0) ..= max_k {
		if k >= min_k {
			for idx in i32(0) ..< b.my_count {
				aid := b.my_slots[idx]
				if aid == slot do continue
				ally := &g.world.soldiers[aid]
				if !ally.active || ally.vitals.dead do continue
				ap := ally.body.pos + hitbox_center_offset(ally.controls.stance) + ally.body.velocity * f32(k + 1)
				if utils.length(closest_point_on_seg(p, p + v, ap) - ap) < guard_r do return true
			}
		}
		v.y += ag
		p += v
		v *= game.BULLET_DAMPING
	}
	return false
}

@(private = "file")
solve_m79_splash :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, sh: ^Shooter_State, enemy_id: i32,
) -> (cmd_aim: Vec2, exp_dmg: f32, hit_prob: f32, ok: bool) {
	m := &b.combat.enemy_models[enemy_id]
	if !m.valid_track do return {}, 0, 0, false
	w, pm := &g.world, &g.polymap
	stats := &sh.info.stats
	ag := sh.grav
	inh := sh.vel * stats.inherited_velocity
	est_k := clamp(i32(utils.length(m.pts[0][0].pos - sh.s.body.pos) / stats.speed), i32(4), m.track_len - 1)
	if m.pts[0][est_k].cease >= 0 do return {}, 0, 0, false
	to_e := (m.pts[0][est_k].pos + Vec2{-2.0, -4.0}) - (sh.s.body.pos + Vec2{0, -10.0})
	base_ang := math.atan2(to_e.y, to_e.x)
	_, orig0 := shooter_cmd_aim(g, sh, utils.normalize(to_e))
	best_ev: f32 = 0
	best_m_dir: Vec2
	best_prob: f32 = 0
	r2 := game.M79_EXPLOSION_RADIUS * game.M79_EXPLOSION_RADIUS
	OFFS := [9]f32{-0.35, -0.22, -0.12, -0.05, 0.0, 0.05, 0.12, 0.22, 0.35}
	for off in OFFS {
		ang := base_ang + off
		md := Vec2{math.cos(ang), math.sin(ang)}
		p, v := orig0, md * stats.speed + inh
		imp: Vec2
		imp_k: i32 = -1
		for k in i32(0) ..< min(m.track_len, i32(55)) {
			q := p + v
			if hit, blk := res.ray_cast(pm, p, q, utils.length(v) + 0.5, res.Ray_Filter{bullet = true, team = sh.s.team}); blk {
				imp, imp_k = hit.point, k
				break
			}
			if cp, hc := hit_any_collider(pm, p, q); hc {
				imp, imp_k = cp, k
				break
			}
			v.y += ag
			p += v
			v *= game.BULLET_DAMPING
		}
		if imp_k < 0 do continue
		if utils.length(imp - sh.s.body.pos) < 105.0 do continue
		safe := true
		for ki in i32(0) ..< b.my_count {
			aid := b.my_slots[ki]
			if aid == slot do continue
			al := &w.soldiers[aid]
			if !al.active || al.vitals.dead do continue
			ap := al.body.pos + al.body.velocity * f32(min(imp_k, i32(20)))
			if utils.length(imp - ap) < 100.0 {
				safe = false
				break
			}
		}
		if !safe do continue
		ev_dmg: f32 = 0
		ev_p: f32 = 0
		for h in i32(0) ..< HYP_COUNT {
			pt := &m.pts[h][min(imp_k, m.track_len - 1)]
			if pt.cease >= 0 do continue
			d := imp - (pt.pos + Vec2{-2.0, -7.0})
			d2 := d.x * d.x + d.y * d.y
			if d2 < r2 {
				dm := min((1.0 / (math.sqrt(d2) + 1.0)) * stats.damage * 0.75, 160.0)
				ev_dmg += m.weights[h] * dm
				ev_p += m.weights[h]
			}
		}
		if ev_dmg > best_ev {
			best_ev, best_m_dir, best_prob = ev_dmg, md, ev_p
		}
	}
	if best_ev < 45.0 do return {}, 0, 0, false
	ca, _ := shooter_cmd_aim(g, sh, best_m_dir)
	return ca, best_ev, best_prob, true
}

@(private = "file")
solve_ballistic_shot :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, sh: ^Shooter_State, enemy_id: i32,
) -> (cmd_aim: Vec2, hit_k_out: i32, exp_dmg: f32, hit_prob: f32, ok: bool) {
	stats := &sh.info.stats
	if stats.speed <= 0.5 do return {}, 0, 0, 0, false
	m := &b.combat.enemy_models[enemy_id]
	e := &g.world.soldiers[enemy_id]
	if !m.valid_track {
		if e.vitals.cease_fire > 4 do return {}, 0, 0, 0, false
		tgt := e.body.pos + hitbox_center_offset(e.controls.stance)
		id := utils.normalize(tgt - (sh.s.body.pos + Vec2{0, -10.0}))
		if id == {} do return {}, 0, 0, 0, false
		ca, orig := shooter_cmd_aim(g, sh, id)
		if ray_blocked(&g.polymap, orig, tgt, sh.s.team) do return {}, 0, 0, 0, false
		raw := stats.speed * stats.damage * stats.chest_modifier * (2.0 if sh.weapon == .Desert_Eagles else 1.0)
		return ca, 4, raw * 0.5, 0.5, true
	}

	ag := sh.grav
	inh := sh.vel * stats.inherited_velocity
	tlen := min(m.track_len, i32(TRACK_LEN))
	explosive := sh.weapon == .M79 || sh.weapon == .LAW

	// Quick LoS pre-filter checking 3 future points (t=0, t=6, t=14) so peeking enemies are never dropped
	if !explosive {
		eye := sh.s.body.pos + Vec2{0, -11.0}
		k6 := min(i32(6), tlen - 1)
		k14 := min(i32(14), tlen - 1)
		if ray_blocked(&g.polymap, eye, e.body.pos + Vec2{-2.0, -10.0}, sh.s.team) &&
		   ray_blocked(&g.polymap, eye, m.pts[0][k6].pos + Vec2{-2.0, -10.0}, sh.s.team) &&
		   ray_blocked(&g.polymap, eye, m.pts[0][k14].pos + Vec2{-2.0, -10.0}, sh.s.team) {
			return {}, 0, 0, 0, false
		}
	}

	// Compute muzzle origin ONCE per enemy (refining accurately once at the end)
	c0 := track_hit_circles(b, g, enemy_id, &m.pts[0][0])
	off_center := circles_body_centre(&c0) - m.pts[0][0].pos
	init_dir := utils.normalize((m.pts[0][0].pos + off_center) - (sh.s.body.pos + Vec2{0, -10.0}))
	if init_dir == {} do init_dir = {f32(sh.s.body.direction), 0}
	_, orig0 := shooter_cmd_aim(g, sh, init_dir)
	dist0 := utils.length((m.pts[0][0].pos + off_center) - orig0)
	if explosive && dist0 < 98.0 do return {}, 0, 0, 0, false

	// Solve ballistic aim direction & cache exact 7-bone relative circles ONCE per hypothesis!
	cand_u: [HYP_COUNT + 1]Vec2
	cand_k: [HYP_COUNT + 1]i32
	cand_valid: [HYP_COUNT + 1]bool
	rel_circles: [HYP_COUNT][7]Vec2
	n_cands: i32 = HYP_COUNT

	for h in i32(0) ..< HYP_COUNT {
		kg := clamp(i32(dist0 / stats.speed), i32(0), tlen - 1)
		off := off_center
		u := utils.normalize((m.pts[h][kg].pos + off) - orig0)
		if u == {} do u = init_dir
		bk := kg
		md := f32(1e9)
		for iter in 0 ..< 5 {
			d, ki, bq := eval_bullet_vs_point_track(orig0, u * stats.speed + inh, ag, m, h, off, tlen)
			md, bk = d, ki
			if iter == 1 && bk < tlen {
				ck := track_hit_circles(b, g, enemy_id, &m.pts[h][bk])
				off = circles_body_centre(&ck) - m.pts[h][bk].pos
				for ci in 0 ..< 7 do rel_circles[h][ci] = ck[ci] - m.pts[h][bk].pos
			}
			if md < 0.25 do break
			tgt := m.pts[h][bk].pos + off
			u = utils.normalize(u + (tgt - bq) / max(utils.length(tgt - orig0), 20.0))
			if u == {} do break
		}
		if bk < tlen && (rel_circles[h][0].x == 0 && rel_circles[h][0].y == 0) {
			ck := track_hit_circles(b, g, enemy_id, &m.pts[h][bk])
			for ci in 0 ..< 7 do rel_circles[h][ci] = ck[ci] - m.pts[h][bk].pos
		}
		if md < 6.0 {
			cand_u[h], cand_k[h], cand_valid[h] = u, bk, true
		}
	}

	// Headshot-biased candidate for single-bullet weapons with head damage bonus
	if sh.bullets == 1 && stats.head_modifier > stats.chest_modifier + 0.04 && cand_valid[0] {
		bk := cand_k[0]
		ck: [7]Vec2
		for ci in 0 ..< 7 do ck[ci] = m.pts[0][bk].pos + rel_circles[0][ci]
		head_off := circles_head_bias(&ck) - m.pts[0][bk].pos
		u := cand_u[0]
		for _ in 0 ..< 3 {
			d, ki, bq := eval_bullet_vs_point_track(orig0, u * stats.speed + inh, ag, m, 0, head_off, tlen)
			bk = ki
			if d < 0.25 do break
			tgt := m.pts[0][bk].pos + head_off
			u = utils.normalize(u + (tgt - bq) / max(utils.length(tgt - orig0), 20.0))
			if u == {} do break
		}
		cand_u[HYP_COUNT], cand_k[HYP_COUNT], cand_valid[HYP_COUNT] = u, bk, true
		n_cands = HYP_COUNT + 1
	}

	// Evaluate candidates using zero-pose-overhead cached 7-bone skeletons!
	n_align: int = 3 if sh.weapon == .Desert_Eagles else 1
	best_score_ev: f32 = 0
	best_ev_dmg: f32 = 0
	best_prob: f32 = 0
	best_m_dir: Vec2
	best_hit_k: i32 = 0

	for ci in i32(0) ..< n_cands {
		if !cand_valid[ci] do continue
		u_c := cand_u[ci]
		dup := false
		for prev in i32(0) ..< ci {
			if cand_valid[prev] && linalg.dot(u_c, cand_u[prev]) > 0.99995 {
				dup = true
				break
			}
		}
		if dup do continue
		max_k := min(cand_k[ci] + 5, tlen)
		for ai in 0 ..< n_align {
			m_dir: Vec2
			if sh.weapon == .Desert_Eagles {
				off_v := sh.mean if ai == 0 else sh.offsets[ai - 1]
				m_dir = utils.normalize(u_c * stats.speed - off_v)
			} else if sh.bullets > 1 {
				m_dir = utils.normalize(u_c * stats.speed - sh.mean)
			} else {
				m_dir = u_c
			}
			ev_d: f32 = 0
			ev_s: f32 = 0
			ev_p: f32 = 0
			hk_best: i32 = cand_k[ci]
			for h2 in i32(0) ..< HYP_COUNT {
				d_h, s_h, hits_h, hk_h := eval_shot_skeleton_cached(sh, orig0, m_dir, m, h2, &rel_circles[h2], max_k)
				ev_s += m.weights[h2] * s_h
				if hits_h > 0 {
					ev_d += m.weights[h2] * d_h
					ev_p += m.weights[h2]
					if h2 == 0 do hk_best = hk_h
				}
			}
			tot := ev_d + ev_s
			if tot > best_score_ev {
				best_score_ev = tot
				best_ev_dmg = ev_d
				best_prob = ev_p
				best_m_dir = m_dir
				best_hit_k = hk_best
			}
		}
	}

	if best_ev_dmg <= 0.0 || best_prob < weapon_min_hit_prob(sh.weapon) {
		if sh.weapon == .M79 {
			ca, ed, ep, mok := solve_m79_splash(b, g, slot, sh, enemy_id)
			if mok do return ca, 12, ed, ep, true
		}
		return {}, 0, 0, 0, false
	}

	ca, of := shooter_cmd_aim(g, sh, best_m_dir)
	vc := best_m_dir * stats.speed + inh
	if !arc_wall_clear(g, of, vc, best_hit_k, sh.s.team) {
		if sh.weapon == .M79 {
			sca, ed, ep, mok := solve_m79_splash(b, g, slot, sh, enemy_id)
			if mok do return sca, 12, ed, ep, true
		}
		return {}, best_hit_k, 0, 0, false
	}
	if hits_friendly_along_arc(b, g, slot, of, vc, best_hit_k, explosive, sh.weapon) {
		return {}, best_hit_k, 0, 0, false
	}
	return ca, best_hit_k, best_ev_dmg, best_prob, true
}

@(private = "file")
weapon_min_hit_prob :: proc(wpn: res.Weapon) -> f32 {
	#partial switch wpn {
	case .MP5, .Minigun, .Minimi, .Steyr_AUG, .AK74, .USSOCOM: return 0.14
	case .Barrett, .Ruger77, .M79, .LAW:                      return 0.25
	case .Spas12:                                             return 0.16
	}
	return 0.14
}

@(private = "file")
solve_best_gun_shot :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, sh: ^Shooter_State, order: ^Tactical_Order, move: ^Move_Plan, buttons: game.Buttons,
) -> (best_slot: int, best_score: f32, best_aim: Vec2, best_dmg: f32, best_prob: f32) {
	_ = buttons
	best_slot = -1
	w := &g.world
	me := &w.soldiers[slot]
	wpn := sh.weapon
	ours := lib.flag_of(w, b.team)
	theirs := lib.flag_of(w, lib.enemy_of(b.team))
	own_base := lib.base_of(g, b.team)
	max_range := weapon_max_range(wpn)
	my_chest := sh.s.body.pos + hitbox_center_offset(sh.s.controls.stance)

	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		rem_hp := e.vitals.health - (b.incoming_damage[ei] + b.combat.claimed_damage[ei])
		if rem_hp <= 1.0 do continue
		dist := utils.length(e.body.pos - sh.s.body.pos)
		if dist > max_range do continue
		if e.vitals.cease_fire > i32(dist / max(sh.info.stats.speed, 10.0)) + 16 do continue
		if lib.instructions_left() <= order.hard_stop_fuel + 800_000 do break

		if wpn == .Punch || wpn == .Knife || wpn == .Chainsaw {
			ec := e.body.pos + hitbox_center_offset(e.controls.stance)
			if dist < 24.0 && e.vitals.cease_fire < 0 && lib.shot_clear(g, my_chest, ec) {
				dmg_melee: f32 = 200.0 if wpn == .Knife else 75.0
				sc := 250.0 - dist
				if sc > best_score do best_score, best_slot, best_aim, best_dmg, best_prob = sc, ei, ec - sh.vel, dmg_melee, 1.0
			}
			continue
		}

		aim_pt, _, exp_dmg, hit_prob, ok := solve_ballistic_shot(b, g, slot, sh, i32(ei))
		if !ok do continue

		is_ec := false
		if holder, held := ours.holder.?; held && int(holder) == ei do is_ec = true
		min_d: f32 = 2.8 if is_ec else 4.2
		if exp_dmg < min_d do continue

		prio: f32 = 1.0
		if is_ec do prio *= 6.5
		if ours.found && !ours.home && ours.holder == nil && utils.length(e.body.pos - ours.pos) < 240.0 do prio *= 4.0
		if theirs.found && !theirs.home && theirs.holder == nil && utils.length(e.body.pos - theirs.pos) < 220.0 do prio *= 3.0
		if utils.length(e.body.pos - own_base) < 350.0 && ours.home do prio *= 2.2
		if holder, held := theirs.holder.?; held {
			if holder == slot && dist < 350.0 do prio *= 1.5
			else if holder != slot && lib.alive(w, holder) && utils.length(e.body.pos - w.soldiers[holder].body.pos) < 260.0 do prio *= 2.5
		}
		if theirs.home && order.role == .Breaker && utils.length(e.body.pos - theirs.pos) < 90.0 do prio *= 1.8
		if order.focus_target == i32(ei) do prio *= 1.4
		for k in i32(0) ..< b.my_count {
			aid := b.my_slots[k]
			if aid != slot && lib.alive(w, aid) && b.combat.last_target[aid] == i32(ei) {
				prio *= 1.25
				break
			}
		}
		score := prio * (exp_dmg / max(rem_hp, 25.0))
		if exp_dmg >= rem_hp do score *= 1.40
		if score > best_score {
			best_score, best_slot, best_aim, best_dmg, best_prob = score, ei, aim_pt, exp_dmg, hit_prob
		}
	}
	_ = me
	return
}

@(private = "file")
solve_knife_throw :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, me: ^game.Soldier, move: ^Move_Plan, buttons: game.Buttons,
) -> (ok: bool, aim: Vec2) {
	sh := make_shooter(g, slot, buttons, me)
	w := &g.world
	k_stats := &g.resources.weapons[.Thrown_Knife].stats
	spd := max(k_stats.speed * 1.5, f32(12.0))
	ag := sh.grav
	best_d := f32(260.0)
	best_aim: Vec2
	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		if e.vitals.cease_fire > 8 do continue
		d := utils.length(e.body.pos - sh.s.body.pos)
		if d < 26.0 || d >= best_d do continue
		fl := clamp(i32(d / spd), i32(2), i32(26))
		_, ec := enemy_pred_pos_at(b, g, i32(ei), fl)
		orig := sh.s.body.pos + Vec2{0, -10.0}
		rel := Vec2{ec.x - orig.x, ec.y - 0.5 * ag * f32(fl * fl) - orig.y}
		u := utils.normalize(rel)
		if u == {} do continue
		v0 := u * spd + sh.vel * k_stats.inherited_velocity
		if !arc_wall_clear(g, orig, v0, fl, sh.s.team) do continue
		if hits_friendly_along_arc(b, g, slot, orig, v0, fl, false, .Thrown_Knife) do continue
		best_d = d
		best_aim = orig + u * 2000.0 - sh.vel
		ok = true
	}
	_ = move
	return ok, best_aim
}

@(private = "file")
law_stance_ok :: proc(s: ^game.Soldier) -> bool {
	legs := s.pose.legs
	#partial switch legs.id {
	case .Crouch:                       return legs.frame > 13
	case .Crouch_Run, .Crouch_Run_Back: return true
	case .Prone:                        return legs.frame > 23
	}
	return false
}

@(private = "file")
has_law_opportunity :: proc(b: ^Bots, g: ^game.Game, me: ^game.Soldier, my_pos: Vec2) -> bool {
	w, mc, ours := &g.world, my_pos + Vec2{0, -9.0}, lib.flag_of(&g.world, b.team)
	ob, eb := lib.base_of(g, b.team), lib.base_of(g, lib.enemy_of(b.team))
	for i in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[i].active do continue
		e := &w.soldiers[i]
		d := utils.length(e.body.pos - my_pos)
		if e.vitals.cease_fire > 8 || d < 120.0 || d > 540.0 do continue
		hv := e.vitals.health >= 90.0 || utils.length(e.body.pos - ob) < 260.0 || utils.length(e.body.pos - eb) < 160.0
		if h, ok := ours.holder.?; ok && int(h) == i do hv = true
		if !hv {
			for j in 0 ..< game.MAX_PLAYERS {
				if j != i && b.threat.enemies[j].active && utils.length(w.soldiers[j].body.pos - e.body.pos) < 110.0 {
					hv = true; break
				}
			}
		}
		if hv && !ray_blocked(&g.polymap, mc, lib.chest(e), me.team) do return true
	}
	return false
}

@(private = "file")
solve_law_shot :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, order: ^Tactical_Order, move: ^Move_Plan, base_buttons: game.Buttons,
) -> (ok: bool, buttons: game.Buttons, aim: Vec2) {
	w := &g.world
	me := &w.soldiers[slot]
	if me.vitals.cease_fire >= 0 || !(me.body.on_ground || me.body.on_ground_permanent || me.body.on_ground_for_law) {
		return false, base_buttons, {}
	}
	sh := make_shooter(g, slot, base_buttons + {.Crouch}, me)
	stats, grav, ours := &g.resources.weapons[.LAW].stats, sh.grav, lib.flag_of(w, b.team)
	best_ei, best_score := -1, f32(0)
	best_aim: Vec2
	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		d := utils.length(e.body.pos - sh.s.body.pos)
		if e.vitals.cease_fire > 12 || d < 165.0 || d > 620.0 do continue
		fl := i32(d / stats.speed)
		pp, _ := enemy_pred_pos_at(b, g, i32(ei), clamp(max(i32(0), me.arsenal.primary.startup_count) + fl, i32(1), i32(32)))
		ap := pp + Vec2{0, 0.0 if (e.body.on_ground || e.body.on_ground_permanent) else -8.0}
		u := utils.normalize(Vec2{ap.x - sh.s.body.pos.x, ap.y - 0.5 * grav * f32(fl * fl) - (sh.s.body.pos.y - 10.0)})
		if u == {} do continue
		ca, orig := shooter_cmd_aim(g, &sh, u)
		rp, rv := orig, u * stats.speed + sh.vel * stats.inherited_velocity
		safe, hit := true, false
		for _ in i32(0) ..< min(fl + 6, i32(36)) {
			rn := rp + rv
			imp: Vec2
			got := false
			if h, blk := res.ray_cast(&g.polymap, rp, rn, utils.length(rv) + 0.5, res.Ray_Filter{bullet = true, team = me.team}); blk {
				imp, got = h.point, true
			} else if p, hc := hit_any_collider(&g.polymap, rp, rn); hc {
				imp, got = p, true
			} else if seg_circle_hit(rp, rn, ap, 16.0) {
				imp, got = rn, true
			}
			if got {
				if utils.length(imp - sh.s.body.pos) < 110.0 do safe = false
				else if utils.length(imp - ap) <= 68.0 do hit = true
				break
			}
			rv.y += grav; rp += rv; rv *= game.BULLET_DAMPING
		}
		if !safe || !hit do continue
		sc := 500.0 / (d + 80.0)
		if h, held := ours.holder.?; held && int(h) == ei do sc *= 3.5
		if order.focus_target == i32(ei) do sc *= 1.4
		if sc > best_score do best_score, best_ei, best_aim = sc, ei, ca
	}
	_ = move
	if best_ei < 0 do return false, base_buttons, {}
	buttons = base_buttons + {.Crouch}
	if law_stance_ok(me) {
		buttons += {.Fire}
		if me.arsenal.primary.startup_count <= 1 do b.combat.claimed_damage[best_ei] += 150.0
	}
	return true, buttons, best_aim
}

@(private = "file")
weapon_max_range :: proc(wpn: res.Weapon) -> f32 {
	#partial switch wpn {
	case .Spas12:                             return 420.0
	case .Desert_Eagles:                       return 1250.0
	case .MP5, .USSOCOM:                       return 950.0
	case .AK74, .Steyr_AUG, .Minimi, .Minigun: return 1250.0
	case .Ruger77:                             return 1300.0
	case .Barrett:                             return 1600.0
	case .M79:                                 return 780.0
	}
	return 950.0
}

@(private = "file")
has_close_los_enemy :: proc(b: ^Bots, g: ^game.Game, me: ^game.Soldier, my_pos: Vec2, max_dist: f32) -> bool {
	w := &g.world
	my_chest := my_pos + Vec2{0, -9.0}
	for i in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[i].active do continue
		e := &w.soldiers[i]
		if e.vitals.cease_fire > 4 do continue
		d := utils.length(e.body.pos - my_pos)
		if d <= max_dist && (e.vitals.health < 95.0 || d < 280.0) && !ray_blocked(&g.polymap, my_chest, lib.chest(e), me.team) {
			return true
		}
	}
	return false
}

ray_blocked :: proc(pm: ^res.Poly_Map, a, b: Vec2, team: res.Team) -> bool {
	_, blocked := res.ray_cast(pm, a, b, utils.length(b - a) + 2.0, res.Ray_Filter{bullet = true, team = team})
	return blocked
}

hit_any_collider :: proc(pm: ^res.Poly_Map, a, b: Vec2) -> (Vec2, bool) {
	for &col in pm.colliders {
		if !col.active do continue
		if p, ok := utils.line_circle_collision(a, b, col.pos, col.radius / 1.7); ok do return p, true
	}
	return {}, false
}

@(private = "file")
sign_of :: #force_inline proc(x: f32) -> f32 {
	return 1.0 if x > 0 else (-1.0 if x < 0 else 0.0)
}

@(private = "file")
closest_point_on_seg :: #force_inline proc(a, b, p: Vec2) -> Vec2 {
	ab := b - a
	len2 := linalg.dot(ab, ab)
	if len2 < 1e-6 do return a
	return a + ab * clamp(linalg.dot(p - a, ab) / len2, 0.0, 1.0)
}

is_rolling :: #force_inline proc(body: ^res.Animation_State) -> bool {
	return body.id == .Roll || body.id == .Roll_Back
}

bullet_poly_solid :: proc(type: res.Polygon_Type, team: res.Team) -> bool {
	#partial switch type {
	case .Only_Player, .Doesnt, .Only_Flaggers, .Not_Flaggers, .Background, .Background_Transition: return false
	}
	return res.bullet_collides(type, team)
}

seg_circle_hit :: #force_inline proc(a, b, center: Vec2, radius: f32) -> bool {
	d := center - closest_point_on_seg(a, b, center)
	return d.x * d.x + d.y * d.y <= radius * radius
}
