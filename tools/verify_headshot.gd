# tools/verify_headshot.gd — HEADSHOT contract regression suite.
#
# Proves, without a renderer, the whole headshot chain:
#   1. The enemy head hitbox is a real, ray-visible Area3D: it sits on a
#      nonzero collision layer (not the body's) and a
#      PhysicsRayQueryParameters3D with collide_with_areas = true returns
#      THAT area for a shot at the head. A body shot still returns the
#      EnemyBase CharacterBody3D.
#   2. The WEAPON owns the headshot multiplier: a head hit through
#      WeaponBase._fire_hitscan() applies it EXACTLY ONCE (AR-7: 25 -> 50
#      with a 2.0x multiplier), and a body hit at the same range deals
#      the raw 25.
#   3. WeaponBase._damage_target() resolves the head Area3D (which has no
#      take_damage of its own) to its owning EnemyBase — no double apply,
#      no null deref — and returns null for a plain wall.
#   4. Killing the enemy drops the head bit, so a corpse cannot be
#      headshot again.
#
# Run: godot --headless --path . --script res://tools/verify_headshot.gd
# Exit code 0 = all checks passed.
extends SceneTree

const ARSENAL_PATH := "res://scripts/weapons/arsenal.gd"
const GRUNT_PATH := "res://scripts/enemies/grunt.gd"
const SETTLE_FRAMES := 5  # frames to let the physics server register the colliders

var _checks := 0
var _fails := 0
var _frames := 0
var _setup_done := false
var _ran := false

var _arsenal: GDScript
var _enemy: CharacterBody3D
var _head_area: Area3D
var _cam: Camera3D
var _arena: Node3D
var _weapon  # untyped on purpose: WeaponBase built at runtime (no parse-time deps)


class FakePlayer extends Node3D:
	var velocity := Vector3.ZERO
	func add_look(_relative: Vector2) -> void:
		pass


func _check(cond: bool, label: String) -> void:
	_checks += 1
	if cond:
		print("PASS: %s" % label)
	else:
		_fails += 1
		print("FAIL: %s" % label)


func _process(_delta: float) -> bool:
	_frames += 1
	if not _setup_done:
		_setup()
		_setup_done = true
		return false
	# The physics server only sees the colliders after a physics tick; the
	# suites run in idle frames, so ray tests wait a few frames.
	if _frames < SETTLE_FRAMES:
		return false
	if _ran:
		return true
	_ran = true
	_test_head_hitbox()
	_test_raw_rays()
	_test_damage_target()
	_test_weapon_damage()
	_test_corpse_bit()
	print("HEADSHOT SUMMARY: %d pass, %d fail" % [_checks - _fails, _fails])
	quit(0 if _fails == 0 else 1)
	return true


# --- setup ---------------------------------------------------------------
func _setup() -> void:
	_arsenal = load(ARSENAL_PATH) as GDScript
	var grunt := load(GRUNT_PATH) as GDScript
	_arena = Node3D.new()
	_arena.name = "HeadshotArena"
	root.add_child(_arena)
	_cam = Camera3D.new()
	_cam.name = "ShotCam"
	_arena.add_child(_cam)
	var shooter := FakePlayer.new()
	shooter.name = "FakePlayer"
	_arena.add_child(shooter)

	_enemy = grunt.new() as CharacterBody3D
	_enemy.name = "Grunt"
	_arena.add_child(_enemy)
	_enemy.call("activate", Vector3(0.0, 0.5, 0.0), 1, {})
	# Hold the enemy perfectly still and finish the spawn pop-in NOW, so the
	# head hitbox has its real body_scale size and the transforms never drift
	# between the ray checks and the weapon checks.
	_enemy.set_physics_process(false)
	_enemy.set("_spawn_pop_t", 0.35)
	var soldier := _enemy.get("soldier") as Node3D
	if soldier != null:
		soldier.scale = _enemy.get("body_scale")
	var rig: Dictionary = _enemy.get("rig")
	_head_area = rig.get("head_hitbox") as Area3D

	_weapon = _arsenal.call("make_weapon", "ar7")
	_arena.add_child(_weapon)
	_weapon.attach(shooter, _cam)
	# Pin the ballistics so a ray goes exactly where the camera looks.
	_weapon.spread_hip = 0.0
	_weapon.spread_move = 0.0
	_weapon.pellets = 1


# --- helpers -------------------------------------------------------------
func _aim_at(target: Vector3) -> void:
	_cam.global_position = target + Vector3(0.0, 0.0, 8.0)
	_cam.look_at(target, Vector3.UP)


## Aim above the head box's centre so the ray cannot be swallowed by the
## body capsule's top cap (the head box pokes out above it) yet still
## passes through the head hitbox.
func _head_target() -> Vector3:
	return _head_area.global_position + Vector3(0.0, 0.12, 0.0)


func _body_target() -> Vector3:
	return _enemy.global_position + Vector3(0.0, 0.9, 0.0)


func _ray(from: Vector3, to: Vector3) -> Dictionary:
	var query := PhysicsRayQueryParameters3D.create(from, to, 0xFFFFFFFF)
	query.collide_with_areas = true
	return _cam.get_world_3d().direct_space_state.intersect_ray(query)


func _collider_name(hit: Dictionary) -> String:
	var c: Variant = hit.get("collider")
	if c == null:
		return "<none>"
	var n := c as Node
	return n.name if n != null else str(c)


# --- 1. the head hitbox is a real ray target ------------------------------
func _test_head_hitbox() -> void:
	_check(_head_area != null, "soldier rig exposes a head hitbox Area3D")
	if _head_area == null:
		return
	_check(int(_head_area.collision_layer) != 0,
		"head hitbox is on a nonzero collision layer (%d)" % _head_area.collision_layer)
	_check(_head_area.is_in_group("enemy_head"), "head hitbox is in group 'enemy_head'")
	_check(int(_enemy.get("collision_layer")) != int(_head_area.collision_layer),
		"body capsule (layer %d) is NOT on the head layer (%d)" % [int(_enemy.get("collision_layer")), _head_area.collision_layer])


# --- 1b. raw rays: area at the head, body at the torso --------------------
func _test_raw_rays() -> void:
	var head := _head_target()
	_aim_at(head)
	var hit := _ray(_cam.global_position, head)
	_check(hit.get("collider") == _head_area,
		"collide_with_areas ray at the head returns the head Area3D (got %s)" % _collider_name(hit))

	var body := _body_target()
	_aim_at(body)
	var bhit := _ray(_cam.global_position, body)
	_check(bhit.get("collider") == _enemy,
		"body shot still hits the EnemyBase CharacterBody3D (got %s)" % _collider_name(bhit))
	_check(not (bhit.get("collider") is Area3D),
		"body shot does not return an Area3D")


# --- 3. _damage_target ownership resolution -------------------------------
func _test_damage_target() -> void:
	var weapon_script: GDScript = _weapon.get_script()
	var from_head: Object = weapon_script.call("_damage_target", _head_area)
	_check(from_head == _enemy,
		"_damage_target(head Area3D) resolves to the owning EnemyBase")
	var from_body: Object = weapon_script.call("_damage_target", _enemy)
	_check(from_body == _enemy, "_damage_target(body) resolves to the body itself")
	var wall := StaticBody3D.new()
	wall.name = "BareWall"
	_arena.add_child(wall)
	var from_wall: Object = weapon_script.call("_damage_target", wall)
	_check(from_wall == null,
		"_damage_target(wall with no take_damage) is null (no null deref, no fake owner)")
	wall.queue_free()


# --- 2. the weapon applies the multiplier exactly once --------------------
func _test_weapon_damage() -> void:
	var damage := float(_weapon.damage)
	var mult := float(_weapon.headshot_mult)
	_check(is_equal_approx(damage, 25.0) and is_equal_approx(mult, 2.0),
		"AR-7 contract pinned: %.1f damage x %.1f headshot" % [damage, mult])

	_enemy.set("hp", 100.0)
	_enemy.set("dead", false)
	_aim_at(_head_target())
	var before := float(_enemy.get("hp"))
	_weapon._fire_hitscan()
	var head_drop := before - float(_enemy.get("hp"))
	_check(is_equal_approx(head_drop, damage * mult),
		"weapon headshot applies x%.1f EXACTLY ONCE (%.1f -> %.1f)" % [mult, before, float(_enemy.get("hp"))])
	_check(bool(_enemy.get("headshot_last")), "weapon headshot sets headshot_last")

	_enemy.set("hp", 100.0)
	_enemy.set("dead", false)
	_aim_at(_body_target())
	before = float(_enemy.get("hp"))
	_weapon._fire_hitscan()
	var body_drop := before - float(_enemy.get("hp"))
	_check(is_equal_approx(body_drop, damage),
		"body shot at the same range deals raw damage only (%.1f)" % body_drop)
	_check(not bool(_enemy.get("headshot_last")), "body shot is not a headshot")


# --- 4. a corpse cannot be headshot --------------------------------------
func _test_corpse_bit() -> void:
	_enemy.set("hp", 1.0)
	_enemy.set("dead", false)
	var head := _head_target()
	_aim_at(head)
	_weapon._fire_hitscan()
	_check(bool(_enemy.get("dead")), "a lethal headshot kills the enemy")
	_check(int(_head_area.collision_layer) == 0,
		"death drops the head hitbox off the ray layer (layer %d)" % _head_area.collision_layer)
	var hit := _ray(_cam.global_position, head)
	_check(hit.get("collider") != _head_area and not (hit.get("collider") is Area3D),
		"a corpse cannot be headshot again (ray got %s)" % _collider_name(hit))
