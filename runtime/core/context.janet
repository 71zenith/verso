# runtime/core/context.janet — Dynamic execution context (frame, pane, buffer, view, command).
# Ownership: ephemeral fiber-local dynamic binding (:verso/context); never cached across turns.
# Public API: context/bind, with-context, context/current, context/snapshot,
#             context/buffer, context/frame, context/pane, context/view,
#             context/command, context/locate-buffer, context/with-buffer,
#             context/assert-main-thread.

(defn- safe-buf-type [bid]
  (when bid (try (buf/state/type bid) ([_ _] nil))))

(defn- safe-pane-buf [pid]
  (when pid (try (pane/buffer/get pid) ([_ _] nil))))

(defn- safe-frame-pane [fid]
  (when fid (try (frame/focus/pane fid) ([_ _] nil))))

(defn- find-binding [sym]
  (var e (curenv))
  (var found nil)
  (while (and e (nil? found))
    (set found (get e sym))
    (set e (table/getproto e)))
  found)

(defn- derive-focused []
  (def fid (try (frame/window/current) ([_ _] nil)))
  (def pid (safe-frame-pane fid))
  (def bid (safe-pane-buf pid))
  @{:frame fid
    :pane pid
    :buf bid
    :view (safe-buf-type bid)
    :command nil})

(defn context/locate-buffer
  "Build a context table targeting BID, deriving enclosing frame and pane when attached."
  [bid]
  (def cur-ctx (dyn :verso/context))
  (var found-fid nil)
  (var found-pid nil)
  (when bid
    (def cur-fid (try (frame/window/current) ([_ _] nil)))
    (def cur-pid (safe-frame-pane cur-fid))
    (if (= (safe-pane-buf cur-pid) bid)
      (do (set found-fid cur-fid) (set found-pid cur-pid))
      (prompt :found
        (when cur-fid
          (each pid (or (try (frame/layout/panes cur-fid) ([_ _] @[])) @[])
            (when (= (safe-pane-buf pid) bid)
              (set found-fid cur-fid)
              (set found-pid pid)
              (return :found true))))
        (each fid (or (try (frame/window/list) ([_ _] @[])) @[])
          (when (not= fid cur-fid)
            (def fp (safe-frame-pane fid))
            (if (= (safe-pane-buf fp) bid)
              (do (set found-fid fid) (set found-pid fp) (return :found true))
              (each pid (or (try (frame/layout/panes fid) ([_ _] @[])) @[])
                (when (= (safe-pane-buf pid) bid)
                  (set found-fid fid)
                  (set found-pid pid)
                  (return :found true)))))))))
  (def out @{})
  (when found-fid (put out :frame found-fid))
  (when found-pid (put out :pane found-pid))
  (when bid
    (put out :buf bid)
    (when-let [v (safe-buf-type bid)] (put out :view v)))
  (when (and cur-ctx (get cur-ctx :command)) (put out :command (get cur-ctx :command)))
  (when (and cur-ctx (get cur-ctx :command-args)) (put out :command-args (get cur-ctx :command-args)))
  out)

(defn context/normalize
  "Validate CTX and resolve derived fields without preserving stale location keys across overrides."
  [ctx &opt outer]
  (cond
    (nil? ctx) nil
    (not (or (table? ctx) (struct? ctx)))
    (error (string/format "context expects table, struct, or nil, got %v" (type ctx)))
    (let [has-loc? (or (has-key? ctx :buf) (has-key? ctx :pane) (has-key? ctx :frame))
          out (if has-loc?
                (let [t @{}]
                  (when (and outer (get outer :command)) (put t :command (get outer :command)))
                  (when (and outer (get outer :command-args)) (put t :command-args (get outer :command-args)))
                  t)
                (table/clone (or outer (derive-focused))))]
      (eachp [k v] ctx (put out k v))
      (when (and (nil? (get out :pane)) (get out :frame))
        (when-let [p (safe-frame-pane (get out :frame))]
          (put out :pane p)))
      (when (and (nil? (get out :buf)) (get out :pane))
        (when-let [b (safe-pane-buf (get out :pane))]
          (put out :buf b)))
      (when (and (nil? (get out :view)) (get out :buf))
        (when-let [v (safe-buf-type (get out :buf))]
          (put out :view v)))
      out)))

(defn context/bind
  "Validate CTX and bind it into `:verso/context` on the current fiber."
  [ctx]
  (def norm (context/normalize ctx (dyn :verso/context)))
  (setdyn :verso/context norm)
  norm)

(defmacro with-context
  "Evaluate BODY with `:verso/context` dynamically bound to normalized CTX."
  [ctx & body]
  (with-syms [$c]
    ~(let [,$c (context/normalize ,ctx (dyn :verso/context))]
       (with-dyns [:verso/context ,$c] ,;body))))

(defn context/current
  "Return the current dynamic context table, or derive the live focused context."
  []
  (or (dyn :verso/context) (derive-focused)))

(defn context/snapshot
  "Return a shallow snapshot table of the current execution context for async restoration."
  [&opt override]
  (def base (table/clone (context/current)))
  (when (or (table? override) (struct? override))
    (eachp [k v] override (put base k v)))
  base)

(defn context/buffer
  "Return the active buffer id for the current dynamic or focused context."
  []
  (def c (context/current))
  (or (get c :buf)
      (safe-pane-buf (get c :pane))
      (safe-pane-buf (safe-frame-pane (get c :frame)))))

(defn context/frame
  "Return the active frame id for the current dynamic or focused context."
  []
  (get (context/current) :frame))

(defn context/pane
  "Return the active pane id for the current dynamic or focused context."
  []
  (def c (context/current))
  (or (get c :pane)
      (safe-frame-pane (get c :frame))))

(defn context/view
  "Return the active view keyword (`:document`, `:text`, ...) for the current context."
  []
  (def c (context/current))
  (or (get c :view)
      (safe-buf-type (context/buffer))))

(defn context/command
  "Return the current command name string if running inside command invocation, else nil."
  []
  (get (context/current) :command))

(defmacro context/with-buffer
  "Evaluate BODY with `:verso/context` targeting BID (and its enclosing frame/pane when attached)."
  [bid & body]
  (with-syms [$b $c]
    ~(let [,$b ,bid
           ,$c (context/locate-buffer ,$b)]
       (with-dyns [:verso/context ,$c] ,;body))))

(defn context/assert-main-thread
  "Assert that policy code is executing on the GTK main thread.
   Uses `sys/main-thread?` once bound (M1-T6); until then enforces the invariant via convention."
  []
  (if-let [entry (find-binding 'sys/main-thread?)]
    (let [f (if (or (table? entry) (struct? entry)) (get entry :value) entry)]
      (if (or (function? f) (cfunction? f))
        (if (f) true (error "verso policy must only execute on the GTK main thread"))
        true))
    true))
