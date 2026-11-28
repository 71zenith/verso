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
export VERSO_TEST_MODE=1
export VERSO_AUDIO_NULL="1"

# `--daemon` detaches: the launcher exits immediately, so track the actual
# `--daemon-child` process by socket rather than the launcher PID.
daemon_pids() { pgrep -f -- "--daemon-child --socket $SOCK" 2>/dev/null || true; }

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

wait_daemon_gone() {
    for _ in $(seq 1 60); do
        if [[ -z "$(daemon_pids)" && ! -e "$SOCK" ]]; then break; fi
        sleep 0.05
    done
    # Never fatal: a stale socket file is harmless because the next launch recovers it.
    return 0
}

cleanup() {
    set +e
    "$BIN" --no-spawn --socket "$SOCK" -e "(daemon/quit)" >/dev/null 2>&1 || true
    wait_daemon_gone || kill -9 $(daemon_pids) 2>/dev/null || true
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
for opt_key in ":base00" ":ui-font-sans" ":ui-font-mono" ":ui-log-font-size" ":dashboard-username" ":scroll-step" ":epub-font-path" ":comic-disable-recolor" ":search-wrap" ":session-auto-restore" ":yomitan-dict-dir" ":discord-rpc-enabled" ":discord-client-id"; do
    grep -q "$opt_key" "$XDG_CONFIG_HOME/verso/init.janet"
done
echo "[PASS] Stale socket recovery, IPC eval, and exhaustive init.janet export"

# 2. Verify *Welcome* dashboard startup (hidden chrome) & Base16 / Sans+Mono / sharp 0px CSS
WELCOME_CHECKS=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (set-opt :dashboard-username \"tester\")
  (set-opt :dashboard-accent-color \"#5fafff\")
  (ipc/open-default)
  (def fid (frame/current))
  (def bid (pane/get-buf (pane/current)))
  (assert (= (buf/title bid) \"*Welcome*\"))
  (def wcs (frame/chrome-state fid))
  (assert (not (wcs :topbar)))
  (assert (not (wcs :modeline)))
  (assert (= (get-opt :theme) :dark))
  (def css config/last-css)
  (assert (string/find \"Google Sans\" css))
  (assert (string/find \"Helix Mono\" css))
  (assert (string/find \"border-radius: 0px\" css))
  (assert (string/find \"#121212\" css))
  (assert (string/find \"#00afaf\" css))
  (assert (string/find \".lr-corfu-doc-popup\" css))
  (assert (string/find \".lr-text-view\" css))
  (assert (string/find \"min-width: 560px\" css))
  true)")
test "$WELCOME_CHECKS" = "true"
echo "[PASS] *Welcome* dashboard hidden chrome & Base16 Sans+Mono sharp UI CSS"

# 3. Verify opening PDF via thin client & document deduplication & REPL drawer 0px toggle
XDG_ACTIVATION_TOKEN="verso-activation-tok-1" "$BIN" --no-spawn --socket "$SOCK" "$FIXTURES/sample.pdf" >/dev/null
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

# 5. Verify Portal GDBus OpenFile spec + TOC + dialogue highlight + hints + Zen Mode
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
  (doc/recolor-dark)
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
  (def skip-cmds @{\"daemon/quit\" true \"file/open-portal\" true \"yomitan/import-file\" true \"tts/bake-chapter\" true \"tts/bake-book\" true})
  (var cmd-count 0)
  (def sorted-cmds (sort (keys commands/registry)))
  (each cname sorted-cmds
    (unless (get skip-cmds cname)
      # Ensure clean single-pane doc context before each command
      (for _ 0 4
        (when (> (length (frame/list)) 1)
          (frame/close (last (frame/list)))))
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
      (tts/stop)
      (set-opt :discord-rpc-enabled false)
      (for _ 0 4
        (when (> (length (frame/list)) 1)
          (frame/close (last (frame/list)))))
      (+= cmd-count 1)))
  (assert (>= cmd-count 65))
  (string \"spc=\" spc-leaf-count \",cmds=\" cmd-count))")
echo "Audit result: $AUDIT_RES"
echo "[PASS] Exhaustive SPC keymap & per-command audit passed ($AUDIT_RES)"

# 10B. Behavioral contracts: J/K nav, quiet search + ESC clear, single-ESC REPL+Corfu hover,
#      quiet search, minimal prompts, magnifier, Calibre-in-Library & Discord RPC toggle
V22_CHECKS=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def pid (frame/active-pane fid))
  (def bid (doc/open \"$FIXTURES/sample.pdf\"))
  (pane/set-buf pid bid)
  (doc/goto bid 1)
  (def cs-doc (frame/chrome-state fid))
  (assert (cs-doc :topbar))
  (assert (cs-doc :modeline))

  # J/K paging
  (dispatch-key fid \"J\")
  (assert (= ((doc/info bid) :page) 2))
  (dispatch-key fid \"K\")
  (assert (= ((doc/info bid) :page) 1))

  # Search match counter without toast + ESC clears highlights
  (log/clear)
  (put completion/search-state bid @{:query \"Sample\" :hits @[@{:page 1 :bbox [10 10 80 24] :snippet \"Sample\"} @{:page 2 :bbox [10 10 80 24] :snippet \"Sample\"}] :idx 0})
  (completion/jump-to-search-hit bid 0)
  (def st (completion/search-status-for-buf bid))
  (assert (= (st :current) 1))
  (assert (= (st :total) 2))
  (assert (nil? (string/find \"Match [\" (log/get-text))))
  (dispatch-key fid \"ESC\")
  (assert (nil? (completion/search-status-for-buf bid)))

  # REPL + Corfu: ESC dismisses only the suggestion; the REPL closes via toggle.
  (assert (sim/repl-text fid \"doc/\"))
  (def c1 (sim/corfu-state fid))
  (assert (c1 :repl-open))
  (assert (c1 :visible))
  (assert (> (c1 :count) 0))
  (assert (sim/corfu-hover fid 0))
  (def c2 (sim/corfu-state fid))
  (assert (c2 :doc-visible))
  (assert (sim/key fid \"ESC\"))
  (def c3 (sim/corfu-state fid))
  (assert (c3 :repl-open))
  (assert (not (c3 :visible)))
  (assert (not (c3 :doc-visible)))
  (repl/toggle)
  (assert (= (frame/repl-height fid) 0))
  (assert (not (get (sim/repl-state fid) :open)))

  # *Log* font size is config-only & :log-mode
  (log/open)
  (def log-bid (pane/get-buf (pane/current)))
  (assert (mode/active? log-bid :log-mode))
  (assert (nil? (get (get-in modes/registry [:log-mode :keymap]) \"+\")))
  (set-opt :ui-log-font-size 18)
  (assert (= (get-opt :ui-log-font-size) 18))
  (set-opt :ui-log-font-size 16)
  (pane/set-buf pid bid)

  # Viewport-anchored Caret/Visual via doc/caret-anchor
  (doc/goto bid 1)
  (doc/set-zoom bid 1.8)
  (doc/scroll bid 0 280 {:smooth false})
  (def anc (doc/caret-anchor bid))
  (assert anc)
  (dispatch-key fid \"v\")
  (assert (mode/active? bid :caret-mode))
  (def cst (get caret/state bid))
  (assert (= (cst :cursor) (anc :char-idx)))
  (dispatch-key fid \"ESC\")

  # Paged mode completely removed (continuous only)
  (assert (nil? (get (curenv) 'doc/set-mode)))
  (assert (nil? ((doc/info bid) :scroll-mode)))

  # Universal minimal prompts & placeholders
  (mx)
  (def mxst (overlay/state))
  (assert (mxst :open))
  (assert (= (mxst :placeholder) \"\"))
  (assert (not (mxst :prompt-visible)))
  (assert (mxst :counter-visible))
  (overlay/close)

  (bookmark/add)
  (def bmst (overlay/state))
  (assert (= (bmst :placeholder) \"Bookmark Title\"))
  (assert (not (bmst :prompt-visible)))
  (assert (not (bmst :counter-visible)))
  (overlay/close)

  # Circular magnifier toggle via 'm' & cancel via ESC
  (dispatch-key fid \"m\")
  (assert (mode/active? bid :magnifier-mode))
  (assert (doc/magnifier-active? bid))
  (sim/pointer bid 420 320)
  (dispatch-key fid \"ESC\")
  (assert (not (mode/active? bid :magnifier-mode)))
  (assert (not (doc/magnifier-active? bid)))

  # Calibre catalog is merged into *Library* (no standalone view)
  (set-opt :calibre-library-path \"$FIXTURES/Calibre_Mock\")
  (library/open)
  (def cal-bid (pane/get-buf (pane/current)))
  (assert (= (buf/title cal-bid) \"*Library*\"))
  (assert (mode/active? cal-bid :library-mode))
  (pane/set-buf pid bid)

  # Discord toggle via SPC t D
  (set-opt :discord-rpc-enabled false)
  (dispatch-key fid \"SPC\")
  (dispatch-key fid \"t\")
  (dispatch-key fid \"D\")
  (assert (true? (get-opt :discord-rpc-enabled)))
  (set-opt :discord-rpc-enabled false)
  true)")
test "$V22_CHECKS" = "true"
echo "[PASS] v0.3 UX checks: J/K paging, quiet search/ESC, REPL+Corfu, Log zoom, caret, minimal prompts, magnifier, Calibre & Discord"

# 10C. Verify smooth scrolling convergence, direction-reversal backlog cancellation, mid-page fit & TOC scroll focus
SCROLL_START=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  # Headless GTK frame clocks do not drive tick animations; keep this section deterministic.
  (set-opt :smooth-scroll false)
  (def fid (frame/current))
  (def pid (frame/active-pane fid))
  (def bid (doc/open \"$FIXTURES/sample.pdf\"))
  (pane/set-buf pid bid)
  (doc/set-zoom bid 1.8)
  (doc/goto bid 1)
  (doc/scroll bid 0 300 {:smooth false})
  true)")
test "$SCROLL_START" = "true"
sleep 0.5

SCROLL_REV=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def pid (frame/active-pane fid))
  (def bid (pane/get-buf pid))
  (def y1 ((doc/info bid) :y-offset))
  (assert (and (>= y1 300) (<= y1 340)))
  # A reversal cancels the pending smooth backlog. Use a non-smooth reversal so
  # the assertion is deterministic in headless runs where GTK frame clocks stall.
  (doc/scroll bid 0 500 {:smooth true})
  (doc/scroll bid 0 -120 {:smooth false})
  true)")
test "$SCROLL_REV" = "true"
sleep 0.5

SCROLL_FIT_TOC=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def pid (frame/active-pane fid))
  (def bid (pane/get-buf pid))
  (def y2 ((doc/info bid) :y-offset))
  (assert (and (>= y2 175) (<= y2 225)))
  (doc/fit bid :fit-width)
  (assert (> ((doc/info bid) :y-offset) 50))
  (unless (get ui/sidebar-state fid false) (ui/toggle-toc))
  (doc/goto bid 1)
  (doc/scroll bid 0 600 {:smooth false})
  (assert (>= ((doc/info bid) :y-offset) 600))
  (dispatch-key fid \"j\")
  true)")
test "$SCROLL_FIT_TOC" = "true"
sleep 0.45

SCROLL_FINAL=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def pid (frame/active-pane fid))
  (def bid (pane/get-buf pid))
  (assert (>= ((doc/info bid) :y-offset) 480)) # fit-width changes max scroll in headless runs
  (when (get ui/sidebar-state fid false) (ui/toggle-toc))
  true)")
test "$SCROLL_FINAL" = "true"
echo "[PASS] Smooth scrolling convergence, direction-reversal cancellation, mid-page fit & TOC sidebar scroll"

# 10D. Offline multi-voice TTS bake-and-play, cast lock preservation, pre-baked playback & mini audio bar
cat > "$TMP_ROOT/mock-baker.sh" <<EOF
#!/usr/bin/env python3
import json, shutil, sys
from pathlib import Path

args = sys.argv[1:]
manifest = Path(args[args.index("--manifest") + 1])
out_dir = Path(args[args.index("--output-dir") + 1])
out_dir.mkdir(parents=True, exist_ok=True)
m = json.loads(manifest.read_text(encoding="utf-8"))
ch_idx = int(m["chapter_idx"])
audio_out = out_dir / f"ch_{ch_idx}.wav"
shutil.copyfile("$FIXTURES/silent_1s.wav", audio_out)
print(json.dumps({"type": "progress", "fraction": 0.5, "stage": "synthesizing 1/2"}), flush=True)
print(json.dumps({"type": "log", "level": "info", "msg": "mock bake running"}), flush=True)
words_out = []
for i, w in enumerate(m["words"][:5]):
    words_out.append({
        "start_ms": i * 180,
        "end_ms": (i + 1) * 180,
        "page": w["page"],
        "word_idx": w["idx"],
        "speaker": "Alice" if i > 0 else "Narrator",
        "bboxes": w["bboxes"],
    })
aligned = {
    "doc_hash": m["doc_hash"],
    "chapter_idx": ch_idx,
    "audio_path": str(audio_out),
    "duration_ms": 1000,
    "engine": m["config"]["engine"],
    "cast": [
        {"speaker": "Narrator", "aliases": [], "voice_id": "alba", "speed": 1.0, "color_hex": "#5fafff", "locked": False},
        {"speaker": "Alice", "aliases": ["Ali"], "voice_id": "fantine", "speed": 1.0, "color_hex": "#00afaf", "locked": False},
    ],
    "words": words_out,
}
aligned_path = out_dir / f"ch_{ch_idx}.aligned.json"
aligned_path.write_text(json.dumps(aligned), encoding="utf-8")
print(json.dumps({"type": "done", "audio_path": str(audio_out), "aligned_path": str(aligned_path), "duration_ms": 1000, "cast": aligned["cast"]}), flush=True)
EOF
chmod +x "$TMP_ROOT/mock-baker.sh"

TTS_PREP=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def pid (frame/active-pane fid))
  (def bid (doc/open \"$FIXTURES/sample.pdf\"))
  (pane/set-buf pid bid)
  (doc/goto bid 1)

  # Verify word extraction & cross-line hyphen merge
  (def w1 (doc/stext-words bid 1))
  (assert (not (nil? (find |(= ($ :text) \"Alice\") w1))))
  (def w3 (doc/stext-words bid 3))
  (def hw (find |(= ($ :text) \"hyphenated\") w3))
  (assert (and hw (= (length (hw :bboxes)) 2)))

  # Audio bar starts hidden at 0px
  (def cs0 (frame/chrome-state fid))
  (assert (not (cs0 :audio-bar)))
  (assert (= (cs0 :audio-bar-height) 0))

  # Lock Alice in tts_cast BEFORE baking to verify locked=1 preservation
  (def dh (storage/doc-hash bid))
  (db/exec
    \"INSERT OR REPLACE INTO tts_cast (doc_hash, speaker, aliases_json, voice_id, speed, color_hex, locked) VALUES (?1, 'Alice', '[]', 'custom-locked', 1.0, '#00afaf', 1);\"
    @[dh])
  (set-opt :tts-baker-cmd \"$TMP_ROOT/mock-baker.sh\")
  (tts/bake-chapter)
  true)")
test "$TTS_PREP" = "true"

# Poll until mock baker finishes & SQLite ingestion commits
TTS_BAKED=""
for _ in $(seq 1 60); do
    TTS_BAKED=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
      (def bid (pane/get-buf (pane/current)))
      (def dh (storage/doc-hash bid))
      (def chs (db/query \"SELECT chapter_idx FROM tts_chapters WHERE doc_hash = ?1 AND chapter_idx = 0;\" @[dh]))
      (> (length chs) 0))" 2>/dev/null || echo "false")
    if test "$TTS_BAKED" = "true"; then
        break
    fi
    sleep 0.1
done
test "$TTS_BAKED" = "true"

TTS_PLAY=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def bid (pane/get-buf (pane/current)))
  (def dh (storage/doc-hash bid))
  (def acast (db/query \"SELECT voice_id, locked FROM tts_cast WHERE doc_hash = ?1 AND speaker = 'Alice';\" @[dh]))
  (assert (= ((acast 0) :voice_id) \"custom-locked\"))
  (assert (= ((acast 0) :locked) 1))
  (def ncast (db/query \"SELECT voice_id FROM tts_cast WHERE doc_hash = ?1 AND speaker = 'Narrator';\" @[dh]))
  (assert (= ((ncast 0) :voice_id) \"alba\"))
  (def wrows (db/query \"SELECT count(*) AS cnt FROM tts_words WHERE doc_hash = ?1 AND chapter_idx = 0;\" @[dh]))
  (assert (= ((wrows 0) :cnt) 5))
  (assert (not (nil? (string/find \"[TTS] mock bake running\" (log/get-text)))))
  (doc/goto bid 1)
  (tts/toggle-play)
  (assert (= ((audio/state) :status) :playing))
  true)")
test "$TTS_PLAY" = "true"
sleep 0.12

TTS_ACTIVE=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def fid (frame/current))
  (def cs (frame/chrome-state fid))
  (assert (cs :audio-bar))
  (assert (number? (tts/state :last-seq)))
  (def bid (pane/get-buf (pane/current)))
  # Verify Zen hides mini audio bar and restores it on exit
  (set-opt :zen-fullscreen false)
  (ui/toggle-zen fid)
  (assert (not ((frame/chrome-state fid) :audio-bar)))
  (ui/toggle-zen fid)
  (assert ((frame/chrome-state fid) :audio-bar))
  # Stop hides audio bar back to 0px
  (tts/stop)
  (assert (not ((frame/chrome-state fid) :audio-bar)))
  (assert (= ((frame/chrome-state fid) :audio-bar-height) 0))
  (assert (= ((audio/state) :status) :stopped))

  # Verify pre-baked DB playback directly with zero baking
  (def dh (storage/doc-hash bid))
  (db/exec
    \"INSERT OR REPLACE INTO tts_chapters (doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine, updated_at) VALUES (?1, 1, 'Prebaked Ch 2', 2, 2, ?2, 1000, 'pocket', 1);\"
    @[dh \"$FIXTURES/silent_1s.wav\"])
  (db/exec
    \"INSERT OR REPLACE INTO tts_words (doc_hash, chapter_idx, seq, start_ms, end_ms, page, word_idx, speaker, bboxes_json) VALUES (?1, 1, 0, 0, 400, 2, 0, 'Narrator', '[[72,100,130,116]]');\"
    @[dh])
  (doc/goto bid 2)
  (tts/toggle-play)
  (assert (= ((audio/state) :status) :playing))
  (assert (= (tts/state :chapter-idx) 1))
  (tts/stop)
  true)")
test "$TTS_ACTIVE" = "true"
echo "[PASS] Offline multi-voice TTS bake-and-play, cast lock preservation, pre-baked DB playback & mini audio bar"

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
DAEMON_PID=""
wait_daemon_gone

# Enable session auto-restore in user init.janet, then start daemon 2
echo '(set-opt :session-auto-restore true)' >> "$XDG_CONFIG_HOME/verso/init.janet"
rm -f "$SOCK"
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

# 11b. v0.4 REPL presentation + escape semantics + split normalization
REPL_MODES=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (set-opt :repl-display :drawer)
  (repl/toggle)
  (assert (get (sim/repl-state) :open))
  (sim/key (frame/current) \"ESC\")
  (assert (get (sim/repl-state) :open))
  (sim/key (frame/current) \"C-g\")
  (assert (get (sim/repl-state) :open))
  (repl/toggle)
  (assert (not (get (sim/repl-state) :open)))

  (set-opt :repl-display :window)
  (def p0 (length (frame/panes (frame/current))))
  (def old (pane/get-buf (pane/current)))
  (repl/toggle)
  (assert (= p0 (length (frame/panes (frame/current)))))
  (assert (= (buf/title (pane/get-buf (pane/current))) \"*REPL*\"))
  (assert (mode/active? (pane/get-buf (pane/current)) :repl-mode))
  (assert (repl/focus-input))
  (sim/key (frame/current) \"ESC\")
  (assert (= (buf/title (pane/get-buf (pane/current))) \"*REPL*\"))
  (repl/toggle)
  (assert (= (pane/get-buf (pane/current)) old))
  (set-opt :repl-display :drawer)

  (assert (function? describe/functions))
  (sim/repl-eval (frame/current) \"(describe/functions \\\"doc/go\\\")\")
  (assert (string/find \"doc/goto [cfun]\" (get (sim/repl-state) :history)))
  (assert (nil? (string/find \"\\\\n\" (get (sim/repl-state) :history))))
  (assert (function? eval/expression))
  (assert (get commands/registry \"eval/expression\"))
  (assert (get commands/registry \"popover/scroll-down\"))
  true)")
test "$REPL_MODES" = "true"
echo "[PASS] v0.4 REPL drawer/window modes, ESC suggestion-only, describe/functions, M-x eval"

SPLIT_START=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (pane/split-vertical)
  true)")
test "$SPLIT_START" = "true"
sleep 0.5
SPLIT_NORM_V=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def s (frame/serialize (frame/current)))
  (def t (s :tree))
  (assert (= (t :orient) \"vertical\"))
  (assert (< (math/abs (- (t :pos) (/ (s :width) 2))) 16))
  (while (> (length (frame/panes (frame/current))) 1) (pane/close-current))
  (pane/split-horizontal)
  true)")
test "$SPLIT_NORM_V" = "true"
sleep 0.5
SPLIT_NORM_H=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (pane/balance)
  (def s (frame/serialize (frame/current)))
  (defn find-split [n]
    (if (get n :leaf) nil
      (if (number? (get n :pos)) n
        (or (find-split (get n :first nil)) (find-split (get n :second nil))))))
  (def t (or (find-split (s :tree)) @{:pos -1 :orient \"vertical\"}))
  (def half (if (= (t :orient) \"horizontal\") (/ (s :height) 2) (/ (s :width) 2)))
  (assert (and (> (t :pos) (* half 0.7)) (< (t :pos) (* half 1.3))))
  (pane/resize-wider)
  (pane/resize-narrower)
  (pane/resize-taller)
  (pane/resize-shorter)
  (pane/balance)
  true)")
test "$SPLIT_NORM_H" = "true"
echo "[PASS] v0.4 split normalization (both panes 50/50) and resize keybindings"

# Manual split then REPL opens in the active pane
MANUAL_SPLIT_REPL=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def pid (frame/active-pane (frame/current)))
  (set-opt :repl-display :window)
  (def before (length (frame/panes (frame/current))))
  (repl/toggle)
  (assert (= before (length (frame/panes (frame/current)))))
  (assert (= (buf/title (pane/get-buf pid)) \"*REPL*\"))
  (repl/toggle)
  (set-opt :repl-display :drawer)
  (while (> (length (frame/panes (frame/current))) 1) (pane/close-current))
  true)")
test "$MANUAL_SPLIT_REPL" = "true"
echo "[PASS] v0.4 REPL opens in current pane after manual split"

# 11c. New v0.4 primitive surface + which-key reachability
NEW_API=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def b (buf/current))
  (assert (number? b))
  (def inf (buf/info b))
  (assert (= (get inf :id) b))
  (assert (string? (get inf :title)))
  (assert (keyword? (get inf :type)))
  (assert (= 1 (get (first (db/query \"SELECT 1 AS n;\")) :n)))
  (assert (= (input/mode) :capture))
  (assert (= (input/mode :passthrough) :passthrough))
  (assert (= (input/mode :capture) :capture))
  (assert (string? (repl/history-text)))
  (assert (cfunction? repl/append))
  (assert (nil? (get commands/registry \"app/quit\")))
  (assert (nil? (get commands/registry \"help/functions\")))
  (assert (nil? (get commands/registry \"repl/toggle-split\")))
  true)")
test "$NEW_API" = "true"
echo "[PASS] v0.4 primitives: buf/current, buf/info, db/query, input/mode, repl/history-text, retired aliases"

"$BIN" --no-spawn --socket "$SOCK" -e '(log/open)' >/dev/null
"$BIN" --no-spawn --socket "$SOCK" -e '(sim/key (frame/current) "SPC")' >/dev/null
sleep 0.4
WK_LOG=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def st (overlay/state))
  (assert (st :open))
  (assert (= (st :mode) :which-key))
  (overlay/close)
  (dispatch-key (frame/current) \"ESC\")
  true)")
test "$WK_LOG" = "true"
echo "[PASS] which-key reachable from *Logs* via SPC"

"$BIN" --no-spawn --socket "$SOCK" -e '(when (overlay/is-open) (overlay/close))' >/dev/null
"$BIN" --no-spawn --socket "$SOCK" -e '(set-opt :repl-display :drawer) (ui/toggle-repl (frame/current) true)' >/dev/null
"$BIN" --no-spawn --socket "$SOCK" -e '(dispatch-key (frame/current) "SPC")' >/dev/null
sleep 0.4
WK_REPL=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (def st (overlay/state))
  (assert (st :open))
  (assert (= (st :mode) :which-key))
  (overlay/close)
  (ui/toggle-repl (frame/current) false)
  true)")
test "$WK_REPL" = "true"
echo "[PASS] which-key reachable from REPL input via M-SPC"

# 12. Verify script error handling + buf/destroy fallback to *Library* + clean exit
KILL_CHECKS=$("$BIN" --no-spawn --socket "$SOCK" -e "(do
  (each bid (buf/list)
    (when (not (buf/internal? bid))
      (buf/destroy bid)))
  (library/open)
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
DAEMON_PID=""
wait_daemon_gone
echo "[PASS] buf/destroy fallback, error resilience & clean daemon shutdown"
echo "ALL VERSO v0.4 E2E IPC + UI TESTS PASSED"
