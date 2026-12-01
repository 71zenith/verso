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

assert_alive "final"
exit "$FAILED"
