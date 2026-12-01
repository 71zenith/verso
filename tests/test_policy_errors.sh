#!/usr/bin/env bash
# tests/test_policy_errors.sh — M0-T4 log level wrappers and errors/guard containment.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-errors"
UI_IPC_REPORT_NAME="test_policy_errors.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"

start_daemon
ev '(ipc/open-default)' >/dev/null

check "log/info, log/warn, log/error append expected level tags" '(do
  (log/clear)
  (log/info "m0-info-msg")
  (log/warn "m0-warn-msg")
  (log/error "m0-error-msg")
  (def txt (log/get-text))
  (and (not (nil? (string/find "[INFO] m0-info-msg" txt)))
       (not (nil? (string/find "[WARN] m0-warn-msg" txt)))
       (not (nil? (string/find "[ERROR] m0-error-msg" txt)))))'

check "errors/guard returns :ok true and :value on success" '(do
  (def res (errors/guard "add-ctx" (fn [a b] (+ a b)) 2 3))
  (and (true? (get res :ok))
       (= (get res :value) 5)
       (nil? (get res :error))))'

check "errors/guard contains error, logs it, records errors/last, and fires :on-error" '(do
  (log/clear)
  (var hook-seen nil)
  (hook/add :on-error :test-errors-observer
    (fn [entry ctx] (set hook-seen [entry ctx])))
  (def before-n (length errors/history))
  (def res (errors/guard "boom-ctx" (fn [] (error "boom-msg"))))
  (def last-rec (last (errors/last 1)))
  (def txt (log/get-text))
  (put hook/table :on-error (filter |(not= ($ :id) :test-errors-observer) (or (get hook/table :on-error) @[])))
  (and (false? (get res :ok))
       (= (length errors/history) (+ before-n 1))
       (= (get last-rec :context) "boom-ctx")
       (= (get last-rec :message) "boom-msg")
       (= (get last-rec :category) :policy)
       (not (empty? (get last-rec :stack "")))
       (not (nil? hook-seen))
       (= (hook-seen 1) "boom-ctx")
       (not (nil? (string/find "[ERROR] [boom-ctx] boom-msg" txt)))))'

check "throwing inside :on-error is contained and does not recurse" '(do
  (var calls 0)
  (hook/add :on-error :test-throwing-handler
    (fn [_entry _ctx]
      (++ calls)
      (errors/guard "nested-err-ctx" (fn [] (error "nested-boom")))
      (error "handler-boom")))
  (def res (errors/guard "outer-ctx" (fn [] (error "outer-boom"))))
  (put hook/table :on-error (filter |(not= ($ :id) :test-throwing-handler) (or (get hook/table :on-error) @[])))
  (and (false? (get res :ok))
       (= calls 1)))'

check "errors/raise preserves category, message, data, and errors/handle dispatches + isolates handler errors" '(do
  (var seen @[])
  (errors/handle :custom-cat
    (fn [entry]
      (array/push seen [(get entry :category) (get entry :message) (get entry :data)])
      (error "handler-exploded")))
  (defer (errors/handle :custom-cat nil)
    (def res (errors/guard {:phase :test :command "raise-cmd"}
               (fn [] (errors/raise :custom-cat "bad config" {:key :foo}))))
    (def err (get res :error))
    (and (false? (get res :ok))
         (= (get err :category) :custom-cat)
         (= (get err :message) "bad config")
         (deep= (get err :data) {:key :foo})
         (deep= seen @[[:custom-cat "bad config" {:key :foo}]]))))'

check "errors/warn appends *Warnings* and fires :on-policy-warning; errors/message appends *Messages*" '(do
  (var warned nil)
  (hook/add :on-policy-warning :test-warn-obs
    (fn [msg ctx] (set warned [msg ctx])))
  (defer (hook/remove :on-policy-warning :test-warn-obs)
    (errors/warn "careful-msg" "warn-ctx")
    (errors/message "hello-status-line")
    (def wbid (errors/warnings-buffer-id))
    (def mbid (errors/messages-buffer-id))
    (def wtxt (or (text/content/get wbid) ""))
    (def mtxt (or (text/content/get mbid) ""))
    (and (deep= warned ["careful-msg" "warn-ctx"])
         (not (nil? (string/find "[WARN] [warn-ctx] careful-msg" wtxt)))
         (not (nil? (string/find "hello-status-line" mtxt))))))'

check "debug-on-error false leaves focused pane unchanged; true opens *Warnings* with stack" '(do
  (def fid (frame/window/current))
  (def pid (frame/focus/pane fid))
  (def orig-bid (buf/lifecycle/create :text {:title "*Orig*" :internal true :content "ok"}))
  (pane/buffer/set pid orig-bid)
  (var/set "debug-on-error" false)
  (errors/guard "silent-dbg" (fn [] (error "quiet-err")))
  (def stayed? (= (pane/buffer/get pid) orig-bid))
  (var/set "debug-on-error" true)
  (defer (do
           (var/set "debug-on-error" false)
           (pane/buffer/set pid orig-bid)
           (buf/lifecycle/destroy orig-bid))
    (errors/guard "loud-dbg" (fn [] (error "loud-err")))
    (def switched? (= (pane/buffer/get pid) (errors/warnings-buffer-id)))
    (def wtxt (or (text/content/get (errors/warnings-buffer-id)) ""))
    (and stayed?
         switched?
         (not (nil? (string/find "loud-err" wtxt))))))'

check "throwing hook and throwing command are contained and do not abort later handlers" '(do
  (var ran-second false)
  (hook/add :test/isolation-hook :first-throws
    (fn [] (error "hook-explosion")))
  (hook/add :test/isolation-hook :second-runs
    (fn [] (set ran-second true)))
  (defcommand test/throwing-cmd "Always fails" []
    (error "cmd-explosion"))
  (defer (do
           (hook/clear :test/isolation-hook)
           (put commands/registry "test/throwing-cmd" nil))
    (def n0 (length errors/history))
    (hook/run :test/isolation-hook)
    (def n1 (length errors/history))
    (def cmd-val (commands/run "test/throwing-cmd"))
    (def n2 (length errors/history))
    (def last-rec (last (errors/last 1)))
    (and ran-second
         (= n1 (+ n0 1))
         (= n2 (+ n1 1))
         (nil? cmd-val)
         (= (get last-rec :message) "cmd-explosion"))))'

check "describe/errors renders *Help: errors* with [[cmd:...]] link for failed command" '(do
  (defcommand test/err-link-cmd "Fails for describe/errors" []
    (error "link-err-boom"))
  (defer (do
           (put commands/registry "test/err-link-cmd" nil)
           (help/close))
    (commands/run "test/err-link-cmd")
    (describe/errors 5)
    (def raw (help/get-text))
    (def bid (pane/buffer/get (frame/focus/pane (frame/window/current))))
    (def ptxt (or (text/content/get bid) ""))
    (and (not (nil? (string/find "link-err-boom" raw)))
         (not (nil? (string/find "[[cmd:test/err-link-cmd]]" raw)))
         (not (nil? (string/find "link-err-boom" ptxt))))))'

check "C++ call_global error inside input/handle is caught by report_policy_error and daemon stays alive" '(do
  (advice/add "input/handle" :around :test-cpp-input-boom
    (fn [_orig & _] (error "cpp-input-handle-boom")))
  (defer (advice/remove "input/handle" :around :test-cpp-input-boom)
    (def fid (frame/window/current))
    (test/input/key fid "j"))
  (def rec (last (errors/last 1)))
  (and (= (get rec :category) :runtime)
       (= (get rec :context) "input/handle")
       (not (nil? (string/find "cpp-input-handle-boom" (get rec :message ""))))))'

assert_alive "final"
exit "$FAILED"
