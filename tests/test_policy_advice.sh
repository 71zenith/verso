#!/usr/bin/env bash
# tests/test_policy_advice.sh — M1-T6 advice system, sys/binding/get|set, recursion guard & restore.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-advice"
UI_IPC_REPORT_NAME="test_policy_advice.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

DOC="$FIXTURES/sample.pdf"
[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"
[[ -f "$DOC" ]] || fail "missing fixture: $DOC"

start_daemon
ev '(ipc/open-default)' >/dev/null

SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (pane/layout/close-others p1)
  (def bid (doc/lifecycle/open \"$DOC\"))
  (pane/buffer/set p1 bid)
  (doc/navigation/goto bid 1)
  (string fid \" \" p1 \" \" bid))")
SETUP=$(unquote "$SETUP")
read -r FID P1 BID <<< "$SETUP"
for v in "$FID" "$P1" "$BID"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

check "sys/main-thread? and sys/binding/get|set work and enforce :allow-new guard" "(do
  (assert (true? (sys/main-thread?)))
  (assert (function? (sys/binding/get \"input/handle\")))
  (def missing (try (do (sys/binding/set \"never/defined/sym\" 1) false) ([_ _] true)))
  (assert missing)
  (sys/binding/set \"test/new-bound\" 123 {:allow-new true})
  (assert (= (sys/binding/get \"test/new-bound\") 123))
  (sys/binding/set \"test/new-bound\" 456)
  (= (sys/binding/get \"test/new-bound\") 456))"

check ":before mutates args, :around wraps by priority, :after runs descending and return is ignored" "(do
  (defcommand test/adv-cmd
    {:doc \"Command for advice tests\"
     :args @[{:name :x :type :int :prompt \"X\"}]}
    [x]
    (* x 10))
  (def trace @[])
  (advice/add \"test/adv-cmd\" :before :b1
    (fn [args]
      (array/push trace [:before-1 (args 0)])
      (put args 0 (+ (args 0) 2)))
    {:priority 10 :doc \"add two\"})
  (advice/add \"test/adv-cmd\" :before :b2
    (fn [args]
      (array/push trace [:before-2 (args 0)])
      (put args 0 (* (args 0) 3)))
    {:priority 20})
  (advice/add \"test/adv-cmd\" :around :ar1
    (fn [next args]
      (array/push trace :around-1-in)
      (def r (+ 1 (next ;args)))
      (array/push trace :around-1-out)
      r)
    {:priority 10})
  (advice/add \"test/adv-cmd\" :around :ar2
    (fn [next args]
      (array/push trace :around-2-in)
      (def r (* 2 (next ;args)))
      (array/push trace :around-2-out)
      r)
    {:priority 20})
  (advice/add \"test/adv-cmd\" :after :af1
    (fn [args res] (array/push trace [:after-low (args 0) res]) :ignored)
    {:priority 10})
  (advice/add \"test/adv-cmd\" :after :af2
    (fn [args res] (array/push trace [:after-high (args 0) res]) :ignored)
    {:priority 50})
  # (x=1) -> b1:3 -> b2:9 -> ar1 wraps ar2 wraps (9*10=90) => ar2 returns 180 => ar1 returns 181
  (def out (commands/call \"test/adv-cmd\" 1))
  (assert (= out 181))
  (assert (deep= trace @[[:before-1 1] [:before-2 3]
                         :around-1-in :around-2-in :around-2-out :around-1-out
                         [:after-high 9 181] [:after-low 9 181]]))
  (assert (= (length (advice/list \"test/adv-cmd\")) 6))
  true)"

check "around advice can suppress call, advice/enable toggles, and :once auto-removes" "(do
  (var ran 0)
  (defcommand test/suppress-cmd {:doc \"Suppressible\" :args @[]} [] (+= ran 1) :ran)
  (advice/add \"test/suppress-cmd\" :around :skip (fn [_next _args] :suppressed))
  (assert (= (commands/run \"test/suppress-cmd\") :suppressed))
  (assert (= ran 0))
  (advice/enable \"test/suppress-cmd\" :skip false)
  (assert (= (commands/run \"test/suppress-cmd\") :ran))
  (advice/enable \"test/suppress-cmd\" :skip true)
  (assert (= (commands/run \"test/suppress-cmd\") :suppressed))
  (advice/remove \"test/suppress-cmd\" :around :skip)
  (var once-cnt 0)
  (advice/add \"test/suppress-cmd\" :before :just-once (fn [_args] (+= once-cnt 1)) {:once true})
  (assert (= (commands/run \"test/suppress-cmd\") :ran))
  (assert (= (commands/run \"test/suppress-cmd\") :ran))
  (and (= ran 3) (= once-cnt 1) (empty? (advice/list \"test/suppress-cmd\"))))"

check "advising doc/next-page, hooks, and global input/handle affects live behavior and restores clean" "(do
  # 1. Advise doc/next-page command
  (var next-adv-hits 0)
  (advice/add \"doc/next-page\" :before :test-doc-adv (fn [_args] (+= next-adv-hits 1)))
  (doc/navigation/goto $BID 1)
  (assert (test/input/key $FID \"C-f\"))
  (assert (= ((doc/state/info $BID) :page) 2))
  (assert (= next-adv-hits 1))
  (advice/remove \"doc/next-page\" :before :test-doc-adv)

  # 2. Advise a keyword hook
  (def htrace @[])
  (hook/add :test-adv-hook :h1 (fn [v] (array/push htrace [:body v])))
  (advice/add :test-adv-hook :before :hb (fn [args] (put args 0 (+ (args 0) 5))))
  (hook/run :test-adv-hook 10)
  (assert (deep= htrace @[[:body 15]]))
  (advice/remove :test-adv-hook :before :hb)

  # 3. Advise global input/handle (C++-called) and restore original when last advice removed
  (def orig-input (sys/binding/get \"input/handle\"))
  (var blocked-key nil)
  (advice/add \"input/handle\" :around :block-f8
    (fn [next args]
      (def ctx (args 0))
      (if (= (ctx :key) \"F8\")
        (do (set blocked-key \"F8\") {:consumed true :insert nil :forward false})
        (next ;args))))
  (assert (not= (sys/binding/get \"input/handle\") orig-input))
  (assert (test/input/key $FID \"F8\"))
  (assert (= blocked-key \"F8\"))
  (assert (advice/remove \"input/handle\" :around :block-f8))
  (assert (= (sys/binding/get \"input/handle\") orig-input))
  true)"

check "recursive around advice hits advice/max-depth guard and raises cleanly" "(do
  (defn test/rec-fn [n] (+ n 1))
  (sys/binding/set \"test/rec-fn\" test/rec-fn {:allow-new true})
  (var calls 0)
  (advice/add \"test/rec-fn\" :around :self-rec
    (fn [_next args]
      (+= calls 1)
      ((sys/binding/get \"test/rec-fn\") (+ (args 0) 1))))
  (def err-msg
    (try
      (do ((sys/binding/get \"test/rec-fn\") 0) nil)
      ([err _fib] (string err))))
  (advice/remove \"test/rec-fn\" :around :self-rec)
  (and (not (nil? err-msg))
       (not (nil? (string/find \"recursion limit\" (string/ascii-lower err-msg))))
       (= calls 32)))"

assert_alive "final"
exit "$FAILED"
