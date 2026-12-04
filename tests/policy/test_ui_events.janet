# Policy test: U1a-lite node pointer events, coalescing, core primitives & proof surfaces.

(deftest ui-events/key-rejected-and-bubbling
  (def fid (frame/window/current))
  (testing/assert (number? fid) "expected active frame")

  (def [ok-key? _] (protect (native/ui/node/watch (ui/frame/node fid :modeline) [:key])))
  (testing/assert (not ok-key?) "native/ui/node/watch :key must reject in C++")

  (def trace @[])
  (var stop-in-child? false)
  (def box (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 4}))
  (def btn (ui/node/new :button @{:frame fid :text "Apply"}))
  (ui/node/append! box btn)

  (def throw-sub
    (ui/node/on btn :click (fn [_ev] (error "intentional handler failure"))))
  (def child-sub
    (ui/node/on btn :click
      (fn [ev]
        (array/push trace [:child (ev :node) (ev :target) (ev :current) (ev :phase) (get-in ev [:mods :ctrl])])
        (when stop-in-child? (ui/event/stop! ev)))))
  (def parent-sub
    (ui/node/on box :click
      (fn [ev]
        (array/push trace [:parent (ev :node) (ev :target) (ev :current) (ev :phase)]))))
  (def global-sub
    (ui/event/on :global :click
      (fn [ev]
        (array/push trace [:global (ev :target) (ev :current)]))))

  (defer (do
           (ui/event/off global-sub)
           (ui/node/destroy! box))
    (test/ui/emit btn :click {:x 14 :y 9})
    (testing/assert-eq (length trace) 3 "child, parent, and global run despite throwing handler")
    (testing/assert-eq ((first trace) 0) :child)
    (testing/assert-eq ((first trace) 1) btn)
    (testing/assert-eq ((first trace) 2) btn)
    (testing/assert-eq ((first trace) 3) btn)
    (testing/assert-eq ((first trace) 4) :release)
    (testing/assert-eq ((first trace) 5) false)
    (testing/assert-eq ((trace 1) 0) :parent)
    (testing/assert-eq ((trace 1) 3) box)
    (testing/assert-eq ((trace 2) 0) :global)
    (testing/assert-eq ((trace 2) 2) :global)

    (array/clear trace)
    (set stop-in-child? true)
    (test/ui/emit btn :click {})
    (testing/assert-eq (length trace) 1 "ui/event/stop! stops bubbling")

    (testing/assert (ui/node/off btn throw-sub) "ui/node/off token succeeds on throw-sub")
    (testing/assert (ui/node/off btn child-sub) "ui/node/off token succeeds on child-sub")
    (testing/assert (ui/node/off box parent-sub) "ui/node/off token succeeds on parent-sub")
    (testing/assert (ui/event/off global-sub) "ui/event/off token succeeds on global-sub")
    (array/clear trace)
    (test/ui/emit btn :click {})
    (testing/assert-eq (length trace) 0 "no handlers fire after unsubscribe"))

  (testing/assert (not (ui/node/alive? box)) "destroyed box is not alive")
  (testing/assert (not (ui/node/alive? btn)) "child btn destroyed recursively"))

(deftest ui-events/coalescing-hover-and-scroll
  (def fid (frame/window/current))
  (def cnode (ui/node/new :box @{:frame fid}))
  (def hover-log @[])
  (def scroll-log @[])
  (ui/node/on cnode :hover (fn [ev] (array/push hover-log [(ev :x) (ev :y)])))
  (ui/node/on cnode :scroll (fn [ev] (array/push scroll-log [(ev :dx) (ev :dy)])))

  (defer (ui/node/destroy! cnode)
    (for i 1 11
      (test/ui/emit cnode :hover {:x (* i 10) :y i})
      (test/ui/emit cnode :scroll {:dx 0 :dy i}))

    (testing/assert-eq (length hover-log) 0 "hover coalesced before idle drain")
    (testing/assert-eq (length scroll-log) 0 "scroll coalesced before idle drain")
    (test/events/drain)
    (testing/assert-eq (length hover-log) 1 "10 hover events coalesce to 1")
    (testing/assert-eq ((first hover-log) 0) 100)
    (testing/assert-eq ((first hover-log) 1) 10)
    (testing/assert-eq (length scroll-log) 1 "10 scroll events coalesce to 1")
    (testing/assert-eq ((first scroll-log) 1) 10)))

(deftest ui-events/core-primitives-and-proof-surfaces
  (def fid (frame/window/current))

  (def entry (ui/node/new :entry @{:frame fid :text "hi" :placeholder "Filter..." :editable false :password true}))
  (var change-txt nil)
  (var act-txt nil)
  (defer (ui/node/destroy! entry)
    (testing/assert-eq (ui/node/get entry :text) "hi")
    (testing/assert-eq (ui/node/get entry :editable) false)
    (ui/node/on entry :change (fn [ev] (set change-txt (ev :text))))
    (ui/node/on entry :activate (fn [ev] (set act-txt (ev :text))))
    (test/ui/emit entry :change {:text "abc"})
    (test/ui/emit entry :activate {:text "abc"})
    (testing/assert-eq change-txt "abc")
    (testing/assert-eq act-txt "abc"))

  (def btn2 (ui/node/new :button @{:frame fid :text "Go" :enabled false :tooltip "Run cmd"}))
  (defer (ui/node/destroy! btn2)
    (testing/assert-eq (ui/node/get btn2 :text) "Go")
    (testing/assert-eq (ui/node/get btn2 :enabled) false)
    (testing/assert-eq (ui/node/get btn2 :tooltip) "Run cmd"))

  (def split (ui/node/new :split @{:frame fid :orientation :horizontal :position 220 :ratio 0.35 :resizable true}))
  (def s-left (ui/node/new :label @{:frame fid :text "L"}))
  (def s-right (ui/node/new :label @{:frame fid :text "R"}))
  (ui/node/append! split s-left)
  (ui/node/append! split s-right)
  (testing/assert-eq (ui/node/get split :position) 220)
  (testing/assert-eq (ui/node/get split :resizable) true)
  (ui/node/destroy! split)
  (testing/assert (not (ui/node/alive? s-left)) ":split children destroyed with split")

  (def img (ui/node/new :image @{:frame fid :fit :cover :icon-name "document-open"}))
  (defer (ui/node/destroy! img)
    (testing/assert-eq (ui/node/get img :fit) :cover))

  (def ml-nid (ui/frame/node fid :modeline))
  (test/ui/emit ml-nid :context-menu {:root-x 240 :root-y 420})
  (test/events/drain)
  (testing/assert (ui/context-menu/open? fid) "right-click modeline opens context-menu float")
  (ui/context-menu/close fid)
  (testing/assert (not (ui/context-menu/open? fid)) "ui/context-menu/close closes menu")

  (def topbar-btn (get (ui/frame/chrome-nodes fid) :topbar-btn))
  (testing/assert (ui/node/alive? topbar-btn) "topbar button is alive")
  (test/ui/emit topbar-btn :click {})
  (test/events/drain)
  (testing/assert (ui/quick-panel/open? fid) "topbar click opens quick-panel float")
  (def qp (ui/quick-panel/nodes fid))
  (testing/assert (and qp (ui/node/alive? (qp :root)) (ui/node/alive? (qp :scroll)) (ui/node/alive? (qp :flow))))
  (test/ui/emit topbar-btn :click {})
  (test/events/drain)
  (testing/assert (not (ui/quick-panel/open? fid)) "second topbar click closes quick-panel")

  (def ml-right (ui/frame/node fid :modeline-right))
  (test/ui/emit ml-right :click {})
  (test/events/drain)
  (testing/assert (overlay/state/open?) "modeline-right click opens command-prompt")
  (overlay/session/close)
  (test/events/drain)
  (testing/assert (not (overlay/state/open?)) "overlay closes cleanly"))
