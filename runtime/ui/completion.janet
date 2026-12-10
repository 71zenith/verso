# runtime/ui/completion.janet — Completion Picker, Out-of-Order Matching & Debounced Chapter-Grouped Search

(import core/hooks :prefix "")
(import core/scope :prefix "")
(import core/async :prefix "")
(import core/commands :prefix "")
(import core/modes :prefix "")
(import core/config :prefix "")
(import workspace/storage :prefix "")
(import ui/log :prefix "")
(import ui/overlay :prefix "")
(import core/util :prefix "")
(import core/history :prefix "")
(import workspace/open :prefix "")
(import workspace/clipboard :prefix "")

(def completion/search-state @{})
(var completion/search-timer nil)
(var completion/search-timer-scope nil)
(var completion/search-handle nil)
(defn- cur-buf []
  (when-let [fid (frame/window/current)
             pid (frame/focus/pane fid)]
    (pane/buffer/get pid)))

(defn completion/record-usage
  "Record a completion pick for ITEM-KEY under frecency SCOPE."
  [scope item-key]
  (when (and scope item-key (not (empty? (string item-key))))
    (def s (string scope))
    (def k (string item-key))
    (history/push :completion k {:scope s :item-key k} s)))

(defn completion/frecency-map
  "Build a `{item-key -> frecency-score}` lookup table for completion SCOPE."
  [scope]
  (def now (os/time))
  (def fmap @{})
  (each r (history/list :completion nil (string scope))
    (def age-days (/ (max 0 (- now (get r :last_used now))) 86400.0))
    (def score (* (get r :use_count 1) (/ 1.0 (+ 1.0 age-days))))
    (def k (string (get (history/payload r) :item-key (history/value r (string scope)))))
    (put fmap k score))
  fmap)

(defn completion/rank-items
  "Filter and rank ITEMS by orderless match against QUERY combined with frecency under SCOPE (capped by LIMIT)."
  [scope query items &opt limit key-fn]
  (def lim (or limit 120))
  (if (empty? items)
    @[]
    (let [kf (or key-fn (fn [it] (string (or (get it :frec-key) (get it :id) (get it :title) ""))))
          fmap (completion/frecency-map scope)]
      (if (empty? query)
        (let [dec @[]]
          (for i 0 (length items)
            (def it (items i))
            (array/push dec @{:idx i :frec (get fmap (kf it) 0) :item it}))
          (sort dec (fn [a b]
                      (or (> (a :frec) (b :frec))
                          (and (= (a :frec) (b :frec)) (< (a :idx) (b :idx))))))
          (map |($ :item) (array/slice dec 0 (min lim (length dec)))))
        (let [matches (orderless/filter/apply query items {:key :title :limit lim})
              dec @[]]
          (for i 0 (length matches)
            (def m (matches i))
            (def f (get fmap (kf (m :item)) 0))
            (def total (+ (m :score) (* 120.0 (math/log (+ 1.0 f)))))
            (array/push dec @{:idx i :score total :item (m :item)}))
          (sort dec (fn [a b]
                      (or (> (a :score) (b :score))
                          (and (= (a :score) (b :score)) (< (a :idx) (b :idx))))))
          (map |($ :item) (array/slice dec 0 (min lim (length dec)))))))))

(defn- orderless-filter-items [query items &opt limit]
  (if (empty? query)
    items
    (map |($ :item) (orderless/filter/apply query items {:key :title :limit (or limit 120)}))))

# ---------- Command Prompt (out-of-order matching + metadata + frecency) ----------

(defcmd command-prompt "Open the command prompt (M-x)" []
  (def all-cmds (commands/list))
  (overlay/session/open
    {:mode :picker
     :preset :compact
     :prompt ""
     :items (fn [q] (completion/rank-items "command-prompt" q all-cmds 120))
     :on-select (fn [item]
                  (when (or (table? item) (struct? item))
                    (completion/record-usage "command-prompt" (item :id))
                    (commands/invoke-interactive (item :id))))}))

# ---------- Theme Picker with Live Preview (Frecency) ----------

(defcmd theme/select "Choose theme with live preview" []
  (def orig-theme (theme/canonical-name (get-opt :theme/name :dark)))
  (def items
    (map (fn [k]
           (def t (get theme/registry k))
           {:id k
            :title (string k)
            :sub (string "recolor=" (or (t :recolor) :none))
            :meta (string (or (t :base00) "") " · " (or (t :recolor) :none))})
         (sort (map keyword (keys theme/registry)) |(< (string $0) (string $1)))))
  (var accepted false)
  (overlay/session/open
    {:mode :picker
     :preset :compact
     :prompt ""
     :items (fn [q] (completion/rank-items "theme" q items 40))
     :on-highlight (fn [item] (when (and item (item :id)) (theme/load (item :id) true)))
     :on-select (fn [item]
                  (set accepted true)
                  (when (and item (item :id))
                    (completion/record-usage "theme" (string (item :id)))
                    (theme/load (item :id))))
     :on-close (fn [] (unless accepted (theme/load orig-theme true)))}))

# ---------- Buffer Switchers (Clean vs All) ----------

(defn- buffer-picker-items [include-internal?]
  (def out @[])
  (each bid (buf/lifecycle/list)
    (def internal? (buf/state/internal? bid))
    (when (or include-internal? (not internal?))
      (def btype (buf/state/type bid))
      (def info (when (= btype :document) (doc/state/info bid)))
      (def hint (string btype))
      (def meta
        (cond
          info (string/format "p.%d/%d · %.0f%%" (info :page) (info :pages) (* 100 (info :zoom)))
          internal? "internal"
          (string btype)))
      (array/push out {:id bid
                       :frec-key (or (buf/state/title bid) (string "buf-" bid))
                       :title (or (buf/state/title bid) (string "buf-" bid))
                       :hint hint
                       :meta meta})))
  out)

(defn- open-buffer-picker [prompt-str include-internal?]
  (def fid (frame/window/current))
  (def pid (when fid (frame/focus/pane fid)))
  (def orig-bid (when pid (pane/buffer/get pid)))
  (def items (buffer-picker-items include-internal?))
  (var accepted false)
  (overlay/session/open
    {:mode :picker
     :preset :compact
     :prompt prompt-str
     :items (fn [q] (completion/rank-items "buffer" q items 100))
     :on-highlight (fn [item] (when (and pid item (item :id)) (pane/buffer/set pid (item :id))))
     :on-select (fn [item]
                  (set accepted true)
                  (when (and pid item (item :id))
                    (completion/record-usage "buffer" (or (item :frec-key) (item :title)))
                    (pane/buffer/set pid (item :id))))
     :on-close (fn [] (when (and (not accepted) pid orig-bid) (pane/buffer/set pid orig-bid)))}))

(defcmd completion/open-buffers "Switch user/document buffer (SPC b b)" [] (open-buffer-picker "" false))
(defcmd completion/open-all-buffers "Switch buffer including *Welcome*/*Log*/*Analytics*/*Library* (SPC b a)" []
  (open-buffer-picker "" true))

(defcmd completion/open-recents "Open recent documents picker" []
  (def fid (frame/window/current))
  (def pid (when fid (frame/focus/pane fid)))
  (def recs
    (map (fn [r]
           {:id (r :path)
            :title (or (r :title) (r :path))
            :hint "RECENT"
            :meta (string/format "p.%d · %s" (get r :page 1) (r :path))
            :path (r :path)})
         (storage/list-recent-docs 60)))
  (overlay/session/open
    {:mode :picker
     :preset :wide
     :prompt ""
     :items (fn [q] (completion/rank-items "file" q recs 120))
     :on-select (fn [item]
                  (when (and (or (table? item) (struct? item)) (item :path))
                    (completion/record-usage "file" (item :path))
                    (open/resolve (item :path) {:target-pid pid :kind :document})))}))

# ---------- Unified Switcher (SPC , : buffers, recents, bookmarks) ----------

(defcmd completion/open-unified-switcher "Unified switcher: b buffers, r recents, m bookmarks" []
  (def fid (frame/window/current))
  (def pid (when fid (frame/focus/pane fid)))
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
      (def bufs (completion/rank-items "buffer" q (buffer-picker-items false) 30))
      (when (> (length bufs) 0)
        (array/push res {:id :_hdr_buf :title "BUFFERS" :group-header true})
        (each b bufs (array/push res (merge b {:kind :buffer})))))
    (when (or (= prefix :all) (= prefix :recents))
      (def recs-raw
        (map (fn [r]
               {:id (r :path)
                :kind :recent
                :title (or (r :title) (r :path))
                :hint "RECENT"
                :meta (string/format "p.%d · %s" (get r :page 1) (r :path))
                :path (r :path)})
             (storage/list-recent-docs 40)))
      (def recs (completion/rank-items "file" q recs-raw 30))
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
                :meta (or (r :doc_title) (r :path) "")
                :path (r :path)
                :page (r :page)})
             (storage/list-all-bookmarks 50)))
      (def bms (completion/rank-items "bookmark" q bms-raw 30))
      (when (> (length bms) 0)
        (array/push res {:id :_hdr_bm :title "BOOKMARKS" :group-header true})
        (each m bms (array/push res m))))
    res)
  (overlay/session/open
    {:mode :picker
     :preset :wide
     :prompt ""
     :items (fn [q] (build-all q))
     :on-select (fn [item]
                  (when (and pid (or (table? item) (struct? item)) (not (item :group-header)))
                    (cond
                      (= (item :kind) :buffer)
                      (do
                        (completion/record-usage "buffer" (or (item :frec-key) (item :title)))
                        (pane/buffer/set pid (item :id)))
                      (= (item :kind) :recent)
                      (when (item :path)
                        (completion/record-usage "file" (item :path))
                        (open/resolve (item :path) {:target-pid pid :kind :document}))
                      (= (item :kind) :bookmark)
                      (when (item :path)
                        (completion/record-usage "bookmark" (string (item :id)))
                        (let [res (open/resolve (item :path) {:target-pid pid :kind :document})]
                          (when (number? res)
                            (doc/navigation/goto res (item :page))))))))}))

# ---------- Debounced Chapter-Grouped Live Search ----------

(defn- apply-search-highlights [buf-id hits active-idx]
  (def pal (theme/palette))
  (def active-col (string (get pal :base09 "#ffaf00") "58"))
  (def other-col (string (get pal :base0D "#5faf5f") "34"))
  (def show-all (true? (get-opt :search/highlight-all true)))
  (def ops @[])
  (for i 0 (length hits)
    (when (or show-all (= i active-idx))
      (let [h (hits i)
            b (h :bbox)
            col (if (= i active-idx) active-col other-col)]
        (array/push ops [:rect (h :page) (b 0) (b 1) (max 1 (- (b 2) (b 0))) (max 1 (- (b 3) (b 1))) col]))))
  (overlay/layer/draw buf-id :search ops))

(defn completion/chapter-for-page
  "Return the chapter title in TOC enclosing PAGE, or \"Document\" if none."
  [toc page]
  (var chap "Document")
  (each entry toc (when (<= (entry :page) page) (set chap (entry :title))))
  chap)

(defn completion/group-search-hits
  "Convert document search HITS into picker items grouped by chapter headings from TOC."
  [toc hits]
  (def items @[])
  (var last-chap nil)
  (for i 0 (length hits)
    (let [h (hits i)
          chap (completion/chapter-for-page toc (h :page))]
      (unless (= chap last-chap)
        (set last-chap chap)
        (array/push items {:id (string "_chap_" chap "_" i) :title chap :group-header true}))
      (array/push items {:id h
                         :idx i
                         :title (string/trim (h :snippet))
                         :hint (string "p." (h :page))
                         :meta chap
                         :hit h})))
  items)

(defn completion/search-status-for-buf
  "Return {:current 1-based :total count :query q} for `buf-id`, or nil when no hits."
  [buf-id]
  (when-let [st (get completion/search-state buf-id)
             hits (get st :hits)]
    (def n (length hits))
    (when (> n 0)
      {:current (+ 1 (max 0 (min (- n 1) (or (get st :idx) 0)))) :total n :query (get st :query "")})))

(setdyn :verso/search-status-fn completion/search-status-for-buf)
(set commands/search-status-fn completion/search-status-for-buf)
(defn- cancel-search-job []
  (when completion/search-handle
    (try (async/cancel completion/search-handle) ([_ _] nil))
    (set completion/search-handle nil)))

(defn completion/clear-search-quiet
  "Clear active search state and highlights on `target-bid` without toast notification."
  [&opt target-bid]
  (when-let [bid (or target-bid (cur-buf))]
    (cancel-search-job)
    (def had? (not (nil? (get completion/search-state bid))))
    (put completion/search-state bid nil)
    (when (= (buf/state/type bid) :document) (overlay/layer/draw bid :search @[]))
    (when had? (hook/run :on-header-refresh))
    had?))

(defn completion/jump-to-search-hit
  "Navigate document BUF-ID to search hit IDX (wrapping per `:search/wrap`) and redraw highlights."
  [buf-id idx]
  (when-let [st (get completion/search-state buf-id)
             hits (st :hits)]
    (when (> (length hits) 0)
      (def n (length hits))
      (def next-idx
        (if (true? (get-opt :search/wrap true))
          (mod (+ idx n) n)
          (max 0 (min (- n 1) idx))))
      (put st :idx next-idx)
      (def hit (hits next-idx))
      (doc/navigation/goto buf-id (hit :page))
      (apply-search-highlights buf-id hits next-idx)
      (hook/run :on-header-refresh))))
(defcmd completion/clear-search "Clear search highlights on active document" []
  (when-let [bid (cur-buf)] (completion/clear-search-quiet bid)))

(defn- cancel-search-timer []
  (cancel-search-job)
  (when completion/search-timer
    (when completion/search-timer-scope
      (scope/unregister completion/search-timer-scope completion/search-timer))
    (try (sys/timer/cancel completion/search-timer) ([_ _] nil))
    (set completion/search-timer nil)
    (set completion/search-timer-scope nil)))
(defcmd completion/open-search "Live debounced chapter-grouped search with preview" []
  (prompt :done
    (def bid (cur-buf))
    (when (or (nil? bid) (not= (buf/state/type bid) :document))
      (ui/notification/send :warn "Search is available in document buffers")
      (return :done nil))
    (def orig-info (doc/state/info bid))
    (def orig-page (if orig-info (orig-info :page) 1))
    (def orig-y (if orig-info (orig-info :y-offset) 0.0))
    (def toc (doc/content/toc bid))
    (var accepted false)
    (var seq-id 0)
    (overlay/session/open
      {:mode :search
       :preset :wide
       :prompt ""
       :items @[]
       :on-change (fn [query]
                    (cancel-search-timer)
                    (+= seq-id 1)
                    (def my-seq seq-id)
                    (if (empty? query)
                      (do
                        (put completion/search-state bid nil)
                        (overlay/layer/draw bid :search @[])
                        (overlay/items/set @[] "[0/0]")
                        (hook/run :on-header-refresh))
                      (let [delay-ms (max 0 (or (get-opt :search/debounce-ms) 200))
                            opts @{:case-mode (keyword (get-opt :search/case-mode :smart))
                                   :regex (true? (get-opt :search/regex))
                                   :max-results (min 5000 (max 1 (math/round (or (get-opt :search/max-results 5000) 5000))))}
                            sid (scope/ensure :buffer bid :global)]
                        (set completion/search-timer-scope sid)
                        (set completion/search-timer
                             (scope/timer sid delay-ms
                               (fn []
                                 (set completion/search-timer nil)
                                 (set completion/search-timer-scope nil)
                                 (cancel-search-job)
                                 (var sh nil)
                                 (set sh
                                   (async/run
                                     @{:name (string "doc-search:" bid)
                                       :scope (scope/ensure :buffer bid :global)
                                       :fn (fn [ctrl]
                                             ((ctrl :on-cancel) (fn []
                                                                  (when (= completion/search-handle sh)
                                                                    (set completion/search-handle nil))))
                                             (let [jid (doc/search/run bid query opts
                                                         (fn [hits] ((ctrl :done) hits)))]
                                               (when (number? jid) ((ctrl :attach-job) jid))))}
                                     (fn [ares]
                                       (when (= completion/search-handle sh)
                                         (set completion/search-handle nil))
                                       (when (and (ares :ok) (= my-seq seq-id))
                                         (let [hits (or (ares :value) @[])]
                                           (if (> (length hits) 0)
                                             (put completion/search-state bid @{:query query :hits hits :idx 0})
                                             (put completion/search-state bid nil))
                                           (when (overlay/state/open?)
                                             (def grouped (completion/group-search-hits toc hits))
                                             (overlay/items/set grouped
                                               (if (> (length hits) 0)
                                                 (string "[1/" (length hits) "]")
                                                 "[0/0]")))
                                           (if (> (length hits) 0)
                                             (apply-search-highlights bid hits 0)
                                             (overlay/layer/draw bid :search @[]))
                                           (hook/run :on-header-refresh))))))
                                 (unless (async/cancelled? sh)
                                   (set completion/search-handle sh))))))))
       :on-highlight (fn [item]
                       (when (and item (item :hit))
                         (def h (item :hit))
                         (doc/navigation/goto bid (h :page))
                         (when-let [st (get completion/search-state bid)]
                           (put st :idx (or (item :idx) 0))
                           (apply-search-highlights bid (st :hits) (or (item :idx) 0))
                           (hook/run :on-header-refresh))))
       :on-select (fn [item]
                    (cancel-search-timer)
                    (set accepted true)
                    (if (and (or (table? item) (struct? item)) (item :hit))
                      (let [h (item :hit)]
                        (when-let [st (get completion/search-state bid)]
                          (put st :idx (or (item :idx) 0))
                          (apply-search-highlights bid (st :hits) (or (item :idx) 0)))
                        (doc/navigation/goto bid (h :page))
                        (hook/run :on-header-refresh))
                      (when-let [st (get completion/search-state bid)]
                        (when (> (length (st :hits)) 0)
                          (completion/jump-to-search-hit bid 0)))))
       :on-close (fn []
                   (cancel-search-timer)
                   (+= seq-id 1)
                   (unless accepted
                     (put completion/search-state bid nil)
                     (doc/navigation/goto bid orig-page orig-y)
                     (overlay/layer/draw bid :search @[])
                     (hook/run :on-header-refresh)))})))
(defcmd completion/search-next "Jump to next search match" []
  (when-let [bid (cur-buf)
             st (get completion/search-state bid)]
    (completion/jump-to-search-hit bid (+ (st :idx) 1))))

(defcmd completion/search-prev "Jump to previous search match" []
  (when-let [bid (cur-buf)
             st (get completion/search-state bid)]
    (completion/jump-to-search-hit bid (- (st :idx) 1))))

# ---------- TOC Outline Jump, Bookmarks, Clipboard Ring & Help Bindings ----------

(defcmd completion/open-toc-jump "Jump to TOC chapter with live preview" []
  (prompt :done
    (def bid (cur-buf))
    (when (or (nil? bid) (not= (buf/state/type bid) :document)) (return :done nil))
    (def info (doc/state/info bid))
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
           :meta (string "Level " lvl)
           :page (e :page)})
        (when-let [ch (get e :children)] (when (> (length ch) 0) (flatten-toc ch (+ lvl 1))))))
    (flatten-toc (doc/content/toc bid) 1)
    (var accepted false)
    (overlay/session/open
      {:mode :picker
       :preset :wide
       :items (fn [q] (completion/rank-items (string "toc:" (or (info :path) bid)) q items 200))
       :on-highlight (fn [item]
                       (when (and item (item :page))
                         (doc/navigation/goto bid (item :page))))
       :on-select (fn [item]
                    (set accepted true)
                    (when (and item (item :page))
                      (completion/record-usage (string "toc:" (or (info :path) bid)) (string (item :id)))
                      (doc/navigation/goto bid (item :page))))
       :on-close (fn [] (unless accepted (doc/navigation/goto bid orig-page orig-y)))})))

(defcmd completion/open-bookmarks "Open bookmarks picker" []
  (prompt :done
    (def bid (cur-buf))
    (when (or (nil? bid) (not= (buf/state/type bid) :document)) (return :done nil))
    (def bms (map (fn [row]
                    {:id (row :id)
                     :title (row :title)
                     :sub (row :note)
                     :hint (string "p." (row :page))
                     :meta (row :note)
                     :page (row :page)})
                  (storage/list-bookmarks bid)))
    (overlay/session/open
      {:mode :picker
       :preset :compact
       :items (fn [q] (completion/rank-items "bookmark" q bms 100))
       :on-select (fn [item]
                    (when (and (or (table? item) (struct? item)) (item :page))
                      (completion/record-usage "bookmark" (string (item :id)))
                      (doc/navigation/goto bid (item :page))))})))

(defcmd completion/open-clipboard-ring "Open clipboard ring picker" []
  (def clipboard-entries (map (fn [row]
                    {:id (row :id)
                     :title (string/replace-all "\n" " " (row :text))
                     :hint (string "p." (row :page))
                     :meta (string (length (row :text)) " chars")
                     :text (row :text)})
                  (clipboard/ring/list)))
  (overlay/session/open
    {:mode :picker
     :preset :wide
     :items (fn [q] (orderless-filter-items q clipboard-entries 100))
     :on-select (fn [item]
                  (when (and (or (table? item) (struct? item)) (item :text))
                    (clipboard/set (item :text))
                    (ui/notification/send :info (string "Copied " (length (item :text)) " chars")))) }))

(defcmd help/bindings "Browse all active keybindings" []
  (def items (modes/collect-bindings))
  (overlay/session/open
    {:mode :picker
     :preset :wide
     :items (fn [q] (orderless-filter-items q items 200))
     :on-select (fn [item]
                  (when (and item (item :title))
                    (ui/notification/send :info (string (item :title) " -> " (item :sub)))))}))

(defn- path-dirname [p]
  (def clean (if (= p "/") "/" (string/trimr p "/")))
  (def slashes (or (string/find-all "/" clean) @[]))
  (cond
    (empty? slashes) "."
    (= (last slashes) 0) "/"
    true (string/slice clean 0 (last slashes))))

(defn- is-supported-doc? [name]
  (def lo (string/ascii-lower name))
  (or (string/has-suffix? ".pdf" lo)
      (string/has-suffix? ".epub" lo)
      (string/has-suffix? ".cbz" lo)
      (string/has-suffix? ".zip" lo)))

(defn file/open-browser
  "Open the directory file browser starting at START-DIR via `open/resolve`."
  [&opt start-dir]
  (open/resolve start-dir {:kind :directory}))
(defn file/open-browser-impl
  "Interactive directory picker implementation rooted at START-DIR."
  [&opt start-dir]
  (def bid (cur-buf))
  (def doc-dir
    (when (and bid (= (buf/state/type bid) :document))
      (when-let [info (doc/state/info bid) p (info :path)] (path-dirname p))))
  (def raw-dir (util/expand-home (or start-dir doc-dir (os/getenv "HOME") "/")))
  (def dir
    (if (= :directory ((or (os/stat raw-dir) {}) :mode))
      (if (= raw-dir "/") "/" (string/trimr raw-dir "/"))
      (or (os/getenv "HOME") "/")))
  (def all-entries @[])
  (when (not= dir "/")
    (def pdir (path-dirname dir))
    (array/push all-entries
      {:id pdir
       :frec-key pdir
       :title "../"
       :sub "Parent directory"
       :hint "DIR"
       :path pdir
       :dir? true
       :dot? false}))
  (def names (try (sort (os/dir dir)) ([_ _] @[])))
  (def dirs @[])
  (def priority-files @[])
  (def other-files @[])
  (each nm names
    (def full (if (= dir "/") (string "/" nm) (string dir "/" nm)))
    (def st (try (os/stat full) ([_ _] nil)))
    (def dot? (string/has-prefix? "." nm))
    (when st
      (if (= (st :mode) :directory)
        (array/push dirs
          {:id full
           :frec-key full
           :title (string nm "/")
           :hint "DIR"
           :path full
           :dir? true
           :dot? dot?})
        (let [sz (or (st :size) 0)
              sz-str (cond
                       (>= sz (* 1024 1024)) (string/format "%.1f MB" (/ sz 1048576.0))
                       (>= sz 1024) (string/format "%.0f KB" (/ sz 1024.0))
                       true (string sz " B"))
              rec {:id full
                   :frec-key full
                   :title nm
                   :hint (if (is-supported-doc? nm) "DOC" "FILE")
                   :meta sz-str
                   :path full
                   :dir? false
                   :dot? dot?}]
          (if (is-supported-doc? nm)
            (array/push priority-files rec)
            (array/push other-files rec))))))
  (array/concat all-entries dirs priority-files other-files)
  (def fid (frame/window/current))
  (def pid (when fid (frame/focus/pane fid)))
  (overlay/session/open
    {:mode :picker
     :preset :wide
     :items (fn [q]
              (def show-dot? (string/has-prefix? "." (string/trim q)))
              (def visible (if show-dot? all-entries (filter |(not ($ :dot?)) all-entries)))
              (completion/rank-items "file" q visible 160))
     :on-select (fn [item]
                  (cond
                    (and (or (table? item) (struct? item)) (item :dir?))
                    (file/open-browser (item :path))
                    (and (or (table? item) (struct? item)) (item :path))
                    (do
                      (completion/record-usage "file" (item :path))
                      (open/resolve (item :path) {:target-pid pid :kind :document}))
                    (string? item)
                    (let [p (util/expand-home (string/trim item))
                          full (if (string/has-prefix? "/" p) p (if (= dir "/") (string "/" p) (string dir "/" p)))
                          st (try (os/stat full) ([_ _] nil))]
                      (cond
                        (nil? st)
                        (ui/notification/send :warn (string "Path does not exist: " full))
                        (= (st :mode) :directory)
                        (file/open-browser full)
                        (= (st :mode) :file)
                        (do
                          (completion/record-usage "file" full)
                          (open/resolve full {:target-pid pid :kind :document}))
                        :else
                        (ui/notification/send :warn (string "Not a file or directory: " full))))))}))

(defcmd file/picker "Open in-app file picker (directories and documents)" [&opt start-dir]
  (file/open-browser-impl start-dir))

# Usage-based command aliases (preserve original `completion/*` names as compatibility surface).
(commands/alias "command/prompt" "command-prompt")
(commands/alias "buf/switch" "completion/open-buffers")
(commands/alias "buf/switch-all" "completion/open-all-buffers")
(commands/alias "file/recent" "completion/open-recents")
(commands/alias "switcher/open" "completion/open-unified-switcher")
(commands/alias "search/clear" "completion/clear-search")
(commands/alias "search/open" "completion/open-search")
(commands/alias "search/next" "completion/search-next")
(commands/alias "search/prev" "completion/search-prev")
(commands/alias "doc/toc-jump" "completion/open-toc-jump")
(commands/alias "bookmark/jump" "completion/open-bookmarks")
(commands/alias "clipboard/pick" "completion/open-clipboard-ring")

(open/register :directory
  (fn [p _o] (file/open-browser-impl p))
  (fn [p] (and (string? p) (= :directory (get (or (os/stat p) {}) :mode)))))

