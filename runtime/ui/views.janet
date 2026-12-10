# runtime/ui/views.janet — Generic Virtualized View Layer (:list / :grid)

(import ui/nodes :prefix "")
(import ui/sources :prefix "")
(import workspace/open :prefix "")
(import plugins/image_viewer :prefix "")
(import core/scope :prefix "")
(import core/errors :prefix "")
(import core/commands :prefix "")

(def- view-meta @{})

(defn- remap-item [item-map norm]
  (if (or (nil? item-map) (not (or (table? item-map) (struct? item-map))))
    norm
    (let [raw (or (get norm :raw) norm)
          pick (fn [target-k dft]
                 (if-let [src-k (get item-map target-k)]
                   (cond
                     (function? src-k) (src-k raw)
                     (keyword? src-k) (if (or (table? raw) (struct? raw))
                                        (or (get raw src-k) (get norm src-k))
                                        dft)
                     dft)
                   (get norm target-k dft)))]
      @{:id (get norm :id)
        :title (string (or (pick :title (get norm :title)) ""))
        :subtitle (string (or (pick :subtitle (get norm :subtitle)) ""))
        :hint (string (or (pick :hint (get norm :hint)) ""))
        :badges (let [b (pick :badges (get norm :badges))]
                  (if (indexed? b) (map string b) @[]))
        :image (pick :image (get norm :image))
        :meta (get norm :meta @{})
        :indent (let [v (pick :indent (get norm :indent))]
                  (if (number? v) (max 0 (min 256 (math/round v))) 0))}
      )))

(defn ui/view/window-items
  "Fetch a bounded window [START, END) from SRC for VIEW-ID and apply optional `:item` field mapping."
  [view-id src start end]
  (let [win (ui/source/window src start end)
        meta (get view-meta view-id)
        imap (when meta (get meta :item))]
    (if (nil? imap)
      win
      (map (fn [norm]
             (let [m (remap-item imap norm)]
               (put m :group-header (get norm :group-header false))
               (put m :group (get norm :group false))
               (put m :selected? (get norm :selected? false))
               (put m :disabled? (get norm :disabled? false))
               (put m :raw (get norm :raw))
               m))
           win))))

(defn- unbind-view-callbacks! [meta]
  (when-let [s-sub (get meta :select-sub)
             vid (get meta :id)]
    (ui/node/off vid s-sub)
    (put meta :select-sub nil))
  (when-let [a-sub (get meta :activate-sub)
             vid (get meta :id)]
    (ui/node/off vid a-sub)
    (put meta :activate-sub nil)))

(defn- unbind-view-source! [meta]
  (when-let [src (get meta :source)
             sub (get meta :source-sub)]
    (ui/source/off-change src sub)
    (put meta :source-sub nil)))

(defn ui/view/destroy!
  "Destroy retained view VIEW, detaching source subscriptions and underlying GTK widgets."
  [view]
  (let [meta (get view-meta view)
        is-bv? (= (when meta (get meta :kind)) :buffer-view)]
    (when meta
      (unbind-view-callbacks! meta)
      (unbind-view-source! meta)
      (put view-meta view nil)
      (when-let [owner (get meta :owner)]
        (scope/unregister owner view)))
    (if (or is-bv? (native/ui/buffer-view/alive? view))
      (native/ui/buffer-view/destroy! view)
      (ui/node/destroy! view))))

(defn- attach-view-source! [vid meta src]
  (unbind-view-source! meta)
  (put meta :source src)
  (when src
    (let [sub (ui/source/on-change src
                (fn [_s]
                  (when (ui/node/alive? vid)
                    (native/ui/view/refresh vid))))]
      (put meta :source-sub sub))))

(def- buffer-view-presents [:document :canvas :text :repl :empty])

(defn ui/view/new
  "Create a view (`:list`/`:grid` over `:source`, or `:document`/`:canvas`/`:text`/`:repl`/`:empty` over optional `:buf` and optional `:pane`) from SPEC."
  [spec]
  (unless (or (table? spec) (struct? spec))
    (error "ui/view/new: spec must be a table or struct"))
  (let [has-buf? (has-key? spec :buf)
        raw-present (when (get spec :present) (keyword (get spec :present)))
        is-buf-view? (or has-buf?
                         (and (nil? (get spec :source))
                              raw-present
                              (not (nil? (find |(= $ raw-present) buffer-view-presents)))))]
    (when is-buf-view?
      (let [fid (or (get spec :frame) (frame/window/current))
            _ (when (nil? fid) (error "ui/view/new: no active frame"))
            bid (or (get spec :buf) 0)
            pid (or (get spec :pane) 0)
            present (or raw-present
                        (if (and (number? bid) (> bid 0))
                          (keyword (or (buf/state/type bid) :text))
                          :empty))
            owner (or (get spec :owner) (if (scope/alive? fid) fid :global))
            vid (native/ui/buffer-view/create fid bid pid)
            meta @{:id vid
                   :kind :buffer-view
                   :present present
                   :frame fid
                   :owner owner
                   :buf bid
                   :pane pid}]
        (put view-meta vid meta)
        (scope/register owner :ui-view vid ui/view/destroy!)
        (break vid))))
  (let [present (keyword (or (get spec :present) :list))
        _ (unless (or (= present :list) (= present :grid))
            (error (string "ui/view/new: unsupported :present kind :" present)))
        fid (or (get spec :frame) (frame/window/current))
        _ (when (nil? fid) (error "ui/view/new: no active frame"))
        src (get spec :source)
        _ (when (nil? src) (error "ui/view/new: :source is required"))
        owner (or (get spec :owner) (if (scope/alive? fid) fid :global))
        opts @{:max-height (or (get spec :max-height) -1)
               :columns (or (get spec :columns) 4)
               :thumb-height (or (get spec :thumb-height) 140)
               :single-click-activate (not (or (nil? (get spec :single-click-activate))
                                               (false? (get spec :single-click-activate))))
               :focusable (not (false? (get spec :focusable)))
               :meta-mode (or (get spec :meta-mode) :full)}
        _ (when (string? (get spec :css-class))
            (put opts :css-class (get spec :css-class)))
        _ (when (has-key? spec :propagate-natural-height)
            (put opts :propagate-natural-height (true? (get spec :propagate-natural-height))))
        vid (native/ui/view/create fid present 0 opts (string owner))
        meta @{:id vid
               :present present
               :frame fid
               :owner owner
               :source nil
               :source-sub nil
               :item (get spec :item)
               :select-sub nil
               :activate-sub nil}]
    (put view-meta vid meta)
    (scope/register owner :ui-view vid ui/view/destroy!)
    (when-let [sel-fn (get spec :select)]
      (put meta :select-sub (ui/node/on vid :select sel-fn)))
    (when-let [act-fn (get spec :activate)]
      (put meta :activate-sub (ui/node/on vid :activate act-fn)))
    (let [nprops @{}]
      (each k [:expand :hexpand :vexpand :width :height :visible :halign :valign :margin :tooltip]
        (when (has-key? spec k)
          (put nprops k (get spec k))))
      (when (not (empty? nprops))
        (ui/node/set! vid nprops)))
    (attach-view-source! vid meta src)
    (native/ui/view/set-source! vid src)
    vid))

(defn ui/view/set!
  "Update properties in PROPS (`:present`, `:columns`, `:thumb-height`, `:source`, `:item`, `:select`, `:activate`, `:meta-mode`, `:max-height`, or node layout props) on VIEW."
  [view props]
  (when-let [meta (get view-meta view)]
    (when (or (table? props) (struct? props))
      (var need-refresh false)
      (when (has-key? props :present)
        (let [p (keyword (get props :present))]
          (unless (or (= p :list) (= p :grid))
            (error (string "ui/view/set!: unsupported :present kind :" p)))
          (put meta :present p)))
      (when (has-key? props :item)
        (put meta :item (get props :item))
        (set need-refresh true))
      (when (has-key? props :select)
        (when-let [old (get meta :select-sub)]
          (ui/node/off view old)
          (put meta :select-sub nil))
        (when-let [f (get props :select)]
          (put meta :select-sub (ui/node/on view :select f))))
      (when (has-key? props :activate)
        (when-let [old (get meta :activate-sub)]
          (ui/node/off view old)
          (put meta :activate-sub nil))
        (when-let [f (get props :activate)]
          (put meta :activate-sub (ui/node/on view :activate f))))
      (native/ui/view/set-opts! view props)
      (let [nprops @{}]
        (each k [:expand :hexpand :vexpand :width :height :visible :halign :valign :margin :tooltip]
          (when (has-key? props k)
            (put nprops k (get props k))))
        (when (not (empty? nprops))
          (ui/node/set! view nprops)))
      (if (has-key? props :source)
        (let [new-src (get props :source)]
          (attach-view-source! view meta new-src)
          (native/ui/view/set-source! view new-src))
        (when need-refresh
          (native/ui/view/refresh view)))
      true)))

(defn ui/view/refresh
  "Force VIEW to reload total count and current visible window from its source."
  [view]
  (native/ui/view/refresh view))

(defn ui/view/rect
  "Return the allocated rect @{:x :y :w :h} of VIEW."
  [view]
  (ui/node/rect view))

(defn ui/view/scroll-to
  "Scroll VIEW so item index IDX is visible."
  [view idx]
  (native/ui/view/scroll-to view idx))

(defn ui/view/scroll-by
  "Scroll VIEW vertically by DY pixels."
  [view dy]
  (native/ui/view/scroll-by view dy))

(defn ui/view/selection
  "Return @{:index i :item item} for VIEW's active selection, or nil."
  [view]
  (native/ui/view/selection view))

(defn ui/view/select!
  "Select index IDX in VIEW (emitting `:select` unless EMIT? is false)."
  [view idx &opt emit?]
  (native/ui/view/select! view idx (if (nil? emit?) true emit?)))

(defn ui/view/move!
  "Move selection by DELTA rows in VIEW."
  [view delta]
  (native/ui/view/move! view delta))

(defn ui/view/move-2d!
  "Move selection by (DX, DY) in VIEW (respecting `:grid` columns)."
  [view dx dy]
  (native/ui/view/move-2d! view dx dy))

(defn ui/view/present
  "Return the current presentation keyword (`:list` or `:grid`) for VIEW."
  [view]
  (if-let [st (native/ui/view/stats view)]
    (get st :present)
    (get-in view-meta [view :present])))

(defn ui/view/toggle-present!
  "Switch VIEW between `:grid` and `:list` presentations and return the new keyword."
  [view]
  (let [cur (ui/view/present view)
        nxt (if (= cur :grid) :list :grid)]
    (ui/view/set! view @{:present nxt})
    nxt))

(defn ui/view/activate!
  "Activate index IDX (or current selection) in VIEW."
  [view &opt idx]
  (native/ui/view/activate! view idx))

(defn ui/view/focus!
  "Focus VIEW."
  [view]
  (if (native/ui/buffer-view/alive? view)
    (when-let [nid (native/ui/buffer-view/node view)]
      (ui/node/focus! nid))
    (ui/node/focus! view)))

(defn ui/view/alive?
  "Return true when view VIEW (buffer-view or virtual-view) is alive."
  [view]
  (if (nil? view)
    false
    (or (native/ui/buffer-view/alive? view)
        (ui/node/alive? view))))

(defn ui/view/buffer
  "Return the BufId bound to buffer-view VIEW, or nil."
  [view]
  (when (number? view)
    (native/ui/buffer-view/buffer view)))

(defn ui/view/pane
  "Return the optional PaneId context of VIEW, or nil."
  [view]
  (when (number? view)
    (or (native/ui/buffer-view/pane view)
        (ui/node/get view :pane))))

(defn ui/view/set-pane!
  "Update the optional PaneId context of VIEW (nil or 0 detaches pane context)."
  [view pid]
  (when (number? view)
    (if (native/ui/buffer-view/alive? view)
      (native/ui/buffer-view/set-pane! view pid)
      (when (ui/node/alive? view)
        (ui/node/set! view @{:pane pid})))))

(defn ui/view/node
  "Return the host :native NodeId for VIEW, or VIEW itself if it is a VirtualView node."
  [view]
  (when (number? view)
    (if (native/ui/buffer-view/alive? view)
      (native/ui/buffer-view/node view)
      (when (ui/node/alive? view) view))))

(defn ui/view/stats
  "Return virtualized window statistics for VIEW."
  [view]
  (native/ui/view/stats view))

(defn- image-path? [p]
  (when (string? p)
    (var dot nil)
    (for i 0 (length p)
      (when (= (p i) (chr ".")) (set dot i)))
    (when (and dot (< (+ dot 1) (length p)))
      (truthy? (get image-viewer/extensions (string/ascii-lower (string/slice p (+ dot 1))))))))

(defn ui/view/open-item
  "Open view ITEM through `open/resolve` (image viewer for images, document reader otherwise)."
  [item &opt opts]
  (when-let [it (when (or (table? item) (struct? item)) item)
             path (or (get it :path) (get-in it [:meta :path]))]
    (let [o (or opts @{})
          kind (or (get o :kind) (get it :kind) (get-in it [:meta :kind]))
          eff-kind (or kind (when (image-path? path) :image))]
      (if (= eff-kind :image)
        (let [res (open/resolve path (merge @{:kind :image} o))]
          (commands/run "image/toggle")
          res)
        (open/resolve path (if eff-kind (merge @{:kind eff-kind} o) o))))))

(def- browser-state @{})

(defn ui/browser/state
  "Return active unified browser state for frame FID (or current frame), or nil."
  [&opt fid]
  (when-let [f (or fid (frame/window/current))
             st (get browser-state f)]
    (when (ui/node/alive? (st :root)) st)))

(defn ui/browser/close
  "Close the unified browser float on frame FID (or current frame) if open."
  [&opt fid]
  (when-let [f (or fid (frame/window/current))
             st (get browser-state f)
             root (get st :root)]
    (ui/float/close root)
    true))

(defn ui/browser/toggle-present!
  "Toggle the active unified browser on frame FID between `:grid` and `:list`."
  [&opt fid]
  (when-let [f (or fid (frame/window/current))
             st (ui/browser/state f)
             view (get st :view)]
    (let [next-p (ui/view/toggle-present! view)]
      (when-let [btn (get st :toggle-btn)]
        (ui/node/set! btn {:text (if (= next-p :grid) "List [V]" "Grid [V]")}))
      (ui/node/focus! view)
      next-p)))

(defn ui/browser/open
  "Open the unified generic `:list`/`:grid` browser over SRC on frame FID (or current frame)."
  [src &opt opts]
  (let [o (or opts @{})
        fid (or (get o :frame) (frame/window/current))
        _ (when (nil? fid) (error "ui/browser/open: no active frame"))
        _ (ui/browser/close fid)
        present (keyword (or (get o :present) :grid))
        cols (or (get o :columns) 4)
        thumb-h (or (get o :thumb-height) 140)
        width (or (get o :width) 780)
        max-h (or (get o :max-height) 520)
        view-h (or (get o :view-height) (- max-h 64))
        own-source? (true? (get o :own-source?))
        on-act (get o :on-activate)
        root (ui/node/new :box @{:frame fid :orientation :vertical :spacing 6 :css-class "lr-ui-flow-panel"})
        hdr-row (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 8})
        title-lbl (ui/node/new :label @{:frame fid
                                        :text (or (get o :title) "BROWSER")
                                        :hexpand true
                                        :css-class "lr-ui-flow-header"})
        toggle-btn (ui/node/new :button @{:frame fid
                                          :text (if (= present :grid) "List [V]" "Grid [V]")
                                          :focusable false
                                          :css-class "lr-ui-flow-btn"})
        view (ui/view/new @{:present present
                            :frame fid
                            :source src
                            :item (get o :item)
                            :columns cols
                            :thumb-height thumb-h
                            :max-height view-h
                            :expand true
                            :single-click-activate false
                            :activate (fn [ev]
                                        (let [item (get ev :item)]
                                          (ui/browser/close fid)
                                          (when (or (table? item) (struct? item))
                                            (if (function? on-act)
                                              (on-act item)
                                              (ui/view/open-item item)))))})]
    (ui/node/append! hdr-row title-lbl)
    (ui/node/append! hdr-row toggle-btn)
    (ui/node/append! root hdr-row)
    (ui/node/append! root view)
    (ui/node/on toggle-btn :click (fn [_ev] (ui/browser/toggle-present! fid)))
    (ui/node/on root :key
      (fn [ev]
        (case (get ev :key)
          "C-g" (do (ui/browser/close fid) true)
          "V" (do (ui/browser/toggle-present! fid) true)
          "TAB" (do (ui/browser/toggle-present! fid) true)
          "h" (do (ui/view/move-2d! view -1 0) true)
          "LEFT" (do (ui/view/move-2d! view -1 0) true)
          "l" (do (ui/view/move-2d! view 1 0) true)
          "RIGHT" (do (ui/view/move-2d! view 1 0) true)
          "j" (do (ui/view/move-2d! view 0 1) true)
          "DOWN" (do (ui/view/move-2d! view 0 1) true)
          "k" (do (ui/view/move-2d! view 0 -1) true)
          "UP" (do (ui/view/move-2d! view 0 -1) true)
          "RET" (do (ui/view/activate! view) true)
          false)))
    (def st @{:frame fid
              :root root
              :hdr title-lbl
              :toggle-btn toggle-btn
              :view view
              :source src
              :own-source? own-source?})
    (put browser-state fid st)
    (ui/float/open fid root
      @{:anchor :center
        :width width
        :max-height max-h
        :margin 16
        :z 255
        :modal true
        :on-close (fn [_]
                    (when (= (get browser-state fid) st)
                      (put browser-state fid nil))
                    (when (ui/node/alive? root)
                      (ui/node/destroy! root))
                    (when (and own-source? (ui/source/alive? src))
                      (ui/source/destroy! src)))})
    (ui/node/focus! view)
    st))

(defcmd ui/browse-images "Browse an image directory in the unified grid/list view" [&opt dir]
  (when-let [fid (frame/window/current)]
    (let [raw (or dir (get-opt :image/viewer/default-dir "") ".")
          p (let [s (string/trim (string raw))] (if (empty? s) "." s))
          src (ui/source/image-dir p @{:frame fid})]
      (ui/browser/open src
        @{:frame fid
          :present :grid
          :columns 4
          :thumb-height 140
          :own-source? true
          :title (string "IMAGES · " p)}))))

(defcmd ui/browse-calibre "Browse a Calibre library in the unified grid/list view" [&opt dir]
  (when-let [fid (frame/window/current)]
    (let [raw (or dir (get-opt :library/path "") "")
          p (string/trim (string raw))
          src (ui/source/calibre p @{:frame fid})]
      (ui/browser/open src
        @{:frame fid
          :present :grid
          :columns 4
          :thumb-height 160
          :own-source? true
          :item @{:title :title :subtitle :author :image :cover}
          :title (if (empty? p) "CALIBRE LIBRARY" (string "CALIBRE · " p))}))))

(defcmd ui/debug-list-view "Open a debug floating virtualized :list view" []
  (when-let [fid (frame/window/current)]
    (let [src (ui/source/new @{:kind :static
                               :frame fid
                               :items @[@{:id :one :title "First Item" :subtitle "Static source example" :badges @["NEW"]}
                                        @{:id :two :title "Second Item" :subtitle "Windowed GtkListView" :badges @["U2a"]}
                                        @{:id :three :title "Third Item" :subtitle "Zero per-row callbacks" :badges @["OK"]}]})
          box (ui/node/new :box @{:frame fid :orientation :vertical :spacing 6 :css-class "lr-ui-flow-panel"})
          hdr (ui/node/new :label @{:frame fid :text "VIRTUALIZED LIST VIEW" :css-class "lr-ui-flow-header"})
          view (ui/view/new @{:present :list
                              :frame fid
                              :source src
                              :max-height 240
                              :expand true})]
      (ui/node/append! box hdr)
      (ui/node/append! box view)
      (ui/float/open fid box
        @{:anchor :top
          :offset [0 64]
          :width 420
          :max-height 320
          :margin 12
          :z 255
          :modal true
          :on-close (fn [_]
                      (ui/source/destroy! src)
                      (ui/node/destroy! box))})
      box)))
