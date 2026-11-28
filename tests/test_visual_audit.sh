#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT_DIR/build/verso"
FIXTURES="$ROOT_DIR/build/test_fixtures"

KEEP=0
if [[ "${1:-}" == "--keep" ]]; then
    KEEP=1
fi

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
        if "$BIN" --no-spawn --socket "$SOCK" -e "true" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.05
    done
    echo "FAIL: verso daemon did not become ready at $SOCK" >&2
    exit 1
}

cleanup() {
    set +e
    if [[ -n "${DAEMON_PID}" ]] && kill -0 "$DAEMON_PID" 2>/dev/null; then
        "$BIN" --no-spawn --socket "$SOCK" -e "(ipc/daemon/quit)" >/dev/null 2>&1 || true
        for _ in $(seq 1 30); do
            kill -0 "$DAEMON_PID" 2>/dev/null || break
            sleep 0.05
        done
        kill -9 "$DAEMON_PID" 2>/dev/null || true
    fi
    if [[ "$KEEP" -eq 0 ]]; then
        rm -rf "$TMP_ROOT"
    fi
}
trap cleanup EXIT

verso_eval() {
    "$BIN" --no-spawn --socket "$SOCK" -e "$1"
}

shot() {
    local name="$1"
    sleep 0.18
    local ok
    ok=$(verso_eval "(test/frame/screenshot (frame/window/current) \"$SHOT_DIR/$name\")")
    if [[ "$ok" != "true" ]]; then
        echo "FAIL: test/frame/screenshot returned $ok for $name" >&2
        exit 1
    fi
    test -s "$SHOT_DIR/$name"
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
  (def bid (pane/buffer/get (pane/focus/current)))
  (doc/navigation/goto bid 1)
  (doc/view/fit bid :fit-width)
  (test/input/pointer bid 360 165)
  (dispatch-key fid \"m\")
  (assert (doc/magnifier/active? bid))
  true)" >/dev/null
sleep 0.25
shot "03_magnifier_circle.png"
verso_eval "(dispatch-key (frame/window/current) \"ESC\")" >/dev/null

# 04. Calibre series-grouped grid (real ~/docs/books/kindle if present, else fixture)
CAL_OPT="~/docs/books/kindle"
if [[ ! -f "$HOME/docs/books/Kindle/metadata.db" ]]; then
    CAL_OPT="$FIXTURES/calibre_mock"
fi
verso_eval "(upscope
  (var audit-cal-done false)
  (set-opt :calibre-library-path \"$CAL_OPT\")
  (library/open)
  (set audit-cal-done true)
  true)" >/dev/null
for _ in $(seq 1 60); do
    if [[ "$(verso_eval "audit-cal-done")" == "true" ]]; then
        break
    fi
    sleep 0.05
done
sleep 0.70
shot "04_calibre_series_grid.png"

echo "[PASS] Captured 4 focused screenshots in $SHOT_DIR"
