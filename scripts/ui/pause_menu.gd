# scripts/ui/pause_menu.gd
# FORGEFALL — pause menu (Worker 6: HUD/UI).
# RESUME / RESTART RUN / SETTINGS / QUIT TO MENU. Pauses the tree while
# open (root runs PROCESS_MODE_ALWAYS so buttons stay alive). Toggle with
# ui_cancel (Esc) or the HUD's pause button; other workers can call
# toggle_pause() via group "pause_menu".
# The old inline quick-options sliders duplicated settings_menu.gd (and
# bypassed Preferences, so the next Preferences.apply() reverted the
# volume). SETTINGS opens the one settings screen; sliders now persist
# through Preferences like every other settings control.
extends Control

var _resume_button: Button


func _ready() -> void:
	StencilStyle.install_menu(self)
	add_to_group("pause_menu")
	process_mode = Node.PROCESS_MODE_ALWAYS
	set_anchors_preset(Control.PRESET_FULL_RECT)
	visible = true
	_build()


func _build() -> void:
	StencilStyle.cinematic_background(self, "industrial", 0.18, get_viewport().get_camera_3d() != null)

	var margin := MarginContainer.new()
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	for edge in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + edge, 32)
	add_child(margin)
	var scroll := UiScale.page()
	margin.add_child(scroll)
	var buttons := VBoxContainer.new()
	buttons.custom_minimum_size.x = 420
	buttons.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	buttons.size_flags_vertical = Control.SIZE_EXPAND_FILL
	buttons.alignment = BoxContainer.ALIGNMENT_CENTER
	buttons.add_theme_constant_override("separation", 12)
	scroll.add_child(buttons)  # one-screen page (was ScrollContainer)
	var title := Label.new()
	title.text = "PAUSED"
	title.add_theme_font_override("font", preload("res://assets/ui/fonts/BarlowCondensed-Bold.ttf"))
	title.add_theme_font_size_override("font_size", 64)
	title.add_theme_color_override("font_color", StencilStyle.TEXT)
	buttons.add_child(title)
	var sub := Label.new()
	sub.text = "CATCH YOUR BREATH, OPERATOR"
	sub.add_theme_color_override("font_color", StencilStyle.TEXT_DIM)
	buttons.add_child(sub)
	_resume_button = _menu_button("RESUME")
	_resume_button.pressed.connect(toggle_pause)
	buttons.add_child(_resume_button)
	var restart := _menu_button("RESTART RUN")
	restart.pressed.connect(_on_restart)
	buttons.add_child(restart)
	var options := _menu_button("SETTINGS")
	options.pressed.connect(_on_options)
	buttons.add_child(options)
	var quit := _menu_button("QUIT TO MENU")
	quit.pressed.connect(_on_quit_to_menu)
	buttons.add_child(quit)
	_resume_button.grab_focus()
	UiScale.prepare_menu(self)


func _menu_button(text: String) -> Button:
	var b := Button.new()
	b.text = text
	b.custom_minimum_size = Vector2(0, 56)
	b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	StencilStyle.navigation_button(b)
	b.add_theme_font_override("font", preload("res://assets/ui/fonts/BarlowCondensed-Bold.ttf"))
	b.add_theme_font_size_override("font_size", 26)

	return b


func _input(event: InputEvent) -> void:
	if event.is_action_pressed("ui_cancel"):
		# The rebind screen owns the press while open (its own B/Esc
		# closes it); otherwise B would close the rebind screen AND
		# resume the game on the same press.
		if get_node_or_null("RebindMenu") != null or get_node_or_null("SettingsMenu") != null:
			return
		toggle_pause()
		get_viewport().set_input_as_handled()


func toggle_pause() -> void:
	var main := get_tree().get_first_node_in_group("game_root")
	if main != null and main.has_method("resume"):
		main.resume()
	else:
		get_tree().paused = not get_tree().paused
		visible = get_tree().paused
		if visible:
			_resume_button.grab_focus()


func _on_restart() -> void:
	_click()
	get_tree().paused = false
	var g := get_node_or_null("/root/Game")
	if g != null and g.has_method("reset_run"):
		g.reset_run()
	get_tree().reload_current_scene()


func _on_options() -> void:
	_click()
	preload("res://scripts/ui/settings_menu.gd").open_in(self)


func _on_quit_to_menu() -> void:
	_click()
	get_tree().paused = false
	var main := get_tree().get_first_node_in_group("game_root")
	if main != null and main.has_method("quit_to_menu"):
		main.quit_to_menu()
	else:
		get_tree().change_scene_to_file("res://scenes/main.tscn")


func _click() -> void:
	var s := get_node_or_null("/root/Sfx")
	if s != null and s.has_method("play_2d"):
		s.play_2d("ui_click")
