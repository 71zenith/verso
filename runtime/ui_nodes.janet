# runtime/ui_nodes.janet — Retained UI Nodes, Frame Regions & Float Placement

(import hooks :prefix "")
(import scope :prefix "")
(import errors :prefix "")
(import commands :prefix "")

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
  (when (= ev-type :key)
    (error (string who ": :key events use input/handle, not node events")))
  (unless (keyword? ev-type)
    (error (string who ": event-type must be a keyword"))))

(defn- sync-node-watch! [node]
  (when (native/ui/node/alive? node)
    (let [ev-map (get node-handlers node)
          active @[]]
      (when ev-map
        (eachp [ev-type hids] ev-map
          (when (and (array? hids) (not (empty? hids)))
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
  "Create a retained UI node of KIND (`:box`, `:label`, `:spacer`, `:entry`, `:button`, `:scroll`, `:split`, `:flow`, `:image`) with optional PROPS."
  [kind &opt props]
  (def p (or props @{}))
  (def fid (or (get p :frame) (frame/window/current)))
  (when (nil? fid) (error "ui/node/new: no active frame"))
  (def owner (or (get p :owner) (if (scope/alive? fid) fid :global)))
  (def nid (native/ui/node/create fid (keyword kind) p (string owner)))
  (put node-owners nid owner)
  (scope/register owner :ui-node nid ui/node/destroy!)
  nid)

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

(defn ui/float/open
  "Show NODE as a float in frame FID using PLACEMENT."
  [fid node placement]
  (native/ui/float/open fid node placement))

(defn ui/float/close
  "Close float NODE (hiding built-in floats or detaching user floats)."
  [node]
  (native/ui/float/close node))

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
      (ui/quick-panel/close fid)))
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
    (put frame-popups fid nil)
    (put frame-chrome-nodes fid nil)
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
