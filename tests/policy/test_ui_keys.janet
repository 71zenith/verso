# Policy test: U1b-lite focused-node key routing, modal floats & :entry input.

(deftest ui-keys/node-precedence-bubbling-insert-and-keymap
  (def fid (frame/window/current))
  (testing/assert (number? fid) "expected active frame")

  (def parent (ui/node/new :box @{:frame fid :orientation :vertical :spacing 4}))
  (def child (ui/node/new :entry @{:frame fid :text "" :focusable true}))
  (ui/node/append! parent child)
  (ui/float/open fid parent @{:anchor :top :offset [0 40] :width 300 :z 120 :modal false})

  (def trace @[])
  (var km-hit nil)
  (keymap/define :ui-keys-test-map
    @{:bindings @{"z" (fn [ev]
                        (set km-hit [(ev :key) (ev :node)])
                        true)}})
  (ui/node/set! child {:keymap :ui-keys-test-map})

  (ui/node/on child :key
    (fn [_ev] (error "intentional node key handler failure")))
  (ui/node/on child :key
    (fn [ev]
      (array/push trace [:child (ev :key) (ev :node) (ev :current) (ev :node-path) (get-in ev [:mods :ctrl])])
      (case (ev :key)
        "j" true
        "i" @{:insert "XY"}
        false)))
  (ui/node/on parent :key
    (fn [ev]
      (array/push trace [:parent (ev :key) (ev :node) (ev :current)])
      (= (ev :key) "k")))

  (defer (do
           (put keymaps/registry :ui-keys-test-map nil)
           (ui/float/close parent)
           (ui/node/destroy! parent))
    (testing/assert (ui/node/focus! child) "focus child entry")
    (testing/assert-eq (ui/node/focused fid) child)

    # Child consumes "j" despite earlier throwing handler; parent does NOT run.
    (testing/assert (test/input/key fid "j") "j consumed by child handler")
    (testing/assert-eq (length trace) 1)
    (testing/assert-eq ((first trace) 0) :child)
    (testing/assert-eq ((first trace) 2) child)
    (testing/assert-eq ((first trace) 3) child)
    (testing/assert-eq ((first trace) 4) [child parent])
    (testing/assert-eq ((first trace) 5) false)

    # Unhandled "k" on child bubbles up to parent and is consumed there.
    (array/clear trace)
    (testing/assert (test/input/key fid "k") "k bubbled and consumed by parent")
    (testing/assert-eq (length trace) 2)
    (testing/assert-eq ((trace 0) 0) :child)
    (testing/assert-eq ((trace 1) 0) :parent)
    (testing/assert-eq ((trace 1) 3) parent)

    # Handler returning @{:insert "XY"} inserts into focused :entry.
    (testing/assert (test/input/key fid "i") "@{:insert} consumed")
    (testing/assert-eq (ui/node/get child :text) "XY")

    # Node :keymap prop resolves "z" via keymaps.
    (test/input/key fid "z")
    (testing/assert-eq (km-hit 0) "z")
    (testing/assert-eq (km-hit 1) child)))

(deftest ui-keys/entry-printable-and-ctrl-interception
  (def fid (frame/window/current))
  (def box (ui/node/new :box @{:frame fid}))
  (def entry (ui/node/new :entry @{:frame fid :text ""}))
  (ui/node/append! box entry)
  (ui/float/open fid box @{:anchor :top :offset [0 50] :width 280 :z 130 :modal false})

  (ui/node/on box :key
    (fn [ev]
      (when (= (ev :key) "C-u")
        (ui/node/set! entry {:text ""})
        true)))

  (defer (do
           (ui/float/close box)
           (ui/node/destroy! box))
    (ui/node/focus! entry)
    (test/input/key fid "h")
    (test/input/key fid "i")
    (test/input/key fid "SPC")
    (test/input/key fid "j")
    (test/input/key fid "a")
    (testing/assert-eq (ui/node/get entry :text) "hi ja" "unhandled printable keys reach :entry")

    (testing/assert (test/input/key fid "C-u") "C-u intercepted by ancestor box handler")
    (testing/assert-eq (ui/node/get entry :text) "" "C-u cleared entry text")))

(deftest ui-keys/modal-float-trap-esc-focus-restore-and-override
  (def fid (frame/window/current))
  (def anchor-box (ui/node/new :box @{:frame fid}))
  (def anchor-btn (ui/node/new :button @{:frame fid :text "Anchor" :focusable true}))
  (ui/node/append! anchor-box anchor-btn)
  (ui/float/open fid anchor-box @{:anchor :top-left :offset [12 12] :width 100 :z 90 :modal false})

  (defer (do
           (ui/modal-picker/close fid)
           (ui/float/close anchor-box)
           (ui/node/destroy! anchor-box))
    (ui/node/focus! anchor-btn)
    (testing/assert-eq (ui/node/focused fid) anchor-btn "pre-modal focus on anchor-btn")

    (var picked nil)
    (ui/modal-picker/open fid @{:items ["Alpha" "Beta" "Gamma"]
                                :on-select (fn [it] (set picked (get it :label)))})
    (testing/assert (ui/modal-picker/open? fid) "modal picker open")
    (def mp (ui/modal-picker/state fid))
    (testing/assert-eq (ui/float/modal fid) (mp :root) "frame reports modal root node")
    (testing/assert-eq (ui/node/focused fid) (mp :entry) "focus moved into modal :entry")

    # Typing filters inside modal :entry, C-u clears, C-n moves selection, M-x is trapped!
    (test/input/key fid "b")
    (test/input/key fid "e")
    (testing/assert-eq (ui/node/get (mp :entry) :text) "be")
    (testing/assert-eq (length (mp :filtered)) 1)
    (test/input/key fid "C-u")
    (testing/assert-eq (ui/node/get (mp :entry) :text) "")
    (testing/assert-eq (length (mp :filtered)) 3)
    (test/input/key fid "C-n")
    (testing/assert-eq (mp :selected) 1 "C-n moved selection to Beta")

    # M-x normally opens overlay command-prompt; modal float must trap it!
    (test/input/key fid "M-x")
    (testing/assert (not (overlay/state/open?)) "modal float traps global M-x binding")

    # Escape closes modal by default and restores previous node focus!
    (test/input/key fid "ESC")
    (test/events/drain)
    (testing/assert (not (ui/modal-picker/open? fid)) "ESC closes modal picker")
    (testing/assert (nil? (ui/float/modal fid)) "active modal cleared after ESC")
    (testing/assert-eq (ui/node/focused fid) anchor-btn "focus restored to pre-modal node")

    # Re-open and test RET confirmation
    (ui/modal-picker/open fid @{:items ["Alpha" "Beta" "Gamma"]
                                :on-select (fn [it] (set picked (get it :label)))})
    (test/input/key fid "C-n")
    (test/input/key fid "RET")
    (test/events/drain)
    (testing/assert-eq picked "Beta" "RET activated selected Beta item")
    (testing/assert (not (ui/modal-picker/open? fid)) "RET closed modal picker")

    # Custom modal float can override Escape policy
    (def custom (ui/node/new :box @{:frame fid :focusable true}))
    (var esc-count 0)
    (ui/node/on custom :key
      (fn [ev]
        (when (= (ev :key) "ESC")
          (+= esc-count 1)
          true)))
    (defer (do (ui/float/close custom) (ui/node/destroy! custom))
      (ui/float/open fid custom @{:anchor :center :width 200 :height 100 :z 270 :modal true})
      (testing/assert-eq (ui/float/modal fid) custom)
      (test/input/key fid "ESC")
      (testing/assert-eq esc-count 1 "custom handler saw ESC")
      (testing/assert-eq (ui/float/modal fid) custom "overridden ESC keeps modal open"))))

(deftest ui-keys/quick-panel-local-jk-and-esc
  (def fid (frame/window/current))
  (ui/quick-panel/open fid)
  (test/events/drain)
  (testing/assert (ui/quick-panel/open? fid))
  (def qp (ui/quick-panel/nodes fid))
  (testing/assert-eq (ui/node/focused fid) (qp :scroll) "quick-panel focuses scroll container")
  (testing/assert (test/input/key fid "j") "local j key handled by quick-panel scroll")
  (testing/assert (test/input/key fid "k") "local k key handled by quick-panel scroll")
  (test/input/key fid "ESC")
  (test/events/drain)
  (testing/assert (not (ui/quick-panel/open? fid)) "ESC closes focused quick-panel"))
