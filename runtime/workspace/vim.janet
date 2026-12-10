# runtime/workspace/vim.janet — CARET/VISUAL (explicit copy only), Password PDFs, CBZ Comic Mode, Yomitan Lookup & SPC Leader Keytree

(import core/hooks :prefix "")
(import core/commands :prefix "")
(import core/modes :prefix "")
(import ui/decorations :prefix "")
(import core/config :prefix "")
(import workspace/repl :prefix "")
(import workspace/storage :prefix "")
(import workspace/session :prefix "")
(import ui/log :prefix "")
(import ui/chrome :prefix "")
(import ui/completion :prefix "")
(import plugins/dialogue :prefix "")
(import workspace/analytics :prefix "")
(import ui/welcome :prefix "")
(import workspace/library :prefix "")
(import workspace/footnote :prefix "")
(import plugins/yomitan :prefix "")
(import plugins/ocr :prefix "")
(import plugins/discord :prefix "")
(import core/history :prefix "")
(import workspace/open :prefix "")
(import ui/links :prefix "")
(import workspace/selection :prefix "")
(import workspace/clipboard :prefix "")

(defn- cur-fid [] (frame/window/current))
(defn- cur-pid [] (when-let [fid (cur-fid)] (frame/focus/pane fid)))
(defn- cur-buf [] (when-let [pid (cur-pid)] (pane/buffer/get pid)))

# ---------- Selection State & Explicit Copy (NO auto-copy) ----------

# `caret/state` and `selection/mouse-state` are the :caret/:mouse domain
# tables owned by runtime/workspace/selection.janet (kept under their legacy names).
(setdyn :verso/caret-state caret/state)
(setdyn :verso/selection-state selection/mouse-state)
(defn clipboard/record "Compatibility wrapper: copy via the shared `clipboard/*` API." [buf-id text &opt page]
  (def p (or page (when-let [info (doc/state/info buf-id)] (info :page)) 1))
  (clipboard/copy text buf-id p))

# Mouse drag/double/triple-click ONLY stores active selection — NEVER touches clipboard!
(hook/add :on-selection :vim-mouse-selection
  (fn [buf-id text page range]
    (if (and text (not (empty? text)))
      (let [a (or (get range :start) 0)
            e (or (get range :end) a)]
        (selection/start :mouse a buf-id {:page page :text text :range range :cursor e}))
      (selection/clear :mouse buf-id)))
  {:priority 30})

(hook/add :on-selection-clear :vim-mouse-selection-clear
  (fn [buf-id] (selection/clear :mouse buf-id))
  {:priority 30})

# ---------- Jump List (C-o / C-i) ----------

# Per-buffer back/forward stacks are two namespaces of the shared :jump
# domain. Behaviour (including the 64 entry cap) matches the old vectors.
(defn- jump/back-key [bid] (string "back:" bid))
(defn- jump/fwd-key [bid] (string "fwd:" bid))
(defn- jump/position [info] @{:page (info :page) :y (or (info :y-offset) 0.0)})
(defn jump/record
  "Push the current (or EXPLICIT-PAGE) position of BUF-ID onto its back jump history and clear forward jumps."
  [buf-id &opt explicit-page]
  (when-let [info (doc/state/info buf-id)]
    (unless (info :needs-password)
      (def p (or explicit-page (info :page)))
      (def bkey (jump/back-key buf-id))
      (def items (history/list :jump nil bkey))
      (when (or (empty? items)
                (not= (get (or (history/payload (last items)) {}) :page) p))
        (history/push :jump (string p) {:page p :y (or (info :y-offset) 0.0)} bkey)
        (while (> (length (history/list :jump nil bkey)) 64) (history/drop-oldest :jump bkey))
        (history/clear :jump (jump/fwd-key buf-id))))))

(hook/add :on-jump-record :vim-jump-record
  (fn [buf-id &opt p] (jump/record buf-id p))
  {:priority 20})

(defcmd jump/back "Jump backward in document jump list (C-o)" []
  (when-let [bid (cur-buf)
             info (doc/state/info bid)]
    (when-let [dest (history/pop :jump (jump/back-key bid))]
      (history/push :jump (string (get dest :page 1)) (jump/position info) (jump/fwd-key bid))
      (doc/navigation/goto bid (get dest :page) (or (get dest :y) 0.0)))))

(defcmd jump/forward "Jump forward in document jump list (C-i)" []
  (when-let [bid (cur-buf)
             info (doc/state/info bid)]
    (when-let [dest (history/pop :jump (jump/fwd-key bid))]
      (history/push :jump (string (get dest :page 1)) (jump/position info) (jump/back-key bid))
      (doc/navigation/goto bid (get dest :page) (or (get dest :y) 0.0)))))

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
    (let [fid (frame/window/new {:title title :buf bid})] (ui/refresh-chrome fid)))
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
                       (when (info :needs-password) (buf/lifecycle/destroy bid)))))})))

(defn verso/document-open "Open PATH as a document (deduplication + locked PDF password prompt)."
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

(open/register :document
  (fn [p o] (verso/document-open p (o :target-pid)))
  (fn [p] (and (string? p) (not (empty? p)) (not= :directory (get (or (os/stat p) {}) :mode)))))

(defn verso/open-path "Open a path as a document through the shared `open/resolve` policy."
  [path &opt target-pid] (open/resolve path {:target-pid target-pid :kind :document}))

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
    (each e toc (when (< (e :page) p) (set prev e)))
    (when prev
      (jump/record bid p)
      (doc/navigation/goto bid (prev :page)))))

(defn- smooth? [] (true? (get-opt :ui/navigation/smooth-scroll true)))
(defcmd doc/scroll-down "Scroll down" []
  (when-let [bid (cur-buf)]
    (def step (max 16 (or (get-opt :ui/navigation/scroll-step) 96)))
    (doc/navigation/scroll bid 0 step {:smooth (smooth?)})))

(defcmd doc/scroll-up "Scroll up" []
  (when-let [bid (cur-buf)]
    (def step (max 16 (or (get-opt :ui/navigation/scroll-step) 96)))
    (doc/navigation/scroll bid 0 (- step) {:smooth (smooth?)})))

(defcmd doc/scroll-half-down "Scroll half screen down" []
  (when-let [bid (cur-buf) info (doc/state/info bid)]
    (def ratio (max 0.1 (min 1.0 (or (get-opt :ui/navigation/move-screen-ratio) 0.5))))
    (def step (max 120 (* ratio (or (info :viewport-h) 720))))
    (doc/navigation/scroll bid 0 step {:smooth (smooth?)})))

(defcmd doc/scroll-half-up "Scroll half screen up" []
  (when-let [bid (cur-buf) info (doc/state/info bid)]
    (def ratio (max 0.1 (min 1.0 (or (get-opt :ui/navigation/move-screen-ratio) 0.5))))
    (def step (max 120 (* ratio (or (info :viewport-h) 720))))
    (doc/navigation/scroll bid 0 (- step) {:smooth (smooth?)})))

(defcmd doc/scroll-left "Scroll left" []
  (when-let [bid (cur-buf)]
    (def step (max 16 (or (get-opt :ui/navigation/scroll-step) 96)))
    (doc/navigation/scroll bid (- step) 0 {:smooth (smooth?)})))

(defcmd doc/scroll-right "Scroll right" []
  (when-let [bid (cur-buf)]
    (def step (max 16 (or (get-opt :ui/navigation/scroll-step) 96)))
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

(defcmd doc/zoom-in "Zoom in by configured :ui/navigation/zoom-step" []
  (when-let [bid (cur-buf) info (doc/state/info bid)]
    (def zf (max 1.01 (or (get-opt :ui/navigation/zoom-step) 1.15)))
    (doc/zoom/set bid (* (info :zoom) zf))
    (ui/refresh-chrome)))

(defcmd doc/zoom-out "Zoom out by configured :ui/navigation/zoom-step" []
  (when-let [bid (cur-buf) info (doc/state/info bid)]
    (def zf (max 1.01 (or (get-opt :ui/navigation/zoom-step) 1.15)))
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

(defn- toggle-recolor "Toggle one GPU recolor mode (`:dark` or `:sepia`) on the active document." [recolor-kw]
  (when-let [bid (cur-buf)
             _is-doc (= (buf/state/type bid) :document)]
    (def info (doc/state/info bid))
    (if (and info (= (info :kind) :comic) (true? (get-opt :comic/disable-recolor true)))
      (ui/notification/send :info "Recolor disabled for CBZ comics" {:timeout-ms 1200})
      (let [on-mode (if (= recolor-kw :dark) :dark-mode :sepia-mode)
            off-mode (if (= recolor-kw :dark) :sepia-mode :dark-mode)
            pal (theme/palette (if (= recolor-kw :dark) nil :sepia))
            contrast (or (get-opt :theme/dark-mode-contrast) 1.0)]
        (mode/disable bid off-mode)
        (if (= (get info :recolor) recolor-kw)
          (do (mode/disable bid on-mode) (doc/recolor/set bid :none))
          (do
            (mode/enable bid on-mode)
            (doc/recolor/set bid recolor-kw
                             {:bg (pal :base00) :fg (pal :base05) :contrast contrast})))))))

(defcmd doc/recolor-dark "Toggle GPU dark-mode recoloring" [] (toggle-recolor :dark))
(defcmd doc/recolor-sepia "Toggle GPU sepia-mode recoloring" [] (toggle-recolor :sepia))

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
  (when-let [pid (cur-pid)] (when (c-pane-resize pid :wider 40) (ui/refresh-chrome))))

(defcmd pane/resize-narrower "Narrow active split pane" []
  (when-let [pid (cur-pid)] (when (c-pane-resize pid :narrower 40) (ui/refresh-chrome))))

(defcmd pane/resize-taller "Increase height of active split pane" []
  (when-let [pid (cur-pid)] (when (c-pane-resize pid :taller 40) (ui/refresh-chrome))))

(defcmd pane/resize-shorter "Decrease height of active split pane" []
  (when-let [pid (cur-pid)] (when (c-pane-resize pid :shorter 40) (ui/refresh-chrome))))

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
        (let [pid (cur-pid)] (each p paths (open/resolve p {:target-pid pid :kind :document})))
        (= paths :fallback)
        (file/open-browser)))))

(defcmd ui/toggle-toc "Toggle left TOC sidebar" [] (ui/toggle-toc-sidebar))
(defcmd ui/toggle-progress "Toggle header progress bar between :book and :chapter" []
  (def cur (keyword (get-opt :ui/header/progress-mode :book)))
  (def nxt (if (= cur :book) :chapter :book))
  (set-opt :ui/header/progress-mode nxt)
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
(commands/alias "help/key" "help/describe-key")

# ---------- Two-Stage CARET -> VISUAL Navigation & Explicit Copy ----------

(defn- resolve-selection-hex []
  (def pal (theme/palette))
  (def raw (string/trim (or (get-opt :theme/selection-color) "")))
  (if (and (= (length raw) 7) (= (raw 0) 35))
    raw
    (get pal :base09 "#ffaf00")))

(defn- draw-caret [bid]
  (if-let [st (selection/state :caret bid)]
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
        @[[:rect (st :page) x0 y0 w h (string col "34")] [:rect (st :page) x0 y0 2.0 h col]]))
    (overlay/layer/draw bid :caret @[])))

(defn- draw-visual-selection [bid]
  (when-let [st (selection/state :caret bid)]
    (def col (resolve-selection-hex))
    (def sel-col (string col "3c"))
    (def rng (selection/range :caret bid))
    (def s (rng :start))
    (def e (+ 1 (rng :end)))
    (def res (doc/stext/range bid (st :page) s e))
    (def ops
      (map (fn [q]
             [:rect (st :page) (q 0) (q 1) (max 1 (- (q 2) (q 0))) (max 1 (- (q 3) (q 1))) sel-col])
           (res :quads)))
    (overlay/layer/draw bid :selection ops)))

(defn- move-caret-by-char [bid delta]
  (when-let [st (selection/state :caret bid)]
    (def nxt (max 0 (min (- (st :total) 1) (+ (st :cursor) delta))))
    (selection/move :caret nxt bid)
    (draw-caret bid)
    (when (mode/active? bid :visual-mode) (draw-visual-selection bid))))

(defn- move-caret-by-line [bid dir]
  (when-let [st (selection/state :caret bid)]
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
    (selection/move :caret (max 0 (min (- (st :total) 1) target-idx)) bid)
    (draw-caret bid)
    (when (mode/active? bid :visual-mode) (draw-visual-selection bid))))

(defn- move-caret-by-word [bid dir]
  (when-let [st (selection/state :caret bid)]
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
            (let [wi (doc/stext/char bid (st :page) ws)] (or (get wi :word-start) ws))))))
    (selection/move :caret (max 0 (min (- (st :total) 1) nxt)) bid)
    (draw-caret bid)
    (when (mode/active? bid :visual-mode) (draw-visual-selection bid))))

(defn- move-caret-line-edge [bid to-end?]
  (when-let [st (selection/state :caret bid)]
    (def info (doc/stext/char bid (st :page) (st :cursor)))
    (selection/move :caret
                    (if to-end?
                      (max 0 (- (or (get info :line-end) 1) 1))
                      (max 0 (or (get info :line-start) 0)))
                    bid)
    (draw-caret bid)
    (when (mode/active? bid :visual-mode) (draw-visual-selection bid))))

(defn- exit-caret-visual [bid]
  (selection/clear :caret bid)
  (selection/clear :mouse bid)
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
        (when (number? (get anc :page)) (set page (anc :page)))
        (when (number? (get anc :char-idx)) (set start-idx (anc :char-idx)))))
    (def r0 (doc/stext/range bid page 0 1))
    (def total (or (get r0 :total) 0))
    (when (<= total 0)
      (ui/notification/send :warn "No extractable text on this page" {:timeout-ms 1500})
      (return :done false))
    (when (nil? start-idx)
      (def hit (doc/stext/hit bid page 120 180))
      (set start-idx (if (and hit (hit :valid)) (hit :char-idx) 0)))
    (selection/start :caret start-idx bid {:page page :total total})
    (draw-caret bid)
    true))

# VISUAL is one selection gesture everywhere, but buffers keep their legacy
# mode keyword (REPL/gallery). Recognize all of them when dispatching a copy.
(defn- visual-mode-active? [bid]
  (or (mode/active? bid :visual-mode)
      (mode/active? bid :repl-visual-mode)
      (mode/active? bid :gallery-visual-mode)))

(defn- copy-active-or-visual [bid]
  (cond
    (and (mode/active? bid :visual-mode) (selection/state :caret bid))
    (let [st (selection/state :caret bid)
          rng (selection/range :caret bid)
          s (rng :start)
          e (+ 1 (rng :end))
          res (doc/stext/range bid (st :page) s e)
          txt (or (get res :text) "")
          pg (st :page)]
      (exit-caret-visual bid)
      (if (empty? txt)
        (ui/notification/send :info "Empty selection" {:timeout-ms 1200})
        (clipboard/record bid txt pg)))
    # A zero-width CARET selection has no range to copy: fall back to the word
    # (or single char) under the caret so `y` in CARET mode still copies an item.
    (and (mode/active? bid :caret-mode) (selection/state :caret bid))
    (let [st (selection/state :caret bid)
          ch (doc/stext/char bid (st :page) (st :cursor))
          ws (or (get ch :word-start) (st :cursor))
          we (or (get ch :word-end) (+ ws 1))
          txt (or (get (doc/stext/range bid (st :page) ws we) :text) "")]
      (if (empty? (string/trim txt))
        (ui/notification/send :info "No text at caret to copy" {:timeout-ms 1200})
        (clipboard/record bid txt (st :page))))
    (selection/state :mouse bid)
    (let [ms (selection/state :mouse bid)] (clipboard/record bid (ms :text) (ms :page)))
    true
    (ui/notification/send :info "No active selection to copy" {:timeout-ms 1200})))

# ---------- Document handlers for the shared CARET/VISUAL keymaps ----------
# Documents keep the familiar caret/line/word motions and the explicit-y copy;
# only the *dispatch* now comes from selection/visual-keymap / selection/caret-keymap
# so CARET and VISUAL are the one badge/keymap used in every buffer type.
# Defined before vim/toggle-caret so the calls below resolve at compile time.

(defn- visual-doc-move [cnt dx dy]
  (when-let [b (cur-buf)]
    (if (not= dx 0)
      (for _ 0 cnt (move-caret-by-char b dx))
      (for _ 0 cnt (move-caret-by-line b dy)))))

(defn- visual-doc-word [cnt dir] (when-let [b (cur-buf)] (for _ 0 cnt (move-caret-by-word b dir))))
(defn- visual-doc-edge [end?] (when-let [b (cur-buf)] (move-caret-line-edge b end?)))
(defn- visual-doc-copy [] (when-let [b (cur-buf)] (copy-active-or-visual b)))
(defn- visual-doc-exit [] (commands/run "vim/exit-modes"))

(defn- doc-visual-handlers []
  @{:move visual-doc-move
    :word visual-doc-word
    :edge visual-doc-edge
    :copy visual-doc-copy
    :exit visual-doc-exit})

(defn- doc-caret-handlers [bid visual]
  @{:domain :caret
    :position (fn [&opt _b] (get (or (selection/state :caret bid) (caret/state bid)) :cursor 0))
    :move visual-doc-move
    :point-copy (fn [&opt _b] (copy-active-or-visual bid))
    :visual visual
    :visual-mode :visual-mode
    :on-enter (fn [&opt _b]
                (def ok (init-caret bid))
                (when ok (draw-caret bid))
                ok)
    :on-exit (fn [&opt _b] (exit-caret-visual bid))})

# VISUAL registration also installs the CARET handlers for the same buffer.
(defn- register-doc-visual [bid]
  (def visual (doc-visual-handlers))
  (selection/register-visual bid visual)
  (selection/register-caret bid (doc-caret-handlers bid visual)))

(defcmd vim/toggle-caret "Two-stage selection: v enters CARET, v again promotes CARET->VISUAL, v/y/ESC exits (shared selection/caret-toggle)." []
  (selection/caret-toggle))

(defcmd copy "Copy active selection or VISUAL range to clipboard" []
  (when-let [bid (cur-buf)]
    (cond
      # Any active VISUAL keyword routes through the buffer's registered
      # handlers, including REPL (:repl-visual-mode) and gallery.
      (and (visual-mode-active? bid) (selection/visual-handler? bid))
      (visual/copy)
      # CARET has a point-copy policy per buffer (log line, REPL char, ...)
      # that copies the current item and exits CARET uniformly.
      (mode/active? bid :caret-mode)
      (caret/point-copy)
      (copy-active-or-visual bid))))

(defcmd vim/exit-modes "Exit CARET/VISUAL/HINT/MAG/INSERT modes, close popovers, clear selection & search" []
  (ui/popover/hide)
  (when-let [bid (cur-buf)]
    (when (= (buf/state/type bid) :document)
      (doc/magnifier/set bid false)
      (doc/region/cancel bid))
    (completion/clear-search-quiet bid)
    (mode/disable bid :hint-mode)
    (mode/disable bid :magnifier-mode)
    (when (mode/active? bid :insert-mode) (when (= :passthrough (input/mode)) (input/mode :capture)))
    (mode/disable bid :insert-mode)
    (mode/disable bid :repl-visual-mode)
    (selection/clear :repl bid)
    (exit-caret-visual bid)
    (hook/run :on-selection-clear bid)))

# Cancellation policy now lives in runtime/core/input.janet / runtime/ui/overlay.janet.
# Vim-mode exits remain in the normal keymaps so that pending prefixes and
# describe-key state are still unwound correctly by input/handle.

# CARET uses the shared keymap: its h/j/k/l (+ arrows) call the registered
# caret handlers' :move, while w/b/0/$ delegate to the same handlers' :word /
# :edge used by :visual-mode. Only the mode-exit keys remain local.
(defmode :caret-mode
  {:doc "Shared caret inspection mode for moving a focus cursor across items and yanking at point."
   :keymap (merge selection/caret-keymap
                  @{"v" "vim/toggle-caret" "ESC" "vim/exit-modes" "C-g" "vim/exit-modes"})
   :priority 900
   :modeline "CARET"})

(defmode :visual-mode
  # Shared generic keymap: documents get their motions through the :document
  # handlers registered in register-doc-visual, every other buffer through its
  # own handlers. The badge stays "VISUAL" in all of them.
  {:doc "Shared visual range-selection minor mode spanning text, document, list, and image buffers."
   :keymap selection/visual-keymap :priority 900 :modeline "VISUAL"})

# ---------- Hint-Jump Mode (link labels) ----------

(def- hint-alphabet "asdfghjklqwertyuiopzxcvbnm")
(defn- generate-hint-labels [total]
  (def n (length hint-alphabet))
  (def max-cap (* n n))
  (def cnt (min total max-cap))
  (def labels @[])
  (if (<= cnt n)
    (for i 0 cnt (array/push labels (string/slice hint-alphabet i (+ i 1))))
    (for i 0 cnt
      (def a (div i n))
      (def b (mod i n))
      (array/push labels
        (string (string/slice hint-alphabet a (+ a 1)) (string/slice hint-alphabet b (+ b 1))))))
  labels)

(defn- hint/build-ops [st &opt page]
  (def ops @[])
  (when (or (table? st) (struct? st))
    (def pal (theme/palette))
    (def pfx (or (get st :prefix) ""))
    (def box-col (string (get pal :base09 "#ffaf00") "24"))
    (def bg (if (empty? pfx) (get pal :base09 "#ffaf00") (get pal :base07 "#00afaf")))
    (def fg (get pal :base00 "#121212"))
    (def border (get pal :base06 "#ffffff"))
    (each entry (or (get st :ordered) @[])
      (def lbl (entry :label))
      (def pg (entry :page))
      (when (and (string/has-prefix? pfx lbl)
                 (or (nil? page) (= pg page)))
        (def l (entry :link))
        (def b (l :bbox))
        (array/push ops [:rect pg (b 0) (b 1) (max 10 (- (b 2) (b 0))) (max 10 (- (b 3) (b 1))) box-col])
        (array/push ops [:label pg (b 0) (max 0.0 (- (b 1) 14.0)) lbl fg 10.5 bg border]))))
  ops)

(defcmd hint/activate "Show keyboard hint labels on visible links" []
  (prompt :done
    (def bid (cur-buf))
    (def info (when (and bid (= (buf/state/type bid) :document)) (doc/state/info bid)))
    (when (or (nil? bid) (nil? info)) (return :done nil))
    (def vpages
      (let [vp (doc/page/visible bid)] (if (and (indexed? vp) (> (length vp) 0)) vp @[(info :page)])))
    (def found @[])
    (each pg vpages (each l (doc/content/links bid pg) (array/push found @{:page pg :link l})))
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
    (mode/enable bid :hint-mode)
    (mode/set-slot bid :hint-mode :prefix "")
    (mode/set-slot bid :hint-mode :items map-items)
    (mode/set-slot bid :hint-mode :ordered ordered)
    (decorations/refresh bid)))

(defn- hint-handle-key [bid key-str]
  (cond
    (or (= key-str "ESC") (= key-str "C-g"))
    (mode/disable bid :hint-mode)
    (= key-str "BS")
    (when (mode/active? bid :hint-mode)
      (def pfx (or (mode/slot bid :hint-mode :prefix "") ""))
      (when (> (length pfx) 0)
        (mode/set-slot bid :hint-mode :prefix (string/slice pfx 0 (- (length pfx) 1)))
        (decorations/refresh bid)))
    true
    (when (mode/active? bid :hint-mode)
      (def pfx (or (mode/slot bid :hint-mode :prefix "") ""))
      (def items (or (mode/slot bid :hint-mode :items) @{}))
      (def typed (string pfx key-str))
      (if-let [entry (get items typed)]
        (let [link (entry :link)
              uri (or (link :uri) (link :target) "")]
          (mode/disable bid :hint-mode)
          (if (and (link :external) (not (empty? uri)))
            (portal/uri/open uri)
            (when (and (link :page) (> (link :page) 0))
              (jump/record bid)
              (doc/navigation/goto bid (link :page)))))
        (let [matches (filter |(string/has-prefix? typed $) (keys items))]
          (if (empty? matches)
            (mode/disable bid :hint-mode)
            (do
              (mode/set-slot bid :hint-mode :prefix typed)
              (decorations/refresh bid))))))))

(defmode :hint-mode
  {:doc "Transient keyboard link-hint jump minor mode rendered over visible page links."
   :keymap @{:any (fn [_cnt key-str]
                    (when-let [bid (cur-buf)] (hint-handle-key bid key-str)))}
   :priority 400
   :slots @{:prefix "" :items @{} :ordered @[]}
   :modeline "HINT"})

(decorations/register
  @{:id :hint-labels
    :layer :hints
    :priority 400
    :scope :global
    :doc "Keyboard hint rects and labels for active :hint-mode."
    :predicate (fn [ctx] (mode/active? (ctx :buf) :hint-mode))
    :draw (fn [ctx]
            (hint/build-ops ((ctx :mode) :hint-mode) (ctx :page)))})

# ---------- Unified Yomitan At-Point & Smart K ----------

(defn- point-word-and-bbox [bid]
  (when-let [info (when (and bid (= (buf/state/type bid) :document)) (doc/state/info bid))]
    (def p (info :page))
    (var word nil)
    (var bbox nil)
    (var pg p)
    (cond
      (and (mode/active? bid :visual-mode) (selection/state :caret bid))
      (let [st (selection/state :caret bid)
            rng (selection/range :caret bid)
            s (rng :start)
            e (+ 1 (rng :end))
            res (doc/stext/range bid (st :page) s e)
            ch (doc/stext/char bid (st :page) s)]
        (set pg (st :page))
        (set word (get res :text))
        (set bbox (get ch :char-bbox)))
      (and (mode/active? bid :caret-mode) (selection/state :caret bid))
      (let [st (selection/state :caret bid)
            ch (doc/stext/char bid (st :page) (st :cursor))
            ws (get ch :word-start)
            we (get ch :word-end)]
        (set pg (st :page))
        (set bbox (get ch :char-bbox))
        (when (and ws we (> we ws)) (set word (get (doc/stext/range bid (st :page) ws we) :text))))
      (selection/state :mouse bid)
      (let [ms (selection/state :mouse bid)
            rng (get ms :range)
            ch (when (and rng (> (length rng) 0)) (doc/stext/char bid (or (ms :page) p) (or (get rng :start) 0)))]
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
    @{"j" "doc/scroll-down" "k" "doc/scroll-up" "h" "doc/scroll-left"
    "l" "doc/scroll-right" "d" "doc/scroll-half-down" "u" "doc/scroll-half-up"
    "C-d" "doc/scroll-half-down" "C-u" "doc/scroll-half-up" "C-f" "doc/next-page"
    "C-b" "doc/prev-page" "BS" "doc/scroll-half-up" "DOWN" "doc/scroll-down"
    "UP" "doc/scroll-up" "LEFT" "doc/scroll-left" "RIGHT" "doc/scroll-right"
    "PGDN" "doc/next-page" "PGUP" "doc/prev-page" "HOME" "doc/goto-top"
    "END" (fn [_ _] (doc/goto-bottom nil)) "TAB" "ui/toggle-toc" "J" "doc/next-page"
    "K" "doc/prev-page" "]" "doc/next-chapter" "[" "doc/prev-chapter"
    "C-o" "jump/back" "C-i" "jump/forward" "g" @{"g" "doc/goto-top"
    "k" "smart/peek-or-lookup" :_label "+goto"} "G" (fn [_ _] (doc/goto-bottom modes/*explicit-count*))
    "+" "doc/zoom-in" "=" "doc/zoom-in" "-" "doc/zoom-out"
    "_" "doc/zoom-out" "0" "doc/zoom-reset" "s" "doc/fit-width"
    "W" "doc/fit-width" "a" "doc/fit-best" "f" "hint/activate"
    "F" "hint/activate" ";" "hint/activate" "H" "doc/fit-height"
    "c" "doc/fit-content" "z" @{"r" "doc/zoom-reset" :_label "+zoom"} "r" "doc/reload-active"
    "C-r" "doc/recolor-dark" "m" "magnifier/toggle" "v" "vim/toggle-caret"
    "y" "copy" "/" "completion/open-search" "n" "completion/search-next"
    "N" "completion/search-prev" "ESC" "vim/exit-modes"})

(defmode :pdf-mode {:doc "Major mode for fixed-layout PDF documents." :keymap (merge @{} doc-common-keymap) :priority 300 :modeline "PDF"})
(defmode :epub-mode {:doc "Major mode for reflowable EPUB documents." :keymap (merge @{} doc-common-keymap) :priority 300 :modeline "EPUB"})
(defmode :comic-mode {:doc "Major mode for CBZ/ZIP comic archives." :keymap (merge @{} doc-common-keymap) :priority 300 :modeline "COMIC"})
(defmode :dark-mode {:doc "Minor mode tracking active dark document recoloring." :keymap @{} :priority 400 :modeline "DARK"})
(defmode :sepia-mode {:doc "Minor mode tracking active sepia document recoloring." :keymap @{} :priority 400 :modeline "SEPIA"})
# Document major mode selection lives in runtime/core/auto_mode.janet (:auto-mode-doc-open at priority 20);
# this hook only installs VISUAL/CARET handlers.
(hook/add :on-doc-open :attach-doc-visual
  (fn [buf-id _path]
    (when-let [info (doc/state/info buf-id)]
      (unless (info :needs-password)
        (register-doc-visual buf-id))))
  {:priority 15})

# ---------- Global Bindings & SPC Leader Keytree ----------

(bind-global "M-x" "command-prompt")
(bind-global "M-:" "eval/expression")
(bind-global "C-=" "doc/zoom-in")
(bind-global "C--" "doc/zoom-out")
(bind-global "C-0" "doc/zoom-reset")
(bind-global "C-c" "copy")
(bind-global "F11" "ui/toggle-zen")
(bind-global "RET" (fn [_ _] (links/activate-at-point)))
# C-h is the help prefix (pane-focus-left moved exclusively to C-w h and SPC w h).
(bind-global "C-h"
  @{"f" "describe/function"
    "c" "describe/command"
    "v" "describe/variable"
    "o" "describe/option"
    "m" "describe/mode"
    "h" "describe/hook"
    "B" "describe/buffer"
    "C" "describe/component"
    "k" "help/describe-key"
    "b" "help/bindings"
    "w" "where-is"
    "a" "apropos"
    "e" "describe/errors"
    :_label "+help"})
(bind-global "C-j" "pane/focus-down")
(bind-global "C-k" "pane/focus-up")
(bind-global "C-l" "pane/focus-right")
(bind-global "M-RIGHT" "pane/resize-wider")
(bind-global "M-LEFT" "pane/resize-narrower")
(bind-global "M-UP" "pane/resize-taller")
(bind-global "M-DOWN" "pane/resize-shorter")
(defcmd popover/scroll-down "Scroll definition popup down" [] (ui/popover/scroll 72))
(defcmd popover/scroll-up "Scroll definition popup up" [] (ui/popover/scroll -72))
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
    @{"SPC" "command-prompt" "," "completion/open-unified-switcher" "<" "completion/open-all-buffers"
    "/" "completion/open-search" ":" "eval/expression" "f" @{"f" "file/open-portal"
    "l" "library/open" "r" "completion/open-recents" "R" "config/reload"
    "e" "doc/reload-active" "g" "library/grid-mode" "p" "file/picker"
    "i" "image/picker" :_label "+file"} "b" @{"b" "completion/open-buffers"
    "a" "completion/open-all-buffers" "k" "buf/kill" "n" "buf/next"
    "p" "buf/prev" "w" "welcome/open" :_label "+buffer"}
    "w" @{"h" "pane/focus-left" "j" "pane/focus-down" "k" "pane/focus-up"
    "l" "pane/focus-right" "H" "pane/swap-left" "J" "pane/swap-down"
    "K" "pane/swap-up" "L" "pane/swap-right" "v" "pane/split-vertical"
    "s" "pane/split-horizontal" "c" "pane/close-current" "q" "pane/close-current"
    "o" "pane/maximize" "=" "pane/layout/balance" ">" "pane/resize-wider"
    "<" "pane/resize-narrower" "+" "pane/resize-taller" "-" "pane/resize-shorter"
    "u" "pane/layout/undo" "U" "pane/layout/redo" "C-r" "pane/layout/redo"
    "n" "frame/new-window" :_label "+window"} "t" @{"t" "ui/toggle-toc"
    "j" "completion/open-toc-jump" "d" "doc/recolor-dark" "s" "doc/recolor-sepia"
    "c" "theme/select" "P" "ui/toggle-progress" "q" "dialogue/toggle"
    "m" "magnifier/toggle" "D" "discord/toggle" "z" "ui/toggle-zen"
    "r" "repl/toggle" :_label "+toggle"} "s" @{"s" "completion/open-search"
    "b" "completion/open-bookmarks" "m" "bookmark/add" "y" "completion/open-clipboard-ring"
    "p" "footnote/peek-at-point" "c" "completion/clear-search" :_label "+search"}
    "d" @{"d" "yomitan/lookup-at-point" "i" "yomitan/import-file" "D" "yomitan/download-prompt"
    "u" "yomitan/download-defaults" "o" "ocr/run-page" "r" "ocr/run-region"
    "O" "ocr/run-document" :_label "+dict"} "m" @{"s" "comix/search"
    "o" "comix/open-url" "d" "comix/download-only" :_label "+comix"} "r" @{"b" "repl/popup"
    "e" "eval/expression" :_label "+repl"} "h" @{"l" "log/open"
    "a" "analytics/open" "k" "help/describe-key" "b" "help/bindings"
    :_label "+help"} "a" @{"p" "tts/toggle-play" "s" "tts/stop"
    "b" "tts/bake-chapter" "B" "tts/bake-book" "c" "tts/cast-editor"
    "j" "tts/chapter-picker" "h" "tts/seek-back" "l" "tts/seek-forward"
    "+" "tts/speed-up" "-" "tts/speed-down" "v" "tts/toggle-bar"
    "r" "tts/rebake" "R" "tts/recast" "i" "tts/inspect"
    "e" "tts/export" "V" "tts/voices" "S" "tts/status"
    "L" "tts/library" "d" "tts/doctor" "x" "tts/clear"
    :_label "+audio"} "Q" @{"s" "session/save" "r" "session/restore"
    :_label "+session"} :_label "+leader"})

(put modes/global-map "SPC" leader-map)

(modes/derive-key-hints)
