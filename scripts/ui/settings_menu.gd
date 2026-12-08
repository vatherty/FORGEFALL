# One settings screen shared by the main menu and paused gameplay.
extends CanvasLayer

signal closed
var _panel: PanelContainer
var _title: Label
var _body: VBoxContainer
var _key: LineEdit
var _status: Label
var _controls: Dictionary = {}
var _key_saved := false
var _key_state: Label
var _reset_armed := false
var _tabs: TabContainer
var _current_tab := ""
var _tab_keys: Dictionary = {}  # Plan-50 #25: category -> Array[String] of preference keys with controls on that tab
var _tab_reset_armed: Dictionary = {}  # category -> bool (two-press confirm, same as global reset)
var _slider_values: Dictionary = {}  # Plan-50 #26: preference key -> numeric readout Label beside its slider

static func open_in(parent: Node) -> Node:
	var existing := parent.get_node_or_null("SettingsMenu")
	if existing != null:
		return existing
	var menu: Node = load("res://scripts/ui/settings_menu.gd").new()
	menu.name = "SettingsMenu"
	parent.add_child(menu)
	return menu

func _ready() -> void:
	layer = 100
	process_mode = Node.PROCESS_MODE_ALWAYS
	MouseCapture.set_menu()
	var panel := PanelContainer.new()
	_panel = panel
	panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var style := StyleBoxFlat.new()
	style.bg_color = Color("15191f")
	style.set_content_margin_all(24)
	panel.add_theme_stylebox_override("panel", style)
	add_child(panel)
	StencilStyle.install_menu(panel)
	panel.theme = panel.theme.duplicate()
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 8)
	panel.add_child(column)
	var header := HBoxContainer.new()
	column.add_child(header)
	var title := Label.new()
	_title = title
	title.text = "SETTINGS"
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title.add_theme_font_size_override("font_size", 30)
	header.add_child(title)
	var back := _button(header, "BACK", _close)
	back.grab_focus.call_deferred()
	var tabs := TabContainer.new()
	_tabs = tabs
	tabs.name = "SettingsTabs"
	tabs.clip_tabs = true
	tabs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	column.add_child(tabs)
	for category in ["CONTROLS", "AUDIO", "DISPLAY", "MOBILE", "EFFECTS", "FORGE AI"]:
		# One screen per tab (2026-12-02): a clipped page, not a scroller.
		var scroll := UiScale.page(category)
		tabs.add_child(scroll)
		_body = VBoxContainer.new()
		_body.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		_body.add_theme_constant_override("separation", 6)
		scroll.add_child(_body)
		_current_tab = category
		_tab_keys[category] = []
		match category:
			"CONTROLS":
				_slider("Look sensitivity", "sensitivity", 0.2, 3.0, 0.05)
				_slider("ADS sensitivity multiplier", "ads_sensitivity", 0.1, 1.0, 0.05)
				_toggle("Invert vertical aim", "invert_y")
				_toggle("Toggle sprint (press to start / stop)", "toggle_sprint")
				_toggle("Toggle crouch (press to crouch / stand)", "toggle_crouch")
				_button(_body, "KEYBOARD / CONTROLLER BINDINGS", func(): RebindMenu.open_in(self))
			"AUDIO":
				for pair in [["Master volume", "master_vol"], ["Music / ambience", "music_vol"], ["Sound effects", "sfx_vol"], ["Menu sounds", "ui_vol"]]:
					_slider(pair[0], pair[1], 0, 1, 0.01)
			"DISPLAY":
				_slider("Field of view", "fov", 65, 110, 1)
				_slider("Camera bob / shake intensity", "camera_motion", 0, 1, 0.05)
				var quality := OptionButton.new()
				for label in ["LOW · 70% resolution", "MEDIUM · 85% resolution", "HIGH · 100% resolution"]:
					quality.add_item(label)
				quality.selected = int(Preferences.values.quality)
				quality.custom_minimum_size.y = 40
				_body.add_child(quality)
				_controls.quality = quality
				_register_key("quality")
				quality.item_selected.connect(func(index: int): _save("quality", index))
				var gfx := OptionButton.new()
				for label in ["GRAPHICS · LOW (phone-safe)", "GRAPHICS · HIGH (shadows, grading, glow, grit)"]:
					gfx.add_item(label)
				gfx.selected = int(Preferences.values.gfx_tier)
				gfx.custom_minimum_size.y = 40
				_body.add_child(gfx)
				_controls.gfx_tier = gfx
				_register_key("gfx_tier")
				# Plan-50 #29 (settings half): team palette selector. The HUD
				# worker consumes Preferences.values.team_palette (0 =
				# standard, 1 = colourblind-safe); this menu only owns the
				# key, the control and persistence.
				var palette := OptionButton.new()
				for palette_label in ["TEAM COLOURS · STANDARD", "TEAM COLOURS · COLOURBLIND-SAFE"]:
					palette.add_item(palette_label)
				palette.selected = clampi(int(Preferences.values.team_palette), 0, 1)
				palette.custom_minimum_size.y = 40
				_body.add_child(palette)
				_controls.team_palette = palette
				_register_key("team_palette")
				palette.item_selected.connect(func(index: int): _save("team_palette", index))
				gfx.item_selected.connect(func(index: int): _save("gfx_tier", index))
				_toggle("Vertical sync", "vsync", OS.has_feature("web"))
				_toggle("Fullscreen", "fullscreen", OS.has_feature("web"))
				_note("In browsers, use your browser's fullscreen and display controls." if OS.has_feature("web") else "Display changes apply immediately. The GRAPHICS tier applies when the next map loads.")
			"MOBILE":
				_slider("Touch look sensitivity", "touch_sensitivity", 0.2, 3, 0.05)
				_slider("Action button opacity", "touch_opacity", 0.3, 1, 0.05)
				_toggle("Vibration (supported devices)", "haptics")
				_note("Drag FIRE to aim while shooting. ADS toggles aim. USE becomes PLACE when previewing a structure.")
			"EFFECTS":
				_toggle("Enable screen effects", "effects_enabled")
				_controls.effects_enabled.toggled.connect(func(_value: bool): _sync_effects_controls())
				var looks := OptionButton.new()
				for look_name in ScreenEffects.LOOK_NAMES:
					looks.add_item(look_name)
				looks.selected = clampi(int(Preferences.values.effects_look), 0, ScreenEffects.LOOK_NAMES.size() - 1)
				looks.custom_minimum_size.y = 40
				_body.add_child(looks)
				_controls.effects_look = looks
				_register_key("effects_look")
				looks.item_selected.connect(func(index: int): _save("effects_look", index))
				_slider("Effect intensity", "effects_strength", 0, 1, 0.05)
				_toggle("Lightweight mode (recommended on Web)", "effects_lightweight")
				_toggle("Bodycam lens distortion", "effects_lens")
				_toggle("Film grain", "effects_grain")
				_toggle("Darkened edges", "effects_vignette")
				_toggle("Bodycam color fringing (full mode only)", "effects_chromatic")
				_toggle("Retro scanlines", "effects_scanlines")
				_sync_effects_controls()
				_grid_effect_toggles()
				_note("Effects apply to the game view. Menus and touch buttons stay clear. Turn effects off for best performance. While effects are off, the options below are greyed out: they keep your choices but do nothing until effects are turned on. Lightweight mode skips extra color-fringing samples. Night vision is a visual filter. Bodycam does not change camera motion.")
			"FORGE AI":
				_build_ai()
		# Plan-50 #25: per-tab reset for every tab that owns preference
		# keys. FORGE AI owns none (its key lives in ForgeConfig and every
		# reset preserves it), so it gets no per-tab reset button.
		if category != "FORGE AI":
			var tab_name: String = category
			_button(_body, "RESET %s SETTINGS" % tab_name, func(): _reset_tab(tab_name))
	_status = Label.new()
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	column.add_child(_status)
	_button(column, "RESET GAME SETTINGS", _reset)
	get_viewport().size_changed.connect(_layout)
	UiScale.prepare_menu(self)
	# Controller/keyboard entry: focus the first control so gamepad
	# navigation works immediately, without needing a mouse.
	InputBindings.grab_first_focus(_panel)
	_layout.call_deferred()

## EFFECTS tab one-screen fit (2026-12-02): the six effect toggles
## move from a single tall column into a 2-column grid (3 rows).
func _grid_effect_toggles() -> void:
	var keys := ["effects_lightweight", "effects_lens", "effects_grain", "effects_vignette", "effects_chromatic", "effects_scanlines"]
	var first: Control = _controls.get(keys[0])
	if first == null:
		return
	var grid := GridContainer.new()
	grid.columns = 2
	grid.add_theme_constant_override("h_separation", 16)
	grid.add_theme_constant_override("v_separation", 4)
	var idx := first.get_index()
	_body.add_child(grid)
	_body.move_child(grid, idx)
	for key in keys:
		var c: Control = _controls.get(key)
		if c != null:
			c.reparent(grid)


func _note(message: String) -> Label:
	var label := Label.new()
	label.text = message
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_body.add_child(label)
	return label

func _register_key(key: String) -> void:
	# Plan-50 #25: record which tab a preference key's control lives on,
	# so that tab's reset restores exactly those keys.
	if _current_tab.is_empty():
		return
	var keys: Array = _tab_keys.get(_current_tab, [])
	if not keys.has(key):
		keys.append(key)
		_tab_keys[_current_tab] = keys

func _format_slider_value(number: float, step: float) -> String:
	# Plan-50 #26: readout precision follows the slider's own step —
	# integer-step sliders (FOV) read as integers, the rest at 2 decimals
	# (the EFFECTS intensity pattern).
	if step >= 1.0:
		return str(int(round(number)))
	return "%.2f" % number

func _slider(label: String, key: String, minimum: float, maximum: float, step: float) -> void:
	_register_key(key)
	var name_label := Label.new()
	name_label.text = label
	_body.add_child(name_label)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 12)
	_body.add_child(row)
	var slider := HSlider.new()
	slider.min_value = minimum
	slider.max_value = maximum
	slider.step = step
	slider.value = float(Preferences.values[key])
	slider.custom_minimum_size.y = 36
	slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(slider)
	_controls[key] = slider
	# Plan-50 #26: numeric readout beside the slider, updated live while
	# dragging (same value_changed path that saves).
	var value := Label.new()
	value.custom_minimum_size.x = 56
	value.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	row.add_child(value)
	_slider_values[key] = value
	var update := func(number: float): value.text = _format_slider_value(number, step)
	update.call(slider.value)
	slider.value_changed.connect(func(number: float): update.call(number); _save(key, number))

func _toggle(label: String, key: String, disabled := false) -> void:
	_register_key(key)
	var toggle := CheckButton.new()
	toggle.text = label
	toggle.button_pressed = bool(Preferences.values[key])
	toggle.custom_minimum_size.y = 38
	toggle.disabled = disabled
	_body.add_child(toggle)
	_controls[key] = toggle
	toggle.toggled.connect(func(value: bool): _save(key, value))

func _sync_effects_controls() -> void:
	# Gate deferral fix: while the master effects switch is off, the EFFECTS
	# sub-controls must not present as live — they keep their stored values
	# but are greyed out, so shown state matches actual behaviour (nothing
	# is applied until the master switch is on).
	if not _controls.has("effects_enabled"):
		return
	var active := bool(Preferences.values.effects_enabled)
	for key in ["effects_look", "effects_lightweight", "effects_lens", "effects_grain", "effects_vignette", "effects_chromatic", "effects_scanlines"]:
		var control: Control = _controls.get(key)
		if control is BaseButton:
			control.disabled = not active
	var slider: Control = _controls.get("effects_strength")
	if slider is HSlider:
		slider.editable = active

func _button(parent: Node, text: String, callback: Callable) -> Button:
	var button := Button.new()
	button.text = text
	button.custom_minimum_size.y = 40
	button.pressed.connect(callback)
	parent.add_child(button)
	return button

func _save(key: String, value: Variant) -> void:
	var result := Preferences.change(key, value)
	if _status != null:
		_status.text = "Settings saved" if result == OK else "Applied for this session; settings could not be saved."

func _build_ai() -> void:
	_note("DEEPSEEK API KEY\nOne key enables online Forge prompts and AI mod creation. Forge's offline presets work without a key.")
	_key = LineEdit.new()
	_key.name = "DeepSeekKey"
	_key.secret = true
	_key.placeholder_text = "Paste your DeepSeek API key"
	_key.custom_minimum_size.y = 44
	_body.add_child(_key)
	_key_saved = not ForgeConfig.load_key().is_empty()
	_key_state = _note("Saved key available on this device." if _key_saved else "No key saved on this device.")
	var reveal := CheckButton.new()
	reveal.text = "Show entered key"
	reveal.custom_minimum_size.y = 40
	reveal.toggled.connect(func(show: bool): _key.secret = not show)
	_body.add_child(reveal)
	_button(_body, "SAVE KEY", _save_key)
	_button(_body, "REMOVE SAVED KEY", _remove_key)
	_note("The key is saved on this device/browser and sent to api.deepseek.com for AI requests. It is not encrypted; avoid shared devices. Browser storage can be cleared. DeepSeek usage may incur charges. Saving a key does not verify it with DeepSeek.")
	_note("This tab has no game settings to reset: every settings reset (per-tab or global) keeps your API key.")

func _save_key() -> void:
	var value := _key.text.strip_edges()
	if value.is_empty() or value.contains(" ") or value.contains("\n"):
		_status.text = "Paste a non-empty key without spaces."
		return
	if ForgeConfig.save_key(value) != OK:
		_status.text = "Could not save the key."
		return
	_key.clear()
	_key_state.text = "Saved key available on this device."
	_status.text = "Key saved. Forge and mod creation use it on the next AI request."

func _remove_key() -> void:
	if ForgeConfig.save_key("") != OK:
		_status.text = "Could not remove the saved key."
		return
	_key.clear()
	_key_state.text = "No key saved on this device."
	_status.text = "Key removed. Online mod creation needs a key; offline Forge remains available."

func _refresh_controls(keys: Array) -> void:
	# Push current preference values back into the given keys' controls
	# (shared by the global reset and the per-tab resets). Setting a
	# Range's value fires its value_changed -> readout + save path, so
	# slider readouts and sensitivity-dependent UI refresh with it.
	for key in keys:
		if not _controls.has(key):
			continue
		var control: Control = _controls[key]
		if control is Range:
			control.value = float(Preferences.values[key])
		elif control is CheckButton:
			control.set_pressed_no_signal(bool(Preferences.values[key]))
		elif control is OptionButton:
			control.selected = int(Preferences.values[key])

func _reset() -> void:
	if not _reset_armed:
		_reset_armed = true
		_status.text = "Press RESET GAME SETTINGS again to confirm. Your API key and bindings will be kept."
		return
	var result := Preferences.reset()
	_refresh_controls(_controls.keys())
	_sync_effects_controls()
	_reset_armed = false
	_status.text = "Game settings reset." if result == OK else "Reset applied, but could not save settings."

func _reset_tab(category: String) -> void:
	# Plan-50 #25: restore ONLY this tab's keys to DEFAULTS. Preferences
	# .reset_keys() runs the normal change() apply path, so DISPLAY keys
	# re-apply display settings and CONTROLS keys re-push to live
	# players; other tabs' values are untouched. Same two-press confirm
	# as the global reset.
	var keys: Array = _tab_keys.get(category, [])
	if keys.is_empty():
		return
	if not bool(_tab_reset_armed.get(category, false)):
		_tab_reset_armed[category] = true
		_status.text = "Press RESET %s SETTINGS again to confirm. Only this tab changes; your API key and bindings will be kept." % category
		return
	var result := Preferences.reset_keys(keys)
	_refresh_controls(keys)
	if category == "EFFECTS":
		_sync_effects_controls()
	_tab_reset_armed[category] = false
	_status.text = "%s settings reset." % category if result == OK else "Reset applied, but could not save settings."

func _input(event: InputEvent) -> void:
	if event.is_action_pressed("ui_cancel") and get_node_or_null("RebindMenu") == null:
		get_viewport().set_input_as_handled()
		_close()

func _close() -> void:
	_key.clear()
	# Hide synchronously: queue_free() is deferred, and callers (the menu's
	# focus return, controller tests) read visibility in the SAME frame.
	visible = false
	closed.emit()
	queue_free()


func _layout() -> void:
	# Compensate for the project's 1280-wide stretch canvas on phones.
	var scale := get_viewport().get_screen_transform().get_scale()
	var factor := 1.0 / clampf(minf(scale.x, scale.y), 0.35, 1.0)
	for type in ["Label", "LineEdit", "CheckButton", "PopupMenu"]:
		_panel.theme.set_font_size("font_size", type, int(18 * factor))
	for type in ["Button", "OptionButton", "TabBar", "TabContainer"]:
		_panel.theme.set_font_size("font_size", type, int(22 * factor))
	_title.add_theme_font_size_override("font_size", int(30 * factor))
	for button in _panel.find_children("*", "BaseButton", true, false):
		button.custom_minimum_size.y = 40 * factor
	for slider in _panel.find_children("*", "HSlider", true, false):
		slider.custom_minimum_size.y = 36 * factor
	_key.custom_minimum_size.y = 44 * factor
