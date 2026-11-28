# runtime/ui.janet — Headerbar, Modeline, TOC Sidebar & Zen Mode

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")
(import storage :prefix "")
(import analytics :prefix "")

(def ui/sidebar-state @{})
(def ui/zen-state @{})

(defn- pango-escape [s]
  (->> (string (or s ""))
       (string/replace-all "&" "&amp;")
       (string/replace-all "<" "&lt;")
       (string/replace-all ">" "&gt;")
       (string/replace-all "\"" "&quot;")))

(defn- valid-markup-color [col fallback]
  (def c (if (string? col) col ""))
  (var ok (and (= (length c) 7) (= (c 0) 35)))
  (when ok
    (for i 1 7
      (def ch (c i))
      (unless (or (and (>= ch 48) (<= ch 57))
                  (and (>= ch 97) (<= ch 102))
                  (and (>= ch 65) (<= ch 70)))
        (set ok false))))
  (if ok c fallback))

(defn ui/find-active-chapter
  "Return {:idx :title :start :end} for `page` within `toc`, or nil if empty."
  [toc page pages]
  (if (empty? toc)
    nil
    (do
      (var active-idx 0)
      (var active-entry (toc 0))
      (for i 0 (length toc)
        (def e (toc i))
        (when (<= (e :page) page)
          (set active-idx i)
          (set active-entry e)))
      (def cs (max 1 (active-entry :page)))
      (var ce pages)
      (for i (+ active-idx 1) (length toc)
        (def e (toc i))
        (when (> (e :page) cs)
          (set ce (- (e :page) 1))
          (break)))
      @{:idx active-idx
        :title (active-entry :title)
        :start cs
        :end (max cs ce)})))

(defn ui/refresh-chrome [&opt frame-id]
  (prompt :done
    (def fid (or frame-id (frame/current)))
    (when (nil? fid) (return :done nil))
    (def pid (frame/active-pane fid))
    (def bid (when pid (pane/get-buf pid)))
    (when (nil? bid) (return :done nil))

    (def pal (theme/palette))
    (def c (fn [k] (valid-markup-color (get pal k) (get config/default-base16 k "#9a9a9a"))))
    (def btype (buf/type bid))
    (def btitle (or (buf/title bid) "verso"))
    (def modes-list (mode/list bid))

    # Sync bar theme colors, tick visibility & sidebar width
    (ui/set-progress-colors fid (pal :base02) (pal :base0B) (pal :base07))
    (ui/set-progress-ticks-visible fid (true? (get-opt :header-progress-ticks true)))
    (ui/set-sidebar-width fid (max 180 (or (get-opt :sidebar-width) 260)))

    (def is-reader (= btype :document))
    (unless (get ui/zen-state fid)
      (if is-reader
        (do
          (ui/toggle-topbar fid (true? (get-opt :show-headerline true)))
          (ui/toggle-modeline fid (true? (get-opt :show-modeline true))))
        (do
          (ui/toggle-topbar fid false)
          (ui/toggle-modeline fid false))))

    # Determine Vim state & active minor modes cleanly
    (var vim-state "NORMAL")
    (cond
      (mode/active? bid :visual-mode) (set vim-state "VISUAL")
      (mode/active? bid :caret-mode) (set vim-state "CARET")
      (mode/active? bid :hint-mode) (set vim-state "HINT"))

    (def minor-badges @[])
    (when (get ui/zen-state fid)
      (array/push minor-badges "ZEN"))
    (def recolor-kw (get (or (doc/info bid) @{}) :recolor))
    (when (or (= recolor-kw :dark) (= recolor-kw :sepia))
      (array/push minor-badges (if (= recolor-kw :dark) "DARK" "SEPIA")))
    (each m modes-list
      (unless (or (= m :visual-mode) (= m :caret-mode) (= m :hint-mode)
                  (= m :dark-mode) (= m :sepia-mode)
                  (= m :library-mode) (= m :pdf-mode) (= m :epub-mode) (= m :comic-mode)
                  (= m :log-mode))
        (when-let [spec (get modes/registry m)
                   lbl (spec :modeline)]
          (array/push minor-badges lbl))))

    (def sep (string "<span foreground=\"" (c :base03) "\"> · </span>"))
    (def state-col
      (cond
        (= vim-state "CARET") (c :base08)
        (= vim-state "VISUAL") (c :base09)
        (= vim-state "HINT") (c :base0E)
        true (c :base05)))
    (def vim-mk (string "<span foreground=\"" state-col "\" weight=\"bold\">" (pango-escape vim-state) "</span>"))
    (def minor-mk
      (if (empty? minor-badges)
        ""
        (string sep "<span foreground=\"" (c :base04) "\">" (pango-escape (string/join minor-badges " ")) "</span>")))

    (var segs nil)
    (def hfmt (get-opt :headerline-format :default))
    (if (= btype :document)
      (if-let [info (doc/info bid)]
        (if (info :needs-password)
          (do
            (ui/set-headerline fid btitle "Locked")
            (ui/set-progress fid 0.0)
            (ui/set-progress-ticks fid @[])
            (def major-mk (string "<span foreground=\"" (c :base0A) "\" weight=\"bold\">locked</span>"))
            (set segs @{:left (string major-mk sep vim-mk minor-mk)
                        :center ""
                        :right (string "<span foreground=\"" (c :base0A) "\">Locked</span>")
                        :markup true}))
          (let [p (info :page)
                pages (max 1 (info :pages))
                lbl (or (info :page-label) "")
                major (cond
                        (= (info :kind) :comic) "COMIC"
                        (info :reflowable) "EPUB"
                        true "PDF")
                toc (doc/toc bid)
                chap (ui/find-active-chapter toc p pages)
                chap-title (if chap (chap :title) "")
                title (let [t (or (info :title) "")] (if (empty? t) btitle t))
                pmode (keyword (get-opt :header-progress-mode :book))
                prog
                (if (and (= pmode :chapter) chap)
                  (/ (+ 1 (- p (chap :start))) (max 1 (+ 1 (- (chap :end) (chap :start)))))
                  (/ p pages))
                ticks
                (if (= pmode :chapter)
                  @[]
                  (map (fn [e] (min 1.0 (max 0.0 (/ (- (e :page) 1) (max 1 (- pages 1)))))) toc))
                eta (analytics/book-eta (storage/doc-hash bid) p pages)
                page-part (if (and (not (empty? lbl)) (not= lbl (string p)))
                            (string/format "%d/%d (%s)" p pages lbl)
                            (string/format "%d/%d" p pages))
                zoom-part (string/format "%.0f%%" (* 100 (info :zoom)))
                sstat (when-let [sfn (or commands/search-status-fn (dyn :verso/search-status-fn))] (sfn bid))
                right-spans @[]]
            (when (and sstat (> (get sstat :total 0) 0))
              (array/push right-spans
                          (string "<span foreground=\"" (c :base08) "\" weight=\"bold\">"
                                  (pango-escape (string (max 1 (get sstat :current 1)) "/" (get sstat :total 0)))
                                  "</span>")))
            (when (not (empty? eta))
              (array/push right-spans (string "<span foreground=\"" (c :base04) "\">" (pango-escape eta) "</span>")))
            (array/push right-spans (string "<span foreground=\"" (c :base04) "\">" (pango-escape zoom-part) "</span>"))
            (array/push right-spans (string "<span foreground=\"" (c :base05) "\">" (pango-escape page-part) "</span>"))

            (if (function? hfmt)
              (let [res (hfmt {:frame-id fid :buf-id bid :title title :chapter chap-title :page p :pages pages})]
                (if (or (table? res) (struct? res))
                  (ui/set-headerline fid (or (res :left) title) (or (res :right) chap-title))
                  (ui/set-headerline fid (string res) "")))
              (ui/set-headerline fid title chap-title))

            (ui/set-progress fid (min 1.0 (max 0.0 prog)))
            (ui/set-progress-ticks fid ticks)
            (when (get ui/sidebar-state fid false)
              (ui/set-sidebar fid :toc toc (if chap (chap :idx) -1)))

            (def major-mk (string "<span foreground=\"" (c :base04) "\" weight=\"bold\">" (pango-escape major) "</span>"))
            (set segs
                 @{:left (string major-mk sep vim-mk minor-mk)
                   :center ""
                   :right (string/join right-spans sep)
                   :markup true})))
        (do
          (ui/set-headerline fid btitle "")
          (ui/set-progress fid 0.0)
          (ui/set-progress-ticks fid @[])
          (def major-mk (string "<span foreground=\"" (c :base04) "\" weight=\"bold\">doc</span>"))
          (set segs @{:left (string major-mk sep vim-mk minor-mk) :center "" :right "" :markup true})))
      (let [major (cond
                    (= btitle "*Welcome*") "welcome"
                    (= btitle "*Analytics*") "analytics"
                    (= btitle "*Calibre*") "calibre"
                    (or (= btitle "*Logs*") (= btitle "*Log*")) "log"
                    (= btype :repl) "repl"
                    (or (= btype :grid) (= btype :list)) "library"
                    (= btype :canvas) "canvas"
                    true "text")
            major-mk (string "<span foreground=\"" (c :base04) "\" weight=\"bold\">" (pango-escape major) "</span>")
            right-mk (string "<span foreground=\"" (c :base04) "\">" (pango-escape btitle) "</span>")]
        (if (function? hfmt)
          (let [res (hfmt {:frame-id fid :buf-id bid :title btitle :chapter ""})]
            (if (or (table? res) (struct? res))
              (ui/set-headerline fid (or (res :left) btitle) (or (res :right) ""))
              (ui/set-headerline fid (string res) "")))
          (ui/set-headerline fid btitle ""))
        (ui/set-progress fid 0.0)
        (ui/set-progress-ticks fid @[])
        (when (get ui/sidebar-state fid false)
          (put ui/sidebar-state fid false)
          (ui/set-sidebar fid :none nil))
        (set segs
             @{:left (string major-mk sep vim-mk minor-mk)
               :center ""
               :right right-mk
               :markup true})))

    (def mfmt (get-opt :modeline-format :default))
    (when (function? mfmt)
      (when-let [custom (mfmt segs fid bid)]
        (when (or (table? custom) (struct? custom))
          (set segs (merge segs custom)))))

    (set segs (hook/run-filter :filter-modeline segs fid))
    (ui/set-modeline fid
                     (or (segs :left) "")
                     (or (segs :center) "")
                     (or (segs :right) "")
                     (true? (get segs :markup true)))))

(def ui/refresh-modeline ui/refresh-chrome)

(defn ui/toggle-toc-sidebar [&opt frame-id]
  (when-let [fid (or frame-id (frame/current))]
    (def pid (frame/active-pane fid))
    (def bid (when pid (pane/get-buf pid)))
    (def open? (get ui/sidebar-state fid false))
    (if open?
      (do
        (put ui/sidebar-state fid false)
        (ui/set-sidebar fid :none nil))
      (let [toc (if (and bid (= (buf/type bid) :document)) (doc/toc bid) @[])
            info (when (and bid (= (buf/type bid) :document)) (doc/info bid))
            chap (when info (ui/find-active-chapter toc (info :page) (info :pages)))]
        (put ui/sidebar-state fid true)
        (ui/set-sidebar fid :toc toc (if chap (chap :idx) -1))))))

(defcmd ui/toggle-zen "Toggle Zen mode (hide or restore the bars and fullscreen)" [&opt frame-id]
  (when-let [fid (or frame-id (frame/current))]
    (if-let [saved (get ui/zen-state fid)]
      (do
        (put ui/zen-state fid nil)
        (ui/toggle-topbar fid (true? (get saved :topbar true)))
        (ui/toggle-modeline fid (true? (get saved :modeline true)))
        (ui/toggle-repl fid (true? (get saved :repl false)))
        (if (true? (get saved :sidebar false))
          (let [pid (frame/active-pane fid)
                bid (when pid (pane/get-buf pid))]
            (if (and bid (= (buf/type bid) :document))
              (let [toc (doc/toc bid)
                    info (doc/info bid)
                    chap (when info (ui/find-active-chapter toc (info :page) (info :pages)))]
                (put ui/sidebar-state fid true)
                (ui/set-sidebar fid :toc toc (if chap (chap :idx) -1)))
              (do
                (put ui/sidebar-state fid false)
                (ui/set-sidebar fid :none nil))))
          (do
            (put ui/sidebar-state fid false)
            (ui/set-sidebar fid :none nil)))
        (frame/set-fullscreen fid (true? (get saved :fullscreen false)))
        (hook/run :on-zen-toggle fid false)
        (ui/refresh-chrome fid)
        (ui/notify :info "Zen mode OFF" {:timeout-ms 1000}))
      (let [cs (frame/chrome-state fid)]
        (put ui/zen-state fid (or cs @{:topbar true :modeline true :sidebar false :repl false :fullscreen false}))
        (ui/toggle-topbar fid false)
        (ui/toggle-modeline fid false)
        (put ui/sidebar-state fid false)
        (ui/set-sidebar fid :none nil)
        (ui/toggle-repl fid false)
        (when (true? (get-opt :zen-fullscreen true))
          (frame/set-fullscreen fid true))
        (hook/run :on-zen-toggle fid true)
        (ui/refresh-chrome fid)
        (ui/notify :info "Zen mode ON" {:timeout-ms 1000})))))

(hook/add :on-opt-change :ui-chrome-opts
  (fn [k _v]
    (cond
      (or (= k :show-headerline) (= k :show-modeline))
      (each fid (frame/list)
        (ui/refresh-chrome fid))

      (or (= k :header-progress-ticks) (= k :sidebar-width) (= k :header-progress-mode))
      (ui/refresh-chrome)))
  {:priority 70})

(hook/add :on-page-turn :ui-chrome (fn [_buf-id _page] (ui/refresh-chrome)) {:priority 90})

# View resize refit: the native view only reports its allocation; policy lives here.
(hook/add :on-doc-resize :ui-view-refit
  (fn [bid w _h old-w]
    (when (and (> old-w 32) (true? (get-opt :auto-resize-on-window true)))
      (def info (or (doc/info bid) @{}))
      (def page (max 1 (or (get info :page) 1)))
      (def frac (max 0 (min 0.99
                  (/ (or (get info :y-offset) 0)
                     (max 1 (get (or (doc/page-size bid page) @{}) :h 1))))))
      # Preserve the user's zoom and position proportionally; re-fitting to a
      # config default here would discard manual zoom/scroll on every resize.
      (doc/set-zoom bid (max 0.25 (min 5.0
                        (* (or (get info :zoom) 1) (/ w old-w)))))
      (doc/goto bid page)
      (doc/scroll bid 0 (* frac (get (or (doc/page-size bid page) @{}) :h 1))
                  {:smooth false})
      (ui/refresh-chrome)))
  {:priority 60})
(hook/add :on-buf-switch :ui-chrome
  (fn [buf-id]
    (when-let [fid (frame/current)]
      (when-let [t (buf/title buf-id)]
        (frame/set-title fid t))
      (ui/refresh-chrome fid))
    # A definition popup belongs to the document that produced it; leaving that
    # buffer must not leave a stale card floating over the next one.
    (ui/popover-hide))
  {:priority 90})
(hook/add :on-doc-open :ui-chrome (fn [_buf-id _path] (ui/refresh-chrome)) {:priority 90})
(hook/add :on-mode-change :ui-chrome (fn [_buf-id _m _on] (ui/refresh-chrome)) {:priority 90})
(hook/add :on-theme-change :ui-chrome (fn [_t] (ui/refresh-chrome)) {:priority 90})
(hook/add :on-header-refresh :ui-chrome (fn [] (ui/refresh-chrome)) {:priority 90})
