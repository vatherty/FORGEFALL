# scripts/ui/ui_scale.gd
# FORGEFALL — viewport-relative UI scaling (v0.6.1).
# Pure static functions of viewport size so tests can call them at any
# resolution without a scene tree. Reference layout size is 1920x1080
# (the size the menus were originally laid out against); the factor is
# clamped so small phones stay legible and large tablets don't explode.
class_name UiScale
extends RefCounted

const REFERENCE_SIZE := Vector2(1920.0, 1080.0)
const MIN_SCALE := 0.6
const MAX_SCALE := 1.6
const PANEL_MARGIN_FRAC := 0.02


## Scale factor for the given viewport size: min(w/1920, h/1080),
## clamped to [0.6, 1.6]. Uses min (not max) so the layout fits BOTH
## axes — a wide-but-short phone screen scales by its height.
static func scale_factor(viewport_size: Vector2) -> float:
	if viewport_size.x <= 0.0 or viewport_size.y <= 0.0:
		return 1.0
	var f := minf(viewport_size.x / REFERENCE_SIZE.x, viewport_size.y / REFERENCE_SIZE.y)
	return clampf(f, MIN_SCALE, MAX_SCALE)


## Scaled font size: base * factor, rounded, never below 10px.
static func scaled_font(base: float, viewport_size: Vector2) -> int:
	return maxi(10, int(round(base * scale_factor(viewport_size))))


## Scaled pixel size for min-sizes, margins, and separations.
static func scaled_size(base: float, viewport_size: Vector2) -> float:
	return base * scale_factor(viewport_size)


## Full-screen-modal margin: ~2% of the viewport on each side.
static func panel_margin(viewport_size: Vector2) -> Vector2:
	return Vector2(viewport_size.x * PANEL_MARGIN_FRAC, viewport_size.y * PANEL_MARGIN_FRAC)


# --- One-screen menus + controller navigation (2026-12-02) ------------------
# Colin's on-device ruling: every menu fits ONE screen (no scrolling) and
# every control is reachable with the controller alone. Menus build their
# content pages with page() instead of a ScrollContainer, and call
# prepare_menu() once the tree is built (and after any dynamic rebuild).

## Drop-in replacement for a menu ScrollContainer: a plain page that
## fills its slot, clips anything that would overflow the one screen,
## and lays its single child out over the whole page. Keeps the caller's
## node name, so existing node paths (MenuScroll/..., ContentScroll/...)
## still resolve.
static func page(node_name: String = "") -> MarginContainer:
	var p := MarginContainer.new()
	if not node_name.is_empty():
		p.name = node_name
	p.clip_contents = true
	p.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	p.size_flags_vertical = Control.SIZE_EXPAND_FILL
	return p


## True for controls the player interacts with (and that therefore must
## be controller-reachable). Labels / containers are not interactive.
static func is_interactive(c: Control) -> bool:
	return c is BaseButton or c is LineEdit or c is TextEdit \
		or c is Range or c is ItemList or c is Tree or c is TabBar


## Make every interactive control under `root` traversable by the
## controller: FOCUS_ALL (FOCUS_CLICK / FOCUS_NONE controls are skipped
## by ui_* neighbour traversal — that was the "focus won't go down"
## bug), plus a visible focus outline on buttons that had none.
## Disabled controls keep FOCUS_ALL; Godot traversal skips disabled
## controls automatically and they become reachable when re-enabled.
## Also guarantees the menu-nav actions (D-pad + left stick) exist.
static func prepare_menu(root: Node) -> void:
	if root == null:
		return
	InputBindings.ensure_loaded()
	_prepare_node(root)


static func _prepare_node(node: Node) -> void:
	if node is Control:
		var c := node as Control
		if is_interactive(c):
			c.focus_mode = Control.FOCUS_ALL
			if c is BaseButton and not (c as BaseButton).has_theme_stylebox_override("focus"):
				var sb := StyleBoxFlat.new()
				sb.bg_color = Color(0, 0, 0, 0)
				sb.border_color = Color(1.0, 0.482, 0.110)
				sb.set_border_width_all(3)
				sb.set_corner_radius_all(0)
				(c as BaseButton).add_theme_stylebox_override("focus", sb)
	for child in node.get_children():
		_prepare_node(child)


## Focus the first usable control under `root` (skips text fields, so
## opening a menu never pops a keyboard). Returns the control or null.
static func grab_initial(root: Control) -> Control:
	InputBindings.ensure_loaded()
	return InputBindings.grab_first_focus(root)
