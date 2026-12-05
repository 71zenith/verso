#!/usr/bin/env bash
# tests/support/ipc_harness.sh — shared scaffolding for IPC-only command tests.
#
# Source this AFTER setting any of the optional parameters below:
#   UI_IPC_TAG           short tag for TMP_ROOT / failure artifacts (default: ipc)
#   UI_IPC_FIXTURES      fixture dir relative to ROOT_DIR (default: build/test_fixtures)
#   UI_IPC_FAIL_TAG      failure artifact tag (default: UI_IPC_TAG)
#   UI_IPC_REPORT_NAME   name shown in the report banner (default: caller's basename)
#   UI_IPC_WITH_IMG_DIR=1  also create $TMP_ROOT/images and export IMG_DIR
#   UI_IPC_SHOW_BUGS=1     print the "product bugs / unasserted commands" section
#   UI_IPC_SHOW_SKIPPED=1  print the "documented skips" section
#   UI_IPC_COVERAGE_LINE   optional "commands with Y behavioral coverage" line
#
# Provides ROOT_DIR/BIN/FIXTURES/TMP_ROOT/SOCK/DB, XDG/VERSO env, counters,
# pass/bad/bug/skip/fail/note, cleanup/report (installed as the EXIT trap), and
# the IPC helpers ipc/ev/raw_ev/evq/unquote/check/assert_true/wait_check/
# wait_ipc_true/command_registered/require_cmd/assert_alive/start_daemon.

# Globals and parameters here are consumed by the scripts that source this file.
# shellcheck disable=SC2034
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BIN="$ROOT_DIR/build/verso"
FIXTURES="$ROOT_DIR/${UI_IPC_FIXTURES:-build/test_fixtures}"

TMP_ROOT="$(mktemp -d "/tmp/verso-${UI_IPC_TAG:-ipc}-XXXXXX")"
SOCK="$TMP_ROOT/verso.sock"
DB="$TMP_ROOT/verso.db"
export XDG_CONFIG_HOME="$TMP_ROOT/cfg"
export XDG_CACHE_HOME="$TMP_ROOT/cache"
export XDG_DATA_HOME="$TMP_ROOT/data"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME"
if [[ "${UI_IPC_WITH_IMG_DIR:-0}" -eq 1 ]]; then
    IMG_DIR="$TMP_ROOT/images"
    mkdir -p "$IMG_DIR"
fi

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
BUGS=()
SKIPPED=()
POLL_TRIES=160
POLL_DELAY=0.05

UI_IPC_FAIL_TAG="${UI_IPC_FAIL_TAG:-${UI_IPC_TAG:-ipc}}"
UI_IPC_REPORT_NAME="${UI_IPC_REPORT_NAME:-$(basename "${BASH_SOURCE[1]:-ipc}")}"

# ---------------------------------------------------------------------------
# deterministic wait helpers (condition polls, never fixed sleeps)
# ---------------------------------------------------------------------------
wait_for_socket() { # wait_for_socket <sock-path> [tries]
    local sock="$1" tries="${2:-$POLL_TRIES}" i
    for ((i = 1; i <= tries; i++)); do
        [[ -S "$sock" ]] && return 0
        sleep "$POLL_DELAY"
    done
    return 1
}

wait_for_eval() { # wait_for_eval <janet-expr> [expected=true] [tries]
    local expr="$1" expected="${2:-true}" tries="${3:-$POLL_TRIES}" out="" i
    for ((i = 1; i <= tries; i++)); do
        out=$(raw_ev "$expr" 2>/dev/null) || out=""
        [[ "$out" == "$expected" ]] && return 0
        sleep "$POLL_DELAY"
    done
    return 1
}

wait_for_no_process() { # wait_for_no_process <pid-or-pattern> [tries]
    local target="$1" tries="${2:-40}" i
    for ((i = 1; i <= tries; i++)); do
        if [[ "$target" =~ ^[0-9]+$ ]]; then
            kill -0 "$target" 2>/dev/null || return 0
        else
            pgrep -f -- "$target" >/dev/null 2>&1 || return 0
        fi
        sleep "$POLL_DELAY"
    done
    return 1
}

# ---------------------------------------------------------------------------
# reporting / cleanup (FINAL report is always printed, success or failure)
# ---------------------------------------------------------------------------
cleanup() {
    set +e
    if [[ -n "$SOCK" ]]; then
        "$BIN" --client --socket "$SOCK" -e '(ipc/daemon/quit)' >/dev/null 2>&1
    fi
    if [[ -n "$DAEMON_PID" ]]; then
        wait_for_no_process "$DAEMON_PID" 40 || true
        if kill -0 "$DAEMON_PID" 2>/dev/null; then
            kill -TERM "$DAEMON_PID" 2>/dev/null
            wait_for_no_process "$DAEMON_PID" 40 || true
        fi
        kill -9 "$DAEMON_PID" 2>/dev/null
        wait "$DAEMON_PID" 2>/dev/null
    else
        wait_for_no_process "--daemon-child --socket $SOCK" 40 || true
    fi
    pkill -9 -f -- "--daemon-child --socket $SOCK" 2>/dev/null
    if [[ "$FAILED" -ne 0 ]]; then
        local keep
        keep="/tmp/opencode/verso-${UI_IPC_FAIL_TAG}-FAIL-$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$keep" 2>/dev/null
        cp "$TMP_ROOT/daemon.out" "$TMP_ROOT/daemon.err" "$keep/" 2>/dev/null
        echo "FAIL ARTIFACTS: $keep" >&2
    fi
    rm -rf "$TMP_ROOT"
}

report() {
    local rc=$?
    set +e
    trap - EXIT
    if [[ "$rc" -ne 0 || "$FAILED" -ne 0 ]]; then FAILED=1; fi
    echo "================ ${UI_IPC_REPORT_NAME} report ================"
    echo "final rc=$rc"
    if [[ -n "${UI_IPC_COVERAGE_LINE:-}" ]]; then
        echo "commands with Y behavioral coverage:"
        printf '  - %s\n' "$UI_IPC_COVERAGE_LINE"
    fi
    echo "passed assertions (${#PASSED[@]}):"
    if [[ ${#PASSED[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${PASSED[@]}"; fi
    echo "failed assertions (${#FAILED_ASSERTS[@]}):"
    if [[ ${#FAILED_ASSERTS[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${FAILED_ASSERTS[@]}"; fi
    if [[ "${UI_IPC_SHOW_BUGS:-0}" -eq 1 ]]; then
        echo "product bugs / unasserted commands (file:line):"
        if [[ ${#BUGS[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${BUGS[@]}"; fi
    fi
    if [[ "${UI_IPC_SHOW_SKIPPED:-0}" -eq 1 ]]; then
        echo "documented skips (${#SKIPPED[@]}):"
        if [[ ${#SKIPPED[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${SKIPPED[@]}"; fi
    fi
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
bug() { BUGS+=("$1"); }
skip() { SKIPPED+=("$1"); echo "[SKIP] $1"; }
note() { echo "[INFO] $*"; }
fail() { echo "FAIL: $*" >&2; FAILED=1; exit 1; }

# ---------------------------------------------------------------------------
# IPC helpers
# ---------------------------------------------------------------------------
ipc() { "$BIN" --client --socket "$SOCK" -e "$1" 2>&1; }
raw_ev() { "$BIN" --client --socket "$SOCK" -e "$1" 2>/dev/null; }
evq() { ipc "$1"; }

# Setup eval: a transport/Janet error is fatal (loud), not silently ignored.
ev() {
    local out rc=0
    out=$(ipc "$1") || rc=$?
    if [[ "$rc" -ne 0 || "$out" == ERROR:* || "$out" == verso:* ]]; then
        fail "IPC eval failed: $1 => [$out]"
    fi
    printf '%s' "$out"
}

# IPC prints Janet strings with surrounding quotes; strip them before shell
# comparisons (same contract as tests/e2e/test_pickers_grid.sh:75-80).
unquote() {
    local s="$1"
    s=${s#\"}
    s=${s%\"}
    printf '%s' "$s"
}

check() { # check <label> <janet-expr-returning-bool>
    local label="$1" expr="$2" out rc=0
    out=$(evq "$expr") || rc=$?
    if [[ "$rc" -eq 0 && "$out" == "true" ]]; then
        pass "$label"
        return 0
    fi
    bad "$label" "expr=[$expr] rc=$rc out=[$out]"
    return 1
}
assert_true() { check "$@"; }

wait_check() { # wait_check <label> <janet-expr> [tries]
    local label="$1" expr="$2" tries="${3:-$POLL_TRIES}" out="" i
    for ((i = 1; i <= tries; i++)); do
        out=$(raw_ev "$expr" 2>/dev/null) || out=""
        [[ "$out" == "true" ]] && { pass "$label"; return 0; }
        sleep "$POLL_DELAY"
    done
    bad "$label" "timed out after ${tries} polls; expr=[$expr] last=[$out]"
    return 1
}
wait_ipc_true() { wait_check "$@"; }

command_registered() {
    local out=""
    out=$(raw_ev "(not (nil? (get commands/registry \"$1\")))" 2>/dev/null) || out=""
    [[ "$out" == "true" ]]
}

require_cmd() {
    if command_registered "$1"; then return 0; fi
    bad "command registered: $1" "missing from commands/registry"
    return 1
}

assert_alive() {
    kill -0 "$DAEMON_PID" 2>/dev/null || fail "daemon died at ${1:-checkpoint}"
    [[ "$(raw_ev true 2>/dev/null || true)" == "true" ]] || fail "daemon not answering IPC at ${1:-checkpoint}"
}

start_daemon() {
    local ready=0
    for _ in $(seq 1 60); do
        setsid "$BIN" --daemon-child --socket "$SOCK" >"$TMP_ROOT/daemon.out" 2>"$TMP_ROOT/daemon.err" < /dev/null &
        DAEMON_PID=$!
        for _ in $(seq 1 100); do
            kill -0 "$DAEMON_PID" 2>/dev/null || break
            if [[ "$(raw_ev true 2>/dev/null || true)" == "true" ]]; then ready=1; break; fi
            sleep "$POLL_DELAY"
        done
        [[ "$ready" -eq 1 ]] && break
        if grep -qE 'Text file busy|Permission denied|janet error|parse error|compile error|unknown symbol' \
                "$TMP_ROOT/daemon.err" 2>/dev/null; then
            wait_for_no_process "$DAEMON_PID" 40 || true
            DAEMON_PID=""
            continue
        fi
        break
    done
    if [[ "$ready" -ne 1 ]]; then
        echo "--- daemon.err ---" >&2
        tail -40 "$TMP_ROOT/daemon.err" >&2
        fail "daemon did not become ready at $SOCK"
    fi
    DAEMON_PID=$(pgrep -f -- "--daemon-child --socket $SOCK" | head -1 || true)
    [[ -n "$DAEMON_PID" ]] || fail "cannot locate --daemon-child process"
}
