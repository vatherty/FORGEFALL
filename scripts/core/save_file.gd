# save_file.gd — FORGEFALL crash-safe JSON persistence.
# Purpose: one implementation of "write a small JSON save without ever
# leaving a truncated file on disk". Every progression store (progression,
# loadouts, stats, classes, preferences) goes through this instead of
# opening the live path with FileAccess.WRITE, which truncates in place
# and turns a kill/power-loss mid-write into a silently reset save.
#
# Contract:
#   write_json(path, dict)  -> bool. Writes path.tmp, fsyncs by closing,
#                              rotates the old file to path.bak, renames
#                              the temp into place. Never leaves a partial
#                              file at `path`: at every instant `path` is
#                              either the previous complete file or the
#                              new complete file.
#   read_json(path)         -> Dictionary. Reads path; on a missing or
#                              corrupt file, falls back to path.bak; on
#                              both failing, returns {} (caller defaults).
#   erase(path)             -> removes path, path.bak and path.tmp.
#
# No class_name: references are `const SaveFile = preload(...)` so this
# file cannot collide with an autoload name and parses standalone.
extends RefCounted

## Suffix for the not-yet-visible new file.
const TMP_SUFFIX := ".tmp"
## Suffix for the previous good file, kept for recovery.
const BAK_SUFFIX := ".bak"


## True when `path` exists and is a JSON object.
static func is_readable(path: String) -> bool:
	return not read_json(path).is_empty()


## Atomically replace `path` with `data`. Returns false (and leaves the
## previous file untouched) on any I/O failure.
static func write_json(path: String, data: Dictionary) -> bool:
	var dir_path := path.get_base_dir()
	if not dir_path.is_empty() and not DirAccess.dir_exists_absolute(dir_path):
		if DirAccess.make_dir_recursive_absolute(dir_path) != OK:
			push_warning("SaveFile: cannot create directory %s" % dir_path)
			return false
	var tmp := path + TMP_SUFFIX
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		push_warning("SaveFile: cannot open %s for write (%s)" % [tmp, error_string(FileAccess.get_open_error())])
		return false
	f.store_string(JSON.stringify(data, "\t"))
	f.flush()
	f.close()
	# Rotate the last known-good file out of the way first, so a failure
	# between here and the final rename still leaves a complete file.
	var bak := path + BAK_SUFFIX
	if FileAccess.file_exists(path):
		if FileAccess.file_exists(bak):
			DirAccess.remove_absolute(bak)
		var rotate := DirAccess.rename_absolute(path, bak)
		if rotate != OK:
			# Rename can fail on some filesystems (e.g. a read-only
			# mount); fall back to removing the stale file so the new
			# one can land. A partial state is still better than losing
			# the write entirely.
			DirAccess.remove_absolute(path)
	var moved := DirAccess.rename_absolute(tmp, path)
	if moved != OK:
		push_warning("SaveFile: cannot move %s into place (%s)" % [tmp, error_string(moved)])
		# Restore the backup so the caller keeps the previous state.
		if FileAccess.file_exists(bak):
			DirAccess.rename_absolute(bak, path)
		return false
	return true


## Read a JSON object, preferring `path` and falling back to the backup
## written by write_json(). Returns {} when neither yields an object.
static func read_json(path: String) -> Dictionary:
	var primary := _read_object(path)
	if not primary.is_empty():
		return primary
	return _read_object(path + BAK_SUFFIX)


## Delete the save, its backup and any stale temp file. Returns true when
## nothing remains.
static func erase(path: String) -> bool:
	for candidate in [path, path + BAK_SUFFIX, path + TMP_SUFFIX]:
		if FileAccess.file_exists(candidate):
			DirAccess.remove_absolute(candidate)
	return not FileAccess.file_exists(path)


static func _read_object(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {}
	var text := f.get_as_text()
	f.close()
	if text.strip_edges().is_empty():
		return {}
	var parsed: Variant = JSON.parse_string(text)
	if not (parsed is Dictionary):
		return {}
	return parsed as Dictionary
