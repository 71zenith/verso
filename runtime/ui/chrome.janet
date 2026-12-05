# runtime/ui/chrome.janet — Headerbar, Modeline, TOC Sidebar & Zen Mode

(import core/hooks :prefix "")
(import core/commands :prefix "")
(import core/modes :prefix "")
(import core/config :prefix "")
(import workspace/storage :prefix "")
(import workspace/analytics :prefix "")
(import ui/log :prefix "")
(import workspace/repl :prefix "")
(import workspace/library :prefix "")
(import core/util :prefix "")

(def ui/sidebar-state @{})
(def ui/zen-state @{})
(defn ui/find-active-chapter "Return {:idx :title :start :end} for `page` within `toc`, or nil if empty."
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
      @{:idx active-idx :title (active-entry :title) :start cs :end (max cs ce)})))

# ---------- modeline providers ----------
# Each BufType branch is a provider returning {:left :center :right :markup}.
# `ui/refresh-chrome` only composes them: base provider -> segment providers
# (e.g. TTS) -> :modeline-format -> :filter-modeline hooks.

(def ui/modeline-providers @{})
(def ui/modeline-segment-providers @[])
(defn ui/register-modeline-provider
  "Register modeline segment PROVIDER callback for buffer type BUF-TYPE."
  [buf-type provider]
  (put ui/modeline-providers (keyword buf-type) provider))

(defn ui/register-modeline-segment-provider
  "Append an extra segment PROVIDER callback to the modeline renderer pipeline."
  [provider]
  (array/push ui/modeline-segment-providers provider))
(defn- ui/clear-sidebar [ctx]
  (def fid (ctx :frame))
  (when (get ui/sidebar-state fid false)
    (put ui/sidebar-state fid false)
    (ui/sidebar/set fid :none nil)))

(defn- ui/num-span [pal lbl n col]
  (string "<span foreground=\"" (util/valid-css-color (pal :base04) (get config/default-base16 :base04 "#9a9a9a")) "\">"
          (util/pango-escape lbl) " </span>"
          "<span foreground=\"" col "\" weight=\"bold\">" (string n) "</span>"))

(defn- ui/document-modeline [ctx]
  (def fid (ctx :frame))
  (def bid (ctx :buf))
  (def pal (ctx :pal))
  (def btitle (ctx :btitle))
  (def sep (ctx :sep))
  (def vim-mk (ctx :vim-mk))
  (def minor-mk (ctx :minor-mk))
  (def hfmt (ctx :hfmt))
  (if-let [info (doc/state/info bid)]
    (if (info :needs-password)
      (do
        (ui/headerline/set fid btitle "Locked")
        (ui/progress/set fid 0.0)
        (ui/progress/ticks-set fid @[])
        (def major-mk (string "<span foreground=\"" (util/valid-css-color (pal :base0A) (get config/default-base16 :base0A "#9a9a9a")) "\" weight=\"bold\">locked</span>"))
        @{:left (string major-mk sep vim-mk minor-mk)
          :center ""
          :right (string "<span foreground=\"" (util/valid-css-color (pal :base0A) (get config/default-base16 :base0A "#9a9a9a")) "\">Locked</span>")
          :markup true})
      (let [p (info :page)
            pages (max 1 (info :pages))
            lbl (or (info :page-label) "")
            major (cond
                    (= (info :kind) :comic) "COMIC"
                    (info :reflowable) "EPUB"
                    true "PDF")
            toc (doc/content/toc bid)
            chap (ui/find-active-chapter toc p pages)
            chap-title (if chap (chap :title) "")
            title (let [t (or (info :title) "")] (if (empty? t) btitle t))
            pmode (keyword (get-opt :ui/header/progress-mode :book))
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
                      (string "<span foreground=\"" (util/valid-css-color (pal :base08) (get config/default-base16 :base08 "#9a9a9a")) "\" weight=\"bold\">"
                              (util/pango-escape (string (max 1 (get sstat :current 1)) "/" (get sstat :total 0)))
                              "</span>")))
        (when (not (empty? eta))
          (array/push right-spans (string "<span foreground=\"" (util/valid-css-color (pal :base04) (get config/default-base16 :base04 "#9a9a9a")) "\">" (util/pango-escape eta) "</span>")))
        (array/push right-spans (string "<span foreground=\"" (util/valid-css-color (pal :base04) (get config/default-base16 :base04 "#9a9a9a")) "\">" (util/pango-escape zoom-part) "</span>"))
        (array/push right-spans (string "<span foreground=\"" (util/valid-css-color (pal :base05) (get config/default-base16 :base05 "#9a9a9a")) "\">" (util/pango-escape page-part) "</span>"))
        (if (function? hfmt)
          (let [res (hfmt {:frame-id fid :buf-id bid :title title :chapter chap-title :page p :pages pages})]
            (if (or (table? res) (struct? res))
              (ui/headerline/set fid (or (res :left) title) (or (res :right) chap-title))
              (ui/headerline/set fid (string res) "")))
          (ui/headerline/set fid title chap-title))
        (ui/progress/set fid (min 1.0 (max 0.0 prog)))
        (ui/progress/ticks-set fid ticks)
        (when (get ui/sidebar-state fid false) (ui/sidebar/set fid :toc toc (if chap (chap :idx) -1)))
        (def major-mk (string "<span foreground=\"" (util/valid-css-color (pal :base04) (get config/default-base16 :base04 "#9a9a9a")) "\" weight=\"bold\">" (util/pango-escape major) "</span>"))
        @{:left (string major-mk sep vim-mk minor-mk)
          :center ""
          :right (string/join right-spans sep)
          :markup true}))
    (do
      (ui/headerline/set fid btitle "")
      (ui/progress/set fid 0.0)
      (ui/progress/ticks-set fid @[])
      (def major-mk (string "<span foreground=\"" (util/valid-css-color (pal :base04) (get config/default-base16 :base04 "#9a9a9a")) "\" weight=\"bold\">doc</span>"))
      @{:left (string major-mk sep vim-mk minor-mk) :center "" :right "" :markup true})))

(defn- ui/simple-modeline [ctx]
  (def fid (ctx :frame))
  (def bid (ctx :buf))
  (def pal (ctx :pal))
  (def btitle (ctx :btitle))
  (def sep (ctx :sep))
  (def vim-mk (ctx :vim-mk))
  (def minor-mk (ctx :minor-mk))
  (def hfmt (ctx :hfmt))
  (def pkey (ctx :pkey))
  (def lib-stats (or (library/stats) @{:books 0 :series 0}))
  (def major (case pkey
               :repl "REPL"
               :logs "LOGS"
               :library "LIBRARY"
               :welcome "WELCOME"
               :analytics "ANALYTICS"
               :canvas "CANVAS"
               "TEXT"))
  (def major-mk (string "<span foreground=\"" (util/valid-css-color (pal :base04) (get config/default-base16 :base04 "#9a9a9a")) "\" weight=\"bold\">" (util/pango-escape major) "</span>"))
  (def right-mk
    (case pkey
      :repl
      (let [code (get (or (repl/status) @{}) :exit 0)]
        (ui/num-span pal "exit" code
                     (if (zero? code)
                       (util/valid-css-color (pal :base0B) (get config/default-base16 :base0B "#9a9a9a"))
                       (util/valid-css-color (pal :base0A) (get config/default-base16 :base0A "#9a9a9a")))))
      :logs
      (let [s (or (log/stats) @{:info 0 :errors 0 :total 0})]
        (string/join [(ui/num-span pal "info" (get s :info 0) (util/valid-css-color (pal :base05) (get config/default-base16 :base05 "#9a9a9a")))
                      (ui/num-span pal "err" (get s :errors 0) (util/valid-css-color (pal :base0A) (get config/default-base16 :base0A "#9a9a9a")))
                      (ui/num-span pal "all" (get s :total 0) (util/valid-css-color (pal :base04) (get config/default-base16 :base04 "#9a9a9a")))] sep))
      :library
      (string/join [(ui/num-span pal "books" (get lib-stats :books 0) (util/valid-css-color (pal :base05) (get config/default-base16 :base05 "#9a9a9a")))
                    (ui/num-span pal "series" (get lib-stats :series 0) (util/valid-css-color (pal :base0E) (get config/default-base16 :base0E "#9a9a9a")))] sep)
      (string "<span foreground=\"" (util/valid-css-color (pal :base04) (get config/default-base16 :base04 "#9a9a9a")) "\">" (util/pango-escape btitle) "</span>")))
  (cond
    (= pkey :repl) (ui/headerline/set fid "" "")
    (= pkey :logs) (ui/headerline/set fid "" "")
    (= pkey :library) (ui/headerline/set fid "" "")
    (if (function? hfmt)
      (let [res (hfmt {:frame-id fid :buf-id bid :title btitle :chapter ""})]
        (if (or (table? res) (struct? res))
          (ui/headerline/set fid (or (res :left) btitle) (or (res :right) ""))
          (ui/headerline/set fid (string res) "")))
      (ui/headerline/set fid btitle "")))
  (ui/progress/set fid 0.0)
  (ui/progress/ticks-set fid @[])
  (ui/clear-sidebar ctx)
  @{:left (string major-mk sep vim-mk minor-mk) :center "" :right right-mk :markup true})

(ui/register-modeline-provider :document ui/document-modeline)
(each pkey [:repl :logs :library :welcome :analytics :canvas :text]
  (ui/register-modeline-provider pkey ui/simple-modeline))

(defn ui/refresh-chrome
  "Recompute and apply progress bar colors, active mode badges, and modeline segments for FRAME-ID."
  [&opt frame-id]
  (prompt :done
    (def fid (or frame-id (frame/window/current)))
    (when (nil? fid) (return :done nil))
    (def pid (frame/focus/pane fid))
    (def bid (when pid (pane/buffer/get pid)))
    (when (nil? bid) (return :done nil))
    (def pal (theme/palette))
    (def btype (buf/state/type bid))
    (def btitle (or (buf/state/title bid) "verso"))
    (def modes-list (mode/list bid))
    # Sync bar theme colors, tick visibility & sidebar width
    (ui/progress/colors-set fid (pal :base02) (pal :base0B) (pal :base07))
    (ui/progress/ticks-toggle fid (true? (get-opt :ui/header/progress-ticks true)))
    (ui/sidebar/width-set fid (max 180 (or (get-opt :ui/chrome/sidebar-width) 260)))
    (def is-reader (= btype :document))
    (def is-repl (= btype :repl))
    (def is-logs (or (= btitle "*Logs*") (= btitle "*Log*")))
    (def is-library (or (= btype :grid) (= btype :list)))
    (unless (get ui/zen-state fid)
      (if (or is-reader is-repl is-logs is-library)
        (do
          (ui/topbar/toggle fid (true? (get-opt :ui/header/show-headerline true)))
          (ui/modeline/toggle fid (true? (get-opt :ui/header/show-modeline true))))
        (do
          (ui/topbar/toggle fid false)
          (ui/modeline/toggle fid false))))
    # Determine Vim state & active minor modes cleanly
    (var vim-state "NORMAL")
    (cond
      (or (mode/active? bid :visual-mode)
          (mode/active? bid :repl-visual-mode)
          (mode/active? bid :gallery-visual-mode)) (set vim-state "VISUAL")
      (mode/active? bid :caret-mode) (set vim-state "CARET")
      (mode/active? bid :hint-mode) (set vim-state "HINT")
      (mode/active? bid :insert-mode) (set vim-state "INSERT"))
    (def minor-badges @[])
    (when (get ui/zen-state fid) (array/push minor-badges "ZEN"))
    (def recolor-kw (get (or (doc/state/info bid) @{}) :recolor))
    (when (or (= recolor-kw :dark) (= recolor-kw :sepia))
      (array/push minor-badges (if (= recolor-kw :dark) "DARK" "SEPIA")))
    (each m modes-list
      (unless (or (= m :repl-mode) (= m :visual-mode) (= m :caret-mode) (= m :hint-mode)
                  (= m :insert-mode) (= m :gallery-visual-mode) (= m :repl-visual-mode) (= m :image-magnifier-mode)
                  (= m :dark-mode) (= m :sepia-mode)
                  (= m :image-mode) (= m :library-mode) (= m :pdf-mode) (= m :epub-mode) (= m :comic-mode)
                  (= m :log-mode))
        (when-let [spec (get modes/registry m)
                   lbl (spec :modeline)]
          (array/push minor-badges lbl))))
    (def sep (string "<span foreground=\"" (util/valid-css-color (pal :base03) (get config/default-base16 :base03 "#9a9a9a")) "\"> · </span>"))
    (def state-col
      (cond
        (= vim-state "CARET") (util/valid-css-color (pal :base08) (get config/default-base16 :base08 "#9a9a9a"))
        (= vim-state "VISUAL") (util/valid-css-color (pal :base09) (get config/default-base16 :base09 "#9a9a9a"))
        (= vim-state "HINT") (util/valid-css-color (pal :base0E) (get config/default-base16 :base0E "#9a9a9a"))
        true (util/valid-css-color (pal :base05) (get config/default-base16 :base05 "#9a9a9a"))))
    (def vim-mk (string "<span foreground=\"" state-col "\" weight=\"bold\">" (util/pango-escape vim-state) "</span>"))
    (def minor-mk
      (if (empty? minor-badges)
        ""
        (string sep "<span foreground=\"" (util/valid-css-color (pal :base04) (get config/default-base16 :base04 "#9a9a9a")) "\">" (util/pango-escape (string/join minor-badges " ")) "</span>")))
    # One composition pipeline: base provider -> segment providers (e.g. TTS)
    # -> :modeline-format -> :filter-modeline hooks.
    (def hfmt (get-opt :ui/header/line-format :default))
    (def ctx @{:frame fid :buf bid :pal pal :btitle btitle :btype btype
               :sep sep :vim-mk vim-mk :minor-mk minor-mk :hfmt hfmt})
    (def pkey (if (= btype :document) :document
                  (cond
                    (or (= btitle "*Logs*") (= btitle "*Log*")) :logs
                    (= btitle "*Welcome*") :welcome
                    (= btitle "*Analytics*") :analytics
                    (or (= btype :grid) (= btype :list)) :library
                    true btype)))
    (put ctx :pkey pkey)
    (var segs (or ((or (get ui/modeline-providers pkey)
                       (get ui/modeline-providers :text)) ctx)
                  @{:left "" :center "" :right "" :markup true}))
    (each seg-provider ui/modeline-segment-providers
      (when-let [custom (seg-provider segs fid)]
        (when (or (table? custom) (struct? custom)) (set segs (merge segs custom)))))
    (def mfmt (get-opt :ui/header/modeline-format :default))
    (when (function? mfmt)
      (when-let [custom (mfmt segs fid bid)]
        (when (or (table? custom) (struct? custom)) (set segs (merge segs custom)))))
    (set segs (hook/run-filter :filter-modeline segs fid))
    (ui/modeline/set fid
                     (or (segs :left) "")
                     (or (segs :center) "")
                     (or (segs :right) "")
                     (true? (get segs :markup true)))))

(defn ui/toggle-toc-sidebar
  "Toggle the document table-of-contents sidebar open or closed on FRAME-ID."
  [&opt frame-id]
  (when-let [fid (or frame-id (frame/window/current))]
    (def pid (frame/focus/pane fid))
    (def bid (when pid (pane/buffer/get pid)))
    (def open? (get ui/sidebar-state fid false))
    (if open?
      (do
        (put ui/sidebar-state fid false)
        (ui/sidebar/set fid :none nil))
      (let [toc (if (and bid (= (buf/state/type bid) :document)) (doc/content/toc bid) @[])
            info (when (and bid (= (buf/state/type bid) :document)) (doc/state/info bid))
            chap (when info (ui/find-active-chapter toc (info :page) (info :pages)))]
        (put ui/sidebar-state fid true)
        (ui/sidebar/set fid :toc toc (if chap (chap :idx) -1))))))

(defcmd ui/toggle-zen "Toggle Zen mode (hide or restore the bars and fullscreen)" [&opt frame-id]
  (when-let [fid (or frame-id (frame/window/current))]
    (if-let [saved (get ui/zen-state fid)]
      (do
        (put ui/zen-state fid nil)
        (ui/topbar/toggle fid (true? (get saved :topbar true)))
        (ui/modeline/toggle fid (true? (get saved :modeline true)))
        (if (true? (get saved :sidebar false))
          (let [pid (frame/focus/pane fid)
                bid (when pid (pane/buffer/get pid))]
            (if (and bid (= (buf/state/type bid) :document))
              (let [toc (doc/content/toc bid)
                    info (doc/state/info bid)
                    chap (when info (ui/find-active-chapter toc (info :page) (info :pages)))]
                (put ui/sidebar-state fid true)
                (ui/sidebar/set fid :toc toc (if chap (chap :idx) -1)))
              (do
                (put ui/sidebar-state fid false)
                (ui/sidebar/set fid :none nil))))
          (do
            (put ui/sidebar-state fid false)
            (ui/sidebar/set fid :none nil)))
        (frame/fullscreen/set fid (true? (get saved :fullscreen false)))
        (hook/run :on-zen-toggle fid false)
        (ui/refresh-chrome fid)
        (ui/notification/send :info "Zen mode OFF" {:timeout-ms 1000}))
      (let [cs (frame/chrome/state fid)]
        (put ui/zen-state fid (or cs @{:topbar true :modeline true :sidebar false :fullscreen false}))
        (ui/topbar/toggle fid false)
        (ui/modeline/toggle fid false)
        (put ui/sidebar-state fid false)
        (ui/sidebar/set fid :none nil)
        (when (true? (get-opt :ui/navigation/zen-fullscreen true)) (frame/fullscreen/set fid true))
        (hook/run :on-zen-toggle fid true)
        (ui/refresh-chrome fid)
        (ui/notification/send :info "Zen mode ON" {:timeout-ms 1000})))))

(hook/add :on-opt-change :ui-chrome-opts
  (fn [k _v]
    (cond
      (or (= k :ui/header/show-headerline) (= k :ui/header/show-modeline))
      (each fid (frame/window/list) (ui/refresh-chrome fid))
      (or (= k :ui/header/progress-ticks) (= k :ui/chrome/sidebar-width) (= k :ui/header/progress-mode))
      (ui/refresh-chrome)))
  {:priority 70})

(hook/add :on-page-turn :ui-chrome (fn [_buf-id _page] (ui/refresh-chrome)) {:priority 90})
(hook/add :on-buf-switch :ui-chrome
  (fn [buf-id]
    (when-let [fid (frame/window/current)]
      (when-let [t (buf/state/title buf-id)] (frame/title/set fid t))
      (ui/refresh-chrome fid))
    # A definition popup belongs to the document that produced it; leaving that
    # buffer must not leave a stale card floating over the next one.
    (ui/popover/hide))
  {:priority 90})
(hook/add :on-doc-open :ui-chrome (fn [_buf-id _path] (ui/refresh-chrome)) {:priority 90})
(hook/add :on-mode-change :ui-chrome (fn [_buf-id _m _on] (ui/refresh-chrome)) {:priority 90})
(hook/add :on-theme-change :ui-chrome (fn [_t] (ui/refresh-chrome)) {:priority 90})
(hook/add :on-header-refresh :ui-chrome (fn [] (ui/refresh-chrome)) {:priority 90})
