# runtime/plugins/calibre.janet — Series-Grouped Calibre Library Grid Plugin

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")
(import completion :prefix "")

(var calibre/buf-id nil)
(var calibre/raw-books @[])
(var calibre/items @[])
(var calibre/layout :sectioned-grid)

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

(defcmd calibre/refresh "Reload Calibre catalog and group into series grid sections" [&opt on-done]
  (def cdir (string/trim (or (get-opt :calibre-library-path) "")))
  (if (empty? cdir)
    (do
      (set calibre/raw-books @[])
      (set calibre/items @[])
      (when calibre/buf-id (list/set-items calibre/buf-id calibre/items))
      (ui/notify :warn "Calibre library path not configured" {:timeout-ms 2000})
      (when on-done (on-done false)))
    (calibre/load-library cdir
      (fn [books err]
        (if err
          (do
            (ui/notify :warn (string "Calibre: " err) {:timeout-ms 2500})
            (when on-done (on-done false)))
          (do
            (set calibre/raw-books books)
            (set calibre/items (calibre/group-by-series books))
            (when calibre/buf-id
              (list/set-items calibre/buf-id calibre/items))
            (hook/run :on-header-refresh)
            (when on-done (on-done true))))))))

(defcmd calibre/filter "Filter *Calibre* books with Orderless" []
  (def fid (frame/current))
  (def pid (when fid (frame/active-pane fid)))
  (def picker-items
    (map (fn [it]
           @{:id (it :path)
             :path (it :path)
             :title (it :title)
             :sub (string (it :series) (if (empty? (or (it :sub) "")) "" (string " · " (it :sub))))
             :marginalia (it :series)})
         calibre/items))
  (overlay/open
    {:mode :picker
     :preset :wide
     :items (fn [q]
              (completion/rank-items "calibre" q picker-items 180))
     :on-select (fn [item]
                  (when (and (or (table? item) (struct? item)) (item :path))
                    (completion/record-usage "calibre" (item :path))
                    (let [open-fn (or commands/open-path (dyn :verso/open-path) doc/open)]
                      (open-fn (item :path) pid))))}))

(defmode :calibre-mode
  {:keymap @{"h" (fn [_cnt _] (when calibre/buf-id (list/move-selection-2d calibre/buf-id -1 0)))
             "l" (fn [_cnt _] (when calibre/buf-id (list/move-selection-2d calibre/buf-id 1 0)))
             "j" (fn [_cnt _] (when calibre/buf-id (list/move-selection-2d calibre/buf-id 0 1)))
             "k" (fn [_cnt _] (when calibre/buf-id (list/move-selection-2d calibre/buf-id 0 -1)))
             "LEFT" (fn [_cnt _] (when calibre/buf-id (list/move-selection-2d calibre/buf-id -1 0)))
             "RIGHT" (fn [_cnt _] (when calibre/buf-id (list/move-selection-2d calibre/buf-id 1 0)))
             "DOWN" (fn [_cnt _] (when calibre/buf-id (list/move-selection-2d calibre/buf-id 0 1)))
             "UP" (fn [_cnt _] (when calibre/buf-id (list/move-selection-2d calibre/buf-id 0 -1)))
             "RET" (fn [_cnt _] (when calibre/buf-id (list/activate-selected calibre/buf-id)))
             "/" "calibre/filter"
             "v" "calibre/toggle-view"
             "g" @{"r" "calibre/refresh"
                   :_label "+calibre"}}
   :modeline "CALIBRE"})

(defcmd calibre/toggle-view "Toggle *Calibre* between series-grouped grid and list layout" []
  (set calibre/layout (if (= calibre/layout :sectioned-grid) :sectioned-list :sectioned-grid))
  (when calibre/buf-id
    (list/set-layout calibre/buf-id calibre/layout {:cols 5 :thumb-h 196})
    (ui/notify :info (string "Calibre layout: " (string calibre/layout)) {:timeout-ms 1200})))

(defn calibre/ensure-buffer []
  (def alive? (and calibre/buf-id (find |(= $ calibre/buf-id) (buf/list))))
  (unless alive?
    (set calibre/buf-id (buf/create :grid {:title "*Calibre*" :internal true}))
    (list/set-layout calibre/buf-id calibre/layout {:cols 5 :thumb-h 196})
    (list/on-activate calibre/buf-id
      (fn [item]
        (when (and (or (table? item) (struct? item)) (item :path))
          (completion/record-usage "calibre" (item :path))
          (let [open-fn (or commands/open-path (dyn :verso/open-path) doc/open)
                fid (frame/current)
                pid (when fid (frame/active-pane fid))]
            (open-fn (item :path) pid)))))
    (mode/enable calibre/buf-id :calibre-mode))
  calibre/buf-id)

(defcmd calibre/open "Open *Calibre* series-grouped library grid" [&opt on-done]
  (def bid (calibre/ensure-buffer))
  (when-let [fid (frame/current)
             pid (frame/active-pane fid)]
    (pane/set-buf pid bid))
  (calibre/refresh on-done)
  bid)
