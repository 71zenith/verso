#!/usr/bin/env bash
# tests/test_commands_c.sh — behavioral IPC assertions for the remaining
# S/N commands not covered by the other harnesses.
#
# Y COVERAGE (real IPC socket; no wtype / compositor interaction):
#   1. image/fullscreen-toggle — open the image viewer, read the :fullscreen
#      flag from (frame/chrome/state), run the command twice and assert the
#      flag flips false -> true -> false. This closes the gap that previously
#      forced tests/test_ui_visual_nsxiv.sh to skip the flag assertion: the
#      getter now exists (src/janet/bindings.cpp:161), so no skip is needed.
#
# DOCUMENTED SKIPS (no duplicate assertions here):
#   - ocr/run-region, interactive drag branch: headless IPC cannot drag a
#     pointer across a page; the explicit page/bbox branch is already asserted
#     behaviorally in tests/test_ipc_e2e.sh section 17d.
#   - comix/search: its first picker intentionally opens with :items @[] and
#     the result items arrive only from the signed live comix.to API. Both
#     comix/api-base and comix/key-cache-file are module constants that cannot
#     be `set` from IPC ("cannot set constant"), so a deterministic mock API
#     is not injectable without editing runtime (this file is the only
#     writable path). tests/test_pickers_grid.sh and tests/test_portal_dbus.py
#     cover other pickers / the D-Bus file portal, not this signed API flow.
#   - theme/select: behavioral coverage is owned by the other agent's section
#     18 harness; tests/test_ipc_e2e.sh only asserts registry/key presence via
#     tests/fixtures/v04_command_surface.janet. Skipped to avoid duplication.
#   - log/close, log/point-copy, log/visual-copy: already asserted in
#     tests/test_ipc_e2e.sh sections 17e/17f/17g.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT_DIR/build/verso"
FIXTURES="$ROOT_DIR/build/test_fixtures"
PNG="$FIXTURES/sample.png"

TMP_ROOT="$(mktemp -d /tmp/verso-cmds-c-XXXXXX)"
SOCK="$TMP_ROOT/verso.sock"
DB="$TMP_ROOT/verso.db"
IMG_DIR="$TMP_ROOT/images"
export XDG_CONFIG_HOME="$TMP_ROOT/cfg"
export XDG_CACHE_HOME="$TMP_ROOT/cache"
export XDG_DATA_HOME="$TMP_ROOT/data"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$IMG_DIR"

export VERSO_DB_PATH="$DB"
export VERSO_RUNTIME_DIR="$ROOT_DIR/runtime"
export VERSO_TEST_MODE=1
export VERSO_NO_AUTO_DOWNLOAD=1
export VERSO_AUDIO_NULL=1
export USER="${USER:-reader}"

DAEMON_PID=""
FAILED=0
PASSED=()
FAILED_ASSERTS=()
SKIPPED=()
POLL_DELAY=0.05
POLL_TRIES=160

# ---------------------------------------------------------------------------
# reporting / cleanup (FINAL report is always printed, success or failure)
# ---------------------------------------------------------------------------
cleanup() {
    set +e
    if [[ -n "$SOCK" ]]; then
        "$BIN" --client --socket "$SOCK" -e '(ipc/daemon/quit)' >/dev/null 2>&1
    fi
    sleep 0.2
    if [[ -n "$DAEMON_PID" ]]; then
        kill -TERM "$DAEMON_PID" 2>/dev/null
        for _ in $(seq 1 40); do kill -0 "$DAEMON_PID" 2>/dev/null || break; sleep 0.05; done
        kill -9 "$DAEMON_PID" 2>/dev/null
        wait "$DAEMON_PID" 2>/dev/null
    fi
    pkill -9 -f -- "--daemon-child --socket $SOCK" 2>/dev/null
    if [[ "$FAILED" -ne 0 ]]; then
        KEEP="/tmp/opencode/verso-cmds-c-FAIL-$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$KEEP" 2>/dev/null
        cp "$TMP_ROOT/daemon.out" "$TMP_ROOT/daemon.err" "$KEEP/" 2>/dev/null
        echo "FAIL ARTIFACTS: $KEEP" >&2
    fi
    rm -rf "$TMP_ROOT"
}

report() {
    local rc=$?
    trap - EXIT
    [[ "$rc" -ne 0 || "$FAILED" -ne 0 ]] && FAILED=1
    echo "================ test_commands_c.sh report ================"
    echo "final rc=$rc"
    echo "commands with Y behavioral coverage:"
    echo "  - image/fullscreen-toggle"
    echo "passed assertions (${#PASSED[@]}):"
    if [[ ${#PASSED[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${PASSED[@]}"; fi
    echo "failed assertions (${#FAILED_ASSERTS[@]}):"
    if [[ ${#FAILED_ASSERTS[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${FAILED_ASSERTS[@]}"; fi
    echo "documented skips (${#SKIPPED[@]}):"
    if [[ ${#SKIPPED[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${SKIPPED[@]}"; fi
    echo "==========================================================="
    cleanup
    exit "$FAILED"
}
trap report EXIT

pass() { PASSED+=("$1"); echo "[PASS] $1"; }
bad() {
    local label="$1" detail="${2:-}"
    if [[ -n "$detail" ]]; then
        FAILED_ASSERTS+=("$1 ($detail)")
        echo "FAIL: $1 ($detail)" >&2
    else
        FAILED_ASSERTS+=("$1")
        echo "FAIL: $1" >&2
    fi
    FAILED=1
}
skip() { SKIPPED+=("$1"); echo "[SKIP] $1"; }
fail() { echo "FAIL: $*" >&2; FAILED=1; exit 1; }
note() { echo "[INFO] $*"; }

# ---------------------------------------------------------------------------
# IPC helpers (same contract as tests/test_commands_b.sh)
# ---------------------------------------------------------------------------
evq() { "$BIN" --client --socket "$SOCK" -e "$1" 2>&1; }
raw_ev() { "$BIN" --client --socket "$SOCK" -e "$1" 2>/dev/null; }

# Fatal IPC/Janet errors during setup must abort loudly, not be swallowed.
ev() {
    local out rc
    out=$(evq "$1"); rc=$?
    if [[ "$rc" -ne 0 || "$out" == ERROR:* || "$out" == verso:* ]]; then
        fail "IPC eval failed: $1 => [$out]"
    fi
    printf '%s' "$out"
}

unquote() {
    local s="$1"
    s=${s#\"}
    s=${s%\"}
    printf '%s' "$s"
}

check() { # check <label> <janet-expr-returning-bool>
    local label="$1" expr="$2" out rc
    out=$(evq "$expr"); rc=$?
    if [[ "$rc" -eq 0 && "$out" == "true" ]]; then
        pass "$label"
        return 0
    fi
    bad "$label" "expr=[$expr] rc=$rc out=[$out]"
    return 1
}

wait_check() { # wait_check <label> <janet-expr> [tries]
    local label="$1" expr="$2" tries="${3:-$POLL_TRIES}" out="" i
    for ((i = 1; i <= tries; i++)); do
        out=$(raw_ev "$expr" 2>/dev/null) || true
        [[ "$out" == "true" ]] && { pass "$label"; return 0; }
        sleep "$POLL_DELAY"
    done
    bad "$label" "timed out after ${tries} polls; expr=[$expr] last=[$out]"
    return 1
}

command_registered() {
    [[ "$(raw_ev "(not (nil? (get commands/registry \"$1\")))" 2>/dev/null)" == "true" ]]
}

require_cmd() {
    command_registered "$1" && return 0
    bad "command registered: $1" "missing from commands/registry"
    return 1
}

assert_alive() {
    kill -0 "$DAEMON_PID" 2>/dev/null || fail "daemon died at ${1:-checkpoint}"
    [[ "$(raw_ev true 2>/dev/null)" == "true" ]] || fail "daemon not answering IPC at ${1:-checkpoint}"
}

start_daemon() {
    local ready=0
    for _ in $(seq 1 60); do
        setsid "$BIN" --daemon-child --socket "$SOCK" >"$TMP_ROOT/daemon.out" 2>"$TMP_ROOT/daemon.err" < /dev/null &
        DAEMON_PID=$!
        for _ in $(seq 1 100); do
            kill -0 "$DAEMON_PID" 2>/dev/null || break
            if [[ "$(raw_ev true 2>/dev/null)" == "true" ]]; then ready=1; break; fi
            sleep "$POLL_DELAY"
        done
        [[ "$ready" -eq 1 ]] && break
        if grep -qE 'Text file busy|Permission denied|janet error|parse error|compile error|unknown symbol' \
                "$TMP_ROOT/daemon.err" 2>/dev/null; then
            DAEMON_PID=""
            sleep 1
            continue
        fi
        break
    done
    if [[ "$ready" -ne 1 ]]; then
        echo "--- daemon.err ---" >&2
        tail -40 "$TMP_ROOT/daemon.err" >&2
        fail "daemon did not become ready at $SOCK"
    fi
    DAEMON_PID=$(pgrep -f -- "--daemon-child --socket $SOCK" | head -1)
    [[ -n "$DAEMON_PID" ]] || fail "cannot locate --daemon-child process"
}

# ---------------------------------------------------------------------------
# preflight + startup
# ---------------------------------------------------------------------------
for _ in $(seq 1 120); do
    [[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 && break
    sleep 0.5
done
[[ -x "$BIN" ]] || fail "verso binary not executable: $BIN"
[[ -f "$PNG" ]] || fail "missing fixture: $PNG"
cp "$PNG" "$IMG_DIR/a.png"
cp "$PNG" "$IMG_DIR/b.jpg"
start_daemon
ev '(ipc/open-default)' >/dev/null
[[ "$(raw_ev true 2>/dev/null)" == "true" ]] || fail "IPC not answering after startup"
note "daemon pid=$DAEMON_PID socket=$SOCK tmp=$TMP_ROOT"

require_cmd image/fullscreen-toggle || true
require_cmd image/open || true

# Document the skipped items in the live report as well as in the header.
skip "ocr/run-region interactive drag: headless IPC has no pointer drag; explicit page/bbox branch covered in test_ipc_e2e.sh section 17d"
skip "comix/search: typed-query picker with signed live comix.to API; api-base/key-cache-file are IPC constants, so no deterministic mock is injectable; other picker/portal harnesses do not cover it"
skip "theme/select: behavioral coverage owned by another agent's section 18 harness; skipped to avoid duplication"
skip "log/close, log/point-copy, log/visual-copy: covered in test_ipc_e2e.sh sections 17e/17f/17g"

# ---------------------------------------------------------------------------
# 1. image/fullscreen-toggle — assert the native chrome flag flips twice.
# ---------------------------------------------------------------------------
note "=== 1. image/fullscreen-toggle ==="

# Open a real image viewer (directory -> gallery, then the full image canvas).
IMG_BID=$(ev "(image/open \"$IMG_DIR\")")
IMG_BID=$(unquote "$IMG_BID")
[[ "$IMG_BID" =~ ^[0-9]+$ ]] || fail "image/open did not return a numeric buffer id: [$IMG_BID]"
wait_check "image viewer loaded the fixture directory" '(> (image-viewer/state :total) 0)' "$POLL_TRIES"

ev '(commands/run "image/toggle")' >/dev/null
CUR_TYPE=$(raw_ev '(buf/state/type (pane/buffer/get (pane/focus/current)))')
[[ "$CUR_TYPE" == ':canvas' ]] || fail "image/toggle did not focus the image canvas: [$CUR_TYPE]"

FID=$(raw_ev '(string (frame/window/current))')
FID=$(unquote "$FID")
[[ "$FID" =~ ^[0-9]+$ ]] || fail "frame/window/current did not return a numeric frame id: [$FID]"

# Deterministic starting point: the native setter is the ground truth and the
# chrome-state getter must observe it. Normalize before the command runs.
ev "(frame/fullscreen/set $FID false)" >/dev/null
check "fullscreen flag is observable and false before the first toggle" \
      "(= (get (frame/chrome/state $FID) :fullscreen) false)"

CMD1=$(ev '(commands/run "image/fullscreen-toggle")')
[[ "$CMD1" == "true" ]] && pass "image/fullscreen-toggle returned true (1st run)" \
                         || bad "image/fullscreen-toggle returned true (1st run)" "out=[$CMD1]"
check "image/fullscreen-toggle set :fullscreen to true" \
      "(= (get (frame/chrome/state $FID) :fullscreen) true)"

CMD2=$(ev '(commands/run "image/fullscreen-toggle")')
[[ "$CMD2" == "true" ]] && pass "image/fullscreen-toggle returned true (2nd run)" \
                         || bad "image/fullscreen-toggle returned true (2nd run)" "out=[$CMD2]"
check "image/fullscreen-toggle restored :fullscreen to false" \
      "(= (get (frame/chrome/state $FID) :fullscreen) false)"

# Leave the frame in the state we found it in before cleanup.
ev "(frame/fullscreen/set $FID false)" >/dev/null

# ---------------------------------------------------------------------------
# final sanity + result
# ---------------------------------------------------------------------------
assert_alive "final"
check "final: daemon still answers IPC" 'true'

if [[ "$FAILED" -ne 0 || ${#FAILED_ASSERTS[@]} -gt 0 ]]; then
    echo "FAIL: ${#FAILED_ASSERTS[@]} assertion(s) failed; see report above" >&2
    exit 1
fi
echo "[PASS] all commands_c behavior assertions passed"
exit 0
