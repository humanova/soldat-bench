package bot
import "core:math"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"
K_SUPERMAN :: #config(K_SUPERMAN, 1)
@(private = "file")
Nav_Macro :: enum u8 {
	Pilot_Backflip, Pilot_Skim, Pilot_BHop, Pilot_Climb_Jet, Pilot_Run_Drop,
	Run_Left, Run_Right, BHop_Left, BHop_Right,
	Backflip_Left, Backflip_Right, Skim_Backflip_Left, Skim_Backflip_Right,
	Jet_Backflip_Left, Jet_Backflip_Right, Backflip_Delay_Left, Backflip_Delay_Right,
	Roll_Vault_Left, Roll_Vault_Right, Vault_Jump_Left, Vault_Jump_Right,
	Power_Climb_Left, Power_Climb_Right, Jump_Jet_Left, Jump_Jet_Right,
	Hover_Jet_Left, Hover_Jet_Right, Superman_Left, Superman_Right,
	Jet_Left, Jet_Right, Jet_Burst_Up, Jet_Feather_Up,
	Crouch_Roll_Left, Crouch_Roll_Right, Crouch_Hold, Idle_Stand,
	Micro_Snap, Dodge_Away, Dodge_Up_Jet,
}
@(private = "file")
Rollout_Ctx :: struct {
	b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, order: ^Tactical_Order, hint: ^Position_Hint,
	ours: lib.Flag_View, own_base, hazard_pos: Vec2,
	has_hazard, use_fast, score_cap_check, grab_escape, need_flag_touch: bool,
	goal_touch_rad: f32, horizon, num_ckpts: i32,
}
@(private = "file")
Rollout_Run :: struct {
	h_cost, cached_roof, cached_floor: f32,
	touched, dead_or_lost, dead_after_grab: bool,
	t_touch, cand_len: i32,
	cached_dir: Vec2,
}
@(private = "file")
is_pilot_macro :: #force_inline proc(m: Nav_Macro) -> bool {
	return m == .Pilot_Backflip || m == .Pilot_Skim || m == .Pilot_BHop || m == .Pilot_Climb_Jet || m == .Pilot_Run_Drop
}
@(private = "file")
point_seg_dist_sq :: proc(p, a, b: Vec2) -> f32 {
	ab := b - a
	l2 := ab.x * ab.x + ab.y * ab.y
	if l2 < 0.0001 {
		d := p - a
		return d.x * d.x + d.y * d.y
	}
	t := clamp(((p.x - a.x) * ab.x + (p.y - a.y) * ab.y) / l2, 0.0, 1.0)
	dx := p.x - (a.x + ab.x * t)
	dy := p.y - (a.y + ab.y * t)
	return dx * dx + dy * dy
}
@(private = "file")
nearest_hazard_pos :: proc(b: ^Bots, pos: Vec2) -> (hpos: Vec2, has_hazard, has_blast: bool) {
	best_d := f32(190.0)
	chest := pos + {0, -9.0}
	for i in i32(0) ..< b.threat.hazard_count {
		h := &b.threat.hazards[i]
		switch h.kind {
		case .Frag_Grenade, .Rocket_M79:
			d := min(utils.length(pos - h.explode_pos), utils.length(pos - h.pos))
			if d < 190.0 {
				has_blast = true
				if d < best_d {
					best_d = d
					hpos = h.explode_pos
					has_hazard = true
				}
			}
		case .Fast_Bullet:
			d2 := point_seg_dist_sq(chest, h.pos, h.pos + h.vel * 8.0)
			if d2 < 48.0 * 48.0 {
				d := math.sqrt(d2)
				if d < best_d {
					best_d = d
					hpos = h.pos
					has_hazard = true
				}
			}
		}
	}
	return
}
@(private = "file")
field_descent_dir :: proc(b: ^Bots, field_idx: i32, pos, goal_pos: Vec2, carrying_flag: bool) -> Vec2 {
	n := &b.nav
	to_goal := goal_pos - pos
	d_goal := utils.length(to_goal)
	if !n.initialized || field_idx < 0 || field_idx >= NAV_TOTAL_FIELDS || !n.field_valid[field_idx] {
		return utils.normalize(to_goal) if d_goal > 0.001 else Vec2{1, 0}
	}
	if utils.length(n.field_goals[field_idx] - goal_pos) >= 40.0 && d_goal < 220.0 {
		return utils.normalize(to_goal) if d_goal > 0.001 else Vec2{1, 0}
	}
	p := pos + Vec2{0, -6.0}
	cols, rows := n.cols, n.rows
	cx := clamp(i32(math.floor((p.x - n.min_x) * n.inv_cell)), 0, cols - 1)
	cy := clamp(i32(math.floor((p.y - n.min_y) * n.inv_cell)), 0, rows - 1)
	dist := n.fields[field_idx]
	edges := n.edges_flag if carrying_flag else n.edges_normal
	limit := NAV_UNREACHABLE * 0.5
	ux, uy := cx, cy
	u := uy * cols + ux
	u_cost := dist[u]
	pull := Vec2{0, 0}
	if u_cost >= limit {
		best_d2 := f32(1e18)
		for dy in i32(-2) ..= i32(2) {
			sy := cy + dy
			if sy < 0 || sy >= rows do continue
			for dx in i32(-2) ..= i32(2) {
				sx := cx + dx
				if sx < 0 || sx >= cols do continue
				idx := sy * cols + sx
				if dist[idx] < limit {
					d := Vec2{n.min_x + (f32(sx) + 0.5) * n.cell_size, n.min_y + (f32(sy) + 0.5) * n.cell_size - 6.0} - p
					d2 := d.x * d.x + d.y * d.y
					if d2 < best_d2 { best_d2 = d2; ux, uy, u, u_cost = sx, sy, idx, dist[idx]; pull = utils.normalize(d) * 0.35 }
				}
			}
		}
	}
	if d_goal < 64.0 && u_cost <= (d_goal * (1.0 / 4.8)) * 1.70 + 8.0 {
		return utils.normalize(to_goal) if d_goal > 0.001 else Vec2{1, 0}
	}
	if u_cost < limit {
		DIR_DX := [8]i32{1, 1, 0, -1, -1, -1, 0, 1}
		DIR_DY := [8]i32{0, 1, 1, 1, 0, -1, -1, -1}
		INV_D :: f32(0.70710678)
		DIR_UX := [8]f32{1, INV_D, 0, -INV_D, -1, -INV_D, 0, INV_D}
		DIR_UY := [8]f32{0, INV_D, 1, INV_D, 0, -INV_D, -1, -INV_D}
		qs: [8]f32
		valid_k: [8]bool
		best_q := f32(1e18)
		best_vec := Vec2{0, 0}
		found := false
		for k in 0 ..< 8 {
			c_u8 := edges[u][k]
			if c_u8 == 0 do continue
			nx, ny := ux + DIR_DX[k], uy + DIR_DY[k]
			if nx < 0 || nx >= cols || ny < 0 || ny >= rows do continue
			vc := dist[ny * cols + nx]
			if vc >= limit do continue
			q := vc + f32(c_u8) * 0.125
			qs[k], valid_k[k] = q, true
			if q < best_q { best_q = q; best_vec = {DIR_UX[k], DIR_UY[k]}; found = true }
		}
		if found {
			sum_dir := pull
			q_ceil := best_q + 1.15
			for k in 0 ..< 8 {
				if valid_k[k] && q_ceil > qs[k] do sum_dir += Vec2{DIR_UX[k], DIR_UY[k]} * (q_ceil - qs[k])
			}
			return utils.normalize(sum_dir) if utils.length(sum_dir) > 0.05 else utils.normalize(best_vec + pull)
		}
	}
	return utils.normalize(to_goal) if d_goal > 0.001 else Vec2{1, 0}
}
@(private = "file")
check_goal_arrived :: #force_inline proc(
	ctx: ^Rollout_Ctx,
	body: ^game.Body,
	legs, body_anim: res.Animation_State,
	stance: game.Stance,
	cease_fire, t1: i32,
) -> bool {
	if ctx.score_cap_check {
		if utils.length(body.pos - ctx.ours.pos) < 38.0 {
			anims := ctx.g.resources.animations
			dir := f32(body.direction)
			l_frame := res.animation_frame(&anims[legs.id], legs.frame)
			b_frame := res.animation_frame(&anims[body_anim.id], body_anim.frame)
			body_y: f32
			switch stance {
			case .Stand:  body_y = 8
			case .Crouch: body_y = 9
			case .Prone:
				body_y = 9
				if body_anim.id == .Prone do body_y = -2 if body_anim.frame > 9 else 14 - f32(body_anim.frame)
				if body_anim.id == .Prone_Move do body_y = 0
			}
			if body_anim.id == .Get_Up do body_y = 8 if body_anim.frame > 18 else 4
			j7 := Vec2{body.pos.x + dir * b_frame[7].x, body.pos.y + l_frame[5].y + body_y + b_frame[7].y}
			return utils.length(j7 - ctx.ours.pos) < 26.0
		}
		return false
	}
	if ctx.need_flag_touch && cease_fire > 0 do return false
	gt := ctx.order.goal_pos + ctx.order.goal_vel * f32(min(t1, i32(24)))
	return utils.length(body.pos - gt) <= ctx.goal_touch_rad
}
@(private = "file")
backflip_cmd :: #force_inline proc(
	right: bool, cutoff: i32, jet_roll, vault_roll: bool, body: ^game.Body, legs: res.Animation_State, prev_aim: Vec2,
) -> (buttons: game.Buttons, aim: Vec2, aim_lock, aim_lock_strict: bool) {
	pos := body.pos
	d: game.Buttons = {.Right} if right else {.Left}
	fwd := Vec2{200.0 if right else -200.0, 0}
	bwd := Vec2{-200.0 if right else 200.0, 0}
	bdir: i8 = -1 if right else 1
	if legs.id == .Jump_Side && legs.frame < cutoff - 1 {
		return d + {.Jump}, pos + fwd, false, false
	} else if legs.id == .Jump_Side && legs.frame == cutoff - 1 {
		return d + {.Jump}, pos + bwd, true, true
	} else if legs.id == .Jump_Side {
		return ((d + {.Jet}) if body.direction == bdir else {.Left, .Right, .Jet}), pos + bwd, true, true
	} else if legs.id == .Roll_Back {
		btns := ((d + {.Jet}) if body.jet_fuel > 0 else d) if jet_roll else ((d + {.Jump}) if (vault_roll && legs.frame >= 2 && legs.frame <= 7) else d)
		return btns, pos + bwd, true, true
	} else if body.on_ground {
		return d + {.Jump}, pos + fwd, false, false
	}
	return d, prev_aim, false, false
}
@(private = "file")
macro_command :: proc(
	ctx: ^Rollout_Ctx,
	r: ^Rollout_Run,
	macro: Nav_Macro,
	body: ^game.Body,
	legs: res.Animation_State,
	stance: game.Stance,
	prev_aim: Vec2,
	parachuting: bool,
	cease_fire, local_t, world_dt: i32,
	world_tick: u32,
) -> (buttons: game.Buttons, aim: Vec2, aim_lock, aim_lock_strict: bool) {
	pos := body.pos
	order := ctx.order
	hint := ctx.hint
	cdir := r.cached_dir
	aim = prev_aim if (prev_aim.x != 0 || prev_aim.y != 0) else (pos + {f32(body.direction) * 200.0, 0})
	combat_pin := hint != nil && hint.active && hint.combat_aim_active && world_dt < 16
	if parachuting && macro != .Idle_Stand && macro != .Crouch_Hold {
		dx := order.goal_pos.x - pos.x
		if dx < -4.0 do buttons += {.Left}
		else if dx > 4.0 do buttons += {.Right}
		if cease_fire < 60 && !body.on_ground do buttons += {.Jet}
		if combat_pin do aim = hint.combat_aim
		return
	}
	eff := macro
	handled_pilot := false
	#partial switch macro {
	case .Pilot_Backflip, .Pilot_Skim, .Pilot_BHop:
		if cdir.y > 0.65 && abs(cdir.x) < 0.48 {
			go_r := cdir.x > 0.05 || (abs(cdir.x) <= 0.05 && order.goal_pos.x >= pos.x)
			buttons = {.Right} if go_r else {.Left}
			handled_pilot = true
		} else if cdir.y < (-0.35 if macro == .Pilot_Skim else -0.30) {
			eff = .Jump_Jet_Right if cdir.x >= 0 else .Jump_Jet_Left
		} else if macro == .Pilot_BHop {
			eff = .BHop_Right if cdir.x >= 0 else .BHop_Left
		} else if macro == .Pilot_Skim || r.cached_roof < 44.0 {
			eff = .Skim_Backflip_Right if cdir.x >= 0 else .Skim_Backflip_Left
		} else {
			eff = .Backflip_Right if cdir.x >= 0 else .Backflip_Left
		}
	case .Pilot_Climb_Jet:
		if cdir.y < -0.18 {
			if abs(cdir.x) < 0.25 do eff = .Jet_Feather_Up
			else if cdir.y < -0.52 do eff = .Power_Climb_Right if cdir.x >= 0 else .Power_Climb_Left
			else do eff = .Jump_Jet_Right if cdir.x >= 0 else .Jump_Jet_Left
		} else {
			eff = .BHop_Right if cdir.x >= 0 else .BHop_Left
		}
	case .Pilot_Run_Drop:
		if cdir.y > 0.60 && abs(cdir.x) < 0.55 {
			go_r := cdir.x > 0.05 || (abs(cdir.x) <= 0.05 && order.goal_pos.x >= pos.x)
			buttons = {.Right} if go_r else {.Left}
		} else {
			buttons = {.Right} if cdir.x >= 0 else {.Left}
			if cdir.y < -0.55 && body.jet_fuel > 0 do buttons += {.Jet}
		}
		handled_pilot = true
	case .Backflip_Delay_Left:  eff = .Run_Left if local_t < 8 else .Backflip_Left
	case .Backflip_Delay_Right: eff = .Run_Right if local_t < 8 else .Backflip_Right
	}
	if eff != .Superman_Left && eff != .Superman_Right {
		if stance == .Prone || legs.id == .Prone || legs.id == .Prone_Move {
			d: game.Buttons = {.Right} if cdir.x >= 0 else {.Left}
			buttons = {.Prone} if ((legs.id == .Prone && legs.frame > 23) || legs.id == .Prone_Move) else ((d + {.Jet}) if (!body.on_ground && body.jet_fuel > 0) else d)
			if combat_pin do aim = hint.combat_aim
			return
		}
		if legs.id == .Get_Up && legs.frame > 20 && body.on_ground {
			buttons = ({.Right} if cdir.x >= 0 else {.Left}) + {.Jump}
			if combat_pin do aim = hint.combat_aim
			return
		}
	}
	if !handled_pilot {
		#partial switch eff {
		case .Run_Left, .Run_Right:
			buttons = {.Right} if eff == .Run_Right else {.Left}
		case .BHop_Left, .BHop_Right:
			d: game.Buttons = {.Right} if eff == .BHop_Right else {.Left}
			buttons = (d + {.Jump}) if (body.on_ground || (legs.id == .Jump_Side && legs.frame < 11)) else d
		case .Backflip_Left, .Backflip_Right:
			buttons, aim, aim_lock, aim_lock_strict = backflip_cmd(eff == .Backflip_Right, 11, false, false, body, legs, aim)
		case .Skim_Backflip_Left, .Skim_Backflip_Right:
			buttons, aim, aim_lock, aim_lock_strict = backflip_cmd(eff == .Skim_Backflip_Right, 9, false, false, body, legs, aim)
		case .Jet_Backflip_Left, .Jet_Backflip_Right:
			buttons, aim, aim_lock, aim_lock_strict = backflip_cmd(eff == .Jet_Backflip_Right, 11, true, false, body, legs, aim)
		case .Roll_Vault_Left, .Roll_Vault_Right:
			buttons, aim, aim_lock, aim_lock_strict = backflip_cmd(eff == .Roll_Vault_Right, 11, false, true, body, legs, aim)
		case .Vault_Jump_Left, .Vault_Jump_Right:
			buttons = {.Jump} if (body.on_ground || (legs.id == .Jump && legs.frame <= 14)) else ({.Right} if eff == .Vault_Jump_Right else {.Left})
		case .Power_Climb_Left, .Power_Climb_Right:
			d: game.Buttons = {.Right} if eff == .Power_Climb_Right else {.Left}
			buttons = {.Jump} if (body.on_ground || (legs.id == .Jump && legs.frame <= 14)) else ((d + {.Jet}) if body.jet_fuel > 0 else d)
		case .Jump_Jet_Left, .Jump_Jet_Right:
			d: game.Buttons = {.Right} if eff == .Jump_Jet_Right else {.Left}
			buttons = (d + {.Jump}) if (body.on_ground || (legs.id == .Jump_Side && legs.frame < 11)) else ((d + {.Jet}) if body.jet_fuel > 0 else d)
		case .Hover_Jet_Left, .Hover_Jet_Right:
			d: game.Buttons = {.Right} if eff == .Hover_Jet_Right else {.Left}
			buttons = (d + {.Jump}) if body.on_ground else ((d + {.Jet}) if (((local_t / 5) & 1) == 0 && body.jet_fuel > 8) else d)
		case .Superman_Left, .Superman_Right:
			right := eff == .Superman_Right
			d: game.Buttons = {.Right} if right else {.Left}
			aim = pos + {200.0 if right else -200.0, 0}
			when K_SUPERMAN > 0 {
				if body.on_ground {
					if stance == .Prone || legs.id == .Prone || legs.id == .Prone_Move {
						buttons = {.Prone} if ((legs.id == .Prone && legs.frame > 23) || legs.id == .Prone_Move) else d
					} else do buttons = d + {.Jump}
				} else if legs.id == .Jump_Side && legs.frame < 11 {
					buttons = d + {.Jump}
				} else if stance == .Prone || legs.id == .Prone {
					if (r.cached_floor <= 28.0 || body.jet_fuel <= 4) && legs.frame > 23 {
						buttons = {.Prone}
					} else if body.jet_fuel > 0 {
						buttons = {.Jet}; aim_lock = !combat_pin
					} else {
						buttons = d
					}
				} else if body.jet_fuel > 16 && r.cached_floor > 34.0 && cdir.y > -0.35 {
					buttons = {.Prone}; aim_lock = !combat_pin
				} else if body.jet_fuel > 0 && cdir.y < -0.15 {
					buttons = d + {.Jet}
				} else {
					buttons = d
				}
			} else {
				if body.on_ground {
					if stance == .Prone || legs.id == .Prone || legs.id == .Prone_Move {
						buttons = {.Prone} if ((legs.id == .Prone && legs.frame > 23) || legs.id == .Prone_Move) else d
					} else do buttons = d + {.Jump}
				} else if legs.id == .Jump_Side && legs.frame < 11 {
					buttons = d + {.Jump}
				} else if stance == .Prone || legs.id == .Prone {
					if legs.frame > 23 do buttons = {.Prone}
					else if body.jet_fuel > 12 && body.velocity.y < 3.4 { buttons = {.Jet}; aim_lock = !combat_pin }
					else do buttons = d
				} else if legs.id == .Jump_Side && legs.frame >= 11 && body.jet_fuel > 45 && r.cached_floor > 48.0 && cdir.y > -0.12 {
					buttons = d + {.Prone}; aim_lock = !combat_pin
				} else do buttons = d
			}
		case .Jet_Left, .Jet_Right:
			d: game.Buttons = {.Right} if eff == .Jet_Right else {.Left}
			buttons = (d + {.Jet}) if body.jet_fuel > 0 else d
		case .Jet_Burst_Up:
			dx := order.goal_pos.x - pos.x
			if local_t < 10 && body.jet_fuel > 0 {
				if dx < -10.0 do buttons += {.Left}
				if dx > 10.0 do buttons += {.Right}
				buttons += {.Jet}
			} else do buttons = {.Right} if dx >= 0 else {.Left}
		case .Jet_Feather_Up:
			dx := order.goal_pos.x - pos.x
			if dx < -8.0 do buttons += {.Left}
			else if dx > 8.0 do buttons += {.Right}
			if body.on_ground do buttons += {.Jump}
			else if (world_tick & 1) == 1 && body.jet_fuel > 0 do buttons += {.Jet}
		case .Crouch_Roll_Left, .Crouch_Roll_Right:
			buttons = {.Right, .Crouch} if eff == .Crouch_Roll_Right else {.Left, .Crouch}
		case .Crouch_Hold: buttons = {.Crouch}
		case .Idle_Stand:  buttons = {}
		case .Micro_Snap:
			dx, dy := order.goal_pos.x - pos.x, order.goal_pos.y - pos.y
			if abs(dx) > 2.2 && !(dx * body.velocity.x > 0 && abs(body.velocity.x) * 4.5 > abs(dx)) {
				buttons += {.Left} if dx < 0 else {.Right}
			}
			if dy < -18.0 && body.on_ground do buttons += {.Jump}
			else if dy < -28.0 && body.jet_fuel > 0 do buttons += {.Jet}
			if abs(dx) <= max(order.goal_radius, 3.0) + 1.5 && abs(dy) <= 18.0 && (order.prefer_crouch || order.hold_ground) do buttons += {.Crouch}
		case .Dodge_Away:
			if ctx.has_hazard {
				buttons += {.Right} if pos.x >= ctx.hazard_pos.x else {.Left}
				if body.on_ground do buttons += {.Jump}
				else if body.jet_fuel > 6 && pos.y >= ctx.hazard_pos.y - 24.0 do buttons += {.Jet}
			} else if body.on_ground do buttons = {.Jump}
			else if body.jet_fuel > 0 do buttons = {.Jet}
		case .Dodge_Up_Jet:
			if ctx.has_hazard do buttons += {.Right} if pos.x >= ctx.hazard_pos.x else {.Left}
			if body.on_ground do buttons += {.Jump}
			else if body.jet_fuel > 0 do buttons += {.Jet}
		}
	}
	if combat_pin && !aim_lock_strict {
		aim = hint.combat_aim
		aim_lock = false
	}
	return
}
@(private = "file")
eval_tick_hazards :: proc(b: ^Bots, pos: Vec2, stance: game.Stance, cf, t: i32, hint: ^Position_Hint, carrying, low_hp: bool) -> f32 {
	if cf >= 0 do return 0.0
	cost := f32(0.0)
	chest := pos + {-2.0, -9.0}
	tf := f32(t)
	for i in i32(0) ..< b.threat.hazard_count {
		h := &b.threat.hazards[i]
		switch h.kind {
		case .Frag_Grenade, .Rocket_M79:
			if h.track_len > 1 && t > 0 && t < h.track_len {
				p0, p1 := h.pts[t - 1], h.pts[t]
				legs := pos + {-2.0, -3.5}
				d2 := min(point_seg_dist_sq(chest, p0, p1), point_seg_dist_sq(legs, p0, p1))
				if d2 < 20.0 * 20.0 {
					cost += 16.0 * (20.0 - math.sqrt(d2))
				}
			} else if t <= h.ticks_left + 1 {
				d := utils.length(chest - (h.pos + h.vel * tf))
				if d < 24.0 do cost += 12.0 * (24.0 - d)
			}
			if abs(t - h.ticks_left) <= 6 {
				d := utils.length(chest - h.explode_pos)
				if d < h.blast_radius + 12.0 do cost += 8.0 * h.peak_damage / (d + 4.0)
			}
		case .Fast_Bullet:
			if t > 0 && t < h.track_len {
				p0, p1 := h.pts[t - 1], h.pts[t]
				hit_r2 := f32(11.0 * 11.0)
				d2: f32
				switch stance {
				case .Stand:
					d2 = point_seg_dist_sq(pos + Vec2{-2.0, -14.5}, p0, p1)
					d2_m := point_seg_dist_sq(pos + Vec2{-2.0, -9.0}, p0, p1)
					d2_l := point_seg_dist_sq(pos + Vec2{-2.0, -3.5}, p0, p1)
					if d2_m < d2 do d2 = d2_m
					if d2_l < d2 do d2 = d2_l
				case .Crouch:
					d2 = point_seg_dist_sq(pos + Vec2{-2.0, -6.0}, p0, p1)
					d2_l := point_seg_dist_sq(pos + Vec2{-2.0, -2.5}, p0, p1)
					if d2_l < d2 do d2 = d2_l
				case .Prone:
					d2 = point_seg_dist_sq(pos + Vec2{-2.0, -2.8}, p0, p1)
				}
				if d2 < hit_r2 {
					w_mul: f32 = 3.8 if (carrying || low_hp) else 2.6
					cost += w_mul * h.peak_damage * (1.0 - math.sqrt(d2) * (1.0 / 12.5))
				}
			}
		}
	}
	if hint != nil && hint.active && hint.evade_melee && t <= 12 && stance == .Stand {
		if utils.length(pos - hint.evade_melee_pos) < 15.0 do cost += 80.0
	}
	return cost
}
@(private = "file")
eval_sightline_threat :: proc(b: ^Bots, g: ^game.Game, pos: Vec2, safety_weight: f32) -> f32 {
	if safety_weight <= 0.01 do return 0.0
	cost := f32(0.0)
	chest := pos + {0, -9}
	for i in 0 ..< game.MAX_PLAYERS {
		e := &b.threat.enemies[i]
		if !e.active || e.cease_fire > 10 do continue
		d := utils.length(pos - e.pos)
		if d < 750.0 && lib.shot_clear(g, chest, e.pos + {0, -9}) {
			cost += safety_weight * e.danger_score * 2.5 * (1.0 - d * (1.0 / 900.0))
		}
	}
	return min(cost, f32(85.0))
}
@(private = "file")
eval_terminal :: proc(
	ctx: ^Rollout_Ctx,
	body: ^game.Body,
	legs: res.Animation_State,
	stance: game.Stance,
	hurt: f32,
	r: ^Rollout_Run,
	base_esc_ticks: f32,
) -> f32 {
	b, g, order, hint := ctx.b, ctx.g, ctx.order, ctx.hint
	end_pos := body.pos
	score := r.h_cost + (f32(45.0) if order.carrying_flag else f32(28.0)) * hurt
	goal_end := order.goal_pos + order.goal_vel * f32(min(ctx.horizon, i32(24)))
	dist_goal := utils.length(end_pos - goal_end)
	if r.touched && ctx.grab_escape {
		if r.dead_after_grab {
			score += order.urgency * (f32(r.t_touch) - 120.0) + 50.0
		} else {
			et := nav_travel_ticks(b, FIELD_OWN_BASE_FLAGGER, end_pos, true)
			if et >= NAV_UNREACHABLE * 0.5 do et = utils.length(ctx.own_base - end_pos) * (1.0 / 4.2)
			ed := field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, end_pos, ctx.own_base, true)
			ev := clamp(body.velocity.x * ed.x + body.velocity.y * ed.y, -4.0, 8.0)
			score += order.urgency * (f32(r.t_touch) - 120.0 - clamp(base_esc_ticks - et, -120.0, 180.0)) - 1.50 * ev
		}
	} else if r.touched && !order.hold_ground {
		score += order.urgency * f32(r.t_touch) - (f32(8.0) if (order.carrying_flag || order.role == .Retriever) else f32(0.0))
	} else {
		ft := nav_travel_ticks(b, order.field_idx, end_pos, order.carrying_flag)
		et := dist_goal * (1.0 / 4.5)
		rem: f32 = (et if dist_goal < 220.0 else ft) if order.goal_kind == .Hold_Point else (
			((dist_goal * (1.0 / 96.0)) * ft + (1.0 - dist_goal * (1.0 / 96.0)) * et) if (dist_goal < 96.0 && ft <= et * 1.70 + 8.0) else ft
		)
		req_fuel := nav_climb_px(b, order.field_idx, end_pos) * (1.0 / 2.75)
		if req_fuel > f32(body.jet_fuel) do score += order.urgency * (req_fuel - f32(body.jet_fuel)) * 1.5
		dg := field_descent_dir(b, order.field_idx, end_pos, goal_end, order.carrying_flag)
		score += order.urgency * (f32(ctx.horizon) + rem) - 1.35 * clamp(body.velocity.x * dg.x + body.velocity.y * dg.y, -4.0, 8.0)
	}
	if order.hold_ground {
		over := dist_goal - order.goal_radius
		if over > 0.0 do score += over * 4.0
	}
	if !order.hold_ground && dist_goal > 40.0 {
		for i in i32(0) ..< b.my_count {
			other_id := b.my_slots[i]
			if other_id == ctx.slot || !lib.alive(&g.world, other_id) do continue
			if utils.length(end_pos - g.world.soldiers[other_id].body.pos) < 22.0 do score += 6.0
		}
	}
	if order.safety_weight > 0.01 && !(order.carrying_flag && ctx.ours.home && order.safety_weight <= 0.40) {
		score += eval_sightline_threat(b, g, end_pos, order.safety_weight)
	}
	if hint != nil && hint.active {
		if hint.must_ground_crouch {
			grounded := body.on_ground || body.on_ground_permanent
			law_ready := grounded && ((legs.id == .Crouch && legs.frame > 13) || legs.id == .Crouch_Run || legs.id == .Crouch_Run_Back)
			if law_ready do score -= 35.0
			else if grounded && (legs.id == .Crouch || stance == .Crouch) do score -= 18.0
		}
		if order.hold_ground {
			if hint.want_cover && !lib.shot_clear(g, end_pos + {0, -9}, hint.anchor_pos + {0, -9}) do score -= 25.0
			if hint.crouch_duel && body.on_ground && stance == .Crouch do score -= 8.0
		}
		if hint.weight > 0.0 {
			score += hint.weight * abs(utils.length(end_pos - hint.anchor_pos) - hint.ideal_dist) * 0.08
		}
	}
	if order.prefer_crouch && body.on_ground && stance == .Crouch do score -= 4.0
	return score - 0.02 * f32(body.jet_fuel)
}
@(private = "file")
refresh_cache :: #force_inline proc(ctx: ^Rollout_Ctx, r: ^Rollout_Run, pos: Vec2, escape: bool) {
	if escape {
		r.cached_dir = field_descent_dir(ctx.b, FIELD_OWN_BASE_FLAGGER, pos, ctx.own_base, true)
		r.cached_floor = nav_floor_px(ctx.b, pos, true)
	} else {
		r.cached_dir = field_descent_dir(ctx.b, ctx.order.field_idx, pos, ctx.order.goal_pos, ctx.order.carrying_flag)
		r.cached_floor = nav_floor_px(ctx.b, pos, ctx.order.carrying_flag)
	}
	r.cached_roof = nav_roof_px(ctx.b, pos)
}
@(private = "file")
rollout_peek :: #force_inline proc(
	ctx: ^Rollout_Ctx,
	fs: ^Fast_State,
) -> (body: ^game.Body, legs: res.Animation_State, stance: game.Stance, aim: Vec2, para: bool, cf: i32, tick: u32) {
	if ctx.use_fast {
		return &fs.body, fs.legs, fs.stance, fs.aim, false, fs.cease_fire, fs.tick
	}
	s := &ctx.b.nav.sim.world.soldiers[ctx.slot]
	return &s.body, s.pose.legs, s.controls.stance, s.controls.aim, s.carrying.parachuting, s.vitals.cease_fire, ctx.b.nav.sim.world.tick
}
@(private = "file")
macro_cmd_now :: #force_inline proc(
	ctx: ^Rollout_Ctx,
	fs: ^Fast_State,
	r: ^Rollout_Run,
	macro: Nav_Macro,
	local_t, world_dt: i32,
) -> (buttons: game.Buttons, aim: Vec2, aim_lock, aim_lock_strict: bool) {
	body, legs, stance, prev_aim, para, cf, tick := rollout_peek(ctx, fs)
	return macro_command(ctx, r, macro, body, legs, stance, prev_aim, para, cf, local_t, world_dt, tick)
}
@(private = "file")
rollout_save_ckpt :: #force_inline proc(ctx: ^Rollout_Ctx, fs: ^Fast_State, t: i32, r: ^Rollout_Run) {
	if (t & 7) != 0 do return
	ck := t >> 3
	if ck >= ctx.num_ckpts do return
	n := &ctx.b.nav
	if ctx.use_fast do n.cand_fast_snaps[ck] = fs^
	else do lib.sim_save(&n.sim, ctx.slot, &n.cand_snaps[ck])
	n.cand_ckpts[ck] = {hazard_cost = r.h_cost, touched_goal = r.touched, touch_tick = r.t_touch}
}
@(private = "file")
pad_plan_tail :: #force_inline proc(cb: ^Soldier_Plan, from, horizon: i32, aim, pos: Vec2) {
	for i in from ..< horizon {
		cb.btns[i] = {}
		cb.aims[i] = aim
		cb.aim_locks[i] = false
		cb.aim_stricts[i] = false
		cb.exp_pos[i] = pos
	}
}
@(private = "file")
rollout_step :: #force_inline proc(
	ctx: ^Rollout_Ctx,
	fs: ^Fast_State,
	r: ^Rollout_Run,
	t: i32,
	btns: game.Buttons,
	aim: Vec2,
	a_lock, a_strict: bool,
	steps_spent: ^i32,
) -> bool {
	n := &ctx.b.nav
	cb := &n.cand_plan_buf
	cb.btns[t], cb.aims[t], cb.aim_locks[t], cb.aim_stricts[t] = btns, aim, a_lock, a_strict
	post_body: ^game.Body
	post_legs, post_body_anim: res.Animation_State
	post_stance: game.Stance
	post_cf: i32
	died: bool
	if ctx.use_fast {
		fast_sim_step(&n.fast_map, fs, btns, aim)
		post_body, post_legs, post_body_anim, post_stance, post_cf = &fs.body, fs.legs, fs.body_anim, fs.stance, fs.cease_fire
		died = fs.died || fs.lost
	} else {
		s := &n.sim.world.soldiers[ctx.slot]
		lib.sim_step(&n.sim, &ctx.g.resources, ctx.slot, game.Command{sequence = s.controls.sequence + 1, buttons = btns, aim = aim})
		sa := &n.sim.world.soldiers[ctx.slot]
		post_body, post_legs, post_body_anim, post_stance, post_cf = &sa.body, sa.pose.legs, sa.pose.body, sa.controls.stance, sa.vitals.cease_fire
		died = n.sim.died || n.sim.lost
	}
	steps_spent^ += 1
	if t == 0 {
		cb.tick0_pos = post_body.pos
		cb.tick0_vel = post_body.velocity
	}
	if died {
		if r.touched && ctx.grab_escape {
			r.dead_after_grab = true
			pad_plan_tail(cb, t + 1, ctx.horizon, aim, post_body.pos)
			for c in (t >> 3) + 1 ..< ctx.num_ckpts do n.cand_ckpts[c].hazard_cost = 1e6
		} else {
			r.dead_or_lost = true
		}
		return false
	}
	low_hp := ctx.g.world.soldiers[ctx.slot].vitals.health <= 95.0
	r.h_cost += eval_tick_hazards(ctx.b, post_body.pos, post_stance, post_cf, t + 1, ctx.hint, ctx.order.carrying_flag, low_hp)
	if !r.touched && check_goal_arrived(ctx, post_body, post_legs, post_body_anim, post_stance, post_cf, t + 1) {
		r.touched = true
		r.t_touch = t + 1
		if ctx.grab_escape {
			if ctx.use_fast { fs.carrying_flag = true; fs.is_flag_thing = true }
			refresh_cache(ctx, r, post_body.pos, true)
		} else if !ctx.order.hold_ground {
			r.cand_len = t + 1
			pad_plan_tail(cb, t + 1, ctx.horizon, aim, post_body.pos)
			for c in (t >> 3) + 1 ..< ctx.num_ckpts do n.cand_ckpts[c].touched_goal = true
			return false
		}
	}
	return true
}
@(private = "file")
rollout_finish :: proc(
	ctx: ^Rollout_Ctx,
	fs: ^Fast_State,
	r: ^Rollout_Run,
	base_esc_ticks, score_bias: f32,
	best_score: ^f32,
	best_valid: ^bool,
	best_hurt: ^f32,
) {
	if r.dead_or_lost do return
	n := &ctx.b.nav
	end_body: ^game.Body
	end_legs: res.Animation_State
	end_stance: game.Stance
	end_hurt: f32
	if ctx.use_fast {
		end_body, end_legs, end_stance, end_hurt = &fs.body, fs.legs, fs.stance, fs.hurt
	} else {
		es := &n.sim.world.soldiers[ctx.slot]
		end_body, end_legs, end_stance, end_hurt = &es.body, es.pose.legs, es.controls.stance, n.sim.hurt
	}
	sc := eval_terminal(ctx, end_body, end_legs, end_stance, end_hurt, r, base_esc_ticks) + score_bias
	if !best_valid^ || sc < best_score^ {
		best_valid^ = true
		best_score^ = sc
		best_hurt^ = end_hurt
		n.best_plan_buf = n.cand_plan_buf
		n.best_plan_buf.len = r.cand_len
		for c in i32(0) ..< ctx.num_ckpts {
			if ctx.use_fast do n.best_fast_snaps[c] = n.cand_fast_snaps[c]
			else do n.best_snaps[c] = n.cand_snaps[c]
			n.best_ckpts[c] = n.cand_ckpts[c]
		}
	}
}
nav_plan_move :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	order: ^Tactical_Order,
	hint: ^Position_Hint,
) -> Move_Plan {
	me := &g.world.soldiers[slot]
	init_aim := me.controls.aim
	if init_aim.x == 0 && init_aim.y == 0 {
		init_aim = me.body.pos + {f32(me.body.direction) * 200.0, 0}
	}
	plan := Move_Plan{locked_aim = init_aim, next_pos = me.body.pos + me.body.velocity, next_vel = me.body.velocity}
	if !me.active || me.vitals.dead || order.step_budget <= 0 do return plan
	descent := field_descent_dir(b, order.field_idx, me.body.pos, order.goal_pos, order.carrying_flag)
	if order.hard_stop_fuel > 0 && lib.instructions_left() <= order.hard_stop_fuel do return plan
	n := &b.nav
	sim := &n.sim
	p := &b.plans[slot]
	use_fast := n.fast_map.built && fast_sim_can_use(me)
	combat_active := hint != nil && hint.active && hint.combat_aim_active
	need_crouch_law := hint != nil && hint.active && hint.must_ground_crouch
	if !order.hold_ground && utils.length(me.body.pos - p.last_pos) < 3.0 {
		p.stuck_ticks += 1
	} else {
		p.stuck_ticks = 0
		p.last_pos = me.body.pos
	}
	is_stuck := p.stuck_ticks >= 14
	prev_rem := p.len - p.age
	prev_ok := p.life == me.vitals.life && p.field_idx == order.field_idx && prev_rem >= 1
	pos_err := utils.length(me.body.pos - p.exp_pos[p.age]) if (prev_ok && p.age >= 0 && p.age < NAV_PLAN_MAX_LEN) else f32(999.0)
	goal_shift := utils.length(order.goal_pos - p.goal_pos) if prev_ok else f32(999.0)
	horizon := i32(104) if order.step_budget >= 1100 else (i32(72) if order.step_budget >= 600 else i32(48))
	if horizon > NAV_PLAN_MAX_LEN do horizon = NAV_PLAN_MAX_LEN
	num_ckpts := min((horizon + 7) / 8, i32(NAV_MAX_CKPTS))
	root_fs, fs: Fast_State
	root_snap: lib.Sim_Snap
	if use_fast {
		fast_state_load(&root_fs, &g.world, slot)
	} else {
		lib.sim_load(sim, &g.world, slot)
		lib.sim_save(sim, slot, &root_snap)
	}
	ours := lib.flag_of(&g.world, b.team)
	own_base := lib.base_of(g, b.team)
	grab_escape := !order.carrying_flag && !order.hold_ground && order.role == .Breaker && order.goal_kind != .Hold_Point
	base_esc_ticks := f32(0.0)
	if grab_escape {
		base_esc_ticks = nav_travel_ticks(b, FIELD_OWN_BASE_FLAGGER, order.goal_pos, true)
		if base_esc_ticks >= NAV_UNREACHABLE * 0.5 {
			base_esc_ticks = utils.length(own_base - order.goal_pos) * (1.0 / 4.2)
		}
	}
	hazard_pos, has_hazard, has_blast := nearest_hazard_pos(b, me.body.pos)
	dist_now := utils.length(me.body.pos - order.goal_pos)
	init_roof := nav_roof_px(b, me.body.pos)
	init_floor := nav_floor_px(b, me.body.pos, order.carrying_flag)
	pilot_cont: Nav_Macro = .Pilot_Backflip if (!combat_active || order.carrying_flag) else .Pilot_BHop
	ctx := Rollout_Ctx{
		b = b, g = g, slot = slot, order = order, hint = hint, ours = ours, own_base = own_base,
		hazard_pos = hazard_pos, has_hazard = has_hazard, use_fast = use_fast,
		score_cap_check = order.carrying_flag && ours.home && ours.found, grab_escape = grab_escape,
		need_flag_touch = order.goal_kind != .Hold_Point && (grab_escape || order.role == .Retriever),
		goal_touch_rad = max(order.goal_radius, 8.0), horizon = horizon, num_ckpts = num_ckpts,
	}
	steps_spent := i32(0)
	best_score := f32(1e9)
	best_valid := false
	best_hurt := f32(0.0)
	prev_h_cost := f32(0.0)
	if prev_ok && steps_spent + horizon <= order.step_budget &&
	   (order.hard_stop_fuel <= 0 || lib.instructions_left() > order.hard_stop_fuel) {
		if use_fast do fs = root_fs
		else do lib.sim_restore(sim, slot, &root_snap)
		r := Rollout_Run{t_touch = horizon, cand_len = horizon, cached_dir = descent, cached_roof = init_roof, cached_floor = init_floor}
		for t in i32(0) ..< horizon {
			rollout_save_ckpt(&ctx, &fs, t, &r)
			cur_pos := fs.body.pos if use_fast else sim.world.soldiers[slot].body.pos
			n.cand_plan_buf.exp_pos[t] = cur_pos
			btns: game.Buttons
			aim: Vec2
			a_lock, a_strict: bool
			if r.touched && grab_escape {
				if (t & 3) == 0 || t == r.t_touch do refresh_cache(&ctx, &r, cur_pos, true)
				btns, aim, a_lock, a_strict = macro_cmd_now(&ctx, &fs, &r, .Pilot_Backflip, t - r.t_touch, t)
			} else if t < prev_rem {
				src := p.age + t
				btns, aim, a_lock, a_strict = p.btns[src], p.aims[src], p.aim_locks[src], p.aim_stricts[src]
				if combat_active && t < 16 && !a_strict { aim = hint.combat_aim; a_lock = false }
			} else {
				if (t & 3) == 0 || t == prev_rem do refresh_cache(&ctx, &r, cur_pos, false)
				btns, aim, a_lock, a_strict = macro_cmd_now(&ctx, &fs, &r, pilot_cont, t - prev_rem, t)
			}
			if !rollout_step(&ctx, &fs, &r, t, btns, aim, a_lock, a_strict, &steps_spent) do break
		}
		prev_h_cost = r.h_cost
		rollout_finish(&ctx, &fs, &r, base_esc_ticks, 0.0, &best_score, &best_valid, &best_hurt)
	}
	slot_idx := max(i32(0), b.macro.slot_index[slot])
	bullet_replan := prev_h_cost > 10.0
	full_replan := !best_valid || is_stuck || pos_err > 4.0 || goal_shift > 28.0 || need_crouch_law || has_blast || bullet_replan || (((i32(g.world.tick) + slot_idx * 4) % 12) == 0)
	step_b: [15]Nav_Macro
	step_b_count: i32
	if full_replan {
		dr := descent.x >= 0
		sm_ok := (init_floor > 34.0 && descent.y > -0.35) when K_SUPERMAN > 0 else (init_floor > 48.0 && descent.y > -0.12)
		s10: Nav_Macro = .Dodge_Away if has_hazard else ((.Superman_Right if dr else .Superman_Left) if sm_ok else (.Hover_Jet_Right if dr else .Hover_Jet_Left))
		s11: Nav_Macro = .Micro_Snap if dist_now < 110.0 else ((.Power_Climb_Left if dr else .Power_Climb_Right) if is_stuck else (.Superman_Right if dr else .Superman_Left) if (K_SUPERMAN > 0 && !sm_ok && !me.body.on_ground && me.body.jet_fuel > 20) else (.Run_Right if dr else .Run_Left))
		step_b = {
			.Pilot_Backflip, .Pilot_Skim, .Pilot_BHop, .Pilot_Climb_Jet, .Pilot_Run_Drop,
			.Backflip_Right if dr else .Backflip_Left, .Skim_Backflip_Right if dr else .Skim_Backflip_Left,
			.Jet_Backflip_Right if dr else .Jet_Backflip_Left, .Power_Climb_Right if dr else .Power_Climb_Left,
			.Jump_Jet_Right if dr else .Jump_Jet_Left, s10, s11,
			.Crouch_Hold, .Crouch_Roll_Right if dr else .Crouch_Roll_Left, .Dodge_Up_Jet,
		}
		if bullet_replan || has_blast {
			step_b_count = 15
		} else if order.hold_ground || order.prefer_crouch || need_crouch_law {
			step_b_count = 13
		} else {
			step_b_count = 12
		}
	} else {
		step_b_count = 2
		step_b[0] = pilot_cont
		step_b[1] = .Micro_Snap if dist_now < 90.0 else .Pilot_Skim
	}
	for mi in i32(0) ..< step_b_count {
		if steps_spent + horizon > order.step_budget do break
		if order.hard_stop_fuel > 0 && lib.instructions_left() <= order.hard_stop_fuel do break
		macro := step_b[mi]
		pilot_mode := is_pilot_macro(macro) || macro == .Superman_Left || macro == .Superman_Right
		if use_fast do fs = root_fs
		else do lib.sim_restore(sim, slot, &root_snap)
		r := Rollout_Run{t_touch = horizon, cand_len = horizon, cached_dir = descent, cached_roof = init_roof, cached_floor = init_floor}
		for t in i32(0) ..< horizon {
			rollout_save_ckpt(&ctx, &fs, t, &r)
			cur_pos := fs.body.pos if use_fast else sim.world.soldiers[slot].body.pos
			n.cand_plan_buf.exp_pos[t] = cur_pos
			step_macro := macro
			local_t := t
			if r.touched && grab_escape {
				step_macro = .Pilot_Backflip
				local_t = t - r.t_touch
				if (t & 3) == 0 || t == r.t_touch do refresh_cache(&ctx, &r, cur_pos, true)
			} else if pilot_mode && t > 0 && (t & 3) == 0 {
				refresh_cache(&ctx, &r, cur_pos, false)
			}
			btns, aim, a_lock, a_strict := macro_cmd_now(&ctx, &fs, &r, step_macro, local_t, t)
			if !rollout_step(&ctx, &fs, &r, t, btns, aim, a_lock, a_strict, &steps_spent) do break
		}
		rollout_finish(&ctx, &fs, &r, base_esc_ticks, 0.0, &best_score, &best_valid, &best_hurt)
	}
	DUR_CHOICES := [6]i32{6, 8, 12, 16, 24, 32}
	max_mut_ck := max(i32(1), num_ckpts - 2)
	trans_buf: [NAV_PLAN_MAX_LEN]i32
	bb := &n.best_plan_buf
	cb := &n.cand_plan_buf
	mut_iters := i32(0)
	for best_valid && mut_iters < 220 && steps_spent + 16 <= order.step_budget {
		if order.hard_stop_fuel > 0 && lib.instructions_left() <= order.hard_stop_fuel do break
		mut_iters += 1
		tape_mode, win_lo, win_hi, ck: i32
		fill_btn: game.Buttons
		plan_lim := min(bb.len, horizon)
		if plan_lim >= 16 && rng_int(&b.rng, 10) < 3 {
			tape_mode = 1 if rng_int(&b.rng, 2) == 0 else 2
			if tape_mode == 2 {
				tc: i32 = 0
				for k in i32(1) ..< plan_lim {
					if bb.btns[k] != bb.btns[k - 1] { trans_buf[tc] = k; tc += 1 }
				}
				if tc > 0 {
					bnd := trans_buf[rng_int(&b.rng, tc)]
					delta := 1 + rng_int(&b.rng, 5)
					if rng_int(&b.rng, 2) == 0 do delta = -delta
					nb := clamp(bnd + delta, i32(0), plan_lim - 1)
					if nb != bnd {
						win_lo, win_hi = min(bnd, nb), max(bnd, nb)
						fill_btn = bb.btns[bnd - 1] if delta > 0 else bb.btns[bnd]
						ck = min(win_lo >> 3, num_ckpts - 1)
					} else { tape_mode = 1 }
				} else { tape_mode = 1 }
			}
			if tape_mode == 1 {
				wl := 4 + rng_int(&b.rng, 13)
				win_lo = rng_int(&b.rng, max(i32(1), plan_lim - wl))
				win_hi = min(win_lo + wl, plan_lim)
				ck = min(win_lo >> 3, num_ckpts - 1)
			}
		} else {
			ck = rng_int(&b.rng, min(i32(4), max_mut_ck)) if (mut_iters & 1) == 0 else rng_int(&b.rng, max_mut_ck)
		}
		t0 := ck * 8
		if horizon - t0 < 16 || steps_spent + (horizon - t0) > order.step_budget do continue
		meta := n.best_ckpts[ck]
		if meta.hazard_cost >= 1e5 do continue
		if meta.touched_goal && !order.hold_ground && !grab_escape do continue
		if tape_mode != 0 && meta.touched_goal && grab_escape do continue
		ck_pos := n.best_fast_snaps[ck].body.pos if use_fast else n.best_snaps[ck].soldier.body.pos
		ck_esc := meta.touched_goal && grab_escape
		ck_dir := field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, ck_pos, own_base, true) if ck_esc else field_descent_dir(b, order.field_idx, ck_pos, order.goal_pos, order.carrying_flag)
		ck_roof := nav_roof_px(b, ck_pos)
		ck_floor := nav_floor_px(b, ck_pos, true if ck_esc else order.carrying_flag)
		mut_macro: Nav_Macro = .Pilot_Backflip
		mut_is_pilot := false
		t_end_mut := t0
		if tape_mode == 0 {
			cr := ck_dir.x >= 0
			ck_extra: Nav_Macro
			if has_hazard do ck_extra = .Dodge_Away
			else if utils.length(ck_pos - order.goal_pos) < 95.0 do ck_extra = .Micro_Snap
			else if ck_dir.y > 0.55 do ck_extra = .Run_Right if cr else .Run_Left
			else if is_stuck do ck_extra = .Power_Climb_Left if cr else .Power_Climb_Right
			else do ck_extra = .Skim_Backflip_Left if cr else .Skim_Backflip_Right
			ck_sm_ok := (ck_floor > 34.0 && ck_dir.y > -0.35) when K_SUPERMAN > 0 else (ck_floor > 48.0 && ck_dir.y > -0.12)
			ck_bias0: Nav_Macro = (.Crouch_Roll_Right if cr else .Crouch_Roll_Left) if (bullet_replan || has_hazard) else ((.Superman_Right if cr else .Superman_Left) if ck_sm_ok else ck_extra)
			ck_bias1: Nav_Macro = (.Crouch_Hold if (mut_iters & 2) == 0 else .Dodge_Up_Jet) if (bullet_replan || has_hazard) else ((.Superman_Right if cr else .Superman_Left) if (K_SUPERMAN > 0 && ck_floor > 24.0) else (.Dodge_Up_Jet if has_hazard else (.Backflip_Right if cr else .Backflip_Left)))
			ck_pool := [16]Nav_Macro{
				.Pilot_Backflip, .Pilot_Skim, .Pilot_BHop, .Pilot_Climb_Jet if ck_dir.y < -0.15 else .Pilot_Run_Drop,
				.Backflip_Right if cr else .Backflip_Left, .Skim_Backflip_Right if cr else .Skim_Backflip_Left,
				.Jet_Backflip_Right if cr else .Jet_Backflip_Left, .Backflip_Delay_Right if cr else .Backflip_Delay_Left,
				.BHop_Right if cr else .BHop_Left, .Power_Climb_Right if cr else .Power_Climb_Left,
				.Vault_Jump_Right if cr else .Vault_Jump_Left, .Jump_Jet_Right if cr else .Jump_Jet_Left,
				.Hover_Jet_Right if cr else .Hover_Jet_Left, .Run_Right if cr else .Run_Left,
				ck_bias0, ck_bias1,
			}
			mut_macro = ck_pool[rng_int(&b.rng, i32(len(ck_pool)))]
			mut_is_pilot = is_pilot_macro(mut_macro) || mut_macro == .Superman_Left || mut_macro == .Superman_Right
			dur := DUR_CHOICES[rng_int(&b.rng, 6)]
			if mut_macro == .Vault_Jump_Left || mut_macro == .Vault_Jump_Right || mut_macro == .Power_Climb_Left || mut_macro == .Power_Climb_Right {
				if dur < 18 do dur = 18
			}
			t_end_mut = min(t0 + dur, horizon)
		}
		for i in i32(0) ..< t0 {
			cb.btns[i], cb.aims[i], cb.aim_locks[i], cb.aim_stricts[i], cb.exp_pos[i] = bb.btns[i], bb.aims[i], bb.aim_locks[i], bb.aim_stricts[i], bb.exp_pos[i]
		}
		if t0 > 0 { cb.tick0_pos = bb.tick0_pos; cb.tick0_vel = bb.tick0_vel }
		for c in i32(0) ..< ck {
			if use_fast do n.cand_fast_snaps[c] = n.best_fast_snaps[c]
			else do n.cand_snaps[c] = n.best_snaps[c]
			n.cand_ckpts[c] = n.best_ckpts[c]
		}
		if use_fast do fs = n.best_fast_snaps[ck]
		else do lib.sim_restore(sim, slot, &n.best_snaps[ck])
		r := Rollout_Run{
			h_cost = meta.hazard_cost, touched = meta.touched_goal, t_touch = meta.touch_tick,
			cand_len = horizon, cached_dir = ck_dir, cached_roof = ck_roof, cached_floor = ck_floor,
		}
		use_plan_tail := (tape_mode == 0) && (t_end_mut + 6 < bb.len) && !(r.touched && grab_escape) && (rng_int(&b.rng, 3) == 0)
		tail_pilot: Nav_Macro = .Pilot_Skim if (rng_int(&b.rng, 4) == 0 && (!combat_active || order.carrying_flag)) else pilot_cont
		tail_dir_valid := false
		for t in t0 ..< horizon {
			rollout_save_ckpt(&ctx, &fs, t, &r)
			cur_pos := fs.body.pos if use_fast else sim.world.soldiers[slot].body.pos
			cur_legs_id := fs.legs.id if use_fast else sim.world.soldiers[slot].pose.legs.id
			cb.exp_pos[t] = cur_pos
			btns: game.Buttons
			aim: Vec2
			a_lock, a_strict: bool
			if r.touched && grab_escape {
				if t == t0 || t == r.t_touch || (t & 3) == 0 do refresh_cache(&ctx, &r, cur_pos, true)
				btns, aim, a_lock, a_strict = macro_cmd_now(&ctx, &fs, &r, .Pilot_Backflip, t - r.t_touch, t)
			} else if tape_mode != 0 {
				if t < bb.len {
					btns = bb.btns[t]
					if t >= win_lo && t < win_hi {
						if tape_mode == 1 do btns ~= {.Jet}
						else do btns = fill_btn
					}
					aim, a_lock, a_strict = bb.aims[t], bb.aim_locks[t], bb.aim_stricts[t]
					if combat_active && t < 16 && !a_strict { aim = hint.combat_aim; a_lock = false }
				} else {
					if !tail_dir_valid || (t & 3) == 0 { refresh_cache(&ctx, &r, cur_pos, false); tail_dir_valid = true }
					btns, aim, a_lock, a_strict = macro_cmd_now(&ctx, &fs, &r, tail_pilot, t - bb.len, t)
				}
			} else if t < t_end_mut {
				if mut_is_pilot && t > t0 && (t & 3) == 0 do refresh_cache(&ctx, &r, cur_pos, false)
				btns, aim, a_lock, a_strict = macro_cmd_now(&ctx, &fs, &r, mut_macro, t - t0, t)
			} else {
				replayed := false
				if use_plan_tail && t < bb.len {
					if !bb.aim_stricts[t] || cur_legs_id == .Jump_Side || cur_legs_id == .Roll_Back {
						btns, aim, a_lock, a_strict = bb.btns[t], bb.aims[t], bb.aim_locks[t], bb.aim_stricts[t]
						if combat_active && t < 16 && !a_strict { aim = hint.combat_aim; a_lock = false }
						replayed = true
					} else { use_plan_tail = false }
				}
				if !replayed {
					if !tail_dir_valid || (t & 3) == 0 { refresh_cache(&ctx, &r, cur_pos, false); tail_dir_valid = true }
					btns, aim, a_lock, a_strict = macro_cmd_now(&ctx, &fs, &r, tail_pilot, t - t_end_mut, t)
				}
			}
			if !rollout_step(&ctx, &fs, &r, t, btns, aim, a_lock, a_strict, &steps_spent) do break
		}
		rollout_finish(&ctx, &fs, &r, base_esc_ticks, 0.0, &best_score, &best_valid, &best_hurt)
	}
	if !best_valid {
		p.len = 0
		plan.steps_spent = steps_spent
		return plan
	}
	bb.age = 1
	bb.goal_pos = order.goal_pos
	bb.field_idx = order.field_idx
	bb.life = me.vitals.life
	bb.last_pos = p.last_pos
	bb.stuck_ticks = p.stuck_ticks
	p^ = bb^
	return Move_Plan{
		buttons = bb.btns[0], aim_lock = bb.aim_locks[0], aim_lock_strict = bb.aim_stricts[0],
		locked_aim = bb.aims[0], next_pos = bb.tick0_pos, next_vel = bb.tick0_vel,
		steps_spent = steps_spent, expected_hurt = best_hurt,
	}
}
