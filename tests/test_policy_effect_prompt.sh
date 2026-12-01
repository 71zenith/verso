#!/usr/bin/env bash
# tests/test_policy_effect_prompt.sh — M1-T4 effects, prompt service, validation, queueing, and context snapshots.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-effect-prompt"
UI_IPC_REPORT_NAME="test_policy_effect_prompt.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"

start_daemon
ev '(ipc/open-default)' >/dev/null

SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (pane/layout/close-others p1)
  (def a (buf/lifecycle/create :text {:title \"PROMPT-A\" :content \"alpha\"}))
  (def b (buf/lifecycle/create :text {:title \"PROMPT-B\" :content \"beta\"}))
  (pane/buffer/set p1 a)
  (string fid \" \" p1 \" \" a \" \" b))")
SETUP=$(unquote "$SETUP")
read -r FID P1 A B <<< "$SETUP"
for v in "$FID" "$P1" "$A" "$B"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

ev "(def test/ep-state @{:now-ran false :after-ran false :cancel-ran false :res @[] :ctx-out @{}})" >/dev/null

check "effect/after, effect/now, effect/queue, and effect/cancel work cleanly" "(do
  (def h-cancel (effect/after 300 (fn [] (put test/ep-state :cancel-ran true))))
  (assert (effect/cancel h-cancel))
  (effect/now (fn [] (put test/ep-state :now-ran true)))
  (def h-after (effect/after 20 (fn [] (put test/ep-state :after-ran true))))
  (def q (effect/queue))
  (and (= (length q) 2)
       (not (find |(= ($ :id) (h-cancel :id)) q))
       (not (nil? (find |(= ($ :id) (h-after :id)) q)))))"

wait_ipc_true "scheduled effect/now and effect/after execute without running cancelled effect" "(do
  (and (true? (test/ep-state :now-ran))
       (true? (test/ep-state :after-ran))
       (false? (test/ep-state :cancel-ran))
       (empty? (effect/queue))))"

check "prompt/read-string accepts input via overlay and pushes history" "(do
  (put test/ep-state :str-val :pending)
  (prompt/read {:prompt \"Tag:\" :type :string :default \"dft\" :history :prompt-string}
               (fn [v] (put test/ep-state :str-val v)))
  (assert (prompt/active?))
  (assert (= (get (overlay/state/get) :mode) :prompt))
  (overlay/entry/text-set \"custom-tag\")
  (test/input/key $FID \"RET\")
  (and (not (prompt/active?))
       (= (test/ep-state :str-val) \"custom-tag\")
       (> (length (history/list :prompt-string)) 0)))"

check "prompt/read :int and custom :validate re-prompt on invalid input before accepting valid input" "(do
  (put test/ep-state :num-val :pending)
  (prompt/read @{:prompt \"Even page\"
                 :type :int
                 :validate (fn [n] (if (= (mod n 2) 0) true \"Must be even\"))}
               (fn [v] (put test/ep-state :num-val v)))
  (overlay/entry/text-set \"abc\")
  (test/input/key $FID \"RET\")
  (assert (prompt/active?))
  (assert (= (test/ep-state :num-val) :pending))
  (overlay/entry/text-set \"3\")
  (test/input/key $FID \"RET\")
  (assert (prompt/active?))
  (assert (= (test/ep-state :num-val) :pending))
  (overlay/entry/text-set \"12\")
  (test/input/key $FID \"RET\")
  (and (not (prompt/active?))
       (= (test/ep-state :num-val) 12)))"

check "prompt/read-choice filters and returns selected :value" "(do
  (put test/ep-state :choice-val :pending)
  (prompt/read-choice \"Mode:\"
    @[{:label \"Dark\" :value :dark}
      {:label \"Sepia\" :value :sepia}
      {:label \"Light\" :value :light}]
    (fn [v] (put test/ep-state :choice-val v)))
  (assert (prompt/active?))
  (each ch [\"s\" \"e\" \"p\" \"i\" \"a\"] (test/input/key $FID ch))
  (test/input/key $FID \"RET\")
  (and (not (prompt/active?))
       (= (test/ep-state :choice-val) :sepia)))"

check "prompt/read-key, prompt/y-or-n-p, prompt/yes-or-no-p, and cancel behavior work" "(do
  (put test/ep-state :key-val :pending)
  (prompt/read-key \"Press key:\" (fn [k] (put test/ep-state :key-val k)))
  (assert (prompt/key-capture-active?))
  (test/input/key $FID \"x\")
  (assert (= (test/ep-state :key-val) \"x\"))
  (assert (not (prompt/active?)))

  (put test/ep-state :yn :pending)
  (prompt/y-or-n-p \"Continue?\" (fn [v] (put test/ep-state :yn v)))
  (overlay/entry/text-set \"y\")
  (test/input/key $FID \"RET\")
  (assert (true? (test/ep-state :yn)))

  (put test/ep-state :strict :pending)
  (prompt/yes-or-no-p \"Confirm?\" (fn [v] (put test/ep-state :strict v)))
  (overlay/entry/text-set \"y\")
  (test/input/key $FID \"RET\")
  (assert (prompt/active?))
  (test/input/key $FID \"ESC\")
  (and (not (prompt/active?))
       (nil? (test/ep-state :strict))))"

check "queued and recursive prompts run strictly in FIFO order and prompt/close drains with nil" "(do
  (def order @[])
  (prompt/read-string \"P1:\" (fn [v]
                                (array/push order [:p1 v])
                                (prompt/read-string \"P3:\" (fn [v3] (array/push order [:p3 v3])))))
  (prompt/read-string \"P2:\" (fn [v] (array/push order [:p2 v])))
  (assert (= (length (prompt/queue)) 1))
  (overlay/entry/text-set \"one\")
  (test/input/key $FID \"RET\")
  (assert (prompt/active?))
  (assert (= (get-in (prompt/current) [:prompt]) \"P2:\"))
  (assert (= (length (prompt/queue)) 1))
  (overlay/entry/text-set \"two\")
  (test/input/key $FID \"RET\")
  (assert (prompt/active?))
  (assert (= (get-in (prompt/current) [:prompt]) \"P3:\"))
  (overlay/entry/text-set \"three\")
  (test/input/key $FID \"RET\")
  (assert (deep= order @[[:p1 \"one\"] [:p2 \"two\"] [:p3 \"three\"]]))
  (def cancelled @[])
  (prompt/read-string \"Q1:\" (fn [v] (array/push cancelled [:q1 v])))
  (prompt/read-string \"Q2:\" (fn [v] (array/push cancelled [:q2 v])))
  (prompt/close)
  (and (not (prompt/active?))
       (empty? (prompt/queue))
       (deep= cancelled @[[:q1 nil] [:q2 nil]])))"

check "prompt owned by a closed buffer is cancelled with nil and closes overlay" "(do
  (put test/ep-state :closed-res :pending)
  (def tb (buf/lifecycle/create :text {:title \"PROMPT-CLOSE\" :content \"tmp\"}))
  (pane/buffer/set $P1 tb)
  (prompt/read-string \"Owner:\" (fn [v] (put test/ep-state :closed-res v)))
  (assert (prompt/active?))
  (assert (overlay/state/open?))
  (pane/buffer/set $P1 $B)
  (buf/lifecycle/destroy tb)
  (and (not (prompt/active?))
       (not (overlay/state/open?))
       (nil? (test/ep-state :closed-res))))"

check "timer and prompt created in A still observe buffer A after focus moves to B" "(do
  (defvar test/ctx-snap-opt :unset)
  (var/set-local 'test/ctx-snap-opt :value-A {:buffer $A})
  (var/set-local 'test/ctx-snap-opt :value-B {:buffer $B})
  (pane/buffer/set $P1 $A)
  (assert (= (context/buffer) $A))
  (def out (test/ep-state :ctx-out))
  (put out :timer-done false)
  (put out :prompt-done false)
  (effect/after 15
    (fn []
      (put out :timer-buf (context/buffer))
      (put out :timer-var (var/get 'test/ctx-snap-opt))
      (put out :timer-done true)))
  (prompt/read-string \"In-A:\"
    (fn [v]
      (put out :prompt-val v)
      (put out :prompt-buf (context/buffer))
      (put out :prompt-var (var/get 'test/ctx-snap-opt))
      (put out :prompt-done true)))
  # Move focus to buffer B BEFORE timer fires and BEFORE prompt is accepted
  (pane/buffer/set $P1 $B)
  (= (context/buffer) $B))"

wait_ipc_true "timer created in A sees buffer A while focus is B, then prompt accepted while focus is B sees A" "(do
  (def out (test/ep-state :ctx-out))
  (when (and (true? (out :timer-done)) (not (true? (out :prompt-done))))
    (overlay/entry/text-set \"from-b-focus\")
    (test/input/key $FID \"RET\"))
  (and (= (context/buffer) $B)
       (true? (out :timer-done))
       (= (out :timer-buf) $A)
       (= (out :timer-var) :value-A)
       (true? (out :prompt-done))
       (= (out :prompt-val) \"from-b-focus\")
       (= (out :prompt-buf) $A)
       (= (out :prompt-var) :value-A)))"

assert_alive "final"
exit "$FAILED"
