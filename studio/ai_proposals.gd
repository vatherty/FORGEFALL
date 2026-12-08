extends RefCounted

const Store = preload("res://shared/document_store.gd")
const Asset = preload("res://shared/asset_document.gd")
const BehaviorDoc = preload("res://behavior_document.gd")
const ContentDoc = preload("res://content_document.gd")
const MAX_ACTIONS := 32
const MAX_TEXT := 2000
# Agents may not grow a map past this many instances in one document: the
# editor rebuilds every instance node on every edit, so unbounded batch
# building would degrade it. Human editors are not capped (SPEC F6).
const MAX_INSTANCES := 10000
const MARKER_TYPES := ["player_spawn", "spawn_door", "objective_point", "waypoint", "character_spawn"]

static func parse_response(raw: String, current: Dictionary, context: Dictionary = {}) -> Dictionary:
	var parsed: Variant = JSON.parse_string(raw)
	if not parsed is Dictionary:
		return {"error": "Provider response must be a JSON object."}
	if parsed.has("proposal") and parsed["proposal"] is Dictionary:
		parsed = parsed["proposal"]
	var actions: Variant = parsed.get("actions", [])
	if not actions is Array or actions.is_empty() or actions.size() > MAX_ACTIONS:
		return {"error": "Proposal needs 1 to 32 actions."}
	var next_doc: Dictionary = current.duplicate(true)
	var summary: Array[String] = []
	var created_ids: Array = []
	for action in actions:
		var error := _apply_action(next_doc, action, summary, created_ids, context)
		if error != "":
			return {"error": error}
	var validation := Store.validate_map(next_doc)
	if validation != "":
		return {"error": validation}
	if next_doc["instances"].size() > MAX_INSTANCES:
		return {"error": "Map would exceed the agent instance limit of %d." % MAX_INSTANCES}
	return {"error": "", "document": next_doc, "summary": "\n".join(summary), "base": JSON.stringify(current), "created_ids": created_ids}

static func _apply_action(doc: Dictionary, action: Variant, summary: Array[String], created_ids: Array, context: Dictionary) -> String:
	if not action is Dictionary:
		return "Each action must be an object."
	var kind := str(action.get("type", ""))
	if kind == "add_block":
		var position := _vector(action.get("position"), false)
		var size := _vector(action.get("size", [1, 1, 1]), true)
		var color := str(action.get("color", "#d39456"))
		if position.is_empty() or size.is_empty() or not _color_valid(color):
			return "Invalid block position, size, or color."
		var name := _short_name(action.get("name", "Block"))
		if name == "":
			return "Block name is invalid."
		var item := Store.new_instance(name, Vector3(position[0], position[1], position[2]))
		item["size"] = size
		item["color"] = color
		doc["instances"].append(item)
		created_ids.append(str(item["id"]))
		summary.append("Add block %s at %s" % [name, str(position)])
		return ""
	if kind == "add_asset":
		var asset_id := str(action.get("asset_id", ""))
		var loaded := _load_library_asset(context, asset_id)
		if str(loaded.get("error", "")) != "":
			return str(loaded["error"])
		var asset_doc: Dictionary = loaded["document"]
		var position := _vector(action.get("position"), false)
		var scale := _vector(action.get("scale", [1, 1, 1]), true)
		var rotation := _rotation(action.get("rotation", [0, 0, 0]))
		if position.is_empty() or scale.is_empty() or rotation.is_empty():
			return "Invalid asset position, scale, or rotation."
		var name := _short_name(action.get("name", str(asset_doc.get("name", "Asset"))))
		if name == "":
			return "Asset instance name is invalid."
		var item := Store.new_instance(name, Vector3(position[0], position[1], position[2]))
		item["kind"] = "asset"
		item["asset_id"] = asset_id
		item["scale"] = scale
		item["rotation"] = rotation
		doc["instances"].append(item)
		created_ids.append(str(item["id"]))
		summary.append("Place asset %s at %s" % [name, str(position)])
		return ""
	if kind == "add_marker":
		var position := _vector(action.get("position"), false)
		if position.is_empty():
			return "Invalid marker position."
		var marker_check := _marker_fields(action, context)
		if marker_check != "":
			return marker_check
		var name := _short_name(action.get("name", "Marker"))
		if name == "":
			return "Marker name is invalid."
		var item := Store.new_instance(name, Vector3(position[0], position[1], position[2]))
		item["kind"] = "marker"
		item["size"] = [8.0, 1.0, 1.0]
		item["marker_type"] = str(action["marker_type"])
		if str(action["marker_type"]) == "character_spawn":
			item["character_id"] = str(action["character_id"])
		doc["instances"].append(item)
		created_ids.append(str(item["id"]))
		summary.append("Add marker %s (%s) at %s" % [name, str(action["marker_type"]), str(position)])
		return ""
	if kind == "add_light":
		var position := _vector(action.get("position"), false)
		if position.is_empty():
			return "Invalid light position."
		var name := _short_name(action.get("name", "Light"))
		if name == "":
			return "Light name is invalid."
		var item := Store.new_instance(name, Vector3(position[0], position[1], position[2]))
		item["kind"] = "light"
		item["size"] = [8.0, 1.0, 1.0]
		doc["instances"].append(item)
		created_ids.append(str(item["id"]))
		summary.append("Add light %s at %s" % [name, str(position)])
		return ""
	if kind == "add_volume":
		var position := _vector(action.get("position"), false)
		var size := _vector(action.get("size", [4, 2, 4]), true)
		if position.is_empty() or size.is_empty():
			return "Invalid volume position or size."
		var volume_type := _short_name(action.get("volume_type", "trigger"))
		if volume_type == "":
			return "Volume type is invalid."
		var name := _short_name(action.get("name", "Volume"))
		if name == "":
			return "Volume name is invalid."
		var item := Store.new_instance(name, Vector3(position[0], position[1], position[2]))
		item["kind"] = "volume"
		item["size"] = size
		item["volume_type"] = volume_type
		doc["instances"].append(item)
		created_ids.append(str(item["id"]))
		summary.append("Add volume %s (%s) at %s" % [name, volume_type, str(position)])
		return ""
	if kind == "add_navigation":
		var position := _vector(action.get("position"), false)
		var size := _vector(action.get("size", [4, 2, 4]), true)
		if position.is_empty() or size.is_empty():
			return "Invalid navigation position or size."
		var name := _short_name(action.get("name", "Navigation"))
		if name == "":
			return "Navigation name is invalid."
		var item := Store.new_instance(name, Vector3(position[0], position[1], position[2]))
		item["kind"] = "navigation"
		item["size"] = size
		doc["instances"].append(item)
		created_ids.append(str(item["id"]))
		summary.append("Add navigation %s at %s" % [name, str(position)])
		return ""
	if kind == "move_instance" or kind == "recolor_instance" or kind == "rename_instance":
		var id := str(action.get("id", ""))
		for item in doc["instances"]:
			if str(item.get("id", "")) != id:
				continue
			if kind == "move_instance":
				var position := _vector(action.get("position"), false)
				if position.is_empty():
					return "Invalid position for " + id
				item["position"] = position
				summary.append("Move %s to %s" % [str(item.get("name", id)), str(position)])
			elif kind == "recolor_instance":
				if str(item.get("kind", "")) != "block":
					return "Only blocks can be recolored."
				var color := str(action.get("color", ""))
				if not _color_valid(color):
					return "Invalid color for " + id
				item["color"] = color
				summary.append("Recolor " + str(item.get("name", id)) + " to " + color)
			else:
				var name := _short_name(action.get("name", ""))
				if name == "":
					return "Invalid name for " + id
				item["name"] = name
				summary.append("Rename instance to " + name)
			return ""
		return "Unknown instance ID: " + id
	if kind == "delete_instance":
		var id := str(action.get("id", ""))
		for i in doc["instances"].size():
			if str(doc["instances"][i].get("id", "")) == id:
				summary.append("Delete " + str(doc["instances"][i].get("name", id)))
				doc["instances"].remove_at(i)
				return ""
		return "Unknown instance ID: " + id
	if kind == "duplicate_instance":
		var id := str(action.get("id", ""))
		var source := _find_instance(doc, id)
		if source.is_empty():
			return "Unknown instance ID: " + id
		var copy: Dictionary = source.duplicate(true)
		copy["id"] = Store.new_id()
		var copy_name := _short_name(action.get("new_name", str(source.get("name", "Instance")) + " copy"))
		if copy_name == "":
			return "Duplicate name is invalid."
		copy["name"] = copy_name
		if action.has("position"):
			var position := _vector(action.get("position"), false)
			if position.is_empty():
				return "Invalid position for duplicate of " + id
			copy["position"] = position
		doc["instances"].append(copy)
		created_ids.append(str(copy["id"]))
		summary.append("Duplicate %s as %s" % [str(source.get("name", id)), copy_name])
		return ""
	if kind == "resize_instance":
		var id := str(action.get("id", ""))
		var item := _find_instance(doc, id)
		if item.is_empty():
			return "Unknown instance ID: " + id
		var size := _vector(action.get("size"), true)
		if size.is_empty():
			return "Invalid size for " + id
		if str(item.get("kind", "")) == "asset":
			item["scale"] = size
			summary.append("Rescale asset %s to %s" % [str(item.get("name", id)), str(size)])
		else:
			item["size"] = size
			summary.append("Resize %s to %s" % [str(item.get("name", id)), str(size)])
		return ""
	if kind == "rotate_instance":
		var id := str(action.get("id", ""))
		var item := _find_instance(doc, id)
		if item.is_empty():
			return "Unknown instance ID: " + id
		var rotation := _rotation(action.get("rotation"))
		if rotation.is_empty():
			return "Invalid rotation for " + id
		item["rotation"] = rotation
		summary.append("Rotate %s to %s" % [str(item.get("name", id)), str(rotation)])
		return ""
	if kind == "set_marker_type":
		var id := str(action.get("id", ""))
		var item := _find_instance(doc, id)
		if item.is_empty():
			return "Unknown instance ID: " + id
		if str(item.get("kind", "")) != "marker":
			return "Instance " + id + " is not a marker."
		var marker_check := _marker_fields(action, context)
		if marker_check != "":
			return marker_check
		item["marker_type"] = str(action["marker_type"])
		if str(action["marker_type"]) == "character_spawn":
			item["character_id"] = str(action["character_id"])
		else:
			item.erase("character_id")
		summary.append("Set marker %s type to %s" % [str(item.get("name", id)), str(action["marker_type"])])
		return ""
	if kind == "set_volume_type":
		var id := str(action.get("id", ""))
		var item := _find_instance(doc, id)
		if item.is_empty():
			return "Unknown instance ID: " + id
		if str(item.get("kind", "")) != "volume":
			return "Instance " + id + " is not a volume."
		var volume_type := _short_name(action.get("volume_type", ""))
		if volume_type == "":
			return "Volume type is invalid."
		item["volume_type"] = volume_type
		summary.append("Set volume %s type to %s" % [str(item.get("name", id)), volume_type])
		return ""
	if kind == "assign_behavior":
		var id := str(action.get("id", ""))
		var item := _find_instance(doc, id)
		if item.is_empty():
			return "Unknown instance ID: " + id
		var behavior_id := str(action.get("behavior_id", ""))
		if behavior_id != "":
			var behavior_check := _check_library_behavior(context, behavior_id)
			if behavior_check != "":
				return behavior_check
		item["behavior_id"] = behavior_id
		summary.append("Assign behavior %s to %s" % [behavior_id if behavior_id != "" else "(none)", str(item.get("name", id))])
		return ""
	if kind == "set_group":
		var group_id := str(action.get("group_id", ""))
		if group_id != "" and _short_name(group_id) == "":
			return "Group ID is invalid."
		var ids: Variant = action.get("ids", [])
		if not ids is Array or ids.is_empty() or ids.size() > MAX_ACTIONS:
			return "Group needs 1 to 32 instance IDs."
		for entry in ids:
			if _find_instance(doc, str(entry)).is_empty():
				return "Unknown instance ID: " + str(entry)
		for entry in ids:
			_find_instance(doc, str(entry))["group_id"] = group_id
		summary.append("Set group %s on %d instance(s)" % [group_id if group_id != "" else "(none)", ids.size()])
		return ""
	return "Unsupported action: " + kind

static func _vector(value: Variant, positive: bool) -> Array:
	if not value is Array or value.size() != 3:
		return []
	var result := []
	for component in value:
		if not component is float and not component is int:
			return []
		var number := float(component)
		if not is_finite(number) or absf(number) > 10000.0 or (positive and number <= 0.0):
			return []
		var snapped := snappedf(number, 0.125)
		# A tiny positive input (e.g. 0.01) snaps to 0.0; a "positive" vector
		# must stay positive after snapping or sizes collapse to nothing.
		if positive and snapped <= 0.0:
			return []
		result.append(snapped)
	return result

static func _color_valid(value: String) -> bool:
	if value.length() != 7 or not value.begins_with("#"):
		return false
	for character in value.substr(1):
		if not character.to_lower() in "0123456789abcdef":
			return false
	return true

static func _short_name(value: Variant) -> String:
	var name := str(value).strip_edges()
	if name.is_empty() or name.length() > 64 or "\n" in name or "\r" in name:
		return ""
	return name

static func _find_instance(doc: Dictionary, id: String) -> Dictionary:
	for item in doc.get("instances", []):
		if item is Dictionary and str(item.get("id", "")) == id:
			return item
	return {}

# Rotation in degrees: finite, generously bounded (100 full turns),
# snapped to 0.125 like the inspector's rotation fields.
static func _rotation(value: Variant) -> Array:
	if not value is Array or value.size() != 3:
		return []
	var result := []
	for component in value:
		if not component is float and not component is int:
			return []
		var number := float(component)
		if not is_finite(number) or absf(number) > 36000.0:
			return []
		result.append(snappedf(number, 0.125))
	return result

# Shared marker rules for add_marker / set_marker_type: the type must be
# one of the inspector's enum values; character_id is required exactly for
# character_spawn markers and must name a library character document.
static func _marker_fields(action: Dictionary, context: Dictionary) -> String:
	var marker_type := str(action.get("marker_type", ""))
	if not MARKER_TYPES.has(marker_type):
		return "Invalid marker type: " + marker_type
	var character_id := str(action.get("character_id", ""))
	if marker_type == "character_spawn":
		if character_id == "":
			return "A character_spawn marker needs a character_id."
		return _check_library_character(context, character_id)
	if character_id != "":
		return "character_id only applies to character_spawn markers."
	return ""

# Library IDs become file names inside the project's assets/studio tree;
# anything that could escape that tree is refused before a path is built.
static func _safe_library_id(id: String) -> bool:
	return not id.is_empty() and id.length() <= 128 and not id.contains("/") and not id.contains("\\") and not id.contains("..")

static func _project_path(context: Dictionary) -> String:
	return str(context.get("project_path", ""))

static func _load_library_asset(context: Dictionary, asset_id: String) -> Dictionary:
	var project := _project_path(context)
	if project == "":
		return {"error": "Placing a library asset needs an open project."}
	if not _safe_library_id(asset_id):
		return {"error": "Invalid asset ID: " + asset_id}
	var doc := Store.read_json(Asset.path(project, asset_id))
	if doc.is_empty() or str(doc.get("id", "")) != asset_id:
		return {"error": "Unknown library asset: " + asset_id}
	var problem := Asset.validate(doc)
	if problem != "":
		return {"error": "Library asset %s is invalid: %s" % [asset_id, problem]}
	return {"document": doc}

static func _check_library_behavior(context: Dictionary, behavior_id: String) -> String:
	var project := _project_path(context)
	if project == "":
		return "Assigning a behavior needs an open project."
	if not _safe_library_id(behavior_id):
		return "Invalid behavior ID: " + behavior_id
	var doc := Store.read_json(BehaviorDoc.path(project, behavior_id))
	if doc.is_empty() or str(doc.get("id", "")) != behavior_id or str(doc.get("kind", "")) != "behavior":
		return "Unknown library behavior: " + behavior_id
	return ""

static func _check_library_character(context: Dictionary, character_id: String) -> String:
	var project := _project_path(context)
	if project == "":
		return "A character_spawn marker needs an open project."
	if not _safe_library_id(character_id):
		return "Invalid character ID: " + character_id
	var doc := Store.read_json(ContentDoc.path(project, {"kind": "character", "id": character_id}))
	if doc.is_empty() or str(doc.get("id", "")) != character_id or str(doc.get("kind", "")) != "character":
		return "Unknown library character: " + character_id
	return ""
