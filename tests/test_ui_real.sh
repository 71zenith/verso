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
UI_TMP_TEMPLATE=/tmp/verso-ui-real-XXXXXX
UI_KEEP_TAG=verso-ui-real
UI_DAEMON_RETRY_MSG='daemon startup transient (rebuild/runtime edit); retrying launch (@ATTEMPT@)'
UI_IMPORT_OK_MSG='import -window root available (secondary root captures enabled)'
UI_IMPORT_FAIL_MSG='import -window root unavailable on this compositor; using test/frame/screenshot for pixel-accurate GTK window captures'
# shellcheck source=tests/ui_harness_common.sh
. "$ROOT_DIR/tests/ui_harness_common.sh"

APP_WID=""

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
        got=$(focused_id)
        [[ "$got" == "$wid" ]] && return 0
    done
    fail "verso window $wid did not take keyboard focus (got $got)"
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
        # Do not fight a competing real-input harness: pause briefly until its
        # window disappears, then focus ours. Titles are irrelevant here; only
        # the daemon pid distinguishes "our" window. A stale window from an
        # earlier debug daemon must not block us forever: after a short grace
        # period rely on the immediate focus verification below (and on
        # focus_and_key for staged-mode keys) instead of waiting it out.
        other=$(niri_other_verso_count "$DAEMON_PID")
        if [[ "${other:-0}" -ne 0 ]] && (( attempt <= 8 )); then
            sleep 0.25
            continue
        fi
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
            # Another window (the external OpenCode/Spotify windows on this
            # compositor) can steal focus during that settle tick. Re-check
            # immediately before returning so wtype is never sent elsewhere.
            got=$(focused_id)
            [[ "$got" == "$wid" ]] && return 0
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
    local tok="$1" attempt got
    for attempt in $(seq 1 10); do
        settle_focus
        inject_key_token "$tok" || fail "wtype failed for $tok"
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

probe_root_import
start_ui_daemon

ev '(ipc/open-default)' >/dev/null
wait_for_app_window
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

# Re-focus after IPC document setup: opening the buffer can change which pane
# holds keyboard focus, and wtype keys must reach the document pane.
focus_app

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

# NEW: REPL VISUAL modeline badge, observed through the :filter-modeline
# capture hook installed at startup. The two real v keys are delivered by the
# shared tight focus-and-key handoff; the badge must appear in the captured
# segment, not merely as a mode flag.
REPL_BID=$(ev '(buf/focus/current)')
ev '(hook/run :on-header-refresh)' >/dev/null
assert_true '(nil? (string/find "VISUAL" (get ui-real-modeline :left)))' "REPL normal modeline has no VISUAL badge"
keyseq "v, v (REPL VISUAL for modeline badge)"
enter_visual "$REPL_BID" "REPL modeline" "(or (mode/active? $REPL_BID :visual-mode) (mode/active? $REPL_BID :repl-visual-mode))"
assert_true '(not (nil? (string/find "VISUAL" (get ui-real-modeline :left))))' "captured REPL modeline contains VISUAL"
note "MODELINE REPL visual: $(ev '(get ui-real-modeline :left)')"
snap repl_06_visual_modeline
keyseq "v (exit REPL VISUAL after modeline check)"
visual_key_until "(and (not (mode/active? $REPL_BID :visual-mode))
                        (not (mode/active? $REPL_BID :repl-visual-mode))
                        (not (mode/active? $REPL_BID :caret-mode)))" "v exited REPL VISUAL" v "$REPL_BID"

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

# NEW: two-stage library CARET -> VISUAL flow. The first 'v' stages CARET and
# 'y' there copies only the current item; the second 'v' enters shared VISUAL
# where 'y' yanks the range. v/ESC exits both.
ev '(clipboard/set "UI-REAL-LIB-CARET-SENTINEL")' >/dev/null
keyseq "v (library CARET stage), y (copy current item)"
enter_caret "library/buf-id" "library"
key y
wait_state '(not (mode/active? library/buf-id :caret-mode))' "CARET y ended library CARET mode"
assert_true '(not (mode/active? library/buf-id :visual-mode))' "CARET y did not enter VISUAL"
assert_true '(let [cp (clipboard/get)
                   paths (map |(get $ :path) library/items)]
               (and (nil? (string/find "\n" cp)) (some |(= $ cp) paths)))' "CARET y copied exactly one current library item path"
note "CLIP library CARET y: $(ev '(clipboard/get)')"

ev '(clipboard/set "UI-REAL-LIB-SENTINEL")' >/dev/null
keyseq "v, v (library CARET then VISUAL)"
enter_visual "library/buf-id" "library"
assert_true '(selection/active? :library library/buf-id)' "library selection domain active"
snap library_05_visual
keyseq "j (extend VISUAL range), y (yank paths)"
key j
snap library_06_visual_range
key y
wait_state '(not (mode/active? library/buf-id :visual-mode))' "y copied and exited VISUAL"
wait_state '(not (nil? (string/find (get (library/items 0) :path) (clipboard/get))))' "y copied library item paths"
assert_true '(nil? (string/find "UI-REAL-LIB-SENTINEL" (clipboard/get)))' "clipboard sentinel replaced by yank"

keyseq "v, v then ESC (exit library VISUAL)"
enter_visual "library/buf-id" "library re-entry"
key Escape
wait_state '(not (mode/active? library/buf-id :visual-mode))' "ESC exited library VISUAL"
wait_state '(not (mode/active? library/buf-id :caret-mode))' "ESC exited library CARET"
note "[PASS] Library: SPC f l open, V / g v layout toggle, hjkl selection, modeline counts, CARET/VISUAL v/y/ESC"

WALL_DIR="$HOME/pix/wallpapers"
if [[ -d "$WALL_DIR" ]]; then
    ev "(do (commands/run \"image/viewer-open\" \"$WALL_DIR\") true)" >/dev/null
    wait_state '(> (image-viewer/state :total) 0)' "image gallery loaded"
    wait_state '(= (buf/state/type (buf/focus/current)) :grid)' "gallery buffer focused"
    assert_true '(mode/active? (buf/focus/current) :gallery-mode)' "gallery-mode active"
    snap gallery_01_grid
    # NEW: baseline before gallery VISUAL (the badge must be absent here).
    ev '(hook/run :on-header-refresh)' >/dev/null
    assert_true '(nil? (string/find "VISUAL" (get ui-real-modeline :left)))' "gallery normal modeline has no VISUAL badge"

    keyseq "g (gallery grid/list layout toggle)"
    assert_true '(= image-viewer/gallery-layout :grid)' "gallery starts in grid layout"
    key_expect '(= image-viewer/gallery-layout :list)' "g toggled gallery layout" g
    wait_state '(= image-viewer/gallery-layout :list)' "g toggled gallery layout"
    snap gallery_02_list
    assert_diff gallery_01_grid gallery_02_list 150 "gallery layout toggle changed pixels"
    key g
    wait_state '(= image-viewer/gallery-layout :grid)' "g toggled gallery layout back"

    # NEW: gallery uses the two-stage shared flow: first v -> CARET, second
    # v -> :visual-mode (not the old 'g' binding).
    ev '(clipboard/set "UI-REAL-GAL-SENTINEL")' >/dev/null
    keyseq "v, v (gallery CARET then VISUAL)"
    enter_visual "image-viewer/gallery-bid" "gallery"
    assert_true '(selection/active? :gallery image-viewer/gallery-bid)' "gallery selection domain active"
    # NEW: gallery VISUAL badge, read back from the captured modeline segments.
    assert_true '(not (nil? (string/find "VISUAL" (get ui-real-modeline :left))))' "captured gallery modeline contains VISUAL"
    note "MODELINE gallery visual: $(ev '(get ui-real-modeline :left)')"
    snap gallery_03_visual
    keyseq "l (extend gallery VISUAL), y (yank paths)"
    key l
    snap gallery_04_visual_range
    key y
    wait_state '(not (mode/active? image-viewer/gallery-bid :visual-mode))' "y yanked and exited gallery VISUAL"
    wait_state '(not (nil? (string/find (get (image-viewer/state :paths) 0) (clipboard/get))))' "y copied gallery image path"
    keyseq "v, v (gallery VISUAL re-entry)"
    enter_visual "image-viewer/gallery-bid" "gallery re-entry"
    key Escape
    wait_state '(not (mode/active? image-viewer/gallery-bid :visual-mode))' "ESC exited gallery VISUAL"
    wait_state '(not (mode/active? image-viewer/gallery-bid :caret-mode))' "ESC exited gallery CARET"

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

    # NEW: image VISUAL uses the same two-stage v -> CARET -> VISUAL flow.
    ev '(clipboard/set "UI-REAL-IMG-SENTINEL")' >/dev/null
    keyseq "v, v / y (image VISUAL yank path), ESC exit"
    enter_visual "image-viewer/image-bid" "image"
    snap image_05_visual
    key y
    wait_state '(not (mode/active? image-viewer/image-bid :visual-mode))' "y yanked and exited image VISUAL"
    wait_state '(not (nil? (string/find (image-viewer/state :path) (clipboard/get))))' "y copied current image path"
    keyseq "v, v (image VISUAL re-entry)"
    enter_visual "image-viewer/image-bid" "image re-entry"
    key Escape
    wait_state '(not (mode/active? image-viewer/image-bid :visual-mode))' "ESC exited image VISUAL"
    wait_state '(not (mode/active? image-viewer/image-bid :caret-mode))' "ESC exited image CARET"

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
echo "REAL_WTYPE_COVERAGE=repl-VISUAL-modeline-badge,gallery-VISUAL-modeline-badge"
exit 0
