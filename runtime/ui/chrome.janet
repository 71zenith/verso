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
(import ui/nodes :prefix "")
(import ui/sources :prefix "")
(import ui/views :prefix "")
(import ui/components :prefix "")

(def- modeline-child-refs @{})
(def- sidebar-child-refs @{})

(defn- initial-modeline-visible? [fid]
  (let [pid (try (frame/focus/pane fid) ([_ _] nil))
        bid (when (number? pid) (try (pane/buffer/get pid) ([_ _] nil)))
        bt (when (number? bid) (try (buf/state/type bid) ([_ _] nil)))]
    (= bt :document)))

(defn- sync-modeline-nodes! [box left-lbl center-lbl right-lbl props]
  (let [markup? (true? (get props :markup true))
        vis? (not (false? (get props :visible true)))
        l (string (or (get props :left) ""))
        c (string (or (get props :center) ""))
        r (string (or (get props :right) ""))]
    (ui/node/set! box @{:visible vis?})
    (ui/node/set! left-lbl @{:text l :markup markup?})
    (ui/node/set! center-lbl @{:text c :markup markup?})
    (ui/node/set! right-lbl @{:text r :markup markup?})))

(defn- build-bar-nodes [fid props]
  (let [root (ui/node/new :box @{:frame fid :orientation :horizontal :hexpand true :css-class "lr-modeline"})
        left-lbl (ui/node/new :label @{:frame fid :text "" :xalign 0.0 :ellipsize :end :css-class "lr-modeline-label"})
        sp1 (ui/node/new :spacer @{:frame fid :hexpand true})
        center-lbl (ui/node/new :label @{:frame fid :text "" :xalign 0.5 :ellipsize :end :css-class "lr-modeline-label"})
        sp2 (ui/node/new :spacer @{:frame fid :hexpand true})
        right-lbl (ui/node/new :label @{:frame fid :text "NORMAL" :xalign 1.0 :ellipsize :end :css-class "lr-modeline-right"})]
    (ui/node/append! root left-lbl)
    (ui/node/append! root sp1)
    (ui/node/append! root center-lbl)
    (ui/node/append! root sp2)
    (ui/node/append! root right-lbl)
    (sync-modeline-nodes! root left-lbl center-lbl right-lbl props)
    (put modeline-child-refs root @{:left left-lbl :center center-lbl :right right-lbl})
    (native/ui/frame/set-node! fid :modeline-left left-lbl)
    (native/ui/frame/set-node! fid :modeline-center center-lbl)
    (native/ui/frame/set-node! fid :modeline-right right-lbl)
    @{:root root :left left-lbl :center center-lbl :right right-lbl}))

(ui/component/register :modeline
  @{:doc "Bottom status modeline bar with clickable right segment and context menu."
    :frame-slot :modeline
    :state-key :modeline
    :state-init (fn [fid]
                  @{:left "" :center "" :right "NORMAL" :markup true
                    :visible (initial-modeline-visible? fid)})
    :props @{:left "" :center "" :right "NORMAL" :markup true :visible true}
    :build
    (fn [props ctx]
      (let [fid (ctx :frame)
            built (build-bar-nodes fid props)
            root (built :root)
            right-lbl (built :right)]
        (ui/node/on right-lbl :click
          (fn [_ev]
            (ui/context-menu/close fid)
            (ui/quick-panel/close fid)
            (frame/window/focus fid)
            (commands/invoke "command-prompt" @[] {:interactive true})))
        (ui/node/on root :context-menu
          (fn [ev]
            (ui/modeline/open-context-menu fid (or (get ev :root-x) 40) (or (get ev :root-y) 40))))
        root))
    :update
    (fn [node props _old _ctx]
      (when-let [refs (get modeline-child-refs node)]
        (sync-modeline-nodes! node (refs :left) (refs :center) (refs :right) props)))
    :destroy
    (fn [node _ctx]
      (put modeline-child-refs node nil))}
  :builtin)

(defn- format-statusline-props [props]
  (if-let [explicit (get props :text)]
    @{:left (string explicit)
      :center (or (get props :center) "")
      :right (or (get props :right) "")
      :markup (true? (get props :text-markup false))
      :visible (not (false? (get props :visible true)))}
    @{:left (string (or (get props :left) ""))
      :center (string (or (get props :center) ""))
      :right (string (or (get props :right) ""))
      :markup (true? (get props :markup true))
      :visible (not (false? (get props :visible true)))}))

(ui/component/register :statusline
  @{:doc "Lightweight single-line status bar variant sharing the `:modeline` reactive state and slot."
    :frame-slot :modeline
    :state-key :modeline
    :props @{:left "" :center "" :right "" :markup true :visible true}
    :build
    (fn [props ctx]
      ((build-bar-nodes (ctx :frame) (format-statusline-props props)) :root))
    :update
    (fn [node props _old _ctx]
      (when-let [refs (get modeline-child-refs node)]
        (sync-modeline-nodes! node (refs :left) (refs :center) (refs :right) (format-statusline-props props))))
    :destroy
    (fn [node _ctx]
      (put modeline-child-refs node nil))}
  :builtin)

(defn ui/modeline/set
  "Update left/center/right modeline label text or Pango markup on FRAME-ID."
  [fid left center right &opt markup?]
  (when (util/frame-alive? fid)
    (ui/layout/set-state! fid :modeline
      @{:left (or left "")
        :center (or center "")
        :right (or right "")
        :markup (true? markup?)}))
  nil)

(defn ui/modeline/toggle
  "Show, hide, or toggle modeline bar visibility on FRAME-ID."
  [fid &opt show]
  (if (util/frame-alive? fid)
    (let [cur (ui/layout/get-state fid :modeline)
          next (if (nil? show) (not (true? (get cur :visible true))) (true? show))]
      (ui/layout/set-state! fid :modeline @{:visible next})
      next)
    false))

(defn ui/sidebar/flatten-toc
  "Flatten nested TOC/search ENTRIES (recursing into `:children`, max depth 128) into normalized sidebar rows with `:title`, `:page`, `:depth`, `:indent`, `:meta`, and `:hint`."
  [entries]
  (let [out @[]]
    (defn walk [arr depth]
      (when (> depth 128)
        (error "TOC nesting too deep"))
      (when (indexed? arr)
        (each row arr
          (when (or (table? row) (struct? row))
            (let [raw-d (get row :depth)
                  eff-d (if (and (= depth 0) (number? raw-d))
                          (max 0 (math/floor raw-d))
                          depth)
                  title (cond
                          (not (nil? (get row :title))) (string (get row :title))
                          (not (nil? (get row :snippet))) (string (get row :snippet))
                          (not (nil? (get row :label))) (string (get row :label))
                          "")
                  page (if (number? (get row :page)) (math/floor (get row :page)) 1)
                  meta (if (string? (get row :meta)) (get row :meta) "")
                  hint (if (empty? meta) (string page) meta)
                  indent (* (min 16 eff-d) 16)
                  ch (get row :children)]
              (array/push out @{:id (length out)
                                :title title
                                :page page
                                :depth eff-d
                                :indent indent
                                :meta meta
                                :hint hint})
              (when (indexed? ch)
                (walk ch (+ eff-d 1))))))))
    (walk entries 0)
    out))

(defn- activate-sidebar-entry! [fid item]
  (when (and (number? fid) (or (table? item) (struct? item)))
    (let [pid (frame/focus/pane fid)
          bid (when pid (pane/buffer/get pid))]
      (when (and bid (= (buf/state/type bid) :document))
        (let [page (if (number? (get item :page)) (math/round (get item :page)) 1)]
          (when (not= fid (frame/window/current))
            (frame/window/focus fid))
          (doc/navigation/goto bid page 0.0)
          (pane/focus/id pid))))))

(defn- sync-sidebar-nodes! [root refs props]
  (let [w (max 180 (min 640 (math/round (or (get props :width) 260))))
        mode (keyword (or (get props :mode) :none))
        items (if (indexed? (get props :items)) (get props :items) @[])
        active-idx (if (number? (get props :active-idx)) (math/floor (get props :active-idx)) -1)
        view (get refs :view)
        src (get refs :source)
        hdr (get refs :header)]
    (when (not= w (get refs :width))
      (ui/node/set! root @{:width w})
      (put refs :width w))
    (if (= mode :none)
      (do
        (when (not= (get refs :mode) :none)
          (ui/source/set! src @{:items @[]})
          (ui/view/select! view -1 false))
        (put refs :mode :none)
        (put refs :items @[])
        (put refs :active-idx -1)
        (ui/node/set! root @{:visible false}))
      (let [same-items? (and (= mode (get refs :mode)) (deep= items (get refs :items)))]
        (if same-items?
          (when (not= active-idx (get refs :active-idx))
            (if (and (>= active-idx 0) (< active-idx (length items)))
              (ui/view/select! view active-idx false)
              (ui/view/select! view -1 false))
            (put refs :active-idx active-idx))
          (do
            (ui/node/set! hdr @{:text (if (= mode :search) "SEARCH RESULTS" "CONTENTS")})
            (ui/source/set! src @{:items items})
            (if (and (>= active-idx 0) (< active-idx (length items)))
              (ui/view/select! view active-idx false)
              (ui/view/select! view -1 false))
            (put refs :mode mode)
            (put refs :items items)
            (put refs :active-idx active-idx)))
        (ui/node/set! root @{:visible true})))))

(ui/component/register :sidebar
  @{:doc "Left TOC and search-results sidebar backed by a static source and virtualized :list view."
    :frame-slot :sidebar
    :state-key :sidebar
    :state-init (fn [_fid]
                  (let [w (max 180 (min 640 (math/round (or (try (get-opt :ui/chrome/sidebar-width) ([_ _] nil)) 260))))]
                    @{:mode :none :items @[] :active-idx -1 :width w}))
    :props @{:mode :none :items @[] :active-idx -1 :width 260}
    :build
    (fn [props ctx]
      (let [fid (ctx :frame)
            w (max 180 (min 640 (math/round (or (get props :width) 260))))
            root (ui/node/new :box @{:frame fid
                                     :orientation :vertical
                                     :vexpand true
                                     :width w
                                     :visible false
                                     :css-class "lr-sidebar"})
            hdr (ui/node/new :label @{:frame fid
                                      :text "CONTENTS"
                                      :xalign 0.0
                                      :ellipsize :end
                                      :css-class "lr-section-label"})
            src (ui/source/new @{:kind :static :frame fid :owner fid :items @[]})
            view (ui/view/new @{:present :list
                                :frame fid
                                :owner fid
                                :source src
                                :css-class "lr-sidebar-list"
                                :single-click-activate true
                                :propagate-natural-height false
                                :vexpand true
                                :hexpand true
                                :activate (fn [ev] (activate-sidebar-entry! fid (get ev :item)))})
            refs @{:frame fid
                   :header hdr
                   :source src
                   :view view
                   :mode :none
                   :items @[]
                   :active-idx -1
                   :width w}]
        (ui/node/append! root hdr)
        (ui/node/append! root view)
        (put sidebar-child-refs root refs)
        (sync-sidebar-nodes! root refs props)
        root))
    :update
    (fn [node props _old _ctx]
      (when-let [refs (get sidebar-child-refs node)]
        (sync-sidebar-nodes! node refs props)))
    :destroy
    (fn [node _ctx]
      (when-let [refs (get sidebar-child-refs node)]
        (put sidebar-child-refs node nil)
        (when-let [view (get refs :view)]
          (ui/view/destroy! view))
        (when-let [src (get refs :source)]
          (ui/source/destroy! src))))}
  :builtin)

(defn ui/sidebar/set
  "Populate and show/hide the left :toc|:search|:none sidebar on FRAME-ID."
  [fid mode &opt data active-idx]
  (when (util/frame-alive? fid)
    (let [m (keyword (or mode :none))
          flat (if (= m :none) @[] (ui/sidebar/flatten-toc data))
          aidx (if (number? active-idx) (math/floor active-idx) -1)]
      (ui/layout/set-state! fid :sidebar @{:mode m :items flat :active-idx aidx})))
  nil)

(defn ui/sidebar/width-set
  "Set sidebar width PX on FRAME-ID."
  [fid px]
  (when (and (util/frame-alive? fid) (util/finite-num? px))
    (ui/layout/set-state! fid :sidebar @{:width (max 180 (min 640 (math/round px)))}))
  nil)

(defn ui/sidebar/nodes
  "Return child node/source handles (`:root`, `:header`, `:view`, `:source`) for the mounted `:sidebar` on frame FID, or nil."
  [fid]
  (when-let [root (ui/frame/node fid :sidebar)
             refs (get sidebar-child-refs root)]
    @{:root root
      :header (get refs :header)
      :view (get refs :view)
      :source (get refs :source)}))

(when-let [t (dyn :runtime/seam-impl-table)]
  (put t :ui/modeline/set ui/modeline/set)
  (put t :ui/modeline/toggle ui/modeline/toggle)
  (put t :ui/sidebar/set ui/sidebar/set)
  (put t :ui/sidebar/width-set ui/sidebar/width-set))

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
