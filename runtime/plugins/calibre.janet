# runtime/plugins/calibre.janet — Series-Grouped Calibre Library Grid Plugin

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")
(import completion :prefix "")


# ---------- metadata.db ingestion (Janet orchestration, SQLite primitives) ----------

(defn- calibre/expand-dir [raw]
  (def p (string/trim (string (or raw ""))))
  (if (empty? p)
    ""
    (if (string/has-prefix? "~/" p)
      (string (or (os/getenv "HOME") "") (string/slice p 1))
      p)))

(defn- calibre/resolve-dir [raw]
  (def p (calibre/expand-dir raw))
  (if (= :directory (get (or (os/stat p) {}) :mode))
    p
    (do
      (var cur (if (string/has-prefix? "/" p) "/" (os/getenv "PWD" ".")))
      (each seg (filter |(not (or (empty? $) (= $ ".") (= $ "/"))) (string/split "/" p))
        (def exact (string (string/trimr cur "/") "/" seg))
        (if (= :directory (get (or (os/stat exact) {}) :mode))
          (set cur exact)
          (each entry (os/dir cur)
            (def cand (string (string/trimr cur "/") "/" entry))
            (when (and (= (string/ascii-lower entry) (string/ascii-lower seg))
                       (= :directory (get (or (os/stat cand) {}) :mode)))
              (set cur cand)))))
      cur)))

(defn- calibre/format-priority [fmt]
  (case (string/ascii-lower (string fmt))
    "epub" 3
    "pdf" 2
    "cbz" 1
    0))

(defn- calibre/book-path [dir rel name fmt]
  (def base (string (string/trimr dir "/") "/" (string/trimr (string rel) "/") "/"))
  (def lower (string base name "." (string/ascii-lower (string fmt))))
  (def upper (string base name "." (string fmt)))
  (cond
    (= :file (get (or (os/stat lower) {}) :mode)) lower
    (= :file (get (or (os/stat upper) {}) :mode)) upper
    true lower))

(defn- calibre/ingest [dbpath dir]
  (db/sql/exec "ATTACH DATABASE ?1 AS calibre" @[dbpath])
  (defer (try (db/sql/exec "DETACH DATABASE calibre") ([_ _] nil))
    (do
      (def has-series?
        (try
          (not (nil? (find |(= (string/ascii-lower (string (get $ :name ""))) "series_index")
                             (db/sql/query "PRAGMA calibre.table_info(books);"))))
          ([_ _] true)))
      (def rows
        (db/sql/query
          (string
            "SELECT b.id, b.title, b.path, b.has_cover, "
            (if has-series? "COALESCE(b.series_index, 1.0) AS series_index" "1.0 AS series_index") ", "
            "COALESCE((SELECT GROUP_CONCAT(a.name, ', ') FROM calibre.books_authors_link bal "
            "JOIN calibre.authors a ON a.id = bal.author WHERE bal.book = b.id), '') AS author, "
            "COALESCE((SELECT s.name FROM calibre.books_series_link bsl JOIN calibre.series s "
            "ON s.id = bsl.series WHERE bsl.book = b.id LIMIT 1), '') AS series, "
            "(SELECT bsl.series FROM calibre.books_series_link bsl WHERE bsl.book = b.id LIMIT 1) AS series_id, "
            "COALESCE((SELECT GROUP_CONCAT(t.name, ', ') FROM calibre.books_tags_link btl "
            "JOIN calibre.tags t ON t.id = btl.tag WHERE btl.book = b.id), '') AS tags, "
            "d.format, d.name "
            "FROM calibre.books b JOIN calibre.data d ON d.book = b.id "
            "WHERE UPPER(d.format) IN ('EPUB','PDF','CBZ') "
            "ORDER BY b.last_modified DESC, b.id DESC;")))
      (def seen @{})
      (def books @[])
      (each r rows
        (def cid (math/round (or (get r :id) 0)))
        (def fmt (string/ascii-lower (string (or (get r :format) ""))))
        (def prio (calibre/format-priority fmt))
        (def path (calibre/book-path dir (get r :path "") (string (or (get r :name) "")) (get r :format "")))
        (def cover (string (string/trimr dir "/") "/" (string/trimr (string (get r :path "")) "/") "/cover.jpg"))
        (def thumb (if (and (pos? (or (get r :has_cover) 0))
                            (= :file (get (or (os/stat cover) {}) :mode))) cover ""))
        (if-let [idx (get seen cid)]
          (when (> prio (get (books idx) :_prio 0))
            (put (books idx) :path path)
            (put (books idx) :format fmt)
            (put (books idx) :thumb-path thumb)
            (put (books idx) :_prio prio))
          (do
            (put seen cid (length books))
            (array/push books
              @{:id path
                :calibre-id cid
                :title (string (or (get r :title) ""))
                :author (string (or (get r :author) ""))
                :series (string (or (get r :series) ""))
                :series-index (when (and (get r :series_id) (not (empty? (string (get r :series)))))
                                (or (get r :series_index) 1.0))
                :format fmt
                :tags (string (or (get r :tags) ""))
                :path path
                :thumb-path thumb
                :_prio prio}))))
      (each b books (put b :_prio nil))
      books)))

(defn calibre/load-library [dir callback]
  "Read a Calibre metadata.db with db/sql/query (ATTACH) and pass book records to callback."
  (def resolved (calibre/resolve-dir dir))
  (def dbpath (string (string/trimr resolved "/") "/metadata.db"))
  (if (not= :file (get (or (os/stat dbpath) {}) :mode))
    (do (when callback (callback @[] (string "Calibre metadata.db not found at " dbpath))) false)
    (let [result (try
                   @{:ok true :books (calibre/ingest dbpath resolved)}
                   ([err fib]
                     (try (db/sql/exec "DETACH DATABASE calibre") ([_ _] nil))
                     @{:ok false :err (string err)}))]
      (if (result :ok)
        (do (when callback (callback (result :books) nil)) true)
        (do (when callback (callback @[] (result :err))) false)))))

(defn calibre/format-series-index
  "Format numeric series index without trailing .0 (preserving fractional indices like 3.5)."
  [idx]
  (if (not (number? idx))
    ""
    (let [rounded (math/round idx)]
      (if (< (math/abs (- idx rounded)) 0.001)
        (string/format "%.0f" rounded)
        (-> (string/format "%.2f" idx)
            (string/trimr "0")
            (string/trimr "."))))))

(defn calibre/format-book-title
  "Return `<title> #<series_index>` when series & index exist, otherwise `<title>` only."
  [book]
  (def title (let [t (or (get book :title) "")] (if (empty? t) (get book :path "") t)))
  (def series (string/trim (or (get book :series) "")))
  (def idx (or (get book :series-index) (get book :series_index)))
  (if (and (not (empty? series)) (number? idx))
    (string title " #" (calibre/format-series-index idx))
    title))

(defn calibre/group-by-series
  "Group Calibre book records by series ascending, sorted by series-index within each series."
  [books]
  (def groups @{})
  (each b books
    (def raw-s (string/trim (or (get b :series) "")))
    (def sec (if (empty? raw-s) "Standalone" raw-s))
    (unless (get groups sec)
      (put groups sec @[]))
    (array/push (get groups sec) b))

  (def sec-names (keys groups))
  (sort sec-names
        (fn [a b]
          (cond
            (and (= a "Standalone") (not= b "Standalone")) false
            (and (= b "Standalone") (not= a "Standalone")) true
            true (< (string/ascii-lower a) (string/ascii-lower b)))))

  (def out @[])
  (each sec sec-names
    (def list (get groups sec))
    (sort list
          (fn [a b]
            (def ia (let [v (or (get a :series-index) (get a :series_index))]
                      (if (number? v) v 1000000000.0)))
            (def ib (let [v (or (get b :series-index) (get b :series_index))]
                      (if (number? v) v 1000000000.0)))
            (if (not= ia ib)
              (< ia ib)
              (< (string/ascii-lower (or (get a :title) ""))
                 (string/ascii-lower (or (get b :title) ""))))))
    (each b list
      (def fmt (string/ascii-upper (or (get b :format) "")))
      (array/push out
        @{:id (get b :path)
          :path (get b :path)
          :section sec
          :series sec
          :series-index (or (get b :series-index) (get b :series_index))
          :raw-title (or (get b :title) "")
          :title (calibre/format-book-title b)
          :sub (or (get b :author) "")
          :meta fmt
          :thumb-path (or (get b :thumb-path) (get b :thumb_path) "")
          :progress 0.0})))
  out)
