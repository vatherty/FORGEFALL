extends SceneTree

# Bearer token for this run (the MCP server now requires auth).
var _mcp_token := ""
## verify_mcp_assets.gd — Tier 3 asset workshop sessions (SPEC §6).
##
## Drives studio_workshop_* over real HTTP against a generator-ready
## fixture project: open/get/apply/undo/redo/save/close/create/publish,
## the changed-on-disk save refusal, and unsaved-close refusal.

const Store = preload("res://shared/document_store.gd")
const Asset = preload("res://shared/asset_document.gd")

const TEST_PORT := 18775
const RPC_TIMEOUT_MSEC := 20000

var failures := 0
var _rpc_id := 400
var _fixture := ""
var _asset_id := ""
var _editor: Control


func _initialize() -> void:
	call_deferred("_run")


func _run() -> void:
	_build_fixture()
	_editor = load("res://main.tscn").instantiate()
	root.add_child(_editor)
	_editor._open_project(_fixture)
	_editor._new_map()
	_editor.settings.set_value("workspace", "mcp_port", TEST_PORT)
	_editor._toggle_mcp_server()
	if _editor.mcp_server != null:
		_mcp_token = _editor.mcp_server.token()
	_check(_editor.mcp_server != null and _editor.mcp_server.is_running(), "MCP server running on port %d" % TEST_PORT)
	if _editor.mcp_server == null or not _editor.mcp_server.is_running():
		quit(1)
		return

	# Open + get.
	var opened := await _tool_json("studio_workshop_open", {"surface": "asset", "id": _asset_id})
	_check(str(opened.get("name", "")) == "T3 Crate" and not bool(opened.get("unsaved", true)), "workshop_open opens the fixture asset, saved")
	var state := await _tool_json("studio_get_state", {})
	_check((state.get("workshop_sessions", []) as Array).size() == 1, "get_state lists the open session")
	var got := await _tool_json("studio_workshop_get", {"surface": "asset", "id": _asset_id})
	_check((got.get("document", {}).get("voxels", []) as Array).size() == 1, "workshop_get returns the document (1 voxel)")
	var bad_open := await _call_tool("studio_workshop_open", {"surface": "asset", "id": "ghost"})
	_check(bool(bad_open.get("isError", false)), "workshop_open refuses an unknown id")
	var bad_surface := await _call_tool("studio_workshop_open", {"surface": "planet", "id": _asset_id})
	_check(bool(bad_surface.get("isError", false)), "workshop_open refuses an unknown surface")

	# Apply: voxel + palette in one batch; invalid batch refused atomically.
	var applied := await _tool_json("studio_workshop_apply", {"surface": "asset", "id": _asset_id, "label": "Grow crate", "actions": [
		{"type": "set_voxel", "x": 1, "y": 0, "z": 0, "material": 0},
		{"type": "add_palette_color", "color": "#112233"},
		{"type": "set_voxel", "x": 2, "y": 0, "z": 0, "material": 3},
	]})
	_check(bool(applied.get("applied", false)) and bool(applied.get("changed", false)), "workshop_apply applies the batch")
	got = await _tool_json("studio_workshop_get", {"surface": "asset", "id": _asset_id})
	_check((got.get("document", {}).get("voxels", []) as Array).size() == 3, "document now holds 3 voxels")
	_check(bool(got.get("unsaved", false)), "session reports unsaved changes")
	var bad_apply := await _call_tool("studio_workshop_apply", {"surface": "asset", "id": _asset_id, "actions": [
		{"type": "set_voxel", "x": 5, "y": 0, "z": 0, "material": 99},
	]})
	_check(bool(bad_apply.get("isError", false)), "workshop_apply refuses an out-of-palette material")
	got = await _tool_json("studio_workshop_get", {"surface": "asset", "id": _asset_id})
	_check((got.get("document", {}).get("voxels", []) as Array).size() == 3, "refused batch left the document untouched")

	# Undo/redo inside the session.
	var undone := await _tool_json("studio_workshop_undo", {"surface": "asset", "id": _asset_id})
	_check(bool(undone.get("changed", false)), "workshop_undo steps back")
	got = await _tool_json("studio_workshop_get", {"surface": "asset", "id": _asset_id})
	_check((got.get("document", {}).get("voxels", []) as Array).size() == 1, "undo restored the single voxel")
	var redone := await _tool_json("studio_workshop_redo", {"surface": "asset", "id": _asset_id})
	_check(bool(redone.get("changed", false)), "workshop_redo steps forward")

	# Save happy path, then publish.
	var saved := await _tool_json("studio_workshop_save", {"surface": "asset", "id": _asset_id})
	_check(bool(saved.get("saved", false)), "workshop_save writes the document")
	var on_disk := Store.read_json(Asset.path(_fixture, _asset_id))
	_check((on_disk.get("voxels", []) as Array).size() == 3, "saved file holds 3 voxels")
	var published := await _tool_json("studio_workshop_publish", {"surface": "asset", "id": _asset_id})
	_check(bool(published.get("published", false)), "workshop_publish publishes the asset (got %s)" % str(published))
	var catalog: Dictionary = Store.read_json(_fixture.path_join("assets/studio/generated/catalog.json"))
	_check((catalog.get("assets", {}) as Dictionary).has(_asset_id), "published asset appears in the generated catalog")

	# set_animation uses the real keyframed shape {name, keys:[{time, position}]}.
	var animated := await _tool_json("studio_workshop_apply", {"surface": "asset", "id": _asset_id, "actions": [
		{"type": "set_animation", "name": "Bob", "keys": [{"time": 0.0, "position": [0, 0, 0]}, {"time": 1.0, "position": [0, 0.5, 0]}]},
	]})
	_check(bool(animated.get("applied", false)), "set_animation accepts the keyframed shape")
	got = await _tool_json("studio_workshop_get", {"surface": "asset", "id": _asset_id})
	_check((got.get("document", {}).get("animations", []) as Array).size() == 1, "animation stored on the asset")
	var bad_anim := await _call_tool("studio_workshop_apply", {"surface": "asset", "id": _asset_id, "actions": [
		{"type": "set_animation", "name": "Bad Keys", "keys": [{"time": 0.0, "position": [0, 0, 0]}]},
	]})
	_check(bool(bad_anim.get("isError", false)), "set_animation refuses a non-identifier name and a single key")

	# Create: new document lands in the library with a session open on it.
	var created := await _tool_json("studio_workshop_create", {"surface": "asset", "name": "Session Made"})
	var made_id := str(created.get("id", ""))
	_check(bool(created.get("created", false)) and made_id != "" and bool(created.get("session_open", false)), "workshop_create creates and opens a session")
	_check(FileAccess.file_exists(Asset.path(_fixture, made_id)), "created asset file exists in the library")

	# Changed-on-disk refusal + unsaved close refusal + forced close.
	var made_applied := await _tool_json("studio_workshop_apply", {"surface": "asset", "id": made_id, "actions": [
		{"type": "set_voxel", "x": 0, "y": 0, "z": 0, "material": 0},
	]})
	_check(bool(made_applied.get("applied", false)), "apply on the created asset works")
	var disk_doc := Store.read_json(Asset.path(_fixture, made_id))
	disk_doc["name"] = "Disk Edit"
	Store.write_json(Asset.path(_fixture, made_id), disk_doc)
	var conflicted := await _call_tool("studio_workshop_save", {"surface": "asset", "id": made_id})
	_check(bool(conflicted.get("isError", false)), "workshop_save refuses after the file changed on disk")
	var blocked_close := await _call_tool("studio_workshop_close", {"surface": "asset", "id": made_id})
	_check(bool(blocked_close.get("isError", false)), "workshop_close refuses with unsaved changes")
	var forced := await _tool_json("studio_workshop_close", {"surface": "asset", "id": made_id, "force": true})
	_check(bool(forced.get("closed", false)), "workshop_close with force discards the session")
	var gone := await _call_tool("studio_workshop_get", {"surface": "asset", "id": made_id})
	_check(bool(gone.get("isError", false)), "closed session no longer answers get")

	_editor._toggle_mcp_server()
	if _editor.mcp_server != null:
		_mcp_token = _editor.mcp_server.token()
	if failures == 0:
		print("PASS MCP asset workshop sessions (open/get/apply/undo/redo/save/publish/create, disk-conflict and unsaved-close refusals)")
		quit(0)
	else:
		quit(1)


func _build_fixture() -> void:
	_fixture = ProjectSettings.globalize_path("user://fixture_assets")
	_wipe(_fixture)
	DirAccess.make_dir_recursive_absolute(_fixture.path_join("assets/studio/assets"))
	DirAccess.make_dir_recursive_absolute(_fixture.path_join("assets/studio/generated/behaviors"))
	var config := FileAccess.open(_fixture.path_join("project.godot"), FileAccess.WRITE)
	config.store_string("config_version=5\n[application]\nconfig/name=\"Forgefall\"\n")
	config.close()
	for name in ["document_store.gd", "asset_document.gd", "voxel_mesh.gd"]:
		_copy_into("res://shared/" + name, _fixture.path_join("studio/shared/" + name))
	for name in ["content_document.gd", "content_runtime.gd"]:
		_copy_into("res://" + name, _fixture.path_join("studio/" + name))
	for name in ["studio_generate.gd", "studio_content_generate.gd"]:
		_copy_into("res://../tools/" + name, _fixture.path_join("tools/" + name))
	for name in ["studio_character.gd", "studio_weapon.gd", "studio_catalog.gd"]:
		_copy_into("res://../scripts/studio/" + name, _fixture.path_join("scripts/studio/" + name))
	var asset: Dictionary = Asset.create("T3 Crate")
	asset["voxels"] = [{"x": 0, "y": 0, "z": 0, "material": 0, "layer": 0}]
	_asset_id = str(asset["id"])
	Store.write_json(Asset.path(_fixture, _asset_id), asset)


func _copy_into(source: String, destination: String) -> void:
	DirAccess.make_dir_recursive_absolute(destination.get_base_dir())
	var file := FileAccess.open(destination, FileAccess.WRITE)
	file.store_string(FileAccess.get_file_as_string(ProjectSettings.globalize_path(source)))
	file.close()


func _wipe(path: String) -> void:
	if not DirAccess.dir_exists_absolute(path):
		return
	for entry in DirAccess.get_directories_at(path):
		_wipe(path.path_join(entry))
	for entry in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(entry))
	DirAccess.remove_absolute(path)


func _tool_json(tool_name: String, arguments: Dictionary) -> Dictionary:
	var result := await _call_tool(tool_name, arguments)
	if bool(result.get("isError", false)):
		_fail(tool_name + " errored: " + _result_text(result))
		return {}
	var parsed: Variant = JSON.parse_string(_result_text(result))
	return parsed if parsed is Dictionary else {}


func _post_rpc(payload: Dictionary) -> Dictionary:
	return await _request(HTTPClient.METHOD_POST, "/mcp", JSON.stringify(payload))


func _request(method: HTTPClient.Method, path: String, body: String) -> Dictionary:
	var client := HTTPClient.new()
	var deadline := Time.get_ticks_msec() + RPC_TIMEOUT_MSEC
	if client.connect_to_host("127.0.0.1", TEST_PORT) != OK:
		return {"status": -1, "json": null}
	while client.get_status() == HTTPClient.STATUS_CONNECTING or client.get_status() == HTTPClient.STATUS_RESOLVING:
		client.poll()
		await process_frame
		if Time.get_ticks_msec() > deadline:
			return {"status": -2, "json": null}
	if client.get_status() != HTTPClient.STATUS_CONNECTED:
		return {"status": -3, "json": null}
	var headers := ["Content-Type: application/json", "Accept: application/json",
		"Authorization: Bearer " + _mcp_token]
	if client.request(method, path, headers, body) != OK:
		return {"status": -4, "json": null}
	while client.get_status() == HTTPClient.STATUS_REQUESTING:
		client.poll()
		await process_frame
		if Time.get_ticks_msec() > deadline:
			return {"status": -5, "json": null}
	var status_code := client.get_response_code()
	var bytes := PackedByteArray()
	while client.get_status() == HTTPClient.STATUS_BODY:
		client.poll()
		if client.get_status() != HTTPClient.STATUS_BODY:
			break
		var chunk := client.read_response_body_chunk()
		if chunk.size() > 0:
			bytes.append_array(chunk)
		else:
			await process_frame
		if Time.get_ticks_msec() > deadline:
			break
	client.close()
	var parsed: Variant = null
	if bytes.size() > 0:
		parsed = JSON.parse_string(bytes.get_string_from_utf8())
	return {"status": status_code, "json": parsed}


func _call_tool(tool_name: String, arguments: Dictionary) -> Dictionary:
	_rpc_id += 1
	var response := await _post_rpc({"jsonrpc": "2.0", "id": _rpc_id, "method": "tools/call", "params": {"name": tool_name, "arguments": arguments}})
	var json: Variant = response.get("json")
	if json is Dictionary and (json as Dictionary).has("result") and (json as Dictionary)["result"] is Dictionary:
		return (json as Dictionary)["result"]
	_fail("tools/call %s returned no result (status %s, body %s)" % [tool_name, str(response.get("status")), str(json)])
	return {"content": [{"type": "text", "text": ""}], "isError": true}


func _result_text(result: Dictionary) -> String:
	for content in result.get("content", []):
		if content is Dictionary and str(content.get("type", "")) == "text":
			return str(content.get("text", ""))
	return ""


func _check(condition: bool, name: String) -> void:
	if condition:
		print("ok: " + name)
	else:
		_fail(name)


func _fail(message: String) -> void:
	failures += 1
	push_error("FAIL: " + message)
