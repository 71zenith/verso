#!/usr/bin/env bash
# tests/test_policy_scope.sh — M1-T3 resource scopes, lifecycle cleanup, and context snapshots.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-scope"
UI_IPC_REPORT_NAME="test_policy_scope.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"

start_daemon
ev '(ipc/open-default)' >/dev/null

SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (pane/layout/close-others p1)
  (def a (buf/lifecycle/create :text {:title \"SCOPE-A\" :content \"alpha\"}))
  (def b (buf/lifecycle/create :text {:title \"SCOPE-B\" :content \"beta\"}))
  (pane/buffer/set p1 a)
  (string fid \" \" p1 \" \" a \" \" b))")
SETUP=$(unquote "$SETUP")
read -r FID P1 A B <<< "$SETUP"
for v in "$FID" "$P1" "$A" "$B"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

check "buffer creation opens scope and closing buffer cancels timers without running fired callbacks" "(do
  (var timer-ran false)
  (def tb (buf/lifecycle/create :text {:title \"SCOPE-TMR\" :content \"tmp\"}))
  (assert (scope/alive? tb))
  (def tid (scope/timer tb 400 (fn [] (set timer-ran true))))
  (assert (number? tid))
  (assert (= (length (scope/list tb)) 1))
  (buf/lifecycle/destroy tb)
  (assert (not (scope/alive? tb)))
  # sys/timer/cancel returns false because scope/close already cancelled tid
  (assert (false? (sys/timer/cancel tid)))
  (assert (false? timer-ran))
  true)"

check "scope/on-close runs in deterministic priority/order before LIFO resource release" "(do
  (def trace @[])
  (scope/open :plugin :test-order)
  (scope/on-close :test-order (fn [_] (array/push trace :on-close-20-a)) 20)
  (scope/on-close :test-order (fn [_] (array/push trace :on-close-50)) 50)
  (scope/on-close :test-order (fn [_] (array/push trace :on-close-20-b)) 20)
  (scope/register :test-order :custom :res-1 (fn [h] (array/push trace [:res h])))
  (scope/register :test-order :custom :res-2 (fn [h] (array/push trace [:res h])))
  (scope/close :test-order)
  (assert (not (scope/alive? :test-order)))
  (deep= trace @[:on-close-20-a :on-close-20-b :on-close-50 [:res :res-2] [:res :res-1]]))"

check "parent-child frame -> pane -> buffer scopes close deterministically leaf-first" "(do
  (def trace @[])
  (scope/open :frame :f-test)
  (scope/open :pane :p-test :f-test)
  (scope/open :buffer :b-test :p-test)
  (scope/on-close :f-test (fn [_] (array/push trace :frame)))
  (scope/on-close :p-test (fn [_] (array/push trace :pane)))
  (scope/on-close :b-test (fn [_] (array/push trace :buffer)))
  (scope/close :f-test)
  (assert (and (not (scope/alive? :f-test))
               (not (scope/alive? :p-test))
               (not (scope/alive? :b-test))))
  (deep= trace @[:buffer :pane :frame]))"

check "real frame/window/close closes child pane scopes automatically" "(do
  (def f2 (frame/window/new {:title \"SCOPE-F2\" :buf $B}))
  (def p2 (frame/focus/pane f2))
  (def p3 (pane/layout/split p2 :vertical $B))
  (assert (and (scope/alive? f2) (scope/alive? p2) (scope/alive? p3)))
  (frame/window/close f2)
  true)"
wait_ipc_true "real frame/window/close cleans up frame and child pane scopes" "(do
  (def scopes (scope/list))
  (var frame-cnt 0)
  (each s scopes (when (= (s :kind) :frame) (+= frame-cnt 1)))
  (and (= (length (frame/window/list)) 1)
       (= frame-cnt 1)))"

check "scope/with opens and closes scope even when body throws" "(do
  (var released false)
  (def threw
    (try
      (scope/with :plugin :with-err
        (scope/register :with-err :custom :h (fn [_] (set released true)))
        (assert (scope/alive? :with-err))
        (error \"boom-with\"))
      ([_ _] true)))
  (and threw released (not (scope/alive? :with-err))))"

ev "(def test/scope-ctx-out @{:timer-done false :timer-buf nil :timer-val nil :close-buf nil :close-val nil :c1 nil})" >/dev/null
check "async timer and close callbacks created in C1 see C1 after focus moves to B" "(do
  (defvar test/scope-snap-var :unset)
  (def c1 (buf/lifecycle/create :text {:title \"SCOPE-CTX\" :content \"c1\"}))
  (put test/scope-ctx-out :c1 c1)
  (var/set-local 'test/scope-snap-var :only-in-c1 {:buffer c1})
  (var/set-local 'test/scope-snap-var :only-in-B {:buffer $B})
  (pane/buffer/set $P1 c1)
  (assert (= (context/buffer) c1))
  (scope/timer c1 15
    (fn []
      (put test/scope-ctx-out :timer-buf (context/buffer))
      (put test/scope-ctx-out :timer-val (var/get 'test/scope-snap-var))
      (put test/scope-ctx-out :timer-done true)))
  (scope/on-close c1
    (fn [_]
      (put test/scope-ctx-out :close-buf (context/buffer))
      (put test/scope-ctx-out :close-val (var/get 'test/scope-snap-var))))
  (pane/buffer/set $P1 $B)
  (assert (= (context/buffer) $B))
  true)"

wait_ipc_true "timer callback fired while focused on B sees C1 and its buffer-local var" "(do
  (and (true? (test/scope-ctx-out :timer-done))
       (= (context/buffer) $B)
       (= (test/scope-ctx-out :timer-buf) (test/scope-ctx-out :c1))
       (= (test/scope-ctx-out :timer-val) :only-in-c1)))"

check "on-close callback runs while focused on B and still sees C1 context and local var" "(do
  (def c1 (test/scope-ctx-out :c1))
  (buf/lifecycle/destroy c1)
  (and (= (context/buffer) $B)
       (= (test/scope-ctx-out :close-buf) c1)
       (= (test/scope-ctx-out :close-val) :only-in-c1)))"

check "unregister detaches handle without calling release and register on dead scope immediately releases" "(do
  (var rel-unreg false)
  (var rel-dead false)
  (scope/open :plugin :unreg-test)
  (scope/register :unreg-test :custom :keep (fn [_] (set rel-unreg true)))
  (assert (scope/unregister :unreg-test :keep))
  (scope/close :unreg-test)
  (assert (false? rel-unreg))
  (def dead-ret (scope/register :unreg-test :custom :dead-h (fn [_] (set rel-dead true))))
  (and (nil? dead-ret) rel-dead))"

assert_alive "final"
exit "$FAILED"
