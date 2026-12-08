extends Node
## mcp_server.gd — Forgefall Studio as a Model Context Protocol (MCP) server.
##
## When enabled from Studio's toolbar, this node serves a minimal Streamable
## HTTP MCP endpoint on 127.0.0.1 (default port 8772) so an external AI agent
## — Muse, Codex, any MCP client, typically running on the user's own
## subscription instead of a metered API key — can see and edit the map that
## is open in the editor, and author library documents (assets, behaviors,
## characters, weapons) through server-side workshop sessions. The agent is
## just another proposal source: map edits flow through ai_proposals.gd
## validation and the editor's undoable _apply(), exactly like AI Assist,
## and workshop edits flow through the matching per-surface validator
## (asset_proposals.gd / behavior_proposals.gd / content_proposals.gd) into
## a session-owned CommandHistory. Nothing outside those validated action
## vocabularies can be applied, and each apply is a single undoable
## command. Library documents can never be deleted through this server,
## and handwritten GDScript is never edited: behavior_source.gd stays a
## human-only surface (behavior publish only writes compiler output).
##
## The server is OFF by default. It binds localhost only and REQUIRES a
## per-run bearer token (printed to the Output panel when it starts and
## shown in the status line). Before the token existed, "localhost only"
## still meant any local process — and any web page using DNS rebinding —
## could drive the editor and execute Godot via OS.execute. Cross-origin
## requests are rejected outright, so a browser page cannot reach it.
## See tools/STUDIO_MCP.md for how to pass the token.
##
## Implementation notes: one request per connection (responses are sent with
## Connection: close). studio_capture_view is asynchronous — it must wait for
## a rendered frame — so a tool handler may return a deferred sentinel and
## the response is completed later via complete_deferred(). Malformed input
## of any kind must produce a clean error, never a crashed editor.

const Proposals = preload("res://ai_proposals.gd")
const Store = preload("res://shared/document_store.gd")
const AssetDoc = preload("res://shared/asset_document.gd")
const BehaviorDoc = preload("res://behavior_document.gd")
const ContentDoc = preload("res://content_document.gd")
const WorkshopSessions = preload("res://workshop_sessions.gd")
const History = preload("res://command_history.gd")
const AssetProposals = preload("res://asset_proposals.gd")
const BehaviorProposals = preload("res://behavior_proposals.gd")
const ContentProposals = preload("res://content_proposals.gd")
const BehaviorCompiler = preload("res://behavior_compiler.gd")

const PROTOCOL_VERSION := "2025-03-26"
const SERVER_NAME := "forgefall-studio"
const SERVER_VERSION := "1.0"
const MAX_BODY_BYTES := 4 * 1024 * 1024
const MAX_HEADER_BYTES := 64 * 1024
const DEFER_TIMEOUT_MSEC := 4000
const CAPTURE_DRAW_WAIT_MSEC := 1500
const CAPTURE_MAX_WIDTH := 1280

var editor = null  # The studio editor (studio.gd). Set by the editor itself.
var _sessions = null  # WorkshopSessions (workshop_sessions.gd), created lazily by the T3 tools.


func _get_sessions() -> RefCounted:
	if _sessions == null:
		_sessions = WorkshopSessions.new()
	return _sessions

var _tcp := TCPServer.new()
var _port := 0
var _token := ""
var _peers: Array = []  # {id, peer, in_buf, out_buf, out_sent, close_after_send, awaiting}
var _deferred := {}  # token -> {peer_id, request_id, deadline}
var _next_peer_id := 1
var _next_token := 1
var _draw_seen := false


func start(port: int) -> Error:
	if is_running():
		return OK
	var error := _tcp.listen(port, "127.0.0.1")
	if error != OK:
		return error
	_port = port
	# Token: a fixed value from FORGEFALL_STUDIO_MCP_TOKEN when the operator
	# supplies one (agent-driven sessions need a token that survives a
	# restart, because the client config is written ahead of time), else a
	# fresh random secret per run (a token captured from an earlier session
	# cannot be replayed).
	var env_token := OS.get_environment("FORGEFALL_STUDIO_MCP_TOKEN").strip_edges()
	if env_token.length() >= 16:
		_token = env_token
	else:
		var crypto := Crypto.new()
		_token = crypto.generate_random_bytes(16).hex_encode()
	print("FORGEFALL Studio MCP: listening on http://127.0.0.1:%d/mcp" % port)
	print("FORGEFALL Studio MCP: bearer token this session = %s" % _token)
	set_process(true)
	return OK


func stop() -> void:
	for entry in _peers:
		(entry["peer"] as StreamPeerTCP).disconnect_from_host()
	_peers.clear()
	_deferred.clear()
	if _tcp.is_listening():
		_tcp.stop()
	_port = 0
	_token = ""


## The per-run bearer token. Empty while the server is stopped.
func token() -> String:
	return _token


func is_running() -> bool:
	return _tcp.is_listening()


func port() -> int:
	return _port


# ---------------------------------------------------------------------------
# Connection pump
# ---------------------------------------------------------------------------

func _process(_delta: float) -> void:
	if not _tcp.is_listening():
		return
	while _tcp.is_connection_available():
		var peer := _tcp.take_connection()
		if peer != null:
			_peers.append({
				"id": _next_peer_id, "peer": peer,
				"in_buf": PackedByteArray(), "out_buf": PackedByteArray(),
				"out_sent": 0, "close_after_send": false, "awaiting": false,
			})
			_next_peer_id += 1
	_fail_expired_deferred()
	for i in range(_peers.size() - 1, -1, -1):
		var entry: Dictionary = _peers[i]
		var peer := entry["peer"] as StreamPeerTCP
		peer.poll()
		var status := peer.get_status()
		if status == StreamPeerTCP.STATUS_NONE or status == StreamPeerTCP.STATUS_ERROR:
			_peers.remove_at(i)
			continue
		if status == StreamPeerTCP.STATUS_CONNECTED:
			if not bool(entry["awaiting"]) and not bool(entry["close_after_send"]):
				_read_peer(entry)
			_flush_peer(entry)
			if bool(entry["close_after_send"]) and int(entry["out_sent"]) >= (entry["out_buf"] as PackedByteArray).size():
				peer.disconnect_from_host()
				_peers.remove_at(i)


func _read_peer(entry: Dictionary) -> void:
	var peer := entry["peer"] as StreamPeerTCP
	var available := peer.get_available_bytes()
	if available > 0:
		var chunk := peer.get_data(mini(available, 65536))
		if chunk[0] == OK:
			var buffer: PackedByteArray = entry["in_buf"]
			buffer.append_array(chunk[1])
			entry["in_buf"] = buffer
	_try_dispatch(entry)


func _flush_peer(entry: Dictionary) -> void:
	var peer := entry["peer"] as StreamPeerTCP
	var out: PackedByteArray = entry["out_buf"]
	var sent := int(entry["out_sent"])
	while sent < out.size():
		var result := peer.put_partial_data(out.slice(sent))
		if result[0] != OK or int(result[1]) <= 0:
			break
		sent += int(result[1])
	entry["out_sent"] = sent


func _queue_response(entry: Dictionary, status_code: int, content_type: String, body: PackedByteArray) -> void:
	var reason: String = {200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 405: "Method Not Allowed", 413: "Payload Too Large", 500: "Internal Server Error"}.get(status_code, "OK")
	var head := "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % [status_code, reason, content_type, body.size()]
	var out: PackedByteArray = entry["out_buf"]
	out.append_array(head.to_utf8_buffer())
	out.append_array(body)
	entry["out_buf"] = out
	entry["close_after_send"] = true


# ---------------------------------------------------------------------------
# HTTP layer
# ---------------------------------------------------------------------------

func _find_header_end(buffer: PackedByteArray) -> int:
	if buffer.size() < 4:
		return -1
	for i in range(buffer.size() - 3):
		if buffer[i] == 13 and buffer[i + 1] == 10 and buffer[i + 2] == 13 and buffer[i + 3] == 10:
			return i + 4
	return -1


## True when `presented` carries this run's bearer token. Compared in
## constant time so a local attacker cannot byte-probe the token.
func _authorized(presented: String) -> bool:
	if _token.is_empty():
		return false
	var expected := "Bearer " + _token
	if presented.length() != expected.length():
		return false
	var diff := 0
	for i in presented.length():
		diff |= presented.unicode_at(i) ^ expected.unicode_at(i)
	return diff == 0


## Only the editor's own localhost origins are acceptable. A bare prefix
## test would accept "http://127.0.0.1.evil.example", so the character after
## the host must be a port separator, a path separator, or the end.
func _is_local_origin(origin: String) -> bool:
	var o := origin.to_lower().strip_edges()
	for prefix in ["http://127.0.0.1", "https://127.0.0.1",
			"http://localhost", "https://localhost"]:
		if o.begins_with(prefix):
			var rest := o.substr(prefix.length())
			return rest.is_empty() or rest.begins_with(":") or rest.begins_with("/")
	return false


## Value of `name` in a URL query string ("" when absent).
func _query_param(path: String, name: String) -> String:
	var q := path.find("?")
	if q < 0:
		return ""
	for pair in path.substr(q + 1).split("&"):
		var eq := pair.find("=")
		if eq > 0 and pair.substr(0, eq) == name:
			return pair.substr(eq + 1).uri_decode()
	return ""


func _try_dispatch(entry: Dictionary) -> void:
	var buffer: PackedByteArray = entry["in_buf"]
	var header_end := _find_header_end(buffer)
	if header_end < 0:
		if buffer.size() > MAX_HEADER_BYTES:
			_queue_response(entry, 400, "application/json", JSON.stringify({"error": "Request headers too large."}).to_utf8_buffer())
		return
	var head_text := buffer.slice(0, header_end).get_string_from_utf8()
	var lines := head_text.split("\r\n")
	if lines.is_empty():
		_queue_response(entry, 400, "application/json", JSON.stringify({"error": "Malformed request."}).to_utf8_buffer())
		return
	var request_parts := lines[0].split(" ")
	if request_parts.size() < 2:
		_queue_response(entry, 400, "application/json", JSON.stringify({"error": "Malformed request line."}).to_utf8_buffer())
		return
	var method := request_parts[0].to_upper()
	# Parse every header once (lowercased names) so auth can inspect them.
	var headers := {}
	for i in range(1, lines.size()):
		var colon := lines[i].find(":")
		if colon > 0:
			var key := lines[i].substr(0, colon).strip_edges().to_lower()
			if not key.is_empty():
				headers[key] = lines[i].substr(colon + 1).strip_edges()
	var content_length := int(str(headers.get("content-length", "0")).strip_edges())
	# --- AUTH GATE -------------------------------------------------------
	# A browser page (or any local process) can reach 127.0.0.1. Reject
	# cross-origin requests outright, then require the per-run bearer
	# token from either the Authorization header or a `?token=` query
	# parameter (some MCP clients can only configure a URL).
	var origin := str(headers.get("origin", ""))
	if not origin.is_empty() and not _is_local_origin(origin):
		_queue_response(entry, 403, "application/json",
			JSON.stringify({"error": "Cross-origin requests are not allowed."}).to_utf8_buffer())
		return
	var presented := str(headers.get("authorization", ""))
	if presented.is_empty() and request_parts.size() >= 2:
		presented = "Bearer " + _query_param(str(request_parts[1]), "token")
	if not _authorized(presented):
		_queue_response(entry, 401, "application/json",
			JSON.stringify({"error": "Unauthorized: send 'Authorization: Bearer <MCP token>'."}).to_utf8_buffer())
		return
	if method == "GET":
		entry["in_buf"] = PackedByteArray()
		_queue_response(entry, 200, "application/json", JSON.stringify({
			"name": SERVER_NAME, "version": SERVER_VERSION, "running": true,
			"port": _port, "protocol": "mcp", "endpoint": "/mcp",
		}).to_utf8_buffer())
		return
	if method != "POST":
		_queue_response(entry, 405, "application/json", JSON.stringify({"error": "Method not allowed."}).to_utf8_buffer())
		return
	if content_length > MAX_BODY_BYTES:
		_queue_response(entry, 413, "application/json", JSON.stringify({"error": "Request body too large."}).to_utf8_buffer())
		return
	if buffer.size() - header_end < content_length:
		return  # Body still arriving; wait for more data.
	var body := buffer.slice(header_end, header_end + content_length)
	entry["in_buf"] = PackedByteArray()
	var outcome := _handle_rpc_body(body, int(entry["id"]))
	match str(outcome.get("kind", "respond")):
		"accepted":
			_queue_response(entry, 202, "application/json", PackedByteArray())
		"deferred":
			entry["awaiting"] = true
		_:
			_queue_response(entry, 200, "application/json", JSON.stringify(outcome.get("payload", {})).to_utf8_buffer())


# ---------------------------------------------------------------------------
# JSON-RPC layer
# ---------------------------------------------------------------------------

func _rpc_result(id: Variant, result: Dictionary) -> Dictionary:
	return {"jsonrpc": "2.0", "id": id, "result": result}


func _rpc_error(id: Variant, code: int, message: String) -> Dictionary:
	return {"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}}


func _handle_rpc_body(body: PackedByteArray, peer_id: int) -> Dictionary:
	var parsed: Variant = JSON.parse_string(body.get_string_from_utf8())
	if parsed == null or not (parsed is Dictionary or parsed is Array):
		return {"kind": "respond", "payload": _rpc_error(null, -32700, "Parse error")}
	if parsed is Array:
		if (parsed as Array).is_empty():
			return {"kind": "respond", "payload": _rpc_error(null, -32600, "Invalid Request: empty batch")}
		var responses: Array = []
		for item in parsed:
			var outcome := _handle_single(item, peer_id)
			if str(outcome.get("kind", "")) == "deferred":
				# Deferred capture inside a batch is not supported; answer
				# that element with a tool error instead of hanging the batch.
				var token := int(outcome.get("token", -1))
				if _deferred.has(token):
					_deferred.erase(token)
				responses.append(_rpc_result(outcome.get("request_id"), _error_result("studio_capture_view is not available in batch requests.")))
			elif outcome.has("payload"):
				responses.append(outcome["payload"])
		if responses.is_empty():
			return {"kind": "accepted"}
		return {"kind": "respond", "payload": responses}
	return _handle_single(parsed, peer_id)


func _handle_single(message: Variant, peer_id: int) -> Dictionary:
	if not message is Dictionary:
		return {"kind": "respond", "payload": _rpc_error(null, -32600, "Invalid Request")}
	var has_id: bool = message.has("id")
	var id: Variant = message.get("id")
	var method := str(message.get("method", ""))
	match method:
		"initialize":
			return {"kind": "respond", "payload": _rpc_result(id, {
				"protocolVersion": PROTOCOL_VERSION,
				"capabilities": {"tools": {}},
				"serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
			})}
		"ping":
			if has_id:
				return {"kind": "respond", "payload": _rpc_result(id, {})}
			return {"kind": "accepted"}
		"tools/list":
			if has_id:
				return {"kind": "respond", "payload": _rpc_result(id, {"tools": _tool_definitions()})}
			return {"kind": "accepted"}
		"tools/call":
			if not has_id:
				return {"kind": "accepted"}
			return _call_tool(message.get("params", {}), id, peer_id)
		_:
			if not has_id:
				return {"kind": "accepted"}
			return {"kind": "respond", "payload": _rpc_error(id, -32601, "Method not found: " + method)}


# ---------------------------------------------------------------------------
# Tools
# ---------------------------------------------------------------------------

func _tool_definitions() -> Array:
	var no_args := {"type": "object", "properties": {}}
	return [
		{"name": "studio_get_state", "description": "Report the Studio editor state: whether a project is open, the current map's name/id, instance count, selected instance id, and gizmo mode.", "inputSchema": no_args},
		{"name": "studio_list_instances", "description": "List every instance in the open map with its id, name, kind, color, position, and size. Use these ids with studio_apply_actions.", "inputSchema": no_args},
		{"name": "studio_get_map", "description": "Return the full open map document as JSON.", "inputSchema": no_args},
		{"name": "studio_apply_actions", "description": "Apply validated map-editing actions to the open map as one undoable Studio command. Allowed action types: add_block {name, position, size?, color?}, add_asset {asset_id, name?, position, scale?, rotation?}, add_marker {name?, position, marker_type, character_id?}, add_light {name?, position}, add_volume {name?, position, size?, volume_type?}, add_navigation {name?, position, size?}, move_instance {id, position}, recolor_instance {id, color} (blocks only), rename_instance {id, name}, delete_instance {id}, duplicate_instance {id, new_name?, position?}, resize_instance {id, size} (for assets this writes scale), rotate_instance {id, rotation}, set_marker_type {id, marker_type, character_id?}, set_volume_type {id, volume_type}, assign_behavior {id, behavior_id} (empty string clears), set_group {ids, group_id} (empty string ungroups). Positions/sizes snap to 0.125; colors are #RRGGBB; rotation is degrees. The result includes created_ids: the instance ids minted by add/duplicate actions, in order.", "inputSchema": {"type": "object", "properties": {"actions": {"type": "array", "description": "Between 1 and 32 action objects."}, "label": {"type": "string", "description": "Undo label for this edit."}}, "required": ["actions"]}},
		{"name": "studio_capture_view", "description": "Capture Studio's 3D viewport as a PNG image so you can see the map you are editing.", "inputSchema": no_args},
		{"name": "studio_save", "description": "Save the open map through Studio's normal save path.", "inputSchema": no_args},
		{"name": "studio_get_selection", "description": "Report the editor's current selection: the selected instance id and its full instance record (including fields studio_list_instances omits, such as asset_id, marker_type, group_id, behavior_id, scale), or null when nothing is selected.", "inputSchema": no_args},
		{"name": "studio_get_instance", "description": "Return the full record of one instance in the open map by id.", "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]}},
		{"name": "studio_select", "description": "Set the editor's selection to an instance id (empty string or null clears it). Selection is editor state, not a document edit; it is not undoable.", "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]}},
		{"name": "studio_undo", "description": "Undo the last edit to the open map. Reports changed=false when there was nothing to undo or the history chain no longer matches the document (in that case stop relying on undo for this map).", "inputSchema": no_args},
		{"name": "studio_redo", "description": "Redo the next undone edit to the open map. Reports changed=false when there was nothing to redo or the history chain no longer matches the document.", "inputSchema": no_args},
		{"name": "studio_list_catalog", "description": "List the open project's source library (not generated output): maps, assets, behaviors, characters, and weapons with their ids and names. Files that fail their document validation are reported by name in 'skipped' instead of being listed. Optional 'kind' filters to one of: maps, assets, behaviors, characters, weapons.", "inputSchema": {"type": "object", "properties": {"kind": {"type": "string"}}}},
		{"name": "studio_capture_at", "description": "Capture the 3D viewport from a chosen camera pose so you can inspect a specific area. 'focus' is a world position [x, y, z] (required). 'yaw' and 'pitch' are in DEGREES, 'distance' in metres; omitted values keep the current camera's. 'restore' (default true) returns the camera to its previous pose after the capture. Returns a PNG image.", "inputSchema": {"type": "object", "properties": {"focus": {"type": "array", "items": {"type": "number"}, "minItems": 3, "maxItems": 3}, "yaw": {"type": "number"}, "pitch": {"type": "number"}, "distance": {"type": "number"}, "restore": {"type": "boolean"}}, "required": ["focus"]}},
		{"name": "studio_publish_map", "description": "Publish the open map: saves it first, then runs the same generator the Publish button runs, writing the native scene and catalog entry under assets/studio/generated/. Fails if the map cannot be saved cleanly.", "inputSchema": no_args},
		{"name": "studio_open_map", "description": "Open a saved map from the project's library by id (see studio_list_catalog). Replaces the currently open map; the editor's autosave protects unsaved work the same way it does when a person opens a map.", "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]}},
		{"name": "studio_new_map", "description": "Create a new empty map with the given name and make it the open map. The map exists only in the editor until studio_save is called.", "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]}},
		{"name": "studio_workshop_open", "description": "Open a server-side editing session on a library document. 'surface' is one of: asset, behavior, character, weapon. Sessions are independent of the editor's open map; each has its own undo history. The result warns if the matching workshop window is open on the same document in the editor (edits can then overwrite each other on save). There is no way to delete a library document.", "inputSchema": {"type": "object", "properties": {"surface": {"type": "string"}, "id": {"type": "string"}}, "required": ["surface", "id"]}},
		{"name": "studio_workshop_get", "description": "Return the session's current document in full, with its undo state and whether it has unsaved changes.", "inputSchema": {"type": "object", "properties": {"surface": {"type": "string"}, "id": {"type": "string"}}, "required": ["surface", "id"]}},
		{"name": "studio_workshop_apply", "description": "Apply validated editing actions to an open workshop session as one undoable command; any invalid action refuses the whole batch. Asset actions: set_voxel {x,y,z,material,layer?}, erase_voxel {x,y,z}, set_voxels {voxels:[{x,y,z,material,layer?}]}, stamp {center, shape: Box|Sphere|Cylinder, radius 0-8, material, layer?, erase?}, flood_fill {x,y,z,material}, smooth {center, radius, material, layer?}, deform {center, radius, offset, layer?}, deform_brush {center, radius, direction, strength, layer?}, set_palette_color {index, color}, add_palette_color {color}, rename_asset {name}, set_pivot {pivot}, add_layer {name?}, rename_layer {layer, name}, move_layer {layer, to_index}, merge_layer {layer}, set_layer_visible {layer, visible}, set_layer_collision {layer, collision}, set_collision_mode {mode: static|none|custom}, add_collision_box {box:[minx,miny,minz,sx,sy,sz]}, set_collision_box {index, box}, delete_collision_box {index}, add_attachment {name, bone?, position?, rotation?, item_asset_id?}, update_attachment {index, ...}, delete_attachment {index}, set_animation {name, keys: [{time, position}]} (name is an identifier; 2-64 keys, times increasing within 120s). Coordinates are integers within ±256; colors are #RRGGBB. Behavior actions: add_node {node_type, properties?, position?} (ids are server-minted and returned in created_ids), delete_node {id} (cascades its edges), set_node_properties {id, properties} (full replace), move_node {id, position}, connect {from, to, port?} (port \"true\"/\"false\" required from condition nodes; replaces the existing flow on that output), disconnect {from, port?}, rename_behavior {name}. Node types: ready, interact, timer, wait, toggle_visible, play_animation, area_damage, emit_event, condition. Character/weapon actions: set_fields {fields} — character fields: name, asset_id, weapon_id, health, auto_fire, sight_range, move_speed, stride_length, swing_degrees; weapon fields: name, asset_id, damage, range, cooldown, magazine, muzzle. asset_id/weapon_id must be empty or name an existing library document; id/kind/version are never editable and unknown fields are refused. Characters also take upsert_part {part: {name, parent, position, size, color, limb?}} (keyed on name; part names are identifiers) and delete_part {name} (refused while another part names it as parent).", "inputSchema": {"type": "object", "properties": {"surface": {"type": "string"}, "id": {"type": "string"}, "actions": {"type": "array", "description": "Between 1 and 32 action objects."}, "label": {"type": "string"}}, "required": ["surface", "id", "actions"]}},
		{"name": "studio_workshop_undo", "description": "Undo the last edit in a workshop session. Reports changed=false when there was nothing to undo or the history chain no longer matches the document.", "inputSchema": {"type": "object", "properties": {"surface": {"type": "string"}, "id": {"type": "string"}}, "required": ["surface", "id"]}},
		{"name": "studio_workshop_redo", "description": "Redo the next undone edit in a workshop session. Reports changed=false when there was nothing to redo or the history chain no longer matches the document.", "inputSchema": {"type": "object", "properties": {"surface": {"type": "string"}, "id": {"type": "string"}}, "required": ["surface", "id"]}},
		{"name": "studio_workshop_save", "description": "Save a workshop session's document to the library. Refuses if the file changed on disk since the session opened (the same guard the human workshops apply).", "inputSchema": {"type": "object", "properties": {"surface": {"type": "string"}, "id": {"type": "string"}}, "required": ["surface", "id"]}},
		{"name": "studio_workshop_close", "description": "Close a workshop session. Refuses while the session has unsaved changes unless force=true discards them.", "inputSchema": {"type": "object", "properties": {"surface": {"type": "string"}, "id": {"type": "string"}, "force": {"type": "boolean"}}, "required": ["surface", "id"]}},
		{"name": "studio_workshop_create", "description": "Create a new library document (asset, behavior, character, or weapon) with the given name, write it to the library, and open a session on it. Returns the new document's id.", "inputSchema": {"type": "object", "properties": {"surface": {"type": "string"}, "name": {"type": "string"}}, "required": ["surface", "name"]}},
		{"name": "studio_workshop_publish", "description": "Publish a session's document: saves it first (with the changed-on-disk refusal), then generates its runtime form. Assets run the project generator (native scene + catalog entry). Behaviors compile to a generated GDScript file in the project — publishing a behavior writes that generated script. Characters and weapons run the content generator (publish the asset/weapon a character depends on first).", "inputSchema": {"type": "object", "properties": {"surface": {"type": "string"}, "id": {"type": "string"}}, "required": ["surface", "id"]}},
	]


func _text_result(text: String) -> Dictionary:
	return {"content": [{"type": "text", "text": text}], "isError": false}


func _error_result(message: String) -> Dictionary:
	return {"content": [{"type": "text", "text": message}], "isError": true}


func _respond_result(id: Variant, result: Dictionary) -> Dictionary:
	return {"kind": "respond", "payload": _rpc_result(id, result)}


func _call_tool(params: Variant, id: Variant, peer_id: int) -> Dictionary:
	if not params is Dictionary:
		return _respond_result(id, _error_result("tools/call params must be an object."))
	var tool_name := str(params.get("name", ""))
	var arguments: Variant = params.get("arguments", {})
	if not arguments is Dictionary:
		arguments = {}
	match tool_name:
		"studio_get_state":
			return _respond_result(id, _tool_get_state())
		"studio_list_instances":
			return _respond_result(id, _tool_list_instances())
		"studio_get_map":
			return _respond_result(id, _tool_get_map())
		"studio_apply_actions":
			return _respond_result(id, _tool_apply_actions(arguments))
		"studio_save":
			return _respond_result(id, _tool_save())
		"studio_get_selection":
			return _respond_result(id, _tool_get_selection())
		"studio_get_instance":
			return _respond_result(id, _tool_get_instance(arguments))
		"studio_select":
			return _respond_result(id, _tool_select(arguments))
		"studio_undo":
			return _respond_result(id, _tool_undo_redo(false))
		"studio_redo":
			return _respond_result(id, _tool_undo_redo(true))
		"studio_list_catalog":
			return _respond_result(id, _tool_list_catalog(arguments))
		"studio_capture_at":
			return _tool_capture_at(id, arguments, peer_id)
		"studio_publish_map":
			return _respond_result(id, _tool_publish_map())
		"studio_open_map":
			return _respond_result(id, _tool_open_map(arguments))
		"studio_new_map":
			return _respond_result(id, _tool_new_map(arguments))
		"studio_workshop_open":
			return _respond_result(id, _tool_workshop_open(arguments))
		"studio_workshop_get":
			return _respond_result(id, _tool_workshop_get(arguments))
		"studio_workshop_apply":
			return _respond_result(id, _tool_workshop_apply(arguments))
		"studio_workshop_undo":
			return _respond_result(id, _tool_workshop_step(arguments, false))
		"studio_workshop_redo":
			return _respond_result(id, _tool_workshop_step(arguments, true))
		"studio_workshop_save":
			return _respond_result(id, _tool_workshop_save(arguments))
		"studio_workshop_close":
			return _respond_result(id, _tool_workshop_close(arguments))
		"studio_workshop_create":
			return _respond_result(id, _tool_workshop_create(arguments))
		"studio_workshop_publish":
			return _respond_result(id, _tool_workshop_publish(arguments))
		"studio_capture_view":
			var token := _next_token
			_next_token += 1
			_deferred[token] = {"peer_id": peer_id, "request_id": id, "deadline": Time.get_ticks_msec() + DEFER_TIMEOUT_MSEC}
			_begin_capture(token)
			return {"kind": "deferred", "token": token, "request_id": id}
		_:
			return _respond_result(id, _error_result("Unknown tool: " + tool_name))


func _editor_ready() -> bool:
	return editor != null and is_instance_valid(editor)


func _tool_get_state() -> Dictionary:
	var data := {
		"project_open": false, "project_path": "", "map_name": "", "map_id": "",
		"instance_count": 0, "selected_id": "", "gizmo_mode": "",
		"can_undo": false, "can_redo": false, "undo_label": "", "redo_label": "",
		"workshop_sessions": [],
	}
	if _editor_ready():
		var doc: Dictionary = editor.map_doc
		data["project_open"] = editor.project_path != ""
		data["project_path"] = editor.project_path
		data["map_name"] = str(doc.get("name", ""))
		data["map_id"] = str(doc.get("id", ""))
		data["instance_count"] = (doc.get("instances", []) as Array).size() if not doc.is_empty() else 0
		data["selected_id"] = editor.selected_id
		data["gizmo_mode"] = editor.gizmo_mode
		data["can_undo"] = editor.history.can_undo()
		data["can_redo"] = editor.history.can_redo()
		data["undo_label"] = editor.history.undo_label()
		data["redo_label"] = editor.history.redo_label()
		data["workshop_sessions"] = _get_sessions().state_list()
	return _text_result(JSON.stringify(data))


func _tool_list_instances() -> Dictionary:
	var instances: Array = []
	if _editor_ready():
		for item in editor.map_doc.get("instances", []):
			if not item is Dictionary:
				continue
			var entry := {
				"id": str(item.get("id", "")),
				"name": str(item.get("name", "")),
				"kind": str(item.get("kind", "")),
				"color": str(item.get("color", "")),
				"position": item.get("position", []),
				"size": item.get("size", []),
			}
			if item.has("rotation"):
				entry["rotation"] = item["rotation"]
			instances.append(entry)
	return _text_result(JSON.stringify({"instances": instances}))


func _tool_get_map() -> Dictionary:
	if not _editor_ready() or editor.map_doc.is_empty():
		return _error_result("No map is open in Studio.")
	return _text_result(JSON.stringify(editor.map_doc))


func _tool_apply_actions(arguments: Dictionary) -> Dictionary:
	if not _editor_ready() or editor.map_doc.is_empty():
		return _error_result("No map is open in Studio.")
	var actions: Variant = arguments.get("actions")
	if not actions is Array:
		return _error_result("Argument 'actions' must be an array of action objects.")
	var label := "MCP edit"
	if arguments.get("label") is String and str(arguments["label"]).strip_edges() != "":
		label = str(arguments["label"])
	var result: Dictionary = Proposals.parse_response(JSON.stringify({"actions": actions}), editor.map_doc, {"project_path": str(editor.project_path)})
	if str(result.get("error", "")) != "":
		return _error_result(str(result["error"]))
	editor._apply(label, result["document"])
	# If the batch deleted the instance the editor had selected, the
	# selection would dangle (the manual Delete clears it before applying).
	if str(editor.selected_id) != "":
		var selection_alive := false
		for item in editor.map_doc.get("instances", []):
			if item is Dictionary and str(item.get("id", "")) == str(editor.selected_id):
				selection_alive = true
				break
		if not selection_alive:
			editor.selected_id = ""
			editor._refresh()
	return _text_result(JSON.stringify({
		"applied": true,
		"summary": str(result.get("summary", "")),
		"instance_count": (editor.map_doc.get("instances", []) as Array).size(),
		"created_ids": result.get("created_ids", []),
	}))


func _tool_save() -> Dictionary:
	if not _editor_ready() or editor.map_doc.is_empty():
		return _error_result("No map is open in Studio.")
	var saved: bool = editor._save()
	return _text_result(JSON.stringify({"saved": saved}))


func _find_map_instance(id: String) -> Dictionary:
	if not _editor_ready():
		return {}
	for item in editor.map_doc.get("instances", []):
		if item is Dictionary and str(item.get("id", "")) == id:
			return item
	return {}


func _tool_get_selection() -> Dictionary:
	if not _editor_ready() or editor.map_doc.is_empty():
		return _error_result("No map is open in Studio.")
	var selected: Variant = null
	if str(editor.selected_id) != "":
		var found := _find_map_instance(str(editor.selected_id))
		if not found.is_empty():
			selected = found
	return _text_result(JSON.stringify({"selected_id": str(editor.selected_id), "instance": selected}))


func _tool_get_instance(arguments: Dictionary) -> Dictionary:
	if not _editor_ready() or editor.map_doc.is_empty():
		return _error_result("No map is open in Studio.")
	var id := str(arguments.get("id", ""))
	var found := _find_map_instance(id)
	if found.is_empty():
		return _error_result("Unknown instance ID: " + id)
	return _text_result(JSON.stringify({"instance": found}))


func _tool_select(arguments: Dictionary) -> Dictionary:
	if not _editor_ready() or editor.map_doc.is_empty():
		return _error_result("No map is open in Studio.")
	var raw: Variant = arguments.get("id", "")
	var id := "" if raw == null else str(raw)
	if id != "" and _find_map_instance(id).is_empty():
		return _error_result("Unknown instance ID: " + id)
	editor.selected_id = id
	editor._refresh()
	return _text_result(JSON.stringify({"selected_id": id}))


func _tool_undo_redo(redo: bool) -> Dictionary:
	if not _editor_ready() or editor.map_doc.is_empty():
		return _error_result("No map is open in Studio.")
	var before := JSON.stringify(editor.map_doc)
	if redo:
		editor._redo()
	else:
		editor._undo()
	var changed := JSON.stringify(editor.map_doc) != before
	var data := {
		"changed": changed,
		"instance_count": (editor.map_doc.get("instances", []) as Array).size(),
		"can_undo": editor.history.can_undo(),
		"can_redo": editor.history.can_redo(),
		"undo_label": editor.history.undo_label(),
		"redo_label": editor.history.redo_label(),
	}
	if not changed:
		# CommandHistory silently no-ops when its chain no longer matches
		# the document; report that honestly instead of claiming success.
		data["note"] = "The document did not change: there was nothing to %s, or the history chain no longer matches this document (it was edited outside the undo history). Do not rely on undo/redo for this map." % ("redo" if redo else "undo")
	return _text_result(JSON.stringify(data))


func _tool_list_catalog(arguments: Dictionary) -> Dictionary:
	if not _editor_ready() or str(editor.project_path) == "":
		return _error_result("No project is open in Studio.")
	var kind_filter := str(arguments.get("kind", ""))
	var kinds := ["maps", "assets", "behaviors", "characters", "weapons"]
	if kind_filter != "" and not kinds.has(kind_filter):
		return _error_result("Unknown catalog kind: " + kind_filter)
	var base := str(editor.project_path).path_join("assets/studio")
	var skipped: Array = []
	var data := {}
	for kind in kinds:
		if kind_filter != "" and kind != kind_filter:
			continue
		data[kind] = _scan_catalog(base.path_join(kind), kind, skipped)
	data["skipped"] = skipped
	return _text_result(JSON.stringify(data))


func _scan_catalog(directory: String, kind: String, skipped: Array) -> Array:
	var entries: Array = []
	if not DirAccess.dir_exists_absolute(directory):
		return entries
	var files := DirAccess.get_files_at(directory)
	files.sort()
	for file_name in files:
		if not str(file_name).ends_with(".json"):
			continue
		var doc := Store.read_json(directory.path_join(str(file_name)))
		var problem := ""
		var entry := {}
		match kind:
			"maps":
				problem = Store.validate_map(doc)
				if problem == "":
					entry = {"id": str(doc.get("id", "")), "name": str(doc.get("name", "")), "instance_count": (doc.get("instances", []) as Array).size()}
			"assets":
				problem = AssetDoc.validate(doc)
				if problem == "":
					entry = {"id": str(doc.get("id", "")), "name": str(doc.get("name", "")), "voxel_count": (doc.get("voxels", []) as Array).size()}
			"behaviors":
				problem = BehaviorDoc.validate(doc)
				if problem == "":
					entry = {"id": str(doc.get("id", "")), "name": str(doc.get("name", "")), "node_count": (doc.get("nodes", []) as Array).size()}
			"characters", "weapons":
				problem = ContentDoc.validate(doc)
				if problem == "" and str(doc.get("kind", "")) != kind.trim_suffix("s"):
					problem = "Document kind does not match its folder."
				if problem == "":
					entry = {"id": str(doc.get("id", "")), "name": str(doc.get("name", ""))}
		if problem != "" or entry.is_empty():
			skipped.append(str(file_name))
		else:
			entries.append(entry)
	return entries


# ---------------------------------------------------------------------------
# Workshop sessions (T3)
# ---------------------------------------------------------------------------

func _workshop_surface_id(arguments: Dictionary) -> Dictionary:
	var surface := str(arguments.get("surface", ""))
	var doc_id := str(arguments.get("id", ""))
	if not WorkshopSessions.is_surface(surface):
		return {"error": "Unknown workshop surface: " + surface + " (expected asset, behavior, character, or weapon)."}
	if not WorkshopSessions.valid_id(doc_id):
		return {"error": "Invalid document id: " + doc_id}
	return {"surface": surface, "id": doc_id}


func _require_workshop_session(arguments: Dictionary) -> Dictionary:
	if not _editor_ready() or str(editor.project_path) == "":
		return {"error": "No project is open in Studio."}
	var parsed := _workshop_surface_id(arguments)
	if parsed.has("error"):
		return parsed
	var session: Dictionary = _get_sessions().get_session(str(parsed["surface"]), str(parsed["id"]))
	if session.is_empty():
		return {"error": "No open session for %s '%s'; call studio_workshop_open first." % [parsed["surface"], parsed["id"]]}
	parsed["session"] = session
	return parsed


func _tool_workshop_open(arguments: Dictionary) -> Dictionary:
	if not _editor_ready() or str(editor.project_path) == "":
		return _error_result("No project is open in Studio.")
	var parsed := _workshop_surface_id(arguments)
	if parsed.has("error"):
		return _error_result(str(parsed["error"]))
	var outcome: Dictionary = _get_sessions().open_session(str(editor.project_path), str(parsed["surface"]), str(parsed["id"]), editor)
	if not bool(outcome.get("ok", false)):
		return _error_result(str(outcome.get("error", "Could not open the session.")))
	var session: Dictionary = outcome["session"]
	var data := {
		"surface": parsed["surface"], "id": parsed["id"],
		"name": str(session["document"].get("name", "")),
		"already_open": bool(outcome.get("already_open", false)),
		"unsaved": _get_sessions().is_unsaved(session),
	}
	if str(outcome.get("warning", "")) != "":
		data["warning"] = str(outcome["warning"])
	return _text_result(JSON.stringify(data))


func _tool_workshop_get(arguments: Dictionary) -> Dictionary:
	var parsed := _require_workshop_session(arguments)
	if parsed.has("error"):
		return _error_result(str(parsed["error"]))
	var session: Dictionary = parsed["session"]
	var history: RefCounted = session["history"]
	return _text_result(JSON.stringify({
		"surface": parsed["surface"], "id": parsed["id"],
		"document": session["document"],
		"can_undo": history.can_undo(), "can_redo": history.can_redo(),
		"undo_label": history.undo_label(), "redo_label": history.redo_label(),
		"unsaved": _get_sessions().is_unsaved(session),
	}))


func _tool_workshop_apply(arguments: Dictionary) -> Dictionary:
	var parsed := _require_workshop_session(arguments)
	if parsed.has("error"):
		return _error_result(str(parsed["error"]))
	var session: Dictionary = parsed["session"]
	var surface := str(parsed["surface"])
	var actions: Variant = arguments.get("actions")
	if not actions is Array:
		return _error_result("studio_workshop_apply needs an actions array.")
	var label := str(arguments.get("label", "MCP edit")).strip_edges()
	if label == "" or label.length() > 80:
		return _error_result("Label must be 1-80 characters.")
	var raw := JSON.stringify({"actions": actions})
	var proposal: Dictionary
	match surface:
		"asset":
			proposal = AssetProposals.parse_response(raw, session["document"], {"project_path": str(editor.project_path)})
		"behavior":
			proposal = BehaviorProposals.parse_response(raw, session["document"], {"project_path": str(editor.project_path)})
		"character", "weapon":
			proposal = ContentProposals.parse_response(raw, session["document"], {"project_path": str(editor.project_path)})
		_:
			return _error_result("Workshop apply for surface '" + surface + "' is not available yet.")
	if proposal.has("error"):
		return _error_result(str(proposal["error"]))
	var before_text := JSON.stringify(History._canonical(session["document"]))
	var outcome: Dictionary = _get_sessions().apply_edit(str(editor.project_path), session, label, proposal["document"])
	if not bool(outcome.get("changed", false)) and JSON.stringify(History._canonical(proposal["document"])) != before_text:
		return _error_result("The edit was refused: the session's history chain no longer matches its document. Close and reopen the session.")
	var data := {
		"applied": true, "changed": bool(outcome.get("changed", false)),
		"summary": str(proposal.get("summary", "")),
		"can_undo": session["history"].can_undo(), "can_redo": session["history"].can_redo(),
	}
	if proposal.has("created_ids"):
		data["created_ids"] = proposal["created_ids"]
	return _text_result(JSON.stringify(data))


func _tool_workshop_step(arguments: Dictionary, is_redo: bool) -> Dictionary:
	var parsed := _require_workshop_session(arguments)
	if parsed.has("error"):
		return _error_result(str(parsed["error"]))
	var session: Dictionary = parsed["session"]
	var outcome: Dictionary = _get_sessions().redo(str(editor.project_path), session) if is_redo else _get_sessions().undo(str(editor.project_path), session)
	var data := {
		"changed": bool(outcome.get("changed", false)),
		"can_undo": bool(outcome.get("can_undo", false)), "can_redo": bool(outcome.get("can_redo", false)),
		"undo_label": str(outcome.get("undo_label", "")), "redo_label": str(outcome.get("redo_label", "")),
	}
	if not bool(outcome.get("changed", false)):
		data["note"] = "The document did not change: there was nothing to %s, or the history chain no longer matches this document. Do not rely on undo/redo for this session." % ("redo" if is_redo else "undo")
	return _text_result(JSON.stringify(data))


func _tool_workshop_save(arguments: Dictionary) -> Dictionary:
	var parsed := _require_workshop_session(arguments)
	if parsed.has("error"):
		return _error_result(str(parsed["error"]))
	var outcome: Dictionary = _get_sessions().save_session(str(editor.project_path), parsed["session"])
	if not bool(outcome.get("ok", false)):
		return _error_result(str(outcome.get("error", "Save failed.")))
	return _text_result(JSON.stringify({"saved": true, "surface": parsed["surface"], "id": parsed["id"]}))


func _tool_workshop_close(arguments: Dictionary) -> Dictionary:
	var parsed := _require_workshop_session(arguments)
	if parsed.has("error"):
		return _error_result(str(parsed["error"]))
	var force := false
	if arguments.has("force"):
		if not arguments["force"] is bool:
			return _error_result("force must be a boolean.")
		force = bool(arguments["force"])
	var outcome: Dictionary = _get_sessions().close_session(str(parsed["surface"]), str(parsed["id"]), force)
	if not bool(outcome.get("ok", false)):
		return _error_result(str(outcome.get("error", "Close failed.")))
	return _text_result(JSON.stringify({"closed": true, "surface": parsed["surface"], "id": parsed["id"]}))


func _tool_workshop_create(arguments: Dictionary) -> Dictionary:
	if not _editor_ready() or str(editor.project_path) == "":
		return _error_result("No project is open in Studio.")
	var surface := str(arguments.get("surface", ""))
	if not WorkshopSessions.is_surface(surface):
		return _error_result("Unknown workshop surface: " + surface + " (expected asset, behavior, character, or weapon).")
	var doc_name := str(arguments.get("name", "")).strip_edges()
	if doc_name == "" or doc_name.length() > 80:
		return _error_result("studio_workshop_create needs a name of 1-80 characters.")
	var outcome: Dictionary = _get_sessions().create_document(str(editor.project_path), surface, doc_name)
	if not bool(outcome.get("ok", false)):
		return _error_result(str(outcome.get("error", "Create failed.")))
	var opened: Dictionary = _get_sessions().open_session(str(editor.project_path), surface, str(outcome["id"]), editor)
	var data := {"created": true, "surface": surface, "id": str(outcome["id"]), "name": doc_name, "session_open": bool(opened.get("ok", false))}
	if str(opened.get("warning", "")) != "":
		data["warning"] = str(opened["warning"])
	return _text_result(JSON.stringify(data))


func _tool_workshop_publish(arguments: Dictionary) -> Dictionary:
	var parsed := _require_workshop_session(arguments)
	if parsed.has("error"):
		return _error_result(str(parsed["error"]))
	var surface := str(parsed["surface"])
	var doc_id := str(parsed["id"])
	if surface == "behavior":
		# Guarded save first (the compiler's publish also writes the
		# document, unguarded — the session guard is what protects it),
		# then compile in-process. This writes the generated GDScript file.
		var saved_behavior: Dictionary = _get_sessions().save_session(str(editor.project_path), parsed["session"])
		if not bool(saved_behavior.get("ok", false)):
			return _error_result(str(saved_behavior.get("error", "Save failed.")))
		var compiled: Dictionary = BehaviorCompiler.publish(str(editor.project_path), parsed["session"]["document"])
		if str(compiled.get("error", "")) != "":
			return _error_result("Behavior publish failed: " + str(compiled["error"]))
		return _text_result(JSON.stringify({
			"published": true, "surface": surface, "id": doc_id,
			"generated": "assets/studio/generated/behaviors/" + doc_id + ".gd",
		}))
	if surface in ["character", "weapon"]:
		# Guarded save, then the content generator subprocess (the same
		# one the content workshop runs). The generator enforces publish
		# ordering: a character's asset and weapon must be published first.
		var saved_content: Dictionary = _get_sessions().save_session(str(editor.project_path), parsed["session"])
		if not bool(saved_content.get("ok", false)):
			return _error_result(str(saved_content.get("error", "Save failed.")))
		var content_executable := OS.get_environment("GODOT_EDITOR_PATH")
		if content_executable.is_empty():
			content_executable = OS.get_executable_path()
		var content_output := []
		var content_code := OS.execute(content_executable, ["--headless", "--path", str(editor.project_path), "--script", "res://tools/studio_content_generate.gd", "--", surface, doc_id], content_output, true)
		if content_code != 0:
			return _error_result("Publish failed (" + str(content_code) + "): " + (str(content_output[0]) if not content_output.is_empty() else "Check Godot output."))
		return _text_result(JSON.stringify({
			"published": true, "surface": surface, "id": doc_id,
			"catalog": "assets/studio/generated/catalog.json",
		}))
	if surface != "asset":
		return _error_result("Workshop publish for surface '" + surface + "' is not available yet.")
	var saved: Dictionary = _get_sessions().save_session(str(editor.project_path), parsed["session"])
	if not bool(saved.get("ok", false)):
		return _error_result(str(saved.get("error", "Save failed.")))
	var executable := OS.get_environment("GODOT_EDITOR_PATH")
	if executable.is_empty():
		executable = OS.get_executable_path()
	var output := []
	var code := OS.execute(executable, ["--headless", "--path", str(editor.project_path), "--script", "res://tools/studio_generate.gd", "--", "asset", doc_id], output, true)
	if code != 0:
		return _error_result("Publish failed (" + str(code) + "): " + (str(output[0]) if not output.is_empty() else "Check Godot output."))
	return _text_result(JSON.stringify({
		"published": true, "surface": surface, "id": doc_id,
		"scene": "assets/studio/generated/assets/" + doc_id + ".tscn",
	}))


func _tool_capture_at(id: Variant, arguments: Dictionary, peer_id: int) -> Dictionary:
	if not _editor_ready() or editor.map_doc.is_empty():
		return _respond_result(id, _error_result("No map is open in Studio."))
	var focus_raw: Variant = arguments.get("focus")
	if not focus_raw is Array or (focus_raw as Array).size() != 3:
		return _respond_result(id, _error_result("studio_capture_at needs 'focus' as [x, y, z]."))
	for component in focus_raw:
		if not (component is int or component is float):
			return _respond_result(id, _error_result("studio_capture_at focus components must be numbers."))
	for key in ["yaw", "pitch", "distance"]:
		if arguments.has(key) and not (arguments[key] is int or arguments[key] is float):
			return _respond_result(id, _error_result("studio_capture_at '" + key + "' must be a number (degrees for yaw/pitch, metres for distance)."))
	var restore := true
	if arguments.has("restore"):
		if not arguments["restore"] is bool:
			return _respond_result(id, _error_result("studio_capture_at 'restore' must be a boolean."))
		restore = bool(arguments["restore"])
	var saved_pose := {
		"focus": editor.camera_focus, "yaw": editor.camera_yaw,
		"pitch": editor.camera_pitch, "distance": editor.camera_distance,
	}
	editor.camera_focus = Vector3(float(focus_raw[0]), float(focus_raw[1]), float(focus_raw[2]))
	if arguments.has("yaw"):
		editor.camera_yaw = deg_to_rad(float(arguments["yaw"]))
	if arguments.has("pitch"):
		# The editor's own pitch clamp (studio.gd _update_camera inputs).
		editor.camera_pitch = clampf(deg_to_rad(float(arguments["pitch"])), 0.1, 1.4)
	if arguments.has("distance"):
		editor.camera_distance = clampf(float(arguments["distance"]), 2.0, 80.0)
	editor._update_camera()
	var token := _next_token
	_next_token += 1
	var entry := {"peer_id": peer_id, "request_id": id, "deadline": Time.get_ticks_msec() + DEFER_TIMEOUT_MSEC}
	if restore:
		entry["restore_camera"] = saved_pose
	_deferred[token] = entry
	_begin_capture(token)
	return {"kind": "deferred", "token": token, "request_id": id}


func _tool_publish_map() -> Dictionary:
	if not _editor_ready() or editor.map_doc.is_empty():
		return _error_result("No map is open in Studio.")
	var result: Dictionary = editor._publish_map_result()
	if bool(result.get("ok", false)):
		return _text_result(JSON.stringify({
			"published": true,
			"map_id": str(editor.map_doc["id"]),
			"scene": "assets/studio/generated/maps/" + str(editor.map_doc["id"]) + ".tscn",
		}))
	return _error_result(str(result.get("error", "Publish failed.")))


func _tool_open_map(arguments: Dictionary) -> Dictionary:
	if not _editor_ready() or str(editor.project_path) == "":
		return _error_result("No project is open in Studio.")
	var map_id := str(arguments.get("id", ""))
	if map_id == "" or map_id.contains("/") or map_id.contains("\\") or map_id.contains(".."):
		return _error_result("Invalid map id: " + map_id)
	var path := Store.map_path(str(editor.project_path), map_id)
	if not FileAccess.file_exists(path):
		return _error_result("No saved map with id '" + map_id + "' in this project.")
	editor._open_map(path)
	if str(editor.map_doc.get("id", "")) != map_id:
		return _error_result("Studio refused to open the map: " + str(editor.status.text))
	return _text_result(JSON.stringify({
		"opened": true, "map_id": map_id,
		"name": str(editor.map_doc.get("name", "")),
		"instance_count": (editor.map_doc.get("instances", []) as Array).size(),
	}))


func _tool_new_map(arguments: Dictionary) -> Dictionary:
	if not _editor_ready() or str(editor.project_path) == "":
		return _error_result("No project is open in Studio.")
	var map_name := str(arguments.get("name", "")).strip_edges()
	if map_name == "" or map_name.length() > 80:
		return _error_result("studio_new_map needs a name of 1-80 characters.")
	editor._new_map()
	if editor.map_doc.is_empty():
		return _error_result("Studio refused to create a map: " + str(editor.status.text))
	if str(editor.map_doc.get("name", "")) != map_name:
		var renamed: Dictionary = editor.map_doc.duplicate(true)
		renamed["name"] = map_name
		editor._apply("Rename map", renamed)
	return _text_result(JSON.stringify({
		"created": true, "map_id": str(editor.map_doc["id"]), "name": map_name,
	}))


# ---------------------------------------------------------------------------
# Deferred completion + viewport capture
# ---------------------------------------------------------------------------

func complete_deferred(token: int, result: Dictionary) -> void:
	if not _deferred.has(token):
		return
	var pending: Dictionary = _deferred[token]
	_deferred.erase(token)
	# A capture_at request parks the camera at the requested pose; every
	# completion path (success, error, timeout) funnels through here, so
	# this is where the saved pose is restored.
	var saved_pose: Dictionary = pending.get("restore_camera", {})
	if not saved_pose.is_empty() and _editor_ready():
		editor.camera_focus = saved_pose["focus"]
		editor.camera_yaw = float(saved_pose["yaw"])
		editor.camera_pitch = float(saved_pose["pitch"])
		editor.camera_distance = float(saved_pose["distance"])
		editor._update_camera()
	var peer_id := int(pending["peer_id"])
	for entry in _peers:
		if int(entry["id"]) == peer_id:
			_queue_response(entry, 200, "application/json", JSON.stringify(_rpc_result(pending["request_id"], result)).to_utf8_buffer())
			return


func _fail_expired_deferred() -> void:
	if _deferred.is_empty():
		return
	var now := Time.get_ticks_msec()
	for token in _deferred.keys():
		if now > int(_deferred[token]["deadline"]):
			complete_deferred(token, _error_result("Viewport capture timed out."))


func _on_frame_drawn() -> void:
	_draw_seen = true


func _begin_capture(token: int) -> void:
	if not _editor_ready() or editor.viewport == null:
		complete_deferred(token, _error_result("Viewport capture needs a visible renderer."))
		return
	_capture_async(token)


func _capture_async(token: int) -> void:
	var view: SubViewport = editor.viewport
	var previous_mode := view.render_target_update_mode
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	_draw_seen = false
	if not RenderingServer.frame_post_draw.is_connected(_on_frame_drawn):
		RenderingServer.frame_post_draw.connect(_on_frame_drawn)
	var deadline := Time.get_ticks_msec() + CAPTURE_DRAW_WAIT_MSEC
	while not _draw_seen and Time.get_ticks_msec() < deadline:
		await get_tree().process_frame
	if RenderingServer.frame_post_draw.is_connected(_on_frame_drawn):
		RenderingServer.frame_post_draw.disconnect(_on_frame_drawn)
	if not _editor_ready():
		complete_deferred(token, _error_result("Viewport capture needs a visible renderer."))
		return
	view.render_target_update_mode = previous_mode
	var image: Image = null
	var texture := view.get_texture()
	if texture != null:
		image = texture.get_image()
	if image == null or image.is_empty() or image.get_width() <= 0 or image.get_height() <= 0:
		complete_deferred(token, _error_result("Viewport capture needs a visible renderer."))
		return
	if image.get_width() > CAPTURE_MAX_WIDTH:
		var scale := float(CAPTURE_MAX_WIDTH) / float(image.get_width())
		image.resize(CAPTURE_MAX_WIDTH, maxi(1, int(round(image.get_height() * scale))), Image.INTERPOLATE_LANCZOS)
	var bytes := image.save_png_to_buffer()
	if bytes.is_empty():
		complete_deferred(token, _error_result("Viewport capture needs a visible renderer."))
		return
	complete_deferred(token, {
		"content": [
			{"type": "image", "data": Marshalls.raw_to_base64(bytes), "mimeType": "image/png"},
			{"type": "text", "text": "Viewport capture %dx%d" % [image.get_width(), image.get_height()]},
		],
		"isError": false,
	})
