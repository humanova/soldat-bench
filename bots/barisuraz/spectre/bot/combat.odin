package bot

import "core:math"
import "core:math/linalg"
import "core:mem"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

// =============================================================================
// Spectre v3 Combat Engine:
// - 3-Track Exact Physics Forward Enemy Predictor (Held / Release / Reverse)
// - Online 6-Tick EMA Hypothesis Weights + Ensemble Hit-Circle Maximization
// - Exact Tick-by-Tick Discrete `bullet_fly` Solver + `-2.2 px` Hitbox Shift
// - Deterministic Spread / Movement-Acc / Bink / Deagle-Dual Cancellation
// - Map `Collider` Sandbag + Wall Raycast + `t >= 9` Friendly-Pierce Guard
// - Pro_Micro_Net-Prioritized Simulated Grenade Solver (85..430 px, 11 angles)
// =============================================================================

HYP_COUNT       :: 3
TRACK_LEN       :: 36
PRED_RING_LEN   :: 8
PRED_LAG_TICKS  :: 6
GREN_ANGLES     :: 11
GREN_SIM_TICKS  :: 65
GREN_SAFE_DIST  :: f32(110.0)
GREN_MIN_RANGE  :: f32(85.0)
GREN_MAX_RANGE  :: f32(430.0)
COMBAT_PI       :: f32(3.14159265)
COMBAT_MAX_INAC :: f32(0.5)

Enemy_Motion_Model :: struct {
	initialized: bool,
	valid_track: bool,
	last_tick:   u32,
	weights:     [HYP_COUNT]f32,
	ring_tick:   [PRED_RING_LEN]u32,
	ring_pred:   [PRED_RING_LEN][HYP_COUNT]Vec2,
	pos:         [HYP_COUNT][TRACK_LEN]Vec2,
	center:      [HYP_COUNT][TRACK_LEN]Vec2,
}

Grenade_Plan :: struct {
	active:       bool,
	target_slot:  i32,
	target_frame: i32,
	aim_world:    Vec2,
	est_damage:   f32,
	start_tick:   u32,
}

Combat_State :: struct {
	sim_world:       ^game.World,
	sim_out:         game.Tick_Output,
	enemy_models:    [game.MAX_PLAYERS]Enemy_Motion_Model,
	grenade_plans:   [game.MAX_PLAYERS]Grenade_Plan,
	claimed_dmg:     [game.MAX_PLAYERS]f32,
	last_fired_tick: [game.MAX_PLAYERS]u32,
	last_hit_tick:   [game.MAX_PLAYERS]u32,
	seed:            u64,
}

@(rodata)
GREN_ANGLE_OFFSETS := [GREN_ANGLES]f32 {
	-0.96, -0.78, -0.60, -0.44, -0.28, -0.14, 0.0, 0.14, 0.28, 0.44, 0.62,
}

combat_init :: proc(b: ^Bots, seed: u64) {
	c := new(Combat_State)
	c.sim_world = new(game.World)
	c.seed = seed
	b.combat = c
}

combat_new_round :: proc(b: ^Bots, g: ^game.Game) {
	c := b.combat
	if c == nil do return
	mem.zero(c.sim_world, size_of(game.World))
	c.sim_world.polymap = &g.polymap
	c.sim_world.gravity = g.world.gravity
	c.sim_out = {}
	c.enemy_models = {}
	c.grenade_plans = {}
	c.claimed_dmg = {}
	c.last_fired_tick = {}
	c.last_hit_tick = {}
	b.threats = {}
}

combat_hear :: proc(b: ^Bots, g: ^game.Game, fuel_floor: i64) {
	c := b.combat
	if c == nil || lib.instructions_left() <= fuel_floor do return
	tick := g.world.tick
	for ev in g.output.events.data[:g.output.events.len] {
		#partial switch e in ev {
		case game.Fired:
			c.last_fired_tick[e.soldier] = tick
		case game.Hit:
			if e.amount > 0 {
				c.last_hit_tick[e.target] = tick
			}
		}
	}
}

// =============================================================================
// 1. Exact Skeleton-Shifted Hitbox Offsets & 3-Track Physics Enemy Predictor
// =============================================================================

// Exact Soldat HIT_PARTS chest center (`joints[k] - {2, 0}`):
// Stand {-2.2, -11.2}, Crouch {-2.4, -4.8}, Prone {-2.0, -2.8}
@(private = "file")
hitbox_center_offset :: proc(stance: game.Stance) -> Vec2 {
	switch stance {
	case .Stand:  return {-2.2, -11.2}
	case .Crouch: return {-2.4, -4.8}
	case .Prone:  return {-2.0, -2.8}
	}
	return {-2.2, -11.2}
}

@(private = "file")
stance_chest_offset :: proc(s: ^game.Soldier) -> Vec2 {
	return hitbox_center_offset(s.controls.stance)
}

@(private = "file")
enemy_physics_step :: proc(sw: ^game.World, g: ^game.Game, id: game.Soldier_Id, btns: game.Buttons, aim_rel: Vec2, out: ^game.Tick_Output) {
	s := &sw.soldiers[id]
	game.parachute_catch(sw, s)
	game.soldier_integrate(s, sw.gravity)
	s.body.velocity += s.body.next_push
	s.body.next_push = {}
	s.controls.buttons = btns
	aim_w := s.body.pos + aim_rel
	s.controls.aim = {
		f32(utils.round_half_even(aim_w.x + s.body.velocity.x)),
		f32(utils.round_half_even(aim_w.y + s.body.velocity.y)),
	}
	t0 := sw.tick
	if t0 % 10 == 0 do sw.tick = t0 + 1
	out^ = {}
	game.soldier_control(sw, &g.resources, id, nil, out, false)
	sw.tick = t0
	s.body.direction = 1 if s.controls.aim.x >= s.body.pos.x else -1
	res.animation_advance(g.resources.animations, &s.pose.body)
	res.animation_advance(g.resources.animations, &s.pose.legs)
	if !game.soldier_out_of_bounds(sw.polymap, s.body.pos) {
		game.soldier_collide(sw, &g.resources, id, nil, out)
	}
	game.parachute_carry(sw, s)
	if s.body.jet_fuel < sw.polymap.jet_fuel && .Jet not_in s.controls.buttons {
		if s.body.on_ground || t0 % 2 == 0 do s.body.jet_fuel += 1
	}
	sw.tick = t0 + 1
}

@(private = "file")
enemy_model_update_and_rollout :: proc(b: ^Bots, g: ^game.Game, enemy_id: i32, rollout_len: i32, fuel_floor: i64) {
	c := b.combat
	m := &c.enemy_models[enemy_id]
	s := &g.world.soldiers[enemy_id]
	tick := g.world.tick
	pos := s.body.pos

	if !m.initialized || tick <= m.last_tick || tick - m.last_tick > 12 {
		m.initialized = true
		m.last_tick = tick
		m.weights = {0.58, 0.24, 0.18}
		m.ring_tick = {}
	} else {
		if tick >= PRED_LAG_TICKS {
			past_tick := tick - PRED_LAG_TICKS
			idx := past_tick & (PRED_RING_LEN - 1)
			if m.ring_tick[idx] == past_tick {
				w_sum: f32 = 0
				for h in 0 ..< HYP_COUNT {
					d := pos - m.ring_pred[idx][h]
					err2 := d.x * d.x + d.y * d.y
					like := 1.0 / (20.0 + err2)
					m.weights[h] = 0.80 * m.weights[h] + 0.20 * like
					w_sum += m.weights[h]
				}
				if w_sum > 1e-6 {
					inv := 1.0 / w_sum
					norm_sum: f32 = 0
					for h in 0 ..< HYP_COUNT {
						m.weights[h] = max(m.weights[h] * inv, 0.06)
						norm_sum += m.weights[h]
					}
					inv2 := 1.0 / norm_sum
					for h in 0 ..< HYP_COUNT {
						m.weights[h] *= inv2
					}
				}
			}
		}
		m.last_tick = tick
	}

	m.valid_track = false
	if lib.instructions_left() <= fuel_floor do return

	sw := c.sim_world
	sw.polymap = &g.polymap
	sw.gravity = g.world.gravity
	id := game.Soldier_Id(enemy_id)

	held_btns := s.controls.buttons & {.Left, .Right, .Jump, .Crouch, .Jet}
	aim_rel := s.controls.aim - s.body.pos
	if aim_rel == {} do aim_rel = {f32(s.body.direction) * 200.0, 0}

	// Build 3 exact forward-physics hypotheses:
	// 0: Held (exact current movement buttons)
	// 1: Release ({} buttons -> captures 0.0 ground friction instant stops)
	// 2: Reverse (flipped Left/Right; if airborne toggles Jet)
	rev_btns := held_btns - {.Left, .Right}
	if .Left in held_btns {
		rev_btns += {.Right}
	} else if .Right in held_btns {
		rev_btns += {.Left}
	} else if s.body.velocity.x > 0.25 {
		rev_btns += {.Left}
	} else if s.body.velocity.x < -0.25 {
		rev_btns += {.Right}
	}
	if !s.body.on_ground {
		if .Jet in held_btns {
			rev_btns -= {.Jet}
		} else if s.body.jet_fuel > 8 {
			rev_btns += {.Jet}
		}
	}

	hyp_btns := [HYP_COUNT]game.Buttons{held_btns, {}, rev_btns}
	steps := clamp(rollout_len, PRED_LAG_TICKS, TRACK_LEN)

	completed: i32 = 0
	for h in i32(0) ..< HYP_COUNT {
		if lib.instructions_left() <= fuel_floor {
			if completed == 0 {
				sw.soldiers[id].active = false
				return
			}
			m.pos[h] = m.pos[0]
			m.center[h] = m.center[0]
			continue
		}
		sw.soldiers[id] = s^
		sw.tick = tick
		for k in i32(0) ..< steps {
			enemy_physics_step(sw, g, id, hyp_btns[h], aim_rel, &c.sim_out)
			sol := &sw.soldiers[id]
			m.pos[h][k] = sol.body.pos
			m.center[h][k] = sol.body.pos + hitbox_center_offset(sol.controls.stance)
		}
		completed += 1
	}
	sw.soldiers[id].active = false
	m.valid_track = (steps == TRACK_LEN)

	// Record 6-tick-ahead forecast (index PRED_LAG_TICKS - 1 = 5 is 6 steps ahead)
	slot_idx := tick & (PRED_RING_LEN - 1)
	m.ring_tick[slot_idx] = tick
	for h in 0 ..< HYP_COUNT {
		m.ring_pred[slot_idx][h] = m.pos[h][PRED_LAG_TICKS - 1]
	}
}

@(private = "file")
best_enemy_center_at :: proc(b: ^Bots, g: ^game.Game, enemy_id: i32, ticks: i32) -> Vec2 {
	m := &b.combat.enemy_models[enemy_id]
	if m.valid_track {
		best_h: i32 = 0
		for h in i32(1) ..< HYP_COUNT {
			if m.weights[h] > m.weights[best_h] do best_h = h
		}
		k := clamp(ticks, 0, TRACK_LEN - 1)
		return m.center[best_h][k]
	}
	e := &g.world.soldiers[enemy_id]
	return e.body.pos + stance_chest_offset(e)
}

@(private = "file")
weapon_lethality :: proc(g: ^game.Game, s: ^game.Soldier) -> f32 {
	if s.vitals.cease_fire >= 0 do return 0.15
	w := s.arsenal.primary.weapon
	if s.arsenal.primary.ammo <= 0 && w != .Knife && w != .Punch do return 0.25
	#partial switch w {
	case .Barrett:       return 1.95
	case .M79, .LAW:     return 1.85
	case .Ruger77:       return 1.65
	case .Desert_Eagles: return 1.55
	case .Spas12:        return 1.50
	case .AK74, .Minimi: return 1.35
	case .Steyr_AUG:     return 1.25
	case .MP5:           return 1.20
	case .Minigun:       return 1.40
	case .USSOCOM:       return 0.95
	case .Knife:         return 0.80
	}
	return 0.50
}

// =============================================================================
// 2. Threat Sensor & Active Projectile Simulation (`combat_sense_tick`)
// =============================================================================

@(private = "file")
sync_sim_soldiers :: proc(sw: ^game.World, g: ^game.Game) {
	sw.polymap = &g.polymap
	sw.gravity = g.world.gravity
	sw.tick = g.world.tick
	for i in 0 ..< game.MAX_PLAYERS {
		src := &g.world.soldiers[i]
		if src.active && !src.vitals.dead && src.team != .Spectator {
			sw.soldiers[i] = src^
		} else {
			sw.soldiers[i].active = false
		}
	}
}

@(private = "file")
sim_active_blast :: proc(b: ^Bots, g: ^game.Game, bul: ^game.Bullet) -> (hazard: Blast_Hazard, ok: bool) {
	c := b.combat
	sw := c.sim_world
	sw.bullets[0] = bul^
	sw.bullets[0].active = true

	max_ticks: i32 = 64
	if bul.style == .Frag_Grenade && bul.timeout > 0 && bul.timeout < max_ticks {
		max_ticks = bul.timeout + 1
	}

	for t in i32(0) ..< max_ticks {
		if !sw.bullets[0].active do break
		c.sim_out = {}
		game.bullet_update(sw, &g.resources, game.Bullet_Id(0), nil, &c.sim_out)
		for ev in c.sim_out.events.data[:c.sim_out.events.len] {
			if exp, is_exp := ev.(game.Explosion); is_exp {
				is_frag := bul.style == .Frag_Grenade
				hazard = Blast_Hazard{
					is_frag    = is_frag,
					owner      = bul.owner,
					det_pos    = exp.pos,
					ticks_left = t,
					radius     = exp.radius,
					max_dmg    = 165.0 if is_frag else 155.0,
				}
				sw.bullets[0].active = false
				return hazard, true
			}
		}
		if sw.bullets[0].active {
			game.bullet_fly(&sw.bullets[0], sw.gravity)
		}
	}
	sw.bullets[0].active = false
	return {}, false
}

combat_sense_tick :: proc(b: ^Bots, g: ^game.Game, fuel_floor: i64) {
	c := b.combat
	if c == nil do return

	b.threats = {}
	c.claimed_dmg = {}

	enemy_team := lib.enemy_of(b.team)

	// Lazy 6-step vs 36-step enemy rollout: only run full 36-tick tracks when an ally can fire within 2 ticks
	any_ally_shooting_soon := false
	for k in i32(0) ..< b.n_slots {
		sid := b.slots[k]
		ally := &g.world.soldiers[sid]
		if ally.active && !ally.vitals.dead && ally.vitals.cease_fire < 0 &&
		   ally.arsenal.primary.ammo > 0 && ally.arsenal.primary.fire_count <= 2 {
			any_ally_shooting_soon = true
			break
		}
	}
	rollout_len: i32 = TRACK_LEN if any_ally_shooting_soon else PRED_LAG_TICKS

	// 1. Update enemy tracks and exact 3-track physics motion models
	for i in 0 ..< game.MAX_PLAYERS {
		s := &g.world.soldiers[i]
		if !s.active || s.vitals.dead || s.team != enemy_team {
			if c.enemy_models[i].initialized && (!s.active || s.vitals.dead) {
				c.enemy_models[i].initialized = false
				c.enemy_models[i].valid_track = false
			}
			continue
		}
		enemy_model_update_and_rollout(b, g, i32(i), rollout_len, fuel_floor)
		reloading := s.arsenal.primary.ammo <= 0 || s.pose.body.id == .Reload || s.pose.body.id == .Clip_Out || s.pose.body.id == .Clip_In
		b.threats.enemies[i] = Enemy_Track{
			alive      = true,
			slot       = game.Soldier_Id(i),
			pos        = s.body.pos,
			vel        = s.body.velocity,
			weapon     = s.arsenal.primary.weapon,
			health     = s.vitals.health,
			cease_fire = s.vitals.cease_fire,
			reloading  = reloading,
			lethality  = weapon_lethality(g, s),
		}
	}

	// 2. Scan active bullets for blast hazards & friendly anti-overkill damage claims
	synced_sim := false
	for &bul in g.world.bullets {
		if !bul.active do continue
		owner := &g.world.soldiers[bul.owner]
		if !owner.active do continue

		if owner.team == b.team {
			if bul.style == .Plain || bul.style == .Shotgun || bul.style == .M79 || bul.style == .LAW {
				speed2 := linalg.dot(bul.velocity, bul.velocity)
				if speed2 > 4.0 {
					speed := math.sqrt(speed2)
					for i in 0 ..< game.MAX_PLAYERS {
						if !b.threats.enemies[i].alive do continue
						e := &g.world.soldiers[i]
						rel := (e.body.pos + stance_chest_offset(e)) - bul.pos
						t := linalg.dot(rel, bul.velocity) / speed2
						if t < 0.0 || t > 22.0 do continue
						closest := bul.pos + bul.velocity * t
						dist := utils.length(closest - (e.body.pos + stance_chest_offset(e)))
						if dist <= 18.0 {
							est := bul.damage * speed
							if bul.style == .M79 || bul.style == .LAW do est = 120.0
							c.claimed_dmg[i] += est
						}
					}
				}
			}
			if bul.style == .Frag_Grenade && b.threats.blast_count < MAX_THREAT_BLIPS {
				if lib.instructions_left() <= fuel_floor do continue
				if !synced_sim {
					sync_sim_soldiers(c.sim_world, g)
					synced_sim = true
				}
				if haz, ok := sim_active_blast(b, g, &bul); ok {
					b.threats.blasts[b.threats.blast_count] = haz
					b.threats.blast_count += 1
				}
			}
			continue
		}

		if bul.style == .Frag_Grenade || bul.style == .M79 || bul.style == .LAW {
			if b.threats.blast_count >= MAX_THREAT_BLIPS do continue
			if lib.instructions_left() <= fuel_floor do continue
			if !synced_sim {
				sync_sim_soldiers(c.sim_world, g)
				synced_sim = true
			}
			if haz, ok := sim_active_blast(b, g, &bul); ok {
				b.threats.blasts[b.threats.blast_count] = haz
				b.threats.blast_count += 1
			}
		}
	}
}

// =============================================================================
// 3. Per-Soldier Duel Pose Hint & Incoming Bullet Corridors (`combat_duel_hint`)
// =============================================================================

combat_duel_hint :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, order: ^Macro_Order) -> Duel_Pose_Hint {
	hint := Duel_Pose_Hint{
		nearest_enemy = -1,
		nearest_dist  = 1e7,
	}

	s := &g.world.soldiers[slot]
	if !s.active || s.vitals.dead do return hint

	my_chest := s.body.pos + stance_chest_offset(s)
	enemy_team := lib.enemy_of(b.team)

	// 1. Populate b.threats.bullets (incoming enemy bullets within < 24 ticks of slot)
	b.threats.bullet_count = 0
	incoming_score: [MAX_INCOMING_BUL]f32
	for &bul in g.world.bullets {
		if !bul.active do continue
		if bul.style == .Punch || bul.style == .Knife do continue
		owner := &g.world.soldiers[bul.owner]
		if !owner.active || owner.team != enemy_team do continue

		v2 := linalg.dot(bul.velocity, bul.velocity)
		if v2 < 4.0 do continue
		rel := my_chest - bul.pos
		t := linalg.dot(rel, bul.velocity) / v2
		if t < 0.0 || t >= 24.0 do continue

		grav_y := 0.5 * g.world.gravity * game.BULLET_GRAVITY * t * t
		pred_b := bul.pos + bul.velocity * t + Vec2{0, grav_y}
		miss := utils.length(pred_b - my_chest)
		if miss > 44.0 do continue

		score := t + miss * 0.35
		corr := Bullet_Corridor{
			pos   = bul.pos,
			vel   = bul.velocity,
			ticks = i32(t + 0.5),
		}
		if b.threats.bullet_count < MAX_INCOMING_BUL {
			idx := b.threats.bullet_count
			b.threats.bullets[idx] = corr
			incoming_score[idx] = score
			b.threats.bullet_count += 1
		} else {
			worst_idx: i32 = 0
			for k in i32(1) ..< MAX_INCOMING_BUL {
				if incoming_score[k] > incoming_score[worst_idx] do worst_idx = k
			}
			if score < incoming_score[worst_idx] {
				b.threats.bullets[worst_idx] = corr
				incoming_score[worst_idx] = score
			}
		}
	}

	// 2. Find nearest enemy & nearest LOS enemy
	best_los_id: i32 = -1
	best_los_dist: f32 = 1e7
	close_standing_enemy := false

	for i in 0 ..< game.MAX_PLAYERS {
		tr := &b.threats.enemies[i]
		if !tr.alive do continue
		e := &g.world.soldiers[i]
		e_chest := e.body.pos + stance_chest_offset(e)
		d := utils.length(e_chest - my_chest)
		if d < hint.nearest_dist {
			hint.nearest_dist = d
			hint.nearest_enemy = i32(i)
		}
		if d < 32.0 && e.controls.stance == .Stand && e.vitals.cease_fire < 0 {
			close_standing_enemy = true
		}
		if d < 880.0 && lib.shot_clear(g, my_chest, e_chest) {
			if d < best_los_dist {
				best_los_dist = d
				best_los_id = i32(i)
			}
		}
	}

	if best_los_id >= 0 {
		hint.has_los = true
		hint.engaged = best_los_dist < 760.0
		hint.nearest_enemy = best_los_id
		hint.nearest_dist = best_los_dist
		speed := max(g.resources.weapons[s.arsenal.primary.weapon].stats.speed, 12.0)
		lead_t := i32(clamp(best_los_dist / speed, 0.0, f32(TRACK_LEN - 1)))
		hint.aim_world = best_enemy_center_at(b, g, best_los_id, lead_t)
	} else if hint.nearest_enemy >= 0 {
		e := &g.world.soldiers[hint.nearest_enemy]
		hint.aim_world = e.body.pos + stance_chest_offset(e)
	} else {
		hint.aim_world = order.target_pos
	}

	w := s.arsenal.primary.weapon
	info := &g.resources.weapons[w]
	ammo := s.arsenal.primary.ammo
	fire_count := s.arsenal.primary.fire_count
	reloading := ammo <= 0 || s.pose.body.id == .Reload || s.pose.body.id == .Clip_Out || s.pose.body.id == .Clip_In

	if w == .LAW && ammo > 0 && hint.has_los && best_los_dist >= 95.0 && best_los_dist <= 720.0 {
		hint.must_crouch_law = true
	}

	if hint.has_los && (reloading || (s.vitals.health < 55.0 && best_los_dist < 520.0)) {
		hint.seek_cover = true
	}

	if hint.must_crouch_law {
		hint.prefer_crouch = true
	} else if close_standing_enemy && (s.controls.stance != .Stand || hint.nearest_dist > game.MELEE_DISTANCE + 2.0) {
		hint.prefer_crouch = true
	} else if hint.has_los && !order.carrying_flag && s.vitals.health > 60.0 && ammo > 0 && fire_count <= 4 {
		if (w == .Barrett || w == .Ruger77 || w == .Minimi || w == .AK74) && best_los_dist > 230.0 {
			hint.prefer_crouch = true
		}
	}

	if info.semi_auto {
		hint.semi_ready_soon = hint.has_los && ammo > 0 && fire_count <= 2 && s.arsenal.burst_count == 0
	} else {
		hint.semi_ready_soon = hint.has_los && ammo > 0 && fire_count <= 1
	}

	return hint
}

// =============================================================================
// 4. Exact Discrete `bullet_fly` + Ensemble Hit-Circle Solver + Collider Checks
// =============================================================================

@(private = "file")
combat_shot_random :: proc(key, index: u32) -> f32 {
	x := key * 2654435761 + index * 40503
	x ~= x >> 16
	x *= 0x7FEB352D
	x ~= x >> 15
	x *= 0x846CA68B
	x ~= x >> 16
	return f32(x >> 8) / f32(1 << 24) * 2.0 - 1.0
}

@(private = "file")
combat_shot_key :: proc(id: game.Soldier_Id, count: u32) -> u32 {
	return (u32(id) + 1) << 16 | (count & 0xFFFF)
}

@(private = "file")
combat_sign_of :: proc(x: f32) -> f32 {
	return 1.0 if x > 0 else -1.0 if x < 0 else 0.0
}

@(private = "file")
combat_is_rolling :: proc(id: res.Animation_Id) -> bool {
	return id == .Roll || id == .Roll_Back
}

@(private = "file")
combat_law_stance :: proc(s: ^game.Soldier) -> bool {
	legs := s.pose.legs
	#partial switch legs.id {
	case .Crouch:                       return legs.frame > 13
	case .Crouch_Run, .Crouch_Run_Back: return true
	case .Prone:                        return legs.frame > 23
	}
	return false
}

@(private = "file")
combat_move_inacc :: proc(g: ^game.Game, s: ^game.Soldier, buttons: game.Buttons) -> f32 {
	accuracy := g.resources.weapons[s.arsenal.primary.weapon].stats.movement_accuracy
	if accuracy <= 0 do return 0
	legs := s.pose.legs
	#partial switch legs.id {
	case .Jump, .Jump_Side, .Run, .Run_Back, .Roll, .Roll_Back:
		return accuracy * 7.0
	}
	if .Jet in buttons && s.body.jet_fuel > 0 do return accuracy * 7.0
	lying_or_crouched :=
		legs.id == .Prone || legs.id == .Prone_Move || legs.id == .Crouch || legs.id == .Crouch_Run || legs.id == .Crouch_Run_Back
	if (!s.body.on_ground_permanent && !lying_or_crouched) || legs.id == .Get_Up ||
	   (legs.id == .Prone && legs.frame < g.resources.animations[.Prone].frame_count) {
		return accuracy * 3.0
	}
	return 0
}

@(private = "file")
compute_shot_deviation :: proc(g: ^game.Game, slot: game.Soldier_Id, s: ^game.Soldier, buttons: game.Buttons) -> Vec2 {
	w := s.arsenal.primary.weapon
	info := &g.resources.weapons[w]
	stats := &info.stats

	hit_spray_now := s.aim.hit_spray - 1 if s.aim.hit_spray > 0 else 0
	inaccuracy := f32(hit_spray_now) * 0.01 + combat_move_inacc(g, s, buttons)
	if w != .Desert_Eagles && w != .Spas12 && info.bullet_style != .Shotgun && stats.bullet_spread > 0 {
		legs := s.pose.legs
		if legs.id == .Prone_Move || (legs.id == .Prone && legs.frame > 23) {
			inaccuracy += stats.bullet_spread / 1.625
		} else if legs.id == .Crouch_Run || legs.id == .Crouch_Run_Back || (legs.id == .Crouch && legs.frame > 13) {
			inaccuracy += stats.bullet_spread / 1.3
		} else {
			inaccuracy += stats.bullet_spread
		}
	}
	inaccuracy = min(inaccuracy * 0.25, COMBAT_MAX_INAC)
	max_dev := COMBAT_MAX_INAC * math.sin(inaccuracy / COMBAT_MAX_INAC * (COMBAT_PI / 2.0))
	key := combat_shot_key(slot, s.arsenal.shot_count)
	return Vec2{combat_shot_random(key, 0) * max_dev, combat_shot_random(key, 1) * max_dev}
}

@(private = "file")
invert_spread_dir :: proc(u, dev: Vec2) -> Vec2 {
	ud := linalg.dot(u, dev)
	d2 := linalg.dot(dev, dev)
	disc := ud * ud + 1.0 - d2
	if disc <= 0.0001 do return u
	k := ud + math.sqrt(disc)
	return utils.normalize(u * k - dev)
}

@(private = "file")
pose_rotated_hand :: proc(g: ^game.Game, s: ^game.Soldier, next_pos: Vec2, a: Vec2) -> Vec2 {
	tmp := s^
	tmp.body.pos = next_pos
	tmp.controls.aim = next_pos + a * 3000.0
	joints := game.soldier_pose(g.resources.animations, &tmp, next_pos)
	return joints[14]
}

@(private = "file")
closest_point_on_seg :: proc(a, b, p: Vec2) -> Vec2 {
	ab := b - a
	len2 := linalg.dot(ab, ab)
	if len2 < 1e-6 do return a
	t := clamp(linalg.dot(p - a, ab) / len2, 0.0, 1.0)
	return a + ab * t
}

// Step exact discrete bullet_fly against a single enemy track -> closest approach point, dist, and tick
// Matches world_step order: bullet_collide tests p .. p + v against centers[k] BEFORE bullet_fly runs!
@(private = "file")
eval_bullet_vs_track :: proc(
	origin, v0: Vec2,
	ag: f32,
	centers: ^[TRACK_LEN]Vec2,
) -> (best_dist: f32, best_k: i32, best_q: Vec2) {
	best_dist = 1e9
	best_k = 0
	best_q = origin

	p := origin
	v := v0
	for k in i32(0) ..< TRACK_LEN {
		q_end := p + v
		tgt := centers[k]
		q := closest_point_on_seg(p, q_end, tgt)
		d := utils.length(tgt - q)
		if d < best_dist {
			best_dist = d
			best_k = k
			best_q = q
		} else if k > best_k + 4 && d > best_dist + 25.0 {
			break
		}
		v.y += ag
		p += v
		v *= game.BULLET_DAMPING
	}
	return
}

// Step-by-step map Collider sandbag check + chunked wall raycast along exact discrete bullet path
@(private = "file")
arc_wall_clear :: proc(g: ^game.Game, origin, v0: Vec2, hit_k: i32, team: res.Team) -> bool {
	ag := g.world.gravity * game.BULLET_GRAVITY
	p := origin
	v := v0
	chunk_start := origin
	max_k := max(hit_k, 0)

	for k in i32(0) ..= max_k {
		q_end := p + v
		seg_end := q_end
		if k == max_k {
			// Pull final segment back 4 px short of enemy body center so walls behind hitbox never block
			seg := q_end - p
			slen := utils.length(seg)
			if slen > 4.5 {
				seg_end = q_end - seg * (4.0 / slen)
			} else {
				seg_end = p
			}
		}

		// Check active map sandbag Colliders (radius / 1.7)
		for &col in g.polymap.colliders {
			if !col.active do continue
			if _, hit_c := utils.line_circle_collision(p, seg_end, col.pos, col.radius / 1.7); hit_c {
				return false
			}
		}

		if k % 6 == 0 || k == max_k {
			if _, blocked := res.ray_cast(&g.polymap, chunk_start, seg_end, 100000, {bullet = true, team = team}); blocked {
				return false
			}
			chunk_start = seg_end
		}

		v.y += ag
		p += v
		v *= game.BULLET_DAMPING
	}
	return true
}

// Fixed friendly-arc check (exact tick-0 p .. p + v order):
// - Non-explosive: ONLY block when k >= 9 && k <= hit_k - 1 && dist < 9.5
// - Explosive (M79/LAW): block if k >= 0 && k <= hit_k + 1 && dist < 72.0
@(private = "file")
hits_friendly_along_arc :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, origin, v0: Vec2, hit_k: i32, explosive: bool) -> bool {
	ag := g.world.gravity * game.BULLET_GRAVITY
	min_k: i32 = 0 if explosive else 9
	max_k: i32 = hit_k + 1 if explosive else hit_k - 1
	if max_k < min_k do return false
	guard_r: f32 = 72.0 if explosive else 9.5

	p := origin
	v := v0
	for k in i32(0) ..= max_k {
		q_end := p + v
		if k >= min_k {
			for idx in i32(0) ..< b.n_slots {
				ally_id := b.slots[idx]
				if ally_id == slot do continue
				ally := &g.world.soldiers[ally_id]
				if !ally.active || ally.vitals.dead do continue
				ally_pred := ally.body.pos + stance_chest_offset(ally) + ally.body.velocity * f32(k + 1)
				q := closest_point_on_seg(p, q_end, ally_pred)
				if utils.length(q - ally_pred) < guard_r do return true
			}
		}
		v.y += ag
		p += v
		v *= game.BULLET_DAMPING
	}
	return false
}

// Solve exact discrete bullet_fly lead across 3 physics tracks via ensemble hit-circle maximization
@(private = "file")
solve_ballistic_shot :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	s: ^game.Soldier,
	enemy_id: i32,
	next_pos, next_vel: Vec2,
	buttons: game.Buttons,
) -> (cmd_aim: Vec2, hit_k_out: i32, hit_prob: f32, ok: bool) {
	w := s.arsenal.primary.weapon
	info := &g.resources.weapons[w]
	stats := &info.stats
	if stats.speed <= 0.5 do return {}, 0, 0, false

	m := &b.combat.enemy_models[enemy_id]
	e := &g.world.soldiers[enemy_id]
	if !m.valid_track {
		// Fallback if track wasn't built due to fuel_floor
		tgt := e.body.pos + stance_chest_offset(e)
		init_dir := utils.normalize(tgt - (next_pos + {0, -10}))
		if init_dir == {} do return {}, 0, 0, false
		hand := pose_rotated_hand(g, s, next_pos, init_dir)
		return hand + init_dir * 3000.0 - next_vel, 4, 0.5, true
	}

	ag := g.world.gravity * game.BULLET_GRAVITY
	inh := next_vel * stats.inherited_velocity
	dev := compute_shot_deviation(g, slot, s, buttons)

	// Deagles 2-bullet deterministic spread offsets
	d_sp0, d_sp1, deagle_avg := Vec2{}, Vec2{}, Vec2{}
	if w == .Desert_Eagles {
		skey := combat_shot_key(slot, s.arsenal.shot_count + 1)
		d_sp0 = Vec2{combat_shot_random(skey, 2) * stats.bullet_spread, combat_shot_random(skey, 3) * stats.bullet_spread}
		d_sp1 = Vec2{combat_shot_random(skey, 4) * stats.bullet_spread, combat_shot_random(skey, 5) * stats.bullet_spread}
		deagle_avg = (d_sp0 + d_sp1) * 0.5
	}

	// Compute initial muzzle origin
	init_dir := utils.normalize(m.center[0][0] - (next_pos + {0, -10}))
	if init_dir == {} do init_dir = {f32(s.body.direction), 0}
	hand := pose_rotated_hand(g, s, next_pos, init_dir)
	origin := Vec2{hand.x - init_dir.x * 4.0, hand.y - init_dir.y * 4.0 - 2.0}
	if _, inside := res.inside_solid(&g.polymap, origin, false); inside do origin.y += 2.5

	dist0 := utils.length(m.center[0][0] - origin)
	explosive := w == .M79 || w == .LAW
	if explosive && dist0 < 92.0 do return {}, 0, 0, false

	// Solve candidate unit direction u_h for each of the 3 exact physics tracks
	cand_u: [HYP_COUNT]Vec2
	cand_k: [HYP_COUNT]i32
	for h in 0 ..< HYP_COUNT {
		k_guess := clamp(i32(dist0 / stats.speed), 0, TRACK_LEN - 1)
		u := utils.normalize(m.center[h][k_guess] - origin)
		if u == {} do u = init_dir

		best_k_h: i32 = k_guess
		for _ in 0 ..< 5 {
			v_try := u * stats.speed + inh
			miss_d, bk, bq := eval_bullet_vs_track(origin, v_try, ag, &m.center[h])
			best_k_h = bk
			if miss_d < 0.35 do break
			tgt := m.center[h][bk]
			err := tgt - bq
			scale := max(utils.length(tgt - origin), 24.0)
			u = utils.normalize(u + err / scale)
			if u == {} do break
		}
		cand_u[h] = u
		cand_k[h] = best_k_h
	}

	// Ensemble choice: score each candidate u_h by expected circle-hits across all 3 tracks!
	best_c: i32 = 0
	best_ev: f32 = -1.0
	for c_idx in i32(0) ..< HYP_COUNT {
		u_c := cand_u[c_idx]
		ev: f32 = 0
		if w == .Desert_Eagles {
			u_main := utils.normalize(u_c * stats.speed - deagle_avg)
			v_base := u_main * stats.speed + inh
			n := utils.normalize(v_base)
			beside := Vec2{origin.x - combat_sign_of(v_base.x) * abs(n.y) * 3.0, origin.y + combat_sign_of(v_base.y) * abs(n.x) * 3.0}
			for h2 in 0 ..< HYP_COUNT {
				d0, _, _ := eval_bullet_vs_track(origin, v_base + d_sp0, ag, &m.center[h2])
				d1, _, _ := eval_bullet_vs_track(beside, v_base + d_sp1, ag, &m.center[h2])
				hval: f32 = 0
				if d0 <= game.PART_RADIUS {
					hval += 0.55 + 0.08 * (1.0 - d0 / game.PART_RADIUS)
				} else if d0 < 14.0 {
					hval += 0.04 * (1.0 - d0 / 14.0)
				}
				if d1 <= game.PART_RADIUS {
					hval += 0.55 + 0.08 * (1.0 - d1 / game.PART_RADIUS)
				} else if d1 < 14.0 {
					hval += 0.04 * (1.0 - d1 / 14.0)
				}
				ev += m.weights[h2] * hval
			}
		} else {
			v_base := u_c * stats.speed + inh
			for h2 in 0 ..< HYP_COUNT {
				d0, _, _ := eval_bullet_vs_track(origin, v_base, ag, &m.center[h2])
				hval: f32 = 0
				if d0 <= game.PART_RADIUS {
					hval = 1.0 + 0.15 * (1.0 - d0 / game.PART_RADIUS)
				} else if d0 < 15.0 {
					hval = 0.06 * (1.0 - d0 / 15.0)
				}
				ev += m.weights[h2] * hval
			}
		}
		if ev > best_ev {
			best_ev = ev
			best_c = c_idx
		}
	}

	if best_ev < 0.08 do return {}, 0, 0, false

	u_best := cand_u[best_c]
	hit_k := cand_k[best_c]

	// Center Deagles dual-bullet spread BEFORE exact spread inversion
	u_for_inv := u_best
	if w == .Desert_Eagles {
		u_for_inv = utils.normalize(u_best * stats.speed - deagle_avg)
	}
	a_final := invert_spread_dir(u_for_inv, dev)
	hand_final := pose_rotated_hand(g, s, next_pos, a_final)
	origin_final := Vec2{hand_final.x - a_final.x * 4.0, hand_final.y - a_final.y * 4.0 - 2.0}
	if _, inside := res.inside_solid(&g.polymap, origin_final, false); inside do origin_final.y += 2.5

	v_check := u_best * stats.speed + inh
	if !arc_wall_clear(g, origin_final, v_check, hit_k, s.team) do return {}, hit_k, 0, false
	if hits_friendly_along_arc(b, g, slot, origin_final, v_check, hit_k, explosive) do return {}, hit_k, 0, false

	cmd_aim = hand_final + a_final * 3000.0 - next_vel
	return cmd_aim, hit_k, best_ev, true
}

// =============================================================================
// 5. Pro_Micro_Net-Prioritized Simulated Grenade Solver (85..430 px, 11 angles)
// =============================================================================

@(private = "file")
sim_grenade_candidate :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	me_pos, me_vel, hand: Vec2,
	frame: i32,
	aim_dir: Vec2,
) -> (score: f32, enemy_dmg: f32, safe: bool) {
	c := b.combat
	sw := c.sim_world
	me := &g.world.soldiers[slot]
	frag := &g.resources.weapons[.Frag_Grenade].stats

	dir := utils.normalize(aim_dir)
	if dir == {} do return 0, 0, false
	arc := combat_sign_of(dir.x) / 8.0 * (1.0 - abs(dir.y))
	arc_x := math.sin(dir.y * COMBAT_PI / 2.0) * arc
	arc_y := math.sin(dir.x * COMBAT_PI / 2.0) * arc
	dir = utils.normalize({dir.x + arc_x, dir.y - arc_y})

	vel := dir * (f32(frame) / frag.speed)
	if frame < 24 do vel *= 0.65
	vel += me_vel * frag.inherited_velocity

	origin := Vec2{hand.x + vel.x * 3.0, hand.y - 2.0 + vel.y * 3.0}
	head := Vec2{me_pos.x, me_pos.y - 12.0}
	if _, inside := res.inside_solid(&g.polymap, origin, false); inside do return 0, 0, false
	if _, blocked := res.ray_cast(&g.polymap, head, origin, 50, {bullet = true, team = me.team}); blocked do return 0, 0, false

	sync_sim_soldiers(sw, g)
	sw.bullets[0] = {}
	shot := game.Shot{
		owner    = slot,
		weapon   = .Frag_Grenade,
		pos      = origin,
		velocity = vel,
		damage   = frag.damage,
		number   = me.arsenal.shot_count + 1,
	}
	bid, ok := game.bullet_fire(sw, &g.resources, shot)
	if !ok do return 0, 0, false

	enemy_team := lib.enemy_of(b.team)
	own_flag := lib.flag_of(&g.world, b.team)

	for t in i32(0) ..< GREN_SIM_TICKS {
		if !sw.bullets[bid].active do break

		if t > 0 {
			for i in 0 ..< game.MAX_PLAYERS {
				sol := &sw.soldiers[i]
				if !sol.active do continue
				if !sol.body.on_ground do sol.body.velocity.y += sw.gravity
				next_p := sol.body.pos + sol.body.velocity
				if _, solid := res.inside_solid(&g.polymap, next_p, false); !solid {
					sol.body.pos = next_p
				} else {
					sol.body.velocity *= 0.25
				}
				sol.body.velocity *= game.SOLDIER_DAMPING
			}
		}

		c.sim_out = {}
		game.bullet_update(sw, &g.resources, bid, nil, &c.sim_out)

		exploded := false
		exp_pos := Vec2{}
		for ev in c.sim_out.events.data[:c.sim_out.events.len] {
			#partial switch e in ev {
			case game.Explosion:
				exploded = true
				exp_pos = e.pos
			case game.Hit:
				if e.amount <= 0 do continue
				tgt := &sw.soldiers[e.target]
				if tgt.team == enemy_team && tgt.vitals.cease_fire < t {
					enemy_dmg += e.amount
					w_mult: f32 = 1.0
					if holder, held := own_flag.holder.?; held && holder == e.target {
						w_mult = 1.45
					}
					if e.amount >= tgt.vitals.health {
						w_mult += 0.35
					}
					score += e.amount * w_mult
				}
			}
		}

		if exploded {
			for k in i32(0) ..< b.n_slots {
				ally_id := b.slots[k]
				ally := &sw.soldiers[ally_id]
				if !ally.active do continue
				if utils.length(exp_pos - ally.body.pos) < GREN_SAFE_DIST {
					sw.bullets[bid].active = false
					return 0, 0, false
				}
			}
			sw.bullets[bid].active = false
			return score, enemy_dmg, enemy_dmg > 0
		}

		if sw.bullets[bid].active {
			game.bullet_fly(&sw.bullets[bid], sw.gravity)
		}
	}

	sw.bullets[bid].active = false
	return 0, 0, false
}

@(private = "file")
search_best_grenade :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	me_pos, me_vel, hand: Vec2,
	frame: i32,
	target_id: i32,
	fuel_floor: i64,
) -> (best_aim: Vec2, best_dmg: f32, best_score: f32, found: bool) {
	e := &g.world.soldiers[target_id]
	to_e := (e.body.pos + {0, -8}) - hand
	base_angle := math.atan2(to_e.y, to_e.x)

	for i in 0 ..< GREN_ANGLES {
		if lib.instructions_left() <= fuel_floor do break
		ang := base_angle + GREN_ANGLE_OFFSETS[i]
		dir := Vec2{math.cos(ang), math.sin(ang)}
		sc, dmg, ok := sim_grenade_candidate(b, g, slot, me_pos, me_vel, hand, frame, dir)
		if ok && sc > best_score {
			best_score = sc
			best_dmg = dmg
			best_aim = hand + dir * 3000.0
			found = true
		}
	}
	return
}

// =============================================================================
// 6. Final Command Assembly (`combat_finalize_command`)
// =============================================================================

combat_finalize_command :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	order: ^Macro_Order,
	plan: ^Plan_Result,
) -> game.Command {
	s := &g.world.soldiers[slot]
	cmd := game.Command{
		buttons = plan.move_buttons - {.Fire, .Throw, .Reload, .Change, .Flag_Throw, .Drop, .Suicide},
		aim     = plan.aim_point,
	}
	if !s.active || s.vitals.dead do return cmd

	next_pos := plan.pred_pos
	next_vel := plan.pred_vel
	if next_pos == (Vec2{}) && next_vel == (Vec2{}) {
		v := s.body.velocity + s.body.forces + Vec2{0, g.world.gravity}
		next_pos = s.body.pos + v
		next_vel = v * game.SOLDIER_DAMPING + s.body.next_push
	}

	c := b.combat
	body_anim := s.pose.body.id
	rolling := combat_is_rolling(body_anim)

	// 1. Flag throw ordered by macro (survival pass / relay)
	if order.do_flag_throw && s.carrying.held != nil && !rolling {
		cmd.buttons += {.Flag_Throw}
		cmd.aim = order.flag_throw_aim - next_vel
		return cmd
	}

	// 2. Active grenade windup management (body_anim == .Throw)
	gplan := &c.grenade_plans[slot]
	if body_anim == .Throw {
		if s.arsenal.grenades <= 0 || s.vitals.cease_fire >= 0 {
			gplan.active = false
			return cmd
		}
		frame := i32(s.pose.body.frame)
		hand := s.arsenal.throw_hand
		if frame < 24 {
			// Free throw abort (< frame 15 spends no grenade!) if an unprotected enemy steps into close LOS
			if frame < 15 && s.arsenal.primary.ammo > 0 {
				my_c := next_pos + stance_chest_offset(s)
				for i in 0 ..< game.MAX_PLAYERS {
					tr := &b.threats.enemies[i]
					if !tr.alive || tr.cease_fire >= 0 do continue
					e := &g.world.soldiers[i]
					e_c := e.body.pos + stance_chest_offset(e)
					if utils.length(e_c - my_c) < 260.0 && lib.shot_clear(g, my_c, e_c) {
						gplan.active = false
						return cmd
					}
				}
			}
			cmd.buttons += {.Throw}
			return cmd
		}

		tgt_id := gplan.target_slot
		if tgt_id < 0 || tgt_id >= game.MAX_PLAYERS || !b.threats.enemies[tgt_id].alive {
			tgt_id = -1
			best_d: f32 = GREN_MAX_RANGE + 1.0
			for i in 0 ..< game.MAX_PLAYERS {
				if !b.threats.enemies[i].alive do continue
				d := utils.length(b.threats.enemies[i].pos - next_pos)
				if d >= GREN_MIN_RANGE && d < best_d {
					best_d = d
					tgt_id = i32(i)
				}
			}
		}

		if tgt_id >= 0 && lib.instructions_left() > order.fuel_floor {
			tgt_hp := g.world.soldiers[tgt_id].vitals.health
			rel_aim, rel_dmg, _, ok := search_best_grenade(b, g, slot, next_pos, next_vel, hand, frame, tgt_id, order.fuel_floor)
			if ok && (rel_dmg >= min(tgt_hp, 100.0) || (frame >= 35 && rel_dmg >= 55.0)) {
				cmd.aim = rel_aim - next_vel
				gplan.active = false
				return cmd
			}
		}

		if frame >= 35 {
			safe_dir := Vec2{f32(s.body.direction) * 0.7, -0.714}
			cmd.aim = hand + safe_dir * 3000.0 - next_vel
			gplan.active = false
			return cmd
		}

		cmd.buttons += {.Throw}
		return cmd
	} else {
		gplan.active = false
	}

	// 3. Respect strict_aim (Roll_Back / exact 1-tick backflip trigger): never override aim
	if plan.strict_aim do return cmd

	// 4. Standing Rifle-Butt Execution (instant kill at < 12 px vs standing enemy)
	w := s.arsenal.primary.weapon
	if s.controls.stance == .Stand && s.vitals.cease_fire < 0 && w != .Punch && w != .Knife && w != .Chainsaw && !rolling {
		for i in 0 ..< game.MAX_PLAYERS {
			if !b.threats.enemies[i].alive do continue
			e := &g.world.soldiers[i]
			if e.controls.stance != .Stand || e.vitals.cease_fire >= 0 do continue
			if utils.length(next_pos - (e.body.pos + e.body.velocity)) < game.MELEE_DISTANCE {
				cmd.buttons += {.Fire}
				cmd.aim = e.body.pos - next_vel
				return cmd
			}
		}
	}

	// 5. Evaluate shootable targets — skip solve_ballistic_shot on cooldown ticks (~6 M/tick WASM savings!)
	info := &g.resources.weapons[w]
	stats := &info.stats
	primary := &s.arsenal.primary
	secondary := &s.arsenal.secondary
	own_flag := lib.flag_of(&g.world, b.team)

	ready_to_pull := false
	if info.semi_auto {
		ready_to_pull = primary.fire_count == 0 && s.arsenal.burst_count == 0
	} else if stats.start_up_time > 0 {
		ready_to_pull = primary.fire_count == 0
	} else {
		ready_to_pull = primary.fire_count <= 1
	}

	can_shoot_now := !rolling && body_anim != .Change && body_anim != .Melee && s.vitals.cease_fire < 0 && primary.ammo > 0
	if w == .LAW {
		grounded := s.body.on_ground || s.body.on_ground_permanent || s.body.on_ground_for_law
		can_shoot_now = can_shoot_now && grounded && combat_law_stance(s)
	}
	will_solve := can_shoot_now && ready_to_pull

	best_target: i32 = -1
	best_target_score: f32 = -1e9
	best_aim := Vec2{}
	any_los_enemy := false
	nearest_los_dist: f32 = 1e7

	my_chest := next_pos + stance_chest_offset(s)
	for i in 0 ..< game.MAX_PLAYERS {
		tr := &b.threats.enemies[i]
		if !tr.alive do continue
		e := &g.world.soldiers[i]
		e_chest := e.body.pos + stance_chest_offset(e)
		dist := utils.length(e_chest - my_chest)
		if dist > 920.0 do continue

		has_los := lib.shot_clear(g, my_chest, e_chest)
		if has_los {
			any_los_enemy = true
			if dist < nearest_los_dist do nearest_los_dist = dist
		}
		if !will_solve || e.vitals.cease_fire >= 0 do continue
		if !has_los && dist > 620.0 do continue

		if w == .Knife || w == .Punch || w == .Chainsaw {
			if dist < 24.0 && has_los {
				sc := 200.0 - dist
				if sc > best_target_score {
					best_target_score = sc
					best_target = i32(i)
					best_aim = e_chest - next_vel
				}
			}
			continue
		}

		aim_pt, _, hit_prob, ok := solve_ballistic_shot(b, g, slot, s, i32(i), next_pos, next_vel, cmd.buttons)
		if !ok do continue

		sc := 100.0 + hit_prob * 45.0 - dist * 0.08 + tr.lethality * 18.0
		if holder, held := own_flag.holder.?; held && holder == game.Soldier_Id(i) {
			sc += 95.0
		}
		if order.focus_enemy == i32(i) {
			sc += 35.0
		}
		eff_hp := e.vitals.health - c.claimed_dmg[i]
		if eff_hp <= 0.0 {
			sc -= 75.0
		} else if eff_hp <= 55.0 {
			sc += 30.0
		}

		if sc > best_target_score {
			best_target_score = sc
			best_target = i32(i)
			best_aim = aim_pt
		}
	}

	// 6. Firing decision (with accidental backflip `.Jet` strip + friendly standing `.Melee` crouch guard)
	if best_target >= 0 {
		// Accidental Backflip Guard: strip .Jet if Jump_Side + moving opposite to body.direction
		if s.pose.legs.id == .Jump_Side && .Jet in cmd.buttons &&
		   ((s.body.direction == -1 && .Right in cmd.buttons) || (s.body.direction == 1 && .Left in cmd.buttons)) {
			cmd.buttons -= {.Jet}
		}

		// Friendly standing .Melee butt guard: crouch when firing within 14 px of a standing teammate
		if s.controls.stance == .Stand && w != .Punch && w != .Knife && w != .Chainsaw {
			for k in i32(0) ..< b.n_slots {
				ally_id := b.slots[k]
				if ally_id == slot do continue
				ally := &g.world.soldiers[ally_id]
				if !ally.active || ally.vitals.dead || ally.controls.stance != .Stand do continue
				if utils.length(next_pos - ally.body.pos) < 14.0 {
					cmd.buttons += {.Crouch}
					break
				}
			}
		}

		cmd.buttons += {.Fire}
		cmd.aim = best_aim

		est_shot := stats.damage * stats.speed
		if w == .Desert_Eagles do est_shot *= 1.8
		else if w == .Spas12 do est_shot *= 3.5
		else if w == .M79 || w == .LAW do est_shot = 125.0
		c.claimed_dmg[best_target] += est_shot
		return cmd
	}

	// 7. Smart USSOCOM swap finisher / swap back to primary
	if !rolling && body_anim != .Change && body_anim != .Melee {
		if (primary.ammo <= 0 || body_anim == .Reload) && secondary.weapon == .USSOCOM && secondary.ammo > 0 {
			if any_los_enemy && nearest_los_dist <= 380.0 {
				cmd.buttons += {.Change}
				return cmd
			}
		} else if (w == .USSOCOM || w == .Knife || w == .Punch) && game.weapon_is_primary(secondary.weapon) {
			if secondary.ammo > 0 || !any_los_enemy {
				cmd.buttons += {.Change}
				return cmd
			}
		}
	}

	// 8. Pro_Micro_Net-Prioritized Simulated Grenade Solver (85..430 px)
	// Never enter a 35-tick `.Throw` when our gun has ammo & clear LOS < 560 px, or while carrying/retrieving!
	gren_prior := plan.micro_priors[Micro_Action.Grenade]
	los_duel_blocked := (any_los_enemy && primary.ammo > 0 && nearest_los_dist < 560.0) ||
		(order.carrying_flag && nearest_los_dist < 450.0) ||
		(order.role == .Retriever && utils.length(order.target_pos - next_pos) < 260.0)
	stagger_period: u32 = 3 if gren_prior >= 0.10 else 6
	stagger_ok := (g.world.tick + u32(slot) * 2) % stagger_period == 0

	if !rolling && !los_duel_blocked && stagger_ok &&
	   s.arsenal.grenades > 0 && s.arsenal.grenade_can_throw && s.vitals.cease_fire < 0 && body_anim != .Change &&
	   lib.instructions_left() > order.fuel_floor + 4_000_000 {
		g_tgt: i32 = -1
		g_tgt_prio: f32 = -1e9
		for i in 0 ..< game.MAX_PLAYERS {
			tr := &b.threats.enemies[i]
			if !tr.alive || tr.cease_fire >= 15 do continue
			d := utils.length(tr.pos - next_pos)
			if d < GREN_MIN_RANGE || d > GREN_MAX_RANGE do continue
			p := 100.0 - abs(d - 240.0) * 0.25
			if !lib.shot_clear(g, my_chest, tr.pos + {0, -9}) do p += 45.0
			if holder, held := own_flag.holder.?; held && holder == game.Soldier_Id(i) do p += 60.0
			if p > g_tgt_prio {
				g_tgt_prio = p
				g_tgt = i32(i)
			}
		}

		if g_tgt >= 0 {
			tgt_dist := utils.length(b.threats.enemies[g_tgt].pos - next_pos)
			test_frame: i32 = 26 if tgt_dist < 220.0 else 34
			hand_est := next_pos + Vec2{f32(s.body.direction) * 4.0, -10.0}
			g_aim, g_dmg, _, ok := search_best_grenade(b, g, slot, next_pos, next_vel, hand_est, test_frame, g_tgt, order.fuel_floor)
			min_dmg: f32 = 55.0 if gren_prior >= 0.08 else 72.0
			if !any_los_enemy do min_dmg = 52.0
			if ok && g_dmg >= min_dmg {
				gplan.active = true
				gplan.target_slot = g_tgt
				gplan.target_frame = test_frame
				gplan.aim_world = g_aim
				gplan.est_damage = g_dmg
				gplan.start_tick = g.world.tick
				cmd.buttons += {.Throw}
				return cmd
			}
		}
	}

	// 9. Pro Reload Discipline: reload ONLY when NO enemy has LOS!
	if !any_los_enemy && !rolling && body_anim != .Change && body_anim != .Reload && body_anim != .Melee {
		max_ammo := stats.ammo
		if primary.ammo > 0 && primary.ammo < max_ammo {
			thresh: i32 = 0
			#partial switch w {
			case .Desert_Eagles: thresh = 2
			case .Ruger77:       thresh = 1
			case .Spas12:        thresh = 4
			case .Barrett:       thresh = 2
			case:                thresh = max(max_ammo / 3, 1)
			}
			if primary.ammo <= thresh || (plan.micro_priors[Micro_Action.Reload] >= 0.30 && primary.ammo * 2 <= max_ammo) {
				cmd.buttons += {.Reload}
				return cmd
			}
		}
	}

	// 10. Non-firing / non-throwing tick: return plan.aim_point verbatim for 100% planner sync!
	return cmd
}
