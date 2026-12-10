# runtime/core/async.janet — Scoped Cooperative Async Tasks, Cancellation & Progress Coalescing (U2d-lite).
# Ownership: handles owned by scope; closing a scope or calling async/cancel cancels & releases them.
# Public API: async/run, async/then, async/cancel, async/cancelled?, async/timeout, async/progress, async/list.

(import core/context :prefix "")
(import core/errors :prefix "")
(import core/scope :prefix "")

(def- active-handles @{})
(def- cancelled-tombstones @{})
(def- cancelled-order @[])
(def- k-max-tombstones 256)
(var- next-handle-seq 0)

(defn- now-ms []
  (* 1000.0 (os/clock :monotonic)))

(defn- mark-cancelled-tombstone! [hid]
  (unless (get cancelled-tombstones hid)
    (put cancelled-tombstones hid true)
    (array/push cancelled-order hid)
    (while (> (length cancelled-order) k-max-tombstones)
      (def old-id (array/remove cancelled-order 0))
      (put cancelled-tombstones old-id nil))))

(defn- cancel-timer-field! [h field]
  (when-let [tid (get h field)]
    (put h field nil)
    (try (scope/unregister (h :scope) tid) ([_ _] nil))
    (try (sys/timer/cancel tid) ([_ _] nil))))

(defn- active-status? [st]
  (or (= st :pending) (= st :running)))

(defn- cleanup-handle! [h]
  (cancel-timer-field! h :timeout-timer)
  (cancel-timer-field! h :progress-timer)
  (put active-handles (h :id) nil)
  (try (scope/unregister (h :scope) h) ([_ _] nil))
  (put h :fn nil)
  (put h :thens @[])
  (put h :progress-fns @[])
  (put h :cancel-fns @[])
  (put h :attached-jobs @[])
  (put h :progress-pending nil))

(defn- emit-progress-now! [h payload]
  (when (active-status? (h :status))
    (def pfs @[;(h :progress-fns)])
    (with-context (h :context)
      (each pf pfs
        (when (active-status? (h :status))
          (errors/guard {:phase :async-progress :task (h :name)} pf payload))))))

(defn- push-progress! [h payload]
  (when (active-status? (h :status))
    (def t (now-ms))
    (def last-t (get h :progress-last-ms))
    (if (or (nil? last-t) (>= (- t last-t) 50.0))
      (do
        (cancel-timer-field! h :progress-timer)
        (put h :progress-pending nil)
        (put h :progress-last-ms t)
        (emit-progress-now! h payload))
      (do
        (put h :progress-pending payload)
        (unless (get h :progress-timer)
          (def rem-ms (max 1 (math/ceil (- 50.0 (- t last-t)))))
          (def sid (h :scope))
          (def tid
            (try
              (if (scope/alive? sid)
                (scope/timer sid rem-ms
                  (fn []
                    (put h :progress-timer nil)
                    (when (active-status? (h :status))
                      (when (has-key? h :progress-pending)
                        (def p (get h :progress-pending))
                        (put h :progress-pending nil)
                        (put h :progress-last-ms (now-ms))
                        (emit-progress-now! h p)))))
                (sys/timer/set rem-ms
                  (fn []
                    (put h :progress-timer nil)
                    (when (active-status? (h :status))
                      (when (has-key? h :progress-pending)
                        (def p (get h :progress-pending))
                        (put h :progress-pending nil)
                        (put h :progress-last-ms (now-ms))
                        (emit-progress-now! h p))))))
              ([_ _] nil)))
          (when tid
            (put h :progress-timer tid)))))))

(defn- settle! [h ok? val err &opt fib]
  (if-not (active-status? (h :status))
    false
    (do
      (cancel-timer-field! h :timeout-timer)
      (cancel-timer-field! h :progress-timer)
      (when (and ok? (get h :progress-pending) (not (empty? (h :progress-fns))))
        (def pending (get h :progress-pending))
        (put h :progress-pending nil)
        (put h :progress-last-ms (now-ms))
        (emit-progress-now! h pending))
      (var recorded-err nil)
      (unless ok?
        (set recorded-err
             (if (and (or (table? err) (struct? err))
                      (has-key? err :at)
                      (has-key? err :stack))
               err
               (errors/report (if (nil? err) "async task failed" err)
                              @{:phase :async :task (h :name) :scope (h :scope)}
                              fib :async))))
      (def res @{:ok (not (not ok?))
                 :value (when ok? val)
                 :error recorded-err})
      (def thens @[;(h :thens)])
      (put h :status (if ok? :done :error))
      (put h :result res)
      (when-let [sj (get h :spawn-job-id)]
        (put h :spawn-job-id nil))
      (cleanup-handle! h)
      (with-context (h :context)
        (each kf thens
          (errors/guard {:phase :async-then :task (h :name)} kf res)))
      true)))

(defn async/cancelled?
  "Return true when async HANDLE was cancelled."
  [handle]
  (cond
    (and (or (table? handle) (struct? handle)) (has-key? handle :status))
    (= (get handle :status) :cancelled)
    (number? handle)
    (true? (get cancelled-tombstones handle))
    false))

(defn async/cancel
  "Cooperatively cancel async HANDLE, suppressing completion/progress callbacks and freeing resources."
  [handle]
  (when (or (table? handle) (struct? handle))
    (if-not (active-status? (get handle :status))
      false
      (do
        (put handle :status :cancelled)
        (mark-cancelled-tombstone! (handle :id))
        (when-let [sj (get handle :spawn-job-id)]
          (put handle :spawn-job-id nil)
          (try (sys/job/cancel sj) ([_ _] nil)))
        (def adj @[;(get handle :attached-jobs @[])])
        (each jid adj
          (try (sys/job/cancel jid) ([_ _] nil)))
        (def cfns @[;(get handle :cancel-fns @[])])
        (each cf cfns
          (errors/guard {:phase :async-cancel :task (handle :name)} cf))
        (cleanup-handle! handle)
        true))))

(defn async/then
  "Attach continuation K `(fn [result])` to async HANDLE. Invokes immediately if already settled (unless cancelled)."
  [handle k]
  (when (and (or (table? handle) (struct? handle))
             (or (function? k) (cfunction? k)))
    (def st (get handle :status))
    (cond
      (active-status? st)
      (array/push (handle :thens) k)

      (or (= st :done) (= st :error))
      (with-context (handle :context)
        (errors/guard {:phase :async-then :task (handle :name)} k (handle :result)))))
  handle)

(defn async/progress
  "Attach coalesced (~20/s) progress callback FN to async HANDLE. Returns HANDLE."
  [handle pf]
  (when (and (or (table? handle) (struct? handle))
             (or (function? pf) (cfunction? pf))
             (active-status? (get handle :status)))
    (array/push (handle :progress-fns) pf))
  handle)

(defn async/timeout
  "Arm a timeout of MS milliseconds on async HANDLE that cancels underlying work and fails with `:timeout`."
  [handle ms]
  (when (and (or (table? handle) (struct? handle))
             (active-status? (get handle :status))
             (number? ms) (> ms 0))
    (cancel-timer-field! handle :timeout-timer)
    (def clamped-ms (max 1 (math/round ms)))
    (def sid (handle :scope))
    (defn on-timeout []
      (put handle :timeout-timer nil)
      (when (active-status? (get handle :status))
        (when-let [sj (get handle :spawn-job-id)]
          (put handle :spawn-job-id nil)
          (try (sys/job/cancel sj) ([_ _] nil)))
        (each jid (get handle :attached-jobs @[])
          (try (sys/job/cancel jid) ([_ _] nil)))
        (each cf (get handle :cancel-fns @[])
          (errors/guard {:phase :async-timeout-cancel :task (handle :name)} cf))
        (settle! handle false nil
                 @{:verso/error true
                   :category :timeout
                   :message (string "Async task timed out after " clamped-ms "ms: " (handle :name))})))
    (def tid
      (try
        (if (scope/alive? sid)
          (scope/timer sid clamped-ms on-timeout)
          (sys/timer/set clamped-ms on-timeout))
        ([_ _] nil)))
    (when tid
      (put handle :timeout-timer tid)))
  handle)

(defn async/list
  "Return active (`:pending` or `:running`) async task summaries, optionally filtered by SCOPE."
  [&opt scope]
  (def out @[])
  (eachp [_ h] active-handles
    (when (and (active-status? (h :status))
               (or (nil? scope) (= (h :scope) scope)))
      (array/push out @{:id (h :id)
                        :name (h :name)
                        :scope (h :scope)
                        :status (h :status)})))
  (sort out |(< ($0 :id) ($1 :id)))
  out)

(defn async/run
  "Run async task described by SPEC `{:name :scope :fn :timeout-ms :on-progress}` with optional continuation K `(fn [{:ok :value :error}])`."
  [spec &opt k]
  (unless (or (table? spec) (struct? spec))
    (error "async/run: spec must be a table or struct"))
  (def task-fn (get spec :fn))
  (unless (or (function? task-fn) (cfunction? task-fn))
    (error "async/run: :fn must be a function"))
  (+= next-handle-seq 1)
  (def hid next-handle-seq)
  (def scope-id (or (get spec :scope) (scope/current)))
  (def name (string (or (get spec :name) (string "async:" hid))))
  (def handle
    @{:id hid
      :name name
      :scope scope-id
      :status :pending
      :spawn-job-id nil
      :attached-jobs @[]
      :cancel-fns @[]
      :thens @[]
      :progress-fns @[]
      :progress-last-ms nil
      :progress-pending nil
      :progress-timer nil
      :timeout-timer nil
      :result nil
      :context (context/snapshot)
      :fn task-fn})

  (put active-handles hid handle)
  (when-let [op (get spec :on-progress)]
    (async/progress handle op))
  (when-let [inline-k (or k (get spec :k))]
    (async/then handle inline-k))

  (def registered (scope/register scope-id :async-handle handle (fn [_] (async/cancel handle))))
  (if (nil? registered)
    (do
      (async/cancel handle)
      handle)
    (do
      (when-let [tms (get spec :timeout-ms)]
        (async/timeout handle tms))
      (def max-a (if (function? task-fn)
                   (try (disasm task-fn :max-arity) ([_ _] nil))
                   1))
      (def ctrl
        @{:done (fn [&opt v] (settle! handle true v nil))
          :fail (fn [e &opt fib] (settle! handle false nil e fib))
          :progress (fn [p] (push-progress! handle p))
          :cancelled? (fn [] (async/cancelled? handle))
          :attach-job (fn [jid]
                        (when (number? jid)
                          (if (async/cancelled? handle)
                            (try (sys/job/cancel jid) ([_ _] nil))
                            (array/push (handle :attached-jobs) jid)))
                        jid)
          :on-cancel (fn [f]
                       (when (or (function? f) (cfunction? f))
                         (if (async/cancelled? handle)
                           (errors/guard {:phase :async-cancel :task name} f)
                           (array/push (handle :cancel-fns) f)))
                       f)})
      (def jid
        (sys/job/spawn name
          (fn []
            (when (and (= (handle :status) :pending) (not (async/cancelled? handle)))
              (put handle :status :running)
              (with-context (handle :context)
                (try
                  (if (and (number? max-a) (= max-a 0))
                    (let [v (task-fn)]
                      (settle! handle true v nil))
                    (task-fn ctrl))
                  ([err fib]
                   (when (active-status? (handle :status))
                     (settle! handle false nil err fib)))))))))
      (put handle :spawn-job-id jid)
      handle)))
