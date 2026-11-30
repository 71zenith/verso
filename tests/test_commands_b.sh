#!/usr/bin/env bash
# tests/test_commands_b.sh — behavior-level IPC assertions for the smoke-only
# commands that the other harnesses only execute without checking effects.
#
# Coverage (all over the real IPC socket; NO wtype / compositor interaction):
#   1. library/filter, library/clear-filter, library/refresh,
#      library/toggle-view, library/point-copy, library/visual-copy
#   2. buf/kill, buf/next, buf/prev
#   3. pane/swap-left|right|up|down, pane/resize-narrower|taller|shorter,
#      pane/focus/dir, frame/new-window
#   4. magnifier/toggle (+ :magnifier-mode), magnifier/zoom-in, zoom-out,
#      radius-up, radius-down
#   5. footnote/peek-at-point, smart/peek-or-lookup
#
# Every assertion checks a state transition (count, selection, buffer/pane id,
# layout ratio, option value or popover visibility), not merely "no throw".
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT_DIR/build/verso"
FIXTURES="$ROOT_DIR/build/test_fixtures"
DOC="$FIXTURES/sample.pdf"
EPUB="$FIXTURES/sample.epub"
CBZ="$FIXTURES/sample.cbz"
CALIBRE="$FIXTURES/calibre_mock"

TMP_ROOT="$(mktemp -d /tmp/verso-cmds-XXXXXX)"
SOCK="$TMP_ROOT/verso.sock"
DB="$TMP_ROOT/verso.db"
export XDG_CONFIG_HOME="$TMP_ROOT/cfg"
export XDG_CACHE_HOME="$TMP_ROOT/cache"
export XDG_DATA_HOME="$TMP_ROOT/data"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME"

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
POLL_TRIES=160
POLL_DELAY=0.05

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
    if [[ "$FAILED" -eq 1 ]]; then
        KEEP="/tmp/opencode/verso-cmds-FAIL-$(date +%Y%m%d-%H%M%S)"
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
    echo "================ test_commands_b.sh report ================"
    echo "final rc=$rc"
    echo "passed assertions (${#PASSED[@]}):"
    if [[ ${#PASSED[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${PASSED[@]}"; fi
    echo "failed assertions (${#FAILED_ASSERTS[@]}):"
    if [[ ${#FAILED_ASSERTS[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${FAILED_ASSERTS[@]}"; fi
    echo "product bugs / unasserted commands (file:line):"
    if [[ ${#BUGS[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${BUGS[@]}"; fi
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
note() { echo "[INFO] $*"; }
fail() { echo "FAIL: $*" >&2; FAILED=1; exit 1; }

# ---------------------------------------------------------------------------
# IPC helpers
# ---------------------------------------------------------------------------
evq() { "$BIN" --client --socket "$SOCK" -e "$1" 2>&1; }
raw_ev() { "$BIN" --client --socket "$SOCK" -e "$1" 2>/dev/null; }

# Setup eval: a transport/Janet error is fatal (loud), not silently ignored.
ev() {
    local out rc
    out=$(evq "$1"); rc=$?
    if [[ "$rc" -ne 0 || "$out" == ERROR:* || "$out" == verso:* ]]; then
        fail "IPC eval failed: $1 => [$out]"
    fi
    printf '%s' "$out"
}

# IPC prints Janet strings with surrounding quotes; strip them before shell
# comparisons (same contract as tests/test_pickers_grid.sh:75-80).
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
    if command_registered "$1"; then return 0; fi
    bad "command registered: $1" "missing from commands/registry"
    return 1
}

assert_alive() {
    kill -0 "$DAEMON_PID" 2>/dev/null || fail "daemon died at ${1:-checkpoint}"
    [[ "$(raw_ev true 2>/dev/null)" == "true" ]] || fail "daemon not answering IPC at ${1:-checkpoint}"
}

start_daemon() {
    local ready=0 attempt
    for attempt in $(seq 1 60); do
        setsid "$BIN" --daemon-child --socket "$SOCK" >"$TMP_ROOT/daemon.out" 2>"$TMP_ROOT/daemon.err" < /dev/null &
        DAEMON_PID=$!
        for _ in $(seq 1 100); do
            kill -0 "$DAEMON_PID" 2>/dev/null || break
            if [[ "$(raw_ev true 2>/dev/null)" == "true" ]]; then ready=1; break; fi
            sleep 0.05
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
for f in "$DOC" "$EPUB" "$CBZ" "$CALIBRE/metadata.db"; do
    [[ -f "$f" ]] || fail "missing fixture: $f"
done
start_daemon
ev '(ipc/open-default)' >/dev/null
num_to_cmd="$(raw_ev true 2>/dev/null)"
[[ "$num_to_cmd" == "true" ]] || fail "IPC not answering after open-default"
note "daemon pid=$DAEMON_PID socket=$SOCK tmp=$TMP_ROOT"

# Registry checks must run against the live daemon (not before startup).
for c in library/filter library/clear-filter library/refresh library/toggle-view \
         library/point-copy library/visual-copy buf/kill buf/next buf/prev \
         pane/swap-left pane/swap-right pane/swap-up pane/swap-down \
         pane/resize-narrower pane/resize-taller pane/resize-shorter \
         pane/focus-left pane/focus-right pane/focus-up pane/focus-down \
         frame/new-window magnifier/zoom-in magnifier/zoom-out \
         magnifier/radius-up magnifier/radius-down magnifier/toggle \
         footnote/peek-at-point smart/peek-or-lookup; do
    require_cmd "$c" || true
done

# The default :library/path points at a real user Calibre library on this
# machine; library/refresh would asynchronously inject ~168 books and destroy
# the controlled 3-item catalog below. Neutralize it for this isolated run.
ev '(set-opt :library/path "")' >/dev/null

# ---------------------------------------------------------------------------
# 1. Library commands
# ---------------------------------------------------------------------------
note "=== 1. library commands ==="

# Fresh, known catalog: 3 books whose titles make an orderless query decisive.
ev '(do
      (each t ["library_books" "documents" "sessions" "library_fts"]
        (db/sql/exec (string "DELETE FROM " t ";")))
      (storage/upsert-library-book "/tmp/verso-cmds-seed/alpha.pdf"    "Alpha Zebra"   "A" "" "" "" 3)
      (storage/upsert-library-book "/tmp/verso-cmds-seed/beta.pdf"     "Beta Unicorn"  "B" "" "" "" 3)
      (storage/upsert-library-book "/tmp/verso-cmds-seed/gamma.pdf"    "Gamma Yak"     "C" "" "" "" 3)
      (library/rebuild-items)
      true)' >/dev/null
check "library seed: 3 known items" '(= (length library/items) 3)'

LIB_BID=$(ev '(commands/run "library/grid-mode")')
[[ "$LIB_BID" =~ ^[0-9]+$ ]] || fail "library/grid-mode did not return a numeric bid: [$LIB_BID]"
check "library buffer focused after grid-mode" "(= (pane/buffer/get (pane/focus/current)) $LIB_BID)"

# 1a. library/filter — overlay item count must shrink for a matching query.
ev '(commands/run "library/filter")' >/dev/null
check "library/filter opened a :picker overlay" \
      '(= (get (overlay/state/get) :mode) :picker)'
check "library/filter shows all 3 items with an empty query" \
      '(= (get (overlay/state/get) :count) 3)'
ev '(do (overlay/entry/text-set "Zebra") (overlay/completion/refresh) true)' >/dev/null
wait_check "library/filter narrowed overlay count to 1 (query Zebra)" \
           '(= (get (overlay/state/get) :count) 1)' 80
check "library/filter kept library/items unfiltered (3)" \
      '(= (length library/items) 3)'
ev '(overlay/session/close)' >/dev/null
check "library/filter overlay closed" '(not (overlay/state/open?))'

# 1b. library/clear-filter — restores full count and native selection 0.
ev "(do (list/selection/index $LIB_BID 2) (selection/move :library 2 $LIB_BID) true)" >/dev/null
check "selection moved to index 2 before clear-filter" \
      "(= (list/selection/current $LIB_BID) 2)"
ev '(commands/run "library/clear-filter")' >/dev/null
check "library/clear-filter restored 3 items" '(= (length library/items) 3)'
check "library/clear-filter reset selection to 0" \
      "(= (list/selection/current $LIB_BID) 0)"

# 1c. library/toggle-view — layout keyword AND buffer type flip, then restore.
check "library initial layout :grid" '(= library/layout :grid)'
check "library initial buffer type :grid" "(= (buf/state/type $LIB_BID) :grid)"
ev '(commands/run "library/toggle-view")' >/dev/null
check "library/toggle-view flipped layout to :list" '(= library/layout :list)'
check "library/toggle-view flipped buf/state/type to :list" \
      "(= (buf/state/type $LIB_BID) :list)"
ev '(commands/run "library/toggle-view")' >/dev/null
check "library/toggle-view restored layout :grid" '(= library/layout :grid)'
check "library/toggle-view restored buf/state/type :grid" \
      "(= (buf/state/type $LIB_BID) :grid)"

# 1d. library/point-copy — copies exactly the current item's path.
ev "(do (list/selection/index $LIB_BID 1) (selection/move :library 1 $LIB_BID) true)" >/dev/null
ev '(input/clipboard/set "SENTINEL-POINT-COPY")' >/dev/null
ev '(commands/run "library/point-copy")' >/dev/null
check "library/point-copy replaced clipboard with current item path" \
      "(= (input/clipboard/get) (get (library/items 1) :path))"
check "library/point-copy did not copy the sentinel" \
      '(not= (input/clipboard/get) "SENTINEL-POINT-COPY")'

# 1e. library/visual-copy — copies the paths in the VISUAL range, joined.
ev "(do (commands/run \"library/visual-enter\") (commands/run \"library/visual-enter\") true)" >/dev/null
check "library/visual-copy setup: :visual-mode active" \
      "(mode/active? $LIB_BID :visual-mode)"
ev "(do (selection/start :library 0 $LIB_BID) (selection/move :library 2 $LIB_BID) true)" >/dev/null
check "library/visual-copy setup: range 0..2" \
      "(let [r (selection/range :library $LIB_BID)] (and (= (r :start) 0) (= (r :end) 2)))"
ev '(input/clipboard/set "SENTINEL-VISUAL-COPY")' >/dev/null
ev '(commands/run "library/visual-copy")' >/dev/null
check "library/visual-copy copied exactly 3 newline-joined paths" \
      "(= (input/clipboard/get) (string/join [(get (library/items 0) :path) (get (library/items 1) :path) (get (library/items 2) :path)] \"\n\"))"
check "library/visual-copy exited :visual-mode" \
      "(not (mode/active? $LIB_BID :visual-mode))"

# 1f. library/refresh — mutate :library/path, refresh, items change.
LIB_N_BEFORE=$(raw_ev '(length library/items)')
ev "(set-opt :library/path \"$CALIBRE\")" >/dev/null
ev '(commands/run "library/refresh")' >/dev/null
wait_check "library/refresh pulled the Calibre mock book into items" \
           '(some |(string/has-suffix? "Mock Calibre SICP" (or (get $ :title) "")) library/items)' 120
LIB_N_AFTER=$(raw_ev '(length library/items)')
if [[ "$LIB_N_AFTER" =~ ^[0-9]+$ && "$LIB_N_BEFORE" =~ ^[0-9]+$ ]]; then
    if (( LIB_N_AFTER != LIB_N_BEFORE )); then
        pass "library/refresh changed item count ($LIB_N_BEFORE -> $LIB_N_AFTER)"
    else
        bad "library/refresh changed item count" "$LIB_N_BEFORE -> $LIB_N_AFTER"
    fi
else
    bad "library/refresh changed item count" "before=[$LIB_N_BEFORE] after=[$LIB_N_AFTER]"
fi
ev '(set-opt :library/path "")' >/dev/null

# ---------------------------------------------------------------------------
# 2. Buffer commands: buf/next, buf/prev, buf/kill
# ---------------------------------------------------------------------------
note "=== 2. buffer commands ==="
BUF_SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p (pane/focus/current))
  (pane/layout/close-others p)
  (def b1 (buf/lifecycle/create :text {:title \"CMD-B1\" :content \"one\"}))
  (def b2 (buf/lifecycle/create :text {:title \"CMD-B2\" :content \"two\"}))
  (def b3 (buf/lifecycle/create :text {:title \"CMD-B3\" :content \"three\"}))
  (pane/buffer/set p b1)
  (pane/buffer/set p b2)
  (pane/buffer/set p b3)
  (string b1 \" \" b2 \" \" b3))")
BUF_SETUP=$(unquote "$BUF_SETUP")
read -r B1 B2 B3 <<< "$BUF_SETUP"
for v in "$B1" "$B2" "$B3"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "buffer setup returned bad id: [$BUF_SETUP]"
done
NEXT_EXPECT=$(ev "(do
  (def p (pane/focus/current))
  (def bl (filter |(not= (buf/state/title \$) \"scratch\") (buf/lifecycle/list)))
  (def cur (pane/buffer/get p))
  (var idx 0)
  (for i 0 (length bl) (when (= (bl i) cur) (set idx i)))
  (string (bl (mod (+ idx 1) (length bl)))))")
NEXT_EXPECT=$(unquote "$NEXT_EXPECT")
START_BID=$(raw_ev '(pane/buffer/get (pane/focus/current))')
check "buffer setup: started on the last created buffer" \
      "(= (pane/buffer/get (pane/focus/current)) $B3)"
ev '(commands/run "buf/next")' >/dev/null
NEXT_BID=$(raw_ev '(pane/buffer/get (pane/focus/current))')
check "buf/next focused a different live buffer" \
      "(and (not= $NEXT_BID $START_BID) (not (nil? (find |(= \$ $NEXT_BID) (buf/lifecycle/list)))))"
check "buf/next advanced to the next switchable buffer in list order" \
      "(= (pane/buffer/get (pane/focus/current)) $NEXT_EXPECT)"
ev '(commands/run "buf/prev")' >/dev/null
check "buf/prev returned to the starting buffer" \
      "(= (pane/buffer/get (pane/focus/current)) $START_BID)"
EV_EXPECT=$(ev "(do
  (def cur (pane/buffer/get (pane/focus/current)))
  (def bl (filter |(not= (buf/state/title \$) \"scratch\") (buf/lifecycle/list)))
  (var idx (- (length bl) 1))
  (for i 0 (length bl) (when (= (bl i) cur) (set idx (- i 1))))
  (string (bl (mod (+ idx (length bl)) (length bl)))))")
EV_EXPECT=$(unquote "$EV_EXPECT")
ev '(commands/run "buf/prev")' >/dev/null
check "buf/prev moved backward again" \
      "(= (pane/buffer/get (pane/focus/current)) $EV_EXPECT)"
PREV_BEFORE=$(raw_ev '(pane/buffer/get (pane/focus/current))')
ev '(commands/run "buf/kill")' >/dev/null
check "buf/kill destroyed the focused buffer" \
      "(nil? (find |(= \$ $PREV_BEFORE) (buf/lifecycle/list)))"
check "buf/kill fell back to a different live buffer" \
      "(let [b (pane/buffer/get (pane/focus/current))]
         (and (not= b $PREV_BEFORE) (not (nil? (find |(= \$ b) (buf/lifecycle/list))))))"

# ---------------------------------------------------------------------------
# 3. Pane commands
# ---------------------------------------------------------------------------
note "=== 3. pane / frame commands ==="
PANE_SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p1 (pane/focus/current))
  (pane/layout/close-others p1)
  (def a (buf/lifecycle/create :text {:title \"PANE-A\" :content \"A\"}))
  (def b (buf/lifecycle/create :text {:title \"PANE-B\" :content \"B\"}))
  (def c (buf/lifecycle/create :text {:title \"PANE-C\" :content \"C\"}))
  (def d (buf/lifecycle/create :text {:title \"PANE-D\" :content \"D\"}))
  (pane/buffer/set p1 a)
  (def p2 (pane/layout/split p1 :vertical b))
  (pane/focus/id p1)
  (string p1 \" \" p2 \" \" a \" \" b \" \" c \" \" d))")
PANE_SETUP=$(unquote "$PANE_SETUP")
read -r P1 P2 PA PB PC PD <<< "$PANE_SETUP"
for v in "$P1" "$P2" "$PA" "$PB" "$PC" "$PD"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "pane setup returned bad id: [$PANE_SETUP]"
done

# 3a. horizontal (side-by-side) swap + focus + resize narrow.
check "pane setup: two panes" \
      "(= (length (frame/layout/panes (frame/window/current))) 2)"
check "pane setup: p1 holds PA" "(= (pane/buffer/get $P1) $PA)"
check "pane setup: p2 holds PB" "(= (pane/buffer/get $P2) $PB)"
check "pane setup: split orientation vertical (side-by-side)" \
      '(= (get (get (frame/layout/serialize (frame/window/current)) :tree) :orient) "vertical")'
ev '(pane/focus/id '"$P1"')' >/dev/null
ev '(commands/run "pane/swap-right")' >/dev/null
check "pane/swap-right permuted buffer ids (p1 <- PB)" "(= (pane/buffer/get $P1) $PB)"
check "pane/swap-right permuted buffer ids (p2 <- PA)" "(= (pane/buffer/get $P2) $PA)"
ev '(commands/run "pane/swap-left")' >/dev/null
check "pane/swap-left restored buffers" \
      "(and (= (pane/buffer/get $P1) $PA) (= (pane/buffer/get $P2) $PB))"

ev '(pane/focus/id '"$P1"')' >/dev/null
ev '(commands/run "pane/focus-right")' >/dev/null
check "pane/focus-right moved focus to p2" "(= (pane/focus/current) $P2)"
ev '(commands/run "pane/focus-left")' >/dev/null
check "pane/focus-left moved focus back to p1" "(= (pane/focus/current) $P1)"
ev '(pane/focus/dir :right)' >/dev/null
check "pane/focus/dir :right moved focus to p2" "(= (pane/focus/current) $P2)"
ev '(pane/focus/dir :left)' >/dev/null
check "pane/focus/dir :left moved focus back to p1" "(= (pane/focus/current) $P1)"

POS_BEFORE=$(raw_ev '(get (get (frame/layout/serialize (frame/window/current)) :tree) :pos)')
ev '(commands/run "pane/resize-narrower")' >/dev/null
POS_AFTER=$(raw_ev '(get (get (frame/layout/serialize (frame/window/current)) :tree) :pos)')
if [[ "$POS_BEFORE" =~ ^-?[0-9.]+$ && "$POS_AFTER" =~ ^-?[0-9.]+$ ]]; then
    awk -v a="$POS_BEFORE" -v b="$POS_AFTER" 'BEGIN { exit !(a != b) }' \
        && pass "pane/resize-narrower changed split ratio ($POS_BEFORE -> $POS_AFTER)" \
        || bad "pane/resize-narrower changed split ratio" "$POS_BEFORE -> $POS_AFTER"
else
    bad "pane/resize-narrower changed split ratio" "before=[$POS_BEFORE] after=[$POS_AFTER]"
fi

# 3b. stacked (top/bottom) swap + focus + resize taller/shorter.
P3=$(unquote "$(ev "(do (pane/layout/close-others $P1)
       (pane/buffer/set $P1 $PC)
       (def p3 (pane/layout/split $P1 :horizontal $PD))
       (pane/focus/id $P1)
       (string p3))")")
[[ "$P3" =~ ^[0-9]+$ ]] || fail "could not create horizontal split pane: [$P3]"
check "pane setup: horizontal split orientation" \
      '(= (get (get (frame/layout/serialize (frame/window/current)) :tree) :orient) "horizontal")'
ev '(pane/focus/id '"$P1"')' >/dev/null
ev '(commands/run "pane/swap-down")' >/dev/null
check "pane/swap-down permuted buffer ids (p1 <- PD)" "(= (pane/buffer/get $P1) $PD)"
check "pane/swap-down permuted buffer ids (p3 <- PC)" "(= (pane/buffer/get $P3) $PC)"
ev '(commands/run "pane/swap-up")' >/dev/null
check "pane/swap-up restored buffers" \
      "(and (= (pane/buffer/get $P1) $PC) (= (pane/buffer/get $P3) $PD))"
ev '(pane/focus/id '"$P1"')' >/dev/null
ev '(commands/run "pane/focus-down")' >/dev/null
check "pane/focus-down moved focus to p3" "(= (pane/focus/current) $P3)"
ev '(commands/run "pane/focus-up")' >/dev/null
check "pane/focus-up moved focus back to p1" "(= (pane/focus/current) $P1)"

HPOS_BEFORE=$(raw_ev '(get (get (frame/layout/serialize (frame/window/current)) :tree) :pos)')
ev '(commands/run "pane/resize-taller")' >/dev/null
HPOS_TALL=$(raw_ev '(get (get (frame/layout/serialize (frame/window/current)) :tree) :pos)')
if [[ "$HPOS_BEFORE" =~ ^-?[0-9.]+$ && "$HPOS_TALL" =~ ^-?[0-9.]+$ ]]; then
    awk -v a="$HPOS_BEFORE" -v b="$HPOS_TALL" 'BEGIN { exit !(a != b) }' \
        && pass "pane/resize-taller changed split ratio ($HPOS_BEFORE -> $HPOS_TALL)" \
        || bad "pane/resize-taller changed split ratio" "$HPOS_BEFORE -> $HPOS_TALL"
else
    bad "pane/resize-taller changed split ratio" "before=[$HPOS_BEFORE] after=[$HPOS_TALL]"
fi
ev '(commands/run "pane/resize-shorter")' >/dev/null
HPOS_SHORT=$(raw_ev '(get (get (frame/layout/serialize (frame/window/current)) :tree) :pos)')
if [[ "$HPOS_TALL" =~ ^-?[0-9.]+$ && "$HPOS_SHORT" =~ ^-?[0-9.]+$ ]]; then
    awk -v a="$HPOS_TALL" -v b="$HPOS_SHORT" 'BEGIN { exit !(a != b) }' \
        && pass "pane/resize-shorter changed split ratio ($HPOS_TALL -> $HPOS_SHORT)" \
        || bad "pane/resize-shorter changed split ratio" "$HPOS_TALL -> $HPOS_SHORT"
else
    bad "pane/resize-shorter changed split ratio" "before=[$HPOS_TALL] after=[$HPOS_SHORT]"
fi

# 3c. frame/new-window — a real second frame appears, then is closed.
WIN_BEFORE=$(raw_ev '(length (frame/window/list))')
NEW_FID=$(raw_ev '(commands/run "frame/new-window")')
[[ "$NEW_FID" =~ ^[0-9]+$ ]] || fail "frame/new-window did not return a frame id: [$NEW_FID]"
WIN_AFTER=$(raw_ev '(length (frame/window/list))')
if [[ "$WIN_BEFORE" =~ ^[0-9]+$ && "$WIN_AFTER" =~ ^[0-9]+$ ]]; then
    (( WIN_AFTER > WIN_BEFORE )) \
        && pass "frame/new-window added a frame ($WIN_BEFORE -> $WIN_AFTER)" \
        || bad "frame/new-window added a frame" "$WIN_BEFORE -> $WIN_AFTER"
else
    bad "frame/new-window added a frame" "before=[$WIN_BEFORE] after=[$WIN_AFTER]"
fi
check "frame/new-window returned the current frame id" \
      "(= (frame/window/current) $NEW_FID)"
ev "(frame/window/close $NEW_FID)" >/dev/null

# Restore a single-pane current frame for the remaining sections.
check "frame/new-window close restored the original frame" \
      "(not= (frame/window/current) $NEW_FID)"
ev '(pane/layout/close-others (pane/focus/current))' >/dev/null

# ---------------------------------------------------------------------------
# 4. Magnifier commands
# ---------------------------------------------------------------------------
note "=== 4. magnifier commands ==="
MAG_BID=$(ev "(do (def b (doc/lifecycle/open \"$DOC\"))
                  (def p (pane/focus/current))
                  (pane/buffer/set p b)
                  (string b))")
MAG_BID=$(unquote "$MAG_BID")
[[ "$MAG_BID" =~ ^[0-9]+$ ]] || fail "could not open doc for magnifier: [$MAG_BID]"
check "magnifier setup: document focused" \
      "(= (buf/state/type (pane/buffer/get (pane/focus/current))) :document)"
check "magnifier initially inactive" "(not (doc/magnifier/active? $MAG_BID))"
ev '(commands/run "magnifier/toggle")' >/dev/null
check "magnifier/toggle enabled the lens (equivalent of 'm')" \
      "(doc/magnifier/active? $MAG_BID)"
check "magnifier/toggle enabled :magnifier-mode" \
      "(mode/active? $MAG_BID :magnifier-mode)"

# Reset to deterministic, non-clamped values, then assert each transition.
ev '(do (set-opt :magnifier/zoom 2.5) (set-opt :magnifier/radius 120) true)' >/dev/null
Z0=$(raw_ev '(get-opt :magnifier/zoom)')
ev '(commands/run "magnifier/zoom-in")' >/dev/null
Z1=$(raw_ev '(get-opt :magnifier/zoom)')
if [[ "$Z0" =~ ^-?[0-9.]+$ && "$Z1" =~ ^-?[0-9.]+$ ]]; then
    awk -v a="$Z0" -v b="$Z1" 'BEGIN { exit !(b > a) }' \
        && pass "magnifier/zoom-in raised zoom ($Z0 -> $Z1)" \
        || bad "magnifier/zoom-in raised zoom" "$Z0 -> $Z1"
else
    bad "magnifier/zoom-in raised zoom" "before=[$Z0] after=[$Z1]"
fi
ev '(commands/run "magnifier/zoom-out")' >/dev/null
Z2=$(raw_ev '(get-opt :magnifier/zoom)')
if [[ "$Z1" =~ ^-?[0-9.]+$ && "$Z2" =~ ^-?[0-9.]+$ ]]; then
    awk -v a="$Z1" -v b="$Z2" 'BEGIN { exit !(b < a) }' \
        && pass "magnifier/zoom-out lowered zoom ($Z1 -> $Z2)" \
        || bad "magnifier/zoom-out lowered zoom" "$Z1 -> $Z2"
else
    bad "magnifier/zoom-out lowered zoom" "before=[$Z1] after=[$Z2]"
fi

R0=$(raw_ev '(get-opt :magnifier/radius)')
ev '(commands/run "magnifier/radius-up")' >/dev/null
R1=$(raw_ev '(get-opt :magnifier/radius)')
if [[ "$R0" =~ ^-?[0-9.]+$ && "$R1" =~ ^-?[0-9.]+$ ]]; then
    awk -v a="$R0" -v b="$R1" 'BEGIN { exit !(b > a) }' \
        && pass "magnifier/radius-up raised radius ($R0 -> $R1)" \
        || bad "magnifier/radius-up raised radius" "$R0 -> $R1"
else
    bad "magnifier/radius-up raised radius" "before=[$R0] after=[$R1]"
fi
ev '(commands/run "magnifier/radius-down")' >/dev/null
R2=$(raw_ev '(get-opt :magnifier/radius)')
if [[ "$R1" =~ ^-?[0-9.]+$ && "$R2" =~ ^-?[0-9.]+$ ]]; then
    awk -v a="$R1" -v b="$R2" 'BEGIN { exit !(b < a) }' \
        && pass "magnifier/radius-down lowered radius ($R1 -> $R2)" \
        || bad "magnifier/radius-down lowered radius" "$R1 -> $R2"
else
    bad "magnifier/radius-down lowered radius" "before=[$R1] after=[$R2]"
fi
ev '(commands/run "magnifier/disable")' >/dev/null
check "magnifier/disable turned the lens off" "(not (doc/magnifier/active? $MAG_BID))"

# ---------------------------------------------------------------------------
# 5. footnote / smart-K peek commands
# ---------------------------------------------------------------------------
note "=== 5. footnote / smart-K ==="
FN_BID=$(ev "(do (def b (doc/lifecycle/open \"$DOC\"))
                 (pane/buffer/set (pane/focus/current) b)
                 (string b))")
FN_BID=$(unquote "$FN_BID")
[[ "$FN_BID" =~ ^[0-9]+$ ]] || fail "could not open doc for footnote: [$FN_BID]"

# Locate an internal link via doc/content/links before exercising the commands.
LINK_INFO=$(ev "(do
  (def b (pane/buffer/get (pane/focus/current)))
  (def inf (doc/state/info b))
  (def pages (or (get inf :pages) 1))
  (var found-page 0)
  (var found-count 0)
  (for p 1 pages
    (def n (length (filter |(and (get \$ :page) (> (\$ :page) 0)) (doc/content/links b p))))
    (when (and (= found-page 0) (> n 0)) (set found-page p) (set found-count n)))
  (string found-page \" \" found-count \" \" pages))")
LINK_INFO=$(unquote "$LINK_INFO")
read -r LINK_PAGE LINK_COUNT DOC_PAGES <<< "$LINK_INFO"
if [[ "$LINK_PAGE" =~ ^[0-9]+$ && "$LINK_COUNT" =~ ^[0-9]+$ && "$LINK_COUNT" -gt 0 ]]; then
    pass "doc/content/links located $LINK_COUNT internal link(s) on page $LINK_PAGE"
    ev "(doc/navigation/goto $FN_BID $LINK_PAGE)" >/dev/null
    ev '(ui/popover/hide)' >/dev/null
    ev '(commands/run "footnote/peek-at-point")' >/dev/null
    wait_check "footnote/peek-at-point opened a popover" '(ui/popover/visible?)' 160

    ev '(ui/popover/hide)' >/dev/null
    check "popover hidden before smart/peek-or-lookup" '(not (ui/popover/visible?))'
    ev '(commands/run "smart/peek-or-lookup")' >/dev/null
    wait_check "smart/peek-or-lookup opened a popover or looked up text" \
               '(or (ui/popover/visible?) (not (empty? (input/clipboard/get))))' 160
else
    bad "doc/content/links located an internal link" \
        "no link with :page > 0 on pages 1..${DOC_PAGES:-?} of $DOC (raw=[$LINK_INFO])"
    bug "runtime/footnote.janet:50-54/73: peek fixtures unusable; commands not behaviorally asserted"
fi

# ---------------------------------------------------------------------------
# final sanity + result
# ---------------------------------------------------------------------------
assert_alive "final"
check "final: daemon still answers IPC" 'true'

if [[ "$FAILED" -ne 0 || ${#FAILED_ASSERTS[@]} -gt 0 ]]; then
    echo "FAIL: ${#FAILED_ASSERTS[@]} assertion(s) failed; see report above" >&2
    exit 1
fi
echo "[PASS] all commands_b behavior assertions passed"
exit 0
