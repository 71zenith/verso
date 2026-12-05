#!/usr/bin/env bash
# Shared real-input UI harness infrastructure for tests/e2e/test_ui_real.sh and
# tests/e2e/test_visual_nsxiv.sh. Source this file after setting ROOT_DIR and any
# caller-specific knobs below; it owns the temp tree, daemon startup, wtype
# token injection, focus helpers, snap/assert helpers and the EXIT trap.
#
# Caller knobs (set before sourcing):
#   UI_TMP_TEMPLATE         mktemp template for the per-run temp directory
#   UI_KEEP_TAG             prefix of the failure-artifact directory
#   UI_WAIT_STATE_TRIES     wait_state poll attempts (default 120)
#   UI_SNAP_ATTEMPTS        screenshot attempts (default 8)
#   UI_SNAP_RETRY_DELAY     delay between screenshot attempts (default 0.2)
#   UI_SNAP_RETRY_IS_FATAL  1 -> a failed screenshot eval is fatal immediately
#   UI_ALLOW_CTRL_KEYS      1 -> ctrl+KEY tokens use `wtype -M ctrl`
#   UI_TRACK_KEYSEQ         1 -> keyseq() also appends to KEYSEQ_LINES
#   UI_IMPORT_OK_MSG        note when `import -window root` works
#   UI_IMPORT_FAIL_MSG      note when it does not
#   UI_DAEMON_RETRY_MSG     daemon-relaunch note (@ATTEMPT@ is expanded)
#   UI_WINDOW_WAIT_TRIES    window-discovery poll attempts (default 120)
#
# Two-stage VISUAL helpers (enter_caret / enter_visual) live here too. Both
# harnesses define key(), ev(), raw_ev(), assert_true(), note() and fail()
# before invoking them, so the v -> CARET -> VISUAL sequence is asserted once,
# centrally, for every buffer type.
BIN="$ROOT_DIR/build/verso"
export FIXTURES="$ROOT_DIR/build/test_fixtures"
WT="${WT:-$(command -v wtype 2>/dev/null || echo /nix/store/zv6mn1i94bpv08ba5038j28rmyk01isy-wtype-0.5/bin/wtype)}"
IMPORT_BIN="/run/current-system/sw/bin/import"
TMP_ROOT="$(mktemp -d "${UI_TMP_TEMPLATE:-/tmp/verso-ui-XXXXXX}")"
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
ORIG_FOCUS_ID=$(niri msg --json focused-window 2>/dev/null | python3 -c $'import json, sys\ntry: print(json.load(sys.stdin).get("id", ""))\nexcept Exception: print("")' 2>/dev/null) || ORIG_FOCUS_ID=""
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
keyseq() {
    echo "[KEYSEQ] $*"
    if [[ "${UI_TRACK_KEYSEQ:-0}" == "1" ]]; then
        KEYSEQ_LINES+=("$*")
    fi
}
skip() { echo "[SKIP] $*"; }
wait_for_socket() {
    local sock="$1" tries="${2:-120}" i
    for ((i = 1; i <= tries; i++)); do
        [[ -S "$sock" ]] && return 0
        sleep 0.05
    done
    return 1
}
wait_for_eval() {
    local expr="$1" expected="${2:-true}" tries="${3:-120}" out="" i
    for ((i = 1; i <= tries; i++)); do
        out=$(raw_ev "$expr" 2>/dev/null) || out=""
        [[ "$out" == "$expected" ]] && return 0
        sleep 0.05
    done
    return 1
}
wait_for_no_process() {
    local target="$1" tries="${2:-40}" i
    for ((i = 1; i <= tries; i++)); do
        if [[ "$target" =~ ^[0-9]+$ ]]; then
            kill -0 "$target" 2>/dev/null || return 0
        else
            pgrep -f -- "$target" >/dev/null 2>&1 || return 0
        fi
        sleep 0.05
    done
    return 1
}
cleanup() {
    set +e
    if [[ -n "$SOCK" ]]; then
        "$BIN" --client --socket "$SOCK" -e '(ipc/daemon/quit)' >/dev/null 2>&1
    fi
    if [[ -n "$DAEMON_PID" ]]; then
        wait_for_no_process "$DAEMON_PID" 40 || true
        if kill -0 "$DAEMON_PID" 2>/dev/null; then
            kill -TERM "$DAEMON_PID" 2>/dev/null
            wait_for_no_process "$DAEMON_PID" 40 || true
        fi
        kill -9 "$DAEMON_PID" 2>/dev/null
        wait "$DAEMON_PID" 2>/dev/null
    else
        wait_for_no_process "--daemon-child --socket $SOCK" 40 || true
    fi
    pkill -9 -f -- "--daemon-child --socket $SOCK" 2>/dev/null
    if command -v niri >/dev/null 2>&1 && [[ -n "$ORIG_FOCUS_ID" ]]; then
        niri msg action focus-window --id "$ORIG_FOCUS_ID" >/dev/null 2>&1
    fi
    # Keep evidence on failure, but still remove the working temp directory.
    if [[ "$FAILED" -eq 1 ]]; then
        KEEP="/tmp/opencode/${UI_KEEP_TAG:-verso-ui}-FAIL-$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$KEEP/shots" 2>/dev/null
        cp -a "$SHOT_DIR"/. "$KEEP/shots/" 2>/dev/null
        cp "$TMP_ROOT/daemon.out" "$TMP_ROOT/daemon.err" "$KEEP/" 2>/dev/null
        echo "FAIL ARTIFACTS: $KEEP" >&2
    fi
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT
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
    for _ in $(seq 1 "${UI_WAIT_STATE_TRIES:-120}"); do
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
# Read the compositor's focused window id, with a fallback to the is_focused
# bit when focused-window transiently returns no JSON under rapid queries.
focused_id() {
    local id
    id=$(niri msg --json focused-window 2>/dev/null | python3 -c $'import json, sys\ntry: print(json.load(sys.stdin).get("id", ""))\nexcept Exception: print("")' 2>/dev/null)
    if [[ -n "$id" ]]; then
        printf '%s' "$id"
        return
    fi
    niri msg --json windows 2>/dev/null | python3 -c $'import json, sys\ntry:\n    print(next((str(w["id"]) for w in json.load(sys.stdin) if w.get("is_focused")), ""))\nexcept Exception:\n    print("")' 2>/dev/null
}
# Number of other verso windows alive on the compositor (focus contention).
niri_other_verso_count() {
    niri msg --json windows 2>/dev/null | python3 -c $'import json, sys\ntry:\n    ws = json.load(sys.stdin)\nexcept Exception:\n    print(0); sys.exit(0)\npid = int(sys.argv[1]) if len(sys.argv) > 1 and str(sys.argv[1]).isdigit() else -1\nprint(sum(1 for w in ws if w.get("app_id") == "org.verso.Daemon" and w.get("pid") != pid))' "${1:-$DAEMON_PID}" 2>/dev/null
}
# Inject one wtype token. Uppercase letters and shift+ go through text mode
# because wtype -k/-M does not change the letter keysym. ctrl+ is enabled only
# by the harness that uses it (the nsxiv harness); the other harness never
# sends a ctrl+ token.
inject_key_token() {
    local tok="$1" k
    if [[ "$tok" == ctrl+* && "${UI_ALLOW_CTRL_KEYS:-0}" == "1" ]]; then
        "$WT" -M ctrl -k "${tok#ctrl+}"
    elif [[ "$tok" == shift+* ]]; then
        k="${tok#shift+}"
        "$WT" -- "$(printf '%s' "$k" | tr '[:lower:]' '[:upper:]')"
    elif [[ "$tok" =~ ^[A-Z]$ ]]; then
        "$WT" -- "$tok"
    else
        "$WT" -k "$tok"
    fi
}
snap() {
    local name="$1" path="$SHOT_DIR/$1.png" ok dims w h std
    for _ in $(seq 1 "${UI_SNAP_ATTEMPTS:-8}"); do
        if [[ "${UI_SNAP_RETRY_IS_FATAL:-0}" == "1" ]]; then
            ok=$(ev "(test/frame/screenshot (frame/window/current) \"$path\")") || fail "screenshot failed for $name: $ok"
        else
            ok=$(ev "(test/frame/screenshot (frame/window/current) \"$path\")") || true
        fi
        [[ "$ok" == "true" ]] && break
        sleep "${UI_SNAP_RETRY_DELAY:-0.2}"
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
probe_root_import() {
    # `import -window root` needs an X11 root with the Wayland client composited;
    # on xwayland-satellite it cannot see native GTK windows. Probe once; the
    # precise per-frame screenshot always comes from test/frame/screenshot.
    if timeout 3 env DISPLAY=:0 "$IMPORT_BIN" -window root "$SHOT_DIR/import-probe.png" >/dev/null 2>&1 \
       && [[ -s "$SHOT_DIR/import-probe.png" ]]; then
        ROOT_IMPORT_OK=1
        note "${UI_IMPORT_OK_MSG:-import -window root available (secondary captures enabled)}"
    else
        note "${UI_IMPORT_FAIL_MSG:-import -window root unavailable; using test/frame/screenshot for pixel-accurate captures}"
    fi
}
start_ui_daemon() {
    local ready=0 attempt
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
            local retry_msg="${UI_DAEMON_RETRY_MSG:-daemon startup transient; retrying launch (@ATTEMPT@)}"
            note "${retry_msg//@ATTEMPT@/$attempt}"
            wait_for_no_process "$DAEMON_PID" 40 || true
            DAEMON_PID=""
            continue
        fi
        break
    done
    if [[ "$ready" -ne 1 ]]; then
        echo "--- daemon.err ---" >&2; tail -40 "$TMP_ROOT/daemon.err" >&2
        fail "daemon did not become ready"
    fi
    DAEMON_PID=$(pgrep -f -- "--daemon-child --socket $SOCK" | head -1 || true)
    [[ -n "$DAEMON_PID" ]] || fail "cannot locate --daemon-child process"
}
wait_for_app_window() {
    for _ in $(seq 1 "${UI_WINDOW_WAIT_TRIES:-120}"); do
        [[ -n "$(window_id)" ]] && break
        sleep 0.05
    done
}

# ---------------------------------------------------------------------------
# Two-stage VISUAL entry (shared by both real-wtype harnesses)
# ---------------------------------------------------------------------------
#
# Product flow: the first 'v' stages :caret-mode, the second 'v' promotes to
# the shared :visual-mode (the REPL keeps its legacy :repl-visual-mode badge).
# 'y' in CARET copies only the current item; 'y' in VISUAL copies the range;
# v/ESC exits both. Every node of that state machine is asserted here so no
# harness can silently regress to the old single-'v' VISUAL flow.

# Focus the verso Wayland window (app_id == "org.verso.Daemon", owned by our
# daemon pid), verify that niri reports it as the focused window, and inject a
# real wtype key IMMEDIATELY afterwards. Nothing that can shift focus -- no
# niri windows query, no daemon IPC eval, no pgrep, no sleep -- is placed
# between the focused-id verification and wtype. An external window (the
# OpenCode desktop on this compositor) steals focus in that gap and silently
# swallows the key; keeping focus verification and key injection in one tight
# shell command is the only reliable way to deliver staged-mode keys here.
# Returns 0 only when the handoff from verified focus to wtype was made.
focus_and_key() {
    local tok="$1" wid got attempt
    wid=$(window_id "$DAEMON_PID") || return 1
    [[ -n "$wid" ]] || return 1
    for attempt in $(seq 1 12); do
        niri msg action focus-window --id "$wid" >/dev/null 2>&1 || { sleep 0.05; continue; }
        got=$(focused_id)
        if [[ "$got" == "$wid" ]]; then
            # Verified: niri focused-window id == our verso window id. Send the
            # key in this same command chain, before anything can steal focus.
            inject_key_token "$tok" || return 1
            KEY_COUNT=$((KEY_COUNT + 1))
            # Let GTK process the focus event + key before any IPC poll.
            sleep 0.12
            return 0
        fi
        sleep 0.05
    done
    return 1
}

# Press a real key until an IPC predicate holds. Every attempt re-focuses by
# app_id, verifies the focused id, then sends the key immediately. A
# stolen/dropped key must not turn into a weakened assertion; only delivery is
# retried, never the expected state. On each failed attempt emit diagnostic
# evidence: the target buffer's mode stack and the compositor's focused id.
visual_key_until() {
    local expr="$1" label="$2" tok="${3:-v}" bid="${4:-}" attempt out="" fid=""
    local diag_expr="(mode/list (buf/focus/current))"
    [[ -n "$bid" ]] && diag_expr="(mode/list $bid)"
    for attempt in $(seq 1 12); do
        if focus_and_key "$tok"; then
            # Poll before deciding the key had no effect: overlays and smooth
            # scrolling settle on a timer, not synchronously with the key press.
            for _ in $(seq 1 30); do
                out=$(raw_ev "$expr") || out=""
                [[ "$out" == "true" ]] && return 0
                sleep 0.05
            done
        else
            out="focus-unverified"
        fi
        fid=$(focused_id) || fid=""
        note "$label: attempt $attempt: $diag_expr=$(raw_ev "$diag_expr") focused-id=$fid verso-id=$(window_id) focus-buf=$(raw_ev '(buf/focus/current)') focus-modes=$(raw_ev '(mode/list (buf/focus/current))') ov=$(raw_ev '(get (overlay/state/get) :mode)') (last: $out)"
        # Short settle between attempts: let a competing wtype burst finish and
        # give the compositor time to settle before re-focusing and resending.
        sleep 0.1
    done
    fail "$label: real '$tok' never landed after 12 focus-verified attempts [$expr] ($diag_expr=$(raw_ev "$diag_expr") focused-id=$(focused_id); last: $out)"
}

# Stage 1: first 'v' enters CARET and must not enter any VISUAL mode.
enter_caret() {
    local bid="$1" label="${2:-CARET}"
    ev '(do (ui/popover/hide) (completion/hide) (input/reset) true)' >/dev/null
    visual_key_until "(mode/active? $bid :caret-mode)" "$label: first v entered CARET" v "$bid"
    assert_true "(not (mode/active? $bid :visual-mode))" "$label: first v must not enter VISUAL"
    assert_true "(not (mode/active? $bid :repl-visual-mode))" "$label: first v must not enter REPL VISUAL"
}

# Stage 1 + 2: first 'v' -> CARET, second 'v' -> VISUAL. Callers may pass an
# alternative VISUAL predicate (REPL legacy :repl-visual-mode).
enter_visual() {
    local bid="$1" label="${2:-VISUAL}" visual_expr="${3:-}"
    [[ -n "$visual_expr" ]] || visual_expr="(mode/active? $bid :visual-mode)"
    enter_caret "$bid" "$label"
    visual_key_until "$visual_expr" "$label: second v entered VISUAL" v "$bid"
}

# Install the :filter-modeline capture hook used by real-input harnesses:
# each rendered modeline's :left/:right segments are stored in VAR.
install_modeline_capture() {
    local var="$1" hook="${2:-:ui-real-capture}"
    assert_true "(upscope (var $var @{}) (hook/add :filter-modeline $hook (fn [segs fid] (set $var segs) segs)) true)" "install :filter-modeline capture hook"
}

# Badge assertion expressions for the captured :left modeline segment; callers
# still invoke assert_true() directly so every call site keeps its own assertion.
modeline_has_expr() { printf '(not (nil? (string/find "%s" (get %s :left))))' "$2" "$1"; }
modeline_lacks_expr() { printf '(nil? (string/find "%s" (get %s :left)))' "$2" "$1"; }

# Clipboard sentinel helpers (IPC prints Janet strings with surrounding quotes).
# Shared by the visual harness; the other harnesses use their own IPC names.
clip_sentinel() { ev "(input/clipboard/set \"$1\")" >/dev/null; }
clip_get() { ev '(input/clipboard/get)'; }
assert_clip_changed() {
    local sentinel="$1" label="$2" clip
    clip=$(clip_get)
    [[ "$clip" != "\"$sentinel\"" ]] || fail "$label: clipboard still holds the sentinel ($clip)"
    [[ ${#clip} -gt 2 ]] || fail "$label: clipboard is empty after yank ($clip)"
    note "CLIP $label: ${clip:0:120}"
}

# IPC prints Janet strings with surrounding quotes; strip them before shell
# string comparisons.
unquote() {
    local s="$1"
    s=${s#\"}
    s=${s%\"}
    printf '%s' "$s"
}