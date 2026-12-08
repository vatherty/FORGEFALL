extends RefCounted
## workshop_sessions.gd — server-side workshop document sessions (SPEC §6).
##
## The MCP server's counterpart to the human workshop windows: an agent
## opens a session on one library document (asset, behavior, character, or
## weapon), edits it through a surface validator, and saves it back. Each
## session owns its document and a CommandHistory persisted under
## user://history/ with the same per-project hash scheme the editor uses,
## so an agent's undo chain survives Studio restarts exactly like a
## person's does. Sessions never touch the editor's open map.
##
## Saves go through the same changed-on-disk refusal each human workshop
## applies (asset: Asset.same against the open-time snapshot; behavior: raw
## file text; content: canonical JSON text). There is deliberately no
## delete operation anywhere in this layer: library documents are never
## deleted through Studio surfaces.

const History = preload("res://command_history.gd")
const Store = preload("res://shared/document_store.gd")
const Asset = preload("res://shared/asset_document.gd")
const BehaviorDoc = preload("res://behavior_document.gd")
const ContentDoc = preload("res://content_document.gd")

const SURFACES := ["asset", "behavior", "character", "weapon"]

var _sessions := {}  # "surface:id" -> {surface, id, document, history, saved_text}


static func is_surface(value: String) -> bool:
	return SURFACES.has(value)


static func valid_id(id: String) -> bool:
	return id != "" and id.length() <= 128 and not id.contains("/") and not id.contains("\\") and not id.contains("..")


func path_for(project_path: String, surface: String, id: String) -> String:
	match surface:
		"asset":
			return Asset.path(project_path, id)
		"behavior":
			return BehaviorDoc.path(project_path, id)
		"character", "weapon":
			return ContentDoc.path(project_path, {"kind": surface, "id": id})
	return ""


func validate_doc(surface: String, doc: Dictionary) -> String:
	match surface:
		"asset":
			return Asset.validate(doc)
		"behavior":
			return BehaviorDoc.validate(doc)
		"character", "weapon":
			var problem := ContentDoc.validate(doc)
			if problem == "" and str(doc.get("kind", "")) != surface:
				problem = "Document kind does not match the requested surface."
			return problem
	return "Unknown workshop surface: " + surface


func has_session(surface: String, id: String) -> bool:
	return _sessions.has(_key(surface, id))


func get_session(surface: String, id: String) -> Dictionary:
	return _sessions.get(_key(surface, id), {})


func open_session(project_path: String, surface: String, id: String, editor: Variant) -> Dictionary:
	if not is_surface(surface):
		return {"ok": false, "error": "Unknown workshop surface: " + surface}
	if not valid_id(id):
		return {"ok": false, "error": "Invalid document id: " + id}
	if _sessions.has(_key(surface, id)):
		return {"ok": true, "session": _sessions[_key(surface, id)], "already_open": true,
			"warning": _window_warning(editor, surface, id)}
	var path := path_for(project_path, surface, id)
	if not FileAccess.file_exists(path):
		return {"ok": false, "error": "No %s document with id '%s' in this project." % [surface, id]}
	var raw_text := FileAccess.get_file_as_string(path)
	var doc := Store.read_json(path)
	if doc.is_empty():
		return {"ok": false, "error": "Document is unreadable or not a JSON object: " + path.get_file()}
	var problem := validate_doc(surface, doc)
	if problem != "":
		return {"ok": false, "error": "Document failed validation: " + problem}
	var history := History.new()
	var history_file := _history_path(project_path, surface, id)
	if FileAccess.file_exists(history_file):
		var stored := Store.read_json(history_file)
		if not stored.is_empty():
			history.load_dict(stored, doc)
	var session := {
		"surface": surface, "id": id, "document": doc, "history": history,
		"saved_text": _saved_text_for(surface, doc, raw_text),
	}
	_sessions[_key(surface, id)] = session
	return {"ok": true, "session": session, "already_open": false,
		"warning": _window_warning(editor, surface, id)}


func create_document(project_path: String, surface: String, doc_name: String) -> Dictionary:
	var doc := {}
	match surface:
		"asset":
			doc = Asset.create(doc_name)
		"behavior":
			doc = BehaviorDoc.create(doc_name)
		"character":
			doc = ContentDoc.new_character(doc_name)
		"weapon":
			doc = ContentDoc.new_weapon(doc_name)
		_:
			return {"ok": false, "error": "Unknown workshop surface: " + surface}
	var problem := validate_doc(surface, doc)
	if problem != "":
		return {"ok": false, "error": problem}
	var path := path_for(project_path, surface, str(doc["id"]))
	if FileAccess.file_exists(path):
		return {"ok": false, "error": "A document with this id already exists."}
	if Store.write_json(path, doc) != OK:
		return {"ok": false, "error": "Could not write " + path}
	return {"ok": true, "id": str(doc["id"]), "document": doc}


func apply_edit(project_path: String, session: Dictionary, label: String, next_doc: Dictionary) -> Dictionary:
	var history: RefCounted = session["history"]
	var before: Dictionary = session["document"]
	var result: Dictionary = history.execute(before, label, next_doc)
	var changed := _canonical_text(result) != _canonical_text(before)
	if changed:
		session["document"] = result
		_persist_history(project_path, session)
	return {"changed": changed, "document": session["document"]}


func undo(project_path: String, session: Dictionary) -> Dictionary:
	return _step_history(project_path, session, false)


func redo(project_path: String, session: Dictionary) -> Dictionary:
	return _step_history(project_path, session, true)


func _step_history(project_path: String, session: Dictionary, is_redo: bool) -> Dictionary:
	var history: RefCounted = session["history"]
	var before: Dictionary = session["document"]
	var result: Dictionary = history.redo(before) if is_redo else history.undo(before)
	var changed := _canonical_text(result) != _canonical_text(before)
	if changed:
		session["document"] = result
		_persist_history(project_path, session)
	return {
		"changed": changed,
		"can_undo": history.can_undo(), "can_redo": history.can_redo(),
		"undo_label": history.undo_label(), "redo_label": history.redo_label(),
	}


func save_session(project_path: String, session: Dictionary) -> Dictionary:
	var surface := str(session["surface"])
	var path := path_for(project_path, surface, str(session["id"]))
	# The changed-on-disk refusal, mirroring each human workshop's guard.
	match surface:
		"asset":
			if not Asset.same(Store.read_json(path), JSON.parse_string(str(session["saved_text"]))):
				return {"ok": false, "error": "The asset file changed on disk since the session opened; refusing to overwrite it."}
		"behavior":
			if FileAccess.get_file_as_string(path) != str(session["saved_text"]):
				return {"ok": false, "error": "The behavior file changed on disk since the session opened; refusing to overwrite it."}
		"character", "weapon":
			if JSON.stringify(Store.read_json(path)) != str(session["saved_text"]):
				return {"ok": false, "error": "The document file changed on disk since the session opened; refusing to overwrite it."}
	if Store.write_json(path, session["document"]) != OK:
		return {"ok": false, "error": "Could not write " + path}
	session["saved_text"] = _saved_text_for(surface, session["document"], FileAccess.get_file_as_string(path))
	_persist_history(project_path, session)
	return {"ok": true}


func is_unsaved(session: Dictionary) -> bool:
	var saved: Variant = JSON.parse_string(str(session["saved_text"]))
	if not saved is Dictionary:
		return true
	return _canonical_text(saved) != _canonical_text(session["document"])


func close_session(surface: String, id: String, force: bool) -> Dictionary:
	if not _sessions.has(_key(surface, id)):
		return {"ok": false, "error": "No open session for %s '%s'." % [surface, id]}
	if is_unsaved(_sessions[_key(surface, id)]) and not force:
		return {"ok": false, "error": "The session has unsaved changes; save first or pass force=true to discard them."}
	_sessions.erase(_key(surface, id))
	return {"ok": true}


func state_list() -> Array:
	var out: Array = []
	for key in _sessions:
		var session: Dictionary = _sessions[key]
		out.append({
			"surface": session["surface"], "id": session["id"],
			"name": str(session["document"].get("name", "")),
			"unsaved": is_unsaved(session),
		})
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return str(a["surface"]) + ":" + str(a["id"]) < str(b["surface"]) + ":" + str(b["id"]))
	return out


func _key(surface: String, id: String) -> String:
	return surface + ":" + id


func _saved_text_for(surface: String, doc: Dictionary, raw_text: String) -> String:
	# Behavior snapshots the raw file text (its workshop compares bytes);
	# asset and content snapshot the canonical JSON of the opened document.
	return raw_text if surface == "behavior" else JSON.stringify(doc)


func _canonical_text(value: Variant) -> String:
	return JSON.stringify(History._canonical(value))


func _history_path(project_path: String, surface: String, id: String) -> String:
	var hash := project_path.sha256_text().substr(0, 16)
	var prefix := "content_" if surface in ["character", "weapon"] else surface + "_"
	return "user://history/%s%s_%s.json" % [prefix, hash, id]


func _persist_history(project_path: String, session: Dictionary) -> void:
	var path := _history_path(project_path, str(session["surface"]), str(session["id"]))
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	Store.write_json(path, session["history"].to_dict())


func _window_warning(editor: Variant, surface: String, id: String) -> String:
	if editor == null or not is_instance_valid(editor):
		return ""
	var script_names := {
		"asset": "asset_workshop.gd", "behavior": "behavior_workspace.gd",
		"character": "content_workshop.gd", "weapon": "content_workshop.gd",
	}
	for child in editor.get_children():
		var script: Script = child.get_script()
		if script == null or not str(script.resource_path).ends_with(str(script_names[surface])):
			continue
		if surface in ["character", "weapon"] and str(child.get("content_type")) != surface:
			continue
		var open_doc: Variant = child.get("asset_doc" if surface == "asset" else "document")
		if open_doc is Dictionary and str(open_doc.get("id", "")) == id:
			return "The %s workshop window is open on this document in the editor; session edits and window edits can overwrite each other on save." % surface
	return ""
