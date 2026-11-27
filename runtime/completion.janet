# runtime/completion.janet — Vertico, Orderless, Marginalia, Consult & Debounced Chapter-Grouped Search

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")
(import storage :prefix "")
(import log :prefix "")

(def completion/search-state @{})
(var completion/search-timer nil)

(defn- cur-buf []
  (when-let [fid (frame/current)
             pid (frame/active-pane fid)]
    (pane/get-buf pid)))

(defn- orderless-filter-items [query items &opt limit]
  (if (empty? query)
    items
    (map |($ :item) (orderless/filter query items {:key :title :limit (or limit 120)}))))

# ---------- M-x Command Palette (Orderless + Marginalia) ----------

(defcmd mx "Open M-x command palette" []
  (def all-cmds (commands/list))
  (overlay/open
    {:mode :picker
     :preset :compact
     :prompt "M-x"
     :items (fn [q] (orderless-filter-items q all-cmds 120))
     :on-select (fn [item]
                  (when (or (table? item) (struct? item))
                    (commands/run (item :id))))}))

# ---------- Theme Picker with Live Preview (Consult-Style) ----------

(defcmd theme/select "Choose theme with live Consult preview" []
  (def orig-theme (keyword (get-opt :theme :verso-dark)))
  (def items
    (map (fn [k]
           (def t (get theme/registry k))
           {:id k
            :title (string k)
            :sub (string "recolor: " (or (t :recolor) :none))
            :marginalia (string (or (t :base00) "") " · recolor=" (or (t :recolor) :none))})
         (sort (map keyword (keys theme/registry)) |(< (string $0) (string $1)))))
  (var accepted false)
  (overlay/open
    {:mode :picker
     :preset :compact
     :prompt "Theme"
     :items (fn [q] (orderless-filter-items q items 40))
     :on-highlight (fn [item]
                     (when (and item (item :id))
                       (theme/load (item :id) true)))
     :on-select (fn [item]
                  (set accepted true)
                  (when (and item (item :id))
                    (theme/load (item :id))))
     :on-close (fn []
                 (unless accepted
                   (theme/load orig-theme true)))}))

# ---------- Buffer Switchers (Clean vs All) ----------

(defn- buffer-picker-items [include-internal?]
  (def out @[])
  (each bid (buf/list)
    (def internal? (buf/internal? bid))
    (when (or include-internal? (not internal?))
      (def btype (buf/type bid))
      (def info (when (= btype :document) (doc/info bid)))
      (def hint (string btype))
      (def marg
        (cond
          info (string/format "p.%d/%d · %.0f%%"
                              (info :page) (info :pages) (* 100 (info :zoom)))
          internal? "internal"
          (string btype)))
      (array/push out {:id bid
                       :title (or (buf/title bid) (string "buf-" bid))
                       :hint hint
                       :marginalia marg})))
  out)

(defn- open-buffer-picker [prompt-str include-internal?]
  (def fid (frame/current))
  (def pid (when fid (frame/active-pane fid)))
  (def orig-bid (when pid (pane/get-buf pid)))
  (def items (buffer-picker-items include-internal?))
  (var accepted false)
  (overlay/open
    {:mode :picker
     :preset :compact
     :prompt prompt-str
     :items (fn [q] (orderless-filter-items q items 100))
     :on-highlight (fn [item]
                     (when (and pid item (item :id))
                       (pane/set-buf pid (item :id))))
     :on-select (fn [item]
                  (set accepted true)
                  (when (and pid item (item :id))
                    (pane/set-buf pid (item :id))))
     :on-close (fn []
                 (when (and (not accepted) pid orig-bid)
                   (pane/set-buf pid orig-bid)))}))

(defcmd completion/open-buffers "Switch user/document buffer (SPC b b)" []
  (open-buffer-picker "Switch Buffer" false))

(defcmd completion/open-all-buffers "Switch buffer including *Welcome*/*Log*/*Analytics*/*Library* (SPC b a)" []
  (open-buffer-picker "All Buffers" true))

(defcmd completion/open-recents "Open recent documents picker (Orderless)" []
  (def fid (frame/current))
  (def pid (when fid (frame/active-pane fid)))
  (def recs
    (map (fn [r]
           {:id (r :path)
            :title (or (r :title) (r :path))
            :hint "RECENT"
            :marginalia (string/format "p.%d · %s" (get r :page 1) (r :path))
            :path (r :path)})
         (storage/list-recent-docs 60)))
  (overlay/open
    {:mode :picker
     :preset :wide
     :prompt "Recent Files"
     :items (fn [q] (orderless-filter-items q recs 120))
     :on-select (fn [item]
                  (when (and (or (table? item) (struct? item)) (item :path))
                    (let [open-fn (or (dyn :verso/open-path) doc/open)]
                      (open-fn (item :path) pid))))}))

# ---------- Unified Switcher (SPC , : buffers, recents, bookmarks) ----------

(defcmd completion/open-unified-switcher "Unified Consult switcher: b buffers, r recents, m bookmarks" []
  (def fid (frame/current))
  (def pid (when fid (frame/active-pane fid)))

  (defn build-all [raw-q]
    (def trimmed (string/triml raw-q))
    (def prefix
      (cond
        (string/has-prefix? "b " trimmed) :buffers
        (string/has-prefix? "r " trimmed) :recents
        (string/has-prefix? "m " trimmed) :marks
        true :all))
    (def q (if (= prefix :all) raw-q (string/triml (string/slice trimmed 2))))
    (def res @[])

    (when (or (= prefix :all) (= prefix :buffers))
      (def bufs (orderless-filter-items q (buffer-picker-items false) 30))
      (when (> (length bufs) 0)
        (array/push res {:id :_hdr_buf :title "BUFFERS" :group-header true})
        (each b bufs
          (array/push res (merge b {:kind :buffer})))))

    (when (or (= prefix :all) (= prefix :recents))
      (def recs-raw
        (map (fn [r]
               {:id (r :path)
                :kind :recent
                :title (or (r :title) (r :path))
                :hint "RECENT"
                :marginalia (string/format "p.%d · %s" (get r :page 1) (r :path))
                :path (r :path)})
             (storage/list-recent-docs 40)))
      (def recs (orderless-filter-items q recs-raw 30))
      (when (> (length recs) 0)
        (array/push res {:id :_hdr_rec :title "RECENT FILES" :group-header true})
        (each r recs (array/push res r))))

    (when (or (= prefix :all) (= prefix :marks))
      (def bms-raw
        (map (fn [r]
               {:id (r :id)
                :kind :bookmark
                :title (r :title)
                :hint (string "p." (r :page))
                :marginalia (or (r :doc_title) (r :path) "")
                :path (r :path)
                :page (r :page)})
             (storage/list-all-bookmarks 50)))
      (def bms (orderless-filter-items q bms-raw 30))
      (when (> (length bms) 0)
        (array/push res {:id :_hdr_bm :title "BOOKMARKS" :group-header true})
        (each m bms (array/push res m))))
    res)

  (overlay/open
    {:mode :picker
     :preset :wide
     :prompt "Switch (b / r / m)"
     :items (fn [q] (build-all q))
     :on-select (fn [item]
                  (when (and pid (or (table? item) (struct? item)) (not (item :group-header)))
                    (cond
                      (= (item :kind) :buffer)
                      (pane/set-buf pid (item :id))

                      (= (item :kind) :recent)
                      (when (item :path)
                        (let [open-fn (or (dyn :verso/open-path) doc/open)]
                          (open-fn (item :path) pid)))

                      (= (item :kind) :bookmark)
                      (when (item :path)
                        (let [open-fn (or (dyn :verso/open-path) doc/open)
                              res (open-fn (item :path) pid)]
                          (when (number? res)
                            (doc/goto res (item :page))))))))}))

# ---------- Debounced Chapter-Grouped Live Search (Consult) ----------

(defn- apply-search-highlights [buf-id hits active-idx]
  (def pal (theme/palette))
  (def active-col (string (get pal :base09 "#ffaf00") "58"))
  (def other-col (string (get pal :base08 "#5fd7d7") "30"))
  (def show-all (true? (get-opt :search-highlight-all true)))
  (def ops @[])
  (for i 0 (length hits)
    (when (or show-all (= i active-idx))
      (let [h (hits i)
            b (h :bbox)
            col (if (= i active-idx) active-col other-col)]
        (array/push ops [:rect (h :page) (b 0) (b 1) (max 1 (- (b 2) (b 0))) (max 1 (- (b 3) (b 1))) col]))))
  (overlay/draw-page-layer buf-id :search ops))

(defn completion/chapter-for-page [toc page]
  (var chap "Document")
  (each entry toc
    (when (<= (entry :page) page)
      (set chap (entry :title))))
  chap)

(defn completion/group-search-hits [toc hits]
  (def items @[])
  (var last-chap nil)
  (for i 0 (length hits)
    (let [h (hits i)
          chap (completion/chapter-for-page toc (h :page))]
      (unless (= chap last-chap)
        (set last-chap chap)
        (array/push items {:id (string "_chap_" chap "_" i)
                           :title chap
                           :group-header true}))
      (array/push items {:id h
                         :idx i
                         :title (string/trim (h :snippet))
                         :hint (string "p." (h :page))
                         :marginalia chap
                         :hit h})))
  items)

(defn completion/jump-to-search-hit [buf-id idx]
  (when-let [st (get completion/search-state buf-id)
             hits (st :hits)]
    (when (> (length hits) 0)
      (def n (length hits))
      (def next-idx
        (if (true? (get-opt :search-wrap true))
          (mod (+ idx n) n)
          (max 0 (min (- n 1) idx))))
      (put st :idx next-idx)
      (def hit (hits next-idx))
      (doc/goto buf-id (hit :page))
      (apply-search-highlights buf-id hits next-idx)
      (ui/notify :info (string "Match [" (+ next-idx 1) " / " n "]") {:timeout-ms 1200}))))

(defcmd completion/clear-search "Clear search highlights on active document" []
  (when-let [bid (cur-buf)]
    (put completion/search-state bid nil)
    (when (= (buf/type bid) :document)
      (overlay/draw-page-layer bid :search @[]))
    (ui/notify :info "Cleared search highlights" {:timeout-ms 1000})))

(defn- cancel-search-timer []
  (when completion/search-timer
    (sys/timer-cancel completion/search-timer)
    (set completion/search-timer nil)))

(defcmd completion/open-search "Live debounced chapter-grouped search with Consult preview" []
  (prompt :done
    (def bid (cur-buf))
    (when (or (nil? bid) (not= (buf/type bid) :document))
      (ui/notify :warn "Search is available in document buffers")
      (return :done nil))
    (def orig-info (doc/info bid))
    (def orig-page (if orig-info (orig-info :page) 1))
    (def orig-y (if orig-info (orig-info :y-offset) 0.0))
    (def toc (doc/toc bid))
    (var accepted false)
    (var seq-id 0)

    (overlay/open
      {:mode :search
       :preset :wide
       :prompt "/"
       :items @[]
       :on-change (fn [query]
                    (cancel-search-timer)
                    (+= seq-id 1)
                    (def my-seq seq-id)
                    (if (empty? query)
                      (do
                        (put completion/search-state bid @{:query "" :hits @[] :idx 0})
                        (overlay/draw-page-layer bid :search @[])
                        (overlay/set-items @[] "[0 / 0]"))
                      (let [delay-ms (max 0 (or (get-opt :search-debounce-ms) 200))
                            opts @{:case-mode (keyword (get-opt :search-case-mode :smart))
                                   :regex (true? (get-opt :search-regex))}]
                        (set completion/search-timer
                             (sys/timer delay-ms
                               (fn []
                                 (set completion/search-timer nil)
                                 (doc/search bid query opts
                                   (fn [hits]
                                     (when (= my-seq seq-id)
                                       (put completion/search-state bid @{:query query :hits hits :idx 0})
                                       (when (overlay/is-open)
                                         (def grouped (completion/group-search-hits toc hits))
                                         (overlay/set-items grouped
                                           (if (> (length hits) 0)
                                             (string "[1 / " (length hits) "]")
                                             "[0 / 0]")))
                                       (when (> (length hits) 0)
                                         (apply-search-highlights bid hits 0)))))))))))
       :on-highlight (fn [item]
                       (when (and item (item :hit))
                         (def h (item :hit))
                         (doc/goto bid (h :page))
                         (when-let [st (get completion/search-state bid)]
                           (apply-search-highlights bid (st :hits) (or (item :idx) 0)))))
       :on-select (fn [item]
                    (cancel-search-timer)
                    (set accepted true)
                    (if (and (or (table? item) (struct? item)) (item :hit))
                      (let [h (item :hit)]
                        (when-let [st (get completion/search-state bid)]
                          (put st :idx (or (item :idx) 0))
                          (apply-search-highlights bid (st :hits) (or (item :idx) 0)))
                        (doc/goto bid (h :page)))
                      (when-let [st (get completion/search-state bid)]
                        (when (> (length (st :hits)) 0)
                          (completion/jump-to-search-hit bid 0)))))
       :on-close (fn []
                   (cancel-search-timer)
                   (unless accepted
                     (doc/goto bid orig-page)
                     (overlay/draw-page-layer bid :search @[])))})))

(defcmd completion/search-next "Jump to next search match" []
  (when-let [bid (cur-buf)
             st (get completion/search-state bid)]
    (completion/jump-to-search-hit bid (+ (st :idx) 1))))

(defcmd completion/search-prev "Jump to previous search match" []
  (when-let [bid (cur-buf)
             st (get completion/search-state bid)]
    (completion/jump-to-search-hit bid (- (st :idx) 1))))

# ---------- TOC Outline Jump (Consult), Bookmarks, Yanks & Help Bindings ----------

(defcmd completion/open-toc-jump "Jump to TOC chapter with Consult live preview" []
  (prompt :done
    (def bid (cur-buf))
    (when (or (nil? bid) (not= (buf/type bid) :document)) (return :done nil))
    (def info (doc/info bid))
    (def orig-page (if info (info :page) 1))
    (def orig-y (if info (info :y-offset) 0.0))
    (def items @[])
    (defn flatten-toc [nodes lvl]
      (each e nodes
        (def indent (string/repeat "  " (max 0 (- lvl 1))))
        (array/push items
          {:id (e :page)
           :title (string indent (or (e :title) ""))
           :hint (string "p." (e :page))
           :marginalia (string "Level " lvl)
           :page (e :page)})
        (when-let [ch (get e :children)]
          (when (> (length ch) 0)
            (flatten-toc ch (+ lvl 1))))))
    (flatten-toc (doc/toc bid) 1)
    (var accepted false)
    (overlay/open
      {:mode :picker
       :preset :wide
       :prompt "TOC Outline"
       :items (fn [q] (orderless-filter-items q items 200))
       :on-highlight (fn [item]
                       (when (and item (item :page))
                         (doc/goto bid (item :page))))
       :on-select (fn [item]
                    (set accepted true)
                    (when (and item (item :page))
                      (doc/goto bid (item :page))))
       :on-close (fn []
                   (unless accepted
                     (doc/goto bid orig-page)))})))

(defcmd completion/open-bookmarks "Open bookmarks picker (Orderless + Marginalia)" []
  (prompt :done
    (def bid (cur-buf))
    (when (or (nil? bid) (not= (buf/type bid) :document)) (return :done nil))
    (def bms (map (fn [row]
                    {:id (row :id)
                     :title (row :title)
                     :sub (row :note)
                     :hint (string "p." (row :page))
                     :marginalia (row :note)
                     :page (row :page)})
                  (storage/list-bookmarks bid)))
    (overlay/open
      {:mode :picker
       :preset :compact
       :prompt "Bookmarks"
       :items (fn [q] (orderless-filter-items q bms 100))
       :on-select (fn [item]
                    (when (and (or (table? item) (struct? item)) (item :page))
                      (doc/goto bid (item :page))))})))

(defcmd completion/open-yanks "Open yank history picker (Orderless)" []
  (def yanks (map (fn [row]
                    {:id (row :id)
                     :title (string/replace-all "\n" " " (row :text))
                     :hint (string "p." (row :page))
                     :marginalia (string (length (row :text)) " chars")
                     :text (row :text)})
                  (storage/list-yanks)))
  (overlay/open
    {:mode :picker
     :preset :wide
     :prompt "Yanks"
     :items (fn [q] (orderless-filter-items q yanks 100))
     :on-select (fn [item]
                  (when (and (or (table? item) (struct? item)) (item :text))
                    (input/clipboard-set (item :text))
                    (ui/notify :info (string "Yanked " (length (item :text)) " chars")))) }))

(defcmd help/bindings "Browse all active keybindings with Orderless" []
  (def items (modes/collect-bindings))
  (overlay/open
    {:mode :picker
     :preset :wide
     :prompt "Keybindings"
     :items (fn [q] (orderless-filter-items q items 200))
     :on-select (fn [item]
                  (when (and item (item :title))
                    (ui/notify :info (string (item :title) " -> " (item :sub)))))}))

(defcmd completion/cycle-marginalia "Cycle Marginalia annotation detail (full/compact/hidden)" []
  (overlay/cycle-marginalia))

(bind-overlay "M-A" (fn [_ _] (overlay/cycle-marginalia)))
