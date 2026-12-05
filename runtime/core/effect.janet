# runtime/core/effect.janet — Scheduled Main-Loop Effect Service with Scope & Context Binding.
# Ownership: handles registered on caller scope (or :global); pending table tracks live effects.
# Public API: effect/now, effect/after, effect/cancel, effect/queue.

(import core/context :prefix "")
(import core/scope :prefix "")
(import core/errors :prefix "")
(import core/util :prefix "")

(def effect/pending @{})
(var effect/seq 0)

(defn- resolve-effect-scope [scope-id snap]
  (or scope-id
      (when-let [b (get snap :buf)]
        (when (util/buf-alive? b)
          (scope/ensure :buffer b :global)))
      :global))

(defn effect/after
  "Schedule F to run once on the GTK main loop after MS milliseconds, owned by SCOPE-ID
   (defaults to current live buffer scope or `:global`). Captures the current context
   snapshot and restores it when F runs. Returns an effect handle."
  [ms f &opt scope-id]
  (def snap (context/snapshot))
  (def sid (resolve-effect-scope scope-id snap))
  (def id (++ effect/seq))
  (def delay-ms (max 0 (math/round (or ms 0))))
  (def handle @{:id id
                :kind (if (= delay-ms 0) :now :after)
                :ms delay-ms
                :scope sid
                :context snap
                :cancelled false
                :done false
                :timer-id nil})
  (if (not (scope/alive? sid))
    (do
      (put handle :cancelled true)
      handle)
    (do
      (put effect/pending id handle)
      (def tid
        (sys/timer/set delay-ms
          (fn []
            (when (and (not (handle :cancelled)) (not (handle :done)) (scope/alive? sid))
              (put handle :done true)
              (put effect/pending id nil)
              (when (handle :timer-id)
                (scope/unregister sid (handle :timer-id)))
              (with-context snap
                (errors/guard {:phase :effect :effect id :scope sid} f))))))
      (put handle :timer-id tid)
      (scope/register sid :timer tid
        (fn [t]
          (put handle :cancelled true)
          (put effect/pending id nil)
          (try (sys/timer/cancel t) ([_ _] nil))))
      handle)))

(defn effect/now
  "Schedule F to run on the next GTK main-loop turn with creation context restored."
  [f &opt scope-id]
  (def h (effect/after 0 f scope-id))
  (when (table? h) (put h :kind :now))
  h)

(defn effect/cancel
  "Cancel a pending effect HANDLE without running its callback."
  [handle]
  (when (and (table? handle) (not (handle :cancelled)) (not (handle :done)))
    (put handle :cancelled true)
    (put effect/pending (handle :id) nil)
    (when-let [tid (handle :timer-id)]
      (when-let [sid (handle :scope)] (scope/unregister sid tid))
      (try (sys/timer/cancel tid) ([_ _] nil)))
    true))

(defn effect/queue
  "Return a sorted list of currently pending effect records for inspection/tests."
  []
  (def out @[])
  (eachp [_ h] effect/pending
    (when (and (not (h :cancelled)) (not (h :done)))
      (array/push out @{:id (h :id)
                        :kind (h :kind)
                        :ms (h :ms)
                        :scope (h :scope)})))
  (sort out (fn [a b] (< (a :id) (b :id))))
  out)
