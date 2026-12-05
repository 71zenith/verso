# runtime/core/hooks.janet — Normal, Filter & Short-Circuit Hook Engine
# Ownership: global hook registry and optional scope-owned handler registrations.
# Public API: hook/define, hook/add, hook/remove, hook/enable, hook/disable,
#             hook/clear, hook/describe, hook/list, hook/run, hook/run-filter,
#             hook/run-until, hook/run-until-failure,
#             hooks/set-advice-fn, hooks/set-scope-fns, hooks/set-error-fn.

(import core/context :prefix "")

(def hook/table @{})
(def hook/defs @{})
(var hook/seq 0)
(var hooks/advice-apply-fn nil)
(var hooks/scope-alive-fn nil)
(var hooks/scope-register-fn nil)
(var hooks/scope-unregister-fn nil)
(var hooks/error-report-fn nil)

(defn hooks/set-advice-fn
  "Register an advice applicator `(fn [hook-name base-fn args] ...)`."
  [f]
  (set hooks/advice-apply-fn f))

(defn hooks/set-scope-fns
  "Inject scope liveness/registration callbacks from runtime/core/scope.janet."
  [alive-fn reg-fn unreg-fn]
  (set hooks/scope-alive-fn alive-fn)
  (set hooks/scope-register-fn reg-fn)
  (set hooks/scope-unregister-fn unreg-fn))

(defn hooks/set-error-fn
  "Inject structured error reporter `(fn [err context fib category] ...)`."
  [f]
  (set hooks/error-report-fn f))

(defn hook/define
  "Declare a documented hook NAME with DOC string and optional ARG-NAMES list."
  [name &opt doc arg-names]
  (put hook/defs name
       @{:name name
         :doc (string (or doc ""))
         :args (if arg-names @[;arg-names] @[])})
  name)

(defn- entry-sort-cmp [a b]
  (if (not= (a :priority) (b :priority))
    (< (a :priority) (b :priority))
    (< (or (a :order) 0) (or (b :order) 0))))

(defn- unregister-entry-scope! [e]
  (when (and hooks/scope-unregister-fn (get e :owner) (get e :scope-handle))
    (try (hooks/scope-unregister-fn (e :owner) (e :scope-handle)) ([_ _] nil))))

(defn hook/remove
  "Remove handler(s) matching ID from hook NAME (restricted to BUF when non-nil)."
  [name id &opt buf]
  (if-let [list (get hook/table name)]
    (let [kept @[]]
      (var removed false)
      (each e list
        (if (and (= (e :id) id) (or (nil? buf) (= (e :buf) buf)))
          (do
            (unregister-entry-scope! e)
            (set removed true))
          (array/push kept e)))
      (when removed (put hook/table name kept))
      removed)
    false))

(defn hook/add
  "Register a hook handler under `name` with unique `id`.
   Optional `opts`: {:buf buf-id :priority 50 :doc \"\" :once false :disabled false :owner scope-id}."
  [name id handler &opt opts]
  (default opts {})
  (def buf-id (get opts :buf nil))
  (def priority (or (get opts :priority) 50))
  (def doc (string (or (get opts :doc) "")))
  (def once? (true? (get opts :once false)))
  (def disabled? (true? (get opts :disabled false)))
  (def owner (get opts :owner nil))
  (if (and (not (nil? owner)) hooks/scope-alive-fn (not (hooks/scope-alive-fn owner)))
    nil
    (let [list (or (get hook/table name) @[])
          _ (put hook/table name list)
          order (++ hook/seq)
          entry @{:id id
                  :fn handler
                  :buf buf-id
                  :priority priority
                  :doc doc
                  :once once?
                  :disabled disabled?
                  :owner owner
                  :order order
                  :scope-handle nil}]
      (var replaced false)
      (for i 0 (length list)
        (let [old (list i)]
          (when (and (= (old :id) id) (= (old :buf) buf-id))
            (unregister-entry-scope! old)
            (put list i entry)
            (set replaced true))))
      (unless replaced
        (array/push list entry))
      (when (and (not (nil? owner)) hooks/scope-register-fn)
        (def sh [:hook name id buf-id order])
        (put entry :scope-handle sh)
        (hooks/scope-register-fn owner :hook sh (fn [_] (hook/remove name id buf-id))))
      (sort list entry-sort-cmp)
      id)))

(defn hook/enable
  "Enable (`true`, default) or disable (`false`) hook handler ID under NAME."
  [name id &opt bool]
  (def enabled? (if (nil? bool) true (not (false? bool))))
  (var updated false)
  (when-let [list (get hook/table name)]
    (each e list
      (when (= (e :id) id)
        (put e :disabled (not enabled?))
        (set updated true))))
  updated)

(defn hook/disable
  "Disable hook handler ID under NAME."
  [name id]
  (hook/enable name id false))

(defn hook/clear
  "Remove all handlers under hook NAME (or only handlers scoped to BUF)."
  [name &opt buf]
  (when-let [list (get hook/table name)]
    (if (nil? buf)
      (do
        (each e list (unregister-entry-scope! e))
        (put hook/table name @[]))
      (let [kept @[]]
        (each e list
          (if (= (e :buf) buf)
            (unregister-entry-scope! e)
            (array/push kept e)))
        (put hook/table name kept))))
  true)

(defn hook/list "Return registered hook entries for `name` or all hooks." [&opt name]
  (if name
    (or (get hook/table name) @[])
    hook/table))

(defn hook/describe
  "Return metadata and handler list for hook NAME."
  [name]
  (def def-spec (get hook/defs name))
  (def handlers
    (map (fn [e]
           @{:id (e :id)
             :priority (e :priority)
             :buf (e :buf)
             :disabled (true? (get e :disabled))
             :once (true? (get e :once))
             :owner (get e :owner)
             :doc (get e :doc "")
             :order (get e :order 0)})
         (hook/list name)))
  @{:name name
    :defined? (not (nil? def-spec))
    :doc (if def-spec (get def-spec :doc) "")
    :args (if def-spec @[;(get def-spec :args)] @[])
    :handlers handlers})

(defn- hook/live-bufs [] (try (buf/lifecycle/list) ([_ _] @[])))

(defn- hook/arg-buf-id [a live]
  "Return a live buffer id described by argument A, if any. Buffer ids may be
   passed directly, carried in a `:buf`/`:buf-id` field, or implied by a frame
   id (the buffer in that frame's focused pane)."
  (cond
    (and (number? a) (find |(= $ a) live)) a
    (or (table? a) (struct? a))
    (let [b (or (get a :buf) (get a :buf-id))]
      (when (and (number? b) (find |(= $ b) live)) b))
    (number? a)
    (try
      (when-let [pid (frame/focus/pane a)
                 bid (pane/buffer/get pid)]
        (when (find |(= $ bid) live)) bid)
      ([_ _] nil))
    true nil))

(defn- prune-dead-owners! [name list]
  (when (and hooks/scope-alive-fn
             (some (fn [e]
                     (and (not (nil? (get e :owner)))
                          (not (hooks/scope-alive-fn (e :owner)))))
                   list))
    (def kept (filter (fn [e]
                        (or (nil? (get e :owner))
                            (hooks/scope-alive-fn (e :owner))))
                      list))
    (put hook/table name kept)
    kept))

(defn- matching-entries [name args]
  "Return enabled handlers for NAME that match the buffer scope of ARGS and have live owners."
  (if-let [raw-list (get hook/table name)]
    (let [list (or (prune-dead-owners! name raw-list) raw-list)
          enabled (filter |(not (true? (get $ :disabled))) list)]
      (if (not (some |(not (nil? ($ :buf))) enabled))
        @[;enabled]
        (let [live (hook/live-bufs)
              maybe-buf (first (filter identity (map |(hook/arg-buf-id $ live) args)))]
          (filter (fn [e]
                    (or (nil? (e :buf))
                        (and (not (nil? maybe-buf)) (= (e :buf) maybe-buf))))
                  enabled))))
    @[]))

(defn- hook/context-buf-id [args]
  "Resolve the buffer id for dynamic context binding in `hook/run` / `hook/run-filter`."
  (when (> (length args) 0)
    (def live (hook/live-bufs))
    (or (first (filter identity
                 (map (fn [a]
                        (when (or (table? a) (struct? a))
                          (def b (or (get a :buf) (get a :buf-id)))
                          (when (and (number? b) (find |(= $ b) live)) b)))
                      args)))
        (hook/arg-buf-id (first args) live))))

(defn- log-hook-error [name entry err fib]
  (def msg (string/format "hook %v (%v) error: %v" name (entry :id) err))
  (if (and hooks/error-report-fn (not= name :on-error))
    (try
      (hooks/error-report-fn err @{:phase :hook :hook name :id (entry :id)} fib :hook)
      ([_ _] (eprintf "%s\n" msg)))
    (if-let [log-fn (dyn :verso/log-fn)]
      (try (log-fn :error msg) ([_ _] (eprintf "%s\n" msg)))
      (eprintf "%s\n" msg))))

(defn- remove-entry-identity! [name target-entry]
  (when-let [list (get hook/table name)]
    (def kept (filter |(not= $ target-entry) list))
    (when (< (length kept) (length list))
      (unregister-entry-scope! target-entry)
      (put hook/table name kept))))

(defn hook/run "Run all matching normal hooks for `name` in ascending priority order." [name & args]
  (defn runner [& run-args]
    (def entries (matching-entries name run-args))
    (def ctx-buf (hook/context-buf-id run-args))
    (defn run-all []
      (each entry entries
        (try
          (do
            ((entry :fn) ;run-args)
            (when (true? (get entry :once))
              (remove-entry-identity! name entry)))
          ([err fib]
           (log-hook-error name entry err fib)))))
    (if ctx-buf
      (context/with-buffer ctx-buf (run-all))
      (run-all))
    nil)
  (if (and hooks/advice-apply-fn (not= name :on-error))
    (hooks/advice-apply-fn name runner args)
    (runner ;args)))

(defn- hook/acc-snapshot
  "Shallow snapshot of a table accumulator so a filter that mutates it in place
   before throwing can be rolled back to the last good value." [acc]
  (if (table? acc) (table/clone acc) acc))

(defn hook/run-filter
  "Thread `value` through matching filter hooks for `name`, returning the final value."
  [name value & args]
  (defn runner [init-val & run-args]
    (var acc init-val)
    (def entries (matching-entries name run-args))
    (def ctx-buf (hook/context-buf-id run-args))
    (defn run-all []
      (each entry entries
        (def before (hook/acc-snapshot acc))
        (try
          (do
            (set acc ((entry :fn) acc ;run-args))
            (when (true? (get entry :once))
              (remove-entry-identity! name entry)))
          ([err fib]
           (set acc before)
           (log-hook-error name entry err fib)))))
    (if ctx-buf
      (context/with-buffer ctx-buf (run-all))
      (run-all))
    acc)
  (if hooks/advice-apply-fn
    (hooks/advice-apply-fn name runner @[value ;args])
    (runner value ;args)))

(defn hook/run-until
  "Run matching handlers for NAME until `(PRED result)` returns truthy; returns that result or nil."
  [name pred & args]
  (def test-pred (or pred identity))
  (defn runner [& run-args]
    (def entries (matching-entries name run-args))
    (def ctx-buf (hook/context-buf-id run-args))
    (defn run-all []
      (prompt :matched
        (each entry entries
          (try
            (let [res ((entry :fn) ;run-args)]
              (when (true? (get entry :once))
                (remove-entry-identity! name entry))
              (when (test-pred res)
                (return :matched res)))
            ([err fib]
             (log-hook-error name entry err fib))))
        nil))
    (if ctx-buf
      (context/with-buffer ctx-buf (run-all))
      (run-all)))
  (if (and hooks/advice-apply-fn (not= name :on-error))
    (hooks/advice-apply-fn name runner args)
    (runner ;args)))

(defn hook/run-until-failure
  "Run matching handlers for NAME, stopping if any handler throws or returns false/nil.
   Returns true if all handlers succeeded with truthy values, else false."
  [name & args]
  (defn runner [& run-args]
    (def entries (matching-entries name run-args))
    (def ctx-buf (hook/context-buf-id run-args))
    (defn run-all []
      (prompt :failed
        (each entry entries
          (try
            (let [res ((entry :fn) ;run-args)]
              (when (true? (get entry :once))
                (remove-entry-identity! name entry))
              (unless res
                (return :failed false)))
            ([err fib]
             (log-hook-error name entry err fib)
             (return :failed false))))
        true))
    (if ctx-buf
      (context/with-buffer ctx-buf (run-all))
      (run-all)))
  (if (and hooks/advice-apply-fn (not= name :on-error))
    (hooks/advice-apply-fn name runner args)
    (runner ;args)))

# Standard hook definitions (documentation & argument signatures).
(hook/define :before-command "Fired before command execution." [:name :args])
(hook/define :after-command "Fired after command execution." [:name :args :result])
(hook/define :on-error "Fired when a policy error is reported." [:err :context])
(hook/define :on-policy-warning "Fired when a policy warning is emitted." [:message :context])
(hook/define :on-mode-change "Fired when a mode is enabled or disabled on a buffer." [:buf-id :mode :enabled?])
(hook/define :on-scope-close "Fired after a resource scope closes." [:kind :id])
(hook/define :on-daemon-start "Fired once after daemon startup." [])
(hook/define :on-daemon-quit "Fired when the daemon shuts down." [])
(hook/define :on-frame-new "Fired when a frame window is created." [:frame-id])
(hook/define :on-frame-close "Fired when a frame window is destroyed." [:frame-id])
(hook/define :on-pane-new "Fired when a pane split is created." [:pane-id :frame-id])
(hook/define :on-pane-close "Fired when a pane is closed." [:pane-id])
(hook/define :on-buffer-create "Fired when any buffer is created." [:buf-id])
(hook/define :on-buf-switch "Fired when a pane displays or focuses a buffer." [:buf-id])
(hook/define :on-buf-close "Fired when a buffer is destroyed." [:buf-id])
(hook/define :on-doc-open "Fired when an unlocked document opens." [:buf-id :path])
(hook/define :on-doc-close "Fired when a document closes." [:buf-id :path])
(hook/define :on-page-turn "Fired when a document page changes." [:buf-id :page])
(hook/define :on-theme-change "Fired after a theme finishes loading." [:theme])
(hook/define :on-header-refresh "Fired to refresh frame header/modeline chrome." [])
(hook/define :filter-modeline "Filter hook building left/center/right modeline segments." [:segs :frame-id])
(hook/define :on-selection "Fired when a mouse text selection updates." [:buf-id :text :page :range])
(hook/define :on-selection-clear "Fired when a selection clears." [:buf-id])
(hook/define :on-canvas-resize "Fired when a canvas view resizes." [:buf-id :width :height])
(hook/define :on-zen-toggle "Fired when zen mode toggles on a frame." [:frame-id :entering?])
(hook/define :on-cancel "Legacy cancellation hook." [:handled :frame-id :key :capture? :popover? :overlay?])
# Previously live hooks declared for metadata / config/check completeness:
(hook/define :on-word-hover "Fired when the pointer hovers over a document word." [:buf-id :word :bbox])
(hook/define :on-link-click "Fired when a document link is single-clicked." [:buf-id :link])
(hook/define :on-link-activate "Fired when a document link is activated." [:buf-id :link])
(hook/define :on-opt-change "Fired after a configuration option value changes." [:key :value])
(hook/define :on-job-done "Fired when a background job completes." [:job-id :result])
(hook/define :on-job-error "Fired when a background job fails." [:job-id :err])
(hook/define :on-jump-record "Fired when a footnote jump records a return point." [:buf-id])
(hook/define :on-discord-opt-change "Fired when a Discord RPC configuration option changes." [:key :value])
# M6-T2 additive event surface:
(hook/define :on-frame-focus "Fired when the active frame focus changes." [:frame-id])
(hook/define :on-frame-resize "Fired (coalesced) when a frame size changes." [:frame-id :width :height])
(hook/define :on-pane-focus "Fired when the focused pane changes." [:pane-id])
(hook/define :on-pane-layout "Fired when a frame's pane split layout changes." [:frame-id])
(hook/define :on-buffer-attach "Fired when a buffer is attached to a pane." [:buf-id :pane-id])
(hook/define :on-buffer-detach "Fired when a buffer is detached from a pane." [:buf-id :pane-id])
(hook/define :on-before-buffer-close "Fired before buffer close policy runs." [:buf-id])
(hook/define :on-doc-load "Fired when a document backend finishes loading or reloading." [:buf-id :path])
(hook/define :on-doc-load-error "Fired when opening or reloading a document fails." [:buf-id :path :err])
(hook/define :on-zoom "Fired when a document view zoom level changes." [:buf-id :zoom])
(hook/define :on-scroll "Fired (coalesced) when a document view scrolls." [:buf-id :x :y])
(hook/define :on-key-raw "Observational key press event fired before input/handle; cannot consume keys." [:frame-id :key])
(hook/define :on-command-error "Fired when a command invocation fails." [:name :err])
