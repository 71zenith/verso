#!/usr/bin/env bash
# Robustness regressions: malformed IPC inputs, untrusted numbers, bounded resources.
# Table-driven: every assertion contributes to FAIL, which is the script's exit code.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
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

FAIL=0

wait_for_no_process() {
  local pat="$1" tries="${2:-40}" i
  for ((i = 1; i <= tries; i++)); do
    pgrep -f -- "$pat" >/dev/null 2>&1 || return 0
    sleep 0.05
  done
  return 1
}

wait_for_eval() {
  local expr="$1" expected="${2:-true}" tries="${3:-120}" out="" i
  for ((i = 1; i <= tries; i++)); do
    out=$(ev "$expr" 2>/dev/null) || out=""
    [[ "$out" == "$expected" ]] && return 0
    sleep 0.05
  done
  return 1
}

cleanup() {
  set +e
  "$BIN" --client --socket "$SOCK" -e "(ipc/daemon/quit)" >/dev/null 2>&1
  wait_for_no_process "--daemon-child --socket $SOCK" 40 || true
  pkill -9 -f -- "--daemon-child --socket $SOCK" 2>/dev/null
  if [[ -f "$TMP_ROOT/janet-errors.log" ]]; then
    cp "$TMP_ROOT/janet-errors.log" /tmp/verso-janet-errors.log 2>/dev/null || true
  fi
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

"$BIN" --daemon --socket "$SOCK" >"$TMP_ROOT/daemon.out" 2>"$TMP_ROOT/daemon.err" &

ev() { timeout 15 "$BIN" --client --socket "$SOCK" -e "$1" 2>&1; }

# The daemon's *Log* buffer is the authoritative record of Janet errors raised
# by native callbacks (those do not reach the thin client's stdout). Dump the
# tail of it whenever an assertion fails, to a dedicated file and to stderr.
dump_janet_log() {
  local tag="$1" logfile="$TMP_ROOT/janet-errors.log"
  {
    echo "=== $tag: *Log* buffer ==="
    "$BIN" --client --socket "$SOCK" -e '(log/get-text)' 2>&1 | tail -40 || true
    echo "=== end *Log* buffer ==="
  } >>"$logfile" 2>&1
  tail -45 "$logfile" >&2 || true
}

# Daemon readiness is an assertion, not a best-effort loop: a dead daemon must
# fail the suite instead of making every subsequent `ev` time out "successfully".
if ! wait_for_eval 'true' 'true' 120; then
  echo "FAIL: verso daemon did not become ready at $SOCK"
  echo "--- daemon.out ---"; cat "$TMP_ROOT/daemon.out" 2>/dev/null || true
  echo "--- daemon.err ---"; cat "$TMP_ROOT/daemon.err" 2>/dev/null || true
  exit 1
fi

assert_no_crash() {
  local tag="$1" code="$2" out="" rc=0
  out=$(ev "$code") || rc=$?
  out="${out:0:4096}"
  if [[ "$rc" -eq 124 ]]; then echo "FAIL [$tag] timed out"; dump_janet_log "$tag"; return 1; fi
  if grep -qiE 'segmentation|core dumped|assertion .* failed' <<<"$out"; then
    echo "FAIL [$tag] crash marker: $out"; dump_janet_log "$tag"; return 1
  fi
  if ! ev 'true' >/dev/null 2>&1; then echo "FAIL [$tag] daemon died"; dump_janet_log "$tag"; return 1; fi
  echo "PASS [$tag]"
  return 0
}

# tag | Janet expression
declare -a TAGS=() CODES=()
add() { TAGS+=("$1"); CODES+=("$2"); }

add nil-args '(do (doc/lifecycle/open nil) (pane/layout/split nil :horizontal) (pane/buffer/set (pane/focus/current) nil) true)'
add bad-indices "(do (def b (doc/lifecycle/open \"$FIXTURES/sample.pdf\")) (doc/navigation/goto b -5) (doc/navigation/goto b 999999999) (doc/navigation/goto b 1 \"bad\") true)"
add bad-zoom "(do (def b (doc/lifecycle/open \"$FIXTURES/sample.pdf\")) (doc/zoom/set b 1e309) (doc/zoom/set b -100) (doc/zoom/set b 0) true)"
add huge-scroll "(do (def b (doc/lifecycle/open \"$FIXTURES/sample.pdf\")) (doc/navigation/scroll b 0 1e30 {:smooth false}) true)"
add bad-audio-state '(do (def f (frame/window/current)) (ui/audio-bar/set f nil) (ui/audio-bar/set f {:pos-ms "x" :duration-ms @[] :speed :bad}) true)'
add bad-json '(json/value/decode "{definitely not json")'
# Replaces the old zip/archive/list probe (cfun removed); still exercises an
# untrusted path through a surviving document API.
add bad-path '(try (doc/lifecycle/open "/nonexistent/nope.pdf") ([_] :rejected))'
add bad-b64 '(encoding/base64/decode "!!!not base64!!!")'
add bad-sql '(db/sql/query "this is not sql")'
add unknown-commands '(do (commands/run "no/such/command") (hook/run :no-such-hook) true)'
add deep-recursion '((fn f [n] (if (> n 0) (f (- n 1)) :done)) 10000)'
# Replaces the old img/texture/load dimensions probe (cfun removed) with a
# bounded-nesting decode probe on the surviving JSON decoder.
add deep-json '(try (json/value/decode (string/repeat "[" 5000)) ([_] :rejected))'
add huge-log-line '(log/append :info (string/repeat "x" 200000))'
add batch-huge-numbers '(try (http/request-batch @[{:url "http://127.0.0.1:1/" :timeout-ms 1e300 :retry-delay-ms 1e300 :start-delay-ms 1e300}]) ([_] :rejected))'
add batch-huge-parallel '(try (http/request-batch @[{:url "http://127.0.0.1:1/"}] {:parallel 1e9}) ([_] :rejected))'
add batch-crlf-header '(try (http/request-batch @[{:url "http://127.0.0.1:1/" :headers {:X "a\r\nHost: evil"}}]) ([_] :rejected))'

for i in "${!TAGS[@]}"; do
  if ! assert_no_crash "${TAGS[$i]}" "${CODES[$i]}"; then FAIL=1; fi
done

if [ "$FAIL" -eq 0 ]; then
  echo "ALL ROBUSTNESS TESTS PASSED"
else
  echo "ROBUSTNESS TESTS FAILED"
fi
exit "$FAIL"
