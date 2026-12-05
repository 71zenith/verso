# Hierarchical keymap definitions, parent chains, prefix binding/unbinding, and introspection.
# Keymaps remain nested tables with metadata stored under :_meta (matching :_label convention).
# Keys beginning with : or _ (plus non-string keyword keys) are metadata, not bindings.

(import core/errors :prefix "")
(import core/modes :prefix "")
(import core/scope :prefix "")
(import core/hooks :prefix "")
(import core/context :prefix "")

(def keymaps/registry @{})        # keyword name -> keymap table
(def keymaps/locals @{})          # bid -> buffer-local keymap table
(var keymaps/global-version 0)    # bumped on global/overlay/named-map mutations
(def keymaps/buffer-versions @{}) # bid -> version int (bumped on local/mode changes)
(def keymaps/cache-limit 2048)
(def keymaps/cache @{})           # [bid-or-:none path-key global-ver buf-ver] -> result or :keymaps/miss
(def keymaps/cache-order @[])     # FIFO insertion queue of cache keys
(var keymaps/cache-head 0)
(def keymaps/stats-state @{:hits 0 :misses 0 :invalidations 0 :evictions 0})

# Wired below to `keymaps/invalidate`.
(var keymaps/on-mutate-fn nil)

(defn- notify-mutate [&opt target]
  (when keymaps/on-mutate-fn
    (keymaps/on-mutate-fn target)))

(defn- clear-cache! []
  (table/clear keymaps/cache)
  (array/clear keymaps/cache-order)
  (set keymaps/cache-head 0))

(defn keymaps/invalidate
  "Invalidate cached keymap lookups globally (when BID is nil) or for buffer BID."
  [&opt bid]
  (put keymaps/stats-state :invalidations (+ 1 (get keymaps/stats-state :invalidations 0)))
  (if (nil? bid)
    (do
      (+= keymaps/global-version 1)
      (clear-cache!))
    (put keymaps/buffer-versions bid (+ 1 (get keymaps/buffer-versions bid 0))))
  true)

(set keymaps/on-mutate-fn
     (fn [km-or-bid]
       (def bid (cond
                  (number? km-or-bid) km-or-bid
                  (table? km-or-bid) (get-in km-or-bid [:_meta :buffer])
                  nil))
       (keymaps/invalidate bid)))

(modes/set-keymap-cache-invalidate-fn (fn [bid] (keymaps/invalidate bid)))

(defn- binding-key? [k]
  (and (string? k)
       (not (empty? k))
       (not (string/has-prefix? ":" k))
       (not (string/has-prefix? "_" k))))

(defn- normalize-kw [name]
  (unless (or (keyword? name) (string? name) (symbol? name))
    (errors/raise :keymaps "Keymap name must be a keyword, string, or symbol" {:name name}))
  (let [s (string/trim (string name))]
    (when (empty? s)
      (errors/raise :keymaps "Keymap name must not be empty" {:name name}))
    (keyword (if (string/has-prefix? ":" s) (string/slice s 1) s))))

(defn- normalize-path [key-spec]
  (cond
    (= key-spec :any) @[:any]
    (indexed? key-spec)
    (do
      (when (empty? key-spec)
        (errors/raise :keymaps "Key sequence must not be empty" {:key key-spec}))
      (def out @[])
      (each seg key-spec
        (cond
          (= seg :any) (array/push out :any)
          (and (string? seg) (not (empty? seg))) (array/push out seg)
          (or (keyword? seg) (symbol? seg)) (array/push out (string seg))
          (errors/raise :keymaps "Invalid key token in sequence" {:token seg :key key-spec})))
      out)
    (string? key-spec)
    (let [parts (filter |(not (empty? $)) (string/split " " (string/trim key-spec)))]
      (when (empty? parts)
        (errors/raise :keymaps "Key sequence must not be empty" {:key key-spec}))
      parts)
    (errors/raise :keymaps "Key sequence must be a string, indexed sequence, or :any" {:key key-spec})))

(defn- normalize-optional-prefix [prefix]
  (cond
    (nil? prefix) @[]
    (and (string? prefix) (empty? (string/trim prefix))) @[]
    (and (indexed? prefix) (empty? prefix)) @[]
    (normalize-path prefix)))

(defn keymap/get
  "Resolve MAP-OR-NAME (a keymap table/struct or registered keyword/string/symbol) to its map object, or nil."
  [map-or-name]
  (cond
    (nil? map-or-name) nil
    (or (table? map-or-name) (struct? map-or-name)) map-or-name
    (or (keyword? map-or-name) (string? map-or-name) (symbol? map-or-name))
    (get keymaps/registry (normalize-kw map-or-name))
    nil))

(defn keymap/parent
  "Return the parent keymap of MAP-OR-NAME (stored in :_meta :parent), or nil."
  [map-or-name]
  (when-let [km (keymap/get map-or-name)]
    (when (or (table? km) (struct? km))
      (get-in km [:_meta :parent]))))

(defn- would-cycle? [km candidate-parent]
  (var cur candidate-parent)
  (def seen @{})
  (var cyc false)
  (while cur
    (when (or (= cur km) (get seen cur))
      (set cyc true)
      (break))
    (put seen cur true)
    (set cur (keymap/parent cur)))
  cyc)

(defn- ensure-meta! [km]
  (def existing (get km :_meta))
  (cond
    (table? existing) existing
    (struct? existing)
    (let [m (table ;(kvs existing))]
      (put km :_meta m)
      m)
    (let [m @{}]
      (put km :_meta m)
      m)))

(defn keymap/set-parent
  "Set parent inheritance link for MAP-OR-NAME to PARENT-OR-NIL in :_meta. Raises :keymaps error on unknown maps or cycles."
  [map-or-name parent-or-nil]
  (def km (keymap/get map-or-name))
  (unless (table? km)
    (errors/raise :keymaps "Target keymap must be a registered or mutable table" {:keymap map-or-name}))
  (if (nil? parent-or-nil)
    (do
      (when-let [m (get km :_meta)]
        (when (table? m) (put m :parent nil))
        (when (struct? m) (put (ensure-meta! km) :parent nil)))
      (notify-mutate km)
      km)
    (do
      (def pkm (keymap/get parent-or-nil))
      (unless pkm
        (errors/raise :keymaps "Unknown parent keymap" {:keymap map-or-name :parent parent-or-nil}))
      (when (would-cycle? km pkm)
        (errors/raise :keymaps "Keymap inheritance cycle detected" {:keymap map-or-name :parent parent-or-nil}))
      (put (ensure-meta! km) :parent pkm)
      (notify-mutate km)
      km)))

(defn- mutable-subtable! [parent key]
  (def existing (get parent key))
  (cond
    (table? existing) existing
    (struct? existing)
    (let [promoted (table ;(kvs existing))]
      (put parent key promoted)
      promoted)
    (let [fresh @{}]
      (put parent key fresh)
      fresh)))

(defn- has-binding-keys? [tbl]
  (not (nil? (some |(or (binding-key? $) (= $ :any)) (keys tbl)))))

(defn keymap/unbind
  "Remove binding for KEY-SPEC from MAP-OR-NAME, pruning empty intermediate prefix tables. Returns true if removed."
  [map-or-name key-spec]
  (def km (keymap/get map-or-name))
  (unless (table? km)
    (errors/raise :keymaps "Target keymap must be a registered or mutable table" {:keymap map-or-name}))
  (def path (normalize-path key-spec))
  (def trail @[])
  (var cur km)
  (var ok true)
  (for i 0 (- (length path) 1)
    (def seg (path i))
    (def nxt (get cur seg))
    (cond
      (table? nxt)
      (do
        (array/push trail [cur seg])
        (set cur nxt))
      (struct? nxt)
      (let [promoted (table ;(kvs nxt))]
        (put cur seg promoted)
        (array/push trail [cur seg])
        (set cur promoted))
      (do
        (set ok false)
        (break))))
  (if (not ok)
    false
    (let [leaf-k (last path)]
      (if (nil? (get cur leaf-k))
        false
        (do
          (put cur leaf-k nil)
          # Prune empty intermediate prefix tables bottom-up (ignoring metadata keys) so no dead prefix blocks resolution.
          (var i (- (length trail) 1))
          (while (>= i 0)
            (let [[parent-tbl seg] (trail i)
                  sub (get parent-tbl seg)]
              (if (and (table? sub) (not (has-binding-keys? sub)))
                (put parent-tbl seg nil)
                (break)))
            (-- i))
          (notify-mutate km)
          true)))))

(defn keymap/bind
  "Bind KEY-SPEC (string like \"C-x f\", indexed path, or :any) to ACTION in MAP-OR-NAME. Optional OPTS supports :label. Returns the keymap table."
  [map-or-name key-spec action &opt opts]
  (def km (keymap/get map-or-name))
  (unless (table? km)
    (errors/raise :keymaps "Target keymap must be a registered or mutable table" {:keymap map-or-name}))
  (if (nil? action)
    (do
      (keymap/unbind km key-spec)
      km)
    (do
      (def path (normalize-path key-spec))
      (var cur km)
      (for i 0 (- (length path) 1)
        (set cur (mutable-subtable! cur (path i))))
      (when (and opts (get opts :label) (table? action))
        (put action :_label (get opts :label)))
      (put cur (last path) action)
      (notify-mutate km)
      km)))

(defn keymap/define
  "Define and register a named keymap NAME. Optional OPTS may be an options table/struct ({:parent :doc :priority :bindings}) or a parent keymap/name. Returns the keymap table."
  [name &opt opts]
  (def kw (normalize-kw name))
  (def opt-tbl (cond
                 (nil? opts) @{}
                 (or (table? opts) (struct? opts)) opts
                 @{:parent opts}))
  (def parent-arg (get opt-tbl :parent))
  # Validate parent before modifying the registry so failures leave prior state untouched.
  (var pkm nil)
  (when (not (nil? parent-arg))
    (set pkm (keymap/get parent-arg))
    (unless pkm
      (errors/raise :keymaps "Unknown parent keymap" {:name kw :parent parent-arg})))
  (def meta @{:name kw
              :parent pkm
              :doc (or (get opt-tbl :doc) "")})
  (when (not (nil? (get opt-tbl :priority)))
    (put meta :priority (get opt-tbl :priority)))
  (def tbl @{:_meta meta})
  (put keymaps/registry kw tbl)
  (when-let [bindings (get opt-tbl :bindings)]
    (when (or (table? bindings) (struct? bindings))
      (eachp [k v] bindings
        (keymap/bind tbl k v))))
  (notify-mutate tbl)
  tbl)

(defn- exact-submap
  "Descend KMAP strictly by exact keys in PATH (never via :any). Returns :shadowed if an earlier segment is a scalar leaf."
  [kmap path]
  (if (empty? path)
    kmap
    (do
      (var cur kmap)
      (var out nil)
      (for i 0 (length path)
        (unless (or (table? cur) (struct? cur))
          (set out (if (nil? cur) nil :shadowed))
          (break))
        (def nxt (get cur (path i)))
        (if (nil? nxt)
          (do (set out nil) (break))
          (if (= i (- (length path) 1))
            (set out nxt)
            (if (or (table? nxt) (struct? nxt))
              (set cur nxt)
              (do (set out :shadowed) (break))))))
      out)))

(defn- walk-single-map [kmap prefix seen on-leaf]
  (when (or (table? kmap) (struct? kmap))
    (def bkeys (sort (filter binding-key? (keys kmap))))
    (each k bkeys
      (def v (get kmap k))
      (def next-path @[;prefix k])
      (def seq (string/join next-path " "))
      (if (or (table? v) (struct? v))
        (walk-single-map v next-path seen on-leaf)
        (unless (get seen seq)
          (put seen seq true)
          (on-leaf seq next-path v kmap))))))

(defn- walk-hierarchy [root inherit? on-leaf]
  (def seen @{})
  (def visited-maps @{})
  (var cur root)
  (while (and cur (not (get visited-maps cur)))
    (put visited-maps cur true)
    (walk-single-map cur @[] seen on-leaf)
    (set cur (when inherit? (keymap/parent cur)))))

(defn keymap/walk
  "Walk all bindings in MAP-OR-NAME (and parents unless INHERIT? is false), calling (F key-seq action)."
  [map-or-name f &opt inherit?]
  (def root (keymap/get map-or-name))
  (when root
    (def do-inherit (if (nil? inherit?) true inherit?))
    (walk-hierarchy root do-inherit (fn [seq _path action _owner] (f seq action))))
  nil)

(defn keymap/bindings
  "Return sorted array of binding descriptors @{:key :path :action :source} for MAP-OR-NAME (including parents unless INHERIT? is false)."
  [map-or-name &opt inherit?]
  (def root (keymap/get map-or-name))
  (if (nil? root)
    @[]
    (do
      (def do-inherit (if (nil? inherit?) true inherit?))
      (def out @[])
      (walk-hierarchy root do-inherit
        (fn [seq path action owner]
          (def src (or (when-let [nm (get-in owner [:_meta :name])] (string nm)) "keymap"))
          (array/push out @{:key seq
                            :path (tuple ;path)
                            :action action
                            :source src})))
      (sort out (fn [a b] (< (a :key) (b :key))))
      out)))

(defn keymap/children
  "Return sorted immediate child descriptors under PREFIX in MAP-OR-NAME (exact prefix descent; skips metadata keys and :any)."
  [map-or-name &opt prefix inherit?]
  (def root (keymap/get map-or-name))
  (if (nil? root)
    @[]
    (do
      (def path (normalize-optional-prefix prefix))
      (def do-inherit (if (nil? inherit?) true inherit?))
      (def items @[])
      (def seen @{})
      (def visited-maps @{})
      (var cur root)
      (while (and cur (not (get visited-maps cur)))
        (put visited-maps cur true)
        (def sub (exact-submap cur path))
        # A scalar leaf overriding a parent's prefix key hides inherited children under that prefix.
        (when (= sub :shadowed)
          (break))
        (if (or (table? sub) (struct? sub))
          (eachp [k v] sub
            (when (and (binding-key? k) (not (get seen k)))
              (put seen k true)
              (def group? (or (table? v) (struct? v)))
              (array/push items @{:id k
                                  :hint k
                                  :key k
                                  :group group?
                                  :title (modes/short-label v)
                                  :action v})))
          (when (and (not (nil? sub)) (not (empty? path)))
            (break)))
        (set cur (when do-inherit (keymap/parent cur))))
      (sort items (fn [a b] (< (a :hint) (b :hint))))
      items)))

# ---------- Global, overlay, and buffer-local keymaps ----------

(defn- init-builtin-meta! [tbl kw doc]
  (when (table? tbl)
    (let [m (ensure-meta! tbl)]
      (put m :name kw)
      (unless (get m :doc) (put m :doc doc)))
    (put keymaps/registry kw tbl))
  tbl)

(init-builtin-meta! modes/global-map :global "Global fallback keymap")
(init-builtin-meta! modes/overlay-map :overlay "Overlay override keymap")

(defn keymap/global
  "Return the shared global fallback keymap table (modes/global-map)."
  []
  modes/global-map)

(defn keymap/overlay
  "Return the shared overlay override keymap table (modes/overlay-map)."
  []
  modes/overlay-map)

(defn keymap/local?
  "Return true if buffer BID has an initialized buffer-local keymap."
  [bid]
  (and (not (nil? bid)) (not (nil? (get keymaps/locals bid)))))

(defn keymap/local
  "Return the buffer-local keymap for BID, creating it on demand under buffer scope."
  [bid]
  (when (nil? bid)
    (errors/raise :keymaps "Buffer id is required for keymap/local" {:bid bid}))
  (if-let [existing (get keymaps/locals bid)]
    existing
    (do
      (scope/ensure :buffer bid :global)
      (def tbl @{:_meta @{:name (keyword (string "local:" bid))
                          :buffer bid
                          :doc (string "Buffer-local keymap for buffer " bid)}})
      (put keymaps/locals bid tbl)
      (keymaps/invalidate bid)
      tbl)))

(defn keymap/bind-local
  "Bind KEY-SPEC to ACTION in buffer BID's local keymap (creating it on demand). Returns the local keymap."
  [bid key-spec action &opt opts]
  (keymap/bind (keymap/local bid) key-spec action opts))

(defn keymap/unbind-local
  "Remove KEY-SPEC from buffer BID's local keymap if present. Returns true if removed."
  [bid key-spec]
  (if-let [lm (when bid (get keymaps/locals bid))]
    (keymap/unbind lm key-spec)
    false))

(defn keymap/clear-local
  "Remove buffer BID's local keymap entry if present. Returns true if cleared."
  [bid]
  (if-let [_ (when bid (get keymaps/locals bid))]
    (do
      (put keymaps/locals bid nil)
      (keymaps/invalidate bid)
      true)
    false))

(hook/add :on-scope-close :keymaps/cleanup-local
  (fn [kind id]
    (when (= kind :buffer)
      (put keymaps/locals id nil)
      (put keymaps/buffer-versions id nil)
      (+= keymaps/global-version 1)
      (clear-cache!)
      (put keymaps/stats-state :invalidations (+ 1 (get keymaps/stats-state :invalidations 0)))))
  {:priority 50})

# ---------- Layered resolution and bounded versioned cache ----------

(defn- ctx-bid [ctx]
  (cond
    (nil? ctx) (context/buffer)
    (number? ctx) ctx
    (or (table? ctx) (struct? ctx))
    (or (get ctx :buf)
        (get ctx :buf-id)
        (get ctx :buffer)
        (when-let [pid (get ctx :pane)]
          (try (pane/buffer/get pid) ([_ _] nil)))
        (when-let [fid (get ctx :frame)]
          (try (when-let [pid (frame/focus/pane fid)] (pane/buffer/get pid)) ([_ _] nil))))
    nil))

(defn- lookup-in-table [kmap path]
  (if (or (nil? kmap) (empty? path))
    nil
    (do
      (var cur kmap)
      (var ok true)
      (each k path
        (if (or (table? cur) (struct? cur))
          (let [nxt (or (get cur k) (get cur :any))]
            (if (nil? nxt)
              (do (set ok false) (break))
              (set cur nxt)))
          (do (set ok false) (break))))
      (when ok cur))))

(defn- lookup-with-parents [root path]
  (when root
    (if (nil? (keymap/parent root))
      (lookup-in-table root path)
      (do
        (var cur root)
        (var hit nil)
        (def visited @{})
        (while (and cur (not (get visited cur)))
          (put visited cur true)
          (when-let [m (lookup-in-table cur path)]
            (set hit m)
            (break))
          (set cur (keymap/parent cur)))
        hit))))

(defn keymap/resolve-in
  "Resolve PATH inside a single MAP-OR-NAME (including its :parent chain and :any)."
  [map-or-name path]
  (when-let [km (keymap/get map-or-name)]
    (lookup-with-parents km (normalize-path path))))

(defn- lookup-in-mode [mode-kw path]
  (prompt :found
    (when-let [spec (get modes/registry mode-kw)]
      (when-let [m (lookup-with-parents (spec :keymap) path)]
        (return :found m))
      (each pkw (mode/parents mode-kw)
        (when-let [psp (get modes/registry pkw)
                   m (lookup-with-parents (psp :keymap) path)]
          (return :found m))))
    nil))

(defn- fast-normalize-path-and-key [path]
  (if (and (indexed? path) (= (length path) 1))
    (let [k0 (path 0)]
      (cond
        (= k0 :any) [path ":any"]
        (and (string? k0) (not (empty? k0))) [path k0]
        (let [p (normalize-path path)]
          [p (if (= (length p) 1) (string (p 0)) (string/join (map string p) "\0"))])))
    (let [p (normalize-path path)]
      [p (if (= (length p) 1) (string (p 0)) (string/join (map string p) "\0"))])))

(defn- cache-put! [ckey val]
  (when (nil? (get keymaps/cache ckey))
    (while (>= (length keymaps/cache) keymaps/cache-limit)
      (when (>= keymaps/cache-head (length keymaps/cache-order))
        (break))
      (def old-k (keymaps/cache-order keymaps/cache-head))
      (+= keymaps/cache-head 1)
      (when (not (nil? (get keymaps/cache old-k)))
        (put keymaps/cache old-k nil)
        (put keymaps/stats-state :evictions (+ 1 (get keymaps/stats-state :evictions 0)))))
    (when (>= keymaps/cache-head 1024)
      (let [tail (array/slice keymaps/cache-order keymaps/cache-head)]
        (array/clear keymaps/cache-order)
        (array/concat keymaps/cache-order tail)
        (set keymaps/cache-head 0)))
    (array/push keymaps/cache-order ckey))
  (put keymaps/cache ckey val))

(defn keymaps/resolve-modes
  "Resolve PATH across active modes for buffer BID (priority descending, most-recent enable first). Returns {:action :source :chain} or nil."
  [bid path]
  (when bid
    (def [p _pk] (fast-normalize-path-and-key path))
    (def chain @[])
    (each mode-kw (mode/active-sorted bid)
      (when-let [m (lookup-in-mode mode-kw p)]
        (array/push chain @{:source (string mode-kw)
                            :action m
                            :priority (mode/priority mode-kw)})))
    (when (not (empty? chain))
      @{:action ((chain 0) :action)
        :source ((chain 0) :source)
        :chain chain})))

(defn keymaps/resolve
  "Resolve PATH in CTX across overlay -> local -> active modes -> global (with parent chains and :any at each table). Returns {:action :source :chain} or nil."
  [ctx path]
  (def [p pkey] (fast-normalize-path-and-key path))
  (def bid (ctx-bid ctx))
  (def bv (if bid (get keymaps/buffer-versions bid 0) 0))
  (def ckey [(or bid :none) pkey keymaps/global-version bv])
  (def cached (get keymaps/cache ckey))
  (if (not (nil? cached))
    (do
      (put keymaps/stats-state :hits (+ 1 (get keymaps/stats-state :hits 0)))
      (if (= cached :keymaps/miss) nil cached))
    (do
      (put keymaps/stats-state :misses (+ 1 (get keymaps/stats-state :misses 0)))
      (def chain @[])
      (when-let [m (lookup-with-parents modes/overlay-map p)]
        (array/push chain @{:source "overlay" :action m :priority 10000}))
      (when bid
        (when-let [lm (get keymaps/locals bid)
                   m (lookup-with-parents lm p)]
          (array/push chain @{:source "local" :action m :priority 9000}))
        (each mode-kw (mode/active-sorted bid)
          (when-let [m (lookup-in-mode mode-kw p)]
            (array/push chain @{:source (string mode-kw)
                                :action m
                                :priority (mode/priority mode-kw)}))))
      (when-let [m (lookup-with-parents modes/global-map p)]
        (array/push chain @{:source "global" :action m :priority 0}))
      (def res (when (not (empty? chain))
                 @{:action ((chain 0) :action)
                   :source ((chain 0) :source)
                   :chain chain}))
      (if (nil? res)
        (cache-put! ckey :keymaps/miss)
        (unless (or (table? (res :action)) (struct? (res :action)))
          (cache-put! ckey res)))
      res)))

(defn keymaps/resolve-action
  "Return the winning action for PATH in CTX, or nil."
  [ctx path]
  (when-let [res (keymaps/resolve ctx path)]
    (res :action)))

(defn- collect-map-chain-children! [root path seen items]
  (var shadowed false)
  (def visited-maps @{})
  (var cur root)
  (while (and cur (not (get visited-maps cur)))
    (put visited-maps cur true)
    (def sub (exact-submap cur path))
    (when (= sub :shadowed)
      (set shadowed true)
      (break))
    (if (or (table? sub) (struct? sub))
      (eachp [k v] sub
        (when (and (binding-key? k) (not (get seen k)))
          (put seen k true)
          (def group? (or (table? v) (struct? v)))
          (array/push items @{:id k
                              :hint k
                              :key k
                              :group group?
                              :title (modes/short-label v)
                              :action v})))
      (when (and (not (nil? sub)) (not (empty? path)))
        (set shadowed true)
        (break)))
    (set cur (keymap/parent cur)))
  shadowed)

(defn keymaps/children
  "Return sorted immediate child descriptors under PREFIX across overlay -> local -> active modes -> global (exact prefix descent; stops if shadowed by a scalar leaf)."
  [ctx &opt prefix]
  (def path (normalize-optional-prefix prefix))
  (def bid (ctx-bid ctx))
  (def items @[])
  (def seen @{})
  (var blocked false)
  (unless blocked
    (set blocked (collect-map-chain-children! modes/overlay-map path seen items)))
  (when (and bid (not blocked))
    (when-let [lm (get keymaps/locals bid)]
      (set blocked (collect-map-chain-children! lm path seen items)))
    (unless blocked
      (each mode-kw (mode/active-sorted bid)
        (when-let [spec (get modes/registry mode-kw)]
          (when (collect-map-chain-children! (spec :keymap) path seen items)
            (set blocked true)
            (break))
          (each pkw (mode/parents mode-kw)
            (when-let [psp (get modes/registry pkw)]
              (when (collect-map-chain-children! (psp :keymap) path seen items)
                (set blocked true)
                (break))))
          (when blocked (break))))))
  (unless blocked
    (collect-map-chain-children! modes/global-map path seen items))
  (sort items (fn [a b] (< (a :hint) (b :hint))))
  items)

(defn keymaps/stats
  "Return keymap resolution cache counters and current global version."
  []
  @{:size (length keymaps/cache)
    :limit keymaps/cache-limit
    :hits (get keymaps/stats-state :hits 0)
    :misses (get keymaps/stats-state :misses 0)
    :invalidations (get keymaps/stats-state :invalidations 0)
    :evictions (get keymaps/stats-state :evictions 0)
    :global-version keymaps/global-version})

# ---------- Reverse lookup, description, and conflict detection (M3-T4) ----------

(defn keymap/binding
  "Resolve PATH in CTX and return {:action :source :chain}, or nil if unbound."
  [ctx path]
  (keymaps/resolve ctx path))

(defn- collect-layer-entries [maps]
  (def seen @{})
  (def out @[])
  (each km maps
    (each e (keymap/bindings km true)
      (unless (get seen (e :key))
        (put seen (e :key) true)
        (array/push out e))))
  out)

(defn- precedence-layers [bid]
  (def layers @[])
  (array/push layers @{:source "overlay" :priority 10000 :maps @[modes/overlay-map]})
  (when (and bid (keymap/local? bid))
    (array/push layers @{:source "local" :priority 9000 :maps @[(get keymaps/locals bid)]}))
  (when bid
    (each mode-kw (mode/active-sorted bid)
      (when-let [spec (get modes/registry mode-kw)]
        (def mmaps @[])
        (when-let [km (spec :keymap)] (array/push mmaps km))
        (each pkw (mode/parents mode-kw)
          (when-let [psp (get modes/registry pkw)
                     pkm (psp :keymap)]
            (array/push mmaps pkm)))
        (unless (empty? mmaps)
          (array/push layers @{:source (string mode-kw)
                               :priority (mode/priority mode-kw)
                               :maps mmaps})))))
  (array/push layers @{:source "global" :priority 0 :maps @[modes/global-map]})
  layers)

(defn- action-matches-command? [act cmd-val cmd-str]
  (or (and (or (string? act) (symbol? act) (keyword? act))
           (= (string act) cmd-str))
      (= act cmd-val)))

(defn keymap/where-is
  "Scan overlay, local, active modes (with parents), and global for COMMAND in optional BID (default context/buffer). Returns sorted @{:key :source :priority :shadowed? :shadowed-by} entries."
  [command &opt bid]
  (def target-bid (if (nil? bid) (context/buffer) bid))
  (def cmd-str (string command))
  (def winners @{})
  (def hits @[])
  (each layer (precedence-layers target-bid)
    (def src (layer :source))
    (def prio (layer :priority))
    (each e (collect-layer-entries (layer :maps))
      (def kseq (e :key))
      (def prior (get winners kseq))
      (unless prior
        (put winners kseq @{:source src :action (e :action) :priority prio}))
      (when (action-matches-command? (e :action) command cmd-str)
        (array/push hits @{:key kseq
                           :source src
                           :priority prio
                           :shadowed? (not (nil? prior))
                           :shadowed-by (when prior (prior :source))}))))
  (sort hits (fn [a b]
               (cond
                 (not= (a :key) (b :key)) (< (a :key) (b :key))
                 (not= (a :priority) (b :priority)) (> (a :priority) (b :priority))
                 (< (a :source) (b :source)))))
  hits)

(defn- default-action-formatter [act]
  (cond
    (or (string? act) (symbol? act) (keyword? act)) (string act)
    (or (function? act) (cfunction? act)) "<fn>"
    (or (table? act) (struct? act)) "+prefix"
    (string act)))

(defn keymap/describe
  "Return a deterministic formatted string describing MAP-OR-NAME (keymap table, registered name, or mode name). Optional ACTION-FORMATTER customizes action labels."
  [map-or-name &opt action-formatter]
  (def fmt (or action-formatter default-action-formatter))
  (def km-label
    (cond
      (or (table? map-or-name) (struct? map-or-name))
      (or (when-let [nm (get-in map-or-name [:_meta :name])] (string nm)) "(anonymous keymap)")
      (or (keyword? map-or-name) (string? map-or-name) (symbol? map-or-name))
      (let [s (string/trim (string map-or-name))]
        (if (string/has-prefix? ":" s) (string/slice s 1) s))
      (string map-or-name)))
  (def resolved
    (cond
      (or (table? map-or-name) (struct? map-or-name)) map-or-name
      (or (keyword? map-or-name) (string? map-or-name) (symbol? map-or-name))
      (when (not (empty? km-label))
        (let [kw (normalize-kw km-label)]
          (or (keymap/get kw) (get-in modes/registry [kw :keymap]))))
      nil))
  (if (nil? resolved)
    (string "=== Unknown keymap: " km-label " ===")
    (let [lines @[ (string "=== Keymap: " km-label " ===") ]]
      (when-let [pkm (keymap/parent resolved)]
        (def plabel (or (when-let [nm (get-in pkm [:_meta :name])] (string nm)) "(anonymous keymap)"))
        (array/push lines (string "Parent: " plabel)))
      (array/push lines "")
      (def entries (keymap/bindings resolved true))
      (if (empty? entries)
        (array/push lines "  (empty)")
        (each e entries
          (array/push lines (string "  " (e :key) " -> " (fmt (e :action))))))
      (string/join lines "\n"))))

(defn- action-identity [act]
  (if (or (string? act) (symbol? act) (keyword? act))
    [:name (string act)]
    [:val act]))

(defn keymap/conflicts
  "Report duplicate key bindings across precedence layers for optional BID where a lower-precedence layer binds a different action."
  [&opt bid]
  (def target-bid (if (nil? bid) (context/buffer) bid))
  (def by-seq @{})
  (each layer (precedence-layers target-bid)
    (def src (layer :source))
    (def prio (layer :priority))
    (each e (collect-layer-entries (layer :maps))
      (def kseq (e :key))
      (unless (get by-seq kseq)
        (put by-seq kseq @[]))
      (array/push (get by-seq kseq)
                  @{:source src :action (e :action) :priority prio})))
  (def out @[])
  (eachp [kseq entries] by-seq
    (when (> (length entries) 1)
      (def winner (entries 0))
      (def win-id (action-identity (winner :action)))
      (def differing (filter |(not= (action-identity ($ :action)) win-id)
                             (array/slice entries 1)))
      (unless (empty? differing)
        (array/push out @{:key kseq
                          :winner winner
                          :shadowed differing}))))
  (sort out (fn [a b] (< (a :key) (b :key))))
  out)



