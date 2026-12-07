package bot

import "core:math"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

@(private = "file")
FAST_FINE_CELL :: f32(8.0)

@(private = "file")
FAST_FINE_INV :: f32(1.0 / 8.0)

Fast_Anim_Info :: struct {
	speed:       i16,
	frame_count: i16,
	loops:       bool,
}

Fast_Poly :: struct {
	v0, v1, v2:                         Vec2,
	n0, n1, n2:                         Vec2,
	min_x, min_y, max_x, max_y:         f32,
	r_min_x, r_min_y, r_max_x, r_max_y: f32,
	bounciness:                         f32,
	type:                               res.Polygon_Type,
}

Fast_Map :: struct {
	built:            bool,
	pm:               ^res.Poly_Map,
	sector_size_inv:  f32,
	sector_reach:     int,
	inner_bound:      f32,
	bound:            f32,
	jet_fuel:         i32,
	has_background:   bool,
	has_flag_polys:   bool,
	has_team_polys:   bool,
	anims_meta:       [res.Animation_Id]Fast_Anim_Info,
	fpolys:           []Fast_Poly,

	// Fine 8x8 px grid covering [-bound - 32 .. +bound + 32]
	g_min_x, g_min_y: f32,
	g_cols, g_rows:   i32,

	// Point-query bins (ordered identically to sector_polygons)
	pt_off:           [2][]u32,
	pt_polys:         [2][]u16,

	// Radius-3 / Vertex-3 bins (expanded by r_pad >= 3.05 px)
	rad_off:          [2][]u32,
	rad_polys:        [2][]u16,

	// Bullet-stopping zero-length ray bins
	ray_off:          []u32,
	ray_polys:        []u16,

	// 2-tier per-8x8-cell air_safe mask:
	// 1 => empty rad_off in dx in -2..=2, dy in -3..=2 (safe for |vx|,|vy| <= 8.0)
	// 2 => empty rad_off in dx in -3..=3, dy in -4..=3 (safe for |vx|,|vy| <= 11.5)
	air_safe:         [2][]u8,
}

fast_sim_can_use :: #force_inline proc(s: ^game.Soldier) -> bool {
	return !s.carrying.parachuting
}

fast_enemy_can_use :: proc(b: ^Bots, s: ^game.Soldier) -> bool {
	return b.nav.fast_map.built && !s.carrying.parachuting && !b.nav.fast_map.has_team_polys
}

fast_enemy_step :: proc(b: ^Bots, g: ^game.Game, fs: ^Fast_State, cmd_buttons: game.Buttons, cmd_aim: Vec2) {
	_ = g
	fast_sim_step(&b.nav.fast_map, fs, cmd_buttons, cmd_aim)
}

fast_map_free :: proc(fm: ^Fast_Map) {
	if fm.fpolys != nil do delete(fm.fpolys)
	for c in 0 ..< 2 {
		if fm.pt_off[c] != nil && (c == 0 || fm.has_flag_polys) do delete(fm.pt_off[c])
		if fm.pt_polys[c] != nil && (c == 0 || fm.has_flag_polys) do delete(fm.pt_polys[c])
		if fm.rad_off[c] != nil && (c == 0 || fm.has_flag_polys) do delete(fm.rad_off[c])
		if fm.rad_polys[c] != nil && (c == 0 || fm.has_flag_polys) do delete(fm.rad_polys[c])
		if fm.air_safe[c] != nil && (c == 0 || fm.has_flag_polys) do delete(fm.air_safe[c])
	}
	if fm.ray_off != nil do delete(fm.ray_off)
	if fm.ray_polys != nil do delete(fm.ray_polys)
	fm^ = {}
}

@(private = "file")
stops_default_bullet_ray :: proc(type: res.Polygon_Type) -> bool {
	#partial switch type {
	case .Red_Bullets, .Blue_Bullets, .Yellow_Bullets, .Green_Bullets,
	     .Red_Player, .Blue_Player, .Yellow_Player, .Green_Player,
	     .Only_Flaggers, .Not_Flaggers, .Non_Flagger_Collides,
	     .Only_Player, .Doesnt, .Background, .Background_Transition:
		return false
	}
	return true
}

@(private = "file")
fast_pt_seg_d2 :: proc(p, a, b: Vec2) -> f32 {
	ab := b - a
	l2 := ab.x * ab.x + ab.y * ab.y
	if l2 < 1e-6 {
		d := p - a
		return d.x * d.x + d.y * d.y
	}
	t := clamp(((p.x - a.x) * ab.x + (p.y - a.y) * ab.y) / l2, 0.0, 1.0)
	dx := p.x - (a.x + ab.x * t)
	dy := p.y - (a.y + ab.y * t)
	return dx * dx + dy * dy
}

@(private = "file")
fast_pt_fpoly_d2 :: proc(p: Vec2, fp: ^Fast_Poly) -> f32 {
	if fast_pt_in_fpoly(p, fp) do return 0.0
	return min(fast_pt_seg_d2(p, fp.v0, fp.v1), min(fast_pt_seg_d2(p, fp.v1, fp.v2), fast_pt_seg_d2(p, fp.v2, fp.v0)))
}

@(private = "file")
fast_collides_type :: proc(type: res.Polygon_Type, team: res.Team, carry: bool) -> bool {
	if type == .Only_Flaggers do return carry
	if type == .Not_Flaggers do return !carry
	if type == .Doesnt || type == .Only_Bullets do return false
	return res.object_collides(type, team)
}

fast_map_build :: proc(fm: ^Fast_Map, pm: ^res.Poly_Map, anims: ^res.Animations, team: res.Team) {
	fast_map_free(fm)

	fm.pm = pm
	fm.sector_size_inv = 1.0 / f32(pm.sector_size)
	fm.sector_reach = int(pm.sector_reach)
	fm.inner_bound = (f32(pm.sector_reach) - 0.501) * f32(pm.sector_size)
	fm.bound = f32(pm.sector_reach * pm.sector_size - 50)
	fm.jet_fuel = pm.jet_fuel

	for id in res.Animation_Id {
		a := &anims[id]
		fm.anims_meta[id] = {
			speed       = i16(a.speed),
			frame_count = i16(a.frame_count),
			loops       = a.loops,
		}
	}

	np := len(pm.polygons)
	fm.fpolys = make([]Fast_Poly, np)
	for &p, i in pm.polygons {
		if p.type == .Background || p.type == .Background_Transition do fm.has_background = true
		if p.type == .Only_Flaggers || p.type == .Not_Flaggers do fm.has_flag_polys = true
		if p.type == .Red_Player || p.type == .Blue_Player || p.type == .Yellow_Player || p.type == .Green_Player {
			fm.has_team_polys = true
		}
		v := p.vertices
		min_x := min(v[0].x, min(v[1].x, v[2].x))
		max_x := max(v[0].x, max(v[1].x, v[2].x))
		min_y := min(v[0].y, min(v[1].y, v[2].y))
		max_y := max(v[0].y, max(v[1].y, v[2].y))
		max_n := f32(1.0)
		for k in 0 ..< 3 {
			nl := utils.length(p.normals[k])
			if nl > max_n do max_n = nl
		}
		pad := max_n * 3.0 + 0.05
		fm.fpolys[i] = {
			v0 = v[0], v1 = v[1], v2 = v[2],
			n0 = p.normals[0], n1 = p.normals[1], n2 = p.normals[2],
			min_x = min_x - 0.01, min_y = min_y - 0.01,
			max_x = max_x + 0.01, max_y = max_y + 0.01,
			r_min_x = min_x - pad, r_min_y = min_y - pad,
			r_max_x = max_x + pad, r_max_y = max_y + pad,
			bounciness = p.bounciness,
			type = p.type,
		}
	}

	ext := fm.bound + 32.0
	fm.g_min_x = -ext
	fm.g_min_y = -ext
	cols := max(i32(math.ceil((2.0 * ext) * FAST_FINE_INV)), 8)
	rows := cols
	fm.g_cols = cols
	fm.g_rows = rows
	ncells := int(cols * rows)

	seen := make([]i32, np)
	defer delete(seen)
	for i in 0 ..< np do seen[i] = -1
	stamp: i32 = 0
	reach := fm.sector_reach

	variants := 2 if fm.has_flag_polys else 1
	tmp_list: [128]u16
	for c in 0 ..< variants {
		carry := c == 1
		fm.pt_off[c] = make([]u32, ncells + 1)
		fm.rad_off[c] = make([]u32, ncells + 1)
		pt_total, rad_total: u32

		for pass in 0 ..< 2 {
			if pass == 1 {
				fm.pt_off[c][ncells] = pt_total
				fm.rad_off[c][ncells] = rad_total
				fm.pt_polys[c] = make([]u16, pt_total)
				fm.rad_polys[c] = make([]u16, rad_total)
				pt_total = 0
				rad_total = 0
			}
			for cell in 0 ..< ncells {
				gx, gy := cell % int(cols), cell / int(cols)
				x0 := fm.g_min_x + f32(gx) * FAST_FINE_CELL
				y0 := fm.g_min_y + f32(gy) * FAST_FINE_CELL
				x1, y1 := x0 + FAST_FINE_CELL, y0 + FAST_FINE_CELL
				if pass == 0 {
					fm.pt_off[c][cell] = pt_total
					fm.rad_off[c][cell] = rad_total
				}
				sx0 := utils.round_half_even(x0 * fm.sector_size_inv)
				sx1 := utils.round_half_even(x1 * fm.sector_size_inv)
				sy0 := utils.round_half_even(y0 * fm.sector_size_inv)
				sy1 := utils.round_half_even(y1 * fm.sector_size_inv)
				c_pt := Vec2{x0 + 4.0, y0 + 4.0}
				stamp += 1
				tn := 0
				for sx in sx0 ..= sx1 {
					if sx <= -reach || sx >= reach do continue
					for sy in sy0 ..= sy1 {
						if sy <= -reach || sy >= reach do continue
						for idx in res.sector_polygons(pm, sx, sy) {
							if seen[idx] == stamp do continue
							seen[idx] = stamp
							fp := &fm.fpolys[idx]
							if !fast_collides_type(fp.type, team, carry) do continue
							if x1 >= fp.r_min_x && x0 <= fp.r_max_x && y1 >= fp.r_min_y && y0 <= fp.r_max_y {
								r_lim := 5.72 + (fp.r_max_x - fp.max_x)
								d2 := fast_pt_fpoly_d2(c_pt, fp)
								if d2 <= r_lim * r_lim && tn < 128 {
									if pass == 0 {
										tn += 1
										rad_total += 1
										if d2 <= 5.72 * 5.72 do pt_total += 1
									} else {
										j := tn
										for j > 0 && tmp_list[j - 1] > idx {
											tmp_list[j] = tmp_list[j - 1]
											j -= 1
										}
										tmp_list[j] = idx
										tn += 1
									}
								}
							}
						}
					}
				}
				if pass == 1 {
					for k in 0 ..< tn {
						idx := tmp_list[k]
						fm.rad_polys[c][rad_total] = idx
						rad_total += 1
						if fast_pt_fpoly_d2(c_pt, &fm.fpolys[idx]) <= 5.72 * 5.72 {
							fm.pt_polys[c][pt_total] = idx
							pt_total += 1
						}
					}
				}
			}
		}

		// Pass 3: 2-tier air_safe[c] (1 = |v|<=8.0, 2 = |v|<=11.5)
		fm.air_safe[c] = make([]u8, ncells)
		for gy in i32(3) ..< rows - 2 {
			for gx in i32(2) ..< cols - 2 {
				cx_w := fm.g_min_x + (f32(gx) + 0.5) * FAST_FINE_CELL
				cy_w := fm.g_min_y + (f32(gy) + 0.5) * FAST_FINE_CELL
				if abs(cx_w) > fm.inner_bound - 20.0 || abs(cy_w) > fm.inner_bound - 24.0 do continue
				clear_8 := true
				for dy in i32(-3) ..= i32(2) {
					roff := (gy + dy) * cols
					for dx in i32(-2) ..= i32(2) {
						nb := roff + (gx + dx)
						if fm.rad_off[c][nb] != fm.rad_off[c][nb + 1] {
							clear_8 = false
							break
						}
					}
					if !clear_8 do break
				}
				if !clear_8 do continue
				tier := u8(1)
				if gy >= 4 && gy < rows - 3 && gx >= 3 && gx < cols - 3 &&
				   abs(cx_w) <= fm.inner_bound - 24.0 && abs(cy_w) <= fm.inner_bound - 28.0 {
					clear_11 := true
					for dy in i32(-4) ..= i32(3) {
						roff := (gy + dy) * cols
						if dy == -4 || dy == 3 {
							for dx in i32(-3) ..= i32(3) {
								nb := roff + (gx + dx)
								if fm.rad_off[c][nb] != fm.rad_off[c][nb + 1] {
									clear_11 = false
									break
								}
							}
						} else {
							nb_l := roff + (gx - 3)
							nb_r := roff + (gx + 3)
							if fm.rad_off[c][nb_l] != fm.rad_off[c][nb_l + 1] ||
							   fm.rad_off[c][nb_r] != fm.rad_off[c][nb_r + 1] {
								clear_11 = false
							}
						}
						if !clear_11 do break
					}
					if clear_11 do tier = 2
				}
				fm.air_safe[c][gy * cols + gx] = tier
			}
		}
	}
	if !fm.has_flag_polys {
		fm.pt_off[1] = fm.pt_off[0]
		fm.pt_polys[1] = fm.pt_polys[0]
		fm.rad_off[1] = fm.rad_off[0]
		fm.rad_polys[1] = fm.rad_polys[0]
		fm.air_safe[1] = fm.air_safe[0]
	}

	fm.ray_off = make([]u32, ncells + 1)
	rtot: u32
	for pass in 0 ..< 2 {
		if pass == 1 {
			fm.ray_off[ncells] = rtot
			fm.ray_polys = make([]u16, rtot)
			rtot = 0
		}
		for cell in 0 ..< ncells {
			gx, gy := cell % int(cols), cell / int(cols)
			x0 := fm.g_min_x + f32(gx) * FAST_FINE_CELL
			y0 := fm.g_min_y + f32(gy) * FAST_FINE_CELL
			x1, y1 := x0 + FAST_FINE_CELL, y0 + FAST_FINE_CELL
			if pass == 0 do fm.ray_off[cell] = rtot
			sx0 := max(utils.round_half_even(x0 * fm.sector_size_inv), -reach)
			sx1 := min(utils.round_half_even(x1 * fm.sector_size_inv), reach)
			sy0 := max(utils.round_half_even(y0 * fm.sector_size_inv), -reach)
			sy1 := min(utils.round_half_even(y1 * fm.sector_size_inv), reach)
			stamp += 1
			for sx in sx0 ..= sx1 {
				for sy in sy0 ..= sy1 {
					for idx in res.sector_polygons(pm, sx, sy) {
						if seen[idx] == stamp do continue
						seen[idx] = stamp
						fp := &fm.fpolys[idx]
						if !stops_default_bullet_ray(fp.type) do continue
						if x1 >= fp.min_x && x0 <= fp.max_x && y1 >= fp.min_y && y0 <= fp.max_y {
							if pass == 1 do fm.ray_polys[rtot] = idx
							rtot += 1
						}
					}
				}
			}
		}
	}

	fm.built = true
}

fast_state_load :: proc(fs: ^Fast_State, w: ^game.World, id: game.Soldier_Id) {
	s := &w.soldiers[id]
	carry := s.carrying.held != nil
	is_flag := false
	if held, ok := s.carrying.held.?; ok {
		is_flag = game.thing_is_flag(w.things[held].kind)
	}
	fs^ = {
		body             = s.body,
		buttons          = s.controls.buttons,
		aim              = s.controls.aim,
		stance           = s.controls.stance,
		was_running_left = s.controls.was_running_left,
		was_jumping      = s.controls.was_jumping,
		legs             = s.pose.legs,
		body_anim        = s.pose.body,
		carrying_flag    = carry,
		is_flag_thing    = is_flag,
		cease_fire       = s.vitals.cease_fire,
		health           = s.vitals.health,
		hurt             = 0,
		died             = false,
		lost             = false,
		tick             = w.tick,
		rng              = w.rng,
		gravity          = w.gravity,
		frozen           = w.rules.frozen,
	}
}

@(private = "file")
fast_round_even :: #force_inline proc(x: f32) -> int {
	w := math.floor(x)
	f := x - w
	i := int(w)
	if f > 0.5 do return i + 1
	if f < 0.5 do return i
	return i if (i & 1) == 0 else i + 1
}

@(private = "file")
fast_pt_in_fpoly :: #force_inline proc(p: Vec2, fp: ^Fast_Poly) -> bool {
	a, b, c := fp.v0, fp.v1, fp.v2
	ap := p - a
	side_ab := (b.x - a.x) * ap.y - (b.y - a.y) * ap.x > 0
	side_ac := (c.x - a.x) * ap.y - (c.y - a.y) * ap.x > 0
	if side_ac == side_ab do return false
	side_bc := (c.x - b.x) * (p.y - b.y) - (c.y - b.y) * (p.x - b.x) > 0
	return side_bc == side_ab
}

@(private = "file")
fast_pt_in_fpoly_edges :: #force_inline proc(p: Vec2, fp: ^Fast_Poly) -> bool {
	if fp.n0.x * (p.x - fp.v0.x) + fp.n0.y * (p.y - fp.v0.y) < 0 do return false
	if fp.n1.x * (p.x - fp.v1.x) + fp.n1.y * (p.y - fp.v1.y) < 0 do return false
	if fp.n2.x * (p.x - fp.v2.x) + fp.n2.y * (p.y - fp.v2.y) < 0 do return false
	return true
}

@(private = "file")
fast_legs_switch :: #force_inline proc(meta: ^[res.Animation_Id]Fast_Anim_Info, legs: ^res.Animation_State, id: res.Animation_Id, frame: i32 = 1) #no_bounds_check {
	if legs.id == .Prone || legs.id == .Prone_Move do return
	if legs.id != id {
		legs^ = {id = id, frame = frame, speed = i32(meta[id].speed)}
	}
}

@(private = "file")
fast_anim_switch :: #force_inline proc(meta: ^[res.Animation_Id]Fast_Anim_Info, st: ^res.Animation_State, id: res.Animation_Id, frame: i32 = 1) #no_bounds_check {
	if st.id != id {
		st^ = {id = id, frame = frame, speed = i32(meta[id].speed)}
	}
}

@(private = "file")
fast_anim_start :: #force_inline proc(meta: ^[res.Animation_Id]Fast_Anim_Info, st: ^res.Animation_State, id: res.Animation_Id, frame: i32 = 1) #no_bounds_check {
	st^ = {id = id, frame = frame, speed = i32(meta[id].speed)}
}

@(private = "file")
fast_anim_advance :: #force_inline proc(meta: ^[res.Animation_Id]Fast_Anim_Info, st: ^res.Animation_State) #no_bounds_check {
	st.count += 1
	if st.count != st.speed do return
	st.count = 0
	st.frame += 1
	info := &meta[st.id]
	fc := i32(info.frame_count)
	if st.frame > fc {
		st.frame = 1 if info.loops else fc
	}
}

@(private = "file")
fast_point_stops_ray :: #force_inline proc(fm: ^Fast_Map, p: Vec2) -> bool #no_bounds_check {
	gx := i32(math.floor((p.x - fm.g_min_x) * FAST_FINE_INV))
	gy := i32(math.floor((p.y - fm.g_min_y) * FAST_FINE_INV))
	if gx < 0 || gx >= fm.g_cols || gy < 0 || gy >= fm.g_rows do return false
	cell := gy * fm.g_cols + gx
	k0 := fm.ray_off[cell]
	k1 := fm.ray_off[cell + 1]
	if k0 == k1 do return false
	if abs(p.x) >= fm.inner_bound || abs(p.y) >= fm.inner_bound {
		sx := fast_round_even(p.x * fm.sector_size_inv)
		sy := fast_round_even(p.y * fm.sector_size_inv)
		if abs(sx) > fm.sector_reach || abs(sy) > fm.sector_reach do return false
	}
	for k in k0 ..< k1 {
		poly_idx := fm.ray_polys[k]
		fp := &fm.fpolys[poly_idx]
		if p.x < fp.min_x || p.x > fp.max_x || p.y < fp.min_y || p.y > fp.max_y do continue
		if fast_pt_in_fpoly(p, fp) do return true
	}
	return false
}

@(private = "file")
fast_touch_polygon :: proc(fs: ^Fast_State, type: res.Polygon_Type) {
	#partial switch type {
	case .Deadly:
		fs.hurt += 50.0 + fs.health
		if fs.health - fs.hurt <= 0 do fs.died = true
	case .Bloody_Deadly:
		fs.hurt += 450.0 + fs.health
		if fs.health - fs.hurt <= 0 do fs.died = true
	case .Hurts, .Lava:
		if game.rng_below(&fs.rng, 10) == 0 {
			fs.hurt += 5.0
			if fs.health - fs.hurt <= 0 do fs.died = true
		}
		if fs.health < 1 {
			fs.hurt += 10.0
			if fs.health - fs.hurt <= 0 do fs.died = true
		}
		if type == .Lava {
			_ = game.rng_below(&fs.rng, 3)
		}
	case .Regenerates:
		if fs.health < game.DEFAULT_HEALTH && fs.tick % 12 == 0 {
			fs.hurt -= 2.0
		}
	case .Explodes:
		fs.hurt += 4000.0
		fs.died = true
	case .Hurts_Flaggers:
		if fs.is_flag_thing && game.rng_below(&fs.rng, 10) == 0 {
			fs.hurt += 10.0
			if fs.health - fs.hurt <= 0 do fs.died = true
		}
		if fs.health < 1 {
			fs.hurt += 10.0
			if fs.health - fs.hurt <= 0 do fs.died = true
		}
	}
}

@(private = "file")
fast_ground_friction :: #force_inline proc(fs: ^Fast_State, ptype: res.Polygon_Type, normal: Vec2) {
	body := &fs.body
	legs := fs.legs
	#partial switch legs.id {
	case .Stand, .Crouch, .Prone, .Prone_Move, .Get_Up, .Fall, .Mercy, .Mercy2, .Own, .Yeah:
		if body.velocity.x < game.SLIDE_LIMIT && body.velocity.x > -game.SLIDE_LIMIT && normal.y > game.SLIDE_LIMIT {
			body.pos = body.old_pos
			body.forces.y -= fs.gravity
		}
		if normal.y > game.SLIDE_LIMIT && ptype != .Ice && ptype != .Bouncy {
			#partial switch legs.id {
			case .Stand, .Fall, .Crouch:
				body.velocity = {}
				body.forces.x -= body.velocity.x
			case .Prone:
				if legs.frame > 24 {
					moving := .Crouch in fs.buttons && (.Left in fs.buttons || .Right in fs.buttons)
					if !moving {
						body.velocity = {}
						body.forces.x -= body.velocity.x
					}
				} else {
					body.velocity *= game.SURFACE_COEFFICIENT
				}
			case .Get_Up:
				body.velocity *= game.SURFACE_COEFFICIENT
			case .Prone_Move:
				body.velocity = {}
			}
		}
	case .Crouch_Run, .Crouch_Run_Back:
		body.velocity *= game.CROUCH_RUN_SURFACE_COEFFICIENT
	case:
		body.velocity *= game.SURFACE_COEFFICIENT
	}
}

@(private = "file")
fast_check_point :: #force_inline proc(fm: ^Fast_Map, fs: ^Fast_State, at: Vec2, is_feet: bool) -> bool #no_bounds_check {
	body := &fs.body
	pos := at + body.velocity
	gx := i32(math.floor((pos.x - fm.g_min_x) * FAST_FINE_INV))
	gy := i32(math.floor((pos.y - fm.g_min_y) * FAST_FINE_INV))
	if gx < 0 || gx >= fm.g_cols || gy < 0 || gy >= fm.g_rows do return false
	c := 1 if fs.carrying_flag else 0
	cell := gy * fm.g_cols + gx
	k0 := fm.pt_off[c][cell]
	k1 := fm.pt_off[c][cell + 1]
	if k0 == k1 && !(fm.has_background && body.background.in_transition) do return false

	if abs(pos.x) >= fm.inner_bound || abs(pos.y) >= fm.inner_bound {
		sx := fast_round_even(pos.x * fm.sector_size_inv)
		sy := fast_round_even(pos.y * fm.sector_size_inv)
		if sx <= -fm.sector_reach || sx >= fm.sector_reach || sy <= -fm.sector_reach || sy >= fm.sector_reach do return false
	}

	if fm.has_background && body.background.in_transition {
		if len(res.polygons_near(fm.pm, pos)) == 0 do return false
		game.background_test_big_polygon(fm.pm, &body.background, pos)
	}
	for k in k0 ..< k1 {
		index := fm.pt_polys[c][k]
		fp := &fm.fpolys[index]
		if pos.x < fp.min_x || pos.x > fp.max_x || pos.y < fp.min_y || pos.y > fp.max_y do continue
		if !fast_pt_in_fpoly(pos, fp) do continue
		if fm.has_background && game.background_test(fm.pm, &body.background, int(index)) do continue

		if fp.type >= .Deadly do fast_touch_polygon(fs, fp.type)

		normal, distance, _ := res.closest_edge(&fm.pm.polygons[index], pos)
		push := normal * distance
		speed := utils.length(body.velocity)
		if utils.length(push) > speed do push = utils.normalize(push) * speed

		if is_feet || body.velocity.y < 0 || body.velocity.x > game.SLIDE_LIMIT || body.velocity.x < -game.SLIDE_LIMIT {
			body.old_pos = body.pos
			body.pos -= push
			if fp.type == .Bouncy {
				push = utils.normalize(push) * (fp.bounciness * speed)
			}
			body.velocity -= push
		}
		if is_feet do fast_ground_friction(fs, fp.type, normal)
		return true
	}
	return false
}

@(private = "file")
fast_check_radius :: #force_inline proc(fm: ^Fast_Map, fs: ^Fast_State, at: Vec2, has_collided: bool) -> bool #no_bounds_check {
	body := &fs.body
	pos := at + Vec2{0, -3}
	vel := body.velocity
	p_end := pos + vel
	min_x := min(pos.x, p_end.x) - 0.001
	max_x := max(pos.x, p_end.x) + 0.001
	min_y := min(pos.y, p_end.y) - 0.001
	max_y := max(pos.y, p_end.y) + 0.001
	gx0 := i32(math.floor((min_x - fm.g_min_x) * FAST_FINE_INV))
	gx1 := i32(math.floor((max_x - fm.g_min_x) * FAST_FINE_INV))
	gy0 := i32(math.floor((min_y - fm.g_min_y) * FAST_FINE_INV))
	gy1 := i32(math.floor((max_y - fm.g_min_y) * FAST_FINE_INV))
	c := 1 if fs.carrying_flag else 0
	if gx1 - gx0 <= 1 && gy1 - gy0 <= 1 && gx0 >= 0 && gx1 < fm.g_cols && gy0 >= 0 && gy1 < fm.g_rows {
		all_empty := true
		for gy in gy0 ..= gy1 {
			row := gy * fm.g_cols
			for gx in gx0 ..= gx1 {
				ci := row + gx
				if fm.rad_off[c][ci] != fm.rad_off[c][ci + 1] {
					all_empty = false
					break
				}
			}
			if !all_empty do break
		}
		if all_empty do return false
	}

	steps := int(utils.length(vel))
	if steps == 0 do steps = 1
	step := vel * (1.0 / f32(steps))

	last_cell := i32(-1)
	k0, k1: u32 = 0, 0
	for _ in 0 ..< steps {
		pos += step
		gx := i32(math.floor((pos.x - fm.g_min_x) * FAST_FINE_INV))
		gy := i32(math.floor((pos.y - fm.g_min_y) * FAST_FINE_INV))
		if gx < 0 || gx >= fm.g_cols || gy < 0 || gy >= fm.g_rows do continue
		if abs(pos.x) >= fm.inner_bound || abs(pos.y) >= fm.inner_bound {
			sx := fast_round_even(pos.x * fm.sector_size_inv)
			sy := fast_round_even(pos.y * fm.sector_size_inv)
			if sx <= -fm.sector_reach || sx >= fm.sector_reach || sy <= -fm.sector_reach || sy >= fm.sector_reach do continue
		}
		cell := gy * fm.g_cols + gx
		if cell != last_cell {
			last_cell = cell
			k0 = fm.rad_off[c][cell]
			k1 = fm.rad_off[c][cell + 1]
		}
		for k in k0 ..< k1 {
			index := fm.rad_polys[c][k]
			fp := &fm.fpolys[index]
			if pos.x < fp.r_min_x || pos.x > fp.r_max_x || pos.y < fp.r_min_y || pos.y > fp.r_max_y do continue
			for e in 0 ..< 3 {
				norm := fp.n0 if e == 0 else (fp.n1 if e == 1 else fp.n2)
				probe := pos - norm * game.SOLDIER_COLLISION_RADIUS
				if !fast_pt_in_fpoly_edges(probe, fp) do continue
				if fm.has_background && game.background_test(fm.pm, &body.background, int(index)) do continue
				if !has_collided && fp.type >= .Deadly do fast_touch_polygon(fs, fp.type)

				polygon := &fm.pm.polygons[index]
				normal, _, edge := res.closest_edge(polygon, pos)
				distance := utils.point_line_distance(polygon.vertices[edge], polygon.vertices[(edge + 1) % 3], probe)
				body.pos = body.old_pos
				body.velocity = body.forces - normal * distance
				return true
			}
		}
	}
	return false
}

@(private = "file")
fast_check_vertices :: #force_inline proc(fm: ^Fast_Map, fs: ^Fast_State, pos: Vec2, has_collided: bool) -> bool #no_bounds_check {
	gx := i32(math.floor((pos.x - fm.g_min_x) * FAST_FINE_INV))
	gy := i32(math.floor((pos.y - fm.g_min_y) * FAST_FINE_INV))
	if gx < 0 || gx >= fm.g_cols || gy < 0 || gy >= fm.g_rows do return false
	c := 1 if fs.carrying_flag else 0
	cell := gy * fm.g_cols + gx
	k0 := fm.rad_off[c][cell]
	k1 := fm.rad_off[c][cell + 1]
	if k0 == k1 do return false
	if abs(pos.x) >= fm.inner_bound || abs(pos.y) >= fm.inner_bound {
		sx := fast_round_even(pos.x * fm.sector_size_inv)
		sy := fast_round_even(pos.y * fm.sector_size_inv)
		if sx <= -fm.sector_reach || sx >= fm.sector_reach || sy <= -fm.sector_reach || sy >= fm.sector_reach do return false
	}
	for k in k0 ..< k1 {
		index := fm.rad_polys[c][k]
		fp := &fm.fpolys[index]
		if pos.x < fp.min_x - 3.0 || pos.x > fp.max_x + 3.0 || pos.y < fp.min_y - 3.0 || pos.y > fp.max_y + 3.0 do continue
		for vi in 0 ..< 3 {
			vertex := fp.v0 if vi == 0 else (fp.v1 if vi == 1 else fp.v2)
			d := vertex - pos
			if d.x * d.x + d.y * d.y >= 9.0 do continue
			if fm.has_background && game.background_test(fm.pm, &fs.body.background, int(index)) do continue
			if !has_collided && fp.type >= .Deadly do fast_touch_polygon(fs, fp.type)
			fs.body.pos += utils.normalize(pos - vertex)
			return true
		}
	}
	return false
}

fast_sim_step :: proc(fm: ^Fast_Map, fs: ^Fast_State, cmd_buttons: game.Buttons, cmd_aim: Vec2) #no_bounds_check {
	body := &fs.body
	meta := &fm.anims_meta

	// 1. soldier_integrate
	body.forces.y += fs.gravity
	prev := body.pos
	body.velocity += body.forces
	body.pos += body.velocity
	body.velocity *= game.SOLDIER_DAMPING
	body.old_pos = prev
	body.forces = {}

	if body.next_push.x != 0 || body.next_push.y != 0 {
		body.velocity += body.next_push
		body.next_push = {}
	}

	// 2. controls
	fs.buttons = {} if fs.frozen else cmd_buttons
	if fs.buttons != {} do body.spawn_still = false
	fs.aim = {
		f32(fast_round_even(cmd_aim.x + body.velocity.x)),
		f32(fast_round_even(cmd_aim.y + body.velocity.y)),
	}

	// 3. soldier_control
	if fs.legs.speed < 1 do fs.legs.speed = 1
	if fs.body_anim.speed < 1 do fs.body_anim.speed = 1

	pressed_lr := false
	if .Left in fs.buttons && .Right in fs.buttons {
		pressed_lr = true
		if fs.was_jumping == fs.was_running_left {
			fs.buttons -= {.Right}
		} else {
			fs.buttons -= {.Left}
		}
	} else {
		fs.was_running_left = .Left in fs.buttons
		fs.was_jumping = .Jump in fs.buttons
	}
	in_left := .Left in fs.buttons
	in_right := .Right in fs.buttons
	in_up := .Jump in fs.buttons
	in_down := .Crouch in fs.buttons
	in_jet := .Jet in fs.buttons
	in_prone := .Prone in fs.buttons

	dir := body.direction
	against_sj := fs.legs.id == .Jump_Side && ((dir == -1 && in_right) || (dir == 1 && in_left) || pressed_lr)
	if in_jet && (against_sj || (fs.legs.id == .Roll_Back && in_up)) {
		fast_anim_switch(meta, &fs.body_anim, .Roll_Back)
		fast_legs_switch(meta, &fs.legs, .Roll_Back)
	} else if in_jet && body.jet_fuel > 0 {
		jf := game.JET_SPEED if fs.gravity > 0.05 else fs.gravity * 2.0
		if body.on_ground {
			body.forces.y = -2.5 * jf
		} else if fs.stance != .Prone {
			body.forces.y -= jf
		} else {
			body.forces.x += f32(dir) * jf / 2.0
		}
		if fs.legs.id != .Get_Up && fs.body_anim.id != .Roll && fs.body_anim.id != .Roll_Back {
			fast_legs_switch(meta, &fs.legs, .Fall)
		}
		body.jet_fuel -= 1
		if body.jet_fuel == 1 do body.jet_fuel = 0
	}

	if in_prone || fs.stance == .Prone || fs.legs.id == .Get_Up || fs.legs.id == .Prone || fs.legs.id == .Prone_Move {
		busy := fs.body_anim.id == .Reload || fs.body_anim.id == .Change || fs.body_anim.id == .Throw_Weapon
		if in_prone && fs.legs.id != .Get_Up && fs.legs.id != .Prone && fs.legs.id != .Prone_Move {
			fast_legs_switch(meta, &fs.legs, .Prone)
			if !busy do fast_anim_switch(meta, &fs.body_anim, .Prone)
			body.old_direction = body.direction
			in_prone = false
		}
		if fs.stance == .Prone && (in_prone || body.direction != body.old_direction) &&
		   ((fs.legs.id == .Prone && fs.legs.frame > 23) || fs.legs.id == .Prone_Move) {
			if fs.legs.id != .Get_Up do fast_anim_start(meta, &fs.legs, .Get_Up, 9)
			if !busy do fast_anim_switch(meta, &fs.body_anim, .Get_Up, 9)
		}
		unprone := false
		if fs.legs.id == .Get_Up && fs.legs.frame > 20 && body.on_ground && in_up {
			if in_left || in_right {
				fast_legs_switch(meta, &fs.legs, .Jump_Side, fs.legs.frame - 20)
			} else {
				fast_legs_switch(meta, &fs.legs, .Jump, fs.legs.frame - 15)
			}
			unprone = true
		} else if fs.legs.id == .Get_Up && fs.legs.frame > 23 {
			if in_left || in_right {
				ra: res.Animation_Id = .Run if (body.direction == 1) == (!in_left) else .Run_Back
				fast_legs_switch(meta, &fs.legs, ra)
			} else if !body.on_ground && in_up {
				fast_legs_switch(meta, &fs.legs, .Run)
			} else {
				fast_legs_switch(meta, &fs.legs, .Stand)
			}
			unprone = true
		}
		if unprone {
			fs.stance = .Stand
			if !busy do fast_anim_switch(meta, &fs.body_anim, .Stand)
		}
	}

	if fs.legs.speed > 1 {
		#partial switch fs.legs.id {
		case .Jump, .Jump_Side, .Roll, .Roll_Back, .Prone, .Run, .Run_Back:
			body.velocity /= f32(fs.legs.speed)
		}
		if fs.legs.speed > 2 && (fs.legs.id == .Prone_Move || fs.legs.id == .Crouch_Run) {
			body.velocity /= f32(fs.legs.speed)
		}
	}

	frozen_pose := false
	#partial switch fs.body_anim.id {
	case .Take_Off, .Piss, .Mercy, .Mercy2, .Victory, .Own, .Breakdown, .Dab, .Yeah:
		frozen_pose = true
	}
	if !frozen_pose {
		sideways := in_left || in_right
		lying := fs.legs.id == .Prone || fs.legs.id == .Prone_Move || (fs.legs.id == .Get_Up && fs.body_anim.id != .Throw && fs.body_anim.id != .Punch)
		switch {
		case fs.body_anim.id == .Roll || fs.body_anim.id == .Roll_Back:
			fdir := f32(body.direction)
			if fs.legs.id == .Roll {
				body.forces.x = fdir * game.ROLL_SPEED if body.on_ground else fdir * 2.0 * game.FLY_SPEED
			} else if fs.legs.id == .Roll_Back {
				body.forces.x = -fdir * game.ROLL_SPEED if body.on_ground else -fdir * 2.0 * game.FLY_SPEED
				if fs.legs.frame > 1 && fs.legs.frame < 8 && in_up {
					body.forces.y -= f32(0.30 * 1.5)
					body.forces.x *= 0.5
					body.velocity.x *= 0.8
				}
			}
		case sideways && in_down:
			if body.on_ground {
				sign: f32 = 1 if in_right else -1
				facing_move := (body.direction == 1) == in_right
				can_roll := fs.legs.id == .Run || fs.legs.id == .Run_Back || fs.legs.id == .Fall || fs.legs.id == .Prone_Move || (fs.legs.id == .Prone && fs.legs.frame >= 24)
				if can_roll {
					if fs.legs.id == .Prone_Move || (fs.legs.id == .Prone && fs.legs.frame == i32(meta[.Prone].frame_count)) {
						fs.stance = .Stand
					}
					roll: res.Animation_Id = .Roll if facing_move else .Roll_Back
					fast_anim_switch(meta, &fs.body_anim, roll)
					fast_anim_start(meta, &fs.legs, roll)
				} else {
					fast_legs_switch(meta, &fs.legs, .Crouch_Run if facing_move else .Crouch_Run_Back)
				}
				if fs.legs.id == .Crouch_Run || fs.legs.id == .Crouch_Run_Back {
					body.forces.x = sign * game.CROUCH_RUN_SPEED
				} else if fs.legs.id == .Roll || fs.legs.id == .Roll_Back {
					body.forces.x = sign * 2.0 * game.CROUCH_RUN_SPEED
				}
			}
		case lying:
			if body.on_ground && ((fs.legs.id == .Prone && fs.legs.frame > 25) || fs.legs.id == .Prone_Move) {
				if sideways {
					if fs.legs.frame < 4 || fs.legs.frame > 14 {
						body.forces.x = -game.PRONE_SPEED if in_left else game.PRONE_SPEED
					}
					fast_legs_switch(meta, &fs.legs, .Prone_Move)
					#partial switch fs.body_anim.id {
					case .Clip_In, .Clip_Out, .Slide_Back, .Reload, .Change, .Throw, .Throw_Weapon:
					case:
						fast_anim_switch(meta, &fs.body_anim, .Prone_Move)
					}
					if fs.legs.id != .Prone_Move do fast_anim_start(meta, &fs.legs, .Prone_Move)
				} else {
					if fs.legs.id != .Prone do fast_anim_start(meta, &fs.legs, .Prone)
					fs.legs.frame = 26
				}
			}
		case sideways && in_up:
			sign: f32 = 1 if in_right else -1
			if body.on_ground {
				#partial switch fs.legs.id {
				case .Run, .Run_Back, .Stand, .Crouch, .Crouch_Run, .Crouch_Run_Back:
					fast_legs_switch(meta, &fs.legs, .Jump_Side)
				}
				if fs.legs.frame == i32(meta[fs.legs.id].frame_count) do fast_legs_switch(meta, &fs.legs, .Run)
			} else if fs.legs.id == .Roll || fs.legs.id == .Roll_Back {
				ra: res.Animation_Id = .Run if (body.direction == 1) == in_right else .Run_Back
				fast_legs_switch(meta, &fs.legs, ra)
			}
			if fs.legs.id == .Jump && fs.legs.frame < 10 do fast_legs_switch(meta, &fs.legs, .Jump_Side)
			if fs.legs.id == .Jump_Side && fs.legs.frame > 3 && fs.legs.frame < 11 {
				body.forces = {sign * game.JUMP_DIRECTION_SPEED, f32(-0.30 / 1.2)}
			}
		case in_up:
			if body.on_ground {
				fast_legs_switch(meta, &fs.legs, .Jump)
				if fs.legs.frame == i32(meta[fs.legs.id].frame_count) do fast_legs_switch(meta, &fs.legs, .Stand)
			}
			if fs.legs.id == .Jump {
				if fs.legs.frame > 8 && fs.legs.frame < 15 do body.forces.y = -game.JUMP_SPEED
				if fs.legs.frame == i32(meta[.Jump].frame_count) do fast_legs_switch(meta, &fs.legs, .Fall)
			}
		case in_down:
			if body.on_ground do fast_legs_switch(meta, &fs.legs, .Crouch)
		case sideways:
			sign: f32 = 1 if in_right else -1
			ra: res.Animation_Id = .Run if (body.direction == 1) == in_right else .Run_Back
			fast_legs_switch(meta, &fs.legs, ra)
			if body.on_ground {
				body.forces = {sign * game.RUN_SPEED, -game.RUN_SPEED_UP}
			} else {
				body.forces.x = sign * game.FLY_SPEED
			}
		case:
			fast_legs_switch(meta, &fs.legs, .Stand if body.on_ground else .Fall)
		}
	}

	if fs.legs.id == .Roll && fs.body_anim.id != .Roll do fast_anim_switch(meta, &fs.body_anim, .Roll)
	if fs.body_anim.id == .Roll && fs.legs.id != .Roll do fast_legs_switch(meta, &fs.legs, .Roll)
	if fs.legs.id == .Roll_Back && fs.body_anim.id != .Roll_Back do fast_anim_switch(meta, &fs.body_anim, .Roll_Back)
	if fs.body_anim.id == .Roll_Back && fs.legs.id != .Roll_Back do fast_legs_switch(meta, &fs.legs, .Roll_Back)

	rolling := fs.body_anim.id == .Roll || fs.body_anim.id == .Roll_Back
	if rolling && fs.legs.frame != fs.body_anim.frame {
		if fs.legs.frame > fs.body_anim.frame {
			fs.body_anim.frame = fs.legs.frame
		} else {
			fs.legs.frame = fs.body_anim.frame
		}
	}
	if rolling && fs.body_anim.frame == i32(meta[fs.body_anim.id].frame_count) {
		bf := !body.on_ground && fs.body_anim.id == .Roll_Back && in_up
		if bf {
			if in_left || in_right {
				ra: res.Animation_Id = .Run if (body.direction == 1) == (!in_left) else .Run_Back
				fast_legs_switch(meta, &fs.legs, ra)
			} else {
				fast_legs_switch(meta, &fs.legs, .Fall)
			}
		} else if in_down {
			if in_left || in_right {
				fast_legs_switch(meta, &fs.legs, .Crouch_Run if fs.body_anim.id == .Roll else .Crouch_Run_Back)
			} else {
				fast_legs_switch(meta, &fs.legs, .Crouch, 15)
			}
		}
		fast_anim_switch(meta, &fs.body_anim, .Stand)
	}

	if fs.body_anim.frame == i32(meta[fs.body_anim.id].frame_count) && fs.body_anim.id != .Prone {
		fast_anim_switch(meta, &fs.body_anim, .Stand)
	}
	#partial switch fs.legs.id {
	case .Crouch, .Crouch_Run, .Crouch_Run_Back:
		fs.stance = .Crouch
	case .Prone, .Prone_Move:
		fs.stance = .Prone
	case:
		fs.stance = .Stand
	}

	// 4. direction & animation_advance
	body.direction = 1 if fs.aim.x >= body.pos.x else -1
	fast_anim_advance(meta, &fs.body_anim)
	fast_anim_advance(meta, &fs.legs)

	// 5. out of bounds check
	if abs(body.pos.x) > fm.bound || abs(body.pos.y) > fm.bound {
		if fs.cease_fire > -1 do fs.cease_fire -= 1
		fs.lost = true
		fs.tick += 1
		return
	}

	// 6. soldier_collide (with 2-tier 8x8 air_safe fast-path)
	c := 1 if fs.carrying_flag else 0
	gx := i32(math.floor((body.pos.x - fm.g_min_x) * FAST_FINE_INV))
	gy := i32(math.floor((body.pos.y - fm.g_min_y) * FAST_FINE_INV))
	open_air := false
	if gx >= 0 && gx < fm.g_cols && gy >= 0 && gy < fm.g_rows {
		as := fm.air_safe[c][gy * fm.g_cols + gx]
		if as != 0 {
			lim := f32(11.5) if as >= 2 else f32(8.0)
			if abs(body.velocity.x) <= lim && abs(body.velocity.y) <= lim {
				open_air = true
			}
		}
	}

	if open_air {
		body.on_ground = false
		body.on_ground_for_law = false
		if !body.on_ground_last do body.on_ground_permanent = false
		body.on_ground_last = false
		if fm.has_background && body.background.in_transition {
			body.background.in_transition = false
			body.background.polygon = game.No_Background{}
		}
	} else {
		body.on_ground = false
		if fm.has_background do game.background_test_prepare(&body.background)

		fast_check_point(fm, fs, body.pos + {-3.5, -12}, false)
		fast_check_point(fm, fs, body.pos + {3.5, -12}, false)

		body_y, arm_s: f32
		if in_left != in_right {
			if in_left != (body.direction == 1) {
				arm_s = 0.25
			} else {
				body_y = 0.25
			}
		}
		if body_y == 0 && fast_point_stops_ray(fm, body.pos + {2, 1.9}) do body_y = 0.25
		if arm_s == 0 && fast_point_stops_ray(fm, body.pos + {-2, 1.9}) do arm_s = 0.25

		body.on_ground =
			fast_check_point(fm, fs, body.pos + {2, 2 - body_y}, true) ||
			fast_check_point(fm, fs, body.pos + {-2, 2 - arm_s}, true)

		body.on_ground_for_law = fast_check_radius(fm, fs, body.pos + {0, -1}, body.on_ground)
		corners := fast_check_vertices(fm, fs, body.pos, body.on_ground || body.on_ground_for_law)
		body.on_ground = corners || body.on_ground

		if body.on_ground == body.on_ground_last do body.on_ground_permanent = body.on_ground
		body.on_ground_last = body.on_ground

		if fm.has_background do game.background_test_reset(&body.background)
	}

	body.velocity.x = clamp(body.velocity.x, -game.MAX_VELOCITY, game.MAX_VELOCITY)
	body.velocity.y = clamp(body.velocity.y, -game.MAX_VELOCITY, game.MAX_VELOCITY)

	// 7. jet fuel refill + cease_fire + tick
	if body.jet_fuel < fm.jet_fuel && !in_jet {
		if body.on_ground || (fs.tick & 1) == 0 do body.jet_fuel += 1
	}
	if fs.cease_fire > -1 do fs.cease_fire -= 1
	if abs(body.pos.x) > fm.bound || abs(body.pos.y) > fm.bound do fs.lost = true
	fs.tick += 1
}
