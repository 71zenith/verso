# runtime/ui/panes.janet — Unified :split / :native Node Pane Tree & Policy Shims

(import ui/nodes :prefix "")
(import ui/views :prefix "")
(import core/hooks :prefix "")
(import core/scope :prefix "")

(def- frame-undo-stacks @{})
(def- pane-owned-views @{})

(defn- node-kind [nid]
  (when (and (number? nid) (ui/node/alive? nid))
    (ui/node/get nid :kind)))

(defn- split-node? [nid]
  (= (node-kind nid) :split))

(defn- leaf-node? [nid]
  (and (number? nid)
       (ui/node/alive? nid)
       (not (split-node? nid))
       (number? (ui/node/get nid :pane-id))))

(defn- workspace-node [fid]
  (when (number? fid)
    (ui/frame/node fid :workspace)))

(defn- workspace-root [fid]
  (when-let [ws (workspace-node fid)
             kids (ui/node/children ws)]
    (when (not (empty? kids))
      (kids 0))))

(defn- pane-node [pid]
  (when (and (number? pid) (> pid 0))
    (native/ui/pane/node pid)))

(defn- pane-frame [nid]
  (when (and (number? nid) (ui/node/alive? nid))
    (ui/node/get nid :frame)))

(defn- leftmost-leaf [nid]
  (var cur nid)
  (var depth 0)
  (while (and cur (< depth 256) (split-node? cur))
    (let [kids (ui/node/children cur)]
      (set cur (when (not (empty? kids)) (kids 0))))
    (+= depth 1))
  (when (leaf-node? cur) cur))

(defn- collect-leaves [nid &opt out]
  (def acc (or out @[]))
  (when (and (number? nid) (ui/node/alive? nid))
    (if (split-node? nid)
      (each c (ui/node/children nid)
        (collect-leaves c acc))
      (when (leaf-node? nid)
        (array/push acc nid))))
  acc)

(defn- buf-alive? [bid]
  (and (number? bid)
       (> bid 0)
       (not (nil? (find |(= $ bid) (buf/lifecycle/list))))))

(defn- valid-or-fallback-buf [bid]
  (if (buf-alive? bid)
    bid
    (or (first (buf/lifecycle/list))
        (buf/lifecycle/create :text {:title "scratch"}))))

(defn- create-pane-view! [fid bid]
  (let [eff-bid (if (and (number? bid) (> bid 0)) bid 0)
        vid (ui/view/new @{:frame fid :buf eff-bid :pane 0})]
    (put pane-owned-views vid fid)
    vid))

(defn- destroy-pane-view-if-owned! [vid]
  (when (and (number? vid) (get pane-owned-views vid))
    (put pane-owned-views vid nil)
    (when (ui/view/alive? vid)
      (ui/view/destroy! vid))))

(defn- create-leaf-node! [fid pid bid]
  (let [vid (create-pane-view! fid bid)]
    (ui/node/new :native @{:frame fid :pane pid :view vid :expand true})))

(defn- undo-state [fid]
  (or (get frame-undo-stacks fid)
      (let [st @{:undo @[] :redo @[]}]
        (put frame-undo-stacks fid st)
        st)))

(defn- capture-snap [nid]
  (when (and (number? nid) (ui/node/alive? nid))
    (if (split-node? nid)
      (let [kids (ui/node/children nid)
            orient (or (ui/node/get nid :orientation) :horizontal)
            pos (or (ui/node/get nid :position) 300)
            ratio (or (ui/node/get nid :ratio) 0.5)]
        @{:leaf false
          :orientation orient
          :pos pos
          :ratio ratio
          :first (when (>= (length kids) 1) (capture-snap (kids 0)))
          :second (when (>= (length kids) 2) (capture-snap (kids 1)))})
      (let [pid (ui/node/get nid :pane-id)
            vid (ui/node/get nid :view)
            bid (or (when vid (ui/view/buffer vid)) 0)]
        @{:leaf true :pane-id pid :buf-id bid}))))

(defn- push-undo! [fid]
  (when-let [root (workspace-root fid)]
    (let [st (undo-state fid)
          undo (st :undo)]
      (array/push undo (capture-snap root))
      (when (> (length undo) 32)
        (array/remove undo 0))
      (array/clear (st :redo)))))

(defn- rebuild-from-snap [fid snap]
  (when snap
    (if (get snap :leaf)
      (create-leaf-node! fid (get snap :pane-id) (valid-or-fallback-buf (get snap :buf-id)))
      (let [sp (ui/node/new :split @{:frame fid
                                     :orientation (get snap :orientation :horizontal)
                                     :expand true
                                     :resizable true
                                     :wide-handle false})
            c1 (rebuild-from-snap fid (get snap :first))
            c2 (rebuild-from-snap fid (get snap :second))]
        (when c1 (ui/node/insert! sp c1 0))
        (when c2 (ui/node/insert! sp c2 1))
        (when-let [r (get snap :ratio)]
          (ui/node/set! sp @{:ratio r}))
        (when-let [p (get snap :pos)]
          (ui/node/set! sp @{:position p}))
        sp))))

(defn- apply-snap! [fid snap]
  (let [ws (workspace-node fid)]
    (when (and ws snap)
      (let [old-root (workspace-root fid)
            old-leaves (if old-root (collect-leaves old-root) @[])
            old-pids (map |(ui/node/get $ :pane-id) old-leaves)
            old-vids (keep |(ui/node/get $ :view) old-leaves)]
        (when old-root
          (ui/node/remove! old-root)
          (ui/node/destroy! old-root))
        (each vid old-vids
          (destroy-pane-view-if-owned! vid))
        (let [new-root (rebuild-from-snap fid snap)
              _ (when new-root (ui/node/append! ws new-root))
              new-leaves (if new-root (collect-leaves new-root) @[])
              new-pids (map |(ui/node/get $ :pane-id) new-leaves)
              focus-leaf (leftmost-leaf new-root)
              focus-pid (when focus-leaf (ui/node/get focus-leaf :pane-id))]
          (each op old-pids
            (when (and (number? op) (nil? (find |(= $ op) new-pids)))
              (native/ui/pane/clear-last-focused op)))
          (when focus-pid
            (native/ui/frame/set-focused-pane fid focus-pid))
          (hook/run :on-pane-layout fid)
          (native/ui/frame/redraw-panes fid true false)
          true)))))

(defn ui/panes/init-frame!
  "Initialize the root :native pane node inside frame FID's :workspace node."
  [fid pid bid]
  (when-let [ws (workspace-node fid)]
    (let [leaf (create-leaf-node! fid pid bid)]
      (ui/node/append! ws leaf)
      (native/ui/frame/set-focused-pane fid pid)
      leaf)))

(defn ui/panes/collect
  "Return ordered array of PaneIds belonging to frame FID's workspace node tree."
  [fid]
  (let [root (workspace-root fid)
        leaves (if root (collect-leaves root) @[])]
    (map |(ui/node/get $ :pane-id) leaves)))

(defn ui/panes/set-buffer!
  "Display buffer BID in pane PID by creating and attaching a new BufferView (optional FIRE-SWITCH?)."
  [pid bid &opt fire-switch?]
  (when-let [leaf (pane-node pid)
             fid (pane-frame leaf)]
    (let [old-vid (ui/node/get leaf :view)
          new-vid (create-pane-view! fid bid)]
      (ui/node/set! leaf @{:view new-vid})
      (destroy-pane-view-if-owned! old-vid)
      (when (= (frame/focus/pane fid) pid)
        (native/ui/frame/set-focused-pane fid pid))
      (when (and fire-switch? (number? bid) (> bid 0))
        (hook/run :on-buf-switch bid))
      true)))

(defn ui/panes/split!
  "Split pane PID along DIR (:horizontal|:vertical) with optional BUF-ID and FIRST-RATIO; returns new PaneId."
  [pid dir &opt new-buf-id first-ratio]
  (when-let [leaf (pane-node pid)
             fid (pane-frame leaf)
             parent (native/ui/node/parent leaf)]
    (let [horiz-split? (= (keyword dir) :horizontal)
          gtk-orient (if horiz-split? :vertical :horizontal)
          cur-vid (ui/node/get leaf :view)
          cur-bid (or (when cur-vid (ui/view/buffer cur-vid)) 0)
          target-bid (if (buf-alive? new-buf-id) new-buf-id cur-bid)
          ratio (max 0.1 (min 0.9 (or first-ratio 0.5)))
          rect (ui/node/rect leaf)
          cur-w (if rect (get rect :w 0) 0)
          cur-h (if rect (get rect :h 0) 0)
          extent0 (if horiz-split? cur-h cur-w)
          extent (if (> extent0 40)
                   extent0
                   (let [fs (or (native/ui/frame/size fid) @{})]
                     (if horiz-split? (get fs :h 0) (get fs :w 0))))
          _ (push-undo! fid)
          parent-kids (ui/node/children parent)
          slot (or (find-index |(= $ leaf) parent-kids) 0)
          new-pid (native/ui/id/next)
          new-leaf (create-leaf-node! fid new-pid target-bid)
          split (ui/node/new :split @{:frame fid
                                      :orientation gtk-orient
                                      :expand true
                                      :resizable true
                                      :wide-handle false})]
      (ui/node/remove! leaf)
      (ui/node/insert! split leaf 0)
      (ui/node/insert! split new-leaf 1)
      (ui/node/insert! parent split slot)
      (ui/node/set! split @{:ratio ratio})
      (when (> extent 40)
        (let [pos (max 80 (min (max 80 (- extent 80)) (math/round (* extent ratio))))]
          (ui/node/set! split @{:position pos})))
      (native/ui/frame/set-focused-pane fid new-pid)
      (hook/run :on-pane-new new-pid fid)
      (hook/run :on-pane-layout fid)
      (native/ui/frame/redraw-panes fid true false)
      new-pid)))

(defn ui/panes/close!
  "Close pane PID, collapsing its parent :split into the surviving sibling."
  [pid]
  (let [leaf (pane-node pid)
        parent (when leaf (native/ui/node/parent leaf))]
    (if (not (and leaf (split-node? parent)))
      false
      (let [fid (pane-frame leaf)
            kids (ui/node/children parent)]
        (if (< (length kids) 2)
          false
          (let [survivor (if (= (kids 0) leaf) (kids 1) (kids 0))
                grandparent (native/ui/node/parent parent)
                gp-kids (if grandparent (ui/node/children grandparent) @[])
                gp-slot (or (find-index |(= $ parent) gp-kids) 0)
                old-vid (ui/node/get leaf :view)
                was-focused? (= (frame/focus/pane fid) pid)]
            (push-undo! fid)
            (ui/node/remove! survivor)
            (ui/node/remove! leaf)
            (ui/node/remove! parent)
            (ui/node/insert! grandparent survivor gp-slot)
            (ui/node/destroy! leaf)
            (destroy-pane-view-if-owned! old-vid)
            (ui/node/destroy! parent)
            (native/ui/pane/clear-last-focused pid)
            (when was-focused?
              (let [remaining (ui/panes/collect fid)
                    fb-leaf (leftmost-leaf survivor)
                    structural (when fb-leaf (ui/node/get fb-leaf :pane-id))
                    fb-fn (try (sys/binding/get "pane/fallback") ([_ _] nil))
                    chosen (or (when (or (function? fb-fn) (cfunction? fb-fn))
                                 (let [res (try (fb-fn remaining) ([_ _] nil))]
                                   (when (and (number? res) (find |(= $ res) remaining))
                                     res)))
                               structural)]
                (when chosen
                  (native/ui/frame/set-focused-pane fid chosen))))
            (hook/run :on-pane-close pid)
            (hook/run :on-pane-layout fid)
            (native/ui/frame/redraw-panes fid true false)
            true))))))

(defn ui/panes/close-others!
  "Close all panes in the owning frame except KEEP-PID."
  [keep-pid]
  (let [keep-leaf (pane-node keep-pid)
        fid (when keep-leaf (pane-frame keep-leaf))
        ws (when fid (workspace-node fid))
        root (when fid (workspace-root fid))]
    (if (or (nil? keep-leaf) (nil? ws) (nil? root) (= root keep-leaf))
      false
      (let [before-leaves (collect-leaves root)
            before-pids (map |(ui/node/get $ :pane-id) before-leaves)
            doomed-vids @[]]
        (push-undo! fid)
        (each lf before-leaves
          (when (not= lf keep-leaf)
            (when-let [v (ui/node/get lf :view)]
              (array/push doomed-vids v))))
        (ui/node/remove! keep-leaf)
        (ui/node/remove! root)
        (ui/node/destroy! root)
        (each vid doomed-vids
          (destroy-pane-view-if-owned! vid))
        (ui/node/append! ws keep-leaf)
        (each old-pid before-pids
          (when (and (number? old-pid) (not= old-pid keep-pid))
            (native/ui/pane/clear-last-focused old-pid)
            (hook/run :on-pane-close old-pid)))
        (native/ui/frame/set-focused-pane fid keep-pid)
        (hook/run :on-pane-layout fid)
        (native/ui/frame/redraw-panes fid true false)
        true))))

(defn ui/panes/balance!
  "Reset split ratios in frame FID so panes share space evenly."
  [fid]
  (when-let [root (workspace-root fid)]
    (defn walk [nid]
      (when (split-node? nid)
        (let [r (ui/node/rect nid)
              orient (ui/node/get nid :orientation)
              dim (if r (if (= orient :horizontal) (get r :w 0) (get r :h 0)) 0)
              pos (math/floor (/ dim 2))]
          (ui/node/set! nid @{:ratio 0.5})
          (when (> pos 20)
            (ui/node/set! nid @{:position pos})))
        (each c (ui/node/children nid)
          (walk c))))
    (walk root)
    (hook/run :on-pane-layout fid)
    (native/ui/frame/redraw-panes fid false false)
    nil))

(defn ui/panes/resize!
  "Resize pane PID split boundary in direction DIR by DELTA-PX."
  [pid dir &opt delta-px]
  (let [target-pid (or pid (when-let [f (frame/window/current)] (frame/focus/pane f)))
        leaf (pane-node target-pid)
        fid (when leaf (pane-frame leaf))
        dstr (string (or dir :right))
        horiz? (not (nil? (find |(= $ dstr) ["wider" "narrower" "left" "right"])))
        vert? (not (nil? (find |(= $ dstr) ["taller" "shorter" "up" "down"])))]
    (if (or (nil? leaf) (not (or horiz? vert?)))
      false
      (let [want-orient (if horiz? :horizontal :vertical)
            step (max 16 (or delta-px 40))]
        (var cur leaf)
        (var anc-split nil)
        (var in-first? true)
        (var depth 0)
        (while (and cur (< depth 256) (nil? anc-split))
          (let [p (native/ui/node/parent cur)]
            (if (not (split-node? p))
              (set cur nil)
              (do
                (when (= (ui/node/get p :orientation) want-orient)
                  (let [pkids (ui/node/children p)]
                    (set anc-split p)
                    (set in-first? (or (empty? pkids) (= (pkids 0) cur)))))
                (set cur p))))
          (+= depth 1))
        (if (nil? anc-split)
          false
          (let [r (ui/node/rect anc-split)
                total0 (if r (if horiz? (get r :w 0) (get r :h 0)) 0)
                total (if (<= total0 160) 800 total0)
                cur-pos (or (ui/node/get anc-split :position) 0)
                signed-delta (cond
                               (or (= dstr "left") (= dstr "up")) (- step)
                               (or (= dstr "right") (= dstr "down")) step
                               (or (= dstr "wider") (= dstr "taller")) (if in-first? step (- step))
                               :else (if in-first? (- step) step))
                max-pos (max 80 (- total 80))
                next-pos (max 80 (min max-pos (+ cur-pos signed-delta)))]
            (if (= next-pos cur-pos)
              false
              (do
                (push-undo! fid)
                (ui/node/set! anc-split @{:position next-pos :ratio (/ next-pos total)})
                (hook/run :on-pane-layout fid)
                (native/ui/frame/redraw-panes fid true true)
                true))))))))

(defn- compute-pane-centers [fid root]
  (let [ws (workspace-node fid)
        ws-rect (when ws (ui/node/rect ws))
        leaves (collect-leaves root)
        centers @[]]
    (var all-allocated? (not (empty? leaves)))
    (each lf leaves
      (let [pid (ui/node/get lf :pane-id)
            r (ui/node/rect lf)]
        (if (or (nil? r) (<= (get r :w 0) 2) (<= (get r :h 0) 2))
          (do (set all-allocated? false) (break))
          (let [ox (if ws-rect (- (get r :x 0) (get ws-rect :x 0)) (get r :x 0))
                oy (if ws-rect (- (get r :y 0) (get ws-rect :y 0)) (get r :y 0))]
            (array/push centers @{:id pid
                                  :cx (+ ox (* 0.5 (get r :w 0)))
                                  :cy (+ oy (* 0.5 (get r :h 0)))})))))
    (unless all-allocated?
      (array/clear centers)
      (defn walk [nid x y w h]
        (when (and (number? nid) (ui/node/alive? nid))
          (if (split-node? nid)
            (let [kids (ui/node/children nid)
                  orient (or (ui/node/get nid :orientation) :horizontal)]
              (if (= orient :horizontal)
                (do
                  (when (>= (length kids) 1) (walk (kids 0) x y (* w 0.5) h))
                  (when (>= (length kids) 2) (walk (kids 1) (+ x (* w 0.5)) y (* w 0.5) h)))
                (do
                  (when (>= (length kids) 1) (walk (kids 0) x y w (* h 0.5)))
                  (when (>= (length kids) 2) (walk (kids 1) x (+ y (* h 0.5)) w (* h 0.5))))))
            (when (leaf-node? nid)
              (array/push centers @{:id (ui/node/get nid :pane-id)
                                    :cx (+ x (* w 0.5))
                                    :cy (+ y (* h 0.5))})))))
      (walk root 0.0 0.0 1000.0 1000.0))
    centers))

(defn ui/panes/find-neighbor
  "Find nearest neighbor PaneId to CURRENT-PID in frame FID along DIR (:left|:right|:up|:down), or nil."
  [fid current-pid dir]
  (let [root (workspace-root fid)
        dstr (string (or dir :right))]
    (when (and root (split-node? root) (number? current-pid) (> current-pid 0))
      (let [centers (compute-pane-centers fid root)
            cur (find |(= ($ :id) current-pid) centers)]
        (when cur
          (let [cx (cur :cx)
                cy (cur :cy)]
            (var best nil)
            (var best-score math/inf)
            (each r centers
              (when (not= (r :id) current-pid)
                (let [dx (- (r :cx) cx)
                      dy (- (r :cy) cy)
                      [match? score]
                      (cond
                        (and (= dstr "left") (< dx -4.0)) [true (+ (- dx) (* (math/abs dy) 2.0))]
                        (and (= dstr "right") (> dx 4.0)) [true (+ dx (* (math/abs dy) 2.0))]
                        (and (= dstr "up") (< dy -4.0)) [true (+ (- dy) (* (math/abs dx) 2.0))]
                        (and (= dstr "down") (> dy 4.0)) [true (+ dy (* (math/abs dx) 2.0))]
                        [false 0.0])]
                  (when (and match? (< score best-score))
                    (set best-score score)
                    (set best (r :id))))))
            best))))))

(defn ui/panes/focus-dir!
  "Move pane focus in frame FID (or current frame) toward DIR."
  [fid dir]
  (let [f (or fid (frame/window/current))
        cur (when f (frame/focus/pane f))
        target (when (and f cur) (ui/panes/find-neighbor f cur dir))]
    (if target
      (pane/focus/id target)
      false)))

(defn ui/panes/swap-dir!
  "Swap views between the focused pane in frame FID and its neighbor in DIR without cloning."
  [fid dir]
  (let [f (or fid (frame/window/current))
        cur (when f (frame/focus/pane f))
        target (when (and f cur) (ui/panes/find-neighbor f cur dir))
        la (when cur (pane-node cur))
        lb (when target (pane-node target))]
    (if (or (nil? la) (nil? lb) (= cur target))
      false
      (let [va (ui/node/get la :view)
            vb (ui/node/get lb :view)]
        (push-undo! f)
        (ui/node/set! la @{:view 0})
        (ui/node/set! lb @{:view 0})
        (when vb (ui/node/set! la @{:view vb}))
        (when va (ui/node/set! lb @{:view va}))
        (native/ui/frame/set-focused-pane f target)
        (hook/run :on-pane-layout f)
        true))))

(defn ui/panes/undo!
  "Restore the previous pane layout snapshot in frame FID."
  [fid]
  (let [f (or fid (frame/window/current))
        st (when f (get frame-undo-stacks f))
        undo (when st (st :undo))
        root (when f (workspace-root f))]
    (if (or (nil? undo) (empty? undo) (nil? root))
      false
      (let [snap (array/pop undo)]
        (array/push (st :redo) (capture-snap root))
        (apply-snap! f snap)))))

(defn ui/panes/redo!
  "Redo an undone pane layout change in frame FID."
  [fid]
  (let [f (or fid (frame/window/current))
        st (when f (get frame-undo-stacks f))
        redo (when st (st :redo))
        root (when f (workspace-root f))]
    (if (or (nil? redo) (empty? redo) (nil? root))
      false
      (let [snap (array/pop redo)]
        (array/push (st :undo) (capture-snap root))
        (apply-snap! f snap)))))

(defn- serialize-pane-subtree [nid]
  (when (and (number? nid) (ui/node/alive? nid))
    (if (split-node? nid)
      (let [kids (ui/node/children nid)
            orient (or (ui/node/get nid :orientation) :horizontal)
            orient-str (if (= orient :vertical) "horizontal" "vertical")
            pos (or (ui/node/get nid :position) 0)]
        @{:leaf false
          :orient orient-str
          :pos pos
          :first (when (>= (length kids) 1) (serialize-pane-subtree (kids 0)))
          :second (when (>= (length kids) 2) (serialize-pane-subtree (kids 1)))})
      (let [pid (ui/node/get nid :pane-id)
            vid (ui/node/get nid :view)
            bid (when vid (ui/view/buffer vid))
            out @{:leaf true :pane-id pid}]
        (when (and (number? bid) (> bid 0))
          (let [binfo (try (buf/state/info bid) ([_ _] nil))]
            (when binfo
              (let [bt (get binfo :type :text)]
                (put out :buf-type bt)
                (put out :title (or (get binfo :title) ""))
                (when (= bt :document)
                  (when-let [ds (native/ui/buffer-view/doc-state vid)]
                    (put out :path (get ds :path ""))
                    (put out :page (get ds :page 1))
                    (put out :zoom (get ds :zoom 1.0))
                    (put out :y-offset (get ds :y-offset 0.0))
                    (put out :recolor (get ds :recolor "none"))))))))
        out))))

(defn ui/panes/serialize
  "Serialize frame FID geometry and :split/:native pane tree into a session table."
  [fid]
  (when-let [root (workspace-root fid)
             fs (native/ui/frame/size fid)]
    @{:frame-id fid
      :width (get fs :w 1360)
      :height (get fs :h 860)
      :focused-pane (frame/focus/pane fid)
      :tree (serialize-pane-subtree root)}))

(defn frame/layout/serialize
  "Serialize FRAME-ID geometry and pane tree into a session table."
  [fid]
  (when (number? fid)
    (ui/panes/serialize fid)))

(defn pane/layout/split
  "Split PANE-ID along :horizontal|:vertical with optional BUF-ID and FIRST-RATIO, returning the new PaneId."
  [pid dir &opt buf-id first-ratio]
  (when (number? pid)
    (ui/panes/split! pid (or dir :horizontal) buf-id (if (nil? first-ratio) 0.5 first-ratio))))

(defn pane/layout/close
  "Close PANE-ID from its parent frame split tree."
  [pid]
  (if (number? pid)
    (true? (ui/panes/close! pid))
    false))

(defn pane/layout/close-others
  "Close all panes in the frame except PANE-ID."
  [pid]
  (if (number? pid)
    (true? (ui/panes/close-others! pid))
    false))

(defn pane/layout/balance
  "Reset split ratios in FRAME-ID so panes share space evenly."
  [&opt fid]
  (when-let [target (or fid (frame/window/current))]
    (ui/panes/balance! target))
  nil)

(defn pane/focus/dir
  "Move pane focus to the nearest neighbor in direction DIR (:left|:right|:up|:down)."
  [dir]
  (if-let [fid (frame/window/current)]
    (true? (ui/panes/focus-dir! fid (or dir :right)))
    false))

(defn pane/swap/dir
  "Swap buffer contents with neighboring pane in direction DIR (:left|:right|:up|:down)."
  [dir]
  (if-let [fid (frame/window/current)]
    (true? (ui/panes/swap-dir! fid (or dir :right)))
    false))

(defn pane/layout/undo
  "Restore the previous pane layout snapshot in FRAME-ID."
  [&opt fid]
  (if-let [target (or fid (frame/window/current))]
    (true? (ui/panes/undo! target))
    false))

(defn pane/layout/redo
  "Redo an undone pane layout change in FRAME-ID."
  [&opt fid]
  (if-let [target (or fid (frame/window/current))]
    (true? (ui/panes/redo! target))
    false))

(defn pane/layout/resize
  "Resize PANE-ID split boundary in direction DIR by DELTA-PX."
  [pid dir &opt delta-px]
  (let [target-pid (if (nil? pid)
                     (when-let [fid (frame/window/current)] (frame/focus/pane fid))
                     pid)]
    (if (number? target-pid)
      (true? (ui/panes/resize! target-pid (or dir :right) (if (nil? delta-px) 40 delta-px)))
      false)))

(defn pane/buffer/set
  "Display buffer BUF-ID inside PANE-ID."
  [pid bid]
  (if (and (number? pid) (number? bid) (buf-alive? bid))
    (true? (ui/panes/set-buffer! pid bid true))
    false))

(when-let [t (dyn :runtime/seam-impl-table)]
  (put t :frame/layout/serialize frame/layout/serialize)
  (put t :pane/layout/split pane/layout/split)
  (put t :pane/layout/close pane/layout/close)
  (put t :pane/layout/close-others pane/layout/close-others)
  (put t :pane/layout/balance pane/layout/balance)
  (put t :pane/focus/dir pane/focus/dir)
  (put t :pane/swap/dir pane/swap/dir)
  (put t :pane/layout/undo pane/layout/undo)
  (put t :pane/layout/redo pane/layout/redo)
  (put t :pane/layout/resize pane/layout/resize)
  (put t :pane/buffer/set pane/buffer/set))

(hook/add :on-frame-close :ui-panes-cleanup
  (fn [fid]
    (put frame-undo-stacks fid nil)
    (each vid (keys pane-owned-views)
      (when (= (get pane-owned-views vid) fid)
        (put pane-owned-views vid nil))))
  {:priority 75})
