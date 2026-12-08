# probe_step0.gd — THROWAWAY diagnostic (limb destruction step 0).
# Question: does a head-aimed hitscan ray register as a headshot today?
# Replicates WeaponBase._fire_hitscan's ray query EXACTLY (mask
# 0xFFFFFFFF, PhysicsRayQueryParameters3D.create defaults — notably
# collide_with_areas is never set by the weapon code) and reports what
# the ray actually hits for head vs torso aim, plus what happens when
# the same ray is given collide_with_areas=true.
# Usage: godot --headless --path <project> --script res://tools/probe_step0.gd
extends SceneTree


class DummyPlayer extends Node3D:
	pass


func _initialize() -> void:
	_run()


func _describe(c: Object) -> String:
	if c == null:
		return "<null>"
	var n := c as Node
	var groups := ""
	if n != null:
		groups = str(n.get_groups())
	return "%s (%s) groups=%s" % [str(c), c.get_class(), groups]


func _is_headshot_replica(collider: Object) -> bool:
	# Byte-for-byte replica of WeaponBase._is_headshot.
	var n := collider as Node
	if n == null:
		return false
	if n.is_in_group("enemy_head"):
		return true
	var p := n.get_parent()
	return p != null and p.is_in_group("enemy_head")


func _shoot(grunt: EnemyBase, aim: Vector3, label: String, with_areas: bool) -> void:
	var space := grunt.get_world_3d().direct_space_state
	var fwd: Vector3 = -grunt.global_transform.basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	var from: Vector3 = aim + fwd * 4.0 + Vector3(0, 0.05, 0)
	var to: Vector3 = aim - fwd * 2.0
	# EXACT weapon_base.gd:1044 query construction.
	var query := PhysicsRayQueryParameters3D.create(from, to, 0xFFFFFFFF, [])
	if with_areas:
		query.collide_with_areas = true
	var hit := space.intersect_ray(query)
	if hit.is_empty():
		print("[%s] MISS (empty hit)" % label)
		return
	var collider: Object = hit.get("collider")
	print("[%s] hit collider=%s headshot=%s has_take_damage=%s" % [
		label, _describe(collider), str(_is_headshot_replica(collider)),
		str(collider.has_method("take_damage"))])
	if collider.has_method("take_damage"):
		var hp_before: float = grunt.hp
		collider.take_damage(10.0, hit.get("position", aim), _is_headshot_replica(collider))
		print("[%s]   -> take_damage(10) landed: hp %.1f -> %.1f (delta %.1f; x2.0 = headshot, x1.0 = body)" % [
			label, hp_before, grunt.hp, hp_before - grunt.hp])
	else:
		print("[%s]   -> weapon code would SKIP damage: collider has no take_damage" % label)


func _run() -> void:
	var arena := Node3D.new()
	arena.name = "ProbeArena"
	root.add_child(arena)
	# Floor (world layer 1).
	var floor_body := StaticBody3D.new()
	floor_body.collision_layer = 1
	floor_body.collision_mask = 0
	var fcol := CollisionShape3D.new()
	var fbox := BoxShape3D.new()
	fbox.size = Vector3(40, 1, 40)
	fcol.shape = fbox
	fcol.position = Vector3(0, -0.5, 0)
	floor_body.add_child(fcol)
	arena.add_child(floor_body)
	# Dummy player so perception/AI have a target.
	var dummy := DummyPlayer.new()
	dummy.name = "DummyPlayer"
	dummy.add_to_group("player")
	dummy.position = Vector3(0, 0, -30)
	arena.add_child(dummy)

	var grunt := Grunt.new()
	arena.add_child(grunt)
	grunt.activate(Vector3(0, 0.05, 0), 1, {})
	# Let the spawn pop-in finish (0.35 s) and physics settle.
	for i in 50:
		await physics_frame
	print("grunt hp=%.1f max_hp=%.1f pos=%s" % [grunt.hp, grunt.max_hp, str(grunt.global_position)])
	var head_area := grunt.rig["head_hitbox"] as Node3D
	print("head hitbox: layer=%d mask=%d monitorable=%s groups=%s" % [
		(head_area as Area3D).collision_layer, (head_area as Area3D).collision_mask,
		str((head_area as Area3D).monitorable), str(head_area.get_groups())])
	var head_pos: Vector3 = head_area.global_position
	var torso_pos: Vector3 = grunt.global_position + Vector3(0, 1.1, 0)
	print("head aim=%s torso aim=%s" % [str(head_pos), str(torso_pos)])
	_shoot(grunt, head_pos, "HEAD  weapon-exact (areas default)", false)
	_shoot(grunt, head_pos, "HEAD  collide_with_areas=true", true)
	_shoot(grunt, torso_pos, "TORSO weapon-exact (areas default)", false)
	quit(0)
