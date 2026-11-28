# runtime/vim.janet — CARET/VISUAL (explicit copy only), Password PDFs, CBZ Comic Mode, Yomitan Lookup & SPC Leader Keytree

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")
(import repl :prefix "")
(import storage :prefix "")
(import session :prefix "")
(import log :prefix "")
(import ui :prefix "")
(import completion :prefix "")
(import plugins/dialogue :prefix "")
(import analytics :prefix "")
(import welcome :prefix "")
(import library :prefix "")
(import footnote :prefix "")
(import plugins/yomitan :prefix "")
(import plugins/ocr :prefix "")
(import plugins/discord :prefix "")

(defn- cur-fid [] (frame/window/current))
(defn- cur-pid [] (when-let [fid (cur-fid)] (frame/focus/pane fid)))
(defn- cur-buf [] (when-let [pid (cur-pid)] (pane/buffer/get pid)))

# ---------- Selection State & Explicit Copy (NO auto-copy) ----------

(def selection/mouse-state @{})
(def caret/state @{})
(def hint/state @{})
(def jump/stacks @{}) # buf-id -> @{:back @[] :fwd @[]}
(setdyn :verso/caret-state caret/state)
(setdyn :verso/selection-state selection/mouse-state)

(defn clipboard/record
  "Copy `text` to system clipboard, record in SQLite, notify user & log to *Log*."
  [buf-id text &opt page]
  (when (and (string? text) (not (empty? text)))
    (input/clipboard/set text)
    (def p (or page (when-let [info (doc/state/info buf-id)] (info :page)) 1))
    (storage/ring/record buf-id p text)
    (ui/notification/send :info (string "Copied " (length text) " chars") {:timeout-ms 1800})
    true))

# Mouse drag/double/triple-click ONLY stores active selection — NEVER touches clipboard!
(hook/add :on-selection :vim-mouse-selection
  (fn [buf-id text page range]
    (if (and text (not (empty? text)))
      (put selection/mouse-state buf-id @{:page page :text text :range range})
      (put selection/mouse-state buf-id nil)))
  {:priority 30})

(hook/add :on-selection-clear :vim-mouse-selection-clear
  (fn [buf-id]
    (put selection/mouse-state buf-id nil))
  {:priority 30})

# ---------- Jump List (C-o / C-i) ----------

(defn jump/record [buf-id &opt explicit-page]
  (when-let [info (doc/state/info buf-id)]
    (unless (info :needs-password)
      (def p (or explicit-page (info :page)))
      (def st (or (get jump/stacks buf-id)
                  (let [s @{:back @[] :fwd @[]}] (put jump/stacks buf-id s) s)))
      (def back (st :back))
      (when (or (empty? back) (not= (get (last back) :page) p))
        (array/push back @{:page p :y (or (info :y-offset) 0.0)})
        (when (> (length back) 64) (array/remove back 0 1))
        (array/clear (st :fwd))))))

(hook/add :on-jump-record :vim-jump-record
  (fn [buf-id &opt p] (jump/record buf-id p))
  {:priority 20})

(defcmd jump/back "Jump backward in document jump list (C-o)" []
  (when-let [bid (cur-buf)
             info (doc/state/info bid)
             st (get jump/stacks bid)]
    (def back (st :back))
    (when (> (length back) 0)
      (def cur @{:page (info :page) :y (or (info :y-offset) 0.0)})
      (def dest (array/pop back))
      (array/push (st :fwd) cur)
      (doc/navigation/goto bid (dest :page) (or (dest :y) 0.0)))))

(defcmd jump/forward "Jump forward in document jump list (C-i)" []
  (when-let [bid (cur-buf)
             info (doc/state/info bid)
             st (get jump/stacks bid)]
    (def fwd (st :fwd))
    (when (> (length fwd) 0)
      (def cur @{:page (info :page) :y (or (info :y-offset) 0.0)})
      (def dest (array/pop fwd))
      (array/push (st :back) cur)
      (doc/navigation/goto bid (dest :page) (or (dest :y) 0.0)))))

# ---------- Document Open & Password Unlock Flow ----------

(var prompt-locked-pdf nil)

(defn- attach-doc-buffer [bid &opt target-pid]
  (def title (or (buf/state/title bid) "verso"))
  (if-let [fid (frame/window/current)
           pid (or target-pid (frame/focus/pane fid))]
    (do
      (pane/buffer/set pid bid)
      (frame/title/set fid title)
      (ui/refresh-chrome fid)
      (frame/window/focus fid))
    (let [fid (frame/window/new {:title title :buf bid})]
      (ui/refresh-chrome fid)))
  bid)

(set prompt-locked-pdf
  (fn [bid &opt target-pid msg]
    (unless (frame/window/current)
      (def wb (welcome/ensure-buffer))
      (frame/window/new {:title "verso" :buf wb}))
    (when msg (ui/notification/send :warn msg {:timeout-ms 1800}))
    (var unlocked false)
    (overlay/session/open
      {:mode :password
       :preset :compact
       :placeholder "Enter Password"
       :items @[]
       :on-select (fn [pw]
                    (def s (if (string? pw) pw (get pw :title "")))
                    (if (doc/security/unlock bid s)
                      (do
                        (set unlocked true)
                        (attach-doc-buffer bid target-pid))
                      (when (find |(= $ bid) (buf/lifecycle/list))
                        (prompt-locked-pdf bid target-pid "Incorrect password"))))
       :on-close (fn []
                   (unless unlocked
                     (when-let [_alive (find |(= $ bid) (buf/lifecycle/list))
                                info (doc/state/info bid)]
                       (when (info :needs-password)
                         (buf/lifecycle/destroy bid)))))})))

(defn verso/open-path
  "Open document path (handling deduplication and locked PDF password prompt)."
  [path &opt target-pid]
  (def res (doc/lifecycle/open path))
  (cond
    (number? res)
    (attach-doc-buffer res target-pid)

    (and (or (table? res) (struct? res)) (= (res :status) :needs-password))
    (let [bid (res :buf)]
      (prompt-locked-pdf bid target-pid)
      res)

    true res))

(setdyn :verso/open-path verso/open-path)
(setdyn :verso/file-browser file/open-browser)
(set commands/open-path verso/open-path)
(set commands/file-browser file/open-browser)

# ---------- Basic Commands, Navigation, Zoom & Fit ----------

(defcmd doc/next-page "Go to next page" []
  (when-let [bid (cur-buf)
             info (doc/state/info bid)]
    (doc/navigation/goto bid (min (info :pages) (+ (info :page) 1)))))

(defcmd doc/prev-page "Go to previous page" []
  (when-let [bid (cur-buf)
             info (doc/state/info bid)]
    (doc/navigation/goto bid (max 1 (- (info :page) 1)))))

(defcmd doc/next-chapter "Jump to next TOC chapter" []
  (when-let [bid (cur-buf)
             info (doc/state/info bid)]
    (def toc (doc/content/toc bid))
    (def p (info :page))
    (when-let [nxt (find |(> ($ :page) p) toc)]
      (jump/record bid p)
      (doc/navigation/goto bid (nxt :page)))))

(defcmd doc/prev-chapter "Jump to previous TOC chapter" []
  (when-let [bid (cur-buf)
             info (doc/state/info bid)]
    (def toc (doc/content/toc bid))
    (def p (info :page))
    (var prev nil)
    (each e toc
      (when (< (e :page) p)
        (set prev e)))
    (when prev
      (jump/record bid p)
      (doc/navigation/goto bid (prev :page)))))

(defn- smooth? [] (true? (get-opt :smooth-scroll true)))

(defcmd doc/scroll-down "Scroll down" []
  (when-let [bid (cur-buf)]
    (def step (max 16 (or (get-opt :scroll-step) 96)))
    (doc/navigation/scroll bid 0 step {:smooth (smooth?)})))

(defcmd doc/scroll-up "Scroll up" []
  (when-let [bid (cur-buf)]
    (def step (max 16 (or (get-opt :scroll-step) 96)))
    (doc/navigation/scroll bid 0 (- step) {:smooth (smooth?)})))

(defcmd doc/scroll-half-down "Scroll half screen down" []
  (when-let [bid (cur-buf) info (doc/state/info bid)]
    (def ratio (max 0.1 (min 1.0 (or (get-opt :move-screen-ratio) 0.5))))
    (def step (max 120 (* ratio (or (info :viewport-h) 720))))
    (doc/navigation/scroll bid 0 step {:smooth (smooth?)})))

(defcmd doc/scroll-half-up "Scroll half screen up" []
  (when-let [bid (cur-buf) info (doc/state/info bid)]
    (def ratio (max 0.1 (min 1.0 (or (get-opt :move-screen-ratio) 0.5))))
    (def step (max 120 (* ratio (or (info :viewport-h) 720))))
    (doc/navigation/scroll bid 0 (- step) {:smooth (smooth?)})))

(defcmd doc/scroll-left "Scroll left" []
  (when-let [bid (cur-buf)]
    (def step (max 16 (or (get-opt :scroll-step) 96)))
    (doc/navigation/scroll bid (- step) 0 {:smooth (smooth?)})))

(defcmd doc/scroll-right "Scroll right" []
  (when-let [bid (cur-buf)]
    (def step (max 16 (or (get-opt :scroll-step) 96)))
    (doc/navigation/scroll bid step 0 {:smooth (smooth?)})))

(defcmd doc/goto-top "Jump to first page" []
  (when-let [bid (cur-buf)]
    (jump/record bid)
    (doc/navigation/goto bid 1)))

(defcmd doc/goto-bottom "Jump to last page (or N with count)" [&opt target-page]
  (when-let [bid (cur-buf) info (doc/state/info bid)]
    (jump/record bid)
    (def dest (if (number? target-page)
                (max 1 (min (info :pages) target-page))
                (info :pages)))
    (doc/navigation/goto bid dest)))

(defcmd doc/zoom-in "Zoom in by configured :zoom-step" []
  (when-let [bid (cur-buf) info (doc/state/info bid)]
    (def zf (max 1.01 (or (get-opt :zoom-step) 1.15)))
    (doc/zoom/set bid (* (info :zoom) zf))
    (ui/refresh-chrome)))

(defcmd doc/zoom-out "Zoom out by configured :zoom-step" []
  (when-let [bid (cur-buf) info (doc/state/info bid)]
    (def zf (max 1.01 (or (get-opt :zoom-step) 1.15)))
    (doc/zoom/set bid (* (info :zoom) (/ 1.0 zf)))
    (ui/refresh-chrome)))

(defcmd doc/zoom-reset "Reset zoom to 100%" []
  (when-let [bid (cur-buf)]
    (doc/view/fit bid :original)
    (ui/refresh-chrome)))

(defcmd doc/fit-width "Fit page width to viewport" []
  (when-let [bid (cur-buf)] (doc/view/fit bid :fit-width) (ui/refresh-chrome)))

(defcmd doc/fit-best "Fit full page inside viewport" []
  (when-let [bid (cur-buf)] (doc/view/fit bid :best-fit) (ui/refresh-chrome)))

(defcmd doc/fit-height "Fit page height to viewport" []
  (when-let [bid (cur-buf)] (doc/view/fit bid :fit-height) (ui/refresh-chrome)))

(defcmd doc/fit-content "Trim horizontal margins & fit text column" []
  (when-let [bid (cur-buf)] (doc/view/fit bid :fit-content) (ui/refresh-chrome)))

(defcmd doc/recolor-dark "Toggle GPU dark-mode recoloring" []
  (when-let [bid (cur-buf)
             _is-doc (= (buf/state/type bid) :document)]
    (def info (doc/state/info bid))
    (if (and info (= (info :kind) :comic) (true? (get-opt :comic-disable-recolor true)))
      (ui/notification/send :info "Recolor disabled for CBZ comics" {:timeout-ms 1200})
      (do
        (mode/disable bid :sepia-mode)
        (if (= (get info :recolor) :dark)
          (do
            (mode/disable bid :dark-mode)
            (doc/recolor/set bid :none))
          (do
            (mode/enable bid :dark-mode)
            (let [pal (theme/palette)
                  contrast (or (get-opt :dark-mode-contrast) 1.0)]
              (doc/recolor/set bid :dark {:bg (pal :base00) :fg (pal :base05) :contrast contrast}))))))))

(defcmd doc/recolor-sepia "Toggle GPU sepia-mode recoloring" []
  (when-let [bid (cur-buf)
             _is-doc (= (buf/state/type bid) :document)]
    (def info (doc/state/info bid))
    (if (and info (= (info :kind) :comic) (true? (get-opt :comic-disable-recolor true)))
      (ui/notification/send :info "Recolor disabled for CBZ comics" {:timeout-ms 1200})
      (do
        (mode/disable bid :dark-mode)
        (if (= (get info :recolor) :sepia)
          (do
            (mode/disable bid :sepia-mode)
            (doc/recolor/set bid :none))
          (do
            (mode/enable bid :sepia-mode)
            (let [pal (theme/palette :sepia)
                  contrast (or (get-opt :dark-mode-contrast) 1.0)]
              (doc/recolor/set bid :sepia {:bg (pal :base00) :fg (pal :base05) :contrast contrast}))))))))

# ---------- Window / Frame / Pane Commands (SPC w) ----------

(def- c-pane-balance pane/layout/balance)
(def- c-pane-undo pane/layout/undo)
(def- c-pane-redo pane/layout/redo)
(def- c-pane-resize pane/layout/resize)

(defcmd pane/split-horizontal "Split active pane top/bottom" []
  (when-let [pid (cur-pid)]
    (pane/layout/split pid :horizontal)
    (ui/refresh-chrome)))

(defcmd pane/split-vertical "Split active pane side-by-side" []
  (when-let [pid (cur-pid)]
    (pane/layout/split pid :vertical)
    (ui/refresh-chrome)))

(defcmd pane/close-current "Close active pane" []
  (when-let [pid (cur-pid)] (pane/layout/close pid) (ui/refresh-chrome)))

(defcmd pane/maximize "Maximize active pane (close all other splits)" []
  (when-let [pid (cur-pid)] (pane/layout/close-others pid) (ui/refresh-chrome)))

(defcmd pane/layout/balance "Balance split ratios evenly" [&opt fid]
  (def ok (if fid (c-pane-balance fid) (c-pane-balance)))
  (ui/refresh-chrome)
  ok)

(defcmd pane/focus-left "Focus pane to the left" [] (pane/focus/dir :left) (ui/refresh-chrome))
(defcmd pane/focus-down "Focus pane below" [] (pane/focus/dir :down) (ui/refresh-chrome))
(defcmd pane/focus-up "Focus pane above" [] (pane/focus/dir :up) (ui/refresh-chrome))
(defcmd pane/focus-right "Focus pane to the right" [] (pane/focus/dir :right) (ui/refresh-chrome))

(defcmd pane/swap-left "Swap active pane left" [] (pane/swap/dir :left) (ui/refresh-chrome))
(defcmd pane/swap-down "Swap active pane down" [] (pane/swap/dir :down) (ui/refresh-chrome))
(defcmd pane/swap-up "Swap active pane up" [] (pane/swap/dir :up) (ui/refresh-chrome))
(defcmd pane/swap-right "Swap active pane right" [] (pane/swap/dir :right) (ui/refresh-chrome))

(defcmd pane/layout/undo "Undo window split layout change" [&opt fid]
  (def ok (if fid (c-pane-undo fid) (c-pane-undo)))
  (if ok (ui/refresh-chrome) (ui/notification/send :info "No layout undo state"))
  ok)

(defcmd pane/layout/redo "Redo window split layout change" [&opt fid]
  (def ok (if fid (c-pane-redo fid) (c-pane-redo)))
  (if ok (ui/refresh-chrome) (ui/notification/send :info "No layout redo state"))
  ok)

(defcmd pane/resize-wider "Widen active split pane" []
  (when-let [pid (cur-pid)]
    (when (c-pane-resize pid :wider 40)
      (ui/refresh-chrome))))

(defcmd pane/resize-narrower "Narrow active split pane" []
  (when-let [pid (cur-pid)]
    (when (c-pane-resize pid :narrower 40)
      (ui/refresh-chrome))))

(defcmd pane/resize-taller "Increase height of active split pane" []
  (when-let [pid (cur-pid)]
    (when (c-pane-resize pid :taller 40)
      (ui/refresh-chrome))))

(defcmd pane/resize-shorter "Decrease height of active split pane" []
  (when-let [pid (cur-pid)]
    (when (c-pane-resize pid :shorter 40)
      (ui/refresh-chrome))))

(defcmd frame/new-window "Open a new OS window frame" []
  (def wb (welcome/ensure-buffer))
  (def fid (frame/window/new {:title "verso" :buf wb}))
  (ui/refresh-chrome fid)
  fid)

# ---------- Buffer, Portal & UI Commands ----------

(defn- switchable-buffers []
  (filter (fn [bid]
            (not= (buf/state/title bid) "scratch"))
          (buf/lifecycle/list)))

(defcmd buf/kill "Destroy active buffer (falls back to prev or *Library*)" []
  (when-let [bid (cur-buf)]
    (buf/lifecycle/destroy bid)
    (ui/refresh-chrome)))

(defcmd buf/next "Cycle forward across open buffers" []
  (def pid (cur-pid))
  (def cur (cur-buf))
  (def bl (switchable-buffers))
  (when (and pid (> (length bl) 0))
    (var idx 0)
    (for i 0 (length bl) (when (= (bl i) cur) (set idx (+ i 1))))
    (pane/buffer/set pid (bl (mod idx (length bl))))
    (ui/refresh-chrome)))

(defcmd buf/prev "Cycle backward across open buffers" []
  (def pid (cur-pid))
  (def cur (cur-buf))
  (def bl (switchable-buffers))
  (when (and pid (> (length bl) 0))
    (var idx (- (length bl) 1))
    (for i 0 (length bl) (when (= (bl i) cur) (set idx (- i 1))))
    (pane/buffer/set pid (bl (mod (+ idx (length bl)) (length bl))))
    (ui/refresh-chrome)))

(defcmd file/open-portal "Open document via native GDBus portal or in-app browser fallback" []
  (portal/file/open
    {:title "Open Document in verso"
     :multiple false
     :filters @[{:name "Documents (*.pdf, *.epub, *.cbz)" :globs @["*.pdf" "*.epub" "*.cbz"]}
                {:name "All Files" :globs @["*"]}]}
    (fn [paths]
      (cond
        (and (indexed? paths) (> (length paths) 0))
        (let [pid (cur-pid)]
          (each p paths
            (verso/open-path p pid)))

        (= paths :fallback)
        (file/open-browser)))))

(defcmd ui/toggle-toc "Toggle left TOC sidebar" [] (ui/toggle-toc-sidebar))
(defcmd ui/toggle-statusline "Toggle bottom modeline visibility" []
  (when-let [fid (cur-fid)
             bid (cur-buf)
             _reader (= (buf/state/type bid) :document)]
    (ui/modeline/toggle fid)))
(defcmd ui/toggle-headerline "Toggle top headerbar visibility" []
  (when-let [fid (cur-fid)
             bid (cur-buf)
             _reader (= (buf/state/type bid) :document)]
    (ui/topbar/toggle fid)))

(defcmd ui/toggle-progress "Toggle header progress bar between :book and :chapter" []
  (def cur (keyword (get-opt :header-progress-mode :book)))
  (def nxt (if (= cur :book) :chapter :book))
  (set-opt :header-progress-mode nxt)
  (ui/refresh-chrome)
  (ui/notification/send :info (string "Progress bar: " (string nxt)) {:timeout-ms 1200}))

(defcmd bookmark/add "Add bookmark at current page" []
  (when-let [bid (cur-buf)
             _is-doc (= (buf/state/type bid) :document)
             info (doc/state/info bid)]
    (def def-title (string "Page " (info :page)))
    (overlay/session/open
      {:mode :picker
       :preset :compact
       :placeholder "Bookmark Title"
       :items @[]
       :on-select (fn [q-or-item]
                    (def t (if (string? q-or-item) q-or-item (get q-or-item :title def-title)))
                    (storage/add-bookmark bid (if (empty? (string/trim t)) def-title t))
                    (ui/notification/send :info (string "Saved bookmark p." (info :page))))})))

(defcmd help/describe-key "Describe next key sequence" [] (modes/start-describe-key))

# ---------- Two-Stage CARET -> VISUAL Navigation & Explicit Copy ----------

(defn- resolve-selection-hex []
  (def pal (theme/palette))
  (def raw (string/trim (or (get-opt :selection-color) "")))
  (if (and (= (length raw) 7) (= (raw 0) 35))
    raw
    (get pal :base09 "#ffaf00")))

(defn- draw-caret [bid]
  (if-let [st (get caret/state bid)]
    (let [col (resolve-selection-hex)
          info (doc/stext/char bid (st :page) (st :cursor))
          cb (get info :char-bbox)
          x0 (if cb (cb 0) 40.0)
          y0 (if cb (cb 1) 60.0)
          x1 (if cb (cb 2) 48.0)
          y1 (if cb (cb 3) 74.0)
          h (max 10.0 (- y1 y0))
          w (max 2.0 (- x1 x0))]
      (overlay/layer/draw bid :caret
        @[[:rect (st :page) x0 y0 w h (string col "34")]
          [:rect (st :page) x0 y0 2.0 h col]]))
    (overlay/layer/draw bid :caret @[])))

(defn- draw-visual-selection [bid]
  (when-let [st (get caret/state bid)]
    (def col (resolve-selection-hex))
    (def sel-col (string col "3c"))
    (def s (min (st :anchor) (st :cursor)))
    (def e (+ 1 (max (st :anchor) (st :cursor))))
    (def res (doc/stext/range bid (st :page) s e))
    (def ops
      (map (fn [q]
             [:rect (st :page) (q 0) (q 1) (max 1 (- (q 2) (q 0))) (max 1 (- (q 3) (q 1))) sel-col])
           (res :quads)))
    (overlay/layer/draw bid :selection ops)))

(defn- move-caret-by-char [bid delta]
  (when-let [st (get caret/state bid)]
    (def nxt (max 0 (min (- (st :total) 1) (+ (st :cursor) delta))))
    (put st :cursor nxt)
    (draw-caret bid)
    (when (mode/active? bid :visual-mode)
      (draw-visual-selection bid))))

(defn- move-caret-by-line [bid dir]
  (when-let [st (get caret/state bid)]
    (def cur-info (doc/stext/char bid (st :page) (st :cursor)))
    (def col (- (st :cursor) (or (get cur-info :line-start) (st :cursor))))
    (def target-idx
      (if (> dir 0)
        (let [nstart (min (- (st :total) 1) (or (get cur-info :line-end) (st :cursor)))]
          (def ninfo (doc/stext/char bid (st :page) nstart))
          (min (- (or (get ninfo :line-end) (+ nstart 1)) 1) (+ nstart col)))
        (let [p-end (- (or (get cur-info :line-start) (st :cursor)) 1)]
          (if (< p-end 0)
            0
            (let [pinfo (doc/stext/char bid (st :page) p-end)
                  pstart (or (get pinfo :line-start) 0)]
              (min p-end (+ pstart col)))))))
    (put st :cursor (max 0 (min (- (st :total) 1) target-idx)))
    (draw-caret bid)
    (when (mode/active? bid :visual-mode)
      (draw-visual-selection bid))))

(defn- move-caret-by-word [bid dir]
  (when-let [st (get caret/state bid)]
    (def cur-info (doc/stext/char bid (st :page) (st :cursor)))
    (def nxt
      (if (> dir 0)
        (let [wend (min (- (st :total) 1) (or (get cur-info :word-end) (+ (st :cursor) 1)))]
          (var i wend)
          (while (and (< i (- (st :total) 1))
                      (let [r (doc/stext/range bid (st :page) i (+ i 1))]
                        (= (string/trim (or (r :text) "")) "")))
            (+= i 1))
          i)
        (let [ws (- (or (get cur-info :word-start) (st :cursor)) 1)]
          (if (<= ws 0)
            0
            (let [wi (doc/stext/char bid (st :page) ws)]
              (or (get wi :word-start) ws))))))
    (put st :cursor (max 0 (min (- (st :total) 1) nxt)))
    (draw-caret bid)
    (when (mode/active? bid :visual-mode)
      (draw-visual-selection bid))))

(defn- move-caret-line-edge [bid to-end?]
  (when-let [st (get caret/state bid)]
    (def info (doc/stext/char bid (st :page) (st :cursor)))
    (put st :cursor
         (if to-end?
           (max 0 (- (or (get info :line-end) 1) 1))
           (max 0 (or (get info :line-start) 0))))
    (draw-caret bid)
    (when (mode/active? bid :visual-mode)
      (draw-visual-selection bid))))

(defn- exit-caret-visual [bid]
  (put caret/state bid nil)
  (put selection/mouse-state bid nil)
  (when (= (buf/state/type bid) :document)
    (overlay/layer/draw bid :caret @[])
    (overlay/layer/draw bid :selection @[]))
  (mode/disable bid :visual-mode)
  (mode/disable bid :caret-mode))

(defn- init-caret [bid]
  (prompt :done
    (def info (doc/state/info bid))
    (when (nil? info) (return :done false))
    (var page (info :page))
    (var start-idx nil)
    (when-let [st (get completion/search-state bid)
               hits (get st :hits)
               len (when (indexed? hits) (length hits))]
      (when (> len 0)
        (def idx (max 0 (min (- len 1) (or (get st :idx) 0))))
        (def h (hits idx))
        (when (h :bbox)
          (def hp (or (h :page) page))
          (def b (h :bbox))
          (def hit (doc/stext/hit bid hp (* 0.5 (+ (b 0) (b 2))) (* 0.5 (+ (b 1) (b 3)))))
          (when (and hit (hit :valid))
            (set page hp)
            (set start-idx (hit :char-idx))))))
    (when (nil? start-idx)
      (when-let [anc (doc/state/caret-anchor bid)]
        (when (number? (get anc :page))
          (set page (anc :page)))
        (when (number? (get anc :char-idx))
          (set start-idx (anc :char-idx)))))
    (def r0 (doc/stext/range bid page 0 1))
    (def total (or (get r0 :total) 0))
    (when (<= total 0)
      (ui/notification/send :warn "No extractable text on this page" {:timeout-ms 1500})
      (return :done false))
    (when (nil? start-idx)
      (def hit (doc/stext/hit bid page 120 180))
      (set start-idx (if (and hit (hit :valid)) (hit :char-idx) 0)))
    (put caret/state bid @{:page page :anchor start-idx :cursor start-idx :total total})
    (draw-caret bid)
    true))

(defn- copy-active-or-visual [bid]
  (cond
    (and (mode/active? bid :visual-mode) (get caret/state bid))
    (let [st (get caret/state bid)
          s (min (st :anchor) (st :cursor))
          e (+ 1 (max (st :anchor) (st :cursor)))
          res (doc/stext/range bid (st :page) s e)
          txt (or (get res :text) "")
          pg (st :page)]
      (exit-caret-visual bid)
      (if (empty? txt)
        (ui/notification/send :info "Empty selection" {:timeout-ms 1200})
        (clipboard/record bid txt pg)))

    (get selection/mouse-state bid)
    (let [ms (get selection/mouse-state bid)]
      (clipboard/record bid (ms :text) (ms :page)))

    true
    (ui/notification/send :info "No active selection to copy" {:timeout-ms 1200})))

(defcmd vim/toggle-caret "Stage 1: V enters CARET mode; second V promotes CARET->VISUAL; third exits" []
  (when-let [bid (cur-buf)]
    (cond
      (not= (buf/state/type bid) :document)
      (ui/notification/send :warn "Caret/Visual mode requires a document buffer" {:timeout-ms 1200})

      (mode/active? bid :visual-mode)
      (exit-caret-visual bid)

      (mode/active? bid :caret-mode)
      (when-let [st (get caret/state bid)]
        (put st :anchor (st :cursor))
        (mode/enable bid :visual-mode)
        (draw-visual-selection bid))

      true
      (when (init-caret bid)
        (mode/enable bid :caret-mode)))))

(defcmd copy "Copy active selection or VISUAL range to clipboard" []
  (when-let [bid (cur-buf)]
    (copy-active-or-visual bid)))

(defcmd vim/exit-modes "Exit CARET/VISUAL/HINT/MAG modes, close popovers, clear selection & search" []
  (ui/popover/hide)
  (when-let [bid (cur-buf)]
    (put hint/state bid nil)
    (when (= (buf/state/type bid) :document)
      (overlay/layer/draw bid :hints @[])
      (doc/magnifier/set bid false)
      (doc/region/cancel bid))
    (completion/clear-search-quiet bid)
    (mode/disable bid :hint-mode)
    (mode/disable bid :magnifier-mode)
    (exit-caret-visual bid)
    (hook/run :on-selection-clear bid)))

# :on-cancel cancellation policy now lives in runtime/overlay.janet.
# Vim-mode exits remain in the normal dispatch-key keymaps so that pending
# prefixes and describe-key state are still unwound correctly.

(defmode :caret-mode
  {:keymap @{"h" (fn [c _] (when-let [b (cur-buf)] (move-caret-by-char b (- c))))
             "l" (fn [c _] (when-let [b (cur-buf)] (move-caret-by-char b c)))
             "j" (fn [c _] (when-let [b (cur-buf)] (for _ 0 c (move-caret-by-line b 1))))
             "k" (fn [c _] (when-let [b (cur-buf)] (for _ 0 c (move-caret-by-line b -1))))
             "w" (fn [c _] (when-let [b (cur-buf)] (for _ 0 c (move-caret-by-word b 1))))
             "b" (fn [c _] (when-let [b (cur-buf)] (for _ 0 c (move-caret-by-word b -1))))
             "0" (fn [_ _] (when-let [b (cur-buf)] (move-caret-line-edge b false)))
             "$" (fn [_ _] (when-let [b (cur-buf)] (move-caret-line-edge b true)))
             "v" "vim/toggle-caret"
             "ESC" "vim/exit-modes"
             "C-g" "vim/exit-modes"}
   :modeline "CARET"})

(defmode :visual-mode
  {:keymap @{"h" (fn [c _] (when-let [b (cur-buf)] (move-caret-by-char b (- c))))
             "l" (fn [c _] (when-let [b (cur-buf)] (move-caret-by-char b c)))
             "j" (fn [c _] (when-let [b (cur-buf)] (for _ 0 c (move-caret-by-line b 1))))
             "k" (fn [c _] (when-let [b (cur-buf)] (for _ 0 c (move-caret-by-line b -1))))
             "w" (fn [c _] (when-let [b (cur-buf)] (for _ 0 c (move-caret-by-word b 1))))
             "b" (fn [c _] (when-let [b (cur-buf)] (for _ 0 c (move-caret-by-word b -1))))
             "0" (fn [_ _] (when-let [b (cur-buf)] (move-caret-line-edge b false)))
             "$" (fn [_ _] (when-let [b (cur-buf)] (move-caret-line-edge b true)))
             "y" "copy"
             "v" "vim/exit-modes"
             "ESC" "vim/exit-modes"
             "C-g" "vim/exit-modes"}
   :modeline "VISUAL"})

# ---------- Hint-Jump Mode (link labels) ----------

(def- hint-alphabet "asdfghjklqwertyuiopzxcvbnm")

(defn- generate-hint-labels [total]
  (def n (length hint-alphabet))
  (def max-cap (* n n))
  (def cnt (min total max-cap))
  (def labels @[])
  (if (<= cnt n)
    (for i 0 cnt
      (array/push labels (string/slice hint-alphabet i (+ i 1))))
    (for i 0 cnt
      (def a (div i n))
      (def b (mod i n))
      (array/push labels
        (string (string/slice hint-alphabet a (+ a 1))
                (string/slice hint-alphabet b (+ b 1))))))
  labels)

(defn- render-hint-layer [bid st]
  (def pal (theme/palette))
  (def pfx (or (get st :prefix) ""))
  (def ops @[])
  (def box-col (string (get pal :base09 "#ffaf00") "24"))
  (each entry (st :ordered)
    (def lbl (entry :label))
    (when (string/has-prefix? pfx lbl)
      (def pg (entry :page))
      (def l (entry :link))
      (def b (l :bbox))
      (def bg (if (empty? pfx) (get pal :base09 "#ffaf00") (get pal :base07 "#00afaf")))
      (array/push ops [:rect pg (b 0) (b 1) (max 10 (- (b 2) (b 0))) (max 10 (- (b 3) (b 1))) box-col])
      (array/push ops [:label pg (b 0) (max 0.0 (- (b 1) 14.0)) lbl (get pal :base00 "#121212") 10.5 bg (get pal :base06 "#ffffff")])))
  (overlay/layer/draw bid :hints ops))

(defcmd hint/activate "Show keyboard hint labels on visible links" []
  (prompt :done
    (def bid (cur-buf))
    (def info (when (and bid (= (buf/state/type bid) :document)) (doc/state/info bid)))
    (when (or (nil? bid) (nil? info)) (return :done nil))
    (def vpages
      (let [vp (doc/page/visible bid)]
        (if (and (indexed? vp) (> (length vp) 0)) vp @[(info :page)])))
    (def found @[])
    (each pg vpages
      (each l (doc/content/links bid pg)
        (array/push found @{:page pg :link l})))
    (when (empty? found)
      (ui/notification/send :info "No links on visible pages" {:timeout-ms 1200})
      (return :done nil))
    (def labels (generate-hint-labels (length found)))
    (def map-items @{})
    (def ordered @[])
    (for i 0 (length labels)
      (def lbl (labels i))
      (def item (merge (found i) @{:label lbl}))
      (put map-items lbl item)
      (array/push ordered item))
    (def st @{:prefix "" :items map-items :ordered ordered})
    (put hint/state bid st)
    (render-hint-layer bid st)
    (mode/enable bid :hint-mode)))

(defn- hint-handle-key [bid key-str]
  (cond
    (or (= key-str "ESC") (= key-str "C-g"))
    (do
      (put hint/state bid nil)
      (overlay/layer/draw bid :hints @[])
      (mode/disable bid :hint-mode))

    (= key-str "BS")
    (when-let [st (get hint/state bid)]
      (def pfx (st :prefix))
      (when (> (length pfx) 0)
        (put st :prefix (string/slice pfx 0 (- (length pfx) 1)))
        (render-hint-layer bid st)))

    true
    (when-let [st (get hint/state bid)]
      (def typed (string (st :prefix) key-str))
      (if-let [entry ((st :items) typed)]
        (let [link (entry :link)
              uri (or (link :uri) (link :target) "")]
          (put hint/state bid nil)
          (overlay/layer/draw bid :hints @[])
          (mode/disable bid :hint-mode)
          (if (and (link :external) (not (empty? uri)))
            (portal/uri/open uri)
            (when (and (link :page) (> (link :page) 0))
              (jump/record bid)
              (doc/navigation/goto bid (link :page)))))
        (let [matches (filter |(string/has-prefix? typed $) (keys (st :items)))]
          (if (empty? matches)
            (do
              (put hint/state bid nil)
              (overlay/layer/draw bid :hints @[])
              (mode/disable bid :hint-mode))
            (do
              (put st :prefix typed)
              (render-hint-layer bid st))))))))

(defmode :hint-mode
  {:keymap @{:any (fn [_cnt key-str]
                    (when-let [bid (cur-buf)]
                      (hint-handle-key bid key-str)))}
   :modeline "HINT"})

# ---------- Unified Yomitan At-Point & Smart K ----------

(defn- point-word-and-bbox [bid]
  (when-let [info (when (and bid (= (buf/state/type bid) :document)) (doc/state/info bid))]
    (def p (info :page))
    (var word nil)
    (var bbox nil)
    (var pg p)
    (cond
      (and (mode/active? bid :visual-mode) (get caret/state bid))
      (let [st (get caret/state bid)
            s (min (st :anchor) (st :cursor))
            e (+ 1 (max (st :anchor) (st :cursor)))
            res (doc/stext/range bid (st :page) s e)
            ch (doc/stext/char bid (st :page) s)]
        (set pg (st :page))
        (set word (get res :text))
        (set bbox (get ch :char-bbox)))

      (and (mode/active? bid :caret-mode) (get caret/state bid))
      (let [st (get caret/state bid)
            ch (doc/stext/char bid (st :page) (st :cursor))
            ws (get ch :word-start)
            we (get ch :word-end)]
        (set pg (st :page))
        (set bbox (get ch :char-bbox))
        (when (and ws we (> we ws))
          (set word (get (doc/stext/range bid (st :page) ws we) :text))))

      (get selection/mouse-state bid)
      (let [ms (get selection/mouse-state bid)
            rng (get ms :range)
            ch (when (and rng (> (length rng) 0)) (doc/stext/char bid (or (ms :page) p) (rng 0)))]
        (set pg (or (ms :page) p))
        (set word (ms :text))
        (set bbox (or (when ch (get ch :char-bbox))
                      (when (and yomitan/last-hover (= (yomitan/last-hover :buf-id) bid))
                        (yomitan/last-hover :bbox)))))

      (and yomitan/last-hover (= (yomitan/last-hover :buf-id) bid))
      (do
        (set word (yomitan/last-hover :word))
        (set bbox (yomitan/last-hover :bbox))))
    @{:word word :bbox bbox :page pg}))

(defcmd yomitan/lookup-at-point "Look up selection, caret word, or hovered word in Yomitan" []
  (prompt :done
    (def bid (cur-buf))
    (if (and bid (= (buf/state/type bid) :document))
      (if-let [pt (point-word-and-bbox bid)
               w (let [raw (pt :word)] (when (and raw (not (empty? (string/trim raw)))) (string/trim raw)))]
        (do
          (def hits (yomitan/lookup w bid (pt :bbox) (pt :page)))
          (when (empty? hits)
            (ui/notification/send :info (string "No Yomitan entry for: " w) {:timeout-ms 1500}))
          hits)
        (yomitan/lookup-prompt))
      (yomitan/lookup-prompt))))

(defcmd smart/peek-or-lookup "Context K: peek internal footnote if on link, else Yomitan lookup" []
  (when-let [bid (cur-buf)
             _is-doc (= (buf/state/type bid) :document)
             info (doc/state/info bid)]
    (def page (info :page))
    (def pt (point-word-and-bbox bid))
    (def hover-w (when pt (pt :word)))
    (def hover-bb (when pt (pt :bbox)))
    (if-let [link (and hover-bb (footnote/find-link-at bid page hover-bb))]
      (footnote/peek-link bid link hover-bb page)
      (let [hits (if (and hover-w (not (empty? (string/trim hover-w))))
                   (yomitan/lookup (string/trim hover-w) bid hover-bb page)
                   @[])]
        (when (empty? hits)
          (if-let [l (footnote/find-link-at bid page)]
            (footnote/peek-link bid l (l :bbox) page)
            (ui/notification/send :info (if (and hover-w (not (empty? (string/trim hover-w))))
                               (string "No definition for: " (string/trim hover-w))
                               "Point at a word or link to inspect")
                       {:timeout-ms 1500})))))))

# ---------- Document Major Modes ----------

(def- doc-common-keymap
  @{"j" "doc/scroll-down"
    "k" "doc/scroll-up"
    "h" "doc/scroll-left"
    "l" "doc/scroll-right"
    "d" "doc/scroll-half-down"
    "u" "doc/scroll-half-up"
    "C-d" "doc/scroll-half-down"
    "C-u" "doc/scroll-half-up"
    "C-f" "doc/next-page"
    "C-b" "doc/prev-page"
    "BS" "doc/scroll-half-up"
    "DOWN" "doc/scroll-down"
    "UP" "doc/scroll-up"
    "LEFT" "doc/scroll-left"
    "RIGHT" "doc/scroll-right"
    "PGDN" "doc/next-page"
    "PGUP" "doc/prev-page"
    "HOME" "doc/goto-top"
    "END" (fn [_ _] (doc/goto-bottom nil))
    "TAB" "ui/toggle-toc"
    "J" "doc/next-page"
    "K" "doc/prev-page"
    "]" "doc/next-chapter"
    "[" "doc/prev-chapter"
    "C-o" "jump/back"
    "C-i" "jump/forward"
    "g" @{"g" "doc/goto-top"
          "k" "smart/peek-or-lookup"
          :_label "+goto"}
    "G" (fn [_ _] (doc/goto-bottom modes/*explicit-count*))
    "+" "doc/zoom-in"
    "=" "doc/zoom-in"
    "-" "doc/zoom-out"
    "_" "doc/zoom-out"
    "0" "doc/zoom-reset"
    "s" "doc/fit-width"
    "W" "doc/fit-width"
    "a" "doc/fit-best"
    "f" "hint/activate"
    "F" "hint/activate"
    ";" "hint/activate"
    "H" "doc/fit-height"
    "c" "doc/fit-content"
    "z" @{"r" "doc/zoom-reset" :_label "+zoom"}
    "r" "doc/reload-active"
    "C-r" "doc/recolor-dark"
    "m" "magnifier/toggle"
    "v" "vim/toggle-caret"
    "y" "copy"
    "/" "completion/open-search"
    "n" "completion/search-next"
    "N" "completion/search-prev"
    "ESC" "vim/exit-modes"})

(defmode :pdf-mode
  {:keymap (merge @{} doc-common-keymap)
   :modeline "PDF"})

(defmode :epub-mode
  {:keymap (merge @{} doc-common-keymap)
   :modeline "EPUB"})

(defmode :comic-mode
  {:keymap (merge @{} doc-common-keymap)
   :modeline "COMIC"})

(defmode :dark-mode {:keymap @{} :modeline "DARK"})
(defmode :sepia-mode {:keymap @{} :modeline "SEPIA"})

(hook/add :on-doc-open :attach-major-mode
  (fn [buf-id _path]
    (when-let [info (doc/state/info buf-id)]
      (unless (info :needs-password)
        (cond
          (= (info :kind) :comic)
          (mode/enable buf-id :comic-mode)

          (or (= (info :kind) :epub) (info :reflowable))
          (do
            (mode/enable buf-id :epub-mode)
            (config/apply-epub-layout buf-id))

          true
          (mode/enable buf-id :pdf-mode)))))
  {:priority 15})

# ---------- Global Bindings & SPC Leader Keytree ----------

(bind-global "M-x" "command-prompt")
(bind-global "M-:" "eval/expression")
(bind-global "C-=" "doc/zoom-in")
(bind-global "C--" "doc/zoom-out")
(bind-global "C-0" "doc/zoom-reset")
(bind-global "C-c" "copy")
(bind-global "F11" "ui/toggle-zen")
(bind-global "C-h" "pane/focus-left")
(bind-global "C-j" "pane/focus-down")
(bind-global "C-k" "pane/focus-up")
(bind-global "C-l" "pane/focus-right")
(bind-global "M-RIGHT" "pane/resize-wider")
(bind-global "M-LEFT" "pane/resize-narrower")
(bind-global "M-UP" "pane/resize-taller")
(bind-global "M-DOWN" "pane/resize-shorter")
(defcmd popover/scroll-down "Scroll definition popup down" []
  (ui/popover/scroll 72))

(defcmd popover/scroll-up "Scroll definition popup up" []
  (ui/popover/scroll -72))

(bind-global "C-n" "popover/scroll-down")
(bind-global "C-p" "popover/scroll-up")
(bind-global "C-w"
  @{"v" "pane/split-vertical"
    "s" "pane/split-horizontal"
    "h" "pane/focus-left"
    "j" "pane/focus-down"
    "k" "pane/focus-up"
    "l" "pane/focus-right"
    "H" "pane/swap-left"
    "J" "pane/swap-down"
    "K" "pane/swap-up"
    "L" "pane/swap-right"
    ">" "pane/resize-wider"
    "<" "pane/resize-narrower"
    "+" "pane/resize-taller"
    "-" "pane/resize-shorter"
    "c" "pane/close-current"
    "q" "pane/close-current"
    "o" "pane/maximize"
    "=" "pane/layout/balance"
    "u" "pane/layout/undo"
    "U" "pane/layout/redo"
    "n" "frame/new-window"
    :_label "+window"})

(def leader-map
  @{"SPC" "command-prompt"
    "," "completion/open-unified-switcher"
    "<" "completion/open-all-buffers"
    "/" "completion/open-search"
    ":" "eval/expression"
    "f" @{"f" "file/open-portal"
          "l" "library/open"
          "r" "completion/open-recents"
          "R" "config/reload"
          "e" "doc/reload-active"
          :_label "+file"}
    "b" @{"b" "completion/open-buffers"
          "a" "completion/open-all-buffers"
          "k" "buf/kill"
          "n" "buf/next"
          "p" "buf/prev"
          "w" "welcome/open"
          :_label "+buffer"}
    "w" @{"h" "pane/focus-left"
          "j" "pane/focus-down"
          "k" "pane/focus-up"
          "l" "pane/focus-right"
          "H" "pane/swap-left"
          "J" "pane/swap-down"
          "K" "pane/swap-up"
          "L" "pane/swap-right"
          "v" "pane/split-vertical"
          "s" "pane/split-horizontal"
          "c" "pane/close-current"
          "q" "pane/close-current"
          "o" "pane/maximize"
          "=" "pane/layout/balance"
          ">" "pane/resize-wider"
          "<" "pane/resize-narrower"
          "+" "pane/resize-taller"
          "-" "pane/resize-shorter"
          "u" "pane/layout/undo"
          "U" "pane/layout/redo"
          "C-r" "pane/layout/redo"
          "n" "frame/new-window"
          :_label "+window"}
    "t" @{"t" "ui/toggle-toc"
          "j" "completion/open-toc-jump"
          "d" "doc/recolor-dark"
          "s" "doc/recolor-sepia"
          "c" "theme/select"
          "P" "ui/toggle-progress"
          "q" "dialogue/toggle"
          "m" "magnifier/toggle"
          "D" "discord/toggle"
          "z" "ui/toggle-zen"
          "r" "repl/toggle"
          :_label "+toggle"}
    "s" @{"s" "completion/open-search"
          "b" "completion/open-bookmarks"
          "m" "bookmark/add"
          "y" "completion/open-clipboard-ring"
          "p" "footnote/peek-at-point"
          "c" "completion/clear-search"
          :_label "+search"}
    "d" @{"d" "yomitan/lookup-at-point"
          "i" "yomitan/import-file"
          "D" "yomitan/download-prompt"
          "u" "yomitan/download-defaults"
          "o" "ocr/run-page"
          "r" "ocr/run-region"
          "O" "ocr/run-document"
          :_label "+dict"}
    "m" @{"s" "comix/search"
          "o" "comix/open-url"
          :_label "+comix"}
    "r" @{"b" "repl/popup"
          "e" "eval/expression"
          :_label "+repl"}
    "h" @{"l" "log/open"
          "a" "analytics/open"
          "k" "help/describe-key"
          "b" "help/bindings"
          :_label "+help"}
    "a" @{"p" "tts/toggle-play"
          "s" "tts/stop"
          "b" "tts/bake-chapter"
          "B" "tts/bake-book"
          "c" "tts/cast-editor"
          "j" "tts/chapter-picker"
          "h" "tts/seek-back"
          "l" "tts/seek-forward"
          "+" "tts/speed-up"
          "-" "tts/speed-down"
          "v" "tts/toggle-bar"
          "r" "tts/rebake"
          "R" "tts/recast"
          "i" "tts/inspect"
          "e" "tts/export"
          "V" "tts/voices"
          "S" "tts/status"
          "L" "tts/library"
          "d" "tts/doctor"
          "x" "tts/clear"
          :_label "+audio"}
     "Q" @{"s" "session/save"
           "r" "session/restore"
           :_label "+session"}
    :_label "+leader"})

(put modes/global-map "SPC" leader-map)

# Register command key hints for the command prompt & help/bindings
(commands/set-key-hint "command-prompt" "SPC SPC")
(commands/set-key-hint "completion/open-unified-switcher" "SPC ,")
(commands/set-key-hint "completion/open-all-buffers" "SPC <")
(commands/set-key-hint "completion/open-search" "/ | SPC s s")
(commands/set-key-hint "file/open-portal" "SPC f f")
(commands/set-key-hint "library/open" "SPC f l")
(commands/set-key-hint "completion/open-recents" "SPC f r")
(commands/set-key-hint "config/reload" "SPC f R")
(commands/set-key-hint "doc/reload-active" "SPC f e")
(commands/set-key-hint "completion/open-buffers" "SPC b b")
(commands/set-key-hint "buf/kill" "SPC b k")
(commands/set-key-hint "welcome/open" "SPC b w")
(commands/set-key-hint "frame/new-window" "SPC w n")
(commands/set-key-hint "ui/toggle-toc" "SPC t t")
(commands/set-key-hint "completion/open-toc-jump" "SPC t j")
(commands/set-key-hint "dialogue/toggle" "SPC t q")
(commands/set-key-hint "magnifier/toggle" "m | SPC t m")
(commands/set-key-hint "discord/toggle" "SPC t D")
(commands/set-key-hint "ui/toggle-zen" "SPC t z | F11")
(commands/set-key-hint "repl/toggle" "SPC t r")
(commands/set-key-hint "bookmark/add" "SPC s m")
(commands/set-key-hint "footnote/peek-at-point" "SPC s p")
(commands/set-key-hint "completion/clear-search" "SPC s c")
(commands/set-key-hint "doc/next-page" "J | PGDN")
(commands/set-key-hint "doc/prev-page" "K | PGUP")
(commands/set-key-hint "smart/peek-or-lookup" "g k")
(commands/set-key-hint "yomitan/lookup-at-point" "SPC d d")
(commands/set-key-hint "yomitan/import-file" "SPC d i")
(commands/set-key-hint "yomitan/download-prompt" "SPC d D")
(commands/set-key-hint "yomitan/download-defaults" "SPC d u")
(commands/set-key-hint "comix/search" "SPC m s")
(commands/set-key-hint "comix/open-url" "SPC m o")
(commands/set-key-hint "doc/fit-width" "s | W")
(commands/set-key-hint "doc/fit-best" "a")
(commands/set-key-hint "hint/activate" "f | ;")
(commands/set-key-hint "ocr/run-page" "SPC d o")
(commands/set-key-hint "ocr/run-region" "SPC d r")
(commands/set-key-hint "log/open" "SPC h l")
(commands/set-key-hint "analytics/open" "SPC h a")
(commands/set-key-hint "pane/resize-wider" "SPC w > | M-RIGHT")
(commands/set-key-hint "pane/resize-narrower" "SPC w < | M-LEFT")
(commands/set-key-hint "pane/resize-taller" "SPC w + | M-UP")
(commands/set-key-hint "pane/resize-shorter" "SPC w - | M-DOWN")
(commands/set-key-hint "eval/expression" "M-: | SPC :")
(commands/set-key-hint "repl/popup" "SPC r b")
(commands/set-key-hint "help/describe-key" "SPC h k")
(commands/set-key-hint "help/bindings" "SPC h b")
(commands/set-key-hint "tts/toggle-play" "SPC a p")
(commands/set-key-hint "tts/stop" "SPC a s")
(commands/set-key-hint "tts/bake-chapter" "SPC a b")
(commands/set-key-hint "tts/bake-book" "SPC a B")
(commands/set-key-hint "tts/cast-editor" "SPC a c")
(commands/set-key-hint "tts/chapter-picker" "SPC a j")
(commands/set-key-hint "tts/seek-back" "SPC a h")
(commands/set-key-hint "tts/seek-forward" "SPC a l")
(commands/set-key-hint "tts/speed-up" "SPC a +")
(commands/set-key-hint "tts/speed-down" "SPC a -")
(commands/set-key-hint "tts/toggle-bar" "SPC a v")
(commands/set-key-hint "tts/rebake" "SPC a r")
(commands/set-key-hint "tts/recast" "SPC a R")
(commands/set-key-hint "tts/inspect" "SPC a i")
(commands/set-key-hint "tts/export" "SPC a e")
(commands/set-key-hint "tts/voices" "SPC a V")
(commands/set-key-hint "tts/status" "SPC a S")
(commands/set-key-hint "tts/library" "SPC a L")
(commands/set-key-hint "tts/doctor" "SPC a d")
(commands/set-key-hint "tts/clear" "SPC a x")
(commands/set-key-hint "session/save" "SPC Q s")
(commands/set-key-hint "session/restore" "SPC Q r")
(commands/set-key-hint "copy" "y | C-c")
