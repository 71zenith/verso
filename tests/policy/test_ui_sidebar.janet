# Policy test: U3c-lite :sidebar Janet component over static source and :list view.

(deftest ui-sidebar/flatten-selection-reuse-width-empty-and-collapse
  (def fid (frame/window/current))
  (testing/assert (number? fid) "expected active frame")
  (def orig-w (max 180 (min 640 (math/round (or (get-opt :ui/chrome/sidebar-width 260) 260)))))
  (ui/sidebar/set fid :none nil)

  (defer (do
           (ui/sidebar/set fid :none nil)
           (ui/sidebar/width-set fid orig-w))
    (def sb (ui/sidebar/nodes fid))
    (testing/assert (table? sb) "sidebar child handles accessible")
    (testing/assert (and (number? (sb :root)) (ui/node/alive? (sb :root))) ":sidebar root alive")
    (testing/assert (not (nil? (find |(= $ (sb :root)) (ui/region/get fid :left)))) ":sidebar mounted in :left")
    (testing/assert-eq ((frame/chrome/state fid) :sidebar) false "sidebar starts hidden")

    (def nested
      @[@{:title "Part I"
          :page 1
          :children @[@{:title "Chapter 1"
                        :page 2
                        :meta "ii"
                        :children @[@{:title "Section 1.1" :page 3}]}]}])

    (ui/sidebar/set fid :toc nested 1)
    (test/events/drain)

    (testing/assert-eq ((frame/chrome/state fid) :sidebar) true "sidebar opens on :toc")
    (testing/assert-eq (ui/node/get (sb :header) :text) "CONTENTS")
    (testing/assert-eq (ui/source/count (sb :source)) 3 "flattened 3 TOC entries")

    (def r0 (ui/source/get (sb :source) 0))
    (def r1 (ui/source/get (sb :source) 1))
    (def r2 (ui/source/get (sb :source) 2))
    (testing/assert-eq (r0 :title) "Part I")
    (testing/assert-eq (get-in r0 [:raw :depth]) 0)
    (testing/assert-eq (r0 :indent) 0)
    (testing/assert-eq (r0 :hint) "1")
    (testing/assert-eq (r1 :title) "Chapter 1")
    (testing/assert-eq (get-in r1 [:raw :depth]) 1)
    (testing/assert-eq (r1 :indent) 16)
    (testing/assert-eq (r1 :hint) "ii")
    (testing/assert-eq (r2 :title) "Section 1.1")
    (testing/assert-eq (get-in r2 [:raw :depth]) 2)
    (testing/assert-eq (r2 :indent) 32)
    (testing/assert-eq (get-in r2 [:raw :page]) 3)
    (testing/assert-eq (r2 :hint) "3")
    (testing/assert-eq (get (ui/view/selection (sb :view)) :index) 1 "active index selected")

    # Changing only active-idx selects without rebuilding/re-fetching window
    (def reqs-before (get (ui/view/stats (sb :view)) :window-requests))
    (ui/sidebar/set fid :toc nested 2)
    (testing/assert-eq (get (ui/view/selection (sb :view)) :index) 2 "active index updated in place")
    (testing/assert-eq (get (ui/view/stats (sb :view)) :window-requests) reqs-before
                       "selection update reuses existing list items")

    (ui/sidebar/set fid :toc nested -1)
    (testing/assert (nil? (ui/view/selection (sb :view))) "negative active index clears selection")

    # :search mode updates header & hint
    (ui/sidebar/set fid :search @[@{:snippet "Match" :page 3 :meta "p.3"}] 0)
    (testing/assert-eq (ui/node/get (sb :header) :text) "SEARCH RESULTS")
    (testing/assert-eq ((ui/source/get (sb :source) 0) :title) "Match")
    (testing/assert-eq ((ui/source/get (sb :source) 0) :hint) "p.3")

    # Empty TOC shows empty sidebar cleanly
    (ui/sidebar/set fid :toc @[] -1)
    (testing/assert-eq ((frame/chrome/state fid) :sidebar) true)
    (testing/assert-eq (ui/source/count (sb :source)) 0)

    # Width clamping [180..640]
    (ui/sidebar/width-set fid 100)
    (testing/assert-eq (ui/node/get (sb :root) :width) 180)
    (ui/sidebar/width-set fid 340)
    (testing/assert-eq (ui/node/get (sb :root) :width) 340)
    (ui/sidebar/width-set fid 9999)
    (testing/assert-eq (ui/node/get (sb :root) :width) 640)

    # :none collapses sidebar cleanly without destroying frame or component
    (ui/sidebar/set fid :none nil)
    (testing/assert-eq ((frame/chrome/state fid) :sidebar) false)
    (testing/assert-eq (ui/node/get (sb :root) :visible) false)
    (testing/assert-eq (ui/source/count (sb :source)) 0)
    (testing/assert (ui/node/alive? (sb :root)) "collapsed sidebar component stays alive")))

(deftest ui-sidebar/activation-focus-zen-and-frame-close
  (def fid1 (frame/window/current))
  (def prev-zen-fs (get-opt :ui/navigation/zen-fullscreen true))
  (def tb (buf/lifecycle/create :text {:title "*U3c-NonDoc*" :internal true :content "non-doc"}))
  (var fid2 (frame/window/new {:title "u3c-sidebar" :buf tb}))
  (var pdf-bid nil)

  (defer (do
           (set-opt :ui/navigation/zen-fullscreen prev-zen-fs)
           (when (number? fid2)
             (try (frame/window/close fid2) ([_ _] nil))
             (set fid2 nil))
           (test/events/drain)
           (when (number? pdf-bid)
             (try (buf/lifecycle/destroy pdf-bid) ([_ _] nil)))
           (try (buf/lifecycle/destroy tb) ([_ _] nil))
           (when (number? fid1)
             (ui/toast/clear! fid1)))
    (testing/assert (number? fid2) "created isolated second frame")
    (test/events/drain)
    (def pid2 (frame/focus/pane fid2))
    (def sb (ui/sidebar/nodes fid2))
    (testing/assert (table? sb) "fid2 sidebar handles accessible")

    # Activating entry on non-document buffer does not crash and keeps sidebar open
    (ui/sidebar/set fid2 :toc @[{:title "NonDoc" :page 2}] 0)
    (ui/view/activate! (sb :view) 0)
    (test/events/drain)
    (testing/assert-eq ((frame/chrome/state fid2) :sidebar) true)

    # Document buffer: activation jumps to target page and returns focus to document pane
    (set pdf-bid (doc/lifecycle/open "build/test_fixtures/sample.pdf"))
    (testing/assert (number? pdf-bid) "opened sample.pdf")
    (pane/buffer/set pid2 pdf-bid)
    (doc/navigation/goto pdf-bid 1)
    (ui/sidebar/set fid2 :toc @[{:title "Page 1" :page 1} {:title "Page 2" :page 2}] 0)
    (test/events/drain)

    (ui/node/focus! (sb :view))
    (testing/assert-eq (ui/node/focused fid2) (sb :view) "sidebar view gained node focus")
    (ui/view/activate! (sb :view) 1)
    (test/events/drain)
    (testing/assert-eq ((doc/state/info pdf-bid) :page) 2 "activation navigated document to page 2")
    (testing/assert-eq (pane/focus/current) pid2 "activation kept document pane focused")
    (testing/assert (nil? (ui/node/focused fid2)) "activation cleared non-pane node focus")

    # Zen mode hides sidebar and restores it when toggled back off
    (set-opt :ui/navigation/zen-fullscreen false)
    (put ui/sidebar-state fid2 true)
    (ui/toggle-zen fid2)
    (test/events/drain)
    (testing/assert-eq ((frame/chrome/state fid2) :sidebar) false "zen mode hides sidebar")
    (ui/toggle-zen fid2)
    (test/events/drain)
    (testing/assert-eq ((frame/chrome/state fid2) :sidebar) true "exiting zen mode restores sidebar")

    # Closing frame destroys sidebar subtree, view, and backing source
    (def sb-root (sb :root))
    (def sb-view (sb :view))
    (def sb-src (sb :source))
    (def closing-fid fid2)
    (set fid2 nil)
    (frame/window/close closing-fid)
    (test/events/drain)
    (testing/assert (not (ui/node/alive? sb-root)) "frame close destroys :sidebar root")
    (testing/assert (not (ui/node/alive? sb-view)) "frame close destroys :sidebar view")
    (testing/assert (not (ui/source/alive? sb-src)) "frame close destroys :sidebar source")))
