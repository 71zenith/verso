#!/usr/bin/env bash
# tests/test_policy_vars.sh — M1-T2 scoped variables, option scoping, and buffer var serialization.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-vars"
UI_IPC_REPORT_NAME="test_policy_vars.sh"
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
  (def b1 (buf/lifecycle/create :text {:title \"VARS-B1\" :content \"one\"}))
  (def b2 (buf/lifecycle/create :text {:title \"VARS-B2\" :content \"two\"}))
  (pane/buffer/set p1 b1)
  (def p2 (pane/layout/split p1 :vertical b2))
  (pane/focus/id p1)
  (string fid \" \" p1 \" \" p2 \" \" b1 \" \" b2))")
SETUP=$(unquote "$SETUP")
read -r FID P1 P2 B1 B2 <<< "$SETUP"
for v in "$FID" "$P1" "$P2" "$B1" "$B2"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

check "6-tier resolution order: dynamic > buffer > pane > frame > global > default" "(do
  (defvar test/tier-var :default-val \"tier test\" {:type :keyword})
  (assert (= (var/get 'test/tier-var) :default-val))
  (assert (= (var/default 'test/tier-var) :default-val))
  (var/set 'test/tier-var :global-val)
  (assert (= (var/get 'test/tier-var) :global-val))
  (var/set-local 'test/tier-var :frame-val {:frame $FID})
  (assert (= (var/get 'test/tier-var) :frame-val))
  (var/set-local 'test/tier-var :pane-val {:pane $P1})
  (assert (= (var/get 'test/tier-var) :pane-val))
  (assert (= (var/get 'test/tier-var {:frame $FID}) :frame-val))
  (context/with-buffer $B2
    (assert (= (var/get 'test/tier-var) :frame-val)))
  (var/set-local 'test/tier-var :buf-val {:buffer $B1})
  (assert (= (var/get 'test/tier-var) :buf-val))
  (def dyn-res (var/with {'test/tier-var :dyn-val} (var/get 'test/tier-var)))
  (assert (= dyn-res :dyn-val))
  (assert (= (var/get 'test/tier-var) :buf-val))
  (var/unset-local 'test/tier-var {:buffer $B1})
  (assert (= (var/get 'test/tier-var) :pane-val))
  (var/unset-local 'test/tier-var {:pane $P1})
  (assert (= (var/get 'test/tier-var) :frame-val))
  (var/unset-local 'test/tier-var {:frame $FID})
  (assert (= (var/get 'test/tier-var) :global-val))
  true)"

check "false and explicit nil shadow outer scopes cleanly" "(do
  (defvar test/shadow-var :global \"shadow test\")
  (var/set-local 'test/shadow-var false {:buffer $B1})
  (assert (false? (var/get 'test/shadow-var)))
  (var/set-local 'test/shadow-var nil {:buffer $B1})
  (assert (nil? (var/get 'test/shadow-var nil :unexpected-fallback)))
  (def dyn-nil (var/with {'test/shadow-var nil}
                 (var/get 'test/shadow-var nil :unexpected-fallback)))
  (assert (nil? dyn-nil))
  (var/unset-local 'test/shadow-var {:buffer $B1})
  (assert (= (var/get 'test/shadow-var) :global))
  true)"

check "var/describe, vars/describe, var/list, and var/with pair syntax work" "(do
  (defvar \"test/str-var\" 123 \"string name\" {:type :int})
  (var/set-local \"test/str-var\" 456 {:buffer $B1})
  (def desc (vars/describe \"test/str-var\"))
  (def listed (var/list \"test/str-\"))
  (def dyn-sum (var/with [[\"test/str-var\" 10]] (+ (var/get 'test/str-var) 1)))
  (and (true? (desc :defined?))
       (= (desc :value) 456)
       (= (desc :global) 123)
       (= (desc :default) 123)
       (= (get-in desc [:locals :buffer $B1]) 456)
       (= (length listed) 1)
       (= ((listed 0) :name) \"test/str-var\")
       (= dyn-sum 11)))"

check "dead buffer var/set-local is dropped and closing live buffer cleans up vars/buffer" "(do
  (def dead-b (buf/lifecycle/create :text {:title \"VARS-DEAD\" :content \"tmp\"}))
  (var/set-local 'test/temp 42 {:buffer dead-b})
  (assert (= (get (var/buffer-table dead-b) \"test/temp\") 42))
  (buf/lifecycle/destroy dead-b)
  (assert (nil? (get vars/buffer dead-b)))
  (def dropped (var/set-local 'test/temp 99 {:buffer dead-b}))
  (and (nil? dropped)
       (nil? (get vars/buffer dead-b))))"

check "with-opt and var/with restore values even when body throws" "(do
  (def before-sz (get-opt :ui/typography/size-text))
  (try
    (with-opt {:ui/typography/size-text 28}
      (assert (= (get-opt :ui/typography/size-text) 28))
      (error \"boom-opt\"))
    ([_ _] nil))
  (def after-sz (get-opt :ui/typography/size-text))
  (try
    (var/with {'test/tier-var :boom}
      (assert (= (var/get 'test/tier-var) :boom))
      (error \"boom-var\"))
    ([_ _] nil))
  (and (= after-sz before-sz)
       (= (var/get 'test/tier-var) :global-val)))"

check "set-opt-local scopes :ui/typography/size-text to one buffer without leaking to others or CSS" "(do
  (def global-before (get-opt-local :ui/typography/size-text :global))
  (set-opt-local :ui/typography/size-text 18 {:buffer $B1})
  (def v-b1 (context/with-buffer $B1 (get-opt :ui/typography/size-text)))
  (def snap-b1 (context/with-buffer $B1 (get-opt :ui/typography)))
  (def v-b2 (context/with-buffer $B2 (get-opt :ui/typography/size-text)))
  (def v-global (get-opt-local :ui/typography/size-text :global))
  (def css (config/build-theme-css))
  (var/unset-local (config/opt-var-name :ui/typography/size-text) {:buffer $B1})
  (and (= v-b1 18)
       (= (snap-b1 :size-text) 18)
       (= v-b2 global-before)
       (= v-global global-before)
       (nil? (string/find \"--fs-text: 18px\" css))))"

check "set-opt-local migrates :ui/chrome/overlay-width, clamps invalid input, and updates on buffer switch" "(do
  (set-opt-local :ui/chrome/overlay-width 740 {:buffer $B1})
  (def clamped (set-opt-local :ui/chrome/overlay-width 100 {:buffer $B2}))
  (pane/focus/id $P2)
  (def on-b2 (get-opt :ui/chrome/overlay-width))
  (pane/focus/id $P1)
  (def on-b1 (get-opt :ui/chrome/overlay-width))
  (and (= clamped 480)
       (= on-b2 480)
       (= on-b1 740)))"

check "3-arg :on-change receives (value old where) while 1-arg handlers continue working" "(do
  (var seen3 nil)
  (var seen1 nil)
  (config/defgroup :test-scope
    {:doc \"Scoped option test group\"
     :options
     {:three {:default 10 :type :int :min 0 :max 100
              :on-change (fn [v old where] (set seen3 [v old where]))}
      :one {:default 1 :type :int
            :on-change (fn [v] (set seen1 v))}}})
  (set-opt-local :test-scope/three 25 {:buffer $B1})
  (set-opt-local :test-scope/one 7 {:buffer $B1})
  (def dead-b (buf/lifecycle/create :text {:title \"DEAD-OPT\" :content \"x\"}))
  (buf/lifecycle/destroy dead-b)
  (def dead-res (set-opt-local :test-scope/three 50 {:buffer dead-b}))
  (and (= seen3 [25 10 {:buffer $B1}])
       (= seen1 7)
       (nil? dead-res)))"

check "config/reset-group and config/eval-user-init rollback keep config/values and vars/global in sync" "(do
  (set-opt :ui/typography/size-text 21)
  (assert (= (var/get (config/opt-var-name :ui/typography/size-text) :global) 21))
  (def bad-init (string \"$TMP_ROOT/bad_init.janet\"))
  (spit bad-init \"(set-opt :ui/typography/size-text 31)\\n(error \\\"bad-init\\\")\\n\")
  (def threw (try (do (config/eval-user-init bad-init) false) ([_ _] true)))
  (def after-rb (var/get (config/opt-var-name :ui/typography/size-text) :global))
  (config/reset-group :ui/typography)
  (def after-rst (var/get (config/opt-var-name :ui/typography/size-text) :global))
  (and threw
       (= after-rb 21)
       (= (get-opt-local :ui/typography/size-text :global) 13.5)
       (= after-rst 13.5)))"

check "session serialization persists :session true buffer-local vars and omits non-session vars" "(do
  (defvar test/session-keep \"unset\" \"persisted var\" {:type :string :session true})
  (defvar test/session-drop \"unset\" \"ephemeral var\" {:type :string :session false})
  (def dbid (doc/lifecycle/open \"$DOC\"))
  (pane/buffer/set $P1 dbid)
  (var/set-local 'test/session-keep \"remembered\" {:buffer dbid})
  (var/set-local 'test/session-drop \"ignored\" {:buffer dbid})
  (def ser (vars/serialize-buffer dbid))
  (assert (= (get ser \"test/session-keep\") \"remembered\"))
  (assert (nil? (get ser \"test/session-drop\")))
  (session/save true)
  (pane/buffer/set $P1 $B1)
  (buf/lifecycle/destroy dbid)
  (session/restore true)
  (def restored-bid (pane/buffer/get $P1))
  (and (number? restored-bid)
       (= (var/get 'test/session-keep {:buffer restored-bid}) \"remembered\")
       (= (var/get 'test/session-drop {:buffer restored-bid}) \"unset\")))"

assert_alive "final"
exit "$FAILED"
