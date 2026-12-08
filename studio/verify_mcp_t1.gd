extends SceneTree

# Bearer token for this run (the MCP server now requires auth).
var _mcp_token := ""
## verify_mcp_t1.gd — Tier 1 MCP apply actions (SPEC §3).
##
## Builds a throwaway Forgefall-shaped fixture project under user:// (never
## in the real tree) with one library asset, behavior, and character, opens
## the real Studio editor on it, enables the MCP server on a test port, and
## drives every T1 action over real HTTP: valid applies land in the editor's
## undoable document, refusals leave it untouched, created_ids chain.

const Store = preload("res://shared/document_store.gd")
const Asset = preload("res://shared/asset_document.gd")
const BehaviorDoc = preload("res://behavior_document.gd")
const ContentDoc = preload("res://content_document.gd")

const TEST_PORT := 18773
const RPC_TIMEOUT_MSEC := 15000

var failures := 0
var _rpc_id := 200
var _fixture := ""
var _asset_id := ""
var _behavior_id := ""
var _character_id := ""
var _editor: Control


func _initialize() -> void:
	call_deferred("_run")


func _run() -> void:
	_fixture = ProjectSettings.globalize_path("user://fixture_t1")
	_wipe(_fixture)
	DirAccess.make_dir_recursive_absolute(_fixture.path_join("assets/studio/assets"))
	DirAccess.make_dir_recursive_absolute(_fixture.path_join("assets/studio/behaviors"))
	DirAccess.make_dir_recursive_absolute(_fixture.path_join("assets/studio/characters"))
	DirAccess.make_dir_recursive_absolute(_fixture.path_join("assets/studio/maps"))
	var config := FileAccess.open(_fixture.path_join("project.godot"), FileAccess.WRITE)
	config.store_string("config_version=5\n\n[application]\n\nconfig/name=\"Forgefall\"\n")
	config.close()
	var asset: Dictionary = Asset.create("Fixture Crate")
	_asset_id = str(asset["id"])
	Store.write_json(Asset.path(_fixture, _asset_id), asset)
	var behavior: Dictionary = BehaviorDoc.create("Fixture Behavior")
	_behavior_id = str(behavior["id"])
	Store.write_json(BehaviorDoc.path(_fixture, _behavior_id), behavior)
	var character: Dictionary = ContentDoc.new_character("Fixture Character")
	_character_id = str(character["id"])
	Store.write_json(ContentDoc.path(_fixture, character), character)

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

	# add_block still works and reports created_ids.
	var block := await _apply([{"type": "add_block", "name": "T1Block", "position": [0, 0, 0]}])
	_check(not bool(block.get("isError", true)), "add_block applies (got: %s)" % _result_text(block))
	var block_ids := _created_ids(block)
	_check(block_ids.size() == 1, "add_block returns one created_id")
	var block_id := str(block_ids[0]) if block_ids.size() == 1 else ""

	# add_asset places the fixture library asset; resize writes scale.
	var placed := await _apply([{"type": "add_asset", "asset_id": _asset_id, "position": [2, 0, 0]}])
	_check(not bool(placed.get("isError", true)), "add_asset applies (got: %s)" % _result_text(placed))
	var asset_instance := _instance(str(_created_ids(placed)[0])) if _created_ids(placed).size() == 1 else {}
	_check(str(asset_instance.get("kind", "")) == "asset" and str(asset_instance.get("asset_id", "")) == _asset_id, "asset instance carries kind/asset_id")
	var asset_instance_id := str(asset_instance.get("id", ""))
	var resized := await _apply([{"type": "resize_instance", "id": asset_instance_id, "size": [2, 2, 2]}])
	_check(not bool(resized.get("isError", true)), "resize_instance applies to an asset")
	asset_instance = _instance(asset_instance_id)
	_check(asset_instance.get("scale", []) == [2.0, 2.0, 2.0], "asset resize wrote scale, not size (got %s)" % str(asset_instance.get("scale")))
	var bad_asset := await _apply([{"type": "add_asset", "asset_id": "no-such-asset", "position": [0, 0, 0]}])
	_check(bool(bad_asset.get("isError", false)), "add_asset refuses an unknown asset id")

	# Markers: enum, character_spawn rules.
	var marker := await _apply([{"type": "add_marker", "name": "Spawn", "position": [4, 0, 0], "marker_type": "player_spawn"}])
	_check(not bool(marker.get("isError", true)), "add_marker player_spawn applies")
	var marker_id := str(_created_ids(marker)[0]) if _created_ids(marker).size() == 1 else ""
	var bad_type := await _apply([{"type": "add_marker", "position": [0, 0, 0], "marker_type": "boss_room"}])
	_check(bool(bad_type.get("isError", false)), "add_marker refuses a type outside the enum")
	var missing_char := await _apply([{"type": "add_marker", "position": [0, 0, 0], "marker_type": "character_spawn"}])
	_check(bool(missing_char.get("isError", false)), "character_spawn without character_id is refused")
	var wrong_char := await _apply([{"type": "add_marker", "position": [0, 0, 0], "marker_type": "character_spawn", "character_id": "nope"}])
	_check(bool(wrong_char.get("isError", false)), "character_spawn with an unknown character is refused")
	var stray_char := await _apply([{"type": "add_marker", "position": [0, 0, 0], "marker_type": "waypoint", "character_id": _character_id}])
	_check(bool(stray_char.get("isError", false)), "character_id on a non-character marker is refused")
	var char_marker := await _apply([{"type": "add_marker", "position": [6, 0, 0], "marker_type": "character_spawn", "character_id": _character_id}])
	_check(not bool(char_marker.get("isError", true)), "character_spawn with a library character applies")

	# set_marker_type: kind guard + retarget.
	var retyped := await _apply([{"type": "set_marker_type", "id": marker_id, "marker_type": "waypoint"}])
	_check(not bool(retyped.get("isError", true)), "set_marker_type applies to a marker")
	_check(str(_instance(marker_id).get("marker_type", "")) == "waypoint", "marker type changed")
	var retype_block := await _apply([{"type": "set_marker_type", "id": block_id, "marker_type": "waypoint"}])
	_check(bool(retype_block.get("isError", false)), "set_marker_type refuses a non-marker")

	# Light / volume / navigation creation.
	var light := await _apply([{"type": "add_light", "position": [1, 3, 1]}])
	_check(not bool(light.get("isError", true)), "add_light applies")
	var volume := await _apply([{"type": "add_volume", "position": [0, 1, 0], "volume_type": "kill_zone"}])
	_check(not bool(volume.get("isError", true)), "add_volume applies with a custom type")
	var volume_id := str(_created_ids(volume)[0]) if _created_ids(volume).size() == 1 else ""
	var nav := await _apply([{"type": "add_navigation", "position": [0, 0, 4]}])
	_check(not bool(nav.get("isError", true)), "add_navigation applies")

	# set_volume_type: kind guard.
	var vol_retyped := await _apply([{"type": "set_volume_type", "id": volume_id, "volume_type": "water"}])
	_check(not bool(vol_retyped.get("isError", true)), "set_volume_type applies to a volume")
	var vol_on_block := await _apply([{"type": "set_volume_type", "id": block_id, "volume_type": "water"}])
	_check(bool(vol_on_block.get("isError", false)), "set_volume_type refuses a non-volume")

	# assign_behavior: library check, set, clear.
	var assigned := await _apply([{"type": "assign_behavior", "id": block_id, "behavior_id": _behavior_id}])
	_check(not bool(assigned.get("isError", true)), "assign_behavior applies with a library behavior")
	_check(str(_instance(block_id).get("behavior_id", "")) == _behavior_id, "behavior_id written")
	var bad_behavior := await _apply([{"type": "assign_behavior", "id": block_id, "behavior_id": "missing"}])
	_check(bool(bad_behavior.get("isError", false)), "assign_behavior refuses an unknown behavior")
	var cleared := await _apply([{"type": "assign_behavior", "id": block_id, "behavior_id": ""}])
	_check(not bool(cleared.get("isError", true)) and str(_instance(block_id).get("behavior_id", "x")) == "", "assign_behavior clears with an empty id")

	# set_group: multi-id write + atomic refusal.
	var grouped := await _apply([{"type": "set_group", "ids": [block_id, marker_id], "group_id": "squad"}])
	_check(not bool(grouped.get("isError", true)), "set_group applies to two instances")
	_check(str(_instance(block_id).get("group_id", "")) == "squad" and str(_instance(marker_id).get("group_id", "")) == "squad", "group_id written to both")
	var group_bad := await _apply([{"type": "set_group", "ids": [block_id, "ghost"], "group_id": "other"}])
	_check(bool(group_bad.get("isError", false)), "set_group refuses an unknown id")
	_check(str(_instance(block_id).get("group_id", "")) == "squad", "refused set_group left the document untouched")

	# duplicate_instance: fresh id, " copy" name, then addressable.
	var dup := await _apply([{"type": "duplicate_instance", "id": block_id}])
	_check(not bool(dup.get("isError", true)), "duplicate_instance applies")
	var dup_id := str(_created_ids(dup)[0]) if _created_ids(dup).size() == 1 else ""
	_check(dup_id != "" and dup_id != block_id, "duplicate minted a fresh id")
	_check(str(_instance(dup_id).get("name", "")).ends_with(" copy"), "duplicate name defaults to '<name> copy'")
	var dup_moved := await _apply([{"type": "move_instance", "id": dup_id, "position": [9, 0, 9]}])
	_check(not bool(dup_moved.get("isError", true)), "duplicate is addressable by its created_id in a later call")

	# rotate_instance: applies, bounded.
	var rotated := await _apply([{"type": "rotate_instance", "id": block_id, "rotation": [0, 45, 0]}])
	_check(not bool(rotated.get("isError", true)), "rotate_instance applies")
	_check(_instance(block_id).get("rotation", []) == [0.0, 45.0, 0.0], "rotation written in degrees")
	var spun := await _apply([{"type": "rotate_instance", "id": block_id, "rotation": [0, 99999, 0]}])
	_check(bool(spun.get("isError", false)), "rotate_instance refuses an out-of-range rotation")

	# resize_instance: block writes size; the snap-to-zero hole stays closed.
	var block_resized := await _apply([{"type": "resize_instance", "id": block_id, "size": [3, 1, 3]}])
	_check(not bool(block_resized.get("isError", true)), "resize_instance applies to a block")
	_check(_instance(block_id).get("size", []) == [3.0, 1.0, 3.0], "block resize wrote size")
	var zero_size := await _apply([{"type": "add_block", "position": [0, 0, 0], "size": [0.01, 1, 1]}])
	_check(bool(zero_size.get("isError", false)), "add_block size 0.01 is refused instead of snapping to 0.0")

	# Recolor stays blocks-only.
	var recolor_marker := await _apply([{"type": "recolor_instance", "id": marker_id, "color": "#ff0000"}])
	_check(bool(recolor_marker.get("isError", false)), "recolor_instance still refuses non-blocks")

	# Batch atomicity: a mid-batch error refuses the whole batch.
	var count_before: int = _editor.map_doc["instances"].size()
	var atomic := await _apply([{"type": "add_block", "name": "ShouldNotLand", "position": [5, 5, 5]}, {"type": "move_instance", "id": "ghost", "position": [0, 0, 0]}])
	_check(bool(atomic.get("isError", false)), "batch with a bad second action is refused")
	_check(_editor.map_doc["instances"].size() == count_before, "refused batch left the instance count unchanged")

	# delete_instance + undo round-trip.
	var deleted := await _apply([{"type": "delete_instance", "id": dup_id}])
	_check(not bool(deleted.get("isError", true)), "delete_instance applies")
	_check(_instance(dup_id).is_empty(), "deleted instance is gone")
	var delete_again := await _apply([{"type": "delete_instance", "id": dup_id}])
	_check(bool(delete_again.get("isError", false)), "delete_instance refuses an unknown id")
	_editor._undo()
	_check(not _instance(dup_id).is_empty(), "editor undo restores the deleted instance")

	_editor._toggle_mcp_server()
	if _editor.mcp_server != null:
		_mcp_token = _editor.mcp_server.token()
	_check(not _editor.mcp_server.is_running(), "MCP server stopped")

	if failures == 0:
		print("PASS MCP T1 actions (asset/marker/light/volume/nav/delete/duplicate/resize/rotate/property actions, created_ids, atomicity)")
		quit(0)
	else:
		quit(1)


func _wipe(path: String) -> void:
	if not DirAccess.dir_exists_absolute(path):
		return
	for entry in DirAccess.get_directories_at(path):
		_wipe(path.path_join(entry))
	for entry in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(entry))
	DirAccess.remove_absolute(path)


func _instance(id: String) -> Dictionary:
	for item in _editor.map_doc.get("instances", []):
		if item is Dictionary and str(item.get("id", "")) == id:
			return item
	return {}


func _created_ids(result: Dictionary) -> Array:
	var payload: Variant = JSON.parse_string(_result_text(result))
	if payload is Dictionary and payload.get("created_ids") is Array:
		return payload["created_ids"]
	return []


func _apply(actions: Array) -> Dictionary:
	return await _call_tool("studio_apply_actions", {"actions": actions})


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
