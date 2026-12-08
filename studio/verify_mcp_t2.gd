extends SceneTree

# Bearer token for this run (the MCP server now requires auth).
var _mcp_token := ""
## verify_mcp_t2.gd — Tier 2 MCP tools (SPEC §4).
##
## Builds a generator-ready fixture project under user:// (the same copy-in
## pattern as verify_end_to_end: studio sources + generator scripts, so the
## publish subprocess can run against it), seeds a small library including
## one deliberately invalid document, then drives the T2 tools over real
## HTTP against the real editor: selection, get-instance, undo/redo with
## honest no-op reporting, catalog, capture-at, publish, open/new map.

const Store = preload("res://shared/document_store.gd")
const Asset = preload("res://shared/asset_document.gd")
const BehaviorDoc = preload("res://behavior_document.gd")
const ContentDoc = preload("res://content_document.gd")

const TEST_PORT := 18774
const RPC_TIMEOUT_MSEC := 15000

var failures := 0
var _rpc_id := 300
var _fixture := ""
var _asset_id := ""
var _behavior_id := ""
var _character_id := ""
var _weapon_id := ""
var _editor: Control


func _initialize() -> void:
	call_deferred("_run")


func _run() -> void:
	_build_fixture()
	_editor = load("res://main.tscn").instantiate()
	root.add_child(_editor)
	_editor._open_project(_fixture)
	_check(_editor.project_path == _fixture, "editor opened the fixture project")
	_editor._new_map()
	_editor.settings.set_value("workspace", "mcp_port", TEST_PORT)
	_editor._toggle_mcp_server()
	if _editor.mcp_server != null:
		_mcp_token = _editor.mcp_server.token()
	_check(_editor.mcp_server != null and _editor.mcp_server.is_running(), "MCP server running on port %d" % TEST_PORT)
	if _editor.mcp_server == null or not _editor.mcp_server.is_running():
		quit(1)
		return

	# get_state exposes the undo fields, empty on a fresh map.
	var state := await _tool_json("studio_get_state", {})
	_check(state.has("can_undo") and state.has("undo_label"), "get_state carries undo fields")
	_check(not bool(state.get("can_undo", true)) and str(state.get("undo_label", "x")) == "", "fresh map reports can_undo=false and no undo label")

	# One MCP edit: undo becomes available under its label.
	var applied := await _call_tool("studio_apply_actions", {"label": "T2 add", "actions": [{"type": "add_block", "name": "T2Block", "position": [0, 0, 0]}]})
	_check(not bool(applied.get("isError", true)), "apply add_block (got: %s)" % _result_text(applied))
	var created: Array = JSON.parse_string(_result_text(applied)).get("created_ids", [])
	var block_id := str(created[0]) if created.size() == 1 else ""
	state = await _tool_json("studio_get_state", {})
	_check(bool(state.get("can_undo", false)) and str(state.get("undo_label", "")) == "T2 add", "get_state reports the pending undo under its label")

	# Selection: select, read back the full record, clear.
	var selected := await _tool_json("studio_select", {"id": block_id})
	_check(str(selected.get("selected_id", "")) == block_id, "studio_select sets the selection")
	_check(str(_editor.selected_id) == block_id, "editor selection moved")
	var selection := await _tool_json("studio_get_selection", {})
	var record: Variant = selection.get("instance")
	_check(record is Dictionary and str(record.get("id", "")) == block_id, "get_selection returns the selected record")
	_check(record is Dictionary and record.has("visible") and record.has("locked"), "get_selection returns the FULL record (fields list_instances omits)")
	var bad_select := await _call_tool("studio_select", {"id": "ghost"})
	_check(bool(bad_select.get("isError", false)), "studio_select refuses an unknown id")
	var cleared := await _tool_json("studio_select", {"id": ""})
	_check(str(cleared.get("selected_id", "x")) == "", "studio_select clears with an empty id")
	selection = await _tool_json("studio_get_selection", {})
	_check(selection.get("instance") == null, "get_selection reports null after clearing")

	# Get instance by id; unknown id errors.
	var fetched := await _tool_json("studio_get_instance", {"id": block_id})
	_check(str((fetched.get("instance", {}) as Dictionary).get("name", "")) == "T2Block", "studio_get_instance returns the record")
	var bad_fetch := await _call_tool("studio_get_instance", {"id": "ghost"})
	_check(bool(bad_fetch.get("isError", false)), "studio_get_instance refuses an unknown id")

	# Undo/redo with honest change reporting.
	var undone := await _tool_json("studio_undo", {})
	_check(bool(undone.get("changed", false)) and int(undone.get("instance_count", -1)) == 0, "studio_undo removes the edit and reports changed=true")
	var undone_again := await _tool_json("studio_undo", {})
	_check(not bool(undone_again.get("changed", true)) and str(undone_again.get("note", "")) != "", "second undo reports changed=false with an explanatory note")
	var redone := await _tool_json("studio_redo", {})
	_check(bool(redone.get("changed", false)) and int(redone.get("instance_count", -1)) == 1, "studio_redo restores the edit")

	# Catalog: valid docs listed per kind, the invalid one skipped by name.
	var catalog := await _tool_json("studio_list_catalog", {})
	_check(_catalog_has(catalog, "assets", _asset_id), "catalog lists the fixture asset")
	_check(_catalog_has(catalog, "behaviors", _behavior_id), "catalog lists the fixture behavior")
	_check(_catalog_has(catalog, "characters", _character_id), "catalog lists the fixture character")
	_check(_catalog_has(catalog, "weapons", _weapon_id), "catalog lists the fixture weapon")
	_check((catalog.get("skipped", []) as Array).has("broken-asset.json"), "catalog reports the invalid file in skipped (got %s)" % str(catalog.get("skipped")))
	var filtered := await _tool_json("studio_list_catalog", {"kind": "assets"})
	_check(filtered.has("assets") and not filtered.has("behaviors"), "catalog kind filter returns only that kind")
	var bad_kind := await _call_tool("studio_list_catalog", {"kind": "planets"})
	_check(bool(bad_kind.get("isError", false)), "catalog refuses an unknown kind")

	# --- Stage 3: save + publish, new/open map, capture-at ------------------
	var saved := await _tool_json("studio_save", {})
	_check(bool(saved.get("saved", false)), "studio_save saves the map")
	var first_map_id := str(_editor.map_doc["id"])
	var published := await _tool_json("studio_publish_map", {})
	_check(bool(published.get("published", false)), "studio_publish_map publishes (got %s)" % str(published))
	_check(FileAccess.file_exists(_fixture.path_join("assets/studio/generated/maps/" + first_map_id + ".tscn")), "published scene file exists in the fixture")
	var published_catalog: Dictionary = Store.read_json(_fixture.path_join("assets/studio/generated/catalog.json"))
	_check((published_catalog.get("maps", {}) as Dictionary).has(first_map_id), "published map appears in the generated catalog")

	var created_map := await _tool_json("studio_new_map", {"name": "T2 Second"})
	_check(bool(created_map.get("created", false)) and str(created_map.get("map_id", "")) != first_map_id, "studio_new_map creates a distinct map")
	state = await _tool_json("studio_get_state", {})
	_check(str(state.get("map_name", "")) == "T2 Second" and int(state.get("instance_count", -1)) == 0, "new map is open and empty")
	var reopened := await _tool_json("studio_open_map", {"id": first_map_id})
	_check(bool(reopened.get("opened", false)) and int(reopened.get("instance_count", -1)) == 1, "studio_open_map reopens the first map with its block")
	var bad_open := await _call_tool("studio_open_map", {"id": "no-such-map"})
	_check(bool(bad_open.get("isError", false)), "studio_open_map refuses an unknown id")
	var traversal := await _call_tool("studio_open_map", {"id": "../secret"})
	_check(bool(traversal.get("isError", false)), "studio_open_map refuses path traversal in the id")

	# Capture-at: headless has no visible renderer, so the capture itself
	# errors — but the pose is applied and (with restore) put back, which is
	# the part this suite can prove here. The live probe covers real pixels.
	_editor.camera_focus = Vector3(1, 2, 3)
	_editor.camera_yaw = 0.25
	_editor.camera_pitch = 0.5
	_editor.camera_distance = 9.0
	_editor._update_camera()
	var shot := await _call_tool("studio_capture_at", {"focus": [40, 0, 40], "yaw": 90, "distance": 20})
	_check(not _result_text(shot).contains("needs 'focus'"), "capture_at accepted a valid pose")
	_check(_editor.camera_focus == Vector3(1, 2, 3) and is_equal_approx(_editor.camera_yaw, 0.25) and is_equal_approx(_editor.camera_distance, 9.0), "capture_at restored the camera pose afterwards")
	var shot_keep := await _call_tool("studio_capture_at", {"focus": [7, 0, 7], "restore": false})
	_check(_editor.camera_focus == Vector3(7, 0, 7), "capture_at with restore=false leaves the camera at the requested pose")
	var bad_shot := await _call_tool("studio_capture_at", {"focus": [1, 2]})
	_check(bool(bad_shot.get("isError", false)), "capture_at refuses a malformed focus")

	_editor._toggle_mcp_server()
	if _editor.mcp_server != null:
		_mcp_token = _editor.mcp_server.token()
	_check(not _editor.mcp_server.is_running(), "MCP server stopped")

	if failures == 0:
		print("PASS MCP T2 tools (selection, get-instance, undo/redo honesty, catalog with skipped files, publish, open/new map, capture-at pose/restore)")
		quit(0)
	else:
		quit(1)


func _build_fixture() -> void:
	_fixture = ProjectSettings.globalize_path("user://fixture_t2")
	_wipe(_fixture)
	for sub in ["assets/studio/assets", "assets/studio/behaviors", "assets/studio/characters", "assets/studio/weapons", "assets/studio/maps", "assets/studio/generated/behaviors"]:
		DirAccess.make_dir_recursive_absolute(_fixture.path_join(sub))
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
	var asset: Dictionary = Asset.create("T2 Crate")
	asset["voxels"] = [{"x": 0, "y": 0, "z": 0, "material": 0, "layer": 0}]
	_asset_id = str(asset["id"])
	Store.write_json(Asset.path(_fixture, _asset_id), asset)
	var behavior: Dictionary = BehaviorDoc.create("T2 Behavior")
	_behavior_id = str(behavior["id"])
	Store.write_json(BehaviorDoc.path(_fixture, _behavior_id), behavior)
	var weapon: Dictionary = ContentDoc.new_weapon("T2 Weapon")
	_weapon_id = str(weapon["id"])
	Store.write_json(ContentDoc.path(_fixture, weapon), weapon)
	var character: Dictionary = ContentDoc.new_character("T2 Character")
	_character_id = str(character["id"])
	Store.write_json(ContentDoc.path(_fixture, character), character)
	var broken := FileAccess.open(_fixture.path_join("assets/studio/assets/broken-asset.json"), FileAccess.WRITE)
	broken.store_string("{\"version\": 99, \"kind\": \"asset\", \"id\": \"broken\"}")
	broken.close()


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


func _catalog_has(catalog: Dictionary, kind: String, id: String) -> bool:
	for entry in catalog.get(kind, []):
		if entry is Dictionary and str(entry.get("id", "")) == id:
			return true
	return false


func _tool_json(tool_name: String, arguments: Dictionary) -> Dictionary:
	var result := await _call_tool(tool_name, arguments)
	if bool(result.get("isError", false)):
		_fail(tool_name + " errored: " + _result_text(result))
		return {}
	var parsed: Variant = JSON.parse_string(_result_text(result))
	return parsed if parsed is Dictionary else {}


# ---------------------------------------------------------------------------
# Minimal MCP-over-HTTP client (mirrors verify_mcp.gd).
# ---------------------------------------------------------------------------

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
