# Overnight notes — 2026-12-02

Short notes for systems that landed with the v0.6.10 feel wave and the
phase-1 fixes after it. Each note describes the shipped behaviour only.

## Boss HP bar (Warlord)

- In waves mode the Warlord boss spawns exactly once on every 8th wave
  (waves 8, 16, 24, ...). While a boss is alive, the HUD shows a boss bar
  at centre-top, under the score/wave topbar; it is hidden at all other
  times.
- The bar binds to the live boss in the `boss` group (fallback: an
  `enemy`-group body whose `type_id` is `warlord`). Only an active,
  not-dead body counts, so a parked pooled boss never shows the bar.
  The boss is re-scanned every 0.25 s and its HP is read every frame.
- The bar shows the boss's display name (fallback "WARLORD"), a
  `PHASE n` label, a red fill for the HP fraction, and three phase
  pips: gold once that phase is reached, dim gunmetal before. The
  phase comes from the boss's own `phase()` (HP-fraction based:
  phase 2 at or below 0.66 HP, phase 3 at or below 0.33 HP).

## Team Deathmatch topbar

- The HUD topbar's default format is `WAVE %d — SCORE %d`. Team
  Deathmatch has no waves, so both TDM variants use their own format
  instead: `ALPHA %d — %d BRAVO — FIRST TO %d`.
- Single-player TDM reads team scores and the score limit from
  BotTDM's state. Multiplayer TDM (`mp_tdm`) reads the same numbers
  from NetMatch's already-replicated team scores and score limit
  (fallback limit 25 when no NetMatch is present). The MP branch is
  display only: it adds no new sync and no new RPCs.

## Footstep surfaces

- Footstep sounds come in three surfaces: `concrete`, `dirt` and
  `metal` (`Sfx.play_footstep()` maps each to its own clip set).
- Convention: a walkable collision body may carry a surface tag via
  `set_meta("surface", ...)` with one of those three values. Map
  builders stamp their shared collision root and ground apron with
  the map's default, and any individual body may override it with
  its own tag (for example a metal catwalk body).
- Per step, the player resolves the surface in order: (1) the floor
  collider's `surface` metadata (the collider, its owner, or the
  collision shape), (2) the live map builder's `default_surface`,
  (3) `concrete` — so untagged maps (Studio / custom) sound exactly
  as before.
- Per-map defaults: Factory and Foundry are `metal`, Dustline is
  `dirt`, and Cinder City, Outpost, Tower Defense and Zombies Flat
  are `concrete`.

## Loadout picker WEIGHT readout

- The loadout picker shows a `WEIGHT` label under each weapon
  dropdown (primary and secondary), formatted like `WEIGHT 10.5`,
  and it refreshes live as the selection changes.
- The value is the weapon's effective weight from the Loadouts store
  (the Arsenal `weight` stat). Weapons with no weight stat (Forge /
  mod customs) show their effective fallback weight of 5.0. The
  label reads `WEIGHT —` only when the store itself is unavailable.
