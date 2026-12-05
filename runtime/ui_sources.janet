# runtime/ui_sources.janet — Retained Data Sources (Static, Dir, Custom)

(import errors :prefix "")
(import scope :prefix "")

(def ui/source/max-window-size 200)

(def- source-seq @[0])
(def- sources @{})
(def- source-owners @{})
(def- sub-seq @[0])

(defn- alloc-id [cell]
  (let [v (+ (first cell) 1)]
    (put cell 0 v)
    v))

(defn- path-ext [name]
  (var dot nil)
  (for i 0 (length name)
    (when (= (name i) (chr "."))
      (set dot i)))
  (when (and dot (> dot 0) (< (+ dot 1) (length name)))
    (string/ascii-upper (string/slice name (+ dot 1)))))

(defn- join-dir-path [dir name]
  (cond
    (= dir "/") (string "/" name)
    (string/has-suffix? "/" dir) (string dir name)
    (string dir "/" name)))

(defn- normalize-item [spec raw idx]
  (cond
    (or (string? raw) (symbol? raw) (keyword? raw))
    (let [t (string raw)]
      @{:id t
        :title t
        :subtitle ""
        :hint ""
        :badges @[]
        :image nil
        :meta @{}
        :group-header false
        :group false
        :selected? false
        :disabled? false
        :raw raw})

    (or (table? raw) (struct? raw))
    (let [title (string (or (get raw :title)
                            (get raw :name)
                            (get raw :snippet)
                            (get raw :label)
                            ""))
          sub (string (or (get raw :subtitle)
                          (get raw :sub)
                          (get raw :desc)
                          ""))
          raw-meta (get raw :meta)
          hint (cond
                 (string? (get raw :hint)) (get raw :hint)
                 (string? raw-meta) raw-meta
                 (string? (get raw :key)) (get raw :key)
                 "")
          meta (if (or (table? raw-meta) (struct? raw-meta)) raw-meta @{})
          raw-badges (get raw :badges)
          badges (if (indexed? raw-badges)
                   (map string raw-badges)
                   @[])
          id-fn (get spec :identity)
          id (cond
               (function? id-fn) (let [res (errors/guard {:phase :ui-source-id} id-fn raw)]
                                   (if (res :ok) (or (res :value) idx) idx))
               (not (nil? (get raw :id))) (get raw :id)
               (not (empty? title)) title
               idx)]
      @{:id id
        :title title
        :subtitle sub
        :hint hint
        :badges badges
        :image (or (get raw :image) (get raw :thumb))
        :meta meta
        :group-header (not (or (nil? (get raw :group-header)) (false? (get raw :group-header))))
        :group (not (or (nil? (get raw :group)) (false? (get raw :group))))
        :selected? (not (or (nil? (get raw :selected?)) (false? (get raw :selected?))))
        :disabled? (not (or (nil? (get raw :disabled?)) (false? (get raw :disabled?))))
        :raw raw})

    @{:id idx
      :title (if (nil? raw) "" (string raw))
      :subtitle ""
      :hint ""
      :badges @[]
      :image nil
      :meta @{}
      :group-header false
      :group false
      :selected? false
      :disabled? false
      :raw raw}))

(defn- apply-filter-sort [items spec]
  (let [filt (get spec :filter)
        cmp (get spec :sort)
        filtered (if (function? filt)
                   (filter (fn [it]
                             (let [res (errors/guard {:phase :ui-source-filter} filt it)]
                               (and (res :ok) (not (or (nil? (res :value)) (false? (res :value)))))))
                           items)
                   items)]
    (if (function? cmp)
      (sorted filtered cmp)
      filtered)))

(defn- build-static-items [spec]
  (let [raw-items (or (get spec :items) @[])
        norm @[]]
    (for i 0 (length raw-items)
      (array/push norm (normalize-item spec (raw-items i) i)))
    (apply-filter-sort norm spec)))

(defn- default-dir-sort [a b]
  (let [da (get-in a [:meta :dir?] false)
        db (get-in b [:meta :dir?] false)]
    (cond
      (and da (not db)) true
      (and (not da) db) false
      (< (string/ascii-lower (a :title))
         (string/ascii-lower (b :title))))))

(defn- build-dir-items [spec]
  (let [dir (or (get spec :path) ".")
        show-hidden? (not (or (nil? (get spec :show-hidden?)) (false? (get spec :show-hidden?))))
        names (or (try (os/dir dir) ([_ _] @[])) @[])
        norm @[]]
    (each name names
      (when (or show-hidden? (not (string/has-prefix? "." name)))
        (let [full (join-dir-path dir name)
              st (or (try (os/stat full) ([_ _] nil)) @{})
              mode (get st :mode :unknown)
              dir? (= mode :directory)
              size (or (get st :size) 0)
              ext (when (not dir?) (path-ext name))
              badges (cond
                       dir? @["DIR"]
                       ext @[ext]
                       @[])
              title (if dir? (string name "/") name)
              raw @{:id full
                    :title title
                    :subtitle full
                    :badges badges
                    :meta @{:path full :name name :mode mode :size size :dir? dir?}}]
          (array/push norm (normalize-item spec raw (length norm))))))
    (let [cmp (or (get spec :sort) default-dir-sort)
          eff-spec (table/clone spec)]
      (put eff-spec :sort cmp)
      (apply-filter-sort norm eff-spec))))

(defn- notify-subscribers! [src]
  (when-let [subs (get src :subs)]
    (eachp [_sub cb] (table/clone subs)
      (when (function? cb)
        (errors/guard {:phase :ui-source-change :source (src :id)} cb (src :id))))))

(defn ui/source/destroy!
  "Destroy source SRC, cancelling any custom subscription and unregistering it from its scope."
  [src]
  (if-let [entry (get sources src)]
    (do
      (put sources src nil)
      (when-let [owner (get source-owners src)]
        (put source-owners src nil)
        (scope/unregister owner src))
      (when-let [unsub (get entry :custom-unsub)]
        (put entry :custom-unsub nil)
        (when (function? unsub)
          (errors/guard {:phase :ui-source-unsub :source src} unsub)))
      true)
    false))

(defn ui/source/alive?
  "Return true when source SRC is still registered."
  [src]
  (not (nil? (get sources src))))

(defn ui/source/refresh
  "Rebuild/refresh source SRC and notify change subscribers."
  [src]
  (if-let [entry (get sources src)]
    (let [spec (entry :spec)
          kind (entry :kind)]
      (case kind
        :static (put entry :data (build-static-items spec))
        :dir (put entry :data (build-dir-items spec))
        :custom (when-let [rf (get spec :refresh)]
                  (errors/guard {:phase :ui-source-refresh :source src} rf))
        (error (string "ui/source/refresh: unknown kind " kind)))
      (notify-subscribers! entry)
      true)
    false))

(defn ui/source/new
  "Create a retained UI data source from SPEC (:kind `:static` | `:dir` | `:custom`). Returns source-id."
  [spec]
  (unless (or (table? spec) (struct? spec))
    (error "ui/source/new: spec must be a table or struct"))
  (let [id (alloc-id source-seq)
        s (table/clone spec)
        kind (keyword (or (get s :kind) :static))
        _ (unless (or (= kind :static) (= kind :dir) (= kind :custom))
            (error (string "ui/source/new: unsupported source kind :" kind)))
        entry @{:id id
                :kind kind
                :spec s
                :data @[]
                :subs @{}
                :custom-unsub nil}
        fid (or (get s :frame) (frame/window/current))
        owner (or (get s :owner)
                  (if (and (number? fid) (scope/alive? fid)) fid :global))]
    (put sources id entry)
    (put source-owners id owner)
    (scope/register owner :ui-source id ui/source/destroy!)
    (case kind
      :static (put entry :data (build-static-items s))
      :dir (put entry :data (build-dir-items s))
      :custom (when-let [sub-fn (get s :subscribe)]
                (let [res (errors/guard {:phase :ui-source-subscribe :source id}
                            sub-fn (fn [& _] (ui/source/refresh id)))]
                  (when (and (res :ok) (function? (res :value)))
                    (put entry :custom-unsub (res :value))))))
    id))

(defn ui/source/set!
  "Update fields in PATCH (:items, :path, :filter, :sort, :show-hidden?) on source SRC and refresh."
  [src patch]
  (if-let [entry (get sources src)]
    (do
      (when (or (table? patch) (struct? patch))
        (eachp [k v] patch
          (put (entry :spec) k v)))
      (ui/source/refresh src))
    false))

(defn ui/source/count
  "Return the total item count of source SRC."
  [src]
  (if-let [entry (get sources src)]
    (case (entry :kind)
      :custom (if-let [cnt-fn (get-in entry [:spec :count])]
                (let [res (errors/guard {:phase :ui-source-count :source src} cnt-fn)]
                  (if (and (res :ok) (number? (res :value)))
                    (max 0 (math/floor (res :value)))
                    0))
                0)
      (length (entry :data)))
    0))

(defn ui/source/get
  "Return the normalized item at index I of source SRC, or nil."
  [src i]
  (if-let [entry (get sources src)]
    (let [spec (entry :spec)
          idx (math/floor i)]
      (case (entry :kind)
        :custom (cond
                  (function? (get spec :get))
                  (let [res (errors/guard {:phase :ui-source-get :source src :index idx}
                              (get spec :get) idx)]
                    (when (and (res :ok) (not (nil? (res :value))))
                      (normalize-item spec (res :value) idx)))

                  (function? (get spec :window))
                  (let [res (errors/guard {:phase :ui-source-window :source src :start idx :end (+ idx 1)}
                              (get spec :window) idx (+ idx 1))]
                    (when (and (res :ok) (indexed? (res :value)) (> (length (res :value)) 0))
                      (normalize-item spec ((res :value) 0) idx)))

                  nil)
        (let [data (entry :data)]
          (when (and (>= idx 0) (< idx (length data)))
            (data idx)))))
    nil))

(defn ui/source/window
  "Return a bounded array of normalized items for [START, END) (capped at `ui/source/max-window-size`)."
  [src start end]
  (if-let [entry (get sources src)]
    (let [total (ui/source/count src)
          s (max 0 (min total (math/floor start)))
          e-raw (max s (min total (math/floor end)))
          e (min e-raw (+ s ui/source/max-window-size))
          out @[]
          spec (entry :spec)]
      (when (= s e) (break out))
      (case (entry :kind)
        :custom
        (cond
          (function? (get spec :window))
          (let [res (errors/guard {:phase :ui-source-window :source src :start s :end e}
                      (get spec :window) s e)]
            (when (and (res :ok) (indexed? (res :value)))
              (let [arr (res :value)
                    lim (min (- e s) (length arr))]
                (for k 0 lim
                  (array/push out (normalize-item spec (arr k) (+ s k)))))))

          (function? (get spec :get))
          (for idx s e
            (let [res (errors/guard {:phase :ui-source-get :source src :index idx}
                        (get spec :get) idx)]
              (when (and (res :ok) (not (nil? (res :value))))
                (array/push out (normalize-item spec (res :value) idx))))))

        (let [data (entry :data)]
          (for idx s e
            (array/push out (data idx)))))
      out)
    @[]))

(defn ui/source/on-change
  "Subscribe callback FN `(fn [src-id] ...)` to changes on source SRC. Returns subscription token."
  [src fn]
  (unless (function? fn) (error "ui/source/on-change: callback must be a function"))
  (if-let [entry (get sources src)]
    (let [sid (alloc-id sub-seq)]
      (put (entry :subs) sid fn)
      sid)
    (error (string "ui/source/on-change: unknown source " src))))

(defn ui/source/off-change
  "Unsubscribe subscription token SUB from source SRC."
  [src sub]
  (if-let [entry (get sources src)]
    (do
      (put (entry :subs) sub nil)
      true)
    false))
