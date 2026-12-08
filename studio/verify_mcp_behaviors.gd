extends SceneTree

# Bearer token for this run (the MCP server now requires auth).
var _mcp_token := ""
## verify_mcp_behaviors.gd — Tier 3 behavior workshop sessions (SPEC §6).
##
## Builds a behavior graph over real HTTP through a workshop session:
## add_node with server-minted ids chained through created_ids, connect
## (including condition ports and replace semantics), a cycle attempt that
## must be refused, delete cascade, save, and publish — which must write
## the generated GDScript file.

const Store = preload("res://shared/document_store.gd")
const BehaviorDoc = preload("res://behavior_document.gd")

const TEST_PORT := 18776
const RPC_TIMEOUT_MSEC := 20000

var failures := 0
var _rpc_id := 500
var _fixture := ""
var _behavior_id := ""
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

	var opened := await _tool_json("studio_workshop_open", {"surface": "behavior", "id": _behavior_id})
	_check(str(opened.get("name", "")) == "T3 Behavior", "workshop_open opens the fixture behavior")

	# Build interact -> wait -> area_damage using created_ids chaining.
	var added := await _tool_json("studio_workshop_apply", {"surface": "behavior", "id": _behavior_id, "label": "Build chain", "actions": [
		{"type": "add_node", "node_type": "interact"},
		{"type": "add_node", "node_type": "wait", "properties": {"seconds": 1.5}},
		{"type": "add_node", "node_type": "area_damage", "properties": {"radius": 4.0, "amount": 25.0}},
	]})
	var ids: Array = added.get("created_ids", [])
	_check(ids.size() == 3, "add_node returns three server-minted ids in created_ids (got %s)" % str(ids))
	if ids.size() != 3:
		quit(1)
		return
	var connected := await _tool_json("studio_workshop_apply", {"surface": "behavior", "id": _behavior_id, "actions": [
		{"type": "connect", "from": ids[0], "to": ids[1]},
		{"type": "connect", "from": ids[1], "to": ids[2]},
	]})
	_check(bool(connected.get("applied", false)), "connect chains the three nodes")
	var got := await _tool_json("studio_workshop_get", {"surface": "behavior", "id": _behavior_id})
	_check((got.get("document", {}).get("edges", []) as Array).size() == 2, "graph holds two edges")

	# A cycle must be refused by the document validator.
	var cycle := await _call_tool("studio_workshop_apply", {"surface": "behavior", "id": _behavior_id, "actions": [
		{"type": "connect", "from": ids[2], "to": ids[1]},
	]})
	_check(bool(cycle.get("isError", false)), "connect that would create a cycle is refused")
	# An event node cannot be a connect target.
	var event_target := await _call_tool("studio_workshop_apply", {"surface": "behavior", "id": _behavior_id, "actions": [
		{"type": "connect", "from": ids[1], "to": ids[0]},
	]})
	_check(bool(event_target.get("isError", false)), "connect targeting an event node is refused")

	# Condition ports: add a condition, branch both ways, replace one branch.
	var branched := await _tool_json("studio_workshop_apply", {"surface": "behavior", "id": _behavior_id, "actions": [
		{"type": "add_node", "node_type": "condition", "properties": {"target": ".", "property": "visible", "operator": "==", "value": true}},
		{"type": "add_node", "node_type": "toggle_visible", "properties": {"target": "."}},
	]})
	var branch_ids: Array = branched.get("created_ids", [])
	_check(branch_ids.size() == 2, "condition branch nodes minted")
	if branch_ids.size() == 2:
		var wired := await _tool_json("studio_workshop_apply", {"surface": "behavior", "id": _behavior_id, "actions": [
			{"type": "connect", "from": branch_ids[0], "to": branch_ids[1], "port": "true"},
			{"type": "connect", "from": branch_ids[0], "to": ids[2], "port": "false"},
		]})
		_check(bool(wired.get("applied", false)), "condition connects on both ports")
		var no_port := await _call_tool("studio_workshop_apply", {"surface": "behavior", "id": _behavior_id, "actions": [
			{"type": "connect", "from": branch_ids[0], "to": branch_ids[1]},
		]})
		_check(bool(no_port.get("isError", false)), "condition connect without a port is refused")
		# Replace the true branch: it should now point at the damage node,
		# leaving exactly one true edge.
		var replaced := await _tool_json("studio_workshop_apply", {"surface": "behavior", "id": _behavior_id, "actions": [
			{"type": "connect", "from": branch_ids[0], "to": ids[2], "port": "true"},
		]})
		_check(bool(replaced.get("applied", false)), "reconnect replaces the true branch")
		got = await _tool_json("studio_workshop_get", {"surface": "behavior", "id": _behavior_id})
		var true_edges := 0
		for edge in got.get("document", {}).get("edges", []):
			if str(edge.get("from", "")) == str(branch_ids[0]) and str(edge.get("port", "")) == "true":
				true_edges += 1
				_check(str(edge.get("to", "")) == str(ids[2]), "true branch now points at the damage node")
		_check(true_edges == 1, "exactly one true edge remains after replace")

	# Delete cascades edges.
	var before_nodes := (got.get("document", {}).get("nodes", []) as Array).size()
	var deleted := await _tool_json("studio_workshop_apply", {"surface": "behavior", "id": _behavior_id, "actions": [
		{"type": "delete_node", "id": ids[1]},
	]})
	_check(bool(deleted.get("applied", false)), "delete_node applies")
	got = await _tool_json("studio_workshop_get", {"surface": "behavior", "id": _behavior_id})
	_check((got.get("document", {}).get("nodes", []) as Array).size() == before_nodes - 1, "node removed")
	var orphan_edges := 0
	for edge in got.get("document", {}).get("edges", []):
		if str(edge.get("from", "")) == str(ids[1]) or str(edge.get("to", "")) == str(ids[1]):
			orphan_edges += 1
	_check(orphan_edges == 0, "delete cascaded the node's edges")

	# Save + publish: the generated script must land on disk.
	var saved := await _tool_json("studio_workshop_save", {"surface": "behavior", "id": _behavior_id})
	_check(bool(saved.get("saved", false)), "workshop_save writes the behavior")
	var published := await _tool_json("studio_workshop_publish", {"surface": "behavior", "id": _behavior_id})
	_check(bool(published.get("published", false)), "workshop_publish compiles the behavior (got %s)" % str(published))
	var generated_path := _fixture.path_join("assets/studio/generated/behaviors/" + _behavior_id + ".gd")
	_check(FileAccess.file_exists(generated_path), "generated behavior script exists")
	if FileAccess.file_exists(generated_path):
		_check(FileAccess.get_file_as_string(generated_path).contains("extends"), "generated script looks like GDScript")

	_editor._toggle_mcp_server()
	if _editor.mcp_server != null:
		_mcp_token = _editor.mcp_server.token()
	if failures == 0:
		print("PASS MCP behavior workshop sessions (minted ids, connect/ports/replace, cycle refusal, delete cascade, publish writes generated script)")
		quit(0)
	else:
		quit(1)


func _build_fixture() -> void:
	_fixture = ProjectSettings.globalize_path("user://fixture_behaviors")
	_wipe(_fixture)
	DirAccess.make_dir_recursive_absolute(_fixture.path_join("assets/studio/behaviors"))
	DirAccess.make_dir_recursive_absolute(_fixture.path_join("assets/studio/generated/behaviors"))
	var config := FileAccess.open(_fixture.path_join("project.godot"), FileAccess.WRITE)
	config.store_string("config_version=5\n[application]\nconfig/name=\"Forgefall\"\n")
	config.close()
	for name in ["document_store.gd", "asset_document.gd", "voxel_mesh.gd"]:
		_copy_into("res://shared/" + name, _fixture.path_join("studio/shared/" + name))
	for name in ["content_document.gd", "content_runtime.gd", "behavior_document.gd", "behavior_compiler.gd", "behavior_source.gd"]:
		_copy_into("res://" + name, _fixture.path_join("studio/" + name))
	var behavior: Dictionary = BehaviorDoc.create("T3 Behavior")
	_behavior_id = str(behavior["id"])
	Store.write_json(BehaviorDoc.path(_fixture, _behavior_id), behavior)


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
