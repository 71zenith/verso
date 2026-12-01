#!/usr/bin/env bash
# tests/test_policy_help.sh — M1-T8 help/introspection, *Help* links, C-h tree, where-is, apropos.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-help"
UI_IPC_REPORT_NAME="test_policy_help.sh"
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
  (string fid \" \" p1 \" \" bid))")
SETUP=$(unquote "$SETUP")
read -r FID P1 BID <<< "$SETUP"
for v in "$FID" "$P1" "$BID"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

check "golden output for describe/command, describe/option, describe/mode, and describe/hook" "(do
  (defcommand test/help-cmd
    {:doc \"Help golden test command\"
     :module \"test-mod\"
     :version \"2\"
     :args @[{:name :page :type :int :prompt \"Page\"}]}
    [page]
    page)
  (config/defgroup :test/help-grp
    {:doc \"Test help option group\"
     :css {\"--test-help-val\" :alpha}
     :options {:alpha {:default 7 :type :int :doc \"Alpha test option\"}}})
  (defmode :test-help-mode
    {:doc \"Help golden mode\"
     :modeline \"THLP\"
     :keymap @{\"x\" \"test/help-cmd\"}})
  (hook/define :test-help-hook \"Hook for golden check\" [:buf :val])
  (hook/add :test-help-hook :th1 (fn [_ _] nil) {:priority 15 :doc \"first handler\"})
  (var/set-local (config/opt-var-name :test/help-grp/alpha) 42 {:buffer $BID})

  (def dc (describe/command \"test/help-cmd\"))
  (assert (and (string/find \"=== Command: test/help-cmd ===\" dc)
               (string/find \"Help golden test command\" dc)
               (string/find \"Module: test-mod\" dc)
               (string/find \":page (:int)\" dc)
               (string/find \"[[mode:test-help-mode]]\" dc)))

  (def do (describe/option :test/help-grp/alpha))
  (assert (and (string/find \"=== Option: :test/help-grp/alpha ===\" do)
               (string/find \"Alpha test option\" do)
               (string/find \"--test-help-val\" do)
               (string/find \"[[buf:$BID]]\" do)))

  (def dm (describe/mode :test-help-mode))
  (assert (and (string/find \"=== Mode: :test-help-mode ===\" dm)
               (string/find \"Help golden mode\" dm)
               (string/find \"x -> [[cmd:test/help-cmd]]\" dm)))

  (def dh (describe/hook :test-help-hook))
  (assert (and (string/find \"=== Hook: :test-help-hook ===\" dh)
               (string/find \"Hook for golden check\" dh)
               (string/find \"[:buf :val]\" dh)
               (string/find \"id=:th1 priority=15\" dh)))
  true)"

check "describe/function, describe/variable, describe/keymap, and describe/buffer work" "(do
  (def df (describe/function \"doc/next-page\"))
  (assert (and (string/find \"=== Function: doc/next-page ===\" df)
               (string/find \"[[cmd:doc/next-page]]\" df)))
  (def dv (describe/variable \"last-command\"))
  (assert (string/find \"=== Variable: last-command ===\" dv))
  (def dk (describe/keymap \"global\"))
  (assert (and (string/find \"=== Keymap: global ===\" dk)
               (string/find \"C-h f -> [[cmd:describe/function]]\" dk)))
  (def db (describe/buffer $BID))
  (assert (and (string/find \"=== Buffer: $BID\" db)
               (string/find \"[[var:option/test/help-grp/alpha]] = 42\" db)))
  true)"

check "where-is reports bound keys and not-bound for unbound commands" "(do
  (defcmd test/unbound-cmd \"Never bound anywhere\" [] nil)
  (def bound (where-is \"doc/next-page\"))
  (def unbound (where-is \"test/unbound-cmd\"))
  (and (not (nil? (string/find \"is bound to:\" bound)))
       (not (nil? (string/find \"C-f\" bound)))
       (not (nil? (string/find \"not bound\" unbound)))))"

check "apropos matches across commands, variables, options, modes, and hooks" "(do
  (def ap (apropos \"help-cmd\"))
  (assert (not (nil? (string/find \"[[cmd:test/help-cmd]]\" ap))))
  (def ap2 (apropos \"help\"))
  (and (not (nil? (string/find \"[[mode:test-help-mode]]\" ap2)))
       (not (nil? (string/find \"[[hook:test-help-hook]]\" ap2)))
       (not (nil? (string/find \"[[opt:test/help-grp/alpha]]\" ap2)))
       (not (nil? (string/find \"[[var:option/test/help-grp/alpha]]\" ap2)))))"

check "*Help* buffer opens safely with escaped markup and follows [[target]] links on RET" "(do
  (pane/buffer/set $P1 $BID)
  (help/open \"Test <unsafe & escaped>\\nJump: [[cmd:doc/next-page]]\" \"*Help*\")
  (assert (= (pane/buffer/get $P1) help/buf-id))
  (def raw (text/content/get help/buf-id))
  (assert (not (nil? (string/find \"<unsafe & escaped>\" raw))))
  (assert (test/input/key $FID \"j\"))
  (assert (= help/cursor-line 1))
  (assert (test/input/key $FID \"RET\"))
  (assert (not (nil? (string/find \"=== Command: doc/next-page ===\" (help/get-text)))))
  (assert (test/input/key $FID \"q\"))
  (= (pane/buffer/get $P1) $BID))"

check "C-h is help prefix (C-h k describes next key), C-w h focuses left pane, insert-mode C-h deletes backward" "(do
  # Ensure split panes so C-w h and C-h behavior differ unmistakably
  (pane/buffer/set $P1 $BID)
  (pane/layout/close-others $P1)
  (pane/layout/split $P1 :vertical $BID)
  (def panes (frame/layout/panes $FID))
  (def pl (panes 0))
  (def pr (panes 1))
  (pane/focus/id pr)

  # C-h no longer focuses left; C-h k then C-f describes C-f
  (assert (test/input/key $FID \"C-h\"))
  (assert (= (frame/focus/pane $FID) pr))
  (assert (= (length input/pending-prefix-keys) 1))
  (assert (test/input/key $FID \"k\"))
  (assert modes/describe-key-active)
  (assert (test/input/key $FID \"C-f\"))
  (assert (not modes/describe-key-active))
  (assert (not (nil? (string/find \"doc/next-page\" (help/get-text)))))
  (assert (not (nil? (string/find \"Winner Source: pdf-mode\" (help/get-text)))))

  # C-w h and SPC w h still focus left
  (assert (test/input/key $FID \"C-w\"))
  (assert (test/input/key $FID \"h\"))
  (assert (= (frame/focus/pane $FID) pl))
  (pane/focus/id pr)
  (assert (test/input/key $FID \"SPC\"))
  (assert (test/input/key $FID \"w\"))
  (assert (test/input/key $FID \"h\"))
  (assert (= (frame/focus/pane $FID) pl))
  (pane/layout/close-others $P1)

  # Insert mode in REPL keeps C-h as backspace
  (repl/toggle $FID)
  (repl/enter-insert)
  (repl/entry/text-set \"abc\" $FID)
  (assert (test/input/key $FID \"C-h\"))
  (def txt ((repl/cursor/state $FID) :text))
  (input/normal-mode)
  (repl/toggle $FID)
  (= txt \"ab\"))"

assert_alive "final"
exit "$FAILED"
