#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT_DIR/build/verso"
FIXTURES="$ROOT_DIR/build/test_fixtures"

# 0. Verify WordNet / dictd / VERSO_DICT_DIR / dict_ext are 100% removed
if grep -rnE "dictd|wordnet|VERSO_DICT_DIR|dict_ext|plugins/dict" \
    "$ROOT_DIR/src" "$ROOT_DIR/runtime" "$ROOT_DIR/flake.nix" "$ROOT_DIR/shell.nix" "$ROOT_DIR/CMakeLists.txt" >/dev/null 2>&1; then
    echo "FAIL: leftover WordNet/dictd reference found:"
    grep -rnE "dictd|wordnet|VERSO_DICT_DIR|dict_ext|plugins/dict" \
        "$ROOT_DIR/src" "$ROOT_DIR/runtime" "$ROOT_DIR/flake.nix" "$ROOT_DIR/shell.nix" "$ROOT_DIR/CMakeLists.txt"
    exit 1
fi
echo "[PASS] Zero WordNet / dictd / VERSO_DICT_DIR references remain in repo"

TMP_ROOT="$(mktemp -d /tmp/verso-e2e-XXXXXX)"
SOCK="$TMP_ROOT/verso.sock"
DB="$TMP_ROOT/verso.db"
export XDG_CONFIG_HOME="$TMP_ROOT/cfg"
export XDG_CACHE_HOME="$TMP_ROOT/cache"
export XDG_DATA_HOME="$TMP_ROOT/data"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME"

export VERSO_DB_PATH="$DB"
export VERSO_RUNTIME_DIR="$ROOT_DIR/runtime"

DAEMON_PID=""

wait_daemon_ready() {
    for _ in $(seq 1 80); do
        if "$BIN" --no-spawn --socket "$SOCK" -e "true" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.05
    done
    echo "FAIL: verso daemon did not become ready at $SOCK"
    exit 1
}

cleanup() {
    set +e
    if [[ -n "${DAEMON_PID}" ]] && kill -0 "$DAEMON_PID" 2>/dev/null; then
        "$BIN" --no-spawn --socket "$SOCK" -e "(daemon/quit)" >/dev/null 2>&1 || true
        for _ in $(seq 1 30); do
            kill -0 "$DAEMON_PID" 2>/dev/null || break
            sleep 0.05
        done
        kill -9 "$DAEMON_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

# 1. Stale socket recovery + daemon start + exhaustive init.janet auto-export
python3 - <<PY
import socket
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind("$SOCK")
s.close()
PY
test -S "$SOCK"

"$BIN" --daemon --socket "$SOCK" &
DAEMON_PID=$!
wait_daemon_ready

RES=$("$BIN" --no-spawn --socket "$SOCK" -e "(+ 40 2)")
test "$RES" = "42"
test -f "$XDG_CONFIG_HOME/verso/init.janet"
for opt_key in ":base00" ":ui-font-sans" ":ui-font-mono" ":dashboard-username" ":scroll-step" ":epub-font-path" ":comic-disable-recolor" ":search-wrap" ":session-auto-restore" ":yomitan-dict-dir"; do
    grep -q "$opt_key" "$XDG_CONFIG_HOME/verso/init.janet"
done
echo "[PASS] Stale socket recovery, IPC eval, and exhaustive init.janet export"

# 2. Verify *Welcome* dashboard startup & Base16 / mixed Sans+Mono / sharp 0px / generous padding CSS
WELCOME_CHECKS=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (set-opt :dashboard-username \"tester\")
  (set-opt :dashboard-accent-color \"#5fafff\")
  (ipc/open-default)
  (def bid (pane/get-buf (pane/current)))
  (assert (= (buf/title bid) \"*Welcome*\"))
  (assert (= (get-opt :theme) :verso-dark))
  (def css config/last-css)
  (assert (string/find \"Google Sans\" css))
  (assert (string/find \"Helix Mono\" css))
  (assert (string/find \"border-radius: 0px\" css))
  (assert (string/find \"#121212\" css))
  (assert (string/find \"#00afaf\" css))
  (assert (string/find \"padding: 8px 16px\" css))
  (assert (string/find \"min-width: 680px\" css))
  true)")
test "$WELCOME_CHECKS" = "true"
echo "[PASS] *Welcome* dashboard default startup & Base16 Sans+Mono sharp UI CSS"

# 3. Verify opening PDF via thin client & document deduplication & REPL drawer 0px toggle
XDG_ACTIVATION_TOKEN="verso-wayland-tok-1" "$BIN" --no-spawn --socket "$SOCK" "$FIXTURES/sample.pdf" >/dev/null
INFO=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def bid1 (pane/get-buf (pane/current)))
  (def bid2 (doc/open \"$FIXTURES/sample.pdf\"))
  (assert (= bid1 bid2))
  (def inf (doc/info bid1))
  (assert (= (inf :pages) 3))
  (assert (= (inf :page-label) \"i\"))
  (assert (= (inf :kind) :pdf))
  inf)")
echo "$INFO" | grep -q ":pages 3"

REPL_ZERO=$("$BIN" --no-spawn --socket "$SOCK" -e "(frame/repl-height (frame/current))")
test "$REPL_ZERO" = "0"
"$BIN" --no-spawn --socket "$SOCK" -e "(ui/toggle-repl (frame/current) true)" >/dev/null
sleep 0.25
REPL_OPEN=$("$BIN" --no-spawn --socket "$SOCK" -e "(frame/repl-height (frame/current))")
test "$REPL_OPEN" -gt 0
"$BIN" --no-spawn --socket "$SOCK" -e "(ui/toggle-repl (frame/current) false)" >/dev/null
REPL_CLOSED_AGAIN=$("$BIN" --no-spawn --socket "$SOCK" -e "(frame/repl-height (frame/current))")
test "$REPL_CLOSED_AGAIN" = "0"
echo "[PASS] Opened sample.pdf, logical labels, deduplication, and REPL drawer 0px when closed"

# 4. Verify Selection MUST NOT auto-yank; explicit y / C-c / yank copies & logs toast; ESC/clear preserves clipboard
SEL_YANK_CHECKS=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def bid (pane/get-buf (pane/current)))
  (log/clear)
  (input/clipboard-set \"SENTINEL_KEEP\")
  # Simulated mouse selection does NOT touch clipboard or emit Yanked toast
  (hook/run :on-selection bid \"SelectedTextOnly\" 1 nil)
  (assert (= (input/clipboard-get) \"SENTINEL_KEEP\"))
  (assert (nil? (string/find \"Yanked \" (log/get-text))))
  # ESC clears selection WITHOUT touching clipboard
  (dispatch-key fid \"ESC\")
  (assert (nil? (get selection/mouse-state bid)))
  (assert (= (input/clipboard-get) \"SENTINEL_KEEP\"))
  # Mouse selection + explicit Ctrl-C copies and emits toast
  (hook/run :on-selection bid \"ExplicitCtrlC\" 1 nil)
  (dispatch-key fid \"C-c\")
  (assert (= (input/clipboard-get) \"ExplicitCtrlC\"))
  (assert (not (nil? (string/find \"Yanked 13 chars\" (log/get-text)))))
  # Empty-click clear leaves selection nil and does not alter clipboard
  (hook/run :on-selection bid \"ClearedByClick\" 1 nil)
  (hook/run :on-selection-clear bid)
  (assert (nil? (get selection/mouse-state bid)))
  (assert (= (input/clipboard-get) \"ExplicitCtrlC\"))
  # Two-stage CARET -> VISUAL does not yank until explicit y
  (log/clear)
  (dispatch-key fid \"v\")
  (assert (mode/active? bid :caret-mode))
  (dispatch-key fid \"l\")
  (dispatch-key fid \"v\")
  (assert (mode/active? bid :visual-mode))
  (dispatch-key fid \"l\")
  (dispatch-key fid \"l\")
  (assert (= (input/clipboard-get) \"ExplicitCtrlC\"))
  (dispatch-key fid \"y\")
  (assert (not (mode/active? bid :visual-mode)))
  (assert (not= (input/clipboard-get) \"ExplicitCtrlC\"))
  (assert (not (nil? (string/find \"Yanked \" (log/get-text)))))
  true)")
test "$SEL_YANK_CHECKS" = "true"
echo "[PASS] Selection does NOT auto-yank; explicit y/C-c yanks + toast; ESC/clear leaves clipboard intact"

# 5. Verify Portal GDBus OpenFile spec + TOC + :paged + dialogue highlight + hints + Zen Mode
PORTAL_ZEN_CHECKS=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def bid (pane/get-buf (pane/current)))
  (def sp (portal/build-open-file-spec {:title \"Pick\"} \":1.77\"))
  (assert (= (sp :request-path) (string \"/org/freedesktop/portal/desktop/request/1_77/\" (sp :token))))
  (assert (= (sp :multiple) false))
  # Dialogue & hint mode
  (mode/enable bid :dialogue-highlight-mode)
  (assert (>= (dialogue/highlight-page bid 1) 2))
  (dispatch-key fid \"F\")
  (assert (mode/active? bid :hint-mode))
  (dispatch-key fid \"ESC\")
  (assert (not (mode/active? bid :hint-mode)))
  # Zen Mode snapshots TOC/bars & restores exact prior state
  (set-opt :zen-fullscreen false)
  (ui/toggle-toc)
  (def cs-before (frame/chrome-state fid))
  (assert (cs-before :topbar))
  (assert (cs-before :modeline))
  (assert (cs-before :sidebar))
  (ui/toggle-zen)
  (def cs-zen (frame/chrome-state fid))
  (assert (not (cs-zen :topbar)))
  (assert (not (cs-zen :modeline)))
  (assert (not (cs-zen :sidebar)))
  (assert (not (cs-zen :repl)))
  (ui/toggle-zen)
  (def cs-after (frame/chrome-state fid))
  (assert (= (cs-after :topbar) (cs-before :topbar)))
  (assert (= (cs-after :modeline) (cs-before :modeline)))
  (assert (= (cs-after :sidebar) (cs-before :sidebar)))
  (ui/toggle-toc)
  true)")
test "$PORTAL_ZEN_CHECKS" = "true"
echo "[PASS] Portal OpenFile spec, dialogue highlights, hint mode & Zen mode hide/restore"

# 6. Verify CBZ natural sort order, hjkl nav, and disabled recolor
CBZ_CHECKS=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def cbid (verso/open-path \"$FIXTURES/sample.cbz\"))
  (assert (number? cbid))
  (def ci (doc/info cbid))
  (assert (= (ci :kind) :comic))
  (assert (= (ci :pages) 3))
  (assert (mode/active? cbid :comic-mode))
  (assert (= (math/round ((doc/page-size cbid 1) :w)) 200))
  (assert (= (math/round ((doc/page-size cbid 2) :w)) 220))
  (assert (= (math/round ((doc/page-size cbid 3) :w)) 240))
  (doc/goto cbid 1)
  (dispatch-key fid \"J\")
  (assert (= ((doc/info cbid) :page) 2))
  (doc/toggle-dark)
  (assert (= ((doc/info cbid) :recolor) :none))
  (doc/goto cbid 1)
  true)")
test "$CBZ_CHECKS" = "true"
echo "[PASS] CBZ sample.cbz natural order (1<2<10), comic-mode hjkl & recolor disabled"

# 7. Verify Password-Protected PDF (:needs-password, Esc cancel cleanup, wrong pw rejected, verso123 unlocks, zero logging)
PW_CHECKS=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (log/clear)
  (def c_ret (verso/open-path \"$FIXTURES/encrypted.pdf\"))
  (assert (and (table? c_ret) (= (c_ret :status) :needs-password)))
  (def cbid (c_ret :buf))
  (assert (overlay/is-open))
  (overlay/close)
  (assert (nil? (find |(= $ cbid) (buf/list))))

  (def oret (verso/open-path \"$FIXTURES/encrypted.pdf\"))
  (assert (and (table? oret) (= (oret :status) :needs-password)))
  (def ebid (oret :buf))
  (assert (overlay/is-open))
  (assert (not (doc/unlock ebid \"wrong-pw\")))
  (assert ((doc/info ebid) :needs-password))
  (assert (doc/unlock ebid \"verso123\"))
  (overlay/close)
  (def ei (doc/info ebid))
  (assert (not (ei :needs-password)))
  (assert (= (ei :pages) 3))
  (assert (mode/active? ebid :pdf-mode))
  (def ltxt (log/get-text))
  (assert (nil? (string/find \"verso123\" ltxt)))
  (assert (nil? (string/find \"wrong-pw\" ltxt)))
  true)")
test "$PW_CHECKS" = "true"
echo "[PASS] Encrypted PDF :needs-password, failed/succeeded unlock & zero password leakage in *Log*"

# 8. Verify Debounced File Auto-Reload preserves (page, zoom) & survives corrupt writes
cp "$FIXTURES/sample.pdf" "$TMP_ROOT/live_reload.pdf"
"$BIN" --no-spawn --socket "$SOCK" -e "(do
  (log/clear)
  (def rbid (verso/open-path \"$TMP_ROOT/live_reload.pdf\"))
  (doc/goto rbid 2)
  (doc/set-zoom rbid 1.5)
  true)" >/dev/null
sleep 0.15
echo "corrupt-half-written-pdf" > "$TMP_ROOT/live_reload.pdf"
sleep 0.5
cp "$FIXTURES/sample.pdf" "$TMP_ROOT/live_reload.pdf"

RELOAD_OK=""
for _ in $(seq 1 40); do
    RELOAD_OK=$("$BIN" --no-spawn --socket "$SOCK" -e "(not (nil? (string/find \"Reloaded document\" (log/get-text))))" 2>/dev/null || echo "false")
    if [ "$RELOAD_OK" = "true" ]; then
        break
    fi
    sleep 0.1
done
test "$RELOAD_OK" = "true"
RELOAD_STATE=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def rbid (doc/open \"$TMP_ROOT/live_reload.pdf\"))
  (def inf (doc/info rbid))
  (assert (= (inf :pages) 3))
  (assert (= (inf :page) 2))
  (assert (< (math/abs (- (inf :zoom) 1.5)) 0.05))
  true)")
test "$RELOAD_STATE" = "true"
echo "[PASS] Debounced fs/watch auto-reload ignores corrupt write & preserves (page, zoom)"

# 9. Verify Unified Yomitan (EN + JP), Tesseract OCR, Analytics, Calibre Library & EPUB reflow
FEAT_CHECKS=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (assert (nil? (get (curenv) 'dict/lookup)))
  (def yres (yomitan/import-zip \"$FIXTURES/yomitan_sample.zip\"))
  (assert (= (yres :terms) 5))
  (assert (> (length (yomitan/lookup \"食べて\")) 0))
  (assert (> (length (yomitan/lookup \"computers\")) 0))
  (assert (> (length (yomitan/lookup \"running\")) 0))
  (assert (= (analytics/record-dwell \"e2e-doc\" 1 30 \"E2E Book\" 12) 30))
  (analytics/open)
  (assert (buf/internal? (pane/get-buf (pane/current))))
  (set-opt :calibre-library-path \"$FIXTURES/calibre_mock\")
  (library/open)
  (def ebid (doc/open \"$FIXTURES/sample.epub\"))
  (assert ((doc/info ebid) :reflowable))
  (config/apply-epub-layout ebid)
  true)")
test "$FEAT_CHECKS" = "true"

"$BIN" --no-spawn --socket "$SOCK" -e "(upscope
  (var e2e-ocr-out nil)
  (def obid (doc/open \"$FIXTURES/ocr_sample.pdf\"))
  (ocr/page obid 1 \"eng\" (fn [r] (set e2e-ocr-out r)))
  obid)" >/dev/null
GOT=""
for _ in $(seq 1 60); do
    GOT=$("$BIN" --no-spawn --socket "$SOCK" -e "(if e2e-ocr-out (or (e2e-ocr-out :text) (e2e-ocr-out :error) \"\") \"\")" 2>/dev/null || echo "")
    if echo "$GOT" | grep -qi "VERSO"; then
        break
    fi
    sleep 0.1
done
echo "$GOT" | grep -qi "VERSO"
echo "[PASS] Yomitan EN+JP, Tesseract OCR, KOReader Analytics, Calibre Library & EPUB reflow"

# 10. Exhaustive Audit of EVERY leaf in doom-leader-map (SPC) & EVERY defcmd in commands/registry
AUDIT_RES=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def sample-bid (doc/open \"$FIXTURES/sample.pdf\"))
  (pane/set-buf (frame/active-pane fid) sample-bid)
  (doc/goto sample-bid 1)

  # A. Audit every leaf in SPC leader tree
  (var spc-leaf-count 0)
  (defn audit-keymap [tbl path]
    (eachp [k v] tbl
      (unless (= k :_label)
        (def full (string path \" \" k))
        (cond
          (or (table? v) (struct? v))
          (do
            (assert (string? (get v :_label)) (string \"Missing :_label on prefix \" full))
            (audit-keymap v full))

          (string? v)
          (do
            (def entry (get commands/registry v))
            (assert (not (nil? entry)) (string \"Dead SPC command \" full \" -> \" v))
            (assert (function? (entry :fn)) (string \"Non-fn command \" v))
            (assert (not (empty? (entry :desc))) (string \"Empty desc on command \" v))
            (+= spc-leaf-count 1))

          (function? v)
          (+= spc-leaf-count 1)

          true
          (error (string \"Invalid SPC leaf at \" full))))))
  (audit-keymap doom-leader-map \"SPC\")
  (assert (>= spc-leaf-count 45))

  # B. Execute every registered defcmd cleanly and verify zero errors
  (def skip-cmds @{\"app/quit\" true \"file/open-portal\" true \"yomitan/import-file\" true})
  (var cmd-count 0)
  (def sorted-cmds (sort (keys commands/registry)))
  (each cname sorted-cmds
    (unless (get skip-cmds cname)
      # Ensure clean single-pane doc context before each command
      (while (> (length (frame/list)) 1)
        (frame/close (last (frame/list))))
      (def cf (first (frame/list)))
      (frame/focus cf)
      (def sbid (doc/open \"$FIXTURES/sample.pdf\"))
      (def cp (frame/active-pane cf))
      (pane/set-buf cp sbid)
      (doc/goto sbid 1)

      (def entry (get commands/registry cname))
      (assert (function? (entry :fn)))
      (assert (not (empty? (entry :desc))) (string \"Missing desc for \" cname))
      (commands/run cname)

      # Cleanup transient modal/UI side effects without touching error semantics
      (when (overlay/is-open) (overlay/close))
      (ui/popover-hide)
      (dispatch-key cf \"ESC\")
      (when (get ui/zen-state cf) (ui/toggle-zen cf))
      (while (> (length (frame/list)) 1)
        (frame/close (last (frame/list))))
      (+= cmd-count 1)))
  (assert (>= cmd-count 65))
  (string \"spc=\" spc-leaf-count \",cmds=\" cmd-count))")
echo "Audit result: $AUDIT_RES"
echo "[PASS] Exhaustive SPC keymap & per-command audit passed ($AUDIT_RES)"

# 11. Verify Workspace Session Save & Auto-Restore Across Daemon Restart
SESS_PREP=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def p1 (pane/current))
  (pane/close-others p1)
  (def b1 (doc/open \"$FIXTURES/sample.pdf\"))
  (pane/set-buf p1 b1)
  (doc/goto b1 2)
  (def b2 (doc/open \"$FIXTURES/sample.cbz\"))
  (def p2 (pane/split p1 :vertical b2))
  (doc/goto b2 2)
  (pane/focus p2)
  (session/save true)
  true)")
test "$SESS_PREP" = "true"

# Shut down daemon 1 cleanly
QUIT_RES=$("$BIN" --no-spawn --socket "$SOCK" -e "(daemon/quit)")
test "$QUIT_RES" = "true"
wait "$DAEMON_PID"
DAEMON_PID=""
test ! -e "$SOCK"

# Enable session auto-restore in user init.janet, then start daemon 2
echo '(set-opt :session-auto-restore true)' >> "$XDG_CONFIG_HOME/verso/init.janet"
"$BIN" --daemon --socket "$SOCK" &
DAEMON_PID=$!
wait_daemon_ready

SESS_CHECK=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (ipc/open-default)
  (def fid (frame/current))
  (def ps (frame/panes fid))
  (assert (= (length ps) 2))
  (def b0 (pane/get-buf (ps 0)))
  (def b1 (pane/get-buf (ps 1)))
  (assert (= ((doc/info b0) :page) 2))
  (assert (= ((doc/info b1) :page) 2))
  (assert (= ((doc/info b1) :kind) :comic))
  true)")
test "$SESS_CHECK" = "true"
echo "[PASS] Workspace session save & auto-restore across full daemon restart"

# 12. Verify script error handling + buf/destroy fallback to *Library* + clean exit
KILL_CHECKS=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (each bid (buf/list)
    (when (not (buf/internal? bid))
      (buf/destroy bid)))
  (def cur-b (pane/get-buf (pane/current)))
  (assert (= (buf/title cur-b) \"*Library*\"))
  true)")
test "$KILL_CHECKS" = "true"

if "$BIN" --no-spawn --socket "$SOCK" -e "(error \"safe e2e script error\")" >/dev/null 2>&1; then
    echo "FAIL: expected non-zero exit on Janet error"
    exit 1
fi
ALIVE=$("$BIN" --no-spawn --socket "$SOCK" -e "(= 1 1)")
test "$ALIVE" = "true"

QUIT_RES2=$("$BIN" --no-spawn --socket "$SOCK" -e "(daemon/quit)")
test "$QUIT_RES2" = "true"
wait "$DAEMON_PID"
DAEMON_PID=""
test ! -e "$SOCK"
echo "[PASS] buf/destroy fallback, error resilience & clean daemon shutdown"
echo "ALL VERSO v0.1 E2E IPC + UI TESTS PASSED"
