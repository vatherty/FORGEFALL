# main.gd — FORGEFALL bootstrap: owns the MENU / PLAYING / PAUSED state machine.
# Purpose: the main scene's script. On boot it shows the main menu; start_game()
# (called by the menu UI, worker 6) swaps in the Dustline map; the `pause`
# input action toggles the pause menu. Everything is loaded by path and
# guarded with ResourceLoader.exists() so the game boots even while other
# workers' scenes are still being written.
# Connections: root of res://scenes/main.tscn (the project's main scene).
# Adds itself to group "game_root" so UI scripts can find it
# (get_tree().get_first_node_in_group("game_root")). Does NOT touch the Game
# autoload — game_state.gd is independent and boots on its own.
# NOTE for worker 6 (pause menu): when paused, get_tree().paused is true, so the
# pause menu scene root must have process_mode = PROCESS_MODE_WHEN_PAUSED.
extends Node

enum State { MENU, PLAYING, PAUSED }

const MENU_SCENE := "res://scenes/ui/main_menu.tscn"
# Map registry (Goal 3, Worker A): key -> scene + optional dressing-props
# scene. Dustline keeps its separate props scene; Foundry / Outpost carry
# their dressing inside their builders. Menu selection (main_menu.gd)
# calls set_selected_map(); start_game() loads the selected entry.
const MAPS := {
	"dustline": {"scene": "res://scenes/maps/dustline.tscn", "props": "res://scenes/maps/dustline_props.tscn"},
	"foundry": {"scene": "res://scenes/maps/foundry.tscn", "props": ""},
	"factory": {"scene": "res://scenes/maps/factory.tscn", "props": ""},
	"outpost": {"scene": "res://scenes/maps/outpost.tscn", "props": ""},
	"cinder_city": {"scene": "res://scenes/maps/cinder_city.tscn", "props": ""},
	# Gameplay Rework (TD worker): the purpose-built Tower Defense map.
	# Tower Defense runs on this map — start_game() forces it.
	"tower_defense": {"scene": "res://scenes/maps/tower_defense.tscn", "props": ""},
	# v0.6.0 integration: the flat Zombies map — Zombies runs on this
	# map (start_sp_mode / _on_mp_start force it) so the Town geometry
	# built at the origin never overlaps map props. Not in the menu
	# map picker: it is a mode-forced map, like tower_defense.
	"zombies_flat": {"scene": "res://scenes/maps/zombies_flat.tscn", "props": ""},
}
const StudioCatalog = preload("res://scripts/studio/studio_catalog.gd")

func available_maps() -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	for key in MAPS:
		if key != "zombies_flat":
			result.append({"key": key, "name": str(key).replace("_", " ").to_upper()})
	for entry in StudioCatalog.list_maps():
		if ResourceLoader.exists(str(entry["scene"])):
			result.append({"key": "studio:" + str(entry["id"]), "name": str(entry["name"]).to_upper()})
	return result

func _map_entry(key: String) -> Dictionary:
	if MAPS.has(key):
		return MAPS[key]
	if key.begins_with("studio:"):
		for entry in StudioCatalog.list_maps():
			if "studio:" + str(entry["id"]) == key and ResourceLoader.exists(str(entry["scene"])):
				return {"scene": entry["scene"], "props": ""}
	return {}

const MAP_SCENE := "res://scenes/maps/dustline.tscn"  # default; see selected_map_key
const PLAYER_SCENE := "res://scenes/player.tscn"
const PAUSE_SCENE := "res://scenes/ui/pause_menu.tscn"
const HUD_SCENE := "res://scenes/ui/hud.tscn"
const TOUCH_SCENE := "res://scenes/ui/touch_controls.tscn"
const PROPS_SCENE := "res://scenes/maps/dustline_props.tscn"
const FORGE_MENU_SCENE := "res://scenes/ui/forge_menu.tscn"
const MP_MENU_SCENE := "res://scenes/multiplayer_menu.tscn"
const MP_NET_MATCH_SCRIPT := "res://scripts/net/net_match.gd"
const MP_KILLFEED_SCRIPT := "res://scripts/ui/killfeed.gd"
const MP_SCORE_LIMIT := 25
const MP_HOST_START_DELAY := 0.75  # lets clients build NetMatch before begin

var selected_map_key: String = "dustline"

var state: int = State.MENU
var _menu: Node = null
var _pause_menu: Node = null
var _hud: Node = null
var _touch: Node = null
var _waves: WaveManager = null
var _modes: GameModeManager = null
# Goal 4 MULTIPLAYER: menu / match / killfeed nodes for a net match.
var _mp_menu: Node = null
var _net_match: Node = null
var _mp_modes: Node = null
var _killfeed: Node = null
var _mp_result_label: Label = null
var _mp_waiting_for_players := false
# Deploy loading screen: every deploy (SP / MP / puzzle) runs STAGED via
# _begin_deploy() — the loading screen sets a stage label + real progress
# BEFORE each stage's (possibly blocking) work, yielding frames so the
# screen paints. A deploy that stalls names its stage on screen.
const LOADING_SCREEN_SCRIPT := "res://scripts/ui/map_loading_screen.gd"
var _deploying := false
var _loading: Node = null
var _warmup: Node = null  # WebWarmup runner (web only), settled at deploy
var _studio_prompt: Label = null


func _ready() -> void:
	add_to_group("game_root")
	# Native controller support (v0.6.1): create missing InputMap
	# actions, guarantee menu-nav gamepad events, apply saved rebinds.
	InputBindings.ensure_loaded()
	_show_menu()
	var prompt_layer := CanvasLayer.new()
	prompt_layer.name = "StudioInteraction"
	add_child(prompt_layer)
	_studio_prompt = Label.new()
	_studio_prompt.position = Vector2(36, 600)
	_studio_prompt.add_theme_font_size_override("font_size", 22)
	_studio_prompt.visible = false
	prompt_layer.add_child(_studio_prompt)
	# WEB PORT (iPhone Safari): warm shaders + lazy pools during the menu
	# so the first shot / explosion / enemy doesn't hitch. No-op off web.
	# NOTE: loaded by path (not the WebWarmup class_name) so this file
	# parses even when the editor's script-class cache is stale.
	if OS.has_feature("web"):
		var warmup_script: GDScript = load("res://scripts/core/web_warmup.gd")
		_warmup = warmup_script.begin(self)


func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed("pause") and state != State.MENU:
		toggle_pause()
	elif event.is_action_pressed("interact") and state == State.PLAYING and selected_map_key.begins_with("studio:"):
		var target := _nearest_studio_interactable()
		if target != null:
			target.call("interact")
			get_viewport().set_input_as_handled()


func _process(_delta: float) -> void:
	if _studio_prompt == null:
		return
	_studio_prompt.visible = false
	if state != State.PLAYING or not selected_map_key.begins_with("studio:"):
		return
	var target := _nearest_studio_interactable()
	if target != null:
		_studio_prompt.text = "F / Y  INTERACT  ·  " + target.name
		_studio_prompt.visible = true

func _nearest_studio_interactable() -> Node3D:
	var players := get_tree().get_nodes_in_group("player")
	if players.is_empty():
		return null
	var player := players[0] as Node3D
	if player == null:
		return null
	var nearest: Node3D = null
	var distance := 3.0
	for candidate in get_tree().get_nodes_in_group("studio_interactable"):
		if not candidate is Node3D or not candidate.has_method("interact"):
			continue
		var current := player.global_position.distance_to(candidate.global_position)
		if current < distance:
			nearest = candidate
			distance = current
	return nearest

## Instantiates the main menu if its scene exists yet.
func _show_menu() -> void:
	if not ResourceLoader.exists(MENU_SCENE):
		push_warning("FORGEFALL: menu scene missing at %s — booting to empty root." % MENU_SCENE)
		return
	MouseCapture.set_menu()
	_menu = (load(MENU_SCENE) as PackedScene).instantiate()
	add_child(_menu)


## Called by the main menu map selector. Unknown keys are ignored (Dustline stays).
func set_selected_map(key: String) -> void:
	if not _map_entry(key).is_empty():
		selected_map_key = key


## Called by the mode select (Single Player -> mode -> START). Frees the
## menu, loads the mode's map, wires the run. TD forces the TD map and
## keeps waves (TowerDefenseMode syncs with WaveManager phases); TDM
## skips waves (BotTDM owns combat) and applies the active loadout's
## traversal choice to the player. Returns false when the mode is not
## implemented / has no SP start path (menu never offers those).
func start_sp_mode(mode_id: String) -> bool:
	if state == State.PLAYING or state == State.PAUSED:
		return false
	if _deploying:
		return false
	if not GameModeManager.is_implemented(mode_id):
		push_warning("FORGEFALL: mode '%s' not implemented — not starting." % mode_id)
		return false
	if GameModeManager.mode_scope(mode_id) != "sp":
		push_warning("FORGEFALL: mode '%s' is not a single-player mode." % mode_id)
		return false
	# Map check BEFORE starting the deploy: on a missing map the menu
	# must stay up (nothing was started).
	var map_key := selected_map_key
	if mode_id == "tower_defense":
		map_key = "tower_defense"
	if mode_id == "zombies":
		map_key = "zombies_flat"
	var map_scene: String = str(_map_entry(map_key).get("scene", ""))
	if not ResourceLoader.exists(map_scene):
		push_error("FORGEFALL: map scene missing at %s — cannot start %s." % [map_scene, mode_id])
		return false
	# TDM: the loadout's traversal choice goes to the player through
	# the movement worker's selection API (duck-typed). TD applies its
	# own setup choice (TowerDefenseMode), so Main passes nothing for TD.
	_begin_deploy({
		"kind": "sp_mode", "map_key": map_key, "mode_id": mode_id,
		"traversal": _active_traversal() if mode_id == "tdm" else "",
		"waves": mode_id != "tdm", "modes": true,
		"subtitle": "%s — %s" % [map_key, mode_id],
	})
	return true


## Called by the main menu ("Deploy" button). Validates, then runs the
## STAGED deploy (loading screen with stage labels) via _begin_deploy().
func start_game() -> void:
	if state == State.PLAYING or state == State.PAUSED:
		return
	if _deploying:
		return
	# Gameplay Rework (TD worker): Tower Defense is its own mode with
	# its own tailored map — it always runs on the TD map, whatever the
	# map picker says (the menu's TD pre-run setup runs before this).
	if GameModeManager.selected_mode == "tower_defense":
		selected_map_key = "tower_defense"
	if GameModeManager.selected_mode == "zombies":
		selected_map_key = "zombies_flat"
	var map_scene: String = str(_map_entry(selected_map_key).get("scene", ""))
	if not ResourceLoader.exists(map_scene):
		push_error("FORGEFALL: map scene missing at %s — cannot start game." % map_scene)
		return
	_begin_deploy({
		"kind": "deploy", "map_key": selected_map_key, "traversal": "",
		"waves": true, "modes": true,
		"subtitle": str(selected_map_key).replace("_", " "),
	})


## Staged deploy: shows the loading screen, then runs the deploy as a
## coroutine — one labeled stage at a time, yielding frames so the
## screen paints BEFORE each stage's (possibly blocking) work. A stall
## names its stage on screen instead of freezing silently.
func _begin_deploy(params: Dictionary) -> void:
	if _deploying:
		return
	_deploying = true
	var script: GDScript = load(LOADING_SCREEN_SCRIPT) as GDScript
	_loading = script.new()
	_loading.name = "MapLoadingScreen"
	add_child(_loading)
	_loading.call("setup", str(params.get("subtitle", "FORGEFALL")))
	_deploy_prep(params)
	_run_deploy(params)  # fire-and-forget coroutine


## Instant per-kind prep: free menu/select screens, set mode + map keys.
func _deploy_prep(params: Dictionary) -> void:
	# Dual-touch invariant (verify_emulate_mouse_safety): _run_deploy
	# wires the player at the "player" stage but the HUD — whose
	# _init_mouse_capture/_sync_mouse_mode first establishes gameplay
	# mouse state — only exists from the "systems" stage. Without this
	# call the coroutine runs frames with a live armed player while the
	# menu's emulate_mouse_from_touch=true and unerased mouse bindings
	# are still in effect (a tap could fire). Setting gameplay state
	# here is safe: the loading screen takes no input, _fail_deploy /
	# quit_to_menu restore menu state via MouseCapture.set_menu(), and
	# the HUD's per-frame _sync_mouse_mode() re-derives the correct
	# state (incl. the loading screen's Ready beat) once it exists.
	MouseCapture.set_gameplay()
	var kind: String = str(params.get("kind", "deploy"))
	if kind == "mp":
		if _mp_menu != null:
			_mp_menu.queue_free()
			_mp_menu = null
		if _menu != null:
			_menu.queue_free()
			_menu = null
		GameModeManager.selected_mode = str(params["mode_id"])
		GameModeManager.live_mode = str(params["mode_id"])
		selected_map_key = str(params["map_key"])
	elif kind == "puzzle":
		if _puzzle_select != null:
			_puzzle_select.queue_free()
			_puzzle_select = null
		if _menu != null:
			_menu.queue_free()
			_menu = null
		GameModeManager.selected_mode = "puzzle"
	elif kind == "sp_mode":
		if _menu != null:
			_menu.queue_free()
			_menu = null
		GameModeManager.selected_mode = str(params["mode_id"])
		if str(params["mode_id"]) == "tower_defense":
			selected_map_key = "tower_defense"
		if str(params["mode_id"]) == "zombies":
			selected_map_key = "zombies_flat"
	else:  # "deploy"
		if _menu != null:
			_menu.queue_free()
			_menu = null


## The staged deploy coroutine. Stage lists mirror each path's original
## wiring order exactly (map -> props -> player -> perf/hud -> waves ->
## modes for SP; MP swaps waves for the network stage + match stage;
## puzzle loads its room script instead of a map).
func _run_deploy(params: Dictionary) -> void:
	var kind: String = str(params.get("kind", "deploy"))
	var stages: Array = []
	stages.append(["warmup", "Finishing warmup"])
	if kind == "puzzle":
		stages.append(["room", "Loading chamber"])
	else:
		stages.append(["map", "Loading map geometry"])
	stages.append(["player", "Placing player"])
	stages.append(["systems", "Starting systems"])
	if kind == "mp":
		if bool(params.get("net_match", false)):
			stages.append(["net", "Starting network"])
		else:
			stages.append(["waves", "Spawning enemies"])
		stages.append(["match", "Starting match"])
	elif kind != "puzzle" and bool(params.get("waves", true)):
		stages.append(["waves", "Spawning enemies"])
	if bool(params.get("modes", false)):
		stages.append(["mode", "Starting mission"])
	var total := float(stages.size())
	var game_map: Node = null
	for idx in stages.size():
		var stage_id: String = str(stages[idx][0])
		var label: String = str(stages[idx][1])
		_loading_set_stage(stage_id, label, float(idx) / total)
		await _paint_frames(2)
		# Test hook: MapLoadingScreen.hang_at_stage stalls the deploy
		# here so verify_deploy_loading can prove the label names it.
		if _loading != null and is_instance_valid(_loading) \
				and str(_loading.get("hang_at_stage")) == stage_id:
			await get_tree().create_timer(3600.0).timeout
		match stage_id:
			"warmup":
				await _settle_warmup()
			"map":
				game_map = _deploy_load_map(params)
				if game_map == null:
					_fail_deploy("Map failed to load.")
					return
			"room":
				game_map = _deploy_load_room(params)
				if game_map == null:
					_fail_deploy("Chamber failed to load.")
					return
			"player":
				_wire_player(game_map, str(params.get("traversal", "")))
			"systems":
				_wire_perf()
				_wire_hud()
			"waves":
				_wire_waves()
			"net":
				_wire_net_match()
			"match":
				_wire_mp_modes(str(params["mode_id"]), bool(params.get("is_host", false)))
			"mode":
				if not _wire_modes():
					# Mode refused start; quit_to_menu() already rebuilt
					# the menu (and freed the loading screen with it).
					_loading = null
					_deploying = false
					return
		await _paint_frames(1)
	state = State.PLAYING
	if kind == "mp":
		_deploy_mp_post(params)
	_deploying = false
	_loading_ready()


## Loads + instantiates the map scene, adds it, wires props.
## Returns null when the map scene is missing (caller fails the deploy).
func _deploy_load_map(params: Dictionary) -> Node:
	var map_scene: String = str(_map_entry(str(params["map_key"])).get("scene", ""))
	if not ResourceLoader.exists(map_scene):
		push_error("FORGEFALL: map scene missing at %s — cannot deploy." % map_scene)
		return null
	var game_map: Node = (load(map_scene) as PackedScene).instantiate()
	add_child(game_map)
	_wire_props(game_map)
	return game_map


## Loads a puzzle chamber room script, instantiates it, adds it.
func _deploy_load_room(params: Dictionary) -> Node:
	var script_path: String = str(params.get("room_script", ""))
	if script_path.is_empty() or not ResourceLoader.exists(script_path):
		push_error("FORGEFALL: puzzle room script missing at %s." % script_path)
		return null
	var room: Node = (load(script_path) as GDScript).new()
	add_child(room)
	return room


## MP post-deploy: late-join Forge snapshot + host match begin.
func _deploy_mp_post(params: Dictionary) -> void:
	var nm2 := get_node_or_null("/root/NetManager")
	if nm2 != null and nm2.has_method("forge_request_resync"):
		nm2.call("forge_request_resync")
	if bool(params.get("is_host", false)) and str(params.get("mode_id", "")) == "mp_tdm":
		_maybe_host_begin_match()


## Lets the loading screen paint between stages.
func _paint_frames(n: int) -> void:
	for i in n:
		await get_tree().process_frame


func _loading_set_stage(stage_id: String, label: String, progress: float) -> void:
	if _loading != null and is_instance_valid(_loading):
		_loading.call("set_stage", stage_id, label, progress)


func _loading_ready() -> void:
	if _loading != null and is_instance_valid(_loading):
		_loading.call("set_ready")
	_loading = null


## A stage failed: show the error on screen, then tear back to menu.
func _fail_deploy(message: String) -> void:
	push_error("FORGEFALL: deploy failed — %s" % message)
	if _loading != null and is_instance_valid(_loading):
		_loading.call("set_failed", message)
		await get_tree().create_timer(2.0).timeout
		if is_instance_valid(_loading):
			_loading.queue_free()
		_loading = null
	_deploying = false
	quit_to_menu()


## Warmup settle (deploy stage 0): wait for the web warmup to FINISH
## its shader/pool pass — the loading screen is up precisely so this
## cost is paid here instead of on the first shot (Colin, 2026-12-02:
## the old 3 s cap cancelled a slow warmup mid-pass and threw the
## remaining coverage away). 30 s is a hang guard only: past it we
## cancel, because the SubViewport room (11 lights) must NOT render
## alongside the map load and its emitters must not tick against the
## spawning match.
func _settle_warmup() -> void:
	var w := _warmup
	if w == null or not is_instance_valid(w):
		return
	if w.has_method("is_done") and bool(w.call("is_done")):
		w.queue_free()
		_warmup = null
		return
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < 30000:
		await get_tree().process_frame
		if not is_instance_valid(w):
			_warmup = null
			return
		if w.has_method("is_done") and bool(w.call("is_done")):
			break
	if is_instance_valid(w):
		if w.has_method("cancel"):
			w.call("cancel")
		else:
			w.queue_free()
	_warmup = null


## Map dressing props: only maps with a props scene get one (Dustline).
## Foundry / Outpost carry their dressing inside their builders.
func _wire_props(game_map: Node) -> void:
	var props_scene: String = str(_map_entry(selected_map_key).get("props", ""))
	if props_scene.is_empty():
		return
	if not ResourceLoader.exists(props_scene):
		push_warning("FORGEFALL: props scene missing at %s — running without dressing." % props_scene)
		return
	var props: Node = (load(props_scene) as PackedScene).instantiate()
	game_map.add_child(props)


## Spawns the player at a random "player_spawn" marker inside the map.
## (2026-10-12 hotfix: the player was never instantiated, so no Camera3D ever
## entered the tree and the 3D viewport rendered black on device. The map's
## _ready() runs synchronously inside add_child(), so markers exist by now.)
## Hands the run's traversal choice to the player through the
## movement worker's selection API (player.gd): set_traversal_tool()
## activates exactly that tool; set_allowed_traversal_tools([tool])
## is the exactly-one enforcement. Both duck-typed: until the
## movement worker lands them, the choice stays stored (Loadouts /
## TowerDefenseSetup) and the run proceeds with the player's current
## tools. "" = no traversal choice for this run (legacy / TD / puzzle).
func _apply_traversal_to_player(player: Node, tool: String) -> void:
	if player == null or not is_instance_valid(player) or tool.is_empty():
		return
	# ORDER MATTERS (movement worker's player API): the allowed set must
	# be established BEFORE the selection. set_traversal_tool() rejects a
	# tool outside the CURRENT allowed set, and set_allowed_traversal_
	# tools() falls back to "none" when the current selection leaves the
	# set — so selecting first would silently end at "none" whenever a
	# previous run had restricted the set (e.g. Zombies opt-in -> TDM).
	if player.has_method("set_allowed_traversal_tools"):
		player.call("set_allowed_traversal_tools", [tool])
	if player.has_method("set_traversal_tool"):
		player.call("set_traversal_tool", tool)


## Active loadout's traversal choice (TDM runs it). Guarded: no
## Loadouts autoload -> the default "grapple".
func _active_traversal() -> String:
	var lo := get_node_or_null("/root/Loadouts")
	if lo != null and lo.has_method("get_active_traversal"):
		return str(lo.call("get_active_traversal"))
	return "grapple"


func _wire_player(game_map: Node, traversal_tool: String = "") -> void:
	if not ResourceLoader.exists(PLAYER_SCENE):
		push_error("FORGEFALL: player scene missing at %s — world will render black." % PLAYER_SCENE)
		return
	var player: Node3D = (load(PLAYER_SCENE) as PackedScene).instantiate()
	var spawns := get_tree().get_nodes_in_group("player_spawn")
	if spawns.is_empty():
		push_warning("FORGEFALL: no player_spawn markers — spawning at origin.")
		player.position = Vector3(0, 1.0, 0)
	else:
		var m := spawns[randi() % spawns.size()] as Node3D
		player.position = m.global_position
	# Parented under the map so quit_to_menu() frees it with everything else.
	game_map.add_child(player)
	# Goal 6 PROGRESSION: equip the active persistent loadout (menu
	# picker / Forge tab share one store). Guarded: no Loadouts, no-op.
	# Runs for SP Deploy, MP matches, and puzzle chambers alike — every
	# peer equips its own active loadout.
	var lo := get_node_or_null("/root/Loadouts")
	if lo != null and lo.has_method("apply_active_to"):
		lo.call("apply_active_to", player.get_node_or_null("WeaponManager"))
	_apply_traversal_to_player(player, traversal_tool)


## Perf tier detection (Android HIGH/MED/LOW, desktop quality).
func _wire_perf() -> void:
	var perf := PerfScaler.new()
	add_child(perf)
	perf.auto_detect()


## HUD + touch controls for the run. Touch layer self-hides on desktop.
func _wire_hud() -> void:
	if ResourceLoader.exists(HUD_SCENE):
		_hud = (load(HUD_SCENE) as PackedScene).instantiate()
		add_child(_hud)
	if ResourceLoader.exists(TOUCH_SCENE):
		_touch = (load(TOUCH_SCENE) as PackedScene).instantiate()
		add_child(_touch)
	if ResourceLoader.exists(FORGE_MENU_SCENE) and GameModeManager.forge_menu_allowed(GameModeManager.selected_mode):
		# v0.5 Forge menu (B1): the HUD's forge_console toggle delegates
		# to it when present; the HUD's legacy panel is the fallback.
		# TDM / Zombies / MP / puzzles never instance it: Forge
		# building exists ONLY in Tower Defense (ForgeGate).
		var fm := (load(FORGE_MENU_SCENE) as PackedScene).instantiate()
		add_child(fm)


## Wave manager: added after the map so spawn markers exist, then the run starts.
func _wire_waves() -> void:
	_waves = WaveManager.new()
	add_child(_waves)
	_waves.start_run()


## Goal 3 CONTENT: game-mode manager. Added AFTER the waves so the mode's
## start() (which resets run state) runs last; the node is a child of Main
## so quit_to_menu() frees it (and its objective points) with the run.
## Returns false when the mode refused to start (caller must not set
## PLAYING — quit_to_menu() already rebuilt the menu).
func _wire_modes() -> bool:
	_modes = GameModeManager.new()
	add_child(_modes)
	if _modes.has_signal("tdm_match_ended") and not _modes.is_connected("tdm_match_ended", _on_tdm_match_ended):
		_modes.connect("tdm_match_ended", _on_tdm_match_ended)
	if _modes.has_signal("mode_won") and not _modes.is_connected("mode_won", _on_mode_won):
		_modes.connect("mode_won", _on_mode_won)
	if _modes.has_signal("endless_run_over") and not _modes.is_connected("endless_run_over", _on_endless_run_over):
		_modes.connect("endless_run_over", _on_endless_run_over)
	if _modes.has_signal("survival_run_over") and not _modes.is_connected("survival_run_over", _on_survival_run_over):
		_modes.connect("survival_run_over", _on_survival_run_over)
	var ok := true
	if _modes.has_method("start"):
		ok = bool(_modes.call("start", GameModeManager.selected_mode))
	if not ok:
		push_warning("FORGEFALL: mode '%s' refused to start — returning to menu." % GameModeManager.selected_mode)
		quit_to_menu()
		return false
	# ZombiesMode is a child of the mode manager (its start() adds it);
	# its run-over signal has no other listener — route it to the menu.
	for child in _modes.get_children():
		if child.has_signal("zombies_run_over") and not child.is_connected("zombies_run_over", _on_zombies_run_over):
			child.connect("zombies_run_over", _on_zombies_run_over)
	return true


## Toggles pause; safe to call from the pause action or UI buttons.
func toggle_pause() -> void:
	if state == State.PLAYING:
		_pause_game()
	elif state == State.PAUSED:
		resume()


func _pause_game() -> void:
	if not ResourceLoader.exists(PAUSE_SCENE):
		push_warning("FORGEFALL: pause menu scene missing — pausing without UI.")
		get_tree().paused = true
		state = State.PAUSED
		return
	_pause_menu = (load(PAUSE_SCENE) as PackedScene).instantiate()
	add_child(_pause_menu)
	get_tree().paused = true
	state = State.PAUSED


## Called by the pause menu ("Resume" button) or the pause action.
func resume() -> void:
	if state != State.PAUSED:
		return
	if _pause_menu != null:
		# Hide synchronously: queue_free() is deferred, and HUD sync
		# reads the still-visible menu as "pause open" and would flip
		# the mouse back to menu mode for a frame (HUD's contract:
		# "resume paths own hiding").
		if _pause_menu is Control:
			(_pause_menu as Control).visible = false
		_pause_menu.queue_free()
		_pause_menu = null
	get_tree().paused = false
	MouseCapture.set_gameplay()
	state = State.PLAYING


## Called by the main menu ("Quit to menu"). Unloads the map, rebuilds menu.
func quit_to_menu() -> void:
	get_tree().paused = false
	# MP worker: an MP match never runs through GameModeManager, so
	# its live_mode is owned by MPModes — clear it here (quit covers
	# every MP end path, incl. pause-menu Quit).
	GameModeManager.live_mode = ""
	if _mp_modes != null and is_instance_valid(_mp_modes):
		if _mp_modes.has_method("stop_mp"):
			_mp_modes.stop_mp()
		_mp_modes = null
	if _pause_menu != null:
		_pause_menu.queue_free()
		_pause_menu = null
	# Goal 4: leaving a net match (e.g. pause-menu Quit) must stop the
	# match layer BEFORE its node is freed, and close the network peer.
	_mp_waiting_for_players = false
	_disconnect_mp_wait()
	if _net_match != null and is_instance_valid(_net_match):
		if _net_match.has_method("stop_match"):
			_net_match.stop_match()
		_net_match = null
	_killfeed = null
	if _mp_result_label != null and is_instance_valid(_mp_result_label):
		_mp_result_label.queue_free()
		_mp_result_label = null
	var nm := get_node_or_null("/root/NetManager")
	if nm != null and nm.has_method("leave"):
		nm.call("leave")
	for child in get_children():
		# All children here are menu / map / pause-menu instances owned by Main.
		child.queue_free()
	_menu = null
	_pause_menu = null
	_hud = null
	_touch = null
	_waves = null
	_modes = null
	_mp_menu = null
	_puzzle_select = null
	Sfx.stop_loop_2d("grapple_zip")
	Game.reset_run()
	MouseCapture.set_menu()
	state = State.MENU
	# Old players must exit before the new menu takes focus/cursor ownership.
	_show_menu.call_deferred()


# --- Goal 5 Worker B: PUZZLE CHAMBERS --------------------------------------
# Puzzle rooms (scripts/puzzles/) are NOT combat maps: they load without
# waves / game modes / enemies. Main owns the select screen + the run,
# like it owns the MP menu. quit_to_menu() already frees every child of
# Main, so leaving a puzzle run needs no extra teardown.
const PUZZLE_SELECT_SCRIPT := "res://scripts/puzzles/select_ui.gd"

var _puzzle_select: Node = null


## Called by the main menu ("PUZZLE CHAMBERS"). Hides the main menu;
## the select screen's Back returns to it.
func open_puzzle_select() -> void:
	if _menu != null:
		_menu.visible = false
	if _puzzle_select != null and is_instance_valid(_puzzle_select):
		return
	if not ResourceLoader.exists(PUZZLE_SELECT_SCRIPT):
		push_warning("FORGEFALL: puzzle select missing — cannot open puzzle chambers.")
		if _menu != null:
			_menu.visible = true
		return
	_puzzle_select = (load(PUZZLE_SELECT_SCRIPT) as GDScript).new()
	_puzzle_select.name = "PuzzleSelect"
	add_child(_puzzle_select)


func on_puzzle_select_back() -> void:
	if _puzzle_select != null:
		_puzzle_select.queue_free()
		_puzzle_select = null
	if _menu != null:
		_menu.visible = true


## Called by the room-select screen. Frees menu + select, loads the room
## script, spawns the player at its "player_spawn" marker, wires HUD.
## Unknown ids are ignored (select screen stays).
func start_puzzle(chamber_id: String) -> void:
	var info := CompletionStore.room_for_id(chamber_id)
	if info.is_empty():
		push_warning("FORGEFALL: unknown puzzle room '%s'." % chamber_id)
		return
	if state == State.PLAYING or state == State.PAUSED:
		return
	if _deploying:
		return
	var script_path: String = str(info["script"])
	if not ResourceLoader.exists(script_path):
		push_error("FORGEFALL: puzzle room script missing at %s." % script_path)
		return
	_begin_deploy({
		"kind": "puzzle", "room_script": script_path,
		"subtitle": str(info.get("name", chamber_id)),
	})


# --- Goal 4 MULTIPLAYER -----------------------------------------------------
# One wiring point: Main owns the MP menu, the NetMatch node, and the
# killfeed. NetManager (autoload) owns transport/damage/HP/scores; NetMatch
# (delegated mode) owns teams/score-limit/start/end. Single-player paths
# above are untouched — net matches load the map WITHOUT waves/modes
# (no AI enemies in TDM).

## Called by the main menu ("MULTIPLAYER"). Hides the main menu; the MP
## menu's Back returns to it. The network peer is owned by NetManager,
## never by the menu — freeing the menu must not close the peer.
## `preselected_mode` ("" = none) pre-selects the MP menu's mode
## picker — the main menu's MP entries route through here with the
## mode the player picked (mp_tower_defense / mp_tdm / mp_zombies).
func open_multiplayer_menu(preselected_mode: String = "") -> void:
	if _menu != null:
		_menu.visible = false
	if _mp_menu != null and is_instance_valid(_mp_menu):
		return
	if not ResourceLoader.exists(MP_MENU_SCENE):
		push_warning("FORGEFALL: multiplayer menu scene missing — cannot open multiplayer.")
		if _menu != null:
			_menu.visible = true
		return
	_mp_menu = (load(MP_MENU_SCENE) as PackedScene).instantiate()
	_mp_menu.name = "MultiplayerMenu"  # RPC path must match on every peer
	add_child(_mp_menu)
	if preselected_mode != "" and _mp_menu.has_method("set_selected_mode"):
		_mp_menu.call("set_selected_mode", preselected_mode)
	if _mp_menu.has_signal("back_requested"):
		_mp_menu.connect("back_requested", _on_mp_back)
	if _mp_menu.has_signal("start_match_requested"):
		_mp_menu.connect("start_match_requested", _on_mp_start)


func _on_mp_back() -> void:
	if _mp_menu != null:
		_mp_menu.queue_free()
		_mp_menu = null
	if _menu != null:
		_menu.visible = true


## Goal 6 PROGRESSION: stats screen. Hides the main menu; the screen's
## BACK (closed signal) returns to it. Mirrors open_multiplayer_menu.
func open_stats_screen() -> void:
	if _menu != null:
		_menu.visible = false
	var screen := StatsScreen.open_in(self)
	if screen != null and screen.has_signal("closed") \
			and not screen.is_connected("closed", _on_stats_closed):
		screen.connect("closed", _on_stats_closed)


func _on_stats_closed() -> void:
	if _menu != null:
		_menu.visible = true


## Menu start: host (button) and clients (menu RPC) converge here with the
## same map/mode. Builds the match scene on EVERY peer, then the host
## begins the match (delayed so clients have built their NetMatch first).
## mode_id is one of "mp_tower_defense" / "mp_tdm" / "mp_zombies"
## (legacy "tdm" from older menu saves maps to "mp_tdm"). MP TD forces
## the TD map; MP Zombies forces the flat Zombies map (its town builds
## on top of an empty plane, never on map props); MP TDM is the
## existing NetMatch path + MPModes bot fill.
func _on_mp_start(map_id: String, mode_id: String, is_host: bool) -> void:
	if state == State.PLAYING or state == State.PAUSED:
		return
	if _deploying:
		return
	if mode_id == "tdm":
		mode_id = "mp_tdm"
	if mode_id not in ["mp_tower_defense", "mp_tdm", "mp_zombies"]:
		push_warning("FORGEFALL: unknown MP mode '%s' — falling back to mp_tdm." % mode_id)
		mode_id = "mp_tdm"
	if mode_id == "mp_tower_defense":
		map_id = "tower_defense"
	if mode_id == "mp_zombies":
		map_id = "zombies_flat"
	set_selected_map(map_id)
	var map_scene: String = str(_map_entry(selected_map_key).get("scene", ""))
	if not ResourceLoader.exists(map_scene):
		push_error("FORGEFALL: map scene missing at %s — cannot start net match." % map_scene)
		return
	# Traversal: MPModes normalizes the choice to player.gd's
	# enforcement ids ("grapple" / "jetpack" / "portal" — the Loadouts
	# store is canonical "portal" since the v0.6.0 integration; the
	# legacy "portal_gun" id is still accepted as an alias at the
	# MP boundary). Zombies: "" — the mode applies its toggle instead.
	# Runtime load (never a bare MPModes reference): this file must
	# parse before the new script lands in the class cache.
	var mp_script := load("res://scripts/net/mp_modes.gd") as GDScript
	var mp_traversal := ""
	if mp_script != null:
		mp_traversal = str(mp_script.call("traversal_for_mode", mode_id))
	# MP worker: MP matches set live_mode (ForgeGate) even though they
	# never run through GameModeManager.start(). Forge snapshot + host
	# begin run after the staged deploy (_deploy_mp_post).
	_begin_deploy({
		"kind": "mp", "map_key": selected_map_key, "mode_id": mode_id,
		"traversal": mp_traversal, "net_match": mode_id == "mp_tdm",
		"waves": mode_id != "mp_tdm", "is_host": is_host,
		"subtitle": "%s — %s" % [map_id, mode_id],
	})


## MPModes node for a net match (name "MPModes": the RPC path must
## match on every peer). For co-op TD / Zombies it starts immediately
## (late joiners are picked up via NetManager.player_joined). For MP
## TDM the HOST defers start to _host_begin_match (roster-complete);
## clients start immediately (their roster already holds host + self).
func _wire_mp_modes(mode_id: String, is_host: bool) -> void:
	# Runtime load (never a bare MPModes reference): see _on_mp_start.
	var mp_script := load("res://scripts/net/mp_modes.gd") as GDScript
	if mp_script == null:
		push_warning("FORGEFALL: mp_modes.gd missing — MP match starts without the MP layer.")
		return
	_mp_modes = mp_script.new()
	_mp_modes.name = "MPModes"
	add_child(_mp_modes)
	if mode_id == "mp_tdm" and is_host:
		return  # started in _host_begin_match, once >= 2 peers are in
	var roster := _mp_roster()
	_mp_modes.call("start_mp", mode_id, roster[0], roster[1], is_host)


## NetManager roster: [peer_ids, {peer_id: name}]. Falls back to the
## local peer alone when NetManager is missing (headless / offline).
func _mp_roster() -> Array:
	var nm := get_node_or_null("/root/NetManager")
	if nm != null and nm.has_method("get_players"):
		var players: Dictionary = nm.call("get_players")
		var ids: Array = players.keys()
		var names := {}
		for pid in ids:
			names[int(pid)] = str(nm.call("get_player_name", int(pid)))
		return [ids, names]
	var me := multiplayer.get_unique_id()
	return [[me], {me: "PLAYER"}]


## NetMatch + killfeed for a net match. NetMatch node is named "NetMatch"
## (RPC path must match on every peer); killfeed is a standalone Control.
func _wire_net_match() -> void:
	if ResourceLoader.exists(MP_NET_MATCH_SCRIPT):
		_net_match = (load(MP_NET_MATCH_SCRIPT) as GDScript).new()
		_net_match.name = "NetMatch"
		add_child(_net_match)
		if _net_match.has_signal("match_ended"):
			_net_match.connect("match_ended", _on_net_match_ended)
	if ResourceLoader.exists(MP_KILLFEED_SCRIPT):
		_killfeed = (load(MP_KILLFEED_SCRIPT) as GDScript).new()
		_killfeed.name = "NetKillfeed"
		add_child(_killfeed)
		if _net_match != null and _net_match.has_signal("kill_confirmed") and _killfeed.has_method("add_entry"):
			_net_match.connect("kill_confirmed", _killfeed.add_entry)


## Host: begin the match once >= 2 players are present. If the host
## started with only themselves in the lobby, wait for the second player
## (NetMatch refuses < 2) instead of failing the start.
func _maybe_host_begin_match() -> void:
	var nm := get_node_or_null("/root/NetManager")
	if nm == null or not nm.has_method("get_players"):
		push_warning("FORGEFALL: NetManager missing — cannot start net match.")
		_end_net_match_to_menu()
		return
	var count: int = (nm.call("get_players") as Dictionary).size()
	if count >= 2:
		await get_tree().create_timer(MP_HOST_START_DELAY).timeout
		_host_begin_match()
	else:
		_mp_waiting_for_players = true
		if nm.has_signal("player_joined") and not nm.is_connected("player_joined", _on_mp_player_joined):
			nm.connect("player_joined", _on_mp_player_joined)


func _on_mp_player_joined(_id: int, _name: String) -> void:
	if not _mp_waiting_for_players or state != State.PLAYING:
		return
	var nm := get_node_or_null("/root/NetManager")
	if nm == null:
		return
	if (nm.call("get_players") as Dictionary).size() >= 2:
		_mp_waiting_for_players = false
		_disconnect_mp_wait()
		await get_tree().create_timer(MP_HOST_START_DELAY).timeout
		_host_begin_match()


func _disconnect_mp_wait() -> void:
	var nm := get_node_or_null("/root/NetManager")
	if nm != null and nm.has_signal("player_joined") and nm.is_connected("player_joined", _on_mp_player_joined):
		nm.disconnect("player_joined", _on_mp_player_joined)


func _host_begin_match() -> void:
	if _net_match == null or not is_instance_valid(_net_match):
		return
	if state != State.PLAYING:
		return
	var nm := get_node_or_null("/root/NetManager")
	if nm == null:
		return
	var players: Dictionary = nm.call("get_players")
	var peer_ids: Array = players.keys()
	var names := {}
	for pid in peer_ids:
		names[int(pid)] = str(nm.call("get_player_name", int(pid)))
	var ok: bool = _net_match.call("start_match", peer_ids, names, "tdm", MP_SCORE_LIMIT, 0.0)
	if not ok:
		push_warning("FORGEFALL: NetMatch refused start — returning to menu.")
		_end_net_match_to_menu()
		return
	# MP worker: host MP TDM starts here (roster-complete), AFTER
	# NetMatch is active so filler bot kills can score.
	if _mp_modes != null and is_instance_valid(_mp_modes) \
			and not bool(_mp_modes.get("running")):
		var roster := _mp_roster()
		_mp_modes.call("start_mp", "mp_tdm", roster[0], roster[1], true)


## Match over (host win/draw/forfeit, or host left): show the result
## briefly, then tear the match down back to the main menu.
func _on_net_match_ended(_winner_team: int, result: Dictionary) -> void:
	var text := "MATCH OVER"
	if str(result.get("reason", "")) == "host_left":
		text = "HOST LEFT"
	elif bool(result.get("draw", false)):
		text = "DRAW"
	elif result.has("winner_name"):
		text = str(result["winner_name"])
	var scores: Array = result.get("team_scores", [])
	if scores.size() >= 2:
		text += "\nALPHA %d  —  %d BRAVO" % [int(scores[0]), int(scores[1])]
	_show_mp_result(text)
	await get_tree().create_timer(4.0).timeout
	if state == State.PLAYING:
		_end_net_match_to_menu()


## Bot TDM over: show the result briefly, then tear the match down
## back to the main menu (same shape as the net-match end path).
func _on_tdm_match_ended(winner_team: int, result: Dictionary) -> void:
	if state != State.PLAYING:
		return
	var text := "MATCH OVER"
	if result.has("team_scores"):
		var scores: Array = result["team_scores"]
		if scores.size() >= 2:
			text = "%s WINS\nALPHA %d  —  %d BRAVO" % [
				"ALPHA" if winner_team == 0 else "BRAVO",
				int(scores[0]), int(scores[1])]
	_show_mp_result(text)
	await get_tree().create_timer(4.0).timeout
	if state == State.PLAYING:
		quit_to_menu()


## SP run over (Domination won, Endless / Survival death, Zombies
## wipe): show the result briefly, then tear the run down back to
## the main menu (same shape as the TDM end path above).
func _on_mode_won(_mode_name: String, score: int) -> void:
	_run_over("VICTORY\nSCORE %d" % score)


func _on_endless_run_over(score: int, best: int, is_new_best: bool) -> void:
	var text := "RUN OVER\nSCORE %d — BEST %d" % [score, best]
	if is_new_best:
		text += "\nNEW BEST"
	_run_over(text)


func _on_survival_run_over(score: int) -> void:
	_run_over("RUN OVER\nSCORE %d" % score)


func _on_zombies_run_over() -> void:
	_run_over("RUN OVER")


func _run_over(text: String) -> void:
	if state != State.PLAYING:
		return
	_show_mp_result(text)
	await get_tree().create_timer(4.0).timeout
	if state == State.PLAYING:
		quit_to_menu()


func _show_mp_result(text: String) -> void:
	if _mp_result_label != null and is_instance_valid(_mp_result_label):
		_mp_result_label.queue_free()
	var label := Label.new()
	label.name = "NetMatchResult"
	label.text = text
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	label.set_anchors_preset(Control.PRESET_CENTER)
	label.offset_left = -320
	label.offset_right = 320
	label.offset_top = -60
	label.offset_bottom = 60
	StencilStyle.apply_title(label, 44, StencilStyle.ORANGE, 4)
	add_child(label)
	_mp_result_label = label


## Tear a net match down: stop the match layer first (never free NetMatch
## with puppets still registered), close the peer, then quit to menu.
func _end_net_match_to_menu() -> void:
	_mp_waiting_for_players = false
	_disconnect_mp_wait()
	if _net_match != null and is_instance_valid(_net_match):
		if _net_match.has_method("stop_match"):
			_net_match.stop_match()
		_net_match = null
	_killfeed = null
	if _mp_result_label != null and is_instance_valid(_mp_result_label):
		_mp_result_label.queue_free()
		_mp_result_label = null
	var nm := get_node_or_null("/root/NetManager")
	if nm != null and nm.has_method("leave"):
		nm.call("leave")
	quit_to_menu()
