# Policy test: U2a-lite source protocol, virtualized :list view & migrated OverlayPanel.

(deftest ui-views/sources-static-dir-custom
  (def fid (frame/window/current))
  (testing/assert (number? fid) "expected active frame")

  # 1. :static source + filter/sort/set!/on-change/off-change/destroy!
  (var change-count 0)
  (var static-id nil)
  (var dir-id nil)
  (var custom-id nil)
  (defer (do
           (when static-id (ui/source/destroy! static-id))
           (when dir-id (ui/source/destroy! dir-id))
           (when custom-id (ui/source/destroy! custom-id)))
    (set static-id
      (ui/source/new @{:kind :static
                       :frame fid
                       :items @[@{:id :c :title "Charlie" :subtitle "Third" :badges @["Z"] :hint "3"}
                                @{:id :a :title "Alpha" :subtitle "First" :badges @["X"] :hint "1"}
                                @{:id :b :title "Beta" :subtitle "Second" :badges @["Y"] :hint "2"}]}))
    (testing/assert (ui/source/alive? static-id) "static source alive")
    (testing/assert-eq (ui/source/count static-id) 3)
    (def it0 (ui/source/get static-id 0))
    (testing/assert-eq (it0 :title) "Charlie")
    (testing/assert-eq (it0 :subtitle) "Third")
    (testing/assert-eq (it0 :badges) @["Z"])
    (testing/assert-eq (it0 :hint) "3")
    (testing/assert-eq (length (ui/source/window static-id 1 3)) 2)

    (def sub (ui/source/on-change static-id (fn [_sid] (++ change-count))))
    (ui/source/set! static-id @{:filter (fn [it] (not= (it :id) :b))
                                :sort (fn [a b] (< (a :title) (b :title)))})
    (testing/assert-eq change-count 1)
    (testing/assert-eq (ui/source/count static-id) 2)
    (testing/assert-eq ((ui/source/get static-id 0) :title) "Alpha")
    (testing/assert-eq ((ui/source/get static-id 1) :title) "Charlie")
    (testing/assert (ui/source/off-change static-id sub))
    (ui/source/refresh static-id)
    (testing/assert-eq change-count 1)
    (testing/assert (ui/source/destroy! static-id))
    (testing/assert (not (ui/source/alive? static-id)))
    (set static-id nil)

    # 2. :dir source
    (set dir-id (ui/source/new @{:kind :dir :frame fid :path "tests/policy"}))
    (testing/assert (> (ui/source/count dir-id) 0) "dir source lists files")
    (def d0 (ui/source/get dir-id 0))
    (testing/assert (and (string? (d0 :title))
                         (string? (d0 :subtitle))
                         (indexed? (d0 :badges))
                         (string? (get-in d0 [:meta :path])))
                    "dir entry exposes normalized item schema")
    (ui/source/set! dir-id @{:filter (fn [it] (= (get-in it [:meta :name]) "test_ui_nodes.janet"))})
    (testing/assert-eq (ui/source/count dir-id) 1)
    (testing/assert-eq ((ui/source/get dir-id 0) :title) "test_ui_nodes.janet")
    (ui/source/set! dir-id @{:filter nil})

    # 3. :custom source bounded window without calling per-row :get
    (var get-calls 0)
    (set custom-id
      (ui/source/new @{:kind :custom
                       :frame fid
                       :count (fn [] 1000)
                       :window (fn [s e]
                                 (seq [i :range [s e]]
                                   @{:id i
                                     :title (string "Item " i)
                                     :subtitle (string "Sub " i)
                                     :badges @[(string "#" i)]}))
                       :get (fn [i]
                              (++ get-calls)
                              @{:id i :title (string "Item " i)})}))
    (testing/assert-eq (ui/source/count custom-id) 1000)
    (def w (ui/source/window custom-id 0 500))
    (testing/assert-eq (length w) ui/source/max-window-size "window size capped at max-window-size")
    (testing/assert-eq get-calls 0 "windowed fetch never calls per-item :get")))

(deftest ui-views/list-view-reuses-multiple-sources-and-virtualizes
  (def fid (frame/window/current))
  (var get-calls 0)
  (var sel-ev nil)
  (var act-ev nil)
  (var box nil)
  (var view nil)
  (var s-static nil)
  (var s-custom nil)
  (var s-dir nil)

  (defer (do
           (when box
             (ui/float/close box)
             (ui/node/destroy! box))
           (when s-static (ui/source/destroy! s-static))
           (when s-custom (ui/source/destroy! s-custom))
           (when s-dir (ui/source/destroy! s-dir)))
    (set s-static
      (ui/source/new @{:kind :static
                       :frame fid
                       :items @[@{:id :s0 :title "Static Zero" :subtitle "Sub 0" :badges @["A"] :hint "h0"}
                                @{:id :s1 :title "Static One" :subtitle "Sub 1" :badges @["B"] :hint "h1"}
                                @{:id :s2 :title "Static Two" :subtitle "Sub 2" :badges @["C"] :hint "h2"}]}))
    (set s-custom
      (ui/source/new @{:kind :custom
                       :frame fid
                       :count (fn [] 1000)
                       :window (fn [s e]
                                 (seq [i :range [s e]]
                                   @{:id i
                                     :title (string "Virtual " i)
                                     :subtitle (string "Row " i)
                                     :badges @[(if (= (mod i 2) 0) "EVEN" "ODD")]
                                     :hint (string "k" i)}))
                       :get (fn [i]
                              (++ get-calls)
                              @{:id i :title (string "Virtual " i)})}))
    (set s-dir (ui/source/new @{:kind :dir :frame fid :path "tests/policy"}))

    (set box (ui/node/new :box @{:frame fid :orientation :vertical :spacing 4}))
    (set view
      (ui/view/new @{:present :list
                     :frame fid
                     :source s-static
                     :max-height 240
                     :expand true
                     :select (fn [ev] (set sel-ev ev))
                     :activate (fn [ev] (set act-ev ev))}))
    (ui/node/append! box view)
    (ui/float/open fid box @{:anchor :top :offset [0 48] :width 420 :max-height 280 :z 125 :modal false})
    (var r0 nil)
    (for _ 0 25
      (test/events/drain)
      (set r0 (ui/view/rect view))
      (when (and r0 (> (r0 :w) 0) (> (r0 :h) 0)) (break))
      (os/sleep 0.01))

    # First source: :static
    (testing/assert (ui/node/alive? view) "view node alive")
    (testing/assert (and r0 (> (r0 :w) 0) (> (r0 :h) 0)) "view allocated non-empty rect")
    (def sel0 (ui/view/selection view))
    (testing/assert-eq (sel0 :index) 0)
    (testing/assert-eq (get-in sel0 [:item :id]) :s0)

    # Swap SAME view to second source: 1,000-item :custom
    (def req-before (get (ui/view/stats view) :window-requests))
    (ui/view/set! view @{:source s-custom})
    (test/events/drain)
    (def st1 (ui/view/stats view))
    (testing/assert-eq (st1 :count) 1000)
    (testing/assert (<= (st1 :last-request-size) ui/source/max-window-size) "initial fetch bounded")
    (testing/assert (<= (- (st1 :window-requests) req-before) 4) "initial fetch uses a single window")
    (testing/assert-eq get-calls 0 "zero per-row :get calls on 1000-item custom source")

    # Select far index 750 and verify bounded window + :select event payload
    (testing/assert (ui/view/select! view 750))
    (test/events/drain)
    (testing/assert sel-ev ":select event dispatched")
    (testing/assert-eq (sel-ev :index) 750)
    (testing/assert-eq (get-in sel-ev [:item :id]) 750)
    (testing/assert-eq (get-in sel-ev [:item :title]) "Virtual 750")
    (def st2 (ui/view/stats view))
    (testing/assert (<= (st2 :last-request-size) ui/source/max-window-size) "far jump window bounded")
    (testing/assert (<= (- (st2 :window-requests) req-before) 6) "far jump bounded window requests")
    (testing/assert-eq get-calls 0 "far jump still makes zero per-row :get calls")

    # Move within window & activate
    (ui/view/move! view 1)
    (testing/assert-eq (sel-ev :index) 751)
    (ui/view/activate! view)
    (testing/assert act-ev ":activate event dispatched")
    (testing/assert-eq (act-ev :index) 751)
    (testing/assert-eq (get-in act-ev [:item :id]) 751)

    # Swap SAME view to third source: :dir
    (ui/view/set! view @{:source s-dir})
    (test/events/drain)
    (def st3 (ui/view/stats view))
    (testing/assert (> (st3 :count) 0))
    (testing/assert-eq (st3 :count) (ui/source/count s-dir))
    (testing/assert-eq ((ui/view/selection view) :index) 0)))

(deftest ui-views/overlay-picker-real-source-and-explicit-source
  (def fid (frame/window/current))
  (var custom-src nil)
  (defer (do
           (when (overlay/state/open?) (overlay/session/close))
           (when custom-src (ui/source/destroy! custom-src)))
    # 1. Real picker: command-prompt candidate source through migrated OverlayPanel
    (command-prompt)
    (testing/assert (overlay/state/open?) "command-prompt opened")
    (def st0 (overlay/state/get))
    (testing/assert (> (st0 :count) 20) "command-prompt populated")
    (testing/assert-eq (st0 :selected-idx) 0)

    (each ch ["o" "p" "e" "n"]
      (testing/assert (test/input/key fid ch)))
    (def st1 (overlay/state/get))
    (testing/assert-eq (st1 :query) "open")
    (testing/assert (and (> (st1 :count) 1) (< (st1 :count) (st0 :count)))
                    "typing narrows command-prompt items")
    (testing/assert (test/input/key fid "C-n"))
    (def st2 (overlay/state/get))
    (testing/assert-eq (st2 :selected-idx) 1 "C-n advances selection in migrated overlay list")
    (testing/assert (not= (st2 :selected-title) (st1 :selected-title)))
    (overlay/session/close)
    (testing/assert (not (overlay/state/open?)))

    # 2. Explicit :source passed to overlay/session/open with :on-change filter & RET activation
    (var picked nil)
    (set custom-src
      (ui/source/new @{:kind :static
                       :frame fid
                       :items @[@{:id :a :title "Alpha" :subtitle "First"}
                                @{:id :b :title "Beta" :subtitle "Second"}
                                @{:id :g :title "Aloha" :subtitle "Third"}]}))
    (overlay/session/open
      @{:mode :picker
        :preset :compact
        :source custom-src
        :on-change (fn [q]
                     (def ql (string/ascii-lower q))
                     (ui/source/set! custom-src
                       @{:filter (if (empty? ql)
                                   nil
                                   (fn [it]
                                     (not (nil? (string/find ql (string/ascii-lower (it :title)))))))}))
        :on-select (fn [it] (set picked it))})
    (testing/assert (overlay/state/open?) "explicit-source overlay opened")
    (testing/assert-eq ((overlay/state/get) :count) 3)
    (testing/assert (test/input/key fid "l"))
    (def ost (overlay/state/get))
    (testing/assert-eq (ost :count) 2 "filtering explicit :source keeps Alpha and Aloha")
    (testing/assert (test/input/key fid "C-n"))
    (testing/assert-eq ((overlay/state/get) :selected-idx) 1)
    (testing/assert (test/input/key fid "RET"))
    (testing/assert (not (overlay/state/open?)) "RET activates and closes overlay")
    (testing/assert picked "on-select received activated item")
    (testing/assert-eq (picked :id) :g)))
