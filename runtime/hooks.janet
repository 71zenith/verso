# runtime/hooks.janet — Normal & Filter Hook Engine (Emacs + Nyxt inspired)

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

(defn hook/remove
  "Remove a hook handler by `name` and `id` (optionally scoped to `:buf`)."
  [name id &opt opts]
  (default opts {})
  (def buf-id (get opts :buf nil))
  (when-let [list (get hook/table name)]
    (def kept (filter (fn [e] (not (and (= (e :id) id) (= (e :buf) buf-id)))) list))
    (put hook/table name kept)
    true))

(defn hook/list
  "Return registered hook entries for `name` or all hooks."
  [&opt name]
  (if name
    (or (get hook/table name) @[])
    hook/table))

(defn- matching-entries [name args]
  (if-let [list (get hook/table name)]
    (let [maybe-buf (when (and (> (length args) 0) (number? (args 0))) (args 0))]
      (filter (fn [e]
                (or (nil? (e :buf))
                    (and (not (nil? maybe-buf)) (= (e :buf) maybe-buf))))
              list))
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
  "Thread `value` through matching filter hooks for `name`, returning the final value."
  [name value & args]
  (var acc value)
  (each entry (matching-entries name args)
    (try
      (set acc ((entry :fn) acc ;args))
      ([err _fib]
       (log-hook-error (string/format "filter hook %v (%v) error: %v" name (entry :id) err)))))
  acc)
