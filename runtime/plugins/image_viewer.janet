# runtime/plugins/image_viewer.janet — Lean image viewer + gallery.
# Two buffers: gallery is :grid (native list_store + async thumbnails), viewer
# is :canvas. All policy (order, counts, strings, cache, keys) lives in Janet.
(import core/hooks :prefix "")
(import core/scope :prefix "")
(import core/async :prefix "")
(import core/commands :prefix "")
(import core/config :prefix "")
(import core/modes :prefix "")
(import core/util :prefix "")
(import ui/chrome :prefix "")
(import workspace/open :prefix "")
(import ui/links :prefix "")
(import workspace/selection :prefix "")
(import workspace/clipboard :prefix "")

# ---- state ----------------------------------------------------------------
(var image-viewer/gallery-bid nil)
(var image-viewer/image-bid nil)
(var image-viewer/gallery-layout :grid)
(var image-viewer/generation 0)      # bumped on (re)load/close: invalidates async loads
(var image-viewer/zoom-pending 0)    # zoom command wins over a late texture callback
(def viewer-state @{:paths @[] :items @[] :counts @{} :total 0 :index 0 :path nil
    :ext "" :size 0 :tex nil :w 0 :h 0 :zoom 1.0 :ox 0 :oy 0 :magnifier false
    :info false                       # 'i' overlay (ext, size, idx/total, zoom)
    :lens-x 0 :lens-y 0 :lens-zoom 2.0})  # lens focus is in image pixels
(defn image-viewer/state
  "Return field KEY from the active image-viewer state table."
  [key]
  (get viewer-state key))  # public read-only accessor
(def image-viewer/cache @[])       # LRU {:path :tex :w :h}, oldest entry first
(def image-viewer/pending @{})
(def image-viewer/extensions {"png" true "jpg" true "jpeg" true "gif" true "bmp" true
   "webp" true "tif" true "tiff" true "avif" true})
(def image-viewer/count-order ["png" "webp" "jpg" "jpeg" "gif" "bmp" "tif" "tiff" "avif"])

# ---- pure helpers ----------------------------------------------------------
(defn- image-viewer/ext [path] (def dots (or (string/find-all "." (string path)) @[])) (if (> (length dots) 0)
    (string/ascii-lower (string/slice path (+ (last dots) 1))) ""))
(defn- image-viewer/basename [path] (or (last (string/split "/" (string path))) (string path)))
(defn- image-viewer/put-all [t & kvs] (var i 0) (while (< i (length kvs)) (put t (kvs i) (kvs (+ i 1)))
    (+= i 2)) t)
(defn- image-viewer/lens-center [] (image-viewer/put-all viewer-state
                        :lens-x (/ (max 1 (get viewer-state :w 1)) 2)
                        :lens-y (/ (max 1 (get viewer-state :h 1)) 2)))
(defn- image-viewer/norm-path [path] (string/trimr (string path) "/"))
(defn- image-viewer/local-ext? [name] (get image-viewer/extensions (image-viewer/ext name)))
(defn- image-viewer/local-paths [dir] (def out @[]) (each name (os/dir dir) (def full (string dir "/" name))
    (when (and (= :file (get (or (os/stat full) {}) :mode)) (image-viewer/local-ext? name))
      (array/push out full))) out)
(defn- image-viewer/same-paths? [a b] (and (= (length a) (length b))
       (deep= (sort (map image-viewer/norm-path a)) (sort (map image-viewer/norm-path b)))))
(defn- image-viewer/human-size [nbytes] (var v (max 0 (or nbytes 0))) (cond
    (< v 1024) (string (math/round v) " B") :else (do (set v (/ v 1024))
      (if (< v 1024) (string/format "%.1f KB" v) (do (set v (/ v 1024))
          (if (< v 1024) (string/format "%.1f MB" v) (string/format "%.1f GB" (/ v 1024))))))))
(defn- image-viewer/layout-kind [layout] (case layout :list :list :grid))
(defn- image-viewer/current-bid [] (when-let [fid (frame/window/current) pid (frame/focus/pane fid)]
    (pane/buffer/get pid)))
(defn- image-viewer/refresh-modeline [] (when-let [fid (frame/window/current)] (ui/refresh-chrome fid)))
(defn- image-viewer/seg [segs text color] (if (true? (get segs :markup true))
    (string "<span foreground=\"" (util/pango-escape color) "\">" (util/pango-escape text) "</span>") text))
(defn- image-viewer/dot-sep [segs] (if (true? (get segs :markup true)) (string "<span foreground=\""
            (util/pango-escape (get (theme/palette) :base03 "#3e3e3e")) "\"> · </span>") " · "))
(defn- image-viewer/vim-state [bid] (cond (mode/active? bid :gallery-visual-mode) "VISUAL"
    (mode/active? bid :visual-mode) "VISUAL" (mode/active? bid :caret-mode) "CARET"
    (mode/active? bid :hint-mode) "HINT" true "NORMAL"))
(defn- image-viewer/count-summary [] (def counts (viewer-state :counts)) (def parts @[])
  (each ext image-viewer/count-order (when-let [n (get counts ext)]
      (when (> n 0) (array/push parts (string n " " ext))))) (eachp [ext n] counts
    (when (and (> n 0) (not (find |(= $ ext) image-viewer/count-order)))
      (array/push parts (string n " " ext)))) (if (empty? parts) (string (viewer-state :total))
    (string (string/join parts " · ") " | " (viewer-state :total))))
# ---- texture cache ---------------------------------------------------------
(defn- image-viewer/free-tex [tex] (when tex (try (img/texture/free tex) ([_ _] nil))))
(defn- image-viewer/cache-limit [] (max 1 (math/round (or (get-opt :image/viewer/cache-limit 24) 24))))
(defn- image-viewer/cache-entry [path] (find |(= (get $ :path) path) image-viewer/cache))
(defn- image-viewer/cache-touch [path] (for i 0 (length image-viewer/cache)
    (when (= (get (image-viewer/cache i) :path) path) (def entry (image-viewer/cache i))
      (array/remove image-viewer/cache i) (array/push image-viewer/cache entry) (break))))
(defn- image-viewer/cache-evict [] (while (> (length image-viewer/cache) (image-viewer/cache-limit))
    (var removed false) (for i 0 (length image-viewer/cache) (def entry (image-viewer/cache i))
      # Never evict the texture currently on screen.
      (when (not= (entry :tex) (viewer-state :tex)) (image-viewer/free-tex (entry :tex))
        (array/remove image-viewer/cache i) (set removed true) (break))) (unless removed (break))))
(defn- image-viewer/cache-put [path tex w h] (when tex
    (array/push image-viewer/cache @{:path path :tex tex :w w :h h}) (image-viewer/cache-evict)) tex)
(defn- image-viewer/unload-active [] (when-let [tex (viewer-state :tex)] (for i 0 (length image-viewer/cache)
      (when (= tex (get (image-viewer/cache i) :tex)) (array/remove image-viewer/cache i) (break)))
    (image-viewer/free-tex tex) (image-viewer/put-all viewer-state :tex nil :w 0 :h 0)))
(defn- image-viewer/cancel-pending []
  (eachp [_ h] image-viewer/pending
    (when (or (table? h) (struct? h))
      (try (async/cancel h) ([_ _] nil))))
  (table/clear image-viewer/pending))

(defn- image-viewer/deactivate-image []
  # Leaving image view must also invalidate in-flight loads: without the
  # generation bump a late texture callback would re-apply and draw into a
  # buffer the user is no longer looking at.
  (++ image-viewer/generation) (image-viewer/cancel-pending) (image-viewer/unload-active)
  (image-viewer/put-all viewer-state :path nil :lens-x 0 :lens-y 0))
(defn- image-viewer/free-all-textures [] (def txs @[]) (each e image-viewer/cache
    (unless (find |(= $ (e :tex)) txs) (array/push txs (e :tex)))) (when-let [tex (viewer-state :tex)]
    (unless (find |(= $ tex) txs) (array/push txs tex))) (each tx txs (image-viewer/free-tex tx))
  (array/clear image-viewer/cache) (image-viewer/put-all viewer-state :tex nil :w 0 :h 0))
(defn- image-viewer/reset-cache [] (++ image-viewer/generation) (image-viewer/cancel-pending)
  (image-viewer/free-all-textures))
# ---- buffers ----------------------------------------------------------------
# The policy tables are filled in once the VISUAL/CARET handlers below exist.
# Registration lives here so the lazily created buffers call it directly: every
# symbol used by these two functions is defined above them (Janet compiles
# top-to-bottom, so a forward reference would not resolve at load time).
(def image/gallery-caret-spec @{})
(def image/image-caret-spec @{})
(defn image/gallery-caret-register
  "Register visual and caret selection handlers on `*Gallery*` when alive."
  []
  (when-let [bid image-viewer/gallery-bid]
    (when (util/buf-alive? bid)
      (selection/register-visual bid (image/gallery-caret-spec :visual))
      (selection/register-caret bid (image/gallery-caret-spec :caret)))))
(defn image/image-caret-register
  "Register visual and caret selection handlers on `*Image*` when alive."
  []
  (when-let [iid image-viewer/image-bid]
    (when (util/buf-alive? iid)
      (selection/register-visual iid (image/image-caret-spec :visual))
      (selection/register-caret iid (image/image-caret-spec :caret)))))

(defn- image-viewer/ensure-gallery [] (unless (util/buf-alive? image-viewer/gallery-bid)
    (set image-viewer/gallery-bid (buf/lifecycle/create :grid {:title "*Gallery*" :internal true}))
    (list/layout/set image-viewer/gallery-bid (image-viewer/layout-kind image-viewer/gallery-layout)
                     {:cols 4 :thumb-h 120})
    # on-select hands us the raw item; :index is our stable index into :paths
    # (native layouts may reorder items visually).
    (list/on-select/set image-viewer/gallery-bid (fn [item]
        (when (and (or (table? item) (struct? item)) (get item :index)) (def idx (get item :index))
          (put viewer-state :index idx)
          # Keep the shared :gallery selection cursor in sync with the native
          # list, including keyboard/mouse changes, so visual yanks see the
          # same position the user sees.
          (when (selection/active? :gallery image-viewer/gallery-bid)
            (selection/move :gallery idx image-viewer/gallery-bid)))))
    (list/activation/set image-viewer/gallery-bid (fn [item]
        (let [idx (when (or (table? item) (struct? item)) (get item :index))
              hit (when (number? idx) (links/at image-viewer/gallery-bid idx))
              lid (or (when hit (hit :id))
                      (when (or (table? item) (struct? item)) (get item :link-id)))]
          (unless (and lid (links/activate image-viewer/gallery-bid lid))
            (when (number? idx) (put viewer-state :index idx))
            (commands/run "image/toggle")))))
    (mode/enable image-viewer/gallery-bid :gallery-mode)
    # Register the two-stage CARET handlers with the freshly created buffer so
    # 'v' (bound to selection/caret-toggle) can stage CARET on the first press.
    (image/gallery-caret-register)
    (let [bid image-viewer/gallery-bid]
      (scope/on-close (scope/ensure :buffer bid :global)
                      (fn [_] (selection/clear :gallery bid) (set image-viewer/gallery-bid nil))
                      40)))
  image-viewer/gallery-bid)
(defn- image-viewer/ensure-image [] (unless (util/buf-alive? image-viewer/image-bid)
    (set image-viewer/image-bid (buf/lifecycle/create :canvas {:title "*Image*" :internal true}))
    (image/image-caret-register)
    (let [iid image-viewer/image-bid]
      (scope/on-close (scope/ensure :buffer iid :global)
                      (fn [_]
                        (image-viewer/reset-cache)
                        (selection/clear :image iid)
                        (set image-viewer/image-bid nil))
                      40)))
  image-viewer/image-bid)
# ---- render -----------------------------------------------------------------
(defn image-viewer/draw
  "Render the active image texture, optional magnifier lens, and info HUD onto canvas BID."
  [&opt bid]
  (def target (or bid image-viewer/image-bid))
  (when (and target (util/buf-alive? target) (= :canvas (buf/state/type target)))
    (def sz (canvas/view/size target)) (def cw (max 1 (get sz :w 800))) (def ch (max 1 (get sz :h 600)))
    (def st viewer-state) (def pal (theme/palette)) (if (st :tex) (let [z (max 0.01 (get st :zoom 1.0))
            iw (max 1 (get st :w 1)) ih (max 1 (get st :h 1)) w (* iw z) h (* ih z)
            x (+ (/ (- cw w) 2) (get st :ox 0)) y (+ (/ (- ch h) 2) (get st :oy 0))
            ops @[[:clear (pal :base00)] [:image x y w h (st :tex)]]]
        # Magnifier lens. The native primitives (canvas/pointer, image-region,
        # circle-clip, pop) are landed in src/ui/buffer.cpp / bindings.cpp; we
        # verified their final signatures read-only: [:image-region x y w h tex
        # sx sy sw sh] and [:circle-clip cx cy radius] (with [:pop] to restore
        # clipping). Gate on canvas/pointer being present so this file also
        # loads against an older renderer; in that case the keyboard-driven
        # virtual lens is used instead.
        (when (get st :magnifier) (def lz (max 1.0 (min 8.0 (get st :lens-zoom 2.0))))
          (def mz (max 0.01 (* z lz))) (var fx (max 0 (min iw (get st :lens-x (/ iw 2)))))
          (var fy (max 0 (min ih (get st :lens-y (/ ih 2))))) (def cx (/ cw 2)) (def cy (/ ch 2))
          (def native-lens? (selection/native? 'canvas/pointer)) (when native-lens?
            (when-let [p (selection/native-call 'canvas/pointer (frame/window/current))] (when (p :inside)
                (set fx (max 0 (min iw (+ (/ iw 2) (/ (- (get p :x cx) cx) (max 0.01 z))))))
                (set fy (max 0 (min ih (+ (/ ih 2) (/ (- (get p :y cy) cy) (max 0.01 z))))))
                (image-viewer/put-all viewer-state :lens-x fx :lens-y fy)))) (if native-lens?
            (let [r (* 0.31 (min cw ch)) sw (/ (* 2 r) mz) sh sw]
              # Mask first, then draw only the magnified crop inside the circle.
              (array/push ops [:circle-clip cx cy r])
              (array/push ops [:image-region (- cx r) (- cy r) (* 2 r) (* 2 r)
                               (st :tex) (- fx (/ sw 2)) (- fy (/ sh 2)) sw sh])
              # Pop the clip so the frame/crosshair/label below stay unmasked.
              (array/push ops [:pop]))
            # Legacy: magnified full image centered on the virtual focus.
            (array/push ops [:image (- cx (* fx mz)) (- cy (* fy mz)) (* iw mz) (* ih mz) (st :tex)]))
          (def lw (* cw 0.62)) (def lh (* ch 0.62)) (def lx (/ (- cw lw) 2)) (def ly (/ (- ch lh) 2))
          (array/push ops [:border lx ly lw lh 3 (pal :base0B)])
          (array/push ops [:line (- cx 14) cy (+ cx 14) cy 1 (pal :base0A)])
          (array/push ops [:line cx (- cy 14) cx (+ cy 14) 1 (pal :base0A)])
          # Label with a correctly named rounded-rect badge (the old code used
          # :roundedrect, which the C++ parser silently drops).
          (def lens-label (string/format "LENS %.1fx  @ %.0f,%.0f" lz fx fy))
          (def bx (+ lx 10)) (def by (+ ly 10)) (def bw (max 80 (+ 24 (* 7 (length lens-label))))) (def bh 24)
          (array/push ops [:rounded-rect bx by bw bh 6 (pal :base01)])
          (array/push ops [:text (+ bx 8) (+ by 5) lens-label {:size 12 :color (pal :base0B)}]))
        # 'i' info overlay: extension, human size, index/total and zoom.
        (when (get st :info) (def total (max 0 (get st :total 0)))
          (def idx (if (> total 0) (inc (mod (get st :index 0) total)) 0))
          (def info-text (string/format "%s · %s · %d/%d · %.0f%%"
                         (string/ascii-upper (or (get st :ext "") "IMAGE"))
                         (image-viewer/human-size (get st :size 0)) idx total (* 100 (get st :zoom 1.0))))
          (def bx 16) (def by 16) (def bw (max 240 (+ 32 (* 7 (length info-text))))) (def bh 30)
          (array/push ops [:rect bx by bw bh (string (pal :base00) "dd")])
          (array/push ops [:border bx by bw bh 1 (pal :base0B)])
          (array/push ops [:text (+ bx 10) (+ by 6) info-text {:size 13 :color (pal :base05)}]))
        (canvas/render/draw target ops)) (canvas/render/draw target @[[:clear (pal :base00)]
          [:text (/ cw 2) (/ ch 2) "No image" {:size 16 :align :center :color (pal :base04)}]]))))
(defn image-viewer/fit
  "Fit the active image inside the viewport of BID (or `*Image*`), resetting pan offset."
  [&opt bid]
  (def target (or bid (image-viewer/ensure-image)))
  (def sz (canvas/view/size target)) (def iw (max 1 (get viewer-state :w 1)))
  (def ih (max 1 (get viewer-state :h 1))) (def z (max 0.05 (min 8.0 (min (/ (max 1 (get sz :w 800)) iw)
                                   (/ (max 1 (get sz :h 600)) ih))))) (set image-viewer/zoom-pending 0)
  (image-viewer/put-all viewer-state :zoom z :ox 0 :oy 0) (image-viewer/draw target))
(defn- image-viewer/apply-entry [entry]
  (image-viewer/put-all viewer-state :tex (entry :tex) :w (entry :w) :h (entry :h))
  # A new texture means new image dimensions: reset the virtual lens focus.
  (image-viewer/lens-center) (if (> image-viewer/zoom-pending 0)
    # A zoom command already ran: never re-fit on a late async callback.
    (image-viewer/draw (image-viewer/ensure-image)) (image-viewer/fit (image-viewer/ensure-image)))
  (image-viewer/refresh-modeline))
(defn- image-viewer/load-index [] (def st viewer-state) (def paths (st :paths)) (when (> (length paths) 0)
    (set image-viewer/zoom-pending 0)  # new image: allow the initial fit
    (def idx (mod (get st :index 0) (length paths))) (def path (paths idx))
    (def bid (image-viewer/ensure-image)) (image-viewer/put-all st :index idx :path path
                          :ext (image-viewer/ext path) :size (or (get (os/stat path) :size 0) 0))
    (buf/state/title bid (string "*Image* " path)) (if-let [entry (image-viewer/cache-entry path)]
      (do (image-viewer/cache-touch path) (image-viewer/apply-entry entry))
      (unless (get image-viewer/pending path)
        (def gen image-viewer/generation)
        (var load-h nil)
        (set load-h
          (async/run
            @{:name (string "img-load:" path)
              :scope (scope/ensure :buffer bid :global)
              :fn (fn [ctrl]
                    ((ctrl :on-cancel) (fn []
                                         (when (= (get image-viewer/pending path) load-h)
                                           (put image-viewer/pending path nil))))
                    (let [jid (img/texture/load path {}
                                (fn [tex meta]
                                  (if (async/cancelled? load-h)
                                    (image-viewer/free-tex tex)
                                    ((ctrl :done) @{:tex tex :meta meta}))))]
                      (when (number? jid) ((ctrl :attach-job) jid))))}
            (fn [ares]
              (when (= (get image-viewer/pending path) load-h)
                (put image-viewer/pending path nil))
              (when (ares :ok)
                (let [payload (ares :value)
                      tex (get payload :tex)
                      meta (get payload :meta)]
                  (cond
                    (not= gen image-viewer/generation) (image-viewer/free-tex tex)
                    (not tex) (when (= path (get viewer-state :path))
                                (ui/notification/send :error
                                  (string "Image load failed: " (or meta path)) {:timeout-ms 2500}))
                    :else (do
                            (image-viewer/cache-put path tex (get meta :w 1) (get meta :h 1))
                            (when (= path (get viewer-state :path))
                              (if-let [e (image-viewer/cache-entry path)]
                                (image-viewer/apply-entry e)
                                (image-viewer/free-tex tex))))))))))
        (unless (async/cancelled? load-h)
          (put image-viewer/pending path load-h)))) (image-viewer/draw bid)))
# ---- model ------------------------------------------------------------------
(defn- image-viewer/build-gallery [paths] (image-viewer/reset-cache)
  (def sorted (sort paths (fn [a b] (< (string/ascii-lower a) (string/ascii-lower b))))) (def counts @{})
  (each p sorted (def ext (image-viewer/ext p)) (when (get image-viewer/extensions ext)
      (put counts ext (+ 1 (get counts ext 0))))) (def items @[]) (for i 0 (length sorted) (def p (sorted i))
    (def ext (image-viewer/ext p)) (array/push items @{:id p :path p :index i :title (image-viewer/basename p)
        :sub ext :meta (image-viewer/human-size (get (os/stat p) :size 0)) :thumb-path p :progress 0.0}))
  (image-viewer/put-all viewer-state :paths sorted :items items :counts counts
                        :total (length sorted) :index 0 :path nil :ext "" :size 0)
  (def gid (image-viewer/ensure-gallery)) (list/items/set gid items) (list/selection/index gid 0)
  (selection/start :gallery 0 gid) (when-let [fid (frame/window/current) pid (frame/focus/pane fid)]
    (pane/buffer/set pid gid)) (image-viewer/refresh-modeline) gid)
(defn image-viewer/open
  "Open an image file or directory SOURCE in `*Gallery*` via local scan and async `sys/dir/scan`."
  [source]
  (def src (util/expand-home (string/trim (string (or source "")))))
  (def base (string/trimr src "/")) (def mode (get (or (os/stat base) {}) :mode)) (cond
    (= mode :file) (image-viewer/build-gallery @[base]) (= mode :directory) (do
      (ui/notification/send :info (string "Scanning " base " ...") {:timeout-ms 1200})
      # Janet pass makes buffer/state available in the same eval as image/open
      # (sys/dir/scan finishes on a worker callback). The native scan is
      # authoritative but idempotent: it never clobbers later navigation or
      # steals focus once the user has entered image view.
      (def paths (image-viewer/local-paths base)) (def gid (if (empty? paths)
                 (do (ui/notification/send :warn (string "No images found in " base) {:timeout-ms 2200}) nil)
                 (image-viewer/build-gallery paths))) (sys/dir/scan base (fn [entries err] (if err
          (ui/notification/send :error (string "Image scan failed: " err) {:timeout-ms 2500})
          (let [images (filter (fn [e] (and (not (get e :is-dir)) (get image-viewer/extensions
                                            (string/ascii-lower (or (get e :ext "") ""))))) (or entries @[]))
                native-paths (map |(get $ :path) images)] (when (and (> (length native-paths) 0)
                       (not (image-viewer/same-paths? native-paths (viewer-state :paths)))
                       (not= (image-viewer/current-bid) image-viewer/image-bid))
              (image-viewer/build-gallery native-paths)))))) (or gid (image-viewer/ensure-gallery))) :else (do
      (ui/notification/send :warn (string "Not a file or directory: " src) {:timeout-ms 2200}) nil)))

(open/register :image (fn [p _o] (image-viewer/open p))
  (fn [p] (and (string? p) (image-viewer/local-ext? p))))

(defn- image-viewer/step-to [idx] (def st viewer-state) (put st :index idx)
  (when (util/buf-alive? image-viewer/gallery-bid) (list/selection/index image-viewer/gallery-bid idx)
    (selection/move :gallery idx image-viewer/gallery-bid)) (image-viewer/load-index))
(defn image-viewer/step
  "Move to the gallery image at relative DELTA index (wrapping around) and display it."
  [delta]
  (def st viewer-state) (def n (get st :total 0)) (when (> n 0)
    (image-viewer/step-to (mod (+ (get st :index 0) delta) n))))
# VISUAL/CARET motions share the :image range, so they must never wrap: a wrap
# from index 0 to the last image would silently turn a one-step motion into a
# selection spanning almost the whole gallery. Navigation (image/next, image/prev)
# keeps the wrapping image-viewer/step above.
(defn image-viewer/step-clamped
  "Move to the gallery image at relative DELTA index without wrap-around."
  [delta]
  (def st viewer-state) (def n (get st :total 0)) (when (> n 0)
    (image-viewer/step-to (max 0 (min (dec n) (+ (get st :index 0) delta))))))
(defn image-viewer/zoom
  "Scale the image zoom level by FACTOR and redraw `*Image*`."
  [factor]
  (set image-viewer/zoom-pending 1)
  (put viewer-state :zoom (max 0.05 (min 64.0 (* (get viewer-state :zoom 1.0) factor)))) (image-viewer/draw)
  (image-viewer/refresh-modeline))
(defn image-viewer/pan
  "Pan the image viewport by `(DX, DY)` steps of `:image/viewer/pan-step` pixels."
  [dx dy]
  (def d (or (get-opt :image/viewer/pan-step 80) 80)) (def st viewer-state)
  (image-viewer/put-all st :ox (+ (get st :ox 0) (* dx d)) :oy (+ (get st :oy 0) (* dy d)))
  (image-viewer/draw))
# ---- image file/folder picker -----------------------------------------------
(defn- image-viewer/path-dirname [p]
  (def clean (if (= p "/") "/" (string/trimr (string p) "/")))
  (def slashes (or (string/find-all "/" clean) @[]))
  (cond
    (empty? slashes) "."
    (= (last slashes) 0) "/"
    true (string/slice clean 0 (last slashes))))

(defn- image-viewer/picker-start-dir [&opt start-dir]
  # Precedence: explicit argument, current image's dir, configured default, HOME.
  (def raw (util/expand-home (or start-dir
                                 (when-let [p (get viewer-state :path)]
                                   (image-viewer/path-dirname p))
                                 (get-opt :image/viewer/default-dir "")
                                 (os/getenv "HOME")
                                 "/")))
  (if (= :directory (get (or (os/stat raw) {}) :mode))
    (if (= raw "/") "/" (string/trimr raw "/"))
    (or (os/getenv "HOME") "/")))

(defn- image-viewer/picker-entries [dir]
  (def entries @[])
  (when (not= dir "/")
    (def pdir (image-viewer/path-dirname dir))
    (array/push entries
      {:id pdir :frec-key pdir :title "../" :sub "Parent directory" :hint "DIR"
       :path pdir :dir? true :dot? false}))
  (each nm (try (sort (os/dir dir)) ([_ _] @[]))
    (def full (if (= dir "/") (string "/" nm) (string dir "/" nm)))
    (def st (try (os/stat full) ([_ _] nil)))
    (when st
      (def dot? (string/has-prefix? "." nm))
      (cond
        (= (st :mode) :directory)
        (array/push entries
          {:id full :frec-key full :title (string nm "/") :hint "DIR"
           :path full :dir? true :dot? dot?})
        (and (= (st :mode) :file) (image-viewer/local-ext? nm))
        (array/push entries
          {:id full :frec-key full :title nm :hint "IMG"
           :meta (image-viewer/human-size (get st :size 0))
           :path full :dir? false :dot? dot?}))))
  entries)

(defn- image-viewer/picker-open-image [path]
  # Selecting a single image builds the (one-item) gallery, then switches into
  # the canvas view so the picked file is actually displayed with :path set.
  (open/resolve path {:kind :image})
  (commands/run "image/toggle"))

(defn- image-viewer/picker-open [dir]
  (def entries (image-viewer/picker-entries dir))
  (overlay/session/open
    {:mode :picker
     :preset :wide
     :prompt ""
     :items (fn [q]
              (def show-dot? (string/has-prefix? "." (string/trim q)))
              (def visible (if show-dot? entries (filter |(not ($ :dot?)) entries)))
              (completion/rank-items "image-file" q visible 160))
     :on-select (fn [item]
                  (cond
                    (and (or (table? item) (struct? item)) (item :dir?))
                    (image-viewer/picker-open (item :path))
                    (and (or (table? item) (struct? item)) (item :path))
                    (do (completion/record-usage "image-file" (item :path))
                        (image-viewer/picker-open-image (item :path)))
                    (string? item)
                    (let [p (util/expand-home (string/trim item))
                          full (if (string/has-prefix? "/" p)
                                 p
                                 (if (= dir "/") (string "/" p) (string dir "/" p)))
                          st (try (os/stat full) ([_ _] nil))]
                      (cond
                        (nil? st)
                        (ui/notification/send :warn (string "Path does not exist: " full))
                        (= (st :mode) :directory)
                        (open/resolve full {:kind :image})
                        (and (= (st :mode) :file) (image-viewer/local-ext? full))
                        (do (completion/record-usage "image-file" full)
                            (image-viewer/picker-open-image full))
                        :else
                        (ui/notification/send :warn (string "Not an image: " full))))))}))

(defcmd image/picker "Open image file/folder picker" [&opt start-dir]
  (image-viewer/picker-open (image-viewer/picker-start-dir start-dir)))

# ---- commands ---------------------------------------------------------------
(defn- image-viewer/open-command [path] (def src (or path (get-opt :image/viewer/default-dir "") ""))
  (if (empty? (string/trim (string src))) (commands/run "image/picker")
    (open/resolve src {:kind :image})))
(defcmd image/viewer-open "Open an image file or directory in the gallery viewer" [&opt path]
  (image-viewer/open-command path))
(defcmd image/open "Open an image file or directory (alias of image/viewer-open)" [&opt path]
  # Single implementation: delegate so the alias can never drift.
  (commands/run "image/viewer-open" path))
(defcmd image/toggle "Toggle between gallery and full image view" [] (def gid (image-viewer/ensure-gallery))
  (def iid (image-viewer/ensure-image)) (def to-image? (not= (image-viewer/current-bid) iid))
  (def target (if to-image? iid gid)) (when-let [fid (frame/window/current) pid (frame/focus/pane fid)]
    (pane/buffer/set pid target)) (if to-image?
    # Entering: load (or fetch from cache) the current image and let
    # apply-entry/fit update ext/size + zoom in the modeline.
    (do (mode/enable iid :image-mode) (image-viewer/load-index))
    # Leaving: free the on-screen texture and cancel any in-flight load so a
    # late callback cannot resurrect it behind the gallery.
    (do (mode/disable iid :image-mode) (mode/disable iid :image-magnifier-mode)
        (mode/disable iid :visual-mode) (selection/clear :image iid) (put viewer-state :magnifier false)
        (image-viewer/deactivate-image) (image-viewer/draw iid))) (image-viewer/refresh-modeline) target)
(defcmd image/next "Show the next image" [] (image-viewer/step 1))
(defcmd image/prev "Show the previous image" [] (image-viewer/step -1))
(defcmd image/zoom-in "Zoom the image in" []
  (image-viewer/zoom (or (get-opt :image/viewer/zoom-step 1.25) 1.25)))
(defcmd image/zoom-out "Zoom the image out" []
  (image-viewer/zoom (/ 1.0 (or (get-opt :image/viewer/zoom-step 1.25) 1.25))))
(defcmd image/pan-left "Pan the image left" [] (image-viewer/pan -1 0))
(defcmd image/pan-right "Pan the image right" [] (image-viewer/pan 1 0))
(defcmd image/pan-up "Pan the image up" [] (image-viewer/pan 0 -1))
(defcmd image/pan-down "Pan the image down" [] (image-viewer/pan 0 1))
(defcmd image/fit "Fit the image to the viewport" [] (image-viewer/fit (image-viewer/ensure-image))
  (image-viewer/refresh-modeline))

# ---- nsxiv-style extras -----------------------------------------------------
(defcmd image/info-toggle "Toggle the image info overlay (ext, size, index/total, zoom)" []
  (put viewer-state :info (not (get viewer-state :info false))) (image-viewer/draw)
  (image-viewer/refresh-modeline) (get viewer-state :info))

(defcmd image/fullscreen-toggle "Toggle fullscreen on the current OS window" []
  # Native cfun: (frame/fullscreen/set frame-id &opt bool). With no bool it
  # toggles Frame::is_fullscreen(); no Janet-side fullscreen state to desync.
  (when-let [fid (frame/window/current)] (frame/fullscreen/set fid)) true)

# ---- shared VISUAL selection (gallery + image) -----------------------------
# Both use :visual-mode from selection/visual-keymap so the modeline badge is
# simply VISUAL. Native list/selection/current is preferred when present;
# otherwise the shared :gallery domain cursor is authoritative.
(defn- image/gallery-idx [bid] (if (selection/native? 'list/selection/current)
    (or (selection/native-call 'list/selection/current bid) 0) (or (selection/cursor :gallery bid) 0)))

(defn- image/gallery-visual-move [cnt dx dy] (when (util/buf-alive? image-viewer/gallery-bid)
    (def bid image-viewer/gallery-bid) (for _ 0 cnt (list/selection/move bid dx dy))
    (if (selection/native? 'list/selection/current)
      (selection/move :gallery (or (selection/native-call 'list/selection/current bid) 0) bid)
      (let [cur (or (selection/cursor :gallery bid) 0)]
        (selection/move :gallery (max 0 (+ cur (if (not= dx 0) dx (* dy 4)))) bid)))))

(defn- image/gallery-visual-copy-fn [] (commands/run "image/gallery-visual-copy"))
(defn- image/gallery-visual-exit-fn [] (commands/run "image/gallery-visual-exit"))

(def image/gallery-visual-handlers @{:move image/gallery-visual-move :copy image/gallery-visual-copy-fn
    :exit image/gallery-visual-exit-fn})

(defn- image/visual-move [cnt dx dy] (when (> (get viewer-state :total 0) 0)
    (def step (cond (> dx 0) 1 (< dx 0) -1 (> dy 0) 1 true -1))
    (image-viewer/step-clamped (* (max 1 cnt) step))
    (def iid (image-viewer/ensure-image))
    (selection/move :image (get viewer-state :index 0) iid)))

(defn- image/visual-copy-fn [] (commands/run "image/visual-copy"))
(defn- image/visual-exit-fn [] (commands/run "image/visual-exit"))

(def image/visual-handlers @{:move image/visual-move :copy image/visual-copy-fn :exit image/visual-exit-fn})

# ---- image CARET stage (shared two-stage flow) ------------------------------
# The CARET stage keeps a point (the current image) and copies that one path on
# 'y'. The VISUAL stage extends the :image range and copies it through the
# existing image/visual-copy handler. Both stages share the :image domain.
(defn- image/point-copy [&opt _bid]
  (when-let [p (get viewer-state :path)]
    (clipboard/set p)
    (ui/notification/send :info (string "Copied image path: " (image-viewer/basename p)) {:timeout-ms 1600})
    p))

(defn- image/caret-position [&opt _bid] (get viewer-state :index 0))

(defn- image/caret-move [cnt dx dy]
  # dx is horizontal (next/prev image), dy is the vertical alias; both step.
  (def step (cond (not= dx 0) dx (not= dy 0) dy 0))
  (when (and (not= step 0) (> (get viewer-state :total 0) 0))
    (for _ 0 (max 1 cnt) (image-viewer/step-clamped step))
    (def iid (image-viewer/ensure-image))
    (selection/move :image (get viewer-state :index 0) iid)))

(defn- image/caret-enter [&opt _bid]
  (when-let [iid (or _bid (image-viewer/ensure-image))]
    (def idx (get viewer-state :index 0))
    (selection/start :image idx iid {:index idx})
    (selection/register-visual iid image/visual-handlers)
    (mode/enable iid :caret-mode)
    (image-viewer/refresh-modeline)))

(defn- image/caret-exit [&opt _bid]
  (when-let [iid (or _bid image-viewer/image-bid)]
    (when (util/buf-alive? iid)
      (mode/disable iid :visual-mode)
      (mode/disable iid :caret-mode)
      (selection/unregister-visual iid)
      (selection/clear :image iid)
      (image-viewer/refresh-modeline))))

(put image/image-caret-spec :visual image/visual-handlers)
(put image/image-caret-spec :caret
  @{:domain :image
    :position image/caret-position
    :move image/caret-move
    :point-copy image/point-copy
    :visual image/visual-handlers
    :visual-mode :visual-mode
    :on-enter image/caret-enter
    :on-exit image/caret-exit})

(defcmd image/visual-enter "Stage 1/2: register image caret handlers and toggle CARET -> VISUAL" []
  (image-viewer/ensure-image)
  (image/image-caret-register)
  (selection/caret-toggle)
  true)

(defcmd image/visual-exit "Leave image CARET/VISUAL selection" [] (image/caret-exit) true)

(defcmd image/visual-copy "Copy the selected image path (point in CARET, range in VISUAL)" []
  (when-let [iid image-viewer/image-bid]
    (when (util/buf-alive? iid)
      (if (mode/active? iid :caret-mode)
        (do (image/point-copy) (image/caret-exit))
        (do (when (mode/active? iid :visual-mode)
              # VISUAL yanks the whole :image range, exactly like gallery VISUAL.
              # CARET above keeps yanking the single current path.
              (def paths (get viewer-state :paths @[])) (def n (length paths)) (when (> n 0)
                (def rng (or (selection/range :image iid) @{:start 0 :end 0}))
                (def a (max 0 (min (get rng :start 0) (dec n))))
                (def b (max a (min (get rng :end 0) (dec n))))
                (def chosen @[]) (for i a (inc b) (array/push chosen (paths i))) (unless (empty? chosen)
                  (def txt (string/join chosen "\n")) (clipboard/set txt)
                  (ui/notification/send :info (string "Copied " (length chosen) " image path(s) to clipboard")
                    {:timeout-ms 1800}))))
            (image/caret-exit))))
  true))

(defn- image-viewer/image-buffer [] (if (and image-viewer/image-bid (util/buf-alive? image-viewer/image-bid))
    image-viewer/image-bid (image-viewer/ensure-image)))
(defn- image-viewer/lens-move [dx dy] (def iw (max 1 (get viewer-state :w 1)))
  (def ih (max 1 (get viewer-state :h 1))) (def d (max 1 (or (get-opt :image/viewer/pan-step 80) 80)))
  (image-viewer/put-all viewer-state :lens-x (max 0 (min iw (+ (get viewer-state :lens-x (/ iw 2)) (* dx d))))
    :lens-y (max 0 (min ih (+ (get viewer-state :lens-y (/ ih 2)) (* dy d))))) (image-viewer/draw))
(defn- image-viewer/lens-zoom-by [factor] (put viewer-state :lens-zoom
       (max 1.0 (min 8.0 (* (get viewer-state :lens-zoom 2.0) factor)))) (image-viewer/draw)
  (image-viewer/refresh-modeline))
(defcmd image/magnifier-toggle "Toggle the keyboard-driven magnifier lens" []
  (def bid (image-viewer/image-buffer)) (def on? (not (get viewer-state :magnifier false)))
  (put viewer-state :magnifier on?) (if on?
    (do (image-viewer/lens-center) (mode/enable bid :image-magnifier-mode))
    (mode/disable bid :image-magnifier-mode)) (image-viewer/draw bid) (ui/notification/send :info
    (string "Magnifier lens " (if on? "on" "off") " (h/l/j/k move focus, +/- lens zoom)") {:timeout-ms 1600})
  on?)
(defcmd image/magnifier-left "Move the lens focus left" [] (image-viewer/lens-move -1 0))
(defcmd image/magnifier-right "Move the lens focus right" [] (image-viewer/lens-move 1 0))
(defcmd image/magnifier-up "Move the lens focus up" [] (image-viewer/lens-move 0 -1))
(defcmd image/magnifier-down "Move the lens focus down" [] (image-viewer/lens-move 0 1))
(defcmd image/magnifier-zoom-in "Increase magnifier lens zoom" [] (image-viewer/lens-zoom-by 1.25))
(defcmd image/magnifier-zoom-out "Decrease magnifier lens zoom" [] (image-viewer/lens-zoom-by (/ 1.0 1.25)))
(defn- image-viewer/show-ocr-popover [bid txt] (when (and bid (util/buf-alive? bid)) (def pal (theme/palette))
    (def body (if (empty? txt) "(No text recognized)" txt)) (def markup
      (string "<span foreground=\"" (pal :base06) "\"><b>Image OCR</b></span>  "
              "<span foreground=\"" (pal :base04) "\">· " (length txt) " chars copied</span>\n\n"
              "<span foreground=\"" (pal :base05) "\">" (util/pango-escape body) "</span>"))
    (ui/popover/show bid [40 70 200 90] {:markup true :text markup :max-w 620})))
(defcmd image/ocr "Run OCR on the current image and copy text to clipboard" []
  (when-let [path (get viewer-state :path)] (def lang (or (get-opt :ocr/language "eng") "eng"))
    (ui/notification/send :info (string "Running OCR on " (image-viewer/basename path) " (" lang ")...")
      {:timeout-ms 1500}) (ocr/file/run path lang (fn [result] (if-let [err (get result :error)]
        (ui/notification/send :error (string "Image OCR failed: " err) {:timeout-ms 2500})
        (let [txt (string/trim (or (get result :text "") "")) words (get result :words nil)]
          (unless (empty? txt) (clipboard/set txt))
          # Display the recognized text, not just a char count.
          (image-viewer/show-ocr-popover (image-viewer/image-buffer) txt) (ui/notification/send :info
            (if (and words (> (length words) 0)) (string/format "Image OCR: %d words, %d chars copied"
                             (length words) (length txt))
              (string/format "Image OCR: %d chars copied" (length txt))) {:timeout-ms 2200})))))))
(defcmd image/layout-toggle "Toggle gallery between flat grid and list" [] (set image-viewer/gallery-layout
       (if (= image-viewer/gallery-layout :grid) :list :grid))
  # Always target the gallery buffer. Using current-bid here could flip the
  # canvas image buffer into a list layout when invoked from image view.
  (def bid (if (util/buf-alive? image-viewer/gallery-bid)
             image-viewer/gallery-bid (image-viewer/ensure-gallery)))
  # cfun_list_set_layout flips buf/state/type synchronously. layout-kind maps
  # only to :grid/:list so the gallery always stays flat (never sectioned).
  (when (and bid (util/buf-alive? bid)) (set image-viewer/gallery-bid bid)
    (list/layout/set bid (image-viewer/layout-kind image-viewer/gallery-layout) {:cols 4 :thumb-h 120})
    (image-viewer/refresh-modeline)) (ui/notification/send :info
    (string "Gallery layout: " (string image-viewer/gallery-layout)) {:timeout-ms 1200}) bid)
(defcmd image/close "Close the gallery and image viewer buffers" [] (image-viewer/reset-cache)
  (each bid [image-viewer/gallery-bid image-viewer/image-bid]
    (when (util/buf-alive? bid) (try (buf/lifecycle/destroy bid) ([_ _] nil))))
  (set image-viewer/gallery-bid nil) (set image-viewer/image-bid nil)
  (image-viewer/put-all viewer-state :paths @[] :items @[] :counts @{} :total 0
                        :index 0 :path nil :ext "" :size 0 :magnifier false
                        :lens-x 0 :lens-y 0 :lens-zoom 2.0) true)
# ---- gallery visual selection ------------------------------------------------
# Uses the same shared :visual-mode keymap/badge as documents, REPL, library and
# log. :gallery is the selection domain. The old :gallery-visual-mode keyword
# remains registered for compatibility but is no longer what 'v' enables.
# ---- gallery CARET stage (shared two-stage flow) ----------------------------
# Native list/selection/current is authoritative when available; otherwise the
# shared :gallery cursor is used. The point copy yanks exactly one path.
(defn- image/gallery-point-copy [&opt _bid]
  (def bid (or _bid (image-viewer/ensure-gallery)))
  (def paths (get viewer-state :paths @[]))
  (when (> (length paths) 0)
    (def p (paths (mod (image/gallery-idx bid) (length paths))))
    (clipboard/set p)
    (ui/notification/send :info (string "Copied image path: " (image-viewer/basename p)) {:timeout-ms 1600})
    p))

(defn- image/gallery-caret-position [&opt _bid]
  (image/gallery-idx (or _bid (image-viewer/ensure-gallery))))

(defn- image/gallery-caret-enter [&opt _bid]
  (when-let [bid (or _bid (image-viewer/ensure-gallery))]
    (def idx (image/gallery-idx bid))
    (selection/start :gallery idx bid {:index idx})
    (selection/register-visual bid image/gallery-visual-handlers)
    (mode/enable bid :caret-mode)
    (image-viewer/refresh-modeline)))

(defn- image/gallery-caret-exit [&opt _bid]
  (when-let [bid (or _bid image-viewer/gallery-bid)]
    (when (util/buf-alive? bid)
      (mode/disable bid :visual-mode)
      (mode/disable bid :caret-mode)
      (mode/disable bid :gallery-visual-mode)
      (selection/unregister-visual bid)
      (selection/clear :gallery bid)
      (image-viewer/refresh-modeline))))

(defcmd image/gallery-visual-enter "Stage 1/2: register gallery caret handlers and toggle CARET -> VISUAL" []
  (image-viewer/ensure-gallery)
  (image/gallery-caret-register)
  (selection/caret-toggle)
  true)
(defcmd image/gallery-visual-exit "Leave gallery CARET/VISUAL selection mode" []
  (image/gallery-caret-exit)
  true)
(defcmd image/gallery-visual-copy "Copy the selected image path(s) (point in CARET, range in VISUAL)" []
  (when-let [bid image-viewer/gallery-bid]
    (when (util/buf-alive? bid)
      (if (mode/active? bid :caret-mode)
        (do (image/gallery-point-copy) (image/gallery-caret-exit))
        (do (when (or (mode/active? bid :visual-mode) (mode/active? bid :gallery-visual-mode))
              (def paths (get viewer-state :paths @[])) (def n (length paths)) (when (> n 0)
                (def rng (or (selection/range :gallery bid) @{:start 0 :end 0}))
                (def a (max 0 (min (get rng :start 0) (dec n)))) (def b (max a (min (get rng :end 0) (dec n))))
                (def chosen @[]) (for i a (inc b) (array/push chosen (paths i))) (unless (empty? chosen)
                  (def txt (string/join chosen "\n")) (clipboard/set txt) (ui/notification/send :info
                    (string "Copied " (length chosen) " image path(s) to clipboard") {:timeout-ms 1800}))))
            (image/gallery-caret-exit))))
  true))
# ---- modes ------------------------------------------------------------------
(defn- image-viewer/gallery-move [dx dy] (when (util/buf-alive? image-viewer/gallery-bid)
    (list/selection/move image-viewer/gallery-bid dx dy)
    # The native list owns the exact index; on-select mirrors it into the
    # shared :gallery domain. If the domain was cleared, restart it at the
    # current position rather than at 0 (which would corrupt a visual yank).
    (unless (selection/active? :gallery image-viewer/gallery-bid)
      (selection/start :gallery (get viewer-state :index 0) image-viewer/gallery-bid))))
(put image/gallery-caret-spec :visual image/gallery-visual-handlers)
(put image/gallery-caret-spec :caret
  @{:domain :gallery
    :position image/gallery-caret-position
    :move image-viewer/gallery-move
    :point-copy image/gallery-point-copy
    :visual image/gallery-visual-handlers
    :visual-mode :visual-mode
    :on-enter image/gallery-caret-enter
    :on-exit image/gallery-caret-exit})
(defmode :gallery-visual-mode
  # Legacy alias: 'v' now enables :visual-mode, but anything still enabling
  # this keyword gets the same shared keymap and VISUAL badge.
  {:doc "Legacy visual range-selection alias for the `*Gallery*` image grid."
   :keymap selection/visual-keymap :priority 900 :modeline "VISUAL"})
(defmode :gallery-mode
  {:doc "Major mode for browsing thumbnail items in the `*Gallery*` grid/list."
   :keymap @{"h" (fn [_ _] (image-viewer/gallery-move -1 0))
             "l" (fn [_ _] (image-viewer/gallery-move 1 0)) "j" (fn [_ _] (image-viewer/gallery-move 0 1))
             "k" (fn [_ _] (image-viewer/gallery-move 0 -1))
             "LEFT" (fn [_ _] (image-viewer/gallery-move -1 0))
             "RIGHT" (fn [_ _] (image-viewer/gallery-move 1 0))
             "DOWN" (fn [_ _] (image-viewer/gallery-move 0 1))
             "UP" (fn [_ _] (image-viewer/gallery-move 0 -1))
             "RET" (fn [_ _] (when (util/buf-alive? image-viewer/gallery-bid)
                                (list/activation/trigger image-viewer/gallery-bid))) "g" "image/layout-toggle"
             "v" "selection/caret-toggle" "q" "image/close"} :priority 300 :modeline "GAL"})
# nsxiv conventions: n/SPC/Right = next, p/Left = prev, q/ESC = back.
# vim keys h/l/j/k (and the remaining arrows) still pan, so they are aliases
# for panning rather than navigation. N remains a prev alias for old muscle
# memory. All semantics live in commands, never in the keymap.
(defmode :image-mode
  {:doc "Major mode for viewing, panning, zooming, and OCR-ing images in `*Image*`."
   :keymap @{"n" "image/next" "SPC" "image/next" "RIGHT" "image/next"
             "p" "image/prev" "LEFT" "image/prev" "N" "image/prev" "q" "image/toggle" "ESC" "image/toggle"
             "+" "image/zoom-in" "=" "image/zoom-in" "-" "image/zoom-out" "_" "image/zoom-out" "0" "image/fit"
             "h" "image/pan-left" "l" "image/pan-right" "j" "image/pan-down" "k" "image/pan-up"
             "UP" "image/pan-up" "DOWN" "image/pan-down" "i" "image/info-toggle" "f" "image/fullscreen-toggle"
             "m" "image/magnifier-toggle" "v" "selection/caret-toggle" "o" "image/ocr"} :priority 300 :modeline "IMAGE"})
# Stacked on top of :image-mode while the lens is on, so focus/zoom keys have
# their own meanings without disturbing the underlying pan/zoom state.
(defmode :image-magnifier-mode
  {:doc "Stacked lens minor mode for panning and zooming the magnifier over `*Image*`."
   :keymap @{"h" "image/magnifier-left" "l" "image/magnifier-right"
             "k" "image/magnifier-up" "j" "image/magnifier-down"
             "LEFT" "image/magnifier-left" "RIGHT" "image/magnifier-right"
             "UP" "image/magnifier-up" "DOWN" "image/magnifier-down"
             "+" "image/magnifier-zoom-in" "=" "image/magnifier-zoom-in"
             "-" "image/magnifier-zoom-out" "_" "image/magnifier-zoom-out"
             # ESC closes only the stacked lens; q keeps the nsxiv "back to
             # gallery" meaning. image/magnifier-toggle disables the mode and
             # clears the lens state without leaving the image view.
             "m" "image/magnifier-toggle" "ESC" "image/magnifier-toggle" "q" "image/toggle"}
   :priority 400
   :modeline "LENS"})
# ---- modeline ---------------------------------------------------------------
(hook/add :filter-modeline :image-viewer-modeline (fn [segs fid]
    (when-let [pid (frame/focus/pane fid) bid (pane/buffer/get pid)] (def pal (theme/palette))
      (def mk (fn [txt col] (image-viewer/seg segs txt col))) (def sep (image-viewer/dot-sep segs))
      (def btype (buf/state/type bid)) (cond (and (= :canvas btype) (mode/active? bid :image-mode))
        (let [st viewer-state ext (string/ascii-upper (or (get st :ext "") "")) total (get st :total 0)
              idx (if (> total 0) (inc (mod (get st :index 0) total)) 0)]
          (put segs :left (mk (if (empty? ext) "IMAGE" ext) (pal :base0B)))
          (def parts @[(mk (string/format "%.0f%%" (* 100 (get st :zoom 1.0))) (pal :base05))
                       (mk (image-viewer/human-size (get st :size 0)) (pal :base04))
                       (mk (string idx "/" total) (pal :base04))]) (when (get st :magnifier)
            (array/insert parts 0 (mk (string/format "LENS %.1fx" (get st :lens-zoom 2.0)) (pal :base0A))))
          (put segs :right (string/join parts sep)))
        (and (or (= :grid btype) (= :list btype)) (mode/active? bid :gallery-mode))
        (let [state-str (image-viewer/vim-state bid)] (put segs :left (string (mk "GALLERY" (pal :base04)) sep
                       (mk state-str (if (= state-str "NORMAL") (pal :base04) (pal :base0A)))))
          (put segs :right (mk (image-viewer/count-summary) (pal :base04)))))) segs) {:priority 55})
# ---- lifecycle hooks --------------------------------------------------------
(hook/add :on-canvas-resize :image-viewer-resize (fn [bid _w _h]
    (when (= bid image-viewer/image-bid) (image-viewer/draw bid))) {:priority 40})
# vim/exit-modes (the ESC binding in the shared CARET keymap) clears the document
# :caret domain only; mirror that cleanup for the gallery/image selection
# domains so ESC from CARET leaves no stale range behind.
(hook/add :on-selection-clear :image-viewer-selection-clear (fn [bid]
    (when (= bid image-viewer/gallery-bid) (selection/clear :gallery bid))
    (when (= bid image-viewer/image-bid) (selection/clear :image bid))))
# One cleanup body, shared by both close hooks. :on-doc-close only fires for
# document buffers, so canvas/grid buffers used to leave stale ids and model
# state behind (and recycled ids could inherit them). :on-buf-close fires for
# every buffer type, so both paths run the exact same cleanup.
(defn- image-viewer/cleanup-bid [bid]
  (when (or (= bid image-viewer/image-bid) (= bid image-viewer/gallery-bid))
    (when (= bid image-viewer/image-bid) (mode/disable bid :image-magnifier-mode)
      (mode/disable bid :image-mode) (mode/disable bid :visual-mode) (selection/clear :image bid)
      (put viewer-state :magnifier false) (image-viewer/reset-cache) (set image-viewer/image-bid nil))
    (when (= bid image-viewer/gallery-bid) (mode/disable bid :gallery-visual-mode)
      (mode/disable bid :visual-mode) (mode/disable bid :gallery-mode) (selection/clear :gallery bid)
      (set image-viewer/gallery-bid nil))
    # Drop the model too: a destroyed viewer must not report stale paths/counts.
    (image-viewer/put-all viewer-state :paths @[] :items @[] :counts @{} :total 0
                          :index 0 :path nil :ext "" :size 0)
    true))
(hook/add :on-doc-close :image-viewer-cleanup (fn [bid _path] (image-viewer/cleanup-bid bid)))
(hook/add :on-buf-close :image-viewer-cleanup-buf (fn [bid] (image-viewer/cleanup-bid bid)))
