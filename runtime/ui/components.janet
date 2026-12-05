# runtime/ui/components.janet — Component Registry, Minimal Keyed Reconciler & Modeline/Statusline

(import ui/nodes :prefix "")
(import ui/chrome :prefix "")
(import core/hooks :prefix "")
(import core/scope :prefix "")
(import core/errors :prefix "")
(import core/commands :prefix "")
(import ui/log :prefix "")

(def- component-tiers @{:user @{} :plugin @{} :builtin @{}})
(def- tier-precedence [:user :plugin :builtin])
(var- component-gen 0)

(def ui/layout-regions [:top :bottom :left :right :center])
(def- frame-layouts @{})
(def- frame-modeline-data @{})
(def- dirty-frames @{})
(var- batch-depth 0)
(var- reconciling? false)
(var- flush-scheduled? false)

(defn- valid-region? [r]
  (not (nil? (find |(= $ r) ui/layout-regions))))

(defn- sanitize-data [v &opt depth]
  (def d (or depth 0))
  (if (> d 8)
    nil
    (cond
      (or (nil? v) (boolean? v) (number? v) (string? v) (symbol? v) (keyword? v)) v
      (indexed? v)
      (let [out @[]]
        (each x v
          (let [sx (sanitize-data x (+ d 1))]
            (when (not (nil? sx)) (array/push out sx))))
        out)
      (or (table? v) (struct? v))
      (let [out @{}]
        (eachp [k val] v
          (when (or (keyword? k) (string? k) (symbol? k))
            (let [sv (sanitize-data val (+ d 1))]
              (when (not (nil? sv))
                (put out k sv)))))
        out)
      nil)))

(defn- safe-log-warn [msg]
  (when (number? log/buf-id)
    (try
      (log/warn msg)
      ([_ _] nil))))

(defn- resolve-component-entry [name &opt tier]
  (let [kw (keyword name)]
    (if tier
      (let [t (keyword tier)]
        (when-let [bucket (get component-tiers t)
                   entry (get bucket kw)]
          (merge entry @{:tier t})))
      (prompt :found
        (each t tier-precedence
          (when-let [entry (get-in component-tiers [t kw])]
            (return :found (merge entry @{:tier t}))))
        nil))))

(defn ui/component/get
  "Return component spec for NAME (respecting user -> plugin -> builtin precedence, or explicit TIER), or nil."
  [name &opt tier]
  (when-let [entry (resolve-component-entry name tier)]
    (let [copy (table/clone (entry :spec))]
      (put copy :tier (entry :tier))
      (put copy :gen (entry :gen))
      copy)))

(defn ui/component/list
  "Return sorted array of all registered component names."
  []
  (let [seen @{}]
    (each t tier-precedence
      (when-let [b (get component-tiers t)]
        (eachp [k _] b (put seen k true))))
    (sorted (keys seen) (fn [a b] (< (string a) (string b))))))

(defn- build-placeholder-node [fid name &opt msg]
  (let [txt (or msg (string "[missing component :" name "]"))]
    (ui/node/new :label @{:frame fid :text txt :css-class "lr-modeline-label"})))

(defn ui/component/instantiate
  "Instantiate component NAME with PROPS and OPTS (`:frame`, `:tier`). Falls back to placeholder on missing/error."
  [name &opt props opts]
  (let [o (or opts @{})
        fid (or (get o :frame) (frame/window/current))
        entry (resolve-component-entry name (get o :tier))
        raw-p (or props @{})]
    (unless entry
      (safe-log-warn (string "ui/component/instantiate: unknown component :" name))
      (break (build-placeholder-node fid name)))
    (let [spec (entry :spec)
          defaults (or (get spec :props) @{})
          merged (merge defaults raw-p)
          ctx @{:frame fid :component (keyword name) :tier (entry :tier) :opts o}
          res (errors/guard {:phase :ui-component-build :component name :frame fid}
                (spec :build) merged ctx)]
      (if (and (res :ok) (number? (res :value)) (ui/node/alive? (res :value)))
        (res :value)
        (build-placeholder-node fid name (string "[error component :" name "]"))))))

(var- flush-dirty-frames-fn nil)

(defn- mark-component-dirty! [name]
  (let [kw (keyword name)]
    (eachp [fid state] frame-layouts
      (let [spec (state :spec)
            mounted (state :mounted)]
        (var hit false)
        (each r ui/layout-regions
          (each e (or (get spec r) @[])
            (when (and (or (table? e) (struct? e))
                       (= (keyword (or (get e :component) :_none)) kw))
              (put-in dirty-frames [fid r] true)
              (set hit true)))
          (when-let [rm (get mounted r)]
            (each m rm
              (when (= (get m :component) kw)
                (put-in dirty-frames [fid r] true)
                (set hit true)))))
        (when hit
          (unless (get dirty-frames fid)
            (put dirty-frames fid @{})))))
    (when (and (= batch-depth 0) (function? flush-dirty-frames-fn))
      (flush-dirty-frames-fn))))

(defn ui/component/register
  "Register component NAME with SPEC under TIER (`:builtin` | `:plugin` | `:user`, default `:builtin`)."
  [name spec &opt tier]
  (unless (or (table? spec) (struct? spec))
    (error "ui/component/register: spec must be a table or struct"))
  (unless (function? (get spec :build))
    (error "ui/component/register: spec requires :build function"))
  (let [kw (keyword name)
        t (keyword (or tier :builtin))
        bucket (get component-tiers t)]
    (unless bucket
      (error (string "ui/component/register: unknown tier :" t)))
    (+= component-gen 1)
    (put bucket kw @{:spec (table/clone spec) :gen component-gen :name kw})
    (mark-component-dirty! kw)
    kw))

(defn ui/component/override
  "Register a user-tier override for component NAME using SPEC."
  [name spec]
  (ui/component/register name spec :user))

(defn ui/component/unregister
  "Unregister component NAME from TIER (or highest-precedence tier if omitted)."
  [name &opt tier]
  (let [kw (keyword name)]
    (var removed false)
    (if tier
      (let [t (keyword tier)]
        (when (get-in component-tiers [t kw])
          (put-in component-tiers [t kw] nil)
          (set removed true)))
      (each t tier-precedence
        (when (get-in component-tiers [t kw])
          (put-in component-tiers [t kw] nil)
          (set removed true)
          (break))))
    (when removed
      (mark-component-dirty! kw))
    removed))

# ---------- Minimal keyed reconciler & batching ----------

(defn- modeline-live-data [fid]
  (or (get frame-modeline-data fid)
      (let [init @{:left "" :center "" :right "NORMAL" :markup true :visible true}]
        (put frame-modeline-data fid init)
        init)))

(defn- effective-props [fid comp-name raw-props]
  (let [entry (when comp-name (resolve-component-entry comp-name))
        defaults (if entry (or (get-in entry [:spec :props]) @{}) @{})
        rp (or raw-props @{})]
    (if (or (= comp-name :modeline) (= comp-name :statusline))
      (merge defaults (modeline-live-data fid) rp)
      (merge defaults rp))))

(defn- entry-key [entry region idx]
  (if-let [k (get entry :key)]
    k
    (let [cname (when (get entry :component) (keyword (get entry :component)))
          c-entry (when cname (resolve-component-entry cname))
          kfn (when c-entry (get-in c-entry [:spec :key]))]
      (if (function? kfn)
        (kfn (or (get entry :props) @{}))
        (do
          (safe-log-warn
            (string "ui/layout: missing :key in region :" region " at index " idx
                    (if cname (string " (:" cname ")") "")))
          [:pos region idx])))))

(defn- destroy-mounted! [m]
  (when m
    (let [nid (get m :node)
          cname (get m :component)
          fid (get m :frame)
          preserve? (true? (get m :preserve-node?))
          dfn (get m :destroy-fn)]
      (when (and (function? dfn) (number? nid) (ui/node/alive? nid))
        (errors/guard {:phase :ui-component-destroy :component cname :frame fid}
          dfn nid @{:frame fid :component cname}))
      (when (and (not preserve?) (number? nid) (ui/node/alive? nid))
        (errors/guard {:phase :ui-component-node-destroy :component cname :frame fid}
          ui/node/destroy! nid)))))

(defn- update-primitive-props! [nid new-props old-props]
  (let [diff @{}]
    (eachp [k v] (or new-props @{})
      (when (or (not (table? old-props)) (not= (get old-props k) v))
        (put diff k v)))
    (when (not (empty? diff))
      (ui/node/set! nid diff))))

(defn- build-mounted [fid region idx e k]
  (if-let [comp-raw (get e :component)]
    (let [cname (keyword comp-raw)
          c-entry (resolve-component-entry cname)
          spec (when c-entry (c-entry :spec))
          cgen (if c-entry (c-entry :gen) -1)
          props (effective-props fid cname (get e :props))
          ctx @{:frame fid :region region :index idx :key k :component cname
                :tier (when c-entry (c-entry :tier))}
          nid (ui/component/instantiate cname props ctx)
          preserve? (true? (when spec (get spec :preserve-node?)))]
      (when (or (= cname :modeline) (= cname :statusline))
        (native/ui/frame/set-node! fid :modeline nid))
      @{:key k
        :component cname
        :spec-gen cgen
        :preserve-node? preserve?
        :update-fn (when spec (get spec :update))
        :destroy-fn (when spec (get spec :destroy))
        :node nid
        :props props
        :frame fid
        :entry e})
    (let [kind (keyword (or (get e :kind) :label))
          props (merge @{:frame fid} (or (get e :props) @{}))
          nid (ui/node/new kind props)]
      @{:key k
        :kind kind
        :node nid
        :props (table/clone (or (get e :props) @{}))
        :frame fid
        :entry e})))

(defn- reconcile-region! [fid state region]
  (let [entries (or (get-in state [:spec region]) @[])
        old-mounted (or (get-in state [:mounted region]) @[])
        by-key @{}
        _ (each m old-mounted (put by-key (m :key) m))
        used @{}
        new-mounted @[]
        desired-nodes @[]]
    (for i 0 (length entries)
      (let [e (entries i)]
        (when (or (table? e) (struct? e))
          (let [k (entry-key e region i)
                prev (get by-key k)]
            (if-let [comp-raw (get e :component)]
              (let [cname (keyword comp-raw)
                    c-entry (resolve-component-entry cname)
                    cgen (if c-entry (c-entry :gen) -1)
                    reuse? (and prev
                                (not (get used k))
                                (= (get prev :component) cname)
                                (= (get prev :spec-gen) cgen)
                                (number? (get prev :node))
                                (ui/node/alive? (get prev :node)))]
                (if reuse?
                  (let [new-p (effective-props fid cname (get e :props))
                        old-p (or (get prev :props) @{})
                        nid (prev :node)
                        ufn (get prev :update-fn)
                        ctx @{:frame fid :region region :index i :key k :component cname
                              :tier (when c-entry (c-entry :tier))}]
                    (put used k true)
                    (if (function? ufn)
                      (errors/guard {:phase :ui-component-update :component cname :frame fid}
                        ufn nid new-p old-p ctx)
                      (when (not (get prev :preserve-node?))
                        (update-primitive-props! nid new-p old-p)))
                    (put prev :props new-p)
                    (put prev :entry e)
                    (array/push new-mounted prev)
                    (array/push desired-nodes nid))
                  (let [built (build-mounted fid region i e k)]
                    (array/push new-mounted built)
                    (array/push desired-nodes (built :node)))))
              (let [kind (keyword (or (get e :kind) :label))
                    reuse? (and prev
                                (not (get used k))
                                (nil? (get prev :component))
                                (= (get prev :kind) kind)
                                (number? (get prev :node))
                                (ui/node/alive? (get prev :node)))]
                (if reuse?
                  (let [new-p (table/clone (or (get e :props) @{}))
                        old-p (or (get prev :props) @{})
                        nid (prev :node)]
                    (put used k true)
                    (update-primitive-props! nid new-p old-p)
                    (put prev :props new-p)
                    (put prev :entry e)
                    (array/push new-mounted prev)
                    (array/push desired-nodes nid))
                  (let [built (build-mounted fid region i e k)]
                    (array/push new-mounted built)
                    (array/push desired-nodes (built :node))))))))))
    (let [cur-nodes (or (ui/region/get fid region) @[])]
      (unless (= cur-nodes desired-nodes)
        (ui/region/set fid region desired-nodes)))
    (each m old-mounted
      (unless (get used (m :key))
        (destroy-mounted! m)))
    (put-in state [:mounted region] new-mounted)))

(defn- schedule-deferred-flush! []
  (unless flush-scheduled?
    (set flush-scheduled? true)
    (scope/timer :global 0
      (fn []
        (set flush-scheduled? false)
        (when (function? flush-dirty-frames-fn)
          (flush-dirty-frames-fn))))))

(defn ui/layout/flush!
  "Flush pending dirty layout reconciliations immediately for FID (or all dirty frames)."
  [&opt fid]
  (when reconciling?
    (schedule-deferred-flush!)
    (break false))
  (set reconciling? true)
  (defer (set reconciling? false)
    (let [targets (if fid @[fid] (keys dirty-frames))]
      (each tfid targets
        (when-let [regs (get dirty-frames tfid)
                   state (get frame-layouts tfid)]
          (put dirty-frames tfid nil)
          (each r ui/layout-regions
            (when (or (empty? regs) (get regs r))
              (reconcile-region! tfid state r)))
          (put state :reconcile-count (+ (get state :reconcile-count 0) 1)))))
    true))

(set flush-dirty-frames-fn (fn [] (ui/layout/flush!)))

(defn ui/batch
  "Execute zero-arg THUNK while deferring layout reconciliation until outermost batch exit."
  [thunk]
  (unless (function? thunk) (error "ui/batch: thunk must be a function"))
  (+= batch-depth 1)
  (defer (do
           (-= batch-depth 1)
           (when (= batch-depth 0)
             (if reconciling?
               (schedule-deferred-flush!)
               (ui/layout/flush!))))
    (thunk)))

(defn ui/layout/set
  "Set declarative layout regions on frame FID from SPEC and reconcile."
  [fid spec]
  (unless (or (table? spec) (struct? spec))
    (error "ui/layout/set: spec must be a table or struct"))
  (let [f (or fid (frame/window/current))
        _ (when (nil? f) (error "ui/layout/set: no active frame"))
        state (or (get frame-layouts f)
                  (let [ns @{:spec @{} :mounted @{} :reconcile-count 0}]
                    (put frame-layouts f ns)
                    ns))
        dregs (or (get dirty-frames f) @{})]
    (eachp [k v] spec
      (let [rk (keyword k)]
        (when (valid-region? rk)
          (put-in state [:spec rk] (if (indexed? v) (map (fn [x] (if (or (table? x) (struct? x)) (table/clone x) x)) v) @[]))
          (put dregs rk true))))
    (put dirty-frames f dregs)
    (cond
      (> batch-depth 0) true
      reconciling? (do (schedule-deferred-flush!) true)
      :else (ui/layout/flush! f))))

(defn ui/layout/get
  "Return the current declarative layout spec table for frame FID (or nil)."
  [fid]
  (when-let [state (get frame-layouts fid)]
    (let [out @{}]
      (each r ui/layout-regions
        (when-let [v (get-in state [:spec r])]
          (put out r @[;v])))
      out)))

(defn ui/layout/stats
  "Return reconciler statistics (@{:reconcile-count n :mounted @{...}}) for frame FID."
  [fid]
  (when-let [state (get frame-layouts fid)]
    (let [m @{}]
      (each r ui/layout-regions
        (put m r (map (fn [x] @{:key (x :key)
                                :component (get x :component)
                                :kind (get x :kind)
                                :node (x :node)})
                      (or (get-in state [:mounted r]) @[]))))
      @{:reconcile-count (get state :reconcile-count 0) :mounted m})))

(defn ui/layout/snapshot
  "Return a serializable pure-data snapshot (@{:version 1 :regions @{...}}) for frame FID."
  [fid]
  (when-let [spec (ui/layout/get fid)]
    (let [regs @{}]
      (each r ui/layout-regions
        (when-let [entries (get spec r)]
          (let [arr @[]]
            (for i 0 (length entries)
              (let [e (entries i)]
                (when (or (table? e) (struct? e))
                  (let [out @{}
                        cname (when (get e :component) (keyword (get e :component)))
                        c-entry (when cname (resolve-component-entry cname))
                        sfn (when c-entry (get-in c-entry [:spec :serialize]))]
                    (when cname (put out :component cname))
                    (when (get e :kind) (put out :kind (keyword (get e :kind))))
                    (when (get e :key) (put out :key (sanitize-data (get e :key))))
                    (let [raw-p (or (get e :props) @{})
                          ser-p (if (function? sfn)
                                  (let [res (errors/guard {:phase :ui-component-serialize :component cname} sfn raw-p)]
                                    (if (res :ok) (res :value) raw-p))
                                  raw-p)]
                      (put out :props (or (sanitize-data ser-p) @{})))
                    (array/push arr out)))))
            (put regs r arr))))
      @{:version 1 :regions regs})))

(defn ui/layout/apply
  "Apply a pure-data layout snapshot or region table DATA onto frame FID."
  [fid data]
  (unless (or (table? data) (struct? data))
    (error "ui/layout/apply: snapshot must be a table or struct"))
  (let [regs (or (get data :regions) data)
        next-spec @{}]
    (each r ui/layout-regions
      (when-let [entries (get regs r)]
        (let [arr @[]]
          (each e entries
            (when (or (table? e) (struct? e))
              (let [out @{}
                    cname (when (get e :component) (keyword (get e :component)))
                    c-entry (when cname (resolve-component-entry cname))
                    dfn (when c-entry (get-in c-entry [:spec :deserialize]))
                    raw-p (or (get e :props) @{})
                    des-p (if (function? dfn)
                            (let [res (errors/guard {:phase :ui-component-deserialize :component cname} dfn raw-p)]
                              (if (res :ok) (res :value) raw-p))
                            raw-p)]
                (when cname (put out :component cname))
                (when (get e :kind) (put out :kind (keyword (get e :kind))))
                (when (get e :key) (put out :key (get e :key)))
                (put out :props (or des-p @{}))
                (array/push arr out))))
          (put next-spec r arr))))
    (ui/layout/set fid next-spec)))

# ---------- Built-in components & C++ setter shims ----------

(defn- sync-modeline-nodes! [box left-lbl center-lbl right-lbl props]
  (let [markup? (true? (get props :markup true))
        vis? (not (false? (get props :visible true)))
        l (string (or (get props :left) ""))
        c (string (or (get props :center) ""))
        r (string (or (get props :right) ""))]
    (ui/node/set! box @{:visible vis?})
    (ui/node/set! left-lbl @{:text l :markup markup?})
    (ui/node/set! center-lbl @{:text c :markup markup?})
    (ui/node/set! right-lbl @{:text r :markup markup?})))

(def- modeline-child-refs @{})

(ui/component/register :topbar
  @{:preserve-node? true
    :build (fn [_props ctx]
             (ui/frame/node (ctx :frame) :header))}
  :builtin)

(ui/component/register :sidebar
  @{:preserve-node? true
    :build (fn [_props ctx]
             (ui/frame/node (ctx :frame) :sidebar))}
  :builtin)

(ui/component/register :panes
  @{:preserve-node? true
    :build (fn [_props ctx]
             (ui/frame/node (ctx :frame) :workspace))}
  :builtin)

(ui/component/register :modeline
  @{:props @{:left "" :center "" :right "NORMAL" :markup true :visible true}
    :build
    (fn [props ctx]
      (let [fid (ctx :frame)
            root (ui/node/new :box @{:frame fid :orientation :horizontal :hexpand true :css-class "lr-modeline"})
            left-lbl (ui/node/new :label @{:frame fid :text "" :xalign 0.0 :ellipsize :end :css-class "lr-modeline-label"})
            sp1 (ui/node/new :spacer @{:frame fid :hexpand true})
            center-lbl (ui/node/new :label @{:frame fid :text "" :xalign 0.5 :ellipsize :end :css-class "lr-modeline-label"})
            sp2 (ui/node/new :spacer @{:frame fid :hexpand true})
            right-lbl (ui/node/new :label @{:frame fid :text "NORMAL" :xalign 1.0 :ellipsize :end :css-class "lr-modeline-right"})]
        (ui/node/append! root left-lbl)
        (ui/node/append! root sp1)
        (ui/node/append! root center-lbl)
        (ui/node/append! root sp2)
        (ui/node/append! root right-lbl)
        (sync-modeline-nodes! root left-lbl center-lbl right-lbl props)
        (put modeline-child-refs root @{:left left-lbl :center center-lbl :right right-lbl})
        (native/ui/frame/set-node! fid :modeline root)
        (native/ui/frame/set-node! fid :modeline-left left-lbl)
        (native/ui/frame/set-node! fid :modeline-center center-lbl)
        (native/ui/frame/set-node! fid :modeline-right right-lbl)
        (ui/node/on right-lbl :click
          (fn [_ev]
            (ui/context-menu/close fid)
            (ui/quick-panel/close fid)
            (frame/window/focus fid)
            (commands/invoke "command-prompt" @[] {:interactive true})))
        (ui/node/on root :context-menu
          (fn [ev]
            (ui/modeline/open-context-menu fid (or (get ev :root-x) 40) (or (get ev :root-y) 40))))
        root))
    :update
    (fn [node props _old _ctx]
      (when-let [refs (get modeline-child-refs node)]
        (sync-modeline-nodes! node (refs :left) (refs :center) (refs :right) props)))
    :destroy
    (fn [node _ctx]
      (put modeline-child-refs node nil))}
  :builtin)

(defn- format-statusline-props [props]
  (if-let [explicit (get props :text)]
    @{:left (string explicit)
      :center (or (get props :center) "")
      :right (or (get props :right) "")
      :markup (true? (get props :text-markup false))
      :visible (not (false? (get props :visible true)))}
    @{:left (string (or (get props :left) ""))
      :center (string (or (get props :center) ""))
      :right (string (or (get props :right) ""))
      :markup (true? (get props :markup true))
      :visible (not (false? (get props :visible true)))}))

(ui/component/register :statusline
  @{:props @{:left "" :center "" :right "" :markup true :visible true}
    :build
    (fn [props ctx]
      (let [fid (ctx :frame)
            p (format-statusline-props props)
            root (ui/node/new :box @{:frame fid :orientation :horizontal :hexpand true :css-class "lr-modeline"})
            left-lbl (ui/node/new :label @{:frame fid :text "" :xalign 0.0 :ellipsize :end :css-class "lr-modeline-label"})
            sp1 (ui/node/new :spacer @{:frame fid :hexpand true})
            center-lbl (ui/node/new :label @{:frame fid :text "" :xalign 0.5 :ellipsize :end :css-class "lr-modeline-label"})
            sp2 (ui/node/new :spacer @{:frame fid :hexpand true})
            right-lbl (ui/node/new :label @{:frame fid :text "" :xalign 1.0 :ellipsize :end :css-class "lr-modeline-right"})]
        (ui/node/append! root left-lbl)
        (ui/node/append! root sp1)
        (ui/node/append! root center-lbl)
        (ui/node/append! root sp2)
        (ui/node/append! root right-lbl)
        (sync-modeline-nodes! root left-lbl center-lbl right-lbl p)
        (put modeline-child-refs root @{:left left-lbl :center center-lbl :right right-lbl})
        (native/ui/frame/set-node! fid :modeline root)
        (native/ui/frame/set-node! fid :modeline-left left-lbl)
        (native/ui/frame/set-node! fid :modeline-center center-lbl)
        (native/ui/frame/set-node! fid :modeline-right right-lbl)
        root))
    :update
    (fn [node props _old _ctx]
      (when-let [refs (get modeline-child-refs node)]
        (sync-modeline-nodes! node (refs :left) (refs :center) (refs :right) (format-statusline-props props))))
    :destroy
    (fn [node _ctx]
      (put modeline-child-refs node nil))}
  :builtin)

(defn- update-mounted-bars-in-place! [fid]
  (when-let [state (get frame-layouts fid)
             mounted (get state :mounted)]
    (each r ui/layout-regions
      (when-let [items (get mounted r)]
        (for i 0 (length items)
          (let [m (items i)
                cname (get m :component)]
            (when (and (or (= cname :modeline) (= cname :statusline))
                       (number? (m :node))
                       (ui/node/alive? (m :node)))
              (let [entry (get m :entry)
                    old-p (or (get m :props) @{})
                    new-p (effective-props fid cname (when entry (get entry :props)))
                    ufn (get m :update-fn)
                    c-entry (resolve-component-entry cname)
                    ctx @{:frame fid :region r :index i :key (m :key) :component cname
                          :tier (when c-entry (c-entry :tier))}]
                (put m :props new-p)
                (if (function? ufn)
                  (errors/guard {:phase :ui-component-update :component cname :frame fid}
                    ufn (m :node) new-p old-p ctx)
                  (update-primitive-props! (m :node) new-p old-p))))))))))

(defn ui/layout/on-modeline-set
  "Shim invoked by C++ Frame::set_modeline to update mounted :modeline/:statusline components in place."
  [fid left center right markup]
  (let [d (modeline-live-data fid)]
    (put d :left (or left ""))
    (put d :center (or center ""))
    (put d :right (or right ""))
    (put d :markup (true? markup)))
  (update-mounted-bars-in-place! fid)
  true)

(defn ui/layout/on-modeline-visible
  "Shim invoked by C++ Frame::set_modeline_visible to update mounted :modeline/:statusline visibility in place."
  [fid visible]
  (put (modeline-live-data fid) :visible (true? visible))
  (update-mounted-bars-in-place! fid)
  true)

(defn ui/layout/default-spec
  "Return a fresh default layout spec composing `:top`, `:left`, `:center`, `:right`, and `:bottom`."
  []
  @{:top    @[@{:component :topbar :key :topbar}]
    :left   @[@{:component :sidebar :key :sidebar}]
    :center @[@{:component :panes :key :panes}]
    :right  @[]
    :bottom @[@{:component :modeline :key :modeline}]})

(defn ui/layout/init-frame
  "Initialize declarative layout state on newly created frame FID."
  [fid]
  (when (and (number? fid) (nil? (get frame-layouts fid)))
    (modeline-live-data fid)
    (put frame-layouts fid @{:spec (ui/layout/default-spec)
                             :mounted @{}
                             :reconcile-count 0})
    (let [regs @{}]
      (each r ui/layout-regions (put regs r true))
      (put dirty-frames fid regs))
    (if (= batch-depth 0)
      (ui/layout/flush! fid)
      true)))

(hook/add :on-frame-new :ui-layout-init-frame
  (fn [fid] (ui/layout/init-frame fid))
  {:priority 8})

(hook/add :on-frame-close :ui-layout-cleanup
  (fn [fid]
    (when (number? fid)
      (put frame-layouts fid nil)
      (put frame-modeline-data fid nil)
      (put dirty-frames fid nil)))
  {:priority 80})
