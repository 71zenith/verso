#!/usr/bin/env bash
# tests/policy/run_policy_suite.sh — Run a Janet deftest suite against a test daemon over IPC.
# Usage: run_policy_suite.sh <path/to/test_suite.janet>
# shellcheck disable=SC2034
UI_IPC_TAG="policy-suite"
UI_IPC_REPORT_NAME="run_policy_suite.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../ipc_harness_common.sh"

SUITE_ARG="${1:-}"
[[ -n "$SUITE_ARG" ]] || fail "usage: $0 <suite.janet>"
SUITE_PATH="$(cd "$(dirname "$SUITE_ARG")" && pwd)/$(basename "$SUITE_ARG")"
[[ -f "$SUITE_PATH" ]] || fail "missing policy suite file: $SUITE_PATH"
UI_IPC_REPORT_NAME="$(basename "$SUITE_PATH")"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"

start_daemon
ev '(ipc/open-default)' >/dev/null

ev "(do (testing/clear) (dofile \"${SUITE_PATH//\"/\\\"}\" :env (curenv)) true)" >/dev/null

SUMMARY=$(evq '(do
                 (def res (testing/run-all))
                 (def lines @[(string "total=" (res :total)
                                      " passed=" (res :passed)
                                      " failed=" (res :failed)
                                      " exit-code=" (res :exit-code))])
                 (each r (res :results)
                   (if (r :ok)
                     (array/push lines (string "[PASS] " (r :name)))
                     (do
                       (array/push lines (string "[FAIL] " (r :name) " :: " (r :error)))
                       (when (and (r :stack) (not (empty? (r :stack))))
                         (array/push lines (r :stack))))))
                 (string (if (and (= (res :exit-code) 0) (> (res :total) 0)) "OK\n" "FAIL\n")
                         (string/join lines "\n")))') || rc=$?

SUMMARY=$(unquote "$SUMMARY")
# Replace literal \n escape sequences emitted by IPC serializer with real newlines if present
printf '%b\n' "$SUMMARY"

if [[ "${rc:-0}" -eq 0 && "$SUMMARY" == OK* ]]; then
  pass "$(basename "$SUITE_PATH") ($(head -n2 <<<"$SUMMARY" | tail -n1))"
else
  bad "$(basename "$SUITE_PATH")" "$SUMMARY"
fi

assert_alive "final"
exit "$FAILED"
