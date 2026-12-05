# runtime/core/vars.janet — Scoped variables (dynamic, buffer, pane, frame, global, default).
# Ownership: global/frame/pane/buffer registries owned by their respective scopes; dynamic table is fiber-local (:verso/vars).
# Public API: defvar, var/define, var/get, var/set, var/set-local, var/unset-local,
#             var/default, var/with, var/describe, vars/describe, var/list,
#             var/buffer-table, vars/serialize-buffer, vars/restore-buffer, vars/scope-alive?.

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/util :prefix "")

(def vars/defs @{})            # Owner: global service (name -> {:name :default :doc :type :scope-set :session})
(def vars/global @{})          # Owner: global service (name -> encoded-value)
(def vars/frame @{})           # Owner: frame scopes   (fid -> @{name encoded-value})
(def vars/pane @{})            # Owner: pane scopes    (pid -> @{name encoded-value})
(def vars/buffer @{})          # Owner: buffer scopes  (bid -> @{name encoded-value})
(def vars/dynamic :verso/vars) # Fiber-local dynamic binding key used by with-dyns / var/with

# Private sentinel so explicit `nil` values shadow outer scopes instead of deleting the key.
(def- nil-sentinel @[:verso/var-nil])
(defn- encode-val [v] (if (nil? v) nil-sentinel v))
(defn- decode-val [v] (if (= v nil-sentinel) nil v))
(defn- norm-name [name] (string name))

(defn- scope-kind-and-id [where]
  (when (or (table? where) (struct? where))
    (cond
      (or (has-key? where :buffer) (has-key? where :buf))
      [:buffer (or (get where :buffer) (get where :buf))]
      (has-key? where :pane)
      [:pane (get where :pane)]
      (has-key? where :frame)
      [:frame (get where :frame)]
      true nil)))

(defn vars/scope-alive?
  "Return true when WHERE denotes a live scope (:global or live buffer/pane/frame).
   Purges stale local storage if a dead id is detected."
  [where]
  (cond
    (= where :global) true
    (nil? where) false
    true
    (let [pair (scope-kind-and-id where)]
      (if (nil? pair)
        false
        (let [[kind id] pair]
          (case kind
            :buffer
            (if (and (number? id) (not (nil? (util/buf-alive? id))))
              true
              (do (when (number? id) (put vars/buffer id nil)) false))
            :pane
            (if (and (number? id) (not (nil? (try (pane/buffer/get id) ([_ _] nil)))))
              true
              (do (when (number? id) (put vars/pane id nil)) false))
            :frame
            (if (and (number? id)
                     (not (nil? (find |(= $ id) (try (frame/window/list) ([_ _] @[]))))))
              true
              (do (when (number? id) (put vars/frame id nil)) false))
            false))))))

(defn- scope-store-for [kind]
  (case kind
    :buffer vars/buffer
    :pane vars/pane
    :frame vars/frame
    nil))

(hook/add :on-scope-close :vars-drop-scope
  (fn [kind id]
    (case kind
      :buffer (put vars/buffer id nil)
      :pane (put vars/pane id nil)
      :frame (put vars/frame id nil)))
  {:priority 25})

# Run after `:scope-close-buffer` (priority 90) so scope `on-close` and resource
# release callbacks still see buffer-local vars before teardown completes.
(hook/add :on-buf-close :vars-drop-buffer
  (fn [bid] (put vars/buffer bid nil))
  {:priority 95})

(hook/add :on-doc-close :vars-drop-doc
  (fn [bid _path] (put vars/buffer bid nil))
  {:priority 95})

(defn var/define
  "Register variable NAME with default VALUE and optional OPTS ({:doc :type :scope-set :session}).
   Preserves an already-set global value when redefined."
  [name value &opt opts]
  (def k (norm-name name))
  (def o (or opts {}))
  (put vars/defs k
       @{:name k
         :default value
         :doc (or (get o :doc) "")
         :type (or (get o :type) :any)
         :scope-set (get o :scope-set @[:dynamic :buffer :pane :frame :global])
         :session (true? (get o :session false))})
  (unless (has-key? vars/global k)
    (put vars/global k (encode-val value)))
  k)

(defmacro defvar
  "Define a scoped variable NAME with default VALUE and optional DOC and OPTS."
  [name value &opt doc opts]
  (def k (norm-name name))
  (if (or (table? doc) (struct? doc))
    ~(var/define ,k ,value ,doc)
    ~(var/define ,k ,value (merge (or ,opts {}) {:doc ,(or doc "")}))))

(defn var/default
  "Return the declared default value for variable NAME (nil if undefined)."
  [name]
  (when-let [d (get vars/defs (norm-name name))]
    (get d :default)))

(defn var/resolve
  "Resolve variable NAME returning `{:value v :source tier}`.
   When WHERE is nil: dynamic -> buffer -> pane -> frame -> global -> default -> fallback.
   When WHERE is :global or an explicit scope table: checks that scope, then global -> default -> fallback."
  [name &opt where fallback]
  (def k (norm-name name))
  (prompt :done
    (when (nil? where)
      (when-let [dyn-tbl (dyn vars/dynamic)]
        (when (has-key? dyn-tbl k)
          (return :done @{:value (decode-val (get dyn-tbl k)) :source :dynamic})))
      (when-let [bid (context/buffer)
                 btbl (get vars/buffer bid)]
        (when (has-key? btbl k)
          (return :done @{:value (decode-val (get btbl k)) :source :buffer})))
      (when-let [pid (context/pane)
                 ptbl (get vars/pane pid)]
        (when (has-key? ptbl k)
          (return :done @{:value (decode-val (get ptbl k)) :source :pane})))
      (when-let [fid (context/frame)
                 ftbl (get vars/frame fid)]
        (when (has-key? ftbl k)
          (return :done @{:value (decode-val (get ftbl k)) :source :frame}))))
    (when (or (table? where) (struct? where))
      (when-let [[kind id] (scope-kind-and-id where)
                 store (scope-store-for kind)
                 stbl (get store id)]
        (when (and (vars/scope-alive? where) (has-key? stbl k))
          (return :done @{:value (decode-val (get stbl k)) :source kind}))))
    (when (has-key? vars/global k)
      (return :done @{:value (decode-val (get vars/global k)) :source :global}))
    (when-let [d (get vars/defs k)]
      (return :done @{:value (get d :default) :source :default}))
    @{:value fallback :source :fallback}))

(defn var/get
  "Read variable NAME using optional WHERE scope and FALLBACK value."
  [name &opt where fallback]
  (get (var/resolve name where fallback) :value))

(defn var/set-local
  "Set variable NAME to VALUE in local scope WHERE (defaults to focused buffer).
   Drops writes to dead buffers/panes/frames without leaking."
  [name value &opt where]
  (def k (norm-name name))
  (def w (or where (when-let [b (context/buffer)] {:buffer b})))
  (cond
    (= w :global)
    (do (put vars/global k (encode-val value)) value)
    (not (vars/scope-alive? w))
    nil
    true
    (let [[kind id] (scope-kind-and-id w)
          store (scope-store-for kind)
          tbl (or (get store id) (do (def t @{}) (put store id t) t))]
      (put tbl k (encode-val value))
      value)))

(defn var/set
  "Set variable NAME to VALUE globally (when WHERE is nil or :global) or in scope WHERE."
  [name value &opt where]
  (if (or (nil? where) (= where :global))
    (do
      (put vars/global (norm-name name) (encode-val value))
      value)
    (var/set-local name value where)))

(defn var/unset-local
  "Remove any local binding of NAME in scope WHERE (defaults to focused buffer)."
  [name &opt where]
  (def k (norm-name name))
  (def w (or where (when-let [b (context/buffer)] {:buffer b})))
  (when-let [[kind id] (scope-kind-and-id w)
             store (scope-store-for kind)
             tbl (get store id)]
    (put tbl k nil)
    (when (empty? tbl) (put store id nil))
    true))

(defn vars/normalize-bindings
  "Normalize @{name val} or [[name val] ...] bindings into a dynamic var table."
  [bindings]
  (def out (if-let [cur (dyn vars/dynamic)] (table/clone cur) @{}))
  (cond
    (or (table? bindings) (struct? bindings))
    (eachp [k v] bindings (put out (norm-name k) (encode-val v)))
    (indexed? bindings)
    (each pair bindings
      (unless (and (indexed? pair) (>= (length pair) 2))
        (error (string/format "var/with pair must be [name value], got %v" pair)))
      (put out (norm-name (pair 0)) (encode-val (pair 1))))
    true
    (error (string/format "var/with expects table/struct or array/tuple of pairs, got %v" (type bindings))))
  out)

(defmacro var/with
  "Evaluate BODY with dynamic variable BINDINGS (table or [[k v] ...])."
  [bindings & body]
  (with-syms [$m]
    ~(let [,$m (vars/normalize-bindings ,bindings)]
       (with-dyns [,vars/dynamic ,$m] ,;body))))

(defn var/buffer-table
  "Return a decoded shallow copy of buffer BID's local variable table."
  [bid]
  (def out @{})
  (when-let [tbl (get vars/buffer bid)]
    (eachp [k v] tbl (put out k (decode-val v))))
  out)

(defn var/describe
  "Return structured introspection metadata for variable NAME."
  [name]
  (def k (norm-name name))
  (def def-spec (get vars/defs k))
  (def res (var/resolve k nil nil))
  (def global-val (if (has-key? vars/global k)
                    (decode-val (get vars/global k))
                    (when def-spec (get def-spec :default))))
  (def locals @{:buffer @{} :pane @{} :frame @{}})
  (eachp [bid tbl] vars/buffer
    (when (has-key? tbl k) (put (locals :buffer) bid (decode-val (get tbl k)))))
  (eachp [pid tbl] vars/pane
    (when (has-key? tbl k) (put (locals :pane) pid (decode-val (get tbl k)))))
  (eachp [fid tbl] vars/frame
    (when (has-key? tbl k) (put (locals :frame) fid (decode-val (get tbl k)))))
  @{:name k
    :defined? (not (nil? def-spec))
    :value (get res :value)
    :source (get res :source)
    :global global-val
    :default (when def-spec (get def-spec :default))
    :doc (if def-spec (get def-spec :doc) "")
    :type (if def-spec (get def-spec :type) :any)
    :scope-set (if def-spec (get def-spec :scope-set) @[])
    :session (if def-spec (true? (get def-spec :session)) false)
    :locals locals})

(def vars/describe var/describe)

(defn var/list
  "List registered variables (optionally filtered by string PREFIX)."
  [&opt prefix]
  (def pfx (when prefix (string prefix)))
  (def out @[])
  (eachp [k d] vars/defs
    (when (or (nil? pfx) (string/has-prefix? pfx k))
      (array/push out @{:name k
                        :value (var/get k)
                        :default (get d :default)
                        :doc (get d :doc "")
                        :type (get d :type :any)
                        :session (true? (get d :session))})))
  (sort out (fn [a b] (< (a :name) (b :name))))
  out)

(defn vars/serialize-buffer
  "Return a table of `:session true` buffer-local variables set on BID."
  [bid]
  (def out @{})
  (when-let [tbl (get vars/buffer bid)]
    (eachp [k v] tbl
      (when-let [d (get vars/defs k)]
        (when (true? (get d :session))
          (put out k (decode-val v))))))
  out)

(defn vars/restore-buffer
  "Restore `:session true` buffer-local variables from SAVED onto live buffer BID."
  [bid saved]
  (when (and (vars/scope-alive? {:buffer bid}) (or (table? saved) (struct? saved)))
    (eachp [raw-k v] saved
      (def k (norm-name raw-k))
      (when-let [d (get vars/defs k)]
        (when (true? (get d :session))
          (def coerced (if (and (= (get d :type) :keyword) (string? v)) (keyword v) v))
          (var/set-local k coerced {:buffer bid})))))

(defvar this-command nil "Currently executing command name (string) or nil.")
(defvar last-command nil "Most recently completed command name (string) or nil.")
  true)
