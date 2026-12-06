package bot

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

Vec2 :: utils.Vec2

SPECTRE_SLOTS    :: 3
PLAN_HORIZON     :: 96
MAX_THREAT_BLIPS :: 24
MAX_INCOMING_BUL :: 6
MAX_PERCHES      :: 4

POT_HOME_CARRIER :: i32(0)
POT_HOME_FREE    :: i32(1)
POT_ENEMY_FREE   :: i32(2)
POT_STANDOFF     :: i32(3)
POT_DYN_0        :: i32(4)
POT_DYN_1        :: i32(5)
POT_COUNT        :: 6
POT_INF          :: f32(1e7)

Macro_Role :: enum u8 {
	Carrier_Score = 0, // enemy flag held, own flag home -> sprint/score
	Carrier_Kite  = 1, // enemy flag held, standoff -> kite to perch / medikit / survival pass
	Attacker      = 2, // push enemy flag / break base
	Interceptor   = 3, // hunt enemy flag carrier along escape geodesic
	Retriever     = 4, // touch-return own loose flag
	Support_Guard = 5, // pole-block home flag (<5 px) or escort/relay ahead of our carrier
}

Micro_Action :: enum u8 {
	Backflip    = 0,
	BHop        = 1,
	JumpJet     = 2, // includes Superman prone-jet long-flight variant
	Run         = 3,
	Drop        = 4,
	CrouchFight = 5,
	Dodge       = 6,
	FlagThrow   = 7,
	Grenade     = 8,
	Reload      = 9,
}
MICRO_COUNT :: 10
MACRO_COUNT :: 6

Macro_Eval :: struct {
	role_logits: [MACRO_COUNT]f32,
	state_value: f32, // [-1, 1]
}

Micro_Eval :: struct {
	priors: [MICRO_COUNT]f32, // calibrated probabilities summing to 1.0
	logits: [MICRO_COUNT]f32,
}

Spectre_Rng :: struct {
	s0, s1: u64,
}

rng_init :: proc(r: ^Spectre_Rng, seed: u64) {
	z := seed ~ 0xA0761D6478BD642F
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	r.s0 = z if z != 0 else 0x9E3779B97F4A7C15
	z = (z + 0x9E3779B97F4A7C15) * 0x94D049BB133111EB
	r.s1 = z if z != 0 else 0xD1B54A32D192ED03
}

rng_next_u64 :: proc(r: ^Spectre_Rng) -> u64 {
	s0 := r.s0
	s1 := r.s1 ~ s0
	r.s0 = ((s0 << 55) | (s0 >> 9)) ~ s1 ~ (s1 << 14)
	r.s1 = (s1 << 36) | (s1 >> 28)
	return s0 + s1
}

rng_unit_f32 :: proc(r: ^Spectre_Rng) -> f32 {
	return f32(u32(rng_next_u64(r) >> 40)) * (1.0 / f32(1 << 24))
}

rng_bounded :: proc(r: ^Spectre_Rng, n: i32) -> i32 {
	if n <= 1 do return 0
	return i32(u32(rng_next_u64(r) >> 32) % u32(n))
}

Blast_Hazard :: struct {
	is_frag:    bool, // true = Frag (r=85), false = LAW/M79 (r=64)
	owner:      game.Soldier_Id,
	det_pos:    Vec2,
	ticks_left: i32,
	radius:     f32,
	max_dmg:    f32,
}

Bullet_Corridor :: struct {
	pos:   Vec2,
	vel:   Vec2,
	ticks: i32,
}

Enemy_Track :: struct {
	alive:      bool,
	slot:       game.Soldier_Id,
	pos:        Vec2,
	vel:        Vec2,
	weapon:     res.Weapon,
	health:     f32,
	cease_fire: i32,
	reloading:  bool,
	lethality:  f32, // [0..2]
}

Threat_View :: struct {
	blasts:       [MAX_THREAT_BLIPS]Blast_Hazard,
	blast_count:  i32,
	bullets:      [MAX_INCOMING_BUL]Bullet_Corridor,
	bullet_count: i32,
	enemies:      [game.MAX_PLAYERS]Enemy_Track,
}

Dyn_Pot_Req :: struct {
	active:   bool,
	target:   Vec2,
	carrying: bool,
}

Macro_Order :: struct {
	role:               Macro_Role,
	pot_id:             i32,
	target_pos:         Vec2,
	target_vel:         Vec2,
	arrive_radius:      f32,
	carrying_flag:      bool,
	goal_is_enemy_flag: bool, // enables exit-momentum bonus toward POT_HOME_CARRIER on grab
	anchor_hold:        bool, // pole-block or perch hold
	urgency:            f32,
	caution:            f32,
	focus_enemy:        i32,  // -1 if none
	do_flag_throw:      bool,
	flag_throw_aim:     Vec2,
	step_cap:           i32,
	fuel_floor:         i64,
	macro_value:        f32,
}

Duel_Pose_Hint :: struct {
	engaged:         bool,
	aim_world:       Vec2,
	nearest_enemy:   i32, // -1 if none
	nearest_dist:    f32,
	has_los:         bool,
	prefer_crouch:   bool,
	seek_cover:      bool, // true while reloading / low HP with no kill-shot
	must_crouch_law: bool,
	semi_ready_soon: bool, // blocks backward-aim backflip only on the exact shot tick
}

Plan_Result :: struct {
	move_buttons: game.Buttons,
	lock_aim:     bool,
	strict_aim:   bool, // Roll_Back or exact 1-tick backflip trigger
	aim_point:    Vec2,
	pred_pos:     Vec2, // post-integrate pos at tick+1
	pred_vel:     Vec2, // post-integrate vel at tick+1
	steps_used:   i32,
	plan_len:     i32,
	plan_buttons: [PLAN_HORIZON]game.Buttons,
	plan_path:    [PLAN_HORIZON]Vec2,
	micro_priors: [MICRO_COUNT]f32,
}

Fuel_Governor :: struct {
	shadow_bank: i64,
	last_tick:   u32,
	step_pool:   i32,
}

Bots :: struct {
	team:     res.Team,
	mine:     [game.MAX_PLAYERS]bool,
	slots:    [SPECTRE_SLOTS]game.Soldier_Id,
	n_slots:  i32,
	rng:      Spectre_Rng,
	gov:      Fuel_Governor,
	threats:  Threat_View,
	orders:   [game.MAX_PLAYERS]Macro_Order,
	dyn_reqs: [2]Dyn_Pot_Req,
	// Subsystem states (defined in macro.odin, potential.odin, planner.odin, combat.odin):
	macro:    Macro_Memory,
	pot:      ^Potential_Map,
	planner:  ^Planner_State,
	combat:   ^Combat_State,
}
