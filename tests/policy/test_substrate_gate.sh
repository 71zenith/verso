#!/usr/bin/env bash
# tests/policy/test_substrate_gate.sh — End-to-end M1 gate acceptance checks:
#   - --client -e '(describe/command "doc/next-page")'
#   - sample init.janet with buffer-local option override + advice + arg command survives config/reload
#   - async scope/timer created in buffer A fires after focus moves to B with context A
# shellcheck disable=SC2034
UI_IPC_TAG="m1-gate"
UI_IPC_REPORT_NAME="test_substrate_gate.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../support/ipc_harness.sh"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"
PDF="$FIXTURES/sample.pdf"
[[ -f "$PDF" ]] || fail "missing fixture PDF: $PDF"

GATE_INIT="$TMP_ROOT/sample-init.janet"
cat >"$GATE_INIT" <<'EOF'
# M1 gate sample init.janet
(set-opt :ui/navigation/zoom-step 1.15)
(var gate/advice-hits 0)

(hook/add :on-buffer-create :gate-local-zoom
  (fn [bid]
    (set-opt-local :ui/navigation/zoom-step 1.45 {:buffer bid})))

(advice/add "doc/next-page" :before :gate-next-page
  (fn [& _args]
    (++ gate/advice-hits)))

(defcommand user/greet
  {:doc "Sample user command with required typed argument."
   :module "user-init"
   :args @[{:name :who :type :string :prompt "Who:"}]}
  [who]
  (string "Hello, " who "!"))
EOF

start_daemon_with_init() {
  local ready=0
  for _ in $(seq 1 60); do
    setsid "$BIN" --daemon-child --socket "$SOCK" --init-file "$GATE_INIT" >"$TMP_ROOT/daemon.out" 2>"$TMP_ROOT/daemon.err" </dev/null &
    DAEMON_PID=$!
    for _ in $(seq 1 100); do
      kill -0 "$DAEMON_PID" 2>/dev/null || break
      if [[ "$(raw_ev true 2>/dev/null || true)" == "true" ]]; then ready=1; break; fi
      sleep "$POLL_DELAY"
    done
    [[ "$ready" -eq 1 ]] && break
    if grep -qE 'Text file busy|Permission denied|janet error|parse error|compile error|unknown symbol' \
        "$TMP_ROOT/daemon.err" 2>/dev/null; then
      wait_for_no_process "$DAEMON_PID" 40 || true
      DAEMON_PID=""
      continue
    fi
    break
  done
  if [[ "$ready" -ne 1 ]]; then
    echo "--- daemon.err ---" >&2
    tail -40 "$TMP_ROOT/daemon.err" >&2
    fail "daemon with --init-file did not become ready at $SOCK"
  fi
  DAEMON_PID=$(pgrep -f -- "--daemon-child --socket $SOCK" | head -1 || true)
  [[ -n "$DAEMON_PID" ]] || fail "cannot locate --daemon-child process"
}

start_daemon_with_init
ev '(ipc/open-default)' >/dev/null

# 1. Exact M1 gate CLI check: ./build/verso --client -e '(describe/command "doc/next-page")'
CLI_OUT=$("$BIN" --client --socket "$SOCK" -e '(describe/command "doc/next-page")' 2>&1) || CLI_RC=$?
if [[ "${CLI_RC:-0}" -eq 0 && "$CLI_OUT" == *"=== Command: doc/next-page ==="* ]]; then
  pass "--client -e (describe/command \"doc/next-page\") succeeds"
else
  bad "--client -e (describe/command \"doc/next-page\")" "rc=${CLI_RC:-0} out=[$CLI_OUT]"
fi

# 2. Sample init.janet behavior on startup: local option, advice, arg command
check "sample init buffer-local option, advice, and arg command active on startup" "(do
  (def bid (verso/open-path \"${PDF//\"/\\\"}\"))
  (def pid (frame/focus/pane (frame/window/current)))
  (pane/buffer/set pid bid)
  (def z-local (get-opt-local :ui/navigation/zoom-step {:buffer bid}))
  (def z-ctx (get-opt :ui/navigation/zoom-step))
  (def z-glob (get-opt-local :ui/navigation/zoom-step :global))
  (set gate/advice-hits 0)
  (commands/run \"doc/next-page\")
  (def hits-after gate/advice-hits)
  (def greet-ok (= (commands/call \"user/greet\" \"verso\") \"Hello, verso!\"))
  (var miss-err false)
  (try (commands/call \"user/greet\") ([_ _] (set miss-err true)))
  (if (and (= z-local 1.45)
           (= z-ctx 1.45)
           (= z-glob 1.15)
           (= hits-after 1)
           greet-ok
           miss-err)
    true
    (error (string/format \"z-local=%q z-ctx=%q z-glob=%q hits=%q greet=%q miss=%q bid=%q\"
                          z-local z-ctx z-glob hits-after greet-ok miss-err bid))))"

# 3. Reload sample init cleanly via config/reload and verify everything survives without duplicating advice
# (Run config/reload in its own IPC call so subsequent check compiles against reloaded var cells.)
check "config/reload cleanly reloads --init-file with zero errors" '(do
  (def err-before (length errors/history))
  (commands/run "config/reload")
  (= (length errors/history) err-before))'

check "post-reload local override, single advice, and arg command survive" '(do
  (def bid2 (buf/lifecycle/create :text {:title "*Gate-B*" :internal true :content "b"}))
  (def z-local2 (get-opt-local :ui/navigation/zoom-step {:buffer bid2}))
  (def z-glob (get-opt-local :ui/navigation/zoom-step :global))
  (buf/lifecycle/destroy bid2)
  (set gate/advice-hits 0)
  (commands/run "doc/next-page")
  (def hits-after gate/advice-hits)
  (def greet-ok (= (commands/call "user/greet" "reloaded") "Hello, reloaded!"))
  (if (and (= z-local2 1.45)
           (= z-glob 1.15)
           (= hits-after 1)
           greet-ok)
    true
    (error (string/format "z-local2=%q z-glob=%q hits=%q greet=%q"
                          z-local2 z-glob hits-after greet-ok))))'

# 4. Async scope/timer context snapshot test: timer created in buffer A still sees A after focus moves to B
ev '(def gate/timer-ctx @{:expected nil :actual nil :fired false :b1 nil :b2 nil :pid nil})' >/dev/null
ev '(do
  (def fid (frame/window/current))
  (def pid (frame/focus/pane fid))
  (def b1 (buf/lifecycle/create :text {:title "*Async-A*" :internal true :content "A"}))
  (def b2 (buf/lifecycle/create :text {:title "*Async-B*" :internal true :content "B"}))
  (pane/buffer/set pid b1)
  (put gate/timer-ctx :expected b1)
  (put gate/timer-ctx :b1 b1)
  (put gate/timer-ctx :b2 b2)
  (put gate/timer-ctx :pid pid)
  (scope/timer (scope/ensure :buffer b1) 25
    (fn []
      (put gate/timer-ctx :actual (context/buffer))
      (put gate/timer-ctx :fired true)))
  (pane/buffer/set pid b2)
  true)' >/dev/null

wait_ipc_true "scope/timer created in buffer A fires after focus moves to B with context A" \
  '(true? (get gate/timer-ctx :fired))'

check "async timer observed buffer A context while buffer B was focused" '(do
  (def eq? (= (get gate/timer-ctx :actual) (get gate/timer-ctx :expected)))
  (def b2-focused? (= (pane/buffer/get (get gate/timer-ctx :pid)) (get gate/timer-ctx :b2)))
  (buf/lifecycle/destroy (get gate/timer-ctx :b2))
  (buf/lifecycle/destroy (get gate/timer-ctx :b1))
  (and eq? b2-focused?))'

assert_alive "final"
exit "$FAILED"
