# runtime/ui/sources.janet — Retained Data Sources (Static, Dir, Custom)

(import core/errors :prefix "")
(import core/scope :prefix "")
(import core/util :prefix "")
(import core/config :prefix "")
(import plugins/calibre :prefix "")
(import plugins/image_viewer :prefix "")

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

(defn- human-size [nbytes]
  (var v (max 0 (or nbytes 0)))
  (cond
    (< v 1024) (string (math/round v) " B")
    :else (do
            (set v (/ v 1024))
            (if (< v 1024)
              (string/format "%.1f KB" v)
              (do
                (set v (/ v 1024))
                (if (< v 1024)
                  (string/format "%.1f MB" v)
                  (string/format "%.1f GB" (/ v 1024))))))))

(defn- exts-set [exts]
  (cond
    (nil? exts) nil
    (or (table? exts) (struct? exts))
    (let [s @{}]
      (eachp [k v] exts
        (when v
          (put s (string/triml (string/ascii-lower (string k)) ".") true)))
      s)
    (indexed? exts)
    (let [s @{}]
      (each e exts
        (let [n (string/triml (string/ascii-lower (string e)) ".")]
          (when (not (empty? n)) (put s n true))))
      s)
    nil))

(defn- apply-item-map [spec raw]
  (if-let [mfn (get spec :map)]
    (let [res (errors/guard {:phase :ui-source-map} mfn raw)]
      (if (and (res :ok) (not (nil? (res :value))))
        (res :value)
        raw))
    raw))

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
        :progress 0.0
        :meta @{}
        :group-header false
        :group false
        :selected? false
        :disabled? false
        :indent 0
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
                          (get raw :author)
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
          raw-img (or (get raw :image)
                      (get raw :thumb)
                      (get raw :thumb-path)
                      (get raw :cover))
          img (if (and (string? raw-img) (empty? raw-img)) nil raw-img)
          prog (if (number? (get raw :progress))
                 (max 0.0 (min 1.0 (get raw :progress)))
                 0.0)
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
        :image img
        :progress prog
        :meta meta
        :group-header (not (or (nil? (get raw :group-header)) (false? (get raw :group-header))))
        :group (not (or (nil? (get raw :group)) (false? (get raw :group))))
        :selected? (not (or (nil? (get raw :selected?)) (false? (get raw :selected?))))
        :disabled? (not (or (nil? (get raw :disabled?)) (false? (get raw :disabled?))))
        :indent (if (number? (get raw :indent))
                  (max 0 (min 256 (math/round (get raw :indent))))
                  0)
        :raw raw})

    @{:id idx
      :title (if (nil? raw) "" (string raw))
      :subtitle ""
      :hint ""
      :badges @[]
      :image nil
      :progress 0.0
      :meta @{}
      :group-header false
      :group false
      :selected? false
      :disabled? false
      :indent 0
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

(defn- dir-mtime-sort [a b]
  (let [ma (get-in a [:meta :mtime] 0)
        mb (get-in b [:meta :mtime] 0)]
    (if (not= ma mb) (> ma mb) (default-dir-sort a b))))

(defn- dir-size-sort [a b]
  (let [sa (get-in a [:meta :size] 0)
        sb (get-in b [:meta :size] 0)]
    (if (not= sa sb) (> sa sb) (default-dir-sort a b))))

(defn- build-dir-items [spec]
  (let [dir (util/expand-home (string (or (get spec :path) ".")))
        show-hidden? (not (or (nil? (get spec :show-hidden?)) (false? (get spec :show-hidden?))))
        allow-exts (exts-set (get spec :extensions))
        names (or (try (os/dir dir) ([_ _] @[])) @[])
        norm @[]]
    (each name names
      (when (or show-hidden? (not (string/has-prefix? "." name)))
        (let [full (join-dir-path dir name)
              st (or (try (os/stat full) ([_ _] nil)) @{})
              mode (get st :mode :unknown)
              dir? (= mode :directory)
              size (or (get st :size) 0)
              mtime (or (get st :modified) 0)
              ext (when (not dir?) (path-ext name))
              ext-lo (if ext (string/ascii-lower ext) "")
              include? (or (nil? allow-exts)
                           (and (= mode :file) (not (empty? ext-lo)) (get allow-exts ext-lo)))]
          (when include?
            (let [badges (cond
                           dir? @["DIR"]
                           ext @[ext]
                           @[])
                  title (if dir? (string name "/") name)
                  raw @{:id full
                        :path full
                        :name name
                        :ext ext-lo
                        :size size
                        :mtime mtime
                        :dir? dir?
                        :mode mode
                        :title title
                        :subtitle full
                        :badges badges
                        :meta @{:path full :name name :ext ext-lo :mode mode :size size :mtime mtime :dir? dir?}}]
              (array/push norm (normalize-item spec (apply-item-map spec raw) (length norm))))))))
    (let [sort-by (keyword (or (get spec :sort-by) :name))
          cmp (or (get spec :sort)
                  (case sort-by
                    :mtime dir-mtime-sort
                    :size dir-size-sort
                    default-dir-sort))
          eff-spec (table/clone spec)]
      (put eff-spec :sort cmp)
      (apply-filter-sort norm eff-spec))))

(defn- build-calibre-items [spec]
  (let [raw-dir (or (get spec :path) (get-opt :library/path "") "")
        dir (string/trim (string raw-dir))]
    (if (empty? dir)
      @[]
      (do
        (var books @[])
        (calibre/load-library dir
          (fn [loaded err]
            (when (and (not err) (indexed? loaded))
              (set books loaded))))
        (let [norm @[]]
          (for i 0 (length books)
            (let [b (books i)
                  path (or (get b :path) "")
                  author (or (get b :author) "")
                  fmt (string/ascii-lower (string (or (get b :format) "")))
                  series (string/trim (or (get b :series) ""))
                  sidx (get b :series-index)
                  raw-cov (get b :thumb-path)
                  cov (when (and (string? raw-cov) (not (empty? raw-cov))
                                 (= :file (get (or (os/stat raw-cov) {}) :mode)))
                        raw-cov)
                  hint (if (empty? series)
                         ""
                         (if (number? sidx)
                           (string series " #" sidx)
                           series))
                  badges (if (empty? fmt) @[] @[(string/ascii-upper fmt)])
                  raw @{:id (if (empty? path) i path)
                        :kind :document
                        :path path
                        :calibre-id (get b :calibre-id)
                        :title (let [t (or (get b :title) "")] (if (empty? t) path t))
                        :subtitle author
                        :author author
                        :cover cov
                        :image cov
                        :badges badges
                        :hint hint
                        :series series
                        :series-index sidx
                        :format fmt
                        :tags (or (get b :tags) "")
                        :meta @{:kind :document
                                :path path
                                :calibre-id (get b :calibre-id)
                                :author author
                                :series series
                                :series-index sidx
                                :format fmt
                                :tags (or (get b :tags) "")
                                :cover cov}}]
              (array/push norm (normalize-item spec (apply-item-map spec raw) i))))
          (apply-filter-sort norm spec))))))

(defn- build-sql-items [spec]
  (let [sql (or (get spec :sql) "")
        params (get spec :params)]
    (if (empty? sql)
      @[]
      (let [res (errors/guard {:phase :ui-source-sql}
                  (fn []
                    (if (indexed? params)
                      (db/sql/query sql params)
                      (db/sql/query sql))))
            rows (if (and (res :ok) (indexed? (res :value))) (res :value) @[])
            norm @[]]
        (for i 0 (length rows)
          (array/push norm (normalize-item spec (apply-item-map spec (rows i)) i)))
        (apply-filter-sort norm spec)))))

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
        :calibre (put entry :data (build-calibre-items spec))
        :sql (put entry :data (build-sql-items spec))
        :custom (when-let [rf (get spec :refresh)]
                  (errors/guard {:phase :ui-source-refresh :source src} rf))
        (error (string "ui/source/refresh: unknown kind " kind)))
      (notify-subscribers! entry)
      true)
    false))

(defn ui/source/new
  "Create a retained UI data source from SPEC (:kind `:static` | `:dir` | `:calibre` | `:sql` | `:custom`). Returns source-id."
  [spec]
  (unless (or (table? spec) (struct? spec))
    (error "ui/source/new: spec must be a table or struct"))
  (let [id (alloc-id source-seq)
        s (table/clone spec)
        kind (keyword (or (get s :kind) :static))
        _ (unless (or (= kind :static) (= kind :dir) (= kind :calibre) (= kind :sql) (= kind :custom))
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
      :calibre (put entry :data (build-calibre-items s))
      :sql (put entry :data (build-sql-items s))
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

(defn ui/source/image-dir
  "Create a `:dir` source filtered to image files under PATH, enriched with `img/info` dimensions."
  [path &opt opts]
  (let [o (or opts @{})
        exts (or (get o :extensions) (keys image-viewer/extensions))
        dim-cache @{}
        spec @{:kind :dir
               :frame (get o :frame)
               :owner (get o :owner)
               :path path
               :show-hidden? (get o :show-hidden? false)
               :extensions exts
               :sort-by (or (get o :sort-by) :name)
               :sort (get o :sort)
               :filter (get o :filter)
               :map (fn [raw]
                      (let [full (get raw :path "")
                            mtime (or (get raw :mtime) 0)
                            sz (or (get raw :size) 0)
                            sz-str (human-size sz)
                            ck (string full "#" mtime)
                            info (if (has-key? dim-cache ck)
                                   (get dim-cache ck)
                                   (let [i (or (try (img/info full) ([_ _] nil)) false)]
                                     (put dim-cache ck i)
                                     i))
                            dims (when (and (or (table? info) (struct? info))
                                            (number? (get info :w))
                                            (number? (get info :h)))
                                   (string (info :w) "×" (info :h)))
                            out (table/clone raw)]
                        (put out :kind :image)
                        (put out :image full)
                        (put out :w (when dims (info :w)))
                        (put out :h (when dims (info :h)))
                        (put out :subtitle (if dims (string dims " · " sz-str) sz-str))
                        (put out :hint (or dims sz-str))
                        (when-let [m (get out :meta)]
                          (put m :kind :image)
                          (put m :w (when dims (info :w)))
                          (put m :h (when dims (info :h))))
                        out))}]
    (ui/source/new spec)))

(defn ui/source/calibre
  "Create a `:calibre` source reading metadata.db from PATH (default `:library/path`)."
  [&opt path opts]
  (let [o (or opts @{})
        dir (or path (get-opt :library/path "") "")
        spec @{:kind :calibre
               :frame (get o :frame)
               :owner (get o :owner)
               :path dir
               :filter (get o :filter)
               :sort (get o :sort)
               :map (get o :map)
               :identity (get o :identity)}]
    (ui/source/new spec)))
