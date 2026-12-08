# tuning.gd — FORGEFALL run-economy and update constants.
# Purpose: the small set of values that are genuinely GLOBAL and read from
# more than one system, so they need one owner. That is the run economy
# (killstreak thresholds, score awards, Forge budget) and the auto-updater
# (base URL, timeout, fallback version code).
#
# WHAT THIS FILE IS NOT — and used to pretend to be:
# It previously carried ~185 "mirror" constants for player movement,
# weapon feel, enemy stats, map geometry, UI timing, audio and touch, each
# with a comment saying the live copy was elsewhere. Nothing read those
# mirrors, so editing them changed nothing, and several had silently drifted
# from the values they claimed to describe (the Rusher was documented 70 HP
# / 7x6 pellets and shipped 60 HP / 6x6; the grapple reel was documented
# 10 m/s and shipped 16 m/s). They were removed: the live value next to its
# system is the only value. If you need a knob that two systems must agree
# on, add it here AND make both systems read it — never a copy.
#
# Connections: class_name Tuning, read by scripts/core/game_state.gd (run
# economy) and scripts/core/update_manager*.gd / update_integrity.gd
# (updater). Pure constants — no state.
class_name Tuning
extends RefCounted

#region Run economy — read by game_state.gd and the HUD/killstreak code

## Killstreak unlock thresholds: UAV at 3, Airstrike at 5, Attack Chopper at 7.
const KILLSTREAK_THRESHOLDS := [3, 5, 7]
## Killstreak display names in slot order (indices 0/1/2).
const KILLSTREAK_NAMES := ["UAV", "Airstrike", "Attack Chopper"]

## Score for a normal kill.
const SCORE_KILL := 100
## Score for a headshot kill.
const SCORE_HEADSHOT_KILL := 150

## Forge build-budget granted at the start of every run.
const FORGE_START_BUDGET := 300
## Budget trickle granted per wave cleared (keeps the Forge usable all run).
const FORGE_BUDGET_PER_WAVE := 50

#endregion

#region Auto-updater — read by update_manager.gd, update_manager_pc.gd

## Base URL of the update server (GitHub Pages, HTTPS).
## EMPTY = the updater is fully disabled: no checks, no nagging, the Options
## "check for updates" button just reports "not configured".
## The managers append "/version.json" (Android) or "/version_pc.json" (PC);
## download URLs inside the manifest must be https on this host or one of
## UpdateIntegrity.EXTRA_ALLOWED_HOSTS.
const UPDATE_BASE_URL := "https://vatherty.github.io/Forgefall-updates/"
## Seconds before the version check gives up. Non-blocking; silent on failure.
const UPDATE_TIMEOUT_SEC := 8
## Installed version code used when the ForgeUpdater Android plugin is absent
## (desktop/editor builds). KEEP IN SYNC with export_presets.cfg version/code.
const FALLBACK_VERSION_CODE := 49

#endregion
