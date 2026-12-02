#!/usr/bin/env bash
# tests/test_policy_events.sh — M6 C++ hook dispatch, event surface, and buffer close policy tests.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-events"
UI_IPC_REPORT_NAME="test_policy_events.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"

start_daemon
ev '(ipc/open-default)' >/dev/null

check "M6-T1: hook fired before VM init is ignored cleanly" '(do
  (assert (true? (test/hook/pre-init-ignored?)) "pre-init hook should be ignored")
  (> (hook/dispatch-count) 0))'

check "M6-T1: hook/dispatch-count increments by exactly 1 per event" '(do
  (hook/clear :on-m6-t1-count)
  (var hits @[])
  (hook/add :on-m6-t1-count :rec (fn [a b] (array/push hits [a b])))
  (defer (hook/clear :on-m6-t1-count)
    (def c0 (hook/dispatch-count))
    (assert (true? (test/hook/fire :on-m6-t1-count "x" 7)))
    (def c1 (hook/dispatch-count))
    (assert (= (- c1 c0) 1) (string "expected delta 1, got " (- c1 c0)))
    (def b (buf/lifecycle/create :text {:title "m6-t1-cnt"}))
    (def c2 (hook/dispatch-count))
    (assert (= (- c2 c1) 1) (string "expected buffer-create delta 1, got " (- c2 c1)))
    (buf/lifecycle/destroy b)
    (deep= hits @[["x" 7]])))'

check "M6-T1: throwing handler does not abort C++ caller or next handler and fires :on-error once" '(do
  # Ensure lazy *Warnings* buffer is already created before measuring dispatch delta.
  (errors/warnings-buffer-id)
  (hook/clear :on-m6-t1-err)
  (var err-count 0)
  (var second-seen @[])
  (hook/add :on-error :m6-t1-err-cnt (fn [& _] (+= err-count 1)) {:priority 90})
  (hook/add :on-m6-t1-err :first-throws (fn [_x] (error "boom-m6-t1")) {:priority 10})
  (hook/add :on-m6-t1-err :second-runs (fn [x] (array/push second-seen x)) {:priority 20})
  (defer (do
           (hook/clear :on-m6-t1-err)
           (hook/remove :on-error :m6-t1-err-cnt))
    (def c0 (hook/dispatch-count))
    (def res (test/hook/fire :on-m6-t1-err 42))
    (def c1 (hook/dispatch-count))
    (assert (true? res) "C++ caller should return cleanly after isolated handler failure")
    (assert (deep= second-seen @[42]) "second handler should still receive payload")
    (assert (= err-count 1) (string "expected 1 :on-error notification, got " err-count))
    (assert (= (- c1 c0) 1) (string "expected dispatch-count delta 1, got " (- c1 c0)))
    true))'

check "M6-T1: throwing :on-error handler and failing hook/run do not recurse or unwind across C++" '(do
  (hook/clear :on-m6-t1-nested)
  (var err-calls 0)
  (hook/add :on-error :m6-t1-throwing-err
    (fn [& _]
      (+= err-calls 1)
      (error "on-error-nested-boom"))
    {:priority 95})
  (hook/add :on-m6-t1-nested :boom (fn [] (error "outer-hook-boom")))
  (def orig-binding (get (curenv) (quote hook/run)))
  (defer (do
           (put (curenv) (quote hook/run) orig-binding)
           (hook/clear :on-m6-t1-nested)
           (hook/remove :on-error :m6-t1-throwing-err))
    (assert (true? (test/hook/fire :on-m6-t1-nested)))
    (assert (= err-calls 1) (string "expected non-recursive :on-error call count 1, got " err-calls))
    # Also exercise call_hook_global pcall failure when hook/run itself throws
    (put (curenv) (quote hook/run) @{:value (fn [& _] (error "hook-runner-boom"))})
    (def c0 (hook/dispatch-count))
    (def res (test/hook/fire :on-m6-t1-runner-fail 1))
    (def c1 (hook/dispatch-count))
    (assert (false? res) "call_hook_global must return false on runner failure without throwing")
    (assert (= (- c1 c0) 1))
    (assert (= err-calls 2) (string "expected runner failure to report once, got " err-calls))
    true))'
