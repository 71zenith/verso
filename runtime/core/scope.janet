# runtime/core/scope.janet — Deterministic Resource Scopes & Lifecycle Ownership.
# Ownership: global scope registry owning :global, :frame, :pane, :buffer, :mode, and :plugin scopes.
# Public API: scope/open, scope/close, scope/alive?, scope/ensure, scope/current,
#             scope/register, scope/unregister, scope/on-close, scope/with,
#             scope/list, scope/describe, scope/timer, scope/watch.

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/errors :prefix "")
(import core/util :prefix "")

(def scope/table @{})
(var scope/seq 0)

(defn- valid-parent? [parent id]
  (and (not (nil? parent))
       (not= parent id)
       (let [p (get scope/table parent)]
         (and p (not (p :closing))))))

(defn- initial-scope-context [kind id]
  (def cur (dyn :verso/context))
  (def base
    (cond
      (and (= kind :buffer) (number? id))
      (context/locate-buffer id)
      (and (= kind :frame) (number? id))
      (context/normalize {:frame id})
      (and (= kind :pane) (number? id))
      (context/normalize {:pane id})
      (context/snapshot)))
  (when (and cur (get cur :command) (nil? (get base :command)))
    (put base :command (get cur :command)))
  base)

(defn- default-release-fn [resource-type release-fn]
  (cond
    (or (function? release-fn) (cfunction? release-fn)) release-fn
    (= resource-type :timer) (fn [h] (try (sys/timer/cancel h) ([_ _] nil)))
    (= resource-type :watch) (fn [h] (try (fs/watch/cancel h) ([_ _] nil)))
    (or (= resource-type :job) (= resource-type :proc))
    (fn [h] (try (proc/process/kill h) ([_ _] nil)))
    (= resource-type :overlay)
    (fn [_h] (try (overlay/session/close) ([_ _] nil)))
    nil))

(defn scope/alive?
  "Return true when scope ID exists and is not closing."
  [id]
  (when-let [sc (get scope/table id)]
    (not (true? (get sc :closing)))))

(defn scope/open
  "Open (or return existing) resource scope of KIND (`:buffer`, `:frame`, `:pane`, `:mode`, `:plugin`, `:global`) identified by ID."
  [kind id &opt parent]
  (if-let [existing (get scope/table id)]
    (do
      (when (and (nil? (get existing :parent)) (valid-parent? parent id))
        (put existing :parent parent)
        (def psc (get scope/table parent))
        (unless (find |(= $ id) (psc :children))
          (array/push (psc :children) id)))
      existing)
    (let [resolved-parent (cond
                            (not (nil? parent)) (when (valid-parent? parent id) parent)
                            (= id :global) nil
                            (scope/alive? :global) :global
                            nil)
          sc @{:kind kind
               :id id
               :parent resolved-parent
               :children @[]
               :resources @[]
               :on-close @[]
               :context (initial-scope-context kind id)
               :closing false
               :seq (++ scope/seq)}]
      (put scope/table id sc)
      (when resolved-parent
        (when-let [psc (get scope/table resolved-parent)]
          (unless (find |(= $ id) (psc :children))
            (array/push (psc :children) id))))
      sc)))

(defn scope/ensure
  "Return scope ID, opening it with KIND and optional PARENT if absent."
  [kind id &opt parent]
  (or (when (scope/alive? id) id)
      (do (scope/open kind id parent) id)))

(defn scope/current
  "Return the active buffer scope id if alive, otherwise `:global`."
  []
  (if-let [bid (context/buffer)]
    (if (util/buf-alive? bid)
      (scope/ensure :buffer bid)
      :global)
    :global))

(defn scope/register
  "Attach HANDLE of RESOURCE-TYPE with optional RELEASE-FN to scope ID.
   If scope ID is not alive, immediately releases HANDLE and returns nil."
  [id resource-type handle &opt release-fn]
  (def rel (default-release-fn resource-type release-fn))
  (def snap (context/snapshot))
  (if-let [sc (get scope/table id)]
    (if (true? (get sc :closing))
      (do
        (when rel (with-context snap (errors/guard {:phase :scope-release-dead :scope id :resource resource-type} rel handle)))
        nil)
      (do
        (array/push (sc :resources)
                    @{:type resource-type
                      :handle handle
                      :release rel
                      :order (++ scope/seq)
                      :context snap})
        handle))
    (do
      (when rel (with-context snap (errors/guard {:phase :scope-release-dead :scope id :resource resource-type} rel handle)))
      nil)))

(defn scope/unregister
  "Detach resource HANDLE from scope ID without running its release function."
  [id handle]
  (var removed false)
  (when-let [sc (get scope/table id)]
    (def res (sc :resources))
    (var i (- (length res) 1))
    (while (>= i 0)
      (when (= (get (res i) :handle) handle)
        (array/remove res i)
        (set removed true))
      (-= i 1)))
  removed)

(defn scope/on-close
  "Register CB to run when scope ID closes, sorted by ascending PRIORITY (default 50)."
  [id cb &opt priority]
  (when (or (function? cb) (cfunction? cb))
    (when-let [sc (get scope/table id)]
      (unless (true? (get sc :closing))
        (def tok (++ scope/seq))
        (array/push (sc :on-close)
                    @{:fn cb
                      :priority (or priority 50)
                      :order tok
                      :context (context/snapshot)})
        tok))))

(defn scope/close
  "Deterministically close scope ID: children first (LIFO), then on-close callbacks by priority,
   then registered resources in reverse order."
  [id]
  (if-let [sc (get scope/table id)]
    (if (true? (get sc :closing))
      false
      (do
        (put sc :closing true)
        # 1. Close child scopes in reverse creation order.
        (def kids @[;(sc :children)])
        (var ki (- (length kids) 1))
        (while (>= ki 0)
          (scope/close (kids ki))
          (-= ki 1))
        # 2. Run on-close handlers in deterministic (priority, registration order) sequence.
        (def handlers @[;(sc :on-close)])
        (sort handlers (fn [a b]
                         (if (not= (a :priority) (b :priority))
                           (< (a :priority) (b :priority))
                           (< (a :order) (b :order)))))
        (each h handlers
          (def hctx (or (get h :context) (sc :context)))
          (with-context hctx
            (errors/guard {:phase :scope-on-close :scope id} (h :fn) id)))
        # 3. Release registered resources in reverse registration order.
        (def res @[;(sc :resources)])
        (var ri (- (length res) 1))
        (while (>= ri 0)
          (def r (res ri))
          (when-let [rel (r :release)]
            (def rctx (or (get r :context) (sc :context)))
            (with-context rctx
              (errors/guard {:phase :scope-release :scope id :resource (r :type)} rel (r :handle))))
          (-= ri 1))
        # 4. Detach from parent and remove from scope table.
        (when-let [pid (get sc :parent)
                   psc (get scope/table pid)]
          (put psc :children (filter |(not= $ id) (psc :children))))
        (put scope/table id nil)
        (hook/run :on-scope-close (sc :kind) id)
        true))
    false))

(defmacro scope/with
  "Open scope ID of KIND for the dynamic extent of BODY and close it on unwind."
  [kind id & body]
  (with-syms [$id]
    ~(let [,$id ,id]
       (scope/open ,kind ,$id)
       (defer (scope/close ,$id) ,;body))))

(defn scope/list
  "Inspect all active scopes, or list resources for scope ID."
  [&opt id]
  (if (nil? id)
    (let [out @[]]
      (eachp [_ sc] scope/table
        (array/push out @{:id (sc :id)
                          :kind (sc :kind)
                          :parent (sc :parent)
                          :children-count (length (sc :children))
                          :resource-count (length (sc :resources))
                          :on-close-count (length (sc :on-close))
                          :seq (sc :seq)}))
      (sort out (fn [a b] (< (a :seq) (b :seq))))
      out)
    (when-let [sc (get scope/table id)]
      (map (fn [r] @{:type (r :type) :handle (r :handle) :order (r :order)})
           (sc :resources)))))

(defn scope/describe
  "Return a structured snapshot describing scope ID, its children, resources, and context."
  [id]
  (when-let [sc (get scope/table id)]
    @{:id (sc :id)
      :kind (sc :kind)
      :parent (sc :parent)
      :children @[;(sc :children)]
      :resources (map (fn [r] @{:type (r :type) :handle (r :handle) :order (r :order)})
                      (sc :resources))
      :on-close-count (length (sc :on-close))
      :context (table/clone (sc :context))}))

(defn scope/timer
  "Schedule a one-shot timer firing CB after MS ms, owned by SCOPE-ID (default active scope).
   Captures the creation context snapshot and restores it when CB runs. No-ops if scope closes first."
  [scope-id ms cb]
  (def sid (or scope-id (scope/current)))
  (when (scope/alive? sid)
    (def snap (context/snapshot))
    (def st @{:active true :tid nil})
    (def tid
      (sys/timer/set (max 0 ms)
        (fn []
          (when (and (st :active) (scope/alive? sid))
            (put st :active false)
            (when (st :tid) (scope/unregister sid (st :tid)))
            (with-context snap
              (errors/guard {:phase :timer :scope sid} cb))))))
    (put st :tid tid)
    (scope/register sid :timer tid
      (fn [h]
        (put st :active false)
        (try (sys/timer/cancel h) ([_ _] nil))))
    tid))

(defn scope/watch
  "Start a file monitor on PATH invoking CB, owned by SCOPE-ID (default active scope).
   Captures the creation context snapshot and restores it on events."
  [scope-id path cb]
  (def sid (or scope-id (scope/current)))
  (when (scope/alive? sid)
    (def snap (context/snapshot))
    (def st @{:active true :wid nil})
    (def wid
      (fs/watch/set path
        (fn [p ev]
          (when (and (st :active) (scope/alive? sid))
            (with-context snap
              (errors/guard {:phase :watch :scope sid :path path} cb p ev))))))
    (put st :wid wid)
    (scope/register sid :watch wid
      (fn [h]
        (put st :active false)
        (try (fs/watch/cancel h) ([_ _] nil))))
    wid))

# Root global scope + automatic lifecycle scopes for frames, panes, and buffers.
(hooks/set-scope-fns scope/alive? scope/register scope/unregister)
(scope/open :global :global)

(hook/add :on-buffer-create :scope-open-buffer
  (fn [bid] (when (number? bid) (scope/open :buffer bid :global)))
  {:priority 5})

(hook/add :on-buf-close :scope-close-buffer
  (fn [bid] (when (number? bid) (scope/close bid)))
  {:priority 90})

(hook/add :on-frame-new :scope-open-frame
  (fn [fid]
    (when (number? fid)
      (scope/open :frame fid :global)
      (each pid (or (try (frame/layout/panes fid) ([_ _] @[])) @[])
        (scope/open :pane pid fid))))
  {:priority 5})

(hook/add :on-pane-new :scope-open-pane
  (fn [pid fid]
    (when (number? pid)
      (when (number? fid) (scope/ensure :frame fid :global))
      (scope/open :pane pid (when (number? fid) fid))))
  {:priority 5})

(hook/add :on-pane-close :scope-close-pane
  (fn [pid] (when (number? pid) (scope/close pid)))
  {:priority 90})

(hook/add :on-frame-close :scope-close-frame
  (fn [fid] (when (number? fid) (scope/close fid)))
  {:priority 90})

(hook/add :on-daemon-quit :scope-close-global
  (fn [] (scope/close :global))
  {:priority 95})
