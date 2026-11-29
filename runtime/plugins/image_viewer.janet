# runtime/plugins/image_viewer.janet — Lean image viewer + gallery.
# Two buffers: gallery is :grid (native list_store + async thumbnails), viewer
# is :canvas. All policy (order, counts, strings, cache, keys) lives in Janet.
(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")
(import modes :prefix "")
(import util :prefix "")
(import ui :prefix "")

# ---- state ----------------------------------------------------------------
(var image-viewer/gallery-bid nil)
(var image-viewer/image-bid nil)
(var image-viewer/gallery-layout :grid)
(var image-viewer/generation 0)      # bumped on (re)load/close: invalidates async loads
(var image-viewer/zoom-pending 0)    # zoom command wins over a late texture callback
(def viewer-state
  @{:paths @[] :items @[] :counts @{} :total 0 :index 0 :path nil
    :ext "" :size 0 :tex nil :w 0 :h 0 :zoom 1.0 :ox 0 :oy 0 :magnifier false})
(defn image-viewer/state [key] (get viewer-state key))  # public read-only accessor
(def image-viewer/cache @[])       # LRU {:path :tex :w :h}, oldest entry first
(def image-viewer/pending @{})
(def image-viewer/extensions
  {"png" true "jpg" true "jpeg" true "gif" true "bmp" true
   "webp" true "tif" true "tiff" true "avif" true})
(def image-viewer/count-order
  ["png" "webp" "jpg" "jpeg" "gif" "bmp" "tif" "tiff" "avif"])

# ---- pure helpers ----------------------------------------------------------
(defn- image-viewer/ext [path]
  (def dots (or (string/find-all "." (string path)) @[]))
  (if (> (length dots) 0)
    (string/ascii-lower (string/slice path (+ (last dots) 1))) ""))
(defn- image-viewer/basename [path]
  (or (last (string/split "/" (string path))) (string path)))
(defn- image-viewer/put-all [t & kvs]
  (var i 0)
  (while (< i (length kvs))
    (put t (kvs i) (kvs (+ i 1)))
    (+= i 2))
  t)
(defn- image-viewer/norm-path [path] (string/trimr (string path) "/"))
(defn- image-viewer/local-ext? [name] (get image-viewer/extensions (image-viewer/ext name)))
(defn- image-viewer/local-paths [dir]
  (def out @[])
  (each name (os/dir dir)
    (def full (string dir "/" name))
    (when (and (= :file (get (or (os/stat full) {}) :mode))
               (image-viewer/local-ext? name))
      (array/push out full)))
  out)
(defn- image-viewer/same-paths? [a b]
  (and (= (length a) (length b))
       (deep= (sort (map image-viewer/norm-path a))
              (sort (map image-viewer/norm-path b)))))
(defn- image-viewer/human-size [nbytes]
  (var v (max 0 (or nbytes 0)))
  (cond
    (< v 1024) (string (math/round v) " B")
    :else (do
      (set v (/ v 1024))
      (if (< v 1024) (string/format "%.1f KB" v)
        (do
          (set v (/ v 1024))
          (if (< v 1024) (string/format "%.1f MB" v)
            (string/format "%.1f GB" (/ v 1024))))))))
(defn- image-viewer/layout-kind [layout]
  (case layout :list :list :grid))
(defn- image-viewer/current-bid []
  (when-let [fid (frame/window/current) pid (frame/focus/pane fid)]
    (pane/buffer/get pid)))
(defn- image-viewer/refresh-modeline []
  (when-let [fid (frame/window/current)] (ui/refresh-chrome fid)))
(defn- image-viewer/seg [segs text color]
  (if (true? (get segs :markup true))
    (string "<span foreground=\"" (util/pango-escape color) "\">"
            (util/pango-escape text) "</span>")
    text))
(defn- image-viewer/dot-sep [segs]
  (if (true? (get segs :markup true))
    (string "<span foreground=\""
            (util/pango-escape (get (theme/palette) :base03 "#3e3e3e"))
            "\"> · </span>")
    " · "))
(defn- image-viewer/vim-state [bid]
  (cond
    (mode/active? bid :visual-mode) "VISUAL"
    (mode/active? bid :caret-mode) "CARET"
    (mode/active? bid :hint-mode) "HINT"
    true "NORMAL"))
(defn- image-viewer/count-summary []
  (def counts (viewer-state :counts))
  (def parts @[])
  (each ext image-viewer/count-order
    (when-let [n (get counts ext)]
      (when (> n 0) (array/push parts (string n " " ext)))))
  (eachp [ext n] counts
    (when (and (> n 0) (not (find |(= $ ext) image-viewer/count-order)))
      (array/push parts (string n " " ext))))
  (if (empty? parts) (string (viewer-state :total))
    (string (string/join parts " · ") " | " (viewer-state :total))))
# ---- texture cache ---------------------------------------------------------
(defn- image-viewer/free-tex [tex]
  (when tex (try (img/texture/free tex) ([_ _] nil))))
(defn- image-viewer/cache-limit []
  (max 1 (math/round (or (get-opt :image-cache-limit 24) 24))))
(defn- image-viewer/cache-entry [path]
  (find |(= (get $ :path) path) image-viewer/cache))
(defn- image-viewer/cache-touch [path]
  (for i 0 (length image-viewer/cache)
    (when (= (get (image-viewer/cache i) :path) path)
      (def entry (image-viewer/cache i))
      (array/remove image-viewer/cache i)
      (array/push image-viewer/cache entry)
      (break))))
(defn- image-viewer/cache-evict []
  (while (> (length image-viewer/cache) (image-viewer/cache-limit))
    (var removed false)
    (for i 0 (length image-viewer/cache)
      (def entry (image-viewer/cache i))
      # Never evict the texture currently on screen.
      (when (not= (entry :tex) (viewer-state :tex))
        (image-viewer/free-tex (entry :tex))
        (array/remove image-viewer/cache i)
        (set removed true)
        (break)))
    (unless removed (break))))
(defn- image-viewer/cache-put [path tex w h]
  (when tex
    (array/push image-viewer/cache @{:path path :tex tex :w w :h h})
    (image-viewer/cache-evict))
  tex)
(defn- image-viewer/unload-active []
  (when-let [tex (viewer-state :tex)]
    (for i 0 (length image-viewer/cache)
      (when (= tex (get (image-viewer/cache i) :tex))
        (array/remove image-viewer/cache i)
        (break)))
    (image-viewer/free-tex tex)
    (image-viewer/put-all viewer-state :tex nil :w 0 :h 0)))
(defn- image-viewer/free-all-textures []
  (def txs @[])
  (each e image-viewer/cache
    (unless (find |(= $ (e :tex)) txs) (array/push txs (e :tex))))
  (when-let [tex (viewer-state :tex)]
    (unless (find |(= $ tex) txs) (array/push txs tex)))
  (each tx txs (image-viewer/free-tex tx))
  (array/clear image-viewer/cache)
  (image-viewer/put-all viewer-state :tex nil :w 0 :h 0))
(defn- image-viewer/reset-cache []
  (++ image-viewer/generation)
  (table/clear image-viewer/pending)
  (image-viewer/free-all-textures))
# ---- buffers ----------------------------------------------------------------
(defn- image-viewer/ensure-gallery []
  (unless (util/buf-alive? image-viewer/gallery-bid)
    (set image-viewer/gallery-bid
         (buf/lifecycle/create :grid {:title "*Gallery*" :internal true}))
    (list/layout/set image-viewer/gallery-bid
                     (image-viewer/layout-kind image-viewer/gallery-layout)
                     {:cols 4 :thumb-h 120})
    # on-select hands us the raw item; :index is our stable index into :paths
    # (native layouts may reorder items visually).
    (list/on-select/set image-viewer/gallery-bid
      (fn [item]
        (when (and (or (table? item) (struct? item)) (get item :index))
          (put viewer-state :index (get item :index)))))
    (list/activation/set image-viewer/gallery-bid
      (fn [item]
        (when (and (or (table? item) (struct? item)) (get item :index))
          (put viewer-state :index (get item :index)))
        (commands/run "image/toggle")))
    (mode/enable image-viewer/gallery-bid :gallery-mode))
  image-viewer/gallery-bid)
(defn- image-viewer/ensure-image []
  (unless (util/buf-alive? image-viewer/image-bid)
    (set image-viewer/image-bid
         (buf/lifecycle/create :canvas {:title "*Image*" :internal true})))
  image-viewer/image-bid)
# ---- render -----------------------------------------------------------------
(defn image-viewer/draw [&opt bid]
  (def target (or bid image-viewer/image-bid))
  (when (and target (util/buf-alive? target) (= :canvas (buf/state/type target)))
    (def sz (canvas/view/size target))
    (def cw (max 1 (get sz :w 800)))
    (def ch (max 1 (get sz :h 600)))
    (def st viewer-state)
    (def pal (theme/palette))
    (if (st :tex)
      (let [z (max 0.01 (get st :zoom 1.0))
            iw (max 1 (get st :w 1))
            ih (max 1 (get st :h 1))
            w (* iw z) h (* ih z)
            x (+ (/ (- cw w) 2) (get st :ox 0))
            y (+ (/ (- ch h) 2) (get st :oy 0))
            ops @[[:clear (pal :base00)] [:image x y w h (st :tex)]]]
        # Magnifier is a whole-image zoom lens: canvas has no pointer tracking,
        # so it is centred on the current pan focus, not the mouse. A true
        # pointer-following circular lens needs native pointer support.
        (when (get st :magnifier)
          (def mz (min 8.0 (* z 2.0)))
          (def mw (* cw 0.62)) (def mh (* ch 0.62))
          (def mx (/ (- cw mw) 2)) (def my (/ (- ch mh) 2))
          (def icx (/ (- (/ cw 2) x) z)) (def icy (/ (- (/ ch 2) y) z))
          (array/push ops [:roundedrect mx my mw mh 14 (pal :base01)])
          (array/push ops [:image (- (+ mx (/ mw 2)) (* icx mz))
                                (- (+ my (/ mh 2)) (* icy mz))
                                (* iw mz) (* ih mz) (st :tex)])
          (array/push ops [:border mx my mw mh 2 (pal :base0B)]))
        (canvas/render/draw target ops))
      (canvas/render/draw target
        @[[:clear (pal :base00)]
          [:text (/ cw 2) (/ ch 2) "No image"
           {:size 16 :align :center :color (pal :base04)}]]))))
(defn image-viewer/fit [&opt bid]
  (def target (or bid (image-viewer/ensure-image)))
  (def sz (canvas/view/size target))
  (def iw (max 1 (get viewer-state :w 1)))
  (def ih (max 1 (get viewer-state :h 1)))
  (def z (max 0.05 (min 8.0 (min (/ (max 1 (get sz :w 800)) iw)
                                   (/ (max 1 (get sz :h 600)) ih)))))
  (set image-viewer/zoom-pending 0)
  (image-viewer/put-all viewer-state :zoom z :ox 0 :oy 0)
  (image-viewer/draw target))
(defn- image-viewer/apply-entry [entry]
  (image-viewer/put-all viewer-state :tex (entry :tex) :w (entry :w) :h (entry :h))
  (if (> image-viewer/zoom-pending 0)
    # A zoom command already ran: never re-fit on a late async callback.
    (image-viewer/draw (image-viewer/ensure-image))
    (image-viewer/fit (image-viewer/ensure-image)))
  (image-viewer/refresh-modeline))
(defn- image-viewer/load-index []
  (def st viewer-state)
  (def paths (st :paths))
  (when (> (length paths) 0)
    (set image-viewer/zoom-pending 0)  # new image: allow the initial fit
    (def idx (mod (get st :index 0) (length paths)))
    (def path (paths idx))
    (def bid (image-viewer/ensure-image))
    (image-viewer/put-all st :index idx :path path
                          :ext (image-viewer/ext path)
                          :size (or (get (os/stat path) :size 0) 0))
    (buf/state/title bid (string "*Image* " path))
    (if-let [entry (image-viewer/cache-entry path)]
      (do (image-viewer/cache-touch path) (image-viewer/apply-entry entry))
      (unless (get image-viewer/pending path)
        (put image-viewer/pending path true)
        (def gen image-viewer/generation)
        (img/texture/load path {} (fn [tex meta]
          (put image-viewer/pending path nil)
          (cond
            (not= gen image-viewer/generation) (image-viewer/free-tex tex) # cancelled
            (not tex) (when (= path (get viewer-state :path))
                        (ui/notification/send :error
                          (string "Image load failed: " (or meta path))
                          {:timeout-ms 2500}))
            :else (do
              (image-viewer/cache-put path tex (get meta :w 1) (get meta :h 1))
              (when (= path (get viewer-state :path))
                (if-let [e (image-viewer/cache-entry path)]
                  (image-viewer/apply-entry e)
                  (image-viewer/free-tex tex)))))))))
    (image-viewer/draw bid)))
# ---- model ------------------------------------------------------------------
(defn- image-viewer/build-gallery [paths]
  (image-viewer/reset-cache)
  (def sorted (sort paths (fn [a b] (< (string/ascii-lower a)
                                       (string/ascii-lower b)))))
  (def counts @{})
  (each p sorted
    (def ext (image-viewer/ext p))
    (when (get image-viewer/extensions ext)
      (put counts ext (+ 1 (get counts ext 0)))))
  (def items @[])
  (for i 0 (length sorted)
    (def p (sorted i))
    (def ext (image-viewer/ext p))
    (array/push items
      @{:id p :path p :index i :title (image-viewer/basename p)
        :sub ext :meta (image-viewer/human-size (get (os/stat p) :size 0))
        :thumb-path p :progress 0.0}))
  (image-viewer/put-all viewer-state :paths sorted :items items :counts counts
                        :total (length sorted) :index 0 :path nil :ext "" :size 0)
  (def gid (image-viewer/ensure-gallery))
  (list/items/set gid items)
  (list/selection/index gid 0)
  (when-let [fid (frame/window/current) pid (frame/focus/pane fid)]
    (pane/buffer/set pid gid))
  (image-viewer/refresh-modeline)
  gid)
(defn image-viewer/open [source]
  (def src (util/expand-home (string/trim (string (or source "")))))
  (def base (string/trimr src "/"))
  (def mode (get (or (os/stat base) {}) :mode))
  (cond
    (= mode :file) (image-viewer/build-gallery @[base])
    (= mode :directory)
    (do
      (ui/notification/send :info (string "Scanning " base " ...") {:timeout-ms 1200})
      # Janet pass makes buffer/state available in the same eval as image/open
      # (sys/dir/scan finishes on a worker callback). The native scan is
      # authoritative but idempotent: it never clobbers later navigation or
      # steals focus once the user has entered image view.
      (def paths (image-viewer/local-paths base))
      (def gid (if (empty? paths)
                 (do (ui/notification/send :warn (string "No images found in " base)
                                           {:timeout-ms 2200}) nil)
                 (image-viewer/build-gallery paths)))
      (sys/dir/scan base (fn [entries err]
        (if err
          (ui/notification/send :error (string "Image scan failed: " err)
                                {:timeout-ms 2500})
          (let [images (filter (fn [e]
                                 (and (not (get e :is-dir))
                                      (get image-viewer/extensions
                                            (string/ascii-lower
                                              (or (get e :ext "") "")))))
                               (or entries @[]))
                native-paths (map |(get $ :path) images)]
            (when (and (> (length native-paths) 0)
                       (not (image-viewer/same-paths? native-paths
                                                     (viewer-state :paths)))
                       (not= (image-viewer/current-bid) image-viewer/image-bid))
              (image-viewer/build-gallery native-paths))))))
      (or gid (image-viewer/ensure-gallery)))
    :else (do
      (ui/notification/send :warn (string "Not a file or directory: " src)
                            {:timeout-ms 2200})
      nil)))
(defn image-viewer/step [delta]
  (def st viewer-state)
  (def n (get st :total 0))
  (when (> n 0)
    (def idx (mod (+ (get st :index 0) delta) n))
    (put st :index idx)
    (when (util/buf-alive? image-viewer/gallery-bid)
      (list/selection/index image-viewer/gallery-bid idx))
    (image-viewer/load-index)))
(defn image-viewer/zoom [factor]
  (set image-viewer/zoom-pending 1)
  (put viewer-state :zoom (max 0.05 (min 64.0 (* (get viewer-state :zoom 1.0) factor))))
  (image-viewer/draw)
  (image-viewer/refresh-modeline))
(defn image-viewer/pan [dx dy]
  (def d (or (get-opt :image-pan-step 80) 80))
  (def st viewer-state)
  (image-viewer/put-all st :ox (+ (get st :ox 0) (* dx d))
                        :oy (+ (get st :oy 0) (* dy d)))
  (image-viewer/draw))
# ---- commands ---------------------------------------------------------------
(defcmd image/viewer-open "Open an image file or directory in the gallery viewer" [&opt path]
  (def src (or path (get-opt :image-default-dir "") ""))
  (if (empty? (string/trim (string src)))
    (completion/open-unified-switcher)
    (image-viewer/open src)))
(defcmd image/open "Open an image file or directory (alias of image/viewer-open)" [&opt path]
  (image/viewer-open path))
(defcmd image/toggle "Toggle between gallery and full image view" []
  (def gid (image-viewer/ensure-gallery))
  (def iid (image-viewer/ensure-image))
  (def to-image? (not= (image-viewer/current-bid) iid))
  (def target (if to-image? iid gid))
  (when-let [fid (frame/window/current) pid (frame/focus/pane fid)]
    (pane/buffer/set pid target))
  (if to-image?
    (do (mode/enable iid :image-mode) (image-viewer/load-index))
    (do (mode/disable iid :image-mode)
        (image-viewer/unload-active) (image-viewer/draw iid)))
  (image-viewer/refresh-modeline)
  target)
(defcmd image/next "Show the next image" [] (image-viewer/step 1))
(defcmd image/prev "Show the previous image" [] (image-viewer/step -1))
(defcmd image/zoom-in "Zoom the image in" []
  (image-viewer/zoom (or (get-opt :image-zoom-step 1.25) 1.25)))
(defcmd image/zoom-out "Zoom the image out" []
  (image-viewer/zoom (/ 1.0 (or (get-opt :image-zoom-step 1.25) 1.25))))
(defcmd image/pan-left "Pan the image left" [] (image-viewer/pan -1 0))
(defcmd image/pan-right "Pan the image right" [] (image-viewer/pan 1 0))
(defcmd image/pan-up "Pan the image up" [] (image-viewer/pan 0 -1))
(defcmd image/pan-down "Pan the image down" [] (image-viewer/pan 0 1))
(defcmd image/fit "Fit the image to the viewport" []
  (image-viewer/fit (image-viewer/ensure-image))
  (image-viewer/refresh-modeline))
(defcmd image/magnifier-toggle "Toggle the whole-image magnifier lens" []
  (def on? (not (get viewer-state :magnifier false)))
  (put viewer-state :magnifier on?)
  (image-viewer/draw)
  (ui/notification/send :info (string "Magnifier lens: " (if on? "on" "off"))
                        {:timeout-ms 1200})
  on?)
(defcmd image/ocr "Run OCR on the current image and copy text to clipboard" []
  (when-let [path (get viewer-state :path)]
    (def lang (or (get-opt :ocr-language "eng") "eng"))
    (ui/notification/send :info
      (string "Running OCR on " (image-viewer/basename path) " (" lang ")...")
      {:timeout-ms 1500})
    (ocr/file/run path lang (fn [result]
      (if-let [err (get result :error)]
        (ui/notification/send :error (string "Image OCR failed: " err) {:timeout-ms 2500})
        (let [txt (string/trim (or (get result :text "") ""))
              words (get result :words nil)]
          (unless (empty? txt) (input/clipboard/set txt))
          (ui/notification/send :info
            (if (and words (> (length words) 0))
              (string/format "Image OCR: %d words, %d chars copied"
                             (length words) (length txt))
              (string/format "Image OCR: %d chars copied" (length txt)))
            {:timeout-ms 2200})))))))
(defcmd image/layout-toggle "Toggle gallery between flat grid and list" []
  (set image-viewer/gallery-layout
       (if (= image-viewer/gallery-layout :grid) :list :grid))
  (def bid (if (util/buf-alive? image-viewer/gallery-bid)
             image-viewer/gallery-bid (image-viewer/current-bid)))
  # cfun_list_set_layout flips buf/state/type synchronously.
  (when (and bid (util/buf-alive? bid))
    (set image-viewer/gallery-bid bid)
    (list/layout/set bid (image-viewer/layout-kind image-viewer/gallery-layout)
                     {:cols 4 :thumb-h 120}))
  (ui/notification/send :info
    (string "Gallery layout: " (string image-viewer/gallery-layout)) {:timeout-ms 1200})
  bid)
(defcmd image/close "Close the gallery and image viewer buffers" []
  (image-viewer/reset-cache)
  (each bid [image-viewer/gallery-bid image-viewer/image-bid]
    (when (util/buf-alive? bid) (try (buf/lifecycle/destroy bid) ([_ _] nil))))
  (set image-viewer/gallery-bid nil)
  (set image-viewer/image-bid nil)
  (image-viewer/put-all viewer-state :paths @[] :items @[] :counts @{} :total 0
                        :index 0 :path nil :ext "" :size 0 :magnifier false)
  true)
# ---- modes ------------------------------------------------------------------
(defn- image-viewer/gallery-move [dx dy]
  (when (util/buf-alive? image-viewer/gallery-bid)
    (list/selection/move image-viewer/gallery-bid dx dy)))
(defmode :gallery-mode
  {:keymap @{"h" (fn [_ _] (image-viewer/gallery-move -1 0))
             "l" (fn [_ _] (image-viewer/gallery-move 1 0))
             "j" (fn [_ _] (image-viewer/gallery-move 0 1))
             "k" (fn [_ _] (image-viewer/gallery-move 0 -1))
             "LEFT" (fn [_ _] (image-viewer/gallery-move -1 0))
             "RIGHT" (fn [_ _] (image-viewer/gallery-move 1 0))
             "DOWN" (fn [_ _] (image-viewer/gallery-move 0 1))
             "UP" (fn [_ _] (image-viewer/gallery-move 0 -1))
             "RET" (fn [_ _] (when (util/buf-alive? image-viewer/gallery-bid)
                                (list/activation/trigger image-viewer/gallery-bid)))
             "g" "image/layout-toggle"
             "q" "image/close"}
   :modeline "GAL"})
# j/k deliberately pan (not next/prev); n/N are the image navigation keys.
(defmode :image-mode
  {:keymap @{"h" "image/pan-left" "l" "image/pan-right"
             "k" "image/pan-up" "j" "image/pan-down"
             "+" "image/zoom-in" "=" "image/zoom-in"
             "-" "image/zoom-out" "_" "image/zoom-out"
             "0" "image/fit" "n" "image/next" "N" "image/prev"
             "m" "image/magnifier-toggle" "o" "image/ocr"
             "q" "image/toggle" "ESC" "image/toggle"}
   :modeline "IMAGE"})
# ---- modeline ---------------------------------------------------------------
(hook/add :filter-modeline :image-viewer-modeline
  (fn [segs fid]
    (when-let [pid (frame/focus/pane fid) bid (pane/buffer/get pid)]
      (def pal (theme/palette))
      (def mk (fn [txt col] (image-viewer/seg segs txt col)))
      (def sep (image-viewer/dot-sep segs))
      (def btype (buf/state/type bid))
      (cond
        (and (= :canvas btype) (mode/active? bid :image-mode))
        (let [st viewer-state
              ext (string/ascii-upper (or (get st :ext "") ""))
              total (get st :total 0)
              idx (if (> total 0) (inc (mod (get st :index 0) total)) 0)]
          (put segs :left (mk (if (empty? ext) "IMAGE" ext) (pal :base0B)))
          (put segs :right (string/join
            [(mk (string/format "%.0f%%" (* 100 (get st :zoom 1.0))) (pal :base05))
             (mk (image-viewer/human-size (get st :size 0)) (pal :base04))
             (mk (string idx "/" total) (pal :base04))] sep)))
        (and (or (= :grid btype) (= :list btype)) (mode/active? bid :gallery-mode))
        (let [state-str (image-viewer/vim-state bid)]
          (put segs :left
               (string (mk "GALLERY" (pal :base04)) sep
                       (mk state-str (if (= state-str "NORMAL") (pal :base04)
                                         (pal :base0A)))))
          (put segs :right (mk (image-viewer/count-summary) (pal :base04))))))
    segs)
  {:priority 55})
# ---- lifecycle hooks --------------------------------------------------------
(hook/add :on-canvas-resize :image-viewer-resize
  (fn [bid _w _h]
    (when (= bid image-viewer/image-bid) (image-viewer/draw bid)))
  {:priority 40})
(hook/add :on-doc-close :image-viewer-cleanup
  (fn [bid _path]
    (when (or (= bid image-viewer/image-bid) (= bid image-viewer/gallery-bid))
      (when (= bid image-viewer/image-bid)
        (image-viewer/reset-cache)
        (set image-viewer/image-bid nil))
      (when (= bid image-viewer/gallery-bid)
        (set image-viewer/gallery-bid nil)))))
