# Policy test: U2b-lite virtualized :grid presentation, image dir, Calibre & :sql sources.

(deftest ui-grid/same-source-list-and-grid-bounded-window
  (def fid (frame/window/current))
  (testing/assert (number? fid) "expected active frame")

  (var get-calls 0)
  (var sel-ev nil)
  (var act-ev nil)
  (var box nil)
  (var view nil)
  (var s-custom nil)

  (defer (do
           (when box
             (ui/float/close box)
             (ui/node/destroy! box))
           (when s-custom (ui/source/destroy! s-custom)))
    (set s-custom
      (ui/source/new @{:kind :custom
                       :frame fid
                       :count (fn [] 1000)
                       :window (fn [s e]
                                 (seq [i :range [s e]]
                                   @{:id i
                                     :title (string "Card " i)
                                     :subtitle (string "Author " i)
                                     :badges @["IMG"]
                                     :hint (string "#" i)}))
                       :get (fn [i]
                              (++ get-calls)
                              @{:id i :title (string "Card " i)})}))

    (set box (ui/node/new :box @{:frame fid :orientation :vertical :spacing 4}))
    (set view
      (ui/view/new @{:present :grid
                     :columns 5
                     :thumb-height 120
                     :frame fid
                     :source s-custom
                     :max-height 280
                     :expand true
                     :select (fn [ev] (set sel-ev ev))
                     :activate (fn [ev] (set act-ev ev))}))
    (ui/node/append! box view)
    (ui/float/open fid box @{:anchor :top :offset [0 48] :width 640 :max-height 320 :z 125 :modal false})
    (test/events/drain)

    (def st0 (ui/view/stats view))
    (testing/assert-eq (st0 :present) :grid "stats reports :grid presentation")
    (testing/assert-eq (st0 :columns) 5 "stats reports 5 columns")
    (testing/assert-eq (st0 :count) 1000)
    (testing/assert (<= (st0 :last-request-size) ui/source/max-window-size))
    (testing/assert (<= (st0 :window-requests) 4))
    (testing/assert-eq get-calls 0 "zero per-row :get calls on 1000-item grid")

    # 2D move down 1 row in 5-column grid steps index 0 -> 5
    (ui/view/move-2d! view 0 1)
    (testing/assert-eq (sel-ev :index) 5 "down move in 5-column grid advances by 5")
    (testing/assert-eq (get-in sel-ev [:item :id]) 5)

    # Far jump to index 750 remains window-bounded
    (testing/assert (ui/view/select! view 750))
    (test/events/drain)
    (testing/assert-eq (sel-ev :index) 750)
    (testing/assert-eq (get-in sel-ev [:item :id]) 750)
    (def st1 (ui/view/stats view))
    (testing/assert (<= (st1 :last-request-size) ui/source/max-window-size))
    (testing/assert (<= (st1 :window-requests) 6) "bounded window requests across far jump")
    (testing/assert-eq get-calls 0)

    # Activate carries :index and :item
    (ui/view/activate! view)
    (testing/assert act-ev ":activate dispatched from grid view")
    (testing/assert-eq (act-ev :index) 750)
    (testing/assert-eq (get-in act-ev [:item :id]) 750)

    # Switch SAME view to :list preserving source and selection
    (ui/view/set! view @{:present :list})
    (test/events/drain)
    (testing/assert-eq (ui/view/present view) :list)
    (def st2 (ui/view/stats view))
    (testing/assert-eq (st2 :present) :list)
    (testing/assert-eq (get (ui/view/selection view) :index) 750)
    (ui/view/move-2d! view 0 1)
    (testing/assert-eq (sel-ev :index) 751 "down move in :list steps by 1")
    (testing/assert-eq get-calls 0)))

(defn- test-buf-alive? [b]
  (and (number? b) (not (nil? (find |(= $ b) (buf/lifecycle/list))))))

(deftest ui-grid/image-dir-grid-list-and-activation
  (def fid (frame/window/current))
  (def pid (frame/focus/pane fid))
  (def orig-bid (pane/buffer/get pid))
  (var opened-bids @[])

  (defer (do
           (ui/browser/close fid)
           (when (test-buf-alive? orig-bid)
             (pane/buffer/set pid orig-bid))
           (each ob opened-bids
             (when (and (not= ob orig-bid) (test-buf-alive? ob))
               (buf/lifecycle/destroy ob))))
    (ui/browse-images "build/test_fixtures")
    (test/events/drain)

    (def st (ui/browser/state fid))
    (testing/assert st "image browser opened")
    (def v0 (st :view))
    (def src (st :source))
    (testing/assert-eq (ui/view/present v0) :grid)
    (testing/assert-eq (ui/source/count src) 2 "only PNG images included from build/test_fixtures")

    (def it0 (ui/source/get src 0))
    (testing/assert (string/has-suffix? ".png" (or (it0 :image) "")) "image item exposes image path")
    (testing/assert (string/find "×" (or (it0 :subtitle) "")) "image item includes dimensions")

    # Toggle presentation via key handler on SAME view/source
    (testing/assert (test/input/key fid "V") "V key toggles grid <-> list")
    (test/events/drain)
    (def st2 (ui/browser/state fid))
    (testing/assert-eq (st2 :view) v0 "toggling preserves same view node")
    (testing/assert-eq (ui/view/present v0) :list "presentation toggled to :list")
    (testing/assert-eq (ui/source/count (st2 :source)) 2)

    # Activate item -> opens existing image viewer (:canvas)
    (testing/assert (test/input/key fid "RET") "RET activates selected image")
    (test/events/drain)
    (testing/assert (nil? (ui/browser/state fid)) "browser closed on activation")
    (def cur-bid (pane/buffer/get (frame/focus/pane fid)))
    (array/push opened-bids cur-bid)
    (when (test-buf-alive? image-viewer/gallery-bid)
      (array/push opened-bids image-viewer/gallery-bid))
    (testing/assert-eq (buf/state/type cur-bid) :canvas "image activation opens canvas viewer")
    (testing/assert (string/has-suffix? ".png" (or (image-viewer/state :path) ""))
                    "image viewer loaded activated image")))

(deftest ui-grid/calibre-grid-list-and-activation
  (def fid (frame/window/current))
  (def pid (frame/focus/pane fid))
  (def orig-bid (pane/buffer/get pid))
  (var s-sql nil)
  (var opened-doc-bid nil)

  (defer (do
           (ui/browser/close fid)
           (when (test-buf-alive? orig-bid)
             (pane/buffer/set pid orig-bid))
           (when (and opened-doc-bid (not= opened-doc-bid orig-bid) (test-buf-alive? opened-doc-bid))
             (buf/lifecycle/destroy opened-doc-bid))
           (when s-sql (ui/source/destroy! s-sql)))
    # Verify :sql source
    (set s-sql (ui/source/new @{:kind :sql
                                :frame fid
                                :sql "SELECT 1 AS id, 'SQL Row' AS title, 'Sub' AS subtitle"}))
    (testing/assert-eq (ui/source/count s-sql) 1)
    (testing/assert-eq ((ui/source/get s-sql 0) :title) "SQL Row")

    # Verify :calibre source + browser (:grid -> :list -> RET activates PDF document)
    (ui/browse-calibre "build/test_fixtures/calibre_mock")
    (test/events/drain)

    (def st (ui/browser/state fid))
    (testing/assert st "calibre browser opened")
    (def v0 (st :view))
    (def src (st :source))
    (testing/assert-eq (ui/view/present v0) :grid)
    (testing/assert (>= (ui/source/count src) 1) "calibre_mock book loaded")

    (def win (ui/view/window-items v0 src 0 1))
    (testing/assert-eq (length win) 1)
    (def b0 (first win))
    (testing/assert-eq (b0 :title) "Mock Calibre SICP")
    (testing/assert-eq (b0 :subtitle) "Gerald Abelson")
    (testing/assert (string/has-suffix? "/cover.jpg" (or (b0 :image) ""))
                    "calibre book exposes cover image path")
    (testing/assert-eq (get (or (os/stat (b0 :image)) @{}) :mode) :file
                       "calibre cover path exists on disk")

    (testing/assert-eq (ui/browser/toggle-present! fid) :list)
    (test/events/drain)
    (testing/assert-eq (ui/view/present v0) :list)

    (testing/assert (test/input/key fid "RET") "RET activates Calibre book")
    (test/events/drain)
    (testing/assert (nil? (ui/browser/state fid)) "browser closed on activation")
    (set opened-doc-bid (pane/buffer/get (frame/focus/pane fid)))
    (testing/assert-eq (buf/state/type opened-doc-bid) :document "book opens in document reader")
    (def dinfo (doc/state/info opened-doc-bid))
    (testing/assert (and dinfo (string/has-suffix? "Mock Calibre SICP.pdf" (or (dinfo :path) "")))
                    "document reader opened Calibre PDF")))
