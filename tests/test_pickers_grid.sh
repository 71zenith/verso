#!/usr/bin/env bash
# Real-IPC + real-wtype coverage for the three picker/grid features:
#   1. library/grid-mode      (IPC: focus *Library*, force grid layout)
#   2. SPC f g                (real wtype: same through the leader keymap)
#   3. file/picker            (in-app picker -> document; ESC cancels)
#   4. image/picker           (directory -> :grid gallery, file -> :canvas)
#   5. (image/open) no-arg     (fall back to image/picker, not a switcher)
#   6. mixed open/cancel/reopen sequences (no stale overlay/selection state)
#
# Uses tests/ui_harness_common.sh read-only for daemon startup, ev/wait_state,
# focus helpers and snap. Every key in section 2 and the RET/ESC/C-g activations
# below are injected physically with wtype; IPC is used for setup and state.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UI_TMP_TEMPLATE=/tmp/verso-pickers-XXXXXX
UI_KEEP_TAG=verso-pickers
UI_ALLOW_CTRL_KEYS=1
UI_WAIT_STATE_TRIES=120
# shellcheck source=tests/ui_harness_common.sh
. "$ROOT_DIR/tests/ui_harness_common.sh"

# ---------------------------------------------------------------------------
# reporting (FINAL report is always printed, success or failure)
# ---------------------------------------------------------------------------
PASSED=()
FAILED_ASSERTS=()
BUGS=()

pass() {
    PASSED+=("$1")
    echo "[PASS] $1"
}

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

report() {
    local rc=$?
    trap - EXIT
    [[ "$rc" -ne 0 || "$FAILED" -ne 0 ]] && FAILED=1
    echo "================ test_pickers_grid.sh report ================"
    echo "final rc=$rc"
    echo "passed assertions (${#PASSED[@]}):"
    if [[ ${#PASSED[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${PASSED[@]}"; fi
    echo "failed assertions (${#FAILED_ASSERTS[@]}):"
    if [[ ${#FAILED_ASSERTS[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${FAILED_ASSERTS[@]}"; fi
    echo "product bugs (file:line):"
    if [[ ${#BUGS[@]} -eq 0 ]]; then echo "  (none)"; else printf '  - %s\n' "${BUGS[@]}"; fi
    echo "============================================================="
    cleanup
    exit "$rc"
}
trap report EXIT

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
# Non-fatal eval: missing commands must be reported, not abort the whole run.
evq() { "$BIN" --client --socket "$SOCK" -e "$1" 2>&1; }

# IPC prints Janet strings with surrounding quotes; strip them before shell
# string comparisons (see test_ui_visual_nsxiv.sh:210-217).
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

wait_check() { # wait_check <label> <janet-expr> [polls]
    local label="$1" expr="$2" tries="${3:-120}" out=""
    for _ in $(seq 1 "$tries"); do
        out=$(raw_ev "$expr" 2>/dev/null) || true
        [[ "$out" == "true" ]] && { pass "$label"; return 0; }
        sleep 0.05
    done
    bad "$label" "timed out; expr=[$expr] last=[$out]"
    return 1
}

command_registered() {
    [[ "$(raw_ev "(not (nil? (get commands/registry \"$1\")))" 2>/dev/null)" == "true" ]]
}

require_cmd() {
    command_registered "$1" && return 0
    bad "command registered: $1" "not found in commands/registry"
    case "$1" in
        library/grid-mode) bug "runtime/library.janet:309-317: library/grid-mode is not registered" ;;
        file/picker)       bug "runtime/completion.janet:605-606: file/picker is not registered" ;;
        image/picker)      bug "runtime/plugins/image_viewer.janet:250-254 / runtime/vim.janet:940 / runtime/modes.janet:233: image/picker is not registered" ;;
        image/open)        bug "runtime/plugins/image_viewer.janet:252-254: image/open is not registered" ;;
    esac
    return 1
}

close_overlay() { evq '(when (overlay/state/open?) (overlay/session/close))' >/dev/null 2>&1 || true; }
reset_input()   { evq '(do (input/reset) true)' >/dev/null 2>&1 || true; }
overlay_open()  { [[ "$(raw_ev '(overlay/state/open?)' 2>/dev/null)" == "true" ]]; }

window_id() {
    niri msg --json windows 2>/dev/null | python3 -c '
import json, sys
try:
    ws = json.load(sys.stdin)
except Exception:
    sys.exit(0)
pid = sys.argv[1]
for w in ws:
    if w.get("app_id") == "org.verso.Daemon" and str(w.get("pid", "")) == pid:
        print(w["id"])
        break
' "$DAEMON_PID" 2>/dev/null
}

focus_app() {
    local wid="" got="" attempt
    for attempt in $(seq 1 60); do
        wid=$(window_id)
        if [[ -n "$wid" ]]; then
            APP_WID="$wid"
            niri msg action focus-window --id "$wid" >/dev/null 2>&1 || true
            sleep 0.15
            got=$(focused_id)
            [[ "$got" == "$wid" ]] && return 0
        fi
        sleep 0.15
    done
    fail "cannot focus verso window (app_id=org.verso.Daemon pid=$DAEMON_PID got=${got:-none})"
}

# Verify real keyboard focus before EVERY injected key (a sibling wtype harness
# may steal it between calls). Uses app_id + daemon pid, never a stale window.
settle_focus() {
    local got="" attempt
    for attempt in $(seq 1 100); do
        if [[ -z "$APP_WID" ]]; then focus_app || return 1; fi
        for _ in $(seq 1 40); do
            pgrep -x wtype >/dev/null 2>&1 || break
            sleep 0.05
        done
        niri msg action focus-window --id "$APP_WID" >/dev/null 2>&1 || true
        got=$(focused_id)
        if [[ "$got" == "$APP_WID" ]]; then
            # niri reports focus before GTK processes the focus event.
            sleep 0.12
            return 0
        fi
        sleep 0.1
    done
    bad "keyboard focus on our verso window" "wid=${APP_WID:-none} got=${got:-none}"
    return 1
}

inject() { # inject <wtype token>  (real keyboard input, with focus verification)
    local tok="$1" attempt got
    for attempt in $(seq 1 3); do
        settle_focus || return 1
        if ! inject_key_token "$tok"; then sleep 0.1; continue; fi
        sleep 0.12
        got=$(focused_id)
        if [[ "$got" == "$APP_WID" ]]; then
            KEY_COUNT=$((KEY_COUNT + 1))
            return 0
        fi
        echo "[WARN] focus lost while injecting '$tok' (got ${got:-none}); retrying" >&2
    done
    bad "wtype injection: $tok" "focus could not be held"
    return 1
}

keys() { local t; for t in "$@"; do inject "$t" || return 1; sleep 0.13; done; }

# Type a full path into the overlay entry with real wtype, verifying the query
# after each attempt (lost keystrokes are retried, not silently accepted).
type_path() {
    local text="$1" q="" attempt
    for attempt in $(seq 1 3); do
        settle_focus || return 1
        evq '(overlay/entry/text-set "")' >/dev/null 2>&1 || true
        if ! "$WT" -d 30 -- "$text"; then sleep 0.1; continue; fi
        KEY_COUNT=$((KEY_COUNT + 1))
        sleep 0.25
        q=$(unquote "$(raw_ev '(get (overlay/state/get) :query)' 2>/dev/null)")
        if [[ "$q" == "$text" ]]; then
            pass "wtype typed path: ${text##*/}"
            return 0
        fi
        echo "[WARN] overlay query mismatch: got [$q], expected [$text]; retyping" >&2
    done
    bad "wtype typed path: ${text##*/}" "query=[$q] expected=[$text]"
    return 1
}

# Press RET with real wtype and wait for the overlay to close.
activate_overlay() {
    keys Return || return 1
    for _ in $(seq 1 60); do
        overlay_open || return 0
        sleep 0.05
    done
    bad "RET activated overlay" "overlay stayed open"
    return 1
}

cancel_overlay() { # cancel_overlay <Escape|ctrl+g> <label>
    local tok="$1" label="$2"
    keys "$tok" || return 1
    for _ in $(seq 1 60); do
        overlay_open || { pass "$label"; return 0; }
        sleep 0.05
    done
    bad "$label" "overlay still open after $tok"
    return 1
}

clear_state() { close_overlay; reset_input; }

# ---------------------------------------------------------------------------
# preflight + startup
# ---------------------------------------------------------------------------
for tool in niri "$WT" python3 identify magick; do
    command -v "$tool" >/dev/null 2>&1 || [[ -x "$tool" ]] || fail "missing required tool: $tool"
done
[[ -d "$FIXTURES" ]] || fail "fixtures missing: $FIXTURES"
DOC="$FIXTURES/sample.pdf"
IMG="$FIXTURES/sample.png"
IMG_DIR="$FIXTURES"
if [[ -d "$HOME/pix/wallpapers" ]]; then IMG_DIR="$HOME/pix/wallpapers"; fi
[[ -f "$DOC" ]] || fail "missing document fixture: $DOC"
[[ -f "$IMG" ]] || fail "missing image fixture: $IMG"
[[ -d "$IMG_DIR" ]] || fail "missing image directory: $IMG_DIR"

for _ in $(seq 1 120); do
    [[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 && break
    sleep 0.5
done
[[ -x "$BIN" ]] || fail "verso binary not executable: $BIN"

start_ui_daemon
ev '(ipc/open-default)' >/dev/null
wait_for_app_window
focus_app
note "daemon pid=$DAEMON_PID socket=$SOCK window=$APP_WID fixtures=$FIXTURES"

# ---------------------------------------------------------------------------
# 1. library/grid-mode over IPC
# ---------------------------------------------------------------------------
note "=== 1. library/grid-mode via IPC ==="
clear_state
if require_cmd library/grid-mode; then
    LIB_BID=$(evq "(commands/run \"library/grid-mode\")")
    if [[ "$LIB_BID" =~ ^[0-9]+$ ]]; then
        pass "library/grid-mode returns numeric bid ($LIB_BID)"
    else
        bad "library/grid-mode returns numeric bid" "got [$LIB_BID] (runtime/library.janet:309-317)"
    fi
    wait_check "library/layout == :grid" '(= library/layout :grid)'
    wait_check "focused buffer title is *Library*" '(= (buf/state/title (buf/focus/current)) "*Library*")'
    wait_check "focused buffer id == library/grid-mode bid" "(= (buf/focus/current) $LIB_BID)"
    wait_check "focused buffer type == :grid" '(= (buf/state/type (buf/focus/current)) :grid)'
    check "returned bid buffer type == :grid" "(= (buf/state/type $LIB_BID) :grid)"
    check "string library/layout == \"grid\"" '(= (string library/layout) "grid")'
    snap library_grid_ipc
else
    bug "runtime/library.janet:309-317: library/grid-mode missing; IPC assertions skipped"
fi

# ---------------------------------------------------------------------------
# 2. leader SPC f g with real wtype
# ---------------------------------------------------------------------------
note "=== 2. real-wtype leader SPC f g ==="
clear_state
# Start from a document so the leader must actually switch/focus the library.
DOC_BID=$(ev "(do (def b (verso/open-path \"$DOC\")) (pane/buffer/set (pane/focus/current) b) b)")
[[ "$DOC_BID" =~ ^[0-9]+$ ]] || fail "could not open document fixture for leader test"
wait_state "(= (buf/state/type (buf/focus/current)) :document)" "document focused before leader"
if require_cmd library/grid-mode; then
    ev '(do (set library/layout :list) true)' >/dev/null
    clear_state
    keyseq "SPC f g (real wtype: library/grid-mode)"
    keys space || true
    wait_check "SPC opened key-hints leader" '(= (get (overlay/state/get) :mode) :key-hints)' 60
    keys f || true
    keys g || true
    wait_check "SPC f g focused *Library*" '(= (buf/state/title (buf/focus/current)) "*Library*")' 120
    wait_check "SPC f g set library/layout :grid" '(= library/layout :grid)' 120
    wait_check "SPC f g left library in :grid buffer" '(= (buf/state/type (buf/focus/current)) :grid)' 120
    snap library_grid_wtype
    if [[ "$(raw_ev '(= (buf/state/title (buf/focus/current)) "*Library*")')" != "true" ]]; then
        bug "runtime/vim.janet:935-940: leader SPC f g did not dispatch library/grid-mode"
    fi
fi

# ---------------------------------------------------------------------------
# 3. file/picker: document activation + ESC cancellation
# ---------------------------------------------------------------------------
note "=== 3. file/picker ==="
clear_state
if require_cmd file/picker; then
    RET=$(evq "(commands/run \"file/picker\")")
    wait_check "file/picker opened overlay" '(overlay/state/open?)' 60
    wait_check "file/picker overlay mode :picker" '(= (get (overlay/state/get) :mode) :picker)' 60
    if type_path "$DOC" && activate_overlay; then
        wait_check "file/picker opened a document buffer" '(= (buf/state/type (buf/focus/current)) :document)' 160
        check "file/picker document path is the sample.pdf fixture" \
              "(let [b (buf/focus/current)] (and (= (buf/state/type b) :document) (string/has-suffix? \"sample.pdf\" (get (doc/state/info b) :path))))"
        check "file/picker overlay closed after activation" '(not (overlay/state/open?))'
    else
        bug "runtime/completion.janet:577-602: file/picker did not activate a typed absolute path"
    fi
    # ESC must leave no overlay and no side effects on the focused document.
    DOC_NOW=$(raw_ev '(buf/focus/current)' 2>/dev/null)
    evq '(commands/run "file/picker")' >/dev/null 2>&1 || true
    wait_check "file/picker reopened overlay" '(overlay/state/open?)' 60
    cancel_overlay Escape "file/picker ESC cancelled"
    check "file/picker ESC closed with mode :none" '(= (get (overlay/state/get) :mode) :none)'
    check "file/picker ESC cleared overlay selection" '(nil? (selection/state :overlay))'
    check "file/picker ESC left document focused" "(= (buf/focus/current) $DOC_NOW)"
else
    bug "runtime/completion.janet:605-606: file/picker missing; picker assertions skipped"
fi

# ---------------------------------------------------------------------------
# 4. image/picker: directory -> gallery, file -> canvas, ESC cancellation
# ---------------------------------------------------------------------------
note "=== 4. image/picker ==="
clear_state
if require_cmd image/picker; then
    evq '(commands/run "image/picker")' >/dev/null 2>&1 || true
    wait_check "image/picker opened overlay" '(overlay/state/open?)' 60
    wait_check "image/picker overlay mode :picker" '(= (get (overlay/state/get) :mode) :picker)' 60
    if type_path "$IMG_DIR" && activate_overlay; then
        wait_check "image/picker directory opened :grid gallery" '(= (buf/state/type (buf/focus/current)) :grid)' 160
        wait_check "image/picker directory loaded images (total > 0)" '(> (image-viewer/state :total) 0)' 160
        snap image_picker_gallery
    else
        bug "runtime/plugins/image_viewer.janet:213-231: image/picker did not open a directory gallery"
    fi
    # Individual image -> full :canvas image view.
    clear_state
    evq '(commands/run "image/picker")' >/dev/null 2>&1 || true
    wait_check "image/picker reopened overlay (file case)" '(overlay/state/open?)' 60
    if type_path "$IMG" && activate_overlay; then
        check "image/picker file activation closed the overlay" '(not (overlay/state/open?))'
        note "image/picker file state: type=$(raw_ev '(buf/state/type (buf/focus/current))') total=$(raw_ev '(image-viewer/state :total)') path=$(raw_ev '(image-viewer/state :path)')"
        if ! wait_check "image/picker file opened :canvas image view" '(= (buf/state/type (buf/focus/current)) :canvas)' 160; then
            bug "runtime/plugins/image_viewer.janet:303-322: image/picker file on-select opens a :grid gallery via open/resolve :image instead of a :canvas image view"
        fi
        check "image/picker canvas path is the selected image" \
              "(string/has-suffix? \"sample.png\" (or (image-viewer/state :path) \"\"))"
        snap image_picker_canvas
    else
        bug "runtime/plugins/image_viewer.janet:303-322: image/picker did not activate an individual image path"
    fi
    # ESC must close cleanly with no selection left behind.
    clear_state
    evq '(commands/run "image/picker")' >/dev/null 2>&1 || true
    wait_check "image/picker reopened overlay (ESC case)" '(overlay/state/open?)' 60
    cancel_overlay Escape "image/picker ESC cancelled"
    check "image/picker ESC closed with mode :none" '(= (get (overlay/state/get) :mode) :none)'
    check "image/picker ESC cleared overlay selection" '(nil? (selection/state :overlay))'
else
    bug "runtime/vim.janet:940 / runtime/modes.janet:233: image/picker missing; picker assertions skipped"
fi

# ---------------------------------------------------------------------------
# 5. (image/open) with no path and no default-dir falls back to image/picker
# ---------------------------------------------------------------------------
note "=== 5. image/open fallback ==="
clear_state
ev "(do (set-opt :image/viewer/default-dir \"\") true)" >/dev/null
# Instrument the registered image/picker entry so we can prove which command
# image/open dispatched to (mode :picker alone is shared by other switchers).
ev "(do
  # Registry entries are structs: replace the entry, never mutate it. Store the
  # probe counter inside the registry itself so it is visible to later evals.
  (when-let [e (get commands/registry \"image/picker\")]
    (def orig (e :fn))
    (def wrapped (fn [& args]
      (def cur (get commands/registry \"image/picker\"))
      (put commands/registry \"image/picker\"
           (merge cur @{:pickers-probe-called (+ 1 (get cur :pickers-probe-called 0))}))
      (orig ;args)))
    (put commands/registry \"image/picker\" (merge e @{:fn wrapped :pickers-probe-called 0})))
  true)" >/dev/null
if require_cmd image/open; then
    evq '(commands/run "image/open")' >/dev/null 2>&1 || true
    wait_check "image/open (no args, no default-dir) opened an overlay" '(overlay/state/open?)' 60
    if command_registered image/picker; then
        wait_check "image/open dispatched to image/picker" \
                   '(>= (get (get commands/registry "image/picker") :pickers-probe-called 0) 1)' 60
        check "image/open fallback overlay is :picker" '(= (get (overlay/state/get) :mode) :picker)'
    else
        bug "runtime/plugins/image_viewer.janet:247-249: image/open no-arg fallback calls completion/open-unified-switcher instead of the missing image/picker"
    fi
    cancel_overlay Escape "image/open fallback ESC cancelled"
fi

# ---------------------------------------------------------------------------
# 6. myriad combinations: alternate pickers, ESC/C-g, reopen, grid <-> gallery
# ---------------------------------------------------------------------------
note "=== 6. mixed picker / grid / gallery sequences ==="
clear_state
SEQ_OK=1
for round in 1 2 3; do
    # file picker -> C-g
    evq '(commands/run "file/picker")' >/dev/null 2>&1 || true
    if ! wait_check "round $round: file/picker opened" '(overlay/state/open?)' 60; then SEQ_OK=0; fi
    if ! cancel_overlay ctrl+g "round $round: file/picker C-g cancelled"; then SEQ_OK=0; fi

    # image picker -> ESC
    if command_registered image/picker; then
        evq '(commands/run "image/picker")' >/dev/null 2>&1 || true
        if ! wait_check "round $round: image/picker opened" '(overlay/state/open?)' 60; then SEQ_OK=0; fi
        if ! cancel_overlay Escape "round $round: image/picker ESC cancelled"; then SEQ_OK=0; fi
    fi

    # switch to library grid, then to gallery, checking for stale state
    if command_registered library/grid-mode; then
        evq '(commands/run "library/grid-mode")' >/dev/null 2>&1 || true
        if ! wait_check "round $round: library grid focused" \
             '(and (= library/layout :grid) (= (buf/state/title (buf/focus/current)) "*Library*") (= (buf/state/type (buf/focus/current)) :grid))' 120; then SEQ_OK=0; fi
    fi
    if command_registered image/viewer-open; then
        evq "(commands/run \"image/viewer-open\" \"$IMG_DIR\")" >/dev/null 2>&1 || true
        if ! wait_check "round $round: gallery loaded after library grid" \
             '(and (= (buf/state/type (buf/focus/current)) :grid) (> (image-viewer/state :total) 0))' 160; then SEQ_OK=0; fi
    fi

    check "round $round: no overlay left open" '(not (overlay/state/open?))'
    check "round $round: overlay mode back to :none" '(= (get (overlay/state/get) :mode) :none)'
    check "round $round: no stale overlay selection" '(nil? (selection/state :overlay))'
    check "round $round: gallery selection consistent (or cleared)" \
          '(let [gid (first (filter |(and (= (buf/state/type $) :grid) (mode/active? $ :gallery-mode)) (buf/lifecycle/list)))]
             (or (nil? gid) (nil? (selection/state :gallery gid))
                 (= (selection/cursor :gallery gid) (image-viewer/state :index))))'
    assert_alive "mixed-sequence round $round"
done
[[ "$SEQ_OK" -eq 1 ]] && pass "mixed sequence: all three rounds opened/cancelled/reopened cleanly"

# ---------------------------------------------------------------------------
# final sanity + result
# ---------------------------------------------------------------------------
assert_alive "final"
check "final: no lingering picker overlay" '(not (overlay/state/open?))'
check "final: daemon still answers IPC" 'true'

if [[ "$FAILED" -ne 0 || ${#FAILED_ASSERTS[@]} -gt 0 ]]; then
    echo "FAIL: $((${#FAILED_ASSERTS[@]})) assertion(s) failed; see report above" >&2
    exit 1
fi

echo "[PASS] all picker/grid IPC + real-wtype assertions passed"
exit 0
