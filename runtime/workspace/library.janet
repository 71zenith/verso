# runtime/workspace/library.janet — *Library* Grid/List Dashboard, Cover Cache & Calibre Merge

(import core/hooks :prefix "")
(import core/scope :prefix "")
(import core/async :prefix "")
(import core/commands :prefix "")
(import core/modes :prefix "")
(import core/config :prefix "")
(import workspace/storage :prefix "")
(import workspace/analytics :prefix "")
(import ui/completion :prefix "")
(import core/util :prefix "")
(import workspace/open :prefix "")
(import ui/links :prefix "")
(import workspace/selection :prefix "")
(import workspace/clipboard :prefix "")

(var library/buf-id nil)
(var library/layout :grid)
(var library/items @[])
(defn library/stats
  "Return `{:books :series}` counts from the cached `*Library*` items."
  []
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
        (var ch nil)
        (set ch
          (async/run
            @{:name (string "cover:" path)
              :scope (if (util/buf-alive? library/buf-id)
                       (scope/ensure :buffer library/buf-id :global)
                       :global)
              :fn (fn [ctrl]
                    ((ctrl :on-cancel) (fn []
                                         (when (= (get library/pending-covers path) ch)
                                           (put library/pending-covers path nil))))
                    (let [jid (doc/cover/extract path cov-cache 220
                                (fn [ok out] ((ctrl :done) @{:ok ok :out out})))]
                      (when (number? jid) ((ctrl :attach-job) jid))))}
            (fn [ares]
              (when (= (get library/pending-covers path) ch)
                (put library/pending-covers path nil))
              (when (and (ares :ok) (get-in ares [:value :ok]) library/buf-id (util/buf-alive? library/buf-id))
                (each it library/items (when (= (it :path) path) (put it :thumb-path cov-cache)))
                (when (= library/buf-id (when-let [fid (frame/window/current) pid (frame/focus/pane fid)] (pane/buffer/get pid)))
                  (list/items/set library/buf-id library/items))))))
        (unless (async/cancelled? ch)
          (put library/pending-covers path ch)))))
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

(defn- library/sync-links []
  (when (and library/buf-id (util/buf-alive? library/buf-id))
    (links/clear library/buf-id :library)
    (for i 0 (length library/items)
      (def it (library/items i))
      (when-let [p (get it :path)]
        (let [lid (links/register library/buf-id
                    @{:id (string "library:" i)
                      :start i
                      :end (+ i 1)
                      :owner :library
                      :priority 100
                      :help (or (get it :title) p)
                      :target @{:function (fn [_spec]
                                            (completion/record-usage "library" p)
                                            (let [fid (frame/window/current)
                                                  pid (when fid (frame/focus/pane fid))]
                                              (open/resolve p {:target-pid pid :kind :document})))}})]
          (put it :row-index i)
          (put it :link-id lid))))))

(defn library/rebuild-items
  "Query SQLite library/session rows and merged Calibre catalog entries into `library/items`."
  []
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
  (library/sync-links)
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

# ---- Library two-stage CARET/VISUAL policy --------------------------------
# selection.janet owns the word/edge/copy/exit handlers and the state machine.
# :library is the selection domain; the native list owns the highlighted row.
# `list/selection/current` is preferred when the C++ side has landed it; until
# then the shared domain cursor is authoritative.
(defn- library/current-index [bid]
  (if (selection/native? 'list/selection/current)
    (or (selection/native-call 'list/selection/current bid) 0)
    (or (selection/cursor :library bid) 0)))

(defn- library/visual-move [cnt dx dy]
  "Native list motion (dx/dy) with domain-cursor fallback; library-only."
  (when (and library/buf-id (util/buf-alive? library/buf-id))
    (def bid library/buf-id)
    (for _ 0 cnt (list/selection/move bid dx dy))
    (if (selection/native? 'list/selection/current)
      (selection/move :library (or (selection/native-call 'list/selection/current bid) 0) bid)
      (let [cur (or (selection/cursor :library bid) 0)]
        (selection/move :library (max 0 (+ cur (if (not= dx 0) dx (* dy 4)))) bid)))))

(def library/list-spec
  @{ :domain :library
     :name "library"
     :bid-fn (fn [] (when (and library/buf-id (util/buf-alive? library/buf-id)) library/buf-id))
     :count-fn (fn [] (length library/items))
     :index-fn (fn [bid] (library/current-index bid))
     :set-index-fn (fn [bid idx]
                     (list/selection/index bid idx)
                     (selection/move :library idx bid))
     :point-text-fn (fn [_bid idx] (when-let [item (library/items idx)] (get item :path)))
     :range-text-fn (fn [_bid a b]
                      (def paths @[])
                      (for i a (inc b) (when-let [p (get (library/items i) :path)] (array/push paths p)))
                      @{:text (string/join paths "\n") :count (length paths)})
     :page-fn (fn [idx] (or (get (library/items idx) :page) 1))
     :notify-single "Copied 1 library path"
     :notify-multi "Copied %d library path(s)"
     :timeout-ms 1800
     :on-refresh (fn [] (hook/run :on-header-refresh))
     :clipboard-fn clipboard/copy
     :notify-fn (fn [msg] (ui/notification/send :info msg {:timeout-ms 1800}))
     :mode-active-fn mode/active?
     :mode-disable-fn mode/disable
     :alive-fn (fn [bid] (util/buf-alive? bid))
     # library.janet loads before ui.janet; ui's :on-header-refresh hook is the
     # deferred, cycle-free way to request a chrome refresh.
     :extra @{ :move-fn library/visual-move }})

(defn- library/register-caret [bid]
  "Hand this buffer's policy to the shared two-stage selection service."
  (selection/register-list-policy library/list-spec bid)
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
  (selection/list-exit library/list-spec)
  true)

(defcmd library/visual-copy "Copy paths of the visually selected library items" []
  (selection/list-visual-copy library/list-spec)
  true)

(defcmd library/point-copy "Copy the current *Library* item path" []
  (selection/list-point-copy library/list-spec)
  true)

(defmode :library-mode
  {:doc "Major mode for navigating, filtering, and opening items in `*Library*` grid/list views."
   :keymap @{"h" (fn [_cnt _] (when library/buf-id (list/selection/move library/buf-id -1 0)))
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
   :priority 300
   :modeline "LIB"})

(defn library/ensure-buffer
  "Ensure the `*Library*` grid buffer exists with activation callback and `:library-mode`, returning its id."
  []
  (def alive? (util/buf-alive? library/buf-id))
  (unless alive?
    (set library/buf-id (buf/lifecycle/create :grid {:title "*Library*" :internal true}))
    (list/layout/set library/buf-id (library/layout-kind library/layout) {:cols 4 :thumb-h 190})
    (list/activation/set library/buf-id
      (fn [item]
        (let [row-idx (or (when (or (table? item) (struct? item)) (get item :row-index))
                          (let [s (try (list/selection/current library/buf-id) ([_ _] nil))]
                            (when (number? s) s)))
              hit (when (number? row-idx) (links/at library/buf-id row-idx))
              lid (or (when hit (hit :id))
                      (when (or (table? item) (struct? item)) (get item :link-id)))]
          (if (and lid (links/activate library/buf-id lid))
            true
            (when (and (or (table? item) (struct? item)) (item :path))
              (completion/record-usage "library" (item :path))
              (let [fid (frame/window/current)
                    pid (when fid (frame/focus/pane fid))]
                (open/resolve (item :path) {:target-pid pid :kind :document})))))))
    (library/sync-links)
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

# Fallback policy helper when no non-internal buffer remains open
(defn buf/on-last-closed
  "Fallback policy hook called when CLOSING-BID leaves no user buffers: opens/returns `*Library*`."
  [&opt closing-bid]
  (if (and closing-bid (= closing-bid library/buf-id))
    nil
    (do
      (def bid (library/ensure-buffer))
      (when (not= bid closing-bid)
        (library/rebuild-items)
        bid))))
