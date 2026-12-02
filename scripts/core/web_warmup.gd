# res://scripts/core/web_warmup.gd
# FORGEFALL — Web-port warmup (iPhone Safari first-use hitches).
#
# Two problems on web, both real:
#   1. FIRST USE HITCHES. WebGL shaders compile on first DRAW of each
#      material, and several pools (ImpactFX, DebrisPool, TracerPool)
#      build lazily on first use. The first shot / explosion / enemy
#      therefore hitches — on Colin's iPhone the first shot froze the
#      game outright (2026-12-02). Fix: render the whole combat set once
#      during the main menu, inside a throwaway SubViewport "warmup
#      room", so every shader is compiled and every pool is built before
#      the first match. Progress is shown honestly on a small overlay.
#      If the player deploys before it finishes, the deploy loading
#      screen's "warmup" stage waits for it (Main._settle_warmup) — the
#      cost is paid behind the loading screen, never mid-match.
#   2. AFTER-IDLE SLOWNESS. Safari suspends/throttles backgrounded tabs;
#      on return the WASM engine re-tiers and the GPU context may be
#      cold again. Fix: detect the suspension gap and run a LIGHT rewarm
#      (palette materials only, ~2 frames). Honest limit: this re-touches
#      the hot paths but cannot prevent the JS engine's re-tiering —
#      the first seconds after a long idle may still feel soft.
#
# Coverage (2026-12-02 extension — every item is DRAWN, not just built):
#   - lazy pools built: ImpactFX, DebrisPool, TracerPool, EnemyTracerPool
#   - shared voxel palette (every weapon/enemy/structure/debris mesh,
#     incl. the grapple rope + anchor spark, which are palette cubes)
#   - enemy material variants: hit-flash, spawn telegraph, telegraph lamp
#   - one ElementalEmitter per element (GPUParticles + shell + light)
#   - impact puff, explosion fireball, muzzle-flash quad (billboard),
#     shell casing — the exact materials a shot draws, as replicas where
#     the real nodes live outside the room (see _warm_fx_batch)
#   - a real PortalDisc (core / rim / see-through RT surface materials)
#   - the map main material (vertex-colour variant, or the voxel_grit
#     custom shader when the grit/AO features are on)
#   - EVERY stock weapon put through the visual half of its fire path
#     (see _warm_weapons for why the trigger itself is not pulled)
#   - the screen-effects post shader (all five looks)
# Forge/creator content warms on its own first use (out of scope).
#
# Runs on web only (main.gd gates it). Headless tests can force it via
# WebWarmup.begin(parent, true).
class_name WebWarmup
extends Node

## Wall-clock gap that means "the tab was suspended" -> light rewarm.
const IDLE_GAP_MSEC := 8000
## Frames each warmup batch gets to actually draw (shader compile needs
## real draws, not just instantiation).
const BATCH_FRAMES := 3

static var _started := false

var _done := false
var _overlay: CanvasLayer
var _label: Label
var _room: SubViewport = null  # warmup render room (freed by cancel())
var _cam: Camera3D = null      # the room's camera (weapon attach point)
var _enemy_tracers: EnemyTracerPool = null  # cleared from the static on teardown
var _last_frame_msec := 0
## Coverage record: one entry per item actually drawn/built, in order.
## Read by tools/verify_web_warmup.gd; printed once at finish.
var warmed: Array = []


## Deploy started: tear the warmup down NOW. Frees the render room (its
## 11 lights must not compete with the map load), the overlay, and self.
## Any suspended coroutine (_run / _light_rewarm) is abandoned safely —
## awaiting on a freed object never resumes.
func cancel() -> void:
	_clear_enemy_tracer_ref()
	if is_instance_valid(_room):
		_room.queue_free()
		_room = null
	if is_instance_valid(_overlay):
		_overlay.queue_free()
		_overlay = null
	queue_free()


## The warmup's EnemyTracerPool registers itself as the static instance;
## never leave that pointing at a pool inside the freed room. (In a match,
## WaveManager's own pool overwrites the static before any enemy fires.)
func _clear_enemy_tracer_ref() -> void:
	if _enemy_tracers != null and EnemyTracerPool.instance == _enemy_tracers:
		EnemyTracerPool.instance = null
	_enemy_tracers = null


## Entry point. Returns the runner (or null when skipped).
## NOTE: the return type is Node (not WebWarmup) and the instance is
## built via load(), so this file compiles even when the editor's
## script-class cache hasn't seen the new class_name yet (headless
## --script runs, fresh checkouts, export scans).
static func begin(parent: Node, force := false) -> Node:
	if _started:
		return null
	if not force and not OS.has_feature("web"):
		return null
	_started = true
	var w: Node = (load("res://scripts/core/web_warmup.gd") as GDScript).new()
	w.name = "WebWarmup"
	parent.add_child(w)
	return w


func _ready() -> void:
	_build_overlay()
	_last_frame_msec = Time.get_ticks_msec()
	_run()  # fire-and-forget coroutine; progress via the overlay


func _process(_delta: float) -> void:
	# After-idle detection: wall-clock gap between frames. Only armed
	# after the full warmup (its own shader compiles can take seconds).
	if not _done:
		_last_frame_msec = Time.get_ticks_msec()
		return
	var now := Time.get_ticks_msec()
	if now - _last_frame_msec > IDLE_GAP_MSEC:
		_light_rewarm()
	_last_frame_msec = now


func is_done() -> bool:
	return _done


func get_warmed() -> Array:
	return warmed


func _record(item: String) -> void:
	warmed.append(item)


func _build_overlay() -> void:
	_overlay = CanvasLayer.new()
	_overlay.layer = 100
	_overlay.name = "WarmupOverlay"
	add_child(_overlay)
	_label = Label.new()
	_label.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	_label.position = Vector2(-160, -64)
	_label.size = Vector2(320, 32)
	_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_label.add_theme_font_size_override("font_size", 20)
	_label.add_theme_color_override("font_color", Color(1, 1, 1, 0.85))
	_label.text = "Warming up… 0%"
	_overlay.add_child(_label)


func _set_progress(pct: int) -> void:
	if is_instance_valid(_label):
		_label.text = "Warming up… %d%%" % pct


func _finish() -> void:
	_done = true
	_last_frame_msec = Time.get_ticks_msec()
	print("WEB_WARMUP_COVERAGE: ", ", ".join(PackedStringArray(warmed)))
	# CanvasLayer has no modulate of its own — fade the label, then
	# free the whole overlay.
	if is_instance_valid(_label):
		var tw := create_tween()
		tw.tween_property(_label, "modulate:a", 0.0, 0.6)
		tw.tween_callback(_overlay.queue_free)
	elif is_instance_valid(_overlay):
		_overlay.queue_free()


func _make_room() -> SubViewport:
	var vp := SubViewport.new()
	vp.name = "WarmupRoom"
	vp.own_world_3d = true
	vp.size = Vector2i(320, 180)
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var cam := Camera3D.new()
	cam.look_at_from_position(Vector3(0, 4.5, 11), Vector3(0, 1.0, 0))
	vp.add_child(cam)
	_cam = cam
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, 30, 0)
	vp.add_child(sun)
	get_tree().root.add_child(vp)
	_room = vp
	return vp


func _await_frames(n: int) -> void:
	for i in n:
		await get_tree().process_frame


## The shared voxel materials: one cube per palette color. Because
## VoxelBuilder caches materials per color, this compiles the material
## behind every weapon, enemy, structure, and debris mesh in the game.
func _warm_palette(room: SubViewport) -> void:
	var colors: Array = VoxelBuilder.PALETTE.values()
	var cols := 8
	var i := 0
	for c in colors:
		var mi := VoxelBuilder.cube(Vector3(0.6, 0.6, 0.6), c,
			Vector3((i % cols) * 1.0 - cols * 0.5, 1.0, (i / cols) * 1.0))
		room.add_child(mi)
		i += 1
	_record("palette")


## Enemy-specific shader variants. Enemy bodies are VoxelBuilder cubes
## (covered by the palette phase), but each enemy also carries three
## materials with distinct flags — hit-flash (unshaded white),
## spawn-telegraph (unshaded + alpha), telegraph lamp (unshaded dark).
## Exact flag replicas of EnemyBase._flash_mat / _telegraph_mat and
## VoxelSoldier._lamp_mat, so those variants compile now instead of on
## first damage / first spawn. (Full enemy nodes are NOT instantiated:
## their physics bodies crash headless test contexts and are unnecessary
## — only the material flags matter for shader warmup.)
func _warm_enemy_materials(room: SubViewport) -> void:
	var defs := [
		{"albedo": Color(1, 1, 1), "alpha": false},           # hit flash
		{"albedo": Color(1, 0.75, 0.2, 0.6), "alpha": true},  # telegraph
		{"albedo": Color(0.15, 0.15, 0.15), "alpha": false},  # lamp
	]
	var i := 0
	for d in defs:
		var m := StandardMaterial3D.new()
		m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		m.albedo_color = d["albedo"]
		if bool(d["alpha"]):
			m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		var mi := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = Vector3(0.8, 1.6, 0.8)
		mi.mesh = bm
		mi.material_override = m
		mi.position = Vector3(-4.0 + i * 2.0, 1.0, -2.0)
		room.add_child(mi)
		i += 1
	_record("enemy_materials")


## Enemy tracers: EnemyTracerPool is normally instanced by WaveManager
## at match start and its per-color unshaded materials are created on
## first enemy fire. Build the real pool in the room and spawn real
## tracers (the Warlord's gold + a generic hostile red) so both the
## pool build and the tracer draw happen now.
func _warm_enemy_tracers(room: SubViewport) -> void:
	var pool := EnemyTracerPool.new()
	pool.name = "WarmupEnemyTracers"
	room.add_child(pool)
	_enemy_tracers = pool
	EnemyTracerPool.spawn(Vector3(-6, 1.6, 4), Vector3(6, 1.6, 4),
		Color(1.0, 0.75, 0.15))
	EnemyTracerPool.spawn(Vector3(-6, 2.2, 3), Vector3(6, 2.2, 3),
		Color(1.0, 0.3, 0.2))
	_record("enemy_tracer")


func _warm_emitters(room: SubViewport) -> void:
	var i := 0
	for elem in ElementalEmitter.ELEMENTS:
		var em := ElementalEmitter.new()
		em.element = String(elem)
		em.position = Vector3(i * 2.0 - 9.0, 1.0, 3.0)
		room.add_child(em)
		i += 1
	_record("emitters")


## TracerPool builds its own shared material lazily; replicate its exact
## flags here so the unshaded+emission shader variant compiles now.
func _warm_tracer_material(room: SubViewport) -> void:
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.albedo_color = TracerPool.TRACER_COLOR
	m.emission_enabled = true
	m.emission = TracerPool.TRACER_COLOR
	m.emission_energy_multiplier = 6.0
	var mi := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = Vector3(TracerPool.TRACER_WIDTH, TracerPool.TRACER_WIDTH, 1.0)
	mi.mesh = bm
	mi.material_override = m
	mi.position = Vector3(0, 1.0, 5.0)
	room.add_child(mi)
	_record("tracer")


## One batch of exact-material replicas for the pooled shot/explosion
## effects whose real nodes live in the MAIN world (their pools parent
## to the current scene, so they cannot draw inside the room — and at
## menu time the main world has no camera to draw them anyway). Flags
## are copied from the effect code itself; if an effect's material
## changes, change its replica here too.
##   impact puff  <- ImpactFX._ensure (unshaded + alpha + depth-draw off)
##   fireball     <- ExplosionFX._ensure (unshaded + alpha + emission)
##   muzzle flash <- WeaponBase._build_flash (billboard + unshaded +
##                   emission — the billboard flag is its own program)
##   shell casing <- WeaponBase._build_shell_pool (shaded, metallic)
## Plus three real nodes whose materials can't be replicated faithfully:
## a PortalDisc (emissive core + RT surface), a GrappleHook (builds its
## pooled rope/spark — palette cubes, drawn by the palette phase), and
## a cube wearing the map main material from MapBuilderBase (the
## vertex-colour variant, or the voxel_grit shader when grit/AO is on).
func _warm_fx_batch(room: SubViewport) -> void:
	var puff := MeshInstance3D.new()
	var puff_mesh := SphereMesh.new()
	puff_mesh.radius = 1.0
	puff_mesh.height = 2.0
	puff_mesh.radial_segments = 8
	puff_mesh.rings = 6
	puff.mesh = puff_mesh
	var puff_mat := StandardMaterial3D.new()
	puff_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	puff_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	puff_mat.depth_draw_mode = BaseMaterial3D.DEPTH_DRAW_DISABLED
	puff_mat.albedo_color = Color(ImpactFX.DUST_COLOR, ImpactFX.DUST_ALPHA)
	puff.material_override = puff_mat
	puff.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	puff.scale = Vector3.ONE * 0.45
	puff.position = Vector3(-5.5, 1.2, 4.0)
	room.add_child(puff)
	_record("impact_puff")

	var ball := MeshInstance3D.new()
	var ball_mesh := SphereMesh.new()
	ball_mesh.radius = 1.0
	ball_mesh.height = 2.0
	ball_mesh.radial_segments = 12
	ball_mesh.rings = 8
	ball.mesh = ball_mesh
	var ball_mat := StandardMaterial3D.new()
	ball_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	ball_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	ball_mat.albedo_color = Color(1.0, 0.55, 0.15, 0.85)
	ball_mat.emission_enabled = true
	ball_mat.emission = Color(1.0, 0.45, 0.10)
	ball_mat.emission_energy_multiplier = 3.0
	ball.material_override = ball_mat
	ball.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	ball.scale = Vector3.ONE * 0.8
	ball.position = Vector3(5.5, 1.2, 4.0)
	room.add_child(ball)
	_record("fireball")

	var flash := MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(0.28, 0.28)
	flash.mesh = plane
	var flash_mat := StandardMaterial3D.new()
	flash_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	flash_mat.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	flash_mat.albedo_color = Color(1.0, 0.7, 0.25)
	flash_mat.emission_enabled = true
	flash_mat.emission = Color(1.0, 0.55, 0.15)
	flash_mat.emission_energy_multiplier = 4.0
	flash.material_override = flash_mat
	flash.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	flash.scale = Vector3.ONE * 4.0  # replica only: bigger = actually rasterized
	flash.position = Vector3(0, 2.2, 4.5)
	room.add_child(flash)
	_record("muzzle_flash")

	var shell := MeshInstance3D.new()
	var shell_mesh := BoxMesh.new()
	shell_mesh.size = Vector3(0.012, 0.012, 0.03)
	shell.mesh = shell_mesh
	var shell_mat := StandardMaterial3D.new()
	shell_mat.albedo_color = Color(0.76, 0.62, 0.30)
	shell_mat.roughness = 0.35
	shell_mat.metallic = 0.85
	shell.material_override = shell_mat
	shell.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	shell.scale = Vector3.ONE * 30.0  # 9 mm at real size rasterizes ~0 px
	shell.position = Vector3(2.5, 1.0, 4.5)
	room.add_child(shell)
	_record("shell")

	var disc := (load("res://scenes/player/portal_disc.tscn")
		as PackedScene).instantiate()
	disc.position = Vector3(4.2, 1.4, 1.0)
	disc.rotation_degrees.y = 25.0
	room.add_child(disc)
	_record("portal")

	# GrappleHook is loaded by path, not via its class_name: its script
	# references the Sfx autoload, and a compile-time class touch from a
	# --script test runner (which compiles before autoloads exist)
	# poisons the class for the whole run. Runtime load() compiles it
	# cleanly — the same workaround main.gd uses for this very file.
	var grapple: Node = (load("res://scripts/player/grapple_hook.gd")
		as GDScript).new()
	grapple.position = Vector3(-2.5, 1.0, 4.5)
	room.add_child(grapple)
	_record("grapple")

	var grit := MeshInstance3D.new()
	var grit_mesh := BoxMesh.new()
	grit_mesh.size = Vector3(1.2, 1.2, 1.2)
	grit.mesh = grit_mesh
	grit.material_override = MapBuilderBase.gfx_main_material()
	grit.position = Vector3(-4.2, 1.4, 1.0)
	room.add_child(grit)
	_record("map_material")


## Every stock weapon, fired once — at the visual level. A literal
## trigger pull also records a lifetime Stats "shot" per boot
## (Stats.record_event is unconditional and persisted) and plays the
## gunshot at the main menu; neither is a GPU cost, and both are side
## effects a warmup must not have. What a first shot actually stalls on
## is DRAWING things that have never drawn: the viewmodel (palette +
## Arsenal._glow emission parts + ADS dot + the optic lens PiP screen
## with its custom shader), the muzzle flash light + billboard quad,
## and the ejected shell. So each weapon is built the real way
## (Arsenal.make_weapon — the same call WeaponManager makes), attached
## to the room camera, equipped (viewmodel draws in the room), and made
## to show its REAL muzzle flash and eject a REAL shell. The two pooled
## effects a shot also draws — tracer and impact puff — live outside
## the weapon and are covered by their own phases above.
func _warm_weapons(room: SubViewport) -> void:
	# Arsenal is loaded by path for the same reason as GrappleHook
	# above: WeaponBase (its product) references the Sfx autoload, so a
	# compile-time Arsenal touch poisons WeaponBase in --script runner
	# contexts. Static calls go through the loaded GDScript.
	var arsenal: GDScript = load("res://scripts/weapons/arsenal.gd")
	var ids: Array = arsenal.call("all_weapon_ids")
	var n := 0
	for id in ids:
		n += 1
		_warm_one_weapon(room, arsenal, str(id))
		_record("weapon:" + str(id))
		_set_progress(70 + int(15.0 * float(n) / float(maxi(ids.size(), 1))))
		await _await_frames(1)


func _warm_one_weapon(room: SubViewport, arsenal: GDScript, id: String) -> void:
	var w: Node = arsenal.call("make_weapon", id)
	if w == null:
		push_warning("WEB_WARMUP: make_weapon(%s) returned null — skipped" % id)
		return
	room.add_child(w)
	w.attach(null, _cam)
	w.on_equip()
	# Underscore calls are convention-only in this codebase (cf.
	# TracerPool._ensure): these two are the weapon's own fire visuals,
	# invoked directly so no shot is recorded and no sound plays.
	w._show_muzzle_flash()
	w._eject_shell()
	await _await_frames(BATCH_FRAMES)
	w.on_unequip()
	w.queue_free()


## The screen-effects post shader (assets/shaders/screen_effects.
## gdshader) compiles on first activation in a run. Draw it here: a
## small patch in the warmup overlay's own CanvasLayer, fed by a
## BackBufferCopy exactly like the real ScreenEffects layer, one frame
## per look (the looks are runtime branches of ONE program — cycling
## them is cheap insurance, not five compiles). Parameters mirror
## ScreenEffects.configure() with default preferences.
func _warm_screen_fx() -> void:
	var copy := BackBufferCopy.new()
	copy.copy_mode = BackBufferCopy.COPY_MODE_VIEWPORT
	_overlay.add_child(copy)
	var rect := ColorRect.new()
	rect.position = Vector2(8, 8)
	rect.size = Vector2(48, 48)
	rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	rect.focus_mode = Control.FOCUS_NONE
	var mat := ShaderMaterial.new()
	mat.shader = load("res://assets/shaders/screen_effects.gdshader")
	mat.set_shader_parameter("strength", 0.65)
	mat.set_shader_parameter("aspect", 16.0 / 9.0)
	mat.set_shader_parameter("lens_enabled", true)
	mat.set_shader_parameter("grain_enabled", true)
	mat.set_shader_parameter("vignette_enabled", true)
	mat.set_shader_parameter("chromatic_enabled", false)
	mat.set_shader_parameter("scanlines_enabled", true)
	mat.set_shader_parameter("lightweight", true)
	rect.material = mat
	_overlay.add_child(rect)
	for look in range(1, 6):
		mat.set_shader_parameter("look", look)
		await _await_frames(1)
	rect.queue_free()
	copy.queue_free()
	_record("screen_fx")


func _run() -> void:
	# Phase 0 must NOT run inside _ready(): the pools add_child() to the
	# current scene, which is still "busy setting up children" while
	# Main._ready() is adding this node — the adds fail noisily and the
	# pools stay lazy (the warmup's whole point, defeated). One frame
	# later Main is settled and the adds succeed.
	await get_tree().process_frame
	# Phase 0: pools that build lazily on first combat use. These entry
	# points already exist — they were just never called early.
	_set_progress(5)
	ImpactFX.precache()
	DebrisPool.ensure_pool()
	TracerPool._ensure()  # underscore is convention-only; callable
	_record("pools")
	_set_progress(12)
	await _await_frames(1)

	var room := _make_room()
	# Phase 1: shared voxel materials (the big shader win).
	_warm_palette(room)
	_set_progress(30)
	await _await_frames(BATCH_FRAMES)
	# Phase 2: enemy-specific material variants (hit flash, telegraph,
	# lamp) + the real enemy tracer pool, firing real tracers.
	_warm_enemy_materials(room)
	_warm_enemy_tracers(room)
	_set_progress(45)
	await _await_frames(BATCH_FRAMES)
	# Phase 3: one emitter per element (particle shaders + element mats).
	# Enemies are gone, so field ticks find no targets — pure visuals.
	_warm_emitters(room)
	_set_progress(55)
	await _await_frames(BATCH_FRAMES + 1)
	# Phase 4: tracer material variant.
	_warm_tracer_material(room)
	_set_progress(60)
	await _await_frames(BATCH_FRAMES)
	# Phase 5: the pooled shot/explosion effects batch (impact puff,
	# fireball, muzzle flash, shell) + portal + grapple + map material.
	_warm_fx_batch(room)
	_set_progress(70)
	await _await_frames(BATCH_FRAMES)
	# Phase 6: every weapon, fired once at the visual level (equip +
	# real muzzle flash + real shell, per weapon).
	await _warm_weapons(room)
	_set_progress(85)
	# Phase 7: the screen-effects post shader, all five looks.
	await _warm_screen_fx()
	_set_progress(95)
	await _await_frames(1)

	_clear_enemy_tracer_ref()
	room.queue_free()
	_room = null
	_set_progress(100)
	_finish()


## After-idle: palette materials only, ~2 frames. Re-touches the hot
## shader/CPU paths after a tab suspension. Cannot prevent WASM
## re-tiering — documented in the header, not faked.
func _light_rewarm() -> void:
	var room := _make_room()
	_warm_palette(room)
	await _await_frames(2)
	room.queue_free()
	_room = null
