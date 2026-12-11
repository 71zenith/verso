# Policy test: U3a-lite component registry, keyed reconciler, batching & modeline/statusline.

(deftest ui-components/keyed-reconcile-batching-missing-key-and-snapshot
  (def fid (frame/window/current))
  (testing/assert (number? fid) "expected active frame")

  (var builds 0)
  (var updates 0)
  (var destroys 0)
  (def orig-layout (ui/layout/get fid))

  (defer (do
           (ui/component/unregister :u3a-tier-test :user)
           (ui/component/unregister :u3a-tier-test :plugin)
           (ui/component/unregister :u3a-tier-test :builtin)
           (ui/component/unregister :u3a-counter :builtin)
           (ui/component/unregister :u3a-broken :builtin)
           (if orig-layout
             (ui/layout/apply fid orig-layout)
             (ui/layout/set fid @{:right @[]})))

    # 1. Precedence: :user -> :plugin -> :builtin
    (ui/component/register :u3a-tier-test
      @{:build (fn [_p ctx] (ui/node/new :label @{:frame (ctx :frame) :text "builtin"}))}
      :builtin)
    (ui/component/register :u3a-tier-test
      @{:build (fn [_p ctx] (ui/node/new :label @{:frame (ctx :frame) :text "plugin"}))}
      :plugin)
    (ui/component/override :u3a-tier-test
      @{:build (fn [_p ctx] (ui/node/new :label @{:frame (ctx :frame) :text "user"}))})
    (testing/assert-eq (get (ui/component/get :u3a-tier-test) :tier) :user)
    (testing/assert (not (nil? (find |(= $ :u3a-tier-test) (ui/component/list)))) "component listed")
    (testing/assert (ui/component/unregister :u3a-tier-test))
    (testing/assert-eq (get (ui/component/get :u3a-tier-test) :tier) :plugin)
    (testing/assert (ui/component/unregister :u3a-tier-test))
    (testing/assert-eq (get (ui/component/get :u3a-tier-test) :tier) :builtin)

    # 2. Keyed reconcile updates props in place without destroying/recreating
    (ui/component/register :u3a-counter
      @{:props @{:text "init"}
        :build (fn [props ctx]
                 (++ builds)
                 (ui/node/new :label @{:frame (ctx :frame) :text (props :text)}))
        :update (fn [node props _old _ctx]
                  (++ updates)
                  (ui/node/set! node @{:text (props :text)}))
        :destroy (fn [_node _ctx]
                   (++ destroys))}
      :builtin)

    (ui/layout/set fid @{:right @[@{:component :u3a-counter :key :k1}]})
    (testing/assert-eq builds 1 "initial mount builds once")
    (testing/assert-eq updates 0 "initial mount does not call update")
    (testing/assert-eq destroys 0)
    (def r1 (ui/region/get fid :right))
    (testing/assert-eq (length r1) 1)
    (def nid1 (r1 0))
    (testing/assert (ui/node/alive? nid1) "mounted node is alive")
    (testing/assert-eq (ui/node/get nid1 :text) "init")

    (ui/layout/set fid @{:right @[@{:component :u3a-counter :key :k1 :props @{:text "updated"}}]})
    (def r2 (ui/region/get fid :right))
    (testing/assert-eq (length r2) 1)
    (testing/assert-eq (r2 0) nid1 "keyed update preserves NodeId")
    (testing/assert (ui/node/alive? nid1) "preserved NodeId stays alive")
    (testing/assert-eq builds 1 "keyed update does not rebuild")
    (testing/assert-eq updates 1 "keyed update invokes :update once")
    (testing/assert-eq destroys 0 "keyed update does not destroy")
    (testing/assert-eq (ui/node/get nid1 :text) "updated")

    # 3. ui/batch coalesces multiple ui/layout/set calls into a single reconcile
    (def rc0 (get (ui/layout/stats fid) :reconcile-count))
    (ui/batch
      (fn []
        (ui/layout/set fid @{:right @[@{:component :u3a-counter :key :k1 :props @{:text "b1"}}]})
        (ui/layout/set fid @{:right @[@{:component :u3a-counter :key :k1 :props @{:text "b2"}}]})
        (ui/layout/set fid @{:right @[@{:component :u3a-counter :key :k1 :props @{:text "b3"}}]})))
    (testing/assert-eq (get (ui/layout/stats fid) :reconcile-count) (+ rc0 1) "ui/batch coalesces to one flush")
    (testing/assert-eq ((ui/region/get fid :right) 0) nid1 "batched update preserves NodeId")
    (testing/assert-eq (ui/node/get nid1 :text) "b3")

    # 4. Missing :key falls back to positional key + warning without crashing
    (def log-before (length log/entries))
    (ui/layout/set fid @{:right @[@{:kind :label :props @{:text "nokey"}}]})
    (def r-nk (ui/region/get fid :right))
    (testing/assert-eq (length r-nk) 1)
    (testing/assert (ui/node/alive? (r-nk 0)) "missing :key node still mounts")
    (testing/assert-eq (ui/node/get (r-nk 0) :text) "nokey")
    (testing/assert (> (length log/entries) log-before) "missing :key emits warning to log")
    (testing/assert (not (nil? (find |(string/find "missing :key" $) (array/slice log/entries log-before))))
                    "warning mentions missing :key")

    # 5. Build error isolation falls back to placeholder node
    (ui/component/register :u3a-broken
      @{:build (fn [_p _ctx] (error "intentional build failure"))}
      :builtin)
    (ui/layout/set fid @{:right @[@{:component :u3a-broken :key :bad1}]})
    (def r-bad (ui/region/get fid :right))
    (testing/assert-eq (length r-bad) 1)
    (testing/assert (ui/node/alive? (r-bad 0)) "broken component renders placeholder")
    (testing/assert (not (nil? (string/find "error component" (or (ui/node/get (r-bad 0) :text) ""))))
                    "placeholder identifies errored component")

    # 6. Snapshot / apply pure-data round-trip
    (ui/layout/set fid @{:right @[@{:component :u3a-counter :key :snap-k :props @{:text "snap-val"}}]})
    (def snap (ui/layout/snapshot fid))
    (testing/assert-eq (snap :version) 1 "snapshot includes version 1")
    (ui/layout/set fid @{:right @[]})
    (testing/assert-eq (length (ui/region/get fid :right)) 0)
    (ui/layout/apply fid snap)
    (def r-snap (ui/region/get fid :right))
    (testing/assert-eq (length r-snap) 1)
    (testing/assert (ui/node/alive? (r-snap 0)))
    (testing/assert-eq (ui/node/get (r-snap 0) :text) "snap-val")))

(deftest ui-components/modeline-shim-override-and-statusline
  (def fid (frame/window/current))
  (testing/assert (number? fid) "expected active frame")

  (defer (do
           (when (overlay/state/open?) (overlay/session/close))
           (ui/component/unregister :modeline :user)
           (ui/layout/set fid @{:bottom @[@{:component :modeline :key :modeline}]})
           (ui/refresh-chrome fid)
           (test/events/drain))

    # 1. Default :bottom hosts built-in :modeline; C++ shim updates in place without recreating NodeId
    (def orig-ml (ui/frame/node fid :modeline))
    (testing/assert (and (number? orig-ml) (ui/node/alive? orig-ml)) "default modeline node alive")
    (testing/assert-eq (ui/region/get fid :bottom) @[orig-ml] "default :bottom holds :modeline")

    (ui/modeline/set fid "L1" "C1" "R1" false)
    (testing/assert-eq (ui/frame/node fid :modeline) orig-ml "shim updates modeline in place")
    (testing/assert-eq (ui/node/get (ui/frame/node fid :modeline-left) :text) "L1")
    (testing/assert-eq (ui/node/get (ui/frame/node fid :modeline-center) :text) "C1")
    (testing/assert-eq (ui/node/get (ui/frame/node fid :modeline-right) :text) "R1")

    # 2. User override replaces :modeline with zero C++ changes and still receives shim updates
    (ui/component/override :modeline
      @{:build (fn [props ctx]
                 (ui/node/new :label
                   @{:frame (ctx :frame)
                     :text (string "CUSTOM|" (or (props :left) "") "|" (or (props :right) ""))
                     :css-class "lr-modeline-label"}))
        :update (fn [node props _old _ctx]
                  (ui/node/set! node
                    @{:text (string "CUSTOM|" (or (props :left) "") "|" (or (props :right) ""))
                      :markup false}))})

    (def ov-ml (ui/frame/node fid :modeline))
    (testing/assert (and (number? ov-ml) (ui/node/alive? ov-ml)) "override modeline alive")
    (testing/assert (not= ov-ml orig-ml) "override replaced built-in modeline NodeId")
    (testing/assert (not (ui/node/alive? orig-ml)) "replaced built-in modeline destroyed")
    (testing/assert-eq (ui/region/get fid :bottom) @[ov-ml])
    (testing/assert-eq (ui/node/get ov-ml :text) "CUSTOM|L1|R1")

    (ui/modeline/set fid "L2" "" "R2" false)
    (testing/assert-eq (ui/frame/node fid :modeline) ov-ml "shim updates override in place")
    (testing/assert-eq (ui/node/get ov-ml :text) "CUSTOM|L2|R2")

    # 3. Unregistering user override restores built-in :modeline cleanly
    (testing/assert (ui/component/unregister :modeline :user))
    (def restored-ml (ui/frame/node fid :modeline))
    (testing/assert (and (number? restored-ml) (ui/node/alive? restored-ml)) "restored built-in modeline alive")
    (testing/assert (not= restored-ml ov-ml) "built-in modeline replaced override")
    (testing/assert (not (ui/node/alive? ov-ml)) "override node destroyed on unregister")
    (testing/assert-eq (ui/region/get fid :bottom) @[restored-ml])

    # 4. :statusline component mounts via ui/layout/set and responds to shim
    (ui/layout/set fid @{:bottom @[@{:component :statusline :key :statusline :props @{:text "STATUS-OK"}}]})
    (def st-ml (ui/frame/node fid :modeline))
    (testing/assert (ui/node/alive? st-ml) "statusline alive")
    (testing/assert-eq (ui/node/get (ui/frame/node fid :modeline-left) :text) "STATUS-OK")

    (ui/layout/set fid @{:bottom @[@{:component :statusline :key :statusline :props @{}}]})
    (ui/modeline/set fid "SL-L" "" "SL-R" false)
    (testing/assert-eq (ui/node/get (ui/frame/node fid :modeline-left) :text) "SL-L")
    (testing/assert-eq (ui/node/get (ui/frame/node fid :modeline-right) :text) "SL-R")

    # 5. Restore default :modeline and verify clickable :modeline-right segment works
    (ui/layout/set fid @{:bottom @[@{:component :modeline :key :modeline}]})
    (def ml-right (ui/frame/node fid :modeline-right))
    (testing/assert (ui/node/alive? ml-right) "modeline-right clickable label alive")
    (test/ui/emit ml-right :click {})
    (test/events/drain)
    (testing/assert (overlay/state/open?) "clicking migrated modeline-right opens command-prompt")
    (overlay/session/close)
    (test/events/drain)
    (testing/assert (not (overlay/state/open?)) "command-prompt closes cleanly")

    # 6. Nil-arg ui/modeline/toggle inverts visibility and keeps frame/chrome/state + node synced
    (def cur-ml-vis ((frame/chrome/state fid) :modeline))
    (def toggled-1 (ui/modeline/toggle fid))
    (testing/assert-eq toggled-1 (not cur-ml-vis) "nil-arg toggle flips visibility")
    (testing/assert-eq ((frame/chrome/state fid) :modeline) toggled-1 "frame/chrome/state reflects toggled modeline")
    (testing/assert-eq (ui/node/get (ui/frame/node fid :modeline) :visible) toggled-1 "live :modeline node synced")
    (def toggled-2 (ui/modeline/toggle fid))
    (testing/assert-eq toggled-2 cur-ml-vis "second nil-arg toggle restores visibility")
    (testing/assert-eq ((frame/chrome/state fid) :modeline) cur-ml-vis "frame/chrome/state restored")
    (testing/assert-eq (ui/node/get (ui/frame/node fid :modeline) :visible) cur-ml-vis "live :modeline node restored")))

(deftest ui-components/generic-state-slot-tier-inheritance-and-pane-hooks
  (def fid (frame/window/current))
  (testing/assert (number? fid) "expected active frame")

  (var slot-builds 0)
  (var slot-updates 0)
  (var pane-rebound nil)
  (var pane-destroyed false)
  (def container (ui/node/new :box @{:frame fid :orientation :vertical}))

  (defer (do
           (ui/pane/unmount-component fid 9001 container)
           (ui/pane/unmount-component fid 9002 container)
           (when (ui/node/alive? container)
             (ui/node/destroy! container))
           (ui/component/unregister :u3c-slot-widget :user)
           (ui/component/unregister :u3c-slot-widget :plugin)
           (ui/component/unregister :u3c-pane-widget :user)
           (ui/layout/set fid @{:right @[]})
           (test/events/drain))

    # 1. Custom widget declares :frame-slot + :state-key + :state-init without touching reconciler internals
    (ui/component/register :u3c-slot-widget
      @{:frame-slot :u3c-custom-slot
        :state-key :u3c-custom-state
        :state-init (fn [_f] @{:text "init-state"})
        :props @{:text "fallback"}
        :build (fn [props ctx]
                 (++ slot-builds)
                 (ui/node/new :label @{:frame (ctx :frame) :text (props :text)}))
        :update (fn [node props _old _ctx]
                  (++ slot-updates)
                  (ui/node/set! node @{:text (props :text)}))}
      :plugin)

    (ui/layout/set fid @{:right @[@{:component :u3c-slot-widget :key :u3c-1}]})
    (def nid1 (ui/frame/node fid :u3c-custom-slot))
    (testing/assert (and (number? nid1) (ui/node/alive? nid1)) ":frame-slot auto-bound on mount")
    (testing/assert-eq (ui/node/get nid1 :text) "init-state" ":state-init populated initial props")
    (testing/assert-eq slot-builds 1)

    (ui/layout/set-state! fid :u3c-custom-state @{:text "patched-state"})
    (testing/assert-eq slot-builds 1 "ui/layout/set-state! updated in place without rebuild")
    (testing/assert-eq slot-updates 1)
    (testing/assert-eq (ui/node/get nid1 :text) "patched-state")

    # 2. User override inherits :frame-slot and :state-key from lower tier without re-declaring them
    (ui/component/override :u3c-slot-widget
      @{:build (fn [props ctx]
                 (ui/node/new :label @{:frame (ctx :frame) :text (string "OV:" (props :text))}))
        :update (fn [node props _old _ctx]
                  (ui/node/set! node @{:text (string "OV:" (props :text))}))})
    (def nid2 (ui/frame/node fid :u3c-custom-slot))
    (testing/assert (and (number? nid2) (not= nid2 nid1) (ui/node/alive? nid2))
                    "override inherited :frame-slot")
    (testing/assert-eq (ui/node/get nid2 :text) "OV:patched-state" "override inherited :state-key")

    (ui/layout/set-state! fid :u3c-custom-state @{:text "after-ov"})
    (testing/assert-eq (ui/node/get nid2 :text) "OV:after-ov" "state update reaches override cleanly")

    # Removing clears :frame-slot cleanly
    (ui/layout/set fid @{:right @[]})
    (testing/assert-eq (ui/frame/node fid :u3c-custom-slot) nil ":frame-slot cleared on unmount")

    # 3. Generic pane component hooks (:nodes, :on-pane-rebind, :destroy)
    (def child-ref @{})
    (ui/component/register :u3c-pane-widget
      @{:build (fn [_p ctx]
                 (let [r (ui/node/new :box @{:frame (ctx :frame)})
                       lbl (ui/node/new :label @{:frame (ctx :frame) :text "pane-child"})]
                   (ui/node/append! r lbl)
                   (put child-ref r lbl)
                   r))
        :nodes (fn [root] @{:custom-label (get child-ref root)})
        :on-pane-rebind (fn [_root new-pid] (set pane-rebound new-pid))
        :destroy (fn [root _ctx]
                   (put child-ref root nil)
                   (set pane-destroyed true))}
      :user)

    (def p-root (ui/pane/mount-component fid 9001 nil :u3c-pane-widget container))
    (testing/assert (and (number? p-root) (ui/node/alive? p-root)) "custom pane widget mounted")
    (def p-nodes (ui/pane/nodes 9001))
    (testing/assert-eq (get p-nodes :root) p-root)
    (testing/assert (number? (get p-nodes :custom-label)) ":nodes hook merged custom handle")

    (testing/assert (ui/pane/rebind-component-pane container 9001 9002) "rebind succeeded")
    (testing/assert-eq pane-rebound 9002 ":on-pane-rebind invoked with new pane id")

    (testing/assert (ui/pane/unmount-component fid 9002 container) "unmount succeeded")
    (testing/assert pane-destroyed ":destroy hook invoked on pane unmount")
    (testing/assert (not (ui/node/alive? p-root)) "unmounted pane widget destroyed")))
