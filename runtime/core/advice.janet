# runtime/core/advice.janet — Emacs-Style Before/After/Around Advice for Commands, Hooks & Globals.
# Ownership: global advice table & wrapped-global restoration map.
# Public API: advice/add, advice/remove, advice/enable, advice/list,
#             advice/install, advice/uninstall, advice/apply, advice/max-depth.

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/errors :prefix "")
(import core/vars :prefix "")
(import core/commands :prefix "")

(defvar advice/max-depth 32
  "Maximum recursive advice call depth per target before raising a policy error."
  {:type :int})

(def advice/table @{})
(def advice/wrapped-globals @{})
(def advice/call-depth @{})
(var advice/installed? false)
(var advice/seq 0)

(defn- normalize-target [target]
  (cond
    (keyword? target) target
    (or (string? target) (symbol? target)) (string target)
    (error (string/format "advice target must be string, symbol, or keyword, got %v" (type target)))))

(defn- sync-command-advice! [norm-target]
  (when (string? norm-target)
    (when-let [cmd-entry (get commands/registry norm-target)]
      (put cmd-entry :advice
           (if-let [lst (get advice/table norm-target)]
             (map (fn [e]
                    @{:id (e :id)
                      :how (e :how)
                      :priority (e :priority)
                      :disabled (e :disabled)
                      :once (e :once)
                      :doc (e :doc)})
                  lst)
             @[])))))

(defn- global-target? [norm-target]
  (and (string? norm-target)
       (try (not (nil? (sys/binding/get norm-target))) ([_ _] false))))

(defn- restore-global-target! [name]
  (when-let [rec (get advice/wrapped-globals name)]
    (when (try (sys/binding/get name) ([_ _] nil))
      (try (sys/binding/set name (rec :original)) ([_ _] nil)))
    (put advice/wrapped-globals name nil)
    true))

(var advice/apply nil)

(defn- install-global-target! [name]
  (when (string? name)
    (def cur (try (sys/binding/get name) ([_ _] nil)))
    (when (and cur (or (function? cur) (cfunction? cur)))
      (def rec (get advice/wrapped-globals name))
      (unless (and rec (= cur (rec :wrapper)))
        (def next-ver (+ 1 (or (when rec (rec :version)) 0)))
        (def orig cur)
        (def wrapper (fn [& call-args] (advice/apply name orig call-args)))
        (put advice/wrapped-globals name
             @{:original orig :wrapper wrapper :version next-ver})
        (sys/binding/set name wrapper)
        wrapper))))

(defn advice/add
  "Attach advice FN named ID to TARGET (`cmd-name`, `global-name`, or `:hook-name`).
   HOW is `:before`, `:after`, or `:around`.
   Optional OPTS: `{:priority 50 :disabled false :doc \"\" :once false}`."
  [target how id func &opt opts]
  (unless (or (= how :before) (= how :after) (= how :around))
    (error (string/format "advice/add: invalid how %v (expected :before, :after, or :around)" how)))
  (unless (or (function? func) (cfunction? func))
    (error "advice/add: func must be callable"))
  (def norm (normalize-target target))
  (def o (or opts {}))
  (def entry @{:target norm
               :how how
               :id id
               :fn func
               :priority (or (get o :priority) 50)
               :disabled (true? (get o :disabled false))
               :doc (string (or (get o :doc) ""))
               :once (true? (get o :once false))
               :order (++ advice/seq)})
  (def list (or (get advice/table norm) @[]))
  (put advice/table norm list)
  (var replaced false)
  (for i 0 (length list)
    (let [cur (list i)]
      (when (and (= (cur :how) how) (= (cur :id) id))
        (put list i entry)
        (set replaced true))))
  (unless replaced
    (array/push list entry))
  (sync-command-advice! norm)
  (when (and advice/installed? (global-target? norm))
    (install-global-target! norm))
  id)

(defn advice/remove
  "Remove advice matching (HOW, ID) from TARGET (pass nil for HOW to match any phase).
   Restores the original global binding when the last advice on a global is removed."
  [target how id]
  (def norm (normalize-target target))
  (if-let [list (get advice/table norm)]
    (let [before-len (length list)
          kept (filter (fn [e]
                         (not (and (= (e :id) id)
                                   (or (nil? how) (= (e :how) how)))))
                       list)
          removed? (< (length kept) before-len)]
      (if (empty? kept)
        (do
          (put advice/table norm nil)
          (when (string? norm) (restore-global-target! norm)))
        (put advice/table norm kept))
      (sync-command-advice! norm)
      removed?)
    false))

(defn advice/enable
  "Enable (`true`) or disable (`false`) advice ID on TARGET."
  [target id enabled?]
  (def norm (normalize-target target))
  (var updated false)
  (when-let [list (get advice/table norm)]
    (def dis? (if enabled? false true))
    (each e list
      (when (= (e :id) id)
        (put e :disabled dis?)
        (set updated true)))
    (sync-command-advice! norm))
  updated)

(defn advice/list
  "Return metadata entries for advice on TARGET, or across all advised targets."
  [&opt target]
  (defn project [e]
    @{:target (e :target)
      :how (e :how)
      :id (e :id)
      :priority (e :priority)
      :disabled (e :disabled)
      :once (e :once)
      :doc (e :doc)})
  (if (not (nil? target))
    (map project (or (get advice/table (normalize-target target)) @[]))
    (let [out @[]]
      (eachp [_ lst] advice/table
        (each e lst (array/push out (project e))))
      (sort out (fn [a b]
                  (if (not= (string (a :target)) (string (b :target)))
                    (< (string (a :target)) (string (b :target)))
                    (< (a :priority) (b :priority)))))
      out)))

(defn- remove-entry-exact! [entry]
  (advice/remove (entry :target) (entry :how) (entry :id)))

(set advice/apply
  (fn [target orig-fn args]
    (def list (get advice/table target))
    (if (or (nil? list) (empty? list))
      (orig-fn ;args)
      (let [limit (max 1 (math/round (or (var/get "advice/max-depth") 32)))
            cur-depth (get advice/call-depth target 0)
            next-depth (+ cur-depth 1)]
        (when (> next-depth limit)
          (def msg (string/format "Advice recursion limit (%d) exceeded for %v" limit target))
          (errors/report msg {:phase :advice-recursion :target target :depth next-depth} nil :advice-recursion)
          (error msg))
        (put advice/call-depth target next-depth)
        (defer (if (<= cur-depth 0)
                 (put advice/call-depth target nil)
                 (put advice/call-depth target cur-depth))
          (def snapshot @[;list])
          (def active (filter |(not (true? ($ :disabled))) snapshot))
          (def befores (sort (filter |(= ($ :how) :before) active)
                             (fn [a b]
                               (if (not= (a :priority) (b :priority))
                                 (< (a :priority) (b :priority))
                                 (< (a :order) (b :order))))))
          (def arounds (sort (filter |(= ($ :how) :around) active)
                             (fn [a b]
                               (if (not= (a :priority) (b :priority))
                                 (< (a :priority) (b :priority))
                                 (< (a :order) (b :order))))))
          (def afters (sort (filter |(= ($ :how) :after) active)
                            (fn [a b]
                              (if (not= (a :priority) (b :priority))
                                (> (a :priority) (b :priority))
                                (> (a :order) (b :order))))))
          (def arg-arr @[;args])
          (def ran-once @[])
          (defer (each e ran-once (remove-entry-exact! e))
            (each e befores
              (when (e :once) (array/push ran-once e))
              ((e :fn) arg-arr))
            (var chain (fn [& call-a] (orig-fn ;call-a)))
            (var i (- (length arounds) 1))
            (while (>= i 0)
              (let [adv (arounds i)
                    inner chain]
                (set chain
                     (fn [& call-a]
                       (when (adv :once) (array/push ran-once adv))
                       ((adv :fn) inner @[;call-a]))))
              (-= i 1))
            (def result (chain ;arg-arr))
            (each e afters
              (when (e :once) (array/push ran-once e))
              ((e :fn) arg-arr result))
            result))))))

(defn advice/install
  "Install wrappers on all currently advised global bindings (idempotent)."
  []
  (set advice/installed? true)
  (eachp [t lst] advice/table
    (when (and (string? t) (not (empty? lst)) (global-target? t))
      (install-global-target! t)))
  true)

(defn advice/uninstall
  "Remove all installed global advice wrappers, restoring original bindings."
  []
  (def names (keys advice/wrapped-globals))
  (each nm names
    (restore-global-target! nm))
  (set advice/installed? false)
  true)

(commands/set-advice-fn advice/apply)
(hooks/set-advice-fn advice/apply)
