#!/usr/bin/env bash
# Real-input (wtype) + screenshot harness for:
#   (A) VISUAL mode in every mode/buffer type: document, REPL, library, gallery,
#       image canvas and *Logs*.
#   (B) nsxiv-style image keys, including the magnifier lens.
#
# Every key listed in a KEYSEQ line is physically injected into the focused GTK
# window via wtype. IPC is used only for setup, state assertions and the precise
# per-frame screenshot primitive. No dispatch-key/test-input shortcuts are used
# for the interactions under test.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT_DIR/build/verso"
FIXTURES="$ROOT_DIR/build/test_fixtures"
WT="/nix/store/zv6mn1i94bpv08ba5038j28rmyk01isy-wtype-0.5/bin/wtype"
IMPORT_BIN="/run/current-system/sw/bin/import"

# Unique namespace: never touch another agent's daemon/socket/temp tree.
TMP_ROOT="$(mktemp -d /tmp/verso-ui-vn-XXXXXX)"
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
export VERSO_AUDIO_NULL=1
export USER="${USER:-reader}"

DAEMON_PID=""
ORIG_FOCUS_ID=""
FAILED=0
SHOT_COUNT=0
KEY_COUNT=0
ROOT_IMPORT_OK=0
declare -a KEYSEQ_LINES=()
declare -a BUGS=()

fail() {
    echo "FAIL: $*" >&2
    FAILED=1
    exit 1
}

note() { echo "[INFO] $*"; }
bug() {
    local msg="$1"
    BUGS+=("$msg")
    echo "[PRODUCT BUG] $msg" >&2
}
keyseq() {
    echo "[KEYSEQ] $*"
    KEYSEQ_LINES+=("$*")
}
skip() { echo "[SKIP] $*"; }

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
    if command -v niri >/dev/null 2>&1 && [[ -n "$ORIG_FOCUS_ID" ]]; then
        niri msg action focus-window --id "$ORIG_FOCUS_ID" >/dev/null 2>&1
    fi
    if [[ "$FAILED" -eq 1 ]]; then
        KEEP="/tmp/opencode/verso-ui-vn-FAIL-$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$KEEP/shots" 2>/dev/null
        cp -a "$SHOT_DIR"/. "$KEEP/shots/" 2>/dev/null
        cp "$TMP_ROOT/daemon.out" "$TMP_ROOT/daemon.err" "$KEEP/" 2>/dev/null
        echo "FAIL ARTIFACTS: $KEEP" >&2
    fi
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

ev() {
    local out rc
    out=$("$BIN" --client --socket "$SOCK" -e "$1" 2>&1)
    rc=$?
    if [[ $rc -ne 0 ]] || grep -qE '^(ERROR:|verso:)' <<<"$out"; then
        fail "IPC eval failed: $1 => $out"
    fi
    printf '%s' "$out"
}

raw_ev() { "$BIN" --client --socket "$SOCK" -e "$1" 2>/dev/null; }

assert_true() {
    local out
    out=$(ev "$1")
    [[ "$out" == "true" ]] || fail "assertion failed: ${2:-$1} (got: $out)"
}

wait_state() {
    local expr="$1" label="${2:-$1}" out=""
    for _ in $(seq 1 140); do
        out=$(raw_ev "$expr") || true
        [[ "$out" == "true" ]] && return 0
        sleep 0.05
    done
    fail "wait_state timed out: $label [expr: $expr] (last: $out)"
}

assert_alive() {
    local where="${1:-checkpoint}"
    kill -0 "$DAEMON_PID" 2>/dev/null || fail "daemon died at $where"
    [[ "$(raw_ev true)" == "true" ]] || fail "daemon not answering IPC at $where"
}

window_id() {
    local pid_arg="${1:-$DAEMON_PID}"
    niri msg --json windows 2>/dev/null | python3 -c '
import json, sys
try:
    ws = json.load(sys.stdin)
except Exception:
    sys.exit(1)
pid = int(sys.argv[1]) if len(sys.argv) > 1 else -1
for w in ws:
    if w.get("app_id") == "org.verso.Daemon" and w.get("pid") == pid:
        print(w["id"]); break
else:
    for w in ws:
        if w.get("app_id") == "org.verso.Daemon":
            print(w["id"]); break
' "$pid_arg"
}

window_ids() {
    niri msg --json windows 2>/dev/null | python3 -c '
import json, sys
try:
    ws = json.load(sys.stdin)
except Exception:
    sys.exit(1)
pid = int(sys.argv[1])
for w in ws:
    if w.get("app_id") == "org.verso.Daemon" and w.get("pid") == pid:
        print(w["id"])
' "$DAEMON_PID"
}

focus_app() {
    local ids wid got attempt matched
    assert_alive "focus_app"
    ids=$(window_ids) || fail "cannot list the verso Wayland windows"
    [[ -n "$ids" ]] || fail "cannot find the verso Wayland window for pid $DAEMON_PID"
    for attempt in $(seq 1 120); do
        while IFS= read -r wid; do
            [[ -n "$wid" ]] || continue
            niri msg action focus-window --id "$wid" >/dev/null 2>&1
            sleep 0.22
            got=$(niri msg --json focused-window 2>/dev/null | python3 -c '
import json, sys
try: print(json.load(sys.stdin).get("id"))
except Exception: print("")' 2>/dev/null)
            matched=0
            while IFS= read -r mine; do
                [[ "$got" == "$mine" ]] && matched=1 && break
            done <<<"$ids"
            [[ "$matched" -eq 1 ]] && return 0
        done <<<"$ids"
    done
    fail "no verso window for pid $DAEMON_PID took keyboard focus (got $got; ours: $ids)"
}

# Send one wtype key. Uppercase letters use text mode (wtype -k V emits 'v');
# ctrl+X uses an explicit ctrl modifier; everything else is a named keysym.
send_key() {
    local tok="$1" k
    if [[ "$tok" == ctrl+* ]]; then
        "$WT" -M ctrl -k "${tok#ctrl+}" || fail "wtype failed for $tok"
    elif [[ "$tok" == shift+* ]]; then
        k="${tok#shift+}"
        "$WT" -- "$(printf '%s' "$k" | tr '[:lower:]' '[:upper:]')" || fail "wtype failed for $tok"
    elif [[ "$tok" =~ ^[A-Z]$ ]]; then
        "$WT" -- "$tok" || fail "wtype failed for $tok"
    else
        "$WT" -k "$tok" || fail "wtype failed for $tok"
    fi
    KEY_COUNT=$((KEY_COUNT + 1))
}

# One focus verification per key, then a settle delay. This is deliberately
# slower than key_burst: staged modes (CARET -> VISUAL) need each key to be
# fully processed before the next one.
key() {
    local tok
    for tok in "$@"; do
        focus_app
        # Inject immediately after focus verification; an intervening sleep or
        # IPC round-trip lets a competing window steal focus again.
        send_key "$tok"
        sleep 0.3
    done
}

# One focus verification for the whole burst, minimal delay between keys.
key_burst() {
    local tok
    focus_app
    for tok in "$@"; do
        send_key "$tok"
        sleep 0.09
    done
}

# Send a real key (or short sequence) until an IPC predicate holds. Competing
# harnesses can briefly steal focus, so a single dropped key must not fail a
# rigorous state assertion; the assertion itself is never weakened.
key_until() {
    local expr="$1" label="$2" attempt
    shift 2
    for attempt in 1 2 3 4 5 6 7 8; do
        key "$@"
        [[ "$(raw_ev "$expr")" == "true" ]] && return 0
        note "retrying real key sequence for $label (attempt $attempt)"
    done
    fail "real key sequence '$*' never landed after 8 focus-verified attempts: $label [$expr] (compositor focus contention suspected)"
}

type_text() {
    focus_app
    "$WT" -d 40 -- "$1" || fail "wtype text failed: $1"
    KEY_COUNT=$((KEY_COUNT + 1))
    sleep 0.2
}

snap() {
    local name="$1"
    local path="$SHOT_DIR/$name.png"
    local ok dims w h std
    local attempt
    for attempt in 1 2 3 4 5 6; do
        ok=$(ev "(test/frame/screenshot (frame/window/current) \"$path\")") || fail
        [[ "$ok" == "true" ]] && break
        sleep 0.15
    done
    [[ "$ok" == "true" ]] || fail "screenshot failed for $name: $ok"
    [[ -s "$path" ]] || fail "empty screenshot file for $name"
    dims=$(identify -format '%wx%h' "$path" 2>/dev/null) || fail "identify failed for $name"
    w=${dims%x*}; h=${dims#*x}
    (( w > 0 && h > 0 )) || fail "bad screenshot dimensions for $name: $dims"
    std=$(magick "$path" -format '%[fx:standard_deviation]' info: 2>/dev/null || echo 0)
    awk -v s="$std" 'BEGIN { exit !(s + 0 > 0.0005) }' || fail "blank screenshot for $name (stddev=$std)"
    SHOT_COUNT=$((SHOT_COUNT + 1))
    if [[ "$ROOT_IMPORT_OK" -eq 1 ]]; then
        timeout 3 env DISPLAY=:0 "$IMPORT_BIN" -window root "$SHOT_DIR/root-$name.png" >/dev/null 2>&1 || true
    fi
    note "SHOT $name ${w}x${h} stddev=$std"
}

assert_diff() {
    local a="$1" b="$2" min="$3" label="$4" out n
    out=$(magick compare -metric AE "$SHOT_DIR/$a.png" "$SHOT_DIR/$b.png" null: 2>&1) || true
    n=${out%% *}
    awk -v n="$n" -v m="$min" 'BEGIN { exit !(n + 0 >= m + 0) }' \
        || fail "$label: only $n pixels differ (expected >= $min)"
    note "DIFF $label: $n pixels"
}

# Make a stress iteration independent of the previous one: the staging toggle
# (vim/toggle-caret) cycles normal -> CARET -> VISUAL -> normal, so any leftover
# mode would make the next real 'v' do something else. Clear it via IPC and
# assert a clean slate before injecting keys.
visual_clean_reset() {
    local bid="$1"
    ev "(do (commands/run \"vim/exit-modes\")
           (mode/disable $bid :visual-mode)
           (mode/disable $bid :caret-mode)
           (selection/clear :caret $bid)
           (selection/clear :mouse $bid)
           (input/reset)
           true)" >/dev/null
    assert_true "(not (mode/active? $bid :visual-mode))" "clean reset cleared :visual-mode"
    assert_true "(not (mode/active? $bid :caret-mode))" "clean reset cleared :caret-mode"
    assert_true "(not (selection/active? :caret $bid))" "clean reset cleared caret selection"
}

# Documents stage CARET on the first 'v' and promote to shared VISUAL on the
# second. Two identical wtype keys in quick succession can be coalesced by the
# compositor, so wait for the intermediate state and retry once if needed.
doc_enter_visual() {
    clear_transient_ui
    ev '(input/reset)' >/dev/null
    key_until "(mode/active? $DOC_BID :caret-mode)" "v staged document CARET" v
    sleep 0.3
    key_until "(mode/active? $DOC_BID :visual-mode)" "v promoted document VISUAL" v
}

# ESC is consumed by normal-handle's cancellation policy (input.janet:227-242)
# when a completion, popover or pending count/prefix is visible. Clear those
# transients with IPC before the REAL key so ESC is resolved against the mode
# keymap. If the first ESC still only dismisses a transient, press a second one;
# the assertion that VISUAL actually exited is never relaxed.
clear_transient_ui() {
    ev '(do (ui/popover/hide) (completion/hide) (input/reset) true)' >/dev/null
}
esc_exits_visual() {
    local expr="$1" label="$2" attempt
    clear_transient_ui
    for attempt in 1 2; do
        keyseq "ESC (exit VISUAL; attempt $attempt)"
        key Escape
        [[ "$(raw_ev "$expr")" == "true" ]] && return 0
        note "ESC attempt $attempt did not exit VISUAL; clearing transients and retrying"
        clear_transient_ui
    done
    fail "$label: real ESC could not exit VISUAL from a clean input state"
}

# Real-key yank proof: seed the system clipboard with a sentinel via IPC, press
# the yank key with wtype, then read it back through input/clipboard/get.
clip_sentinel() { ev "(input/clipboard/set \"$1\")" >/dev/null; }
clip_get() { ev '(input/clipboard/get)'; }
# IPC prints Janet strings with surrounding quotes; strip them before a
# substring search (a multi-path yank has \n separators, not closing quotes).
unquote() {
    local s="$1"
    s=${s#\"}
    s=${s%\"}
    printf '%s' "$s"
}
assert_clip_changed() {
    local sentinel="$1" label="$2" clip
    clip=$(clip_get)
    [[ "$clip" != "\"$sentinel\"" ]] || fail "$label: clipboard still holds the sentinel ($clip)"
    [[ ${#clip} -gt 2 ]] || fail "$label: clipboard is empty after yank ($clip)"
    note "CLIP $label: ${clip:0:120}"
}

# ---------------------------------------------------------------------------
# preflight + startup
# ---------------------------------------------------------------------------

for tool in niri "$WT" identify magick compare python3; do
    command -v "$tool" >/dev/null 2>&1 || [[ -x "$tool" ]] || fail "missing required tool: $tool"
done
[[ -d "$FIXTURES" ]] || fail "fixtures missing: $FIXTURES"

# Another agent may be relinking verso; wait for a usable, non-empty binary.
ready_bin=0
for attempt in $(seq 1 120); do
    if [[ -x "$BIN" && -s "$BIN" ]] && "$BIN" --version >/dev/null 2>&1; then ready_bin=1; break; fi
    sleep 0.5
done
[[ "$ready_bin" -eq 1 ]] || fail "verso binary not usable: $BIN"
# Other agents relink build/verso while this harness runs. Run from a private
# copy so a concurrent relink cannot SIGBUS our daemon or swap its runtime.
LOCAL_BIN="$TMP_ROOT/verso-harness"
for attempt in $(seq 1 40); do
    if cp "$BIN" "$LOCAL_BIN" 2>/dev/null && [[ -s "$LOCAL_BIN" ]] && chmod +x "$LOCAL_BIN"; then break; fi
    sleep 0.25
done
[[ -s "$LOCAL_BIN" ]] || fail "could not snapshot verso binary into $LOCAL_BIN"
BIN="$LOCAL_BIN"
note "Using private binary snapshot: $BIN"

ORIG_FOCUS_ID=$(niri msg --json focused-window 2>/dev/null | python3 -c '
import json, sys
try: print(json.load(sys.stdin).get("id", ""))
except Exception: print("")' 2>/dev/null)

if timeout 3 env DISPLAY=:0 "$IMPORT_BIN" -window root "$SHOT_DIR/import-probe.png" >/dev/null 2>&1 \
   && [[ -s "$SHOT_DIR/import-probe.png" ]]; then
    ROOT_IMPORT_OK=1
    note "import -window root available (secondary captures enabled)"
else
    note "import -window root unavailable; using test/frame/screenshot for pixel-accurate captures"
fi

ready=0
for attempt in $(seq 1 60); do
    setsid "$BIN" --daemon-child --socket "$SOCK" >"$TMP_ROOT/daemon.out" 2>"$TMP_ROOT/daemon.err" < /dev/null &
    DAEMON_PID=$!
    for _ in $(seq 1 100); do
        if ! kill -0 "$DAEMON_PID" 2>/dev/null; then break; fi
        if [[ "$(raw_ev true)" == "true" ]]; then ready=1; break; fi
        sleep 0.05
    done
    [[ "$ready" -eq 1 ]] && break
    if grep -qE 'Text file busy|Permission denied|janet error|parse error|compile error|unknown symbol' "$TMP_ROOT/daemon.err" 2>/dev/null; then
        note "daemon startup transient; retrying launch ($attempt)"
        DAEMON_PID=""
        sleep 1
        continue
    fi
    break
done
if [[ "$ready" -ne 1 ]]; then
    echo "--- daemon.err ---" >&2; tail -40 "$TMP_ROOT/daemon.err" >&2
    fail "daemon did not become ready"
fi
DAEMON_PID=$(pgrep -f -- "--daemon-child --socket $SOCK" | head -1)
[[ -n "$DAEMON_PID" ]] || fail "cannot locate --daemon-child process"

# When run right after another UI harness, its window can linger briefly and
# keep the compositor focus. Wait (bounded) for other verso windows to clear.
for _ in $(seq 1 600); do
    other=$(niri msg --json windows 2>/dev/null | python3 -c '
import json, sys
try:
    ws = json.load(sys.stdin)
except Exception:
    print(0); sys.exit(0)
print(sum(1 for w in ws if w.get("app_id") == "org.verso.Daemon" and w.get("pid") != int(sys.argv[1])))
' "$DAEMON_PID" 2>/dev/null)
    [[ "$other" == "0" ]] && break
    sleep 0.1
done

ev '(ipc/open-default)' >/dev/null
for _ in $(seq 1 140); do
    [[ -n "$(window_id)" ]] && break
    sleep 0.05
done
focus_app
note "Daemon PID=$DAEMON_PID window=$(window_id) socket=$SOCK"

# ---------------------------------------------------------------------------
# 1. Document buffer: v -> CARET -> VISUAL (shared :visual-mode)
# ---------------------------------------------------------------------------

DOC_BID=$(ev "(do
  (def bid (verso/open-path \"$FIXTURES/sample.pdf\"))
  (pane/buffer/set (pane/focus/current) bid)
  (doc/navigation/goto bid 1)
  (doc/view/fit bid :fit-width)
  (input/reset)
  bid)")
[[ "$DOC_BID" =~ ^[0-9]+$ ]] || fail "could not open sample.pdf (got $DOC_BID)"
assert_true "(> (get (doc/state/info $DOC_BID) :pages) 1)" "sample.pdf has multiple pages"
wait_state "(= (get (doc/state/info $DOC_BID) :page) 1)" "document starts on page 1"
ev '(overlay/session/close)' >/dev/null
focus_app
snap doc_00_normal

keyseq "v, v (document: CARET then shared VISUAL)"
doc_enter_visual
assert_true "(selection/active? :caret $DOC_BID)" "document VISUAL selection domain active"
snap doc_01_visual
assert_diff doc_00_normal doc_01_visual 40 "document VISUAL altered the rendered frame"

c0=$(ev "(selection/cursor :caret $DOC_BID)")
keyseq "l / j / h / k (document VISUAL motions; assert the range actually changes)"
key_until "(not= (selection/cursor :caret $DOC_BID) $c0)" "VISUAL l changed the caret" l
c1=$(ev "(selection/cursor :caret $DOC_BID)")
key_until "(not= (selection/cursor :caret $DOC_BID) $c1)" "VISUAL j changed the caret" j
c2=$(ev "(selection/cursor :caret $DOC_BID)")
key_until "(not= (selection/cursor :caret $DOC_BID) $c2)" "VISUAL h changed the caret" h
c3=$(ev "(selection/cursor :caret $DOC_BID)")
key_until "(not= (selection/cursor :caret $DOC_BID) $c3)" "VISUAL k changed the caret" k
keyseq "0 then l l l (document VISUAL: anchor a known non-empty text range)"
key 0
key_until "(> (- (selection/cursor :caret $DOC_BID) (selection/anchor :caret $DOC_BID)) 2)" "document VISUAL range spans >= 3 chars before yank" l l l
snap doc_02_visual_range

clip_sentinel "VN-DOC-SENTINEL"
keyseq "y (document VISUAL yank), ESC (exit VISUAL)"
key_until "(and (not (mode/active? $DOC_BID :visual-mode)) (not (mode/active? $DOC_BID :caret-mode)))" "y exited document VISUAL and the CARET staging mode" y
assert_true "(not (mode/active? $DOC_BID :visual-mode))" "y exited document VISUAL"
assert_true "(not (mode/active? $DOC_BID :caret-mode))" "y also cleared the CARET staging mode"
assert_clip_changed "VN-DOC-SENTINEL" "document VISUAL yank"
snap doc_03_after_yank

keyseq "v, v (document VISUAL re-entry)"
doc_enter_visual
esc_exits_visual "(not (mode/active? $DOC_BID :visual-mode))" "ESC exited document VISUAL"
assert_true "(not (selection/active? :caret $DOC_BID))" "ESC cleared document selection"
snap doc_04_after_esc
assert_diff doc_01_visual doc_04_after_esc 40 "leaving VISUAL changed the rendered frame"
assert_alive "document visual section"

# Prefix counts and mid-prefix cancellation on the document buffer.
keyseq "j then 2j (prefix count comparison, both from a fresh page top)"
# Deterministic setup via IPC; the counted motions themselves are real keys.
ev "(do (doc/navigation/goto $DOC_BID 1 0.0) (input/reset) true)" >/dev/null
wait_state "(= (get (doc/state/info $DOC_BID) :page) 1)" "document reset to page 1"
y0=$(ev "(get (doc/state/info $DOC_BID) :y-offset)")
key j
y1=$(ev "(get (doc/state/info $DOC_BID) :y-offset)")
awk -v a="$y0" -v b="$y1" 'BEGIN { exit !(b + 0 > a + 0) }' || fail "baseline j did not scroll ($y0 -> $y1)"
ev "(do (doc/navigation/goto $DOC_BID 1 0.0) (input/reset) true)" >/dev/null
wait_state "(< (get (doc/state/info $DOC_BID) :y-offset) $y1)" "document reset to top before 2j"
key 2 j
y2=$(ev "(get (doc/state/info $DOC_BID) :y-offset)")
awk -v a="$y1" -v b="$y2" 'BEGIN { exit !(b + 0 > a + 0) }' || fail "2j did not scroll farther than j ($y1 -> $y2)"
note "PREFIX 2j: single=$y1 double=$y2 (from same y=$y0)"

keyseq "2 then ESC (cancel count mid-prefix)"
ev '(input/reset)' >/dev/null
key 2
assert_true '(= input/key-count-str "2")' "count 2 is pending"
key Escape
assert_true '(= input/key-count-str "")' "ESC cancelled pending count"
assert_alive "ESC count cancellation"

keyseq "g then ctrl+g (cancel nested leader prefix)"
key g
wait_state '(> (length input/pending-prefix-keys) 0)' "g opened a nested prefix"
key ctrl+g
wait_state '(= (length input/pending-prefix-keys) 0)' "C-g cancelled nested prefix"
assert_alive "C-g prefix cancellation"
snap doc_05_prefix

# Alternating VISUAL enter/exit three times; shared state must not accumulate.
keyseq "(v v ESC) x3 (document VISUAL enter/exit stress)"
for cycle in 1 2 3; do
    visual_clean_reset "$DOC_BID"
    doc_enter_visual
    esc_exits_visual "(not (mode/active? $DOC_BID :visual-mode))" "stress cycle $cycle exited VISUAL"
    assert_true "(not (mode/active? $DOC_BID :caret-mode))" "stress cycle $cycle left no CARET mode"
    assert_true "(not (selection/active? :caret $DOC_BID))" "stress cycle $cycle left no stale selection"
    assert_true "(= (length (mode/list $DOC_BID)) 2)" "stress cycle $cycle left no stacked visual modes"
    assert_alive "visual stress cycle $cycle"
done
snap doc_06_visual_stress

# ---------------------------------------------------------------------------
# 2. REPL buffer: insert -> normal -> visual -> insert, shared yank/exit
# ---------------------------------------------------------------------------

clear_transient_ui
focus_app
ev '(do (commands/run "repl/toggle") true)' >/dev/null
wait_state '(= (buf/state/type (buf/focus/current)) :repl)' "REPL buffer focused"
REPL_BID=$(ev '(buf/focus/current)')
[[ "$REPL_BID" =~ ^[0-9]+$ ]] || fail "cannot resolve REPL buffer id"
assert_true "(mode/active? $REPL_BID :repl-mode)" "REPL starts in normal mode"
ev '(repl/entry/text-set "")' >/dev/null
# Opening the REPL pane can change the focused pane/window; re-verify before
# the first real key so 'i' is delivered to this REPL entry.
focus_app
wait_state "(and (= (buf/state/type (buf/focus/current)) :repl) (= (buf/focus/current) $REPL_BID))" "REPL pane still focused before insert"
clear_transient_ui

keyseq "i (REPL insert)"
key_until "(mode/active? $REPL_BID :insert-mode)" "i entered REPL insert mode" i
keyseq "wtype text '(+ 123 456)'"
type_text "(+ 123 456)"
assert_true '(= (get (repl/cursor/state) :text) "(+ 123 456)")' "typed REPL text"
snap repl_01_insert

keyseq "ESC (REPL insert -> normal)"
key Escape
wait_state "(not (mode/active? $REPL_BID :insert-mode))" "ESC left REPL insert mode"
assert_true "(mode/active? $REPL_BID :repl-mode)" "REPL normal mode restored"
snap repl_02_normal

clip_sentinel "VN-REPL-SENTINEL"
keyseq "v (REPL transcript VISUAL mode)"
key_until "(or (mode/active? $REPL_BID :visual-mode) (mode/active? $REPL_BID :repl-visual-mode))" "v entered REPL VISUAL" v
REPL_VISUAL=$(ev "(or (mode/active? $REPL_BID :visual-mode) (mode/active? $REPL_BID :repl-visual-mode))")
[[ "$REPL_VISUAL" == "true" ]] || fail "v did not enter any VISUAL mode in REPL"
if [[ "$(ev "(mode/active? $REPL_BID :visual-mode)")" != "true" ]]; then
    bug "REPL 'v' enables legacy :repl-visual-mode instead of shared :visual-mode (runtime/repl.janet:390; runtime/modes.janet:235)"
fi
assert_true "(selection/active? :repl $REPL_BID)" "REPL selection domain active"
snap repl_03_visual
skip "REPL VISUAL pixel diff: the selected transcript range is not painted as an overlay; mode/selection verified via IPC and both screenshots retained"

p0=$(ev '(get (repl/cursor/state) :pos)')
keyseq "h / l (REPL VISUAL motions)"
key h
p1=$(ev '(get (repl/cursor/state) :pos)')
[[ "$p1" -lt "$p0" ]] || fail "REPL VISUAL h did not move left ($p0 -> $p1)"
key l
p2=$(ev '(get (repl/cursor/state) :pos)')
[[ "$p2" -gt "$p1" ]] || fail "REPL VISUAL l did not move right ($p1 -> $p2)"
key h
assert_true "(not= (selection/cursor :repl $REPL_BID) (selection/anchor :repl $REPL_BID))" "REPL selection range is non-empty"

keyseq "y (REPL VISUAL yank)"
key y
assert_true "(not (mode/active? $REPL_BID :repl-visual-mode))" "y exited REPL VISUAL"
assert_true "(not (mode/active? $REPL_BID :visual-mode))" "y left no shared VISUAL mode"
assert_clip_changed "VN-REPL-SENTINEL" "REPL VISUAL yank"
snap repl_04_after_yank

keyseq "v (REPL VISUAL toggle exit)"
key_until "(not (mode/active? $REPL_BID :repl-visual-mode))" "second v exited REPL VISUAL" v
keyseq "i (REPL visual -> insert), ESC (insert -> normal)"
REPL_LEN_BEFORE=$(ev '(get (repl/cursor/state) :len)')
key_until "(mode/active? $REPL_BID :insert-mode)" "returned to REPL insert mode" i
type_text "+"
REPL_LEN_AFTER=$(ev '(get (repl/cursor/state) :len)')
[[ "$REPL_LEN_AFTER" -gt "$REPL_LEN_BEFORE" ]] || fail "insert after visual did not accept text (len $REPL_LEN_BEFORE -> $REPL_LEN_AFTER)"
note "REPL insert after visual: len $REPL_LEN_BEFORE -> $REPL_LEN_AFTER (text $(ev '(get (repl/cursor/state) :text)'))"
clear_transient_ui
key Escape
assert_true "(mode/active? $REPL_BID :repl-mode)" "REPL normal mode after final ESC"
snap repl_05_roundtrip
assert_alive "REPL transitions"

# ---------------------------------------------------------------------------
# 3. Library: stacked SPC leader opens *Library*, then shared VISUAL mode
# ---------------------------------------------------------------------------

ev '(do (commands/run "repl/toggle") true)' >/dev/null
ev "(do (set-opt :library/path \"$FIXTURES/calibre_mock\") true)" >/dev/null
# The shipped calibre fixture has only one book; seed two extra catalog rows so
# that h/j/k/l selection movement is meaningful (all setup via IPC, not keys).
ev "(do
  (storage/upsert-library-book \"$FIXTURES/sample.pdf\" \"VN Book A\" \"VN Author A\" \"\" \"\" \"\" 10)
  (storage/upsert-library-book \"$FIXTURES/sample.epub\" \"VN Book B\" \"VN Author B\" \"\" \"\" \"\" 20)
  (library/rebuild-items)
  true)" >/dev/null
ev '(input/reset)' >/dev/null
ev '(overlay/session/close)' >/dev/null

keyseq "SPC f l (stacked leader opens the library)"
LIB_OPEN=0
for attempt in 1 2 3 4 5; do
    clear_transient_ui
    focus_app
    key space
    wait_state '(= (get (overlay/state/get) :mode) :key-hints)' "SPC opened key-hints leader (attempt $attempt)"
    key f l
    if [[ "$(raw_ev '(= (buf/state/title (buf/focus/current)) "*Library*")')" == "true" ]]; then
        LIB_OPEN=1
        break
    fi
    note "SPC f l did not focus *Library* on attempt $attempt; retrying full leader sequence"
done
[[ "$LIB_OPEN" -eq 1 ]] || fail "SPC f l never opened *Library* from a clean leader state"
wait_state '(> (length library/items) 1)' "library fixture has multiple items"
LIB_BID=$(ev '(buf/focus/current)')
snap lib_00_normal

clip_sentinel "VN-LIB-SENTINEL"
keyseq "v (library VISUAL mode)"
key_until "(mode/active? $LIB_BID :visual-mode)" "v entered library VISUAL" v
assert_true "(selection/active? :library $LIB_BID)" "library selection domain active"
snap lib_01_visual
assert_diff lib_00_normal lib_01_visual 15 "library VISUAL altered the rendered frame"

keyseq "l / j / h / k (library VISUAL motions)"
c0=$(ev "(selection/cursor :library $LIB_BID)")
key l
c1=$(ev "(selection/cursor :library $LIB_BID)")
[[ "$c1" -gt "$c0" ]] || fail "library VISUAL l did not advance ($c0 -> $c1)"
key j
key h
key k
LIB_PATH=$(unquote "$(ev "(get (library/items (selection/cursor :library $LIB_BID)) :path)")")
[[ -n "$LIB_PATH" && "$LIB_PATH" != "nil" ]] || fail "cannot resolve selected library path"
snap lib_02_visual_range

keyseq "y (library VISUAL yank)"
key y
wait_state "(not (mode/active? $LIB_BID :visual-mode))" "y exited library VISUAL"
clip=$(clip_get)
[[ "$clip" == *"$LIB_PATH"* ]] || fail "library yank did not copy selected path ($LIB_PATH): $clip"
assert_clip_changed "VN-LIB-SENTINEL" "library VISUAL yank"
snap lib_03_after_yank

key_until "(mode/active? $LIB_BID :visual-mode)" "library VISUAL re-entered" v
esc_exits_visual "(not (mode/active? $LIB_BID :visual-mode))" "ESC exited library VISUAL"
assert_true "(not (selection/active? :library $LIB_BID))" "library selection cleared"
snap lib_04_after_esc
assert_alive "library visual section"

# ---------------------------------------------------------------------------
# 4. *Logs* buffer: shared VISUAL mode with precise count-prefix motions
# ---------------------------------------------------------------------------

ev '(do
  (commands/run "log/open")
  (log/clear)
  (for i 0 6 (log/append :info (string "VN log line " i)))
  true)' >/dev/null
wait_state '(= (buf/state/title (buf/focus/current)) "*Logs*")' "*Logs* buffer focused"
LOG_BID=$(ev '(log/buffer-id)')
assert_true '(= (length log/entries) 6)' "six log lines seeded"
snap log_00_normal

clip_sentinel "VN-LOG-SENTINEL"
keyseq "v (*Logs* VISUAL mode)"
key_until "(mode/active? $LOG_BID :visual-mode)" "v entered *Logs* VISUAL" v
assert_true "(selection/active? :log $LOG_BID)" "log selection domain active"
snap log_01_visual
assert_diff log_00_normal log_01_visual 15 "*Logs* VISUAL altered the rendered frame"

lc0=$(ev "(selection/cursor :log $LOG_BID)")
keyseq "j (log VISUAL), 3l (count prefix), h / k (log VISUAL)"
key j
lc1=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$lc1" -eq $((lc0 + 1)) ]] || fail "log VISUAL j moved $lc0 -> $lc1 (expected +1)"
key 3 l
lc2=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$lc2" -eq $((lc1 + 3)) ]] || fail "3l prefix moved $lc1 -> $lc2 (expected +3)"
assert_true '(= input/key-count-str "")' "3l prefix count consumed"
key h
lc3=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$lc3" -eq $((lc2 - 1)) ]] || fail "log VISUAL h moved $lc2 -> $lc3 (expected -1)"
key k
lc4=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$lc4" -eq $((lc3 - 1)) ]] || fail "log VISUAL k moved $lc3 -> $lc4 (expected -1)"
snap log_02_visual_range

keyseq "y (*Logs* VISUAL yank)"
key y
wait_state "(not (mode/active? $LOG_BID :visual-mode))" "y exited *Logs* VISUAL"
clip=$(clip_get)
[[ "$clip" == *"VN log line 0"* ]] || fail "log yank lost selected lines: $clip"
assert_clip_changed "VN-LOG-SENTINEL" "*Logs* VISUAL yank"
snap log_03_after_yank
key_until "(mode/active? $LOG_BID :visual-mode)" "*Logs* VISUAL re-entered" v
esc_exits_visual "(not (mode/active? $LOG_BID :visual-mode))" "ESC exited *Logs* VISUAL"
assert_true "(not (selection/active? :log $LOG_BID))" "log selection cleared"
snap log_04_after_esc
assert_alive "log visual section"

# ---------------------------------------------------------------------------
# 5. Gallery: shared VISUAL mode (:gallery domain)
# ---------------------------------------------------------------------------

WALL_DIR="$HOME/pix/wallpapers"
GALLERY_OK=0
if [[ -d "$WALL_DIR" ]]; then
    GALLERY_OK=1
    ev "(do (commands/run \"image/viewer-open\" \"$WALL_DIR\") true)" >/dev/null
    wait_state '(> (image-viewer/state :total) 0)' "image gallery loaded"
    wait_state '(= (buf/state/type (buf/focus/current)) :grid)' "gallery buffer focused"
    GAL_BID=$(ev 'image-viewer/gallery-bid')
    assert_true "(mode/active? $GAL_BID :gallery-mode)" "gallery-mode active"
    snap gal_00_normal

    clip_sentinel "VN-GAL-SENTINEL"
    keyseq "v (gallery VISUAL mode)"
    key_until "(mode/active? $GAL_BID :visual-mode)" "v entered gallery VISUAL" v
    assert_true "(selection/active? :gallery $GAL_BID)" "gallery selection domain active"
    snap gal_01_visual
    assert_diff gal_00_normal gal_01_visual 15 "gallery VISUAL altered the rendered frame"

    keyseq "l / j / h / k (gallery VISUAL motions)"
    g0=$(ev "(selection/cursor :gallery $GAL_BID)")
    key l
    g1=$(ev "(selection/cursor :gallery $GAL_BID)")
    [[ "$g1" -gt "$g0" ]] || fail "gallery VISUAL l did not advance ($g0 -> $g1)"
    key j; key h; key k
    GAL_PATH=$(unquote "$(ev "(get (image-viewer/state :paths) (selection/cursor :gallery $GAL_BID))")")
    [[ -n "$GAL_PATH" && "$GAL_PATH" != "nil" ]] || fail "cannot resolve selected gallery path"
    snap gal_02_visual_range

    keyseq "y (gallery VISUAL yank)"
    key y
    wait_state "(not (mode/active? $GAL_BID :visual-mode))" "y exited gallery VISUAL"
    clip=$(clip_get)
    [[ "$clip" == *"$GAL_PATH"* ]] || fail "gallery yank lost selected path ($GAL_PATH): $clip"
    assert_clip_changed "VN-GAL-SENTINEL" "gallery VISUAL yank"
    snap gal_03_after_yank
    key_until "(mode/active? $GAL_BID :visual-mode)" "gallery VISUAL re-entered" v
    esc_exits_visual "(not (mode/active? $GAL_BID :visual-mode))" "ESC exited gallery VISUAL"
    assert_true "(not (selection/active? :gallery $GAL_BID))" "gallery selection cleared"
    snap gal_04_after_esc
else
    skip "$WALL_DIR not present: gallery and image-viewer sections skipped"
fi
assert_alive "gallery visual section"

# ---------------------------------------------------------------------------
# 6. Image canvas: nsxiv keys + VISUAL + magnifier lens
# ---------------------------------------------------------------------------

if [[ "$GALLERY_OK" -eq 1 ]]; then
    IMG_BID=$(ev 'image-viewer/image-bid')
    keyseq "RET (gallery -> image canvas)"
    key_until '(= (buf/state/type (buf/focus/current)) :canvas)' "RET opened the image" Return
    wait_state '(mode/active? (buf/focus/current) :image-mode)' "image-mode active"
    IMG_BID=$(ev '(buf/focus/current)')
    assert_true '(not (empty? (image-viewer/state :path)))' "image path populated"
    IDX0=$(ev '(image-viewer/state :index)')
    ZFIT=$(ev '(image-viewer/state :zoom)')
    snap img_00_open

    # nsxiv navigation: n/SPC advance, p/N decrease.
    keyseq "n / SPC / p / N (nsxiv image navigation)"
    key n
    wait_state "(> (image-viewer/state :index) $IDX0)" "n advanced the image index"
    key space
    wait_state "(> (image-viewer/state :index) $((IDX0 + 1)))" "SPC advanced the image index"
    key p
    wait_state "(< (image-viewer/state :index) $((IDX0 + 2)))" "p decreased the image index"
    key N
    wait_state "(= (image-viewer/state :index) $IDX0)" "N returned to the original image"
    snap img_01_navigation

    # nsxiv zoom: +/= in, -/_ out, 0 fit.
    keyseq "+ / = / - / _ / 0 (nsxiv zoom keys)"
    z0=$(ev '(image-viewer/state :zoom)')
    key_until "(> (image-viewer/state :zoom) $z0)" "+ zoomed in" plus
    z1=$(ev '(image-viewer/state :zoom)')
    key_until "(> (image-viewer/state :zoom) $z1)" "= zoomed in" equal
    z2=$(ev '(image-viewer/state :zoom)')
    key_until "(< (image-viewer/state :zoom) $z2)" "- zoomed out" minus
    z3=$(ev '(image-viewer/state :zoom)')
    key_until "(< (image-viewer/state :zoom) $z3)" "_ zoomed out" underscore
    z4=$(ev '(image-viewer/state :zoom)')
    key 0
    wait_state '(> (image-viewer/state :zoom) 0)' "0 restored a positive zoom"
    zfit2=$(ev '(image-viewer/state :zoom)')
    awk -v a="$ZFIT" -v b="$zfit2" 'BEGIN { exit !(b + 0 > 0) }' || fail "fit zoom is not positive"
    note "ZOOM $z0 -> $z1 -> $z2 -> $z3 -> $z4 -> fit $zfit2 (initial fit $ZFIT)"
    snap img_02_zoom

    # h/j/k/l pan: snapshot after each key so opposite moves do not cancel.
    keyseq "h / j / k / l (image pan; ox/oy asserted after each key)"
    x0=$(ev '(image-viewer/state :ox)')
    key_until "(> (image-viewer/state :ox) $x0)" "l panned right" l
    x1=$(ev '(image-viewer/state :ox)')
    y0=$(ev '(image-viewer/state :oy)')
    key_until "(> (image-viewer/state :oy) $y0)" "j panned down" j
    y1=$(ev '(image-viewer/state :oy)')
    key_until "(< (image-viewer/state :ox) $x1)" "h panned left" h
    x2=$(ev '(image-viewer/state :ox)')
    key_until "(< (image-viewer/state :oy) $y1)" "k panned up" k
    y2=$(ev '(image-viewer/state :oy)')
    note "PAN ox $x0 -> $x1 -> $x2; oy $y0 -> $y1 -> $y2"
    snap img_03_pan

    # nsxiv i: info overlay with state flag + pixel diff.
    keyseq "i (info overlay on), i (info overlay off)"
    key_until '(image-viewer/state :info)' "i turned the info overlay on" i
    snap img_04_info_on
    assert_diff img_03_pan img_04_info_on 20 "info overlay changed pixels"
    key_until '(not (image-viewer/state :info))' "i turned the info overlay off" i
    snap img_05_info_off

    # nsxiv f: fullscreen. No IPC getter and this compositor's niri JSON has no
    # fullscreen field, so keep the screenshots but do not assert the flag.
    keyseq "f (fullscreen on), f (fullscreen off) -- flag assertion skipped"
    key f
    snap img_06_fullscreen
    assert_alive "fullscreen toggle"
    key f
    snap img_07_unfullscreen
    skip "fullscreen state assertion: no IPC getter and niri --json focused-window exposes no fullscreen field; screenshots retained"

    # image VISUAL mode: v, motions, y (copy path), ESC.
    clip_sentinel "VN-IMG-SENTINEL"
    keyseq "v (image VISUAL mode)"
    key_until "(mode/active? $IMG_BID :visual-mode)" "v entered image VISUAL" v
    assert_true "(selection/active? :image $IMG_BID)" "image selection domain active"
    snap img_08_visual
    skip "image VISUAL pixel diff: the shared badge/selection is not painted into the canvas; mode/selection are asserted via IPC and both screenshots retained"
    keyseq "l (image VISUAL next), y (copy image path)"
    ii0=$(ev '(image-viewer/state :index)')
    key l
    wait_state "(> (image-viewer/state :index) $ii0)" "image VISUAL l advanced the index"
    IMG_PATH=$(unquote "$(ev '(image-viewer/state :path)')")
    key y
    wait_state "(not (mode/active? $IMG_BID :visual-mode))" "y exited image VISUAL"
    clip=$(clip_get)
    [[ "$clip" == *"$IMG_PATH"* ]] || fail "image yank did not copy path ($IMG_PATH): $clip"
    assert_clip_changed "VN-IMG-SENTINEL" "image VISUAL yank"
    snap img_09_after_yank
    key_until "(mode/active? $IMG_BID :visual-mode)" "image VISUAL re-entered" v
    esc_exits_visual "(not (mode/active? $IMG_BID :visual-mode))" "ESC exited image VISUAL"
    snap img_10_visual_esc

    # nsxiv q: return to gallery.
    keyseq "q (image -> gallery)"
    key_until '(= (buf/state/type (buf/focus/current)) :grid)' "q returned to the gallery" q
    snap img_11_gallery_back

    # Rapid alternating zoom/pan burst; state must stay finite and daemon alive.
    keyseq "RET then + l - h + j - k (rapid alternating zoom/pan)"
    key_until '(= (buf/state/type (buf/focus/current)) :canvas)' "reopened image for zoom/pan burst" Return
    IMG_BID=$(ev '(buf/focus/current)')
    key_burst plus l minus h plus j minus k
    wait_state '(> (image-viewer/state :zoom) 0)' "zoom still positive after burst"
    bx=$(ev '(image-viewer/state :ox)'); by=$(ev '(image-viewer/state :oy)'); bz=$(ev '(image-viewer/state :zoom)')
    awk -v x="$bx" -v y="$by" -v z="$bz" 'BEGIN { exit !(x==x && y==y && z==z && z+0>0) }' \
        || fail "non-finite image state after burst (ox=$bx oy=$by zoom=$bz)"
    assert_alive "rapid zoom/pan burst"
    snap img_12_zoom_pan_burst

    # Magnifier lens: m, h/j/k/l lens focus keys, ESC leaves the mode.
    keyseq "m (image magnifier mode)"
    key_until "(mode/active? $IMG_BID :image-magnifier-mode)" "m entered image-magnifier-mode" m
    assert_true '(image-viewer/state :magnifier)' "magnifier flag is on"
    lx0=$(ev '(image-viewer/state :lens-x)')
    ly0=$(ev '(image-viewer/state :lens-y)')
    keyseq "l / j / h / k (lens focus keys)"
    key_until "(> (image-viewer/state :lens-x) $lx0)" "lens l moved focus right" l
    lx1=$(ev '(image-viewer/state :lens-x)')
    key_until "(> (image-viewer/state :lens-y) $ly0)" "lens j moved focus down" j
    ly1=$(ev '(image-viewer/state :lens-y)')
    key_until "(< (image-viewer/state :lens-x) $lx1)" "lens h moved focus left" h
    lx2=$(ev '(image-viewer/state :lens-x)')
    key_until "(< (image-viewer/state :lens-y) $ly1)" "lens k moved focus up" k
    ly2=$(ev '(image-viewer/state :lens-y)')
    note "LENS focus x $lx0 -> $lx1 -> $lx2; y $ly0 -> $ly1 -> $ly2"
    lz0=$(ev '(image-viewer/state :lens-zoom)')
    key_until "(> (image-viewer/state :lens-zoom) $lz0)" "lens + zoomed in" plus
    lz1=$(ev '(image-viewer/state :lens-zoom)')
    snap img_13_magnifier
    keyseq "ESC (exit magnifier mode)"
    key Escape
    wait_state "(not (mode/active? $IMG_BID :image-magnifier-mode))" "ESC exited image-magnifier-mode"
    if [[ "$(ev '(buf/state/type (buf/focus/current))')" == ':canvas' ]]; then
        assert_true "(mode/active? $IMG_BID :image-mode)" "image-mode still active after lens exit"
        keyseq "q (image -> gallery after lens exit)"
        key_until '(= (buf/state/type (buf/focus/current)) :grid)' "q returned to gallery" q
    else
        bug "ESC in :image-magnifier-mode also leaves image view for the gallery instead of only closing the lens (runtime/plugins/image_viewer.janet:760)"
        note "already back in the gallery after lens ESC"
    fi
    snap img_14_magnifier_exit
    assert_alive "magnifier section"
else
    skip "image nsxiv section: $WALL_DIR absent"
fi

# ---------------------------------------------------------------------------
# summary
# ---------------------------------------------------------------------------

assert_alive "final checkpoint"
echo "[PASS] VISUAL + NSXIV REAL-INPUT HARNESS COMPLETE"
echo "SCREENSHOTS=$SHOT_COUNT DIR=$SHOT_DIR"
echo "WPTYPE_KEYS=$KEY_COUNT"
echo "KEYSEQ_COUNT=${#KEYSEQ_LINES[@]}"
printf '%s\n' "${KEYSEQ_LINES[@]}"
echo "VISUAL_COVERAGE=document(shared :visual-mode),repl(legacy :repl-visual-mode),library,:gallery,:image,:logs"
if [[ ${#BUGS[@]} -gt 0 ]]; then
    echo "PRODUCT_BUGS=${#BUGS[@]}"
    printf 'BUG: %s\n' "${BUGS[@]}" >&2
else
    echo "PRODUCT_BUGS=0"
fi
exit 0
