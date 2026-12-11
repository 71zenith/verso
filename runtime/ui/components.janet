# runtime/ui/components.janet — Component Registry, Keyed Reconciler & Pane Host

(import ui/nodes :prefix "")
(import core/hooks :prefix "")
(import core/scope :prefix "")
(import core/errors :prefix "")
(import ui/log :prefix "")

(def- component-tiers @{:user @{} :plugin @{} :builtin @{}})
(def- tier-precedence [:user :plugin :builtin])
(var- component-gen 0)

(def ui/layout-regions [:top :bottom :left :right :center :float])
(def- frame-layouts @{})
(def- frame-state @{})
(def- pane-mounted-components @{})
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

(defn- resolve-spec-attr [name attr]
  (when name
    (let [kw (keyword name)]
      (prompt :found
        (each t tier-precedence
          (when-let [val (get-in component-tiers [t kw :spec attr])]
            (return :found val)))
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
(var- remount-pane-components-fn nil)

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
    (when (function? remount-pane-components-fn)
      (remount-pane-components-fn kw))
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

# ---------- Keyed reconciler, reactive per-frame state & batching ----------

(defn- resolve-state-init [state-key]
  (let [target (keyword state-key)]
    (prompt :found
      (each t tier-precedence
        (when-let [bucket (get component-tiers t)]
          (eachp [cname entry] bucket
            (when (= (resolve-spec-attr cname :state-key) target)
              (when-let [ifn (get-in entry [:spec :state-init])]
                (when (function? ifn)
                  (return :found ifn)))))))
      nil)))

(defn ui/layout/get-state
  "Return the per-frame reactive state table for KEY on frame FID, initializing lazily via INIT-FN or registered `:state-init`."
  [fid key &opt init-fn]
  (let [k (keyword key)
        fmap (or (get frame-state fid)
                 (let [m @{}]
                   (put frame-state fid m)
                   m))]
    (or (get fmap k)
        (let [ifn (or (when (function? init-fn) init-fn) (resolve-state-init k))
              res (when (function? ifn)
                    (errors/guard {:phase :ui-component-state-init :state-key k :frame fid}
                      ifn fid))
              raw (when (and res (res :ok)) (res :value))
              init (if (or (table? raw) (struct? raw)) (table/clone raw) @{})]
          (put fmap k init)
          init))))

(defn- effective-props [fid comp-name raw-props]
  (let [entry (when comp-name (resolve-component-entry comp-name))
        defaults (if entry (or (get-in entry [:spec :props]) @{}) @{})
        rp (or raw-props @{})
        skey (when comp-name (resolve-spec-attr comp-name :state-key))]
    (if skey
      (merge defaults (ui/layout/get-state fid skey) rp)
      (merge defaults rp))))

(defn- update-primitive-props! [nid new-props old-props]
  (let [diff @{}]
    (eachp [k v] (or new-props @{})
      (when (or (not (table? old-props)) (not= (get old-props k) v))
        (put diff k v)))
    (when (not (empty? diff))
      (ui/node/set! nid diff))))

(defn- update-mounted-entry! [fid region idx m]
  (let [cname (get m :component)
        nid (get m :node)
        entry (get m :entry)
        old-p (or (get m :props) @{})
        new-p (effective-props fid cname (when entry (get entry :props)))
        ufn (get m :update-fn)
        c-entry (when cname (resolve-component-entry cname))
        ctx @{:frame fid :region region :index idx :key (m :key) :component cname
              :tier (when c-entry (c-entry :tier))
              :place (get m :resolved-place)}]
    (put m :props new-p)
    (if (function? ufn)
      (errors/guard {:phase :ui-component-update :component cname :frame fid}
        ufn nid new-p old-p ctx)
      (unless (get m :preserve-node?)
        (update-primitive-props! nid new-p old-p)))))

(defn ui/layout/refresh-state!
  "Re-evaluate props and invoke `:update` in place on mounted components subscribing to `:state-key` KEY on FID (or all frames if nil)."
  [fid key]
  (let [target-key (keyword key)
        targets (if fid @[fid] (keys frame-layouts))]
    (each tfid targets
      (when-let [state (get frame-layouts tfid)
                 mounted (get state :mounted)]
        (each r ui/layout-regions
          (when-let [items (get mounted r)]
            (for i 0 (length items)
              (let [m (items i)
                    cname (get m :component)
                    nid (get m :node)]
                (when (and cname
                           (= (resolve-spec-attr cname :state-key) target-key)
                           (number? nid)
                           (ui/node/alive? nid))
                  (update-mounted-entry! tfid r i m))))))))
    true))

(defn ui/layout/set-state!
  "Merge PATCH-OR-FN into per-frame reactive state KEY on frame FID and update subscribed mounted components in place."
  [fid key patch-or-fn]
  (when (number? fid)
    (let [k (keyword key)
          st (ui/layout/get-state fid k)]
      (cond
        (function? patch-or-fn)
        (let [res (patch-or-fn st fid)]
          (when (or (table? res) (struct? res))
            (put-in frame-state [fid k] (if (table? res) res (table/clone res)))))

        (or (table? patch-or-fn) (struct? patch-or-fn))
        (eachp [pk pv] patch-or-fn
          (put st pk pv)))
      (ui/layout/refresh-state! fid k))))

(defn- resolve-float-placement [fid place]
  (if (or (table? place) (struct? place))
    (let [out (table/clone place)
          anc (get out :anchor)]
      (when (or (table? anc) (struct? anc))
        (let [a2 (table/clone anc)
              n (get a2 :node)]
          (when (or (keyword? n) (string? n))
            (when-let [resolved-nid (ui/frame/node fid n)]
              (put a2 :node resolved-nid)))
          (put out :anchor a2)))
      out)
    @{}))

(defn- entry-key [entry region idx]
  (if-let [k (get entry :key)]
    k
    (let [cname (when (get entry :component) (keyword (get entry :component)))
          c-entry (when cname (resolve-component-entry cname))
          kfn (when c-entry (get-in c-entry [:spec :key]))]
      (if (function? kfn)
        (let [res (errors/guard {:phase :ui-component-key :component cname :region region}
                    kfn (or (get entry :props) @{}))]
          (if (and (res :ok) (not (nil? (res :value))))
            (res :value)
            [:pos region idx]))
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
          region (get m :region)
          preserve? (true? (get m :preserve-node?))
          fslot (get m :frame-slot)
          dfn (get m :destroy-fn)
          alive? (and (number? nid) (ui/node/alive? nid))]
      (when (and (= region :float) (not preserve?) alive?)
        (errors/guard {:phase :ui-component-float-close :component cname :frame fid}
          ui/float/close nid))
      (when (function? dfn)
        (errors/guard {:phase :ui-component-destroy :component cname :frame fid}
          dfn nid @{:frame fid :component cname}))
      (when (and fslot alive? (number? fid) (= (ui/frame/node fid fslot) nid))
        (native/ui/frame/set-node! fid fslot nil))
      (when (and (not preserve?) (number? nid) (ui/node/alive? nid))
        (errors/guard {:phase :ui-component-node-destroy :component cname :frame fid}
          ui/node/destroy! nid)))))

(defn- build-mounted [fid region idx e k]
  (let [place (get e :place)
        resolved-place (when (= region :float) (resolve-float-placement fid place))]
    (if-let [comp-raw (get e :component)]
      (let [cname (keyword comp-raw)
            c-entry (resolve-component-entry cname)
            spec (when c-entry (c-entry :spec))
            cgen (if c-entry (c-entry :gen) -1)
            props (effective-props fid cname (get e :props))
            ctx @{:frame fid :region region :index idx :key k :component cname
                  :tier (when c-entry (c-entry :tier))
                  :place resolved-place}
            nid (ui/component/instantiate cname props ctx)
            preserve? (true? (when spec (get spec :preserve-node?)))
            fslot (resolve-spec-attr cname :frame-slot)]
        (when (and fslot (number? fid) (number? nid) (ui/node/alive? nid))
          (native/ui/frame/set-node! fid fslot nid))
        @{:key k
          :component cname
          :spec-gen cgen
          :preserve-node? preserve?
          :frame-slot fslot
          :update-fn (when spec (get spec :update))
          :destroy-fn (when spec (get spec :destroy))
          :node nid
          :props props
          :frame fid
          :region region
          :place place
          :resolved-place resolved-place
          :entry e})
      (let [kind (keyword (or (get e :kind) :label))
            props (merge @{:frame fid} (or (get e :props) @{}))
            nid (ui/node/new kind props)]
        @{:key k
          :kind kind
          :node nid
          :props (table/clone (or (get e :props) @{}))
          :frame fid
          :region region
          :place place
          :resolved-place resolved-place
          :entry e}))))

(defn- record-reused! [used k prev e resolved-place new-mounted desired-nodes]
  (put used k true)
  (put prev :entry e)
  (put prev :place (get e :place))
  (put prev :resolved-place resolved-place)
  (array/push new-mounted prev)
  (array/push desired-nodes (prev :node)))

(defn- push-newly-built! [fid region i e k new-mounted desired-nodes]
  (let [built (build-mounted fid region i e k)]
    (array/push new-mounted built)
    (array/push desired-nodes (built :node))))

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
                prev (get by-key k)
                resolved-place (when (= region :float) (resolve-float-placement fid (get e :place)))]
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
                  (do
                    (record-reused! used k prev e resolved-place new-mounted desired-nodes)
                    (update-mounted-entry! fid region i prev))
                  (push-newly-built! fid region i e k new-mounted desired-nodes)))
              (let [kind (keyword (or (get e :kind) :label))
                    reuse? (and prev
                                (not (get used k))
                                (nil? (get prev :component))
                                (= (get prev :kind) kind)
                                (number? (get prev :node))
                                (ui/node/alive? (get prev :node)))]
                (if reuse?
                  (let [new-p (table/clone (or (get e :props) @{}))
                        old-p (or (get prev :props) @{})]
                    (update-primitive-props! (prev :node) new-p old-p)
                    (put prev :props new-p)
                    (record-reused! used k prev e resolved-place new-mounted desired-nodes))
                  (push-newly-built! fid region i e k new-mounted desired-nodes))))))))
    (if (= region :float)
      (do
        (put-in state [:mounted region] new-mounted)
        (each m old-mounted
          (unless (get used (m :key))
            (destroy-mounted! m)))
        (let [cur-floats (or (ui/region/get fid :float) @[])]
          (each m new-mounted
            (let [nid (m :node)
                  resolved (or (get m :resolved-place) @{})]
              (when (and (number? nid) (ui/node/alive? nid))
                (let [in-float? (not (nil? (find |(= $ nid) cur-floats)))
                      prev-place (get m :applied-place)]
                  (cond
                    (not in-float?)
                    (let [vis? (not (false? (ui/node/get nid :visible)))]
                      (ui/float/open fid nid resolved)
                      (unless vis?
                        (ui/node/set! nid @{:visible false}))
                      (put m :applied-place resolved))

                    (not= prev-place resolved)
                    (do
                      (ui/node/place nid resolved)
                      (put m :applied-place resolved)))))))))
      (do
        (let [cur-nodes (or (ui/region/get fid region) @[])]
          (unless (= cur-nodes desired-nodes)
            (ui/region/set fid region desired-nodes)))
        (put-in state [:mounted region] new-mounted)
        (each m old-mounted
          (unless (get used (m :key))
            (destroy-mounted! m)))))))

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
                    (when (get e :place) (put out :place (sanitize-data (get e :place))))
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
                (when (get e :place) (put out :place (sanitize-data (get e :place))))
                (put out :props (or des-p @{}))
                (array/push arr out))))
          (put next-spec r arr))))
    (ui/layout/set fid next-spec)))

# ---------- Built-in frame host components & generic pane host ----------

(ui/component/register :topbar
  @{:doc "Native window top header bar node."
    :preserve-node? true
    :build (fn [_props ctx]
             (ui/frame/node (ctx :frame) :header))}
  :builtin)

(ui/component/register :panes
  @{:doc "Workspace pane layout root hosting the `:split` / `:native` node tree."
    :preserve-node? true
    :build (fn [_props ctx]
             (ui/frame/node (ctx :frame) :workspace))}
  :builtin)

(defn ui/pane/unmount-component
  "Unmount and destroy any component mounted inside pane PID (or CONTAINER-NID) on frame FID."
  [fid pid &opt container-nid]
  (let [key-id (if (and (number? pid) (> pid 0))
                 pid
                 (when (number? container-nid) [:container container-nid]))]
    (when-let [m (when key-id (get pane-mounted-components key-id))]
      (when (or (nil? fid) (= (get m :frame) fid))
        (put pane-mounted-components key-id nil)
        (let [root (get m :root)
              dfn (get m :destroy-fn)
              cname (get m :component)]
          (when (function? dfn)
            (errors/guard {:phase :ui-component-destroy :component cname :frame (get m :frame)}
              dfn root @{:frame (get m :frame) :pane (get m :pane) :buf (get m :buf) :component cname}))
          (when (and (number? root) (ui/node/alive? root))
            (ui/node/destroy! root)))
        true))))

(defn ui/pane/mount-component
  "Mount registered component COMP-NAME into CONTAINER-NID for optional pane PID / buffer BUF-ID on frame FID."
  [fid pid buf-id comp-name container-nid &opt extra-props]
  (when (and (number? fid) (number? container-nid) (ui/node/alive? container-nid))
    (ui/pane/unmount-component fid pid container-nid)
    (let [kw (keyword comp-name)
          c-entry (resolve-component-entry kw)
          spec (when c-entry (c-entry :spec))
          eff-pid (when (and (number? pid) (> pid 0)) pid)
          key-id (or eff-pid [:container container-nid])
          clean-extra (merge @{} (or extra-props @{}))
          props (merge @{:frame fid :pane eff-pid :buf buf-id} clean-extra)
          root (ui/component/instantiate kw props @{:frame fid :pane eff-pid :buf buf-id :container container-nid})]
      (when (and (number? root) (ui/node/alive? root))
        (ui/node/append! container-nid root)
        (put pane-mounted-components key-id @{:frame fid
                                              :pane eff-pid
                                              :buf buf-id
                                              :component kw
                                              :container container-nid
                                              :root root
                                              :props clean-extra
                                              :destroy-fn (when spec (get spec :destroy))
                                              :rebind-fn (resolve-spec-attr kw :on-pane-rebind)
                                              :nodes-fn (resolve-spec-attr kw :nodes)})
        root))))

(defn ui/pane/rebind-component-pane
  "Rebind a mounted pane component in CONTAINER-NID from OLD-PID to NEW-PID without rebuilding."
  [container-nid old-pid new-pid]
  (let [old-key (if (and (number? old-pid) (> old-pid 0))
                  old-pid
                  (when (number? container-nid) [:container container-nid]))
        new-eff (when (and (number? new-pid) (> new-pid 0)) new-pid)
        new-key (or new-eff (when (number? container-nid) [:container container-nid]))]
    (when-let [m (or (when old-key (get pane-mounted-components old-key))
                     (when (number? container-nid)
                       (find |(= (get $ :container) container-nid)
                             (values pane-mounted-components))))]
      (when (and old-key (not= old-key new-key))
        (put pane-mounted-components old-key nil))
      (put m :pane new-eff)
      (when new-key
        (put pane-mounted-components new-key m))
      (when-let [root (get m :root)
                 rfn (get m :rebind-fn)]
        (when (function? rfn)
          (errors/guard {:phase :ui-pane-rebind :component (get m :component) :frame (get m :frame)}
            rfn root new-eff)))
      true)))

(defn ui/pane/set-props!
  "Update extra props on the component mounted in pane PID and re-mount it cleanly."
  [pid props]
  (when-let [m (get pane-mounted-components pid)]
    (when (ui/node/alive? (get m :container))
      (let [next-props (merge (or (get m :props) @{}) (or props @{}))]
        (ui/pane/mount-component (get m :frame) pid (get m :buf) (get m :component)
                                 (get m :container) next-props)))))

(defn ui/pane/nodes
  "Return handle table (`:container`, `:root`, etc. plus optional `:nodes` hook entries) for mounted pane PID, or nil."
  [pid]
  (when-let [m (get pane-mounted-components pid)]
    (let [root (get m :root)
          nfn (get m :nodes-fn)
          res (when (and (number? root) (ui/node/alive? root) (function? nfn))
                (errors/guard {:phase :ui-pane-nodes :component (get m :component) :frame (get m :frame)}
                  nfn root))
          extra (when (and res (res :ok)) (res :value))]
      (when (and (number? root) (ui/node/alive? root))
        (merge @{:container (get m :container)
                 :root root
                 :component (get m :component)
                 :buf (get m :buf)
                 :pane (get m :pane)
                 :frame (get m :frame)}
               (if (or (table? extra) (struct? extra)) extra @{}))))))

(defn- remount-pane-components! [kw]
  (each pid (keys pane-mounted-components)
    (when-let [m (get pane-mounted-components pid)]
      (when (and (= (get m :component) kw)
                 (number? (get m :container))
                 (ui/node/alive? (get m :container)))
        (ui/pane/mount-component (get m :frame) pid (get m :buf) kw
                                 (get m :container) (get m :props))))))

(set remount-pane-components-fn remount-pane-components!)

(defn ui/layout/default-spec
  "Return a fresh default layout spec composing `:top`, `:left`, `:center`, `:right`, `:bottom`, and `:float`."
  []
  @{:top    @[@{:component :topbar :key :topbar}]
    :left   @[@{:component :sidebar :key :sidebar}]
    :center @[@{:component :panes :key :panes}]
    :right  @[]
    :bottom @[@{:component :modeline :key :modeline}]
    :float  @[@{:component :audio-bar
                :key :audio-bar
                :place @{:anchor @{:node :bottom-region :edge :top :align :center}
                         :offset [0 -52]
                         :min-width 420
                         :max-width 960
                         :min-height 40
                         :margin 12
                         :z 100
                         :pointer-events :auto
                         :modal false}}
              @{:component :toast
                :key :toast
                :place @{:anchor :top-right
                         :offset [0 52]
                         :margin [16 12]
                         :z 400
                         :pointer-events :none
                         :modal false}}]})

(defn ui/layout/init-frame
  "Initialize declarative layout state on newly created frame FID."
  [fid]
  (when (and (number? fid) (nil? (get frame-layouts fid)))
    (put frame-layouts fid @{:spec (ui/layout/default-spec)
                             :mounted @{}
                             :reconcile-count 0})
    (let [regs @{}]
      (each r ui/layout-regions (put regs r true))
      (put dirty-frames fid regs))
    (if (= batch-depth 0)
      (ui/layout/flush! fid)
      true)))

(defn ui/layout/bootstrap!
  "Initialize declarative layout state on all currently open frames after built-in UI widgets are registered."
  []
  (each fid (frame/window/list)
    (ui/layout/init-frame fid))
  true)

(hook/add :on-frame-new :ui-layout-init-frame
  (fn [fid] (ui/layout/init-frame fid))
  {:priority 8})

(hook/add :on-frame-close :ui-layout-cleanup
  (fn [fid]
    (when (number? fid)
      (when-let [state (get frame-layouts fid)
                 mounted (get state :mounted)]
        (each r ui/layout-regions
          (each m (or (get mounted r) @[])
            (destroy-mounted! m))))
      (each k (keys pane-mounted-components)
        (when-let [m (get pane-mounted-components k)]
          (when (= (get m :frame) fid)
            (ui/pane/unmount-component fid (get m :pane) (get m :container)))))
      (put frame-layouts fid nil)
      (put frame-state fid nil)
      (put dirty-frames fid nil)))
  {:priority 80})
