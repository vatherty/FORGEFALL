# FORGEFALL — Zombies mode (Gameplay Rework, Zombies worker).
#
# Classic-style horde Zombies, Forgefall-flavored. Town-like first map:
# the SPATIAL LAYOUT matches the classic Town reference (same streets,
# building footprints, placements, flow, beats) while EVERY item /
# object / dressing / sign / name in it is Forgefall-original voxel work.
# Small town, central street, key buildings, two Mystery Box spots,
# Pack-a-Punch in a central exposed spot — all Forgefall's OWN names
# and art: no copied third-party names, signage, textures, or assets.
# No power needed. Layout 1:1 with the reference; contents all-different.
#
# POINTS ECONOMY (locked reference balance table — these numbers ARE the spec):
#   hit 10; lethal torso 60; lethal limb 50; lethal explosive 50;
#   lethal neck 70; lethal headshot 100; lethal melee 130;
#   barrier board 10 (rebuild cap 40, scaling to 490 by round);
#   revive grants 5% of the downed player's points;
#   Carpenter 200; Nuke 400.
# Doors: buyable, reference-table costs. Perks: contents RANDOMIZED per run,
# ALWAYS a health perk somewhere; Forgefall's own perk pool (own names,
# own effects) with reference-table prices as the balance reference. Wall buys:
# RANDOM per run (each chalk spot gets a random weapon per run).
# Mystery Box: 950, random weapon from EVERYTHING (all base weapons +
# all installed weapon mods), moves on teddy bear. Pack-a-Punch: 5000
# first use (element + damage buff), 2000 re-PAP (chain / sight /
# attachment). NO Forge building in Zombies (ForgeGate allowlists
# Tower Defense only — this mode never opts in). Mods are pre-added
# from the main menu only: the box pool reads the existing
# Arsenal/ModLoader plumbing; there is NO second mod system here.
#
# TRAVERSAL (Colin 20:05): one menu toggle covers ALL THREE traversal
# tools (grapple hook, portal gun, jetpack). Default OFF = no tools.
# Toggle ON = all three allowed. The toggle state lives here
# (persisted to user://zombies_settings.json); the menu UI is
# ZombiesSetup (scripts/modes/zombies_setup.gd), which reads/writes
# this same state. Enforcement uses the player API the movement
# worker built: set_allowed_traversal_tools([]) = no tools (the
# player's active tool falls back to "none"); the toggle-ON list is
# all three tools. NOTE on the player's exactly-one-active model:
# with the toggle ON the allowed set is all three and the active tool
# is the player's current selection (default grapple); a tool-switch
# input does not exist yet — see the report's open question.
#
# ENEMIES: this mode does NOT own enemy spawning or AI — WaveManager
# spawns, the enemy worker owns behaviour/models/animations. This
# mode scores what it can observe: it polls the "enemy" group each
# frame for HP drops (hit points) and dead-transitions (lethal
# points, headshot vs torso via headshot_last). Lethal limb /
# explosive / neck / melee awards exist as API (register_kill with
# the zone) for the damage path to call once the enemy worker wires
# hit-zone attribution; in-game polling can only distinguish
# headshot vs torso, so all other observed lethals score as torso.
# Co-op kill credit is likewise polling-limited: observed kills
# credit solo player 0; per-attacker credit needs the damage path.
#
# WIRING: GameModeManager.start("zombies") adds one ZombiesMode child;
# this node self-starts in _ready() (same pattern as TowerDefenseMode)
# and dies with the run when Main frees the mode manager. Rounds ride
# WaveManager waves: Game.wave_started -> start_round, Game.wave_cleared
# -> round_cleared. The town (geometry + interactables) is built in
# code at the origin on top of the loaded map.
class_name ZombiesMode
extends Node

signal zombies_started()
signal points_changed(player_id: int, points: int)
signal round_changed(round_number: int)
signal round_cleared(round_number: int)
signal perk_bought(player_id: int, perk_id: String)
signal door_opened(door_id: String)
signal box_moved(spot_index: int)
signal pap_upgraded(player_id: int, slot: String, level: int)
signal player_downed(player_id: int)
signal player_revived(player_id: int)
signal zombies_run_over()

# --- Points economy (locked reference balance table) ------------------------
const POINTS_HIT := 10
const POINTS_KILL_TORSO := 60
const POINTS_KILL_LIMB := 50
const POINTS_KILL_EXPLOSIVE := 50
const POINTS_KILL_NECK := 70
const POINTS_KILL_HEADSHOT := 100
const POINTS_KILL_MELEE := 130
const POINTS_BOARD := 10
const BOARD_CAP_ROUND_1 := 40
const BOARD_CAP_MAX := 490
const BOARD_CAP_PER_ROUND := 45  # 40 + 45*(round-1), capped at 490 (490 at round 11)
const REVIVE_SHARE := 0.05       # revive grants 5% of downed player's points
const POINTS_CARPENTER := 200
const POINTS_NUKE := 400

# --- Doors / box / PAP costs ----------------------------------------------
const BOX_COST := 950
const PAP_COST := 5000
const REPAP_COST := 2000
const TEDDY_CHANCE := 0.10  # Forgefall tuning (not a reference-table number): box moves on teddy
const WALL_BUY_AMMO_RESERVE := 60

## Weak custom-made starter weapon: barely dents anything (8 dmg).
const STARTER_WEAPON := "ember"

const ELEMENTS: Array[String] = ["ember", "frost", "volt", "toxic", "void"]
const REPAP_UPGRADES: Array[String] = [
	"chain_lightning", "chain_frost", "extended_mag", "red_dot", "suppressor",
]
const ALL_TRAVERSAL_TOOLS: Array[String] = ["grapple", "jetpack", "portal"]

## Perk pool — Forgefall's OWN names/effects; reference-table prices are the
## balance reference (see header). Exactly one health perk.
const PERK_POOL: Array[Dictionary] = [
	{"id": "bulwark_brew", "name": "Bulwark Brew", "desc": "Max health 100 -> 250.", "cost": 2500, "effect": "health"},
	{"id": "swift_sip", "name": "Swift Sip", "desc": "Reload 50% faster.", "cost": 3000, "effect": "reload"},
	{"id": "double_drum", "name": "Double Drum", "desc": "Fire rate +33%.", "cost": 2000, "effect": "fire_rate"},
	{"id": "fleet_foot", "name": "Fleet Foot", "desc": "Sprint faster, longer.", "cost": 2000, "effect": "stamina"},
	{"id": "pack_mule", "name": "Pack Mule", "desc": "Carry a 3rd weapon.", "cost": 4000, "effect": "third_weapon"},
	{"id": "lifeline", "name": "Lifeline", "desc": "Revive faster; solo: revive yourself.", "cost": 500, "effect": "revive"},
	{"id": "deadeye", "name": "Deadeye Draught", "desc": "Tighter aim, steadier ADS.", "cost": 1500, "effect": "accuracy"},
	{"id": "flopper", "name": "Flopper Phial", "desc": "Immune to your own blasts; flop on dive.", "cost": 2000, "effect": "explosive_immunity"},
	{"id": "voltaic", "name": "Voltaic Cherry", "desc": "Reloading shocks nearby enemies.", "cost": 2000, "effect": "reload_shock"},
	{"id": "vulture", "name": "Vulture's Eye", "desc": "See drops through walls; more ammo.", "cost": 3000, "effect": "drops"},
	{"id": "tombstone", "name": "Tombstone Tonic", "desc": "Keep your gear when downed.", "cost": 2000, "effect": "keep_gear"},
	{"id": "ghost_twin", "name": "Ghost Twin", "desc": "A spectre revives you once.", "cost": 2000, "effect": "self_revive"},
]
const HEALTH_PERK_ID := "bulwark_brew"

## Weapon-scoped perks: the only perks whose live effect sits on a
## weapon instance, so the only ones a weapon change must re-apply.
## bulwark_brew is player-scoped (its +HP lives on the player and
## persists across weapons by itself — re-applying it per swap would
## stack +150 HP every time); the rest are stored-only for now.
const WEAPON_PERKS: Array[String] = ["double_drum", "swift_sip", "deadeye"]

## Perk-machine spots (5): Forgefall building names, all-original.
const MACHINE_SPOTS: Array[Dictionary] = [
	{"id": "bank", "name": "Ironhold Bank", "pos": Vector3(-20, 0, -7.2)},
	{"id": "smithy", "name": "Emberworks Smithy", "pos": Vector3(0, 0, -7.2)},
	{"id": "chapel", "name": "Chapel of Cinders", "pos": Vector3(20, 0, -7.2)},
	{"id": "tavern", "name": "Rusty Anvil Tavern", "pos": Vector3(-20, 0, 7.2)},
	{"id": "goods", "name": "Grain & Goods", "pos": Vector3(0, 0, 7.2)},
]

## Wall-buy chalk spots (4). The weapon on each is randomized per run.
const WALL_BUY_SPOTS: Array[Dictionary] = [
	{"id": "chalk_west", "pos": Vector3(-26, 0, -2)},
	{"id": "chalk_mid", "pos": Vector3(10, 0, -2)},
	{"id": "chalk_south", "pos": Vector3(-6, 0, 2)},
	{"id": "chalk_east", "pos": Vector3(26, 0, 2)},
]
## Wall-buy candidate pool (reference prices: 500 / 500 / 900 / 1000;
## ammo 250). Distinct per run.
const WALL_BUY_POOL: Array[Dictionary] = [
	{"weapon_id": "ar7", "price": 500, "ammo_price": 250},
	{"weapon_id": "sg12", "price": 500, "ammo_price": 250},
	{"weapon_id": "br3", "price": 900, "ammo_price": 250},
	{"weapon_id": "smg9", "price": 1000, "ammo_price": 250},
]

## Mystery Box spots (2). The box sits at one; teddy moves it.
const BOX_SPOTS: Array[Dictionary] = [
	{"id": "box_west", "pos": Vector3(-14, 0, 0)},
	{"id": "box_east", "pos": Vector3(14, 0, 0)},
]

## Buyable doors (reference-table costs): blocking volumes until bought.
const DOOR_DEFS: Array[Dictionary] = [
	{"id": "north_alley", "name": "North Alley Gate", "cost": 750, "pos": Vector3(-10, 0, -8), "size": Vector3(4, 3, 0.6)},
	{"id": "south_alley", "name": "South Alley Gate", "cost": 1000, "pos": Vector3(10, 0, 8), "size": Vector3(4, 3, 0.6)},
	{"id": "east_street", "name": "East Street Gate", "cost": 1250, "pos": Vector3(30, 0, 0), "size": Vector3(0.6, 3, 8)},
	{"id": "chapel_grounds", "name": "Chapel Grounds Gate", "cost": 1500, "pos": Vector3(20, 0, -8), "size": Vector3(4, 3, 0.6)},
]

## Barrier windows (6): boards the horde tears down, 10 pts per repair.
const BARRIER_DEFS: Array[Dictionary] = [
	{"id": "bar_bank", "pos": Vector3(-24, 0, -7.8)},
	{"id": "bar_smithy", "pos": Vector3(-14, 0, -7.8)},
	{"id": "bar_chapel", "pos": Vector3(4, 0, -7.8)},
	{"id": "bar_tavern", "pos": Vector3(-24, 0, 7.8)},
	{"id": "bar_goods", "pos": Vector3(4, 0, 7.8)},
	{"id": "bar_waystation", "pos": Vector3(24, 0, 7.8)},
]
const BARRIER_MAX_BOARDS := 6

## Town buildings (Forgefall's own names/art). Street runs along X.
const BUILDINGS: Array[Dictionary] = [
	{"name": "IRONHOLD BANK", "center": Vector3(-20, 0, -13), "size": Vector3(14, 7, 10), "color": Color(0.30, 0.38, 0.50)},
	{"name": "EMBERWORKS SMITHY", "center": Vector3(0, 0, -13), "size": Vector3(12, 6, 10), "color": Color(0.45, 0.28, 0.20)},
	{"name": "CHAPEL OF CINDERS", "center": Vector3(20, 0, -13), "size": Vector3(12, 8, 10), "color": Color(0.55, 0.55, 0.58)},
	{"name": "RUSTY ANVIL TAVERN", "center": Vector3(-20, 0, 13), "size": Vector3(14, 6, 10), "color": Color(0.42, 0.32, 0.22)},
	{"name": "GRAIN & GOODS", "center": Vector3(0, 0, 13), "size": Vector3(12, 6, 10), "color": Color(0.55, 0.50, 0.35)},
	{"name": "WAYSTATION", "center": Vector3(20, 0, 13), "size": Vector3(12, 6, 10), "color": Color(0.35, 0.42, 0.30)},
]
const INTERACT_RADIUS := 2.8
const SELF_REVIVE_DELAY := 3.0
const TRAVERSAL_SETTINGS_PATH := "user://zombies_settings.json"

# --- Run state --------------------------------------------------------------
static var _active := false
static var _traversal_enabled := false
static var _traversal_loaded := false

var running := false
var round_number := 0
var zombies_remaining := 0
var zombies_to_spawn := 0
var player_count := 1
var box_spot := 0
var seed_used := -1

var _players: Dictionary = {}       # player_id -> {points, perks, downed, pap}
var _machine_perks: Dictionary = {}  # machine_id -> perk_id
var _wall_buys: Dictionary = {}      # spot_id -> {weapon_id, price, ammo_price}
var _doors: Dictionary = {}           # door_id -> {open}
var _barriers: Dictionary = {}        # barrier_id -> {boards}
var _box_pool: Array[String] = []
var _rng := RandomNumberGenerator.new()
var _round_board_points := 0
var _self_revive_t := -1.0
var _self_revive_player := -1
var _enemy_track: Dictionary = {}    # instance_id -> {hp, dead}
var _hooked_wm: Node = null          # WeaponManager whose weapon_changed we follow

var _town: Node3D = null
var _shared_unit_box: BoxMesh = null
var _mat_cache := {}
var _interactables: Array[Dictionary] = []  # {node, kind, id, pos, label}
var _door_nodes: Dictionary = {}     # door_id -> {root, body}
var _barrier_nodes: Dictionary = {}  # barrier_id -> {planks}
var _machine_labels: Dictionary = {} # machine_id -> Label3D
var _box_nodes: Array = []           # [{root, glow, label}]
var _pap_label: Label3D = null


# --- Statics: active + traversal toggle -------------------------------------

## True while a Zombies run is live (any instance).
static func is_active() -> bool:
	return _active


## Forge building is never available in Zombies (ForgeGate is the
## real enforcement — Tower Defense allowlist; this mirrors it).
static func forge_allowed() -> bool:
	return not _active


## The menu toggle: ON = all three traversal tools allowed in Zombies.
## Default OFF. Persisted to user://zombies_settings.json.
static func is_traversal_enabled() -> bool:
	if not _traversal_loaded:
		_load_traversal()
	return _traversal_enabled


static func set_traversal_enabled(enabled: bool) -> void:
	_traversal_enabled = enabled
	_traversal_loaded = true
	_save_traversal()


## Test helper: drop the cached toggle so the next read reloads from
## disk (verifies the persistence round-trip without restarting).
static func reset_traversal_cache_for_tests() -> void:
	_traversal_loaded = false
	_traversal_enabled = false


static func _load_traversal() -> void:
	_traversal_loaded = true
	_traversal_enabled = false
	if not FileAccess.file_exists(TRAVERSAL_SETTINGS_PATH):
		return
	var data: Variant = JSON.parse_string(FileAccess.get_file_as_string(TRAVERSAL_SETTINGS_PATH))
	if data is Dictionary and (data as Dictionary).get("traversal_enabled") is bool:
		_traversal_enabled = bool((data as Dictionary).get("traversal_enabled"))


static func _save_traversal() -> void:
	var f := FileAccess.open(TRAVERSAL_SETTINGS_PATH, FileAccess.WRITE)
	if f == null:
		return
	f.store_string(JSON.stringify({"traversal_enabled": _traversal_enabled}))


## Traversal tools allowed in the CURRENT run: none in Zombies unless
## the toggle is ON (then all three). Outside Zombies, all three.
static func allowed_traversal_tools() -> Array[String]:
	if _active and not is_traversal_enabled():
		return []
	return ALL_TRAVERSAL_TOOLS.duplicate()


static func is_traversal_tool_allowed(tool: String) -> bool:
	return allowed_traversal_tools().has(tool)


## Jetpack contract for the movement worker: the jetpack fires only
## when this is true. (The player's own active-tool gate enforces it
## via the allowed set; this is the queryable form of the same rule.)
static func jetpack_allowed() -> bool:
	return is_traversal_tool_allowed("jetpack")


## Points table (pure — verifier-friendly, no instance needed).
static func points_for_kill(zone: String) -> int:
	match zone:
		"limb":
			return POINTS_KILL_LIMB
		"explosive":
			return POINTS_KILL_EXPLOSIVE
		"neck":
			return POINTS_KILL_NECK
		"headshot":
			return POINTS_KILL_HEADSHOT
		"melee":
			return POINTS_KILL_MELEE
		_:
			return POINTS_KILL_TORSO


## Barrier rebuild cap for a round: 40 -> 490 by round 11.
static func board_points_cap(round_n: int) -> int:
	return mini(BOARD_CAP_ROUND_1 + BOARD_CAP_PER_ROUND * maxi(round_n - 1, 0), BOARD_CAP_MAX)


# --- Lifecycle ---------------------------------------------------------------

func _ready() -> void:
	# Dedupe: GameModeManager.start() twice must not run two Zombies loops.
	if get_parent() != null:
		for sib in get_parent().get_children():
			if sib != self and sib is ZombiesMode:
				queue_free()
				return
	_connect_game_signals()
	start_run()


func _exit_tree() -> void:
	_active = false


func _connect_game_signals() -> void:
	if Game.has_signal("wave_started") and not Game.wave_started.is_connected(_on_wave_started):
		Game.wave_started.connect(_on_wave_started)
	if Game.has_signal("wave_cleared") and not Game.wave_cleared.is_connected(_on_wave_cleared):
		Game.wave_cleared.connect(_on_wave_cleared)
	if Game.has_signal("player_died") and not Game.player_died.is_connected(_on_player_died):
		Game.player_died.connect(_on_player_died)


## Start (or restart) a run. `seed` < 0 = random. Idempotent: a
## previous town/state is torn down first.
func start_run(seed: int = -1) -> void:
	_teardown_town()
	_players.clear()
	_enemy_track.clear()
	_round_board_points = 0
	_self_revive_t = -1.0
	_self_revive_player = -1
	round_number = 0
	zombies_remaining = 0
	zombies_to_spawn = 0
	box_spot = 0
	if seed >= 0:
		_rng.seed = seed
		seed_used = seed
	else:
		_rng.randomize()
		seed_used = _rng.seed
	_randomize_perks()
	_randomize_wall_buys()
	_init_doors_barriers()
	_box_pool = Arsenal.all_weapon_ids()
	_active = true
	running = true
	_build_town()
	apply_traversal_to_player()
	_hook_weapon_manager()
	_equip_starter()
	_announce("ZOMBIES", "BUY DOORS — PERKS — PACK-A-PUNCH — SURVIVE")
	zombies_started.emit()


func stop_run() -> void:
	running = false
	_active = false
	_self_revive_t = -1.0
	_self_revive_player = -1
	_teardown_town()


# --- Players / points --------------------------------------------------------

func _ensure_player(player_id: int) -> Dictionary:
	if not _players.has(player_id):
		_players[player_id] = {"points": 0, "perks": [], "downed": false, "pap": {}}
	return _players[player_id]


func get_points(player_id: int = 0) -> int:
	return int(_ensure_player(player_id).get("points", 0))


## MP co-op hooks (MP worker): apply REPLICATED state without
## re-running the local purchase logic. The host validates an action
## (door / revive / points) once; every peer then applies the same
## outcome through these hooks, so no peer spends twice or awards
## twice. Local purchases still go through buy_door / buy_perk /
## revive_player (the SP path) — these hooks are MP-only.
## Set a peer's points to an exact value (host broadcast).
func mp_set_points(peer_id: int, points: int) -> void:
	var p := _ensure_player(peer_id)
	p["points"] = maxi(0, points)
	points_changed.emit(peer_id, int(p["points"]))


## Open a door without spending (host already charged the buyer).
## Returns false when the door is unknown / already open.
func mp_open_door(door_id: String) -> bool:
	if not _doors.has(door_id) or is_door_open(door_id):
		return false
	(_doors[door_id] as Dictionary)["open"] = true
	if _door_nodes.has(door_id):
		var rec: Dictionary = _door_nodes[door_id]
		var root: Node = rec.get("root")
		var body: Node = rec.get("body")
		if root != null and is_instance_valid(root):
			(root as Node3D).visible = false
		if body != null and is_instance_valid(body):
			(body as CollisionObject3D).collision_layer = 0
			(body as CollisionObject3D).collision_mask = 0
	door_opened.emit(door_id)
	return true


## Set a peer's downed flag without the SP side effects (no perk
## strip, no self-revive timer, no run-over): the host already
## decided the outcome, this only mirrors it. Emits the matching
## signal on change.
func mp_set_downed(peer_id: int, downed: bool) -> void:
	var p := _ensure_player(peer_id)
	if bool(p.get("downed", false)) == downed:
		return
	p["downed"] = downed
	if downed:
		player_downed.emit(peer_id)
	else:
		player_revived.emit(peer_id)


## Move the Mystery Box to a spot (host broadcast after a teddy roll).
func mp_set_box_spot(spot_index: int) -> void:
	box_spot = clampi(spot_index, 0, maxi(BOX_SPOTS.size() - 1, 0))
	_update_box_visuals()
	box_moved.emit(box_spot)


func set_player_count(n: int) -> void:
	player_count = maxi(1, n)


func add_points(player_id: int, n: int) -> int:
	var p := _ensure_player(player_id)
	p["points"] = int(p.get("points", 0)) + n
	points_changed.emit(player_id, int(p["points"]))
	return int(p["points"])


func spend_points(player_id: int, n: int) -> bool:
	var p := _ensure_player(player_id)
	if int(p.get("points", 0)) < n:
		return false
	p["points"] = int(p.get("points", 0)) - n
	points_changed.emit(player_id, int(p["points"]))
	return true


func award_hit(player_id: int = 0) -> int:
	return add_points(player_id, POINTS_HIT)


func award_kill(player_id: int, zone: String) -> int:
	return add_points(player_id, points_for_kill(zone))


## Observed kill (polling path): award + decrement the round counter.
func register_kill(player_id: int, zone: String) -> int:
	var gained := award_kill(player_id, zone)
	zombies_remaining = maxi(0, zombies_remaining - 1)
	return gained


func award_board(player_id: int = 0) -> int:
	var cap := board_points_cap(maxi(round_number, 1))
	if _round_board_points >= cap:
		return 0
	var gained := mini(POINTS_BOARD, cap - _round_board_points)
	_round_board_points += gained
	return add_points(player_id, gained)


func award_carpenter(player_id: int = 0) -> int:
	for bid in _barriers.keys():
		(_barriers[bid] as Dictionary)["boards"] = BARRIER_MAX_BOARDS
		_update_barrier_visual(str(bid))
	return add_points(player_id, POINTS_CARPENTER)


func award_nuke(player_id: int = 0) -> int:
	return add_points(player_id, POINTS_NUKE)


# --- Perks -------------------------------------------------------------------

func _perk_def(perk_id: String) -> Dictionary:
	for p in PERK_POOL:
		if str(p.get("id", "")) == perk_id:
			return p
	return {}


func _randomize_perks() -> void:
	var pool := PERK_POOL.duplicate(true)
	# Shuffle by random index removal (RandomNumberGenerator has no shuffle).
	var shuffled: Array = []
	while not pool.is_empty():
		shuffled.append(pool.pop_at(_rng.randi_range(0, pool.size() - 1)))
	var picked: Array = []
	for i in mini(MACHINE_SPOTS.size(), shuffled.size()):
		picked.append(str((shuffled[i] as Dictionary).get("id", "")))
	if not picked.has(HEALTH_PERK_ID):
		picked[_rng.randi_range(0, picked.size() - 1)] = HEALTH_PERK_ID
	_machine_perks.clear()
	for i in MACHINE_SPOTS.size():
		var mid := str((MACHINE_SPOTS[i] as Dictionary).get("id", ""))
		_machine_perks[mid] = picked[i]
		if _machine_labels.has(mid):
			var def := _perk_def(picked[i])
			(_machine_labels[mid] as Label3D).text = "%s\n%d PTS" % [str(def.get("name", picked[i])), int(def.get("cost", 0))]


func machine_perk(machine_id: String) -> String:
	return str(_machine_perks.get(machine_id, ""))


func has_perk(player_id: int, perk_id: String) -> bool:
	return (ensure_player_perks(player_id)).has(perk_id)


func ensure_player_perks(player_id: int) -> Array:
	return _ensure_player(player_id).get("perks", [])


func owned_perks(player_id: int = 0) -> Array:
	return (_ensure_player(player_id).get("perks", []) as Array).duplicate()


## Solo/co-op revive-perk analog ("Lifeline"): 500 solo / 1500 co-op (reference).
func quick_revive_cost() -> int:
	return 500 if player_count <= 1 else 1500


func buy_perk(player_id: int, machine_id: String) -> Dictionary:
	var perk_id := machine_perk(machine_id)
	if perk_id.is_empty():
		return {"ok": false, "error": "no such perk machine"}
	var def := _perk_def(perk_id)
	if def.is_empty():
		return {"ok": false, "error": "unknown perk"}
	var p := _ensure_player(player_id)
	if bool(p.get("downed", false)):
		return {"ok": false, "error": "downed"}
	if has_perk(player_id, perk_id):
		return {"ok": false, "error": "already owned"}
	var cost := int(def.get("cost", 0))
	if perk_id == "lifeline":
		cost = quick_revive_cost()
	if not spend_points(player_id, cost):
		return {"ok": false, "error": "not enough points"}
	(p["perks"] as Array).append(perk_id)
	_apply_perk_effects(player_id, perk_id)
	_announce("PERK BOUGHT", str(def.get("name", perk_id)).to_upper())
	perk_bought.emit(player_id, perk_id)
	return {"ok": true, "perk_id": perk_id, "cost": cost}


## Best-effort live application. Health raises max HP + heals; fire
## rate / reload / accuracy scale the CURRENT weapon's live vars
## (WeaponBase reads rpm + reload_stages + spread per shot, so this
## takes effect immediately). Weapon perks are re-applied on every
## weapon change (see _on_weapon_changed), so they follow the player
## across slot swaps, wall buys and Mystery Box weapons. The other
## perks are stored (owned_perks) and their hooks (sprint /
## third-weapon / reload-shock / drops) are still deferred: they need
## the weapon/player workers' hooks, not a second perk system here.
func _apply_perk_effects(player_id: int, perk_id: String) -> void:
	var player := _find_player()
	if player == null or not is_instance_valid(player):
		return
	match perk_id:
		"bulwark_brew":
			if player.has_method("get_max_hp") and player.has_method("heal"):
				var cur := float(player.call("get_max_hp"))
				player.set("_class_max_hp", cur + 150.0)
				player.call("heal", 150.0)
		"double_drum":
			var w: Variant = _current_weapon(player)
			if w != null and w.get("rpm") is float:
				# REPLACE, never stack: scale the pristine stat (see
				# _perk_base), so re-application repeats exactly once.
				w.set("rpm", float(_perk_base(w).get("rpm", w.get("rpm"))) * 1.33)
		"swift_sip":
			var w2: Variant = _current_weapon(player)
			if w2 != null and w2.get("reload_stages") is Array:
				var stages: Array = (_perk_base(w2).get("reload_stages", w2.get("reload_stages")) as Array).duplicate()
				for i in stages.size():
					stages[i] = float(stages[i]) * 0.667
				w2.set("reload_stages", stages)
		"deadeye":
			var w3: Variant = _current_weapon(player)
			if w3 != null:
				var base3 := _perk_base(w3)
				if w3.get("spread_hip") is float:
					w3.set("spread_hip", float(base3.get("spread_hip", w3.get("spread_hip"))) * 0.75)
				if w3.get("spread_move") is float:
					w3.set("spread_move", float(base3.get("spread_move", w3.get("spread_move"))) * 0.75)


## Pristine (pre-perk) values of the perk-scaled stats, captured from
## the weapon instance itself the first time a perk touches it and
## kept as metadata on that instance — the capture-then-scale pattern
## Pack-a-Punch uses for base_damage. Every application scales the
## captured baseline, so re-applying (weapon change, or re-buying a
## perk after a down stripped it) REPLACES the modifiers instead of
## compounding them; a fresh weapon (wall buy / box / set_slot) has
## no metadata and simply captures its own untouched stats.
func _perk_base(w: Variant) -> Dictionary:
	if w.has_meta("zombies_perk_base"):
		return (w.get_meta("zombies_perk_base") as Dictionary).duplicate(true)
	var base := {}
	if w.get("rpm") is float:
		base["rpm"] = float(w.get("rpm"))
	if w.get("reload_stages") is Array:
		base["reload_stages"] = (w.get("reload_stages") as Array).duplicate()
	if w.get("spread_hip") is float:
		base["spread_hip"] = float(w.get("spread_hip"))
	if w.get("spread_move") is float:
		base["spread_move"] = float(w.get("spread_move"))
	w.set_meta("zombies_perk_base", base.duplicate(true))
	return base


## Re-apply every owned weapon perk to the CURRENT weapon, through
## the same _apply_perk_effects path a purchase uses. Player-scoped
## and stored-only perks are skipped: they never lived on a weapon.
func _reapply_weapon_perks(player_id: int) -> void:
	for perk_id in owned_perks(player_id):
		if WEAPON_PERKS.has(str(perk_id)):
			_apply_perk_effects(player_id, str(perk_id))


## Follow the local player's WeaponManager so weapon perks track
## weapon changes. Called from start_run and retried from _process
## until the player (and its manager) exist; re-hooks if the manager
## node is ever replaced. The local player is player 0 — the same
## player _apply_perk_effects has always targeted via _find_player.
func _hook_weapon_manager() -> void:
	var player := _find_player()
	if player == null or not is_instance_valid(player):
		return
	var wm := player.get_node_or_null("WeaponManager")
	if wm == null or not wm.has_signal("weapon_changed"):
		return
	if _hooked_wm == wm:
		return
	if _hooked_wm != null and is_instance_valid(_hooked_wm) \
			and _hooked_wm.is_connected("weapon_changed", _on_weapon_changed):
		_hooked_wm.disconnect("weapon_changed", _on_weapon_changed)
	_hooked_wm = wm
	if not wm.is_connected("weapon_changed", _on_weapon_changed):
		wm.connect("weapon_changed", _on_weapon_changed)


## WeaponManager.weapon_changed is the choke point every weapon
## change passes through: slot swaps (switch_to), wall buys and
## Mystery Box grants (give_weapon -> set_slot on the current slot)
## and loadout swaps (set_slot). A weapon granted into a non-current
## slot emits nothing then, but is covered when the player switches
## to it. Idempotent via _perk_base: each scaled stat ends at
## baseline x perk multiplier, exactly once, however often this runs.
func _on_weapon_changed(_display_name: String) -> void:
	_reapply_weapon_perks(0)


func _current_weapon(player: Node) -> Variant:
	var wm := player.get_node_or_null("WeaponManager")
	if wm == null or not wm.has_method("current_weapon"):
		return null
	return wm.call("current_weapon")


# --- Wall buys ---------------------------------------------------------------

func _randomize_wall_buys() -> void:
	var pool := WALL_BUY_POOL.duplicate(true)
	var shuffled: Array = []
	while not pool.is_empty():
		shuffled.append(pool.pop_at(_rng.randi_range(0, pool.size() - 1)))
	_wall_buys.clear()
	for i in WALL_BUY_SPOTS.size():
		var sid := str((WALL_BUY_SPOTS[i] as Dictionary).get("id", ""))
		_wall_buys[sid] = (shuffled[i] as Dictionary).duplicate(true)


func wall_buy(spot_id: String) -> Dictionary:
	return (_wall_buys.get(spot_id, {}) as Dictionary).duplicate(true)


func _player_has_weapon(player_id: int, weapon_id: String) -> bool:
	var player := _find_player()
	if player == null:
		return false
	var wm := player.get_node_or_null("WeaponManager")
	if wm == null or not wm.has_method("get_slot_weapon_id"):
		return false
	for slot in ["primary", "secondary", "prototype"]:
		if str(wm.call("get_slot_weapon_id", slot)) == weapon_id:
			return true
	return false


func buy_wall_weapon(player_id: int, spot_id: String) -> Dictionary:
	var def := wall_buy(spot_id)
	if def.is_empty():
		return {"ok": false, "error": "no such wall buy"}
	var weapon_id := str(def.get("weapon_id", ""))
	if _player_has_weapon(player_id, weapon_id):
		if not spend_points(player_id, int(def.get("ammo_price", 250))):
			return {"ok": false, "error": "not enough points"}
		var player := _find_player()
		if player != null:
			var wm := player.get_node_or_null("WeaponManager")
			if wm != null and wm.has_method("add_reserve_ammo"):
				wm.call("add_reserve_ammo", WALL_BUY_AMMO_RESERVE)
		return {"ok": true, "weapon_id": weapon_id, "ammo": true}
	if not spend_points(player_id, int(def.get("price", 0))):
		return {"ok": false, "error": "not enough points"}
	_give_weapon(player_id, weapon_id)
	return {"ok": true, "weapon_id": weapon_id, "ammo": false}


# --- Mystery Box -------------------------------------------------------------

func get_box_pool() -> Array[String]:
	return _box_pool.duplicate()


func roll_box(force_teddy: bool = false, forced_index: int = -1) -> Dictionary:
	# A forced index is a deterministic roll: no teddy chance.
	var is_teddy := force_teddy or (forced_index < 0 and _rng.randf() < TEDDY_CHANCE)
	if is_teddy:
		box_spot = 1 - box_spot
		_update_box_visuals()
		box_moved.emit(box_spot)
		return {"teddy": true, "weapon_id": ""}
	if _box_pool.is_empty():
		return {"teddy": false, "weapon_id": ""}
	var idx := forced_index if forced_index >= 0 and forced_index < _box_pool.size() else _rng.randi_range(0, _box_pool.size() - 1)
	return {"teddy": false, "weapon_id": _box_pool[idx]}


func buy_box(player_id: int, force_teddy: bool = false, forced_index: int = -1) -> Dictionary:
	if not spend_points(player_id, BOX_COST):
		return {"ok": false, "error": "not enough points"}
	var roll := roll_box(force_teddy, forced_index)
	if bool(roll.get("teddy", false)):
		_announce("TEDDY BEAR!", "THE BOX MOVES...")
		return {"ok": true, "teddy": true, "weapon_id": ""}
	_give_weapon(player_id, str(roll.get("weapon_id", "")))
	_announce("MYSTERY BOX", str(roll.get("weapon_id", "")).to_upper())
	return {"ok": true, "teddy": false, "weapon_id": str(roll.get("weapon_id", ""))}


# --- Pack-a-Punch ------------------------------------------------------------

func _pap_for(player_id: int, slot: String) -> Dictionary:
	var p := _ensure_player(player_id)
	var pap_all: Dictionary = p.get("pap", {})
	if not pap_all.has(slot):
		pap_all[slot] = {"level": 0, "element": "", "damage_mult": 1.0,
			"base_damage": 0.0, "upgrade": ""}
	return pap_all[slot]


func pap_state(player_id: int, slot: String = "primary") -> Dictionary:
	return (_pap_for(player_id, slot) as Dictionary).duplicate(true)


func buy_pap(player_id: int, slot: String = "primary") -> Dictionary:
	var pap := _pap_for(player_id, slot)
	var level := int(pap.get("level", 0))
	if level == 0:
		if not spend_points(player_id, PAP_COST):
			return {"ok": false, "error": "not enough points"}
		pap["level"] = 1
		pap["element"] = ELEMENTS[_rng.randi_range(0, ELEMENTS.size() - 1)]
		pap["damage_mult"] = 2.0
		var w: Variant = _slot_weapon(player_id, slot)
		if w != null and w.get("damage") is float:
			pap["base_damage"] = float(w.get("damage"))
		_apply_pap(player_id, slot)
		pap_upgraded.emit(player_id, slot, 1)
		_announce("PACK-A-PUNCHED", str(pap.get("element", "")).to_upper())
		return {"ok": true, "level": 1, "element": str(pap.get("element", ""))}
	if level == 1:
		if not spend_points(player_id, REPAP_COST):
			return {"ok": false, "error": "not enough points"}
		pap["level"] = 2
		pap["upgrade"] = REPAP_UPGRADES[_rng.randi_range(0, REPAP_UPGRADES.size() - 1)]
		_apply_pap(player_id, slot)
		pap_upgraded.emit(player_id, slot, 2)
		_announce("RE-PACKED", str(pap.get("upgrade", "")).to_upper())
		return {"ok": true, "level": 2, "upgrade": str(pap.get("upgrade", ""))}
	return {"ok": false, "error": "already max Pack-a-Punch"}


func _slot_weapon(player_id: int, slot: String) -> Variant:
	var player := _find_player()
	if player == null:
		return null
	var wm := player.get_node_or_null("WeaponManager")
	if wm == null or not wm.has_method("get_slot_weapon"):
		return null
	return wm.call("get_slot_weapon", slot)


func _apply_pap(player_id: int, slot: String) -> void:
	var pap := _pap_for(player_id, slot)
	var w: Variant = _slot_weapon(player_id, slot)
	if w == null:
		return
	var base := float(pap.get("base_damage", 0.0))
	if base <= 0.0 and w.get("damage") is float:
		base = float(w.get("damage"))
		pap["base_damage"] = base
	if base > 0.0:
		w.set("damage", base * float(pap.get("damage_mult", 1.0)))
	if str(pap.get("element", "")) != "":
		w.set_meta("pap_element", str(pap.get("element", "")))
	if str(pap.get("upgrade", "")) != "":
		w.set_meta("pap_upgrade", str(pap.get("upgrade", "")))


## The MP co-op layer (MPModes) when an MP match is running, else
## null. SP runs never see it. The parent check comes first: in MP
## this mode node is a CHILD of its MPModes, so the parent is exactly
## this peer's layer even when several MPModes share one tree
## (headless two-peer sims).
func _mp_layer() -> Node:
	var p := get_parent()
	if p != null and p.has_method("start_mp"):
		return p
	if not is_inside_tree():
		return null
	return get_tree().get_first_node_in_group("mp_modes")


# --- Doors / barriers --------------------------------------------------------

func _init_doors_barriers() -> void:
	_doors.clear()
	for d in DOOR_DEFS:
		_doors[str(d.get("id", ""))] = {"open": false}
	_barriers.clear()
	for b in BARRIER_DEFS:
		_barriers[str(b.get("id", ""))] = {"boards": BARRIER_MAX_BOARDS}


func is_door_open(door_id: String) -> bool:
	var d: Dictionary = _doors.get(door_id, {})
	return bool(d.get("open", false))


func door_cost(door_id: String) -> int:
	for d in DOOR_DEFS:
		if str(d.get("id", "")) == door_id:
			return int(d.get("cost", 0))
	return 0


func buy_door(player_id: int, door_id: String) -> Dictionary:
	# MP worker: on an MP CLIENT the door purchase is host-validated
	# (the host checks the buyer's mirrored points, opens the door,
	# and broadcasts it). The client never opens it locally — it
	# forwards the request and reports "mp_pending"; the door opens
	# on this peer when the host's broadcast lands (mp_open_door).
	# Host + SP run the existing path below unchanged.
	var mp := _mp_layer()
	if mp != null and bool(mp.get("running")) and not bool(mp.get("is_host")):
		if mp.has_method("request_door"):
			mp.call("request_door", door_id)
		return {"ok": false, "error": "mp_pending"}
	if not _doors.has(door_id):
		return {"ok": false, "error": "no such door"}
	if is_door_open(door_id):
		return {"ok": false, "error": "already open"}
	var cost := door_cost(door_id)
	if not spend_points(player_id, cost):
		return {"ok": false, "error": "not enough points"}
	(_doors[door_id] as Dictionary)["open"] = true
	if _door_nodes.has(door_id):
		var rec: Dictionary = _door_nodes[door_id]
		var root: Node = rec.get("root")
		var body: Node = rec.get("body")
		if root != null and is_instance_valid(root):
			(root as Node3D).visible = false
		if body != null and is_instance_valid(body):
			(body as CollisionObject3D).collision_layer = 0
			(body as CollisionObject3D).collision_mask = 0
	door_opened.emit(door_id)
	_announce("DOOR OPENED", door_id.to_upper())
	return {"ok": true, "door_id": door_id, "cost": cost}


func barrier_boards(barrier_id: String) -> int:
	var b: Dictionary = _barriers.get(barrier_id, {})
	return int(b.get("boards", 0))


func repair_board(player_id: int, barrier_id: String) -> Dictionary:
	if not _barriers.has(barrier_id):
		return {"ok": false, "error": "no such barrier"}
	if barrier_boards(barrier_id) >= BARRIER_MAX_BOARDS:
		return {"ok": false, "error": "barrier full"}
	(_barriers[barrier_id] as Dictionary)["boards"] = barrier_boards(barrier_id) + 1
	_update_barrier_visual(barrier_id)
	var gained := award_board(player_id)
	return {"ok": true, "boards": barrier_boards(barrier_id), "points": gained}


## Enemy worker calls this when the horde tears a board off.
func damage_barrier(barrier_id: String, n: int = 1) -> void:
	if not _barriers.has(barrier_id):
		return
	(_barriers[barrier_id] as Dictionary)["boards"] = maxi(0, barrier_boards(barrier_id) - n)
	_update_barrier_visual(barrier_id)


# --- Down / revive -----------------------------------------------------------

func is_downed(player_id: int = 0) -> bool:
	return bool(_ensure_player(player_id).get("downed", false))


func down_player(player_id: int = 0) -> bool:
	var p := _ensure_player(player_id)
	if bool(p.get("downed", false)):
		return false
	var had_lifeline := has_perk(player_id, "lifeline")
	var had_ghost := has_perk(player_id, "ghost_twin")
	p["downed"] = true
	# Downing strips perks (classic rules). PAP on weapons is kept.
	p["perks"] = []
	player_downed.emit(player_id)
	if (had_lifeline or had_ghost) and player_count <= 1:
		_self_revive_t = SELF_REVIVE_DELAY
		_self_revive_player = player_id
		_announce("DOWNED", "SELF-REVIVE IN %ds..." % int(SELF_REVIVE_DELAY))
		return true
	if player_count <= 1:
		_announce("DOWNED", "RUN OVER")
		zombies_run_over.emit()
	return true


func revive_player(reviver_id: int, downed_id: int) -> Dictionary:
	var d := _ensure_player(downed_id)
	if not bool(d.get("downed", false)):
		return {"ok": false, "error": "not downed"}
	var awarded := int(int(d.get("points", 0)) * REVIVE_SHARE)
	d["downed"] = false
	add_points(reviver_id, awarded)
	player_revived.emit(downed_id)
	_announce("REVIVED", "+%d PTS" % awarded)
	return {"ok": true, "awarded": awarded}


# --- Rounds ------------------------------------------------------------------

func start_round(n: int) -> void:
	round_number = n
	_round_board_points = 0
	zombies_to_spawn = mini(6 + 5 * (n - 1), 60)
	zombies_remaining = zombies_to_spawn
	round_changed.emit(n)
	_announce("ROUND %d" % n, "%d HOSTILES INBOUND" % zombies_to_spawn)


func _on_wave_started(n: int) -> void:
	if running:
		start_round(n)


func _on_wave_cleared(n: int) -> void:
	if running:
		round_cleared.emit(n)


func _on_player_died() -> void:
	if running:
		down_player(0)


# --- Traversal toggle application -------------------------------------------

## Hands the toggle's allowed-set to the player via the movement
## worker's API. OFF -> [] (active tool falls back to "none": no
## tools fire). ON -> all three allowed; a "none" active tool is
## restored to grapple so something fires. False = no player yet.
## Static: it uses only the toggle state + the passed player, so
## ZombiesSetup and tests can apply it without a mode instance.
static func apply_traversal_to_player(player: Node = null) -> bool:
	var p: Node = player
	if p == null:
		# Static context: no get_tree() — reach the tree via the main loop.
		var loop := Engine.get_main_loop()
		if loop is SceneTree:
			var ps := (loop as SceneTree).get_nodes_in_group("player")
			if not ps.is_empty():
				p = ps[0]
	if p == null or not is_instance_valid(p):
		return false
	if p.has_method("set_allowed_traversal_tools"):
		p.call("set_allowed_traversal_tools", allowed_traversal_tools())
		if is_traversal_enabled() and p.has_method("get_traversal_tool") \
				and str(p.call("get_traversal_tool")) == "none" \
				and p.has_method("set_traversal_tool"):
			p.call("set_traversal_tool", "grapple")
		return true
	return false


# --- Interaction --------------------------------------------------------------

func _find_player() -> Node:
	if not is_inside_tree():
		return null
	var ps := get_tree().get_nodes_in_group("player")
	if ps.is_empty():
		return null
	return ps[0]


func _give_weapon(_player_id: int, weapon_id: String) -> bool:
	var player := _find_player()
	if player == null:
		return false
	var wm := player.get_node_or_null("WeaponManager")
	if wm == null or not wm.has_method("give_weapon"):
		return false
	wm.call("give_weapon", weapon_id)
	return true


func _equip_starter() -> void:
	var player := _find_player()
	if player == null:
		return
	var wm := player.get_node_or_null("WeaponManager")
	if wm != null and wm.has_method("set_slot"):
		wm.call("set_slot", "primary", STARTER_WEAPON)


func get_interact_prompt() -> String:
	var player := _find_player()
	if player == null or not (player is Node3D):
		return ""
	var ppos := (player as Node3D).global_position
	var best: Dictionary = {}
	var best_d := INF
	for it in _interactables:
		var ipos: Vector3 = it.get("pos")
		var d := ipos.distance_to(ppos)
		if d < best_d:
			best_d = d
			best = it
	if best.is_empty() or best_d > INTERACT_RADIUS:
		return ""
	return _prompt_for(str(best.get("kind", "")), str(best.get("id", "")))


func _prompt_for(kind: String, id: String) -> String:
	match kind:
		"door":
			if is_door_open(id):
				return "DOOR OPEN"
			return "BUY DOOR — %d PTS" % door_cost(id)
		"perk":
			var pid := machine_perk(id)
			var def := _perk_def(pid)
			if has_perk(0, pid):
				return "%s — OWNED" % str(def.get("name", pid))
			var cost := int(def.get("cost", 0))
			if pid == "lifeline":
				cost = quick_revive_cost()
			return "BUY %s — %d PTS" % [str(def.get("name", pid)), cost]
		"wallbuy":
			var def := wall_buy(id)
			return "BUY %s — %d PTS" % [str(def.get("weapon_id", "?")).to_upper(), int(def.get("price", 0))]
		"box":
			return "MYSTERY BOX — 950 PTS"
		"pap":
			var pap := _pap_for(0, "primary")
			if int(pap.get("level", 0)) == 0:
				return "PACK-A-PUNCH — 5000 PTS"
			if int(pap.get("level", 0)) == 1:
				return "RE-PACK — 2000 PTS"
			return "PACK-A-PUNCH — MAX"
		"barrier":
			if barrier_boards(id) >= BARRIER_MAX_BOARDS:
				return "BARRIER FULL"
			return "REPAIR BARRIER — 10 PTS"
	return ""


func activate_nearest_interact(player_id: int = 0) -> Dictionary:
	var player := _find_player()
	if player == null or not (player is Node3D):
		return {"ok": false, "error": "no player"}
	var ppos := (player as Node3D).global_position
	var best: Dictionary = {}
	var best_d := INF
	for it in _interactables:
		var ipos: Vector3 = it.get("pos")
		var d := ipos.distance_to(ppos)
		if d < best_d:
			best_d = d
			best = it
	if best.is_empty() or best_d > INTERACT_RADIUS:
		return {"ok": false, "error": "nothing in reach"}
	return activate_interact(player_id, str(best.get("kind", "")), str(best.get("id", "")))


func activate_interact(player_id: int, kind: String, id: String) -> Dictionary:
	match kind:
		"door":
			return buy_door(player_id, id)
		"perk":
			return buy_perk(player_id, id)
		"wallbuy":
			return buy_wall_weapon(player_id, id)
		"box":
			return buy_box(player_id)
		"pap":
			return buy_pap(player_id, "primary")
		"barrier":
			return repair_board(player_id, id)
	return {"ok": false, "error": "unknown interactable"}


# --- Per-frame: enemy polling + interact input + self-revive ---------------

func _process(delta: float) -> void:
	if not running or not is_inside_tree():
		return
	if _hooked_wm == null:
		_hook_weapon_manager()
	_poll_enemies()
	if _self_revive_t > 0.0:
		_self_revive_t -= delta
		if _self_revive_t <= 0.0:
			_do_self_revive()
	if InputMap.has_action("interact") and Input.is_action_just_pressed("interact"):
		activate_nearest_interact(0)


func _do_self_revive() -> void:
	var who := _self_revive_player
	_self_revive_player = -1
	if who < 0:
		who = 0
	var p := _ensure_player(who)
	p["downed"] = false
	var player := _find_player()
	if player != null and player.has_method("respawn") and player is Node3D:
		player.call("respawn", (player as Node3D).global_position)
	player_revived.emit(who)
	_announce("BACK ON YOUR FEET", "PERKS LOST")


func _poll_enemies() -> void:
	var live_ids := {}
	for e in get_tree().get_nodes_in_group("enemy"):
		if not (e is Node):
			continue
		var id := e.get_instance_id()
		live_ids[id] = true
		var hp_v: Variant = e.get("hp")
		var dead_v: Variant = e.get("dead")
		if not (hp_v is float or hp_v is int) or not (dead_v is bool):
			continue
		var hp := float(hp_v)
		var dead := bool(dead_v)
		if not _enemy_track.has(id):
			_enemy_track[id] = {"hp": hp, "dead": dead}
			continue
		var prev: Dictionary = _enemy_track[id]
		if dead and not bool(prev.get("dead", false)):
			var hs_v: Variant = e.get("headshot_last")
			var zone := "headshot" if (hs_v is bool and bool(hs_v)) else "torso"
			register_kill(0, zone)
			prev["dead"] = true
			prev["hp"] = hp
		elif not dead and hp < float(prev.get("hp", hp)) - 0.001:
			award_hit(0)
			prev["hp"] = hp
		elif hp > float(prev.get("hp", hp)) + 0.001:
			prev["hp"] = hp
	for id in _enemy_track.keys():
		if not live_ids.has(id):
			_enemy_track.erase(id)


# --- Town construction ---------------------------------------------------------

func _teardown_town() -> void:
	if _town != null and is_instance_valid(_town):
		_town.free()
	_town = null
	_interactables.clear()
	_door_nodes.clear()
	_barrier_nodes.clear()
	_machine_labels.clear()
	_box_nodes.clear()
	_pap_label = null


func _mat(color: Color, emissive: Color = Color(0, 0, 0), energy: float = 0.0) -> StandardMaterial3D:
	# Shared-material cache: hundreds of voxel boxes share a handful
	# of materials instead of allocating one per box.
	var key := "%s|%s|%f" % [color.to_html(), emissive.to_html(), energy]
	if _mat_cache.has(key):
		return _mat_cache[key]
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	if energy > 0.0:
		m.emission_enabled = true
		m.emission = emissive
		m.emission_energy_multiplier = energy
	_mat_cache[key] = m
	return m


func _box_mesh(parent: Node, size: Vector3, pos: Vector3, material: StandardMaterial3D) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	# One shared unit box, scaled per instance: same voxel look, far
	# less mesh memory than a unique BoxMesh per prop.
	if _shared_unit_box == null:
		_shared_unit_box = BoxMesh.new()
		_shared_unit_box.size = Vector3.ONE
	mi.mesh = _shared_unit_box
	mi.scale = size
	mi.material_override = material
	mi.position = pos
	parent.add_child(mi)
	return mi


func _solid(parent: Node, size: Vector3, pos: Vector3, material: StandardMaterial3D) -> StaticBody3D:
	var body := StaticBody3D.new()
	var shape := CollisionShape3D.new()
	var bs := BoxShape3D.new()
	bs.size = size
	shape.shape = bs
	body.add_child(shape)
	body.position = pos
	parent.add_child(body)
	_box_mesh(body, size, Vector3.ZERO, material)
	return body


func _label(parent: Node, text: String, pos: Vector3, size: int = 32) -> Label3D:
	var l := Label3D.new()
	l.text = text
	l.position = pos
	l.font_size = size
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	parent.add_child(l)
	return l


func _interact(parent: Node, kind: String, id: String, pos: Vector3) -> void:
	var area := Area3D.new()
	area.name = "Interact_%s_%s" % [kind, id]
	var shape := CollisionShape3D.new()
	var ss := SphereShape3D.new()
	ss.radius = 2.0
	shape.shape = ss
	area.add_child(shape)
	area.position = pos
	parent.add_child(area)
	_interactables.append({"node": area, "kind": kind, "id": id, "pos": pos})


func _build_town() -> void:
	_town = Node3D.new()
	_town.name = "ZombiesTown"
	add_child(_town)
	# Street slab + sidewalks + alley slabs (all visual; the flat map
	# ground underneath is the walk surface).
	_box_mesh(_town, Vector3(72, 0.2, 10), Vector3(0, 0.05, 0), _mat(Color(0.16, 0.16, 0.18)))
	_box_mesh(_town, Vector3(72, 0.15, 3), Vector3(0, 0.07, 6.5), _mat(Color(0.30, 0.29, 0.27)))
	_box_mesh(_town, Vector3(72, 0.15, 3), Vector3(0, 0.07, -6.5), _mat(Color(0.30, 0.29, 0.27)))
	for alley_x in [-9.5, 10.0]:
		for alley_z in [-13.0, 13.0]:
			_box_mesh(_town, Vector3(3, 0.12, 10), Vector3(alley_x, 0.06, alley_z), _mat(Color(0.20, 0.19, 0.18)))
	# Buildings: HOLLOW shells with enterable interiors (same
	# footprints / placements as the reference layout — the layout is
	# 1:1, the contents are all Forgefall-original).
	for b in BUILDINGS:
		_build_building(b)
	_build_street_dressing()
	# Doors (blocking volumes until bought).
	for d in DOOR_DEFS:
		var did := str(d.get("id", ""))
		var dpos: Vector3 = d.get("pos")
		var dsize: Vector3 = d.get("size")
		var root := Node3D.new()
		root.name = "Door_" + did
		root.position = dpos
		_town.add_child(root)
		var body := _solid(root, dsize, Vector3(0, dsize.y * 0.5, 0), _mat(Color(0.45, 0.30, 0.12)))
		_label(root, "%s\n%d PTS" % [str(d.get("name", did)).to_upper(), int(d.get("cost", 0))], Vector3(0, dsize.y + 1.0, 0), 28)
		_door_nodes[did] = {"root": root, "body": body}
		_interact(_town, "door", did, dpos)
	# Perk machines.
	for m in MACHINE_SPOTS:
		var mid := str(m.get("id", ""))
		var mpos: Vector3 = m.get("pos")
		_box_mesh(_town, Vector3(1.4, 2.0, 0.8), mpos + Vector3(0, 1.0, 0), _mat(Color(0.15, 0.55, 0.45), Color(0.1, 0.8, 0.6), 1.2))
		var pid := machine_perk(mid)
		var def := _perk_def(pid)
		var lbl := _label(_town, "%s\n%d PTS" % [str(def.get("name", pid)), int(def.get("cost", 0))], mpos + Vector3(0, 2.8, 0), 28)
		_machine_labels[mid] = lbl
		_interact(_town, "perk", mid, mpos)
	# Wall-buy chalk spots.
	for s in WALL_BUY_SPOTS:
		var sid := str(s.get("id", ""))
		var spos: Vector3 = s.get("pos")
		_box_mesh(_town, Vector3(1.2, 1.6, 0.2), spos + Vector3(0, 0.8, 0), _mat(Color(0.75, 0.75, 0.72)))
		var def := wall_buy(sid)
		_label(_town, "%s\n%d PTS" % [str(def.get("weapon_id", "?")).to_upper(), int(def.get("price", 0))], spos + Vector3(0, 2.2, 0), 26)
		_interact(_town, "wallbuy", sid, spos)
	# Mystery Box spots (2).
	for i in BOX_SPOTS.size():
		var spot: Dictionary = BOX_SPOTS[i]
		var bpos: Vector3 = spot.get("pos")
		var root := Node3D.new()
		root.name = "MysteryBox_%d" % i
		root.position = bpos
		_town.add_child(root)
		_box_mesh(root, Vector3(1.6, 1.2, 1.2), Vector3(0, 0.6, 0), _mat(Color(0.35, 0.20, 0.55), Color(0.5, 0.2, 0.9), 0.8))
		var glow := _box_mesh(root, Vector3(1.8, 0.15, 1.4), Vector3(0, 1.35, 0), _mat(Color(1, 0.9, 0.3), Color(1, 0.85, 0.2), 2.5))
		var lbl := _label(root, "MYSTERY BOX\n950 PTS", Vector3(0, 2.1, 0), 28)
		_box_nodes.append({"root": root, "glow": glow, "label": lbl})
		_interact(_town, "box", str(spot.get("id", "")), bpos)
	_update_box_visuals()
	# Pack-a-Punch: central exposed plaza pedestal.
	var pap_root := Node3D.new()
	pap_root.name = "PackAPunch"
	pap_root.position = Vector3(0, 0, 0)
	_town.add_child(pap_root)
	var cyl := MeshInstance3D.new()
	var cm := CylinderMesh.new()
	cm.top_radius = 1.2
	cm.bottom_radius = 1.5
	cm.height = 0.5
	cyl.mesh = cm
	cyl.material_override = _mat(Color(0.25, 0.25, 0.30), Color(1.0, 0.48, 0.11), 1.5)
	cyl.position.y = 0.25
	pap_root.add_child(cyl)
	_pap_label = _label(pap_root, "PACK-A-PUNCH\n5000 PTS", Vector3(0, 2.2, 0), 30)
	_interact(_town, "pap", "pap", Vector3(0, 0, 0))
	var pap_light := OmniLight3D.new()
	pap_light.name = "PapLight"
	pap_light.position = Vector3(0, 2.6, 0)
	pap_light.light_color = Color(1.0, 0.55, 0.15)
	pap_light.light_energy = 1.6
	pap_light.omni_range = 13.0
	pap_light.shadow_enabled = false
	_town.add_child(pap_light)
	# Barrier windows (6): frame + planks.
	for b in BARRIER_DEFS:
		var bid := str(b.get("id", ""))
		var bpos: Vector3 = b.get("pos")
		_box_mesh(_town, Vector3(2.2, 1.8, 0.2), bpos + Vector3(0, 1.2, 0), _mat(Color(0.30, 0.22, 0.15)))
		var planks: Array = []
		for i in BARRIER_MAX_BOARDS:
			var plank := _box_mesh(_town, Vector3(2.0, 0.22, 0.1),
				bpos + Vector3(0, 0.45 + float(i) * 0.28, 0.15), _mat(Color(0.55, 0.42, 0.28)))
			planks.append(plank)
		_barrier_nodes[bid] = {"planks": planks}
		_interact(_town, "barrier", bid, bpos)


# --- Town remake: hollow buildings, interiors, street dressing ----------
# Layout is 1:1 with the reference (same footprints / placements /
# beats); every item, prop, sign, and interior is Forgefall-original
# voxel work. Buildings are hollow shells: segmented front walls with
# a doorway gap, solid back/side walls, a room-divider partition with
# a wide gap, a visual-only roof, one interior light each, and
# per-building props. Street dressing is visual-only except for a
# few solid crates / cart beds / planters, all placed clear of
# spawns, interact points, and door volumes.

## One prop box. `solid` props get a StaticBody3D (they block);
## visual props are mesh-only (they never block movement).
func _prop(parent: Node, size: Vector3, pos: Vector3, material: StandardMaterial3D, solid: bool, prop_name: String) -> Node:
	if solid:
		var body := _solid(parent, size, pos, material)
		body.name = prop_name
		return body
	var mi := _box_mesh(parent, size, pos, material)
	mi.name = prop_name
	return mi


func _build_building(b: Dictionary) -> void:
	var center: Vector3 = b.get("center")
	var size: Vector3 = b.get("size")
	var col: Color = b.get("color")
	var w := size.x
	var h := size.y
	var d := size.z
	var facing := 1.0 if center.z < 0 else -1.0  # toward the street (z = 0)
	var front_z := center.z + facing * d * 0.5
	var back_z := center.z - facing * d * 0.5
	var x0 := center.x - w * 0.5
	var x1 := center.x + w * 0.5
	var wall_t := 0.4
	# Doorway is offset +3 m from the building centre so the perk
	# machine (which sits at the centre, in front of the facade)
	# never blocks the entrance.
	var door_x := center.x + 3.0
	var door_w := 2.0
	var door_h := 2.6
	var key := str(b.get("name", "")).to_lower()
	var root := Node3D.new()
	root.name = "Building_" + key.replace(" ", "_").replace("&", "and")
	_town.add_child(root)
	var shell := Node3D.new()
	shell.name = "Shell"
	root.add_child(shell)
	var interior := Node3D.new()
	interior.name = "Interior"
	root.add_child(interior)
	# Interior floor (visual).
	var floor := _box_mesh(interior, Vector3(w - 0.8, 0.2, d - 0.8),
		center + Vector3(0, 0.1, 0), _mat(Color(0.38, 0.32, 0.26)))
	floor.name = "InteriorProp_Floor"
	# Front wall: two solid segments flanking the doorway + lintel.
	var left_w := (door_x - door_w * 0.5) - x0
	if left_w > 0.05:
		var seg := _solid(shell, Vector3(left_w, h, wall_t),
			Vector3(x0 + left_w * 0.5, h * 0.5, front_z), _mat(col))
		seg.name = "WallFrontLeft"
		if left_w >= 1.6:
			var win := _box_mesh(shell, Vector3(minf(1.4, left_w - 0.6), 1.2, 0.12),
				Vector3(x0 + left_w * 0.5, 1.9, front_z + facing * 0.28),
				_mat(Color(1.0, 0.72, 0.30), Color(1.0, 0.65, 0.25), 1.6))
			win.name = "WindowFrontLeft"
	var right_w := x1 - (door_x + door_w * 0.5)
	if right_w > 0.05:
		var seg2 := _solid(shell, Vector3(right_w, h, wall_t),
			Vector3(door_x + door_w * 0.5 + right_w * 0.5, h * 0.5, front_z), _mat(col))
		seg2.name = "WallFrontRight"
		if right_w >= 1.6:
			var win2 := _box_mesh(shell, Vector3(minf(1.4, right_w - 0.6), 1.2, 0.12),
				Vector3(door_x + door_w * 0.5 + right_w * 0.5, 1.9, front_z + facing * 0.28),
				_mat(Color(1.0, 0.72, 0.30), Color(1.0, 0.65, 0.25), 1.6))
			win2.name = "WindowFrontRight"
	var lintel := _solid(shell, Vector3(door_w, h - door_h, wall_t),
		Vector3(door_x, door_h + (h - door_h) * 0.5, front_z), _mat(col))
	lintel.name = "WallLintel"
	var frame_l := _box_mesh(shell, Vector3(0.25, door_h + 0.1, 0.55),
		Vector3(door_x - door_w * 0.5 - 0.125, (door_h + 0.1) * 0.5, front_z),
		_mat(Color(0.25, 0.19, 0.12)))
	frame_l.name = "DoorFrameLeft"
	var frame_r := _box_mesh(shell, Vector3(0.25, door_h + 0.1, 0.55),
		Vector3(door_x + door_w * 0.5 + 0.125, (door_h + 0.1) * 0.5, front_z),
		_mat(Color(0.25, 0.19, 0.12)))
	frame_r.name = "DoorFrameRight"
	# Back + side walls (solid).
	var back := _solid(shell, Vector3(w, h, wall_t),
		Vector3(center.x, h * 0.5, back_z), _mat(col))
	back.name = "WallBack"
	var side_w := _solid(shell, Vector3(wall_t, h, d),
		Vector3(x0, h * 0.5, center.z), _mat(col))
	side_w.name = "WallSideWest"
	var side_e := _solid(shell, Vector3(wall_t, h, d),
		Vector3(x1, h * 0.5, center.z), _mat(col))
	side_e.name = "WallSideEast"
	# Roof: visual only (walls already enclose; no roof collision).
	var roof := _box_mesh(shell, Vector3(w + 0.6, 0.4, d + 0.6),
		Vector3(center.x, h + 0.2, center.z), _mat(col.darkened(0.25)))
	roof.name = "Roof"
	# Room divider: solid partition with a wide 2.4 m gap at mid-depth
	# (reads as two rooms; the gap keeps the horde able to follow).
	var px := center.x - 2.5
	var gap_half := 1.2
	var z_lo := minf(back_z, front_z)
	var z_hi := maxf(back_z, front_z)
	var seg_a_len := (center.z - gap_half) - z_lo
	var seg_b_len := z_hi - (center.z + gap_half)
	var part_a := _solid(shell, Vector3(0.3, 2.6, seg_a_len),
		Vector3(px, 1.3, z_lo + seg_a_len * 0.5), _mat(col.darkened(0.1)))
	part_a.name = "PartitionA"
	var part_b := _solid(shell, Vector3(0.3, 2.6, seg_b_len),
		Vector3(px, 1.3, center.z + gap_half + seg_b_len * 0.5), _mat(col.darkened(0.1)))
	part_b.name = "PartitionB"
	# Sign + awning over the doorway (Forgefall-original text).
	var sign := _label(root, str(b.get("name", "")),
		center + Vector3(0, h + 0.8, facing * (d * 0.5 + 0.4)), 40)
	sign.name = "BuildingSign"
	var awning := _box_mesh(shell, Vector3(door_w + 1.0, 0.15, 1.4),
		Vector3(door_x, 2.95, front_z + facing * 0.8), _mat(Color(0.45, 0.25, 0.15)))
	awning.name = "Awning"
	var post_l := _box_mesh(shell, Vector3(0.18, 2.9, 0.18),
		Vector3(door_x - door_w * 0.5 - 0.35, 1.45, front_z + facing * 1.35),
		_mat(Color(0.25, 0.19, 0.12)))
	post_l.name = "AwningPostLeft"
	var post_r := _box_mesh(shell, Vector3(0.18, 2.9, 0.18),
		Vector3(door_x + door_w * 0.5 + 0.35, 1.45, front_z + facing * 1.35),
		_mat(Color(0.25, 0.19, 0.12)))
	post_r.name = "AwningPostRight"
	# One interior light per building (no shadows) + hanging bulb.
	var light := OmniLight3D.new()
	light.name = "InteriorLight"
	light.position = center + Vector3(0, h - 1.0, 0)
	light.light_color = Color(1.0, 0.75, 0.45)
	light.light_energy = 1.4
	light.omni_range = 15.0
	light.shadow_enabled = false
	interior.add_child(light)
	var bulb := _box_mesh(interior, Vector3(0.35, 0.25, 0.35),
		center + Vector3(0, h - 1.3, 0),
		_mat(Color(1.0, 0.8, 0.45), Color(1.0, 0.7, 0.3), 2.0))
	bulb.name = "InteriorProp_Bulb"
	_build_interior_props(key, interior, center, size, facing, front_z)


## Per-building interior dressing. `off` = metres inside from the
## front wall; interior z = front_z - facing * off. All coords are
## axis-aligned and kept clear of the doorway (door_x = centre + 3)
## and the partition gap (x = centre - 2.5, z = centre +/- 1.2).
func _build_interior_props(key: String, parent: Node, center: Vector3, size: Vector3, facing: float, front_z: float) -> void:
	var cx := center.x
	var d := size.z
	var iz := func(off: float) -> float:
		return front_z - facing * off
	var wood := _mat(Color(0.45, 0.33, 0.20))
	var wood_d := _mat(Color(0.32, 0.23, 0.14))
	var steel := _mat(Color(0.45, 0.48, 0.52))
	var gold := _mat(Color(0.85, 0.70, 0.25), Color(0.9, 0.75, 0.2), 0.6)
	var cloth := _mat(Color(0.55, 0.20, 0.18))
	var green := _mat(Color(0.25, 0.45, 0.25))
	if key.contains("bank"):
		_prop(parent, Vector3(5.0, 1.1, 0.9), Vector3(cx, 0.55, iz.call(2.4)), wood, true, "InteriorProp_Counter")
		_prop(parent, Vector3(2.2, 2.4, 0.3), Vector3(cx, 1.2, iz.call(d - 0.6)), steel, false, "InteriorProp_Vault")
		_prop(parent, Vector3(1.2, 1.2, 0.1), Vector3(cx, 1.2, iz.call(d - 0.85)), gold, false, "InteriorProp_VaultDoor")
		_prop(parent, Vector3(1.6, 0.75, 0.8), Vector3(cx - 3.5, 0.375, iz.call(4.5)), wood, true, "InteriorProp_DeskA")
		_prop(parent, Vector3(1.6, 0.75, 0.8), Vector3(cx + 3.5, 0.375, iz.call(4.5)), wood, true, "InteriorProp_DeskB")
		_prop(parent, Vector3(0.45, 0.9, 0.45), Vector3(cx - 3.5, 0.45, iz.call(5.6)), wood_d, false, "InteriorProp_ChairA")
		_prop(parent, Vector3(0.45, 0.9, 0.45), Vector3(cx + 3.5, 0.45, iz.call(5.6)), wood_d, false, "InteriorProp_ChairB")
		for i in 4:
			_prop(parent, Vector3(0.35, 0.25, 0.35),
				Vector3(cx - 1.5 + float(i) * 1.0, 1.22, iz.call(2.4)), gold, false, "InteriorProp_Coins%d" % i)
		_prop(parent, Vector3(0.9, 0.9, 0.9), Vector3(cx + 4.5, 0.45, iz.call(d - 1.2)), steel, true, "InteriorProp_SafeA")
		_prop(parent, Vector3(0.9, 0.9, 0.9), Vector3(cx + 4.5, 0.45, iz.call(d - 2.4)), steel, true, "InteriorProp_SafeB")
		_prop(parent, Vector3(0.8, 1.4, 0.6), Vector3(cx - 5.5, 0.7, iz.call(d - 1.0)), wood_d, true, "InteriorProp_Filing")
		_prop(parent, Vector3(3.0, 0.06, 2.0), Vector3(cx, 0.23, iz.call(5.5)), cloth, false, "InteriorProp_Rug")
	elif key.contains("smithy"):
		_prop(parent, Vector3(2.2, 1.2, 1.6), Vector3(cx - 3.5, 0.6, iz.call(d - 1.6)), _mat(Color(0.35, 0.32, 0.30)), true, "InteriorProp_Hearth")
		_prop(parent, Vector3(1.8, 0.2, 1.2), Vector3(cx - 3.5, 1.3, iz.call(d - 1.6)), _mat(Color(1.0, 0.45, 0.10), Color(1.0, 0.5, 0.1), 2.2), false, "InteriorProp_HearthGlow")
		_prop(parent, Vector3(1.0, 0.75, 0.55), Vector3(cx, 0.375, iz.call(5.0)), steel, true, "InteriorProp_Anvil")
		_prop(parent, Vector3(2.6, 0.9, 0.9), Vector3(cx + 3.2, 0.45, iz.call(d - 1.4)), wood, true, "InteriorProp_Workbench")
		_prop(parent, Vector3(2.0, 1.4, 0.12), Vector3(cx - 4.8, 1.4, iz.call(5.0)), wood_d, false, "InteriorProp_ToolRack")
		for i in 3:
			_prop(parent, Vector3(0.08, 0.9, 0.08),
				Vector3(cx - 5.5 + float(i) * 0.7, 1.3, iz.call(5.0)), steel, false, "InteriorProp_Tool%d" % i)
		_prop(parent, Vector3(0.8, 1.0, 0.8), Vector3(cx - 4.5, 0.5, iz.call(2.5)), wood, true, "InteriorProp_BarrelA")
		_prop(parent, Vector3(0.8, 1.0, 0.8), Vector3(cx + 4.5, 0.5, iz.call(2.5)), wood, true, "InteriorProp_BarrelB")
		_prop(parent, Vector3(1.4, 0.5, 0.7), Vector3(cx + 1.5, 0.25, iz.call(4.0)), steel, false, "InteriorProp_Trough")
		_prop(parent, Vector3(2.0, 1.2, 0.12), Vector3(cx + 1.0, 1.2, iz.call(d - 0.4)), wood_d, false, "InteriorProp_WeaponRack")
		for i in 3:
			_prop(parent, Vector3(0.1, 1.0, 0.1),
				Vector3(cx + 0.3 + float(i) * 0.7, 1.2, iz.call(d - 0.55)), steel, false, "InteriorProp_Blade%d" % i)
		for i in 3:
			_prop(parent, Vector3(0.6, 0.4, 0.6),
				Vector3(cx - 1.8 + float(i) * 0.7, 0.2, iz.call(d - 1.0)), _mat(Color(0.12, 0.12, 0.12)), false, "InteriorProp_Coal%d" % i)
	elif key.contains("chapel"):
		for i in 4:
			_prop(parent, Vector3(2.8, 0.55, 0.55), Vector3(cx, 0.275, iz.call(3.5 + float(i) * 1.3)), wood, true, "InteriorProp_Pew%d" % i)
		_prop(parent, Vector3(2.0, 1.0, 0.9), Vector3(cx, 0.5, iz.call(d - 1.3)), _mat(Color(0.60, 0.58, 0.55)), true, "InteriorProp_Altar")
		for i in 6:
			_prop(parent, Vector3(0.12, 0.35, 0.12),
				Vector3(cx - 0.7 + float(i) * 0.28, 1.17, iz.call(d - 1.3)),
				_mat(Color(1.0, 0.85, 0.5), Color(1.0, 0.8, 0.4), 1.8), false, "InteriorProp_Candle%d" % i)
		_prop(parent, Vector3(0.6, 1.2, 0.5), Vector3(cx + 2.5, 0.6, iz.call(d - 2.6)), wood, false, "InteriorProp_Lectern")
		_prop(parent, Vector3(2.0, 0.06, 4.0), Vector3(cx, 0.23, iz.call(5.5)), cloth, false, "InteriorProp_Rug")
		_prop(parent, Vector3(1.6, 1.8, 0.1), Vector3(cx, 2.2, iz.call(d - 0.3)), _mat(Color(0.85, 0.35, 0.25), Color(0.9, 0.4, 0.3), 1.2), false, "InteriorProp_StainedGlass")
		_prop(parent, Vector3(0.7, 0.8, 0.5), Vector3(cx - 3.8, 0.4, iz.call(d - 1.2)), wood_d, true, "InteriorProp_OfferingBox")
	elif key.contains("tavern"):
		_prop(parent, Vector3(5.0, 1.1, 0.9), Vector3(cx, 0.55, iz.call(d - 1.8)), wood, true, "InteriorProp_Bar")
		for i in 4:
			_prop(parent, Vector3(0.4, 0.6, 0.4),
				Vector3(cx - 2.0 + float(i) * 1.3, 0.3, iz.call(d - 2.9)), wood_d, false, "InteriorProp_Stool%d" % i)
		_prop(parent, Vector3(1.4, 0.75, 1.4), Vector3(cx - 3.5, 0.375, iz.call(3.5)), wood, true, "InteriorProp_TableA")
		_prop(parent, Vector3(1.4, 0.75, 1.4), Vector3(cx + 3.5, 0.375, iz.call(3.5)), wood, true, "InteriorProp_TableB")
		_prop(parent, Vector3(1.4, 0.75, 1.4), Vector3(cx, 0.375, iz.call(5.5)), wood, true, "InteriorProp_TableC")
		for i in 6:
			_prop(parent, Vector3(0.14, 0.2, 0.14),
				Vector3(cx - 3.8 + float(i) * 1.4, 0.85, iz.call(3.5 if i < 3 else 5.5)),
				_mat(Color(0.55, 0.42, 0.25)), false, "InteriorProp_Mug%d" % i)
		_prop(parent, Vector3(1.8, 1.6, 0.5), Vector3(cx - 5.9, 0.8, iz.call(5.0)), _mat(Color(0.40, 0.36, 0.34)), false, "InteriorProp_Fireplace")
		_prop(parent, Vector3(1.0, 0.6, 0.3), Vector3(cx - 5.9, 0.7, iz.call(5.0)), _mat(Color(1.0, 0.5, 0.1), Color(1.0, 0.55, 0.1), 2.0), false, "InteriorProp_Fire")
		_prop(parent, Vector3(2.4, 1.5, 0.3), Vector3(cx + 2.0, 1.4, iz.call(d - 0.45)), wood_d, false, "InteriorProp_Shelf")
		for i in 6:
			_prop(parent, Vector3(0.18, 0.45, 0.18),
				Vector3(cx + 1.2 + float(i) * 0.35, 1.5, iz.call(d - 0.65)),
				_mat(Color(0.25, 0.55, 0.30)), false, "InteriorProp_Bottle%d" % i)
		_prop(parent, Vector3(0.9, 0.9, 0.9), Vector3(cx + 5.0, 0.45, iz.call(2.2)), wood, true, "InteriorProp_CrateA")
		_prop(parent, Vector3(0.9, 0.9, 0.9), Vector3(cx + 5.0, 0.45, iz.call(3.4)), wood, true, "InteriorProp_CrateB")
	elif key.contains("goods"):
		_prop(parent, Vector3(0.7, 1.8, 2.2), Vector3(cx - 4.8, 0.9, iz.call(5.0)), wood, true, "InteriorProp_ShelfA")
		_prop(parent, Vector3(2.2, 1.8, 0.7), Vector3(cx - 1.5, 0.9, iz.call(d - 1.0)), wood, true, "InteriorProp_ShelfB")
		_prop(parent, Vector3(2.2, 1.8, 0.7), Vector3(cx + 2.5, 0.9, iz.call(d - 1.0)), wood, true, "InteriorProp_ShelfC")
		for i in 8:
			_prop(parent, Vector3(0.5, 0.4, 0.5),
				Vector3(cx - 4.8, 0.5 + float(i % 3) * 0.55, iz.call(4.0 + float(i / 3) * 1.2)),
				_mat(Color(0.65, 0.55, 0.35)), false, "InteriorProp_Goods%d" % i)
		_prop(parent, Vector3(3.0, 1.0, 0.8), Vector3(cx, 0.5, iz.call(2.6)), wood, true, "InteriorProp_Counter")
		for i in 4:
			_prop(parent, Vector3(0.7, 0.6, 0.7),
				Vector3(cx - 4.5 + float(i) * 0.9, 0.3, iz.call(2.2)), _mat(Color(0.60, 0.52, 0.38)), false, "InteriorProp_Sack%d" % i)
		_prop(parent, Vector3(1.0, 1.0, 1.0), Vector3(cx + 4.5, 0.5, iz.call(3.0)), wood, true, "InteriorProp_CrateA")
		_prop(parent, Vector3(1.0, 1.0, 1.0), Vector3(cx + 4.5, 0.5, iz.call(4.3)), wood, true, "InteriorProp_CrateB")
		_prop(parent, Vector3(0.8, 0.8, 0.8), Vector3(cx + 4.5, 1.4, iz.call(3.0)), wood, false, "InteriorProp_CrateC")
		_prop(parent, Vector3(0.4, 0.3, 0.4), Vector3(cx + 0.8, 1.15, iz.call(2.6)), steel, false, "InteriorProp_Scale")
		var board := _label(parent, "TODAY: FRESH BREAD", Vector3(cx, 2.0, iz.call(d - 0.35)), 24)
		board.name = "InteriorProp_Chalkboard"
	else:  # waystation
		_prop(parent, Vector3(2.4, 0.5, 0.6), Vector3(cx - 2.5, 0.25, iz.call(3.0)), wood, true, "InteriorProp_BenchA")
		_prop(parent, Vector3(2.4, 0.5, 0.6), Vector3(cx + 2.5, 0.25, iz.call(3.0)), wood, true, "InteriorProp_BenchB")
		_prop(parent, Vector3(2.6, 1.05, 0.8), Vector3(cx, 0.525, iz.call(d - 1.6)), wood, true, "InteriorProp_TicketCounter")
		_prop(parent, Vector3(2.2, 1.4, 0.1), Vector3(cx - 2.0, 1.6, iz.call(d - 0.35)), _mat(Color(0.75, 0.72, 0.65)), false, "InteriorProp_Timetable")
		for i in 3:
			_prop(parent, Vector3(1.8, 0.08, 0.08),
				Vector3(cx - 2.0, 1.9 - float(i) * 0.35, iz.call(d - 0.45)), _mat(Color(0.2, 0.2, 0.2)), false, "InteriorProp_TimetableLine%d" % i)
		for i in 4:
			_prop(parent, Vector3(0.7 + float(i % 2) * 0.3, 0.5, 0.5),
				Vector3(cx - 4.3 + float(i) * 0.9, 0.25, iz.call(5.2)), cloth, false, "InteriorProp_Luggage%d" % i)
		_prop(parent, Vector3(1.0, 1.0, 1.0), Vector3(cx + 4.5, 0.5, iz.call(2.4)), wood, true, "InteriorProp_CrateA")
		_prop(parent, Vector3(1.0, 1.0, 1.0), Vector3(cx + 4.5, 0.5, iz.call(3.7)), wood, true, "InteriorProp_CrateB")
		_prop(parent, Vector3(0.3, 0.4, 0.3), Vector3(cx, 1.9, iz.call(5.0)), _mat(Color(1.0, 0.8, 0.4), Color(1.0, 0.75, 0.3), 1.8), false, "InteriorProp_Lantern")
		for i in 3:
			_prop(parent, Vector3(0.45, 0.9, 0.45),
				Vector3(cx - 1.5 + float(i) * 1.5, 0.45, iz.call(7.0)), wood_d, false, "InteriorProp_Chair%d" % i)
		_prop(parent, Vector3(0.6, 0.6, 0.1), Vector3(cx + 4.8, 2.0, iz.call(5.0)), _mat(Color(0.85, 0.85, 0.80)), false, "InteriorProp_Clock")


## Street dressing: lamps, benches, crates, ore carts, barrels,
## signs (Forgefall-original text), debris, planters, fences, and a
## town board. Visual-only except a few solid crates / cart beds /
## planters, all placed clear of spawns, interact points, and doors.
func _build_street_dressing() -> void:
	var root := Node3D.new()
	root.name = "StreetDressing"
	_town.add_child(root)
	var wood := _mat(Color(0.45, 0.33, 0.20))
	var rust := _mat(Color(0.55, 0.30, 0.18))
	var lamp_glow := _mat(Color(1.0, 0.80, 0.45), Color(1.0, 0.75, 0.35), 2.0)
	for lamp_pos in [Vector3(-32, 0, -4), Vector3(32, 0, 4), Vector3(-32, 0, 4), Vector3(32, 0, -4), Vector3(-18, 0, 4.2), Vector3(18, 0, -4.2)]:
		_prop(root, Vector3(0.22, 3.4, 0.22), lamp_pos + Vector3(0, 1.7, 0), _mat(Color(0.20, 0.20, 0.22)), false, "StreetProp_LampPole")
		_prop(root, Vector3(0.65, 0.35, 0.65), lamp_pos + Vector3(0, 3.55, 0), lamp_glow, false, "StreetProp_LampHead")
		_prop(root, Vector3(0.8, 0.12, 0.8), lamp_pos + Vector3(0, 3.8, 0), _mat(Color(0.20, 0.20, 0.22)), false, "StreetProp_LampCap")
	for bench_pos in [Vector3(-22, 0, 4.2), Vector3(22, 0, -4.2), Vector3(-4, 0, -4.2), Vector3(4, 0, 4.2)]:
		_prop(root, Vector3(1.8, 0.15, 0.6), bench_pos + Vector3(0, 0.5, 0), wood, false, "StreetProp_BenchSeat")
		_prop(root, Vector3(1.8, 0.7, 0.12), bench_pos + Vector3(0, 0.85, 0.3), wood, false, "StreetProp_BenchBack")
	for cluster in [Vector3(-34, 0, -2), Vector3(34, 0, 2), Vector3(-10, 0, 4.5), Vector3(12, 0, -4.5)]:
		_prop(root, Vector3(1.1, 1.1, 1.1), cluster + Vector3(0, 0.55, 0), wood, true, "StreetProp_CrateBig")
		_prop(root, Vector3(0.8, 0.8, 0.8), cluster + Vector3(1.0, 0.4, 0.5), wood, false, "StreetProp_CrateSmall")
	for cart_pos in [Vector3(-33, 0, 2), Vector3(33, 0, -2)]:
		_prop(root, Vector3(2.4, 0.35, 1.3), cart_pos + Vector3(0, 0.75, 0), wood, true, "StreetProp_CartBed")
		for wheel_off in [Vector3(-0.9, 0.3, 0.7), Vector3(0.9, 0.3, 0.7), Vector3(-0.9, 0.3, -0.7), Vector3(0.9, 0.3, -0.7)]:
			_prop(root, Vector3(0.2, 0.6, 0.6), cart_pos + wheel_off, _mat(Color(0.20, 0.20, 0.22)), false, "StreetProp_CartWheel")
		_prop(root, Vector3(0.9, 0.7, 0.9), cart_pos + Vector3(-0.4, 1.25, 0), rust, false, "StreetProp_CartLoad")
	for barrel_pos in [Vector3(-30, 0, -4.5), Vector3(30, 0, 4.5), Vector3(-16, 0, -4.5), Vector3(16, 0, 4.5), Vector3(-36, 0, 0), Vector3(36, 0, 0), Vector3(-3, 0, 4.8), Vector3(3, 0, -4.8)]:
		_prop(root, Vector3(0.75, 0.95, 0.75), barrel_pos + Vector3(0, 0.475, 0), rust, false, "StreetProp_Barrel")
	# Signposts with Forgefall-original text.
	_prop(root, Vector3(0.15, 2.6, 0.15), Vector3(-6, 1.3, -4.8), wood, false, "StreetProp_SignPoleA")
	_prop(root, Vector3(1.8, 0.6, 0.1), Vector3(-6, 2.3, -4.8), _mat(Color(0.75, 0.70, 0.55)), false, "StreetProp_SignBoardA")
	var sign_a := _label(root, "FORGEFALL SQUARE", Vector3(-6, 2.3, -4.8), 24)
	sign_a.name = "StreetSignA"
	_prop(root, Vector3(0.15, 2.6, 0.15), Vector3(17, 1.3, 4.8), wood, false, "StreetProp_SignPoleB")
	_prop(root, Vector3(1.8, 0.6, 0.1), Vector3(17, 2.3, 4.8), _mat(Color(0.75, 0.70, 0.55)), false, "StreetProp_SignBoardB")
	var sign_b := _label(root, "MARKET ROW ->", Vector3(17, 2.3, 4.8), 24)
	sign_b.name = "StreetSignB"
	# Town board near the plaza.
	_prop(root, Vector3(1.6, 1.8, 0.15), Vector3(4.5, 1.2, 4.5), wood, false, "StreetProp_TownBoard")
	var board := _label(root, "TOWN BOARD — HUNT AT DUSK", Vector3(4.5, 2.5, 4.5), 22)
	board.name = "StreetSignBoard"
	for debris_pos in [Vector3(-27, 0, 3.5), Vector3(-15, 0, -4.3), Vector3(5, 0, 4.6), Vector3(24, 0, 3.8), Vector3(-24, 0, -4.2), Vector3(28, 0, -3.5), Vector3(-35, 0, 3), Vector3(35, 0, -3), Vector3(8, 0, -4.6), Vector3(-8, 0, 4.6)]:
		_prop(root, Vector3(0.9, 0.12, 0.6), debris_pos + Vector3(0, 0.06, 0), _mat(Color(0.30, 0.26, 0.22)), false, "StreetProp_Debris")
	for planter_pos in [Vector3(3, 0, 3), Vector3(-3, 0, 3), Vector3(3, 0, -3), Vector3(-3, 0, -3)]:
		_prop(root, Vector3(1.1, 0.55, 1.1), planter_pos + Vector3(0, 0.275, 0), _mat(Color(0.50, 0.42, 0.35)), true, "StreetProp_Planter")
		_prop(root, Vector3(0.9, 0.25, 0.9), planter_pos + Vector3(0, 0.65, 0), _mat(Color(0.25, 0.45, 0.25)), false, "StreetProp_PlanterTop")
	for fence_z in [-5.4, 5.4]:
		for fence_range in [[-34.0, -20.0], [-12.0, 4.0], [16.0, 34.0]]:
			var fx0: float = fence_range[0]
			var fx1: float = fence_range[1]
			_prop(root, Vector3(fx1 - fx0, 0.7, 0.15), Vector3((fx0 + fx1) * 0.5, 0.35, fence_z), wood, false, "StreetProp_Fence")


func _update_box_visuals() -> void:
	for i in _box_nodes.size():
		var rec: Dictionary = _box_nodes[i]
		var glow: MeshInstance3D = rec.get("glow")
		var lbl: Label3D = rec.get("label")
		var active_spot := i == box_spot
		if glow != null and is_instance_valid(glow):
			glow.visible = active_spot
		if lbl != null and is_instance_valid(lbl):
			lbl.text = "MYSTERY BOX\n950 PTS" if active_spot else "BOX — MOVED"


func _update_barrier_visual(barrier_id: String) -> void:
	if not _barrier_nodes.has(barrier_id):
		return
	var rec: Dictionary = _barrier_nodes[barrier_id]
	var planks: Array = rec.get("planks", [])
	var boards := barrier_boards(barrier_id)
	for i in planks.size():
		var plank: MeshInstance3D = planks[i]
		if plank != null and is_instance_valid(plank):
			plank.visible = i < boards


# --- HUD announce helper (no-op when no HUD exists, e.g. headless) --------

func _announce(title: String, subtitle: String) -> void:
	if not is_inside_tree():
		return
	for h in get_tree().get_nodes_in_group("hud"):
		if h.has_method("announce"):
			h.call("announce", title, subtitle)
		elif h.has_method("add_killfeed"):
			h.call("add_killfeed", "%s — %s" % [title, subtitle])
