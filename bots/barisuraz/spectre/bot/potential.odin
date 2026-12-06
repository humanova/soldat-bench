package bot

import "core:math"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

POT_TILE_MIN   :: f32(20.0)
POT_MAX_W      :: 192
POT_MAX_H      :: 128
POT_MAX_CELLS  :: POT_MAX_W * POT_MAX_H
POT_DIAL_MOD   :: 128
POT_COST_INF   :: i32(1_000_000)

// Cell attribute bit flags.
CELL_OPEN_FREE    :: u8(1 << 0)
CELL_OPEN_CARRY   :: u8(1 << 1)
CELL_GROUND       :: u8(1 << 2)
CELL_HAZARD       :: u8(1 << 3)
CELL_HAZARD_CARRY :: u8(1 << 4)
CELL_ICE          :: u8(1 << 5)
CELL_BOUNCY       :: u8(1 << 6)

// 8-neighbor offsets (E, W, S, N, SE, SW, NE, NW).
@(rodata)
POT_DX := [8]i32{1, -1, 0, 0, 1, -1, 1, -1}
@(rodata)
POT_DY := [8]i32{0, 0, 1, -1, 1, 1, -1, -1}
@(rodata)
POT_OPP := [8]u32{1, 0, 3, 2, 7, 6, 5, 4}

Potential_Map :: struct {
	ready:       bool,
	team:        res.Team,
	origin:      Vec2,
	tile:        f32,
	inv_tile:    f32,
	w, h:        i32,
	n_cells:     i32,
	max_climb:   u8,

	// Per-cell metadata, height above ground in cells, and segment-tested passability masks:
	// bits 0..7 = open for non-carrier; bits 8..15 = open for flag carrier.
	flags:       [POT_MAX_CELLS]u8,
	air_height:  [POT_MAX_CELLS]u8,
	edge_mask:   [POT_MAX_CELLS]u16,

	// Potential fields stored in integer half-ticks (eta_ticks = f32(val) * 0.5).
	dist:        [POT_COUNT][POT_MAX_CELLS]i32,
	targets:     [POT_COUNT]Vec2,
	pot_valid:   [POT_COUNT]bool,

	// Dynamic field cache to avoid redundant solves.
	dyn_target:  [2]Vec2,
	dyn_carry:   [2]bool,
	dyn_tick:    [2]u32,

	// Standoff perches for Carrier_Kite.
	perches:     [MAX_PERCHES]Vec2,
	perch_count: i32,

	// Scratch Dial bucket queue (zero per-solve allocations).
	dial_head:   [POT_DIAL_MOD]i32,
	dial_next:   [POT_MAX_CELLS]i32,
	dial_prev:   [POT_MAX_CELLS]i32,
	in_bucket:   [POT_MAX_CELLS]bool,
}

potential_init :: proc(b: ^Bots) {
	if b.pot == nil {
		b.pot = new(Potential_Map)
	}
	b.pot.ready = false
	b.pot.perch_count = 0
}

potential_perches :: proc(pm: ^Potential_Map) -> []Vec2 {
	if pm == nil || pm.perch_count <= 0 {
		return nil
	}
	return pm.perches[:pm.perch_count]
}

@(private = "file")
pot_cell_center :: proc(pm: ^Potential_Map, cx, cy: i32) -> Vec2 {
	return {
		pm.origin.x + (f32(cx) + 0.5) * pm.tile,
		pm.origin.y + (f32(cy) + 0.5) * pm.tile,
	}
}

@(private = "file")
pot_world_to_cell :: proc(pm: ^Potential_Map, p: Vec2) -> (cx, cy: i32) {
	fx := (p.x - pm.origin.x) * pm.inv_tile
	fy := (p.y - pm.origin.y) * pm.inv_tile
	cx = clamp(i32(math.floor(fx)), 0, pm.w - 1)
	cy = clamp(i32(math.floor(fy)), 0, pm.h - 1)
	return
}

// Classify polygon collision and hazard effects for a single point.
@(private = "file")
pot_probe_point :: proc(
	pmap: ^res.Poly_Map,
	team: res.Team,
	pos: Vec2,
) -> (
	solid_free: bool,
	solid_carry: bool,
	lethal: bool,
	hazard: bool,
	hazard_carry: bool,
	ice: bool,
	bouncy: bool,
) {
	for index in res.polygons_near(pmap, pos) {
		poly := &pmap.polygons[index]
		t := poly.type
		#partial switch t {
		case .Doesnt, .Only_Bullets, .Background, .Background_Transition:
			continue
		}
		if !res.point_in_polygon(pos, poly) do continue

		#partial switch t {
		case .Deadly, .Bloody_Deadly, .Explodes:
			lethal = true
			solid_free = true
			solid_carry = true
			return
		case .Lava, .Hurts:
			hazard = true
			solid_free = true
			solid_carry = true
		case .Hurts_Flaggers:
			hazard_carry = true
			solid_free = true
			solid_carry = true
		case .Only_Flaggers:
			solid_carry = true
		case .Not_Flaggers:
			solid_free = true
		case .Ice:
			ice = true
			solid_free = true
			solid_carry = true
		case .Bouncy:
			bouncy = true
			solid_free = true
			solid_carry = true
		case:
			if res.object_collides(t, team) {
				solid_free = true
				solid_carry = true
			}
		}
	}
	return
}

// Segment test between two adjacent cells for both non-carrier and carrier in a single pass.
@(private = "file")
pot_segment_passable :: proc(
	pmap: ^res.Poly_Map,
	team: res.Team,
	a, b: Vec2,
) -> (
	pass_free: bool,
	pass_carry: bool,
) {
	pass_free = true
	pass_carry = true

	size := f32(pmap.sector_size)
	low_x := utils.round_half_even(min(a.x, b.x) / size)
	low_y := utils.round_half_even(min(a.y, b.y) / size)
	high_x := utils.round_half_even(max(a.x, b.x) / size)
	high_y := utils.round_half_even(max(a.y, b.y) / size)

	reach := int(pmap.sector_reach)
	if low_x > reach || high_x < -reach || low_y > reach || high_y < -reach {
		return
	}
	low_x = max(low_x, -reach)
	low_y = max(low_y, -reach)
	high_x = min(high_x, reach)
	high_y = min(high_y, reach)

	a_chest := Vec2{a.x, a.y - 8.0}
	b_chest := Vec2{b.x, b.y - 8.0}

	for sx in low_x ..= high_x {
		for sy in low_y ..= high_y {
			for index in res.sector_polygons(pmap, sx, sy) {
				poly := &pmap.polygons[index]
				t := poly.type
				#partial switch t {
				case .Doesnt, .Only_Bullets, .Background, .Background_Transition:
					continue
				}

				blocks_free := false
				blocks_carry := false
				is_only_flagger := false
				#partial switch t {
				case .Only_Flaggers:
					blocks_carry = true
					is_only_flagger = true
				case .Not_Flaggers:
					blocks_free = true
				case .Deadly, .Bloody_Deadly, .Explodes:
					blocks_free = true
					blocks_carry = true
				case:
					if res.object_collides(t, team) {
						blocks_free = true
						blocks_carry = true
					}
				}
				if (!blocks_free || !pass_free) && (!blocks_carry || !pass_carry) do continue

				hit := false
				if _, c1 := res.segment_crosses_polygon(a, b, poly); c1 {
					hit = true
				} else if !is_only_flagger {
					if _, c2 := res.segment_crosses_polygon(a_chest, b_chest, poly); c2 {
						hit = true
					}
				}
				if hit {
					if blocks_free do pass_free = false
					if blocks_carry do pass_carry = false
					if !pass_free && !pass_carry do return
				}
			}
		}
	}
	return
}

@(private = "file")
pot_dial_remove :: proc(pm: ^Potential_Map, idx: i32, bkt: i32) {
	prev := pm.dial_prev[idx]
	next := pm.dial_next[idx]
	if prev >= 0 {
		pm.dial_next[prev] = next
	} else {
		pm.dial_head[bkt] = next
	}
	if next >= 0 {
		pm.dial_prev[next] = prev
	}
	pm.in_bucket[idx] = false
}

@(private = "file")
pot_dial_push :: proc(pm: ^Potential_Map, idx: i32, bkt: i32) {
	head := pm.dial_head[bkt]
	pm.dial_prev[idx] = -1
	pm.dial_next[idx] = head
	if head >= 0 {
		pm.dial_prev[head] = idx
	}
	pm.dial_head[bkt] = idx
	pm.in_bucket[idx] = true
}

// Find nearest passable cell to `pos` within a small search radius.
@(private = "file")
pot_nearest_open :: proc(pm: ^Potential_Map, pos: Vec2, carrying: bool) -> i32 {
	cx, cy := pot_world_to_cell(pm, pos)
	open_bit := CELL_OPEN_CARRY if carrying else CELL_OPEN_FREE
	idx := cy * pm.w + cx
	if (pm.flags[idx] & open_bit) != 0 do return idx

	best_idx := i32(-1)
	best_d2 := f32(1e18)
	for r in i32(1) ..= i32(8) {
		y0 := max(i32(0), cy - r)
		y1 := min(pm.h - 1, cy + r)
		x0 := max(i32(0), cx - r)
		x1 := min(pm.w - 1, cx + r)
		for y in y0 ..= y1 {
			for x in x0 ..= x1 {
				if x != x0 && x != x1 && y != y0 && y != y1 do continue
				k := y * pm.w + x
				if (pm.flags[k] & open_bit) == 0 do continue
				c := pot_cell_center(pm, x, y)
				dx := c.x - pos.x
				dy := c.y - pos.y
				d2 := dx * dx + dy * dy
				if d2 < best_d2 {
					best_d2 = d2
					best_idx = k
				}
			}
		}
		if best_idx >= 0 do return best_idx
	}
	return -1
}

// Kinematic edge cost (in integer half-ticks) for moving from cell `u` -> `v`.
@(private = "file")
pot_edge_cost :: proc(pm: ^Potential_Map, u, v: i32, dir_uv: u32, carrying: bool) -> i32 {
	dx := POT_DX[dir_uv]
	dy := POT_DY[dir_uv]
	fu := pm.flags[u]
	fv := pm.flags[v]
	grounded := ((fu | fv) & CELL_GROUND) != 0
	ah := pm.air_height[u]

	cost: i32
	if dy == 0 {
		cost = 9 if grounded else 12
		if ah > pm.max_climb do cost += 14
	} else if dy > 0 {
		cost = 7 if dx == 0 else 9
	} else {
		// Climbing / jetting up: respect map jet_fuel ceiling without over-penalizing normal ledge/arch climbs.
		cost = 16 if dx == 0 else 14
		if !grounded do cost += 3
		if ah > 8 do cost += 3
		if ah >= pm.max_climb do cost += 64
	}

	if pm.tile > POT_TILE_MIN + 0.5 {
		cost = i32(f32(cost) * (pm.tile / POT_TILE_MIN))
	}

	if (fu & CELL_HAZARD) != 0 || (fv & CELL_HAZARD) != 0 {
		cost += 72
	}
	if carrying && ((fu & CELL_HAZARD_CARRY) != 0 || (fv & CELL_HAZARD_CARRY) != 0) {
		cost += 72
	}
	if carrying && ((fu & (CELL_ICE | CELL_BOUNCY)) != 0) {
		cost += 2
	}
	return clamp(cost, 1, POT_DIAL_MOD - 1)
}

// Multi-source reverse Dijkstra using Dial's O(V + E) bucket queue.
@(private = "file")
pot_solve_dial :: proc(
	pm: ^Potential_Map,
	pot_id: i32,
	seeds: []i32,
	carrying: bool,
	fuel_floor: i64,
) {
	n := pm.n_cells
	dist := &pm.dist[pot_id]
	for i in i32(0) ..< n {
		dist[i] = POT_COST_INF
		pm.in_bucket[i] = false
	}
	for bkt in i32(0) ..< POT_DIAL_MOD {
		pm.dial_head[bkt] = -1
	}

	in_queue := i32(0)
	for s in seeds {
		if s < 0 || s >= n do continue
		if dist[s] == 0 do continue
		dist[s] = 0
		pot_dial_push(pm, s, 0)
		in_queue += 1
	}
	if in_queue == 0 {
		pm.pot_valid[pot_id] = false
		return
	}

	mask_shift: u32 = 8 if carrying else 0
	open_bit := CELL_OPEN_CARRY if carrying else CELL_OPEN_FREE
	cur_d := i32(0)
	pops := i32(0)

	for in_queue > 0 {
		if fuel_floor > 0 && (pops & 255) == 0 {
			if lib.instructions_left() <= fuel_floor do break
		}

		bkt := cur_d & (POT_DIAL_MOD - 1)
		v := pm.dial_head[bkt]
		if v < 0 {
			cur_d += 1
			if cur_d > POT_COST_INF do break
			continue
		}

		pot_dial_remove(pm, v, bkt)
		in_queue -= 1
		pops += 1

		dv := dist[v]
		if dv > cur_d do continue

		vx := v % pm.w
		vy := v / pm.w
		vmask := u32(pm.edge_mask[v] >> mask_shift) & 0xFF

		for dir_vu in u32(0) ..< 8 {
			if (vmask & (u32(1) << dir_vu)) == 0 do continue
			ux := vx + POT_DX[dir_vu]
			uy := vy + POT_DY[dir_vu]
			u := uy * pm.w + ux
			if (pm.flags[u] & open_bit) == 0 do continue

			w := pot_edge_cost(pm, u, v, POT_OPP[dir_vu], carrying)
			nd := dv + w
			if nd < dist[u] {
				if pm.in_bucket[u] {
					pot_dial_remove(pm, u, dist[u] & (POT_DIAL_MOD - 1))
					in_queue -= 1
				}
				dist[u] = nd
				pot_dial_push(pm, u, nd & (POT_DIAL_MOD - 1))
				in_queue += 1
			}
		}
	}

	pm.pot_valid[pot_id] = true
}

@(private = "file")
pot_compute_perches :: proc(pm: ^Potential_Map, own_base, enemy_base: Vec2) {
	pm.perch_count = 0
	min_sep_sq := f32(150.0 * 150.0)
	mid_y := 0.5 * (own_base.y + enemy_base.y)

	for p_idx in i32(0) ..< MAX_PERCHES {
		best_score := f32(-1e9)
		best_pos := own_base
		found := false

		for cy := i32(1); cy < pm.h - 1; cy += 2 {
			for cx := i32(1); cx < pm.w - 1; cx += 2 {
				idx := cy * pm.w + cx
				fl := pm.flags[idx]
				if (fl & CELL_OPEN_CARRY) == 0 || (fl & CELL_GROUND) == 0 do continue
				if (fl & (CELL_HAZARD | CELL_HAZARD_CARRY)) != 0 do continue

				dh := pm.dist[POT_HOME_CARRIER][idx]
				de := pm.dist[POT_ENEMY_FREE][idx]
				if dh >= POT_COST_INF || de >= POT_COST_INF do continue

				eta_h := f32(dh) * 0.5
				eta_e := f32(de) * 0.5
				if eta_h < 25.0 || eta_h > 280.0 do continue

				pos := pot_cell_center(pm, cx, cy)
				too_close := false
				for k in i32(0) ..< p_idx {
					d := pos - pm.perches[k]
					if d.x * d.x + d.y * d.y < min_sep_sq {
						too_close = true
						break
					}
				}
				if too_close do continue

				cmask := u32(pm.edge_mask[idx] >> 8) & 0xFF
				exits := i32(0)
				for bit in u32(0) ..< 8 {
					if (cmask & (u32(1) << bit)) != 0 do exits += 1
				}
				if exits < 3 do continue

				elev := clamp((mid_y - pos.y) / 200.0, -1.5, 2.0)
				score := eta_e * 1.15 - abs(eta_h - 110.0) * 0.45 + elev * 35.0 + f32(exits) * 8.0
				if cy >= 3 && (pm.flags[(cy - 3) * pm.w + cx] & CELL_OPEN_CARRY) == 0 {
					score += 18.0
				}

				if score > best_score {
					best_score = score
					best_pos = pos
					found = true
				}
			}
		}

		if !found do break
		pm.perches[pm.perch_count] = best_pos
		pm.perch_count += 1
	}

	if pm.perch_count == 0 {
		pm.perches[0] = own_base
		pm.perch_count = 1
	}
}

potential_build_round :: proc(b: ^Bots, g: ^game.Game) {
	if b.pot == nil do potential_init(b)
	pm := b.pot
	pmap := &g.polymap
	pm.team = b.team
	pm.ready = false
	for i in i32(0) ..< POT_COUNT {
		pm.pot_valid[i] = false
	}
	for k in 0 ..< 2 {
		pm.dyn_tick[k] = 0
		pm.dyn_target[k] = {1e9, 1e9}
	}

	bound := f32(pmap.sector_reach * pmap.sector_size - 50)
	min_x, min_y := f32(1e9), f32(1e9)
	max_x, max_y := f32(-1e9), f32(-1e9)

	for &poly in pmap.polygons {
		#partial switch poly.type {
		case .Doesnt, .Only_Bullets, .Background, .Background_Transition:
			continue
		}
		for v in poly.vertices {
			vx := clamp(v.x, -bound, bound)
			vy := clamp(v.y, -bound, bound)
			if vx < min_x do min_x = vx
			if vx > max_x do max_x = vx
			if vy < min_y do min_y = vy
			if vy > max_y do max_y = vy
		}
	}
	for sp in pmap.spawnpoints {
		if !sp.active do continue
		vx := clamp(sp.pos.x, -bound, bound)
		vy := clamp(sp.pos.y, -bound, bound)
		if vx < min_x do min_x = vx
		if vx > max_x do max_x = vx
		if vy < min_y do min_y = vy
		if vy > max_y do max_y = vy
	}

	if min_x > max_x {
		min_x, min_y = -600, -400
		max_x, max_y = 600, 400
	}

	min_x = max(-bound, min_x - 100.0)
	max_x = min(bound, max_x + 100.0)
	min_y = max(-bound, min_y - 160.0)
	max_y = min(bound, max_y + 80.0)

	span_x := max(max_x - min_x, 200.0)
	span_y := max(max_y - min_y, 200.0)

	tile := POT_TILE_MIN
	if span_x / tile > f32(POT_MAX_W - 2) {
		tile = math.ceil(span_x / f32(POT_MAX_W - 2))
	}
	if span_y / tile > f32(POT_MAX_H - 2) {
		tile = max(tile, math.ceil(span_y / f32(POT_MAX_H - 2)))
	}

	pm.tile = tile
	pm.inv_tile = 1.0 / tile
	pm.origin = {min_x, min_y}
	pm.w = clamp(i32(math.ceil(span_x * pm.inv_tile)) + 1, 4, POT_MAX_W)
	pm.h = clamp(i32(math.ceil(span_y * pm.inv_tile)) + 1, 4, POT_MAX_H)
	pm.n_cells = pm.w * pm.h

	// Compute realistic vertical climb ceiling from map jet_fuel.
	max_climb_px := clamp(f32(pmap.jet_fuel) * 2.2 + 120.0, 140.0, 460.0)
	pm.max_climb = u8(clamp(i32(max_climb_px * pm.inv_tile), 5, 24))

	// 1. Classify every cell (open for free/carry, hazards, ice/bouncy).
	for cy in i32(0) ..< pm.h {
		for cx in i32(0) ..< pm.w {
			idx := cy * pm.w + cx
			p := pot_cell_center(pm, cx, cy)
			pm.edge_mask[idx] = 0

			if game.soldier_out_of_bounds(pmap, p) {
				pm.flags[idx] = 0
				continue
			}

			sf0, sc0, l0, h0, hc0, _, _ := pot_probe_point(pmap, b.team, p)
			sf1, sc1, l1, h1, hc1, _, _ := pot_probe_point(pmap, b.team, {p.x, p.y - 10.0})

			fl: u8 = 0
			if !l0 && !l1 {
				if !sf0 && !sf1 do fl |= CELL_OPEN_FREE
				if !sc0 && !sc1 do fl |= CELL_OPEN_CARRY
			}
			if h0 || h1 do fl |= CELL_HAZARD
			if hc0 || hc1 do fl |= CELL_HAZARD_CARRY

			if (fl & (CELL_OPEN_FREE | CELL_OPEN_CARRY)) != 0 {
				sf_d, sc_d, l_d, h_d, hc_d, ice_d, bnc_d := pot_probe_point(pmap, b.team, {p.x, p.y + tile * 0.85})
				if sf_d || sc_d {
					fl |= CELL_GROUND
					if ice_d do fl |= CELL_ICE
					if bnc_d do fl |= CELL_BOUNCY
				}
				if l_d || h_d do fl |= CELL_HAZARD
				if hc_d do fl |= CELL_HAZARD_CARRY
			}

			pm.flags[idx] = fl
		}
	}

	// 1b. Bottom-up column scan for height above nearest ground (prevents sky-tunneling).
	for cx in i32(0) ..< pm.w {
		h_above := u8(60)
		for cy := pm.h - 1; cy >= 0; cy -= 1 {
			idx := cy * pm.w + cx
			fl := pm.flags[idx]
			if (fl & CELL_GROUND) != 0 {
				h_above = 0
			} else if (fl & (CELL_OPEN_FREE | CELL_OPEN_CARRY)) == 0 {
				h_above = 0
			} else if h_above < 60 {
				h_above += 1
			}
			pm.air_height[idx] = h_above
		}
	}

	// 2. Segment-test edges on the 4 forward directions (E=0, S=2, SE=4, SW=5) and mirror symmetrically.
	forward_dirs := [4]u32{0, 2, 4, 5}
	for cy in i32(0) ..< pm.h {
		for cx in i32(0) ..< pm.w {
			u := cy * pm.w + cx
			fu := pm.flags[u]
			if (fu & (CELL_OPEN_FREE | CELL_OPEN_CARRY)) == 0 do continue
			pu := pot_cell_center(pm, cx, cy)

			for d in forward_dirs {
				nx := cx + POT_DX[d]
				ny := cy + POT_DY[d]
				if nx < 0 || nx >= pm.w || ny < 0 || ny >= pm.h do continue
				v := ny * pm.w + nx
				fv := pm.flags[v]
				if (fv & (CELL_OPEN_FREE | CELL_OPEN_CARRY)) == 0 do continue

				both_free := ((fu & fv) & CELL_OPEN_FREE) != 0
				both_carry := ((fu & fv) & CELL_OPEN_CARRY) != 0
				if !both_free && !both_carry do continue

				pv := pot_cell_center(pm, nx, ny)
				pf, pc := pot_segment_passable(pmap, b.team, pu, pv)

				opp := POT_OPP[d]
				if both_free && pf {
					pm.edge_mask[u] |= u16(u32(1) << d)
					pm.edge_mask[v] |= u16(u32(1) << opp)
				}
				if both_carry && pc {
					pm.edge_mask[u] |= u16(u32(1) << (d + 8))
					pm.edge_mask[v] |= u16(u32(1) << (opp + 8))
				}
			}
		}
	}

	// 3. Solve the 4 static potentials: Home (Carry), Home (Free), Enemy (Free), Standoff Perches.
	own_base := lib.base_of(g, b.team)
	enemy_base := lib.base_of(g, lib.enemy_of(b.team))

	pm.targets[POT_HOME_CARRIER] = own_base
	pm.targets[POT_HOME_FREE] = own_base
	pm.targets[POT_ENEMY_FREE] = enemy_base

	s_hf := [1]i32{pot_nearest_open(pm, own_base, false)}
	pot_solve_dial(pm, POT_HOME_FREE, s_hf[:], false, 0)

	s_hc := [1]i32{pot_nearest_open(pm, own_base, true)}
	pot_solve_dial(pm, POT_HOME_CARRIER, s_hc[:], true, 0)

	// 24-map safety (e.g. ctf_Catch Only_Flaggers barrier): if enemy_base is disconnected on
	// POT_HOME_CARRIER, fall back to POT_HOME_FREE so carriers always have a valid return gradient.
	eb_cell := pot_nearest_open(pm, enemy_base, true)
	if eb_cell < 0 || pm.dist[POT_HOME_CARRIER][eb_cell] >= POT_COST_INF {
		for i in i32(0) ..< pm.n_cells {
			if pm.dist[POT_HOME_CARRIER][i] >= POT_COST_INF {
				pm.dist[POT_HOME_CARRIER][i] = pm.dist[POT_HOME_FREE][i]
			}
		}
	}

	s_ef := [1]i32{pot_nearest_open(pm, enemy_base, false)}
	pot_solve_dial(pm, POT_ENEMY_FREE, s_ef[:], false, 0)

	pot_compute_perches(pm, own_base, enemy_base)
	perch_seeds: [MAX_PERCHES]i32
	n_seeds := i32(0)
	for i in i32(0) ..< pm.perch_count {
		c := pot_nearest_open(pm, pm.perches[i], true)
		if c >= 0 {
			perch_seeds[n_seeds] = c
			n_seeds += 1
		}
	}
	pm.targets[POT_STANDOFF] = pm.perches[0]
	pot_solve_dial(pm, POT_STANDOFF, perch_seeds[:n_seeds], true, 0)

	pm.ready = true
}

potential_refresh_dynamic :: proc(b: ^Bots, g: ^game.Game, fuel_floor: i64) {
	pm := b.pot
	if pm == nil || !pm.ready do return

	for k in 0 ..< 2 {
		req := b.dyn_reqs[k]
		if !req.active do continue
		if lib.instructions_left() <= fuel_floor do return

		pot_id := POT_DYN_0 + i32(k)
		d := req.target - pm.dyn_target[k]
		moved_sq := d.x * d.x + d.y * d.y
		age := g.world.tick - pm.dyn_tick[k]

		need_solve := !pm.pot_valid[pot_id] || req.carrying != pm.dyn_carry[k] || (moved_sq > 34.0 * 34.0 && age >= 8)
		if !need_solve && moved_sq > 16.0 * 16.0 && age >= 18 {
			need_solve = true
		}
		if !need_solve do continue

		seed := [1]i32{pot_nearest_open(pm, req.target, req.carrying)}
		pm.targets[pot_id] = req.target
		pot_solve_dial(pm, pot_id, seed[:], req.carrying, fuel_floor)
		pm.dyn_target[k] = req.target
		pm.dyn_carry[k] = req.carrying
		pm.dyn_tick[k] = g.world.tick
	}
}

// Smooth bilinear sub-tile ETA + connected-neighbor descent direction (zero flat plateaus or cliffs).
potential_sample :: proc(pm: ^Potential_Map, pot_id: i32, pos: Vec2) -> (eta_ticks: f32, descent_dir: Vec2) {
	if pm == nil || !pm.ready || pot_id < 0 || pot_id >= POT_COUNT || !pm.pot_valid[pot_id] {
		return POT_INF, {0, 0}
	}

	dist := &pm.dist[pot_id]
	carrying := (pot_id == POT_HOME_CARRIER) || (pot_id == POT_STANDOFF) ||
		(pot_id == POT_DYN_0 && pm.dyn_carry[0]) ||
		(pot_id == POT_DYN_1 && pm.dyn_carry[1])
	mask_shift: u32 = 8 if carrying else 0

	// Continuous cell-center coordinates for bilinear interpolation.
	fx := (pos.x - pm.origin.x) * pm.inv_tile - 0.5
	fy := (pos.y - pm.origin.y) * pm.inv_tile - 0.5
	x0 := clamp(i32(math.floor(fx)), 0, pm.w - 2)
	y0 := clamp(i32(math.floor(fy)), 0, pm.h - 2)
	tx := clamp(fx - f32(x0), 0.0, 1.0)
	ty := clamp(fy - f32(y0), 0.0, 1.0)

	c00 := y0 * pm.w + x0
	c10 := c00 + 1
	c01 := c00 + pm.w
	c11 := c01 + 1

	w00 := (1.0 - tx) * (1.0 - ty)
	w10 := tx * (1.0 - ty)
	w01 := (1.0 - tx) * ty
	w11 := tx * ty

	w_sum := f32(0)
	v_sum := f32(0)
	if dist[c00] < POT_COST_INF { w_sum += w00; v_sum += w00 * f32(dist[c00]) }
	if dist[c10] < POT_COST_INF { w_sum += w10; v_sum += w10 * f32(dist[c10]) }
	if dist[c01] < POT_COST_INF { w_sum += w01; v_sum += w01 * f32(dist[c01]) }
	if dist[c11] < POT_COST_INF { w_sum += w11; v_sum += w11 * f32(dist[c11]) }

	cx, cy := pot_world_to_cell(pm, pos)
	idx := cy * pm.w + cx

	if dist[idx] >= POT_COST_INF {
		best_idx := i32(-1)
		best_val := POT_COST_INF
		ry0 := max(i32(0), cy - 2)
		ry1 := min(pm.h - 1, cy + 2)
		rx0 := max(i32(0), cx - 2)
		rx1 := min(pm.w - 1, cx + 2)
		for y in ry0 ..= ry1 {
			for x in rx0 ..= rx1 {
				k := y * pm.w + x
				if dist[k] < best_val {
					best_val = dist[k]
					best_idx = k
				}
			}
		}
		if best_idx < 0 {
			to_t := pm.targets[pot_id] - pos
			l := utils.length(to_t)
			return POT_INF, to_t / l if l > 1e-3 else Vec2{0, 0}
		}
		idx = best_idx
		cx = idx % pm.w
		cy = idx / pm.w
	}

	d0 := dist[idx]
	eta_ticks = (v_sum / w_sum) * 0.5 if w_sum > 1e-4 else f32(d0) * 0.5

	// Connected-neighbor gradient (guarantees we never point through thin walls).
	umask := u32(pm.edge_mask[idx] >> mask_shift) & 0xFF
	if umask == 0 && carrying {
		umask = u32(pm.edge_mask[idx]) & 0xFF
	}

	gx, gy: f32 = 0, 0
	best_nd := d0
	best_dir := Vec2{0, 0}

	for dir in u32(0) ..< 8 {
		if (umask & (u32(1) << dir)) == 0 do continue
		nx := cx + POT_DX[dir]
		ny := cy + POT_DY[dir]
		nidx := ny * pm.w + nx
		nd := dist[nidx]
		if nd >= POT_COST_INF do continue

		diff := f32(d0 - nd)
		if diff > 0 {
			inv_l: f32 = 0.70710678 if (POT_DX[dir] != 0 && POT_DY[dir] != 0) else 1.0
			w := diff * inv_l
			gx += f32(POT_DX[dir]) * w
			gy += f32(POT_DY[dir]) * w
		}
		if nd < best_nd {
			best_nd = nd
			best_dir = {f32(POT_DX[dir]), f32(POT_DY[dir])}
		}
	}

	glen := math.sqrt(gx * gx + gy * gy)
	if glen > 1e-4 {
		descent_dir = {gx / glen, gy / glen}
	} else {
		blen := utils.length(best_dir)
		if blen > 1e-4 {
			descent_dir = best_dir / blen
		} else {
			to_t := pm.targets[pot_id] - pos
			l := utils.length(to_t)
			descent_dir = to_t / l if l > 1e-3 else Vec2{0, 0}
		}
	}

	// Smooth near-target blend (zero discontinuity cliff).
	if pot_id != POT_STANDOFF {
		to_t := pm.targets[pot_id] - pos
		d := utils.length(to_t)
		blend_r := pm.tile * 1.5
		if d < blend_r {
			t_eta := d * 0.22
			alpha := clamp(1.0 - d / blend_r, 0.0, 1.0)
			eta_ticks = eta_ticks * (1.0 - alpha) + t_eta * alpha
			if d > 1e-3 {
				t_dir := to_t / d
				blended := descent_dir * (1.0 - alpha) + t_dir * alpha
				bl := utils.length(blended)
				if bl > 1e-4 do descent_dir = blended / bl
			}
		}
	}

	return eta_ticks, descent_dir
}
