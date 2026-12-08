extends RefCounted
## content_proposals.gd — validation + application for MCP character and
## weapon edits.
##
## The content counterpart to ai_proposals.gd: parses a JSON
## {"actions": [...]} batch and applies it to a duplicate of the session
## document; any invalid action rejects the whole batch. Field edits go
## through a strict allowlist per kind — id, kind, and version are never
## editable, and unknown keys are refused rather than silently stored.
## Reference fields (asset_id, weapon_id) must be empty or name an
## existing library document. Rig parts are keyed on name, mirroring the
## content workshop; deleting a part that still has children is refused
## with the workshop's own instruction. ContentDoc.validate re-checks
## every rule on the result.

const ContentDoc = preload("res://content_document.gd")
const Asset = preload("res://shared/asset_document.gd")
const Store = preload("res://shared/document_store.gd")

const MAX_ACTIONS := 32
const CHARACTER_FIELDS := ["name", "asset_id", "weapon_id", "health", "auto_fire", "sight_range", "move_speed", "stride_length", "swing_degrees"]
const WEAPON_FIELDS := ["name", "asset_id", "damage", "range", "cooldown", "magazine", "muzzle"]
const NUMBER_FIELDS := ["health", "sight_range", "move_speed", "stride_length", "swing_degrees", "damage", "range", "cooldown"]
const PART_FIELDS := ["name", "parent", "position", "size", "color", "limb"]
const LIMBS := ["", "leg_left", "leg_right", "arm_left", "arm_right", "body"]
const PART_CAP := 32


static func parse_response(raw: String, current: Dictionary, context: Dictionary = {}) -> Dictionary:
	var parsed: Variant = JSON.parse_string(raw)
	if not parsed is Dictionary:
		return {"error": "Response must be a JSON object."}
	var actions: Variant = parsed.get("actions")
	if not actions is Array or actions.is_empty():
		return {"error": "Response needs a non-empty actions array."}
	if actions.size() > MAX_ACTIONS:
		return {"error": "Too many actions; the maximum is %d." % MAX_ACTIONS}
	var doc: Dictionary = current.duplicate(true)
	var summaries: Array[String] = []
	for action in actions:
		if not action is Dictionary:
			return {"error": "Every action must be an object."}
		var problem := _apply(doc, action, context, summaries)
		if problem != "":
			return {"error": problem}
	var problem := ContentDoc.validate(doc)
	if problem != "":
		return {"error": problem}
	return {"document": doc, "summary": "; ".join(summaries), "applied": actions.size()}


static func _apply(doc: Dictionary, action: Dictionary, context: Dictionary, summaries: Array[String]) -> String:
	var kind := str(action.get("type", ""))
	match kind:
		"set_fields":
			return _set_fields(doc, action, context, summaries)
		"upsert_part":
			if str(doc.get("kind", "")) != "character":
				return "upsert_part only applies to characters."
			return _upsert_part(doc, action, summaries)
		"delete_part":
			if str(doc.get("kind", "")) != "character":
				return "delete_part only applies to characters."
			return _delete_part(doc, action, summaries)
		_:
			return "Unknown content action type: " + kind


static func _set_fields(doc: Dictionary, action: Dictionary, context: Dictionary, summaries: Array[String]) -> String:
	var fields: Variant = action.get("fields")
	if not fields is Dictionary or fields.is_empty() or fields.size() > 16:
		return "set_fields needs a fields object with 1-16 entries."
	var doc_kind := str(doc.get("kind", ""))
	var allowed: Array = CHARACTER_FIELDS if doc_kind == "character" else WEAPON_FIELDS
	var project_path := str(context.get("project_path", ""))
	for key in fields:
		var field := str(key)
		if field in ["id", "kind", "version"]:
			return "Field '" + field + "' is never editable."
		if not allowed.has(field):
			return "Field '" + field + "' is not editable on a " + doc_kind + "."
		var value: Variant = fields[key]
		match field:
			"name":
				var doc_name := _short_name(value)
				if doc_name == "":
					return "name must be 1-80 characters without line breaks."
				doc["name"] = doc_name
			"asset_id":
				var problem := _check_reference(value, project_path, "asset")
				if problem != "":
					return problem
				doc["asset_id"] = str(value)
			"weapon_id":
				var problem := _check_reference(value, project_path, "weapon")
				if problem != "":
					return problem
				doc["weapon_id"] = str(value)
			"auto_fire":
				if not value is bool:
					return "auto_fire must be a boolean."
				doc["auto_fire"] = bool(value)
			"magazine":
				if not (value is int or value is float) or not is_finite(float(value)) or float(value) != floor(float(value)) or float(value) <= 0.0:
					return "magazine must be a positive whole number."
				doc["magazine"] = int(value)
			"muzzle":
				if not ContentDoc.valid_vec(value):
					return "muzzle must be [x, y, z] numbers within ±1000."
				doc["muzzle"] = [float(value[0]), float(value[1]), float(value[2])]
			_:
				if not NUMBER_FIELDS.has(field):
					return "Field '" + field + "' is not editable on a " + doc_kind + "."
				if not (value is int or value is float) or not is_finite(float(value)):
					return field + " must be a finite number."
				doc[field] = float(value)
		summaries.append("Set " + field)
	return ""


static func _check_reference(value: Variant, project_path: String, target_kind: String) -> String:
	if not value is String:
		return "Reference ids must be strings."
	var id := str(value)
	if id == "":
		return ""
	if not ContentDoc.safe_id(id):
		return "Reference id is not a valid document id: " + id
	if project_path == "":
		return ""
	var path := ""
	var problem := ""
	if target_kind == "asset":
		path = Asset.path(project_path, id)
		if FileAccess.file_exists(path):
			problem = Asset.validate(Store.read_json(path))
	else:
		path = ContentDoc.path(project_path, {"kind": target_kind, "id": id})
		if FileAccess.file_exists(path):
			var target := Store.read_json(path)
			problem = ContentDoc.validate(target)
			if problem == "" and str(target.get("kind", "")) != target_kind:
				problem = "kind mismatch"
	if not FileAccess.file_exists(path):
		return "Reference does not name an existing library %s: %s" % [target_kind, id]
	if problem != "":
		return "Referenced %s document is invalid: %s" % [target_kind, id]
	return ""


static func _upsert_part(doc: Dictionary, action: Dictionary, summaries: Array[String]) -> String:
	var part: Variant = action.get("part")
	if not part is Dictionary:
		return "upsert_part needs a part object."
	for key in part:
		if not PART_FIELDS.has(str(key)):
			return "Unknown part field: " + str(key)
	var part_name := str(part.get("name", ""))
	if not ContentDoc.safe_name(part_name):
		return "Part name must be a valid identifier (letters, digits, underscores; no spaces)."
	if not ContentDoc.valid_vec(part.get("position")):
		return "Part position must be [x, y, z] numbers within ±1000."
	if not ContentDoc.valid_vec(part.get("size")):
		return "Part size must be [x, y, z] numbers within ±1000."
	for component in part["size"]:
		if float(component) <= 0.0:
			return "Part size components must be positive."
	if not Color.html_is_valid(str(part.get("color", ""))):
		return "Part color must be a valid HTML color."
	var limb := str(part.get("limb", ""))
	if not LIMBS.has(limb):
		return "Part limb must be one of: leg_left, leg_right, arm_left, arm_right, body (or empty)."
	var parent := str(part.get("parent", ""))
	var parts: Array = doc.get("parts", [])
	var existing := -1
	for i in parts.size():
		if str(parts[i].get("name", "")) == part_name:
			existing = i
	if parent != "":
		if parent == part_name:
			return "A part cannot be its own parent."
		var parent_found := false
		for entry in parts:
			if str(entry.get("name", "")) == parent:
				parent_found = true
		if not parent_found:
			return "Part parent does not exist: " + parent
	if existing == -1 and parts.size() >= PART_CAP:
		return "The character already holds the maximum of %d parts." % PART_CAP
	var record := {
		"name": part_name, "parent": parent,
		"position": [float(part["position"][0]), float(part["position"][1]), float(part["position"][2])],
		"size": [float(part["size"][0]), float(part["size"][1]), float(part["size"][2])],
		"color": str(part["color"]),
	}
	if part.has("limb"):
		record["limb"] = limb
	if existing == -1:
		parts.append(record)
		summaries.append("Added part " + part_name)
	else:
		parts[existing] = record
		summaries.append("Replaced part " + part_name)
	doc["parts"] = parts
	return ""


static func _delete_part(doc: Dictionary, action: Dictionary, summaries: Array[String]) -> String:
	var part_name := str(action.get("name", ""))
	var parts: Array = doc.get("parts", [])
	var index := -1
	for i in parts.size():
		if str(parts[i].get("name", "")) == part_name:
			index = i
	if index == -1:
		return "Unknown part: " + part_name
	for entry in parts:
		if str(entry.get("parent", "")) == part_name:
			return "Reparent child parts before deleting this part."
	if parts.size() <= 1:
		return "A character needs at least one part."
	parts.remove_at(index)
	doc["parts"] = parts
	summaries.append("Deleted part " + part_name)
	return ""


static func _short_name(value: Variant) -> String:
	if not value is String:
		return ""
	var text := str(value).strip_edges()
	if text.is_empty() or text.length() > 80:
		return ""
	for i in text.length():
		if text.unicode_at(i) < 32:
			return ""
	return text
