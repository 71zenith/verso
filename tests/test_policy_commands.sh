#!/usr/bin/env bash
# tests/test_policy_commands.sh — M1-T5 command objects, typed args, prefix counts, history & hooks.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-commands"
UI_IPC_REPORT_NAME="test_policy_commands.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"

start_daemon
ev '(ipc/open-default)' >/dev/null

SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (pane/layout/close-others p1)
  (def a (buf/lifecycle/create :text {:title \"CMD-A\" :content \"alpha\"}))
  (pane/buffer/set p1 a)
  (string fid \" \" p1 \" \" a))")
SETUP=$(unquote "$SETUP")
read -r FID P1 A <<< "$SETUP"
for v in "$FID" "$P1" "$A"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

ev "(def test/cmd-log @[])" >/dev/null

check "commands/run executes synchronously returning function value and preserves defcmd" "(do
  (defcmd test/zero-ret \"Return a computed value\" [&opt x] (+ (or x 10) 5))
  (assert (= (commands/run \"test/zero-ret\") 15))
  (assert (= (commands/run \"test/zero-ret\" 20) 25))
  true)"

check "defcommand with two typed args prompts in order and runs once" "(do
  (defcommand test/two-args
    {:doc \"Take page and label\"
     :module \"test\"
     :version \"1\"
     :args @[{:name :page :type :int :prompt \"Page\" :default (fn [] 1)}
             {:name :label :type :string :prompt \"Label\"}]}
    [page label]
    (array/push test/cmd-log @{:op :two :page page :label label :this (var/get 'this-command) :cmd (context/command)})
    [page label])
  (array/clear test/cmd-log)
  (commands/invoke-interactive \"test/two-args\")
  (assert (prompt/active?))
  (overlay/entry/text-set \"7\")
  (test/input/key $FID \"RET\")
  (assert (prompt/active?))
  (overlay/entry/text-set \"chapter-7\")
  (test/input/key $FID \"RET\")
  (assert (not (prompt/active?)))
  (assert (= (length test/cmd-log) 1))
  (def rec (test/cmd-log 0))
  (and (= (rec :page) 7)
       (= (rec :label) \"chapter-7\")
       (= (rec :this) \"test/two-args\")
       (= (rec :cmd) \"test/two-args\")
       (nil? (var/get 'this-command))
       (= (var/get 'last-command) \"test/two-args\")))"

check "commands/call runs synchronously and signals policy error on missing required arg" "(do
  (def syn-res (commands/call \"test/two-args\" 9 \"direct\"))
  (assert (= syn-res [9 \"direct\"]))
  (def before-err (length (errors/last 50)))
  (def missing-threw (try (do (commands/call \"test/two-args\" 9) false) ([_ _] true)))
  (assert missing-threw)
  (> (length (errors/last 50)) before-err))"

check "internal commands signal policy error cleanly rather than receiving nil when arg is missing" "(do
  (var called false)
  (defcommand test/internal-only
    {:doc \"Internal arg command\"
     :arg-source :internal
     :args @[{:name :id :type :int}]}
    [id]
    (set called true)
    id)
  (def before-err (length (errors/last 50)))
  (def threw (try (do (commands/invoke \"test/internal-only\") false) ([_ _] true)))
  (and threw (not called) (> (length (errors/last 50)) before-err)))"

check "prefix count on prompting command collects args once and invokes N times" "(do
  (array/clear test/cmd-log)
  (defcommand test/count-prompt
    {:doc \"Count-prefixed prompt\"
     :args @[{:name :tag :type :string :prompt \"Tag\"}]}
    [tag]
    (array/push test/cmd-log tag)
    tag)
  (bind-global \"F9\" \"test/count-prompt\")
  (assert (test/input/key $FID \"3\"))
  (assert (test/input/key $FID \"F9\"))
  (assert (prompt/active?))
  (overlay/entry/text-set \"echo\")
  (test/input/key $FID \"RET\")
  (and (not (prompt/active?))
       (deep= test/cmd-log @[\"echo\" \"echo\" \"echo\"])))"

check ":before-command and :after-command fire and commands/history + commands/repeat work" "(do
  (def events @[])
  (hook/add :before-command :test-cmd-before (fn [nm args] (array/push events [:before nm args])))
  (hook/add :after-command :test-cmd-after (fn [nm args res] (array/push events [:after nm args res])))
  (defcommand test/add2
    {:doc \"Add two ints\"
     :args @[{:name :a :type :int :prompt \"A\"}
             {:name :b :type :int :prompt \"B\"}]}
    [a b]
    (+ a b))
  (assert (= (commands/invoke \"test/add2\" [3 4]) 7))
  (def rep-res (commands/repeat))
  (assert (= rep-res 7))
  (def hist (commands/history 2))
  (and (= (length hist) 2)
       (= ((last hist) :name) \"test/add2\")
       (deep= ((last hist) :args) @[3 4])
       (deep= (events 0) [:before \"test/add2\" @[3 4]])
       (deep= (events 1) [:after \"test/add2\" @[3 4] 7])))"

check "throwing command is contained and logged while keeping reader alive" "(do
  (defcmd test/boom \"Throws deliberately\" [] (error \"cmd-kaboom\"))
  (def before-err (length (errors/last 50)))
  (def r (commands/invoke \"test/boom\"))
  (def errs (errors/last 50))
  (and (nil? r)
       (> (length errs) before-err)
       (not (nil? (string/find \"cmd-kaboom\" (string ((last errs) :message)))))))"

check "commands/list includes formatted arg specs in :sub and M-x command-prompt invokes interactive args" "(do
  (def entry (find |(= ($ :id) \"test/two-args\") (commands/list \"test/\")))
  (assert (not (nil? entry)))
  (assert (string/find \"(page:int label:string)\" (entry :sub)))
  (commands/invoke \"command-prompt\")
  (assert (overlay/state/open?))
  (each ch [\"t\" \"e\" \"s\" \"t\" \"/\" \"t\" \"w\" \"o\" \"-\" \"a\" \"r\" \"g\" \"s\"]
    (test/input/key $FID ch))
  (test/input/key $FID \"RET\")
  (assert (prompt/active?))
  (overlay/entry/text-set \"42\")
  (test/input/key $FID \"RET\")
  (overlay/entry/text-set \"mx-ok\")
  (test/input/key $FID \"RET\")
  (and (not (prompt/active?))
       (= (get (last (commands/history 1)) :name) \"test/two-args\")
       (deep= (get (last (commands/history 1)) :args) @[42 \"mx-ok\"])))"

assert_alive "final"
exit "$FAILED"
