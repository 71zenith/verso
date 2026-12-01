# runtime/hooks.janet — Normal & Filter Hook Engine

(import context :prefix "")

(def hook/table @{})
(var hooks/advice-apply-fn nil)

(defn hooks/set-advice-fn
  "Register an advice applicator `(fn [hook-name base-fn args] ...)`."
  [f]
  (set hooks/advice-apply-fn f))

(defn hook/add
  "Register a hook handler under `name` with unique `id`.
   Optional `opts`: {:buf buf-id :priority 50}." [name id handler &opt opts] (default opts {})
  (def buf-id (get opts :buf nil)) (def priority (get opts :priority 50))
  (def list (or (get hook/table name) @[])) (put hook/table name list) (var replaced false)
  (for i 0 (length list) (let [entry (list i)] (when (and (= (entry :id) id) (= (entry :buf) buf-id))
        (put list i {:id id :fn handler :buf buf-id :priority priority}) (set replaced true))))
  (unless replaced (array/push list {:id id :fn handler :buf buf-id :priority priority}))
  (sort list (fn [a b] (< (a :priority) (b :priority)))) id)

(defn hook/list "Return registered hook entries for `name` or all hooks." [&opt name] (if name
    (or (get hook/table name) @[]) hook/table))

(defn- hook/live-bufs [] (try (buf/lifecycle/list) ([_ _] @[])))

(defn- hook/arg-buf-id [a live]
  "Return a live buffer id described by argument A, if any. Buffer ids may be
   passed directly, carried in a `:buf`/`:buf-id` field, or implied by a frame
   id (the buffer in that frame's focused pane)." (cond (and (number? a) (find |(= $ a) live)) a
    (or (table? a) (struct? a)) (let [b (or (get a :buf) (get a :buf-id))]
      (when (and (number? b) (find |(= $ b) live)) b)) (number? a) (try (when-let [pid (frame/focus/pane a)
                 bid (pane/buffer/get pid)] (when (find |(= $ bid) live) bid)) ([_ _] nil)) true nil))

(defn- matching-entries [name args]
  "Return handlers for NAME that match the buffer scope of ARGS. Every argument
   is inspected for a buffer-like id (a live buffer id, a `:buf`/`:buf-id`
   field, or a frame id whose focused pane holds a live buffer), so a buffer id
   at any position selects buffer-scoped handlers, including filter hooks such
   as `(segs fid bid)`. When no live buffer is found, only globally-scoped
   handlers are returned." (if-let [list (get hook/table name)] (if (not (some |(not (nil? ($ :buf))) list))
      list (let [live (hook/live-bufs)
            maybe-buf (first (filter identity (map |(hook/arg-buf-id $ live) args)))] (filter (fn [e]
                  (or (nil? (e :buf)) (and (not (nil? maybe-buf)) (= (e :buf) maybe-buf)))) list))) @[]))

(defn- hook/context-buf-id [args]
  "Resolve the buffer id for dynamic context binding in `hook/run` / `hook/run-filter`.
   Inspects any table/struct arg carrying `:buf`/`:buf-id`, else only the first
   argument via `hook/arg-buf-id` so numeric second args (e.g. `:on-opt-change`
   values) are never mistaken for buffer ids."
  (when (> (length args) 0)
    (def live (hook/live-bufs))
    (or (first (filter identity
                 (map (fn [a]
                        (when (or (table? a) (struct? a))
                          (def b (or (get a :buf) (get a :buf-id)))
                          (when (and (number? b) (find |(= $ b) live)) b)))
                      args)))
        (hook/arg-buf-id (first args) live))))

(defn- log-hook-error [msg] (if-let [log-fn (dyn :verso/log-fn)] (log-fn :error msg) (eprintf "%s" msg)))

(defn hook/run "Run all matching normal hooks for `name` in ascending priority order." [name & args]
  (defn runner [& run-args]
    (def entries (matching-entries name run-args))
    (def ctx-buf (hook/context-buf-id run-args))
    (defn run-all []
      (each entry entries
        (try ((entry :fn) ;run-args)
             ([err _fib]
              (log-hook-error (string/format "hook %v (%v) error: %v" name (entry :id) err))))))
    (if ctx-buf
      (context/with-buffer ctx-buf (run-all))
      (run-all))
    nil)
  (if (and hooks/advice-apply-fn (not= name :on-error))
    (hooks/advice-apply-fn name runner args)
    (runner ;args)))

(defn- hook/acc-snapshot
  "Shallow snapshot of a table accumulator so a filter that mutates it in place
   before throwing can be rolled back to the last good value." [acc] (if (table? acc) (table/clone acc) acc))

(defn hook/run-filter
  "Thread `value` through matching filter hooks for `name`, returning the final value.
   A filter that throws is skipped (the error is logged) and the accumulator is
   restored to the last good value, so one broken filter cannot discard or corrupt
   earlier results." [name value & args]
  (defn runner [init-val & run-args]
    (var acc init-val)
    (def entries (matching-entries name run-args))
    (def ctx-buf (hook/context-buf-id run-args))
    (defn run-all []
      (each entry entries
        (def before (hook/acc-snapshot acc))
        (try (set acc ((entry :fn) acc ;run-args))
             ([err _fib]
              (set acc before)
              (log-hook-error (string/format "filter hook %v (%v) error: %v" name (entry :id) err))))))
    (if ctx-buf
      (context/with-buffer ctx-buf (run-all))
      (run-all))
    acc)
  (if hooks/advice-apply-fn
    (hooks/advice-apply-fn name runner @[value ;args])
    (runner value ;args)))
