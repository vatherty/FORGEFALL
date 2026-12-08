# FORGEFALL — scripts/net/net_manager.gd (Goal 4, Worker A)
# Host-authoritative ENet multiplayer core. NO central server, NO relay:
# one player hosts (peer 1), others join directly (LAN / direct IP).
# "Matchmaking" = LAN browser + direct IP (Worker B owns lan_discovery.gd
# and the lobby UI). This file owns ALL RPCs: it is the single RPC endpoint
# because RPCs are addressed by NodePath, and an autoload has the same
# path (/root/Net) on every peer. NetworkPlayer nodes NEVER define @rpc
# functions — they call send_state() here, and this manager dispatches
# incoming state to the registered puppet.
#
# INTEGRATION (coordinator):
#   1. Register as autoload named "NetManager":
#      NetManager = *res://scripts/net/net_manager.gd
#      (Worker C's NetMatch looks up /root/NetManager for the
#      create_network_player() factory hook; NetworkPlayer also accepts
#      /root/Net. EITHER name works for RPCs — the path just has to be
#      the same on every peer, which autoloads guarantee.)
#   2. Add the node to the tree BEFORE calling create_server/create_client
#      (Node.multiplayer resolves from the node's path in the tree).
#   3. Menu / match code: Net.set_player_name(name) -> Net.create_server(port)
#      or Net.create_client(ip, port). Listen to player_joined/player_left /
#      connection_failed / server_disconnected.
#   4. Spawn: on player_joined(id), create a NetworkPlayer puppet
#      (setup(id, name, false)), register_puppet(id, puppet), add to scene.
#      On player_left(id): unregister_puppet(id) + free the puppet.
#      Local player: create a NetworkPlayer with setup(local_id, name, true),
#      bind_local_player(real_player_node) — it is a sync shim, it never
#      moves or renders anything itself.
#   5. Damage: when a local shot hits a remote player, call
#      Net.request_damage(victim_id, amount, hit_pos, headshot, weapon_id).
#      NEVER apply damage locally from a hit — the host validates and
#      broadcasts damage_applied; drive HUD / death / killfeed from that
#      signal and from get_hp(). In single-player Net.is_online() is false
#      and request_damage() is a no-op, so the SP damage path is untouched.
#   6. Respawn: dead player calls Net.request_respawn(); the host
#      broadcasts player_respawned(id, spawn_pos) — the match code moves
#      the player to spawn_pos on that signal.
#   7. Host leaves -> match ends: clients get server_disconnected and
#      must return to the lobby. NO host migration (documented, by design).
#
# ANTI-CHEAT (host-authoritative, enforced in code, verified headlessly):
#   - Damage/score/kills exist ONLY in the host's tables. Clients send
#     REQUEST RPCs carrying victim + hit position + headshot + weapon id;
#     the client-supplied AMOUNT IS IGNORED. The host resolves the weapon
#     against Arsenal's server-side stats table (falloff disabled: the
#     weapon's base damage, x its headshot multiplier), clamps the result
#     to MAX_DAMAGE_PER_HIT, rejects self-damage, dead/absent peers,
#     friends, non-finite vectors, and >MAX_DAMAGE_REQUESTS_PER_SEC per
#     peer, then broadcasts the result. An unresolvable weapon id falls
#     back to UNRESOLVED_WEAPON_DAMAGE (never the client's number, never
#     dropped), so a forged id cannot buy damage.
#   - Friendly fire is off explicitly: when a NetMatch is present and
#     reports both peers on the same team, the host rejects the damage.
#   - Broadcast RPCs (_rpc_damage_applied, _rpc_score_update,
#     _rpc_player_respawned, _rpc_sync_players) are ACCEPTED ONLY when the
#     sender is the host (id 1). The host applies its own broadcasts via a
#     local helper (never via call_local), so a client that calls a
#     broadcast RPC directly is ignored by EVERY peer including itself —
#     a client can never fake a kill, score, damage, respawn, or list.
#   - State RPCs are accepted ONLY when sender == the peer_id in the
#     payload (a client cannot move another player's puppet) and the
#     sequence number is newer than the last accepted one.
#   - Positions are client-reported and interpolated (see network_player.gd);
#     they are cosmetic. Nothing gameplay-critical trusts a client position.
extends Node
# NOTE: no class_name here on purpose — this file is registered as the
# "NetManager" autoload in project.godot, and Godot rejects a class_name
# identical to an autoload singleton ("Class hides an autoload singleton").
# All lookups use the node path /root/NetManager.

const NetworkPlayerScript := preload("res://scripts/net/network_player.gd")
const ForgeSyncScript := preload("res://scripts/net/net_forge_sync.gd")

signal player_joined(peer_id: int, player_name: String)
# Forge in multiplayer (Forge batch, Worker C): forwarded from NetForgeSync.
# forge_structure_placed carries a wire entry (no "node"); removed/updated
# carry the instance id / wire entry. See net_forge_sync.gd for the shape.
signal forge_structure_placed(entry: Dictionary)
signal forge_structure_removed(instance_id: int)
signal forge_structure_updated(entry: Dictionary)
signal forge_structures_synced(count: int)
signal player_left(peer_id: int)
signal connection_failed()
signal server_disconnected()
signal player_name_changed(peer_id: int, player_name: String)
signal damage_applied(victim_id: int, attacker_id: int, amount: float, new_hp: float, died: bool)
signal kill_confirmed(killer_id: int, victim_id: int, headshot: bool)
signal score_changed(peer_id: int, kills: int, deaths: int, score: int)
signal player_respawned(peer_id: int, spawn_pos: Vector3)

const DEFAULT_PORT := 7777
const MAX_PLAYERS := 8
const MAX_NAME_LENGTH := 24
const MAX_HP := 100.0
const MAX_DAMAGE_PER_HIT := 200.0
## ~15 requests/sec is the ceiling of the fastest weapon (850 RPM = 14.2/s);
## a burst of legitimate hits still fits, a 6k-DPS spam stream does not.
const MAX_DAMAGE_REQUESTS_PER_SEC := 15
## Fire-rate enforcement (token bucket, per attacker). The host allows at
## most the reported weapon's real shots/second x pellets, plus this
## jitter allowance, so a client cannot claim the sniper id and fire it at
## SMG speed: the sniper's own RPM becomes the ceiling. Together with
## host-derived damage this bounds DPS to the legitimate weapon envelope.
const SHOT_BUCKET_JITTER := 0.50
## State is sent at 20 Hz by NetworkPlayer; allow headroom for jitter.
const MAX_STATE_REQUESTS_PER_SEC := 30
const KILL_SCORE := 100
const HEADSHOT_KILL_SCORE := 150
const MAX_FORGE_REQUESTS_PER_SEC := 10
## Safe per-hit damage when the reported weapon id cannot be resolved.
## Deliberately small and headshot-scaled from this base — never the
## client's claimed amount, and never a dropped hit.
const UNRESOLVED_WEAPON_DAMAGE := 40.0
const FALLBACK_HEADSHOT_MULT := 2.0
const MAX_WEAPON_ID_LENGTH := 64

var is_host: bool = false
var local_id: int = 0
var local_name: String = "Player"

# players: peer_id -> {"name": String, "kills": int, "deaths": int, "score": int}
# On the host this is authoritative; on clients it is a mirror of the
# host's sync broadcasts.
var players: Dictionary = {}
# Host-authoritative HP. Clients keep a mirror (hp_mirror) updated ONLY
# from host damage/respawn broadcasts — never from client state packets.
var _auth_hp: Dictionary = {}
var hp_mirror: Dictionary = {}
# peer_id -> NetworkPlayer puppet (remote players only). Local player is
# NOT in here; it is bound via _local_player for damage-signal routing.
var _puppets: Dictionary = {}
var _local_player: Node = null
var _peer: ENetMultiplayerPeer = null
var _signals_connected: bool = false
var _state_seq: int = 0
var _last_state_seq: Dictionary = {}
var _damage_request_times: Dictionary = {}
## peer_id -> {"tokens": float, "last_msec": int}; see _consume_shot_token.
var _shot_buckets: Dictionary = {}
# Per-peer state-packet timestamps (item 9: ~30/s throttle).
var _state_request_times: Dictionary = {}
# Server-side weapon table cache (Arsenal.get_stats, runtime-loaded so
# the autoload never drags weapon_base.gd into startup compilation).
var _arsenal_script: GDScript = null
var _weapon_stats_cache: Dictionary = {}
# Forge sync (Worker C): NetForgeSync node (child "NetForgeSync"), owned
# here so its _process polling runs whenever the autoload is in the tree.
# Created lazily via _ensure_forge_sync() — never null after first use.
var forge_sync: Node = null
var _forge_request_times: Dictionary = {}
var _forge_signals_connected: bool = false
# Optional host spawn provider: Callable() -> Vector3. If unset, the host
# picks a random node in group "player_spawn", else Vector3(0, 1, 0).
var spawn_provider: Callable = Callable()


func is_online() -> bool:
	return _peer != null and local_id != 0


func is_server() -> bool:
	return is_host


func _ready() -> void:
	_ensure_forge_sync()


# --- Forge sync (Worker C) ---------------------------------------------------
# Host-authoritative placed-structure sync. All Forge RPCs live here (the
# single-RPC-endpoint rule); the registry/validation/spawn logic lives in
# NetForgeSync (scripts/net/net_forge_sync.gd). Every forge_* call is a
# no-op while offline, so single-player Forge is untouched.

func _ensure_forge_sync() -> Node:
	if forge_sync != null and is_instance_valid(forge_sync):
		return forge_sync
	forge_sync = ForgeSyncScript.new()
	forge_sync.name = "NetForgeSync"
	if is_inside_tree():
		add_child(forge_sync)
	if not _forge_signals_connected:
		_forge_signals_connected = true
		forge_sync.connect("structure_placed", _on_forge_placed)
		forge_sync.connect("structure_removed", _on_forge_removed)
		forge_sync.connect("structure_updated", _on_forge_updated)
		forge_sync.connect("local_place_detected", _on_forge_local_place)
		forge_sync.connect("local_remove_detected", _on_forge_local_remove)
		forge_sync.connect("local_update_detected", _on_forge_local_update)
	return forge_sync


func _on_forge_placed(entry: Dictionary) -> void:
	forge_structure_placed.emit(entry)


func _on_forge_removed(instance_id: int) -> void:
	forge_structure_removed.emit(instance_id)


func _on_forge_updated(entry: Dictionary) -> void:
	forge_structure_updated.emit(entry)


## Polling detected a local build: host broadcasts, client asks the host.
func _on_forge_local_place(entry: Dictionary, _node: Node) -> void:
	if not is_online():
		return
	if is_host:
		_forge_broadcast_place(entry)
	else:
		rpc_id(1, "_rpc_forge_request_place",
			entry.get("spec", {}), entry.get("pos", Vector3.ZERO),
			entry.get("rot", Vector3.ZERO), int(entry.get("ref", 0)))


## Polling detected a host-side destruction (fracture / undo / TTL).
func _on_forge_local_remove(instance_id: int) -> void:
	if is_online() and is_host:
		rpc("_rpc_forge_remove", instance_id)


## Polling detected a host-side transform drift (move/rotate).
func _on_forge_local_update(entry: Dictionary) -> void:
	if is_online() and is_host:
		_forge_broadcast_place(entry, "_rpc_forge_update")


func _forge_broadcast_place(entry: Dictionary, method: String = "_rpc_forge_place") -> void:
	if not is_online():
		return
	if method == "_rpc_forge_update":
		rpc("_rpc_forge_update", entry)
	else:
		rpc("_rpc_forge_place", entry)


## ForgeManager hook: a build just landed on this peer. Host: register +
## broadcast. Client: store a provisional + request the host. No-op
## offline (single-player). Returns the wire entry ({} when ignored).
func forge_notify_placed(node: Node, spec: Dictionary) -> Dictionary:
	if not is_online():
		return {}
	var sync := _ensure_forge_sync()
	var entry: Dictionary = sync.call("notify_local_placed", node, spec)
	if entry.is_empty():
		return {}
	if is_host:
		_forge_broadcast_place(entry)
	else:
		rpc_id(1, "_rpc_forge_request_place",
			entry.get("spec", {}), entry.get("pos", Vector3.ZERO),
			entry.get("rot", Vector3.ZERO), int(entry.get("ref", 0)))
	return entry


## Worker B integration: a structure was destroyed (explicit destroy
## call). Host: remove + broadcast. Client: ask the host. No-op offline.
func forge_notify_removed(instance_id: int) -> void:
	if not is_online():
		return
	if is_host:
		if _ensure_forge_sync().call("host_remove", instance_id):
			rpc("_rpc_forge_remove", instance_id)
	else:
		rpc_id(1, "_rpc_forge_request_remove", instance_id)


## Worker B integration: a structure was moved / rotated. Host: update +
## broadcast. Client: ask the host. No-op offline.
func forge_notify_updated(instance_id: int, world_transform: Transform3D) -> void:
	if not is_online():
		return
	var pos := world_transform.origin
	var rot := world_transform.basis.get_euler()
	if is_host:
		var entry: Dictionary = _ensure_forge_sync().call("host_update", instance_id, pos, rot)
		if not entry.is_empty():
			rpc("_rpc_forge_update", entry)
	else:
		rpc_id(1, "_rpc_forge_request_update", instance_id, pos, rot)


## Current placed structures (wire entries) — for HUD/debug/late-join checks.
func forge_get_placed() -> Array:
	return _ensure_forge_sync().call("get_wire_entries")


## Ask the host for the full placed-structure list (call after the MP map
## loads — a snapshot sent at lobby join may arrive before the world
## exists). No-op offline / on the host.
func forge_request_resync() -> void:
	if is_online() and not is_host:
		rpc_id(1, "_rpc_forge_request_sync")


func _forge_rate_limited(peer_id: int) -> bool:
	var now := Time.get_ticks_msec() / 1000.0
	var times: Array = _forge_request_times.get(peer_id, [])
	var kept: Array = []
	for t in times:
		if now - float(t) < 1.0:
			kept.append(t)
	if kept.size() >= MAX_FORGE_REQUESTS_PER_SEC:
		return true
	kept.append(now)
	_forge_request_times[peer_id] = kept
	return false


# --- lifecycle ------------------------------------------------------------

func create_server(port: int = DEFAULT_PORT, max_clients: int = MAX_PLAYERS - 1) -> Error:
	if is_online():
		leave()
	_connect_api_signals()
	_peer = ENetMultiplayerPeer.new()
	var err := _peer.create_server(port, maxi(max_clients, 1))
	if err != OK:
		_peer = null
		return err
	multiplayer.multiplayer_peer = _peer
	is_host = true
	local_id = 1
	players = {1: _new_player_entry(local_name)}
	_auth_hp = {1: MAX_HP}
	hp_mirror = {1: MAX_HP}
	return OK


func create_client(ip: String, port: int = DEFAULT_PORT) -> Error:
	if is_online():
		leave()
	_connect_api_signals()
	_peer = ENetMultiplayerPeer.new()
	var err := _peer.create_client(ip, port)
	if err != OK:
		_peer = null
		return err
	multiplayer.multiplayer_peer = _peer
	is_host = false
	# local_id is assigned when connected_to_server fires (unique id).
	return OK


## Disconnect cleanly. Safe to call when offline (no-op) and from
## single-player (never touches SP state). After leave(), is_online() is
## false and all tables are empty.
func leave() -> void:
	if _peer != null:
		# Detach first: prevents re-entrant server_disconnected callbacks
		# from running cleanup twice.
		_peer = null
		multiplayer.multiplayer_peer = null
	is_host = false
	local_id = 0
	players.clear()
	_auth_hp.clear()
	hp_mirror.clear()
	# Detach every puppet from the scene tree, not just the registry:
	# clearing the dictionary alone left live (collidable) nodes behind
	# after leaving a match. The caller still owns / frees the nodes.
	for pid in _puppets.keys():
		var puppet: Variant = _puppets[pid]
		if puppet is Node and is_instance_valid(puppet):
			var parent := (puppet as Node).get_parent()
			if parent != null and (puppet as Node).is_inside_tree():
				parent.remove_child(puppet)
	_puppets.clear()
	_local_player = null
	_last_state_seq.clear()
	_damage_request_times.clear()
	_shot_buckets.clear()
	_state_request_times.clear()
	_forge_request_times.clear()
	if forge_sync != null and is_instance_valid(forge_sync):
		forge_sync.call("clear")


func _connect_api_signals() -> void:
	if _signals_connected:
		return
	_signals_connected = true
	multiplayer.peer_connected.connect(_on_peer_connected)
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	multiplayer.connected_to_server.connect(_on_connected_to_server)
	multiplayer.connection_failed.connect(_on_connection_failed)
	multiplayer.server_disconnected.connect(_on_server_disconnected)


# --- player names ---------------------------------------------------------

func set_player_name(player_name: String) -> void:
	var clean := player_name.strip_edges().replace("\n", " ").replace("\r", " ")
	if clean.is_empty():
		clean = "Player"
	if clean.length() > MAX_NAME_LENGTH:
		clean = clean.substr(0, MAX_NAME_LENGTH)
	local_name = clean
	if is_host and players.has(1):
		players[1]["name"] = clean
		player_name_changed.emit(1, clean)
		_broadcast_player_sync()
	elif is_online() and not is_host:
		rpc_id(1, "_rpc_announce_name", clean)


func get_player_name(peer_id: int) -> String:
	if players.has(peer_id):
		return str(players[peer_id].get("name", "Player"))
	return "Player"


## Copy of the player table (name/kills/deaths/score). Worker C reads this
## for the scoreboard/killfeed.
func get_players() -> Dictionary:
	return players.duplicate(true)


## Authoritative HP on host, host-broadcast mirror on clients.
func get_hp(peer_id: int) -> float:
	if is_host and _auth_hp.has(peer_id):
		return float(_auth_hp[peer_id])
	if hp_mirror.has(peer_id):
		return float(hp_mirror[peer_id])
	return 0.0


func get_score_info(peer_id: int) -> Dictionary:
	if players.has(peer_id):
		return (players[peer_id] as Dictionary).duplicate()
	return _new_player_entry("Player")


# --- local player / puppet registration -----------------------------------

func register_local_player(player_node: Node) -> void:
	_local_player = player_node


func register_puppet(peer_id: int, puppet: Node) -> void:
	_puppets[peer_id] = puppet


func unregister_puppet(peer_id: int) -> void:
	_puppets.erase(peer_id)


func get_puppet(peer_id: int) -> Node:
	return _puppets.get(peer_id, null)


## Factory hook consumed by Worker C's NetMatch (duck-typed): returns a
## configured NetworkPlayer for the peer. Remote puppets are registered
## (state + damage dispatch); local shims are returned unbound — the
## caller must bind_local_player(real_player) on them. The caller adds
## the node to the tree (visuals build in _ready).
func create_network_player(peer_id: int, p_is_local: bool) -> Node:
	var np = NetworkPlayerScript.new()
	np.setup(peer_id, get_player_name(peer_id), p_is_local)
	np.set_net_manager(self)
	if not p_is_local:
		register_puppet(peer_id, np)
	return np


# --- outgoing: damage / respawn / state -----------------------------------

## Client -> host damage request. On the host this applies directly.
## No-op when offline (single-player never calls this).
func request_damage(victim_id: int, amount: float, hit_position: Vector3,
		is_headshot: bool, weapon_id: String = "") -> void:
	if not is_online():
		return
	if is_host:
		_host_apply_damage(local_id, victim_id, amount, hit_position, is_headshot, weapon_id)
	else:
		rpc_id(1, "_rpc_request_damage", victim_id, amount, hit_position, is_headshot, weapon_id)


## Dead player asks the host for a respawn. Host validates (must be dead)
## and broadcasts player_respawned with the spawn position.
func request_respawn() -> void:
	if not is_online():
		return
	if is_host:
		_host_respawn(local_id)
	else:
		rpc_id(1, "_rpc_request_respawn")


## Called by the local NetworkPlayer shim at ~20 Hz. The manager stamps
## the sender id itself (callers cannot spoof another peer).
func send_state(state: Dictionary) -> void:
	if not is_online():
		return
	_state_seq += 1
	rpc("_rpc_state",
		local_id,
		_state_seq,
		state.get("position", Vector3.ZERO),
		float(state.get("yaw", 0.0)),
		float(state.get("pitch", 0.0)),
		state.get("velocity", Vector3.ZERO),
		float(state.get("health", MAX_HP)),
		str(state.get("weapon", "")),
		int(state.get("flags", 0)))


# --- host-side authoritative resolution -----------------------------------

func _host_apply_damage(attacker_id: int, victim_id: int, amount: float,
		_hit_position: Vector3, is_headshot: bool, _weapon_id: String) -> void:
	# Preconditions are repeated here because the local host path calls
	# this directly, bypassing `_rpc_request_damage`'s validation.
	if attacker_id == victim_id:
		return
	# Never index `players` for an unknown peer (a stale/forged id used to
	# crash the kill-credit block below).
	if not players.has(attacker_id) or not players.has(victim_id):
		return
	if not _auth_hp.has(attacker_id) or not _auth_hp.has(victim_id):
		return
	if float(_auth_hp[attacker_id]) <= 0.0:
		return  # A dead attacker cannot deal damage.
	if float(_auth_hp[victim_id]) <= 0.0:
		return  # Already dead: damage must not re-fire the kill block.
	# EXPLICIT friendly-fire rejection (not accidental): only when the match
	# layer actually knows both teams. Without team data we allow the hit.
	if _is_friendly_fire(attacker_id, victim_id):
		return
	if not is_finite(amount):
		amount = 0.0
	amount = clampf(amount, 0.0, MAX_DAMAGE_PER_HIT)
	if amount <= 0.0:
		return  # Zero damage (e.g. NaN input) emits no event.
	var new_hp := maxf(float(_auth_hp[victim_id]) - amount, 0.0)
	_auth_hp[victim_id] = new_hp
	var died := new_hp <= 0.0
	# Broadcast to remotes, then apply locally through the same helper
	# the remote handler runs — single code path, no double-apply (the
	# helper only mirrors + emits, it never subtracts again). Broadcast
	# RPCs are call_remote and accept sender == 1 only, so the host must
	# apply its own broadcast explicitly here.
	rpc("_rpc_damage_applied", victim_id, attacker_id, amount, new_hp, died, is_headshot)
	_apply_damage_mirror(victim_id, attacker_id, amount, new_hp, died, is_headshot)
	if died:
		players[victim_id]["deaths"] = int(players[victim_id].get("deaths", 0)) + 1
		players[attacker_id]["kills"] = int(players[attacker_id].get("kills", 0)) + 1
		var gained := HEADSHOT_KILL_SCORE if is_headshot else KILL_SCORE
		players[attacker_id]["score"] = int(players[attacker_id].get("score", 0)) + gained
		rpc("_rpc_score_update", attacker_id,
			int(players[attacker_id]["kills"]),
			int(players[attacker_id].get("deaths", 0)),
			int(players[attacker_id]["score"]))
		_apply_score_mirror(attacker_id,
			int(players[attacker_id]["kills"]),
			int(players[attacker_id].get("deaths", 0)),
			int(players[attacker_id]["score"]))
		rpc("_rpc_score_update", victim_id,
			int(players[victim_id].get("kills", 0)),
			int(players[victim_id]["deaths"]),
			int(players[victim_id].get("score", 0)))
		_apply_score_mirror(victim_id,
			int(players[victim_id].get("kills", 0)),
			int(players[victim_id]["deaths"]),
			int(players[victim_id].get("score", 0)))


func _host_respawn(peer_id: int) -> void:
	if not _auth_hp.has(peer_id):
		return
	if float(_auth_hp[peer_id]) > 0.0:
		return  # Only dead players respawn.
	_auth_hp[peer_id] = MAX_HP
	var spawn_pos := Vector3(0, 1.0, 0)
	if spawn_provider.is_valid():
		spawn_pos = spawn_provider.call()
	else:
		var spawns := get_tree().get_nodes_in_group("player_spawn")
		if not spawns.is_empty():
			var m := spawns[randi() % spawns.size()] as Node3D
			if m != null:
				spawn_pos = m.global_position
	rpc("_rpc_player_respawned", peer_id, spawn_pos)
	_apply_respawn_mirror(peer_id, spawn_pos)


func _new_player_entry(player_name: String) -> Dictionary:
	return {"name": player_name, "kills": 0, "deaths": 0, "score": 0}


func _broadcast_player_sync() -> void:
	if not is_host:
		return
	rpc("_rpc_sync_players", players.duplicate(true))


# --- server-side match probing (duck-typed; NetManager stays standalone) ----

## The live NetMatch, if any: /root-owned (tests) or Main's child (game).
## Duck-typed so NetManager retains no hard dependency on the match layer.
func _find_net_match() -> Node:
	var direct := get_node_or_null("/root/NetMatch")
	if direct != null:
		return direct
	var tree := get_tree()
	if tree == null:
		return null
	var scene := tree.current_scene
	if scene == null:
		return null
	return scene.get_node_or_null("NetMatch")


## Friendly fire is OFF when the match layer reports BOTH peers on the
## same team. No match / no team info -> allow (standalone deathmatch or
## a pre-match damage path must keep working).
func _is_friendly_fire(attacker_id: int, victim_id: int) -> bool:
	var match_node := _find_net_match()
	if match_node == null or not match_node.has_method("get_player_info"):
		return false
	var a: Variant = match_node.call("get_player_info", attacker_id)
	var v: Variant = match_node.call("get_player_info", victim_id)
	if not (a is Dictionary) or not (v is Dictionary):
		return false
	var ad: Dictionary = a
	var vd: Dictionary = v
	if not ad.has("team") or not vd.has("team"):
		return false
	return int(ad["team"]) == int(vd["team"])


# --- weapon stats (host-side only) ------------------------------------------

## Read-only Arsenal lookup. Runtime-loaded on purpose: this file is the
## NetManager autoload, and a bare `Arsenal` reference would drag the
## weapon scripts into autoload compile time (see NetMatch for the same
## pattern). Cached per weapon id; unknown ids cache {}.
func _weapon_stats(weapon_id: String) -> Dictionary:
	if weapon_id.is_empty():
		return {}
	if _weapon_stats_cache.has(weapon_id):
		return _weapon_stats_cache[weapon_id]
	if _arsenal_script == null and ResourceLoader.exists("res://scripts/weapons/arsenal.gd"):
		_arsenal_script = load("res://scripts/weapons/arsenal.gd") as GDScript
	var stats: Dictionary = {}
	if _arsenal_script != null and _arsenal_script.has_method("get_stats"):
		var res: Variant = _arsenal_script.call("get_stats", weapon_id)
		if res is Dictionary:
			stats = res
	if _weapon_stats_cache.size() >= 256:
		_weapon_stats_cache.clear()  # bounded: hostile ids cannot grow it forever
	_weapon_stats_cache[weapon_id] = stats
	return stats


func _sanitize_weapon_id(raw: String) -> String:
	var wid := raw.strip_edges()
	if wid.length() > MAX_WEAPON_ID_LENGTH:
		return ""  # absurd id -> unresolved fallback, never trusted/cached
	return wid


## Damage the host itself computes for a client hit. Falloff is disabled
## (full base damage = the maximum a legitimate shot could deal; the
## client's distance is not trusted). Headshot multiplier comes from the
## weapon stats. Always clamped to MAX_DAMAGE_PER_HIT.
## Unresolvable weapon -> UNRESOLVED_WEAPON_DAMAGE (never the client's
## claimed number, and the hit is not dropped).
func _derive_weapon_damage(weapon_id: String, is_headshot: bool) -> float:
	var stats := _weapon_stats(weapon_id)
	var base := UNRESOLVED_WEAPON_DAMAGE
	var hs_mult := FALLBACK_HEADSHOT_MULT
	if not stats.is_empty():
		var raw_base: Variant = stats.get("damage", UNRESOLVED_WEAPON_DAMAGE)
		if raw_base is int or raw_base is float:
			var b := float(raw_base)
			if is_finite(b) and b > 0.0:
				base = b
		var raw_hs: Variant = stats.get("headshot_mult", FALLBACK_HEADSHOT_MULT)
		if raw_hs is int or raw_hs is float:
			var h := float(raw_hs)
			if is_finite(h) and h >= 1.0 and h <= 8.0:
				hs_mult = h
	var dmg := base * (hs_mult if is_headshot else 1.0)
	if not is_finite(dmg) or dmg <= 0.0:
		dmg = UNRESOLVED_WEAPON_DAMAGE
	return clampf(dmg, 0.0, MAX_DAMAGE_PER_HIT)


# --- late-join match state (item 11) ---------------------------------------

## Host: after a peer joins, hand EVERYONE the live match config + team
## assignment (the joiner gets a begin-snapshot, existing clients spawn
## the joiner's puppet). No active match -> no RPC is sent.
func _offer_match_state(joiner_id: int) -> void:
	if not is_host:
		return
	var match_node := _find_net_match()
	if match_node == null or not match_node.has_method("get_match_state"):
		return
	if not bool(match_node.get("match_active")):
		return
	if match_node.has_method("add_late_joiner"):
		match_node.call("add_late_joiner", joiner_id, get_player_name(joiner_id))
	if not match_node.has_method("get_player_info"):
		return
	var teams: Dictionary = {}
	for peer_id in players.keys():
		var info: Variant = match_node.call("get_player_info", int(peer_id))
		if info is Dictionary and (info as Dictionary).has("team"):
			teams[int(peer_id)] = int((info as Dictionary)["team"])
	if teams.is_empty():
		return
	var scores: Array = [0, 0]
	if match_node.has_method("get_team_scores"):
		var s: Variant = match_node.call("get_team_scores")
		if s is Array and (s as Array).size() >= 2:
			scores = [int((s as Array)[0]), int((s as Array)[1])]
	var state := {
		"match_active": true,
		"mode": str(match_node.get("match_mode")),
		"score_limit": int(match_node.get("score_limit")),
		"teams": teams,
		"score": scores,
	}
	rpc("_rpc_match_state", state)


## Host -> clients: current match snapshot for a late joiner. Clients
## ignore it when there is no match node; NetMatch ignores it when its
## own match is already running (it only adds the missing peers).
@rpc("any_peer", "call_remote", "reliable")
func _rpc_match_state(state: Dictionary) -> void:
	if multiplayer.get_remote_sender_id() != 1:
		return  # Only the host may describe the match.
	if is_host:
		return
	if not bool(state.get("match_active", false)):
		return
	var match_node := _find_net_match()
	if match_node == null or not match_node.has_method("apply_match_state"):
		return
	match_node.call("apply_match_state", state)


# --- connection callbacks -------------------------------------------------

func _on_peer_connected(peer_id: int) -> void:
	if not is_host:
		return
	if players.has(peer_id):
		return
	players[peer_id] = _new_player_entry("Player %d" % peer_id)
	_auth_hp[peer_id] = MAX_HP
	hp_mirror[peer_id] = MAX_HP
	player_joined.emit(peer_id, str(players[peer_id]["name"]))
	_broadcast_player_sync()
	# Late join: hand the new peer the live match config + team assignment
	# (NetMatch adds them to its roster/puppets and clients add the new
	# puppet). No match -> the NetMatch probe is absent and this is a no-op.
	_offer_match_state(peer_id)
	# Late join: send the current placed-structure list to the joiner.
	# A snapshot sent at lobby join may arrive before the client's map
	# loads; the client re-requests via forge_request_resync() after map
	# load (apply_place dedupes by instance_id, so a double send is safe).
	if forge_sync != null and is_instance_valid(forge_sync):
		rpc_id(peer_id, "_rpc_forge_sync", forge_sync.call("get_wire_entries"))


func _on_peer_disconnected(peer_id: int) -> void:
	if is_host:
		players.erase(peer_id)
		_auth_hp.erase(peer_id)
		hp_mirror.erase(peer_id)
		_puppets.erase(peer_id)
		_last_state_seq.erase(peer_id)
		_damage_request_times.erase(peer_id)
		_shot_buckets.erase(peer_id)
		_state_request_times.erase(peer_id)
		player_left.emit(peer_id)
		_broadcast_player_sync()
	else:
		# A client sees other peers vanish; the host re-syncs the list,
		# and _rpc_sync_players emits player_left for the missing ids.
		players.erase(peer_id)
		hp_mirror.erase(peer_id)
		_puppets.erase(peer_id)
		player_left.emit(peer_id)


func _on_connected_to_server() -> void:
	local_id = multiplayer.get_unique_id()
	if not players.has(local_id):
		players[local_id] = _new_player_entry(local_name)
	hp_mirror[local_id] = MAX_HP
	rpc_id(1, "_rpc_announce_name", local_name)


func _on_connection_failed() -> void:
	leave()
	connection_failed.emit()


func _on_server_disconnected() -> void:
	# Host left -> match ends, back to lobby. NO host migration.
	var was_online := is_online()
	leave()
	if was_online:
		server_disconnected.emit()


# --- broadcast mirrors --------------------------------------------------
# Helpers shared by the host (local apply) and the RPC handlers (sender
# == 1 only). Single code path for every peer.

func _apply_damage_mirror(victim_id: int, attacker_id: int, amount: float,
		new_hp: float, died: bool, is_headshot: bool) -> void:
	hp_mirror[victim_id] = new_hp
	damage_applied.emit(victim_id, attacker_id, amount, new_hp, died)
	if died:
		kill_confirmed.emit(attacker_id, victim_id, is_headshot)
	var puppet = _puppets.get(victim_id, null)
	if puppet != null and puppet.has_method("apply_damage"):
		puppet.apply_damage(amount, new_hp, attacker_id)


func _apply_score_mirror(peer_id: int, kills: int, deaths: int, score: int) -> void:
	if not players.has(peer_id):
		players[peer_id] = _new_player_entry("Player")
	players[peer_id]["kills"] = kills
	players[peer_id]["deaths"] = deaths
	players[peer_id]["score"] = score
	score_changed.emit(peer_id, kills, deaths, score)


func _apply_respawn_mirror(peer_id: int, spawn_pos: Vector3) -> void:
	hp_mirror[peer_id] = MAX_HP
	if is_host:
		_auth_hp[peer_id] = MAX_HP
	player_respawned.emit(peer_id, spawn_pos)
	var puppet = _puppets.get(peer_id, null)
	if puppet != null and puppet.has_method("apply_respawn"):
		puppet.apply_respawn(spawn_pos)


# --- wire-value helpers ---------------------------------------------------
# A malformed packet must never abort a handler with a Variant conversion
# error. These coerce only sane scalar types and fall back otherwise.

static func _safe_int(value: Variant, fallback: int = 0) -> int:
	if value is int:
		return int(value)
	if value is float and is_finite(float(value)):
		return int(value)
	if value is bool:
		return 1 if bool(value) else 0
	return fallback


## Snapshot keys are peer ids. Accept int keys (the host sends ints) and
## integer strings/floats defensively; anything else is skipped.
static func _safe_peer_id(value: Variant) -> int:
	if value is int:
		return int(value)
	if value is float and is_finite(float(value)):
		return int(value)
	if value is String and (value as String).is_valid_int():
		return int(value)
	return 0

# --- RPCs -----------------------------------------------------------------
# Sender rules (see header): broadcasts accept host (1) only; requests
# accept any connected peer; state requires sender == peer_id.

@rpc("any_peer", "call_remote", "reliable")
func _rpc_announce_name(player_name: String) -> void:
	if not is_host:
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender <= 0 or not players.has(sender):
		return
	var clean := player_name.strip_edges().replace("\n", " ").replace("\r", " ")
	if clean.is_empty():
		clean = "Player"
	if clean.length() > MAX_NAME_LENGTH:
		clean = clean.substr(0, MAX_NAME_LENGTH)
	players[sender]["name"] = clean
	player_name_changed.emit(sender, clean)
	_broadcast_player_sync()


## Client -> host damage request. `_client_amount` is kept ONLY for wire
## compatibility: it is deliberately ignored. The host derives the damage
## from the reported weapon's Arsenal stats (see _derive_weapon_damage).
@rpc("any_peer", "call_remote", "reliable")
func _rpc_request_damage(victim_id: int, _client_amount: float, hit_position: Vector3,
		is_headshot: bool, weapon_id: String) -> void:
	if not is_host:
		return  # Only the host resolves damage. Clients ignore this.
	var sender := multiplayer.get_remote_sender_id()
	if sender <= 0:
		return
	if not players.has(sender) or not players.has(victim_id):
		return
	if sender == victim_id:
		return  # No self-damage through the network path.
	# Dead or unregistered attacker / dead victim: reject before any math.
	if not _auth_hp.has(sender) or float(_auth_hp[sender]) <= 0.0:
		return
	if not _auth_hp.has(victim_id) or float(_auth_hp[victim_id]) <= 0.0:
		return
	# Non-finite vectors are rejected, never "repaired" into a hit.
	if not hit_position.is_finite():
		return
	if _is_friendly_fire(sender, victim_id):
		return
	# Rate limit: bursts of damage requests are dropped, not queued.
	var now := Time.get_ticks_msec() / 1000.0
	var times: Array = _damage_request_times.get(sender, [])
	var kept: Array = []
	for t in times:
		if now - float(t) < 1.0:
			kept.append(t)
	if kept.size() >= MAX_DAMAGE_REQUESTS_PER_SEC:
		return
	kept.append(now)
	_damage_request_times[sender] = kept
	# Host-derived damage. An unknown/unresolvable weapon id is NOT the
	# client's number: it resolves to the conservative fallback below.
	var wid := _sanitize_weapon_id(weapon_id)
	var stats := _weapon_stats(wid)
	if not _consume_shot_token(sender, stats):
		return  # firing faster than the reported weapon can
	var derived := _derive_weapon_damage(wid, is_headshot)
	_host_apply_damage(sender, victim_id, derived, hit_position, is_headshot, wid)


## Token bucket at the reported weapon's real rate. `stats` is the Arsenal
## row ({} for an unknown id, which uses a 600 RPM single-shot default).
## Returns true when the request may proceed.
func _consume_shot_token(peer_id: int, stats: Dictionary) -> bool:
	var rpm := 600.0
	var pellets := 1
	if not stats.is_empty():
		var raw_rpm: Variant = stats.get("rpm", rpm)
		if raw_rpm is int or raw_rpm is float:
			rpm = clampf(float(raw_rpm), 1.0, 2000.0)
		var raw_pellets: Variant = stats.get("pellets", pellets)
		if raw_pellets is int or raw_pellets is float:
			pellets = clampi(int(raw_pellets), 1, 16)
	# Shots (not pellets) per second -> requests per second.
	var rate := clampf(rpm / 60.0 * float(pellets), 0.2, 60.0)
	var now := Time.get_ticks_msec()
	var bucket: Dictionary = _shot_buckets.get(peer_id, {})
	if bucket.is_empty():
		# Start with enough for exactly one shot (all its pellets).
		bucket = {"tokens": minf(maxf(rate, 1.0), rate * (1.0 + SHOT_BUCKET_JITTER)),
			"last_msec": now}
	var elapsed := maxf(0.0, float(now - int(bucket.get("last_msec", now))) / 1000.0)
	var cap := maxf(rate * (1.0 + SHOT_BUCKET_JITTER), 2.0)
	var tokens := minf(float(bucket.get("tokens", 0.0)) + elapsed * rate, cap)
	bucket["last_msec"] = now
	if tokens < 1.0:
		bucket["tokens"] = tokens
		_shot_buckets[peer_id] = bucket
		return false
	bucket["tokens"] = tokens - 1.0
	_shot_buckets[peer_id] = bucket
	return true


@rpc("any_peer", "call_remote", "reliable")
func _rpc_request_respawn() -> void:
	if not is_host:
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender <= 0 or not players.has(sender):
		return
	_host_respawn(sender)


@rpc("any_peer", "call_remote", "reliable")
func _rpc_damage_applied(victim_id: int, attacker_id: int, amount: float,
		new_hp: float, died: bool, is_headshot: bool) -> void:
	if multiplayer.get_remote_sender_id() != 1:
		return  # Only the host may broadcast damage. Client fakes ignored.
	_apply_damage_mirror(victim_id, attacker_id, amount, new_hp, died, is_headshot)


@rpc("any_peer", "call_remote", "reliable")
func _rpc_score_update(peer_id: int, kills: int, deaths: int, score: int) -> void:
	if multiplayer.get_remote_sender_id() != 1:
		return  # Only the host may broadcast scores.
	_apply_score_mirror(peer_id, kills, deaths, score)


@rpc("any_peer", "call_remote", "reliable")
func _rpc_player_respawned(peer_id: int, spawn_pos: Vector3) -> void:
	if multiplayer.get_remote_sender_id() != 1:
		return  # Only the host may broadcast respawns.
	_apply_respawn_mirror(peer_id, spawn_pos)


@rpc("any_peer", "call_remote", "reliable")
func _rpc_sync_players(snapshot: Dictionary) -> void:
	if multiplayer.get_remote_sender_id() != 1:
		return  # Only the host may broadcast the player list.
	if is_host:
		return  # Host owns the table; its local call is a no-op.
	# Row-by-row type validation: a non-Dictionary row (or a non-scalar
	# field) is SKIPPED instead of aborting the handler with a runtime
	# conversion error (malformed packet -> no error spam on the host).
	var seen: Dictionary = {}
	for raw_id in snapshot.keys():
		var peer_id := _safe_peer_id(raw_id)
		if peer_id <= 0:
			continue
		var row: Variant = snapshot[raw_id]
		if not (row is Dictionary):
			continue
		var entry: Dictionary = row
		seen[peer_id] = true
		if not players.has(peer_id):
			players[peer_id] = {
				"name": str(entry.get("name", "Player")),
				"kills": _safe_int(entry.get("kills", 0)),
				"deaths": _safe_int(entry.get("deaths", 0)),
				"score": _safe_int(entry.get("score", 0)),
			}
			if not hp_mirror.has(peer_id):
				hp_mirror[peer_id] = MAX_HP
			player_joined.emit(peer_id, str(players[peer_id]["name"]))
		else:
			players[peer_id]["name"] = str(entry.get("name", players[peer_id].get("name", "Player")))
			players[peer_id]["kills"] = _safe_int(entry.get("kills", players[peer_id].get("kills", 0)))
			players[peer_id]["deaths"] = _safe_int(entry.get("deaths", players[peer_id].get("deaths", 0)))
			players[peer_id]["score"] = _safe_int(entry.get("score", players[peer_id].get("score", 0)))
	for peer_id in players.keys():
		if not seen.has(peer_id) and int(peer_id) != local_id:
			players.erase(peer_id)
			hp_mirror.erase(peer_id)
			_puppets.erase(peer_id)
			player_left.emit(int(peer_id))


@rpc("any_peer", "call_remote", "unreliable")
func _rpc_state(peer_id: int, seq: int, pos: Vector3, yaw: float, pitch: float,
		vel: Vector3, hp: float, weapon: String, flags: int) -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender != peer_id:
		return  # A peer may only send state for itself.
	if not players.has(peer_id):
		return
	# Reject non-finite transforms: never feed NaN/INF into a Node3D.
	if not pos.is_finite() or not vel.is_finite() \
			or not is_finite(yaw) or not is_finite(pitch) or not is_finite(hp):
		return
	# State is 20 Hz; allow ~30/s per peer, drop the excess.
	if _state_rate_limited(peer_id):
		return
	var last: int = int(_last_state_seq.get(peer_id, -1))
	if seq <= last:
		return  # Stale / reordered snapshot.
	_last_state_seq[peer_id] = seq
	var puppet = _puppets.get(peer_id, null)
	if puppet != null and puppet.has_method("receive_state"):
		puppet.receive_state({
			"position": pos, "yaw": yaw, "pitch": pitch,
			"velocity": vel, "health": hp, "weapon": weapon, "flags": flags,
		})


## Sliding-window per-peer state throttle (see MAX_STATE_REQUESTS_PER_SEC).
func _state_rate_limited(peer_id: int) -> bool:
	var now := Time.get_ticks_msec() / 1000.0
	var times: Array = _state_request_times.get(peer_id, [])
	var kept: Array = []
	for t in times:
		if now - float(t) < 1.0:
			kept.append(t)
	if kept.size() >= MAX_STATE_REQUESTS_PER_SEC:
		_state_request_times[peer_id] = kept
		return true
	kept.append(now)
	_state_request_times[peer_id] = kept
	return false


# --- Forge RPCs (Worker C) ---------------------------------------------------
# Same sender rules as above: broadcasts accept host (1) only; requests
# accept any connected peer, host-only resolution, per-peer rate limit.
# Unknown presets / malformed entries are dropped by NetForgeSync's
# sanitize_entry — a forged place broadcast can never crash a peer or
# spawn an unbuildable structure.

## `ref` is the client's provisional-node handle (0 = legacy caller): a
## refused placement echoes it back so the client can drop the provisional
## instead of leaking a collidable node forever.
@rpc("any_peer", "call_remote", "reliable")
func _rpc_forge_request_place(spec: Dictionary, pos: Vector3, rot: Vector3,
		ref: int = 0) -> void:
	if not is_host:
		return  # Only the host assigns instance ids / spawns the host copy.
	var sender := multiplayer.get_remote_sender_id()
	if sender <= 0 or not players.has(sender):
		return
	if _forge_rate_limited(sender):
		_reject_forge_place(sender, ref)
		return
	if not pos.is_finite() or not rot.is_finite():
		_reject_forge_place(sender, ref)
		return
	var entry: Dictionary = _ensure_forge_sync().call(
		"host_place", spec, sender, pos, rot, null)
	if not entry.is_empty():
		rpc("_rpc_forge_place", entry)
	else:
		_reject_forge_place(sender, ref)


func _reject_forge_place(peer_id: int, ref: int) -> void:
	if ref != 0 and is_online():
		rpc_id(peer_id, "_rpc_forge_reject", ref)


## Host -> placing client: this placement was refused. Drop the matching
## provisional node (NetForgeSync owns the bookkeeping).
@rpc("any_peer", "call_remote", "reliable")
func _rpc_forge_reject(ref: int) -> void:
	if multiplayer.get_remote_sender_id() != 1:
		return  # Only the host may reject placements.
	if is_host:
		return
	_ensure_forge_sync().call("reject_provisional", ref)


@rpc("any_peer", "call_remote", "reliable")
func _rpc_forge_place(entry: Dictionary) -> void:
	if multiplayer.get_remote_sender_id() != 1:
		return  # Only the host may broadcast placements.
	if is_host:
		return  # Host already registered its copy in host_place.
	_ensure_forge_sync().call("apply_place", entry)


## Ownership gate for client destroy/move requests: a peer may only act on
## structures it placed. The host's own local path does not go through
## these RPCs, so it can act on anything.
func _forge_owned_by(peer_id: int, instance_id: int) -> bool:
	var entry: Variant = _ensure_forge_sync().call("get_entry", instance_id)
	if not (entry is Dictionary) or (entry as Dictionary).is_empty():
		return false
	return int((entry as Dictionary).get("owner", -1)) == peer_id


@rpc("any_peer", "call_remote", "reliable")
func _rpc_forge_request_remove(instance_id: int) -> void:
	if not is_host:
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender <= 0 or not players.has(sender):
		return
	if _forge_rate_limited(sender):
		return
	if not _forge_owned_by(sender, instance_id):
		return  # Not your structure: rejected explicitly.
	if _ensure_forge_sync().call("host_remove", instance_id):
		rpc("_rpc_forge_remove", instance_id)


@rpc("any_peer", "call_remote", "reliable")
func _rpc_forge_remove(instance_id: int) -> void:
	if multiplayer.get_remote_sender_id() != 1:
		return  # Only the host may broadcast removals.
	if is_host:
		return
	_ensure_forge_sync().call("apply_remove", instance_id)


@rpc("any_peer", "call_remote", "reliable")
func _rpc_forge_request_update(instance_id: int, pos: Vector3, rot: Vector3) -> void:
	if not is_host:
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender <= 0 or not players.has(sender):
		return
	if _forge_rate_limited(sender):
		return
	if not pos.is_finite() or not rot.is_finite():
		return
	if not _forge_owned_by(sender, instance_id):
		return  # Not your structure: rejected explicitly.
	var entry: Dictionary = _ensure_forge_sync().call("host_update", instance_id, pos, rot)
	if not entry.is_empty():
		rpc("_rpc_forge_update", entry)


@rpc("any_peer", "call_remote", "reliable")
func _rpc_forge_update(entry: Dictionary) -> void:
	if multiplayer.get_remote_sender_id() != 1:
		return  # Only the host may broadcast updates.
	if is_host:
		return
	_ensure_forge_sync().call("apply_update", entry)


@rpc("any_peer", "call_remote", "reliable")
func _rpc_forge_sync(entries: Array) -> void:
	if multiplayer.get_remote_sender_id() != 1:
		return  # Only the host may broadcast the full list.
	if is_host:
		return
	_ensure_forge_sync().call("apply_snapshot", entries)
	forge_structures_synced.emit(_ensure_forge_sync().call("entry_count"))


@rpc("any_peer", "call_remote", "reliable")
func _rpc_forge_request_sync() -> void:
	if not is_host:
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender <= 0 or not players.has(sender):
		return
	rpc_id(sender, "_rpc_forge_sync", _ensure_forge_sync().call("get_wire_entries"))
