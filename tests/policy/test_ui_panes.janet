# tests/policy/test_ui_panes.janet — U2c-lite :split / :native pane tree, decoupled views & session roundtrip tests.

(deftest ui-panes/nodes-split-swap-and-close
  (def fid (frame/window/current))
  (testing/assert (number? fid) "expected active frame")
  (def orig-pid (frame/focus/pane fid))
  (def orig-bid (pane/buffer/get orig-pid))

  (def ws (ui/frame/node fid :workspace))
  (testing/assert (and (number? ws) (ui/node/alive? ws)) ":workspace node alive")
  (def ws-kids0 (ui/node/children ws))
  (testing/assert-eq (length ws-kids0) 1 "workspace holds single root node")
  (def leaf0 (ws-kids0 0))
  (testing/assert-eq (ui/node/get leaf0 :kind) :native "root pane is a :native node")
  (testing/assert-eq (ui/node/get leaf0 :pane-id) orig-pid "leaf :pane-id matches focused pane")
  (def v0 (ui/node/get leaf0 :view))
  (testing/assert (and (number? v0) (ui/view/alive? v0)) "root pane holds an alive BufferView")
  (testing/assert-eq (ui/view/pane v0) orig-pid "view knows its hosting pane")

  (def b2 (buf/lifecycle/create :text {:title "*U2c-Swap-B2*" :internal true :content "pane two"}))
  (var p2 nil)
  (defer (do
           (while (> (length (frame/layout/panes fid)) 1)
             (when (and p2 (find |(= $ p2) (frame/layout/panes fid)))
               (pane/layout/close p2))
             (when (> (length (frame/layout/panes fid)) 1)
               (pane/close-current)))
           (pane/buffer/set orig-pid orig-bid)
           (pane/focus/id orig-pid)
           (try (buf/lifecycle/destroy b2) ([_ _] nil)))
    # Vertical split (side-by-side in GTK -> :split :horizontal).
    (set p2 (pane/layout/split orig-pid :vertical b2 0.5))
    (testing/assert (and (number? p2) (not= p2 orig-pid)) "split created distinct pane id")
    (testing/assert-eq (frame/focus/pane fid) p2 "split moves focus to new pane")
    (testing/assert-eq (pane/buffer/get p2) b2 "new pane displays b2")

    (def ws-kids1 (ui/node/children ws))
    (testing/assert-eq (length ws-kids1) 1)
    (def sp (ws-kids1 0))
    (testing/assert-eq (ui/node/get sp :kind) :split "workspace root promoted to :split")
    (testing/assert-eq (ui/node/get sp :orientation) :horizontal "vertical split creates horizontal GtkPaned")
    (def sp-kids (ui/node/children sp))
    (testing/assert-eq (length sp-kids) 2)
    (def l1 (sp-kids 0))
    (def l2 (sp-kids 1))
    (testing/assert-eq (ui/node/get l1 :pane-id) orig-pid)
    (testing/assert-eq (ui/node/get l2 :pane-id) p2)
    (def va-before (ui/node/get l1 :view))
    (def vb-before (ui/node/get l2 :view))
    (testing/assert (and va-before vb-before (not= va-before vb-before)) "distinct views in split leaves")

    # Swapping moves the exact ViewIds between :native leaves without cloning while keeping :pane-ids stable.
    (testing/assert (pane/swap/dir :left) "swap right pane left")
    (testing/assert-eq (ui/node/get l1 :pane-id) orig-pid "l1 keeps stable :pane-id across swap")
    (testing/assert-eq (ui/node/get l2 :pane-id) p2 "l2 keeps stable :pane-id across swap")
    (testing/assert-eq (ui/node/get l1 :view) vb-before "l1 now hosts vb without cloning")
    (testing/assert-eq (ui/node/get l2 :view) va-before "l2 now hosts va without cloning")
    (testing/assert-eq (ui/view/pane vb-before) orig-pid "swapped view pane context updated to orig-pid")
    (testing/assert-eq (ui/view/pane va-before) p2 "swapped view pane context updated to p2")
    (testing/assert-eq (pane/buffer/get orig-pid) b2)
    (testing/assert-eq (pane/buffer/get p2) orig-bid)

    # Closing focused pane collapses :split back to surviving :native leaf.
    (def focused-before-close (frame/focus/pane fid))
    (testing/assert-eq focused-before-close orig-pid)
    (testing/assert (pane/layout/close orig-pid) "close orig-pid")
    (def ws-kids2 (ui/node/children ws))
    (testing/assert-eq (length ws-kids2) 1)
    (testing/assert-eq (ws-kids2 0) l2 "workspace collapsed back to surviving leaf l2")
    (testing/assert (not (ui/node/alive? sp)) "closed :split node destroyed")
    (testing/assert-eq (frame/focus/pane fid) p2 "focus moved to surviving pane")
    (testing/assert-eq (pane/buffer/get p2) orig-bid "surviving pane retains swapped buffer")

    # Restore orig-pid as single pane? No, orig-pid was closed; switch focus/buf cleanly in defer.
    ))

(deftest ui-panes/standalone-view-without-pane
  (def fid (frame/window/current))
  (def pdf-path (string (os/cwd) "/build/test_fixtures/sample.pdf"))
  (def has-pdf? (= :file ((or (os/stat pdf-path) {}) :mode)))
  (def bid (if has-pdf?
             (doc/lifecycle/open pdf-path)
             (buf/lifecycle/create :text {:title "*U2c-FloatView*" :internal true :content "float view"})))
  (testing/assert (number? bid) "created standalone buffer for decoupled view")

  (var vid nil)
  (var leaf nil)
  (var float-box nil)
  (defer (do
           (when (and float-box (ui/node/alive? float-box))
             (try (ui/float/close float-box) ([_ _] nil))
             (try (ui/node/destroy! float-box) ([_ _] nil)))
           (when (and vid (ui/view/alive? vid))
             (try (ui/view/destroy! vid) ([_ _] nil)))
           (try (buf/lifecycle/destroy bid) ([_ _] nil)))
    (set vid (ui/view/new (if has-pdf?
                            @{:frame fid :present :document :buf bid}
                            @{:frame fid :present :text :buf bid})))
    (testing/assert (and (number? vid) (ui/view/alive? vid)) "standalone BufferView created")
    (testing/assert (nil? (ui/view/pane vid)) "standalone view has no pane initially")
    (testing/assert-eq (ui/view/buffer vid) bid "standalone view bound to bid")

    (when has-pdf?
      (def dinfo (doc/state/info bid))
      (testing/assert (and (table? dinfo) (>= (get dinfo :pages 0) 1)) "document state readable without pane"))

    (set leaf (ui/node/new :native @{:frame fid :view vid :expand true}))
    (testing/assert (and (number? leaf) (ui/node/alive? leaf)) ":native node created without :pane")
    (testing/assert (nil? (ui/node/get leaf :pane-id)) ":native node :pane-id is nil without :pane")
    (testing/assert-eq (ui/node/get leaf :view) vid ":native node reports attached :view")
    (testing/assert-eq (ui/view/node vid) leaf "view tracks host :native node")
    (testing/assert (nil? (ui/view/pane vid)) "view stays decoupled from panes when mounted without :pane")

    (set float-box (ui/node/new :box @{:frame fid :orientation :vertical}))
    (ui/node/append! float-box leaf)
    (ui/float/open fid float-box @{:anchor :center :width 240 :height 180 :z 120 :pointer-events :none})
    (test/events/drain)
    (testing/assert (ui/node/alive? float-box) "float hosting standalone :native view is alive")

    # Detach view cleanly before destroying node; view survives detach.
    (ui/node/set! leaf @{:view 0})
    (testing/assert (nil? (ui/node/get leaf :view)) "view detached from :native node")
    (testing/assert (nil? (ui/view/node vid)) "detached view clears host node")
    (testing/assert (ui/view/alive? vid) "detached view stays alive")))

(deftest ui-panes/session-snapshot-roundtrip
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (def b1 (pane/buffer/get p1))
  (def b2 (buf/lifecycle/create :text {:title "*U2c-Session-B2*" :internal true :content "session pane 2"}))

  (defer (do
           (while (> (length (frame/layout/panes fid)) 1)
             (pane/close-current))
           (def rem (first (frame/layout/panes fid)))
           (when rem
             (pane/buffer/set rem b1)
             (pane/focus/id rem))
           (try (buf/lifecycle/destroy b2) ([_ _] nil)))
    (def p2 (pane/layout/split p1 :horizontal b2 0.5))
    (testing/assert (number? p2) "created horizontal split for session test")
    (testing/assert-eq (frame/focus/pane fid) p2 "new split pane is focused")

    (def ser (frame/layout/serialize fid))
    (testing/assert (table? ser) "frame/layout/serialize returned table")
    (testing/assert-eq (get-in ser [:tree :leaf]) false)
    (testing/assert-eq (get-in ser [:tree :orient]) "horizontal")
    (testing/assert-eq (get-in ser [:tree :first :pane-id]) p1)
    (testing/assert-eq (get-in ser [:tree :second :pane-id]) p2)

    (def snap (session/collect-snapshot))
    (testing/assert (> (length (get snap :frames @[])) 0) "snapshot captured frame")
    (testing/assert (session/save true) "session/save persisted snapshot to SQLite")

    (testing/assert (pane/layout/close-others p1) "collapsed to single pane before restore")
    (testing/assert-eq (length (frame/layout/panes fid)) 1)

    (testing/assert (session/restore true) "session/restore succeeded")
    (def restored-panes (frame/layout/panes fid))
    (testing/assert-eq (length restored-panes) 2 "restore recreated 2 panes")
    (def ser-after (frame/layout/serialize fid))
    (testing/assert-eq (get-in ser-after [:tree :orient]) "horizontal" "restore preserved horizontal split")
    (def focused-after (frame/focus/pane fid))
    (testing/assert-eq (pane/buffer/get focused-after) b2 "restore focused pane showing b2")
    (def restored-bufs (map pane/buffer/get restored-panes))
    (testing/assert (not (nil? (find |(= $ b1) restored-bufs))) "b1 restored")
    (testing/assert (not (nil? (find |(= $ b2) restored-bufs))) "b2 restored")))
