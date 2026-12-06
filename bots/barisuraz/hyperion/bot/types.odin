package bot

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

Vec2 :: utils.Vec2

TEAM_SLOTS        :: 3
NAV_PLAN_MAX_LEN  :: 112
NAV_MAX_CKPTS     :: 14
MACRO_NET_ROLES   :: 6
MICRO_NET_ACTIONS :: 10

FIELD_OWN_BASE_FLAGGER  :: i32(0)
FIELD_OWN_BASE_NORMAL   :: i32(1)
FIELD_ENEMY_BASE_NORMAL :: i32(2)
FIELD_DYN_0             :: i32(3)
FIELD_DYN_1             :: i32(4)
NAV_TOTAL_FIELDS        :: 5
NAV_DYN_FIELDS          :: 2
NAV_UNREACHABLE         :: f32(1e8)
MAX_STANDOFF_SPOTS      :: 4
MAX_HAZARDS             :: 32

Bot_Rng :: struct {
	state: u64,
}

rng_seed :: proc(r: ^Bot_Rng, seed: u64) {
	r.state = seed if seed != 0 else 0x9E3779B97F4A7C15
}

rng_u64 :: proc(r: ^Bot_Rng) -> u64 {
	r.state += 0x9E3779B97F4A7C15
	z := r.state
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

rng_u32 :: proc(r: ^Bot_Rng) -> u32 {
	return u32(rng_u64(r) >> 32)
}

rng_f32 :: proc(r: ^Bot_Rng) -> f32 {
	return f32(rng_u32(r) >> 8) * (1.0 / f32(1 << 24))
}

rng_int :: proc(r: ^Bot_Rng, n: i32) -> i32 {
	if n <= 1 do return 0
	return i32(rng_u32(r) % u32(n))
}

Macro_Eval :: struct {
	role_logits: [MACRO_NET_ROLES]f32,
	state_value: f32,
}

Micro_Eval :: struct {
	priors: [MICRO_NET_ACTIONS]f32,
	logits: [MICRO_NET_ACTIONS]f32,
}

Fast_State :: struct {
	body:             game.Body,
	buttons:          game.Buttons,
	aim:              Vec2,
	stance:           game.Stance,
	was_running_left: bool,
	was_jumping:      bool,
	legs:             res.Animation_State,
	body_anim:        res.Animation_State,
	carrying_flag:    bool,
	is_flag_thing:    bool,
	cease_fire:       i32,
	health:           f32,
	hurt:             f32,
	died:             bool,
	lost:             bool,
	tick:             u32,
	rng:              game.Rng,
	gravity:          f32,
	frozen:           bool,
}

Soldier_Plan :: struct {
	btns:        [NAV_PLAN_MAX_LEN]game.Buttons,
	aims:        [NAV_PLAN_MAX_LEN]Vec2,
	aim_locks:   [NAV_PLAN_MAX_LEN]bool,
	aim_stricts: [NAV_PLAN_MAX_LEN]bool,
	exp_pos:     [NAV_PLAN_MAX_LEN]Vec2,
	tick0_pos:   Vec2,
	tick0_vel:   Vec2,
	len:         i32,
	age:         i32,
	goal_pos:    Vec2,
	field_idx:   i32,
	life:        u8,
	last_pos:    Vec2,
	stuck_ticks: i32,
}

Dyn_Field_Req :: struct {
	active:        bool,
	goal_pos:      Vec2,
	carrying_flag: bool,
}

Map_Metrics :: struct {
	width:              f32,
	height:             f32,
	base_to_base_ticks: f32,
	openness:           f32,
	verticality:        f32,
	tight_corridors:    bool,
	long_sightlines:    bool,
	standoff_spots:     [MAX_STANDOFF_SPOTS]Vec2,
	standoff_count:     i32,
}

Hazard_Kind :: enum u8 {
	Frag_Grenade,
	Rocket_M79,
	Fast_Bullet,
}

Hazard :: struct {
	kind:         Hazard_Kind,
	owner:        game.Soldier_Id,
	pos:          Vec2,
	vel:          Vec2,
	explode_pos:  Vec2,
	ticks_left:   i32,
	blast_radius: f32,
	peak_damage:  f32,
}

Enemy_Sight :: struct {
	active:       bool,
	slot:         game.Soldier_Id,
	pos:          Vec2,
	vel:          Vec2,
	weapon:       res.Weapon,
	ammo_est:     i32,
	reloading:    bool,
	cease_fire:   i32,
	health:       f32,
	danger_score: f32,
}

Threat_Map :: struct {
	hazards:      [MAX_HAZARDS]Hazard,
	hazard_count: i32,
	enemies:      [game.MAX_PLAYERS]Enemy_Sight,
}

Role :: enum u8 {
	Breaker,
	Carrier,
	Blocker,
	Hunter,
	Retriever,
	Escort,
}

Goal_Kind :: enum u8 {
	Base_Field,
	Dynamic_Field,
	Hold_Point,
}

Tactical_Order :: struct {
	role:            Role,
	goal_kind:       Goal_Kind,
	field_idx:       i32,
	goal_pos:        Vec2,
	goal_vel:        Vec2,
	goal_radius:     f32,
	carrying_flag:   bool,
	hold_ground:     bool,
	prefer_crouch:   bool,
	urgency:         f32,
	safety_weight:   f32,
	focus_target:    i32,
	want_flag_throw: bool,
	flag_throw_aim:  Vec2,
	step_budget:     i32,
	hard_stop_fuel:  i64,
}

Position_Hint :: struct {
	active:             bool,
	nearest_enemy:      i32,
	has_los:            bool,
	anchor_pos:         Vec2,
	ideal_dist:         f32,
	weight:             f32,
	want_cover:         bool,
	must_ground_crouch: bool,
	crouch_duel:        bool,
	evade_melee:        bool,
	evade_melee_pos:    Vec2,
	combat_aim_active:  bool,
	combat_aim:         Vec2,
}

Move_Plan :: struct {
	buttons:         game.Buttons,
	aim_lock:        bool,
	aim_lock_strict: bool,
	locked_aim:      Vec2,
	next_pos:        Vec2,
	next_vel:        Vec2,
	steps_spent:     i32,
	expected_hurt:   f32,
	micro_priors:    [MICRO_NET_ACTIONS]f32,
}

Budget_State :: struct {
	virtual_bank:    i64,
	last_tick:       u32,
	tick_fuel_start: i64,
	tick_step_pool:  i32,
	high_leverage:   bool,
}

Macro_State :: struct {
	orders:              [game.MAX_PLAYERS]Tactical_Order,
	prev_roles:          [game.MAX_PLAYERS]Role,
	slot_index:          [game.MAX_PLAYERS]i32,
	enemy_respawn_ticks: [game.MAX_PLAYERS]i32,
	standoff_ticks:      i32,
	last_pass_tick:      u32,
	team_value:          f32,
}

Bots :: struct {
	team:            res.Team,
	mine:            [game.MAX_PLAYERS]bool,
	my_slots:        [TEAM_SLOTS]game.Soldier_Id,
	my_count:        i32,
	rng:             Bot_Rng,
	budget:          Budget_State,
	macro:           Macro_State,
	threat:          Threat_Map,
	metrics:         Map_Metrics,
	dyn_req:         [NAV_DYN_FIELDS]Dyn_Field_Req,
	incoming_damage: [game.MAX_PLAYERS]f32,
	plans:           [game.MAX_PLAYERS]Soldier_Plan,
	nav:             Nav_State,
	combat:          Combat_State,
}
