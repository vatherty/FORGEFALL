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

echo "== FORGEFALL verification suites (${#SUITES[@]}) =="
echo "godot: $(command -v "$GODOT")"

PASS=0
FAIL=0
FAILED_NAMES=()
for suite in "${SUITES[@]}"; do
    res="res://${suite}"
    name="${suite#tools/}"
    out_file="$(mktemp)"
    # -k is REQUIRED: Godot here may be launched through a wrapper (Flatpak),
    # and a plain TERM to the wrapper does not reach the sandboxed godot-bin
    # child. Without it a slow suite leaves an orphan that starves every
    # later suite and turns one timeout into a cascade.
    timeout -k 5 "$TIMEOUT_SEC" "$GODOT" --headless --path "$PROJ" --script "$res" >"$out_file" 2>&1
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
