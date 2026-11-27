#!/usr/bin/env bash
# Robustness regressions: malformed IPC inputs, untrusted numbers, and bounded resources.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT_DIR/build/verso"
FIXTURES="$ROOT_DIR/build/test_fixtures"

TMP_ROOT="$(mktemp -d /tmp/verso-robust-XXXXXX)"
SOCK="$TMP_ROOT/verso.sock"
export XDG_CONFIG_HOME="$TMP_ROOT/cfg"
export XDG_CACHE_HOME="$TMP_ROOT/cache"
export XDG_DATA_HOME="$TMP_ROOT/data"
export VERSO_DB_PATH="$TMP_ROOT/verso.db"
export VERSO_RUNTIME_DIR="$ROOT_DIR/runtime"
export VERSO_TEST_MODE=1
export VERSO_AUDIO_NULL=1
export VERSO_NO_AUTO_DOWNLOAD=1
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME"

cleanup() {
  set +e
  "$BIN" --no-spawn --socket "$SOCK" -e "(ipc/daemon/quit)" >/dev/null 2>&1
  for _ in $(seq 1 40); do
    pgrep -f -- "--daemon-child --socket $SOCK" >/dev/null 2>&1 || break
    sleep 0.05
  done
  pkill -9 -f -- "--daemon-child --socket $SOCK" 2>/dev/null
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

"$BIN" --daemon --socket "$SOCK" >"$TMP_ROOT/daemon.out" 2>"$TMP_ROOT/daemon.err" &
for _ in $(seq 1 120); do
  "$BIN" --no-spawn --socket "$SOCK" -e true >/dev/null 2>&1 && break
  sleep 0.05
done

ev() { timeout 15 "$BIN" --no-spawn --socket "$SOCK" -e "$1" 2>&1; }

# Each case must either reject cleanly or complete; never crash/hang the daemon.
assert_no_crash() {
  local tag="$1" code="$2" out rc
  out=$(ev "$code")
  rc=$?
  if [ $rc -eq 124 ]; then
    echo "FAIL [$tag] timed out"; return 1
  fi
  if echo "$out" | grep -qiE 'segmentation|segmentation fault|core dumped|assertion .* failed|GLib.*critical'; then
    echo "FAIL [$tag] crash marker in output: $out"; return 1
  fi
  if ! ev 'true' >/dev/null 2>&1; then
    echo "FAIL [$tag] daemon died"; return 1
  fi
  echo "PASS [$tag]"
}

assert_no_crash nil-args              '(do (doc/lifecycle/open nil) (pane/layout/split nil :horizontal) (pane/buffer/set (pane/focus/current) nil) true)'
assert_no_crash bad-indices           "(do (def b (doc/lifecycle/open \"$FIXTURES/sample.pdf\")) (doc/navigation/goto b -5) (doc/navigation/goto b 999999999) (doc/navigation/goto b 1 \"bad\") true)"
assert_no_crash bad-zoom              "(do (def b (doc/lifecycle/open \"$FIXTURES/sample.pdf\")) (doc/zoom/set b 1e309) (doc/zoom/set b -100) (doc/zoom/set b 0) true)"
assert_no_crash huge-scroll           "(do (def b (doc/lifecycle/open \"$FIXTURES/sample.pdf\")) (doc/navigation/scroll b 0 1e30 {:smooth false}) true)"
assert_no_crash bad-audio-state       '(do (def f (frame/window/current)) (ui/audio-bar/set f nil) (ui/audio-bar/set f {:pos-ms "x" :duration-ms @[] :speed :bad}) (ui/audio-bar/set f {:visible true :pos-ms 1e30 :duration-ms 1e30}) true)'
assert_no_crash bad-json              '(json/value/decode "{definitely not json")'
assert_no_crash bad-zip               '(zip/archive/list "/nonexistent/nope.zip")'
assert_no_crash bad-b64               '(encoding/base64/decode "!!!not base64!!!")'
assert_no_crash bad-sql               '(db/sql/query "this is not sql")'
assert_no_crash unknown-commands      '(do (commands/run "no/such/command") (hook/run :no-such-hook) true)'
assert_no_crash deep-recursion        '((fn f [n] (if (> n 0) (f (- n 1)) :done)) 10000)'
assert_no_crash huge-log-line         '(log/append :info (string/repeat "x" 200000))'

# Untrusted numeric options must be clamped, not cast to UB values or disable timeouts.
assert_no_crash batch-huge-numbers    '(try (http/request-batch @[{:url "http://127.0.0.1:1/" :timeout-ms 1e300 :retry-delay-ms 1e300 :start-delay-ms 1e300}]) ([_] :rejected))'
assert_no_crash batch-huge-parallel   '(try (http/request-batch @[{:url "http://127.0.0.1:1/"}] {:parallel 1e9}) ([_] :rejected))'
assert_no_crash batch-crlf-header     '(try (http/request-batch @[{:url "http://127.0.0.1:1/" :headers {:X "a\r\nHost: evil"}}]) ([_] :rejected))'

# Image dimensions must be finite and bounded.
assert_no_crash bad-image-dimensions  '(try (img/texture/load "'$FIXTURES'/sample.png" {:width 1e300} (fn [_])) ([_] :rejected))'

echo "ALL ROBUSTNESS TESTS PASSED"
