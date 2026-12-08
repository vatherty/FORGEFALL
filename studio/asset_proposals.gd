extends RefCounted
## asset_proposals.gd — validation + application for MCP/AI asset edits.
##
## The workshop-session counterpart to ai_proposals.gd: parses a JSON
## {"actions": [...]} batch, validates every action against the live asset
## document, and applies the batch to a duplicate. Any invalid action
## rejects the whole batch and the original document is untouched. All
## structural rules are enforced again by Asset.validate on the result, so
## this layer adds the per-action checks the document validator cannot
## express (existing indices, palette bounds at apply time, no-op honesty).
##
## Deliberately NOT exposed (SPEC §6.2/F10): reference images, thumbnails,
## and parts authoring — those stay with the human workshop.

const Asset = preload("res://shared/asset_document.gd")
const ContentDoc = preload("res://content_document.gd")

const MAX_ACTIONS := 32
const MAX_STAMP_RADIUS := 8
const MAX_BRUSH_RADIUS := 16
const MAX_BULK_VOXELS := 2048
const PALETTE_CAP := 256
const LAYER_CAP := 32
const COLLISION_BOX_CAP := 32
const ATTACHMENT_CAP := 64
const ANIMATION_CAP := 16  # Content.validate_animations caps the array at 16.
const COLLISION_MODES := ["static", "none", "custom"]
const STAMP_SHAPES := ["Box", "Sphere", "Cylinder"]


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
		# _apply returns the (possibly replaced) document through summaries'
		# side channel: transforms that build a new document store it back.
		doc = _working_doc
	var problem := Asset.validate(doc)
	if problem != "":
		return {"error": problem}
	return {"document": doc, "summary": "; ".join(summaries), "applied": actions.size()}


# Asset transforms return a NEW document rather than mutating, so _apply
# threads the working document through this static during a batch.
static var _working_doc: Dictionary = {}


static func _apply(doc: Dictionary, action: Dictionary, context: Dictionary, summaries: Array[String]) -> String:
	_working_doc = doc
	var kind := str(action.get("type", ""))
	match kind:
		"set_voxel":
			return _voxel_action(action, summaries, false)
		"erase_voxel":
			return _voxel_action(action, summaries, true)
		"set_voxels":
			return _set_voxels(action, summaries)
		"stamp":
			return _stamp(action, summaries)
		"flood_fill":
			return _flood_fill(action, summaries)
		"smooth":
			return _brush(action, summaries, "smooth")
		"deform":
			return _brush(action, summaries, "deform")
		"deform_brush":
			return _brush(action, summaries, "deform_brush")
		"set_palette_color":
			return _palette(action, summaries, false)
		"add_palette_color":
			return _palette(action, summaries, true)
		"rename_asset":
			var name := _short_name(action.get("name"))
			if name == "":
				return "rename_asset needs a name of 1-80 characters without line breaks."
			_working_doc["name"] = name
			summaries.append("Renamed asset to " + name)
			return ""
		"set_pivot":
			var pivot: Variant = _vec3f(action.get("pivot"), -256.0, 256.0)
			if pivot == null:
				return "set_pivot needs pivot as [x, y, z] numbers within ±256."
			_working_doc["origin"] = [_snap(float(pivot.x)), _snap(float(pivot.y)), _snap(float(pivot.z))]
			summaries.append("Set pivot/origin")
			return ""
		"add_layer":
			return _layer(action, summaries, "add")
		"rename_layer":
			return _layer(action, summaries, "rename")
		"move_layer":
			return _layer(action, summaries, "move")
		"merge_layer":
			return _layer(action, summaries, "merge")
		"set_layer_visible":
			return _layer(action, summaries, "visible")
		"set_layer_collision":
			return _layer(action, summaries, "collision")
		"set_collision_mode":
			var mode := str(action.get("mode", ""))
			if not COLLISION_MODES.has(mode):
				return "set_collision_mode mode must be one of: static, none, custom."
			_working_doc["collision"] = mode
			summaries.append("Collision mode " + mode)
			return ""
		"add_collision_box":
			return _collision_box(action, summaries, "add")
		"set_collision_box":
			return _collision_box(action, summaries, "set")
		"delete_collision_box":
			return _collision_box(action, summaries, "delete")
		"add_attachment":
			return _attachment(action, summaries, context, "add")
		"update_attachment":
			return _attachment(action, summaries, context, "update")
		"delete_attachment":
			return _attachment(action, summaries, context, "delete")
		"set_animation":
			return _animation(action, summaries)
		_:
			return "Unknown asset action type: " + kind


static func _voxel_action(action: Dictionary, summaries: Array[String], erase: bool) -> String:
	var coords: Variant = _coords(action)
	if coords == null:
		return "Voxel actions need integer x, y, z within ±%d." % Asset.MAX_COORD
	var layer := _layer_of(action)
	if layer < 0:
		return "layer must be an existing layer index."
	if erase:
		if Asset.find_index(_working_doc, coords.x, coords.y, coords.z) == -1:
			return "There is no voxel at %d, %d, %d to erase." % [coords.x, coords.y, coords.z]
		_working_doc = Asset.erase_voxel(_working_doc, coords.x, coords.y, coords.z)
		summaries.append("Erased voxel at %d, %d, %d" % [coords.x, coords.y, coords.z])
		return ""
	var material := _material_of(action)
	if material < 0:
		return "material must be an existing palette index."
	_working_doc = Asset.set_voxel(_working_doc, coords.x, coords.y, coords.z, material, layer)
	summaries.append("Set voxel at %d, %d, %d" % [coords.x, coords.y, coords.z])
	return ""


static func _set_voxels(action: Dictionary, summaries: Array[String]) -> String:
	var list: Variant = action.get("voxels")
	if not list is Array or list.is_empty() or list.size() > MAX_BULK_VOXELS:
		return "set_voxels needs a voxels array of 1-%d entries." % MAX_BULK_VOXELS
	for entry in list:
		if not entry is Dictionary:
			return "set_voxels entries must be objects with x, y, z, material."
		if _coords(entry) == null:
			return "set_voxels entry has invalid coordinates."
		if _material_of(entry) < 0:
			return "set_voxels entry has an invalid material index."
		if _layer_of(entry) < 0:
			return "set_voxels entry has an invalid layer index."
	for entry in list:
		var coords: Variant = _coords(entry)
		_working_doc = Asset.set_voxel(_working_doc, coords.x, coords.y, coords.z, _material_of(entry), _layer_of(entry))
	summaries.append("Set %d voxels" % list.size())
	return ""


static func _stamp(action: Dictionary, summaries: Array[String]) -> String:
	var center: Variant = _vec3i(action.get("center"), Asset.MAX_COORD)
	if center == null:
		return "stamp needs center as [x, y, z] integers within ±%d." % Asset.MAX_COORD
	var shape := str(action.get("shape", ""))
	if not STAMP_SHAPES.has(shape):
		return "stamp shape must be one of: Box, Sphere, Cylinder."
	var radius := _int_value(action.get("radius"))
	if radius < 0 or radius > MAX_STAMP_RADIUS:
		return "stamp radius must be an integer 0-%d." % MAX_STAMP_RADIUS
	var erase: Variant = action.get("erase", false)
	if not erase is bool:
		return "stamp erase must be a boolean."
	var material := 0
	if not bool(erase):
		material = _material_of(action)
		if material < 0:
			return "stamp material must be an existing palette index."
	var layer := _layer_of(action)
	if layer < 0:
		return "stamp layer must be an existing layer index."
	_working_doc = Asset.stamp(_working_doc, center, shape, radius, material, layer, bool(erase))
	summaries.append(("Erased" if bool(erase) else "Stamped") + " %s radius %d" % [shape, radius])
	return ""


static func _flood_fill(action: Dictionary, summaries: Array[String]) -> String:
	var coords: Variant = _coords(action)
	if coords == null:
		return "flood_fill needs integer x, y, z within ±%d." % Asset.MAX_COORD
	var material := _material_of(action)
	if material < 0:
		return "flood_fill material must be an existing palette index."
	_working_doc = Asset.flood_fill(_working_doc, coords, material)
	summaries.append("Flood filled from %d, %d, %d" % [coords.x, coords.y, coords.z])
	return ""


static func _brush(action: Dictionary, summaries: Array[String], which: String) -> String:
	var center: Variant = _vec3i(action.get("center"), Asset.MAX_COORD)
	if center == null:
		return which + " needs center as [x, y, z] integers within ±%d." % Asset.MAX_COORD
	var radius := _int_value(action.get("radius"))
	if radius < 0 or radius > MAX_BRUSH_RADIUS:
		return which + " radius must be an integer 0-%d." % MAX_BRUSH_RADIUS
	var layer := _layer_of(action)
	if layer < 0:
		return which + " layer must be an existing layer index."
	match which:
		"smooth":
			var material := _material_of(action)
			if material < 0:
				return "smooth material must be an existing palette index."
			_working_doc = Asset.smooth(_working_doc, center, radius, material, layer)
			summaries.append("Smoothed radius %d" % radius)
		"deform":
			var offset: Variant = _vec3i(action.get("offset"), 64)
			if offset == null:
				return "deform needs offset as [x, y, z] integers within ±64."
			_working_doc = Asset.deform(_working_doc, center, radius, offset, layer)
			summaries.append("Deformed radius %d" % radius)
		"deform_brush":
			var direction: Variant = _vec3i(action.get("direction"), 64)
			if direction == null:
				return "deform_brush needs direction as [x, y, z] integers within ±64."
			var strength: Variant = action.get("strength")
			if not (strength is int or strength is float) or float(strength) < 0.0 or float(strength) > 100.0:
				return "deform_brush strength must be a number 0-100."
			_working_doc = Asset.deform_brush(_working_doc, center, radius, direction, float(strength), layer)
			summaries.append("Deform-brushed radius %d" % radius)
	return ""


static func _palette(action: Dictionary, summaries: Array[String], add: bool) -> String:
	var color := _color(action.get("color"))
	if color == "":
		return "Palette actions need color as #RRGGBB."
	var palette: Array = _working_doc.get("palette", [])
	if add:
		if palette.size() >= PALETTE_CAP:
			return "The palette already holds the maximum of %d colors." % PALETTE_CAP
		palette.append(color)
		_working_doc["palette"] = palette
		summaries.append("Added palette color %s at index %d" % [color, palette.size() - 1])
		return ""
	var index := _int_value(action.get("index"))
	if index < 0 or index >= palette.size():
		return "set_palette_color index must be an existing palette index."
	palette[index] = color
	_working_doc["palette"] = palette
	summaries.append("Set palette color %d to %s" % [index, color])
	return ""


static func _layer(action: Dictionary, summaries: Array[String], which: String) -> String:
	var layers: Array = _working_doc.get("layers", [])
	if which == "add":
		if layers.size() >= LAYER_CAP:
			return "The asset already holds the maximum of %d layers." % LAYER_CAP
		var layer_name := _short_name(action.get("name")) if action.has("name") else ""
		if action.has("name") and layer_name == "":
			return "add_layer name must be 1-80 characters without line breaks."
		layers.append({"name": layer_name if layer_name != "" else "Layer %d" % (layers.size() + 1), "visible": true, "collision": true})
		_working_doc["layers"] = layers
		summaries.append("Added layer %d" % layers.size())
		return ""
	var index := _int_value(action.get("layer"))
	if index < 0 or index >= layers.size():
		return "layer must be an existing layer index."
	match which:
		"rename":
			var layer_name := _short_name(action.get("name"))
			if layer_name == "":
				return "rename_layer needs a name of 1-80 characters without line breaks."
			_working_doc = Asset.rename_layer(_working_doc, index, layer_name)
			summaries.append("Renamed layer %d" % index)
		"move":
			var target := _int_value(action.get("to_index"))
			if target < 0 or target >= layers.size():
				return "move_layer to_index must be an existing layer index."
			var step := 1 if target > index else -1
			var current := index
			while current != target:
				_working_doc = Asset.move_layer(_working_doc, current, step)
				current += step
			summaries.append("Moved layer %d to %d" % [index, target])
		"merge":
			if index < 1:
				return "merge_layer needs a layer index of 1 or more (it merges into the layer below)."
			_working_doc = Asset.merge_layer_down(_working_doc, index)
			summaries.append("Merged layer %d down" % index)
		"visible", "collision":
			var value: Variant = action.get("visible" if which == "visible" else "collision")
			if not value is bool:
				return "set_layer_%s needs a boolean value." % which
			var record: Dictionary = (layers[index] as Dictionary).duplicate()
			record["visible" if which == "visible" else "collision"] = bool(value)
			layers[index] = record
			_working_doc["layers"] = layers
			summaries.append("Set layer %d %s to %s" % [index, which, str(value)])
	return ""


static func _collision_box(action: Dictionary, summaries: Array[String], which: String) -> String:
	var boxes: Array = _working_doc.get("collision_boxes", [])
	if which == "delete":
		var index := _int_value(action.get("index"))
		if index < 0 or index >= boxes.size():
			return "delete_collision_box index must be an existing collision box index."
		_working_doc = Asset.remove_collision_box(_working_doc, index)
		summaries.append("Deleted collision box %d" % index)
		return ""
	var box: Variant = _box6(action.get("box"))
	if box == null:
		return "Collision box actions need box as [min_x, min_y, min_z, size_x, size_y, size_z] with positive sizes."
	if which == "add":
		if boxes.size() >= COLLISION_BOX_CAP:
			return "The asset already holds the maximum of %d collision boxes." % COLLISION_BOX_CAP
		_working_doc = Asset.add_collision_box(_working_doc, box[0], box[1])
		summaries.append("Added collision box")
		return ""
	var index := _int_value(action.get("index"))
	if index < 0 or index >= boxes.size():
		return "set_collision_box index must be an existing collision box index."
	_working_doc = Asset.set_collision_box(_working_doc, index, box[0], box[1])
	summaries.append("Set collision box %d" % index)
	return ""


static func _attachment(action: Dictionary, summaries: Array[String], context: Dictionary, which: String) -> String:
	var attachments: Array = _working_doc.get("attachments", [])
	if which == "delete":
		var index := _int_value(action.get("index"))
		if index < 0 or index >= attachments.size():
			return "delete_attachment index must be an existing attachment index."
		attachments.remove_at(index)
		_working_doc["attachments"] = attachments
		summaries.append("Deleted attachment %d" % index)
		return ""
	if which == "update":
		var index := _int_value(action.get("index"))
		if index < 0 or index >= attachments.size():
			return "update_attachment index must be an existing attachment index."
		var record: Dictionary = (attachments[index] as Dictionary).duplicate(true)
		var problem := _attachment_fields(action, record, context, true)
		if problem != "":
			return problem
		attachments[index] = record
		_working_doc["attachments"] = attachments
		summaries.append("Updated attachment %d" % index)
		return ""
	if attachments.size() >= ATTACHMENT_CAP:
		return "The asset already holds the maximum of %d attachments." % ATTACHMENT_CAP
	var record := {"name": "", "bone": "root", "position": [0.0, 0.0, 0.0], "rotation": [0.0, 0.0, 0.0], "item_asset_id": ""}
	var problem := _attachment_fields(action, record, context, false)
	if problem != "":
		return problem
	if str(record["name"]) == "":
		return "add_attachment needs a name."
	attachments.append(record)
	_working_doc["attachments"] = attachments
	summaries.append("Added attachment " + str(record["name"]))
	return ""


static func _attachment_fields(action: Dictionary, record: Dictionary, context: Dictionary, partial: bool) -> String:
	if action.has("name"):
		var att_name := _short_name(action.get("name"))
		if att_name == "":
			return "Attachment name must be 1-80 characters without line breaks."
		record["name"] = att_name
	elif not partial:
		return "add_attachment needs a name."
	if action.has("bone"):
		var bone := _short_name(action.get("bone"))
		if bone == "":
			return "Attachment bone must be 1-80 characters without line breaks."
		record["bone"] = bone
	if action.has("position"):
		var position: Variant = _vec3f(action.get("position"), -256.0, 256.0)
		if position == null:
			return "Attachment position must be [x, y, z] numbers within ±256."
		record["position"] = [_snap(position.x), _snap(position.y), _snap(position.z)]
	if action.has("rotation"):
		var rotation: Variant = _vec3f(action.get("rotation"), -36000.0, 36000.0)
		if rotation == null:
			return "Attachment rotation must be [x, y, z] numbers within ±36000."
		record["rotation"] = [_snap(rotation.x), _snap(rotation.y), _snap(rotation.z)]
	if action.has("item_asset_id"):
		var item_id := str(action.get("item_asset_id", ""))
		if item_id != "":
			if item_id.length() > 128 or item_id.contains("/") or item_id.contains("\\") or item_id.contains(".."):
				return "Attachment item_asset_id is not a valid document id."
			var project_path := str(context.get("project_path", ""))
			if project_path != "" and not FileAccess.file_exists(Asset.path(project_path, item_id)):
				return "Attachment item_asset_id does not name an existing library asset: " + item_id
		record["item_asset_id"] = item_id
	return ""


static func _animation(action: Dictionary, summaries: Array[String]) -> String:
	# Animations are keyframed pivots: {name, keys: [{time, position}]} —
	# the shape Content.validate_animations (and the runtime) actually use.
	var anim_name := str(action.get("name", ""))
	if not ContentDoc.safe_name(anim_name):
		return "set_animation name must be a valid identifier (letters, digits, underscores; no spaces)."
	var keys: Variant = action.get("keys")
	if not keys is Array or keys.is_empty():
		return "set_animation needs a keys array of {time, position} entries."
	var animation := {"name": anim_name, "keys": keys}
	var problem := ContentDoc.validate_animations([animation])
	if problem != "":
		return "set_animation: " + problem
	var animations: Array = _working_doc.get("animations", [])
	for i in animations.size():
		if animations[i] is Dictionary and str(animations[i].get("name", "")) == anim_name:
			animations[i] = animation
			_working_doc["animations"] = animations
			summaries.append("Replaced animation " + anim_name)
			return ""
	if animations.size() >= ANIMATION_CAP:
		return "The asset already holds the maximum of %d animations." % ANIMATION_CAP
	animations.append(animation)
	_working_doc["animations"] = animations
	summaries.append("Set animation " + anim_name)
	return ""


# ---------------------------------------------------------------------------
# Field helpers (mirroring ai_proposals.gd conventions)
# ---------------------------------------------------------------------------

static func _coords(action: Dictionary) -> Variant:
	var x := _int_value(action.get("x"))
	var y := _int_value(action.get("y"))
	var z := _int_value(action.get("z"))
	if x == _INT_MISSING or y == _INT_MISSING or z == _INT_MISSING:
		return null
	if absi(x) > Asset.MAX_COORD or absi(y) > Asset.MAX_COORD or absi(z) > Asset.MAX_COORD:
		return null
	return Vector3i(x, y, z)


static func _material_of(action: Dictionary) -> int:
	var material := _int_value(action.get("material"))
	var palette: Array = _working_doc.get("palette", [])
	if material == _INT_MISSING or material < 0 or material >= palette.size():
		return -1
	return material


static func _layer_of(action: Dictionary) -> int:
	if not action.has("layer"):
		return 0
	var layer := _int_value(action.get("layer"))
	var layers: Array = _working_doc.get("layers", [])
	if layer == _INT_MISSING or layer < 0 or layer >= layers.size():
		return -1
	return layer


const _INT_MISSING := -2147483648


static func _int_value(value: Variant) -> int:
	if value is int:
		return int(value)
	if value is float and is_finite(float(value)) and float(value) == floor(float(value)) and absf(float(value)) < 2147483647.0:
		return int(value)
	return _INT_MISSING


static func _vec3i(value: Variant, limit: int) -> Variant:
	if not value is Array or value.size() != 3:
		return null
	var out := Vector3i.ZERO
	for i in 3:
		var component := _int_value(value[i])
		if component == _INT_MISSING or absi(component) > limit:
			return null
		out[i] = component
	return out


static func _vec3f(value: Variant, low: float, high: float) -> Variant:
	if not value is Array or value.size() != 3:
		return null
	var out := Vector3.ZERO
	for i in 3:
		if not (value[i] is int or value[i] is float) or not is_finite(float(value[i])):
			return null
		var component := float(value[i])
		if component < low or component > high:
			return null
		out[i] = component
	return out


static func _box6(value: Variant) -> Variant:
	if not value is Array or value.size() != 6:
		return null
	for component in value:
		if not (component is int or component is float) or not is_finite(float(component)):
			return null
	var size := Vector3(float(value[3]), float(value[4]), float(value[5]))
	if size.x <= 0.0 or size.y <= 0.0 or size.z <= 0.0:
		return null
	return [Vector3(float(value[0]), float(value[1]), float(value[2])), size]


static func _color(value: Variant) -> String:
	if not value is String:
		return ""
	var text := str(value).strip_edges().to_lower()
	if text.length() != 7 or not text.begins_with("#"):
		return ""
	for i in range(1, 7):
		if not "0123456789abcdef".contains(text[i]):
			return ""
	return text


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


static func _snap(value: float) -> float:
	var snapped := snappedf(value, 0.125)
	return 0.0 if snapped == 0.0 else snapped
