# Hierarchical keymap definitions, parent chains, prefix binding/unbinding, and introspection.
# Keymaps remain nested tables with metadata stored under :_meta (matching :_label convention).
# Keys beginning with : or _ (plus non-string keyword keys) are metadata, not bindings.

(import errors :prefix "")
(import modes :prefix "")
(import scope :prefix "")
(import hooks :prefix "")
(import context :prefix "")

(def keymaps/registry @{})        # keyword name -> keymap table
(def keymaps/locals @{})          # bid -> buffer-local keymap table
(var keymaps/global-version 0)    # bumped on global/overlay/named-map mutations
(def keymaps/buffer-versions @{}) # bid -> version int (bumped on local/mode changes)

# Wired below to `keymaps/invalidate`.
(var keymaps/on-mutate-fn nil)

(defn- notify-mutate [&opt target]
  (when keymaps/on-mutate-fn
    (keymaps/on-mutate-fn target)))

(defn keymaps/invalidate
  "Invalidate cached keymap lookups globally (when BID is nil) or for buffer BID."
  [&opt bid]
  (if (nil? bid)
    (+= keymaps/global-version 1)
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
      (put keymaps/buffer-versions id nil)))
  {:priority 50})

