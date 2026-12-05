#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BIN="$ROOT_DIR/build/verso"
FIXTURES="$ROOT_DIR/build/test_fixtures"

TMP_ROOT="$(mktemp -d /tmp/verso-visual-audit-XXXXXX)"
SOCK="$TMP_ROOT/verso.sock"
DB="$TMP_ROOT/verso.db"
SHOT_DIR="$TMP_ROOT/shots"
export XDG_CONFIG_HOME="$TMP_ROOT/cfg"
export XDG_CACHE_HOME="$TMP_ROOT/cache"
export XDG_DATA_HOME="$TMP_ROOT/data"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$SHOT_DIR"

export VERSO_DB_PATH="$DB"
export VERSO_RUNTIME_DIR="$ROOT_DIR/runtime"
export VERSO_TEST_MODE=1
export VERSO_NO_AUTO_DOWNLOAD=1
export USER="reader"

DAEMON_PID=""

wait_daemon_ready() {
    for _ in $(seq 1 80); do
        if "$BIN" --client --socket "$SOCK" -e "true" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.05
    done
    echo "FAIL: verso daemon did not become ready at $SOCK" >&2
    exit 1
}

cleanup() {
    set +e
    # --daemon is a detaching launcher: its PID exits immediately, so the
    # launcher PID is not a reliable liveness check for the actual daemon.
    # Always ask the daemon to quit over its socket, then wait for the
    # --daemon-child process (and the socket) to disappear.
    "$BIN" --client --socket "$SOCK" -e "(ipc/daemon/quit)" >/dev/null 2>&1 || true
    for _ in $(seq 1 60); do
        if ! pgrep -f -- "--daemon-child --socket $SOCK" >/dev/null 2>&1 && [[ ! -e "$SOCK" ]]; then
            break
        fi
        sleep 0.05
    done
    pkill -9 -f -- "--daemon-child --socket $SOCK" 2>/dev/null || true
    if [[ -n "${DAEMON_PID}" ]]; then
        kill -9 "$DAEMON_PID" 2>/dev/null || true
        wait "$DAEMON_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

verso_eval() {
    "$BIN" --client --socket "$SOCK" -e "$1"
}

shot() {
    local name="$1" ok=""
    for _ in $(seq 1 20); do
        ok=$(verso_eval "(test/frame/screenshot (frame/window/current) \"$SHOT_DIR/$name\")" 2>/dev/null || true)
        if [[ "$ok" == "true" && -s "$SHOT_DIR/$name" ]]; then
            return 0
        fi
        sleep 0.05
    done
    echo "FAIL: test/frame/screenshot returned $ok for $name" >&2
    exit 1
}

echo "SHOT_DIR=$SHOT_DIR"

"$BIN" --daemon --socket "$SOCK" >"$TMP_ROOT/daemon.out" 2>"$TMP_ROOT/daemon.err" &
DAEMON_PID=$!
wait_daemon_ready

# 01. Password prompt: only inside-entry "Enter Password" placeholder, no side label, no [Enter / Esc]
verso_eval "(do
  (ipc/open-default)
  (verso/open-path \"$FIXTURES/encrypted.pdf\")
  (def st (overlay/state/get))
  (assert (st :open))
  (assert (= (st :mode) :password))
  (assert (= (st :placeholder) \"Enter Password\"))
  (assert (not (st :prompt-visible)))
  (assert (not (st :counter-visible)))
  true)" >/dev/null
shot "01_password_prompt.png"
verso_eval "(overlay/session/close)" >/dev/null

# 02. Clean command-prompt selection overlay: no side label, no placeholder, right-aligned [1 / N] counter
verso_eval "(do
  (def bid (verso/open-path \"$FIXTURES/sample.pdf\"))
  (pane/buffer/set (pane/focus/current) bid)
  (doc/navigation/goto bid 1)
  (doc/view/fit bid :fit-width)
  (command-prompt)
  (def st (overlay/state/get))
  (assert (st :open))
  (assert (= (st :placeholder) \"\"))
  (assert (not (st :prompt-visible)))
  (assert (st :counter-visible))
  true)" >/dev/null
shot "02_command_prompt_clean.png"
verso_eval "(overlay/session/close)" >/dev/null

# 03. Circular magnifier over document page
verso_eval "(do
  (def fid (frame/window/current))
  (def bid (verso/open-path \"$FIXTURES/sample.pdf\"))
  (pane/buffer/set (pane/focus/current) bid)
  (doc/navigation/goto bid 1)
  (doc/view/fit bid :fit-width)
  (test/input/pointer bid 360 165)
  (dispatch-key fid \"m\")
  (assert (doc/magnifier/active? bid))
  true)" >/dev/null
shot "03_magnifier_circle.png"
verso_eval "(dispatch-key (frame/window/current) \"ESC\")" >/dev/null

# 04. Calibre series-grouped grid (real library if present, else fixture).
# Match the real directory case-insensitively; use the detected path consistently.
CAL_OPT=""
for candidate in "$HOME/docs/books/Kindle" "$HOME/docs/books/kindle"; do
    if [[ -f "$candidate/metadata.db" ]]; then CAL_OPT="$candidate"; break; fi
done
if [[ -z "$CAL_OPT" ]]; then CAL_OPT="$FIXTURES/calibre_mock"; fi
verso_eval "(upscope
  (var audit-cal-done false)
  (set-opt :library/path \"$CAL_OPT\")
  (library/open)
  (set audit-cal-done true)
  true)" >/dev/null
for _ in $(seq 1 60); do
    if [[ "$(verso_eval "audit-cal-done")" == "true" ]]; then
        break
    fi
    sleep 0.05
done
# Poll for a non-empty library instead of sleeping a fixed render interval.
for _ in $(seq 1 40); do
    if [[ "$(verso_eval "(> (length library/items) 0)" 2>/dev/null)" == "true" ]]; then
        break
    fi
    sleep 0.05
done
shot "04_calibre_series_grid.png"

echo "[PASS] Captured 4 focused screenshots in $SHOT_DIR"
