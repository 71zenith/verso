#!/usr/bin/env bash
# tests/test_policy_config.sh — M4 layered configuration, features, after-load, reload, finalize, flags, and config/check.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-config"
UI_IPC_REPORT_NAME="test_policy_config.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"

start_daemon
ev '(ipc/open-default)' >/dev/null

SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (pane/layout/close-others p1)
  (def b1 (buf/lifecycle/create :text {:title \"CFG-B1\" :content \"alpha\"}))
  (pane/buffer/set p1 b1)
  (pane/focus/id p1)
  (string fid \" \" p1 \" \" b1))")
SETUP=$(unquote "$SETUP")
read -r FID P1 B1 <<< "$SETUP"
for v in "$FID" "$P1" "$B1"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

# ---------- M4-T1: Load path and feature registry ----------

check "M4-T1: config/load-path expands, normalizes, deduplicates, preserves order, and creates lisp/" "(do
  (assert (= :directory (get (or (os/stat \"$XDG_CONFIG_HOME/verso/lisp\") {}) :mode)))
  (def prev-lp (os/getenv \"VERSO_LOAD_PATH\"))
  (defer (os/setenv \"VERSO_LOAD_PATH\" prev-lp)
    (def home (or (os/getenv \"HOME\") \"\"))
    (def extra-a \"$TMP_ROOT/extra_a\")
    (def extra-b \"$TMP_ROOT/extra_b\")
    (os/mkdir extra-a)
    (os/mkdir extra-b)
    (os/setenv \"VERSO_LOAD_PATH\"
      (string \"$XDG_CONFIG_HOME/verso/lisp/:\" extra-a \"//:\" \"~/..\" \":\" extra-a \":\" extra-b))
    (def lp (config/load-path))
    (assert (= (lp 0) \"$XDG_CONFIG_HOME/verso/lisp\"))
    (assert (= (lp 1) \"$XDG_CONFIG_HOME/verso/plugins\"))
    # duplicate lisp dir and duplicate extra-a removed cleanly; order preserved
    (assert (= (lp 2) extra-a))
    (def idx-b (find-index |(= $ extra-b) lp))
    (assert (and idx-b (> idx-b 2)))
    # ensure ~ expansion produced no leading tilde in any normalized path
    (when (not (empty? home))
      (each p lp (assert (not (string/has-prefix? \"~\" p))))))
  true)"

check "M4-T1: feature/require loads across lisp, plugins, and VERSO_LOAD_PATH once unless :reload" "(do
  (def lisp-dir \"$XDG_CONFIG_HOME/verso/lisp\")
  (def plug-dir \"$XDG_CONFIG_HOME/verso/plugins\")
  (def env-dir \"$TMP_ROOT/lp_env\")
  (os/mkdir (string lisp-dir \"/my\"))
  (try (os/mkdir plug-dir) ([_ _] nil))
  (os/mkdir (string plug-dir \"/pkg_feat\"))
  (os/mkdir env-dir)
  (def prev-lp (os/getenv \"VERSO_LOAD_PATH\"))
  (os/setenv \"VERSO_LOAD_PATH\" env-dir)
  (defer (os/setenv \"VERSO_LOAD_PATH\" prev-lp)
    (spit (string lisp-dir \"/my/layout.janet\")
      \"(defcmd m4t1/layout-cmd \\\"L\\\" [] :ok)\\n(feature/provide :my/layout)\\n\")
    (spit (string plug-dir \"/pkg_feat/init.janet\")
      \"(feature/provide :pkg_feat)\\n\")
    (spit (string env-dir \"/from_env.janet\")
      \"(sys/binding/set \\\"m4t1/env-count\\\" (+ 1 (or (try (sys/binding/get \\\"m4t1/env-count\\\") ([_ _] nil)) 0)) {:allow-new true})\\n(feature/provide :from_env)\\n\")

    (assert (= (feature/require :my/layout) :my/layout))
    (assert (true? (feature/loaded? :my/layout)))
    (assert (= (feature/path :my/layout) (string lisp-dir \"/my/layout.janet\")))
    (assert (not (nil? (get commands/registry \"m4t1/layout-cmd\"))))

    (assert (= (feature/require :pkg_feat) :pkg_feat))
    (assert (= (feature/path :pkg_feat) (string plug-dir \"/pkg_feat/init.janet\")))

    (assert (= (feature/require :from_env) :from_env))
    (assert (= (feature/path :from_env) (string env-dir \"/from_env.janet\")))
    (assert (= (sys/binding/get \"m4t1/env-count\") 1))
    # Requiring again without :reload is a no-op
    (assert (= (feature/require :from_env) :from_env))
    (assert (= (sys/binding/get \"m4t1/env-count\") 1))
    # :reload true re-evaluates
    (assert (= (feature/require :from_env {:reload true}) :from_env))
    (assert (= (sys/binding/get \"m4t1/env-count\") 2))
    # feature/list contains loaded features
    (def fl (feature/list))
    (assert (not (nil? (find |(= $ :my/layout) fl))))
    (assert (not (nil? (find |(= $ :from_env) fl)))))
  true)"

check "M4-T1: circular require reports chain, missing feature names tried paths, and builtin features exist" "(do
  (def lisp-dir \"$XDG_CONFIG_HOME/verso/lisp\")
  (try (os/mkdir lisp-dir) ([_ _] nil))
  (spit (string lisp-dir \"/circ_a.janet\") \"(feature/require :circ_b)\\n(feature/provide :circ_a)\\n\")
  (spit (string lisp-dir \"/circ_b.janet\") \"(feature/require :circ_a)\\n(feature/provide :circ_b)\\n\")
  (var circ-msg nil)
  (var circ-cat nil)
  (try (feature/require :circ_a)
    ([e _]
     (set circ-cat (get e :category))
     (set circ-msg (get e :message))))
  (assert (= circ-cat :features))
  (assert (not (nil? (string/find \"circ_a\" circ-msg))))
  (assert (not (nil? (string/find \"circ_b\" circ-msg))))

  (var miss-msg nil)
  (try (feature/require :missing/nope)
    ([e _] (set miss-msg (or (get e :message) (string e)))))
  (assert (not (nil? (string/find \"missing/nope.janet\" miss-msg))))
  (assert (not (nil? (string/find \"missing/nope/init.janet\" miss-msg))))

  (assert (true? (feature/loaded? :verso/tts)))
  (assert (true? (feature/loaded? :verso/comix)))
  (assert (= (feature/require :verso/tts) :verso/tts))
  (assert (= (feature/path :verso/tts) :builtin))
  true)"

assert_alive "final"
exit "$FAILED"
