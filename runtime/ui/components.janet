# runtime/ui/components.janet — Component Registry, Keyed Reconciler & Chrome Components

(import ui/nodes :prefix "")
(import ui/chrome :prefix "")
(import ui/sources :prefix "")
(import ui/views :prefix "")
(import core/hooks :prefix "")
(import core/scope :prefix "")
(import core/errors :prefix "")
(import core/commands :prefix "")
(import core/util :prefix "")
(import core/config :prefix "")
(import core/input :prefix "")
(import ui/log :prefix "")
(import ui/overlay :prefix "")
(import workspace/repl :prefix "")

(def- component-tiers @{:user @{} :plugin @{} :builtin @{}})
(def- tier-precedence [:user :plugin :builtin])
(var- component-gen 0)

(def ui/layout-regions [:top :bottom :left :right :center :float])
(def- frame-layouts @{})
(def- frame-modeline-data @{})
(def- frame-sidebar-data @{})
(def- frame-toast-state @{})
(def- frame-audio-bar-data @{})
(def- frame-audio-bar-cbs @{})
(def- frame-overlay-sessions @{})
(def- frame-overlay-prefs @{})
(def- legacy-overlay-nodes @{})
(def- picker-instances @{})
(def- which-key-instances @{})
(def- pane-mounted-components @{})
(def- repl-instances @{})
(var- overlay-default-width 640)
(var- overlay-default-meta :full)
(var- active-overlay-dispatch-session nil)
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

# ---------- Minimal keyed reconciler & batching ----------

(defn- modeline-live-data [fid]
  (or (get frame-modeline-data fid)
      (let [init @{:left "" :center "" :right "NORMAL" :markup true :visible true}]
        (put frame-modeline-data fid init)
        init)))

(defn- sidebar-live-data [fid]
  (or (get frame-sidebar-data fid)
      (let [w (max 180 (min 640 (math/round (or (try (get-opt :ui/chrome/sidebar-width) ([_ _] nil)) 260))))
            init @{:mode :none :items @[] :active-idx -1 :width w}]
        (put frame-sidebar-data fid init)
        init)))

(defn- audio-bar-live-data [fid]
  (or (get frame-audio-bar-data fid)
      (let [init @{:visible false
                   :playing false
                   :pos-ms 0
                   :duration-ms 0
                   :speed 1.0
                   :speaker ""
                   :speaker-color "#5fafff"
                   :title ""}]
        (put frame-audio-bar-data fid init)
        init)))

(defn- toast-live-items [fid]
  (if-let [st (get frame-toast-state fid)]
    (map (fn [it] @{:id (it :id) :level (it :level) :msg (it :msg) :node (it :node)})
         (get st :items @[]))
    @[]))

(defn- effective-props [fid comp-name raw-props]
  (let [entry (when comp-name (resolve-component-entry comp-name))
        defaults (if entry (or (get-in entry [:spec :props]) @{}) @{})
        rp (or raw-props @{})]
    (cond
      (or (= comp-name :modeline) (= comp-name :statusline))
      (merge defaults (modeline-live-data fid) rp)

      (= comp-name :sidebar)
      (merge defaults (sidebar-live-data fid) rp)

      (= comp-name :audio-bar)
      (merge defaults (audio-bar-live-data fid) rp)

      (= comp-name :toast)
      (merge defaults @{:items (toast-live-items fid)} rp)

      :else
      (merge defaults rp))))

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
          region (get m :region)
          preserve? (true? (get m :preserve-node?))
          dfn (get m :destroy-fn)
          alive? (and (number? nid) (ui/node/alive? nid))]
      (when (and (= region :float) (not preserve?) alive?)
        (errors/guard {:phase :ui-component-float-close :component cname :frame fid}
          ui/float/close nid))
      (when (function? dfn)
        (errors/guard {:phase :ui-component-destroy :component cname :frame fid}
          dfn nid @{:frame fid :component cname}))
      (when (and alive? (number? fid))
        (cond
          (= cname :toast)
          (when (= (ui/frame/node fid :toast) nid)
            (native/ui/frame/set-node! fid :toast nil))

          (= cname :audio-bar)
          (when (= (ui/frame/node fid :audio-bar) nid)
            (native/ui/frame/set-node! fid :audio-bar nil))

          (= cname :sidebar)
          (when (= (ui/frame/node fid :sidebar) nid)
            (native/ui/frame/set-node! fid :sidebar nil))

          (or (= cname :modeline) (= cname :statusline))
          (when (= (ui/frame/node fid :modeline) nid)
            (native/ui/frame/set-node! fid :modeline nil))))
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
            preserve? (true? (when spec (get spec :preserve-node?)))]
        (cond
          (or (= cname :modeline) (= cname :statusline))
          (native/ui/frame/set-node! fid :modeline nid)

          (= cname :sidebar)
          (native/ui/frame/set-node! fid :sidebar nid)

          (= cname :toast)
          (native/ui/frame/set-node! fid :toast nid)

          (= cname :audio-bar)
          (native/ui/frame/set-node! fid :audio-bar nid))
        @{:key k
          :component cname
          :spec-gen cgen
          :preserve-node? preserve?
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
                        resolved-place (when (= region :float) (resolve-float-placement fid (get e :place)))
                        ctx @{:frame fid :region region :index i :key k :component cname
                              :tier (when c-entry (c-entry :tier))
                              :place resolved-place}]
                    (put used k true)
                    (if (function? ufn)
                      (errors/guard {:phase :ui-component-update :component cname :frame fid}
                        ufn nid new-p old-p ctx)
                      (when (not (get prev :preserve-node?))
                        (update-primitive-props! nid new-p old-p)))
                    (put prev :props new-p)
                    (put prev :entry e)
                    (put prev :place (get e :place))
                    (put prev :resolved-place resolved-place)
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
                        nid (prev :node)
                        resolved-place (when (= region :float) (resolve-float-placement fid (get e :place)))]
                    (put used k true)
                    (update-primitive-props! nid new-p old-p)
                    (put prev :props new-p)
                    (put prev :entry e)
                    (put prev :place (get e :place))
                    (put prev :resolved-place resolved-place)
                    (array/push new-mounted prev)
                    (array/push desired-nodes nid))
                  (let [built (build-mounted fid region i e k)]
                    (array/push new-mounted built)
                    (array/push desired-nodes (built :node))))))))))
    (if (= region :float)
      (do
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
                      (put m :applied-place resolved))))))))
        (put-in state [:mounted region] new-mounted))
      (do
        (let [cur-nodes (or (ui/region/get fid region) @[])]
          (unless (= cur-nodes desired-nodes)
            (ui/region/set fid region desired-nodes)))
        (each m old-mounted
          (unless (get used (m :key))
            (destroy-mounted! m)))
        (put-in state [:mounted region] new-mounted)))))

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

# ---------- Built-in components & C++ setter shims ----------

(defn- update-mounted-components-by-name! [fid targets]
  (when-let [state (get frame-layouts fid)
             mounted (get state :mounted)]
    (each r ui/layout-regions
      (when-let [items (get mounted r)]
        (for i 0 (length items)
          (let [m (items i)
                cname (get m :component)]
            (when (and (some |(= cname $) targets)
                       (number? (m :node))
                       (ui/node/alive? (m :node)))
              (let [entry (get m :entry)
                    old-p (or (get m :props) @{})
                    new-p (effective-props fid cname (when entry (get entry :props)))
                    ufn (get m :update-fn)
                    c-entry (resolve-component-entry cname)
                    ctx @{:frame fid :region r :index i :key (m :key) :component cname
                          :tier (when c-entry (c-entry :tier))
                          :place (get m :resolved-place)}]
                (put m :props new-p)
                (if (function? ufn)
                  (errors/guard {:phase :ui-component-update :component cname :frame fid}
                    ufn (m :node) new-p old-p ctx)
                  (update-primitive-props! (m :node) new-p old-p))))))))))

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
(def- sidebar-child-refs @{})

(ui/component/register :topbar
  @{:preserve-node? true
    :build (fn [_props ctx]
             (ui/frame/node (ctx :frame) :header))}
  :builtin)

(defn ui/sidebar/flatten-toc
  "Flatten nested TOC/search ENTRIES (recursing into `:children`, max depth 128) into normalized sidebar rows with `:title`, `:page`, `:depth`, `:indent`, `:meta`, and `:hint`."
  [entries]
  (let [out @[]]
    (defn walk [arr depth]
      (when (> depth 128)
        (error "TOC nesting too deep"))
      (when (indexed? arr)
        (each row arr
          (when (or (table? row) (struct? row))
            (let [raw-d (get row :depth)
                  eff-d (if (and (= depth 0) (number? raw-d))
                          (max 0 (math/floor raw-d))
                          depth)
                  title (cond
                          (not (nil? (get row :title))) (string (get row :title))
                          (not (nil? (get row :snippet))) (string (get row :snippet))
                          (not (nil? (get row :label))) (string (get row :label))
                          "")
                  page (if (number? (get row :page)) (math/floor (get row :page)) 1)
                  meta (if (string? (get row :meta)) (get row :meta) "")
                  hint (if (empty? meta) (string page) meta)
                  indent (* (min 16 eff-d) 16)
                  ch (get row :children)]
              (array/push out @{:id (length out)
                                :title title
                                :page page
                                :depth eff-d
                                :indent indent
                                :meta meta
                                :hint hint})
              (when (indexed? ch)
                (walk ch (+ eff-d 1))))))))
    (walk entries 0)
    out))

(defn- activate-sidebar-entry! [fid item]
  (when (and (number? fid) (or (table? item) (struct? item)))
    (let [pid (frame/focus/pane fid)
          bid (when pid (pane/buffer/get pid))]
      (when (and bid (= (buf/state/type bid) :document))
        (let [page (if (number? (get item :page)) (math/round (get item :page)) 1)]
          (when (not= fid (frame/window/current))
            (frame/window/focus fid))
          (doc/navigation/goto bid page 0.0)
          (pane/focus/id pid))))))

(defn- sync-sidebar-nodes! [root refs props]
  (let [w (max 180 (min 640 (math/round (or (get props :width) 260))))
        mode (keyword (or (get props :mode) :none))
        items (if (indexed? (get props :items)) (get props :items) @[])
        active-idx (if (number? (get props :active-idx)) (math/floor (get props :active-idx)) -1)
        view (get refs :view)
        src (get refs :source)
        hdr (get refs :header)]
    (when (not= w (get refs :width))
      (ui/node/set! root @{:width w})
      (put refs :width w))
    (if (= mode :none)
      (do
        (when (not= (get refs :mode) :none)
          (ui/source/set! src @{:items @[]})
          (ui/view/select! view -1 false))
        (put refs :mode :none)
        (put refs :items @[])
        (put refs :active-idx -1)
        (ui/node/set! root @{:visible false}))
      (let [same-items? (and (= mode (get refs :mode)) (deep= items (get refs :items)))]
        (if same-items?
          (when (not= active-idx (get refs :active-idx))
            (if (and (>= active-idx 0) (< active-idx (length items)))
              (ui/view/select! view active-idx false)
              (ui/view/select! view -1 false))
            (put refs :active-idx active-idx))
          (do
            (ui/node/set! hdr @{:text (if (= mode :search) "SEARCH RESULTS" "CONTENTS")})
            (ui/source/set! src @{:items items})
            (if (and (>= active-idx 0) (< active-idx (length items)))
              (ui/view/select! view active-idx false)
              (ui/view/select! view -1 false))
            (put refs :mode mode)
            (put refs :items items)
            (put refs :active-idx active-idx)))
        (ui/node/set! root @{:visible true})))))

(ui/component/register :sidebar
  @{:doc "Left TOC and search-results sidebar backed by a static source and virtualized :list view."
    :props @{:mode :none :items @[] :active-idx -1 :width 260}
    :build
    (fn [props ctx]
      (let [fid (ctx :frame)
            w (max 180 (min 640 (math/round (or (get props :width) 260))))
            root (ui/node/new :box @{:frame fid
                                     :orientation :vertical
                                     :vexpand true
                                     :width w
                                     :visible false
                                     :css-class "lr-sidebar"})
            hdr (ui/node/new :label @{:frame fid
                                      :text "CONTENTS"
                                      :xalign 0.0
                                      :ellipsize :end
                                      :css-class "lr-section-label"})
            src (ui/source/new @{:kind :static :frame fid :owner fid :items @[]})
            view (ui/view/new @{:present :list
                                :frame fid
                                :owner fid
                                :source src
                                :css-class "lr-sidebar-list"
                                :single-click-activate true
                                :propagate-natural-height false
                                :vexpand true
                                :hexpand true
                                :activate (fn [ev] (activate-sidebar-entry! fid (get ev :item)))})
            refs @{:frame fid
                   :header hdr
                   :source src
                   :view view
                   :mode :none
                   :items @[]
                   :active-idx -1
                   :width w}]
        (ui/node/append! root hdr)
        (ui/node/append! root view)
        (put sidebar-child-refs root refs)
        (native/ui/frame/set-node! fid :sidebar root)
        (sync-sidebar-nodes! root refs props)
        root))
    :update
    (fn [node props _old _ctx]
      (when-let [refs (get sidebar-child-refs node)]
        (sync-sidebar-nodes! node refs props)))
    :destroy
    (fn [node _ctx]
      (when-let [refs (get sidebar-child-refs node)]
        (put sidebar-child-refs node nil)
        (when-let [view (get refs :view)]
          (ui/view/destroy! view))
        (when-let [src (get refs :source)]
          (ui/source/destroy! src))))}
  :builtin)

(defn ui/sidebar/apply!
  "Apply mode (`:toc` | `:search` | `:none`), optional DATA entries, and ACTIVE-IDX onto frame FID's `:sidebar` component."
  [fid mode &opt data active-idx]
  (when (number? fid)
    (let [m (keyword (or mode :none))
          flat (if (= m :none) @[] (ui/sidebar/flatten-toc data))
          aidx (if (number? active-idx) (math/floor active-idx) -1)
          d (sidebar-live-data fid)]
      (put d :mode m)
      (put d :items flat)
      (put d :active-idx aidx)
      (update-mounted-components-by-name! fid [:sidebar])
      true)))

(defn ui/sidebar/set-width!
  "Set sidebar width PX (clamped to [180, 640]) on frame FID and update its mounted `:sidebar` component."
  [fid px]
  (when (number? fid)
    (let [w (max 180 (min 640 (math/round px)))]
      (put (sidebar-live-data fid) :width w)
      (update-mounted-components-by-name! fid [:sidebar])
      true)))

(defn ui/sidebar/nodes
  "Return child node/source handles (`:root`, `:header`, `:view`, `:source`) for the mounted `:sidebar` on frame FID, or nil."
  [fid]
  (when-let [root (ui/frame/node fid :sidebar)
             refs (get sidebar-child-refs root)]
    @{:root root
      :header (get refs :header)
      :view (get refs :view)
      :source (get refs :source)}))

(ui/component/register :panes
  @{:doc "Workspace pane layout root hosting the `:split` / `:native` node tree."
    :preserve-node? true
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

# ---------- :toast component & notification shims ----------

(defn- ensure-toast-state [fid]
  (or (get frame-toast-state fid)
      (let [st @{:root nil :items @[] :seq 0 :max-width-chars 56}]
        (put frame-toast-state fid st)
        st)))

(defn- toast-css-class [level]
  (case (keyword (or level :info))
    :error "lr-toast lr-toast-error"
    :warn  "lr-toast lr-toast-warn"
    "lr-toast lr-toast-info"))

(defn- dismiss-toast-item! [fid item-id &opt from-timer?]
  (when-let [st (get frame-toast-state fid)]
    (let [items (get st :items @[])
          idx (find-index |(= ($ :id) item-id) items)]
      (when (not (nil? idx))
        (let [it (items idx)
              nid (get it :node)
              tid (get it :timer)]
          (array/remove items idx)
          (when (and tid (not from-timer?))
            (scope/unregister fid tid)
            (try (sys/timer/cancel tid) ([_ _] nil)))
          (when (and (number? nid) (ui/node/alive? nid))
            (ui/node/destroy! nid))
          (when (and (ui/frame/node fid :toast)
                     (not= (get st :root) (ui/frame/node fid :toast)))
            (update-mounted-components-by-name! fid [:toast]))
          true)))))

(defn ui/toast/items
  "Return an array of active toast entries `@{:id :level :msg :node}` on frame FID."
  [fid]
  (toast-live-items fid))

(defn ui/toast/clear!
  "Cancel all pending toast timers and destroy active toast nodes on frame FID."
  [fid]
  (when-let [st (get frame-toast-state fid)]
    (let [items @[;(get st :items @[])]]
      (array/clear (st :items))
      (each it items
        (when-let [tid (get it :timer)]
          (scope/unregister fid tid)
          (try (sys/timer/cancel tid) ([_ _] nil)))
        (when-let [nid (get it :node)]
          (when (ui/node/alive? nid)
            (ui/node/destroy! nid))))
      (when (and (ui/frame/node fid :toast)
                 (not= (get st :root) (ui/frame/node fid :toast)))
        (update-mounted-components-by-name! fid [:toast]))
      true)))

(defn ui/toast/push!
  "Display a non-logged toast notification of LEVEL (`:info`, `:warn`, `:error`) with MSG and optional TIMEOUT-MS on frame FID."
  [fid level msg &opt timeout-ms]
  (unless (and (number? fid) (scope/alive? fid))
    (break false))
  (let [st (ensure-toast-state fid)
        builtin-root (get st :root)
        mounted-root (ui/frame/node fid :toast)
        builtin-active? (and (number? builtin-root) (ui/node/alive? builtin-root) (= builtin-root mounted-root))
        override-active? (and (not builtin-active?) (number? mounted-root) (ui/node/alive? mounted-root))]
    (unless (or builtin-active? override-active?)
      (break false))
    (let [lvl (keyword (or level :info))
          msg-str (if (nil? msg) "" (string msg))
          max-chars (max 12 (math/round (or (get st :max-width-chars) 56)))
          item-id (+ (get st :seq 0) 1)
          _ (put st :seq item-id)
          lbl (when builtin-active?
                (let [n (ui/node/new :label @{:frame fid
                                              :text msg-str
                                              :wrap true
                                              :max-width-chars max-chars
                                              :xalign 0.0
                                              :css-class (toast-css-class lvl)
                                              :pointer-events :none})]
                  (ui/node/append! builtin-root n)
                  n))
          ms (if (and (number? timeout-ms) (> timeout-ms 0))
               (max 20 (min 600000 (math/round timeout-ms)))
               3000)
          entry @{:id item-id :level lvl :msg msg-str :node lbl :timer nil}]
      (array/push (st :items) entry)
      (let [tid (scope/timer fid ms (fn [] (dismiss-toast-item! fid item-id true)))]
        (put entry :timer tid))
      (when override-active?
        (update-mounted-components-by-name! fid [:toast]))
      true)))

(ui/component/register :toast
  @{:doc "Floating notification toast stack component rendered in `:float` with click-through and per-item timers."
    :props @{:spacing 6 :max-width-chars 56}
    :build
    (fn [props ctx]
      (let [fid (ctx :frame)
            sp (max 0 (math/round (or (get props :spacing) 6)))
            mc (max 12 (math/round (or (get props :max-width-chars) 56)))
            root (ui/node/new :box @{:frame fid
                                     :orientation :vertical
                                     :spacing sp
                                     :pointer-events :none})
            st (ensure-toast-state fid)]
        (put st :root root)
        (put st :max-width-chars mc)
        (native/ui/frame/set-node! fid :toast root)
        root))
    :update
    (fn [node props _old ctx]
      (let [fid (ctx :frame)
            sp (max 0 (math/round (or (get props :spacing) 6)))
            mc (max 12 (math/round (or (get props :max-width-chars) 56)))]
        (ui/node/set! node @{:spacing sp :pointer-events :none})
        (when-let [st (get frame-toast-state fid)]
          (put st :max-width-chars mc))))
    :destroy
    (fn [node ctx]
      (let [fid (ctx :frame)]
        (when-let [st (get frame-toast-state fid)]
          (when (= (get st :root) node)
            (ui/toast/clear! fid)
            (put st :root nil)))))
    }
  :builtin)

# ---------- :audio-bar component & playback control shims ----------

(def- audio-bar-child-refs @{})

(defn- format-audio-ms [ms]
  (let [total-sec (math/floor (/ (max 0 (if (number? ms) ms 0)) 1000))
        hrs (math/floor (/ total-sec 3600))
        mins (math/floor (/ (mod total-sec 3600) 60))
        secs (mod total-sec 60)]
    (if (> hrs 0)
      (string/format "%d:%02d:%02d" hrs mins secs)
      (string/format "%02d:%02d" mins secs))))

(defn- format-speed-label [sp]
  (let [s (string/format "%.2fx" (if (number? sp) sp 1.0))
        n (length s)]
    (if (and (>= n 4)
             (string/has-suffix? "0x" s)
             (not= (s (- n 3)) 46))
      (string (string/slice s 0 (- n 2)) "x")
      s)))

(defn- sync-audio-bar-seek-draw! [seek-nid pos-ms duration-ms]
  (when (and (number? seek-nid) (ui/node/alive? seek-nid))
    (let [pal (or (try (theme/palette) ([_ _] nil)) @{})
          track (util/valid-css-color (get pal :base02) "#3a3a3a")
          fill (util/valid-css-color (get pal :base0B) "#5fafff")
          dur (if (number? duration-ms) (max 0 duration-ms) 0)
          pos (if (number? pos-ms) (max 0 pos-ms) 0)
          frac (if (> dur 0) (min 1.0 (max 0.0 (/ pos dur))) 0.0)
          ops @[[:line-rel 0.0 0.5 1.0 0.5 3.0 track]]]
      (when (> frac 0.0)
        (array/push ops [:line-rel 0.0 0.5 frac 0.5 3.0 fill]))
      (ui/node/set! seek-nid @{:draw ops}))))

(defn- mounted-float-place [fid nid]
  (when-let [state (get frame-layouts fid)
             items (get-in state [:mounted :float])]
    (prompt :found
      (each m items
        (when (= (get m :node) nid)
          (return :found (or (get m :resolved-place)
                             (resolve-float-placement fid (get m :place))))))
      nil)))

(defn- sync-audio-bar-nodes! [root refs props old-props ctx]
  (let [fid (get ctx :frame)
        vis? (true? (get props :visible false))
        was-vis? (true? (get old-props :visible false))
        playing? (true? (get props :playing false))
        dur (max 0 (if (number? (get props :duration-ms)) (get props :duration-ms) 0))
        pos (max 0 (if (number? (get props :pos-ms)) (get props :pos-ms) 0))
        sp (if (number? (get props :speed)) (min 3.0 (max 0.5 (get props :speed))) 1.0)
        title (string (or (get props :title) ""))
        spk (string (or (get props :speaker) ""))
        scol (util/valid-css-color (get props :speaker-color) "#5fafff")
        eff-pos (if (true? (get refs :scrubbing?))
                  (or (get refs :scrub-pos-ms) pos)
                  pos)]
    (ui/node/set! root @{:visible vis?
                         :tooltip (if (empty? title) nil title)})
    (ui/node/set! (refs :play-btn) @{:text (if playing? "⏸" "▶")})
    (ui/node/set! (refs :time-lbl) @{:text (string (format-audio-ms eff-pos) " / " (format-audio-ms dur))})
    (if (empty? spk)
      (ui/node/set! (refs :speaker-lbl) @{:visible false :text "" :markup false})
      (let [mk (string "<span foreground=\"" (util/pango-escape scol) "\">"
                       (util/pango-escape spk) "</span>")]
        (ui/node/set! (refs :speaker-lbl) @{:text mk :markup true :visible true})))
    (ui/node/set! (refs :speed-btn) @{:text (format-speed-label sp)})
    (sync-audio-bar-seek-draw! (refs :seek) eff-pos dur)
    (when (and vis? (number? fid))
      (let [cur-h (get (or (ui/node/rect root) @{}) :h 0)]
        (when (or (not was-vis?) (<= cur-h 0))
          (when-let [pl (or (get ctx :place) (mounted-float-place fid root))]
            (ui/node/place root pl)))))))

(defn ui/audio-bar/emit-action
  "Invoke the registered audio-bar action callback on frame FID with ACTION keyword and optional VALUE."
  [fid action &opt value]
  (when-let [cb (get frame-audio-bar-cbs fid)]
    (when (function? cb)
      (errors/guard {:phase :ui-audio-bar-action :frame fid :action action}
        cb (keyword action) value))))

(defn- seek-audio-bar-from-x! [fid refs x emit?]
  (let [seek (refs :seek)
        rect-w (get (or (ui/node/rect seek) @{}) :w 0)
        w (if (> (get refs :last-w 0) 0) (get refs :last-w) rect-w)]
    (when (> w 0)
      (let [frac (min 1.0 (max 0.0 (/ x w)))
            dur (max 0 (get (audio-bar-live-data fid) :duration-ms 0))
            ms (math/round (* frac dur))]
        (put refs :scrub-pos-ms ms)
        (put (audio-bar-live-data fid) :pos-ms ms)
        (ui/node/set! (refs :time-lbl) @{:text (string (format-audio-ms ms) " / " (format-audio-ms dur))})
        (sync-audio-bar-seek-draw! seek ms dur)
        (when emit?
          (ui/audio-bar/emit-action fid :seek-ms ms))))))

(ui/component/register :audio-bar
  @{:doc "Floating TTS audio playback control bar with transport buttons, seekbar canvas, speaker label, and speed control."
    :props @{:visible false
             :playing false
             :pos-ms 0
             :duration-ms 0
             :speed 1.0
             :speaker ""
             :speaker-color "#5fafff"
             :title ""}
    :build
    (fn [props ctx]
      (let [fid (ctx :frame)
            root (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 8 :css-class "lr-audio-bar" :visible false})
            btns (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 2})
            skip-back-btn (ui/node/new :button @{:frame fid :text "«" :focusable false :tooltip "Skip back 10s" :css-class "lr-audio-btn"})
            play-btn (ui/node/new :button @{:frame fid :text "▶" :focusable false :tooltip "Play / Pause" :css-class "lr-audio-btn lr-audio-play"})
            skip-fwd-btn (ui/node/new :button @{:frame fid :text "»" :focusable false :tooltip "Skip forward 10s" :css-class "lr-audio-btn"})
            seek (ui/node/new :canvas @{:frame fid :hexpand true :valign :center :width 180 :height 26})
            right (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 10})
            time-lbl (ui/node/new :label @{:frame fid :text "00:00 / 00:00" :css-class "lr-audio-time"})
            speaker-lbl (ui/node/new :label @{:frame fid :text "" :markup true :visible false :css-class "lr-audio-speaker"})
            speed-btn (ui/node/new :button @{:frame fid :text "1.0x" :focusable false :tooltip "Cycle playback speed" :css-class "lr-audio-speed"})
            refs @{:frame fid
                   :skip-back-btn skip-back-btn
                   :play-btn play-btn
                   :skip-fwd-btn skip-fwd-btn
                   :seek seek
                   :time-lbl time-lbl
                   :speaker-lbl speaker-lbl
                   :speed-btn speed-btn
                   :scrubbing? false
                   :suppress-click? false
                   :last-w 0}]
        (ui/node/append! btns skip-back-btn)
        (ui/node/append! btns play-btn)
        (ui/node/append! btns skip-fwd-btn)
        (ui/node/append! root btns)
        (ui/node/append! root seek)
        (ui/node/append! right time-lbl)
        (ui/node/append! right speaker-lbl)
        (ui/node/append! right speed-btn)
        (ui/node/append! root right)

        (ui/node/on skip-back-btn :click (fn [_ev] (ui/audio-bar/emit-action fid :skip-back nil)))
        (ui/node/on play-btn :click (fn [_ev] (ui/audio-bar/emit-action fid :play-pause nil)))
        (ui/node/on skip-fwd-btn :click (fn [_ev] (ui/audio-bar/emit-action fid :skip-fwd nil)))
        (ui/node/on speed-btn :click (fn [_ev] (ui/audio-bar/emit-action fid :cycle-speed nil)))

        (ui/node/on seek :drag
          (fn [ev]
            (let [ph (get ev :phase)
                  ev-w (get ev :w 0)]
              (when (> ev-w 0) (put refs :last-w ev-w))
              (case ph
                :begin
                (do
                  (put refs :scrubbing? true)
                  (put refs :suppress-click? true)
                  (seek-audio-bar-from-x! fid refs (get ev :x 0) false))

                :update
                (when (true? (get refs :scrubbing?))
                  (seek-audio-bar-from-x! fid refs (get ev :x 0) false))

                :end
                (when (true? (get refs :scrubbing?))
                  (put refs :scrubbing? false)
                  (seek-audio-bar-from-x! fid refs (get ev :x 0) true)
                  (when (scope/alive? fid)
                    (scope/timer fid 0 (fn [] (put refs :suppress-click? false)))))

                :cancel
                (do
                  (put refs :scrubbing? false)
                  (put refs :suppress-click? false))))))

        (ui/node/on seek :click
          (fn [ev]
            (if (true? (get refs :suppress-click?))
              (put refs :suppress-click? false)
              (let [ev-w (get ev :w 0)]
                (when (> ev-w 0) (put refs :last-w ev-w))
                (seek-audio-bar-from-x! fid refs (get ev :x 0) true)))))

        (put audio-bar-child-refs root refs)
        (native/ui/frame/set-node! fid :audio-bar root)
        (sync-audio-bar-nodes! root refs props @{} ctx)
        root))
    :update
    (fn [node props old-props ctx]
      (when-let [refs (get audio-bar-child-refs node)]
        (sync-audio-bar-nodes! node refs props old-props ctx)))
    :destroy
    (fn [node _ctx]
      (put audio-bar-child-refs node nil))}
  :builtin)

(defn ui/audio-bar/apply!
  "Apply sanitized audio-bar state OPTS onto frame FID and update its mounted `:audio-bar` component in place."
  [fid opts]
  (when (number? fid)
    (let [d (audio-bar-live-data fid)
          o (if (or (table? opts) (struct? opts)) opts @{})]
      (when (has-key? o :visible)
        (put d :visible (true? (get o :visible))))
      (when (has-key? o :playing)
        (put d :playing (true? (get o :playing))))
      (when (number? (get o :pos-ms))
        (put d :pos-ms (max 0 (min 1e12 (math/round (get o :pos-ms))))))
      (when (number? (get o :duration-ms))
        (put d :duration-ms (max 0 (min 1e12 (math/round (get o :duration-ms))))))
      (when (number? (get o :speed))
        (put d :speed (min 3.0 (max 0.5 (get o :speed)))))
      (when (string? (get o :speaker))
        (put d :speaker (get o :speaker)))
      (when (string? (get o :speaker-color))
        (put d :speaker-color (get o :speaker-color)))
      (when (string? (get o :title))
        (put d :title (get o :title)))
      (update-mounted-components-by-name! fid [:audio-bar])
      true)))

(defn ui/audio-bar/set-action-cb!
  "Register or clear the audio-bar action callback CB on frame FID."
  [fid cb]
  (when (number? fid)
    (if (function? cb)
      (put frame-audio-bar-cbs fid cb)
      (put frame-audio-bar-cbs fid nil))
    true))

(defn ui/audio-bar/nodes
  "Return child node handles (`:root`, `:skip-back-btn`, `:play-btn`, `:skip-fwd-btn`, `:seek`, `:time-lbl`, `:speaker-lbl`, `:speed-btn`) for the mounted `:audio-bar` on frame FID, or nil."
  [fid]
  (when-let [root (ui/frame/node fid :audio-bar)
             refs (get audio-bar-child-refs root)]
    @{:root root
      :skip-back-btn (get refs :skip-back-btn)
      :play-btn (get refs :play-btn)
      :skip-fwd-btn (get refs :skip-fwd-btn)
      :seek (get refs :seek)
      :time-lbl (get refs :time-lbl)
      :speaker-lbl (get refs :speaker-lbl)
      :speed-btn (get refs :speed-btn)}))

(hook/add :on-theme-change :ui-audio-bar-theme
  (fn [_theme]
    (each fid (keys frame-layouts)
      (when (number? fid)
        (update-mounted-components-by-name! fid [:audio-bar]))))
  {:priority 85})

# ---------- Overlay components (:picker, :which-key) & shims ----------

(defn- normalize-meta-mode [m]
  (case (keyword (or m :full))
    :compact :compact
    :hidden :hidden
    :full))

(defn- picker-empty-or-nil-items? [items]
  (or (nil? items) (and (indexed? items) (= (length items) 0))))

(defn- picker-compute-text-prompt? [mode ext-source? raw-items]
  (or (= mode :password)
      (and (not ext-source?)
           (or (= mode :picker) (= mode :prompt))
           (not (function? raw-items))
           (picker-empty-or-nil-items? raw-items))))

(defn- picker-resolve-session [fid]
  (or (get frame-overlay-sessions fid)
      (when (and active-overlay-dispatch-session
                 (= (get active-overlay-dispatch-session :frame) fid))
        active-overlay-dispatch-session)))

(defn- picker-unbind-ext-source! [st]
  (when-let [src (get st :ext-sub-source)
             sub (get st :ext-sub)]
    (try (ui/source/off-change src sub) ([_ _] nil)))
  (put st :ext-sub-source nil)
  (put st :ext-sub nil))

(defn- destroy-picker-state! [st]
  (when st
    (picker-unbind-ext-source! st)
    (when-let [root (get st :root)]
      (put picker-instances root nil))
    (when-let [lv (get st :list-view)]
      (when (ui/node/alive? lv)
        (ui/view/destroy! lv)))
    (when-let [owned (get st :owned-source)]
      (put st :owned-source nil)
      (when (ui/source/alive? owned)
        (ui/source/destroy! owned)))))

(defn- destroy-which-key-state! [st]
  (when st
    (when-let [root (get st :root)]
      (put which-key-instances root nil))
    (when-let [cells (get st :cells)]
      (array/clear cells))))

(defn- sync-picker-chrome! [st]
  (when (and st (not (get st :closed?)) (ui/node/alive? (get st :root)))
    (let [mode (get st :mode)
          text-prompt? (true? (get st :text-prompt?))
          hide-counter? (or (= mode :password) text-prompt?)
          lv (get st :list-view)
          stats (or (when (and (number? lv) (ui/node/alive? lv))
                      (ui/view/stats lv))
                    @{})
          total-count (get stats :count 0)
          show-list? (and (not text-prompt?) (> total-count 0))
          empty-txt (get st :empty-text)
          show-empty? (and (not text-prompt?) (= total-count 0)
                           (string? empty-txt) (not (empty? empty-txt)))
          header-cls (if (or show-list? show-empty?)
                       "lr-overlay-header"
                       "lr-overlay-header lr-overlay-header-compact")
          entry (get st :entry)
          counter-lbl (get st :counter-lbl)
          empty-lbl (get st :empty-lbl)]
      (ui/node/set! (get st :header-box) @{:css-class header-cls})
      (when (and (number? lv) (ui/node/alive? lv))
        (ui/node/set! lv @{:visible show-list?}))
      (ui/node/set! empty-lbl @{:text (if (string? empty-txt) empty-txt "")
                                 :visible show-empty?})
      (if hide-counter?
        (do
          (put st :counter-visible? false)
          (ui/node/set! counter-lbl @{:text "" :visible false}))
        (let [ovr (get st :counter-override)
              txt (if (and (string? ovr) (not (empty? ovr)))
                    ovr
                    (let [cur-sel (get stats :selected-ordinal 0)
                          total-sel (get stats :selectable-count 0)]
                      (if (= total-sel 0)
                        "[0/0]"
                        (string "[" (max 1 cur-sel) "/" total-sel "]"))))]
          (put st :counter-visible? true)
          (ui/node/set! counter-lbl @{:text txt :visible true}))))))

(defn- picker-bind-ext-source! [st src]
  (picker-unbind-ext-source! st)
  (when (and (number? src) (ui/source/alive? src))
    (let [lv (get st :list-view)
          fid (get st :frame)
          sub (ui/source/on-change src
                (fn [_s]
                  (when (not (get st :closed?))
                    (let [sc (ui/source/count src)
                          vc (get (or (ui/view/stats lv) @{}) :count -1)]
                      (if (= sc vc)
                        (sync-picker-chrome! st)
                        (when (scope/alive? fid)
                          (scope/timer fid 0
                            (fn []
                              (when (not (get st :closed?))
                                (sync-picker-chrome! st))))))))))]
      (put st :ext-sub-source src)
      (put st :ext-sub sub))))

(defn- picker-set-text-silent! [st txt]
  (let [entry (get st :entry)
        s (string (or txt ""))]
    (put st :query s)
    (when (and (number? entry) (ui/node/alive? entry))
      (put st :suppress-change? true)
      (defer (put st :suppress-change? false)
        (ui/node/set! entry @{:text s :cursor -1})))
    true))

(defn- picker-set-items! [st items &opt counter-override]
  (when (and st (not (get st :closed?)))
    (put st :counter-override (if (string? counter-override) counter-override ""))
    (let [fid (get st :frame)
          lv (get st :list-view)
          arr (if (indexed? items) @[;items] @[])
          filt (get st :filter-fn)
          patch @{:items arr :filter (when (function? filt) filt)}]
      (var owned (get st :owned-source))
      (unless (and (number? owned) (ui/source/alive? owned))
        (set owned (ui/source/new @{:kind :static :frame fid :owner fid :items @[]}))
        (put st :owned-source owned)
        (put st :lv-bound-owned? false))
      (put st :ext-source? false)
      (picker-unbind-ext-source! st)
      (put st :active-source owned)
      (ui/source/set! owned patch)
      (when (and (number? lv) (ui/node/alive? lv))
        (unless (true? (get st :lv-bound-owned?))
          (ui/view/set! lv @{:source owned})
          (put st :lv-bound-owned? true)))
      (sync-picker-chrome! st)
      (let [entry (get st :entry)]
        (when (and (number? entry) (ui/node/alive? entry))
          (let [need-focus? (not= (ui/node/focused fid) entry)]
            (when need-focus?
              (ui/node/focus! entry))
            (when (or need-focus? (not (get st :editing-entry?)))
              (ui/node/set! entry @{:cursor -1})))))
      true)))

(defn- picker-refresh! [st &opt query]
  (when (and st (not (get st :closed?)))
    (let [fid (get st :frame)
          entry (get st :entry)
          q (if (string? query)
              query
              (or (when (and (number? entry) (ui/node/alive? entry))
                    (ui/node/get entry :text))
                  (get st :query)
                  ""))
          lv (get st :list-view)]
      (cond
        (and (true? (get st :ext-source?)) (number? (get st :active-source)))
        (do
          (when (and (number? lv) (ui/node/alive? lv))
            (ui/view/refresh lv))
          (sync-picker-chrome! st)
          true)

        (function? (get st :items-source))
        (let [res (errors/guard {:phase :ui-picker-items :frame fid}
                    (get st :items-source) q)]
          (if (res :ok)
            (picker-set-items! st (res :value) (get st :counter-override))
            (sync-picker-chrome! st))
          true)

        (indexed? (get st :items-source))
        (do
          (picker-set-items! st (get st :items-source) (get st :counter-override))
          true)

        (do
          (picker-set-items! st @[] (get st :counter-override))
          true)))))

(defn- finalize-session-close! [fid sess invoke-close?]
  (when (and sess (not (get sess :closed?)))
    (let [managed? (not= (get sess :managed? true) false)
          mode (get sess :mode)
          root (get sess :root)
          st (get sess :state)
          entry (when st (get st :entry))
          on-close (get sess :on-close)
          prev-cap? (get sess :prev-capture?)
          destroy-root? (true? (get sess :destroy-root? true))]
      (when managed?
        (put sess :closed? true)
        (when (= (get frame-overlay-sessions fid) sess)
          (put frame-overlay-sessions fid nil))
        (when st (put st :closed? true)))
      (when (and (= mode :password) st (number? entry) (ui/node/alive? entry))
        (picker-set-text-silent! st ""))
      (when managed?
        (let [legacy-nid (get legacy-overlay-nodes fid)]
          (when (and (number? legacy-nid)
                     (ui/node/alive? legacy-nid)
                     (= (ui/frame/node fid :overlay) root))
            (native/ui/frame/set-node! fid :overlay legacy-nid))))
      (when (and (number? root) (ui/node/alive? root))
        (ui/float/close root)
        (when managed?
          (if (= mode :key-hints)
            (destroy-which-key-state! st)
            (destroy-picker-state! st))
          (when (and destroy-root? (ui/node/alive? root))
            (ui/node/destroy! root))))
      (when (and managed? (not (and (number? root) (ui/node/alive? root))))
        (if (= mode :key-hints)
          (destroy-which-key-state! st)
          (destroy-picker-state! st)))
      (when (and managed? (not= mode :key-hints))
        (input/mode (if prev-cap? :capture :passthrough)))
      (when (and invoke-close? (function? on-close))
        (errors/guard {:phase :ui-overlay-close :frame fid :mode mode} on-close))))
  true)

(defn- picker-activate-impl! [st force-raw?]
  (when (and st (not (get st :closed?)))
    (let [fid (get st :frame)
          sess (picker-resolve-session fid)
          entry (get st :entry)
          lv (get st :list-view)
          raw-text (or (when (and (number? entry) (ui/node/alive? entry))
                         (ui/node/get entry :text))
                       (get st :query)
                       "")
          sel (when (and (number? lv) (ui/node/alive? lv))
                (ui/view/selection lv))
          use-raw? (or force-raw?
                       (= (get st :mode) :password)
                       (true? (get st :text-prompt?))
                       (nil? sel)
                       (true? (get sel :group-header)))
          payload (if use-raw? raw-text (get sel :item))
          cb (if use-raw?
               (or (get st :on-submit) (get st :on-select))
               (or (get st :on-select) (get st :on-submit)))]
      (if (and sess (= (get sess :state) st))
        (finalize-session-close! fid sess false)
        (when (ui/node/alive? (get st :root))
          (ui/float/close (get st :root))))
      (when (function? cb)
        (errors/guard {:phase :ui-picker-activate :frame fid} cb payload))
      true)))

(defn- apply-picker-props! [st props init?]
  (let [mode (keyword (or (get props :mode) :picker))
        prompt-str (string (or (get props :prompt) ""))
        header (get props :header)
        show-prompt? (or (and (string? header) (not (empty? header)))
                         (and (= mode :prompt) (not (empty? prompt-str))))
        prompt-text (if (and (string? header) (not (empty? header)))
                      header
                      (if show-prompt? prompt-str ""))
        raw-placeholder (string (or (get props :placeholder) ""))
        eff-placeholder (if (and (= mode :password) (empty? raw-placeholder))
                          "Enter Password"
                          raw-placeholder)
        ext-src (get props :source)
        has-ext? (and (number? ext-src) (ui/source/alive? ext-src))
        raw-items (get props :items)
        text-prompt? (picker-compute-text-prompt? mode has-ext? raw-items)
        footer (get props :footer)
        show-footer? (and (string? footer) (not (empty? footer)))
        empty-txt (get props :empty-text)
        init-query (if (= mode :password) "" (string (or (get props :query) "")))
        fid (get st :frame)
        lv (get st :list-view)]
    (put st :mode mode)
    (put st :prompt prompt-str)
    (put st :prompt-visible? show-prompt?)
    (put st :placeholder eff-placeholder)
    (put st :text-prompt? text-prompt?)
    (put st :empty-text (when (string? empty-txt) empty-txt))
    (put st :counter-override (string (or (get props :count-label) "")))
    (put st :items-source raw-items)
    (put st :filter-fn (get props :filter))
    (put st :on-change (get props :on-change))
    (put st :on-highlight (get props :on-highlight))
    (put st :on-select (get props :on-select))
    (put st :on-submit (get props :on-submit))
    (put st :on-close (get props :on-close))
    (when (has-key? props :meta-mode)
      (let [mm (get props :meta-mode)]
        (when (not (nil? mm))
          (let [nmm (normalize-meta-mode mm)]
            (put st :meta-mode nmm)
            (when (and (number? lv) (ui/node/alive? lv))
              (ui/view/set! lv @{:meta-mode nmm}))))))
    (ui/node/set! (get st :prompt-lbl) @{:text prompt-text :visible show-prompt?})
    (ui/node/set! (get st :entry) @{:placeholder eff-placeholder
                                    :password (= mode :password)})
    (ui/node/set! (get st :footer-lbl) @{:text (if show-footer? footer "")
                                         :visible show-footer?})
    (when (or init? (has-key? props :query))
      (picker-set-text-silent! st init-query))
    (if has-ext?
      (do
        (put st :ext-source? true)
        (put st :active-source ext-src)
        (put st :lv-bound-owned? false)
        (picker-bind-ext-source! st ext-src)
        (when (and (number? lv) (ui/node/alive? lv))
          (ui/view/set! lv @{:source ext-src}))
        (sync-picker-chrome! st))
      (picker-refresh! st (get st :query)))))

(ui/component/register :picker
  @{:doc "Interactive modal/popup picker with query `:entry`, virtualized `:list` view, counter, optional header/empty/footer labels, and single-router key handling."
    :props @{:mode :picker
             :prompt ""
             :header nil
             :placeholder ""
             :query ""
             :items nil
             :source nil
             :filter nil
             :count-label ""
             :empty-text nil
             :footer nil
             :meta-mode nil
             :on-change nil
             :on-highlight nil
             :on-select nil
             :on-submit nil
             :on-close nil}
    :build
    (fn [props ctx]
      (let [fid (get ctx :frame)
            root (ui/node/new :box @{:frame fid :orientation :vertical :spacing 0 :css-class "lr-overlay-panel"})
            header-box (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 8 :css-class "lr-overlay-header"})
            prompt-lbl (ui/node/new :label @{:frame fid :text "" :visible false :css-class "lr-overlay-prompt"})
            entry (ui/node/new :entry @{:frame fid :hexpand true :css-class "lr-overlay-entry lr-overlay-entry-no-counter"})
            counter-lbl (ui/node/new :label @{:frame fid :text "" :halign :end :valign :center :visible false :css-class "lr-overlay-counter"})
            owned-src (ui/source/new @{:kind :static :frame fid :owner fid :items @[]})
            eff-meta (normalize-meta-mode (or (get props :meta-mode)
                                              (get frame-overlay-prefs fid)
                                              overlay-default-meta))
            st @{:frame fid
                 :root root
                 :header-box header-box
                 :prompt-lbl prompt-lbl
                 :entry entry
                 :counter-lbl counter-lbl
                 :owned-source owned-src
                 :active-source owned-src
                 :lv-bound-owned? true
                 :ext-source? false
                 :meta-mode eff-meta
                 :closed? false
                 :suppress-change? false
                 :editing-entry? false}
            lv (ui/view/new @{:present :list
                              :frame fid
                              :owner fid
                              :source owned-src
                              :css-class "lr-overlay-list"
                              :max-height 360
                              :propagate-natural-height true
                              :focusable false
                              :single-click-activate true
                              :meta-mode eff-meta
                              :visible false
                              :select (fn [_ev]
                                        (when (not (get st :closed?))
                                          (sync-picker-chrome! st)
                                          (let [sel (ui/view/selection (get st :list-view))]
                                            (when (and sel (not (get sel :group-header))
                                                       (function? (get st :on-highlight)))
                                              (errors/guard {:phase :ui-picker-highlight :frame fid}
                                                (get st :on-highlight) (get sel :item))))))
                              :activate (fn [_ev]
                                          (picker-activate-impl! st false))})
            empty-lbl (ui/node/new :label @{:frame fid :text "" :halign :start :visible false :css-class "lr-overlay-item-sub"})
            footer-lbl (ui/node/new :label @{:frame fid :text "" :halign :start :visible false :css-class "lr-overlay-item-sub"})]
        (put st :list-view lv)
        (put st :empty-lbl empty-lbl)
        (put st :footer-lbl footer-lbl)
        (ui/node/append! header-box prompt-lbl)
        (ui/node/append! header-box entry)
        (ui/node/append! header-box counter-lbl)
        (ui/node/append! root header-box)
        (ui/node/append! root lv)
        (ui/node/append! root empty-lbl)
        (ui/node/append! root footer-lbl)

        (ui/node/on entry :change
          (fn [ev]
            (when (and (not (get st :closed?)) (not (get st :suppress-change?)))
              (let [q (string (or (get ev :text) (ui/node/get entry :text) ""))]
                (put st :query q)
                (put st :editing-entry? true)
                (defer (put st :editing-entry? false)
                  (when (function? (get st :on-change))
                    (errors/guard {:phase :ui-picker-change :frame fid}
                      (get st :on-change) q))
                  (when (and (not (get st :closed?))
                             (or (function? (get st :items-source))
                                 (true? (get st :ext-source?))
                                 (function? (get st :filter-fn))))
                    (picker-refresh! st q)))))))

        (ui/node/on entry :activate
          (fn [_ev]
            (picker-activate-impl! st false)))

        (ui/node/on root :key
          (fn [ev]
            (when (not (get st :closed?))
              (let [prev-sess active-overlay-dispatch-session
                    cur-sess (or (get frame-overlay-sessions fid)
                                 @{:frame fid
                                   :mode (get st :mode)
                                   :root root
                                   :state st
                                   :on-close (get st :on-close)
                                   :managed? false
                                   :destroy-root? false})]
                (set active-overlay-dispatch-session cur-sess)
                (defer (set active-overlay-dispatch-session prev-sess)
                  (let [ov-ctx @{:frame fid
                                 :key (or (get ev :key) "")
                                 :mods (or (get ev :mods) @{:ctrl false :shift false :alt false :super false})
                                 :overlay? true
                                 :overlay-mode (get st :mode)}
                        res (input/overlay-handler ov-ctx)]
                    (when (and (not (get st :closed?))
                               (ui/node/alive? entry)
                               (or (string? (get res :insert)) (true? (get res :forward)))
                               (not= (ui/node/focused fid) entry))
                      (ui/node/focus! entry))
                    res))))))

        (put picker-instances root st)
        (apply-picker-props! st props true)
        root))
    :update
    (fn [node props _old _ctx]
      (when-let [st (get picker-instances node)]
        (when (not (get st :closed?))
          (apply-picker-props! st props false))))
    :destroy
    (fn [node _ctx]
      (when-let [st (get picker-instances node)]
        (put st :closed? true)
        (destroy-picker-state! st)))}
  :builtin)

(defn- rebuild-which-key-cells! [st items]
  (let [fid (get st :frame)
        flow (get st :flow)
        cells (get st :cells)
        arr (if (indexed? items) @[;items] @[])]
    (each cell cells
      (when (ui/node/alive? cell)
        (ui/node/remove! cell)
        (ui/node/destroy! cell)))
    (array/clear cells)
    (put st :items arr)
    (when (ui/node/alive? flow)
      (each it arr
        (let [tbl? (or (table? it) (struct? it))
              title (if tbl?
                      (string (or (get it :title) (get it :name) (get it :snippet) ""))
                      (string (or it "")))
              key-str (if tbl?
                        (string (or (get it :hint) (get it :key) (get it :meta) (get it :id) ""))
                        title)
              group? (if tbl?
                       (or (true? (get it :group)) (string/has-prefix? "+" title))
                       false)
              row (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 12 :focusable false})
              key-lbl (ui/node/new :label @{:frame fid :text key-str :focusable false
                                            :css-class (if group? "lr-wk-prefix-key" "lr-wk-key")})
              desc-lbl (ui/node/new :label @{:frame fid :text title :ellipsize :end :focusable false
                                             :css-class (if group? "lr-wk-group" "lr-wk-desc")})]
          (ui/node/on row :click
            (fn [_ev]
              (when (not (get st :closed?))
                (if-let [cb (get st :on-select)]
                  (when (function? cb)
                    (errors/guard {:phase :ui-which-key-select :frame fid} cb it))
                  (when (not (empty? key-str))
                    (dispatch-key fid key-str))))))
          (ui/node/append! row key-lbl)
          (ui/node/append! row desc-lbl)
          (ui/node/append! flow row)
          (array/push cells row))))
    true))

(ui/component/register :which-key
  @{:doc "Non-modal bottom key-hints grid rendered over a `:flow` container with `.lr-wk-*` styling."
    :props @{:prompt "" :items nil :on-select nil :on-close nil}
    :build
    (fn [props ctx]
      (let [fid (get ctx :frame)
            prompt-str (string (or (get props :prompt) ""))
            show-prompt? (not (empty? prompt-str))
            root (ui/node/new :box @{:frame fid :orientation :vertical :spacing 0 :css-class "lr-overlay-panel"})
            header-box (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 8
                                          :css-class "lr-overlay-header" :visible show-prompt?})
            prompt-lbl (ui/node/new :label @{:frame fid :text prompt-str :css-class "lr-overlay-prompt"})
            flow (ui/node/new :flow @{:frame fid
                                      :min-children-per-line 3
                                      :max-children-per-line 5
                                      :column-spacing 14
                                      :row-spacing 4
                                      :selection :none
                                      :focusable false})
            st @{:frame fid
                 :root root
                 :header-box header-box
                 :prompt-lbl prompt-lbl
                 :flow flow
                 :cells @[]
                 :prompt prompt-str
                 :items @[]
                 :on-select (get props :on-select)
                 :on-close (get props :on-close)
                 :closed? false}]
        (ui/node/append! header-box prompt-lbl)
        (ui/node/append! root header-box)
        (ui/node/append! root flow)
        (put which-key-instances root st)
        (rebuild-which-key-cells! st (get props :items))
        root))
    :update
    (fn [node props _old _ctx]
      (when-let [st (get which-key-instances node)]
        (when (not (get st :closed?))
          (let [prompt-str (string (or (get props :prompt) ""))
                show-prompt? (not (empty? prompt-str))]
            (put st :prompt prompt-str)
            (put st :on-select (get props :on-select))
            (put st :on-close (get props :on-close))
            (ui/node/set! (get st :prompt-lbl) @{:text prompt-str})
            (ui/node/set! (get st :header-box) @{:visible show-prompt?})
            (rebuild-which-key-cells! st (get props :items))))))
    :destroy
    (fn [node _ctx]
      (when-let [st (get which-key-instances node)]
        (put st :closed? true)
        (destroy-which-key-state! st)))}
  :builtin)

(defn ui/overlay/open!
  "Open a Janet overlay component (`:picker`, `:prompt`, `:password`, or `:which-key`) on frame FID from OPTS."
  [fid opts]
  (when (number? fid)
    (let [o (if (or (table? opts) (struct? opts)) opts @{})
          mode (keyword (or (get o :mode) :picker))]
      (when (nil? (get legacy-overlay-nodes fid))
        (when-let [orig (ui/frame/node fid :overlay)]
          (put legacy-overlay-nodes fid orig)))
      (when-let [existing (get frame-overlay-sessions fid)]
        (finalize-session-close! fid existing false))
      (let [prev-cap? (= :capture (input/mode))
            comp-name (if (= mode :key-hints) :which-key :picker)
            props (merge @{} o)
            _ (put props :mode mode)
            _ (when (and (not= mode :key-hints) (not (has-key? props :meta-mode)))
                (put props :meta-mode (or (get frame-overlay-prefs fid) overlay-default-meta)))
            base-place (ui/overlay/placement o overlay-default-width)
            placement (if (or (table? base-place) (struct? base-place))
                        (merge @{} base-place)
                        @{})
            root (ui/component/instantiate comp-name props @{:frame fid :place placement})
            st (if (= comp-name :which-key)
                 (get which-key-instances root)
                 (get picker-instances root))
            sess @{:frame fid
                   :mode mode
                   :component comp-name
                   :root root
                   :state st
                   :on-close (get o :on-close)
                   :prev-capture? prev-cap?
                   :closed? false
                   :managed? true
                   :destroy-root? true}]
        (put placement :on-close (fn [_nid] (finalize-session-close! fid sess true)))
        (put frame-overlay-sessions fid sess)
        (native/ui/frame/set-node! fid :overlay root)
        (input/mode (if (= mode :key-hints) :capture :passthrough))
        (ui/float/open fid root placement)
        (when (and (not= mode :key-hints) st (number? (get st :entry)) (ui/node/alive? (get st :entry)))
          (let [entry (get st :entry)]
            (ui/node/focus! entry)
            (ui/node/set! entry @{:cursor -1})))
        true))))

(defn ui/overlay/close!
  "Close any active Janet overlay session on frame FID, optionally invoking `:on-close`."
  [fid &opt invoke-close?]
  (if-let [sess (picker-resolve-session fid)]
    (finalize-session-close! fid sess (if (nil? invoke-close?) true invoke-close?))
    false))

(defn ui/overlay/open?
  "Return true when a Janet overlay component session is open on frame FID."
  [fid]
  (if-let [sess (get frame-overlay-sessions fid)]
    (and (not (get sess :closed?))
         (number? (get sess :root))
         (ui/node/alive? (get sess :root)))
    false))

(defn ui/overlay/state
  "Return overlay state table matching legacy `overlay/state/get` for active Janet session on frame FID, or nil."
  [fid]
  (when-let [sess (get frame-overlay-sessions fid)]
    (when (and (not (get sess :closed?))
               (number? (get sess :root))
               (ui/node/alive? (get sess :root)))
      (let [mode (get sess :mode)
            st (get sess :state)]
        (if (= mode :key-hints)
          @{:open true
            :mode :key-hints
            :query ""
            :placeholder ""
            :prompt-visible (not (empty? (or (when st (get st :prompt)) "")))
            :counter-visible false
            :selected-idx -1
            :selected-title ""
            :count (length (or (when st (get st :items)) @[]))}
          (let [entry (when st (get st :entry))
                lv (when st (get st :list-view))
                q (or (when (and (number? entry) (ui/node/alive? entry))
                        (ui/node/get entry :text))
                      (when st (get st :query))
                      "")
                stats (or (when (and (number? lv) (ui/node/alive? lv))
                            (ui/view/stats lv))
                          @{})
                sel (when (and (number? lv) (ui/node/alive? lv))
                      (ui/view/selection lv))]
            @{:open true
              :mode mode
              :query q
              :placeholder (string (or (when st (get st :placeholder)) ""))
              :prompt-visible (true? (when st (get st :prompt-visible?)))
              :counter-visible (true? (when st (get st :counter-visible?)))
              :selected-idx (if sel (get sel :index -1) -1)
              :selected-title (if sel (string (or (get sel :title) "")) "")
              :count (get stats :count 0)}))))))

(defn ui/overlay/set-items!
  "Update items (and optional COUNTER label override) on the active Janet overlay for frame FID."
  [fid items &opt counter]
  (when-let [sess (picker-resolve-session fid)]
    (when (not (get sess :closed?))
      (let [st (get sess :state)]
        (if (= (get sess :mode) :key-hints)
          (rebuild-which-key-cells! st items)
          (picker-set-items! st items counter))))))

(defn ui/overlay/entry-text
  "Return the current entry text string for the active Janet overlay on frame FID, or nil."
  [fid]
  (when-let [sess (picker-resolve-session fid)]
    (when (not (get sess :closed?))
      (if (= (get sess :mode) :key-hints)
        ""
        (let [st (get sess :state)
              entry (when st (get st :entry))]
          (or (when (and (number? entry) (ui/node/alive? entry))
                (ui/node/get entry :text))
              ""))))))

(defn ui/overlay/entry-text-set!
  "Programmatically set entry TEXT without firing `:on-change` on frame FID."
  [fid text]
  (if-let [sess (picker-resolve-session fid)]
    (if (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
      (picker-set-text-silent! (get sess :state) text)
      false)
    false))

(defn ui/overlay/focus-input!
  "Focus the overlay query entry (cursor at end) on frame FID."
  [fid]
  (if-let [sess (picker-resolve-session fid)]
    (let [st (get sess :state)
          entry (when st (get st :entry))]
      (if (and (not (get sess :closed?))
               (not= (get sess :mode) :key-hints)
               (number? entry)
               (ui/node/alive? entry))
        (do
          (ui/node/focus! entry)
          (ui/node/set! entry @{:cursor -1})
          true)
        false))
    false))

(defn ui/overlay/move-selection!
  "Move the highlighted item in frame FID's active `:picker` by DELTA rows."
  [fid delta]
  (if-let [sess (picker-resolve-session fid)]
    (let [st (get sess :state)
          lv (when st (get st :list-view))
          entry (when st (get st :entry))]
      (if (and (not (get sess :closed?))
               (not= (get sess :mode) :key-hints)
               (number? lv)
               (ui/node/alive? lv))
        (do
          (when (and (not= delta 0) (> (get (or (ui/view/stats lv) @{}) :count 0) 0))
            (ui/view/move! lv delta))
          (sync-picker-chrome! st)
          (when (and (number? entry) (ui/node/alive? entry)
                     (not= (ui/node/focused fid) entry))
            (ui/node/focus! entry))
          true)
        false))
    false))

(defn ui/overlay/activate!
  "Activate the selected item (or raw text for text/password prompts) in frame FID's active `:picker`."
  [fid]
  (if-let [sess (picker-resolve-session fid)]
    (if (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
      (truthy? (picker-activate-impl! (get sess :state) false))
      false)
    false))

(defn ui/overlay/activate-raw!
  "Submit the raw entry text on frame FID's active `:picker`."
  [fid]
  (if-let [sess (picker-resolve-session fid)]
    (if (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
      (truthy? (picker-activate-impl! (get sess :state) true))
      false)
    false))

(defn ui/overlay/scroll-list!
  "Scroll frame FID's active `:picker` list vertically by DY pixels."
  [fid dy]
  (if-let [sess (picker-resolve-session fid)]
    (let [st (get sess :state)
          lv (when st (get st :list-view))]
      (if (and (not (get sess :closed?))
               (not= (get sess :mode) :key-hints)
               (number? lv)
               (ui/node/alive? lv))
        (ui/view/scroll-by lv dy)
        false))
    false))

(defn ui/overlay/cycle-meta!
  "Cycle `:meta-mode` (`:full` -> `:compact` -> `:hidden` -> `:full`) on frame FID's picker."
  [fid]
  (when (number? fid)
    (let [cur (normalize-meta-mode (or (get frame-overlay-prefs fid) overlay-default-meta))
          nxt (case cur
                :full :compact
                :compact :hidden
                :full)]
      (put frame-overlay-prefs fid nxt)
      (when-let [sess (picker-resolve-session fid)]
        (when (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
          (let [st (get sess :state)
                lv (when st (get st :list-view))]
            (when st (put st :meta-mode nxt))
            (when (and (number? lv) (ui/node/alive? lv))
              (ui/view/set! lv @{:meta-mode nxt})))))
      nxt)))

(defn ui/overlay/set-meta-style!
  "Set default `:meta-mode` (`:full`, `:compact`, `:hidden`) across overlay picker instances."
  [mode]
  (let [mm (normalize-meta-mode mode)]
    (set overlay-default-meta mm)
    (each fid (keys frame-overlay-prefs)
      (put frame-overlay-prefs fid mm))
    (eachp [_fid sess] frame-overlay-sessions
      (when (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
        (let [st (get sess :state)
              lv (when st (get st :list-view))]
          (when st (put st :meta-mode mm))
          (when (and (number? lv) (ui/node/alive? lv))
            (ui/view/set! lv @{:meta-mode mm})))))
    mm))

(defn ui/overlay/set-default-width!
  "Set default overlay panel width PX (clamped to [480, 1200])."
  [px]
  (when (number? px)
    (set overlay-default-width (min 1200 (max 480 (math/round px))))
    overlay-default-width))

(defn ui/overlay/refresh!
  "Refresh completions/items on frame FID's active `:picker` using the current entry text."
  [fid]
  (if-let [sess (picker-resolve-session fid)]
    (if (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
      (picker-refresh! (get sess :state))
      false)
    false))

(defn ui/overlay/nodes
  "Return handle table (`:root`, `:header`, `:prompt-lbl`, `:entry`, `:counter-lbl`, `:list-view`, `:empty-lbl`, `:footer-lbl`, `:source`, or `:flow`/`:cells`) for frame FID's active Janet overlay, or nil."
  [fid]
  (when-let [sess (get frame-overlay-sessions fid)]
    (when (and (not (get sess :closed?))
               (number? (get sess :root))
               (ui/node/alive? (get sess :root)))
      (let [st (get sess :state)]
        (if (= (get sess :mode) :key-hints)
          @{:root (get st :root)
            :header (get st :header-box)
            :prompt-lbl (get st :prompt-lbl)
            :flow (get st :flow)
            :cells @[;(or (get st :cells) @[])]}
          @{:root (get st :root)
            :header (get st :header-box)
            :prompt-lbl (get st :prompt-lbl)
            :entry (get st :entry)
            :counter-lbl (get st :counter-lbl)
            :list-view (get st :list-view)
            :empty-lbl (get st :empty-lbl)
            :footer-lbl (get st :footer-lbl)
            :source (get st :active-source)})))))

(defn- cleanup-frame-overlay! [fid]
  (when-let [sess (get frame-overlay-sessions fid)]
    (put frame-overlay-sessions fid nil)
    (put sess :closed? true)
    (let [st (get sess :state)
          mode (get sess :mode)]
      (when st
        (put st :closed? true)
        (if (= mode :key-hints)
          (destroy-which-key-state! st)
          (destroy-picker-state! st)))))
  (each k (keys picker-instances)
    (when-let [st (get picker-instances k)]
      (when (= (get st :frame) fid)
        (put st :closed? true)
        (destroy-picker-state! st))))
  (each k (keys which-key-instances)
    (when-let [st (get which-key-instances k)]
      (when (= (get st :frame) fid)
        (put st :closed? true)
        (destroy-which-key-state! st))))
  (each k (keys pane-mounted-components)
    (when-let [m (get pane-mounted-components k)]
      (when (= (get m :frame) fid)
        (put pane-mounted-components k nil)
        (put repl-instances (get m :root) nil))))
  (each k (keys repl-instances)
    (when-let [st (get repl-instances k)]
      (when (= (get st :frame) fid)
        (put repl-instances k nil))))
  (put frame-overlay-prefs fid nil)
  (put legacy-overlay-nodes fid nil))

# ---------- :repl component & pane container mount ----------

(defn- normalize-repl-input-position [raw]
  (let [pos (keyword (or raw :bottom))]
    (if (find |(= $ pos) [:bottom :top :left :right :inline])
      pos
      :bottom)))

(defn- build-repl-component [props ctx]
  (let [fid (or (get ctx :frame) (get props :frame) (frame/window/current))
        pid (or (get ctx :pane) (get props :pane))
        bid (or (get ctx :buf) (get props :buf))
        input-pos (normalize-repl-input-position (get props :input-position))
        prompt-str (string (or (get props :prompt) ">"))
        wrap-val (if (nil? (get props :wrap)) true (get props :wrap))
        on-submit (get props :on-submit)
        on-change (get props :on-change)
        horiz? (or (= input-pos :left) (= input-pos :right))
        inline? (= input-pos :inline)
        input-first? (or (= input-pos :top) (= input-pos :left))
        root (ui/node/new :box @{:frame fid
                                 :orientation (if horiz? :horizontal :vertical)
                                 :spacing 0
                                 :hexpand true
                                 :vexpand true
                                 :css-class "lr-repl-pane"})
        scroll (ui/node/new :scroll @{:frame fid
                                      :hpolicy :never
                                      :vpolicy :automatic
                                      :propagate-natural-width false
                                      :propagate-natural-height false
                                      :hexpand true
                                      :vexpand true})
        tv-props @{:frame fid
                   :editable false
                   :cursor-visible false
                   :focusable true
                   :wrap wrap-val
                   :hexpand true
                   :vexpand true
                   :css-class "lr-repl-history"}
        _ (when (number? bid) (put tv-props :buffer bid))
        text-view (ui/node/new :text tv-props)
        entry-props @{:frame fid
                      :hexpand true
                      :route-keys :modes
                      :css-class "lr-repl-entry"}
        _ (when (number? bid) (put entry-props :editor-buffer bid))
        _ (when inline? (put entry-props :placeholder prompt-str))
        entry (ui/node/new :entry entry-props)
        st @{:root root
             :scroll scroll
             :text text-view
             :entry entry
             :prompt-bar nil
             :prompt-lbl nil
             :input-position input-pos
             :prompt prompt-str
             :wrap wrap-val
             :buf bid
             :pane pid
             :frame fid}]
    (ui/node/append! scroll text-view)
    (ui/node/on text-view :press
      (fn [_ev]
        (when-let [cur-pid (get st :pane)]
          (when (> cur-pid 0)
            (pane/focus/id cur-pid)))))
    (ui/node/on entry :focus-in
      (fn [_ev]
        (when-let [cur-pid (get st :pane)]
          (when (and (number? fid) (> cur-pid 0))
            (native/ui/pane/focus-from-entry fid cur-pid)))
        (input/mode :passthrough)))
    (ui/node/on entry :change
      (fn [ev]
        (when (function? on-change)
          (on-change ev))
        (when (number? fid)
          (completion/show fid))))
    (ui/node/on entry :activate
      (fn [ev]
        (if (function? on-submit)
          (on-submit ev)
          (when (and (number? fid) (number? bid))
            (repl/submit fid bid)))))
    (var prompt-bar nil)
    (var prompt-lbl nil)
    (when (not inline?)
      (set prompt-bar
           (ui/node/new :box @{:frame fid
                               :orientation :horizontal
                               :spacing 6
                               :hexpand (not horiz?)
                               :valign (if horiz? :start :fill)
                               :css-class "lr-repl-prompt-bar"}))
      (set prompt-lbl
           (ui/node/new :label @{:frame fid
                                 :text prompt-str
                                 :css-class "lr-repl-prompt-label"}))
      (ui/node/append! prompt-bar prompt-lbl)
      (ui/node/append! prompt-bar entry)
      (put st :prompt-bar prompt-bar)
      (put st :prompt-lbl prompt-lbl))
    (if inline?
      (do
        (ui/node/append! root scroll)
        (ui/node/append! root entry))
      (if input-first?
        (do
          (ui/node/append! root prompt-bar)
          (ui/node/append! root scroll))
        (do
          (ui/node/append! root scroll)
          (ui/node/append! root prompt-bar))))
    (put repl-instances root st)
    root))

(ui/component/register :repl
  @{:doc "Built-in interactive REPL pane component (`:input-position`, `:prompt`, `:wrap`)."
    :props @{:input-position :bottom :prompt ">" :wrap true}
    :build build-repl-component
    :destroy
    (fn [node _ctx]
      (put repl-instances node nil))}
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
        (let [root (get m :root)]
          (put repl-instances root nil)
          (when (and (number? root) (ui/node/alive? root))
            (ui/node/destroy! root)))
        true))))

(defn ui/pane/mount-component
  "Mount registered component COMP-NAME into CONTAINER-NID for optional pane PID / buffer BUF-ID on frame FID."
  [fid pid buf-id comp-name container-nid &opt extra-props]
  (when (and (number? fid) (number? container-nid) (ui/node/alive? container-nid))
    (ui/pane/unmount-component fid pid container-nid)
    (let [kw (keyword comp-name)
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
                                              :props clean-extra})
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
                 st (get repl-instances root)]
        (put st :pane new-eff))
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
  "Return handle table (`:container`, `:root`, `:scroll`, `:text`, `:entry`, `:prompt-bar`, `:prompt-lbl`, etc.) for mounted pane PID, or nil."
  [pid]
  (when-let [m (get pane-mounted-components pid)]
    (let [root (get m :root)]
      (when (and (number? root) (ui/node/alive? root))
        (merge @{:container (get m :container)
                 :root root
                 :component (get m :component)
                 :buf (get m :buf)
                 :pane (get m :pane)
                 :frame (get m :frame)}
               (or (get repl-instances root) @{}))))))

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
    (modeline-live-data fid)
    (sidebar-live-data fid)
    (audio-bar-live-data fid)
    (ensure-toast-state fid)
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
      (when-let [state (get frame-layouts fid)
                 mounted (get state :mounted)]
        (each r ui/layout-regions
          (each m (or (get mounted r) @[])
            (destroy-mounted! m))))
      (ui/toast/clear! fid)
      (cleanup-frame-overlay! fid)
      (put frame-layouts fid nil)
      (put frame-modeline-data fid nil)
      (put frame-sidebar-data fid nil)
      (put frame-toast-state fid nil)
      (put frame-audio-bar-data fid nil)
      (put frame-audio-bar-cbs fid nil)
      (put dirty-frames fid nil)))
  {:priority 80})

(each fid (frame/window/list)
  (ui/layout/init-frame fid))
