# runtime/workspace/buffer.janet — Buffer Close Policy & Per-Pane MRU Tracking
# Ownership: global buffer close policy (`buffer/close-policy`) and MRU lists.
# Public API: buffer/close-policy, buffer/default-close-policy,
#             buffer/mru, buffer/pane-mru, buf/replacement.

(import core/hooks :prefix "")
(import core/config :prefix "")
(import core/util :prefix "")
(import workspace/library :prefix "")

(var buffer/mru @[])
(var buffer/pane-mru @{})
(var- buffer/in-compat-replacement false)

(defn- promote-mru! [arr bid]
  (when (number? bid)
    (var idx nil)
    (for i 0 (length arr)
      (when (= (arr i) bid)
        (set idx i)
        (break)))
    (when idx (array/remove arr idx))
    (array/insert arr 0 bid)
    (when (> (length arr) 256)
      (array/remove arr 256 (- (length arr) 256)))))

(defn- remove-mru! [arr bid]
  (var i (- (length arr) 1))
  (while (>= i 0)
    (when (= (arr i) bid)
      (array/remove arr i))
    (-- i)))

(hook/add :on-buffer-attach :buffer-mru-attach
  (fn [bid pid]
    (promote-mru! buffer/mru bid)
    (when (number? pid)
      (let [lst (or (get buffer/pane-mru pid) @[])]
        (put buffer/pane-mru pid lst)
        (promote-mru! lst bid))))
  {:priority 10})

(hook/add :on-buf-switch :buffer-mru-switch
  (fn [bid]
    (promote-mru! buffer/mru bid)
    (try
      (when-let [fid (frame/window/current)
                 pid (frame/focus/pane fid)]
        (when (= (try (pane/buffer/get pid) ([_ _] nil)) bid)
          (let [lst (or (get buffer/pane-mru pid) @[])]
            (put buffer/pane-mru pid lst)
            (promote-mru! lst bid))))
      ([_ _] nil)))
  {:priority 10})

(hook/add :on-buf-close :buffer-mru-close
  (fn [bid]
    (remove-mru! buffer/mru bid)
    (eachp [_ lst] buffer/pane-mru
      (remove-mru! lst bid)))
  {:priority 90})

(hook/add :on-pane-close :buffer-pane-mru-close
  (fn [pid]
    (put buffer/pane-mru pid nil))
  {:priority 90})

(defn- displayed-panes [bid]
  (def panes @[])
  (each fid (try (frame/window/list) ([_ _] @[]))
    (each pid (try (frame/layout/panes fid) ([_ _] @[]))
      (when (= (try (pane/buffer/get pid) ([_ _] nil)) bid)
        (array/push panes pid))))
  panes)

(defn- candidate-ok? [cand closing-bid]
  (and (number? cand)
       (not= cand closing-bid)
       (util/buf-alive? cand)
       (not (try (buf/state/internal? cand) ([_ _] false)))
       (not= (try (buf/state/title cand) ([_ _] "")) "scratch")))

(var buffer/default-close-policy nil)

(defn- default-buf-replacement [bid]
  (if buffer/in-compat-replacement
    nil
    (do
      (set buffer/in-compat-replacement true)
      (defer (set buffer/in-compat-replacement false)
        (def policy (or (try (sys/binding/get "buffer/close-policy") ([_ _] nil))
                        buffer/default-close-policy))
        (def res (when (or (function? policy) (cfunction? policy))
                   (policy bid :user)))
        (when (and (or (table? res) (struct? res))
                   (= (get res :action) :replace))
          (get res :replacement))))))

(set buffer/default-close-policy
  (fn [bid _reason]
    (let [panes (displayed-panes bid)]
      (if (empty? panes)
        @{:action :close}
        (do
          # Preserve compatibility for user/test overrides bound dynamically to `buf/replacement`.
          (def br (when (not buffer/in-compat-replacement)
                    (try (sys/binding/get "buf/replacement") ([_ _] nil))))
          (if-let [compat-rep
                   (when (and (or (function? br) (cfunction? br))
                              (not= br default-buf-replacement))
                     (set buffer/in-compat-replacement true)
                     (defer (set buffer/in-compat-replacement false)
                       (def rep (br bid))
                       (when (and (number? rep) (not= rep bid) (util/buf-alive? rep))
                         rep)))]
            @{:action :replace :replacement compat-rep}
            (do
              (var chosen nil)
              (each pid panes
                (when (nil? chosen)
                  (each cand (or (get buffer/pane-mru pid) @[])
                    (when (candidate-ok? cand bid)
                      (set chosen cand)
                      (break)))))
              (unless chosen
                (each cand buffer/mru
                  (when (candidate-ok? cand bid)
                    (set chosen cand)
                    (break))))
              (unless chosen
                (each cand (try (buf/lifecycle/list) ([_ _] @[]))
                  (when (candidate-ok? cand bid)
                    (set chosen cand)
                    (break))))
              (if chosen
                @{:action :replace :replacement chosen}
                (if (true? (get-opt :ui/close/keep-empty false))
                  @{:action :close}
                  (let [last-fn (or (try (sys/binding/get "buf/on-last-closed") ([_ _] nil))
                                    buf/on-last-closed)
                        last-rep (try
                                   (when (or (function? last-fn) (cfunction? last-fn))
                                     (last-fn bid))
                                   ([_ _] nil))]
                    (if (and (number? last-rep)
                             (not= last-rep bid)
                             (util/buf-alive? last-rep))
                      @{:action :replace :replacement last-rep}
                      @{:action :close})))))))))))

(defn buffer/close-policy
  "Decide what happens when closing BID with REASON (:user | :quit | :replace | :error).
   Returns `{:action :replace :replacement bid} | {:action :close} | {:action :hide} | {:action :cancel}`."
  [bid &opt reason]
  (buffer/default-close-policy bid (or reason :user)))

(def buf/replacement
  "Compatibility wrapper delegating to `buffer/close-policy`."
  default-buf-replacement)
