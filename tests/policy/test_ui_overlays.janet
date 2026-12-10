# tests/policy/test_ui_overlays.janet — U3d-lite :picker and :which-key component & shim tests.

(deftest ui-overlays/components-registered-with-doc
  (def comps (ui/component/list))
  (testing/assert (not (nil? (find |(= $ :picker) comps))) ":picker registered")
  (testing/assert (not (nil? (find |(= $ :which-key) comps))) ":which-key registered")
  (def pspec (ui/component/get :picker))
  (def wspec (ui/component/get :which-key))
  (testing/assert (and (string? (get pspec :doc)) (not (empty? (get pspec :doc)))) ":picker has :doc")
  (testing/assert (and (string? (get wspec :doc)) (not (empty? (get wspec :doc)))) ":which-key has :doc"))

(deftest ui-overlays/picker-filter-move-select-and-cancel
  (def fid (frame/window/current))
  (input/normal-mode)
  (defer (do
           (overlay/session/close)
           (input/normal-mode))
    (def catalog @[{:id "alpha" :title "Alpha Entry" :subtitle "first"}
                   {:id "beta" :title "Beta Item" :subtitle "second"}
                   {:id "betamax" :title "Betamax Reel" :subtitle "third"}])
    (var selected nil)
    (var close-count 0)
    (var highlight-count 0)
    (overlay/session/open
      {:mode :picker
       :preset :compact
       :items (fn [q]
                (let [lq (string/ascii-lower (or q ""))]
                  (if (empty? lq)
                    catalog
                    (filter |(not (nil? (string/find lq (string/ascii-lower ($ :title))))) catalog))))
       :on-highlight (fn [_it] (+= highlight-count 1))
       :on-select (fn [it] (set selected it))
       :on-close (fn [] (+= close-count 1))})
    (test/events/drain)

    (def nodes (ui/overlay/nodes fid))
    (testing/assert (and nodes (ui/node/alive? (nodes :root))) "picker component root mounted")
    (testing/assert (= (ui/float/modal fid) (nodes :root)) "picker float is modal")
    (testing/assert (= (ui/node/focused fid) (nodes :entry)) "picker entry holds focus")
    (testing/assert (= (input/mode) :passthrough) "picker switches input/mode to :passthrough")

    (def s0 (overlay/state/get))
    (testing/assert (s0 :open) "overlay open")
    (testing/assert-eq (s0 :mode) :picker)
    (testing/assert (not (s0 :prompt-visible)) "picker mode keeps prompt hidden by default")
    (testing/assert (s0 :counter-visible) "picker shows counter")
    (testing/assert-eq (s0 :count) 3)

    (each ch ["b" "e" "t" "a"]
      (testing/assert (test/input/key fid ch) (string "key failed: " ch)))
    (def s1 (overlay/state/get))
    (testing/assert-eq (s1 :query) "beta")
    (testing/assert-eq (s1 :count) 2)
    (testing/assert-eq (s1 :selected-title) "Beta Item")

    (testing/assert (test/input/key fid "DOWN"))
    (testing/assert (= highlight-count 1) "DOWN fires :on-highlight once")
    (testing/assert-eq ((overlay/state/get) :selected-title) "Betamax Reel")
    (testing/assert (test/input/key fid "UP"))
    (testing/assert-eq ((overlay/state/get) :selected-title) "Beta Item")

    (testing/assert (test/input/key fid "RET"))
    (testing/assert (not (overlay/state/open?)) "RET closes picker")
    (testing/assert (= (get selected :id) "beta") "RET selects highlighted item")
    (testing/assert-eq close-count 0 "RET does not invoke :on-close")
    (testing/assert (nil? (ui/float/modal fid)) "modal popped on close")
    (testing/assert (= (input/mode) :capture) "capture mode restored after picker closes")

    # ESC and C-g each dismiss and invoke :on-close exactly once.
    (each cancel-key ["ESC" "C-g"]
      (set close-count 0)
      (overlay/session/open
        {:mode :picker
         :preset :compact
         :items catalog
         :on-close (fn [] (+= close-count 1))})
      (testing/assert (overlay/state/open?) (string "reopen failed before " cancel-key))
      (testing/assert (test/input/key fid cancel-key) (string cancel-key " consumed"))
      (testing/assert (not (overlay/state/open?)) (string cancel-key " closed picker"))
      (testing/assert-eq close-count 1 (string cancel-key " called :on-close once")))))

(deftest ui-overlays/shims-raw-submit-and-external-source
  (def fid (frame/window/current))
  (def src (ui/source/new @{:kind :static
                             :frame fid
                             :owner fid
                             :items @[{:id "one" :title "One" :subtitle "s1"}
                                      {:id "two" :title "Two" :subtitle "s2"}]}))
  (var raw-val nil)
  (defer (do
           (overlay/session/close)
           (ui/source/destroy! src))
    (overlay/session/open
      {:mode :picker
       :source src
       :on-select (fn [v] (set raw-val v))})
    (testing/assert (overlay/state/open?))
    (testing/assert-eq ((overlay/state/get) :count) 2)
    (overlay/meta/cycle)
    (testing/assert (overlay/state/open?))
    (testing/assert (overlay/list/scroll 24))
    (testing/assert (overlay/entry/text-set "custom/raw"))
    (testing/assert-eq (overlay/entry/text) "custom/raw")
    (testing/assert (test/input/key fid "S-RET"))
    (testing/assert (not (overlay/state/open?)) "S-RET closes overlay")
    (testing/assert-eq raw-val "custom/raw" "S-RET submits raw entry text")
    (testing/assert (ui/source/alive? src) "closing picker preserves caller-owned external :source")))

(deftest ui-overlays/which-key-non-modal-flow-and-frame-cleanup
  (def fid (frame/window/current))
  (input/normal-mode)
  (defer (overlay/session/close)
    (overlay/session/open
      {:mode :key-hints
       :prompt "SPC"
       :items @[{:key "f" :hint "f" :title "+files" :group true}
                {:key "SPC" :hint "SPC" :title "command-prompt" :group false}]})
    (test/events/drain)
    (def nodes (ui/overlay/nodes fid))
    (testing/assert (and nodes (ui/node/alive? (nodes :flow))) "which-key uses :flow node")
    (testing/assert-eq (ui/node/get (nodes :flow) :kind) :flow)
    (testing/assert-eq (length (nodes :cells)) 2)
    (testing/assert (nil? (ui/float/modal fid)) "which-key stays non-modal")
    (testing/assert-eq ((overlay/state/get) :mode) :key-hints)
    (testing/assert-eq ((overlay/state/get) :count) 2)
    (testing/assert (test/input/key fid "ESC") "ESC dismisses which-key")
    (testing/assert (not (overlay/state/open?))))

  # Frame close destroys open picker session cleanly.
  (def tmp-buf (buf/lifecycle/create :text {:title "*OV-Close*" :internal true :content "tmp"}))
  (def fid2 (frame/window/new {:title "ov-tmp" :buf tmp-buf}))
  (frame/window/focus fid2)
  (overlay/session/open {:mode :picker :items @[{:id "x" :title "X"}]})
  (def r2 ((ui/overlay/nodes fid2) :root))
  (testing/assert (ui/node/alive? r2))
  (frame/window/close fid2)
  (test/events/drain)
  (buf/lifecycle/destroy tmp-buf)
  (frame/window/focus fid)
  (testing/assert (not (ui/node/alive? r2)) "frame close cleans up active picker float"))

(deftest ui-overlays/search-prompt-password-and-command
  (def fid (frame/window/current))
  (input/normal-mode)
  (defer (do
           (overlay/session/close)
           (input/normal-mode))
    # 1. :search mode: collapses list when empty, supports custom counter & :on-cancel
    (var search-cancel-cnt 0)
    (overlay/session/open
      {:mode :search
       :preset :wide
       :items @[]
       :on-cancel (fn [] (+= search-cancel-cnt 1))})
    (test/events/drain)
    (def snodes (ui/overlay/nodes fid))
    (testing/assert (and snodes (ui/node/alive? (snodes :root))) "search runs in unified Janet float")
    (testing/assert-eq ((overlay/state/get) :mode) :search)
    (testing/assert ((overlay/state/get) :counter-visible) "search shows counter")
    (testing/assert-eq (ui/node/get (snodes :counter-lbl) :text) "[0/0]")
    (testing/assert (not (ui/node/get (snodes :list-view) :visible)) "search hides list when empty")

    (overlay/items/set @[{:id "h1" :title "Match 1" :sub "p1"}
                         {:id "h2" :title "Match 2" :sub "p2"}]
                       "[2/5]")
    (test/events/drain)
    (testing/assert (ui/node/get (snodes :list-view) :visible) "search shows list when items arrive")
    (testing/assert-eq (ui/node/get (snodes :counter-lbl) :text) "[2/5]")
    (testing/assert (test/input/key fid "ESC"))
    (testing/assert-eq search-cancel-cnt 1 ":on-cancel invoked once on ESC")
    (testing/assert-eq ((overlay/state/get) :mode) :none)

    # 2. :password mode: hides initial query/counter, masks entry, submits raw
    (var pw-got nil)
    (overlay/session/open
      {:mode :password
       :query "should-be-cleared"
       :placeholder "Unlock"
       :on-select (fn [pw] (set pw-got pw))})
    (def pwn (ui/overlay/nodes fid))
    (testing/assert (ui/node/get (pwn :entry) :password) ":password masks entry")
    (testing/assert-eq (overlay/entry/text) "" ":password starts empty")
    (testing/assert (not ((overlay/state/get) :counter-visible)) ":password hides counter")
    (overlay/entry/text-set "verso123")
    (testing/assert (test/input/key fid "RET"))
    (testing/assert-eq pw-got "verso123")

    # 3. :prompt & :command modes
    (var prompt-got nil)
    (overlay/session/open
      {:mode :prompt
       :prompt "Note Title"
       :on-select (fn [txt] (set prompt-got txt))})
    (def pst (overlay/state/get))
    (testing/assert-eq (pst :mode) :prompt)
    (testing/assert (pst :prompt-visible) ":prompt shows prompt label")
    (overlay/entry/text-set "ch3")
    (overlay/selection/activate)
    (testing/assert-eq prompt-got "ch3")

    (var cmd-got nil)
    (overlay/session/open
      {:mode :command
       :items @[{:id "doc/next-page" :title "doc/next-page"}]
       :on-select (fn [it] (set cmd-got it))})
    (testing/assert-eq ((overlay/state/get) :mode) :command)
    (overlay/selection/activate)
    (testing/assert-eq (get cmd-got :id) "doc/next-page")))

(deftest ui-overlays/eval-token-tab-history-and-raw-submit
  (def fid (frame/window/current))
  (input/normal-mode)
  (def prev-hist @[;(history/list :overlay)])
  (defer (do
           (overlay/session/close)
           (history/clear :overlay)
           (each h prev-hist (history/push :overlay h))
           (input/normal-mode))
    (history/clear :overlay)
    (history/push :overlay "(+ 10 20)")
    (history/set-cursor :overlay 1)

    (def queried-tokens @[])
    (var submitted nil)
    (overlay/session/open
      {:mode :eval
       :preset :wide
       :placeholder "Eval expression"
       :items (fn [tok]
                (array/push queried-tokens tok)
                (if (= tok "doc/")
                  @[{:id "doc/next-page" :title "doc/next-page" :sub "cmd" :hint "Next page"}
                    {:id "doc/prev-page" :title "doc/prev-page" :sub "cmd" :hint "Prev page"}]
                  @[]))
       :on-select (fn [expr] (set submitted expr))})
    (test/events/drain)
    (testing/assert-eq ((overlay/state/get) :mode) :eval)

    # Typing "(+ doc/" queries only the cursor token "doc/", not full expression
    (each ch ["(" "+" "SPC" "d" "o" "c" "/"]
      (testing/assert (test/input/key fid ch) (string "eval key failed: " ch)))
    (testing/assert-eq (overlay/entry/text) "(+ doc/")
    (testing/assert-eq (last queried-tokens) "doc/" ":eval queries symbol token before cursor")
    (testing/assert-eq ((overlay/state/get) :count) 2)

    # TAB accepts selected completion in-place and places cursor right after symbol
    (testing/assert (test/input/key fid "TAB") "TAB consumed in :eval")
    (testing/assert-eq (overlay/entry/text) "(+ doc/next-page")
    (def en (get (ui/overlay/nodes fid) :entry))
    (testing/assert-eq (ui/node/get en :cursor) (length "(+ doc/next-page"))
    (testing/assert-eq ((overlay/state/get) :count) 0 "completion list cleared after TAB accept")

    # Mid-string cursor token completion preserves trailing text
    (ui/node/set! en @{:text "(+ doc/ 99)"})
    (ui/node/set! en @{:cursor 7})
    (overlay/completion/refresh)
    (testing/assert-eq ((overlay/state/get) :count) 2)
    (testing/assert (overlay/completion/accept))
    (testing/assert-eq (overlay/entry/text) "(+ doc/next-page 99)")
    (testing/assert-eq (ui/node/get en :cursor) (length "(+ doc/next-page"))

    # M-p / M-n history moves to previous entry and restores draft via (overlay/entry/text)
    (testing/assert (test/input/key fid "M-p"))
    (testing/assert-eq (overlay/entry/text) "(+ 10 20)")
    (testing/assert (test/input/key fid "M-n"))
    (testing/assert-eq (overlay/entry/text) "(+ doc/next-page 99)")

    # RET in :eval submits the raw expression string (even if completion items exist)
    (ui/node/set! en @{:text "(+ doc/"})
    (ui/node/set! en @{:cursor -1})
    (overlay/completion/refresh)
    (testing/assert (> ((overlay/state/get) :count) 0))
    (testing/assert (test/input/key fid "RET"))
    (testing/assert (not (overlay/state/open?)))
    (testing/assert-eq submitted "(+ doc/" "RET in :eval always submits raw expression")))
