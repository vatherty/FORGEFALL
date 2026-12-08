extends SceneTree

# Bearer token for this run (the MCP server now requires auth).
var _mcp_token := ""
## verify_mcp_content.gd — Tier 3 character/weapon workshop sessions (SPEC §6).
##
## Drives studio_workshop_* over real HTTP against a generator-ready
## fixture: set_fields allowlists (unknown and identity fields refused),
## library reference checks, part upsert/delete with the reparent guard
## and cycle refusal, and the generator's publish-ordering rule (a
## character refuses until its asset and weapon are published).

const Store = preload("res://shared/document_store.gd")
const Asset = preload("res://shared/asset_document.gd")
const ContentDoc = preload("res://content_document.gd")

const TEST_PORT := 18777
const RPC_TIMEOUT_MSEC := 20000

var failures := 0
var _rpc_id := 600
var _fixture := ""
var _asset_id := ""
var _weapon_id := ""
var _character_id := ""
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

	# --- Weapon fields ------------------------------------------------------
	await _tool_json("studio_workshop_open", {"surface": "weapon", "id": _weapon_id})
	var tuned := await _tool_json("studio_workshop_apply", {"surface": "weapon", "id": _weapon_id, "actions": [
		{"type": "set_fields", "fields": {"damage": 30.0, "magazine": 8, "asset_id": _asset_id}},
	]})
	_check(bool(tuned.get("applied", false)), "weapon set_fields applies (damage, magazine, asset reference)")
	var got := await _tool_json("studio_workshop_get", {"surface": "weapon", "id": _weapon_id})
	_check(is_equal_approx(float(got.get("document", {}).get("damage", 0.0)), 30.0) and int(got.get("document", {}).get("magazine", 0)) == 8, "weapon document carries the new values")
	var unknown_field := await _call_tool("studio_workshop_apply", {"surface": "weapon", "id": _weapon_id, "actions": [
		{"type": "set_fields", "fields": {"luck": 5}},
	]})
	_check(bool(unknown_field.get("isError", false)), "set_fields refuses an unknown field")
	var identity_field := await _call_tool("studio_workshop_apply", {"surface": "weapon", "id": _weapon_id, "actions": [
		{"type": "set_fields", "fields": {"id": "forged"}},
	]})
	_check(bool(identity_field.get("isError", false)), "set_fields refuses to edit the id")
	var ghost_ref := await _call_tool("studio_workshop_apply", {"surface": "weapon", "id": _weapon_id, "actions": [
		{"type": "set_fields", "fields": {"asset_id": "ghost-asset"}},
	]})
	_check(bool(ghost_ref.get("isError", false)), "set_fields refuses a reference to a missing asset")
	var wrong_kind_field := await _call_tool("studio_workshop_apply", {"surface": "weapon", "id": _weapon_id, "actions": [
		{"type": "set_fields", "fields": {"health": 10}},
	]})
	_check(bool(wrong_kind_field.get("isError", false)), "set_fields refuses a character field on a weapon")

	# --- Character fields + parts -------------------------------------------
	await _tool_json("studio_workshop_open", {"surface": "character", "id": _character_id})
	var geared := await _tool_json("studio_workshop_apply", {"surface": "character", "id": _character_id, "actions": [
		{"type": "set_fields", "fields": {"weapon_id": _weapon_id, "asset_id": _asset_id, "health": 150.0}},
		{"type": "upsert_part", "part": {"name": "Arm", "parent": "Body", "position": [0.4, 0.3, 0], "size": [0.15, 0.5, 0.15], "color": "#d5b595", "limb": "arm_right"}},
	]})
	_check(bool(geared.get("applied", false)), "character set_fields + upsert_part apply")
	got = await _tool_json("studio_workshop_get", {"surface": "character", "id": _character_id})
	_check((got.get("document", {}).get("parts", []) as Array).size() == 3, "character now has three parts")
	var guarded := await _call_tool("studio_workshop_apply", {"surface": "character", "id": _character_id, "actions": [
		{"type": "delete_part", "name": "Body"},
	]})
	_check(bool(guarded.get("isError", false)) and _result_text(guarded).contains("Reparent"), "delete_part refuses while children name it as parent")
	var cycle := await _call_tool("studio_workshop_apply", {"surface": "character", "id": _character_id, "actions": [
		{"type": "upsert_part", "part": {"name": "Body", "parent": "Hand", "position": [0, 0.9, 0], "size": [0.5, 1.2, 0.3], "color": "#8298a8"}},
	]})
	_check(bool(cycle.get("isError", false)), "upsert_part that would create a parent cycle is refused")
	var removed := await _tool_json("studio_workshop_apply", {"surface": "character", "id": _character_id, "actions": [
		{"type": "delete_part", "name": "Arm"},
	]})
	_check(bool(removed.get("applied", false)), "delete_part removes a childless part")

	# --- Publish ordering ----------------------------------------------------
	var early := await _call_tool("studio_workshop_publish", {"surface": "character", "id": _character_id})
	_check(bool(early.get("isError", false)) and _result_text(early).contains("first"), "character publish refuses before its asset/weapon are published (got: %s)" % _result_text(early))
	await _tool_json("studio_workshop_open", {"surface": "asset", "id": _asset_id})
	var asset_published := await _tool_json("studio_workshop_publish", {"surface": "asset", "id": _asset_id})
	_check(bool(asset_published.get("published", false)), "asset publishes")
	var weapon_published := await _tool_json("studio_workshop_publish", {"surface": "weapon", "id": _weapon_id})
	_check(bool(weapon_published.get("published", false)), "weapon publishes once its visual asset is published")
	var character_published := await _tool_json("studio_workshop_publish", {"surface": "character", "id": _character_id})
	_check(bool(character_published.get("published", false)), "character publishes once its dependencies are published")
	var catalog: Dictionary = Store.read_json(_fixture.path_join("assets/studio/generated/catalog.json"))
	_check((catalog.get("characters", {}) as Dictionary).has(_character_id), "character appears in the generated catalog")

	_editor._toggle_mcp_server()
	if _editor.mcp_server != null:
		_mcp_token = _editor.mcp_server.token()
	if failures == 0:
		print("PASS MCP content workshop sessions (field allowlists, reference checks, part guards, publish ordering)")
		quit(0)
	else:
		quit(1)


func _build_fixture() -> void:
	_fixture = ProjectSettings.globalize_path("user://fixture_content")
	_wipe(_fixture)
	for sub in ["assets/studio/assets", "assets/studio/characters", "assets/studio/weapons", "assets/studio/generated/behaviors"]:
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
	var asset: Dictionary = Asset.create("T3 Skin")
	asset["voxels"] = [{"x": 0, "y": 0, "z": 0, "material": 0, "layer": 0}]
	_asset_id = str(asset["id"])
	Store.write_json(Asset.path(_fixture, _asset_id), asset)
	var weapon: Dictionary = ContentDoc.new_weapon("T3 Blaster")
	_weapon_id = str(weapon["id"])
	Store.write_json(ContentDoc.path(_fixture, weapon), weapon)
	var character: Dictionary = ContentDoc.new_character("T3 Guard")
	_character_id = str(character["id"])
	Store.write_json(ContentDoc.path(_fixture, character), character)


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
