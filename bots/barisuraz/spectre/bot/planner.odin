package bot

import "core:math"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

STAGE1_LEN    :: 28
STAGE2_LEN    :: PLAN_HORIZON - STAGE1_LEN // 68 ticks when PLAN_HORIZON == 96
MAX_ROOTS     :: 16
BEAM_WIDTH    :: 5
STAGE2_BRANCH :: 5
SPLICE_CPS    :: 5
MAX_SPLICES   :: 18

// Empirical Gather pro micro-action base rates for lift calibration.
@(rodata)
MICRO_BASE_RATE := [MICRO_COUNT]f32{
	0.04, // Backflip
	0.05, // BHop
	0.16, // JumpJet
	0.45, // Run
	0.08, // Drop
	0.06, // CrouchFight
	0.08, // Dodge
	0.01, // FlagThrow
	0.04, // Grenade
	0.03, // Reload
}

@(rodata)
SPLICE_TICKS := [SPLICE_CPS]i32{0, 16, 32, 48, 64}

Prim_Kind :: enum u8 {
	Warm = 0,
	Backflip,
	Skim_Backflip,
	SideJumpJet,
	JumpJet,
	BHop,
	Superman,
	JetUp,
	Run,
	Drop,
	CrouchFight,
	Dodge,
	Brake,
}

Spectre_Sim :: struct {
	world:  ^game.World,
	out:    game.Tick_Output,
	hurt:   f32,
	died:   bool,
	lost:   bool,
	health: f32,
	last:   Maybe(game.Soldier_Id),
}

Spectre_Snap :: struct {
	soldier: game.Soldier,
	thing:   game.Thing,
	tick:    u32,
	rng:     game.Rng,
	hurt:    f32,
	died:    bool,
	lost:    bool,
}

Root_Spec :: struct {
	kind:     Prim_Kind,
	dir:      i8,
	lift:     f32,
	jet_hold: i32,
}

Beam_Node :: struct {
	valid:        bool,
	score:        f32,
	traj_score:   f32,
	prior_bonus:  f32,
	grabbed:      bool,
	grab_tick:    i32,
	touchdown:    bool,
	touch_tick:   i32,
	steps_len:    i32,
	snap:         Spectre_Snap,
	first_btn:    game.Buttons,
	first_aim:    Vec2,
	lock_aim:     bool,
	strict_aim:   bool,
	pred_pos:     Vec2,
	pred_vel:     Vec2,
	buttons:      [STAGE1_LEN]game.Buttons,
	aims:         [STAGE1_LEN]Vec2,
	path:         [STAGE1_LEN]Vec2,
}

Warm_Plan :: struct {
	valid:   bool,
	tick:    u32,
	role:    Macro_Role,
	len:     i32,
	buttons: [PLAN_HORIZON]game.Buttons,
	aim:     [PLAN_HORIZON]Vec2,
}

Planner_State :: struct {
	sim:      Spectre_Sim,
	root:     Spectre_Snap,
	nodes:    [MAX_ROOTS]Beam_Node,
	warm:     [game.MAX_PLAYERS]Warm_Plan,
	cp_snaps: [SPLICE_CPS]Spectre_Snap,
	cp_traj:  [SPLICE_CPS]f32,
	cp_grab:  [SPLICE_CPS]bool,
	cp_gtick: [SPLICE_CPS]i32,
}

planner_init :: proc(b: ^Bots) {
	if b.planner == nil {
		b.planner = new(Planner_State)
	}
	if b.planner.sim.world == nil {
		b.planner.sim.world = new(game.World)
	}
	for i in 0 ..< game.MAX_PLAYERS {
		b.planner.warm[i].valid = false
	}
}

planner_new_round :: proc(b: ^Bots, g: ^game.Game) {
	if b.planner == nil do planner_init(b)
	_ = g
	b.planner.sim.last = nil
	for i in 0 ..< game.MAX_PLAYERS {
		b.planner.warm[i].valid = false
	}
}

// -----------------------------------------------------------------------------
// Zero-Clone Direct Engine Physics (spectre_sim_step)
// -----------------------------------------------------------------------------

@(private = "file")
spectre_sim_load :: proc(sim: ^Spectre_Sim, from: ^game.World, id: game.Soldier_Id) {
	w := sim.world
	if last, ok := sim.last.?; ok && last != id {
		w.soldiers[last].active = false
	}
	sim.last = id
	w.polymap = from.polymap
	w.gravity = from.gravity
	w.tick = from.tick
	w.rules = from.rules
	w.rng = from.rng
	w.soldiers[id] = from.soldiers[id]
	if held, ok := from.soldiers[id].carrying.held.?; ok {
		w.things[held] = from.things[held]
	}
	sim.hurt = 0
	sim.died = false
	sim.lost = false
	sim.health = from.soldiers[id].vitals.health
}

@(private = "file")
spectre_sim_save :: proc(sim: ^Spectre_Sim, id: game.Soldier_Id, snap: ^Spectre_Snap) {
	w := sim.world
	snap.soldier = w.soldiers[id]
	if held, ok := w.soldiers[id].carrying.held.?; ok {
		snap.thing = w.things[held]
	}
	snap.tick = w.tick
	snap.rng = w.rng
	snap.hurt = sim.hurt
	snap.died = sim.died
	snap.lost = sim.lost
}

@(private = "file")
spectre_sim_restore :: proc(sim: ^Spectre_Sim, id: game.Soldier_Id, snap: ^Spectre_Snap) {
	w := sim.world
	if last, ok := sim.last.?; ok && last != id {
		w.soldiers[last].active = false
	}
	sim.last = id
	w.soldiers[id] = snap.soldier
	if held, ok := snap.soldier.carrying.held.?; ok {
		w.things[held] = snap.thing
	}
	w.tick = snap.tick
	w.rng = snap.rng
	sim.hurt = snap.hurt
	sim.died = snap.died
	sim.lost = snap.lost
}

@(private = "file")
spectre_sim_step :: proc(sim: ^Spectre_Sim, resources: ^game.Resources, id: game.Soldier_Id, cmd: game.Command) {
	w := sim.world
	s := &w.soldiers[id]
	if !s.active || s.vitals.dead do return

	sim.out.events.len = 0
	body := &s.body

	game.parachute_catch(w, s)
	game.soldier_integrate(s, w.gravity)
	body.velocity += body.next_push
	body.next_push = {}

	s.controls.sequence = cmd.sequence
	s.controls.buttons = {} if w.rules.frozen else cmd.buttons
	if s.controls.buttons != {} do body.spawn_still = false
	s.controls.aim = {
		f32(utils.round_half_even(cmd.aim.x + body.velocity.x)),
		f32(utils.round_half_even(cmd.aim.y + body.velocity.y)),
	}

	t0 := w.tick
	if t0 % 10 == 0 do w.tick = t0 + 1
	game.soldier_control(w, resources, id, nil, &sim.out, false)
	w.tick = t0

	body.direction = 1 if s.controls.aim.x >= body.pos.x else -1
	res.animation_advance(resources.animations, &s.pose.body)
	res.animation_advance(resources.animations, &s.pose.legs)

	if game.soldier_out_of_bounds(w.polymap, body.pos) {
		sim.lost = true
		if s.vitals.cease_fire > -1 do s.vitals.cease_fire -= 1
		w.tick = t0 + 1
		return
	}

	game.soldier_collide(w, resources, id, nil, &sim.out)
	game.weapon_timers(resources, s)
	game.parachute_carry(w, s)

	if body.jet_fuel < w.polymap.jet_fuel && .Jet not_in s.controls.buttons {
		if body.on_ground || t0 % 2 == 0 do body.jet_fuel += 1
	}

	if held, ok := s.carrying.held.?; ok && w.things[held].kind == .Parachute {
		game.things_take_requests(w, resources, nil, &sim.out)
		game.thing_update(w, resources, held, nil, &sim.out)
	} else {
		w.things_asked.len = 0
	}

	if s.vitals.cease_fire > -1 do s.vitals.cease_fire -= 1
	if game.soldier_out_of_bounds(w.polymap, body.pos) do sim.lost = true
	w.tick = t0 + 1

	for e in sim.out.events.data[:sim.out.events.len] {
		if hit, is_hit := e.(game.Hit); is_hit && hit.target == id {
			sim.hurt += hit.amount
			if sim.health - sim.hurt <= 0 do sim.died = true
		}
	}
}

// -----------------------------------------------------------------------------
// Frame-Exact Macro-Primitive Policy Generator
// -----------------------------------------------------------------------------

@(private = "file")
dir_button :: proc(dir: i8) -> game.Buttons {
	return {.Right} if dir >= 0 else {.Left}
}

@(private = "file")
prim_step_cmd :: proc(
	s: ^game.Soldier,
	kind: Prim_Kind,
	dir: i8,
	jet_hold: i32,
	t: i32,
	grad: Vec2,
	hint: ^Duel_Pose_Hint,
) -> (
	cmd: game.Command,
	lock_aim: bool,
	strict_aim: bool,
) {
	pos := s.body.pos
	legs := s.pose.legs
	stance := s.controls.stance
	on_ground := s.body.on_ground
	fuel := s.body.jet_fuel
	dbtn := dir_button(dir)
	fdir := f32(dir)

	default_aim := hint.aim_world if hint.engaged else Vec2{pos.x + fdir * 220.0, pos.y - 10.0}
	cmd.aim = default_aim

	// Universal un-prone & Get_Up recovery (prevents belly-crawl traps across all primitives!).
	if kind != .Superman {
		if stance == .Prone || legs.id == .Prone || legs.id == .Prone_Move {
			if (legs.id == .Prone && legs.frame > 23) || legs.id == .Prone_Move {
				cmd.buttons = {.Prone}
			} else if !on_ground && fuel > 0 {
				cmd.buttons = dbtn + {.Jet}
			} else {
				cmd.buttons = dbtn
			}
			return
		}
		if legs.id == .Get_Up && legs.frame > 20 && on_ground {
			cmd.buttons = dbtn + {.Jump}
			return
		}
	}

	switch kind {
	case .Warm:
		cmd.buttons = dbtn
		return

	case .Backflip:
		// Full 7-frame Jump_Side boost (frames 1..9) -> pre-flip aim at frame 9 -> 1-tick Roll_Back at frame >= 10!
		opp_aim := Vec2{pos.x - fdir * 220.0, pos.y - 10.0}
		if legs.id == .Roll_Back {
			cmd.aim = opp_aim
			lock_aim = true
			strict_aim = (t == 0)
			if legs.frame > 1 && legs.frame < 8 {
				cmd.buttons = dbtn + {.Jump}
			} else if fuel > 10 && grad.y < -0.25 && t < jet_hold {
				cmd.buttons = dbtn + {.Jet}
			} else {
				cmd.buttons = dbtn
			}
		} else if legs.id == .Jump_Side {
			if legs.frame < 9 {
				// Keep holding Jump_Side for full boost; forward shooting stays unlocked!
				cmd.buttons = dbtn + {.Jump}
			} else if legs.frame == 9 {
				if t == 0 && hint.semi_ready_soon {
					cmd.buttons = dbtn + {.Jump}
				} else {
					cmd.aim = opp_aim
					lock_aim = true
					strict_aim = (t == 0)
					cmd.buttons = dbtn + {.Jump}
				}
			} else {
				// Frame >= 10: 1-tick zero-fuel Roll_Back trigger!
				if t == 0 && hint.semi_ready_soon {
					cmd.buttons = dbtn
				} else {
					cmd.aim = opp_aim
					lock_aim = true
					strict_aim = (t == 0)
					if s.body.direction == -dir {
						cmd.buttons = dbtn + {.Jet}
					} else {
						cmd.buttons = {.Left, .Right, .Jet}
					}
				}
			}
		} else if on_ground {
			// Launch Jump_Side cleanly without flipping aim yet!
			cmd.buttons = dbtn + {.Jump}
		} else {
			if fuel > 12 && grad.y < -0.30 && s.body.velocity.y > 0.4 {
				cmd.buttons = dbtn + {.Jet}
			} else {
				cmd.buttons = dbtn
			}
		}

	case .Skim_Backflip:
		// Low-arc maximum horizontal speed backflip (no Jump damping during Roll_Back frames 2..7).
		opp_aim := Vec2{pos.x - fdir * 220.0, pos.y - 10.0}
		if legs.id == .Roll_Back {
			cmd.aim = opp_aim
			lock_aim = true
			strict_aim = (t == 0)
			if legs.frame >= 9 && fuel > 8 && grad.y < -0.20 && t < jet_hold {
				cmd.buttons = dbtn + {.Jet}
			} else {
				cmd.buttons = dbtn
			}
		} else if legs.id == .Jump_Side {
			if legs.frame < 9 {
				cmd.buttons = dbtn + {.Jump}
			} else if legs.frame == 9 {
				if t == 0 && hint.semi_ready_soon {
					cmd.buttons = dbtn + {.Jump}
				} else {
					cmd.aim = opp_aim
					lock_aim = true
					strict_aim = (t == 0)
					cmd.buttons = dbtn + {.Jump}
				}
			} else {
				if t == 0 && hint.semi_ready_soon {
					cmd.buttons = dbtn
				} else {
					cmd.aim = opp_aim
					lock_aim = true
					strict_aim = (t == 0)
					if s.body.direction == -dir {
						cmd.buttons = dbtn + {.Jet}
					} else {
						cmd.buttons = {.Left, .Right, .Jet}
					}
				}
			}
		} else if on_ground {
			cmd.buttons = dbtn + {.Jump}
		} else {
			cmd.buttons = dbtn
		}

	case .SideJumpJet:
		// Diagonal climb / gap-clear: full Jump_Side frames 1..10, then Jet!
		if legs.id == .Jump_Side && legs.frame < 11 {
			cmd.buttons = dbtn + {.Jump}
		} else if on_ground {
			cmd.buttons = dbtn + {.Jump}
		} else if fuel > 0 && t < jet_hold {
			cmd.buttons = dbtn + {.Jet}
		} else {
			cmd.buttons = dbtn
		}

	case .JumpJet:
		// Vertical climb: hold pure Jump through frames 1..14 (397 px climb!), then Jet!
		if grad.y < -0.42 {
			if legs.id == .Jump && legs.frame < 15 {
				cmd.buttons = dbtn + {.Jump} if legs.frame >= 10 else game.Buttons{.Jump}
			} else if on_ground {
				cmd.buttons = {.Jump}
			} else if fuel > 0 && t < jet_hold {
				cmd.buttons = dbtn + {.Jet}
			} else {
				cmd.buttons = dbtn
			}
		} else {
			if legs.id == .Jump_Side && legs.frame < 10 {
				cmd.buttons = dbtn + {.Jump}
			} else if on_ground {
				cmd.buttons = dbtn + {.Jump}
			} else if fuel > 0 && t < jet_hold {
				cmd.buttons = dbtn + {.Jet}
			} else {
				cmd.buttons = dbtn
			}
		}

	case .BHop:
		// Full Jump_Side impulse (frames 1..10), then coast airborne with forward aim!
		if on_ground || (legs.id == .Jump_Side && legs.frame < 11) {
			cmd.buttons = dbtn + {.Jump}
		} else {
			cmd.buttons = dbtn
		}

	case .Superman:
		// Gated long-flight prone-jet: only enter Prone airborne after Jump_Side frame >= 11 with fuel > 40,
		// and unprone in mid-air at frame > 23 so we NEVER land prone!
		fwd_aim := Vec2{pos.x + fdir * 220.0, pos.y - 10.0}
		cmd.aim = fwd_aim
		if on_ground {
			if stance == .Prone || legs.id == .Prone || legs.id == .Prone_Move {
				cmd.buttons = {.Prone} if (legs.id == .Prone && legs.frame > 23) || legs.id == .Prone_Move else dbtn
			} else if legs.id == .Get_Up && legs.frame > 20 {
				cmd.buttons = dbtn + {.Jump}
			} else {
				cmd.buttons = dbtn + {.Jump}
			}
		} else if legs.id == .Jump_Side && legs.frame < 11 {
			cmd.buttons = dbtn + {.Jump}
		} else if stance == .Prone || legs.id == .Prone {
			if legs.frame > 23 {
				cmd.buttons = {.Prone} // unprone in mid-air before landing!
			} else if fuel > 12 && t < jet_hold && s.body.velocity.y < 3.4 {
				cmd.buttons = {.Jet}
				lock_aim = !hint.engaged
			} else {
				cmd.buttons = dbtn
			}
		} else if legs.id == .Jump_Side && legs.frame >= 11 && fuel > 40 && grad.y > -0.15 {
			cmd.buttons = dbtn + {.Prone}
			lock_aim = !hint.engaged
		} else if fuel > 10 && grad.y < -0.20 && t < jet_hold {
			cmd.buttons = dbtn + {.Jet}
		} else {
			cmd.buttons = dbtn
		}

	case .JetUp:
		if fuel > 0 && t < jet_hold {
			cmd.buttons = dbtn + {.Jet}
		} else {
			cmd.buttons = dbtn
		}

	case .Run:
		cmd.buttons = dbtn

	case .Drop:
		if !on_ground {
			cmd.buttons = dbtn if abs(grad.x) > 0.25 else game.Buttons{}
		} else {
			cmd.buttons = dbtn
		}

	case .CrouchFight:
		if hint.must_crouch_law {
			cmd.buttons = {.Crouch}
		} else if on_ground {
			cmd.buttons = dbtn + {.Crouch} if abs(grad.x) > 0.35 else game.Buttons{.Crouch}
		} else {
			cmd.buttons = dbtn + {.Crouch}
		}

	case .Dodge:
		if on_ground || (legs.id == .Jump_Side && legs.frame < 8) {
			cmd.buttons = dbtn + {.Jump}
		} else if t < jet_hold && fuel > 8 {
			cmd.buttons = dbtn + {.Jet}
		} else {
			cmd.buttons = dbtn
		}

	case .Brake:
		if hint.must_crouch_law || hint.prefer_crouch {
			cmd.buttons = {.Crouch}
		} else {
			cmd.buttons = {}
		}
	}
	return
}

// -----------------------------------------------------------------------------
// Trajectory Evaluator (Touchdown/Return/Grab + Geodesic ETA + Blasts + Bullets)
// -----------------------------------------------------------------------------

@(private = "file")
eval_tick_hazards :: proc(
	b: ^Bots,
	pos: Vec2,
	t_global: i32,
	caution: f32,
) -> f32 {
	pen: f32 = 0
	chest := Vec2{pos.x, pos.y - 9.0}

	for i in i32(0) ..< b.threats.blast_count {
		bl := &b.threats.blasts[i]
		dt := bl.ticks_left - t_global
		if dt < -2 || dt > 4 do continue
		d := chest - bl.det_pos
		dist_sq := d.x * d.x + d.y * d.y
		safe_r := bl.radius + 20.0
		if dist_sq < safe_r * safe_r {
			dist := math.sqrt(dist_sq)
			frac := clamp(1.0 - dist / safe_r, 0.0, 1.0)
			pen -= (45.0 + bl.max_dmg * 0.9) * frac * frac * (0.8 + 0.5 * caution)
		}
	}

	for i in i32(0) ..< b.threats.bullet_count {
		bul := &b.threats.bullets[i]
		if t_global > bul.ticks + 3 do continue
		ft := f32(t_global)
		bpos := Vec2{bul.pos.x + bul.vel.x * ft, bul.pos.y + bul.vel.y * ft}
		d := chest - bpos
		d2 := d.x * d.x + d.y * d.y
		if d2 < 24.0 * 24.0 {
			dist := math.sqrt(d2)
			frac := 1.0 - dist / 24.0
			pen -= 28.0 * frac * (0.7 + 0.6 * caution)
		}
	}

	return pen
}

// Check instant capture touchdown or loose-flag return at tick `t_global`.
@(private = "file")
check_early_touchdown :: proc(order: ^Macro_Order, s: ^game.Soldier, t_global: i32) -> (hit: bool, bonus: f32) {
	if s.vitals.cease_fire > 0 do return false, 0
	pos := s.body.pos
	if order.role == .Carrier_Score {
		d := (pos + {0, -10}) - order.target_pos
		if d.x * d.x + d.y * d.y < 23.0 * 23.0 {
			return true, 220.0 + f32(PLAN_HORIZON - t_global) * 2.5
		}
	} else if order.role == .Retriever {
		d := pos - order.target_pos
		if d.x * d.x + d.y * d.y < 15.5 * 15.5 {
			return true, 220.0 + f32(PLAN_HORIZON - t_global) * 2.5
		}
	}
	return false, 0
}

@(private = "file")
eval_terminal :: proc(
	b: ^Bots,
	g: ^game.Game,
	sim: ^Spectre_Sim,
	slot: game.Soldier_Id,
	order: ^Macro_Order,
	hint: ^Duel_Pose_Hint,
	eta0: f32,
	grabbed: bool,
	grab_tick: i32,
	home_eta0: f32,
	touchdown: bool,
) -> f32 {
	if sim.died || sim.lost {
		return -100000.0
	}

	s := &sim.world.soldiers[slot]
	pos := s.body.pos
	vel := s.body.velocity
	score: f32 = -sim.hurt * 45.0

	if !touchdown {
		if grabbed && order.goal_is_enemy_flag {
			eta_h, grad_h := potential_sample(b.pot, POT_HOME_CARRIER, pos)
			score += 55.0 + f32(PLAN_HORIZON - grab_tick) * 1.2
			if home_eta0 < POT_INF * 0.5 && eta_h < POT_INF * 0.5 {
				score += (home_eta0 - eta_h) * 2.5 * max(order.urgency, 0.85)
			}
			v_align := vel.x * grad_h.x + vel.y * grad_h.y
			score += clamp(v_align, -5.0, 7.0) * 1.2
		} else {
			eta_end, grad_end := potential_sample(b.pot, order.pot_id, pos)
			if eta0 < POT_INF * 0.5 && eta_end < POT_INF * 0.5 {
				progress := eta0 - eta_end
				score += progress * 2.8 * max(order.urgency, 0.70)
			} else {
				d0 := utils.length(order.target_pos - g.world.soldiers[slot].body.pos)
				d1 := utils.length(order.target_pos - pos)
				score += (d0 - d1) * 0.40 * max(order.urgency, 0.70)
			}

			v_align := vel.x * grad_end.x + vel.y * grad_end.y
			score += clamp(v_align, -5.0, 7.0) * 1.3 * max(order.urgency, 0.55)

			dist_t := utils.length(order.target_pos - pos)
			if dist_t <= order.arrive_radius {
				score += 24.0
				if order.anchor_hold {
					score += (1.0 - dist_t / max(order.arrive_radius, 1.0)) * 20.0
					score -= utils.length(vel) * 2.5
				}
			} else if order.anchor_hold {
				score -= dist_t * 0.08
			}
		}
	}

	// Ground prone penalty: never settle into a 17.6 px/s belly-crawl!
	if s.body.on_ground && (s.controls.stance == .Prone || s.pose.legs.id == .Prone || s.pose.legs.id == .Prone_Move) {
		score -= 16.0
	}

	// Jet fuel preservation (commit fuel aggressively when carrying or close to grabbing enemy flag).
	max_jet := f32(max(g.polymap.jet_fuel, 1))
	fuel_frac := clamp(f32(s.body.jet_fuel) / max_jet, 0.0, 1.0)
	fuel_w := f32(0.8) if (order.carrying_flag || (order.goal_is_enemy_flag && eta0 < 90.0)) else f32(2.0)
	score += fuel_frac * fuel_w

	// Combat crouch hints (strictly .Crouch, never rewarding .Prone!).
	if hint.must_crouch_law {
		if s.controls.stance == .Crouch {
			score += 18.0
		}
	} else if hint.prefer_crouch && hint.engaged {
		if s.controls.stance == .Crouch {
			score += 6.0
		}
	}

	if hint.seek_cover && hint.nearest_enemy >= 0 {
		ene := &g.world.soldiers[hint.nearest_enemy]
		if ene.active && !ene.vitals.dead {
			if !lib.shot_clear(g, pos + {0, -9}, ene.body.pos + {0, -9}) {
				score += 16.0 * (0.6 + 0.6 * order.caution)
			}
		}
	}

	return score
}

// -----------------------------------------------------------------------------
// 3-Stage PUCT + Beam + Splice Search (H = 96)
// -----------------------------------------------------------------------------

planner_search :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	order: ^Macro_Order,
	hint: ^Duel_Pose_Hint,
) -> (
	res_plan: Plan_Result,
) {
	if b.planner == nil do planner_init(b)
	pl := b.planner
	s0 := &g.world.soldiers[slot]
	if !s0.active || s0.vitals.dead do return

	eta0, grad0 := potential_sample(b.pot, order.pot_id, s0.body.pos)
	micro := pro_eval_micro(b, g, slot, order, hint, grad0)
	res_plan.micro_priors = micro.priors

	// Calibrate Pro_Micro_Net priors via base-rate lift so BC base-rate skew never drowns physics.
	lift: [MICRO_COUNT]f32
	for i in 0 ..< MICRO_COUNT {
		lift[i] = clamp(micro.priors[i] / MICRO_BASE_RATE[i], 0.35, 2.8)
	}

	home_eta0 := f32(0)
	if order.goal_is_enemy_flag {
		home_eta0, _ = potential_sample(b.pot, POT_HOME_CARRIER, order.target_pos)
	}

	pref_dir: i8 = 1
	to_t := order.target_pos - s0.body.pos
	if utils.length(to_t) < 95.0 && abs(to_t.x) > 4.0 {
		pref_dir = 1 if to_t.x >= 0 else -1
	} else if abs(grad0.x) > 0.08 {
		pref_dir = 1 if grad0.x >= 0 else -1
	} else {
		pref_dir = s0.body.direction if s0.body.direction != 0 else 1
	}
	opp_dir := -pref_dir

	spectre_sim_load(&pl.sim, &g.world, slot)
	spectre_sim_save(&pl.sim, slot, &pl.root)

	steps_used := i32(0)
	step_cap := max(order.step_cap, i32(STAGE1_LEN * 6))
	fuel_floor := order.fuel_floor
	puct_weight := f32(0.90)

	// Suppress unarmed Roll_Back / Superman for non-carriers only in lethal <360 px LOS duels (never on flag dives).
	diving_flag := (order.goal_is_enemy_flag && utils.length(order.target_pos - s0.body.pos) < 240.0) || order.role == .Retriever
	duel_suppress_roll := hint.engaged && hint.has_los && !order.carrying_flag && !diving_flag &&
		hint.nearest_dist < 360.0 && s0.arsenal.primary.ammo > 0 && s0.pose.legs.id != .Roll_Back

	best_score := f32(-1e18)
	best_aims_full: [PLAN_HORIZON]Vec2
	has_winner := false

	// 1. Evaluate full shifted Warm_Plan first (+1.2 continuity bonus when same role) to prevent animation thrashing.
	warm := &pl.warm[slot]
	warm_off := i32(g.world.tick - warm.tick) if warm.valid && g.world.tick >= warm.tick else -1
	if warm.valid && warm.role == order.role && warm_off >= 1 && warm_off <= 3 && warm_off < warm.len - 8 &&
	   steps_used + PLAN_HORIZON <= step_cap && lib.instructions_left() > fuel_floor {
		spectre_sim_restore(&pl.sim, slot, &pl.root)
		w_btns: [PLAN_HORIZON]game.Buttons
		w_aims: [PLAN_HORIZON]Vec2
		w_path: [PLAN_HORIZON]Vec2
		w_first_lock := false
		w_first_strict := false
		w_pred_pos := s0.body.pos
		w_pred_vel := s0.body.velocity

		w_traj: f32 = 1.2
		w_grab := false
		w_gtick := i32(PLAN_HORIZON)
		w_touch := false
		w_len := i32(0)
		cur_grad := grad0
		cur_dir := pref_dir

		for t in i32(0) ..< PLAN_HORIZON {
			s := &pl.sim.world.soldiers[slot]
			widx := warm_off + t
			cmd: game.Command
			lock_a, strict_a := false, false
			if widx < warm.len {
				cmd.buttons = warm.buttons[widx]
				cmd.aim = warm.aim[widx]
				if s.pose.legs.id == .Roll_Back || (s.pose.legs.id == .Jump_Side && .Jet in cmd.buttons) {
					lock_a = true
					strict_a = (t == 0)
				}
			} else {
				if (t & 15) == 0 {
					pid := POT_HOME_CARRIER if (w_grab && order.goal_is_enemy_flag) else order.pot_id
					_, cur_grad = potential_sample(b.pot, pid, s.body.pos)
					if abs(cur_grad.x) > 0.10 do cur_dir = 1 if cur_grad.x >= 0 else -1
				}
				cmd, lock_a, strict_a = prim_step_cmd(s, .BHop, cur_dir, 14, t, cur_grad, hint)
			}

			spectre_sim_step(&pl.sim, &g.resources, slot, cmd)
			steps_used += 1
			s_after := &pl.sim.world.soldiers[slot]

			w_btns[t] = cmd.buttons
			w_aims[t] = cmd.aim
			w_path[t] = s_after.body.pos
			w_len = t + 1
			if t == 0 {
				w_first_lock = lock_a
				w_first_strict = strict_a
				w_pred_pos = s_after.body.pos
				w_pred_vel = s_after.body.velocity
			}
			if pl.sim.died || pl.sim.lost do break

			if hit, bonus := check_early_touchdown(order, s_after, t); hit {
				w_touch = true
				w_traj += bonus
				break
			}
			if !w_grab && order.goal_is_enemy_flag {
				df := s_after.body.pos - order.target_pos
				if s_after.vitals.cease_fire <= 0 && df.x * df.x + df.y * df.y <= 16.5 * 16.5 {
					w_grab = true
					w_gtick = t
					_, home_g := potential_sample(b.pot, POT_HOME_CARRIER, s_after.body.pos)
					exit_mom := s_after.body.velocity.x * home_g.x + s_after.body.velocity.y * home_g.y
					w_traj += clamp(exit_mom, -4.0, 7.0) * 16.0
				}
			}
			if t < 8 || (t & 3) == 0 {
				w_traj += eval_tick_hazards(b, s_after.body.pos, t + 1, order.caution)
			}
		}

		if !pl.sim.died && !pl.sim.lost {
			w_score := eval_terminal(b, g, &pl.sim, slot, order, hint, eta0, w_grab, w_gtick, home_eta0, w_touch) + w_traj
			best_score = w_score
			has_winner = true
			res_plan.move_buttons = w_btns[0]
			res_plan.lock_aim = w_first_lock
			res_plan.strict_aim = w_first_strict
			res_plan.aim_point = w_aims[0]
			res_plan.pred_pos = w_pred_pos
			res_plan.pred_vel = w_pred_vel
			res_plan.plan_len = w_len
			for t in i32(0) ..< w_len {
				res_plan.plan_buttons[t] = w_btns[t]
				res_plan.plan_path[t] = w_path[t]
				best_aims_full[t] = w_aims[t]
			}
		}
	}

	// 2. Construct Stage-1 root candidates (16 roots).
	roots: [MAX_ROOTS]Root_Spec
	n_roots := i32(0)

	add_root :: proc(roots: ^[MAX_ROOTS]Root_Spec, n: ^i32, kind: Prim_Kind, dir: i8, lv: f32, jet_hold: i32) {
		if n^ >= MAX_ROOTS do return
		roots[n^] = {kind = kind, dir = dir, lift = lv, jet_hold = jet_hold}
		n^ += 1
	}

	if duel_suppress_roll {
		// Forward-aim combat primitives only: 100% gun uptime in <520 px LOS duels!
		add_root(&roots, &n_roots, .BHop, pref_dir, lift[Micro_Action.BHop], 12)
		add_root(&roots, &n_roots, .SideJumpJet, pref_dir, lift[Micro_Action.JumpJet], 24)
		add_root(&roots, &n_roots, .JumpJet, pref_dir, lift[Micro_Action.JumpJet], 24)
		add_root(&roots, &n_roots, .JetUp, pref_dir, lift[Micro_Action.JumpJet] * 0.90, 22)
		add_root(&roots, &n_roots, .CrouchFight, pref_dir, lift[Micro_Action.CrouchFight], 0)
		add_root(&roots, &n_roots, .Dodge, opp_dir, lift[Micro_Action.Dodge], 16)
		add_root(&roots, &n_roots, .Run, pref_dir, lift[Micro_Action.Run], 0)
		add_root(&roots, &n_roots, .Drop, pref_dir, lift[Micro_Action.Drop], 0)
		add_root(&roots, &n_roots, .BHop, opp_dir, lift[Micro_Action.BHop] * 0.70, 12)
		add_root(&roots, &n_roots, .SideJumpJet, opp_dir, lift[Micro_Action.JumpJet] * 0.65, 22)
		add_root(&roots, &n_roots, .JumpJet, opp_dir, lift[Micro_Action.JumpJet] * 0.55, 22)
		add_root(&roots, &n_roots, .JetUp, opp_dir, lift[Micro_Action.JumpJet] * 0.65, 20)
		add_root(&roots, &n_roots, .CrouchFight, opp_dir, lift[Micro_Action.CrouchFight] * 0.70, 0)
		add_root(&roots, &n_roots, .Run, opp_dir, lift[Micro_Action.Run] * 0.50, 0)
		add_root(&roots, &n_roots, .Dodge, pref_dir, lift[Micro_Action.Dodge] * 0.75, 16)
		add_root(&roots, &n_roots, .Brake, pref_dir, lift[Micro_Action.CrouchFight] * 0.75, 0)
	} else {
		add_root(&roots, &n_roots, .Backflip, pref_dir, lift[Micro_Action.Backflip], 18)
		add_root(&roots, &n_roots, .Skim_Backflip, pref_dir, lift[Micro_Action.Backflip] * 0.95, 18)
		add_root(&roots, &n_roots, .SideJumpJet, pref_dir, lift[Micro_Action.JumpJet], 26)
		add_root(&roots, &n_roots, .JumpJet, pref_dir, lift[Micro_Action.JumpJet], 26)
		add_root(&roots, &n_roots, .BHop, pref_dir, lift[Micro_Action.BHop], 12)
		add_root(&roots, &n_roots, .Superman, pref_dir, lift[Micro_Action.JumpJet] * 0.30, 22)
		add_root(&roots, &n_roots, .JetUp, pref_dir, lift[Micro_Action.JumpJet] * 0.85, 24)
		add_root(&roots, &n_roots, .Run, pref_dir, lift[Micro_Action.Run], 0)
		add_root(&roots, &n_roots, .Drop, pref_dir, lift[Micro_Action.Drop], 0)
		add_root(&roots, &n_roots, .CrouchFight, pref_dir, lift[Micro_Action.CrouchFight], 0)
		add_root(&roots, &n_roots, .Dodge, opp_dir, lift[Micro_Action.Dodge], 16)
		add_root(&roots, &n_roots, .JumpJet, opp_dir, lift[Micro_Action.JumpJet] * 0.45, 24)
		add_root(&roots, &n_roots, .SideJumpJet, opp_dir, lift[Micro_Action.JumpJet] * 0.45, 22)
		add_root(&roots, &n_roots, .Backflip, opp_dir, lift[Micro_Action.Backflip] * 0.45, 16)
		add_root(&roots, &n_roots, .Run, opp_dir, lift[Micro_Action.Run] * 0.35, 0)
		add_root(&roots, &n_roots, .Brake, pref_dir, lift[Micro_Action.CrouchFight] * 0.70, 0)
	}

	// 3. Stage 1 Expansion (t = 0 .. STAGE1_LEN = 28).
	best_s1_idx := i32(-1)
	best_s1_score := f32(-1e18)

	for r in i32(0) ..< n_roots {
		pl.nodes[r].valid = false
		if steps_used + STAGE1_LEN > step_cap do break
		if r > 2 && lib.instructions_left() <= fuel_floor do break

		spec := roots[r]
		node := &pl.nodes[r]
		spectre_sim_restore(&pl.sim, slot, &pl.root)

		traj_score: f32 = 0
		grabbed := false
		grab_tick := i32(PLAN_HORIZON)
		touchdown := false
		touch_tick := i32(PLAN_HORIZON)
		cur_grad := grad0
		slen := i32(0)

		for t in i32(0) ..< STAGE1_LEN {
			s := &pl.sim.world.soldiers[slot]
			if t == 14 {
				pid := POT_HOME_CARRIER if (grabbed && order.goal_is_enemy_flag) else order.pot_id
				_, cur_grad = potential_sample(b.pot, pid, s.body.pos)
			}

			cmd, lock_a, strict_a := prim_step_cmd(s, spec.kind, spec.dir, spec.jet_hold, t, cur_grad, hint)
			spectre_sim_step(&pl.sim, &g.resources, slot, cmd)
			steps_used += 1

			s_after := &pl.sim.world.soldiers[slot]
			node.buttons[t] = cmd.buttons
			node.aims[t] = cmd.aim
			node.path[t] = s_after.body.pos
			slen = t + 1

			if t == 0 {
				node.first_btn = cmd.buttons
				node.first_aim = cmd.aim
				node.lock_aim = lock_a
				node.strict_aim = strict_a
				node.pred_pos = s_after.body.pos
				node.pred_vel = s_after.body.velocity
			}

			if pl.sim.died || pl.sim.lost do break

			if hit, bonus := check_early_touchdown(order, s_after, t); hit {
				touchdown = true
				touch_tick = t
				traj_score += bonus
				break
			}

			if !grabbed && order.goal_is_enemy_flag {
				df := s_after.body.pos - order.target_pos
				if s_after.vitals.cease_fire <= 0 && df.x * df.x + df.y * df.y <= 16.5 * 16.5 {
					grabbed = true
					grab_tick = t
					_, home_g := potential_sample(b.pot, POT_HOME_CARRIER, s_after.body.pos)
					exit_mom := s_after.body.velocity.x * home_g.x + s_after.body.velocity.y * home_g.y
					traj_score += clamp(exit_mom, -4.0, 7.0) * 16.0
				}
			}

			if t < 8 || (t & 1) == 0 {
				traj_score += eval_tick_hazards(b, s_after.body.pos, t + 1, order.caution)
			}
		}

		term := eval_terminal(b, g, &pl.sim, slot, order, hint, eta0, grabbed, grab_tick, home_eta0, touchdown)
		prior_bonus := puct_weight * spec.lift
		total := term + traj_score + prior_bonus

		node.valid = true
		node.score = total
		node.traj_score = traj_score
		node.prior_bonus = prior_bonus
		node.grabbed = grabbed
		node.grab_tick = grab_tick
		node.touchdown = touchdown
		node.touch_tick = touch_tick
		node.steps_len = slen
		spectre_sim_save(&pl.sim, slot, &node.snap)

		if total > best_s1_score {
			best_s1_score = total
			best_s1_idx = r
		}

		// Immediate Stage-1 touchdown beats everything unless an earlier touchdown exists.
		if touchdown && (!has_winner || total > best_score) {
			has_winner = true
			best_score = total
			res_plan.move_buttons = node.first_btn
			res_plan.lock_aim = node.lock_aim
			res_plan.strict_aim = node.strict_aim
			res_plan.aim_point = node.first_aim
			res_plan.pred_pos = node.pred_pos
			res_plan.pred_vel = node.pred_vel
			res_plan.plan_len = slen
			for t in i32(0) ..< slen {
				res_plan.plan_buttons[t] = node.buttons[t]
				res_plan.plan_path[t] = node.path[t]
				best_aims_full[t] = node.aims[t]
			}
		}
	}

	if best_s1_idx < 0 && !has_winner {
		res_plan.move_buttons = dir_button(pref_dir)
		res_plan.aim_point = hint.aim_world if hint.engaged else Vec2{s0.body.pos.x + f32(pref_dir) * 200.0, s0.body.pos.y - 10.0}
		res_plan.pred_pos = s0.body.pos + s0.body.velocity
		res_plan.pred_vel = s0.body.velocity
		res_plan.steps_used = steps_used
		return
	}

	if !has_winner && best_s1_idx >= 0 {
		bn := &pl.nodes[best_s1_idx]
		has_winner = true
		best_score = bn.score
		res_plan.move_buttons = bn.first_btn
		res_plan.lock_aim = bn.lock_aim
		res_plan.strict_aim = bn.strict_aim
		res_plan.aim_point = bn.first_aim
		res_plan.pred_pos = bn.pred_pos
		res_plan.pred_vel = bn.pred_vel
		res_plan.plan_len = bn.steps_len
		for t in i32(0) ..< bn.steps_len {
			res_plan.plan_buttons[t] = bn.buttons[t]
			res_plan.plan_path[t] = bn.path[t]
			best_aims_full[t] = bn.aims[t]
		}
	}

	// 4. Select top BEAM_WIDTH surviving non-touchdown Stage-1 nodes for Stage 2 (t = 28 .. 96).
	beam_ids: [BEAM_WIDTH]i32
	n_beam := i32(0)
	used: [MAX_ROOTS]bool

	for _ in 0 ..< BEAM_WIDTH {
		bi := i32(-1)
		bs := f32(-1e18)
		for r in i32(0) ..< n_roots {
			if used[r] || !pl.nodes[r].valid || pl.nodes[r].snap.died || pl.nodes[r].snap.lost || pl.nodes[r].touchdown do continue
			if pl.nodes[r].score > bs {
				bs = pl.nodes[r].score
				bi = r
			}
		}
		if bi < 0 do break
		used[bi] = true
		beam_ids[n_beam] = bi
		n_beam += 1
	}

	// 5. Stage 2 Beam Expansion (t = 28 .. 96, 5 beams x 5 branches).
	s2_btns: [STAGE2_LEN]game.Buttons
	s2_path: [STAGE2_LEN]Vec2
	s2_aims: [STAGE2_LEN]Vec2

	for b_idx in i32(0) ..< n_beam {
		node := &pl.nodes[beam_ids[b_idx]]
		if steps_used + STAGE2_LEN > step_cap do break
		if lib.instructions_left() <= fuel_floor do break

		pos1 := node.snap.soldier.body.pos
		pid1 := POT_HOME_CARRIER if (node.grabbed && order.goal_is_enemy_flag) else order.pot_id
		_, grad1 := potential_sample(b.pot, pid1, pos1)
		dir1: i8 = 1 if grad1.x >= 0 else -1
		if abs(grad1.x) < 0.08 do dir1 = pref_dir

		followups: [STAGE2_BRANCH]Root_Spec
		if duel_suppress_roll {
			if grad1.y < -0.25 {
				followups[0] = {.JumpJet, dir1, lift[Micro_Action.JumpJet], 42}
				followups[1] = {.SideJumpJet, dir1, lift[Micro_Action.JumpJet], 40}
				followups[2] = {.JetUp, dir1, lift[Micro_Action.JumpJet] * 0.9, 36}
				followups[3] = {.BHop, dir1, lift[Micro_Action.BHop], 16}
				followups[4] = {.Dodge, -dir1, lift[Micro_Action.Dodge], 24}
			} else {
				followups[0] = {.BHop, dir1, lift[Micro_Action.BHop], 14}
				followups[1] = {.SideJumpJet, dir1, lift[Micro_Action.JumpJet], 30}
				followups[2] = {.CrouchFight, dir1, lift[Micro_Action.CrouchFight], 0}
				followups[3] = {.Dodge, -dir1, lift[Micro_Action.Dodge], 20}
				followups[4] = {.Run if grad1.y < 0.35 else .Drop, dir1, lift[Micro_Action.Run], 0}
			}
		} else if grad1.y < -0.25 {
			followups[0] = {.JumpJet, dir1, lift[Micro_Action.JumpJet], 42}
			followups[1] = {.SideJumpJet, dir1, lift[Micro_Action.JumpJet], 40}
			followups[2] = {.Backflip, dir1, lift[Micro_Action.Backflip], 28}
			followups[3] = {.JetUp, dir1, lift[Micro_Action.JumpJet] * 0.9, 36}
			followups[4] = {.JumpJet, -dir1, lift[Micro_Action.JumpJet] * 0.4, 30}
		} else {
			followups[0] = {.Skim_Backflip, dir1, lift[Micro_Action.Backflip], 24}
			followups[1] = {.Backflip, dir1, lift[Micro_Action.Backflip], 24}
			followups[2] = {.SideJumpJet, dir1, lift[Micro_Action.JumpJet], 30}
			followups[3] = {.BHop, dir1, lift[Micro_Action.BHop], 14}
			followups[4] = {.Run if grad1.y < 0.35 else .Drop, dir1, lift[Micro_Action.Run], 0}
		}

		for br in i32(0) ..< STAGE2_BRANCH {
			if steps_used + STAGE2_LEN > step_cap do break
			if lib.instructions_left() <= fuel_floor do break

			fspec := followups[br]
			spectre_sim_restore(&pl.sim, slot, &node.snap)

			traj2 := node.traj_score
			grabbed := node.grabbed
			grab_tick := node.grab_tick
			touchdown := false
			cur_grad := grad1
			cur_dir := fspec.dir
			s2_len := i32(0)

			for t2 in i32(0) ..< STAGE2_LEN {
				t_glob := STAGE1_LEN + t2
				s := &pl.sim.world.soldiers[slot]
				if (t2 & 15) == 0 && t2 > 0 {
					pid := POT_HOME_CARRIER if (grabbed && order.goal_is_enemy_flag) else order.pot_id
					_, cur_grad = potential_sample(b.pot, pid, s.body.pos)
					if abs(cur_grad.x) > 0.12 && br != 4 {
						cur_dir = 1 if cur_grad.x >= 0 else -1
					}
				}

				cmd, _, _ := prim_step_cmd(s, fspec.kind, cur_dir, fspec.jet_hold, t2, cur_grad, hint)
				spectre_sim_step(&pl.sim, &g.resources, slot, cmd)
				steps_used += 1

				s_after := &pl.sim.world.soldiers[slot]
				s2_btns[t2] = cmd.buttons
				s2_path[t2] = s_after.body.pos
				s2_aims[t2] = cmd.aim
				s2_len = t2 + 1

				if pl.sim.died || pl.sim.lost do break

				if hit, bonus := check_early_touchdown(order, s_after, t_glob); hit {
					touchdown = true
					traj2 += bonus
					break
				}

				if !grabbed && order.goal_is_enemy_flag {
					df := s_after.body.pos - order.target_pos
					if s_after.vitals.cease_fire <= 0 && df.x * df.x + df.y * df.y <= 16.5 * 16.5 {
						grabbed = true
						grab_tick = t_glob
						_, home_g := potential_sample(b.pot, POT_HOME_CARRIER, s_after.body.pos)
						exit_mom := s_after.body.velocity.x * home_g.x + s_after.body.velocity.y * home_g.y
						traj2 += clamp(exit_mom, -4.0, 7.0) * 16.0
						cur_grad = home_g
						if abs(home_g.x) > 0.10 do cur_dir = 1 if home_g.x >= 0 else -1
					}
				}

				if (t_glob & 3) == 0 {
					traj2 += eval_tick_hazards(b, s_after.body.pos, t_glob + 1, order.caution)
				}
			}

			term2 := eval_terminal(b, g, &pl.sim, slot, order, hint, eta0, grabbed, grab_tick, home_eta0, touchdown)
			total2 := term2 + traj2 + puct_weight * fspec.lift

			if !pl.sim.died && !pl.sim.lost && total2 > best_score {
				best_score = total2
				res_plan.move_buttons = node.first_btn
				res_plan.lock_aim = node.lock_aim
				res_plan.strict_aim = node.strict_aim
				res_plan.aim_point = node.first_aim
				res_plan.pred_pos = node.pred_pos
				res_plan.pred_vel = node.pred_vel
				res_plan.plan_len = STAGE1_LEN + s2_len
				for t in i32(0) ..< STAGE1_LEN {
					res_plan.plan_buttons[t] = node.buttons[t]
					res_plan.plan_path[t] = node.path[t]
					best_aims_full[t] = node.aims[t]
				}
				for t2 in i32(0) ..< s2_len {
					res_plan.plan_buttons[STAGE1_LEN + t2] = s2_btns[t2]
					res_plan.plan_path[STAGE1_LEN + t2] = s2_path[t2]
					best_aims_full[STAGE1_LEN + t2] = s2_aims[t2]
				}
			}
		}
	}

	// 6. Stage 3: Prior-Guided Splice Refinement (deploys remaining step_cap cleanly under fuel_floor).
	if res_plan.plan_len >= 32 && steps_used + 160 < step_cap && lib.instructions_left() > fuel_floor {
		// Replay winning plan once to save checkpoints at t = 0, 16, 32, 48, 64.
		spectre_sim_restore(&pl.sim, slot, &pl.root)
		cp_ready: [SPLICE_CPS]bool
		rep_traj: f32 = 0
		rep_grab := false
		rep_gtick := i32(PLAN_HORIZON)

		for t in i32(0) ..< res_plan.plan_len {
			for c in i32(0) ..< SPLICE_CPS {
				if t == SPLICE_TICKS[c] {
					spectre_sim_save(&pl.sim, slot, &pl.cp_snaps[c])
					pl.cp_traj[c] = rep_traj
					pl.cp_grab[c] = rep_grab
					pl.cp_gtick[c] = rep_gtick
					cp_ready[c] = true
				}
			}
			if t >= SPLICE_TICKS[SPLICE_CPS - 1] do break

			cmd := game.Command{buttons = res_plan.plan_buttons[t], aim = best_aims_full[t]}
			spectre_sim_step(&pl.sim, &g.resources, slot, cmd)
			steps_used += 1
			s_after := &pl.sim.world.soldiers[slot]
			if pl.sim.died || pl.sim.lost do break

			if !rep_grab && order.goal_is_enemy_flag {
				df := s_after.body.pos - order.target_pos
				if s_after.vitals.cease_fire <= 0 && df.x * df.x + df.y * df.y <= 16.5 * 16.5 {
					rep_grab = true
					rep_gtick = t
					_, home_g := potential_sample(b.pot, POT_HOME_CARRIER, s_after.body.pos)
					exit_mom := s_after.body.velocity.x * home_g.x + s_after.body.velocity.y * home_g.y
					rep_traj += clamp(exit_mom, -4.0, 7.0) * 16.0
				}
			}
			if t < 8 || (t & 3) == 0 {
				rep_traj += eval_tick_hazards(b, s_after.body.pos, t + 1, order.caution)
			}
		}

		splice_prims := [6]Prim_Kind{.BHop, .SideJumpJet, .JumpJet, .JetUp, .CrouchFight, .Dodge} if duel_suppress_roll else [6]Prim_Kind{.Backflip, .Skim_Backflip, .SideJumpJet, .JumpJet, .BHop, .Dodge}
		splice_lifts := [6]f32{
			lift[Micro_Action.BHop], lift[Micro_Action.JumpJet], lift[Micro_Action.JumpJet], lift[Micro_Action.JumpJet], lift[Micro_Action.CrouchFight], lift[Micro_Action.Dodge],
		} if duel_suppress_roll else [6]f32{
			lift[Micro_Action.Backflip], lift[Micro_Action.Backflip], lift[Micro_Action.JumpJet], lift[Micro_Action.JumpJet], lift[Micro_Action.BHop], lift[Micro_Action.Dodge],
		}
		sp_btns: [PLAN_HORIZON]game.Buttons
		sp_path: [PLAN_HORIZON]Vec2
		sp_aims: [PLAN_HORIZON]Vec2

		for it in i32(0) ..< MAX_SPLICES {
			cp_idx := (it + 1) % SPLICE_CPS // prioritize mid-horizon splices (16, 32, 48, 64, 0)
			if !cp_ready[cp_idx] do continue
			t0 := SPLICE_TICKS[cp_idx]
			rem := PLAN_HORIZON - t0
			if steps_used + rem > step_cap do break
			if lib.instructions_left() <= fuel_floor do break

			// Copy verified prefix [0..t0) so winning splices never produce Frankenstein trajectories.
			for tp in i32(0) ..< t0 {
				sp_btns[tp] = res_plan.plan_buttons[tp]
				sp_path[tp] = res_plan.plan_path[tp]
				sp_aims[tp] = best_aims_full[tp]
			}

			spectre_sim_restore(&pl.sim, slot, &pl.cp_snaps[cp_idx])
			sp_traj := pl.cp_traj[cp_idx]
			sp_grab := pl.cp_grab[cp_idx]
			sp_gtick := pl.cp_gtick[cp_idx]
			sp_touch := false

			pos_cp := pl.sim.world.soldiers[slot].body.pos
			pid_cp := POT_HOME_CARRIER if (sp_grab && order.goal_is_enemy_flag) else order.pot_id
			_, cur_grad := potential_sample(b.pot, pid_cp, pos_cp)
			cur_dir: i8 = 1 if cur_grad.x >= 0 else -1
			if abs(cur_grad.x) < 0.08 do cur_dir = pref_dir
			if it >= 12 do cur_dir = -cur_dir // reverse escape splice on late iterations

			p_idx := it % 6
			pkind := splice_prims[p_idx]
			plift := splice_lifts[p_idx]
			jet_h := i32(34) if (pkind == .JumpJet || pkind == .SideJumpJet) else i32(20)
			sp_len := t0
			sp_first_lock := res_plan.lock_aim
			sp_first_strict := res_plan.strict_aim
			sp_pred_pos := res_plan.pred_pos
			sp_pred_vel := res_plan.pred_vel

			for dt in i32(0) ..< rem {
				tg := t0 + dt
				s := &pl.sim.world.soldiers[slot]
				if dt > 0 && (dt & 15) == 0 {
					pid := POT_HOME_CARRIER if (sp_grab && order.goal_is_enemy_flag) else order.pot_id
					_, cur_grad = potential_sample(b.pot, pid, s.body.pos)
					if abs(cur_grad.x) > 0.12 && it < 12 {
						cur_dir = 1 if cur_grad.x >= 0 else -1
					}
				}

				cmd, lock_a, strict_a := prim_step_cmd(s, pkind, cur_dir, jet_h, dt, cur_grad, hint)
				spectre_sim_step(&pl.sim, &g.resources, slot, cmd)
				steps_used += 1

				s_after := &pl.sim.world.soldiers[slot]
				sp_btns[tg] = cmd.buttons
				sp_path[tg] = s_after.body.pos
				sp_aims[tg] = cmd.aim
				sp_len = tg + 1

				if tg == 0 {
					sp_first_lock = lock_a
					sp_first_strict = strict_a
					sp_pred_pos = s_after.body.pos
					sp_pred_vel = s_after.body.velocity
				}

				if pl.sim.died || pl.sim.lost do break

				if hit, bonus := check_early_touchdown(order, s_after, tg); hit {
					sp_touch = true
					sp_traj += bonus
					break
				}
				if !sp_grab && order.goal_is_enemy_flag {
					df := s_after.body.pos - order.target_pos
					if s_after.vitals.cease_fire <= 0 && df.x * df.x + df.y * df.y <= 16.5 * 16.5 {
						sp_grab = true
						sp_gtick = tg
						_, home_g := potential_sample(b.pot, POT_HOME_CARRIER, s_after.body.pos)
						exit_mom := s_after.body.velocity.x * home_g.x + s_after.body.velocity.y * home_g.y
						sp_traj += clamp(exit_mom, -4.0, 7.0) * 16.0
						cur_grad = home_g
						if abs(home_g.x) > 0.10 do cur_dir = 1 if home_g.x >= 0 else -1
					}
				}
				if (tg & 3) == 0 {
					sp_traj += eval_tick_hazards(b, s_after.body.pos, tg + 1, order.caution)
				}
			}

			term_sp := eval_terminal(b, g, &pl.sim, slot, order, hint, eta0, sp_grab, sp_gtick, home_eta0, sp_touch)
			total_sp := term_sp + sp_traj + puct_weight * plift

			if !pl.sim.died && !pl.sim.lost && total_sp > best_score {
				best_score = total_sp
				res_plan.plan_len = sp_len
				for tg in i32(0) ..< sp_len {
					res_plan.plan_buttons[tg] = sp_btns[tg]
					res_plan.plan_path[tg] = sp_path[tg]
					best_aims_full[tg] = sp_aims[tg]
				}
				if t0 == 0 {
					res_plan.move_buttons = sp_btns[0]
					res_plan.lock_aim = sp_first_lock
					res_plan.strict_aim = sp_first_strict
					res_plan.aim_point = sp_aims[0]
					res_plan.pred_pos = sp_pred_pos
					res_plan.pred_vel = sp_pred_vel
				}
				// Invalidate all downstream checkpoints so later iterations never splice from a stale snapshot!
				for c in cp_idx + 1 ..< SPLICE_CPS {
					cp_ready[c] = false
				}
			}
		}
	}

	// 7. Store winning plan for next tick's warm-start.
	warm.valid = res_plan.plan_len > 2
	warm.tick = g.world.tick
	warm.role = order.role
	warm.len = res_plan.plan_len
	for t in i32(0) ..< res_plan.plan_len {
		warm.buttons[t] = res_plan.plan_buttons[t]
		warm.aim[t] = best_aims_full[t]
	}

	res_plan.steps_used = steps_used
	return res_plan
}
