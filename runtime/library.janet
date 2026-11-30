# runtime/library.janet — *Library* Grid/List Dashboard, Cover Cache & Calibre Merge

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")
(import storage :prefix "")
(import analytics :prefix "")
(import completion :prefix "")
(import util :prefix "")
(import open :prefix "")
(import selection :prefix "")
(import clipboard :prefix "")

(var library/buf-id nil)
(var library/layout :grid)
(var library/items @[])
(defn library/stats []
  (def series @{})
  (each it library/items
    (def s (string/trim (or (it :series) "")))
    (when (not (empty? s)) (put series s true)))
  @{:books (length library/items) :series (length series)})
(def library/calibre-cache @{})
(def library/pending-covers @{})
(defn- cache-covers-dir []
  (def base (or (os/getenv "XDG_CACHE_HOME") (string (or (os/getenv "HOME") "") "/.cache")))
  (string base "/verso/covers"))

(defn- format-book-item [row]
  (def path (get row :path ""))
  (def title (let [t (or (get row :title) "")] (if (empty? t) path t)))
  (def author (or (get row :author) ""))
  (def total (or (get row :total_pages) (get row :total-pages) 0))
  (def page (or (get row :page) 1))
  (def doc-hash (get row :hash (when (not (empty? path)) (util/doc-hash path))))
  (def prog (if (> total 0) (min 1.0 (max 0.0 (/ page total))) 0.0))
  (def pct-str (if (> total 0) (string/format "%d%%" (math/round (* 100 prog))) ""))
  (def eta (if (and doc-hash (> total 0)) (analytics/book-eta doc-hash page total) ""))
  (def ext
    (let [lo (string/ascii-lower path)]
      (cond
        (string/has-suffix? ".epub" lo) "EPUB"
        (string/has-suffix? ".pdf" lo) "PDF"
        (string/has-suffix? ".cbz" lo) "CBZ"
        true "DOC")))
  (def meta-parts @[ext])
  (when (not (empty? pct-str)) (array/push meta-parts pct-str))
  (when (not (empty? eta)) (array/push meta-parts eta))
  (def cov-dir (cache-covers-dir))
  (def cov-cache (if doc-hash (string cov-dir "/" doc-hash ".png") ""))
  (var thumb (or (get row :thumb_path) (get row :thumb-path) ""))
  (when (or (empty? thumb) (nil? (os/stat thumb)))
    (if (= :file ((or (os/stat cov-cache) {}) :mode))
      (set thumb cov-cache)
      (when (and (not (empty? path))
                 (= :file ((or (os/stat path) {}) :mode))
                 (not (get library/pending-covers path)))
        (util/mkdir-p cov-dir)
        (put library/pending-covers path true)
        (doc/cover/extract path cov-cache 220
          (fn [ok _out]
            (put library/pending-covers path nil)
            (when (and ok library/buf-id)
              (each it library/items (when (= (it :path) path) (put it :thumb-path cov-cache)))
              (when (= library/buf-id (when-let [fid (frame/window/current) pid (frame/focus/pane fid)] (pane/buffer/get pid)))
                (list/items/set library/buf-id library/items))))))))
  (def series (string/trim (or (get row :series) "")))
  (def sidx (or (get row :series-index) (get row :series_index)))
  @{:id path
    :path path
    :title title
    :author author
    :sub author
    :series series
    :series-index sidx
    :section (if (empty? series) "Standalone" series)
    :meta (string/join meta-parts " · ")
    :thumb-path thumb
    :progress prog})

(defn library/rebuild-items []
  (def by-path @{})
  # 1. Local SQLite library + sessions
  (def rows
    (db/sql/query
      "SELECT lb.path, lb.title, lb.author, lb.series, lb.tags, lb.thumb_path, lb.total_pages,
              d.hash, COALESCE(s.page, 1) AS page, COALESCE(s.updated_at, lb.added_at, 0) AS sort_ts
       FROM library_books lb
       LEFT JOIN documents d ON d.path = lb.path
       LEFT JOIN sessions s ON s.doc_hash = d.hash
       UNION
       SELECT d.path, COALESCE(d.title, d.path) AS title, '' AS author, '' AS series, '' AS tags,
              '' AS thumb_path, COALESCE(bs.total_pages, 0) AS total_pages,
              d.hash, COALESCE(s.page, 1) AS page, COALESCE(s.updated_at, d.updated_at, 0) AS sort_ts
       FROM documents d
       LEFT JOIN library_books lb ON lb.path = d.path
       LEFT JOIN sessions s ON s.doc_hash = d.hash
       LEFT JOIN book_stats bs ON bs.doc_hash = d.hash
       WHERE lb.path IS NULL
       ORDER BY sort_ts DESC;"))
  (each r rows (when-let [p (r :path)] (put by-path p (merge r @{}))))
  # 2. Merge Calibre catalog (already fetched async)
  (eachp [p cb] library/calibre-cache
    (if-let [existing (get by-path p)]
      (do
        (when (and (not (empty? (or (cb :author) ""))) (empty? (or (existing :author) "")))
          (put existing :author (cb :author)))
        (when (and (not (empty? (or (cb :thumb-path) ""))) (empty? (or (existing :thumb_path) "")))
          (put existing :thumb_path (cb :thumb-path)))
        (when (not (empty? (or (cb :title) ""))) (put existing :title (cb :title)))
        (when (and (not (empty? (or (cb :series) ""))) (empty? (or (existing :series) "")))
          (put existing :series (cb :series)))
        (when (and (number? (get cb :series-index)) (nil? (get existing :series-index)))
          (put existing :series-index (cb :series-index))))
      (put by-path p cb)))
  (def out @[])
  (eachp [_ r] by-path (array/push out (format-book-item r)))
  (sort out
        (fn [a b]
          (def sa (or (a :section) "Standalone"))
          (def sb (or (b :section) "Standalone"))
          (cond
            (and (= sa "Standalone") (not= sb "Standalone")) false
            (and (= sb "Standalone") (not= sa "Standalone")) true
            (not= sa sb) (< (string/ascii-lower sa) (string/ascii-lower sb))
            :else
            (let [ia (or (a :series-index) 1000000000.0)
                  ib (or (b :series-index) 1000000000.0)]
              (if (not= ia ib)
                (< ia ib)
                (< (string/ascii-lower (or (a :title) ""))
                   (string/ascii-lower (or (b :title) ""))))))))
  (set library/items out)
  (when library/buf-id (list/items/set library/buf-id library/items))
  out)

(defcmd library/refresh "Refresh *Library* catalog and merge Calibre metadata" []
  (library/rebuild-items)
  (def cdir (string/trim (or (get-opt :library/path) "")))
  (when (not (empty? cdir))
    (calibre/load-library cdir
      (fn [books err]
        (if err
          (ui/notification/send :warn (string "Calibre: " err) {:timeout-ms 2000})
          (do
            (table/clear library/calibre-cache)
            (each b books (when (b :path) (put library/calibre-cache (b :path) b)))
            (library/rebuild-items)))))))

(defn- library/layout-kind [layout]
  (case layout
    :grid :sectioned-grid
    :list :sectioned-list
    :grid))

(defcmd library/toggle-view "Toggle *Library* between series-grouped grid and list layout" []
  (set library/layout (if (= library/layout :grid) :list :grid))
  (when library/buf-id
    (list/layout/set library/buf-id (library/layout-kind library/layout) {:cols 4 :thumb-h 190})
    (ui/notification/send :info (string "Library layout: " (string library/layout)) {:timeout-ms 1200})))

(defcmd library/filter "Filter *Library* catalog using Orderless" []
  (library/rebuild-items)
  (def fid (frame/window/current))
  (def pid (when fid (frame/focus/pane fid)))
  (overlay/session/open
    {:mode :picker
     :preset :wide
     :items (fn [q] (completion/rank-items "library" q library/items 150))
     :on-select (fn [item]
                  (when (and (or (table? item) (struct? item)) (item :path))
                    (completion/record-usage "library" (item :path))
                    (open/resolve (item :path) {:target-pid pid :kind :document})))}))

(defcmd library/clear-filter "Reset *Library* list and jump to top item" []
  (library/rebuild-items)
  (when library/buf-id (list/selection/index library/buf-id 0)))

# ---- Library VISUAL selection ---------------------------------------------
# Uses the shared :visual-mode keymap/selection service. :library is the
# selection domain; the native list owns the highlighted row. The native
# `list/selection/current` primitive is preferred when the C++ side has landed
# it; until then the shared domain cursor is authoritative.
(defn- library/current-index [bid]
  (if (selection/native? 'list/selection/current)
    (or (selection/native-call 'list/selection/current bid) 0)
    (or (selection/cursor :library bid) 0)))

(defn- library/visual-move [cnt dx dy]
  (when (and library/buf-id (util/buf-alive? library/buf-id))
    (def bid library/buf-id)
    (for _ 0 cnt (list/selection/move bid dx dy))
    (if (selection/native? 'list/selection/current)
      (selection/move :library (or (selection/native-call 'list/selection/current bid) 0) bid)
      (let [cur (or (selection/cursor :library bid) 0)]
        (selection/move :library (max 0 (+ cur (if (not= dx 0) dx (* dy 4)))) bid)))))

(defn- library/visual-word [cnt dir]
  "Move one item (or CNT items) forward/backward in the catalog."
  (when (and library/buf-id (util/buf-alive? library/buf-id))
    (def bid library/buf-id)
    (def n (length library/items))
    (when (> n 0)
      (def cur (library/current-index bid))
      (def idx (max 0 (min (dec n) (+ cur (* (max 1 (or cnt 1)) (if (neg? dir) -1 1))))))
      (list/selection/index bid idx)
      (selection/move :library idx bid))))

(defn- library/visual-edge [end?]
  "Jump to the first (or last) catalog item."
  (when (and library/buf-id (util/buf-alive? library/buf-id))
    (def bid library/buf-id)
    (def n (length library/items))
    (when (> n 0)
      (def idx (if end? (dec n) 0))
      (list/selection/index bid idx)
      (selection/move :library idx bid))))

(defn- library/visual-copy-fn [] (commands/run "library/visual-copy"))
(defn- library/visual-exit-fn [&opt _bid] (commands/run "library/visual-exit"))

(defn- library/point-copy-fn [&opt _bid]
  "Copy ONLY the path of the current library item (CARET y), then leave CARET."
  (def bid (or _bid (when (and library/buf-id (util/buf-alive? library/buf-id))
                      library/buf-id)
               (buf/focus/current)))
  (when (and bid (util/buf-alive? bid))
    (when-let [item (library/items (library/current-index bid))]
      (when-let [path (get item :path)]
        (clipboard/copy path bid (or (get item :page) 1))
        (ui/notification/send :info "Copied 1 library path" {:timeout-ms 1800})
        (library/visual-exit-fn bid)))))

(def library/visual-handlers
  @{:move library/visual-move :word library/visual-word :edge library/visual-edge
    :copy library/visual-copy-fn :exit library/visual-exit-fn})

(defn- library/register-caret [bid]
  "Hand this buffer's two-stage CARET -> VISUAL policy to the shared service."
  # Keep the direct VISUAL registration working too: the same table is the
  # VISUAL stage of the shared two-stage toggle.
  (selection/register-visual bid library/visual-handlers)
  (selection/register-caret bid
    @{:domain :library
      :position (fn [&opt _b] (library/current-index bid))
      :move (fn [cnt dx dy &opt _b] (library/visual-move cnt dx dy))
      :point-copy library/point-copy-fn
      :visual library/visual-handlers
      :visual-mode :visual-mode
      # library.janet loads before ui.janet; ui's :on-header-refresh hook is the
      # deferred, cycle-free way to request a chrome refresh.
      :on-enter (fn [&opt _b] (hook/run :on-header-refresh))
      :on-exit library/visual-exit-fn})
  true)

(defcmd library/visual-enter "Enter VISUAL selection in *Library*" []
  (when-let [bid (if (and library/buf-id (util/buf-alive? library/buf-id))
                   library/buf-id (buf/focus/current))]
    # Register this buffer's domain policy, then let the shared command own
    # every stage: normal -> CARET -> VISUAL -> exit. Kept as a compat wrapper
    # for callers that used to invoke it directly.
    (library/register-caret bid)
    (selection/caret-toggle))
  true)

(defcmd library/visual-exit "Leave *Library* VISUAL selection" []
  (when-let [bid library/buf-id]
    (when (util/buf-alive? bid)
      (mode/disable bid :visual-mode)
      (mode/disable bid :caret-mode)
      (selection/clear :library bid)
      (hook/run :on-header-refresh)))
  true)

(defcmd library/visual-copy "Copy paths of the visually selected library items" []
  (when-let [bid library/buf-id]
    (when (util/buf-alive? bid)
      (cond
        # CARET stage has no range yet: y copies just the current item.
        (and (mode/active? bid :caret-mode) (not (mode/active? bid :visual-mode)))
        (library/point-copy-fn bid)
        (mode/active? bid :visual-mode)
        (do
          (def n (length library/items))
          (when (> n 0)
            (def rng (or (selection/range :library bid) @{:start 0 :end 0}))
            (def a (max 0 (min (rng :start) (dec n))))
            (def b (max a (min (rng :end) (dec n))))
            (def paths @[])
            (for i a (inc b) (when-let [p (get (library/items i) :path)] (array/push paths p)))
            (unless (empty? paths)
              (clipboard/copy (string/join paths "\n") bid
                              (or (get (library/items a) :page) 1))
              (ui/notification/send :info
                (string "Copied " (length paths) " library path(s)")
                {:timeout-ms 1800})))
          (library/visual-exit)))))
  true)

(defcmd library/point-copy "Copy the current *Library* item path" []
  (library/point-copy-fn)
  true)

(defmode :library-mode
  {:keymap @{"h" (fn [_cnt _] (when library/buf-id (list/selection/move library/buf-id -1 0)))
             "l" (fn [_cnt _] (when library/buf-id (list/selection/move library/buf-id 1 0)))
             "j" (fn [_cnt _] (when library/buf-id (list/selection/move library/buf-id 0 1)))
             "k" (fn [_cnt _] (when library/buf-id (list/selection/move library/buf-id 0 -1)))
             "LEFT" (fn [_cnt _] (when library/buf-id (list/selection/move library/buf-id -1 0)))
             "RIGHT" (fn [_cnt _] (when library/buf-id (list/selection/move library/buf-id 1 0)))
             "DOWN" (fn [_cnt _] (when library/buf-id (list/selection/move library/buf-id 0 1)))
             "UP" (fn [_cnt _] (when library/buf-id (list/selection/move library/buf-id 0 -1)))
             "RET" (fn [_cnt _] (when library/buf-id (list/activation/trigger library/buf-id)))
             "v" "selection/caret-toggle"
             "y" "library/point-copy"
             "V" "library/toggle-view"
             "/" "library/filter"
             "]" (fn [cnt _] (when library/buf-id (list/navigation/section library/buf-id (max 1 (or cnt 1)))))
             "[" (fn [cnt _] (when library/buf-id (list/navigation/section library/buf-id (- (max 1 (or cnt 1))))))
             "d" (fn [cnt _] (when library/buf-id (list/navigation/page library/buf-id (* 0.5 (max 1 (or cnt 1))))))
             "C-d" (fn [cnt _] (when library/buf-id (list/navigation/page library/buf-id (* 0.5 (max 1 (or cnt 1))))))
             "u" (fn [cnt _] (when library/buf-id (list/navigation/page library/buf-id (* -0.5 (max 1 (or cnt 1))))))
             "C-u" (fn [cnt _] (when library/buf-id (list/navigation/page library/buf-id (* -0.5 (max 1 (or cnt 1))))))
             "C-f" (fn [cnt _] (when library/buf-id (list/navigation/page library/buf-id (* 1.0 (max 1 (or cnt 1))))))
             "PGDN" (fn [cnt _] (when library/buf-id (list/navigation/page library/buf-id (* 1.0 (max 1 (or cnt 1))))))
             "C-b" (fn [cnt _] (when library/buf-id (list/navigation/page library/buf-id (* -1.0 (max 1 (or cnt 1))))))
             "PGUP" (fn [cnt _] (when library/buf-id (list/navigation/page library/buf-id (* -1.0 (max 1 (or cnt 1))))))
             "HOME" (fn [_cnt _] (when library/buf-id (list/selection/index library/buf-id 0)))
             "G" (fn [_cnt _] (when (and library/buf-id (> (length library/items) 0))
                                (list/selection/index library/buf-id (- (length library/items) 1))))
             "END" (fn [_cnt _] (when (and library/buf-id (> (length library/items) 0))
                                  (list/selection/index library/buf-id (- (length library/items) 1))))
             "ESC" "library/clear-filter"
             "g" @{"g" (fn [_cnt _] (when library/buf-id (list/selection/index library/buf-id 0)))
                   "e" (fn [_cnt _] (when (and library/buf-id (> (length library/items) 0))
                                      (list/selection/index library/buf-id (- (length library/items) 1))))
                   "n" (fn [cnt _] (when library/buf-id (list/navigation/section library/buf-id (max 1 (or cnt 1)))))
                   "p" (fn [cnt _] (when library/buf-id (list/navigation/section library/buf-id (- (max 1 (or cnt 1))))))
                   "r" "library/refresh"
                   "v" "library/toggle-view"
                   "0" "library/clear-filter"
                   :_label "+library"}}
   :modeline "LIB"})

(defn library/ensure-buffer []
  (def alive? (util/buf-alive? library/buf-id))
  (unless alive?
    (set library/buf-id (buf/lifecycle/create :grid {:title "*Library*" :internal true}))
    (list/layout/set library/buf-id (library/layout-kind library/layout) {:cols 4 :thumb-h 190})
    (list/activation/set library/buf-id
      (fn [item]
        (when (and (or (table? item) (struct? item)) (item :path))
          (completion/record-usage "library" (item :path))
          (let [fid (frame/window/current)
                pid (when fid (frame/focus/pane fid))]
            (open/resolve (item :path) {:target-pid pid :kind :document})))))
    (mode/enable library/buf-id :library-mode))
  # The `v` binding goes straight to the shared command, so this buffer's
  # domain policy must be registered before the first key press.
  (library/register-caret library/buf-id)
  library/buf-id)

(defn- library/open-impl []
  (def bid (library/ensure-buffer))
  (library/refresh)
  (when-let [fid (frame/window/current)
             pid (frame/focus/pane fid)]
    (pane/buffer/set pid bid))
  bid)

(open/register :library (fn [_p _o] (library/open-impl)))

(defcmd library/open "Open *Library* book browser" [] (open/resolve nil {:kind :library}))

(defcmd library/grid-mode "Force *Library* into grid layout and focus it" []
  (def bid (library/ensure-buffer))
  (set library/layout :grid)
  (list/layout/set bid (library/layout-kind library/layout) {:cols 4 :thumb-h 190})
  (library/refresh)
  (when-let [fid (frame/window/current)
             pid (frame/focus/pane fid)]
    (pane/buffer/set pid bid))
  bid)

# C++ destroy_buffer fallback when no non-internal buffer remains open
(defn buf/on-last-closed [&opt _closing-bid]
  (def bid (library/ensure-buffer))
  (library/rebuild-items)
  bid)
