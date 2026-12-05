# runtime/core/commands.janet — Command Objects, Typed Args, History & Dispatch
# Ownership: global command registry & command invocation history.
# Public API: defcommand, defcmd, defcmd-meta, commands/register, commands/has-flag?,
#             commands/set-key-hint, commands/collect-args, commands/call, commands/invoke,
#             commands/invoke-interactive, commands/run, commands/repeat, commands/history,
#             commands/list, commands/registry, commands/key-hints.

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/errors :prefix "")
(import core/vars :prefix "")
(import ui/prompt :prefix "")
(import core/history :prefix "")

(def commands/registry @{})
# Derived projection of the authoritative registry `:hint` values. Kept as a
# live table for readers (e.g. modes.janet) that still call
# `(get commands/key-hints name)`; `commands/register` and
# `commands/set-key-hint` keep it in sync. Do not treat it as a source of truth.
(def commands/key-hints @{})
(var commands/open-path nil)
(var commands/file-browser nil)
(var commands/search-status-fn nil)
(var commands/advice-apply-fn nil)
(var commands/last-invocation nil)
(def commands/history-ring @[])
(def commands/max-history 200)

(defn commands/set-advice-fn
  "Register the advice application callback `(fn [name base-fn args] ...)`."
  [f]
  (set commands/advice-apply-fn f))

(defn commands/register
  "Register a command. `opts` is optional and may carry `:module`, `:version`,
  `:flags` (a set/array of keywords), `:hint`, `:args` / `:arg-spec`, `:arg-source`,
  and `:keymap`. All metadata is stored on the registry entry, which is the
  single source of truth for command metadata."
  [name desc func &opt opts]
  (def k (string name))
  (def meta (or opts @{}))
  (def hint (or (get meta :hint) ""))
  (def prev (get commands/registry k))
  (def arg-spec (or (get meta :args) (get meta :arg-spec) @[]))
  (def arg-source (or (get meta :arg-source) :interactive))
  (put commands/registry k @{:name k
                            :desc (or desc "")
                            :fn func
                            :module (get meta :module)
                            :version (get meta :version)
                            :flags (or (get meta :flags) {})
                            :hint hint
                            :arg-spec arg-spec
                            :arg-source arg-source
                            :keymap (get meta :keymap)
                            :advice (or (when prev (get prev :advice)) @[])})
  (put commands/key-hints k hint)
  k)

(defmacro defcommand
  "Define a global interactive command with rich metadata opts (`:doc`, `:args`, `:arg-source`, `:module`, `:version`, `:flags`, `:hint`)."
  [name opts args & body]
  (def name-str (string name))
  ~(upscope
     (defn ,name ,args ,;body)
     (let [m (merge @{} (or ,opts {}))]
       (def d (or (get m :doc) (get m :desc) ""))
       (commands/register ,name-str d ,name m))))

(defmacro defcmd
  "Define a global interactive command registered for M-x and keybindings."
  [name desc args & body]
  ~(defcommand ,name {:doc ,desc :args @[]} ,args ,;body))

(defmacro defcmd-meta
  "Like `defcmd`, but also registers metadata for the command:
  `(defcmd-meta name desc args {:module \"m\" :version \"1\" :flags {:safe true} :hint \"k\"} & body)`.
  `defcmd` is intentionally unchanged so its existing call sites stay valid."
  [name desc args opts & body]
  (def name-str (string name))
  ~(upscope (defn ,name ,args ,;body)
     (commands/register ,name-str ,desc ,name ,opts)))

(defn commands/has-flag?
  "Query a registered command's `:flags` metadata. Accepts set/table flags,
  array/tuple flags, and the default empty set."
  [name flag]
  (def flags (get (get commands/registry (string name)) :flags))
  (cond
    (or (table? flags) (struct? flags)) (if (get flags flag) true false)
    (or (array? flags) (tuple? flags)) (if (find |(= $ flag) flags) true false)
    true false))

(defn commands/set-key-hint
  "Update the display key-binding HINT string for CMD-NAME."
  [cmd-name key-str]
  (def k (string cmd-name))
  (def hint (or key-str ""))
  (when-let [entry (get commands/registry k)] (put entry :hint hint))
  (put commands/key-hints k hint))

(defn- eval-default [d]
  (if (or (function? d) (cfunction? d)) (d) d))

(defn- normalize-supplied [supplied]
  (cond
    (nil? supplied) @[]
    (indexed? supplied) @[;supplied]
    @[supplied]))

(defn- supplied-arg [supplied idx spec]
  (cond
    (nil? supplied)
    [false nil]
    (indexed? supplied)
    (if (< idx (length supplied))
      [true (supplied idx)]
      [false nil])
    (or (table? supplied) (struct? supplied))
    (let [ak (get spec :name)]
      (cond
        (and ak (has-key? supplied ak)) [true (get supplied ak)]
        (and ak (has-key? supplied (string ak))) [true (get supplied (string ak))]
        (and (= idx 0) (empty? supplied)) [false nil]
        [false nil]))
    (= idx 0) [true supplied]
    [false nil]))

(defn- prompt-spec-for-arg [entry idx spec]
  (def ptype (or (get spec :type) :string))
  (def pname (or (get spec :name) (string "arg" (+ idx 1))))
  (def ptext (string (or (get spec :prompt) pname)))
  (def out @{:prompt ptext
             :type ptype
             :history (or (get spec :history)
                          (keyword (string "prompt-" (entry :name) "-" pname)))})
  (when (has-key? spec :default)
    (put out :default (eval-default (get spec :default))))
  (when (has-key? spec :choices)
    (def raw-c (get spec :choices))
    (put out :choices (if (or (function? raw-c) (cfunction? raw-c)) (raw-c) raw-c)))
  (when-let [v (get spec :validate)] (put out :validate v))
  (when (has-key? spec :strict-yes-no) (put out :strict-yes-no (get spec :strict-yes-no)))
  out)

(defn- fire-command-error [name err]
  (try
    (hook/run :on-command-error (string name) (string err))
    ([_ _] nil)))

(defn commands/collect-args
  "Collect arguments described by ENTRY `:arg-spec`, using SUPPLIED first and prompting
   via `prompt/read` for missing interactive args, then invoke `(k args)`."
  [entry supplied k]
  (def arg-spec (or (get entry :arg-spec) @[]))
  (if (empty? arg-spec)
    (k (normalize-supplied supplied))
    (let [n (length arg-spec)
          source-mode (get entry :arg-source :interactive)]
      (defn step [i acc]
        (if (>= i n)
          (do
            (when (and (indexed? supplied) (> (length supplied) n))
              (for j n (length supplied)
                (array/push acc (supplied j))))
            (k acc))
          (let [spec (arg-spec i)
                [has? val] (supplied-arg supplied i spec)]
            (if has?
              (step (+ i 1) @[;acc val])
              (if (= source-mode :internal)
                (cond
                  (has-key? spec :default)
                  (step (+ i 1) @[;acc (eval-default (get spec :default))])
                  (true? (get spec :optional))
                  (step (+ i 1) @[;acc nil])
                  (let [msg (string "Missing required argument " (get spec :name i)
                                    " for internal command " (entry :name))]
                    (errors/report msg {:phase :command-args :command (entry :name)} nil :command-args)
                    (fire-command-error (entry :name) msg)
                    (error msg)))
                (cond
                  (and (true? (get spec :optional)) (nil? (get spec :prompt)))
                  (let [dv (when (has-key? spec :default) (eval-default (get spec :default)))]
                    (step (+ i 1) @[;acc dv]))
                  (let [pspec (prompt-spec-for-arg entry i spec)]
                    (prompt/read pspec
                      (fn [pval]
                        (unless (nil? pval)
                          (step (+ i 1) @[;acc pval]))))
                    nil)))))))
      (step 0 @[]))))

(defn- execute-entry [entry args interactive?]
  (def cname (entry :name))
  (def base-fn (entry :fn))
  (with-context {:command cname :command-args args}
    (var/with {"this-command" cname}
      (hook/run :before-command cname args)
      (def guarded
        (errors/guard {:phase :command :command cname}
          (fn []
            (if commands/advice-apply-fn
              (commands/advice-apply-fn cname base-fn args)
              (base-fn ;args)))))
      (var/set "last-command" cname :global)
      (set commands/last-invocation @{:name cname :args @[;args]})
      (when interactive?
        (def rec @{:name cname :args @[;args] :at (os/time)})
        (array/push commands/history-ring rec)
        (when (> (length commands/history-ring) commands/max-history)
          (array/remove commands/history-ring 0 (- (length commands/history-ring) commands/max-history)))
        (try (history/push :command cname rec) ([_ _] nil)))
      (unless (guarded :ok)
        (let [rec (get guarded :error)
              emsg (if (or (table? rec) (struct? rec)) (get rec :message) rec)]
          (fire-command-error cname (or emsg "command error"))))
      (def result (when (guarded :ok) (guarded :value)))
      (hook/run :after-command cname args result)
      result)))

(defn commands/call
  "Synchronously call command NAME with explicit ARGS. Raises a policy error if unknown
   or missing any required argument defined in `:arg-spec`."
  [name & args]
  (def k (string name))
  (def entry (get commands/registry k))
  (unless entry
    (def msg (string "Unknown command: " k))
    (errors/report msg {:phase :command :command k} nil :command)
    (fire-command-error k msg)
    (error msg))
  (def arg-spec (or (get entry :arg-spec) @[]))
  (if (empty? arg-spec)
    (execute-entry entry @[;args] false)
    (let [n (length arg-spec)
          final-args @[]]
      (for i 0 n
        (def spec (arg-spec i))
        (if (< i (length args))
          (do
            (def v (args i))
            (when (and (nil? v) (not (true? (get spec :optional))))
              (def msg (string "Missing required argument " (get spec :name i) " for command " k))
              (errors/report msg {:phase :command-args :command k} nil :command-args)
              (fire-command-error k msg)
              (error msg))
            (array/push final-args v))
          (cond
            (has-key? spec :default) (array/push final-args (eval-default (get spec :default)))
            (true? (get spec :optional)) (array/push final-args nil)
            (let [msg (string "Missing required argument " (get spec :name i) " for command " k)]
              (errors/report msg {:phase :command-args :command k} nil :command-args)
              (fire-command-error k msg)
              (error msg)))))
      (when (> (length args) n)
        (for j n (length args)
          (array/push final-args (args j))))
      (execute-entry entry final-args false))))

(defn commands/invoke
  "Invoke command NAME with optional SUPPLIED args and OPTS (`:count`, `:interactive`).
   Runs synchronously when all required args are supplied; prompts interactively for
   missing args. For prompting commands with prefix count N, prompts once and executes N times."
  [name &opt supplied opts]
  (def k (string name))
  (def entry (get commands/registry k))
  (if (nil? entry)
    (do
      (def msg (string "Unknown command: " k))
      (try (ui/notification/send :warn msg) ([_ _] nil))
      (errors/report msg {:phase :command :command k} nil :command)
      (fire-command-error k msg)
      nil)
    (let [o (or opts {})
          interactive? (if (has-key? o :interactive) (not (or (nil? (get o :interactive)) (false? (get o :interactive)))) true)
          raw-cnt (or (get o :count) 1)
          repeat-count (max 1 (min 100 (math/round raw-cnt)))]
      (commands/collect-args entry supplied
        (fn [final-args]
          (var last-val nil)
          (for i 0 repeat-count
            (set last-val (execute-entry entry final-args (and interactive? (= i 0)))))
          last-val)))))

(defn commands/invoke-interactive
  "Invoke command NAME interactively, prompting for any missing declared arguments."
  [name &opt opts]
  (commands/invoke name @[] (merge (or opts {}) {:interactive true})))

(defn commands/run
  "Execute command NAME synchronously with optional ARGS through `commands/invoke`."
  [name & args]
  (commands/invoke name args {:interactive false}))

(defn commands/repeat
  "Repeat the most recently completed command invocation COUNT times (default 1)."
  [&opt count]
  (when-let [inv commands/last-invocation]
    (commands/invoke (inv :name) @[;(inv :args)] {:count (or count 1) :interactive true})))

(defn commands/alias
  "Register ALIAS-NAME as an interactive command forwarding to TARGET-NAME.
   Inherits `:arg-spec`, `:arg-source`, `:module`, `:version`, and `:hint`, marks
   `:flags` with `:alias-of`, and accepts an optional custom DESC."
  [alias-name target-name &opt desc]
  (def ak (string alias-name))
  (def tk (string target-name))
  (def target (get commands/registry tk))
  (unless target
    (error (string "commands/alias: unknown target command '" tk "'")))
  (def tdesc (or (get target :desc) ""))
  (def adesc (or desc (string "Alias of `" tk "`" (if (empty? tdesc) "" (string ": " tdesc)))))
  (def aflags (merge @{} (or (get target :flags) {}) @{:alias-of tk}))
  (commands/register ak adesc
    (fn [& args] (commands/call tk ;args))
    {:module (get target :module "alias")
     :version (get target :version)
     :flags aflags
     :hint (or (get target :hint) "")
     :arg-spec (or (get target :arg-spec) @[])
     :arg-source (get target :arg-source :interactive)}))

(defn commands/history
  "Return up to LIMIT (default 50) recent interactive command invocations, newest last."
  [&opt limit]
  (def lim (max 0 (math/round (or limit 50))))
  (def total (length commands/history-ring))
  (if (or (= lim 0) (= total 0))
    @[]
    (array/slice commands/history-ring (max 0 (- total lim)) total)))

(defn- format-arg-spec [arg-spec]
  (when (and (indexed? arg-spec) (> (length arg-spec) 0))
    (string "("
            (string/join
              (map (fn [sp]
                     (string (or (get sp :name) "arg") ":" (string (or (get sp :type) :string))))
                   arg-spec)
              " ")
            ")")))

(defn commands/list
  "Return a sorted array of `{:id :title :sub :hint :meta :flags}` command descriptors, optionally filtered by FILTER-PREFIX."
  [&opt filter-prefix]
  (def out @[])
  (eachp [_ entry] commands/registry
    (def nm (entry :name))
    (when (or (nil? filter-prefix) (string/has-prefix? filter-prefix nm))
      (def hint (or (get entry :hint) ""))
      (def desc (or (entry :desc) ""))
      (def arg-str (format-arg-spec (get entry :arg-spec)))
      (def sub (cond
                 (and arg-str (not (empty? desc))) (string arg-str " " desc)
                 arg-str arg-str
                 desc))
      (def raw-meta (if (empty? hint) desc (string "[" hint "] " desc)))
      (def meta (if (> (length raw-meta) 44) (string (string/slice raw-meta 0 41) "...") raw-meta))
      (array/push out {:id nm :title nm :sub sub :hint hint :meta meta :flags (get entry :flags)})))
  (sort out (fn [a b] (< (a :title) (b :title))))
  out)
