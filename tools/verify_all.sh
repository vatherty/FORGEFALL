#!/usr/bin/env bash
# tools/verify_all.sh — run every headless verification suite.
#
# Usage: ./tools/verify_all.sh [PROJECT_DIR] [--list] [--filter REGEX]
#
# Each tools/verify_*.gd is a `extends SceneTree` script that drives the real
# code and calls quit(non-zero) on failure. This runner executes them one at
# a time (they share user:// and the .godot cache, so they must not run
# concurrently), prints a PASS/FAIL line per suite, and exits 1 if ANY suite
# failed OR produced no verdict.
#
# "No verdict" matters: a suite that crashes before printing its summary is
# a failure, not a skip. Environment-dependent suites may print SKIP lines of
# their own; that is their business, not this runner's.
#
# Runner-level repairs (2026-12-08 triage): an import pass runs before the
# suites (a stale/missing .godot cache is an environment failure, not a
# code failure); verify_netcode.gd is routed through verify_netcode.sh
# (it needs two real processes); verify_settings.gd and
# verify_screen_effects.gd get the isolated XDG_DATA_HOME dirs their own
# headers demand; verify_studio_linked.gd is excluded (a parameterised
# helper for studio/verify_asset_pipeline.gd, not a zero-arg suite).
set -uo pipefail

PROJ=""
FILTER=""
LIST_ONLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --list) LIST_ONLY=1 ;;
        --filter) shift; FILTER="${1:-}" ;;
        *) PROJ="$1" ;;
    esac
    shift
done
if [ -z "$PROJ" ]; then
    PROJ="$(cd "$(dirname "$0")/.." && pwd)"
fi
GODOT="${GODOT:-godot}"
TIMEOUT_SEC="${VERIFY_TIMEOUT_SEC:-300}"

if [ ! -f "$PROJ/project.godot" ]; then
    echo "ERROR: no project.godot in $PROJ" >&2
    exit 2
fi
if ! command -v "$GODOT" >/dev/null 2>&1; then
    echo "ERROR: no Godot binary ('$GODOT' not on PATH; set GODOT=...)." >&2
    exit 2
fi

mapfile -t SUITES < <(cd "$PROJ" && ls tools/verify_*.gd 2>/dev/null | sort)
if [ "${#SUITES[@]}" -eq 0 ]; then
    echo "ERROR: no tools/verify_*.gd suites found." >&2
    exit 2
fi

# Excluded from the generic enumeration: verify_studio_linked.gd takes
# two user args (map path + expected index count) from
# studio/verify_asset_pipeline.gd. Run with zero args it can only
# quit(1) silently — a guaranteed false failure.
KEPT=()
for s in "${SUITES[@]}"; do
    [ "$s" = "tools/verify_studio_linked.gd" ] && continue
    KEPT+=("$s")
done
SUITES=("${KEPT[@]}")

if [ -n "$FILTER" ]; then
    FILTERED=()
    for s in "${SUITES[@]}"; do
        if printf '%s' "$s" | grep -Eq "$FILTER"; then FILTERED+=("$s"); fi
    done
    SUITES=("${FILTERED[@]}")
fi

if [ "$LIST_ONLY" -eq 1 ]; then
    printf '%s\n' "${SUITES[@]}"
    exit 0
fi

# Import pass before any suite runs: suites load imported resources,
# and a checkout whose .godot import cache is stale or missing fails
# them for environment reasons (missing .ctex/.scn files), not code
# reasons. One pass up front makes the cache a runner guarantee.
echo "== import pass =="
timeout -k 5 "$TIMEOUT_SEC" "$GODOT" --headless --path "$PROJ" --import >/dev/null 2>&1
import_rc=$?
if [ "$import_rc" -ne 0 ]; then
    echo "WARNING: import pass exited $import_rc — continuing; suites will surface any real import errors" >&2
fi

echo "== FORGEFALL verification suites (${#SUITES[@]}) =="
echo "godot: $(command -v "$GODOT")"

PASS=0
FAIL=0
FAILED_NAMES=()
for suite in "${SUITES[@]}"; do
    res="res://${suite}"
    name="${suite#tools/}"
    out_file="$(mktemp)"
    # Per-suite invocation repairs: verify_netcode.gd needs two real
    # processes (host + client), so it routes through its shell
    # harness; verify_settings.gd / verify_screen_effects.gd refuse
    # to run against real user data by design and get the isolated
    # XDG_DATA_HOME dirs their headers document.
    suite_env=()
    case "$name" in
        verify_settings.gd) suite_env=(XDG_DATA_HOME=/tmp/forge-settings-verification) ;;
        verify_screen_effects.gd) suite_env=(XDG_DATA_HOME=/tmp/forge-effects-verification) ;;
    esac
    # -k is REQUIRED: Godot here may be launched through a wrapper (Flatpak),
    # and a plain TERM to the wrapper does not reach the sandboxed godot-bin
    # child. Without it a slow suite leaves an orphan that starves every
    # later suite and turns one timeout into a cascade.
    if [ "$name" = "verify_netcode.gd" ]; then
        timeout -k 5 "$TIMEOUT_SEC" env GODOT="$GODOT" "${suite_env[@]}" bash "$PROJ/tools/verify_netcode.sh" >"$out_file" 2>&1
    else
        timeout -k 5 "$TIMEOUT_SEC" env "${suite_env[@]}" "$GODOT" --headless --path "$PROJ" --script "$res" >"$out_file" 2>&1
    fi
    rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
        # Belt and braces: kill the sandboxed child by its unique script path
        # (sequential runner, so this pattern cannot hit another suite).
        pkill -9 -f -- "script $res" 2>/dev/null || true
        sleep 1
    fi
    # A suite "passed" only if it exited 0, printed SOME completion marker
    # (proving it ran to the end rather than dying silently), and printed no
    # hard failure marker. Summary formats differ across 90+ suites, so the
    # completion match is deliberately broad — but an explicit "FAIL:" line
    # is authoritative even when a suite forgot to set its exit code.
    verdict="$(grep -Ei 'summary|all checks passed|checks,|checked|pass(ed)?[[:space:]:]' "$out_file" | tail -1 || true)"
    failure_line="$(grep -E '(^|[[:space:]])FAIL(ED|URE)?:|FAILURES PRESENT|CHECK\(S\) FAILED' "$out_file" | tail -1 || true)"
    if [ "$rc" -eq 0 ] && [ -n "$verdict" ] && [ -z "$failure_line" ]; then
        PASS=$((PASS + 1))
        printf 'PASS  %s  (%s)\n' "$name" "$verdict"
    else
        FAIL=$((FAIL + 1))
        FAILED_NAMES+=("$name")
        if [ "$rc" -eq 124 ]; then
            printf 'FAIL  %s  (timed out after %ss)\n' "$name" "$TIMEOUT_SEC"
        elif [ -n "$failure_line" ]; then
            printf 'FAIL  %s  (%s)\n' "$name" "$failure_line"
        elif [ -z "$verdict" ]; then
            printf 'FAIL  %s  (no completion marker; exit %s)\n' "$name" "$rc"
        else
            printf 'FAIL  %s  (exit %s)\n' "$name" "$rc"
        fi
        # Surface the useful tail so a CI log explains itself.
        grep -E 'FAIL|ERROR|SCRIPT ERROR' "$out_file" | head -8 | sed 's/^/        /' || true
    fi
    rm -f "$out_file"
done

echo
echo "SUITES: $PASS passed, $FAIL failed, $((PASS + FAIL)) total"
if [ "$FAIL" -gt 0 ]; then
    echo "FAILED: ${FAILED_NAMES[*]}" >&2
    exit 1
fi
exit 0
