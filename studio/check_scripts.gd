# studio/check_scripts.gd — compile check for the Studio project.
#
# Studio is a SEPARATE Godot project (its own res:// root), which is why the
# main repo's tools/check_scripts.gd deliberately skips it: a script loaded
# from the game project cannot resolve Studio's res:// paths. That also meant
# ~500 KB of editor code (mcp_server.gd, studio.gd, the workshop surfaces)
# was never compile-checked by anything.
#
# Run from the repo root:
#   godot --headless --path studio --script res://check_scripts.gd
# Exits 1 if any script fails to load/parse.
extends SceneTree

var _checked := 0
var _failed := 0


func _initialize() -> void:
	_walk("res://")
	print("STUDIO_CHECK_SCRIPTS: checked %d scripts, %d failed" % [_checked, _failed])
	quit(1 if _failed > 0 else 0)


func _walk(dir: String) -> void:
	for sub in DirAccess.get_directories_at(dir):
		if sub.begins_with("."):
			continue
		_walk(dir.path_join(sub))
	for file in DirAccess.get_files_at(dir):
		if not file.ends_with(".gd"):
			continue
		_checked += 1
		var path := dir.path_join(file)
		var script := load(path) as Script
		if script == null or not script.can_instantiate():
			_failed += 1
			printerr("STUDIO_CHECK FAIL: ", path)
