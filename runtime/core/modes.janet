# runtime/core/modes.janet — Composable Modes, Keymaps, Count Prefixes, key-hints & Help

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/vars :prefix "")
(import core/scope :prefix "")
(import core/errors :prefix "")
(import core/util :prefix "")
(import core/commands :prefix "")
(import workspace/selection :prefix "")

(def modes/registry @{})      # Owner: global service (mode-kw -> normalized spec table)
(def modes/buffer-modes @{})  # Owner: buffer scopes  (bid -> @[newest-first mode-kw ...])
(def modes/instances @{})     # Owner: buffer scopes  (bid -> @{mode-kw -> slot instance table})
(def modes/meta @{})          # Owner: buffer scopes  (bid -> @{mode-kw -> @{:seq :scope-id :local-vars :hooks}})
(def modes/redefinitions @[]) # Owner: global service (records differing mode redefinitions for config/check)
(var modes/current-loading-file nil)
(def modes/global-map @{})    # Owner: global service
(def modes/overlay-map @{})   # Owner: global service
(def modes/default-priority 400)
(var modes/seq 0)
# Hook point for M3 keymap cache invalidation (no cache exists before M3).
(var modes/keymap-cache-invalidate-fn nil)

# Describe-key state lives here so `help/describe-key` can start it; the
# dispatcher in runtime/core/input.janet consumes it. All other transient key state
# (counts, prefixes, hint timers) is owned by input.janet.
(var modes/describe-key-active false)
(var modes/describe-prefix-keys @[])
(var modes/describe-key-fn nil)
(var modes/key-hints-delay-ms 280)
(var modes/reset-input nil)

(defn modes/set-describe-key-fn
  "Register callback `(fn [path res] ...)` run when one-shot key description resolves."
  [f]
  (set modes/describe-key-fn f))

(defn modes/set-keymap-cache-invalidate-fn
  "Register optional M3 keymap cache invalidation callback `(fn [bid] ...)`."
  [f]
  (set modes/keymap-cache-invalidate-fn f))

(defn- invalidate-keymap-cache [bid]
  (when modes/keymap-cache-invalidate-fn
    (try (modes/keymap-cache-invalidate-fn bid) ([_ _] nil))))

(defn- clone-slot-val [v &opt depth]
  (def d (or depth 0))
  (if (>= d 16)
    v
    (cond
      (table? v)
      (let [out @{}]
        (eachp [k val] v (put out k (clone-slot-val val (+ d 1))))
        out)
      (array? v)
      (let [out @[]]
        (each elem v (array/push out (clone-slot-val elem (+ d 1))))
        out)
      v)))

(defn- clone-table-or-empty [v &opt deep?]
  (def out @{})
  (when (or (table? v) (struct? v))
    (eachp [k val] v
      (put out k (if deep? (clone-slot-val val) val))))
  out)

(defn mode/parents
  "Return the parent chain @[:parent :grandparent ...] for MODE-KW (cycle-guarded)."
  [mode-kw]
  (def out @[])
  (def start (keyword mode-kw))
  (def seen @{start true})
  (var cur (when-let [sp (get modes/registry start)
                      p (get sp :parent)]
             (keyword p)))
  (while (and cur (not (get seen cur)))
    (put seen cur true)
    (array/push out cur)
    (set cur (when-let [sp (get modes/registry cur)
                        p (get sp :parent)]
               (keyword p))))
  out)

(defn- mode-lineage [mode-kw]
  (def mkw (keyword mode-kw))
  @[;(reverse (mode/parents mkw)) mkw])

(defn- merge-keymaps
  "Recursively merge OVERRIDE keymap on top of BASE keymap into a fresh mutable table.
   Child bindings (including nested prefix submaps) win without mutating either input."
  [base override]
  (def out @{})
  (when (or (table? base) (struct? base))
    (eachp [k v] base
      (put out k (if (or (table? v) (struct? v))
                   (merge-keymaps v nil)
                   v))))
  (when (or (table? override) (struct? override))
    (eachp [k v] override
      (def prev (get out k))
      (if (and (or (table? prev) (struct? prev))
               (or (table? v) (struct? v)))
        (put out k (merge-keymaps prev v))
        (put out k (if (or (table? v) (struct? v))
                     (merge-keymaps v nil)
                     v)))))
  out)

(defn- find-lineage-prop [lineage key]
  (var found nil)
  (each mkw lineage
    (when-let [sp (get modes/registry mkw)
               v (get sp key)]
      (set found v)))
  found)

(defn- collect-lineage-slots [lineage]
  (def inst @{})
  (each mkw lineage
    (when-let [sp (get modes/registry mkw)
               slots (get sp :slots)]
      (eachp [k v] slots
        (put inst k (clone-slot-val v)))))
  inst)

(defn- collect-lineage-table [lineage field]
  (def out @{})
  (each mkw lineage
    (when-let [sp (get modes/registry mkw)
               tbl (get sp field)]
      (eachp [k v] tbl
        (put out k v))))
  out)

(defn- invoke-mode-cb [cb bid inst]
  (def max-a
    (if (function? cb)
      (or (try (disasm cb :max-arity) ([_ _] nil)) 2)
      2))
  (cond
    (>= max-a 2) (cb bid inst)
    (= max-a 1) (cb bid)
    (= max-a 0) (cb)
    (cb bid inst)))

(defn- wrap-mode-hook [hfn inst]
  (def max-a (when (function? hfn) (try (disasm hfn :max-arity) ([_ _] nil))))
  (fn [& args]
    (if (and (number? max-a) (= max-a (+ (length args) 1)))
      (hfn ;args inst)
      (hfn ;args))))

(defn- drop-mode-records! [bid mode-kw]
  (def mkw (keyword mode-kw))
  (when-let [list (get modes/buffer-modes bid)]
    (def kept (filter |(not= $ mkw) list))
    (if (empty? kept)
      (put modes/buffer-modes bid nil)
      (put modes/buffer-modes bid kept)))
  (when-let [insts (get modes/instances bid)]
    (put insts mkw nil)
    (when (empty? insts) (put modes/instances bid nil)))
  (when-let [bmeta (get modes/meta bid)]
    (put bmeta mkw nil)
    (when (empty? bmeta) (put modes/meta bid nil))))

(hook/add :on-scope-close :modes-drop-buffer-scope
  (fn [kind id]
    (when (= kind :buffer)
      (put modes/buffer-modes id nil)
      (put modes/instances id nil)
      (put modes/meta id nil)
      (invalidate-keymap-cache id)))
  {:priority 50})

(defn mode/scope-id
  "Return the stable resource scope id for MODE-KW on buffer BID."
  [bid mode-kw]
  (string "mode:" bid ":" (keyword mode-kw)))

(defn mode/spec
  "Return the normalized registry spec table for MODE-KW, or nil."
  [mode-kw]
  (get modes/registry (keyword mode-kw)))

(defn mode/priority
  "Return the effective priority for MODE-KW (walking parents if unset), or nil if unknown."
  [mode-kw]
  (def start (keyword mode-kw))
  (when (get modes/registry start)
    (def seen @{})
    (var cur start)
    (var found nil)
    (while (and cur (nil? found) (not (get seen cur)))
      (put seen cur true)
      (when-let [sp (get modes/registry cur)]
        (if (number? (get sp :priority))
          (set found (get sp :priority))
          (set cur (when-let [p (get sp :parent)] (keyword p))))))
    (or found modes/default-priority)))

(defn- mode-spec-signature [spec]
  @{:doc (string (or (get spec :doc) ""))
    :priority (get spec :priority)
    :parent (get spec :parent)
    :modeline (get spec :modeline)
    :slot-keys (sort (keys (or (get spec :slots) {})) |(< (string $0) (string $1)))
    :keymap-keys (sort (map string (filter string? (keys (or (get spec :keymap) {})))))})

(defn modes/register
  "Register a minor/major mode under NAME with SPEC (`:keymap`, `:priority`, `:parent`, `:slots`, `:on-enable`, `:on-disable`, `:doc`, etc.)."
  [name spec]
  (def mkw (keyword name))
  (def sp (or spec @{}))
  (def raw-p (get sp :priority))
  (def parent-kw (when-let [p (get sp :parent)] (keyword p)))
  (def resolved-p
    (cond
      (number? raw-p) raw-p
      (and parent-kw (get modes/registry parent-kw)) (mode/priority parent-kw)
      parent-kw nil
      modes/default-priority))
  (def raw-km (get sp :keymap))
  (def km
    (cond
      (table? raw-km) raw-km
      (struct? raw-km) (merge @{} raw-km)
      @{}))
  (def new-entry
    @{:name mkw
      :parent parent-kw
      :priority resolved-p
      :slots (clone-table-or-empty (get sp :slots) true)
      :local-vars (clone-table-or-empty (get sp :local-vars) false)
      :hooks (clone-table-or-empty (get sp :hooks) false)
      :keymap km
      :modeline (or (get sp :modeline) (string mkw))
      :doc (string (or (get sp :doc) ""))
      :on-enable (get sp :on-enable)
      :on-disable (get sp :on-disable)
      :serialize (get sp :serialize)
      :restore (get sp :restore)
      :predicate (get sp :predicate)})
  (when-let [prev (get modes/registry mkw)]
    (unless (deep= (mode-spec-signature prev) (mode-spec-signature new-entry))
      (array/push modes/redefinitions @{:mode mkw :file (or modes/current-loading-file (dyn :verso/loading-file))})))
  (put modes/registry mkw new-entry))

(defmacro defmode
  "Define a composable mode with :keymap, :on-enable, :on-disable, :modeline."
  [name spec]
  ~(modes/register ,name ,spec))

(defn modes/call-parent-on-enable
  "Invoke PARENT-KW's `:on-enable` callback (if any) on buffer BID and instance INST."
  [parent-kw bid inst]
  (when-let [pk (when parent-kw (keyword parent-kw))
             psp (get modes/registry pk)
             on-en (get psp :on-enable)]
    (invoke-mode-cb on-en bid inst)))

(defn modes/register-derived
  "Register derived mode NAME inheriting from PARENT-KW with DOC, SPEC, and optional BODY-ON-ENABLE.
   Merges `:slots`, `:local-vars`, `:hooks`, and `:keymap` across the parent chain (child wins).
   Hook inheritance rule: parent hooks are inherited only when the child does not define a hook
   with the same name."
  [name parent-kw doc spec &opt body-on-enable]
  (def mkw (keyword name))
  (def pk (when parent-kw (keyword parent-kw)))
  (def sp (or spec @{}))
  (def psp (when pk (get modes/registry pk)))
  (def lineage (if psp (mode-lineage pk) @[]))
  (def merged-slots (collect-lineage-slots lineage))
  (when-let [cslots (get sp :slots)]
    (when (or (table? cslots) (struct? cslots))
      (eachp [k v] cslots (put merged-slots k (clone-slot-val v)))))
  (def merged-lvars (collect-lineage-table lineage :local-vars))
  (when-let [clvars (get sp :local-vars)]
    (when (or (table? clvars) (struct? clvars))
      (eachp [k v] clvars (put merged-lvars k v))))
  # Hook inheritance rule: parent hooks are inherited only when the child does not
  # define a hook with the same name.
  (def merged-hooks (collect-lineage-table lineage :hooks))
  (when-let [chooks (get sp :hooks)]
    (when (or (table? chooks) (struct? chooks))
      (eachp [k v] chooks (put merged-hooks k v))))
  (var merged-km @{})
  (each anc lineage
    (when-let [asp (get modes/registry anc)]
      (set merged-km (merge-keymaps merged-km (get asp :keymap)))))
  (set merged-km (merge-keymaps merged-km (get sp :keymap)))
  (def merged-prio
    (if (number? (get sp :priority))
      (get sp :priority)
      (when pk (mode/priority pk))))
  (def resolved-on-en (or body-on-enable (get sp :on-enable) (find-lineage-prop lineage :on-enable)))
  (def resolved-on-dis (or (get sp :on-disable) (find-lineage-prop lineage :on-disable)))
  (def resolved-ser (or (get sp :serialize) (find-lineage-prop lineage :serialize)))
  (def resolved-rest (or (get sp :restore) (find-lineage-prop lineage :restore)))
  (def resolved-pred (or (get sp :predicate) (find-lineage-prop lineage :predicate)))
  (modes/register mkw
                  @{:parent pk
                    :doc (or doc (get sp :doc) (when psp (get psp :doc)) "")
                    :priority merged-prio
                    :slots merged-slots
                    :local-vars merged-lvars
                    :hooks merged-hooks
                    :keymap merged-km
                    :modeline (or (get sp :modeline) (string mkw))
                    :on-enable resolved-on-en
                    :on-disable resolved-on-dis
                    :serialize resolved-ser
                    :restore resolved-rest
                    :predicate resolved-pred}))

(defmacro define-derived-mode
  "Define derived mode NAME from PARENT with DOC, optional SPEC, and optional BODY as `:on-enable`."
  [name parent-expr doc &opt spec & body]
  (with-syms [$p]
    ~(let [,$p ,parent-expr]
       (modes/register-derived ,name ,$p ,doc ,spec
         ,(when (> (length body) 0)
            ~(fn [bid inst]
               (def parent
                 (fn [&opt b i]
                   (modes/call-parent-on-enable ,$p (or b bid) (or i inst))))
               ,;body))))))

(defn mode/list
  "Return the list of active mode keywords enabled on BUF-ID."
  [buf-id]
  (or (get modes/buffer-modes buf-id) @[]))
(defn mode/active?
  "Return true if MODE-KW is currently enabled on BUF-ID."
  [buf-id mode-kw]
  (def mkw (keyword mode-kw))
  (not (nil? (find |(= $ mkw) (mode/list buf-id)))))

(defn mode/instance
  "Return the mutable slot instance table for MODE-KW on buffer BID, or nil."
  [bid mode-kw]
  (when-let [bm (get modes/instances bid)]
    (get bm (keyword mode-kw))))

(defn mode/state
  "Return the active state instance for MODE-KW on buffer BID, or nil."
  [bid mode-kw]
  (mode/instance bid mode-kw))

(defn mode/slots
  "Return a shallow copy of MODE-KW's slot table on buffer BID, or nil."
  [bid mode-kw]
  (when-let [inst (mode/instance bid mode-kw)]
    (table/clone inst)))

(defn mode/slot
  "Read slot KEY from MODE-KW on buffer BID, returning FALLBACK if absent or inactive."
  [bid mode-kw key &opt fallback]
  (if-let [inst (mode/instance bid mode-kw)]
    (if (has-key? inst key) (get inst key) fallback)
    fallback))

(defn mode/set-slot
  "Write VALUE to slot KEY of active MODE-KW on buffer BID. Returns VALUE or nil if inactive."
  [bid mode-kw key value]
  (when-let [inst (mode/instance bid mode-kw)]
    (put inst key value)
    value))

(defn mode/update
  "Update slot KEY of active MODE-KW on buffer BID with `(f cur ;args)`. Returns new value or nil."
  [bid mode-kw key f & args]
  (when-let [inst (mode/instance bid mode-kw)]
    (def nxt (f (get inst key) ;args))
    (put inst key nxt)
    nxt))

(defmacro mode/with-slot
  "Temporarily bind slot KEY on MODE-KW in buffer BID to VALUE for the dynamic extent of BODY."
  [bid mode-kw key value & body]
  (with-syms [$b $m $k $v $inst $had $prev]
    ~(let [,$b ,bid
           ,$m ,mode-kw
           ,$k ,key
           ,$v ,value
           ,$inst (mode/instance ,$b ,$m)]
       (if (nil? ,$inst)
         (do ,;body)
         (let [,$had (has-key? ,$inst ,$k)
               ,$prev (get ,$inst ,$k)]
           (put ,$inst ,$k ,$v)
           (defer (if ,$had
                    (put ,$inst ,$k ,$prev)
                    (put ,$inst ,$k nil))
             ,;body))))))

(defn modes/run-on-enable
  "Invoke `:on-enable` for already-instantiated MODE-KW on buffer BID inside `errors/guard`."
  [buf-id mode-kw]
  (def mkw (keyword mode-kw))
  (when-let [spec (get modes/registry mkw)
             on-en (spec :on-enable)]
    (def inst (mode/instance buf-id mkw))
    (context/with-buffer buf-id
      (errors/guard {:phase :mode-on-enable :mode mkw :buf buf-id}
                    invoke-mode-cb on-en buf-id inst))))

(defn mode/enable
  "Enable `mode-kw` on `buf-id`, creating slot instance, applying local vars/hooks, and running `:on-enable`."
  [buf-id mode-kw &opt opts]
  (if (nil? buf-id)
    false
    (let [mkw (keyword mode-kw)
          spec (get modes/registry mkw)]
      (cond
        (nil? spec)
        (do
          (errors/warn (string "Unknown mode: " mkw) :modes)
          false)
        (mode/active? buf-id mkw)
        true
        true
        (do
          (def lineage (mode-lineage mkw))
          (def inst (collect-lineage-slots lineage))
          (def binsts (or (get modes/instances buf-id)
                          (do (def t @{}) (put modes/instances buf-id t) t)))
          (put binsts mkw inst)
          (def buf-sid (scope/ensure :buffer buf-id :global))
          (def mode-sid (mode/scope-id buf-id mkw))
          (scope/ensure :mode mode-sid buf-sid)
          (scope/on-close mode-sid (fn [_] (drop-mode-records! buf-id mkw)) 90)
          (def merged-lvars (collect-lineage-table lineage :local-vars))
          (def applied-lvars @[])
          (eachp [vk vv] merged-lvars
            (var/set-local vk vv {:buffer buf-id})
            (array/push applied-lvars vk))
          (def merged-hooks (collect-lineage-table lineage :hooks))
          (def reg-hooks @[])
          (eachp [hname hspec] merged-hooks
            (def hfn (if (or (table? hspec) (struct? hspec)) (get hspec :fn) hspec))
            (when (or (function? hfn) (cfunction? hfn))
              (def hid (keyword (string "mode/" mkw "/" hname)))
              (def hopts @{:buf buf-id :owner mode-sid})
              (when (or (table? hspec) (struct? hspec))
                (when (has-key? hspec :priority) (put hopts :priority (get hspec :priority)))
                (when (has-key? hspec :once) (put hopts :once (get hspec :once)))
                (when (has-key? hspec :doc) (put hopts :doc (get hspec :doc))))
              (hook/add hname hid (wrap-mode-hook hfn inst) hopts)
              (array/push reg-hooks [hname hid])))
          (def bmeta (or (get modes/meta buf-id)
                         (do (def t @{}) (put modes/meta buf-id t) t)))
          (put bmeta mkw @{:seq (++ modes/seq)
                           :scope-id mode-sid
                           :local-vars applied-lvars
                           :hooks reg-hooks})
          (def list (or (get modes/buffer-modes buf-id) @[]))
          (put modes/buffer-modes buf-id list)
          (array/insert list 0 mkw)
          (unless (and (or (table? opts) (struct? opts)) (true? (get opts :defer-on-enable)))
            (modes/run-on-enable buf-id mkw))
          (hook/run :on-mode-change buf-id mkw true)
          (invalidate-keymap-cache buf-id)
          true)))))

(defn mode/disable
  "Disable MODE-KW on BUF-ID, running `:on-disable`, cleaning scoped hooks/vars, and updating keymap caches."
  [buf-id mode-kw]
  (def mkw (keyword mode-kw))
  (when-let [list (get modes/buffer-modes buf-id)]
    (when (find |(= $ mkw) list)
      (def kept (filter |(not= $ mkw) list))
      (if (empty? kept)
        (put modes/buffer-modes buf-id nil)
        (put modes/buffer-modes buf-id kept))
      (def inst (mode/instance buf-id mkw))
      (def meta (get-in modes/meta [buf-id mkw]))
      (when-let [spec (get modes/registry mkw)
                 on-dis (spec :on-disable)]
        (context/with-buffer buf-id
          (errors/guard {:phase :mode-on-disable :mode mkw :buf buf-id}
                        invoke-mode-cb on-dis buf-id inst)))
      (when meta
        (each [hname hid] (get meta :hooks @[])
          (hook/remove hname hid buf-id))
        (each vk (get meta :local-vars @[])
          (var/unset-local vk {:buffer buf-id})))
      (scope/close (or (when meta (meta :scope-id)) (mode/scope-id buf-id mkw)))
      (drop-mode-records! buf-id mkw)
      (hook/run :on-mode-change buf-id mkw false)
      (invalidate-keymap-cache buf-id)
      true)))

# selection.janet is imported above, before these mode/* functions exist, so it
# cannot import them back (circular import) and cannot name them directly at
# compile time. This explicit injection is REQUIRED, not a load-order thunk: the
# C++ key path runs `input/handle` in a call_global fiber whose (curenv) does
# not reach this module env or the root env. Register at load time, before any
# key event, so the shared CARET->VISUAL transition works from every call path.
(selection/set-mode-fns mode/enable mode/disable mode/active?)

(defn mode/toggle
  "Toggle MODE-KW on BUF-ID and return the new enabled boolean state."
  [buf-id mode-kw]
  (if (mode/active? buf-id mode-kw)
    (do (mode/disable buf-id mode-kw) false)
    (true? (mode/enable buf-id mode-kw))))

(defn mode/active-sorted
  "Return active modes on BID sorted by priority descending, then most-recently-enabled first, then name."
  [bid]
  (def raw (mode/list bid))
  (def out @[;raw])
  (def bmeta (get modes/meta bid))
  (sort out
    (fn [a b]
      (def pa (or (mode/priority a) modes/default-priority))
      (def pb (or (mode/priority b) modes/default-priority))
      (if (not= pa pb)
        (> pa pb)
        (let [sa (or (when-let [ma (when bmeta (get bmeta a))] (ma :seq)) 0)
              sb (or (when-let [mb (when bmeta (get bmeta b))] (mb :seq)) 0)]
          (if (not= sa sb)
            (> sa sb)
            (< (string a) (string b)))))))
  out)

(defn- invoke-mode-serialize [ser-fn bid inst]
  (def min-a
    (if (function? ser-fn)
      (or (try (disasm ser-fn :min-arity) ([_ _] nil)) 1)
      1))
  (if (>= min-a 2)
    (ser-fn bid inst)
    (ser-fn inst)))

(defn- coerce-restored-slots [inst saved-slots]
  (def out @{})
  (when (or (table? saved-slots) (struct? saved-slots))
    (eachp [k v] saved-slots
      (def kk (if (keyword? k) k (keyword k)))
      (def coerced
        (if (and inst (has-key? inst kk) (keyword? (get inst kk)) (string? v))
          (keyword v)
          v))
      (put out kk coerced)))
  out)

(defn mode/serialize-buffer
  "Serialize active modes on BID in priority order as `@[{:v 1 :mode kw :slots table} ...]`.
   Skips modes without `:serialize` or whose `:serialize` returns nil/false."
  [bid]
  (def out @[])
  (when bid
    (each mkw (mode/active-sorted bid)
      (when-let [spec (get modes/registry mkw)
                 ser-fn (get spec :serialize)
                 inst (mode/instance bid mkw)]
        (def res
          (context/with-buffer bid
            (errors/guard {:phase :mode-serialize :mode mkw :buf bid}
                          invoke-mode-serialize ser-fn bid inst)))
        (when (res :ok)
          (def sval (res :value))
          (cond
            (or (nil? sval) (false? sval)) nil
            (or (table? sval) (struct? sval))
            (array/push out @{:v 1 :mode mkw :slots (clone-table-or-empty sval true)})
            (errors/warn (string "mode/serialize-buffer: expected table/struct or nil from :" mkw) :modes))))))
  out)

(defn mode/restore-buffer
  "Restore saved mode DATA (`@{:v 1 :modes @[...]}` or `@[{:v 1 :mode kw :slots ...}]`) onto BID.
   Enables modes in ascending priority order with `{:defer-on-enable true}`, restores slots,
   then runs `:on-enable` once per mode. Unknown modes are skipped with a warning."
  [bid data]
  (def restored @[])
  (when (and bid data)
    (def raw-entries
      (cond
        (indexed? data) data
        (or (table? data) (struct? data))
        (let [ver (get data :v 1)]
          (if (not= ver 1)
            (do
              (errors/warn (string "mode/restore-buffer: unsupported payload version " ver) :modes)
              @[])
            (let [ms (get data :modes)]
              (if (indexed? ms) ms @[]))))
        (do
          (errors/warn "mode/restore-buffer: invalid mode payload" :modes)
          @[])))
    (def items @[])
    (for idx 0 (length raw-entries)
      (def entry (raw-entries idx))
      (if (not (or (table? entry) (struct? entry)))
        (errors/warn "mode/restore-buffer: skipping malformed mode entry" :modes)
        (let [ever (get entry :v 1)
              raw-mode (get entry :mode)]
          (cond
            (not= ever 1)
            (errors/warn (string "mode/restore-buffer: skipping unsupported entry version " ever) :modes)
            (or (nil? raw-mode) (empty? (string raw-mode)))
            (errors/warn "mode/restore-buffer: skipping entry missing :mode" :modes)
            true
            (let [mkw (keyword raw-mode)
                  spec (get modes/registry mkw)]
              (if (nil? spec)
                (errors/warn (string "mode/restore-buffer: skipping unknown mode :" mkw) :modes)
                (array/push items @{:mode mkw
                                    :spec spec
                                    :slots (get entry :slots)
                                    :priority (or (mode/priority mkw) modes/default-priority)
                                    :idx idx})))))))
    # Sort ascending by priority; on ties restore older-enabled (higher idx from descending
    # serialized order) first so the original enable order and tie-breaking are preserved.
    (sort items
      (fn [a b]
        (if (not= (a :priority) (b :priority))
          (< (a :priority) (b :priority))
          (> (a :idx) (b :idx)))))
    (each item items
      (def mkw (item :mode))
      (def spec (item :spec))
      (def was-active? (mode/active? bid mkw))
      (when (or was-active? (mode/enable bid mkw {:defer-on-enable true}))
        (def inst (mode/instance bid mkw))
        (when inst
          (def coerced (coerce-restored-slots inst (item :slots)))
          (if-let [rest-fn (get spec :restore)]
            (when (or (function? rest-fn) (cfunction? rest-fn))
              (context/with-buffer bid
                (errors/guard {:phase :mode-restore :mode mkw :buf bid}
                              rest-fn inst coerced)))
            (merge-into inst coerced)))
        (unless was-active?
          (modes/run-on-enable bid mkw))
        (array/push restored mkw))))
  restored)

(defn- insert-nested-key [root keys action]
  (var cur root)
  (for i 0 (- (length keys) 1)
    (def k (keys i))
    (def nxt (get cur k))
    (unless (table? nxt)
      (def sub @{})
      (put cur k sub)
      (set cur sub))
    (when (table? nxt) (set cur nxt)))
  (put cur (last keys) action))

(defn bind-global
  "Bind KEY-SPEC (single key string or tuple/array sequence) to ACTION in the global keymap."
  [key-spec action]
  # Bindings are the single source of truth. Key hints are derived from the
  # finished keymaps by `modes/derive-key-hints`, never hand-maintained here.
  (def res
    (if (or (tuple? key-spec) (array? key-spec))
      (insert-nested-key modes/global-map key-spec action)
      (put modes/global-map key-spec action)))
  (invalidate-keymap-cache nil)
  res)

(defn- add-derived-hint [action key-path]
  (when (or (string? action) (symbol? action) (keyword? action))
    (def name (string action))
    (def hint key-path)
    (def old (get commands/key-hints name))
    (when (and (not (empty? hint))
               (or (nil? old) (not (string/find hint old))))
      (commands/set-key-hint name (if (or (nil? old) (empty? old))
                                    hint
                                    (string old " | " hint))))))

(defn- walk-hints [kmap prefix]
  (when (or (table? kmap) (struct? kmap))
    (eachp [k v] kmap
      (when (string? k)
        (def path (if (empty? prefix) k (string prefix " " k)))
        (if (or (table? v) (struct? v))
          (walk-hints v path)
          (add-derived-hint v path))))))

(defn modes/derive-key-hints
  "Derive every command key hint from the actual mode and global keymaps.
   Walks the same nested tables as `modes/collect-bindings` (including the
   SPC leader map): no hint string is maintained in a second place. Idempotent;
   call once after all modes and bindings have been registered."
  []
  (eachp [_ spec] modes/registry (walk-hints (spec :keymap) ""))
  (walk-hints modes/global-map "")
  true)

(defn modes/start-describe-key
  "Enter one-shot describe-key capture mode so the next key sequence shows its binding details."
  []
  (set modes/describe-key-active true)
  (array/clear modes/describe-prefix-keys)
  (ui/notification/send :info "Describe key: press any key sequence..." {:timeout-ms 4000}))

(var modes/*explicit-count* nil)

# ---------- text-entry mode transitions & primitives ----------

(defn- input-ctx [] (context/current))
(defn- input-bid [] (context/buffer))
(defn- editor-move [delta]
  (when-let [bid (input-bid)]
    (def st (or (editor/cursor bid) @{:pos 0 :len 0}))
    (def len (get st :len 0))
    (editor/cursor/set (max 0 (min len (+ (get st :pos 0) delta))) bid)))

(defn- editor-delete [delta] (when-let [bid (input-bid)] (editor/delete delta bid)))
(defn- editor-kill-to-end []
  (when-let [bid (input-bid)]
    (def st (or (editor/cursor bid) @{:pos 0 :len 0}))
    (editor/delete (- (get st :len 0) (get st :pos 0)) bid)))

(defn- editor-kill-to-start []
  (when-let [bid (input-bid)]
    (def st (or (editor/cursor bid) @{:pos 0 :len 0}))
    (editor/delete (- 0 (get st :pos 0)) bid)))

(defcmd input/normal-mode "Leave insert mode and return to normal key dispatch" [&opt bid]
  # When called from IPC/eval there is no :input/ctx, so fall back to the
  # focused buffer; otherwise a mode can stay active and swallow the next key.
  (def target (or bid (input-bid) (buf/focus/current)))
  (when target
    (mode/disable target :insert-mode)
    (mode/disable target :repl-visual-mode)
    (selection/clear :repl target))
  (when (= :passthrough (input/mode)) (input/mode :capture))
  # input.janet is imported after modes.janet and installs its reset here.
  (when modes/reset-input (modes/reset-input))
  true)

(defcmd input/insert-mode "Enter text-entry mode on the focused buffer" [&opt bid]
  (def target (or bid (input-bid)))
  (when target (mode/enable target :insert-mode))
  (input/mode :passthrough)
  true)

(defn- insert-escape []
  (if (or (completion/doc-visible?) (completion/visible?))
    (do (completion/hide) true)
    (do (input/normal-mode) true)))

(defn- insert-tab [back?]
  (if (completion/visible?)
    (completion/move (if back? -1 1))
    (completion/show))
  true)

(defn- insert-updown [delta]
  (if (completion/visible?)
    (completion/move delta)
    (repl/history/move delta))
  true)

(defn- insert-navigate [delta]
  (cond
    (completion/doc-visible?) (completion/doc-scroll (* delta 56))
    (completion/visible?) (completion/move delta)
    :else (repl/history/move delta))
  true)

(defn- insert-return []
  # With no visible completion, leave the key unconsumed so the entry activates
  # (submits the line) through GTK/IME.
  (when (completion/visible?) (completion/accept) true))

(defn- insert-any [_cnt key-str]
  # C++ names the space key "SPC"; everything else printable is one character.
  (def ch (if (= key-str "SPC") " " key-str))
  (if (and (= (length ch) 1) (>= (ch 0) 32))
    @{:consumed true :insert ch :forward false}
    @{:consumed false :insert nil :forward true}))

(defmode :insert-mode
  {:doc "Active text-entry minor mode while editing in the REPL or inline prompts."
   :keymap @{"ESC" (fn [_ _] (insert-escape))
             "C-g" (fn [_ _] (insert-escape))
             "C-a" (fn [_ _] (when-let [b (input-bid)] (editor/home b)) true)
             "C-e" (fn [_ _] (when-let [b (input-bid)] (editor/end b)) true)
             "C-b" (fn [_ _] (editor-move -1) true)
             "C-f" (fn [_ _] (editor-move 1) true)
             "C-d" (fn [_ _] (editor-delete 1) true)
             "C-h" (fn [_ _] (editor-delete -1) true)
             "BS" (fn [_ _] (editor-delete -1) true)
             "DEL" (fn [_ _] (editor-delete 1) true)
             "C-k" (fn [_ _] (editor-kill-to-end) true)
             "C-u" (fn [_ _] (editor-kill-to-start) true)
             "C-l" (fn [_ _] (repl/display/clear) true)
             "PGUP" (fn [_ _] (repl/history/scroll -80) true)
             "PGDN" (fn [_ _] (repl/history/scroll 80) true)
             "C-n" (fn [_ _] (insert-navigate 1))
             "C-p" (fn [_ _] (insert-navigate -1))
             "TAB" (fn [_ _] (insert-tab false))
             "S-TAB" (fn [_ _] (insert-tab true))
             "UP" (fn [_ _] (insert-updown -1))
             "DOWN" (fn [_ _] (insert-updown 1))
             "RET" (fn [_ _] (insert-return))
             :any insert-any}
   :priority 1000
   :modeline "INSERT"})

(defmode :repl-visual-mode
  # Same keymap as every VISUAL buffer. repl/enter-visual registers the :repl
  # handlers that give h/j/k/l (and arrows), y and ESC/C-g/v their REPL meaning.
  # The legacy keyword stays so existing REPL transitions/E2E checks hold.
  {:doc "Visual selection mode on the REPL buffer using the shared selection keymap."
   :keymap selection/visual-keymap :priority 900 :modeline "VISUAL"})

(def modes/short-labels
  @{"command-prompt" "commands"
    "completion/open-unified-switcher" "switch"
    "completion/open-all-buffers" "all buffers"
    "completion/open-search" "search"
    "file/open-portal" "open"
    "library/grid-mode" "grid"
    "file/picker" "files"
    "image/picker" "images"
    "library/open" "library"
    "completion/open-recents" "recents"
    "config/reload" "reload cfg"
    "doc/reload-active" "reload doc"
    "completion/open-buffers" "buffers"
    "buf/kill" "kill"
    "buf/next" "next"
    "buf/prev" "prev"
    "welcome/open" "welcome"
    "pane/focus-left" "left"
    "pane/focus-down" "down"
    "pane/focus-up" "up"
    "pane/focus-right" "right"
    "pane/swap-left" "swap L"
    "pane/swap-down" "swap D"
    "pane/swap-up" "swap U"
    "pane/swap-right" "swap R"
    "pane/split-vertical" "vsplit"
    "pane/split-horizontal" "hsplit"
    "pane/close-current" "close"
    "pane/maximize" "only"
    "pane/layout/balance" "balance"
    "pane/resize-wider" "wider"
    "pane/resize-narrower" "narrower"
    "pane/resize-taller" "taller"
    "pane/resize-shorter" "shorter"
    "pane/layout/undo" "undo"
    "pane/layout/redo" "redo"
    "frame/new-window" "new frame"
    "ui/toggle-toc" "toc"
    "completion/open-toc-jump" "toc jump"
    "doc/recolor-dark" "dark"
    "doc/recolor-sepia" "sepia"
    "theme/select" "theme"
    "ui/toggle-progress" "progress"
    "dialogue/toggle" "dialogue"
    "magnifier/toggle" "magnifier"
    "discord/toggle" "discord"
    "ui/toggle-zen" "zen"
    "repl/toggle" "repl"
    "repl/popup" "repl popup"
    "eval/expression" "eval"
    "completion/open-bookmarks" "bookmarks"
    "bookmark/add" "add mark"
    "completion/open-clipboard-ring" "clipboard"
    "completion/clear-search" "clear"
    "yomitan/lookup-at-point" "lookup"
    "yomitan/import-file" "import"
    "yomitan/download-prompt" "dl url"
    "yomitan/download-defaults" "dl EN+JP"
    "ocr/run-page" "ocr page"
    "ocr/run-region" "ocr region"
    "ocr/run-document" "ocr doc"
    "log/open" "log"
    "analytics/open" "analytics"
    "help/describe-key" "key help"
    "help/bindings" "bindings"
    "describe/function" "describe fn"
    "describe/command" "describe cmd"
    "describe/variable" "describe var"
    "describe/option" "describe opt"
    "describe/mode" "describe mode"
    "describe/hook" "describe hook"
    "describe/buffer" "describe buf"
    "describe/component" "describe comp"
    "describe/errors" "errors"
    "where-is" "where is"
    "apropos" "apropos"
    "session/save" "save"
    "session/restore" "restore"
    "doc/goto-top" "first page"
    "tts/toggle-play" "play/pause"
    "tts/stop" "stop"
    "tts/bake-chapter" "bake chap"
    "tts/bake-book" "bake book"
    "tts/cast-editor" "cast"
    "tts/chapter-picker" "chapters"
    "tts/seek-back" "-10s"
    "tts/seek-forward" "+10s"
    "tts/speed-up" "faster"
    "tts/speed-down" "slower"
    "tts/toggle-bar" "toggle bar"
    "tts/rebake" "rebake"
    "tts/recast" "recast"
    "tts/inspect" "inspect"
    "tts/export" "export"
    "tts/voices" "voices"
    "tts/status" "status"
    "tts/library" "library"
    "tts/doctor" "doctor"
    "tts/clear" "clear"})

(defn modes/short-label
  "Return a concise which-key display label (max 16 chars) for keymap binding target VAL."
  [val]
  (cond
    (or (table? val) (struct? val))
    (let [lbl (string (or (get val :_label) "+prefix"))]
      (if (> (length lbl) 16) (string/slice lbl 0 16) lbl))
    (or (string? val) (symbol? val) (keyword? val))
    (let [s (string val)]
      (or (get modes/short-labels s)
          (let [slashes (or (string/find-all "/" s) @[])
                tail (if (> (length slashes) 0)
                       (string/slice s (+ (last slashes) 1))
                       s)
                clean (->> tail
                           (string/replace-all "-" " ")
                           (string/trim))]
            (if (> (length clean) 16)
              (string/slice clean 0 16)
              clean))))
    (function? val) "fn"
    true (let [s (string val)] (if (> (length s) 16) (string/slice s 0 16) s))))

(defn- describe-action [val]
  (cond
    (or (table? val) (struct? val)) (or (get val :_label) "+prefix")
    (or (string? val) (symbol? val) (keyword? val))
    (if-let [c (get commands/registry (string val))]
      (if (empty? (c :desc))
        (c :name)
        (string (c :name) " — " (c :desc)))
      (string val))
    (function? val) "lambda"
    (string val)))

(defn modes/collect-bindings
  "Collect effective key bindings for FRAME-ID (active modes by priority plus global keymap) for picker display."
  [&opt frame-id]
  (def fid (or frame-id (frame/window/current)))
  (def pid (when fid (frame/focus/pane fid)))
  (def bid (when pid (pane/buffer/get pid)))
  (def out @[])
  (def seen @{})
  (defn walk [kmap prefix src]
    (when (or (table? kmap) (struct? kmap))
      (eachp [k v] kmap
        (when (string? k)
          (def key-seq (if (empty? prefix) k (string prefix " " k)))
          (if (or (table? v) (struct? v))
            (walk v key-seq src)
            (unless (get seen key-seq)
              (put seen key-seq true)
              (array/push out {:id key-seq
                               :title key-seq
                               :hint src
                               :sub (describe-action v)
                               :meta (string "[" src "] " (describe-action v))})))))))
  (when bid
    (each mode-kw (mode/active-sorted bid)
      (when-let [spec (get modes/registry mode-kw)]
        (walk (spec :keymap) "" (string mode-kw))
        (each pkw (mode/parents mode-kw)
          (when-let [psp (get modes/registry pkw)]
            (walk (psp :keymap) "" (string mode-kw)))))))
  (walk modes/global-map "" "global")
  (sort out (fn [a b] (< (a :title) (b :title))))
  out)
