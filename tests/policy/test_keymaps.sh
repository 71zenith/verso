#!/usr/bin/env bash
# tests/policy/test_keymaps.sh — M3 keymap hierarchy, buffer-local maps, resolver/cache, and help integration.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-keymaps"
UI_IPC_REPORT_NAME="test_keymaps.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../support/ipc_harness.sh"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"

start_daemon
ev '(ipc/open-default)' >/dev/null

SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (pane/layout/close-others p1)
  (def b1 (buf/lifecycle/create :text {:title \"KM-B1\" :content \"alpha\"}))
  (def b2 (buf/lifecycle/create :text {:title \"KM-B2\" :content \"beta\"}))
  (pane/buffer/set p1 b1)
  (def p2 (pane/layout/split p1 :vertical b2))
  (pane/focus/id p1)
  (string fid \" \" p1 \" \" p2 \" \" b1 \" \" b2))")
SETUP=$(unquote "$SETUP")
read -r FID P1 P2 B1 B2 <<< "$SETUP"
for v in "$FID" "$P1" "$P2" "$B1" "$B2"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

# ---------- M3-T1: Core keymaps API ----------

check "M3-T1: define, get, bind, walk, bindings, metadata skipping, and empty-prefix pruning unbind" "(do
  (def km (keymap/define :test/basic {:doc \"Basic test map\" :priority 410}))
  (assert (= km (keymap/get :test/basic)))
  (assert (= km (keymap/get \"test/basic\")))
  (assert (nil? (keymap/get :test/nonexistent)))
  (assert (= (get-in km [:_meta :name]) :test/basic))
  (assert (= (get-in km [:_meta :doc]) \"Basic test map\"))
  (assert (= (get-in km [:_meta :priority]) 410))
  (keymap/bind :test/basic \"j\" \"doc/next-line\")
  (keymap/bind :test/basic \"g g\" \"doc/first-page\")
  (keymap/bind :test/basic [\"C-x\" \"C-f\"] \"find-file\")
  (keymap/bind :test/basic [\"C-x\" \"b\"] \"switch-buf\")
  (keymap/bind :test/basic :any (fn [_ _] false))
  # Metadata keys (: and _ prefixed strings, keywords) are ignored as bindings
  (put km \"_internal\" \"ignore-me\")
  (put km \":tag\" \"ignore-me-too\")
  (put km :_label \"Basic\")
  (def walked @{})
  (keymap/walk :test/basic (fn [seq act] (put walked seq act)))
  (assert (= (get walked \"j\") \"doc/next-line\"))
  (assert (= (get walked \"g g\") \"doc/first-page\"))
  (assert (= (get walked \"C-x C-f\") \"find-file\"))
  (assert (= (get walked \"C-x b\") \"switch-buf\"))
  (assert (nil? (get walked \"_internal\")))
  (assert (nil? (get walked \":tag\")))
  (assert (nil? (get walked \":any\")))
  (def bs (keymap/bindings :test/basic))
  (assert (= (length bs) 4))
  (assert (deep= (map |($ :key) bs) @[\"C-x C-f\" \"C-x b\" \"g g\" \"j\"]))
  (assert (deep= (get-in bs [0 :path]) [\"C-x\" \"C-f\"]))
  # Unbind one leaf in multi-entry prefix: sibling survives
  (assert (true? (keymap/unbind :test/basic \"C-x b\")))
  (assert (false? (keymap/unbind :test/basic \"C-x b\")))
  (assert (table? (get km \"C-x\")))
  (assert (= (get-in km [\"C-x\" \"C-f\"]) \"find-file\"))
  # Unbind last leaf under prefix prunes intermediate prefix tables (even if metadata present)
  (put (get km \"C-x\") :_label \"Ctrl-X\")
  (assert (true? (keymap/unbind :test/basic [\"C-x\" \"C-f\"])))
  (assert (nil? (get km \"C-x\")))
  (assert (true? (keymap/unbind :test/basic \"g g\")))
  (assert (nil? (get km \"g\")))
  true)"

check "M3-T1: inheritance parent chains, opts table, cycle rejection, and inherit toggle" "(do
  (def p (keymap/define :test/parent {:bindings {\"a\" \"parent-a\" \"b\" \"parent-b\" \"x y\" \"parent-xy\"}}))
  (def c (keymap/define :test/child {:parent :test/parent :bindings {\"a\" \"child-a\" \"c\" \"child-c\"}}))
  (assert (= (keymap/parent :test/child) p))
  (def all-bs (keymap/bindings :test/child))
  (def by-key @{})
  (each e all-bs (put by-key (e :key) e))
  (assert (= (length all-bs) 4))
  (assert (= (get-in by-key [\"a\" :action]) \"child-a\"))
  (assert (= (get-in by-key [\"a\" :source]) \"test/child\"))
  (assert (= (get-in by-key [\"b\" :action]) \"parent-b\"))
  (assert (= (get-in by-key [\"b\" :source]) \"test/parent\"))
  (def own-bs (keymap/bindings :test/child false))
  (assert (= (length own-bs) 2))
  # Cycle detection raises :keymaps error and leaves existing parent intact
  (var err-caught false)
  (try (keymap/set-parent :test/parent :test/child)
    ([e _] (set err-caught (= (get e :category) :keymaps))))
  (assert err-caught)
  (var self-cyc false)
  (try (keymap/set-parent :test/child :test/child)
    ([e _] (set self-cyc (= (get e :category) :keymaps))))
  (assert self-cyc)
  (var bad-parent false)
  (try (keymap/define :test/bad {:parent :test/missing-parent})
    ([e _] (set bad-parent (= (get e :category) :keymaps))))
  (assert bad-parent)
  (assert (nil? (keymap/get :test/bad)))
  # Detach parent clears inherited entries
  (keymap/set-parent :test/child nil)
  (assert (nil? (keymap/parent :test/child)))
  (assert (= (length (keymap/bindings :test/child)) 2))
  true)"

check "M3-T1: keymap/children descends by exact prefix, skips metadata and :any, respects scalar override" "(do
  (def p (keymap/define :test/ch-parent))
  (keymap/bind p \"SPC f f\" \"find-file\")
  (keymap/bind p \"SPC f r\" \"recent-files\")
  (keymap/bind p \"q a\" \"parent-qa\")
  (def c (keymap/define :test/ch-child :test/ch-parent))
  (keymap/bind c :any (fn [_ _] :catch-all))
  (keymap/bind c \"SPC f s\" \"save-buf\")
  (keymap/bind c \"SPC w\" @{\"v\" \"split-v\" :_label \"Window\"})
  # Override 'q' in child as scalar command -> shadows parent's 'q a' prefix
  (keymap/bind c \"q\" \"quit\")
  (put (get (keymap/get c) \"SPC\") :_label \"Leader\")
  (def top (keymap/children c))
  (assert (deep= (map |($ :hint) top) @[\"SPC\" \"q\"]))
  (assert (true? (get-in top [0 :group])))
  (def spc-children (keymap/children c \"SPC\"))
  (assert (deep= (map |($ :hint) spc-children) @[\"f\" \"w\"]))
  (assert (= (get-in spc-children [1 :title]) \"Window\"))
  (def f-children (keymap/children c \"SPC f\"))
  (assert (deep= (map |($ :hint) f-children) @[\"f\" \"r\" \"s\"]))
  # Parent's 'q' prefix children must NOT leak when child bound 'q' as scalar
  (assert (deep= (keymap/children c \"q\") @[]))
  true)"

# ---------- M3-T2: Local, global, overlay maps & invalidation wiring ----------

check "M3-T2: global and overlay accessors wrap modes/global-map and modes/overlay-map" "(do
  (assert (= (keymap/global) modes/global-map))
  (assert (= (keymap/overlay) modes/overlay-map))
  (assert (= (keymap/get :global) modes/global-map))
  (assert (= (keymap/get :overlay) modes/overlay-map))
  (assert (= (get-in modes/global-map [:_meta :name]) :global))
  (assert (= (get-in modes/overlay-map [:_meta :name]) :overlay))
  true)"

check "M3-T2: buffer-local keymaps are isolated, invalidated per-buffer, and bind-global bumps global-version" "(do
  (keymap/clear-local $B1)
  (keymap/clear-local $B2)
  (assert (false? (keymap/local? $B1)))
  (assert (false? (keymap/local? $B2)))
  (def gv0 keymaps/global-version)
  (def bv1-0 (get keymaps/buffer-versions $B1 0))
  (def bv2-0 (get keymaps/buffer-versions $B2 0))
  # Calling bind-local creates local map and bumps only $B1 version
  (keymap/bind-local $B1 \"z a\" \"local-action-1\")
  (assert (true? (keymap/local? $B1)))
  (assert (false? (keymap/local? $B2)))
  (assert (= keymaps/global-version gv0))
  (assert (> (get keymaps/buffer-versions $B1 0) bv1-0))
  (assert (= (get keymaps/buffer-versions $B2 0) bv2-0))
  (assert (= (get-in (keymap/local $B1) [\"z\" \"a\"]) \"local-action-1\"))
  (assert (nil? (get keymaps/locals $B2)))
  (assert (= (get keymaps/buffer-versions $B2 0) bv2-0))
  # Calling (keymap/local $B2) creates on demand and bumps only $B2 version
  (def lm2 (keymap/local $B2))
  (assert (true? (keymap/local? $B2)))
  (assert (nil? (get-in lm2 [\"z\" \"a\"])))
  (def bv2-1 (get keymaps/buffer-versions $B2 0))
  (assert (> bv2-1 bv2-0))
  # Unbind-local prunes empty prefix and bumps $B1 version
  (def bv1-1 (get keymaps/buffer-versions $B1 0))
  (assert (true? (keymap/unbind-local $B1 \"z a\")))
  (assert (false? (keymap/unbind-local $B1 \"z a\")))
  (assert (nil? (get (keymap/local $B1) \"z\")))
  (assert (> (get keymaps/buffer-versions $B1 0) bv1-1))
  # bind-global bumps global-version without changing $B2 version
  (defer (keymap/unbind (keymap/global) \"F12\")
    (bind-global \"F12\" \"nop\")
    (assert (> keymaps/global-version gv0))
    (assert (= (get keymaps/buffer-versions $B2 0) bv2-1)))
  (assert (true? (keymap/clear-local $B1)))
  (assert (true? (keymap/clear-local $B2)))
  (assert (false? (keymap/clear-local $B1)))
  (assert (false? (keymap/local? $B1)))
  (assert (false? (keymap/local? $B2)))
  true)"

check "M3-T2: buffer close cleans up keymaps/locals and buffer-versions via scope close" "(do
  (def tb (buf/lifecycle/create :text {:title \"KM-TMP-LOCAL\" :content \"tmp\"}))
  (keymap/bind-local tb \"x\" \"tmp-cmd\")
  (assert (true? (keymap/local? tb)))
  (assert (not (nil? (get keymaps/locals tb))))
  (assert (not (nil? (get keymaps/buffer-versions tb))))
  (buf/lifecycle/destroy tb)
  (assert (false? (keymap/local? tb)))
  (assert (nil? (get keymaps/locals tb)))
  (assert (nil? (get keymaps/buffer-versions tb)))
  true)"

# ---------- M3-T3: Resolver, precedence, versioned cache, and input integration ----------

check "M3-T3: full precedence overlay > local > modes(+parents) > keymap-parent > global and ctx-bid" "(do
  (def kp (keymap/define :test/mode-km-parent {:bindings {\"k\" \"km-parent-k\" \"m\" \"km-parent-m\"}}))
  (defmode :test/res-base
    {:priority 300
     :keymap @{\"k\" \"base-mode-k\" \"p\" \"base-mode-p\"}})
  (define-derived-mode :test/res-child :test/res-base
    \"Derived resolution test mode\"
    {:priority 450
     :keymap @{\"c\" \"child-mode-c\"}})
  (defmode :test/res-hi
    {:priority 600
     :keymap @{\"k\" \"hi-mode-k\" \"h\" \"hi-mode-h\"}})
  (keymap/set-parent (get-in modes/registry [:test/res-child :keymap]) kp)

  (keymap/clear-local $B1)
  (bind-global \"F12\" \"global-f12\")
  (bind-global \"F11\" \"global-f11\")
  (defer (do
           (keymap/unbind (keymap/overlay) \"k\")
           (keymap/unbind (keymap/global) \"F12\")
           (keymap/unbind (keymap/global) \"F11\")
           (keymap/clear-local $B1)
           (when (mode/active? $B1 :test/res-child) (mode/disable $B1 :test/res-child))
           (when (mode/active? $B1 :test/res-hi) (mode/disable $B1 :test/res-hi)))
    (mode/enable $B1 :test/res-child)
    (mode/enable $B1 :test/res-hi)
    # mode resolution alone picks hi-mode over child-mode; child-mode inherits base-mode + keymap parent
    (assert (= (get (keymaps/resolve-modes $B1 [\"k\"]) :action) \"hi-mode-k\"))
    (assert (= (get (keymaps/resolve-modes $B1 [\"m\"]) :action) \"km-parent-m\"))
    (assert (= (get (keymaps/resolve-modes $B1 [\"p\"]) :action) \"base-mode-p\"))
    # local overrides modes; overlay overrides local
    (keymap/bind-local $B1 \"k\" \"local-k\")
    (assert (= (get (keymaps/resolve {:buf $B1} [\"k\"]) :action) \"local-k\"))
    (assert (= (get (keymaps/resolve {:buf $B1} [\"k\"]) :source) \"local\"))
    (keymap/bind (keymap/overlay) \"k\" \"overlay-k\")
    (assert (= (get (keymaps/resolve {:buf $B1} [\"k\"]) :action) \"overlay-k\"))
    (assert (= (get (keymaps/resolve {:buf $B1} [\"k\"]) :source) \"overlay\"))
    # removing overlay falls back to local; removing local falls back to hi-mode; disabling hi-mode falls back to child-mode (base-mode) and keymap parent ('m')
    (keymap/unbind (keymap/overlay) \"k\")
    (assert (= (get (keymaps/resolve {:buf $B1} [\"k\"]) :action) \"local-k\"))
    (keymap/unbind-local $B1 \"k\")
    (assert (= (get (keymaps/resolve {:buf $B1} [\"k\"]) :action) \"hi-mode-k\"))
    (mode/disable $B1 :test/res-hi)
    (assert (= (get (keymaps/resolve {:buf $B1} [\"k\"]) :action) \"base-mode-k\"))
    (assert (= (get (keymaps/resolve {:buf $B1} [\"m\"]) :action) \"km-parent-m\"))
    # global fallback and explicit {:buf nil} ignoring (context/buffer)
    (assert (= (keymaps/resolve-action {:buf $B1} [\"F12\"]) \"global-f12\"))
    (assert (= (get (keymaps/resolve {:buf $B1} [\"F12\"]) :source) \"global\"))
    (assert (nil? (keymaps/resolve-action {:buf nil} [\"c\"])))
    (assert (= (keymaps/resolve-action nil [\"c\"]) \"child-mode-c\"))
    (assert (= (keymaps/resolve-action {:pane $P1} [\"c\"]) \"child-mode-c\"))
    (assert (= (keymaps/resolve-action $B1 [\"c\"]) \"child-mode-c\"))
    # disabling child-mode stops routing 'k' through test/res-child and leaves 'c' unbound
    (mode/disable $B1 :test/res-child)
    (assert (nil? (keymaps/resolve-action {:buf $B1} [\"c\"])))
    (assert (not= (get (or (keymaps/resolve {:buf $B1} [\"k\"]) @{}) :source) \"test/res-child\")))
  true)"

check "M3-T3: prefix tables bypass cache, :any fallback works at leaf and parent, and cache invalidates/evicts cleanly" "(do
  (keymap/clear-local $B1)
  (def pkm (keymap/define :test/any-parent))
  (keymap/bind pkm \"z\" @{\"q\" \"parent-zq\"})
  (keymap/bind pkm :any (fn [_ _] :parent-any))
  (defmode :test/any-mode
    {:priority 520
     :keymap @{\"p\" @{\"1\" \"leaf-p1\"}}})
  (keymap/set-parent (get-in modes/registry [:test/any-mode :keymap]) pkm)
  (keymap/bind-local $B1 \"p 2\" \"local-p2\")
  (keymap/bind-local $B1 \"z\" \"local-scalar-z\")
  (defer (do
           (keymap/clear-local $B1)
           (when (mode/active? $B1 :test/any-mode) (mode/disable $B1 :test/any-mode)))
    (mode/enable $B1 :test/any-mode)
    (keymaps/invalidate)
    (def sz0 ((keymaps/stats) :size))
    # Prefix resolution returns table but does NOT enter cache
    (def p-res (keymaps/resolve {:buf $B1} [\"p\"]))
    (assert (table? (p-res :action)))
    (assert (= ((keymaps/stats) :size) sz0))
    # keymaps/children merges local + mode across 'p', and stops on scalar local 'z'
    (def p-ch (keymaps/children {:buf $B1} \"p\"))
    (assert (deep= (map |($ :hint) p-ch) @[\"1\" \"2\"]))
    (assert (deep= (keymaps/children {:buf $B1} \"z\") @[]))
    # :any on parent catches unknown key for mode
    (def any-r (keymaps/resolve {:buf $B1} [\"unknown-key\"]))
    (assert (= (any-r :source) \"test/any-mode\"))
    (assert (= ((any-r :action) 1 \"unknown-key\") :parent-any))
    # Leaf hit populates cache; subsequent lookup hits cache
    (def h0 ((keymaps/stats) :hits))
    (assert (= (keymaps/resolve-action {:buf $B1} [\"p\" \"2\"]) \"local-p2\"))
    (assert (= (keymaps/resolve-action {:buf $B1} [\"p\" \"2\"]) \"local-p2\"))
    (assert (> ((keymaps/stats) :hits) h0))
    # Updating local binding invalidates immediately
    (keymap/bind-local $B1 \"p 2\" \"local-p2-v2\")
    (assert (= (keymaps/resolve-action {:buf $B1} [\"p\" \"2\"]) \"local-p2-v2\"))
    # Mode enable/disable invalidates buffer cache cleanly
    (def miss-r (keymaps/resolve-action {:buf $B1} [\"p\" \"1\"]))
    (assert (= miss-r \"leaf-p1\"))
    (mode/disable $B1 :test/any-mode)
    (assert (nil? (keymaps/resolve-action {:buf $B1} [\"p\" \"1\"])))
    # Eviction caps cache size at keymaps/cache-limit
    (keymaps/invalidate)
    (for i 0 (+ keymaps/cache-limit 60)
      (keymaps/resolve-action {:buf $B1} [(string \"perf-miss-\" i)]))
    (def st (keymaps/stats))
    (assert (<= (st :size) keymaps/cache-limit))
    (assert (>= (st :evictions) 60)))
  true)"

check "M3-T3: input/handle dispatches local/mode/global through keymaps/resolve-action and 10k cached lookup benchmark passes" "(do
  (keymap/clear-local $B1)
  (var ran-local 0)
  (keymap/bind-local $B1 \"j\" (fn [_ _] (+= ran-local 1) true))
  (defer (keymap/clear-local $B1)
    (def res (input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key \"j\" :capture? false :overlay? false :overlay-mode nil}))
    (assert (true? (get res :consumed)))
    (assert (= ran-local 1))
    # Benchmark 10,000 cached key resolutions
    (keymaps/resolve-action {:buf $B1} [\"j\"])
    (def hits-before ((keymaps/stats) :hits))
    (def t0 (os/clock :monotonic))
    (for _ 0 10000
      (keymaps/resolve-action {:buf $B1} [\"j\"]))
    (def dt (- (os/clock :monotonic) t0))
    (def hits-after ((keymaps/stats) :hits))
    (assert (>= (- hits-after hits-before) 10000))
    (assert (< dt 1.0)))
  true)"

# ---------- M3-T4: Reverse lookup, describe, conflicts, and help integration ----------

check "M3-T4: keymap/binding, keymap/where-is (including shadowed), keymap/conflicts, and keymap/describe" "(do
  (defmode :test/m3t4-mode
    {:priority 550
     :keymap @{\"y\" \"test/shared-cmd\"
               \"F11\" \"test/same-cmd\"
               \"F10\" \"test/mode-f10\"}})
  (bind-global \"F12\" \"test/shared-cmd\")
  (bind-global \"F11\" \"test/same-cmd\")
  (bind-global \"F10\" \"test/global-f10\")
  (keymap/clear-local $B1)
  (defer (do
           (keymap/unbind (keymap/global) \"F12\")
           (keymap/unbind (keymap/global) \"F11\")
           (keymap/unbind (keymap/global) \"F10\")
           (keymap/clear-local $B1)
           (when (mode/active? $B1 :test/m3t4-mode) (mode/disable $B1 :test/m3t4-mode)))
    (mode/enable $B1 :test/m3t4-mode)
    # Local shadows global F12 with a different command, and binds custom key F9
    (keymap/bind-local $B1 \"F12\" \"test/override-cmd\")
    (keymap/bind-local $B1 \"F9\" \"test/shared-cmd\")
    # keymap/binding exposes full precedence chain
    (def kb (keymap/binding {:buf $B1} [\"F12\"]))
    (assert (= (kb :action) \"test/override-cmd\"))
    (assert (= (kb :source) \"local\"))
    (assert (= (length (kb :chain)) 2))
    # keymap/where-is finds local (F9), mode (y), and shadowed global (F12)
    (def wh (keymap/where-is \"test/shared-cmd\" $B1))
    (assert (deep= (map |($ :key) wh) @[\"F12\" \"F9\" \"y\"]))
    (def f12-hit (find |(= ($ :key) \"F12\") wh))
    (def f9-hit (find |(= ($ :key) \"F9\") wh))
    (def y-hit (find |(= ($ :key) \"y\") wh))
    (assert (true? (f12-hit :shadowed?)))
    (assert (= (f12-hit :shadowed-by) \"local\"))
    (assert (false? (f9-hit :shadowed?)))
    (assert (false? (y-hit :shadowed?)))
    # keymap/conflicts flags F12 and F10 (differing actions) but NOT F11 (same command name)
    (def cs (keymap/conflicts $B1))
    (def cf12 (find |(= ($ :key) \"F12\") cs))
    (def cf10 (find |(= ($ :key) \"F10\") cs))
    (def cf11 (find |(= ($ :key) \"F11\") cs))
    (assert (not (nil? cf12)))
    (assert (= (get-in cf12 [:winner :source]) \"local\"))
    (assert (not (nil? cf10)))
    (assert (= (get-in cf10 [:winner :source]) \"test/m3t4-mode\"))
    (assert (nil? cf11))
    # keymap/describe formats parented, named, mode, and unknown keymaps deterministically
    (def dp (keymap/define :test/desc-parent {:bindings {\"a\" \"cmd-a\"}}))
    (def dc (keymap/define :test/desc-child {:parent dp :bindings {\"b\" \"cmd-b\"}}))
    (def dtxt (keymap/describe :test/desc-child))
    (assert (= dtxt (keymap/describe dc)))
    (assert (not (nil? (string/find \"=== Keymap: test/desc-child ===\" dtxt))))
    (assert (not (nil? (string/find \"Parent: test/desc-parent\" dtxt))))
    (assert (not (nil? (string/find \"  a -> cmd-a\" dtxt))))
    (assert (not (nil? (string/find \"  b -> cmd-b\" dtxt))))
    (assert (not (nil? (string/find \"=== Unknown keymap: test/no-such-map ===\" (keymap/describe :test/no-such-map)))))
    (assert (not (nil? (string/find \"  y -> test/shared-cmd\" (keymap/describe :test/m3t4-mode))))))
  true)"

check "M3-T4: help.janet where-is, describe/keymap, and describe/key use keymaps module" "(do
  (defcmd test/m3t4-help-cmd \"Help keymap integration test cmd\" [] nil)
  (bind-global \"F12\" \"test/m3t4-help-cmd\")
  (keymap/bind-local $B1 \"F12\" \"doc/next-page\")
  (pane/focus/id $P1)
  (pane/buffer/set $P1 $B1)
  (defer (do
           (keymap/unbind (keymap/global) \"F12\")
           (keymap/clear-local $B1)
           (pane/buffer/set $P1 $B1))
    (def w (where-is \"test/m3t4-help-cmd\"))
    (assert (not (nil? (string/find \"shadowed by local\" w))))
    (def dkey (describe/key \"F12\"))
    (assert (not (nil? (string/find \"Winner Source: local\" dkey))))
    (assert (not (nil? (string/find \"test/m3t4-help-cmd\" dkey))))
    (def dk-global (describe/keymap \"global\"))
    (assert (not (nil? (string/find \"=== Keymap: global ===\" dk-global))))
    (assert (not (nil? (string/find \"C-h f -> [[cmd:describe/function]]\" dk-global)))))
  true)"

# ---------- M3-T5: Shim removal, hygiene, and live input dispatch checks ----------

check "M3-T5: modes/sorted-active shim is removed and runtime/input + runtime/modes hygiene holds" "(do
  (assert (nil? (get (curenv) (quote modes/sorted-active))))
  (def input-src (slurp \"runtime/core/input.janet\"))
  (assert (nil? (string/find \"lookup-in-map\" input-src)))
  (assert (nil? (string/find \"lookup-in-mode\" input-src)))
  (assert (nil? (string/find \"visual-keymap-source\" input-src)))
  (assert (nil? (string/find \"resolve-binding-with-source\" input-src)))
  (assert (nil? (string/find \"modes/sorted-active\" input-src)))
  (def modes-src (slurp \"runtime/core/modes.janet\"))
  (assert (nil? (string/find \"modes/sorted-active\" modes-src)))
  (assert (nil? (string/find \"(import core/keymaps\" modes-src)))
  true)"

check "M3-T5: C-h k, SPC leader, insert mode, and :any-guarded visual-style mode dispatch cleanly" "(do
  (pane/focus/id $P1)
  (pane/buffer/set $P1 $B1)
  (defer (do
           (set modes/describe-key-active false)
           (array/clear modes/describe-prefix-keys)
           (when (overlay/state/open?) (overlay/session/close))
           (when (mode/active? $B1 :insert-mode) (mode/disable $B1 :insert-mode))
           (when (mode/active? $B1 :test/vis-guard) (mode/disable $B1 :test/vis-guard))
           (input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key \"ESC\" :capture? false :overlay? false :overlay-mode nil}))
    (defn send-key [k]
      (input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key k :capture? false :overlay? false :overlay-mode nil}))
    # 1. C-h k describe-key flow
    (assert (true? (get (send-key \"C-h\") :consumed)))
    (assert (true? (get (send-key \"k\") :consumed)))
    (assert (true? modes/describe-key-active))
    (assert (true? (get (send-key \"F11\") :consumed)))
    (assert (false? modes/describe-key-active))
    # 2. SPC leader prefix + keymap children hints
    (def spc-hints (keymaps/children {:buf $B1} \"SPC\"))
    (assert (> (length spc-hints) 0))
    (assert (true? (get (send-key \"SPC\") :consumed)))
    (assert (deep= input/pending-prefix-keys @[\"SPC\"]))
    (assert (true? (get (send-key \"ESC\") :consumed)))
    (assert (empty? input/pending-prefix-keys))
    # 3. :insert-mode text insertion
    (mode/enable $B1 :insert-mode)
    (def ins-r (send-key \"a\"))
    (assert (true? (get ins-r :consumed)))
    (assert (= (get ins-r :insert) \"a\"))
    (mode/disable $B1 :insert-mode)
    # 4. High-priority :any-guarded mode blocks lower-mode leakage without special cases
    (var vis-ran 0)
    (defmode :test/vis-guard
      {:priority 800
       :keymap @{\"j\" (fn [_ _] (+= vis-ran 1) true)
                 :any (fn [_ _] false)}})
    (var low-ran 0)
    (defmode :test/low-under
      {:priority 300
       :keymap @{\"x\" (fn [_ _] (+= low-ran 1) true)}})
    (defer (do
             (when (mode/active? $B1 :test/low-under) (mode/disable $B1 :test/low-under))
             (when (mode/active? $B1 :test/vis-guard) (mode/disable $B1 :test/vis-guard)))
      (mode/enable $B1 :test/low-under)
      (mode/enable $B1 :test/vis-guard)
      (assert (true? (get (send-key \"j\") :consumed)))
      (assert (= vis-ran 1))
      (def x-res (send-key \"x\"))
      (assert (false? (get x-res :consumed)))
      (assert (true? (get x-res :forward)))
      (assert (= low-ran 0))))
  true)"

assert_alive "final"
exit "$FAILED"
