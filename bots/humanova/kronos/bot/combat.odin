package bot

import "core:math"
import "core:math/linalg"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

HYP_COUNT      :: 3
CAND_COUNT     :: 4
TRACK_LEN      :: 56
TRACK_SHORT    :: 36
PRED_RING_LEN  :: 8
PRED_LAG_TICKS :: 6

Enemy_Motion_Model :: struct {
	initialized: bool,
	valid_track: bool,
	track_len:   i32,
	last_tick:   u32,
	last_life:   u8,
	weights:     [HYP_COUNT]f32,
	ring_tick:   [PRED_RING_LEN]u32,
	ring_pred:   [PRED_RING_LEN][HYP_COUNT]Vec2,
	pos:         [HYP_COUNT][TRACK_LEN]Vec2,
	center:      [HYP_COUNT][TRACK_LEN]Vec2,
	stance:      [HYP_COUNT][TRACK_LEN]game.Stance,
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
	rng:            Bot_Rng,
	claimed_damage: [game.MAX_PLAYERS]f32,
	enemy_models:   [game.MAX_PLAYERS]Enemy_Motion_Model,
	nade:           [game.MAX_PLAYERS]Nade_Slot_State,
	last_fire_tick: [game.MAX_PLAYERS]u32,
	last_hit_tick:  [game.MAX_PLAYERS]u32,
	last_tick:      u32,
}

combat_init :: proc(b: ^Bots, seed: u64) {
	b.combat = {}
	b.combat.sim = new(lib.Sim)
	lib.sim_init(b.combat.sim)
	rng_seed(&b.combat.rng, seed ~ 0xC0B47A1D5EED1234)
	for i in 0 ..< game.MAX_PLAYERS do b.combat.nade[i].target_slot = -1
}

combat_new_round :: proc(b: ^Bots, g: ^game.Game) {
	saved_rng, saved_sim := b.combat.rng, b.combat.sim
	b.combat = {}
	b.combat.rng, b.combat.sim = saved_rng, saved_sim
	if b.combat.sim == nil {
		b.combat.sim = new(lib.Sim)
		lib.sim_init(b.combat.sim)
	}
	for i in 0 ..< game.MAX_PLAYERS do b.combat.nade[i].target_slot = -1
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

// Exact HIT_PARTS skeleton center offsets: Stand {-2.2,-11.2}, Crouch {-2.4,-4.8}, Prone {-2.0,-2.8}
hitbox_center_offset :: proc(stance: game.Stance) -> Vec2 {
	switch stance {
	case .Stand:  return {-2.2, -11.2}
	case .Crouch: return {-2.4, -4.8}
	case .Prone:  return {-2.0, -2.8}
	}
	return {-2.2, -11.2}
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
		m.weights = {0.58, 0.24, 0.18}
		m.ring_tick = {}
	} else {
		if tick >= PRED_LAG_TICKS {
			past := tick - PRED_LAG_TICKS
			idx := past & (PRED_RING_LEN - 1)
			if m.ring_tick[idx] == past {
				w_sum: f32 = 0
				for h in 0 ..< HYP_COUNT {
					d := pos - m.ring_pred[idx][h]
					m.weights[h] = 0.80 * m.weights[h] + 0.20 / (20.0 + d.x * d.x + d.y * d.y)
					w_sum += m.weights[h]
				}
				if w_sum > 1e-6 {
					inv := 1.0 / w_sum
					nsum: f32 = 0
					for h in 0 ..< HYP_COUNT {
						m.weights[h] = max(m.weights[h] * inv, 0.06)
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
	if !s.body.on_ground {
		if .Jet in held do rev -= {.Jet}
		else if s.body.jet_fuel > 8 do rev += {.Jet}
	}

	hyp_btns := [HYP_COUNT]game.Buttons{held, {}, rev}
	steps := clamp(rollout_len, PRED_LAG_TICKS, TRACK_LEN)
	eid := game.Soldier_Id(enemy_id)
	use_fast := fast_enemy_can_use(b, s)

	completed: i32 = 0
	for h in i32(0) ..< HYP_COUNT {
		if lib.instructions_left() <= hard_stop_fuel {
			if completed == 0 do return
			m.pos[h] = m.pos[0]
			m.center[h] = m.center[0]
			m.stance[h] = m.stance[0]
			continue
		}
		if use_fast {
			fs: Fast_State
			fast_state_load(&fs, w, eid)
			for k in i32(0) ..< steps {
				fast_enemy_step(b, g, &fs, hyp_btns[h], fs.body.pos + aim_rel)
				m.pos[h][k] = fs.body.pos
				m.stance[h][k] = fs.stance
				m.center[h][k] = fs.body.pos + hitbox_center_offset(fs.stance)
			}
		} else {
			sim := b.combat.sim
			lib.sim_load(sim, w, eid)
			sim.world.soldiers[eid].remote = true
			for k in i32(0) ..< steps {
				cur := &sim.world.soldiers[eid]
				lib.sim_step(sim, &g.resources, eid, game.Command{buttons = hyp_btns[h], aim = cur.body.pos + aim_rel})
				sol := &sim.world.soldiers[eid]
				m.pos[h][k] = sol.body.pos
				m.stance[h][k] = sol.controls.stance
				m.center[h][k] = sol.body.pos + hitbox_center_offset(sol.controls.stance)
			}
		}
		completed += 1
	}

	m.track_len = steps
	m.valid_track = (steps >= TRACK_SHORT)
	slot_idx := tick & (PRED_RING_LEN - 1)
	m.ring_tick[slot_idx] = tick
	for h in 0 ..< HYP_COUNT do m.ring_pred[slot_idx][h] = m.pos[h][PRED_LAG_TICKS - 1]
}

enemy_pred_pos_at :: proc(b: ^Bots, g: ^game.Game, enemy_id, ticks: i32) -> (pos, center: Vec2) {
	m := &b.combat.enemy_models[enemy_id]
	e := &g.world.soldiers[enemy_id]
	if m.track_len > 0 {
		bh: i32 = 0
		for h in i32(1) ..< HYP_COUNT do if m.weights[h] > m.weights[bh] do bh = h
		if ticks < m.track_len {
			k := max(ticks, i32(0))
			return m.pos[bh][k], m.center[bh][k]
		}
		last := m.track_len - 1
		vel := m.pos[bh][last] - m.pos[bh][max(last - 1, i32(0))]
		p := m.pos[bh][last] + vel * f32(min(ticks - last, i32(18)))
		return p, p + hitbox_center_offset(m.stance[bh][last])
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

	// Lazy 6t vs 36t enemy rollout: 36t only when an ally can fire soon or is throwing/scanning grenades
	any_ready := false
	for k in i32(0) ..< b.my_count {
		sid := b.my_slots[k]
		ally := &w.soldiers[sid]
		if !ally.active || ally.vitals.dead || ally.vitals.cease_fire >= 0 do continue
		gun_ok := ally.arsenal.primary.ammo > 0 && ally.arsenal.primary.fire_count <= 2
		nade_ok := ally.arsenal.grenades > 0 && (ally.pose.body.id == .Throw || (ally.arsenal.grenade_can_throw && (w.tick + u32(sid)) % 2 == 0))
		if gun_ok || nade_ok {
			any_ready = true
			break
		}
	}
	rollout_len: i32 = TRACK_LEN if any_ready else PRED_LAG_TICKS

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
			need_long := false
			for k in i32(0) ..< b.my_count {
				sid := b.my_slots[k]
				ally := &w.soldiers[sid]
				if !ally.active || ally.vitals.dead || ally.vitals.cease_fire >= 0 do continue
				d := utils.length(s.body.pos - ally.body.pos)
				if d <= 560.0 {
					if e_len < TRACK_SHORT do e_len = TRACK_SHORT
				} else if d <= 1250.0 && ally.arsenal.primary.ammo > 0 && ally.arsenal.primary.fire_count <= 2 {
					need_long = true
				}
			}
			if need_long do e_len = TRACK_LEN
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
	case .AK74, .Steyr_AUG, .Minimi: base = 1.15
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

	for t in i32(0) ..< max_t {
		if abs(pos.x) > bound || abs(pos.y) > bound {
			ticks_left = -1
			break
		}
		next_p := pos + vel
		if hit, blocked := res.ray_cast(pm, pos, next_p, utils.length(vel) + 1.0, res.Ray_Filter{bullet = true, team = oteam}); blocked {
			exp_pos, ticks_left = hit.point, t
			break
		}
		if p, ok := hit_any_collider(pm, pos, next_p); ok {
			exp_pos, ticks_left = p, t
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
				break
			}
		}
		if hit_s do break
		vel.y += grav
		pos += vel
		vel *= game.BULLET_DAMPING
	}
	if ticks_left < 0 do return

	if !is_ours && b.threat.hazard_count < MAX_HAZARDS {
		b.threat.hazards[b.threat.hazard_count] = Hazard{
			kind = .Rocket_M79, owner = blt.owner, pos = blt.pos, vel = blt.velocity,
			explode_pos = exp_pos, ticks_left = ticks_left, blast_radius = game.M79_EXPLOSION_RADIUS, peak_damage = 160.0,
		}
		b.threat.hazard_count += 1
	}
	if is_ours {
		r2 := game.M79_EXPLOSION_RADIUS * game.M79_EXPLOSION_RADIUS
		m79_dmg := g.resources.weapons[.M79].stats.damage
		for ei in 0 ..< game.MAX_PLAYERS {
			if !b.threat.enemies[ei].active || w.soldiers[ei].vitals.cease_fire >= 0 do continue
			_, ep := enemy_pred_pos_at(b, g, i32(ei), ticks_left)
			d := exp_pos - ep
			d2 := d.x * d.x + d.y * d.y
			if d2 < r2 do b.incoming_damage[ei] += min((1.0 / (math.sqrt(d2) + 1.0)) * m79_dmg, 160.0) * 0.8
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
			end_p := blt.pos + blt.velocity * 10.0
			for k in i32(0) ..< b.my_count {
				fs := &w.soldiers[b.my_slots[k]]
				if !fs.active || fs.vitals.dead do continue
				if seg_circle_hit(blt.pos, end_p, fs.body.pos + Vec2{0, -9.0}, 28.0) {
					b.threat.hazards[b.threat.hazard_count] = Hazard{
						kind = .Fast_Bullet, owner = blt.owner, pos = blt.pos, vel = blt.velocity,
						explode_pos = end_p, ticks_left = 8, blast_radius = 18.0, peak_damage = spd * blt.damage,
					}
					b.threat.hazard_count += 1
					break
				}
			}
		}
		return
	}

	pos, vel := blt.pos, blt.velocity
	max_t := min(blt.timeout, i32(22))
	stats := &g.resources.weapons[blt.weapon].stats
	for t in i32(0) ..< max_t {
		if abs(pos.x) > bound || abs(pos.y) > bound do break
		next_p := pos + vel
		for ei in 0 ..< game.MAX_PLAYERS {
			if !b.threat.enemies[ei].active || w.soldiers[ei].vitals.cease_fire >= 0 do continue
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

	// Pin combat_aim_active on firing tick (wider range + carriers can defend against close chasers)
	info := &g.resources.weapons[wpn]
	ready := (me.arsenal.primary.fire_count == 0 && me.arsenal.burst_count == 0) ||
		(info.stats.start_up_time > 0 && me.arsenal.primary.fire_count == 0 && me.arsenal.primary.startup_count <= 4)
	pin_max_d: f32 = 520.0 if order.carrying_flag else 950.0
	if los && bd < pin_max_d && me.vitals.cease_fire < 2 && me.arsenal.primary.ammo > 0 && tgt.vitals.cease_fire <= 2 && ready {
		lt := i32(clamp(bd / max(info.stats.speed, 18.0), 0.0, f32(TRACK_LEN - 1)))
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
	case .AK74, .Steyr_AUG, .Minimi, .Minigun: hint.ideal_dist = 310.0
	case .Ruger77:                            hint.ideal_dist = 420.0
	case .Barrett:                            hint.ideal_dist = 560.0
	case:                                     hint.ideal_dist = 260.0
	}
	return hint
}

combat_decide_action :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, order: ^Tactical_Order, move: ^Move_Plan) -> game.Command {
	w := &g.world
	me := &w.soldiers[slot]
	if !me.active || me.vitals.dead do return game.Command{aim = me.body.pos}

	btns := move.buttons - {.Fire, .Throw, .Reload, .Change, .Flag_Throw, .Drop, .Suicide}
	face: f32 = f32(me.body.direction)
	if abs(move.next_vel.x) > 0.3 do face = 1.0 if move.next_vel.x > 0 else -1.0
	def_aim := move.next_pos + Vec2{face * 300.0, -10.0} - move.next_vel
	sync_aim := move.locked_aim if (move.locked_aim.x != 0 || move.locked_aim.y != 0) else def_aim

	if order.want_flag_throw && !is_rolling(&me.pose.body) && me.carrying.held != nil {
		return game.Command{buttons = btns + {.Flag_Throw}, aim = order.flag_throw_aim - move.next_vel}
	}
	// Only let aim_lock_strict silence combat if we are actually mid-roll or cannot fire right now
	strict_hold := move.aim_lock_strict && me.pose.body.id != .Throw &&
		(is_rolling(&me.pose.body) || me.arsenal.primary.ammo <= 0 || me.arsenal.primary.fire_count > 0 || me.vitals.cease_fire >= 0)
	if strict_hold do return game.Command{buttons = btns, aim = move.locked_aim}
	if me.pose.body.id == .Throw {
		// Prevent movement buttons from cancelling an active throw windup
		when K_GREN_GUARD > 0 {
			btns -= {.Prone}
			if me.pose.legs.id == .Jump_Side do btns -= {.Jet}
		}
		if ov, gb, ga := grenade_decide(b, g, slot, order, move, btns, sync_aim); ov do return game.Command{buttons = gb, aim = ga}
	}

	wpn, sec := me.arsenal.primary.weapon, me.arsenal.secondary.weapon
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
			return game.Command{buttons = btns + {.Fire}, aim = e.body.pos + Vec2{0, -9.0} - move.next_vel}
		}
		if e.controls.stance == .Stand && e.vitals.cease_fire < 0 && !order.carrying_flag do btns += {.Crouch}
	}

	if !is_rolling(&me.pose.body) && me.pose.body.id != .Change {
		if wpn == .LAW && me.arsenal.primary.ammo == 0 do return game.Command{buttons = btns + {.Change}, aim = sync_aim}
		if wpn == .USSOCOM && game.weapon_is_primary(sec) && (me.arsenal.primary.ammo == 0 || (me.arsenal.secondary.ammo > 0 && md > 260.0)) {
			return game.Command{buttons = btns + {.Change}, aim = sync_aim}
		}
		if me.arsenal.primary.ammo == 0 && sec == .USSOCOM && me.arsenal.secondary.ammo > 0 && has_close_los_enemy(b, g, me, move.next_pos, 420.0) {
			return game.Command{buttons = btns + {.Change}, aim = sync_aim}
		}
		if sec == .LAW && me.arsenal.secondary.ammo > 0 && wpn != .LAW &&
		   (me.body.on_ground || me.body.on_ground_permanent || me.body.on_ground_for_law) && has_law_opportunity(b, g, me, move.next_pos) {
			return game.Command{buttons = btns + {.Change}, aim = sync_aim}
		}
	}

	if wpn == .LAW && me.arsenal.primary.ammo > 0 {
		if ok, lb, la := solve_law_shot(b, g, slot, order, move, btns); ok do return game.Command{buttons = lb, aim = la}
		if md < 160.0 && game.weapon_is_primary(sec) && me.pose.body.id != .Change do return game.Command{buttons = btns + {.Change}, aim = sync_aim}
	}

	info, pri := &g.resources.weapons[wpn], &me.arsenal.primary
	ready := (pri.fire_count == 0 && me.arsenal.burst_count == 0) if (info.semi_auto || info.stats.start_up_time > 0) else (pri.fire_count <= 1)
	can_shoot := me.vitals.cease_fire < 0 && pri.ammo > 0 && me.pose.body.id != .Change && me.pose.body.id != .Melee && !is_rolling(&me.pose.body) && wpn != .LAW

	any_650 := false
	mc := move.next_pos + hitbox_center_offset(me.controls.stance)
	for i in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[i].active do continue
		e := &w.soldiers[i]
		ec := e.body.pos + hitbox_center_offset(e.controls.stance)
		if utils.length(ec - mc) < 650.0 && !ray_blocked(&g.polymap, mc, ec, me.team) {
			any_650 = true; break
		}
	}

	bslot, bscore, baim, bdmg := -1, f32(0), sync_aim, f32(0)
	if can_shoot && ready && lib.instructions_left() > order.hard_stop_fuel + 1_000_000 {
		bslot, bscore, baim, bdmg = solve_best_gun_shot(b, g, slot, order, move, btns)
	}

	// K_GREN_V2 == 1: contact grenade before non-lethal gun; K_GREN_V2 == 2: fire ready gun first, then contact grenade on cooldown/no-LOS
	when K_GREN_V2 == 1 {
		lethal_gun := bslot >= 0 && bscore > 0.0 && bdmg >= w.soldiers[bslot].vitals.health
		if !lethal_gun && me.arsenal.grenades > 0 && me.vitals.cease_fire < 0 && md > 85.0 {
			if ov, gb, ga := grenade_decide(b, g, slot, order, move, btns, sync_aim); ov {
				when K_GREN_GUARD > 0 {
					gb -= {.Prone}
					if me.pose.legs.id == .Jump_Side do gb -= {.Jet}
				}
				return game.Command{buttons = gb, aim = ga}
			}
		}
	}

	if bslot >= 0 && bscore > 0.0 {
		if me.pose.legs.id == .Jump_Side && .Jet in btns && ((me.body.direction == -1 && .Right in btns) || (me.body.direction == 1 && .Left in btns)) {
			btns -= {.Jet}
		}
		if me.controls.stance == .Stand && wpn != .Punch && wpn != .Knife && wpn != .Chainsaw {
			for k in i32(0) ..< b.my_count {
				aid := b.my_slots[k]
				if aid == slot do continue
				al := &w.soldiers[aid]
				if al.active && !al.vitals.dead && al.controls.stance == .Stand && utils.length(move.next_pos - al.body.pos) < 14.0 {
					btns += {.Crouch}; break
				}
			}
		}
		if pri.fire_count == 0 && pri.startup_count == 0 do b.combat.claimed_damage[bslot] += bdmg * 0.75
		return game.Command{buttons = btns + {.Fire}, aim = baim}
	}
	if move.aim_lock_strict && me.pose.body.id != .Throw do return game.Command{buttons = btns, aim = move.locked_aim}

	when K_GREN_V2 != 1 {
		if me.arsenal.grenades > 0 && me.vitals.cease_fire < 0 && md > 85.0 {
			if ov, gb, ga := grenade_decide(b, g, slot, order, move, btns, sync_aim); ov {
				when K_GREN_GUARD > 0 {
					gb -= {.Prone}
					if me.pose.legs.id == .Jump_Side do gb -= {.Jet}
				}
				return game.Command{buttons = gb, aim = ga}
			}
		}
	}

	rth: i32 = 2 if wpn == .Desert_Eagles else max(info.stats.ammo / 3, i32(1))
	car_ok := !order.carrying_flag || (pri.ammo == 1 && md > 600.0)
	if !any_650 && md > 420.0 && utils.length(move.next_pos - order.goal_pos) > 220.0 && car_ok &&
	   pri.ammo > 0 && pri.ammo < info.stats.ammo && pri.ammo <= rth &&
	   me.pose.body.id != .Change && me.pose.body.id != .Throw && me.pose.body.id != .Reload && !is_rolling(&me.pose.body) &&
	   wpn != .LAW && wpn != .Punch && wpn != .Knife && wpn != .Chainsaw {
		return game.Command{buttons = btns + {.Reload}, aim = sync_aim}
	}
	return game.Command{buttons = btns, aim = sync_aim}
}

// =============================================================================
// Deterministic Spread / Movement-Acc / Bink Cancellation
// =============================================================================

@(private = "file")
shot_random :: proc(key, index: u32) -> f32 {
	x := key * 2654435761 + index * 40503
	x ~= x >> 16
	x *= 0x7FEB352D
	x ~= x >> 15
	x *= 0x846CA68B
	x ~= x >> 16
	return f32(x >> 8) / f32(1 << 24) * 2.0 - 1.0
}

@(private = "file")
shot_key :: proc(id: game.Soldier_Id, count: u32) -> u32 {
	return (u32(id) + 1) << 16 | (count & 0xFFFF)
}

@(private = "file")
spread_offset :: proc(key: u32, idx: int, amt: f32) -> Vec2 {
	return {shot_random(key, 2 + 2 * u32(idx)) * amt, shot_random(key, 3 + 2 * u32(idx)) * amt}
}

@(private = "file")
predict_movement_inaccuracy :: proc(g: ^game.Game, me: ^game.Soldier, buttons: game.Buttons) -> f32 {
	acc := g.resources.weapons[me.arsenal.primary.weapon].stats.movement_accuracy
	if acc <= 0 do return 0
	legs := me.pose.legs
	#partial switch legs.id {
	case .Jump, .Jump_Side, .Run, .Run_Back, .Roll, .Roll_Back: return acc * 7.0
	}
	if .Jet in buttons && me.body.jet_fuel > 0 do return acc * 7.0
	low := legs.id == .Prone || legs.id == .Prone_Move || legs.id == .Crouch || legs.id == .Crouch_Run || legs.id == .Crouch_Run_Back
	if (!me.body.on_ground_permanent && !low) || legs.id == .Get_Up ||
	   (legs.id == .Prone && legs.frame < g.resources.animations[.Prone].frame_count) {
		return acc * 3.0
	}
	return 0
}

@(private = "file")
predict_shot_deviation :: proc(g: ^game.Game, slot: game.Soldier_Id, me: ^game.Soldier, buttons: game.Buttons) -> Vec2 {
	wpn := me.arsenal.primary.weapon
	info := &g.resources.weapons[wpn]
	stats := &info.stats

	inac := f32(max(i32(0), i32(me.aim.hit_spray) - 1)) * 0.01 + predict_movement_inaccuracy(g, me, buttons)
	if wpn != .Desert_Eagles && wpn != .Spas12 && info.bullet_style != .Shotgun && stats.bullet_spread > 0 {
		legs := me.pose.legs
		if legs.id == .Prone_Move || (legs.id == .Prone && legs.frame > 23) do inac += stats.bullet_spread / 1.625
		else if legs.id == .Crouch_Run || legs.id == .Crouch_Run_Back || (legs.id == .Crouch && legs.frame > 13) do inac += stats.bullet_spread / 1.3
		else do inac += stats.bullet_spread
	}
	inac = min(inac * 0.25, game.MAX_INACCURACY)
	max_dev := game.MAX_INACCURACY * math.sin(inac / game.MAX_INACCURACY * (game.PI / 2.0))
	key := shot_key(slot, me.arsenal.shot_count)
	return {shot_random(key, 0) * max_dev, shot_random(key, 1) * max_dev}
}

@(private = "file")
invert_spread_dir :: proc(u, dev: Vec2) -> Vec2 {
	ud := linalg.dot(u, dev)
	disc := ud * ud + 1.0 - linalg.dot(dev, dev)
	if disc <= 1e-6 do return utils.normalize(u - dev)
	return utils.normalize(u * (ud + math.sqrt(disc)) - dev)
}

@(private = "file")
pose_rotated_hand :: proc(g: ^game.Game, s: ^game.Soldier, next_pos, a: Vec2) -> Vec2 {
	tmp := s^
	tmp.body.pos = next_pos
	tmp.controls.aim = next_pos + a * 3000.0
	return game.soldier_pose(g.resources.animations, &tmp, next_pos)[14]
}

// =============================================================================
// Exact Tick-0 p..p+v Discrete bullet_fly + 4-Candidate Ensemble Solver
// =============================================================================

@(private = "file")
eval_bullet_vs_track :: proc(origin, v0: Vec2, ag: f32, centers: ^[TRACK_LEN]Vec2, n_steps: i32) -> (best_dist: f32, best_k: i32, best_q: Vec2) {
	best_dist, best_k, best_q = 1e9, 0, origin
	p, v := origin, v0
	lim := min(n_steps, i32(TRACK_LEN))
	for k in i32(0) ..< lim {
		tgt := centers[k]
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
hits_friendly_along_arc :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, origin, v0: Vec2, hit_k: i32, explosive: bool) -> bool {
	ag := g.world.gravity * game.BULLET_GRAVITY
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
hit_circle_score :: proc(d, base, bonus, soft_w, soft_r: f32) -> f32 {
	if d <= game.PART_RADIUS do return base + bonus * (1.0 - d / game.PART_RADIUS)
	if d < soft_r do return soft_w * (1.0 - d / soft_r)
	return 0
}

@(private = "file")
solve_ballistic_shot :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, s: ^game.Soldier, enemy_id: i32, next_pos, next_vel: Vec2, buttons: game.Buttons,
) -> (cmd_aim: Vec2, hit_k_out: i32, hit_prob: f32, ok: bool) {
	w := s.arsenal.primary.weapon
	stats := &g.resources.weapons[w].stats
	if stats.speed <= 0.5 do return {}, 0, 0, false

	m := &b.combat.enemy_models[enemy_id]
	e := &g.world.soldiers[enemy_id]
	if !m.valid_track {
		tgt := e.body.pos + hitbox_center_offset(e.controls.stance)
		id := utils.normalize(tgt - (next_pos + Vec2{0, -10}))
		if id == {} do return {}, 0, 0, false
		hand := pose_rotated_hand(g, s, next_pos, id)
		if ray_blocked(&g.polymap, hand, tgt, s.team) do return {}, 0, 0, false
		return hand + id * 3000.0 - next_vel, 4, 0.5, true
	}

	ag := g.world.gravity * game.BULLET_GRAVITY
	inh := next_vel * stats.inherited_velocity
	dev := predict_shot_deviation(g, slot, s, buttons)

	d_sp0, d_sp1, deagle_avg := Vec2{}, Vec2{}, Vec2{}
	if w == .Desert_Eagles {
		skey := shot_key(slot, s.arsenal.shot_count + 1)
		d_sp0 = spread_offset(skey, 0, stats.bullet_spread)
		d_sp1 = spread_offset(skey, 1, stats.bullet_spread)
		deagle_avg = (d_sp0 + d_sp1) * 0.5
	}

	init_dir := utils.normalize(m.center[0][0] - (next_pos + Vec2{0, -10}))
	if init_dir == {} do init_dir = {f32(s.body.direction), 0}
	hand := pose_rotated_hand(g, s, next_pos, init_dir)
	origin := Vec2{hand.x - init_dir.x * 4.0, hand.y - init_dir.y * 4.0 - 2.0}
	if _, inside := res.inside_solid(&g.polymap, origin, false); inside do origin.y += 2.5

	dist0 := utils.length(m.center[0][0] - origin)
	explosive := w == .M79 || w == .LAW
	if explosive && dist0 < 92.0 do return {}, 0, 0, false

	tlen := min(m.track_len, i32(TRACK_LEN))
	centroid: [TRACK_LEN]Vec2
	inv_w := 1.0 / max(m.weights[0] + m.weights[1] + m.weights[2], 1e-5)
	for k in i32(0) ..< tlen {
		centroid[k] = (m.center[0][k] * m.weights[0] + m.center[1][k] * m.weights[1] + m.center[2][k] * m.weights[2]) * inv_w
	}

	cand_u: [CAND_COUNT]Vec2
	cand_k: [CAND_COUNT]i32
	for c in 0 ..< CAND_COUNT {
		trk := &m.center[c] if c < HYP_COUNT else &centroid
		kg := clamp(i32(dist0 / stats.speed), i32(0), tlen - 1)
		u := utils.normalize(trk[kg] - origin)
		if u == {} do u = init_dir
		bk := kg
		for _ in 0 ..< 5 {
			md, ki, bq := eval_bullet_vs_track(origin, u * stats.speed + inh, ag, trk, tlen)
			bk = ki
			if md < 0.35 do break
			tgt := trk[bk]
			u = utils.normalize(u + (tgt - bq) / max(utils.length(tgt - origin), 24.0))
			if u == {} do break
		}
		cand_u[c], cand_k[c] = u, bk
	}

	best_c, best_ev := i32(0), f32(-1.0)
	for c in i32(0) ..< CAND_COUNT {
		u_c := cand_u[c]
		ev: f32 = 0
		if w == .Desert_Eagles {
			vb := utils.normalize(u_c * stats.speed - deagle_avg) * stats.speed + inh
			n := utils.normalize(vb)
			beside := Vec2{origin.x - sign_of(vb.x) * abs(n.y) * 3.0, origin.y + sign_of(vb.y) * abs(n.x) * 3.0}
			for h2 in 0 ..< HYP_COUNT {
				d0, _, _ := eval_bullet_vs_track(origin, vb + d_sp0, ag, &m.center[h2], tlen)
				d1, _, _ := eval_bullet_vs_track(beside, vb + d_sp1, ag, &m.center[h2], tlen)
				ev += m.weights[h2] * (hit_circle_score(d0, 0.55, 0.08, 0.04, 14.0) + hit_circle_score(d1, 0.55, 0.08, 0.04, 14.0))
			}
		} else {
			vb := u_c * stats.speed + inh
			for h2 in 0 ..< HYP_COUNT {
				d0, _, _ := eval_bullet_vs_track(origin, vb, ag, &m.center[h2], tlen)
				ev += m.weights[h2] * hit_circle_score(d0, 1.0, 0.15, 0.06, 15.0)
			}
		}
		if ev > best_ev do best_ev, best_c = ev, c
	}
	if best_ev < 0.08 do return {}, 0, 0, false

	u_best, hit_k := cand_u[best_c], cand_k[best_c]
	u_inv := utils.normalize(u_best * stats.speed - deagle_avg) if w == .Desert_Eagles else u_best
	af := invert_spread_dir(u_inv, dev)
	hf := pose_rotated_hand(g, s, next_pos, af)
	of := Vec2{hf.x - af.x * 4.0, hf.y - af.y * 4.0 - 2.0}
	if _, inside := res.inside_solid(&g.polymap, of, false); inside do of.y += 2.5

	vc := u_best * stats.speed + inh
	if !arc_wall_clear(g, of, vc, hit_k, s.team) do return {}, hit_k, 0, false
	if hits_friendly_along_arc(b, g, slot, of, vc, hit_k, explosive) do return {}, hit_k, 0, false
	return hf + af * 3000.0 - next_vel, hit_k, best_ev, true
}

@(private = "file")
solve_best_gun_shot :: proc(
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, order: ^Tactical_Order, move: ^Move_Plan, buttons: game.Buttons,
) -> (best_slot: int, best_score: f32, best_aim: Vec2, best_dmg: f32) {
	best_slot = -1
	w := &g.world
	me := &w.soldiers[slot]
	wpn := me.arsenal.primary.weapon
	stats := &g.resources.weapons[wpn].stats

	ours := lib.flag_of(w, b.team)
	theirs := lib.flag_of(w, lib.enemy_of(b.team))
	own_base := lib.base_of(g, b.team)
	max_range := weapon_max_range(wpn)
	my_chest := move.next_pos + hitbox_center_offset(me.controls.stance)

	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		if e.vitals.cease_fire > 2 do continue
		rem_hp := e.vitals.health - (b.incoming_damage[ei] + b.combat.claimed_damage[ei])
		if rem_hp <= 1.0 do continue

		dist := utils.length(e.body.pos - move.next_pos)
		if dist > max_range do continue
		if lib.instructions_left() <= order.hard_stop_fuel + 800_000 do break

		if wpn == .Punch || wpn == .Knife || wpn == .Chainsaw {
			ec := e.body.pos + hitbox_center_offset(e.controls.stance)
			if dist < 24.0 && lib.shot_clear(g, my_chest, ec) {
				sc := 200.0 - dist
				if sc > best_score do best_score, best_slot, best_aim, best_dmg = sc, ei, ec - move.next_vel, 75.0
			}
			continue
		}

		aim_pt, _, hit_prob, ok := solve_ballistic_shot(b, g, slot, me, i32(ei), move.next_pos, move.next_vel, buttons)
		if !ok do continue

		raw_dmg := stats.speed * stats.damage * stats.chest_modifier
		if wpn == .Desert_Eagles do raw_dmg *= 2.0
		else if wpn == .Spas12 do raw_dmg *= 4.0
		else if wpn == .M79 do raw_dmg = 155.0
		if wpn != .Barrett && wpn != .M79 && wpn != .LAW {
			if dist > 900.0 do raw_dmg *= 0.25
			else if dist > 500.0 do raw_dmg *= 0.5
		}
		exp_dmg := raw_dmg * min(hit_prob, 1.15)

		is_ec := false
		if holder, held := ours.holder.?; held && int(holder) == ei do is_ec = true
		if exp_dmg < (3.2 if is_ec else 5.0) do continue

		// Vanguard CTF target priority multipliers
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

		score := prio * (exp_dmg / max(rem_hp, 25.0))
		if exp_dmg >= rem_hp do score *= 1.35
		if score > best_score do best_score, best_slot, best_aim, best_dmg = score, ei, aim_pt, exp_dmg
	}
	return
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
	hand := game.soldier_pose(g.resources.animations, me, move.next_pos)[14]
	stats, grav, ours := &g.resources.weapons[.LAW].stats, w.gravity * game.BULLET_GRAVITY, lib.flag_of(w, b.team)
	best_ei, best_score := -1, f32(0)
	best_aim: Vec2

	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		d := utils.length(e.body.pos - move.next_pos)
		if e.vitals.cease_fire > 12 || d < 165.0 || d > 620.0 do continue
		fl := i32(d / stats.speed)
		pp, _ := enemy_pred_pos_at(b, g, i32(ei), clamp(max(i32(0), me.arsenal.primary.startup_count) + fl, i32(1), i32(32)))
		ap := pp + Vec2{0, 0.0 if (e.body.on_ground || e.body.on_ground_permanent) else -8.0}
		orig := hand + Vec2{0, -2.0}
		u := utils.normalize(Vec2{ap.x - orig.x, ap.y - 0.5 * grav * f32(fl * fl) - orig.y})
		if u == {} do continue
		dev := predict_shot_deviation(g, slot, me, base_buttons + {.Crouch})
		a := invert_spread_dir(u, dev)
		rp, rv := orig, utils.normalize(a + dev) * stats.speed + move.next_vel * stats.inherited_velocity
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
				if utils.length(imp - move.next_pos) < 110.0 do safe = false
				else if utils.length(imp - ap) <= 68.0 do hit = true
				break
			}
			rv.y += grav; rp += rv; rv *= game.BULLET_DAMPING
		}
		if !safe || !hit do continue
		sc := 500.0 / (d + 80.0)
		if h, held := ours.holder.?; held && int(h) == ei do sc *= 3.5
		if order.focus_target == i32(ei) do sc *= 1.4
		if sc > best_score do best_score, best_ei, best_aim = sc, ei, hand + a * 3000.0 - move.next_vel
	}
	if best_ei < 0 do return false, base_buttons, {}
	buttons = base_buttons + {.Crouch}
	if law_stance_ok(me) {
		buttons += {.Fire}
		if me.arsenal.primary.startup_count <= 1 do b.combat.claimed_damage[best_ei] += 150.0
	}
	return true, buttons, best_aim
}

// =============================================================================
// Shared Geometry & Physics Helpers (reused by grenades.odin)
// =============================================================================

@(private = "file")
weapon_max_range :: proc(wpn: res.Weapon) -> f32 {
	#partial switch wpn {
	case .Spas12:                        return 360.0
	case .Desert_Eagles:              return 1250.0
	case .MP5, .USSOCOM:             return 900.0
	case .Ruger77, .Barrett:             return 1250.0
	case .M79:                           return 720.0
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
		if d <= max_dist && (e.vitals.health < 95.0 || d < 260.0) && !ray_blocked(&g.polymap, my_chest, lib.chest(e), me.team) {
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
sign_of :: proc(x: f32) -> f32 {
	return 1.0 if x > 0 else (-1.0 if x < 0 else 0.0)
}

@(private = "file")
closest_point_on_seg :: proc(a, b, p: Vec2) -> Vec2 {
	ab := b - a
	len2 := linalg.dot(ab, ab)
	if len2 < 1e-6 do return a
	return a + ab * clamp(linalg.dot(p - a, ab) / len2, 0.0, 1.0)
}

is_rolling :: proc(body: ^res.Animation_State) -> bool {
	return body.id == .Roll || body.id == .Roll_Back
}

bullet_poly_solid :: proc(type: res.Polygon_Type, team: res.Team) -> bool {
	#partial switch type {
	case .Only_Player, .Doesnt, .Only_Flaggers, .Not_Flaggers, .Background, .Background_Transition: return false
	}
	return res.bullet_collides(type, team)
}

seg_circle_hit :: proc(a, b, center: Vec2, radius: f32) -> bool {
	d := center - closest_point_on_seg(a, b, center)
	return d.x * d.x + d.y * d.y <= radius * radius
}
