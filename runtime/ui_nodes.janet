# runtime/ui_nodes.janet — Retained UI Nodes, Frame Regions & Float Placement

(import hooks :prefix "")
(import scope :prefix "")
(import errors :prefix "")
(import commands :prefix "")
(import input :prefix "")
(import keymaps :prefix "")

# Ownership: tracks each user-created retained node's owning scope id.
(def- node-owners @{})

# Event subscriptions: node handlers, frame handlers, global handlers.
(def- handler-seq @[0])
(def- handler-entries @{})
(def- node-handlers @{})
(def- frame-handlers @{})
(def- global-handlers @{})

(defn- alloc-handler-id []
  (let [id (+ (first handler-seq) 1)]
    (put handler-seq 0 id)
    id))

(defn- assert-event-type! [who ev-type]
  (unless (keyword? ev-type)
    (error (string who ": event-type must be a keyword"))))

(defn- sync-node-watch! [node]
  (when (native/ui/node/alive? node)
    (let [ev-map (get node-handlers node)
          active @[]]
      (when ev-map
        (eachp [ev-type hids] ev-map
          (when (and (not= ev-type :key) (array? hids) (not (empty? hids)))
            (array/push active ev-type))))
      (native/ui/node/watch node active))))

(defn- drop-handler-id-from-map! [buckets target ev-type pred]
  (when-let [ev-map (get buckets target)
             hids (get ev-map ev-type)]
    (let [kept @[]]
      (each hid hids
        (let [entry (get handler-entries hid)]
          (if (or (nil? entry) (pred entry))
            (put handler-entries hid nil)
            (array/push kept hid))))
      (if (empty? kept)
        (put ev-map ev-type nil)
        (put ev-map ev-type kept)))
    (when (empty? ev-map)
      (put buckets target nil))))

(defn- cleanup-dead-node-handlers! []
  (each nid (keys node-handlers)
    (unless (native/ui/node/alive? nid)
      (when-let [ev-map (get node-handlers nid)]
        (each hids (values ev-map)
          (each hid hids
            (put handler-entries hid nil))))
      (put node-handlers nid nil)))
  (each nid (keys node-owners)
    (unless (native/ui/node/alive? nid)
      (when-let [owner (get node-owners nid)]
        (put node-owners nid nil)
        (scope/unregister owner nid)))))

(defn ui/node/on
  "Subscribe HANDLER to EVENT-TYPE on retained NODE. Returns handler id."
  [node event-type handler &opt _opts]
  (assert-event-type! "ui/node/on" event-type)
  (when (or (nil? node) (not (native/ui/node/alive? node)))
    (error "ui/node/on: node is not alive"))
  (unless (function? handler)
    (error "ui/node/on: handler must be a function"))
  (let [hid (alloc-handler-id)
        ev-map (or (get node-handlers node) @{})
        hids (or (get ev-map event-type) @[])]
    (put handler-entries hid @{:id hid :kind :node :target node :type event-type :fn handler})
    (array/push hids hid)
    (put ev-map event-type hids)
    (put node-handlers node ev-map)
    (sync-node-watch! node)
    hid))

(defn ui/node/off
  "Unsubscribe by subscription token SUB, or HANDLER-OR-ID for EVENT-TYPE, on NODE."
  [node event-or-sub &opt handler-or-id]
  (if (and (number? event-or-sub) (nil? handler-or-id))
    (if-let [entry (get handler-entries event-or-sub)]
      (if (and (= (entry :kind) :node) (= (entry :target) node))
        (do
          (drop-handler-id-from-map!
            node-handlers node (entry :type)
            |(= ($ :id) event-or-sub))
          (sync-node-watch! node)
          true)
        false)
      false)
    (do
      (assert-event-type! "ui/node/off" event-or-sub)
      (drop-handler-id-from-map!
        node-handlers node event-or-sub
        (fn [entry]
          (or (nil? handler-or-id)
              (= (entry :id) handler-or-id)
              (= (entry :fn) handler-or-id))))
      (sync-node-watch! node)
      true)))

(defn ui/event/on
  "Subscribe HANDLER to EVENT-TYPE on TARGET (:global, frame-id, or node-id)."
  [target event-type handler &opt _opts]
  (assert-event-type! "ui/event/on" event-type)
  (unless (function? handler)
    (error "ui/event/on: handler must be a function"))
  (cond
    (= target :global)
    (let [hid (alloc-handler-id)
          hids (or (get global-handlers event-type) @[])]
      (put handler-entries hid @{:id hid :kind :global :target :global :type event-type :fn handler})
      (array/push hids hid)
      (put global-handlers event-type hids)
      hid)

    (and (number? target) (native/ui/node/alive? target))
    (ui/node/on target event-type handler)

    (number? target)
    (let [hid (alloc-handler-id)
          ev-map (or (get frame-handlers target) @{})
          hids (or (get ev-map event-type) @[])]
      (put handler-entries hid @{:id hid :kind :frame :target target :type event-type :fn handler})
      (array/push hids hid)
      (put ev-map event-type hids)
      (put frame-handlers target ev-map)
      hid)

    (error "ui/event/on: invalid target")))

(defn ui/event/off
  "Unsubscribe by handler id or (TARGET EVENT-TYPE &opt HANDLER-OR-ID)."
  [target-or-id &opt event-type handler-or-id]
  (if (and (nil? event-type) (number? target-or-id))
    (if-let [entry (get handler-entries target-or-id)]
      (case (entry :kind)
        :node (ui/node/off (entry :target) (entry :type) target-or-id)
        :frame (do
                 (drop-handler-id-from-map! frame-handlers (entry :target) (entry :type)
                                            |(= ($ :id) target-or-id))
                 true)
        :global (do
                  (put handler-entries target-or-id nil)
                  (when-let [hids (get global-handlers (entry :type))]
                    (put global-handlers (entry :type) (filter |(not= $ target-or-id) hids)))
                  true)
        false)
      false)
    (cond
      (= target-or-id :global)
      (do
        (assert-event-type! "ui/event/off" event-type)
        (when-let [hids (get global-handlers event-type)]
          (let [kept @[]]
            (each hid hids
              (let [entry (get handler-entries hid)]
                (if (or (nil? entry)
                        (nil? handler-or-id)
                        (= (entry :id) handler-or-id)
                        (= (entry :fn) handler-or-id))
                  (put handler-entries hid nil)
                  (array/push kept hid))))
            (if (empty? kept)
              (put global-handlers event-type nil)
              (put global-handlers event-type kept))))
        true)

      (and (number? target-or-id) (native/ui/node/alive? target-or-id))
      (ui/node/off target-or-id event-type handler-or-id)

      (number? target-or-id)
      (do
        (assert-event-type! "ui/event/off" event-type)
        (drop-handler-id-from-map!
          frame-handlers target-or-id event-type
          (fn [entry]
            (or (nil? handler-or-id)
                (= (entry :id) handler-or-id)
                (= (entry :fn) handler-or-id))))
        true)

      false)))

(defn ui/event/stop!
  "Stop propagation of UI event EV along the bubble path."
  [ev]
  (when (table? ev)
    (put ev :stopped true))
  ev)

(defn- run-handler-bucket! [hids current-target ev ev-type]
  (when (and hids (not (empty? hids)))
    (put ev :current current-target)
    (put ev :current-target current-target)
    (each hid (array ;hids)
      (when (get ev :stopped) (break))
      (when-let [entry (get handler-entries hid)]
        (errors/guard {:phase :ui-event :type ev-type :target current-target}
          (entry :fn) ev)))))

(def- region-container-names
  @{:top :header :bottom :bottom-region :left :sidebar :center :workspace})

(defn- find-region-root-for-node [fid top-nid]
  (when (and fid top-nid)
    (var found nil)
    (eachp [reg cname] region-container-names
      (when (nil? found)
        (let [rnodes (native/ui/region/get fid reg)]
          (when (some |(= $ top-nid) rnodes)
            (let [cnid (native/ui/frame/node fid cname)]
              (when (and cnid (not= cnid top-nid))
                (set found cnid)))))))
    found))

(defn ui/event/dispatch
  "Dispatch UI event EV through target -> parent -> ... -> region root -> frame -> global."
  [ev]
  (unless (table? ev) (break nil))
  (let [ev-type (get ev :type)
        target (get ev :target)
        fid (get ev :frame)
        visited @{}]
    (put ev :stopped false)
    (var cur target)
    (var top-nid nil)
    (var depth 0)
    (while (and cur (< depth 256) (not (get ev :stopped)))
      (set depth (+ depth 1))
      (set top-nid cur)
      (put visited cur true)
      (when-let [ev-map (get node-handlers cur)]
        (run-handler-bucket! (get ev-map ev-type) cur ev ev-type))
      (set cur (native/ui/node/parent cur)))
    (when (and (not (get ev :stopped)) fid top-nid)
      (when-let [rnode (find-region-root-for-node fid top-nid)]
        (unless (get visited rnode)
          (when-let [ev-map (get node-handlers rnode)]
            (run-handler-bucket! (get ev-map ev-type) rnode ev ev-type)))))
    (when (and (not (get ev :stopped)) fid)
      (when-let [ev-map (get frame-handlers fid)]
        (run-handler-bucket! (get ev-map ev-type) fid ev ev-type)))
    (when (not (get ev :stopped))
      (run-handler-bucket! (get global-handlers ev-type) :global ev ev-type))
    (not (get ev :stopped))))

(defn ui/frame/node
  "Return the built-in NodeId named NAME on frame FID, or nil."
  [fid name]
  (when (and fid name)
    (native/ui/frame/node fid name)))

(defn ui/node/destroy!
  "Recursively and idempotently destroy retained node NODE."
  [node]
  (if (nil? node)
    false
    (do
      (when-let [owner (get node-owners node)]
        (put node-owners node nil)
        (scope/unregister owner node))
      (let [res (native/ui/node/destroy! node)]
        (cleanup-dead-node-handlers!)
        res))))

(defn ui/node/new
  "Create a retained UI node of KIND (`:box`, `:label`, `:spacer`, `:entry`, `:button`, `:scroll`, `:split`, `:flow`, `:image`, or `:native` with `:view`) with optional PROPS."
  [kind &opt props]
  (def p (or props @{}))
  (if (and (= (keyword kind) :native) (number? (get p :view)))
    (let [vid (get p :view)
          rest-props (table/clone p)]
      (put rest-props :view nil)
      (put rest-props :frame nil)
      (put rest-props :owner nil)
      (when (not (empty? rest-props))
        (native/ui/node/set! vid rest-props))
      vid)
    (do
      (def fid (or (get p :frame) (frame/window/current)))
      (when (nil? fid) (error "ui/node/new: no active frame"))
      (def owner (or (get p :owner) (if (scope/alive? fid) fid :global)))
      (def nid (native/ui/node/create fid (keyword kind) p (string owner)))
      (put node-owners nid owner)
      (scope/register owner :ui-node nid ui/node/destroy!)
      nid)))

(defn ui/node/alive?
  "Return true when retained node NODE is alive."
  [node]
  (if (nil? node) false (native/ui/node/alive? node)))

(defn ui/node/append!
  "Append CHILD node to container PARENT."
  [parent child]
  (native/ui/node/append! parent child))

(defn ui/node/insert!
  "Insert CHILD node into container PARENT at INDEX."
  [parent child index]
  (native/ui/node/insert! parent child index))

(defn ui/node/remove!
  "Detach CHILD from its parent or region while keeping it alive."
  [child]
  (native/ui/node/remove! child))

(defn ui/node/set!
  "Update properties on NODE from PROPS table/struct."
  [node props]
  (native/ui/node/set! node props))

(defn ui/node/get
  "Read property KEY from NODE."
  [node key]
  (native/ui/node/get node key))

(defn ui/node/rect
  "Return last allocated @{:x :y :w :h} for NODE, or nil if not alive."
  [node]
  (native/ui/node/rect node))

(defn ui/node/place
  "Attach or update float PLACEMENT data on NODE."
  [node placement]
  (native/ui/node/place node placement))

(defn ui/region/set
  "Replace the ordered node list in REGION (`:top` `:bottom` `:left` `:right` `:center` `:float`) of frame FID."
  [fid region nodes]
  (native/ui/region/set fid (keyword region) nodes))

(defn ui/region/get
  "Return the ordered array of NodeIds currently in REGION of frame FID."
  [fid region]
  (native/ui/region/get fid (keyword region)))

(def- float-close-callbacks @{})

(defn ui/node/focus!
  "Move keyboard focus to retained NODE within its frame."
  [node]
  (if (nil? node)
    false
    (native/ui/node/focus! node)))

(defn ui/node/focused
  "Return the currently focused retained NodeId on frame FID (or current frame), or nil."
  [&opt fid]
  (when-let [f (or fid (frame/window/current))]
    (native/ui/frame/focused-node f)))

(defn ui/float/modal
  "Return the active modal float NodeId on frame FID (or current frame), or nil."
  [&opt fid]
  (when-let [f (or fid (frame/window/current))]
    (native/ui/frame/modal-node f)))

(defn ui/float/open
  "Show NODE as a float in frame FID using PLACEMENT."
  [fid node placement]
  (when-let [cb (get placement :on-close)]
    (put float-close-callbacks node cb))
  (unless (get placement :on-close)
    (put float-close-callbacks node nil))
  (native/ui/float/open fid node placement))

(defn ui/float/close
  "Close float NODE (hiding built-in floats or detaching user floats)."
  [node]
  (let [res (native/ui/float/close node)]
    (when-let [cb (get float-close-callbacks node)]
      (put float-close-callbacks node nil)
      (when (function? cb)
        (errors/guard {:phase :ui-float-on-close :node node} cb node)))
    res))

# ---------- overlay presets & placement resolver ----------

(defn ui/overlay/preset-compact
  "Placement preset for standard top-centered overlay pickers."
  [&opt base-width]
  (def bw (or base-width 640))
  @{:anchor :top
    :offset [0 30]
    :width (max 600 bw)
    :margin 12
    :z 300
    :pointer-events :auto
    :modal true})

(defn ui/overlay/preset-wide
  "Placement preset for wide top-centered overlays (eval, TOC, recents)."
  [&opt base-width]
  (def bw (or base-width 640))
  @{:anchor :top
    :offset [0 30]
    :width (max 760 (+ bw 120))
    :margin 12
    :z 300
    :pointer-events :auto
    :modal true})

(defn ui/overlay/preset-search
  "Placement preset for bottom-anchored search overlay."
  [&opt base-width]
  (def bw (or base-width 640))
  @{:anchor :bottom
    :offset [0 -40]
    :width (max 760 (+ bw 120))
    :margin 12
    :z 300
    :pointer-events :auto
    :modal true})

(defn ui/overlay/preset-which-key
  "Placement preset for bottom-anchored which-key grid."
  [&opt _base-width]
  @{:anchor :bottom
    :offset [0 -40]
    :width 620
    :margin 12
    :z 300
    :pointer-events :auto
    :modal false})

(defn ui/overlay/preset-text-prompt
  "Placement preset for compact password/text input prompts."
  [&opt base-width]
  (def bw (or base-width 640))
  @{:anchor :top
    :offset [0 72]
    :width (max 460 (- bw 120))
    :margin 12
    :z 300
    :pointer-events :auto
    :modal true})

(defn ui/overlay/placement
  "Resolve the float placement table for `overlay/session/open` OPTS."
  [opts &opt default-width]
  (if-let [explicit (get opts :placement)]
    (if (or (table? explicit) (struct? explicit))
      explicit
      (ui/overlay/preset-compact default-width))
    (let [bw (or default-width 640)
          mode (keyword (or (get opts :mode) :picker))
          raw-items (get opts :items)
          empty-items? (or (nil? raw-items)
                           (and (indexed? raw-items) (= (length raw-items) 0)))
          text-prompt? (or (= mode :password)
                           (and (or (= mode :picker) (= mode :prompt))
                                (not (function? raw-items))
                                empty-items?))
          preset (keyword (or (get opts :preset)
                              (if (or (= mode :search) (= mode :eval)) :wide :compact)))
          base-w (if (or (= preset :wide) (= mode :eval))
                   (max 760 (+ bw 120))
                   (max 600 bw))
          panel-w (if (number? (get opts :width))
                    (min 1280 (max 460 (math/round (get opts :width))))
                    base-w)]
      (cond
        (= mode :key-hints)
        (ui/overlay/preset-which-key bw)

        (= mode :search)
        (let [p (ui/overlay/preset-search bw)]
          (put p :width panel-w)
          p)

        text-prompt?
        (ui/overlay/preset-text-prompt bw)

        (or (= preset :wide) (= mode :eval))
        (let [p (ui/overlay/preset-wide bw)]
          (put p :width panel-w)
          p)

        :else
        (let [p (ui/overlay/preset-compact bw)]
          (put p :width panel-w)
          p)))))

(defn ui/init-frame-floats
  "Attach default generic placement rules to frame FID's built-in float nodes."
  [fid]
  (when-let [bottom-nid (ui/frame/node fid :bottom-region)
             audio-nid (ui/frame/node fid :audio-bar)]
    (ui/node/place audio-nid
      @{:anchor @{:node bottom-nid :edge :top :align :center}
        :offset [0 -52]
        :min-width 420
        :max-width 960
        :min-height 40
        :margin 12
        :z 100
        :pointer-events :auto
        :modal false}))
  (when-let [comp-nid (ui/frame/node fid :completion)]
    (ui/node/place comp-nid
      @{:anchor :point
        :edge :top
        :align :start
        :offset [0 -6]
        :fallback-x 36
        :fallback-y-from-bottom 4
        :min-width 260
        :max-width 620
        :extra-width 16
        :min-height 32
        :max-height 220
        :margin [12 16]
        :z 200
        :pointer-events :auto
        :modal false})
    (when-let [doc-nid (ui/frame/node fid :completion-doc)]
      (ui/node/place doc-nid
        @{:anchor @{:node comp-nid :edge :right :align :start}
          :flip true
          :offset [6 0]
          :min-width 260
          :max-width 720
          :extra-width 16
          :min-height 40
          :max-height 280
          :margin [12 16]
          :z 210
          :pointer-events :auto
          :modal false})))
  (when-let [ov-nid (ui/frame/node fid :overlay)]
    (ui/node/place ov-nid (ui/overlay/preset-compact)))
  (when-let [toast-nid (ui/frame/node fid :toast)]
    (ui/node/place toast-nid
      @{:anchor :top-right
        :offset [0 52]
        :margin [16 12]
        :z 400
        :pointer-events :none
        :modal false})))

# Interactive proof surfaces: context menu, topbar action button & scrollable flow panel.
(def- frame-popups @{})
(def- frame-chrome-nodes @{})

(defn- ensure-popup-slot [fid]
  (or (get frame-popups fid)
      (let [slot @{:menu nil :quick nil}]
        (put frame-popups fid slot)
        slot)))

(defn ui/context-menu/close
  "Close the retained context-menu float on frame FID if open."
  [fid]
  (when-let [slot (get frame-popups fid)
             nid (get slot :menu)]
    (put slot :menu nil)
    (when (ui/node/alive? nid)
      (ui/float/close nid)
      (ui/node/destroy! nid))
    true))

(defn ui/context-menu/open?
  "Return true if a retained context menu is currently open on frame FID."
  [fid]
  (if-let [slot (get frame-popups fid)
           nid (get slot :menu)]
    (ui/node/alive? nid)
    false))

(defn ui/quick-panel/close
  "Close the topbar quick-actions flow panel on frame FID if open."
  [fid]
  (when-let [slot (get frame-popups fid)
             qp (get slot :quick)]
    (put slot :quick nil)
    (when-let [root (get qp :root)]
      (when (ui/node/alive? root)
        (ui/float/close root)
        (ui/node/destroy! root)))
    true))

(defn ui/context-menu/open
  "Open a floating context menu at root coords (X, Y) on frame FID with ITEMS."
  [fid x y items]
  (unless (number? fid) (break nil))
  (ui/context-menu/close fid)
  (ui/quick-panel/close fid)
  (let [root (ui/node/new :box @{:frame fid
                                 :orientation :vertical
                                 :spacing 2
                                 :css-class "lr-ui-menu"})
        slot (ensure-popup-slot fid)]
    (each item items
      (let [lbl (or (get item :label) "")
            act (get item :action)
            btn (ui/node/new :button @{:frame fid
                                       :text lbl
                                       :halign :fill
                                       :focusable false
                                       :css-class "lr-ui-menu-btn"})]
        (ui/node/on btn :click
          (fn [_ev]
            (ui/context-menu/close fid)
            (when (function? act)
              (errors/guard {:phase :ui-context-menu :label lbl} act))))
        (ui/node/append! root btn)))
    (put slot :menu root)
    (ui/float/open fid root
      @{:anchor :point
        :x (or x 16)
        :y (or y 16)
        :edge :bottom
        :align :start
        :flip true
        :margin 8
        :min-width 190
        :z 160
        :pointer-events :auto
        :modal false})
    root))

(def- quick-panel-actions
  @[@{:label "Command Prompt" :cmd "command-prompt"}
    @{:label "Switch Buffer" :cmd "completion/open-unified-switcher"}
    @{:label "Open File" :cmd "file/picker"}
    @{:label "Library" :cmd "library/open"}
    @{:label "Recents" :cmd "completion/open-recents"}
    @{:label "Bookmarks" :cmd "completion/open-bookmarks"}
    @{:label "Search Doc" :cmd "completion/open-search"}
    @{:label "REPL Popup" :cmd "repl/popup"}
    @{:label "Logs" :cmd "log/open"}
    @{:label "Keybindings" :cmd "help/bindings"}
    @{:label "Select Theme" :cmd "theme/select"}
    @{:label "Zen Mode" :cmd "ui/toggle-zen"}
    @{:label "Split Vertical" :cmd "pane/split-vertical"}
    @{:label "Split Horizontal" :cmd "pane/split-horizontal"}
    @{:label "Reload Config" :cmd "config/reload"}])

(defn ui/quick-panel/open?
  "Return true if the topbar quick-actions flow panel is open on frame FID."
  [fid]
  (if-let [slot (get frame-popups fid)
           qp (get slot :quick)
           root (get qp :root)]
    (ui/node/alive? root)
    false))

(defn ui/quick-panel/nodes
  "Return the active quick-panel handles @{:root :scroll :flow} on frame FID, or nil."
  [fid]
  (when-let [slot (get frame-popups fid)
             qp (get slot :quick)
             root (get qp :root)]
    (when (ui/node/alive? root) qp)))

(defn ui/quick-panel/open
  "Open the scrollable :flow quick-actions panel anchored to frame FID's topbar button."
  [fid]
  (unless (number? fid) (break nil))
  (ui/context-menu/close fid)
  (ui/quick-panel/close fid)
  (let [root (ui/node/new :box @{:frame fid
                                 :orientation :vertical
                                 :spacing 6
                                 :css-class "lr-ui-flow-panel"})
        hdr (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 6})
        title (ui/node/new :label @{:frame fid :text "QUICK ACTIONS" :css-class "lr-ui-flow-header"})
        sp (ui/node/new :spacer @{:frame fid})
        close-btn (ui/node/new :button @{:frame fid
                                         :text "×"
                                         :tooltip "Close Quick Actions"
                                         :focusable false
                                         :css-class "lr-topbar-btn"})
        scroll (ui/node/new :scroll @{:frame fid
                                      :hexpand true
                                      :vexpand true
                                      :hpolicy :never
                                      :vpolicy :automatic
                                      :propagate-natural-width true
                                      :propagate-natural-height true
                                      :min-content-height 140
                                      :max-content-height 210
                                      :css-class "lr-ui-flow-scroll"})
        flow (ui/node/new :flow @{:frame fid
                                  :min-children-per-line 2
                                  :max-children-per-line 2
                                  :row-spacing 6
                                  :column-spacing 6
                                  :homogeneous true
                                  :selection :none
                                  :css-class "lr-ui-flow-box"})
        slot (ensure-popup-slot fid)
        topbar-btn (get-in frame-chrome-nodes [fid :topbar-btn])]
    (ui/node/append! hdr title)
    (ui/node/append! hdr sp)
    (ui/node/append! hdr close-btn)
    (ui/node/on close-btn :click (fn [_ev] (ui/quick-panel/close fid)))
    (ui/node/append! root hdr)
    (each item quick-panel-actions
      (let [cmd (item :cmd)
            btn (ui/node/new :button @{:frame fid
                                       :text (item :label)
                                       :tooltip cmd
                                       :focusable false
                                       :css-class "lr-ui-flow-btn"})]
        (ui/node/on btn :click
          (fn [_ev]
            (ui/quick-panel/close fid)
            (frame/window/focus fid)
            (commands/invoke cmd @[] {:interactive true})))
        (ui/node/append! flow btn)))
    (ui/node/append! scroll flow)
    (ui/node/append! root scroll)
    (put slot :quick @{:root root :scroll scroll :flow flow})
    (ui/node/on scroll :key
      (fn [ev]
        (case (get ev :key)
          "j" (let [y (or (ui/node/get scroll :scroll-y) 0)]
                (ui/node/set! scroll {:scroll-y (+ y 48)})
                true)
          "k" (let [y (or (ui/node/get scroll :scroll-y) 0)]
                (ui/node/set! scroll {:scroll-y (max 0 (- y 48))})
                true)
          "ESC" (do (ui/quick-panel/close fid) true)
          false)))
    (let [hdr-node (ui/frame/node fid :header)
          btn-rect (when (and topbar-btn (ui/node/alive? topbar-btn))
                     (ui/node/rect topbar-btn))
          anchor-btn? (and hdr-node
                           (ui/node/get hdr-node :visible)
                           btn-rect
                           (> (get btn-rect :w 0) 0)
                           (> (get btn-rect :h 0) 0))
          placement (if anchor-btn?
                      @{:anchor @{:node topbar-btn :edge :bottom}
                        :align :end
                        :offset [0 6]
                        :width 310
                        :max-height 260
                        :margin 10
                        :flip true
                        :z 150
                        :pointer-events :auto
                        :modal false}
                      @{:anchor :top-right
                        :offset [-10 12]
                        :width 310
                        :max-height 260
                        :margin 10
                        :z 150
                        :pointer-events :auto
                        :modal false})]
      (ui/float/open fid root placement))
    (ui/node/focus! scroll)
    root))

(defn ui/quick-panel/toggle
  "Toggle the topbar quick-actions flow panel on frame FID."
  [fid]
  (if (ui/quick-panel/open? fid)
    (do (ui/quick-panel/close fid) false)
    (do (ui/quick-panel/open fid) true)))

(defn- modeline-in-top-region? [fid]
  (let [ml-nid (ui/frame/node fid :modeline)]
    (if (and ml-nid (some |(= $ ml-nid) (ui/region/get fid :top))) true false)))

(defn- toggle-modeline-region! [fid]
  (let [hdr-nid (ui/frame/node fid :header)
        ml-nid (ui/frame/node fid :modeline)]
    (when (and hdr-nid ml-nid)
      (if (modeline-in-top-region? fid)
        (ui/region/set fid :bottom @[ml-nid])
        (ui/region/set fid :top @[hdr-nid ml-nid])))))

(defn ui/init-frame-interactive
  "Attach U1a interactive node proof surfaces to existing frame FID (idempotent)."
  [fid]
  (when (and (number? fid) (nil? (get frame-chrome-nodes fid)))
    (let [ml-right (ui/frame/node fid :modeline-right)
          ml-box (ui/frame/node fid :modeline)
          topbar (ui/frame/node fid :topbar)
          state @{:fid fid}]
      (when (and ml-right (ui/node/alive? ml-right))
        (ui/node/on ml-right :click
          (fn [_ev]
            (ui/context-menu/close fid)
            (ui/quick-panel/close fid)
            (frame/window/focus fid)
            (commands/invoke "command-prompt" @[] {:interactive true}))))
      (when (and ml-box (ui/node/alive? ml-box))
        (ui/node/on ml-box :context-menu
          (fn [ev]
            (let [rx (or (get ev :root-x) 40)
                  ry (or (get ev :root-y) 40)
                  move-label (if (modeline-in-top-region? fid)
                               "Move Modeline to Bottom"
                               "Move Modeline to Top")
                  items @[@{:label move-label
                            :action (fn [] (toggle-modeline-region! fid))}
                          @{:label "Quick Actions"
                            :action (fn [] (ui/quick-panel/open fid))}
                          @{:label "Command Prompt (M-x)"
                            :action (fn []
                                      (frame/window/focus fid)
                                      (commands/invoke "command-prompt" @[] {:interactive true}))}
                          @{:label "Switch Buffer"
                            :action (fn []
                                      (frame/window/focus fid)
                                      (commands/invoke "completion/open-unified-switcher" @[] {:interactive true}))}]]
              (ui/context-menu/open fid rx ry items)))))
      (when (and topbar (ui/node/alive? topbar))
        (let [btn (ui/node/new :button @{:frame fid
                                         :text "⋮"
                                         :tooltip "Quick Actions"
                                         :focusable false
                                         :css-class "lr-topbar-btn"})]
          (ui/node/append! topbar btn)
          (ui/node/on btn :click
            (fn [_ev]
              (ui/quick-panel/toggle fid)))
          (put state :topbar-btn btn)))
      (put frame-chrome-nodes fid state)
      state)))

(defn ui/frame/chrome-nodes
  "Return interactive chrome handles (e.g. :topbar-btn) for frame FID."
  [fid]
  (get frame-chrome-nodes fid))

# ---------- Focused-node key routing (single router via input/handle) ----------

(defn- printable-key? [k]
  (or (= k "SPC")
      (and (string? k) (= (length k) 1) (>= (k 0) 32))))

(defn- entry-edit-key? [k]
  (or (= k "BS") (= k "DEL") (= k "RET")
      (= k "Left") (= k "Right") (= k "Home") (= k "End")))

(defn- editable-entry-node? [nid]
  (and (number? nid)
       (ui/node/alive? nid)
       (= (ui/node/get nid :kind) :entry)
       (not (false? (ui/node/get nid :editable)))))

(defn- normalize-node-key-result [val ev]
  (cond
    (or (true? val) (= val :consumed))
    (input/result true)

    (or (table? val) (struct? val))
    (cond
      (string? (get val :insert))
      (input/result true (get val :insert) false)

      (get val :command)
      (do
        (commands/invoke (string (get val :command)) (or (get val :args) @[]) {:interactive true})
        (input/result true))

      (or (has-key? val :consumed) (has-key? val :forward))
      (input/result (get val :consumed) (get val :insert) (get val :forward))

      :else
      (input/result true))

    (or (false? val) (nil? val))
    (when (get ev :stopped) (input/result true))

    :else
    (input/result true)))

(defn ui/node/dispatch-key
  "Dispatch a single normalized key CTX against modal/focused retained nodes.
   Returns an input/result table to consume/insert/forward, or nil to bubble to
   frame/mode/global keymaps."
  [ctx]
  (let [k (or (get ctx :key) "")
        fid (get ctx :frame)
        modal-id (get ctx :modal)
        raw-path (get ctx :node-path)
        node-id (get ctx :node)
        path (cond
               (and (indexed? raw-path) (not (empty? raw-path)))
               (filter number? raw-path)
               (number? node-id) @[node-id]
               (number? modal-id) @[modal-id]
               @[])
        eff-path (if (and modal-id (nil? (find |(= $ modal-id) path)))
                   @[modal-id]
                   path)]
    (when (empty? eff-path)
      (if modal-id
        (do
          (when (= k "ESC") (ui/float/close modal-id))
          (break (input/result true)))
        (break nil)))
    (let [target (first eff-path)
          ev @{:type :key
               :key k
               :node target
               :target target
               :current target
               :current-target target
               :node-path (tuple ;eff-path)
               :frame fid
               :modal modal-id
               :mods (or (get ctx :mods) @{:ctrl false :shift false :alt false :super false})
               :phase :press
               :stopped false}]
      (var handled nil)
      (each cur eff-path
        (when-let [ev-map (get node-handlers cur)
                   hids (get ev-map :key)]
          (put ev :current cur)
          (put ev :current-target cur)
          (each hid (array ;hids)
            (when-let [entry (get handler-entries hid)]
              (let [res (errors/guard {:phase :ui-key :key k :target cur} (entry :fn) ev)]
                (when (res :ok)
                  (when-let [norm (normalize-node-key-result (res :value) ev)]
                    (set handled norm)
                    (break)))))
            (when (or handled (get ev :stopped)) (break)))
          (when (and (nil? handled) (get ev :stopped))
            (set handled (input/result true))))
        (when (nil? handled)
          (when-let [km (ui/node/get cur :keymap)
                     act (keymap/resolve-in km [k])]
            (cond
              (or (function? act) (cfunction? act))
              (let [res (errors/guard {:phase :ui-node-keymap :key k :target cur} act ev)]
                (when (res :ok)
                  (set handled (or (normalize-node-key-result (res :value) ev)
                                   (input/result true)))))

              (or (string? act) (keyword? act) (symbol? act))
              (do
                (commands/invoke (string act) @[] {:interactive true})
                (set handled (input/result true))))))
        (when (or handled (and modal-id (= cur modal-id))) (break)))
      (or handled
          (if modal-id
            (cond
              (= k "ESC")
              (do (ui/float/close modal-id) (input/result true))

              (editable-entry-node? target)
              (cond
                (printable-key? k) (input/result true (if (= k "SPC") " " k) false)
                (entry-edit-key? k) (input/result false nil true)
                (input/result true))

              (input/result true))
            (when (editable-entry-node? target)
              (cond
                (printable-key? k) (input/result true (if (= k "SPC") " " k) false)
                (entry-edit-key? k) (input/result false nil true)
                nil)))))))

(input/set-node-key-dispatch ui/node/dispatch-key)

# ---------- Proof surface: modal picker debug float ----------

(def- default-modal-picker-items
  @[@{:id :alpha :label "Alpha"}
    @{:id :beta :label "Beta"}
    @{:id :gamma :label "Gamma"}
    @{:id :delta :label "Delta"}
    @{:id :epsilon :label "Epsilon"}
    @{:id :zeta :label "Zeta"}])

(defn ui/modal-picker/open?
  "Return true if the U1b modal picker proof float is open on frame FID."
  [fid]
  (if-let [slot (get frame-popups fid)
           mp (get slot :modal-picker)
           root (get mp :root)]
    (ui/node/alive? root)
    false))

(defn ui/modal-picker/state
  "Return the active modal picker state table on frame FID, or nil."
  [fid]
  (when-let [slot (get frame-popups fid)
             mp (get slot :modal-picker)
             root (get mp :root)]
    (when (ui/node/alive? root) mp)))

(defn ui/modal-picker/close
  "Close the modal picker proof float on frame FID if open."
  [fid]
  (when-let [slot (get frame-popups fid)
             mp (get slot :modal-picker)]
    (put slot :modal-picker nil)
    (when-let [root (get mp :root)]
      (put float-close-callbacks root nil)
      (when (ui/node/alive? root)
        (ui/float/close root)
        (ui/node/destroy! root)))
    true))

(defn ui/modal-picker/open
  "Open a modal picker proof float on frame FID (`:modal true`)."
  [fid &opt opts]
  (unless (number? fid) (break nil))
  (ui/context-menu/close fid)
  (ui/quick-panel/close fid)
  (ui/modal-picker/close fid)
  (let [o (or opts @{})
        raw-items (or (get o :items) default-modal-picker-items)
        items (map (fn [it]
                     (if (string? it)
                       @{:id it :label it}
                       @{:id (or (get it :id) (get it :label)) :label (string (or (get it :label) (get it :id) ""))}))
                   raw-items)
        on-select (get o :on-select)
        root (ui/node/new :box @{:frame fid :orientation :vertical :spacing 6 :css-class "lr-ui-flow-panel"})
        hdr (ui/node/new :label @{:frame fid :text (or (get o :title) "MODAL PICKER") :css-class "lr-ui-flow-header"})
        entry (ui/node/new :entry @{:frame fid
                                    :placeholder "Filter (C-n/C-p move, C-u clear, RET select, ESC close)..."
                                    :css-class "lr-overlay-entry-no-counter"})
        scroll (ui/node/new :scroll @{:frame fid
                                      :hexpand true
                                      :vexpand true
                                      :hpolicy :never
                                      :vpolicy :automatic
                                      :propagate-natural-width true
                                      :propagate-natural-height true
                                      :min-content-height 120
                                      :max-content-height 210
                                      :css-class "lr-ui-flow-scroll"})
        flow (ui/node/new :flow @{:frame fid
                                  :min-children-per-line 1
                                  :max-children-per-line 1
                                  :row-spacing 4
                                  :homogeneous false
                                  :selection :none
                                  :css-class "lr-ui-flow-box"})
        status (ui/node/new :label @{:frame fid :text "" :halign :start :css-class "lr-ui-modal-status"})
        rows @[]
        state @{:root root :entry entry :scroll scroll :flow flow :status status
                :items items :filtered @[] :selected 0 :chosen nil}
        slot (ensure-popup-slot fid)]
    (defn- sync-status! []
      (let [vis (state :filtered)
            cnt (length vis)
            idx (state :selected)
            cur-lbl (if (and (>= idx 0) (< idx cnt)) (get-in vis [idx :item :label] "") "none")
            q (or (ui/node/get entry :text) "")]
        (ui/node/set! status {:text (string (if (> cnt 0) (+ idx 1) 0) "/" cnt " · " cur-lbl
                                            (if (empty? q) "" (string " · filter=" q)))})))
    (defn- apply-selection! [new-idx]
      (let [vis (state :filtered)
            cnt (length vis)]
        (if (= cnt 0)
          (put state :selected -1)
          (put state :selected (mod (max 0 new-idx) cnt)))
        (for i 0 (length rows)
          (ui/node/set! ((rows i) :btn) {:css-class "lr-ui-flow-btn"}))
        (when (and (>= (state :selected) 0) (< (state :selected) cnt))
          (ui/node/set! ((vis (state :selected)) :btn) {:css-class "lr-ui-flow-btn-selected"}))
        (sync-status!)))
    (defn- refresh-filter! [q]
      (let [ql (string/ascii-lower (or q ""))
            kept @[]]
        (each row rows
          (let [match? (or (empty? ql)
                           (not (nil? (string/find ql (string/ascii-lower (get-in row [:item :label]))))))]
            (ui/node/set! (row :btn) {:visible match?})
            (when match? (array/push kept row))))
        (put state :filtered kept)
        (apply-selection! 0)))
    (defn- confirm-current! []
      (let [vis (state :filtered)
            idx (state :selected)
            sel (when (and (>= idx 0) (< idx (length vis))) ((vis idx) :item))]
        (put state :chosen sel)
        (ui/modal-picker/close fid)
        (when (and sel (function? on-select))
          (errors/guard {:phase :ui-modal-select} on-select sel))
        sel))
    (each it items
      (let [btn (ui/node/new :button @{:frame fid
                                       :text (it :label)
                                       :focusable false
                                       :halign :fill
                                       :css-class "lr-ui-flow-btn"})
            row @{:item it :btn btn}]
        (ui/node/on btn :click
          (fn [_ev]
            (ui/modal-picker/close fid)
            (when (function? on-select)
              (errors/guard {:phase :ui-modal-select} on-select it))))
        (ui/node/append! flow btn)
        (array/push rows row)))
    (ui/node/on entry :change (fn [ev] (refresh-filter! (or (get ev :text) (ui/node/get entry :text)))))
    (ui/node/on root :key
      (fn [ev]
        (case (get ev :key)
          "C-n" (do (apply-selection! (+ (state :selected) 1)) true)
          "C-p" (let [cnt (length (state :filtered))]
                  (apply-selection! (if (> cnt 0) (mod (+ (state :selected) (- cnt 1)) cnt) 0))
                  true)
          "C-u" (do (ui/node/set! entry {:text ""}) (refresh-filter! "") true)
          "RET" (do (confirm-current!) true)
          false)))
    (ui/node/append! scroll flow)
    (ui/node/append! root hdr)
    (ui/node/append! root entry)
    (ui/node/append! root scroll)
    (ui/node/append! root status)
    (refresh-filter! "")
    (put slot :modal-picker state)
    (ui/float/open fid root
      @{:anchor :top
        :offset [0 64]
        :width 420
        :max-height 320
        :margin 12
        :z 260
        :pointer-events :auto
        :modal true
        :on-close (fn [_nid]
                    (when-let [s (get frame-popups fid)
                               cur (get s :modal-picker)]
                      (when (= (cur :root) root)
                        (put s :modal-picker nil)))
                    (when (ui/node/alive? root)
                      (ui/node/destroy! root)))})
    root))

(defcmd ui/debug-modal-picker "Open U1b modal picker debug float" []
  (when-let [fid (frame/window/current)]
    (ui/modal-picker/open fid)))

(hook/add :on-frame-new :ui-nodes-init-floats
  (fn [fid]
    (when (number? fid)
      (ui/init-frame-floats fid)
      (ui/init-frame-interactive fid)))
  {:priority 10})

(hook/add :on-key-raw :ui-nodes-dismiss-floats
  (fn [fid key]
    (when (and (number? fid) (or (= key "ESC") (= key "C-g")))
      (ui/context-menu/close fid)
      (let [qp (ui/quick-panel/nodes fid)
            foc (ui/node/focused fid)
            qp-foc? (and qp foc (or (= foc (qp :scroll)) (= foc (qp :root)) (= foc (qp :flow))))]
        (unless (and (= key "ESC") qp-foc?)
          (ui/quick-panel/close fid)))))
  {:priority 20})

(hook/add :on-buf-switch :ui-nodes-dismiss-floats-buf
  (fn [_bid]
    (when-let [fid (frame/window/current)]
      (ui/context-menu/close fid)
      (ui/quick-panel/close fid)))
  {:priority 20})

(hook/add :on-frame-close :ui-nodes-cleanup-events
  (fn [fid]
    (ui/context-menu/close fid)
    (ui/quick-panel/close fid)
    (ui/modal-picker/close fid)
    (put frame-popups fid nil)
    (put frame-chrome-nodes fid nil)
    (each nid (keys float-close-callbacks)
      (unless (native/ui/node/alive? nid)
        (put float-close-callbacks nid nil)))
    (when-let [ev-map (get frame-handlers fid)]
      (each hids (values ev-map)
        (each hid hids
          (put handler-entries hid nil)))
      (put frame-handlers fid nil))
    (cleanup-dead-node-handlers!))
  {:priority 85})

(each fid (frame/window/list)
  (ui/init-frame-floats fid)
  (ui/init-frame-interactive fid))
