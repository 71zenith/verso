#!/usr/bin/env bash
# tests/test_policy_keymaps.sh — M3 keymap hierarchy, buffer-local maps, resolver/cache, and help integration.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-keymaps"
UI_IPC_REPORT_NAME="test_policy_keymaps.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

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

assert_alive "final"
exit "$FAILED"
