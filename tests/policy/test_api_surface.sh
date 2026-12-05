#!/usr/bin/env bash
# tests/policy/test_api_surface.sh — M0-T3 compatibility API surface freeze check.
# Checks four categories separately against tests/fixtures/api_surface_baseline.janet:
#   1. Module functions, macros, globals & native primitives (00-current-state.md §7)
#   2. Registered command names in commands/registry
#   3. Option groups & compound option keys in config/groups & config/options
#   4. Global keybindings in modes/global-map (excluding C-h, reserved for M1-T8 help)
# shellcheck disable=SC2034
UI_IPC_TAG="api-surface"
UI_IPC_REPORT_NAME="api_surface_test.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../support/ipc_harness.sh"

BASELINE="$ROOT_DIR/tests/fixtures/api_surface_baseline.janet"
[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"
[[ -f "$BASELINE" ]] || fail "missing baseline fixture: $BASELINE"

start_daemon
ev '(ipc/open-default)' >/dev/null
ev "(do (eval-string (slurp \"$BASELINE\")) true)" >/dev/null

# 1. Module functions, macros, tables & native primitives
check "category 1: frozen macros present" '(do
  (var missing @[])
  (each sym api-surface/macros
    (def b (get (curenv) sym))
    (unless (and (or (table? b) (struct? b)) (true? (get b :macro)))
      (array/push missing (string sym))))
  (when (> (length missing) 0) (error (string "missing macros: " (string/join missing ", "))))
  true)'

check "category 1: frozen global tables present" '(do
  (var missing @[])
  (each sym api-surface/tables
    (def b (get (curenv) sym))
    (def v (if (or (table? b) (struct? b)) (get b :value) b))
    (unless (or (table? v) (struct? v))
      (array/push missing (string sym))))
  (when (> (length missing) 0) (error (string "missing tables: " (string/join missing ", "))))
  true)'

check "category 1: frozen module functions & native cfuns present" '(do
  (var missing @[])
  (each sym api-surface/functions
    (def b (get (curenv) sym))
    (def v (if (or (table? b) (struct? b)) (get b :value) b))
    (unless (or (function? v) (cfunction? v))
      (array/push missing (string sym))))
  (when (> (length missing) 0) (error (string "missing functions: " (string/join missing ", "))))
  true)'

check "category 1: C++ buf/replacement hook contract works" '(do
  (def p (pane/focus/current))
  (def orig (pane/buffer/get p))
  (def b-disp (buf/lifecycle/create :text {:title "API-DISP" :content "disp"}))
  (def b-other (buf/lifecycle/create :text {:title "API-OTHER" :content "other"}))
  (def b-pref (buf/lifecycle/create :text {:title "API-PREF" :content "pref"}))
  (pane/buffer/set p b-disp)
  (var called-with nil)
  (put (curenv) (quote buf/replacement) @{:value (fn [closing] (set called-with closing) b-pref)})
  (defer (do
           (put (curenv) (quote buf/replacement) nil)
           (pane/buffer/set p orig)
           (buf/lifecycle/destroy b-other)
           (buf/lifecycle/destroy b-pref))
    (buf/lifecycle/destroy b-disp)
    (assert (= called-with b-disp) "buf/replacement not called with closing buffer")
    (assert (= (pane/buffer/get p) b-pref) "pane did not switch to buf/replacement result"))
  true)'

# 2. Command names
check "category 2: all frozen command names registered" '(do
  (var missing @[])
  (each cname api-surface/commands
    (def e (get commands/registry cname))
    (unless (and e (or (function? (e :fn)) (cfunction? (e :fn))))
      (array/push missing cname)))
  (when (> (length missing) 0) (error (string "missing commands: " (string/join missing ", "))))
  true)'

# 3. Option groups & compound keys
check "category 3: all frozen option groups present" '(do
  (var missing @[])
  (each g api-surface/option-groups
    (unless (get config/groups g) (array/push missing (string g))))
  (when (> (length missing) 0) (error (string "missing option groups: " (string/join missing ", "))))
  true)'

check "category 3: all frozen compound option keys present" '(do
  (var missing @[])
  (each k api-surface/options
    (unless (get config/options k) (array/push missing (string k))))
  (when (> (length missing) 0) (error (string "missing options: " (string/join missing ", "))))
  true)'

# 4. Keybindings (C-h intentionally excluded per M1-T8 help-prefix decision)
check "category 4: all frozen global keybindings intact (excluding C-h)" '(do
  (defn lookup-seq [m seq]
    (var cur m)
    (var ok true)
    (each k seq
      (if (or (table? cur) (struct? cur))
        (set cur (get cur k))
        (do (set ok false) (break))))
    (when ok cur))
  (var diffs @[])
  (each [seq expected] api-surface/global-bindings
    (def actual (lookup-seq modes/global-map seq))
    (def act-s (cond
                 (nil? actual) :missing
                 (or (string? actual) (symbol? actual) (keyword? actual)) (string actual)
                 :callable))
    (unless (= act-s expected)
      (array/push diffs (string (string/join seq " ") " expected=" expected " got=" act-s))))
  (when (> (length diffs) 0) (error (string "keybinding mismatches: " (string/join diffs "; "))))
  true)'

assert_alive "final"
exit "$FAILED"
