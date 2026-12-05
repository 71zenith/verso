# runtime/ui/decorations.janet — Composable Page Overlay Decoration Registry
# Ownership: global registry of decoration providers; buffer-scoped providers owned by their buffer scope.
# Public API: decorations/register, decorations/unregister, decorations/refresh,
#             decorations/clear, decorations/providers, decorations/compute, decorations/draw.

(import core/hooks :prefix "")
(import core/scope :prefix "")
(import core/errors :prefix "")
(import core/modes :prefix "")
(import core/util :prefix "")

(def decorations/registry @{})      # Owner: global service (id-kw -> normalized provider spec)
(def decorations/layers @{})        # Owner: global service (layer-kw -> owner id-kw)
(def decorations/logged-errors @{}) # Owner: global service (id-kw -> true; log-once latch)

(defn- truthy [v] (not (or (nil? v) (false? v))))

(defn- doc-buffer? [bid]
  (and (number? bid)
       (not (nil? (util/buf-alive? bid)))
       (= (try (buf/state/type bid) ([_ _] nil)) :document)))

(defn- live-doc-buffers []
  (filter doc-buffer? (or (try (buf/lifecycle/list) ([_ _] @[])) @[])))

(defn- visible-or-current-pages [bid]
  (def vp (try (doc/page/visible bid) ([_ _] nil)))
  (if (and (indexed? vp) (> (length vp) 0))
    vp
    (let [info (try (doc/state/info bid) ([_ _] nil))]
      @[(or (when info (get info :page)) 1)])))

(defn- make-ctx [bid page]
  @{:buf bid
    :page page
    :mode (fn [kw] (mode/state bid kw))})

(defn- run-provider-fn [p phase f & args]
  (def id (p :id))
  (if (get decorations/logged-errors id)
    (try
      (let [v (f ;args)]
        (put decorations/logged-errors id nil)
        @{:ok true :value v})
      ([_ _] @{:ok false :value nil}))
    (let [res (errors/guard @{:phase phase :provider id :layer (p :layer)} f ;args)]
      (unless (res :ok)
        (put decorations/logged-errors id true))
      res)))

(defn- page-matches? [res page]
  (cond
    (or (nil? res) (false? res)) false
    (indexed? res) (not (nil? (find |(= $ page) res)))
    (number? res) (= res page)
    true true))

(defn- coerce-ops [val]
  (cond
    (array? val) val
    (tuple? val) @[;val]
    true @[]))

(defn- provider-sort-cmp [a b]
  (if (not= (a :priority) (b :priority))
    (> (a :priority) (b :priority))
    (< (string (a :id)) (string (b :id)))))

(defn- compute-provider-on-page [p bid page]
  (def ctx (make-ctx bid page))
  (def pred-ok
    (if-let [pred (p :predicate)]
      (if (or (function? pred) (cfunction? pred))
        (let [r (run-provider-fn p :decoration-predicate pred ctx)]
          (and (r :ok) (truthy (r :value))))
        true)
      true))
  (if (not pred-ok)
    @[]
    (let [page-ok
          (if-let [pfn (p :pages)]
            (if (or (function? pfn) (cfunction? pfn))
              (let [r (run-provider-fn p :decoration-pages pfn ctx)]
                (and (r :ok) (page-matches? (r :value) page)))
              true)
            true)]
      (if (not page-ok)
        @[]
        (let [dres (run-provider-fn p :decoration-draw (p :draw) ctx)]
          (if (dres :ok) (coerce-ops (dres :value)) @[]))))))

(defn decorations/unregister
  "Unregister decoration provider ID, detach any buffer scope handle, and erase its layer on live docs."
  [id]
  (def pid (keyword id))
  (if-let [p (get decorations/registry pid)]
    (do
      (when-let [sbuf (get p :scope-buf)
                 sh (get p :scope-handle)]
        (scope/unregister sbuf sh))
      (put decorations/registry pid nil)
      (when (= (get decorations/layers (p :layer)) pid)
        (put decorations/layers (p :layer) nil))
      (put decorations/logged-errors pid nil)
      (each bid (live-doc-buffers)
        (try (overlay/layer/draw bid (p :layer) @[]) ([_ _] nil)))
      true)
    false))

(defn decorations/register
  "Register decoration provider table/struct PROVIDER.
   Rejects duplicate :id or duplicate :layer ownership via `errors/raise`."
  [provider]
  (unless (or (table? provider) (struct? provider))
    (errors/raise :decorations "decorations/register: provider must be a table or struct"))
  (def id (get provider :id))
  (unless (keyword? id)
    (errors/raise :decorations "decorations/register: :id must be a keyword" {:id id}))
  (def layer (if (nil? (get provider :layer)) id (get provider :layer)))
  (unless (keyword? layer)
    (errors/raise :decorations "decorations/register: :layer must be a keyword" {:id id :layer layer}))
  (def draw-fn (get provider :draw))
  (unless (or (function? draw-fn) (cfunction? draw-fn))
    (errors/raise :decorations "decorations/register: :draw must be callable" {:id id}))
  (when (has-key? decorations/registry id)
    (errors/raise :decorations (string "decorations/register: duplicate provider id :" id) {:id id}))
  (when (has-key? decorations/layers layer)
    (errors/raise :decorations
                  (string "decorations/register: layer :" layer " already owned by :" (get decorations/layers layer))
                  {:id id :layer layer}))
  (def raw-scope (if (nil? (get provider :scope)) :global (get provider :scope)))
  (var scope-buf nil)
  (var norm-scope :global)
  (cond
    (= raw-scope :global) nil
    (or (table? raw-scope) (struct? raw-scope))
    (let [sbid (or (get raw-scope :buffer) (get raw-scope :buf))]
      (unless (and (number? sbid) (or (util/buf-alive? sbid) (scope/alive? sbid)))
        (errors/raise :decorations "decorations/register: :scope {:buffer bid} requires a live buffer"
                      {:id id :scope raw-scope}))
      (set scope-buf sbid)
      (set norm-scope {:buffer sbid}))
    true
    (errors/raise :decorations "decorations/register: :scope must be :global or {:buffer bid}"
                  {:id id :scope raw-scope}))
  (def prio (if (number? (get provider :priority)) (get provider :priority) 50))
  (var sh nil)
  (when scope-buf
    (scope/ensure :buffer scope-buf :global)
    (set sh [:decoration id])
    (scope/register scope-buf :decoration sh (fn [_] (decorations/unregister id))))
  (put decorations/registry id
       @{:id id
         :layer layer
         :priority prio
         :scope norm-scope
         :scope-buf scope-buf
         :scope-handle sh
         :predicate (get provider :predicate)
         :pages (get provider :pages)
         :draw draw-fn
         :invalidate (get provider :invalidate)
         :doc (string (or (get provider :doc) ""))})
  (put decorations/layers layer id)
  (put decorations/logged-errors id nil)
  id)

(defn decorations/providers
  "Return active providers matching optional BID, sorted by :priority descending then :id."
  [&opt bid]
  (def out @[])
  (eachp [_ p] decorations/registry
    (def sbuf (get p :scope-buf))
    (when (or (nil? bid) (nil? sbuf) (= sbuf bid))
      (array/push out p)))
  (sort out provider-sort-cmp)
  out)

(defn decorations/compute
  "Purely compute `@{layer ops ...}` for BID on PAGE across sorted matching providers."
  [bid page]
  (def out @{})
  (when (not (nil? bid))
    (each p (decorations/providers bid)
      (put out (p :layer) (compute-provider-on-page p bid page))))
  out)

(defn- draw-selected-providers [bid pages providers]
  (when (doc-buffer? bid)
    (def combined @{})
    (each p providers
      (def layer (p :layer))
      (def acc @[])
      (each pg pages
        (def pops (compute-provider-on-page p bid pg))
        (when (> (length pops) 0)
          (array/concat acc pops)))
      (put combined layer acc))
    (each p providers
      (def layer (p :layer))
      (try
        (overlay/layer/draw bid layer (or (get combined layer) @[]))
        ([_ _] nil)))
    combined))

(defn decorations/draw
  "Compute and apply all provider page layers for live document buffer BID on PAGE."
  [bid page]
  (when (doc-buffer? bid)
    (draw-selected-providers bid @[page] (decorations/providers bid))))

(defn decorations/refresh
  "Refresh decoration layers for live document buffer BID on PAGE, or all visible pages when PAGE is nil."
  [bid &opt page]
  (when (doc-buffer? bid)
    (def pages (if (number? page) @[page] (visible-or-current-pages bid)))
    (draw-selected-providers bid pages (decorations/providers bid))))

(defn decorations/clear
  "Erase LAYER (or all registered provider layers for BID when LAYER is nil) on document buffer BID."
  [bid &opt layer]
  (when (doc-buffer? bid)
    (if (not (nil? layer))
      (try (overlay/layer/draw bid (keyword layer) @[]) ([_ _] nil))
      (each p (decorations/providers bid)
        (try (overlay/layer/draw bid (p :layer) @[]) ([_ _] nil))))
    true))

# Module-level refresh hooks (after plugin hooks at 65 and attach-major-mode at 15).
(hook/add :on-page-turn :decorations-page-turn
  (fn [bid page] (when (doc-buffer? bid) (decorations/refresh bid page)))
  {:priority 80})

(hook/add :on-doc-open :decorations-doc-open
  (fn [bid _path] (when (doc-buffer? bid) (decorations/refresh bid)))
  {:priority 80})

(hook/add :on-canvas-resize :decorations-canvas-resize
  (fn [bid _w _h] (when (doc-buffer? bid) (decorations/refresh bid)))
  {:priority 80})

(hook/add :on-theme-change :decorations-theme-change
  (fn [_theme]
    (each bid (live-doc-buffers)
      (decorations/refresh bid)))
  {:priority 80})

(hook/add :on-mode-change :decorations-mode-change
  (fn [bid _mode _enabled?] (when (doc-buffer? bid) (decorations/refresh bid)))
  {:priority 80})

(hook/add :on-opt-change :decorations-opt-change
  (fn [k _v]
    (def ev @{:event :opt-change :key k})
    (each bid (live-doc-buffers)
      (def pages (visible-or-current-pages bid))
      (def pg (first pages))
      (def matched @[])
      (each p (decorations/providers bid)
        (when-let [inv (p :invalidate)]
          (when (or (function? inv) (cfunction? inv))
            (def res (run-provider-fn p :decoration-invalidate inv (make-ctx bid pg) ev))
            (when (and (res :ok) (truthy (res :value)))
              (array/push matched p)))))
      (when (> (length matched) 0)
        (draw-selected-providers bid pages matched))))
  {:priority 80})
