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

# ---------- M4-T2: after-load / with-eval-after-load ----------

check "M4-T2: after-load queues before load, contains errors, and drops dead buffer-scoped entries" "(do
  (def lisp-dir \"$XDG_CONFIG_HOME/verso/lisp\")
  (def trace @[])
  (def scoped-b (buf/lifecycle/create :text {:title \"M4T2-SCOPED\" :content \"s\"}))
  (after-load :m4t2/deferred (fn [] (array/push trace :first)))
  (after-load :m4t2/deferred (fn [] (error \"boom in after-load\")))
  (after-load :m4t2/deferred (fn [] (array/push trace :dropped-on-close)) {:scope scoped-b})
  (with-eval-after-load :m4t2/deferred
    (array/push trace :third-macro-a)
    (array/push trace :third-macro-b))
  # Destroy scoped buffer before feature loads -> entry must be dropped
  (buf/lifecycle/destroy scoped-b)
  (assert (empty? trace))
  (sys/binding/set \"m4t2/load-trace\" trace {:allow-new true})
  (try (os/mkdir (string lisp-dir \"/m4t2\")) ([_ _] nil))
  (spit (string lisp-dir \"/m4t2/deferred.janet\")
    \"(array/push (sys/binding/get \\\"m4t2/load-trace\\\") :file-body)\\n(feature/provide :m4t2/deferred)\\n\")
  (feature/require :m4t2/deferred)
  (assert (deep= trace @[:file-body :first :third-macro-a :third-macro-b]))
  (assert (nil? (get features/after-load-hooks :m4t2/deferred)))
  true)"

check "M4-T2: after-load on an already-loaded feature does not run synchronously during registration" "(do
  (sys/binding/set \"m4t2/async-ran\" false {:allow-new true})
  (sys/binding/set \"m4t2/async-order\" @[] {:allow-new true})
  (after-load :m4t2/deferred
    (fn []
      (sys/binding/set \"m4t2/async-ran\" true {:allow-new true})
      (array/push (sys/binding/get \"m4t2/async-order\") :async-1)))
  (with-eval-after-load :m4t2/deferred
    (array/push (sys/binding/get \"m4t2/async-order\") :async-2))
  # Must not have fired synchronously inside after-load
  (assert (false? (sys/binding/get \"m4t2/async-ran\")))
  true)"

wait_check "M4-T2: already-loaded after-load callbacks execute on next main-loop turn" \
  '(deep= (sys/binding/get "m4t2/async-order") @[:async-1 :async-2])'

# ---------- M4-T3: Transactional reload and per-file watching ----------

check "M4-T3: broken config file rolls back all mutable registries and preserves table identity" "(do
  (def lisp-dir \"$XDG_CONFIG_HOME/verso/lisp\")
  (def keep-fn (fn [& _] :keep))
  (commands/register \"m4t3/keep-cmd\" \"Keep\" keep-fn)
  (set-opt :dialogue/dim-narration true)
  (defmode :m4t3/keep-mode {:priority 510 :keymap @{\"q\" \"m4t3/keep-cmd\"}})
  (mode/enable $B1 :m4t3/keep-mode)
  (hook/add :on-page-turn :m4t3/keep-hook (fn [_ _] :ok) {:priority 77})
  (open/register :m4t3-kind (fn [_ _] :keep-open))
  (advice/add \"m4t3/keep-cmd\" :before :m4t3/keep-adv (fn [_] nil))
  (keymap/bind (keymap/global) \"F12\" \"m4t3/keep-cmd\")
  (keymap/bind-local $B1 \"F11\" \"m4t3/keep-cmd\")
  (var/define \"m4t3/keep-var\" :orig {:type :keyword})
  (def gm-before modes/global-map)
  (def lm-before (keymap/local $B1))

  (def bad-file (string \"$TMP_ROOT/bad_tx.janet\"))
  (spit bad-file (string
    \"(commands/register \\\"m4t3/keep-cmd\\\" \\\"Mutated\\\" (fn [] :bad))\\n\"
    \"(commands/register \\\"m4t3/bad-cmd\\\" \\\"Bad\\\" (fn [] :bad))\\n\"
    \"(set-opt :dialogue/dim-narration false)\\n\"
    \"(defmode :m4t3/keep-mode {:priority 111 :keymap @{\\\"q\\\" \\\"bad\\\"}})\\n\"
    \"(defmode :m4t3/bad-mode {:priority 222 :keymap @{}})\\n\"
    \"(mode/disable \" $B1 \" :m4t3/keep-mode)\\n\"
    \"(hook/add :on-page-turn :m4t3/bad-hook (fn [_ _] :bad))\\n\"
    \"(open/register :m4t3-kind (fn [_ _] :bad-open))\\n\"
    \"(open/register :m4t3-bad (fn [_ _] :bad))\\n\"
    \"(advice/add \\\"m4t3/keep-cmd\\\" :before :m4t3/bad-adv (fn [_] nil))\\n\"
    \"(keymap/bind (keymap/global) \\\"F12\\\" \\\"bad\\\")\\n\"
    \"(keymap/bind-local \" $B1 \" \\\"F11\\\" \\\"bad\\\")\\n\"
    \"(var/define \\\"m4t3/bad-var\\\" :bad {:type :keyword})\\n\"
    \"(feature/provide :m4t3/bad-feat \\\"\" bad-file \"\\\")\\n\"
    \"(error \\\"intentional-tx-abort\\\")\\n\"))

  (defer (do
           (keymap/unbind (keymap/global) \"F12\")
           (keymap/clear-local $B1)
           (when (mode/active? $B1 :m4t3/keep-mode) (mode/disable $B1 :m4t3/keep-mode))
           (hook/remove :on-page-turn :m4t3/keep-hook)
           (advice/remove \"m4t3/keep-cmd\" :before :m4t3/keep-adv)
           (set-opt :dialogue/dim-narration false)
           (put open/handlers :m4t3-kind nil))
    (def res (config/load-file bad-file {:quiet? true}))
    (assert (false? (res :ok)))
    (assert (not (nil? (string/find \"intentional-tx-abort\" (res :error)))))
    (assert (= (get-in commands/registry [\"m4t3/keep-cmd\" :desc]) \"Keep\"))
    (assert (nil? (get commands/registry \"m4t3/bad-cmd\")))
    (assert (true? (get-opt :dialogue/dim-narration)))
    (assert (true? (var/get (config/opt-var-name :dialogue/dim-narration) :global)))
    (assert (= (get-in modes/registry [:m4t3/keep-mode :priority]) 510))
    (assert (nil? (get modes/registry :m4t3/bad-mode)))
    (assert (true? (mode/active? $B1 :m4t3/keep-mode)))
    (assert (nil? (find |(= ($ :id) :m4t3/bad-hook) (get hook/table :on-page-turn @[]))))
    (assert (nil? (get open/handlers :m4t3-bad)))
    (assert (= ((get-in open/handlers [:m4t3-kind :handler]) nil nil) :keep-open))
    (assert (= (length (get advice/table \"m4t3/keep-cmd\" @[])) 1))
    (assert (= gm-before modes/global-map (keymap/global)))
    (assert (= lm-before (keymap/local $B1)))
    (assert (= (get modes/global-map \"F12\") \"m4t3/keep-cmd\"))
    (assert (= (get (keymap/local $B1) \"F11\") \"m4t3/keep-cmd\"))
    (assert (nil? (get vars/defs \"m4t3/bad-var\")))
    (assert (false? (feature/loaded? :m4t3/bad-feat))))
  true)"

check "M4-T3: reload-file reloads only that file idempotently, invalidates keymaps, and preserves open prompt" "(do
  (def lisp-dir \"$XDG_CONFIG_HOME/verso/lisp\")
  (def fa (string lisp-dir \"/m4t3_mod_a.janet\"))
  (def fb (string lisp-dir \"/m4t3_mod_b.janet\"))
  (sys/binding/set \"m4t3/a-al\" 0 {:allow-new true})
  (sys/binding/set \"m4t3/b-al\" 0 {:allow-new true})
  (spit fa (string
    \"(defcmd m4t3/idemp \\\"v1\\\" [] :v1)\\n\"
    \"(defmode :m4t3/idemp-mode {:priority 505 :keymap @{\\\"z\\\" \\\"m4t3/idemp\\\"}})\\n\"
    \"(hook/add :on-page-turn :m4t3/idemp-hook (fn [_ _] :v1))\\n\"
    \"(advice/add \\\"m4t3/idemp\\\" :before :m4t3/idemp-adv (fn [_] nil))\\n\"
    \"(open/register :m4t3-idemp (fn [_ _] :v1))\\n\"
    \"(keymap/bind (keymap/global) \\\"F10\\\" \\\"m4t3/idemp\\\")\\n\"
    \"(after-load :verso/tts (fn [] (sys/binding/set \\\"m4t3/a-al\\\" (+ 1 (sys/binding/get \\\"m4t3/a-al\\\")))))\\n\"
    \"(feature/provide :m4t3_mod_a)\\n\"))
  (spit fb (string
    \"(after-load :verso/comix (fn [] (sys/binding/set \\\"m4t3/b-al\\\" (+ 1 (sys/binding/get \\\"m4t3/b-al\\\")))))\\n\"
    \"(feature/provide :m4t3_mod_b)\\n\"))
  (defer (do
           (config/unwatch fa)
           (config/unwatch fb)
           (keymap/unbind (keymap/global) \"F10\")
           (hook/remove :on-page-turn :m4t3/idemp-hook)
           (advice/remove \"m4t3/idemp\" :before :m4t3/idemp-adv)
           (put open/handlers :m4t3-idemp nil)
           (when (prompt/active?) (prompt/close)))
    (feature/require :m4t3_mod_a)
    (feature/require :m4t3_mod_b)
    (spit fa (string
      \"(defcmd m4t3/idemp \\\"v2\\\" [] :v2)\\n\"
      \"(defmode :m4t3/idemp-mode {:priority 506 :keymap @{\\\"z\\\" \\\"m4t3/idemp\\\"}})\\n\"
      \"(hook/add :on-page-turn :m4t3/idemp-hook (fn [_ _] :v2))\\n\"
      \"(advice/add \\\"m4t3/idemp\\\" :before :m4t3/idemp-adv (fn [_] nil))\\n\"
      \"(open/register :m4t3-idemp (fn [_ _] :v2))\\n\"
      \"(keymap/bind (keymap/global) \\\"F10\\\" \\\"m4t3/idemp\\\")\\n\"
      \"(after-load :verso/tts (fn [] (sys/binding/set \\\"m4t3/a-al\\\" (+ 1 (sys/binding/get \\\"m4t3/a-al\\\")))))\\n\"
      \"(feature/provide :m4t3_mod_a)\\n\"))
    (def gv0 keymaps/global-version)
    (prompt/read \"Open during reload: \" (fn [_] nil))
    (assert (true? (prompt/active?)))
    (def r (config/reload-file fa))
    (assert (true? (r :ok)))
    (assert (true? (prompt/active?)))
    (prompt/close)
    (assert (> keymaps/global-version gv0))
    (assert (= (get-in commands/registry [\"m4t3/idemp\" :desc]) \"v2\"))
    (assert (= (get-in modes/registry [:m4t3/idemp-mode :priority]) 506))
    (assert (= (length (filter |(= ($ :id) :m4t3/idemp-hook) (get hook/table :on-page-turn @[]))) 1))
    (assert (= (length (get advice/table \"m4t3/idemp\" @[])) 1)))
  true)"

wait_check "M4-T3: mod_a after-load re-ran on main loop while mod_b stayed untouched" \
  '(and (= (sys/binding/get "m4t3/a-al") 2) (= (sys/binding/get "m4t3/b-al") 1))'

check "M4-T3: config/reload-all runs features before init.janet and picks up new file watches" "(do
  (def lisp-dir \"$XDG_CONFIG_HOME/verso/lisp\")
  (def ord-feat (string lisp-dir \"/m4t3_ord.janet\"))
  (def custom-init (string \"$TMP_ROOT/m4t3_init.janet\"))
  (def prev-init config/active-init-path)
  (sys/binding/set \"m4t3/ord-trace\" @[] {:allow-new true})
  (spit ord-feat \"(array/push (sys/binding/get \\\"m4t3/ord-trace\\\") :feature)\\n(feature/provide :m4t3_ord)\\n\")
  (spit custom-init \"(array/push (sys/binding/get \\\"m4t3/ord-trace\\\") :init)\\n\")
  (def brand-new (string lisp-dir \"/m4t3_brand_new.janet\"))
  (defer (do
           (config/unwatch ord-feat)
           (config/unwatch brand-new)
           (config/unwatch custom-init)
           (set config/active-init-path prev-init)
           (try (os/rm ord-feat) ([_ _] nil))
           (try (os/rm brand-new) ([_ _] nil))
           (try (os/rm custom-init) ([_ _] nil)))
    (feature/require :m4t3_ord)
    (set config/active-init-path custom-init)
    (spit brand-new \"# untouched helper\n(feature/provide :m4t3_brand_new)\n\")
    (assert (nil? (get config/watches brand-new)))
    (sys/binding/set \"m4t3/ord-trace\" @[])
    (def ra (config/reload-all))
    (assert (true? (ra :ok)))
    (assert (not (nil? (get config/watches brand-new))))
    (def idx-f (find-index |(= $ :feature) (sys/binding/get \"m4t3/ord-trace\")))
    (def idx-i (find-index |(= $ :init) (sys/binding/get \"m4t3/ord-trace\")))
    (assert (and idx-f idx-i (< idx-f idx-i))))
  true)"

check "M4-T3: watcher ignores temp/dot files and rapid 5-save burst triggers debounced reload setup" "(do
  (def lisp-dir \"$XDG_CONFIG_HOME/verso/lisp\")
  (def dot-p (string lisp-dir \"/.hidden.janet\"))
  (def tilde-p (string lisp-dir \"/foo.janet~\"))
  (def swp-p (string lisp-dir \"/foo.swp\"))
  (def tmp-p (string lisp-dir \"/foo.tmp\"))
  (each p [dot-p tilde-p swp-p tmp-p]
    (spit p \"1\"))
  (assert (nil? (config/watch dot-p)))
  (assert (nil? (config/watch tilde-p)))
  (assert (nil? (config/watch swp-p)))
  (assert (nil? (config/watch tmp-p)))
  (each p [dot-p tilde-p swp-p tmp-p]
    (try (os/rm p) ([_ _] nil)))

  (def deb-p (string lisp-dir \"/m4t3_deb.janet\"))
  (sys/binding/set \"m4t3/deb-ver\" 0 {:allow-new true})
  (sys/binding/set \"m4t3/deb-reloads\" 0 {:allow-new true})
  (spit deb-p \"(sys/binding/set \\\"m4t3/deb-ver\\\" 0)\\n(feature/provide :m4t3_deb)\\n\")
  (feature/require :m4t3_deb)
  (assert (not (nil? (get config/watches deb-p))))
  # 5 rapid writes without sleeps; debounced to a single reload on version 5
  (for i 1 6
    (spit deb-p
      (string \"(sys/binding/set \\\"m4t3/deb-ver\\\" \" i \")\\n\"
              \"(sys/binding/set \\\"m4t3/deb-reloads\\\" (+ 1 (sys/binding/get \\\"m4t3/deb-reloads\\\")))\\n\"
              \"(feature/provide :m4t3_deb)\\n\")))
  true)"

wait_check "M4-T3: rapid saves debounced to single reload reaching version 5" \
  '(and (= (sys/binding/get "m4t3/deb-ver") 5) (= (sys/binding/get "m4t3/deb-reloads") 1))'

check "M4-T3: deleting watched file removes its watch entry" "(do
  (def deb-p \"$XDG_CONFIG_HOME/verso/lisp/m4t3_deb.janet\")
  (assert (not (nil? (get config/watches deb-p))))
  (os/rm deb-p)
  true)"

wait_check "M4-T3: watch entry removed after file deletion" \
  '(nil? (get config/watches (string (os/getenv "XDG_CONFIG_HOME") "/verso/lisp/m4t3_deb.janet")))'

# ---------- M4-T5: config/finalize and single-fire callbacks ----------

check "M4-T5: config/finalize fires changed callbacks once in sorted order, no-ops on repeat, and wraps apply-init-opts" "(do
  (def spy-calls @[])
  (config/defgroup :m4t5
    {:doc \"M4-T5 finalize test\"
     :options
     {:z-opt {:default 10 :type :int
              :on-change (fn [v old w] (array/push spy-calls [:z v old w]))}
      :a-opt {:default \"init\" :type :string
              :on-change (fn [v old w] (array/push spy-calls [:a v old w]))}
      :untouched {:default 7 :type :int
                  :on-change (fn [v old w] (array/push spy-calls [:untouched v old w]))}}})

  # Spy on batch :on-theme-change and :on-opt-change hooks across multiple theme/view leaves
  (var theme-calls 0)
  (def opt-hooks @[])
  (hook/add :on-theme-change :m4t5/theme-spy (fn [_] (+= theme-calls 1)))
  (hook/add :on-opt-change :m4t5/opt-spy (fn [k _] (array/push opt-hooks k)))

  (def init-p (string \"$TMP_ROOT/m4t5_init.janet\"))
  (spit init-p (string
    \"(set-opt :m4t5/z-opt 22)\\n\"
    \"(set-opt :m4t5/a-opt \\\"changed\\\")\\n\"
    \"(set-opt :theme/palette/base0B \\\"#abcdef\\\")\\n\"
    \"(set-opt :ui/typography/size-text 16)\\n\"
    \"(set-opt :ui/navigation/zoom-step 1.25)\\n\"))

  (defer (do
           (config/unwatch init-p)
           (hook/remove :on-theme-change :m4t5/theme-spy)
           (hook/remove :on-opt-change :m4t5/opt-spy)
           (set-opt :m4t5/z-opt 10)
           (set-opt :m4t5/a-opt \"init\")
           (config/reset-group :theme/palette)
           (set-opt :ui/typography/size-text 13.5)
           (set-opt :ui/navigation/zoom-step 1.15)
           (try (os/rm init-p) ([_ _] nil)))
    # 1. Load init: callbacks fire in sorted order once each; two theme leaves batch into one theme/load
    (def r1 (config/load-file init-p {:reset-opts? true :watch? false :quiet? true}))
    (assert (true? (r1 :ok)))
    (assert (deep= spy-calls @[[:a \"changed\" \"init\" :global] [:z 22 10 :global]]))
    (assert (= theme-calls 1))
    (assert (= (length (filter |(= $ :ui/navigation/zoom-step) opt-hooks)) 1))
    # 2. Re-running config/finalize or config/apply-init-opts with no changes fires nothing
    (array/clear spy-calls)
    (array/clear opt-hooks)
    (set theme-calls 0)
    (assert (empty? (config/finalize)))
    (assert (empty? (config/apply-init-opts)))
    (assert (empty? spy-calls))
    (assert (empty? opt-hooks))
    (assert (= theme-calls 0))
    # 3. Updating init fires only the modified leaf with (new prev :global)
    (spit init-p (string
      \"(set-opt :m4t5/z-opt 99)\\n\"
      \"(set-opt :m4t5/a-opt \\\"changed\\\")\\n\"
      \"(set-opt :theme/palette/base0B \\\"#abcdef\\\")\\n\"
      \"(set-opt :ui/typography/size-text 16)\\n\"
      \"(set-opt :ui/navigation/zoom-step 1.25)\\n\"))
    (def r2 (config/reload-file init-p {:reset-opts? true :watch? false :quiet? true}))
    (assert (true? (r2 :ok)))
    (assert (deep= spy-calls @[[:z 99 22 :global]]))
    (assert (= theme-calls 0))
    # 4. Removing options from init reverts them to default and fires once with (default prev :global)
    (array/clear spy-calls)
    (array/clear opt-hooks)
    (spit init-p \"# empty\\n\")
    (def r3 (config/reload-file init-p {:reset-opts? true :watch? false :quiet? true}))
    (assert (true? (r3 :ok)))
    (assert (deep= spy-calls @[[:a \"init\" \"changed\" :global] [:z 10 99 :global]]))
    (assert (= theme-calls 1)))
  true)"

# ---------- M4-T6: Real -q / --no-init, --debug-init, --init-file CLI flags ----------

check_m4t6_flags() {
  local q_xdg="$TMP_ROOT/q_xdg"
  mkdir -p "$q_xdg"
  # 1. verso --daemon -q forwards --no-init, skips user init & does not touch lisp/ or init.janet
  if XDG_CONFIG_HOME="$q_xdg" "$BIN" --daemon --socket "$TMP_ROOT/q.sock" -q >"$TMP_ROOT/q.out" 2>"$TMP_ROOT/q.err"; then
    local q_res
    q_res=$("$BIN" --client --socket "$TMP_ROOT/q.sock" -e '(do (def o (sys/cli/opts)) (and (true? (o :no-init)) (= (get-opt :theme/name) :dark)))' 2>/dev/null || true)
    "$BIN" --stop --socket "$TMP_ROOT/q.sock" >/dev/null 2>&1 || true
    if [[ "$q_res" == "true" && ! -e "$q_xdg/verso/init.janet" && ! -e "$q_xdg/verso/lisp" ]]; then
      pass "M4-T6: -q skips user init, does not create init.janet or lisp/, keeps defaults"
    else
      bad "M4-T6: -q skips user init, does not create init.janet or lisp/, keeps defaults" "res=[$q_res] files=$(ls -la "$q_xdg/verso" 2>/dev/null || true)"
    fi
  else
    bad "M4-T6: -q daemon start failed" "$(cat "$TMP_ROOT/q.err")"
  fi

  # 2. --no-init + --init-file ignores poisoned init file completely
  cat > "$TMP_ROOT/poison_init.janet" <<'EOF'
(set-opt :theme/name :light)
(error "poison-init-must-not-run")
EOF
  if XDG_CONFIG_HOME="$q_xdg" "$BIN" --daemon --socket "$TMP_ROOT/qp.sock" --no-init --init-file "$TMP_ROOT/poison_init.janet" >"$TMP_ROOT/qp.out" 2>"$TMP_ROOT/qp.err"; then
    local qp_res
    qp_res=$("$BIN" --client --socket "$TMP_ROOT/qp.sock" -e '(and (= (get-opt :theme/name) :dark) (nil? config/init-error))' 2>/dev/null || true)
    "$BIN" --stop --socket "$TMP_ROOT/qp.sock" >/dev/null 2>&1 || true
    if [[ "$qp_res" == "true" ]]; then
      pass "M4-T6: --no-init prevents loading even an explicit --init-file"
    else
      bad "M4-T6: --no-init prevents loading even an explicit --init-file" "res=[$qp_res]"
    fi
  else
    bad "M4-T6: --no-init + --init-file daemon start failed" "$(cat "$TMP_ROOT/qp.err")"
  fi

  # 3. --debug-init prints Janet stack + filename/line on broken init and stays running on defaults
  cat > "$TMP_ROOT/dbg_broken.janet" <<'EOF'
(defn broken-inner []
  (error "dbg-boom"))
(broken-inner)
EOF
  setsid "$BIN" --daemon-child --socket "$TMP_ROOT/dbg.sock" --debug-init --init-file "$TMP_ROOT/dbg_broken.janet" >"$TMP_ROOT/dbg.out" 2>"$TMP_ROOT/dbg.err" < /dev/null &
  local dbg_pid=$!
  local dbg_ready=0
  for _ in $(seq 1 100); do
    kill -0 "$dbg_pid" 2>/dev/null || break
    if [[ "$("$BIN" --client --socket "$TMP_ROOT/dbg.sock" -e 'true' 2>/dev/null || true)" == "true" ]]; then
      dbg_ready=1
      break
    fi
    sleep "$POLL_DELAY"
  done
  if [[ "$dbg_ready" -eq 1 ]]; then
    local dbg_ok
    dbg_ok=$("$BIN" --client --socket "$TMP_ROOT/dbg.sock" -e '(and (true? config/debug-init) (table? config/init-error) (= (get-opt :theme/name) :dark))' 2>/dev/null || true)
    "$BIN" --stop --socket "$TMP_ROOT/dbg.sock" >/dev/null 2>&1 || true
    wait_for_no_process "$dbg_pid" 40 || kill -9 "$dbg_pid" 2>/dev/null || true
    if [[ "$dbg_ok" == "true" ]] && grep -q "dbg_broken.janet" "$TMP_ROOT/dbg.err" && grep -q "broken-inner" "$TMP_ROOT/dbg.err"; then
      pass "M4-T6: --debug-init prints stack and file/line on broken init and stays up with defaults"
    else
      bad "M4-T6: --debug-init prints stack and file/line on broken init and stays up with defaults" "ok=[$dbg_ok] err=$(cat "$TMP_ROOT/dbg.err")"
    fi
  else
    kill -9 "$dbg_pid" 2>/dev/null || true
    bad "M4-T6: --debug-init daemon failed to start" "$(cat "$TMP_ROOT/dbg.err")"
  fi

  # 4. --init-file custom loads user init and runs startup config/finalize
  cat > "$TMP_ROOT/cust_init.janet" <<'EOF'
(set-opt :keys/hints-delay-ms 155)
EOF
  if XDG_CONFIG_HOME="$q_xdg" "$BIN" --daemon --socket "$TMP_ROOT/cust.sock" --init-file "$TMP_ROOT/cust_init.janet" >"$TMP_ROOT/cust.out" 2>"$TMP_ROOT/cust.err"; then
    local cust_ok
    cust_ok=$("$BIN" --client --socket "$TMP_ROOT/cust.sock" -e '(= modes/key-hints-delay-ms 155)' 2>/dev/null || true)
    "$BIN" --stop --socket "$TMP_ROOT/cust.sock" >/dev/null 2>&1 || true
    if [[ "$cust_ok" == "true" ]]; then
      pass "M4-T6: --init-file custom loads and applies startup option callbacks once"
    else
      bad "M4-T6: --init-file custom loads and applies startup option callbacks once" "ok=[$cust_ok]"
    fi
  else
    bad "M4-T6: --init-file custom daemon start failed" "$(cat "$TMP_ROOT/cust.err")"
  fi
}

check_m4t6_flags

# ---------- M4-T7: Policy validation (config/check, --check-config, --json) ----------

check "M4-T7: clean config/check passes and dry-run config/check catches all findings without polluting live state" "(do
  (def clean-res (config/check))
  (assert (true? (clean-res :ok)))
  (assert (empty? (clean-res :errors)))

  (defmode :m4t7/redef-mode {:priority 300 :keymap @{\"q\" \"describe/function\"}})
  (def dup-dir (string \"$TMP_ROOT/m4t7_dup_lp\"))
  (try (os/mkdir dup-dir) ([_ _] nil))
  (spit (string dup-dir \"/my_layout_dup.janet\") \"(feature/provide :m4t7/dup)\\n\")
  (spit (string \"$XDG_CONFIG_HOME/verso/lisp/m4t7_dup_shadow.janet\") \"(feature/provide :m4t7/dup)\\n\")
  (def prev-lp (os/getenv \"VERSO_LOAD_PATH\"))
  (os/setenv \"VERSO_LOAD_PATH\" dup-dir)

  (def dry-p (string \"$TMP_ROOT/m4t7_dry.janet\"))
  (spit dry-p (string
    \"(set-opt :m4t7/unknown-opt 42)\\n\"
    \"(set-opt :ui/chrome/overlay-width \\\"not-a-num\\\")\\n\"
    \"(keymap/bind (keymap/global) \\\"F12\\\" \\\"m4t7/missing-cmd\\\")\\n\"
    \"(keymap/bind (keymap/global) \\\"F11\\\" \\\"describe/function\\\")\\n\"
    \"(defmode :m4t7/conflict-mode {:priority 500 :keymap @{\\\"F11\\\" \\\"config/reload\\\"}})\\n\"
    \"(mode/enable \" $B1 \" :m4t7/conflict-mode)\\n\"
    \"(defmode :m4t7/redef-mode {:priority 450 :keymap @{\\\"q\\\" \\\"describe/function\\\"}})\\n\"
    \"(advice/add \\\"m4t7/missing-advice-target\\\" :before :m4t7/adv (fn [_] nil))\\n\"
    \"(hook/add :m4t7/undoc-hook :h1 (fn [] nil))\\n\"
    \"(sys/binding/set \\\"auto-rule/registry\\\" @{:bad-rule @{:modes @[:m4t7/no-mode] :options @{:m4t7/bad-rule-opt true}}} {:allow-new true})\\n\"
    \"(feature/require :m4t7_dup_shadow)\\n\"
    \"(feature/provide :m4t7/dup \\\"\" dup-dir \"/other.janet\\\")\\n\"))

  (def gm-snap (keymap/bindings (keymap/global) false))
  (defer (do
           (os/setenv \"VERSO_LOAD_PATH\" prev-lp)
           (put features/duplicate-paths :m4t7/dup nil)
           (sys/binding/set \"auto-rule/registry\" nil)
           (try (os/rm (string \"$XDG_CONFIG_HOME/verso/lisp/m4t7_dup_shadow.janet\")) ([_ _] nil))
           (try (os/rm dry-p) ([_ _] nil)))
    (def chk (config/check {:path dry-p :bid $B1}))
    (assert (false? (chk :ok)))
    (def err-cats @{})
    (each e (chk :errors) (put err-cats (e :category) true))
    (def warn-cats @{})
    (each w (chk :warnings) (put warn-cats (w :category) true))
    (assert (true? (get err-cats :unknown-option)))
    (assert (true? (get err-cats :invalid-option-value)))
    (assert (true? (get err-cats :missing-command)))
    (assert (true? (get err-cats :missing-advice-target)))
    (assert (true? (get err-cats :missing-rule-target)))
    (assert (true? (get warn-cats :keymap-conflict)))
    (assert (true? (get warn-cats :duplicate-mode)))
    (assert (true? (get warn-cats :undocumented-hook)))
    (assert (true? (get warn-cats :duplicate-feature)))
    # Dry-run check rolled back all mutations cleanly
    (assert (nil? (get modes/global-map \"F12\")))
    (assert (nil? (get modes/registry :m4t7/conflict-mode)))
    (assert (= (get-in modes/registry [:m4t7/redef-mode :priority]) 300))
    (assert (nil? (get hook/table :m4t7/undoc-hook)))
    (assert (nil? (get advice/table \"m4t7/missing-advice-target\")))
    (assert (= (length gm-snap) (length (keymap/bindings (keymap/global) false))))

    # Syntax-error file detection
    (def syn-p (string \"$TMP_ROOT/m4t7_syn.janet\"))
    (spit syn-p \"(error \\\"m4t7-syntax-fail\\\")\\n\")
    (defer (try (os/rm syn-p) ([_ _] nil))
      (def syn-chk (config/check {:path syn-p}))
      (assert (false? (syn-chk :ok)))
      (assert (not (nil? (find |(= ($ :category) :syntax-error) (syn-chk :errors)))))))
  true)"

check_m4t7_cli() {
  local chk_xdg="$TMP_ROOT/chk_xdg"
  mkdir -p "$chk_xdg"
  cat > "$TMP_ROOT/chk_clean.janet" <<'EOF'
(set-opt :theme/name :dark)
EOF
  cat > "$TMP_ROOT/chk_bad.janet" <<'EOF'
(set-opt :no/such/option-m4t7 true)
(keymap/bind (keymap/global) "F12" "m4t7/missing-cmd")
EOF

  local out_clean="" rc_clean=0
  out_clean=$(XDG_CONFIG_HOME="$chk_xdg" "$BIN" --check-config --init-file "$TMP_ROOT/chk_clean.janet" 2>&1 >/dev/null) || rc_clean=$?
  if [[ "$rc_clean" -eq 0 ]] && grep -q "verso config check: OK" <<<"$out_clean"; then
    pass "M4-T7: --check-config exits 0 on clean init and prints OK report"
  else
    bad "M4-T7: --check-config exits 0 on clean init and prints OK report" "rc=$rc_clean out=$out_clean"
  fi

  local out_cjson="" rc_cjson=0
  out_cjson=$(XDG_CONFIG_HOME="$chk_xdg" "$BIN" --check-config --json --init-file "$TMP_ROOT/chk_clean.janet" 2>&1 >/dev/null) || rc_cjson=$?
  local cjson_line
  cjson_line=$(grep -E '^\{' <<<"$out_cjson" | tail -n 1 || true)
  printf '%s\n' "$cjson_line" > "$TMP_ROOT/cjson.txt"
  local cjson_ok
  cjson_ok=$(ev "(let [d (json/value/decode (slurp \"$TMP_ROOT/cjson.txt\"))] (and (true? (d :ok)) (empty? (d :errors))))" 2>/dev/null || true)
  if [[ "$rc_cjson" -eq 0 && "$cjson_ok" == "true" ]]; then
    pass "M4-T7: --check-config --json exits 0 with valid JSON on clean init"
  else
    bad "M4-T7: --check-config --json exits 0 with valid JSON on clean init" "rc=$rc_cjson json=[$cjson_line] dec=[$cjson_ok]"
  fi

  local out_bad="" rc_bad=0
  out_bad=$(XDG_CONFIG_HOME="$chk_xdg" "$BIN" --check-config --init-file "$TMP_ROOT/chk_bad.janet" 2>&1 >/dev/null) || rc_bad=$?
  if [[ "$rc_bad" -ne 0 ]] && grep -q "verso config check: FAIL" <<<"$out_bad"; then
    pass "M4-T7: --check-config exits non-zero on broken init and prints FAIL report"
  else
    bad "M4-T7: --check-config exits non-zero on broken init and prints FAIL report" "rc=$rc_bad out=$out_bad"
  fi

  local out_bjson="" rc_bjson=0
  out_bjson=$(XDG_CONFIG_HOME="$chk_xdg" "$BIN" --check-config --json --init-file "$TMP_ROOT/chk_bad.janet" 2>&1 >/dev/null) || rc_bjson=$?
  local bjson_line
  bjson_line=$(grep -E '^\{' <<<"$out_bjson" | tail -n 1 || true)
  printf '%s\n' "$bjson_line" > "$TMP_ROOT/bjson.txt"
  local bjson_ok
  bjson_ok=$(ev "(let [d (json/value/decode (slurp \"$TMP_ROOT/bjson.txt\"))] (and (false? (d :ok)) (>= (length (d :errors)) 2)))" 2>/dev/null || true)
  if [[ "$rc_bjson" -ne 0 && "$bjson_ok" == "true" ]] && grep -q 'unknown-option' <<<"$bjson_line" && grep -q 'missing-command' <<<"$bjson_line"; then
    pass "M4-T7: --check-config --json exits non-zero with valid JSON errors on broken init"
  else
    bad "M4-T7: --check-config --json exits non-zero with valid JSON errors on broken init" "rc=$rc_bjson json=[$bjson_line] dec=[$bjson_ok]"
  fi
}

check_m4t7_cli

assert_alive "final"
exit "$FAILED"
