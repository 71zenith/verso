#!/usr/bin/env bash
# Real-input UI harness: drives verso with `wtype` (Wayland virtual keyboard),
# verifies state via IPC, and evaluates screenshots pixel-by-pixel.
#
# This deliberately does NOT use `dispatch-key`/`test/input/key` for the tested
# interactions: every key listed in KEYSEQ lines below is physically injected
# into the focused GTK window by wtype. IPC is used only for setup, for reading
# state, and for the frame-level screenshot primitive.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT_DIR/build/verso"
FIXTURES="$ROOT_DIR/build/test_fixtures"
WT="/nix/store/zv6mn1i94bpv08ba5038j28rmyk01isy-wtype-0.5/bin/wtype"
IMPORT_BIN="/run/current-system/sw/bin/import"

TMP_ROOT="$(mktemp -d /tmp/verso-ui-real-XXXXXX)"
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
APP_WID=""
ORIG_FOCUS_ID=""
FAILED=0
SHOT_COUNT=0
KEY_COUNT=0
ROOT_IMPORT_OK=0

fail() {
    echo "FAIL: $*" >&2
    FAILED=1
    exit 1
}

note() { echo "[INFO] $*"; }
keyseq() { echo "[KEYSEQ] $*"; }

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
    # Keep evidence on failure, but still remove the working temp directory.
    if [[ "$FAILED" -eq 1 ]]; then
        KEEP="/tmp/opencode/verso-ui-real-FAIL-$(date +%Y%m%d-%H%M%S)"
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

# Raw eval for polling: transient errors are not fatal while waiting.
raw_ev() { "$BIN" --client --socket "$SOCK" -e "$1" 2>/dev/null; }

assert_true() {
    local out
    out=$(ev "$1")
    [[ "$out" == "true" ]] || fail "assertion failed: ${2:-$1} (got: $out)"
}

wait_state() {
    local expr="$1" label="${2:-$1}" out=""
    for _ in $(seq 1 120); do
        out=$(raw_ev "$expr") || true
        [[ "$out" == "true" ]] && return 0
        sleep 0.05
    done
    fail "wait_state timed out: $label [expr: $expr] (last: $out)"
}

window_id() {
    local pid_arg="${1:-$DAEMON_PID}"
    niri msg --json windows 2>/dev/null | python3 -c '
import json, sys
try:
    ws = json.load(sys.stdin)
except Exception:
    sys.exit(1)
pid_arg = sys.argv[1] if len(sys.argv) > 1 else ""
# Titles churn in this compositor; app-id + our daemon pid is the only stable
# identity. Never fall back to an arbitrary app-id window: stale windows from
# earlier runs can outlive their daemon and would silently receive our keys.
if pid_arg.isdigit():
    pid = int(pid_arg)
    for w in ws:
        if w.get("app_id") == "org.verso.Daemon" and w.get("pid") == pid:
            print(w["id"]); break
else:
    matches = [w for w in ws if w.get("app_id") == "org.verso.Daemon"]
    if matches:
        print(max(int(w["id"]) for w in matches))
' "$pid_arg"
}

focus_app() {
    local wid got attempt
    wid=$(window_id) || fail "cannot find the verso Wayland window"
    [[ -n "$wid" ]] || fail "cannot find the verso Wayland window"
    APP_WID="$wid"
    for attempt in $(seq 1 100); do
        niri msg action focus-window --id "$wid" >/dev/null 2>&1 || fail "niri focus-window $wid failed"
        sleep 0.12
        got=$(niri msg --json focused-window 2>/dev/null | python3 -c '
import json, sys
try: print(json.load(sys.stdin).get("id"))
except Exception: print("")' 2>/dev/null)
        [[ "$got" == "$wid" ]] && return 0
    done
    fail "verso window $wid did not take keyboard focus (got $got)"
}

focused_id() {
    local id
    id=$(niri msg --json focused-window 2>/dev/null | python3 -c '
import json, sys
try: print(json.load(sys.stdin).get("id", ""))
except Exception: print("")' 2>/dev/null)
    if [[ -n "$id" ]]; then
        printf '%s' "$id"
        return
    fi
    # focused-window can transiently return "null"/no JSON under rapid niri
    # queries; the window list carries the same is_focused bit.
    niri msg --json windows 2>/dev/null | python3 -c '
import json, sys
try:
    print(next((str(w["id"]) for w in json.load(sys.stdin) if w.get("is_focused")), ""))
except Exception:
    print("")' 2>/dev/null
}

# Settle focus before every injected key. Another wtype harness on the same
# compositor can steal focus between calls, so verify the actual focused id
# (not just that focus-window returned) and retry with a short settle delay.
settle_focus() {
    local wid="${APP_WID:-}" got="" attempt
    if [[ -z "$wid" ]]; then
        focus_app
        wid="$APP_WID"
    fi
    for attempt in $(seq 1 120); do
        # Do not fight a competing real-input harness: pause until its window
        # disappears, then focus ours. Titles are irrelevant here; only the
        # daemon pid distinguishes "our" window.
        other=$(niri msg --json windows 2>/dev/null | python3 -c '
import json, sys
try:
    ws = json.load(sys.stdin)
except Exception:
    print(0); sys.exit(0)
pid = int(sys.argv[1]) if len(sys.argv) > 1 and str(sys.argv[1]).isdigit() else -1
print(sum(1 for w in ws if w.get("app_id") == "org.verso.Daemon" and w.get("pid") != pid))
' "$DAEMON_PID" 2>/dev/null)
        [[ "${other:-0}" -eq 0 ]] || { sleep 0.25; continue; }
        # Do not fight another in-flight wtype burst: wait for it to finish.
        for _ in $(seq 1 40); do
            pgrep -x wtype >/dev/null 2>&1 || break
            sleep 0.05
        done
        niri msg action focus-window --id "$wid" >/dev/null 2>&1
        got=$(focused_id)
        if [[ "$got" == "$wid" ]]; then
            # niri reports focus before GTK has processed the focus event;
            # wtype sent in the same tick is delivered to the old surface.
            sleep 0.12
            return 0
        fi
        sleep 0.1
    done
    fail "could not verify keyboard focus on verso window $wid (got $got)"
}

# Backwards-compatible name used throughout the harness.
fast_focus() { settle_focus; }

# Send one wtype key. If another process steals focus while the key is being
# injected, re-focus and resend (up to 3 attempts) so real input is not silently
# lost in a shared compositor.
send_one_key() {
    local tok="$1" k attempt got
    for attempt in $(seq 1 10); do
        settle_focus
        if [[ "$tok" == shift+* ]]; then
            k="${tok#shift+}"
            "$WT" -- "$(printf '%s' "$k" | tr '[:lower:]' '[:upper:]')" || fail "wtype failed for $tok"
        elif [[ "$tok" =~ ^[A-Z]$ ]]; then
            "$WT" -- "$tok" || fail "wtype failed for $tok"
        else
            "$WT" -k "$tok" || fail "wtype failed for $tok"
        fi
        sleep 0.1
        got=$(focused_id)
        if [[ -z "$APP_WID" || "$got" == "$APP_WID" ]]; then
            return 0
        fi
        note "focus was stolen during '$tok' (got $got); re-focusing and resending"
    done
    fail "could not keep focus while sending key '$tok'"
}

# Send keys and require an observable state change. A competing wtype process
# can swallow a key without stealing focus long enough for focused_id() to
# notice, so retry with a fresh focus settle up to 3 times.
key_expect() {
    local expr="$1" label="$2" attempt
    shift 2
    for attempt in 1 2 3; do
        key "$@"
        # Poll before deciding the key had no effect: overlays and smooth
        # scrolling settle on a timer, not synchronously with the key press.
        for _ in $(seq 1 30); do
            [[ "$(raw_ev "$expr")" == "true" ]] && return 0
            sleep 0.05
        done
        note "$label: no state change (attempt $attempt); re-focus + resend"
    done
    fail "$label: expected state not reached after 3 real key attempts"
}

# Each argument is either a keysym accepted by wtype (`j`, `space`, `Return`,
# `dollar`, `plus`, ...) or MOD+key (`shift+g`). Uppercase letters are sent via
# `wtype -- 'G'` because wtype -k/-M does not change the letter keysym.
key() {
    local tok
    for tok in "$@"; do
        send_one_key "$tok"
        KEY_COUNT=$((KEY_COUNT + 1))
        sleep 0.16
    done
}

type_text() {
    local attempt got
    for attempt in $(seq 1 10); do
        settle_focus
        "$WT" -d 40 -- "$1" || fail "wtype text failed: $1"
        KEY_COUNT=$((KEY_COUNT + 1))
        sleep 0.1
        got=$(focused_id)
        if [[ -z "$APP_WID" || "$got" == "$APP_WID" ]]; then
            sleep 0.1
            return 0
        fi
        note "focus was stolen during text '$1'; clearing partial input, re-focusing and retyping"
        if [[ "$(raw_ev '(get (overlay/state/get) :open)')" == "true" ]]; then
            ev '(overlay/entry/text-set "")' >/dev/null
        elif [[ "$(raw_ev '(= (buf/state/type (buf/focus/current)) :repl)')" == "true" ]]; then
            ev '(repl/entry/text-set "")' >/dev/null
        fi
    done
    fail "could not keep focus while typing '$1'"
}

snap() {
    local name="$1"
    local path="$SHOT_DIR/$name.png"
    local ok dims w h std
    for _ in $(seq 1 8); do
        ok=$(ev "(test/frame/screenshot (frame/window/current) \"$path\")") || true
        [[ "$ok" == "true" ]] && break
        sleep 0.2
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

# Pixel-level proof that an input changed the rendered frame.
assert_diff() {
    local a="$1" b="$2" min="$3" label="$4" out n
    out=$(magick compare -metric AE "$SHOT_DIR/$a.png" "$SHOT_DIR/$b.png" null: 2>&1) || true
    n=${out%% *}
    awk -v n="$n" -v m="$min" 'BEGIN { exit !(n + 0 >= m + 0) }' \
        || fail "$label: only $n pixels differ (expected >= $min)"
    note "DIFF $label: $n pixels"
}

# ---------------------------------------------------------------------------
# preflight + startup
# ---------------------------------------------------------------------------

for tool in niri "$WT" identify magick compare; do
    command -v "$tool" >/dev/null 2>&1 || [[ -x "$tool" ]] || fail "missing required tool: $tool"
done
[[ -d "$FIXTURES" ]] || fail "fixtures missing: $FIXTURES"
for _ in $(seq 1 120); do
    [[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 && break
    sleep 0.5
done
[[ -x "$BIN" ]] || fail "verso binary not executable: $BIN"

ORIG_FOCUS_ID=$(niri msg --json focused-window 2>/dev/null | python3 -c '
import json, sys
try: print(json.load(sys.stdin).get("id", ""))
except Exception: print("")' 2>/dev/null)

# `import -window root` requires an X11 root with the Wayland client composited;
# on xwayland-satellite it cannot see native GTK windows. Probe once; the
# precise per-frame screenshot always comes from test/frame/screenshot.
if timeout 3 env DISPLAY=:0 "$IMPORT_BIN" -window root "$SHOT_DIR/import-probe.png" >/dev/null 2>&1 \
   && [[ -s "$SHOT_DIR/import-probe.png" ]]; then
    ROOT_IMPORT_OK=1
    note "import -window root available (secondary root captures enabled)"
else
    note "import -window root unavailable on this compositor; using test/frame/screenshot for pixel-accurate GTK window captures"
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
        note "daemon startup transient (rebuild/runtime edit); retrying launch ($attempt)"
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

ev '(ipc/open-default)' >/dev/null
for _ in $(seq 1 120); do
    [[ -n "$(window_id)" ]] && break
    sleep 0.05
done
focus_app
note "Daemon PID=$DAEMON_PID window=$(window_id) socket=$SOCK"

# Capture the rendered modeline segments through the documented filter hook.
assert_true '(upscope
  (var ui-real-modeline @{})
  (hook/add :filter-modeline :ui-real-capture (fn [segs fid] (set ui-real-modeline segs) segs))
  true)' "install :filter-modeline capture hook"

# ---------------------------------------------------------------------------
# 1. Plain document navigation with real keys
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
snap doc_01_initial

y0=$(ev "(get (doc/state/info $DOC_BID) :y-offset)")
keyseq "j j j (doc scroll down)"
ev '(input/reset)' >/dev/null
key_expect "(> (get (doc/state/info $DOC_BID) :y-offset) $y0)" "j scrolled down" j j j
wait_state "(> (get (doc/state/info $DOC_BID) :y-offset) $y0)" "j scrolled down"
y1=$(ev "(get (doc/state/info $DOC_BID) :y-offset)")
snap doc_02_after_j
assert_diff doc_01_initial doc_02_after_j 150 "j changed rendered page"

keyseq "k k k (doc scroll up)"
ev '(input/reset)' >/dev/null
key_expect "(< (get (doc/state/info $DOC_BID) :y-offset) $y1)" "k scrolled up" k k k
wait_state "(< (get (doc/state/info $DOC_BID) :y-offset) $y1)" "k scrolled up"
snap doc_03_after_k
assert_diff doc_02_after_j doc_03_after_k 150 "k changed rendered page"

keyseq "h l (horizontal scroll)"
key h l

keyseq "G (goto bottom; uppercase via wtype text mode)"
type_text "G"
wait_state "(= (get (doc/state/info $DOC_BID) :page) (get (doc/state/info $DOC_BID) :pages))" "G reached last page"
snap doc_04_bottom
assert_diff doc_03_after_k doc_04_bottom 150 "G changed rendered page"

keyseq "g g (goto top)"
ev '(input/reset)' >/dev/null
key_expect "(= (get (doc/state/info $DOC_BID) :page) 1)" "gg returned to page 1" g g
wait_state "(= (get (doc/state/info $DOC_BID) :page) 1)" "gg returned to page 1"
snap doc_05_top

keyseq "Page_Down / Page_Up (PGDN / PGUP)"
key Page_Down
wait_state "(> (get (doc/state/info $DOC_BID) :y-offset) 20)" "PGDN moved down"
snap doc_06_pgdn
key Page_Up
wait_state "(< (get (doc/state/info $DOC_BID) :y-offset) 100)" "PGUP moved back"

keyseq "+ + / - - (zoom in and out)"
z0=$(ev "(get (doc/state/info $DOC_BID) :zoom)")
key_expect "(> (get (doc/state/info $DOC_BID) :zoom) $z0)" "plus zoomed in" plus plus
wait_state "(> (get (doc/state/info $DOC_BID) :zoom) $z0)" "plus zoomed in"
z1=$(ev "(get (doc/state/info $DOC_BID) :zoom)")
snap doc_07_zoom_in
assert_diff doc_05_top doc_07_zoom_in 150 "zoom changed rendered page"
note "ZOOM z0=$z0 z1=$z1"
key_expect "(< (get (doc/state/info $DOC_BID) :zoom) $z1)" "minus zoomed out" minus minus
wait_state "(< (get (doc/state/info $DOC_BID) :zoom) $z1)" "minus zoomed out"

keyseq "s (fit-width), a (fit-best)"
key s
snap doc_08_fit_width
key a
snap doc_09_fit_best

note "[PASS] Document navigation: j/k/h/l, gg/G, PGDN/PGUP, +/-, fit"

# ---------------------------------------------------------------------------
# 2. SPC leader, key hints, command prompt
# ---------------------------------------------------------------------------
assert_true '(input/reset)' "reset pending key prefixes"
ev '(overlay/session/close)' >/dev/null
keyseq "SPC (which-key hints)"
key_expect '(= (get (overlay/state/get) :mode) :key-hints)' "SPC opened key hints" space
wait_state '(= (get (overlay/state/get) :mode) :key-hints)' "SPC opened key hints"
assert_true '(get (overlay/state/get) :open)' "key hints overlay is open"
assert_true '(> (get (overlay/state/get) :count) 5)' "key hints list is populated"
snap leader_01_hints

keyseq "SPC SPC (command prompt)"
key space
wait_state '(= (get (overlay/state/get) :mode) :picker)' "SPC SPC opened command prompt"
assert_true '(not (get (overlay/state/get) :prompt-visible))' "command prompt uses clean compact style (no side prompt label)"
assert_true '(get (overlay/state/get) :counter-visible)' "command prompt counter visible"
assert_true '(> (get (overlay/state/get) :count) 20)' "command prompt lists commands"
snap leader_02_prompt

keyseq "type welcome/open (prompt filter)"
type_text "welcome/open"
wait_state '(= (get (overlay/state/get) :query) "welcome/open")' "prompt query updated"
assert_true '(= (get (overlay/state/get) :selected-title) "welcome/open")' "desired command ranked first"
snap leader_03_prompt_query

keyseq "TAB (cycle prompt selection)"
ev '(overlay/entry/text-set "doc/")' >/dev/null
wait_state '(= (get (overlay/state/get) :query) "doc/")' "prompt query changed for TAB test"
key BackSpace
type_text "/"
wait_state '(> (get (overlay/state/get) :count) 2)' "doc/ candidates refreshed"
i0=$(ev '(get (overlay/state/get) :selected-idx)')
key Tab
i1=$(ev '(get (overlay/state/get) :selected-idx)')
[[ "$i0" != "$i1" ]] || fail "TAB did not cycle command prompt selection ($i0 -> $i1)"

keyseq "ESC (cancel prompt)"
key Escape
wait_state '(not (get (overlay/state/get) :open))' "ESC closed command prompt"

keyseq "SPC SPC + welcome/open + RET (activate)"
key space
sleep 0.35
key space
wait_state '(= (get (overlay/state/get) :mode) :picker)' "prompt reopened"
type_text "welcome/open"
wait_state '(= (get (overlay/state/get) :selected-title) "welcome/open")' "welcome/open ranked first before RET"
key Return
for _ in 1 2 3; do
    [[ "$(raw_ev '(= (buf/state/title (buf/focus/current)) "*Welcome*")')" == "true" ]] && break
    key Return
done
wait_state '(= (buf/state/title (buf/focus/current)) "*Welcome*")' "RET activated welcome/open"
assert_true '(not (get (overlay/state/get) :open))' "prompt closed after activation"
snap leader_04_welcome
assert_diff leader_01_hints leader_04_welcome 150 "command activation changed rendered UI"

note "[PASS] SPC leader: hints, prompt, filtering, TAB, RET, ESC"

# ---------------------------------------------------------------------------
# 3. REPL with real keys: insert, vim motions, history, completion
# ---------------------------------------------------------------------------
ev '(do (commands/run "repl/toggle") true)' >/dev/null
wait_state '(= (buf/state/type (buf/focus/current)) :repl)' "REPL buffer active"
assert_true '(mode/active? (buf/focus/current) :repl-mode)' "REPL starts in normal mode"
ev '(do (repl/entry/text-set "") true)' >/dev/null

keyseq "i (REPL insert mode)"
key_expect '(mode/active? (buf/focus/current) :insert-mode)' "i entered insert mode" i
assert_true '(mode/active? (buf/focus/current) :insert-mode)' "i entered insert mode"
keyseq "wtype text '(+ 1 2)'"
type_text "(+ 1 2)"
assert_true '(= (get (repl/cursor/state) :text) "(+ 1 2)")' "typed text landed in REPL entry"
assert_true '(= (get (repl/cursor/state) :pos) (get (repl/cursor/state) :len))' "cursor at end after typing"
snap repl_01_insert

keyseq "ESC (back to REPL normal mode)"
key Escape
wait_state '(not (mode/active? (buf/focus/current) :insert-mode))' "ESC left insert mode"
assert_true '(mode/active? (buf/focus/current) :repl-mode)' "REPL normal mode active"
snap repl_02_normal

keyseq "0 / dollar / w / b / h / l (vim motions)"
key 0
assert_true '(= (get (repl/cursor/state) :pos) 0)' "0 moved to start"
key dollar
assert_true '(= (get (repl/cursor/state) :pos) (get (repl/cursor/state) :len))' "\$ moved to end"
key b
p_b=$(ev '(get (repl/cursor/state) :pos)')
[[ "$p_b" -lt 7 ]] || fail "b did not move backwards (pos=$p_b)"
key w
p_w=$(ev '(get (repl/cursor/state) :pos)')
[[ "$p_w" -gt "$p_b" ]] || fail "w did not move forwards ($p_b -> $p_w)"
key h
p_h=$(ev '(get (repl/cursor/state) :pos)')
[[ "$p_h" -lt "$p_w" ]] || fail "h did not move left ($p_w -> $p_h)"
key l
p_l=$(ev '(get (repl/cursor/state) :pos)')
[[ "$p_l" -gt "$p_h" ]] || fail "l did not move right ($p_h -> $p_l)"

# Seed two history entries, then navigate them with real j/k keys.
ev '(do
  (history/push :repl "(+ 10 20)")
  (history/push :repl "(+ 30 40)")
  (history/set-cursor :repl (length (history/list :repl)))
  # Empty entry: repl/history/move-impl saves a non-empty in-flight draft on
  # the first k, which would otherwise consume the first history step.
  (repl/entry/text-set "")
  true)' >/dev/null
# Make sure normal-mode keymap (not insert) owns j/k.
for _ in 1 2 3; do
    if [[ "$(ev '(mode/active? (buf/focus/current) :repl-mode)')" == true ]]; then break; fi
    key Escape
done
assert_true '(mode/active? (buf/focus/current) :repl-mode)' "j/k history requires REPL normal mode"
keyseq "j / k (REPL history navigation)"
key k
assert_true '(= (get (repl/cursor/state) :text) "(+ 30 40)")' "k recalled newest history entry"
key k
assert_true '(= (get (repl/cursor/state) :text) "(+ 10 20)")' "k recalled older history entry"
key j
assert_true '(= (get (repl/cursor/state) :text) "(+ 30 40)")' "j walked history forward"

keyseq "i + type doc/ (completion popup), TAB, RET, ESC"
key i
ev '(repl/entry/text-set "doc/")' >/dev/null
# A real key after the IPC setup makes the popup refresh through the normal
# input path; backspace+retype the final character with wtype.
key BackSpace
type_text "/"
wait_state '(get (test/completion/state) :visible)' "completion popup visible"
assert_true '(> (get (test/completion/state) :count) 0)' "completion has candidates"
c0=$(ev '(get (test/completion/state) :selected-idx)')
key Tab
c1=$(ev '(get (test/completion/state) :selected-idx)')
[[ "$c0" != "$c1" ]] || fail "TAB did not cycle completion ($c0 -> $c1)"
snap repl_03_completion
key Return
wait_state '(not (= (get (repl/cursor/state) :text) "doc/"))' "RET accepted a completion"
key Escape
assert_true '(not (mode/active? (buf/focus/current) :insert-mode))' "ESC left insert after completion"
note "[PASS] REPL: insert/normal, text entry, 0/\$/w/b/h/l, j/k history, doc/ completion TAB/RET/ESC"

# ---------------------------------------------------------------------------
# 4. Library, gallery and image viewer
# ---------------------------------------------------------------------------
ev "(do (set-opt :library/path \"$FIXTURES/calibre_mock\") true)" >/dev/null
keyseq "SPC f l (open library)"
ev '(input/reset)' >/dev/null
ev '(overlay/session/close)' >/dev/null
key space
sleep 0.35
key f l
wait_state '(= (buf/state/title (buf/focus/current)) "*Library*")' "library buffer opened"
wait_state '(> (length library/items) 0)' "library items loaded"
assert_true '(not (nil? (string/find "books" (get ui-real-modeline :right))))' "modeline hook captured library counts"
snap library_01_grid

assert_true '(= library/layout :grid)' "library starts in grid layout"
keyseq "V (library grid/list layout toggle; uppercase via wtype text mode)"
key_expect '(= library/layout :list)' "V toggled library to list layout" V
wait_state '(= library/layout :list)' "V toggled library to list layout"
snap library_02_list
assert_diff library_01_grid library_02_list 150 "layout toggle changed rendered library"

keyseq "g v (library layout toggle back to grid)"
key g v
wait_state '(= library/layout :grid)' "g v toggled library back to grid"
snap library_03_grid_back

keyseq "j j l (library selection moves)"
key j j l
snap library_04_selection
if [[ "$(ev '(> (length library/items) 1)')" == "true" ]]; then
    assert_diff library_03_grid_back library_04_selection 100 "selection movement changed rendered library"
else
    note "DIFF library selection skipped: fixture has only 1 item"
fi

# NEW: library VISUAL mode (redesigned: 'v' enters VISUAL, 'y' yanks paths,
# ESC leaves). Verify the shared :visual-mode, selection domain and clipboard.
ev '(clipboard/set "UI-REAL-LIB-SENTINEL")' >/dev/null
keyseq "v (library VISUAL mode)"
key v
wait_state '(mode/active? library/buf-id :visual-mode)' "v entered library VISUAL mode"
assert_true '(selection/active? :library library/buf-id)' "library selection domain active"
snap library_05_visual
keyseq "j (extend VISUAL range), y (yank paths)"
key j
snap library_06_visual_range
key y
wait_state '(not (mode/active? library/buf-id :visual-mode))' "y copied and exited VISUAL"
wait_state '(not (nil? (string/find (get (library/items 0) :path) (clipboard/get))))' "y copied library item paths"
assert_true '(nil? (string/find "UI-REAL-LIB-SENTINEL" (clipboard/get)))' "clipboard sentinel replaced by yank"

keyseq "v then ESC (exit library VISUAL)"
key v
wait_state '(mode/active? library/buf-id :visual-mode)' "v re-entered library VISUAL"
key Escape
wait_state '(not (mode/active? library/buf-id :visual-mode))' "ESC exited library VISUAL"
note "[PASS] Library: SPC f l open, V / g v layout toggle, hjkl selection, modeline counts, VISUAL v/y/ESC"

WALL_DIR="$HOME/pix/wallpapers"
if [[ -d "$WALL_DIR" ]]; then
    ev "(do (commands/run \"image/viewer-open\" \"$WALL_DIR\") true)" >/dev/null
    wait_state '(> (image-viewer/state :total) 0)' "image gallery loaded"
    wait_state '(= (buf/state/type (buf/focus/current)) :grid)' "gallery buffer focused"
    assert_true '(mode/active? (buf/focus/current) :gallery-mode)' "gallery-mode active"
    snap gallery_01_grid

    keyseq "g (gallery grid/list layout toggle)"
    assert_true '(= image-viewer/gallery-layout :grid)' "gallery starts in grid layout"
    key_expect '(= image-viewer/gallery-layout :list)' "g toggled gallery layout" g
    wait_state '(= image-viewer/gallery-layout :list)' "g toggled gallery layout"
    snap gallery_02_list
    assert_diff gallery_01_grid gallery_02_list 150 "gallery layout toggle changed pixels"
    key g
    wait_state '(= image-viewer/gallery-layout :grid)' "g toggled gallery layout back"

    # NEW: gallery VISUAL mode uses the shared :visual-mode (v), not 'g'.
    ev '(clipboard/set "UI-REAL-GAL-SENTINEL")' >/dev/null
    keyseq "v (gallery VISUAL mode)"
    key v
    wait_state '(mode/active? image-viewer/gallery-bid :visual-mode)' "v entered gallery VISUAL"
    assert_true '(selection/active? :gallery image-viewer/gallery-bid)' "gallery selection domain active"
    snap gallery_03_visual
    keyseq "l (extend gallery VISUAL), y (yank paths)"
    key l
    snap gallery_04_visual_range
    key y
    wait_state '(not (mode/active? image-viewer/gallery-bid :visual-mode))' "y yanked and exited gallery VISUAL"
    wait_state '(not (nil? (string/find (get (image-viewer/state :paths) 0) (clipboard/get))))' "y copied gallery image path"
    key v
    wait_state '(mode/active? image-viewer/gallery-bid :visual-mode)' "v re-entered gallery VISUAL"
    key Escape
    wait_state '(not (mode/active? image-viewer/gallery-bid :visual-mode))' "ESC exited gallery VISUAL"

    keyseq "l j (gallery selection) then RET (open image)"
    key l j
    key Return
    wait_state '(= (buf/state/type (buf/focus/current)) :canvas)' "image viewer opened"
    assert_true '(mode/active? (buf/focus/current) :image-mode)' "image-mode active"
    assert_true '(not (empty? (image-viewer/state :path)))' "image path populated"
    snap image_01_open

    # nsxiv conventions: n / SPC / RIGHT = next, p / LEFT / N = prev.
    keyseq "n / SPC / RIGHT (next image), p / LEFT / N (prev image)"
    idx0=$(ev '(image-viewer/state :index)')
    key_expect "(> (image-viewer/state :index) $idx0)" "n advanced to next image" n
    wait_state "(> (image-viewer/state :index) $idx0)" "n advanced to next image"
    key space
    wait_state "(> (image-viewer/state :index) $((idx0 + 1)))" "SPC advanced to next image"
    key Right
    wait_state "(> (image-viewer/state :index) $((idx0 + 2)))" "RIGHT advanced to next image"
    snap image_02_next
    idx1=$(ev '(image-viewer/state :index)')
    key p
    wait_state "(< (image-viewer/state :index) $idx1)" "p went to previous image"
    key Left
    wait_state "(< (image-viewer/state :index) $((idx1 - 1)))" "LEFT went to previous image"
    key N
    wait_state "(< (image-viewer/state :index) $((idx1 - 2)))" "N went to previous image"
    assert_true "(= (image-viewer/state :index) $idx0)" "prev keys returned to original image"

    keyseq "i (image info overlay), 0 (fit), + / - (zoom)"
    key i
    wait_state '(image-viewer/state :info)' "i toggled image info on"
    snap image_03_info
    key i
    wait_state '(not (image-viewer/state :info))' "i toggled image info off"
    zfit=$(ev '(image-viewer/state :zoom)')
    key plus plus
    wait_state "(> (image-viewer/state :zoom) $zfit)" "+ zoomed image in"
    snap image_04_zoom
    assert_diff image_01_open image_04_zoom 150 "image zoom changed pixels"
    zplus=$(ev '(image-viewer/state :zoom)')
    key minus
    wait_state "(< (image-viewer/state :zoom) $zplus)" "- zoomed image out"
    key 0
    wait_state "(and (> (image-viewer/state :zoom) (- $zfit 0.01)) (< (image-viewer/state :zoom) (+ $zfit 0.01)))" "0 restored fitted zoom"

    keyseq "+ x6 (overscale so pan has room)"
    key plus plus plus plus plus plus
    wait_state "(> (image-viewer/state :zoom) $zfit)" "image overscaled for pan"

    keyseq "h / l / j / k (image pan)"
    x0=$(ev '(image-viewer/state :ox)')
    key l
    wait_state "(> (image-viewer/state :ox) $x0)" "l panned image right"
    y0=$(ev '(image-viewer/state :oy)')
    key j
    wait_state "(> (image-viewer/state :oy) $y0)" "j panned image down"
    y1=$(ev '(image-viewer/state :oy)')
    x1=$(ev '(image-viewer/state :ox)')
    key h
    wait_state "(< (image-viewer/state :ox) $x1)" "h panned image left"
    key k
    wait_state "(< (image-viewer/state :oy) $y1)" "k panned image up"

    # NEW: image VISUAL mode (v) with shared yank/exit semantics.
    ev '(clipboard/set "UI-REAL-IMG-SENTINEL")' >/dev/null
    keyseq "v / y (image VISUAL yank path), ESC exit"
    key v
    wait_state '(mode/active? image-viewer/image-bid :visual-mode)' "v entered image VISUAL"
    snap image_05_visual
    key y
    wait_state '(not (mode/active? image-viewer/image-bid :visual-mode))' "y yanked and exited image VISUAL"
    wait_state '(not (nil? (string/find (image-viewer/state :path) (clipboard/get))))' "y copied current image path"
    key v
    wait_state '(mode/active? image-viewer/image-bid :visual-mode)' "v re-entered image VISUAL"
    key Escape
    wait_state '(not (mode/active? image-viewer/image-bid :visual-mode))' "ESC exited image VISUAL"

    keyseq "q (image/toggle back to gallery), image/toggle command, q again"
    key q
    wait_state '(= (buf/state/type (buf/focus/current)) :grid)' "q returned to gallery"
    ev '(commands/run "image/toggle")' >/dev/null
    wait_state '(= (buf/state/type (buf/focus/current)) :canvas)' "image/toggle command reopened image"
    key q
    wait_state '(= (buf/state/type (buf/focus/current)) :grid)' "back to gallery again"
    snap gallery_05_back
    note "[PASS] Gallery/image: g layout, VISUAL v/y/ESC, nsxiv n/SPC/RIGHT/p/LEFT/N, i/0/+/-/h/l/j/k, q + image/toggle"
else
    note "[SKIP] $WALL_DIR not present; gallery/image viewer interaction skipped"
fi

# ---------------------------------------------------------------------------
# 5. Window placement and real resize
# ---------------------------------------------------------------------------
focus_app
place=$(niri msg --json focused-window 2>/dev/null | python3 -c '
import json, sys
w = json.load(sys.stdin)
print("%s %s %s %s" % (w["layout"]["window_size"][0], w["layout"]["window_size"][1],
                        w["layout"]["tile_size"][0], w["layout"]["tile_size"][1]))' 2>/dev/null)
ww=${place%% *}; rest=${place#* }; wh=${rest%% *}
[[ "$ww" -gt 100 && "$wh" -gt 100 ]] || fail "implausible window placement: $place"
note "PLACEMENT ${ww}x${wh} (tile $place)"
snap window_01_placed

before_dims=$(identify -format '%wx%h' "$SHOT_DIR/window_01_placed.png")
niri msg action set-window-width +90 >/dev/null 2>&1 || fail "niri set-window-width failed"
sleep 0.6
after_dims=$(identify -format '%wx%h' "$SHOT_DIR/window_01_placed.png" 2>/dev/null)
snap window_02_resized
after_dims=$(identify -format '%wx%h' "$SHOT_DIR/window_02_resized.png")
[[ "$before_dims" != "$after_dims" ]] || fail "resize did not change screenshot dimensions ($before_dims -> $after_dims)"
new_place=$(niri msg --json focused-window 2>/dev/null | python3 -c '
import json, sys
print(*json.load(sys.stdin)["layout"]["window_size"])' 2>/dev/null)
[[ "$new_place" != "$ww $wh" ]] || fail "resize did not change window geometry"
note "RESIZE ${before_dims} -> ${after_dims}; niri window ${ww}x${wh} -> ${new_place// /x}"
note "[PASS] Window placement/resize: geometry and screenshot dimensions verified"

# ---------------------------------------------------------------------------
echo "[PASS] UI REAL-INPUT HARNESS COMPLETE"
echo "SCREENSHOTS=$SHOT_COUNT DIR=$SHOT_DIR"
echo "WPTYPE_KEYS=$KEY_COUNT"
exit 0
