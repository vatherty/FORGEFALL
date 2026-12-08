# Studio as an MCP server — let your subscription agent drive the editor

Forgefall Studio can run as a **Model Context Protocol (MCP) server**. While
it is enabled, an external AI agent — Muse, Codex, or any other MCP
client — connects to the running Studio over HTTP on your own machine and
can see and edit the map you have open, and author library documents
(voxel assets, behavior graphs, characters, weapons) through workshop
sessions.

Why: those agents usually run on a **subscription you already pay for**. With
Studio as an MCP server, the agent subscription you have is the only bill —
no separate metered API key needed just to edit maps. (If you would rather
use an API key, the AI Assist window + `tools/studio_ai_adapter.py` remain
available; see `tools/AI_PROVIDERS.md`. The two paths share the same
validated action vocabulary and the same undo history.)

## Enabling it

- **Toolbar:** open the **AI ▾** menu in Studio's toolbar and click
  **MCP: Off**. It becomes **MCP: On :8772** and the status line shows the
  endpoint. Click again to turn it off. The server is **off by default**
  every launch.
- **Port:** default `8772`, changeable via the `workspace/mcp_port` key in
  Studio's `studio_settings.cfg`.
- **Agent-driven sessions:** set the environment variable
  `FORGEFALL_STUDIO_MCP_PORT=8772` before launching Studio and the server
  auto-starts on that port.

Endpoint: **`http://127.0.0.1:8772/mcp`** (Streamable HTTP, protocol
`2025-03-26`). A plain `GET http://127.0.0.1:8772/health` answers with the
server name and status, handy for checking it is up.

### Authentication (required)

Every request must carry the **per-session bearer token**. Turning the server
on prints it to the Output panel:

```
FORGEFALL Studio MCP: bearer token this session = <64 hex characters>
```

Send it either as a header (`Authorization: Bearer <token>`) or as a query
parameter (`.../mcp?token=<token>`) for clients that can only be given a URL.
The token is regenerated every time the server starts, so a token from a
previous session is useless. A request without it gets `401`; a request with
a browser `Origin` that is not the editor's own localhost origin gets `403`.

## Recommended workflow

For the open map:

1. `studio_get_state` — what is open, how big, what is selected, and the
   undo state (`can_undo`, `undo_label`, …).
2. `studio_list_instances` or `studio_get_instance` for the details, and
   `studio_capture_view` / `studio_capture_at` to *see* the work.
3. `studio_apply_actions` — one batch = one undoable command. Chain new
   instances through the returned `created_ids`.
4. Capture again to check the result, then `studio_save`, and
   `studio_publish_map` when the map should go live in the game.

For library documents (assets, behaviors, characters, weapons):

1. `studio_list_catalog` to find ids (invalid files are reported in
   `skipped`, never silently dropped).
2. `studio_workshop_open` → `studio_workshop_get` → `studio_workshop_apply`
   (one batch = one undoable command in the session's own history).
3. `studio_workshop_save`, then `studio_workshop_publish`.

## Map tools

| Tool | What it does |
| --- | --- |
| `studio_get_state` | Editor state: project open?, map name/id, instance count, selected instance, gizmo mode, undo/redo state, and open workshop sessions. |
| `studio_list_instances` | Every instance in the open map: id, name, kind, color, position, size. |
| `studio_get_map` | The full open map document as JSON. |
| `studio_apply_actions` | Apply 1–32 validated actions as **one undoable command** (vocabulary below). Returns `created_ids` for instances the batch minted. |
| `studio_capture_view` | A PNG of Studio's 3D viewport, so the agent can *see* the map it is editing. |
| `studio_capture_at` | A PNG from a chosen camera pose: `focus` [x, y, z], `yaw`/`pitch` in **degrees**, `distance` in metres; `restore` (default true) puts the camera back afterwards. |
| `studio_save` | Save the open map through Studio's normal save path. |
| `studio_get_selection` | The selected instance's **full** record (including `asset_id`, `marker_type`, `group_id`, `behavior_id`, `scale` — fields the list view omits), or null. |
| `studio_get_instance` | One instance's full record by id. |
| `studio_select` | Set the editor's selection by id (empty string clears). Editor state only — not an undoable edit. |
| `studio_undo` / `studio_redo` | Undo/redo the open map's last edit. The result's `changed` flag is honest: it is `false` (with a note) when there was nothing to undo or the history chain no longer matches the document — in that case, stop relying on undo for that map. |
| `studio_list_catalog` | The project's source library — maps, assets, behaviors, characters, weapons with ids and names. Optional `kind` filter. Files that fail validation are named in `skipped`. |
| `studio_publish_map` | Save, then run the same generator the Publish button runs: native scene + catalog entry under `assets/studio/generated/`. |
| `studio_open_map` | Open a saved map by id (see `studio_list_catalog`). Replaces the open map; the editor autosave protects unsaved work as usual. |
| `studio_new_map` | Create a new empty map with a name and open it. Not saved until `studio_save`. |

### Map action vocabulary (`studio_apply_actions`)

Positions/sizes snap to 0.125; colors are `#RRGGBB`; rotations are degrees.
A batch that would push the map past **10,000 instances** is refused.

| Action | Fields |
| --- | --- |
| `add_block` | `name`, `position`, `size?`, `color?` |
| `add_asset` | `asset_id` (must name a valid library asset), `name?`, `position`, `scale?`, `rotation?` |
| `add_marker` | `name?`, `position`, `marker_type` (`player_spawn`, `spawn_door`, `objective_point`, `waypoint`, `character_spawn`), `character_id?` (required for `character_spawn`, forbidden otherwise) |
| `add_light` | `name?`, `position` |
| `add_volume` | `name?`, `position`, `size?`, `volume_type?` (default `trigger`) |
| `add_navigation` | `name?`, `position`, `size?` |
| `move_instance` | `id`, `position` |
| `recolor_instance` | `id`, `color` — blocks only |
| `rename_instance` | `id`, `name` |
| `delete_instance` | `id` |
| `duplicate_instance` | `id`, `new_name?`, `position?` — the copy's id comes back in `created_ids` |
| `resize_instance` | `id`, `size` — for assets this writes `scale` |
| `rotate_instance` | `id`, `rotation` |
| `set_marker_type` | `id`, `marker_type`, `character_id?` |
| `set_volume_type` | `id`, `volume_type` |
| `assign_behavior` | `id`, `behavior_id` — must name an existing library behavior; empty string clears |
| `set_group` | `ids` (1–32, all must exist), `group_id` — empty string ungroups |

## Workshop session tools

A session is a server-side editing context for **one library document**,
independent of the editor's open map and of any workshop window. Each
session has its own undo history, persisted across Studio restarts like a
person's. Opening a session warns (but does not block) when the matching
workshop window is open on the same document in the editor — edits from
the two sides can overwrite each other on save, and the save guard below
is what catches it.

| Tool | What it does |
| --- | --- |
| `studio_workshop_open` | Open a session on a document. `surface` is `asset`, `behavior`, `character`, or `weapon`. |
| `studio_workshop_get` | The session's full current document, undo state, and unsaved flag. |
| `studio_workshop_apply` | Apply 1–32 validated actions as one undoable command (vocabularies below). Behavior `add_node` ids are server-minted and returned in `created_ids`. |
| `studio_workshop_undo` / `studio_workshop_redo` | Undo/redo in the session, with the same honest `changed` reporting as the map tools. |
| `studio_workshop_save` | Write the document to the library. **Refuses if the file changed on disk since the session opened** — the same guard the human workshops apply. |
| `studio_workshop_close` | Close the session. Refuses with unsaved changes unless `force: true`. |
| `studio_workshop_create` | Create a new library document with a name, write it, and open a session on it. Returns the new id. |
| `studio_workshop_publish` | Save (guarded), then generate the runtime form (per surface, below). |

### Asset actions

Coordinates are integers within ±256; colors are `#RRGGBB`.

`set_voxel {x, y, z, material, layer?}`, `erase_voxel {x, y, z}`,
`set_voxels {voxels: [{x, y, z, material, layer?}]}` (up to 2048),
`stamp {center, shape: Box|Sphere|Cylinder, radius 0–8, material, layer?, erase?}`,
`flood_fill {x, y, z, material}`,
`smooth {center, radius, material, layer?}`,
`deform {center, radius, offset, layer?}`,
`deform_brush {center, radius, direction, strength, layer?}`,
`set_palette_color {index, color}`, `add_palette_color {color}` (256 max),
`rename_asset {name}`, `set_pivot {pivot}`,
`add_layer {name?}` (32 max), `rename_layer {layer, name}`,
`move_layer {layer, to_index}`, `merge_layer {layer}` (merges downward),
`set_layer_visible {layer, visible}`, `set_layer_collision {layer, collision}`,
`set_collision_mode {mode: static|none|custom}`,
`add_collision_box {box: [min_x, min_y, min_z, size_x, size_y, size_z]}`,
`set_collision_box {index, box}`, `delete_collision_box {index}` (32 max),
`add_attachment {name, bone?, position?, rotation?, item_asset_id?}`,
`update_attachment {index, …}`, `delete_attachment {index}` (64 max),
`set_animation {name, keys: [{time, position}]}` — keyframed pivot
animation; name must be an identifier, 2–64 keys, times increasing within
120 s, at most 16 animations.

Not exposed for assets: reference images, thumbnails, and parts authoring
stay with the human workshop.

### Behavior actions

Node types: `ready`, `interact`, `timer`, `wait`, `toggle_visible`,
`play_animation`, `area_damage`, `emit_event`, `condition`.

`add_node {node_type, properties?, position?}` (ids are server-minted —
use `created_ids`), `delete_node {id}` (cascades its edges),
`set_node_properties {id, properties}` (full replace),
`move_node {id, position}`,
`connect {from, to, port?}` — `port` is `"true"`/`"false"` and is required
from a condition node; connecting replaces the existing flow on that
output, exactly like the human workspace,
`disconnect {from, port?}`, `rename_behavior {name}`.

The document validator enforces the graph rules on every batch: event
nodes can't be flow targets, one outgoing flow per output, condition
ports, and **no cycles**.

**Publishing a behavior writes a generated GDScript file**
(`assets/studio/generated/behaviors/<id>.gd`) compiled from the validated
graph — that is the only code generation this server performs. Agents can
never edit handwritten GDScript (e.g. `behavior_source.gd`) through any
tool; there is no such tool.

### Character / weapon actions

`set_fields {fields}` — character fields: `name`, `asset_id`, `weapon_id`,
`health`, `auto_fire`, `sight_range`, `move_speed`, `stride_length`,
`swing_degrees`; weapon fields: `name`, `asset_id`, `damage`, `range`,
`cooldown`, `magazine`, `muzzle`. `asset_id`/`weapon_id` must be empty or
name an existing, valid library document. `id`, `kind`, and `version` are
never editable; unknown fields are refused, not stored.

Characters also take `upsert_part {part: {name, parent, position, size,
color, limb?}}` (keyed on name; part names are identifiers; `limb` is one
of `leg_left`, `leg_right`, `arm_left`, `arm_right`, `body`) and
`delete_part {name}` — refused while another part names it as parent
("Reparent child parts before deleting this part").

### Publishing, per surface

- **Asset:** runs the project generator — native scene + catalog entry.
- **Behavior:** compiles in-process to the generated script named above.
- **Character / weapon:** runs the content generator. Ordering is
  enforced: publish a character's **asset and weapon first** (and a
  weapon's visual asset first), or the publish fails with a message
  saying exactly that.

## Hard limits and refusals

- **No deletion of library documents exists.** There is no tool or action
  that deletes an asset, behavior, character, weapon, or map file, in any
  form. (Deleting *instances* in a map and *nodes/parts* inside a document
  is normal editing and is undoable.)
- **No handwritten GDScript editing.** See behavior publishing above.
- Batches are atomic: one invalid action refuses the whole batch, and the
  document is left untouched.
- Saves refuse when the file changed on disk since the session (or map)
  was opened.

## Connecting a client

Muse:

```sh
Muse mcp add --transport http forgefall-studio \
  "http://127.0.0.1:8772/mcp?token=<token-from-the-Output-panel>"
# or, if your client supports headers:
Muse mcp add --transport http forgefall-studio http://127.0.0.1:8772/mcp \
  --header "Authorization: Bearer <token>"
```

Codex — add to `~/.codex/config.toml`:

```toml
[mcp_servers.forgefall-studio]
url = "http://127.0.0.1:8772/mcp?token=<token-from-the-Output-panel>"
# or:
# headers = { Authorization = "Bearer <token>" }
```

Then, in your agent session, just ask it to work on the open map — e.g.
*"Use the forgefall-studio tools: look at the current view, then build a
small watchtower at the north edge."* The agent reads the state and instance
list, looks at the capture, applies actions, and can check its work with
another capture.

## Security, honestly

- The server binds **127.0.0.1 only** — nothing off your machine can reach it.
- It is **off by default**; you turn it on per session from the toolbar.
- It requires a **per-session bearer token** (printed to the Output panel
  when it starts, regenerated each run). Without it every request is `401`,
  so a random local process — or a web page hitting loopback — cannot drive
  the editor. Requests carrying a non-localhost browser `Origin` are
  rejected with `403` (DNS-rebinding defence).
- What the token does **not** buy you: it is printed to the Output panel and
  travels in plaintext over loopback, so any process that can read your
  screen or the editor log can use it for that session. It is a boundary
  against drive-by access, not against a compromised local account. Turn the
  server off when you are done.
- The blast radius is deliberately bounded: agents can only use the tools
  above, every edit goes through a validator (nothing outside the action
  vocabularies can be applied), and **every apply is a single undoable
  command** — Ctrl+Z in the editor, or the session undo tools, review or
  revert anything an agent did. Saving goes through the same changed-on-disk
  refusal the human surfaces use, and library deletion and handwritten-code
  editing do not exist in the surface at all.
