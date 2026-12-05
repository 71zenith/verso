# runtime/ui_views.janet — Generic Virtualized View Layer (:list)

(import ui_nodes :prefix "")
(import ui_sources :prefix "")
(import scope :prefix "")
(import errors :prefix "")
(import commands :prefix "")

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
        :meta (get norm :meta @{})}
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
  (when-let [meta (get view-meta view)]
    (unbind-view-callbacks! meta)
    (unbind-view-source! meta)
    (put view-meta view nil)
    (when-let [owner (get meta :owner)]
      (scope/unregister owner view)))
  (ui/node/destroy! view))

(defn- attach-view-source! [vid meta src]
  (unbind-view-source! meta)
  (put meta :source src)
  (when src
    (let [sub (ui/source/on-change src
                (fn [_s]
                  (when (ui/node/alive? vid)
                    (native/ui/view/refresh vid))))]
      (put meta :source-sub sub))))

(defn ui/view/new
  "Create a virtualized view node (`:present :list`) from SPEC."
  [spec]
  (unless (or (table? spec) (struct? spec))
    (error "ui/view/new: spec must be a table or struct"))
  (let [present (keyword (or (get spec :present) :list))
        _ (unless (= present :list)
            (error (string "ui/view/new: unsupported :present kind :" present)))
        fid (or (get spec :frame) (frame/window/current))
        _ (when (nil? fid) (error "ui/view/new: no active frame"))
        src (get spec :source)
        _ (when (nil? src) (error "ui/view/new: :source is required"))
        owner (or (get spec :owner) (if (scope/alive? fid) fid :global))
        opts @{:max-height (or (get spec :max-height) -1)
               :single-click-activate (not (or (nil? (get spec :single-click-activate))
                                               (false? (get spec :single-click-activate))))
               :focusable (not (false? (get spec :focusable)))
               :meta-mode (or (get spec :meta-mode) :full)
               :css-class (or (get spec :css-class) "lr-vlist")}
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
  "Update properties in PROPS (`:source`, `:item`, `:select`, `:activate`, `:meta-mode`, `:max-height`, or node layout props) on VIEW."
  [view props]
  (when-let [meta (get view-meta view)]
    (when (or (table? props) (struct? props))
      (var need-refresh false)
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

(defn ui/view/activate!
  "Activate index IDX (or current selection) in VIEW."
  [view &opt idx]
  (native/ui/view/activate! view idx))

(defn ui/view/focus!
  "Focus VIEW."
  [view]
  (ui/node/focus! view))

(defn ui/view/stats
  "Return virtualized window statistics for VIEW."
  [view]
  (native/ui/view/stats view))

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
