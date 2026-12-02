# verify_menu_focus.gd — Items 2+3 (2026-12-02): controller navigation
# in ALL menus + every menu fits ONE screen at the Deck's 1280x800.
#
# For each menu screen, in each of its states (tabs / overlays / panels):
#   (a) NO ScrollContainer exists anywhere in the built UI.
#   (b) Every visible interactive control has focus_mode == FOCUS_ALL
#       (FOCUS_CLICK / FOCUS_NONE are skipped by ui_* traversal — the
#       "controller won't go down" bug).
#   (c) Every visible interactive control's global rect is fully inside
#       the 1280x800 viewport (nothing lives below a fold).
#   (d) Focus traversal (ui_focus_next, the RB/Tab path) starting from
#       the menu's initial focus visits EVERY visible, enabled
#       interactive control.
#   (e) From the topmost control, D-pad Down (joy button 12) AND left
#       stick Down (joy axis 1 +1) each move focus to another control.
# Usage: godot --headless --path <proj> --script res://tools/verify_menu_focus.gd
extends SceneTree

const VIEW := Vector2(1280, 800)

var _pass := 0
var _fail := 0


func _check(name: String, cond: bool) -> void:
	if cond:
		_pass += 1
		print("MENUFOCUS PASS: ", name)
	else:
		_fail += 1
		printerr("MENUFOCUS FAIL: ", name)


func _initialize() -> void:
	root.size = Vector2i(1280, 800)
	call_deferred("run")


func _is_interactive(c: Control) -> bool:
	return c is BaseButton or c is LineEdit or c is TextEdit \
		or c is Range or c is ItemList or c is Tree or c is TabBar


func _is_enabled(c: Control) -> bool:
	if c is BaseButton:
		return not (c as BaseButton).disabled
	if c is Range:
		return (c as Range).editable
	if c is LineEdit:
		return (c as LineEdit).editable
	if c is TextEdit:
		return (c as TextEdit).editable
	return true


func _collect(node: Node, scrolls: Array, interactives: Array) -> void:
	if node is ScrollContainer:
		scrolls.append(node)
	if node is Control:
		var c := node as Control
		if _is_interactive(c) and c.is_visible_in_tree():
			interactives.append(c)
	for ch in node.get_children():
		_collect(ch, scrolls, interactives)


func _action_event(action: String) -> InputEventAction:
	var ev := InputEventAction.new()
	ev.action = action
	ev.pressed = true
	return ev


## First Control under a (possibly CanvasLayer) menu root, for focus.
func _focus_root(node: Node) -> Control:
	if node is Control:
		return node as Control
	for ch in node.get_children():
		var hit := _focus_root(ch)
		if hit != null:
			return hit
	return null


## Deliver through Input.parse_input_event (the real hardware path):
## viewport.push_input bypasses the action-state tracking that
## joypad-motion focus navigation needs, so stick events delivered
## that way silently do nothing — on hardware they work.
func _send(ev: InputEvent) -> void:
	Input.parse_input_event(ev)


func _send_action(action: String) -> void:
	_send(_action_event(action))
	var rel := InputEventAction.new()
	rel.action = action
	rel.pressed = false
	_send(rel)


func _send_joy_button(btn: int) -> void:
	_send(_joy_button(btn))
	var rel := InputEventJoypadButton.new()
	rel.device = -1
	rel.button_index = btn
	rel.pressed = false
	_send(rel)


func _send_stick(axis: int, value: float) -> void:
	var ev := InputEventJoypadMotion.new()
	ev.device = -1
	ev.axis = axis
	ev.axis_value = value
	_send(ev)
	var rel := InputEventJoypadMotion.new()
	rel.device = -1
	rel.axis = axis
	rel.axis_value = 0.0
	_send(rel)


func _joy_button(btn: int) -> InputEventJoypadButton:
	var ev := InputEventJoypadButton.new()
	ev.device = -1
	ev.button_index = btn
	ev.pressed = true
	return ev


func _stick_down() -> InputEventJoypadMotion:
	var ev := InputEventJoypadMotion.new()
	ev.device = -1
	ev.axis = JOY_AXIS_LEFT_Y
	ev.axis_value = 1.0
	return ev


## Full check for one menu in its current state. Returns the number of
## visible interactive controls seen.
func _check_state(menu_name: String, state: String, holder: Node) -> int:
	await process_frame
	await process_frame
	var scrolls: Array = []
	var controls: Array = []
	_collect(holder, scrolls, controls)
	var tag := "%s/%s" % [menu_name, state]
	_check(tag + ": no ScrollContainer in built UI (got %d)" % scrolls.size(), scrolls.is_empty())
	var vp := Rect2(Vector2.ZERO, VIEW)
	var enabled: Array = []
	for c in controls:
		_check(tag + ": focusable (FOCUS_ALL) " + str(c.get_path()), c.focus_mode == Control.FOCUS_ALL)
		var rect_ok := vp.encloses(c.get_global_rect())
		if not rect_ok:
			print("MENUFOCUS RECT: ", tag, " ", c.get_path(), " rect=", c.get_global_rect())
		_check(tag + ": on one screen " + str(c.get_path()), rect_ok)
		if _is_enabled(c):
			enabled.append(c)
	# (d) traversal via ui_focus_next from the initial focus owner.
	root.get_viewport().gui_release_focus()
	UiScale.prepare_menu(holder)
	var focus_root := _focus_root(holder)
	var started: Control = null
	if focus_root != null:
		started = InputBindings.grab_first_focus(focus_root)
	if started == null and not enabled.is_empty():
		# CanvasLayer menus (settings/dialog): grab_first_focus needs a
		# Control root; start the cycle at the first enabled control.
		started = enabled[0]
		started.grab_focus()
	await process_frame
	var visited := {}
	var owner := root.get_viewport().gui_get_focus_owner()
	if owner != null:
		visited[owner] = true
	var steps := enabled.size() * 3 + 6
	for i in steps:
		_send_action("ui_focus_next")
		await process_frame
		owner = root.get_viewport().gui_get_focus_owner()
		if owner != null:
			visited[owner] = true
	for c in enabled:
		_check(tag + ": reachable by focus traversal " + str(c.get_path()), visited.has(c))
	# (e) D-pad and left stick move focus off the top control (Down,
	# or Right for purely horizontal rows like the sandbox buttons).
	if enabled.size() >= 2:
		var top: Control = enabled[0]
		for c in enabled:
			if c.get_global_rect().position.y < top.get_global_rect().position.y - 1.0 \
					or (absf(c.get_global_rect().position.y - top.get_global_rect().position.y) <= 1.0 \
					and c.get_global_rect().position.x < top.get_global_rect().position.x):
				top = c
		top.grab_focus()
		await process_frame
		_send_joy_button(JOY_BUTTON_DPAD_DOWN)
		await process_frame
		var after_dpad := root.get_viewport().gui_get_focus_owner()
		if after_dpad == null or after_dpad == top:
			top.grab_focus()
			await process_frame
			_send_joy_button(JOY_BUTTON_DPAD_RIGHT)
			await process_frame
			after_dpad = root.get_viewport().gui_get_focus_owner()
		_check(tag + ": D-pad moves focus from top control", after_dpad != null and after_dpad != top)
		top.grab_focus()
		await process_frame
		_send_stick(JOY_AXIS_LEFT_Y, 1.0)
		await process_frame
		var after_stick := root.get_viewport().gui_get_focus_owner()
		if after_stick == null or after_stick == top:
			top.grab_focus()
			await process_frame
			_send_stick(JOY_AXIS_LEFT_X, 1.0)
			await process_frame
			after_stick = root.get_viewport().gui_get_focus_owner()
		_check(tag + ": left stick moves focus from top control", after_stick != null and after_stick != top)
	print("MENUFOCUS STATE: %s — %d interactive (%d enabled)" % [tag, controls.size(), enabled.size()])
	return controls.size()


func _pin(inst: Control) -> Control:
	root.add_child(inst)
	inst.set_anchors_preset(Control.PRESET_TOP_LEFT, true)
	inst.position = Vector2.ZERO
	inst.size = VIEW
	return inst


func _free(node: Node) -> void:
	if node != null and is_instance_valid(node):
		node.queue_free()
	await process_frame
	await process_frame


func run() -> void:
	# Headless resets a window size set in _initialize; set it again
	# after the first frame, where it sticks (visible rect 1280x800).
	await process_frame
	root.size = Vector2i(1280, 800)
	await process_frame
	InputBindings.ensure_loaded()
	# Input map: D-pad + left stick on every ui_* direction, A = accept.
	for action in ["ui_up", "ui_down", "ui_left", "ui_right"]:
		var has_btn := false
		var has_stick := false
		for e in InputMap.action_get_events(action):
			if e is InputEventJoypadButton:
				has_btn = true
			if e is InputEventJoypadMotion:
				has_stick = true
		_check("input %s has D-pad event" % action, has_btn)
		_check("input %s has left-stick event" % action, has_stick)

	# --- Main menu: stack, mode overlay, deploy panel, legacy options ---
	var menu := _pin((load("res://scenes/ui/main_menu.tscn") as PackedScene).instantiate())
	await _check_state("main_menu", "stack", menu)
	menu.call("_on_single_player")
	await _check_state("main_menu", "mode_overlay", menu)
	menu.call("_on_mode_start_pressed", "tdm")
	await _check_state("main_menu", "deploy", menu)
	menu.call("_close_deploy")
	menu.call("_close_mode_select")
	var opt_panel: Control = menu.get("_options_panel")
	if opt_panel != null:
		opt_panel.visible = true
		await _check_state("main_menu", "options_panel", menu)
		opt_panel.visible = false
	await _free(menu)

	# --- Settings: all six tabs, one screen each ---
	var settings: Node = load("res://scripts/ui/settings_menu.gd").open_in(root)
	await process_frame
	var tabs := settings.find_child("SettingsTabs", true, false) as TabContainer
	_check("settings has 6 tabs", tabs != null and tabs.get_tab_count() == 6)
	if tabs != null:
		for i in tabs.get_tab_count():
			tabs.current_tab = i
			await _check_state("settings", tabs.get_tab_title(i), settings)
	await _free(settings)

	# --- Pause menu (+ its quick-options box opened) ---
	var pause := _pin((load("res://scenes/ui/pause_menu.tscn") as PackedScene).instantiate())
	await _check_state("pause_menu", "main", pause)
	var obox: Control = pause.get("_options_box")
	if obox != null:
		obox.visible = true
		await _check_state("pause_menu", "options_open", pause)
	await _free(pause)

	# --- Multiplayer menu (browse state) ---
	var mp := _pin((load("res://scenes/multiplayer_menu.tscn") as PackedScene).instantiate())
	await _check_state("multiplayer_menu", "browse", mp)
	await _free(mp)

	# --- Loadout picker: list + editor states ---
	var picker := _pin((load("res://scenes/ui/loadout_picker.tscn") as PackedScene).instantiate())
	picker.call("open")
	await _check_state("loadout_picker", "list", picker)
	picker.call("_on_new_pressed")
	await _check_state("loadout_picker", "editor", picker)
	await _free(picker)

	# --- Forge menu: every tab ---
	var forge := _pin((load("res://scenes/ui/forge_menu.tscn") as PackedScene).instantiate())
	if forge.has_method("open"):
		forge.call("open")
	else:
		forge.visible = true
	await process_frame
	var ftabs := forge.get("_tabs") as TabContainer
	_check("forge has tabs", ftabs != null)
	if ftabs != null:
		for i in ftabs.get_tab_count():
			ftabs.current_tab = i
			await _check_state("forge_menu", ftabs.get_tab_title(i), forge)
	await _free(forge)

	# --- Mod Creator menu: every tab ---
	var creator := _pin((load("res://scenes/ui/mod_creator_menu.tscn") as PackedScene).instantiate())
	await process_frame
	var ctabs := creator.get("_tabs") as TabContainer
	_check("mod creator has tabs", ctabs != null)
	if ctabs != null:
		for i in ctabs.get_tab_count():
			ctabs.current_tab = i
			await _check_state("mod_creator_menu", ctabs.get_tab_title(i), creator)
	await _free(creator)

	# --- Rebind menu (two-column, one screen) ---
	var holder := Control.new()
	holder.name = "RebindHolder"
	root.add_child(holder)
	holder.set_anchors_preset(Control.PRESET_TOP_LEFT, true)
	holder.size = VIEW
	var rebind: Node = RebindMenu.open_in(holder)
	await _check_state("rebind_menu", "bindings", holder)
	await _free(holder)

	# --- Stats screen ---
	var stats := _pin((load("res://scenes/ui/stats_screen.tscn") as PackedScene).instantiate())
	stats.call("open")
	await _check_state("stats_screen", "record", stats)
	await _free(stats)

	# --- Update dialog ---
	var dialog: Node = (load("res://scripts/ui/update_dialog.gd") as GDScript).new()
	root.add_child(dialog)
	dialog.call("show_available", "9.9.9", "Test changelog line.")
	await _check_state("update_dialog", "available", dialog)
	await _free(dialog)

	# --- Chat panel (Mod Creator CHAT tab body) ---
	var chat_holder := Control.new()
	chat_holder.name = "ChatHolder"
	root.add_child(chat_holder)
	chat_holder.set_anchors_preset(Control.PRESET_TOP_LEFT, true)
	chat_holder.size = VIEW
	var chat: Node = (load("res://scripts/ui/chat_panel.gd") as GDScript).new()
	chat_holder.add_child(chat)
	(chat as Control).set_anchors_preset(Control.PRESET_FULL_RECT)
	await _check_state("chat_panel", "chat", chat_holder)
	await _free(chat_holder)

	# --- Sandbox test room ---
	var sandbox := _pin((load("res://scenes/ui/sandbox_test_room.tscn") as PackedScene).instantiate())
	await _check_state("sandbox_test_room", "main", sandbox)
	await _free(sandbox)

	print("MENUFOCUS SUMMARY: %d passed, %d failed" % [_pass, _fail])
	quit(1 if _fail > 0 else 0)
