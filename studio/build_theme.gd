extends SceneTree
## Forgefall Studio — After Effects-style UI theme builder.
##
## This script is the source of truth for Studio's skin. It builds the
## theme in code from the palette below and saves it as
## res://studio_theme.tres, which project.godot applies project-wide via
## gui/theme/custom. To restyle Studio: edit the palette or the item
## tables here, then re-run:
##
##   Godot_v4.7.2-stable_linux.x86_64 --headless --path studio --script res://build_theme.gd
##
## Design language (Adobe After Effects, dark pro-tool UI):
## charcoal panels stepped up from a near-black app background, hairline
## separators, light grey text, and one blue accent (#2680EB, Adobe's UI
## blue) reserved for focus, selection and active states. Everything is
## flat and square: corner radii are 0-2 px, no shadows, no gradients.

# --- Palette -------------------------------------------------------------
const APP_BG := Color("#1e1e1e")        # app background / window clear colour
const PANEL := Color("#2a2a2a")         # panel surfaces
const PANEL_INSET := Color("#232323")   # inset surfaces inside panels (lists, wells)
const HEADER := Color("#333333")        # panel header bars
const FIELD := Color("#191919")         # text fields / inputs
const CONTROL := Color("#323232")       # buttons at rest
const CONTROL_HOVER := Color("#3d3d3d") # buttons hovered
const CONTROL_PRESSED := Color("#262626")
const CONTROL_DISABLED := Color("#282828")
const MENU_BG := Color("#2e2e2e")       # popup menus / floating panels
const BORDER := Color("#3a3a3a")        # hairlines on dark surfaces
const BORDER_STRONG := Color("#191919") # hairlines around raised controls
const TEXT := Color("#d7d7d7")          # primary text
const TEXT_BRIGHT := Color("#ffffff")
const TEXT_MUTED := Color("#9e9e9e")    # secondary text
const TEXT_FAINT := Color("#6e6e6e")    # placeholders / line numbers
const TEXT_DISABLED := Color("#5f5f5f")
const ACCENT := Color("#2680eb")        # Adobe UI blue: focus + active states
const ACCENT_BRIGHT := Color("#4b9bff")
const SELECTION := Color("#2f5e8c")     # muted steel blue: selected rows

func _initialize() -> void:
	var theme := Theme.new()
	theme.default_font_size = 16
	_windows(theme)
	_panels(theme)
	_buttons(theme)
	_menus(theme)
	_text(theme)
	_fields(theme)
	_lists(theme)
	_tabs(theme)
	_sliders_and_bars(theme)
	_graph(theme)
	_variations(theme)
	var path := "res://studio_theme.tres"
	var error := ResourceSaver.save(theme, path)
	print("Studio theme saved to ", path, ": ", error_string(error))
	quit()

# --- Stylebox helpers ------------------------------------------------------

func _flat(bg: Color, border := Color(0, 0, 0, 0), width := 0, radius := 0, pad := Rect2()) -> StyleBoxFlat:
	var box := StyleBoxFlat.new()
	box.bg_color = bg
	box.border_color = border
	box.set_border_width_all(width)
	box.set_corner_radius_all(radius)
	box.shadow_size = 0
	box.content_margin_left = pad.position.x
	box.content_margin_top = pad.position.y
	box.content_margin_right = pad.size.x
	box.content_margin_bottom = pad.size.y
	return box

func _outline(accent := false) -> StyleBoxFlat:
	# Focus ring: transparent centre, 1 px border, no fill change.
	var box := StyleBoxFlat.new()
	box.draw_center = false
	box.border_color = ACCENT if accent else BORDER
	box.set_border_width_all(1)
	box.set_corner_radius_all(2)
	box.shadow_size = 0
	return box

func _pad(x: float, y: float) -> Rect2:
	return Rect2(x, y, x, y)

# --- Theme sections --------------------------------------------------------

func _windows(t: Theme) -> void:
	t.set_color("title_color", "Window", TEXT)
	t.set_color("title_outline_color", "Window", Color(0, 0, 0, 0))
	t.set_font_size("title_font_size", "Window", 14)
	t.set_constant("title_height", "Window", 28)
	var frame := _flat(PANEL, BORDER_STRONG, 1, 0)
	t.set_stylebox("embedded_border", "Window", frame)
	t.set_stylebox("border", "Window", frame)
	t.set_stylebox("panel", "PopupPanel", _flat(MENU_BG, BORDER_STRONG, 1, 0))

func _panels(t: Theme) -> void:
	t.set_stylebox("panel", "Panel", _flat(PANEL, BORDER, 1, 0))
	t.set_stylebox("panel", "PanelContainer", _flat(PANEL, BORDER_STRONG, 1, 0))
	# ScrollContainer is Studio's inspector shell: give it the panel look.
	t.set_stylebox("panel", "ScrollContainer", _flat(PANEL, BORDER, 1, 0, _pad(2, 2)))
	t.set_stylebox("panel", "TooltipPanel", _flat(MENU_BG, BORDER_STRONG, 1, 0, _pad(6, 3)))
	t.set_color("font_color", "TooltipLabel", TEXT)
	var line := StyleBoxLine.new()
	line.color = BORDER
	line.thickness = 1
	t.set_stylebox("separator", "HSeparator", line)
	t.set_stylebox("separator", "VSeparator", line)

func _button_set(t: Theme, type: String) -> void:
	t.set_stylebox("normal", type, _flat(CONTROL, BORDER_STRONG, 1, 2, _pad(10, 5)))
	t.set_stylebox("hover", type, _flat(CONTROL_HOVER, BORDER_STRONG, 1, 2, _pad(10, 5)))
	t.set_stylebox("pressed", type, _flat(CONTROL_PRESSED, ACCENT, 1, 2, _pad(10, 5)))
	t.set_stylebox("disabled", type, _flat(CONTROL_DISABLED, BORDER_STRONG, 1, 2, _pad(10, 5)))
	t.set_stylebox("focus", type, _outline(true))
	t.set_color("font_color", type, TEXT)
	t.set_color("font_hover_color", type, TEXT_BRIGHT)
	t.set_color("font_pressed_color", type, TEXT)
	t.set_color("font_disabled_color", type, TEXT_DISABLED)
	t.set_color("font_focus_color", type, TEXT_BRIGHT)

func _buttons(t: Theme) -> void:
	_button_set(t, "Button")
	_button_set(t, "MenuButton")
	_button_set(t, "OptionButton")
	_button_set(t, "ColorPickerButton")
	# Toggles: the box/switch art comes from the fallback icons; only text
	# colours and the focus ring are ours.
	for type in ["CheckBox", "CheckButton"]:
		t.set_color("font_color", type, TEXT)
		t.set_color("font_hover_color", type, TEXT_BRIGHT)
		t.set_color("font_pressed_color", type, TEXT)
		t.set_color("font_disabled_color", type, TEXT_DISABLED)
		t.set_color("font_focus_color", type, TEXT_BRIGHT)
		t.set_stylebox("focus", type, _outline(true))
	t.set_color("font_color", "LinkButton", ACCENT_BRIGHT)
	t.set_color("font_hover_color", "LinkButton", ACCENT_BRIGHT)
	t.set_color("font_pressed_color", "LinkButton", ACCENT)

func _menus(t: Theme) -> void:
	t.set_stylebox("panel", "PopupMenu", _flat(MENU_BG, BORDER_STRONG, 1, 0, _pad(4, 4)))
	t.set_stylebox("hover", "PopupMenu", _flat(ACCENT, Color(0, 0, 0, 0), 0, 0))
	t.set_stylebox("separator", "PopupMenu", _flat(Color("#454545"), Color(0, 0, 0, 0), 0, 0))
	t.set_color("font_color", "PopupMenu", TEXT)
	t.set_color("font_hover_color", "PopupMenu", TEXT_BRIGHT)
	t.set_color("font_disabled_color", "PopupMenu", TEXT_DISABLED)
	t.set_color("font_separator_color", "PopupMenu", TEXT_MUTED)
	t.set_color("font_accelerator_color", "PopupMenu", TEXT_MUTED)
	t.set_color("font_hovered_accelerator_color", "PopupMenu", TEXT_BRIGHT)

func _text(t: Theme) -> void:
	t.set_color("font_color", "Label", TEXT)
	t.set_color("font_shadow_color", "Label", Color(0, 0, 0, 0))
	t.set_color("font_outline_color", "Label", Color(0, 0, 0, 0))
	t.set_color("default_color", "RichTextLabel", TEXT)
	t.set_color("font_selected_color", "RichTextLabel", TEXT_BRIGHT)
	t.set_color("selection_color", "RichTextLabel", SELECTION)
	t.set_color("font_bold_color", "RichTextLabel", TEXT_BRIGHT)
	t.set_color("font_italic_color", "RichTextLabel", TEXT)
	t.set_color("font_monospace_color", "RichTextLabel", TEXT)
	t.set_stylebox("normal", "RichTextLabel", StyleBoxEmpty.new())
	t.set_stylebox("focus", "RichTextLabel", _outline())

func _field_set(t: Theme, type: String) -> void:
	t.set_stylebox("normal", type, _flat(FIELD, BORDER, 1, 2, _pad(6, 4)))
	t.set_stylebox("focus", type, _flat(FIELD, ACCENT, 1, 2, _pad(6, 4)))
	t.set_stylebox("read_only", type, _flat(PANEL_INSET, Color("#2e2e2e"), 1, 2, _pad(6, 4)))
	t.set_color("font_color", type, TEXT)
	t.set_color("font_selected_color", type, TEXT_BRIGHT)
	t.set_color("selection_color", type, SELECTION)
	t.set_color("caret_color", type, TEXT_BRIGHT)

func _fields(t: Theme) -> void:
	t.set_stylebox("normal", "LineEdit", _flat(FIELD, BORDER, 1, 2, _pad(6, 4)))
	t.set_stylebox("focus", "LineEdit", _flat(FIELD, ACCENT, 1, 2, _pad(6, 4)))
	t.set_stylebox("read_only", "LineEdit", _flat(PANEL_INSET, Color("#2e2e2e"), 1, 2, _pad(6, 4)))
	t.set_color("font_color", "LineEdit", TEXT)
	t.set_color("font_selected_color", "LineEdit", TEXT_BRIGHT)
	t.set_color("font_placeholder_color", "LineEdit", TEXT_FAINT)
	t.set_color("font_uneditable_color", "LineEdit", TEXT_DISABLED)
	t.set_color("selection_color", "LineEdit", SELECTION)
	t.set_color("caret_color", "LineEdit", TEXT_BRIGHT)
	_field_set(t, "TextEdit")
	t.set_color("font_readonly_color", "TextEdit", TEXT_DISABLED)
	t.set_color("line_number_color", "TextEdit", TEXT_FAINT)
	t.set_color("current_line_color", "TextEdit", Color("#232323"))
	_field_set(t, "CodeEdit")
	t.set_color("font_readonly_color", "CodeEdit", TEXT_DISABLED)
	t.set_color("line_number_color", "CodeEdit", TEXT_FAINT)
	t.set_color("current_line_color", "CodeEdit", Color("#232323"))
	t.set_color("keyword_color", "CodeEdit", ACCENT_BRIGHT)
	t.set_color("string_color", "CodeEdit", Color("#e5c07b"))
	t.set_color("number_color", "CodeEdit", Color("#d7d7d7"))
	t.set_color("function_color", "CodeEdit", Color("#82aaff"))
	t.set_color("member_variable_color", "CodeEdit", TEXT_MUTED)
	t.set_color("comment_color", "CodeEdit", Color("#5f5f5f"))
	t.set_color("symbol_color", "CodeEdit", TEXT)

func _list_set(t: Theme, type: String) -> void:
	t.set_stylebox("panel", type, _flat(PANEL_INSET, BORDER_STRONG, 1, 0, _pad(4, 4)))
	t.set_stylebox("focus", type, _outline(true))
	t.set_stylebox("selected", type, _flat(SELECTION))
	t.set_stylebox("selected_focus", type, _flat(SELECTION))
	t.set_color("font_color", type, TEXT)
	t.set_color("font_selected_color", type, TEXT_BRIGHT)
	t.set_color("guide_color", type, BORDER)

func _lists(t: Theme) -> void:
	_list_set(t, "ItemList")
	t.set_stylebox("hovered", "ItemList", _flat(Color("#353535")))
	t.set_stylebox("hovered_selected", "ItemList", _flat(SELECTION))
	t.set_stylebox("cursor", "ItemList", _outline())
	t.set_stylebox("cursor_unfocused", "ItemList", _outline())
	t.set_color("font_hovered_color", "ItemList", TEXT_BRIGHT)
	t.set_constant("line_separation", "ItemList", 2)
	_list_set(t, "Tree")
	t.set_stylebox("selected", "Tree", _flat(SELECTION))
	t.set_stylebox("selected_focus", "Tree", _flat(SELECTION))
	t.set_stylebox("hovered", "Tree", _flat(Color("#353535")))
	t.set_stylebox("hovered_selected", "Tree", _flat(SELECTION))
	t.set_stylebox("cursor", "Tree", _outline())
	t.set_stylebox("cursor_unfocused", "Tree", _outline())
	t.set_color("font_hovered_color", "Tree", TEXT_BRIGHT)
	t.set_color("relationship_line_color", "Tree", BORDER)
	t.set_color("parent_hl_line_color", "Tree", BORDER)
	t.set_color("children_hl_line_color", "Tree", BORDER)
	t.set_color("drop_position_color", "Tree", ACCENT)
	t.set_color("title_button_color", "Tree", TEXT)
	t.set_color("title_button_hover_color", "Tree", TEXT_BRIGHT)
	t.set_color("title_button_pressed_color", "Tree", TEXT_BRIGHT)
	t.set_stylebox("title_button_normal", "Tree", _flat(CONTROL, BORDER_STRONG, 1, 2, _pad(6, 2)))
	t.set_stylebox("title_button_hover", "Tree", _flat(CONTROL_HOVER, BORDER_STRONG, 1, 2, _pad(6, 2)))
	t.set_stylebox("title_button_pressed", "Tree", _flat(CONTROL_PRESSED, BORDER_STRONG, 1, 2, _pad(6, 2)))

func _tabs(t: Theme) -> void:
	t.set_stylebox("panel", "TabContainer", _flat(PANEL, BORDER, 1, 0))
	for type in ["TabContainer", "TabBar"]:
		# Selected tab: a step lighter than the panel, steel-blue frame
		# with a heavier bottom edge (StyleBoxFlat has one border colour,
		# so the accent is kept muted and the weight does the talking).
		var selected := _flat(HEADER, SELECTION, 1, 0, _pad(10, 4))
		selected.border_width_bottom = 2
		t.set_stylebox("tab_selected", type, selected)
		t.set_stylebox("tab_hovered", type, _flat(Color("#2e2e2e"), BORDER_STRONG, 1, 0, _pad(10, 4)))
		t.set_stylebox("tab_unselected", type, _flat(PANEL_INSET, BORDER_STRONG, 1, 0, _pad(10, 4)))
		t.set_stylebox("tab_disabled", type, _flat(PANEL_INSET, BORDER_STRONG, 1, 0, _pad(10, 4)))
		t.set_stylebox("tab_focus", type, _outline(true))
		t.set_color("font_selected_color", type, TEXT_BRIGHT)
		t.set_color("font_hovered_color", type, TEXT)
		t.set_color("font_unselected_color", type, TEXT_MUTED)
		t.set_color("font_disabled_color", type, TEXT_DISABLED)

func _scroll_set(t: Theme, type: String) -> void:
	t.set_stylebox("scroll", type, _flat(APP_BG))
	t.set_stylebox("scroll_focus", type, _flat(APP_BG))
	t.set_stylebox("grabber", type, _flat(Color("#4a4a4a")))
	t.set_stylebox("grabber_hover", type, _flat(Color("#5c5c5c")))
	t.set_stylebox("grabber_pressed", type, _flat(Color("#6e6e6e")))

func _sliders_and_bars(t: Theme) -> void:
	_scroll_set(t, "HScrollBar")
	_scroll_set(t, "VScrollBar")
	for type in ["HSlider", "VSlider"]:
		t.set_stylebox("slider", type, _flat(FIELD, BORDER, 1, 0))
		t.set_stylebox("grabber_area", type, _flat(Color("#555555")))
		t.set_stylebox("grabber_area_highlight", type, _flat(ACCENT))
	t.set_stylebox("background", "ProgressBar", _flat(FIELD, BORDER, 1, 0))
	t.set_stylebox("fill", "ProgressBar", _flat(ACCENT))
	t.set_color("font_color", "ProgressBar", TEXT_BRIGHT)

func _graph(t: Theme) -> void:
	# Behaviour graph: AE panel greys only — node slot colours are content
	# semantics set by the workspace code and stay untouched.
	t.set_stylebox("background", "GraphEdit", _flat(APP_BG, BORDER, 1, 0))
	t.set_color("grid_major", "GraphEdit", Color("#2e2e2e"))
	t.set_color("grid_minor", "GraphEdit", Color("#262626"))
	t.set_color("selection_fill_color", "GraphEdit", Color(ACCENT, 0.15))
	t.set_color("selection_stroke_color", "GraphEdit", ACCENT)
	t.set_color("activity_color", "GraphEdit", ACCENT)
	t.set_stylebox("panel", "GraphNode", _flat(PANEL, Color("#454545"), 1, 0))
	t.set_stylebox("panel_selected", "GraphNode", _flat(PANEL, ACCENT, 1, 0))
	t.set_stylebox("titlebar", "GraphNode", _flat(HEADER, Color(0, 0, 0, 0), 0, 0, _pad(6, 3)))
	t.set_stylebox("titlebar_selected", "GraphNode", _flat(HEADER, Color(0, 0, 0, 0), 0, 0, _pad(6, 3)))
	t.set_color("title_color", "GraphNode", TEXT)
	t.set_color("font_color", "GraphNode", TEXT)
	t.set_color("resizer_color", "GraphNode", TEXT_MUTED)

func _variations(t: Theme) -> void:
	# Panel header bars (Hierarchy / Inspector titles in the main window):
	# a step lighter than the panel, small muted text, hairline under it.
	t.set_type_variation("PanelHeader", "Label")
	var header := _flat(HEADER, BORDER_STRONG, 0, 0, _pad(8, 4))
	header.border_width_bottom = 1
	t.set_stylebox("normal", "PanelHeader", header)
	t.set_color("font_color", "PanelHeader", Color("#c8c8c8"))
	t.set_font_size("font_size", "PanelHeader", 13)
	# Bottom status strip of the main window.
	t.set_type_variation("StatusBar", "Label")
	var status := _flat(PANEL_INSET, BORDER, 0, 0, _pad(8, 3))
	status.border_width_top = 1
	t.set_stylebox("normal", "StatusBar", status)
	t.set_color("font_color", "StatusBar", TEXT_MUTED)
	t.set_font_size("font_size", "StatusBar", 13)
