#!/usr/bin/env bash
# tests/test_policy_hooks.sh — M1-T7 hook/define, remove, enable/disable, clear, describe, :once, :owner & run-until.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-hooks"
UI_IPC_REPORT_NAME="test_policy_hooks.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"

start_daemon
ev '(ipc/open-default)' >/dev/null

SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (pane/layout/close-others p1)
  (def b1 (buf/lifecycle/create :text {:title \"HOOK-B1\" :content \"one\"}))
  (def b2 (buf/lifecycle/create :text {:title \"HOOK-B2\" :content \"two\"}))
  (pane/buffer/set p1 b1)
  (string fid \" \" p1 \" \" b1 \" \" b2))")
SETUP=$(unquote "$SETUP")
read -r FID P1 B1 B2 <<< "$SETUP"
for v in "$FID" "$P1" "$B1" "$B2"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

check "hook/define and hook/describe expose metadata, arg names, and handler descriptors" "(do
  (hook/define :test-custom \"Custom test event\" [:arg-a :arg-b])
  (hook/add :test-custom :h-first (fn [_ _] nil) {:priority 10 :doc \"runs first\"})
  (hook/add :test-custom :h-second (fn [_ _] nil) {:priority 20 :disabled true})
  (def d (hook/describe :test-custom))
  (assert (true? (d :defined?)))
  (assert (= (d :doc) \"Custom test event\"))
  (assert (deep= (d :args) @[:arg-a :arg-b]))
  (assert (= (length (d :handlers)) 2))
  (assert (= (((d :handlers) 0) :id) :h-first))
  (assert (true? (((d :handlers) 1) :disabled)))
  # Verify standard M1 events are documented too
  (def bc (hook/describe :before-command))
  (and (true? (bc :defined?))
       (deep= (bc :args) @[:name :args])))"

check "hook/disable, hook/enable, hook/remove, and hook/clear control execution" "(do
  (hook/clear :test-exec)
  (def log @[])
  (hook/add :test-exec :a (fn [x] (array/push log [:a x])) {:priority 10})
  (hook/add :test-exec :b (fn [x] (array/push log [:b x])) {:priority 20})
  (hook/disable :test-exec :a)
  (hook/run :test-exec 1)
  (assert (deep= log @[[:b 1]]))
  (hook/enable :test-exec :a true)
  (hook/run :test-exec 2)
  (assert (deep= log @[[:b 1] [:a 2] [:b 2]]))
  (assert (hook/remove :test-exec :a))
  (assert (= (length (hook/list :test-exec)) 1))
  (hook/clear :test-exec)
  (empty? (hook/list :test-exec)))"

check ":once handlers remove themselves only after successful execution and errors stay isolated" "(do
  (hook/clear :test-once)
  (def seen @[])
  (var throw-calls 0)
  (hook/add :test-once :throws-once
    (fn [] (+= throw-calls 1) (error \"hook-err\"))
    {:priority 10 :once true})
  (hook/add :test-once :ok-once
    (fn [] (array/push seen :ok))
    {:priority 20 :once true})
  (hook/add :test-once :always
    (fn [] (array/push seen :always))
    {:priority 30})
  (hook/run :test-once)
  # :throws-once threw so it remains; :ok-once succeeded so it was removed; :always ran despite error
  (assert (deep= seen @[:ok :always]))
  (assert (= throw-calls 1))
  (assert (= (length (hook/list :test-once)) 2))
  (hook/run :test-once)
  (assert (= throw-calls 2))
  (assert (deep= seen @[:ok :always :always]))
  (hook/clear :test-once)
  true)"

check "buffer scope + scope-owned (:owner) hooks clean up on scope close and lazy-prune" "(do
  (hook/clear :test-scoped)
  (def hits @[])
  (hook/add :test-scoped :b1-only (fn [_] (array/push hits :b1)) {:buf $B1})
  (hook/add :test-scoped :b2-only (fn [_] (array/push hits :b2)) {:buf $B2})
  (hook/run :test-scoped $B1)
  (assert (deep= hits @[:b1]))

  # :owner scope automatically unregisters on scope/close
  (scope/open :plugin :hook-owner)
  (hook/add :test-scoped :owned (fn [_] (array/push hits :owned)) {:owner :hook-owner :priority 5})
  (hook/run :test-scoped $B1)
  (assert (deep= hits @[:b1 :owned :b1]))
  (scope/close :hook-owner)
  (assert (nil? (find |(= ($ :id) :owned) (hook/list :test-scoped))))

  # Adding with a dead owner is dropped immediately
  (assert (nil? (hook/add :test-scoped :dead-owned (fn [_] nil) {:owner :hook-owner})))

  # Lazy prune fallback: synthesize a manually stale-owner entry and run
  (array/push (hook/table :test-scoped) @{:id :stale :fn (fn [_] (array/push hits :stale)) :buf nil :priority 1 :owner :missing-scope})
  (hook/run :test-scoped $B2)
  (assert (nil? (find |(= ($ :id) :stale) (hook/list :test-scoped))))
  (hook/clear :test-scoped $B1)
  (= (length (hook/list :test-scoped)) 1))"

check "hook/run-until stops on first predicate match and hook/run-until-failure stops on false/error" "(do
  (hook/clear :test-until)
  (def trace @[])
  (hook/add :test-until :u1 (fn [x] (array/push trace :u1) (when (> x 10) :first)) {:priority 10})
  (hook/add :test-until :u2 (fn [_x] (array/push trace :u2) :second) {:priority 20})
  (hook/add :test-until :u3 (fn [_x] (array/push trace :u3) :third) {:priority 30})
  (def r (hook/run-until :test-until identity 15))
  (assert (= r :first))
  (assert (deep= trace @[:u1]))

  (array/clear trace)
  (def r2 (hook/run-until :test-until |(= $ :second) 5))
  (assert (= r2 :second))
  (assert (deep= trace @[:u1 :u2]))

  (hook/clear :test-until-fail)
  (def ftrace @[])
  (hook/add :test-until-fail :f1 (fn [] (array/push ftrace :f1) true) {:priority 10})
  (hook/add :test-until-fail :f2 (fn [] (array/push ftrace :f2) false) {:priority 20})
  (hook/add :test-until-fail :f3 (fn [] (array/push ftrace :f3) true) {:priority 30})
  (assert (false? (hook/run-until-failure :test-until-fail)))
  (assert (deep= ftrace @[:f1 :f2]))
  (hook/remove :test-until-fail :f2)
  (array/clear ftrace)
  (assert (true? (hook/run-until-failure :test-until-fail)))
  (deep= ftrace @[:f1 :f3]))"

assert_alive "final"
exit "$FAILED"
