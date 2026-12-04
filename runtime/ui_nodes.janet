# runtime/ui_nodes.janet — Retained UI Nodes, Frame Regions & Float Placement

(import hooks :prefix "")
(import scope :prefix "")

# Ownership: tracks each user-created retained node's owning scope id.
(def- node-owners @{})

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
      (native/ui/node/destroy! node))))

(defn ui/node/new
  "Create a retained UI node of KIND (`:box`, `:label`, `:spacer`) with optional PROPS."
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

(hook/add :on-frame-new :ui-nodes-init-floats
  (fn [fid] (when (number? fid) (ui/init-frame-floats fid)))
  {:priority 10})

(each fid (frame/window/list)
  (ui/init-frame-floats fid))
