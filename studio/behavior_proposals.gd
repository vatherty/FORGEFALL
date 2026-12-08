extends RefCounted
## behavior_proposals.gd — validation + application for MCP behavior edits.
##
## The behavior-graph counterpart to ai_proposals.gd: parses a JSON
## {"actions": [...]} batch, applies it to a duplicate of the session
## document, and rejects the whole batch on the first invalid action.
## Node ids are minted by BehaviorDoc.node (agents cannot choose ids —
## the compiler folds ids into generated variable names, and the document
## validator rejects collisions). Connect mirrors the human workspace's
## replace semantics: a plain node replaces its single outgoing flow; a
## condition replaces only the addressed branch. Every structural rule is
## enforced again by BehaviorDoc.validate on the result (types, per-type
## property rules, ports, one-flow-per-output, acyclicity).

const BehaviorDoc = preload("res://behavior_document.gd")

const MAX_ACTIONS := 32
const MAX_PROPERTIES := 32


static func parse_response(raw: String, current: Dictionary, _context: Dictionary = {}) -> Dictionary:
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
	var created_ids: Array = []
	for action in actions:
		if not action is Dictionary:
			return {"error": "Every action must be an object."}
		var problem := _apply(doc, action, summaries, created_ids)
		if problem != "":
			return {"error": problem}
	var problem := BehaviorDoc.validate(doc)
	if problem != "":
		return {"error": problem}
	return {"document": doc, "summary": "; ".join(summaries), "applied": actions.size(), "created_ids": created_ids}


static func _apply(doc: Dictionary, action: Dictionary, summaries: Array[String], created_ids: Array) -> String:
	var kind := str(action.get("type", ""))
	match kind:
		"add_node":
			var node_type := str(action.get("node_type", ""))
			if not BehaviorDoc.TYPES.has(node_type):
				return "add_node node_type must be one of: " + ", ".join(BehaviorDoc.TYPES) + "."
			if (doc.get("nodes", []) as Array).size() >= 128:
				return "The behavior already holds the maximum of 128 nodes."
			var properties: Variant = action.get("properties", {})
			if not properties is Dictionary or properties.size() > MAX_PROPERTIES:
				return "add_node properties must be an object with at most %d keys." % MAX_PROPERTIES
			var node: Dictionary = BehaviorDoc.node(node_type, properties)
			if action.has("position"):
				var position: Variant = _position(action.get("position"))
				if position == null:
					return "add_node position must be [x, y] numbers."
				node["position"] = position
			(doc["nodes"] as Array).append(node)
			created_ids.append(str(node["id"]))
			summaries.append("Added %s node %s" % [node_type, str(node["id"])])
			return ""
		"delete_node":
			var id := str(action.get("id", ""))
			if _find_node(doc, id).is_empty():
				return "Unknown node id: " + id
			var nodes: Array = doc["nodes"]
			for i in range(nodes.size() - 1, -1, -1):
				if str(nodes[i].get("id", "")) == id:
					nodes.remove_at(i)
			var edges: Array = doc["edges"]
			for i in range(edges.size() - 1, -1, -1):
				if str(edges[i].get("from", "")) == id or str(edges[i].get("to", "")) == id:
					edges.remove_at(i)
			summaries.append("Deleted node " + id)
			return ""
		"set_node_properties":
			var id := str(action.get("id", ""))
			var node := _find_node(doc, id)
			if node.is_empty():
				return "Unknown node id: " + id
			var properties: Variant = action.get("properties")
			if not properties is Dictionary or properties.size() > MAX_PROPERTIES:
				return "set_node_properties needs a properties object with at most %d keys." % MAX_PROPERTIES
			node["properties"] = (properties as Dictionary).duplicate(true)
			summaries.append("Set properties on " + id)
			return ""
		"move_node":
			var id := str(action.get("id", ""))
			var node := _find_node(doc, id)
			if node.is_empty():
				return "Unknown node id: " + id
			var position: Variant = _position(action.get("position"))
			if position == null:
				return "move_node position must be [x, y] numbers."
			node["position"] = position
			summaries.append("Moved node " + id)
			return ""
		"connect":
			return _connect(doc, action, summaries)
		"disconnect":
			return _disconnect(doc, action, summaries)
		"rename_behavior":
			var doc_name := _short_name(action.get("name"))
			if doc_name == "":
				return "rename_behavior needs a name of 1-80 characters without line breaks."
			doc["name"] = doc_name
			summaries.append("Renamed behavior to " + doc_name)
			return ""
		_:
			return "Unknown behavior action type: " + kind


static func _connect(doc: Dictionary, action: Dictionary, summaries: Array[String]) -> String:
	var from_id := str(action.get("from", ""))
	var to_id := str(action.get("to", ""))
	var from_node := _find_node(doc, from_id)
	var to_node := _find_node(doc, to_id)
	if from_node.is_empty():
		return "Unknown node id: " + from_id
	if to_node.is_empty():
		return "Unknown node id: " + to_id
	if from_id == to_id:
		return "A node cannot connect to itself."
	var branching := str(from_node.get("type", "")) == "condition"
	var port := str(action.get("port", ""))
	if branching:
		if not BehaviorDoc.CONDITION_PORTS.has(port):
			return "Connecting from a condition node needs port \"true\" or \"false\"."
	elif port != "":
		return "Only condition nodes have labeled outputs; omit port."
	var edges: Array = doc["edges"]
	for i in range(edges.size() - 1, -1, -1):
		var existing: Dictionary = edges[i]
		if str(existing.get("from", "")) != from_id:
			continue
		if not branching or str(existing.get("port", "")) == port:
			edges.remove_at(i)
	var edge := {"from": from_id, "to": to_id}
	if branching:
		edge["port"] = port
	edges.append(edge)
	summaries.append("Connected %s -> %s" % [from_id, to_id])
	return ""


static func _disconnect(doc: Dictionary, action: Dictionary, summaries: Array[String]) -> String:
	var from_id := str(action.get("from", ""))
	var from_node := _find_node(doc, from_id)
	if from_node.is_empty():
		return "Unknown node id: " + from_id
	var port := str(action.get("port", ""))
	if port != "" and str(from_node.get("type", "")) != "condition":
		return "Only condition nodes have labeled outputs; omit port."
	if port != "" and not BehaviorDoc.CONDITION_PORTS.has(port):
		return "disconnect port must be \"true\" or \"false\"."
	var edges: Array = doc["edges"]
	var removed := 0
	for i in range(edges.size() - 1, -1, -1):
		var existing: Dictionary = edges[i]
		if str(existing.get("from", "")) != from_id:
			continue
		if port == "" or str(existing.get("port", "")) == port:
			edges.remove_at(i)
			removed += 1
	if removed == 0:
		return "Node %s has no outgoing flow%s to disconnect." % [from_id, " on port " + port if port != "" else ""]
	summaries.append("Disconnected %s (%d edge(s))" % [from_id, removed])
	return ""


static func _find_node(doc: Dictionary, id: String) -> Dictionary:
	for entry in doc.get("nodes", []):
		if entry is Dictionary and str(entry.get("id", "")) == id:
			return entry
	return {}


static func _position(value: Variant) -> Variant:
	if not value is Array or value.size() != 2:
		return null
	for component in value:
		if not (component is int or component is float) or not is_finite(float(component)) or absf(float(component)) > 100000.0:
			return null
	return [float(value[0]), float(value[1])]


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
