# runtime/ui/links.janet — Unified Buffer Link Registry (U1c-lite / M6-T6).
# Ownership: module-local link table keyed by buffer id, cleaned up on :on-buf-close.
# Public API: links/register, links/activate, links/list, links/clear, links/at, links/activate-at-point.

(import core/hooks :prefix "")
(import core/commands :prefix "")
(import core/context :prefix "")
(import core/util :prefix "")
(import workspace/open :prefix "")
(import ui/log :prefix "")

(def- links/by-buffer @{})
(var- link-seq 0)
(def- seen-unknown-targets @{})
(var- logged-no-url-handler false)

(defn- finite-num? [x]
  (and (number? x) (> x math/-inf) (< x math/inf)))

(defn- nonneg-int? [x]
  (and (finite-num? x) (>= x 0) (= x (math/floor x))))

(defn- pos-int? [x]
  (and (nonneg-int? x) (> x 0)))

(defn- valid-owner? [o]
  (cond
    (keyword? o) true
    (symbol? o) (not (empty? (string o)))
    (string? o) (not (empty? o))
    false))

(defn- valid-id? [id]
  (cond
    (string? id) (not (empty? id))
    (keyword? id) true
    (finite-num? id) true
    false))

(defn- find-entry-idx [entries id]
  (find-index |(= ((get $ :spec) :id) id) entries))

(defn links/register
  "Register a navigation link SPEC `[start, end)` on buffer BID. Returns the link id or nil on invalid spec."
  [bid spec]
  (when (and (pos-int? bid)
             (or (table? spec) (struct? spec)))
    (def start (get spec :start))
    (def end (get spec :end))
    (def tgt (get spec :target))
    (def raw-pri (get spec :priority))
    (def pri (if (nil? raw-pri) 0 raw-pri))
    (def raw-owner (get spec :owner))
    (def raw-id (get spec :id))
    (when (and (nonneg-int? start)
               (nonneg-int? end)
               (< start end)
               (or (table? tgt) (struct? tgt))
               (finite-num? pri)
               (or (nil? raw-owner) (valid-owner? raw-owner))
               (or (nil? raw-id) (valid-id? raw-id)))
      (+= link-seq 1)
      (def reg-seq link-seq)
      (def id (if (nil? raw-id) (string "link:" reg-seq) raw-id))
      (def owner (if (nil? raw-owner) :user (keyword raw-owner)))
      (def norm @{})
      (eachp [k v] spec
        (put norm k v))
      (put norm :id id)
      (put norm :start start)
      (put norm :end end)
      (put norm :target tgt)
      (put norm :owner owner)
      (put norm :priority pri)
      (def entries (or (get links/by-buffer bid)
                       (let [arr @[]]
                         (put links/by-buffer bid arr)
                         arr)))
      (when-let [existing-idx (find-entry-idx entries id)]
        (array/remove entries existing-idx))
      (array/push entries @{:seq reg-seq :spec norm})
      id)))

(defn links/list
  "Return an array of registered link specs on buffer BID."
  [bid]
  (if-let [_ (pos-int? bid)
           entries (get links/by-buffer bid)]
    (map |(get $ :spec) entries)
    @[]))

(defn links/clear
  "Clear registered links on buffer BID (all links, or only those owned by OWNER). Returns count cleared."
  [bid &opt owner]
  (if-let [_ (pos-int? bid)
           entries (get links/by-buffer bid)]
    (if (nil? owner)
      (let [cnt (length entries)]
        (put links/by-buffer bid nil)
        cnt)
      (if (valid-owner? owner)
        (let [own-kw (keyword owner)
              kept @[]]
          (var removed 0)
          (each e entries
            (if (= (get (e :spec) :owner) own-kw)
              (+= removed 1)
              (array/push kept e)))
          (if (empty? kept)
            (put links/by-buffer bid nil)
            (put links/by-buffer bid kept))
          removed)
        0))
    0))

(defn- better-candidate? [cand best]
  (if (nil? best)
    true
    (let [cs (cand :spec)
          bs (best :spec)
          cp (cs :priority)
          bp (bs :priority)]
      (cond
        (> cp bp) true
        (< cp bp) false
        :else
        (let [cspan (- (cs :end) (cs :start))
              bspan (- (bs :end) (bs :start))]
          (cond
            (< cspan bspan) true
            (> cspan bspan) false
            (> (cand :seq) (best :seq))))))))

(defn links/at
  "Return the highest-priority link spec covering byte OFFSET in buffer BID, or nil."
  [bid offset]
  (when (and (pos-int? bid)
             (finite-num? offset)
             (>= offset 0))
    (when-let [entries (get links/by-buffer bid)]
      (var best nil)
      (each e entries
        (def s (e :spec))
        (when (and (<= (s :start) offset) (< offset (s :end)))
          (when (better-candidate? e best)
            (set best e))))
      (when best (best :spec)))))

(defn- log-unknown-target-once [tgt]
  (def ks (sort (map string (keys tgt))))
  (def sig (if (empty? ks) "empty" (string/join ks ",")))
  (unless (get seen-unknown-targets sig)
    (put seen-unknown-targets sig true)
    (log/warn (string "links/activate: unknown link target type (" sig ")"))))

(defn- focus-or-switch-buffer [target-bid]
  (var found-fid nil)
  (var found-pid nil)
  (each fid (try (frame/window/list) ([_ _] @[]))
    (each pid (try (frame/layout/panes fid) ([_ _] @[]))
      (when (and (nil? found-pid)
                 (= (try (pane/buffer/get pid) ([_ _] nil)) target-bid))
        (set found-fid fid)
        (set found-pid pid))))
  (if (and found-fid found-pid)
    (do
      (frame/window/focus found-fid)
      (pane/focus/id found-pid)
      true)
    (if-let [fid (try (frame/window/current) ([_ _] nil))
             pid (try (frame/focus/pane fid) ([_ _] nil))]
      (do
        (pane/buffer/set pid target-bid)
        true)
      false)))

(defn links/activate
  "Activate registered link ID on buffer BID. Returns boolean success."
  [bid id]
  (if-let [_ (and (pos-int? bid) (not (nil? id)))
           entries (get links/by-buffer bid)
           idx (find-entry-idx entries id)]
    (do
      (def spec ((entries idx) :spec))
      (def tgt (spec :target))
      (cond
        (has-key? tgt :command)
        (let [cname (get tgt :command)
              k (when (or (string? cname) (symbol? cname) (keyword? cname))
                  (string cname))
              raw-args (get tgt :args)]
          (if (and k (not (empty? k))
                   (get commands/registry k)
                   (or (nil? raw-args) (indexed? raw-args)))
            (let [args (if raw-args raw-args @[])]
              (try
                (do (commands/run k ;args) true)
                ([err]
                 (log/error (string "links/activate command error (" k "): " err))
                 false)))
            false))

        (has-key? tgt :buffer)
        (let [target-bid (get tgt :buffer)
              page (get tgt :page)
              offset (get tgt :offset)]
          (if (and (pos-int? target-bid) (util/buf-alive? target-bid))
            (do
              (focus-or-switch-buffer target-bid)
              (cond
                (finite-num? page)
                (try
                  (if (finite-num? offset)
                    (doc/navigation/goto target-bid page offset)
                    (doc/navigation/goto target-bid page))
                  ([_ _] nil))

                (and (finite-num? offset)
                     (= (try (buf/state/type target-bid) ([_ _] nil)) :text))
                (try (text/scroll/to target-bid offset) ([_ _] nil)))
              true)
            false))

        (has-key? tgt :url)
        (let [url (get tgt :url)]
          (if (and (string? url) (not (empty? url)))
            (let [has-handler? (not (nil? (get open/handlers :url)))]
              (try
                (let [res (open/resolve url @{:kind :url})]
                  (if (or has-handler? (not (nil? res)))
                    true
                    (do
                      (unless logged-no-url-handler
                        (set logged-no-url-handler true)
                        (log/warn (string "links/activate: no :url handler registered for open/resolve (" url ")")))
                      false)))
                ([err]
                 (log/error (string "links/activate url error: " err))
                 false)))
            false))

        (has-key? tgt :function)
        (let [f (get tgt :function)]
          (if (or (function? f) (cfunction? f))
            (try
              (do (f spec) true)
              ([err]
               (log/error (string "links/activate function error: " err))
               false))
            false))

        :else
        (do
          (log-unknown-target-once tgt)
          false)))
    false))

(defn links/activate-at-point
  "Activate the registered link at point in optional BID (or current buffer). Returns boolean."
  [&opt bid]
  (let [target-bid (or bid (context/buffer) (try (buf/focus/current) ([_ _] nil)))]
    (if-not (and (pos-int? target-bid) (util/buf-alive? target-bid))
      false
      (let [btype (try (buf/state/type target-bid) ([_ _] nil))
            offset (if (or (= btype :list) (= btype :grid))
                     (try (list/selection/current target-bid) ([_ _] nil))
                     0)]
        (if-let [_ (nonneg-int? offset)
                 spec (links/at target-bid offset)]
          (links/activate target-bid (spec :id))
          false)))))

(hook/add :on-buf-close :links-clear-buffer
  (fn [bid] (links/clear bid))
  {:priority 50})
