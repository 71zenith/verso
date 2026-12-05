#!/usr/bin/env bash
# tests/policy/test_context.sh — M1-T1 dynamic context tests (runtime/core/context.janet).
# shellcheck disable=SC2034
UI_IPC_TAG="policy-context"
UI_IPC_REPORT_NAME="test_context.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../support/ipc_harness.sh"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"

start_daemon
ev '(ipc/open-default)' >/dev/null

SETUP=$(ev '(do
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (pane/layout/close-others p1)
  (def b1 (buf/lifecycle/create :text {:title "CTX-B1" :content "one"}))
  (def b2 (buf/lifecycle/create :text {:title "CTX-B2" :content "two"}))
  (def b3 (buf/lifecycle/create :text {:title "CTX-B3" :content "three"}))
  (pane/buffer/set p1 b1)
  (def p2 (pane/layout/split p1 :vertical b2))
  (pane/focus/id p1)
  (string fid " " p1 " " p2 " " b1 " " b2 " " b3))')
SETUP=$(unquote "$SETUP")
read -r FID P1 P2 B1 B2 B3 <<< "$SETUP"
for v in "$FID" "$P1" "$P2" "$B1" "$B2" "$B3"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

check "IPC/eval with no dynamic context derives focused frame/pane/buffer/view" "(do
  (and (= (context/frame) $FID)
       (= (context/pane) $P1)
       (= (context/buffer) $B1)
       (= (context/view) :text)
       (nil? (context/command))))"

check "derived context tracks focus changes with no cross-turn caching" "(do
  (pane/focus/id $P2)
  (def c2 [(context/pane) (context/buffer)])
  (pane/focus/id $P1)
  (def c1 [(context/pane) (context/buffer)])
  (and (= c2 [$P2 $B2])
       (= c1 [$P1 $B1])))"

check "with-context overrides buffer and restores outer context" "(do
  (def inner (with-context {:buf $B2} [(context/buffer) (context/frame) (context/pane) (context/view)]))
  (and (= (inner 0) $B2)
       (nil? (inner 1))
       (nil? (inner 2))
       (= (inner 3) :text)
       (= (context/buffer) $B1)
       (= (context/pane) $P1)))"

check "nested with-context preserves location on command-only bind and drops stale location on buf override" "(do
  (with-context {:frame $FID :pane $P1 :buf $B1}
    (def cmd-ctx (with-context {:command \"doc/next-page\"}
                   [(context/command) (context/buffer) (context/pane) (context/frame)]))
    (def buf-ctx (with-context {:buf $B3}
                   [(context/command) (context/buffer) (context/pane) (context/frame) (context/view)]))
    (and (= cmd-ctx [\"doc/next-page\" $B1 $P1 $FID])
         (= buf-ctx [nil $B3 nil nil :text]))))"

check "context/with-buffer derives frame/pane for attached buffer and clears them for detached buffer" "(do
  (def attached (context/with-buffer $B2
                  [(context/frame) (context/pane) (context/buffer) (context/view)]))
  (def detached (context/with-buffer $B3
                  [(context/frame) (context/pane) (context/buffer) (context/view)]))
  (and (= attached [$FID $P2 $B2 :text])
       (= detached [nil nil $B3 :text])))"

check "hook/run binds context from buffer arg and table :buf arg" "(do
  (var seen-arg nil)
  (var seen-tbl nil)
  (hook/add :test-ctx-hook :ctx-probe
    (fn [arg]
      (if (number? arg)
        (set seen-arg [(context/buffer) (context/pane) (context/frame)])
        (set seen-tbl [(context/buffer) (context/pane)]))))
  (hook/run :test-ctx-hook $B2)
  (hook/run :test-ctx-hook {:buf $B2})
  (put hook/table :test-ctx-hook nil)
  (and (= seen-arg [$B2 $P2 $FID])
       (= seen-tbl [$B2 $P2])
       (= (context/buffer) $B1)))"

check "hook/run-filter binds context and numeric 2nd arg in :on-opt-change is ignored" "(do
  (var filter-buf nil)
  (var opt-buf nil)
  (hook/add :test-ctx-filter :ctx-f
    (fn [acc _x] (set filter-buf (context/buffer)) (+ acc 1)))
  (hook/add :on-opt-change :ctx-opt-probe
    (fn [_k _v] (set opt-buf (context/buffer))))
  (def out (hook/run-filter :test-ctx-filter 10 {:buf $B2}))
  (hook/run :on-opt-change :ui/chrome/padding-scale 1)
  (put hook/table :test-ctx-filter nil)
  (put hook/table :on-opt-change (filter |(not= ($ :id) :ctx-opt-probe) (or (get hook/table :on-opt-change) @[])))
  (and (= out 11)
       (= filter-buf $B2)
       (= opt-buf $B1)))"

check "input/handle binds both :verso/context and compat shim :input/ctx" "(do
  (var seen-ctx nil)
  (var seen-shim nil)
  (defmode :test-ctx-mode
    {:keymap @{\"z\" (fn [_cnt _k]
                       (set seen-ctx [(context/buffer) (context/pane) (context/frame) (context/view)])
                       (set seen-shim [(get (dyn :input/ctx) :buf) (get (dyn :input/ctx) :key)])
                       true)}})
  (mode/enable $B2 :test-ctx-mode)
  (defer (do
           (mode/disable $B2 :test-ctx-mode)
           (put modes/registry :test-ctx-mode nil))
    (def res (input/handle {:frame $FID :pane $P2 :buf $B2 :view :text :key \"z\" :capture? true}))
    (and (true? (res :consumed))
         (= seen-ctx [$B2 $P2 $FID :text])
         (= seen-shim [$B2 \"z\"]))))"

check "with-context restores on throw, context/bind validates, assert-main-thread succeeds" "(do
  (try
    (with-context {:buf $B2}
      (assert (= (context/buffer) $B2))
      (error \"boom\"))
    ([_ _] nil))
  (def bad-type (try (do (context/bind 123) false) ([_ _] true)))
  (and (= (context/buffer) $B1)
       bad-type
       (true? (context/assert-main-thread))))"

assert_alive "final"
exit "$FAILED"
