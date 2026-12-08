#!/usr/bin/env bash
# tools/verify.sh — FORGEFALL project sanity check.
#
# Usage: ./tools/verify.sh [PROJECT_DIR] [--suites]
#   PROJECT_DIR defaults to the repository root (parent of tools/).
#   --suites also runs every tools/verify_*.gd headless suite (slow).
#
# Exit codes (the contract — this script used to always exit 0, which made
# every CI caller green regardless of what broke):
#   0  import + every script compiled
#   1  a script failed to compile, or the project is unusable
#   2  usage / environment problem (no project, no godot binary)
#
# The Godot binary is `godot` on PATH, or $GODOT (e.g. a Flatpak wrapper or
# an absolute path to a downloaded editor build).
set -uo pipefail

PROJ=""
RUN_SUITES=0
for arg in "$@"; do
    case "$arg" in
        --suites) RUN_SUITES=1 ;;
        *) PROJ="$arg" ;;
    esac
done
if [ -z "$PROJ" ]; then
    PROJ="$(cd "$(dirname "$0")/.." && pwd)"
fi

GODOT="${GODOT:-godot}"

echo "== FORGEFALL verify =="
echo "project dir: $PROJ"

if [ ! -f "$PROJ/project.godot" ]; then
    echo "ERROR: no project.godot in $PROJ" >&2
    exit 2
fi

if ! command -v "$GODOT" >/dev/null 2>&1; then
    echo "ERROR: no Godot binary found ('$GODOT' not on PATH)." >&2
    echo "       Set GODOT=/path/to/godot (4.7.x required)." >&2
    exit 2
fi

echo "godot: $(command -v "$GODOT") ($("$GODOT" --version 2>/dev/null | head -1))"

echo "--- headless import ---"
"$GODOT" --headless --path "$PROJ" --import
IMPORT_RC=$?
# --import can return non-zero on benign import warnings (e.g. a texture
# whose .import cache is being rebuilt). It is not the authority on whether
# the code is sound; check_scripts.gd is. Report it, do not fail on it.
if [ "$IMPORT_RC" -ne 0 ]; then
    echo "WARNING: import exited $IMPORT_RC (continuing; compile check is authoritative)"
fi

CHECK_SCRIPT="$PROJ/tools/check_scripts.gd"
if [ ! -f "$CHECK_SCRIPT" ]; then
    echo "ERROR: tools/check_scripts.gd is missing — cannot verify scripts." >&2
    exit 1
fi

echo "--- compiling every script (tools/check_scripts.gd) ---"
"$GODOT" --headless --path "$PROJ" --script "res://tools/check_scripts.gd"
CHECK_RC=$?
if [ "$CHECK_RC" -ne 0 ]; then
    echo "FAIL: scripts/check failed (exit $CHECK_RC)." >&2
    exit 1
fi

echo "OK: every script compiled."

# Studio is a separate Godot project with its own res:// root, so the walker
# above skips it by design. Compile it with its own checker instead of
# leaving ~500 KB of editor code ungated.
if [ -f "$PROJ/studio/check_scripts.gd" ]; then
    echo "--- compiling Studio (separate project) ---"
    "$GODOT" --headless --path "$PROJ/studio" --script "res://check_scripts.gd"
    STUDIO_RC=$?
    if [ "$STUDIO_RC" -ne 0 ]; then
        echo "FAIL: Studio scripts/check failed (exit $STUDIO_RC)." >&2
        exit 1
    fi
    echo "OK: every Studio script compiled."
fi

if [ "$RUN_SUITES" -eq 1 ]; then
    echo "--- running headless verification suites ---"
    if ! "$PROJ/tools/verify_all.sh" "$PROJ"; then
        echo "FAIL: one or more verification suites failed." >&2
        exit 1
    fi
fi

echo "== verify done =="
exit 0
