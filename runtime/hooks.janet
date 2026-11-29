# runtime/hooks.janet — Normal & Filter Hook Engine

(def hook/table @{})

(defn hook/add
  "Register a hook handler under `name` with unique `id`.
   Optional `opts`: {:buf buf-id :priority 50}."
  [name id handler &opt opts]
  (default opts {})
  (def buf-id (get opts :buf nil))
  (def priority (get opts :priority 50))
  (def list (or (get hook/table name) @[]))
  (put hook/table name list)
  (var replaced false)
  (for i 0 (length list)
    (let [entry (list i)]
      (when (and (= (entry :id) id) (= (entry :buf) buf-id))
        (put list i {:id id :fn handler :buf buf-id :priority priority})
        (set replaced true))))
  (unless replaced
    (array/push list {:id id :fn handler :buf buf-id :priority priority}))
  (sort list (fn [a b] (< (a :priority) (b :priority))))
  id)

(defn hook/list
  "Return registered hook entries for `name` or all hooks."
  [&opt name]
  (if name
    (or (get hook/table name) @[])
    hook/table))

(defn- matching-entries [name args]
  "Return handlers for NAME that match the buffer scope of ARGS. A numeric
   argument naming a live buffer selects buffer-scoped handlers; the buffer id
   may appear at any position (e.g. `(segs fid bid)` for filter hooks). When no
   live buffer is found, only globally-scoped handlers are returned."
  (if-let [list (get hook/table name)]
    (if (not (some |(not (nil? ($ :buf))) list))
      list
      (let [live (try (buf/lifecycle/list) ([_ _] @[]))
            maybe-buf (first (filter (fn [a] (and (number? a) (find |(= $ a) live))) args))]
        (filter (fn [e]
                  (or (nil? (e :buf))
                      (and (not (nil? maybe-buf)) (= (e :buf) maybe-buf))))
                list)))
    @[]))

(defn- log-hook-error [msg]
  (if-let [log-fn (dyn :verso/log-fn)]
    (log-fn :error msg)
    (eprintf "%s" msg)))

(defn hook/run
  "Run all matching normal hooks for `name` in ascending priority order."
  [name & args]
  (each entry (matching-entries name args)
    (try
      ((entry :fn) ;args)
      ([err _fib]
       (log-hook-error (string/format "hook %v (%v) error: %v" name (entry :id) err)))))
  nil)

(defn hook/run-filter
  "Thread `value` through matching filter hooks for `name`, returning the final value.
   A filter that throws is skipped (the error is logged) and the accumulator is
   passed through unchanged, so one broken filter cannot discard earlier results."
  [name value & args]
  (var acc value)
  (each entry (matching-entries name args)
    (try
      (set acc ((entry :fn) acc ;args))
      ([err _fib]
       (log-hook-error (string/format "filter hook %v (%v) error: %v" name (entry :id) err)))))
  acc)
