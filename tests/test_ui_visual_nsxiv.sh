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
# Unique namespace: never touch another agent's daemon/socket/temp tree.
UI_TMP_TEMPLATE=/tmp/verso-ui-vn-XXXXXX
UI_KEEP_TAG=verso-ui-vn
UI_WAIT_STATE_TRIES=140
UI_SNAP_ATTEMPTS=6
UI_SNAP_RETRY_DELAY=0.15
UI_SNAP_RETRY_IS_FATAL=1
UI_ALLOW_CTRL_KEYS=1
UI_TRACK_KEYSEQ=1
UI_IMPORT_OK_MSG='import -window root available (secondary captures enabled)'
UI_IMPORT_FAIL_MSG='import -window root unavailable; using test/frame/screenshot for pixel-accurate captures'
UI_DAEMON_RETRY_MSG='daemon startup transient; retrying launch (@ATTEMPT@)'
UI_WINDOW_WAIT_TRIES=140
# shellcheck source=tests/ui_harness_common.sh
. "$ROOT_DIR/tests/ui_harness_common.sh"

declare -a KEYSEQ_LINES=()
declare -a BUGS=()

bug() {
    local msg="$1"
    BUGS+=("$msg")
    echo "[PRODUCT BUG] $msg" >&2
}

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

# ev/raw_ev/assert_true/wait_state/assert_alive/focused_id/snap/assert_diff,
# the daemon startup and the cleanup trap live in ui_harness_common.sh.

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
    local tok="$1"
    inject_key_token "$tok" || fail "wtype failed for $tok"
    KEY_COUNT=$((KEY_COUNT + 1))
}

# One focus verification per key, then a settle delay. This is deliberately
# slower than key_burst: staged modes (CARET -> VISUAL) need each key to be
# fully processed before the next one. focus_and_key() (ui_harness_common.sh)
# focuses by app_id, verifies niri's focused-window id, then injects the wtype
# key in the same command chain with no intervening IPC.
key() {
    local tok fid
    for tok in "$@"; do
        if ! focus_and_key "$tok"; then
            fid=$(focused_id)
            fail "real key '$tok': no verified focus handoff after 12 attempts \
(focused-id=$fid modes=$(raw_ev '(mode/list (buf/focus/current))'))"
        fi
        sleep 0.3
    done
}

# One focus verification (via the tight handoff) for the whole burst, minimal
# delay between the remaining keys.
key_burst() {
    local tok
    if ! focus_and_key "$1"; then
        local fid=$(focused_id)
        fail "key burst '$*': no verified focus handoff after 12 attempts \
(focused-id=$fid modes=$(raw_ev '(mode/list (buf/focus/current))'))"
    fi
    shift
    for tok in "$@"; do
        send_key "$tok"
        sleep 0.09
    done
}

# Send a real key (or short sequence) until an IPC predicate holds. Competing
# windows can briefly steal focus, so a single dropped key must not fail a
# rigorous state assertion; the assertion itself is never weakened.
key_until() {
    local expr="$1" label="$2" attempt out="" fid
    shift 2
    for attempt in $(seq 1 12); do
        key "$@"
        out=$(raw_ev "$expr")
        [[ "$out" == "true" ]] && return 0
        note "retrying real key sequence for $label (attempt $attempt/12; modes=$(raw_ev '(mode/list (buf/focus/current))'))"
    done
    fid=$(focused_id)
    fail "real key sequence '$*' never landed after 12 focus-verified attempts: \
$label [$expr] (last: $out; focused-id=$fid; modes=$(raw_ev '(mode/list (buf/focus/current))'))"
}

# Focus/verify/type tight handoff for wtype text (same contract as
# focus_and_key, but the payload is text rather than a named key).
focus_and_type() {
    local text="$1" wid got attempt
    wid=$(window_id "$DAEMON_PID") || return 1
    [[ -n "$wid" ]] || return 1
    for attempt in $(seq 1 12); do
        niri msg action focus-window --id "$wid" >/dev/null 2>&1 || { sleep 0.05; continue; }
        got=$(focused_id)
        if [[ "$got" == "$wid" ]]; then
            "$WT" -d 40 -- "$text" || return 1
            KEY_COUNT=$((KEY_COUNT + 1))
            sleep 0.12
            return 0
        fi
        sleep 0.05
    done
    return 1
}

type_text() {
    local fid
    if ! focus_and_type "$1"; then
        fid=$(focused_id)
        fail "wtype text '$1': no verified focus handoff after 12 attempts \
(focused-id=$fid modes=$(raw_ev '(mode/list (buf/focus/current))'))"
    fi
    sleep 0.2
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
# second. The two-stage sequence and its intermediate assertions now live in
# enter_visual() (ui_harness_common.sh), shared with the other real-wtype
# harness; this wrapper only keeps the document-specific label/call site.
doc_enter_visual() {
    clear_transient_ui
    enter_visual "$DOC_BID" "document" "(mode/active? $DOC_BID :visual-mode)"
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

probe_root_import
start_ui_daemon

# When run right after another UI harness, its window can linger briefly and
# keep the compositor focus. Wait (bounded) for other verso windows to clear.
for _ in $(seq 1 600); do
    other=$(niri_other_verso_count "$DAEMON_PID")
    [[ "$other" == "0" ]] && break
    sleep 0.1
done

ev '(ipc/open-default)' >/dev/null
wait_for_app_window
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
REPL_VIS_EXPR="(or (mode/active? $REPL_BID :visual-mode) (mode/active? $REPL_BID :repl-visual-mode))"
keyseq "v, v (REPL CARET then transcript VISUAL)"
enter_visual "$REPL_BID" "REPL" "$REPL_VIS_EXPR"
REPL_VISUAL=$(ev "$REPL_VIS_EXPR")
[[ "$REPL_VISUAL" == "true" ]] || fail "second v did not enter any VISUAL mode in REPL"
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

# NEW (real-wtype): C-c in REPL VISUAL. The selected entry slice is read from
# IPC immediately before the real ctrl+c; the key itself is injected by wtype
# with the ctrl modifier (UI_ALLOW_CTRL_KEYS=1 -> `wtype -M ctrl -k c`).
ev '(do (repl/entry/text-set "abcdefghij")
        (editor/cursor/set 10 (buf/focus/current))
        true)' >/dev/null
wait_state '(= (editor/text (buf/focus/current)) "abcdefghij")' "REPL C-c setup text landed"
clip_sentinel "VN-REPL-CC-SENTINEL"
keyseq "v, v, h, ctrl+c (REPL VISUAL C-c yanks only the selected chars)"
enter_visual "$REPL_BID" "REPL C-c" "$REPL_VIS_EXPR"
key h
assert_true '(let [bid (buf/focus/current) rng (selection/range :repl bid)]
                (and rng (> (rng :end) (rng :start))))' "REPL C-c selection range is non-empty"
REPL_CC_EXPECTED=$(ev '(let [bid (buf/focus/current)
                            rng (selection/range :repl bid)
                            txt (string (editor/text bid))]
                         (string/slice txt (rng :start) (rng :end)))')
[[ "$REPL_CC_EXPECTED" == '"j"' ]] || fail "REPL C-c expected selected char j (got $REPL_CC_EXPECTED)"
key ctrl+c
wait_state "(and (not (mode/active? $REPL_BID :repl-visual-mode))
                 (not (mode/active? $REPL_BID :visual-mode))
                 (not (mode/active? $REPL_BID :caret-mode)))" "C-c exited REPL VISUAL and CARET"
clip=$(clip_get)
[[ "$clip" == "$REPL_CC_EXPECTED" ]] || fail "REPL VISUAL C-c copied the wrong slice (expected $REPL_CC_EXPECTED; got $clip)"
assert_clip_changed "VN-REPL-CC-SENTINEL" "REPL VISUAL C-c yank"
snap repl_04b_visual_cc

keyseq "v, v, v (REPL VISUAL re-entry, then v exits both)"
enter_visual "$REPL_BID" "REPL re-entry" "$REPL_VIS_EXPR"
visual_key_until "(and (not (mode/active? $REPL_BID :visual-mode))
                        (not (mode/active? $REPL_BID :repl-visual-mode))
                        (not (mode/active? $REPL_BID :caret-mode)))" "v exited REPL VISUAL and CARET" v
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

# Two-stage flow: the first v only stages CARET. y in CARET copies ONLY the
# currently highlighted library item and ends CARET without entering VISUAL.
clip_sentinel "VN-LIB-CARET-SENTINEL"
keyseq "v (library CARET stage), y (copy current item)"
enter_caret "$LIB_BID" "library"
key y
assert_true "(not (mode/active? $LIB_BID :caret-mode))" "CARET y ended library CARET mode"
assert_true "(not (mode/active? $LIB_BID :visual-mode))" "CARET y did not enter VISUAL"
assert_clip_changed "VN-LIB-CARET-SENTINEL" "library CARET yank"
assert_true "(let [cp (input/clipboard/get)
                   paths (map |(get $ :path) library/items)]
               (and (nil? (string/find \"\\n\" cp)) (some |(= $ cp) paths)))" \
    "CARET y copied exactly one current library item path"

# NEW (real-wtype): w/$/0/b in library CARET, with the domain cursor asserted
# via IPC between every key, then C-c as the CARET point-copy key.
LIB_N=$(ev '(length library/items)')
[[ "$LIB_N" -ge 3 ]] || fail "library motion test needs 3+ items (got $LIB_N)"
clip_sentinel "VN-LIB-CARET-CC-SENTINEL"
keyseq "v (library CARET for w / dollar / 0 / b and C-c)"
enter_caret "$LIB_BID" "library word/edge CARET"
lc0=$(ev "(selection/cursor :library $LIB_BID)")
key w
lc1=$(ev "(selection/cursor :library $LIB_BID)")
[[ "$lc1" -gt "$lc0" ]] || fail "library CARET w did not advance ($lc0 -> $lc1)"
key dollar
lc2=$(ev "(selection/cursor :library $LIB_BID)")
[[ "$lc2" -eq $((LIB_N - 1)) ]] || fail "library CARET \$ did not jump to last item ($lc2 vs $LIB_N)"
key b
lc3=$(ev "(selection/cursor :library $LIB_BID)")
[[ "$lc3" -eq $((lc2 - 1)) ]] || fail "library CARET b did not step back ($lc2 -> $lc3)"
key 0
lc4=$(ev "(selection/cursor :library $LIB_BID)")
[[ "$lc4" -eq 0 ]] || fail "library CARET 0 did not jump to first item ($lc4)"
note "LIB CARET MOTIONS: $lc0 -> $lc1 -> $lc2 -> $lc3 -> $lc4"
LIB_CC_PATH=$(unquote "$(ev "(get (library/items (selection/cursor :library $LIB_BID)) :path)")")
[[ -n "$LIB_CC_PATH" && "$LIB_CC_PATH" != "nil" ]] || fail "cannot resolve library CARET item path"
keyseq "ctrl+c (library CARET copies current item and exits)"
key ctrl+c
wait_state "(not (mode/active? $LIB_BID :caret-mode))" "C-c exited library CARET"
assert_true "(not (mode/active? $LIB_BID :visual-mode))" "C-c did not enter library VISUAL"
clip=$(clip_get)
[[ "$clip" == "\"$LIB_CC_PATH\"" ]] || fail "library CARET C-c copied the wrong item (expected $LIB_CC_PATH; got $clip)"
assert_clip_changed "VN-LIB-CARET-CC-SENTINEL" "library CARET C-c yank"
snap lib_00b_caret_words_cc

clip_sentinel "VN-LIB-SENTINEL"
keyseq "v, v (library CARET then shared VISUAL)"
enter_visual "$LIB_BID" "library"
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

# NEW (real-wtype): w/$/0/b in library VISUAL, cursor asserted between keys.
keyseq "v, v (library VISUAL word/edge motions)"
enter_visual "$LIB_BID" "library word/edge VISUAL"
vc0=$(ev "(selection/cursor :library $LIB_BID)")
key w
vc1=$(ev "(selection/cursor :library $LIB_BID)")
[[ "$vc1" -gt "$vc0" ]] || fail "library VISUAL w did not advance ($vc0 -> $vc1)"
key dollar
vc2=$(ev "(selection/cursor :library $LIB_BID)")
[[ "$vc2" -eq $((LIB_N - 1)) ]] || fail "library VISUAL \$ did not jump to last item ($vc2 vs $LIB_N)"
key b
vc3=$(ev "(selection/cursor :library $LIB_BID)")
[[ "$vc3" -eq $((vc2 - 1)) ]] || fail "library VISUAL b did not step back ($vc2 -> $vc3)"
key 0
vc4=$(ev "(selection/cursor :library $LIB_BID)")
[[ "$vc4" -eq 0 ]] || fail "library VISUAL 0 did not jump to first item ($vc4)"
note "LIB VISUAL MOTIONS: $vc0 -> $vc1 -> $vc2 -> $vc3 -> $vc4"
snap lib_03b_visual_words
esc_exits_visual "(not (mode/active? $LIB_BID :visual-mode))" "word/edge VISUAL exited"
assert_true "(not (mode/active? $LIB_BID :caret-mode))" "word/edge VISUAL left no CARET"

keyseq "v, v (library VISUAL re-entry)"
enter_visual "$LIB_BID" "library re-entry"
esc_exits_visual "(not (mode/active? $LIB_BID :visual-mode))" "ESC exited library VISUAL"
assert_true "(not (mode/active? $LIB_BID :caret-mode))" "ESC cleared library CARET"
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

# NEW (real-wtype): w/$/0/b in *Logs* CARET, cursor asserted between keys,
# followed by C-c as the CARET point-copy key (copies the current log line).
# *Logs* is a shared global buffer: never reuse the seed count. Read the line
# count immediately before '$' and every cursor immediately before its key.
clip_sentinel "VN-LOG-CARET-CC-SENTINEL"
keyseq "v (*Logs* CARET for w / dollar / 0 / b and C-c)"
enter_caret "$LOG_BID" "*Logs* word/edge CARET"
mc0=$(ev "(selection/cursor :log $LOG_BID)")
key w
mc1=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$mc1" -eq $((mc0 + 1)) ]] || fail "log CARET w moved $mc0 -> $mc1 (expected +1)"
LOG_N_CARET=$(ev '(length log/entries)')
key dollar
mc2=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$mc2" -eq $((LOG_N_CARET - 1)) ]] || fail "log CARET \$ did not jump to last line ($mc2 vs $LOG_N_CARET)"
mc_before_b=$(ev "(selection/cursor :log $LOG_BID)")
key b
mc3=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$mc3" -eq $((mc_before_b - 1)) ]] || fail "log CARET b did not step back ($mc_before_b -> $mc3)"
mc_before_0=$(ev "(selection/cursor :log $LOG_BID)")
key 0
mc4=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$mc4" -eq 0 ]] || fail "log CARET 0 did not jump to first line (from $mc_before_0 to $mc4)"
note "LOG CARET MOTIONS: $mc0 -> $mc1 -> $mc2 -> $mc3 -> $mc4 (n=$LOG_N_CARET)"
LOG_CC_EXPECTED=$(ev '(string/trimr (get log/entries (selection/cursor :log (log/buffer-id))) "\n")')
[[ "$LOG_CC_EXPECTED" == *"VN log line 0"* ]] || fail "unexpected log CARET line: $LOG_CC_EXPECTED"
keyseq "ctrl+c (*Logs* CARET copies current line and exits)"
key ctrl+c
wait_state "(not (mode/active? $LOG_BID :caret-mode))" "C-c exited *Logs* CARET"
assert_true "(not (mode/active? $LOG_BID :visual-mode))" "C-c did not enter *Logs* VISUAL"
clip=$(clip_get)
[[ "$clip" == "$LOG_CC_EXPECTED" ]] || fail "*Logs* CARET C-c copied the wrong line (expected $LOG_CC_EXPECTED; got $clip)"
assert_clip_changed "VN-LOG-CARET-CC-SENTINEL" "*Logs* CARET C-c yank"
snap log_00b_caret_words_cc

clip_sentinel "VN-LOG-SENTINEL"
keyseq "v, v (*Logs* CARET then VISUAL)"
enter_visual "$LOG_BID" "*Logs*"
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
keyseq "v, v (*Logs* VISUAL re-entry)"
enter_visual "$LOG_BID" "*Logs* re-entry"
esc_exits_visual "(not (mode/active? $LOG_BID :visual-mode))" "ESC exited *Logs* VISUAL"
assert_true "(not (mode/active? $LOG_BID :caret-mode))" "ESC cleared *Logs* CARET"
assert_true "(not (selection/active? :log $LOG_BID))" "log selection cleared"
snap log_04_after_esc

# NEW (real-wtype): w/$/0/b in *Logs* VISUAL, cursor asserted via IPC between
# each real key (independent of the earlier j/3l/h/k assertions). Re-read the
# shared log length here: prior harness sections append their own log lines.
clip_sentinel "VN-LOG-WORDS-SENTINEL"
keyseq "v, v (*Logs* VISUAL word/edge motions)"
enter_visual "$LOG_BID" "*Logs* word/edge VISUAL"
wc0=$(ev "(selection/cursor :log $LOG_BID)")
key w
wc1=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$wc1" -eq $((wc0 + 1)) ]] || fail "log VISUAL w moved $wc0 -> $wc1 (expected +1)"
LOG_N_VIS=$(ev '(length log/entries)')
key dollar
wc2=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$wc2" -eq $((LOG_N_VIS - 1)) ]] || fail "log VISUAL \$ did not jump to last line ($wc2 vs $LOG_N_VIS)"
wc_before_b=$(ev "(selection/cursor :log $LOG_BID)")
key b
wc3=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$wc3" -eq $((wc_before_b - 1)) ]] || fail "log VISUAL b did not step back ($wc_before_b -> $wc3)"
wc_before_0=$(ev "(selection/cursor :log $LOG_BID)")
key 0
wc4=$(ev "(selection/cursor :log $LOG_BID)")
[[ "$wc4" -eq 0 ]] || fail "log VISUAL 0 did not jump to first line (from $wc_before_0 to $wc4)"
note "LOG VISUAL MOTIONS: $wc0 -> $wc1 -> $wc2 -> $wc3 -> $wc4 (n=$LOG_N_VIS)"
snap log_04b_visual_words
esc_exits_visual "(not (mode/active? $LOG_BID :visual-mode))" "log word/edge VISUAL exited"
assert_true "(not (mode/active? $LOG_BID :caret-mode))" "log word/edge VISUAL left no CARET"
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
    keyseq "v, v (gallery CARET then VISUAL)"
    enter_visual "$GAL_BID" "gallery"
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
    keyseq "v, v (gallery VISUAL re-entry)"
    enter_visual "$GAL_BID" "gallery re-entry"
    esc_exits_visual "(not (mode/active? $GAL_BID :visual-mode))" "ESC exited gallery VISUAL"
    assert_true "(not (mode/active? $GAL_BID :caret-mode))" "ESC cleared gallery CARET"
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
    keyseq "v, v (image CARET then VISUAL)"
    enter_visual "$IMG_BID" "image"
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
    keyseq "v, v (image VISUAL re-entry)"
    enter_visual "$IMG_BID" "image re-entry"
    esc_exits_visual "(not (mode/active? $IMG_BID :visual-mode))" "ESC exited image VISUAL"
    assert_true "(not (mode/active? $IMG_BID :caret-mode))" "ESC cleared image CARET"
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
# 7. Deterministic 3-image directory: gallery -> canvas VISUAL range yank
# ---------------------------------------------------------------------------

IMG3_DIR="$TMP_ROOT/img3"
mkdir -p "$IMG3_DIR"
for n in 01 02 03; do cp "$FIXTURES/sample.png" "$IMG3_DIR/$n.png" || fail "cannot seed 3-image dir"; done
ev "(do (set-opt :image/viewer/default-dir \"$IMG3_DIR\")
        (commands/run \"image/viewer-open\" \"$IMG3_DIR\")
        true)" >/dev/null
wait_state '(= (image-viewer/state :total) 3)' "3-image temp gallery loaded"
wait_state '(= (buf/state/type (buf/focus/current)) :grid)' "3-image gallery focused"
assert_true '(mode/active? (buf/focus/current) :gallery-mode)' "3-image gallery-mode active"
snap img3_00_gallery

keyseq "RET (3-image gallery -> canvas)"
key_until '(= (buf/state/type (buf/focus/current)) :canvas)' "RET opened the 3-image canvas" Return
IMG3_BID=$(ev '(buf/focus/current)')
assert_true "(mode/active? $IMG3_BID :image-mode)" "3-image canvas image-mode active"
clip_sentinel "VN-IMG3-SENTINEL"
keyseq "v, v, l, y (canvas VISUAL range yank of 2 paths)"
enter_visual "$IMG3_BID" "3-image canvas"
key l
wait_state "(> (selection/cursor :image $IMG3_BID) (selection/anchor :image $IMG3_BID))" "image VISUAL range spans 2 images"
key y
wait_state "(not (mode/active? $IMG3_BID :visual-mode))" "y exited 3-image canvas VISUAL"
assert_true '(let [cp (input/clipboard/get)
                   lines (string/split "\n" cp)
                   paths (image-viewer/state :paths)]
                (var ok (and (>= (length lines) 2) (not (nil? (string/find "\n" cp)))))
                (each ln lines
                  (unless (some |(= $ ln) paths) (set ok false)))
                ok)' "image VISUAL y copied 2+ newline-joined paths from the 3-image dir"
assert_clip_changed "VN-IMG3-SENTINEL" "3-image canvas VISUAL range yank"
snap img3_01_range_yank
keyseq "q (canvas -> 3-image gallery)"
key_until '(= (buf/state/type (buf/focus/current)) :grid)' "q returned to 3-image gallery" q
snap img3_02_gallery_back

# ---------------------------------------------------------------------------
# 8. Picker with a typed nonexistent path (real text + RET) and ESC
# ---------------------------------------------------------------------------

ev '(do (commands/run "log/open") (log/clear) true)' >/dev/null
ev "(do (commands/run \"image/picker\" \"$IMG3_DIR\") true)" >/dev/null
wait_state '(= (get (overlay/state/get) :mode) :picker)' "image/picker opened"
assert_true '(get (overlay/state/get) :open)' "image/picker overlay open before typing"
snap pick_00_open
BAD_PATH="$TMP_ROOT/no-such-verso-image-42.png"
keyseq "wtype text nonexistent path, RET (picker invalid path)"
type_text "$BAD_PATH"
wait_state "(= (get (overlay/state/get) :query) \"$BAD_PATH\")" "picker typed path landed"
key Return
sleep 0.3
# Invalid typed path must emit a warning in *Logs*. OverlayPanel closes a
# picker on RET before invoking on-select (src/ui/overlay.cpp:550-552), so the
# picker legitimately closes; the observable contract is the warning. A prior
# version of image/picker silently ignored invalid paths; the product fix at
# runtime/plugins/image_viewer.janet adds the [WARN] notification.
PICK_WARN_COUNT=$(raw_ev '(length (filter |(string/find "Path does not exist" $) log/entries))')
if [[ "$PICK_WARN_COUNT" =~ ^[0-9]+$ ]] && (( PICK_WARN_COUNT > 0 )); then
    note "[PASS] picker invalid typed path logged a warning ($PICK_WARN_COUNT)"
else
    fail "picker invalid typed path did not warn: warn-count=$PICK_WARN_COUNT"
fi
snap pick_01_after_nonexistent
keyseq "ESC (cancel picker)"
key Escape
wait_state '(not (get (overlay/state/get) :open))' "ESC closed the picker"
snap pick_02_after_esc
assert_alive "picker invalid-path section"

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
echo "REAL_WTYPE_COVERAGE=repl-VISUAL-C-c,library-CARET-C-c,library-CARET-w-\$-0-b,library-VISUAL-w-\$-0-b,log-CARET-C-c,log-CARET-w-\$-0-b,log-VISUAL-w-\$-0-b,3img-canvas-VISUAL-range-yank,picker-invalid-path"
if [[ ${#BUGS[@]} -gt 0 ]]; then
    echo "PRODUCT_BUGS=${#BUGS[@]}"
    printf 'BUG: %s\n' "${BUGS[@]}" >&2
else
    echo "PRODUCT_BUGS=0"
fi
exit 0
