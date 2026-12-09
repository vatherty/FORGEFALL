# scripts/ui/stats_screen.gd
# FORGEFALL — STATS screen (Goal 6 PROGRESSION, Worker C).
# Lifetime + per-mode stats, rendered from the Stats autoload when it
# exists, else from a user://stats.json snapshot (so the screen works
# standalone in probes and before the coordinator registers the autoload).
#
# OPENING (coordinator wiring — main_menu.gd is NOT touched by this worker):
#   var screen := StatsScreen.open_in(parent)   # static helper; reuses an
#   existing StatsScreen child of `parent` if one is already there
#   screen.open() / screen.close()              # show / hide (+ `closed`)
# `closed` fires on BACK. close() hides but does NOT free the node, so
# the coordinator can keep one instance around and re-open it.
#
# Layout: full-screen modal (2%-viewport margins, UiScale fonts, the
# v0.6.1 convention) over a dim background, ONE vertical flow in a
# ScrollContainer — nothing clips, nothing overlaps. Sections:
# LIFETIME / PER-WEAPON KILLS (sorted desc) / PER-MODE / BEST ENDLESS.
# RESET is two-tap (arm -> confirm) so a stray tap can't wipe a record.
class_name StatsScreen
extends Control

signal closed

const STATS_SCENE := "res://scenes/ui/stats_screen.tscn"
const STATS_SCRIPT := "res://scripts/progression/stats.gd"

var _details_box: VBoxContainer
var _metric_kills: Label
var _metric_wins: Label
var _metric_accuracy: Label
var _lifetime_label: Label
var _weapons_label: Label
var _modes_label: Label
var _endless_label: Label
var _reset_button: Button
var _reset_armed: bool = false
var _section_labels: Array[Label] = []
# Progression block (level / XP / cosmetic equipping). Built from the
# Progression autoload; every read is guarded so the screen still works
# when the autoload is absent (headless probes).
var _prog_level: Label
var _prog_next: Label
var _prog_kinds: VBoxContainer
var _prog_status: Label


## Load the scene, add it to `parent` (reusing an existing StatsScreen
## child), open it, and return the instance. Null if the scene is missing.
static func open_in(parent: Node) -> Node:
	if parent == null:
		push_warning("StatsScreen.open_in: null parent.")
		return null
	var existing := parent.get_node_or_null("StatsScreen")
	if existing != null and existing.has_method("open"):
		existing.call("open")
		return existing
	if not ResourceLoader.exists(STATS_SCENE):
		push_warning("StatsScreen: scene missing at %s." % STATS_SCENE)
		return null
	var screen := (load(STATS_SCENE) as PackedScene).instantiate()
	screen.name = "StatsScreen"
	parent.add_child(screen)
	if screen.has_method("open"):
		screen.call("open")
	return screen


func _ready() -> void:
	StencilStyle.install_menu(self)
	set_anchors_preset(Control.PRESET_FULL_RECT)
	visible = false
	_build()
	_connect_stats()
	_connect_progression()


func _notification(what: int) -> void:
	if what == NOTIFICATION_RESIZED:
		_apply_scale()


func open() -> void:
	visible = true
	UiScale.prepare_menu(self)
	InputBindings.grab_first_focus(self)
	_reset_armed = false
	if _reset_button != null:
		_reset_button.text = "RESET STATS"
	_refresh()
	_apply_scale()


func close() -> void:
	visible = false
	closed.emit()


func _connect_stats() -> void:
	var stats: Node = get_node_or_null("/root/Stats")
	if stats != null and stats.has_signal("stats_changed"):
		if not stats.is_connected("stats_changed", _on_stats_changed):
			stats.connect("stats_changed", _on_stats_changed)


func _on_stats_changed() -> void:
	if visible:
		_refresh()


## Snapshot source: live autoload when present, else the stats file.
func _snapshot() -> Dictionary:
	var stats: Node = get_node_or_null("/root/Stats")
	if stats != null and stats.has_method("get_stats"):
		var snap: Variant = stats.call("get_stats")
		if snap is Dictionary:
			return snap as Dictionary
	var script := load(STATS_SCRIPT) as GDScript
	if script != null and script.has_method("load_snapshot"):
		var snap2: Variant = script.call("load_snapshot")
		if snap2 is Dictionary:
			return snap2 as Dictionary
	return {}


func _refresh() -> void:
	var snap := _snapshot()
	if snap.is_empty():
		snap = _empty_snapshot()
	var kills := _as_int(snap.get("kills", 0))
	var deaths := _as_int(snap.get("deaths", 0))
	var wins := _as_int(snap.get("wins", 0))
	var losses := _as_int(snap.get("losses", 0))
	var draws := _as_int(snap.get("draws", 0))
	var shots := _as_int(snap.get("shots", 0))
	var hits := _as_int(snap.get("hits", 0))
	var kd := float(kills) / float(deaths) if deaths > 0 else float(kills)
	var acc := (float(hits) / float(shots) * 100.0) if shots > 0 else 0.0
	if _metric_kills != null:
		_metric_kills.text = str(kills)
		_metric_wins.text = str(wins)
		_metric_accuracy.text = "%.0f%%" % acc
	var time_text := _format_time(float(snap.get("time_played_s", 0.0)))
	if _lifetime_label != null:
		_lifetime_label.text = "\n".join([
			"K / D            %.2f  (%d KILLS / %d DEATHS)" % [kd, kills, deaths],
			"WINS / LOSSES    %d W / %d L / %d D" % [wins, losses, draws],
			"ACCURACY         %.1f%%  (%d HITS / %d SHOTS)" % [acc, hits, shots],
			"TIME PLAYED      %s" % time_text,
			"CAPTURES         %d" % _as_int(snap.get("captures", 0)),
			"DOMINATION HOLD  %d PTS" % _as_int(snap.get("domination_hold_points", 0)),
			"WAVES CLEARED    %d" % _as_int(snap.get("waves_completed", 0)),
			"PUZZLES SOLVED   %d" % _as_int(snap.get("puzzles_completed", 0)),
			"HEADSHOT KILLS   %d" % _as_int(snap.get("headshot_kills", 0)),
		])
	if _weapons_label != null:
		_weapons_label.text = _weapons_text(snap.get("per_weapon_kills", {}))
	if _modes_label != null:
		_modes_label.text = _modes_text(snap.get("per_mode", {}))
	if _endless_label != null:
		var wave := _as_int(snap.get("best_endless_wave", 0))
		var score := _as_int(snap.get("best_endless_score", 0))
		if wave > 0 or score > 0:
			_endless_label.text = "BEST WAVE %d  ·  BEST SCORE %d" % [wave, score]
		else:
			_endless_label.text = "NO ENDLESS RUNS YET"
	_refresh_progression()


func _weapons_text(raw: Variant) -> String:
	if not (raw is Dictionary):
		return "NO KILLS YET"
	var weapons := raw as Dictionary
	if weapons.is_empty():
		return "NO KILLS YET"
	var rows: Array = []
	for wid in weapons:
		rows.append([str(wid).to_upper(), _as_int(weapons[wid], 0)])
	rows.sort_custom(func(a: Array, b: Array) -> bool: return int(a[1]) > int(b[1]))
	var lines: Array[String] = []
	for r in rows:
		lines.append("%s — %d" % [str(r[0]), int(r[1])])
	return "\n".join(lines)


func _modes_text(raw: Variant) -> String:
	if not (raw is Dictionary):
		return "NO MATCHES YET"
	var modes := raw as Dictionary
	if modes.is_empty():
		return "NO MATCHES YET"
	var keys: Array = modes.keys()
	keys.sort()
	var lines: Array[String] = []
	for m in keys:
		if not (modes[m] is Dictionary):
			continue
		var entry := modes[m] as Dictionary
		var d := _as_int(entry.get("draws", 0))
		var wl := "%dW / %dL" % [_as_int(entry.get("wins", 0)), _as_int(entry.get("losses", 0))]
		if d > 0:
			wl += " / %dD" % d
		lines.append("%s — %d MATCHES · %s" % [
			str(m).to_upper(),
			_as_int(entry.get("matches", 0)),
			wl,
		])
	if lines.is_empty():
		return "NO MATCHES YET"
	return "\n".join(lines)


# --- Progression (level / XP / cosmetics) ------------------------------------

func _connect_progression() -> void:
	var prog: Node = get_node_or_null("/root/Progression")
	if prog == null:
		return
	if prog.has_signal("xp_changed") and not prog.is_connected("xp_changed", _on_prog_xp_changed):
		prog.connect("xp_changed", _on_prog_xp_changed)
	if prog.has_signal("level_up") and not prog.is_connected("level_up", _on_prog_level_up):
		prog.connect("level_up", _on_prog_level_up)
	if prog.has_signal("unlock_earned") and not prog.is_connected("unlock_earned", _on_prog_unlock_earned):
		prog.connect("unlock_earned", _on_prog_unlock_earned)
	if prog.has_signal("equipped_changed") and not prog.is_connected("equipped_changed", _on_prog_equipped_changed):
		prog.connect("equipped_changed", _on_prog_equipped_changed)


func _on_prog_xp_changed(_total: int, _level: int) -> void:
	_refresh_progression()


func _on_prog_level_up(_level: int, _unlocks: Array) -> void:
	_refresh_progression()


func _on_prog_unlock_earned(_id: String) -> void:
	_refresh_progression()


func _on_prog_equipped_changed(_kind: String, _id: String) -> void:
	_refresh_progression()


## Level, total XP, XP-to-next and the equippable unlocks. Reads only the
## Progression autoload's public API; absent autoload -> a plain notice.
func _refresh_progression() -> void:
	if _prog_level == null or not is_instance_valid(_prog_level):
		return
	if not visible:
		return
	for child in _prog_kinds.get_children():
		_prog_kinds.remove_child(child)
		child.queue_free()
	var prog: Node = get_node_or_null("/root/Progression")
	if prog == null or not prog.has_method("get_unlocks"):
		_prog_level.text = "PROGRESSION UNAVAILABLE"
		_prog_next.text = ""
		return
	var level := int(prog.call("get_level"))
	var total := int(prog.call("get_xp"))
	var to_next := maxi(int(prog.call("get_xp_to_next_level")), 0)
	_prog_level.text = "LEVEL %d  ·  %d TOTAL XP  ·  %d XP TO NEXT" % [level, total, to_next]
	var unlocks: Array = prog.call("get_unlocks")
	var weapon_id := _camo_weapon_id()
	_rebuild_unlock_rows(unlocks, "title", str(prog.call("get_equipped_title")), Callable(prog, "equip_title"))
	_rebuild_unlock_rows(unlocks, "emblem", str(prog.call("get_equipped_emblem")), Callable(prog, "equip_emblem"))
	_rebuild_unlock_rows(unlocks, "camo", str(prog.call("get_equipped_camo", weapon_id)), Callable(self, "_equip_camo_unlock"))
	var next_locked: Dictionary = {}
	for raw in unlocks:
		if raw is Dictionary and not bool((raw as Dictionary).get("unlocked", false)):
			next_locked = raw as Dictionary
			break
	if next_locked.is_empty():
		_prog_next.text = "ALL COSMETIC UNLOCKS EARNED"
	else:
		_prog_next.text = "NEXT UNLOCK — %s AT LEVEL %d" % [
			str(next_locked.get("name", "")).to_upper(),
			int(next_locked.get("required_level", 1)),
		]


## One kind (title / emblem / camo): a caption + ONE dropdown of the
## unlocked ids. A button-per-unlock row wrapped onto several lines as the
## list grew and pushed the BACK/RESET buttons off the single screen the
## menu-layout suite requires; a dropdown is a fixed-height row.
## `equip` is the existing Progression equip_* callable.
func _rebuild_unlock_rows(unlocks: Array, kind: String, equipped_id: String, equip: Callable) -> void:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 12)
	var caption := Label.new()
	caption.text = kind.to_upper()
	caption.custom_minimum_size.x = 74
	StencilStyle.apply_body(caption, 18, StencilStyle.TEXT_DIM, 3)
	row.add_child(caption)
	var pick := OptionButton.new()
	pick.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var selected_index := -1
	var ids: Array[String] = []
	for raw in unlocks:
		if not (raw is Dictionary):
			continue
		var u := raw as Dictionary
		if str(u.get("type", "")) != kind or not bool(u.get("unlocked", false)):
			continue
		var id := str(u.get("id", ""))
		var label := str(u.get("name", id)).to_upper()
		pick.add_item(label + ("  (equipped)" if id == equipped_id else ""))
		ids.append(id)
		if id == equipped_id:
			selected_index = pick.item_count - 1
	if pick.item_count == 0:
		var none := Label.new()
		none.text = "NONE UNLOCKED YET"
		StencilStyle.apply_body(none, 16, StencilStyle.TEXT_DIM, 2)
		row.add_child(none)
	else:
		if selected_index >= 0:
			pick.select(selected_index)
		pick.item_selected.connect(func(index: int) -> void:
			if index >= 0 and index < ids.size():
				_on_equip_unlock(equip, ids[index])
		)
		row.add_child(pick)
	_prog_kinds.add_child(row)


func _on_equip_unlock(equip: Callable, id: String) -> void:
	if bool(equip.call(id)):
		_click()
		# Deferred: this runs from a control that the rebuild will replace.
		call_deferred("_refresh_progression")


## Camo equips attach to the active loadout's primary weapon (the weapon
## rows themselves are owned by the weapon-side camo application).
func _equip_camo_unlock(camo_id: String) -> bool:
	var prog: Node = get_node_or_null("/root/Progression")
	if prog == null:
		return false
	return bool(prog.call("equip_camo", _camo_weapon_id(), camo_id))


func _camo_weapon_id() -> String:
	var lo: Node = get_node_or_null("/root/Loadouts")
	if lo != null and lo.has_method("get_active_loadout"):
		var entry: Dictionary = lo.call("get_active_loadout")
		var primary := str(entry.get("primary", ""))
		if not primary.is_empty():
			return primary
	return "ar7"


func _on_reset_pressed() -> void:
	if not _reset_armed:
		_reset_armed = true
		if _reset_button != null:
			_reset_button.text = "TAP AGAIN TO CONFIRM RESET"
		# Auto-disarm after 3 s so the armed state can't linger.
		await get_tree().create_timer(3.0).timeout
		_reset_armed = false
		# The screen (and its button) may have been freed or hidden while
		# the timer ran: re-check validity AND visibility after the await.
		if is_instance_valid(_reset_button) and visible:
			_reset_button.text = "RESET STATS"
		return
	_reset_armed = false
	if _reset_button != null:
		_reset_button.text = "RESET STATS"
	var stats: Node = get_node_or_null("/root/Stats")
	if stats != null and stats.has_method("reset_stats"):
		stats.call("reset_stats")
	else:
		var script := load(STATS_SCRIPT) as GDScript
		if script != null and script.has_method("reset_file"):
			script.call("reset_file")
	_refresh()


func _on_back_pressed() -> void:
	_click()
	close()


func _click() -> void:
	var s := get_node_or_null("/root/Sfx")
	if s != null and s.has_method("play_2d"):
		s.play_2d("ui_click")


# --- Layout (built in code; .tscn is a thin shell) ---------------------------

func _build() -> void:
	StencilStyle.cinematic_background(self, "armory")
	var margin := MarginContainer.new()
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	for edge in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + edge, 48)
	add_child(margin)
	var scroll := UiScale.page()
	margin.add_child(scroll)
	var content := VBoxContainer.new()
	content.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	content.size_flags_vertical = Control.SIZE_EXPAND_FILL
	content.add_theme_constant_override("separation", 8)
	scroll.add_child(content)
	var hdr := StencilStyle.section_header(content, "SERVICE RECORD")
	# One-screen budget (1280x800): the shared 46px section title is
	# more vertical spend than this screen can afford alongside the
	# metrics + progression + details blocks, so the title is capped
	# locally — the actions row must stay above the 800px fold.
	if hdr.get_child_count() > 0 and hdr.get_child(0) is Label:
		(hdr.get_child(0) as Label).add_theme_font_size_override("font_size", 34)
	var metrics := HBoxContainer.new()
	metrics.add_theme_constant_override("separation", 32)
	content.add_child(metrics)
	_metric_kills = _metric(metrics, "KILLS")
	_metric_wins = _metric(metrics, "WINS")
	_metric_accuracy = _metric(metrics, "ACCURACY")
	# Progression: level / XP + cosmetic equipping. Same one-scroll page.
	var prog_box := VBoxContainer.new()
	prog_box.add_theme_constant_override("separation", 4)
	content.add_child(prog_box)
	var prog_head := Label.new()
	StencilStyle.apply_body(prog_head, 24, StencilStyle.ORANGE, 3)
	prog_head.text = "OPERATOR PROGRESSION"
	prog_box.add_child(prog_head)
	_prog_level = Label.new()
	_prog_level.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	StencilStyle.apply_body(_prog_level, 22, StencilStyle.TEXT, 2)
	prog_box.add_child(_prog_level)
	_prog_next = Label.new()
	_prog_next.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	StencilStyle.apply_body(_prog_next, 18, StencilStyle.GOLD, 2)
	prog_box.add_child(_prog_next)
	_prog_kinds = VBoxContainer.new()
	_prog_kinds.add_theme_constant_override("separation", 6)
	prog_box.add_child(_prog_kinds)
	_prog_status = Label.new()
	# Zero-height hint: kept as the node other code binds to, but the line
	# itself was pushing the BACK/RESET row off the single stats screen.
	_prog_status.visible = false
	prog_box.add_child(_prog_status)
	var details := VBoxContainer.new()
	_details_box = details
	details.custom_minimum_size.x = 600
	details.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	details.add_theme_constant_override("separation", 8)
	content.add_child(details)
	_lifetime_label = _section(details, "COMBAT SUMMARY", "")
	_weapons_label = _section(details, "WEAPON RECORD", "")
	_modes_label = _section(details, "MATCH HISTORY", "")
	_endless_label = _section(details, "ENDLESS RECORD", "")
	var fill := Control.new()
	fill.size_flags_vertical = Control.SIZE_EXPAND_FILL
	content.add_child(fill)
	var actions := HBoxContainer.new()
	actions.add_theme_constant_override("separation", 24)
	content.add_child(actions)
	var back := Button.new()
	back.text = "‹  BACK"
	back.custom_minimum_size = Vector2(160, 44)
	StencilStyle.navigation_button(back)
	back.pressed.connect(_on_back_pressed)
	actions.add_child(back)
	_reset_button = Button.new()
	_reset_button.text = "RESET STATS"
	StencilStyle.style_button(_reset_button)
	_reset_button.pressed.connect(_on_reset_pressed)
	actions.add_child(_reset_button)
	_apply_scale()


func _metric(parent: Control, caption: String) -> Label:
	var column := VBoxContainer.new()
	column.custom_minimum_size.x = 96
	parent.add_child(column)
	var value := Label.new()
	StencilStyle.apply_title(value, 64)
	value.text = "0"
	column.add_child(value)
	var label := Label.new()
	label.text = caption
	StencilStyle.apply_body(label, 16, StencilStyle.TEXT_DIM)
	column.add_child(label)
	return value


func _section(parent: VBoxContainer, heading: String, body: String) -> Label:
	var head := Label.new()
	StencilStyle.apply_body(head, 24, StencilStyle.ORANGE, 3)
	head.text = heading
	var stack := VBoxContainer.new()
	stack.add_theme_constant_override("separation", 6)
	parent.add_child(stack)
	stack.add_child(head)
	var label := Label.new()
	label.name = heading.replace(" ", "_")
	StencilStyle.apply_body(label, 22, StencilStyle.TEXT, 2)
	label.text = body
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	stack.add_child(label)
	label.visible = heading == "WEAPON RECORD"
	if heading != "WEAPON RECORD":
		var toggle := Button.new()
		toggle.text = heading + "  +"
		toggle.toggle_mode = true
		StencilStyle.navigation_button(toggle)
		toggle.add_theme_font_size_override("font_size", 22)
		toggle.toggled.connect(func(pressed: bool) -> void: label.visible = pressed)
		stack.add_child(toggle)
		stack.move_child(toggle, 0)
		head.visible = false
	_section_labels.append(label)
	return label


func _apply_scale() -> void:
	var vp := get_viewport_rect().size
	if vp.x <= 0 or vp.y <= 0:
		return
	if _details_box != null:
		_details_box.custom_minimum_size.x = minf(600, maxf(280, vp.x - 96))
	for metric in [_metric_kills, _metric_wins, _metric_accuracy]:
		if metric != null:
			# Cap by viewport HEIGHT as well as width: at 1280x800 the
			# width term alone yields 64 and the hero row's height then
			# pushes the actions row below the one-screen fold.
			metric.add_theme_font_size_override("font_size",
				clampi(mini(int(vp.x * 0.05), int(vp.y * 0.07)), 32, 64))
	for l in _section_labels:
		if is_instance_valid(l):
			l.add_theme_font_size_override("font_size", StencilStyle.menu_font(22, vp))
	if _prog_level != null and is_instance_valid(_prog_level):
		_prog_level.add_theme_font_size_override("font_size", StencilStyle.menu_font(22, vp))
	if _prog_next != null and is_instance_valid(_prog_next):
		_prog_next.add_theme_font_size_override("font_size", StencilStyle.menu_font(18, vp))
	if _prog_status != null and is_instance_valid(_prog_status):
		_prog_status.add_theme_font_size_override("font_size", StencilStyle.menu_font(18, vp))
	# Margin tracks ~2% of the viewport (v0.6.1 full-screen-modal rule).
	# Guard: a resize can fire before _build() has added the children.
	if get_child_count() < 2:
		return
	var m := get_child(1) as MarginContainer
	if m != null:
		var px := int(vp.x * 0.02)
		var py := int(vp.y * 0.02)
		m.add_theme_constant_override("margin_left", px)
		m.add_theme_constant_override("margin_top", py)
		m.add_theme_constant_override("margin_right", px)
		m.add_theme_constant_override("margin_bottom", py)


func _empty_snapshot() -> Dictionary:
	var script := load(STATS_SCRIPT) as GDScript
	if script != null and script.has_method("default_stats"):
		var d: Variant = script.call("default_stats")
		if d is Dictionary:
			return d as Dictionary
	return {}


func _as_int(v: Variant, fallback: int = 0) -> int:
	if v is int:
		return v as int
	if v is float:
		return int(v as float)
	if v is String and (v as String).is_valid_int():
		return int(v as String)
	return fallback


func _format_time(seconds: float) -> String:
	var script := load(STATS_SCRIPT) as GDScript
	if script != null and script.has_method("format_time"):
		var t: Variant = script.call("format_time", seconds)
		if t is String:
			return t as String
	var total := maxi(0, int(seconds))
	return "%ds" % total
