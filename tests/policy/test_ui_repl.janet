# tests/policy/test_ui_repl.janet — U4a-lite :repl component, pane mount, input-position & override tests.

(deftest ui-repl/component-registered-with-doc
  (def comps (ui/component/list))
  (testing/assert (not (nil? (find |(= $ :repl) comps))) ":repl registered")
  (def spec (ui/component/get :repl))
  (testing/assert (and spec (= (spec :tier) :builtin)) ":repl registered at :builtin tier")
  (testing/assert (and (string? (get spec :doc)) (not (empty? (get spec :doc)))) ":repl has :doc")
  (def defs (get spec :props @{}))
  (testing/assert-eq (get defs :input-position) :bottom)
  (testing/assert-eq (get defs :prompt) ">")
  (testing/assert-eq (get defs :wrap) true))

(deftest ui-repl/entry-syncs-editor-model-and-eval-shares-transcript
  (def fid (frame/window/current))
  (def orig-panes (length (frame/layout/panes fid)))
  (repl/popup)
  (defer (do
           (input/normal-mode)
           (while (> (length (frame/layout/panes fid)) orig-panes)
             (pane/close-current))
           (repl/clear fid))
    (def pid (frame/focus/pane fid))
    (def bid (pane/buffer/get pid))
    (testing/assert-eq (buf/state/type bid) :repl)

    (def handles (ui/pane/nodes pid))
    (testing/assert (and handles (ui/node/alive? (handles :root))) ":repl root mounted in pane")
    (testing/assert (ui/node/alive? (handles :container)) "pane container node alive")
    (testing/assert (ui/node/alive? (handles :scroll)) ":repl :scroll alive")
    (testing/assert (ui/node/alive? (handles :text)) ":repl :text alive")
    (testing/assert (ui/node/alive? (handles :entry)) ":repl :entry alive")
    (testing/assert (ui/node/alive? (handles :prompt-bar)) ":repl :prompt-bar alive")
    (testing/assert-eq (ui/node/get (handles :prompt-lbl) :text) ">")
    (testing/assert-eq (ui/node/get (handles :entry) :editor-buffer) bid)
    (testing/assert-eq (ui/node/get (handles :text) :buffer) bid)

    # Entry change event updates EditorModel / repl/cursor/state without duplicate storage.
    (ui/node/set! (handles :entry) @{:text "(+ 1 2)"})
    (testing/assert-eq (editor/text bid) "(+ 1 2)")
    (def cst (repl/cursor/state fid))
    (testing/assert-eq (get cst :text) "(+ 1 2)")
    (testing/assert-eq (get cst :len) 7)

    # Submitting via test/repl/eval routes through :repl :activate and shares transcript buffer.
    (repl/clear fid)
    (testing/assert (test/repl/eval fid "(+ 20 22)"))
    (def hist (repl/history/text fid))
    (def tv-txt (ui/node/get (handles :text) :text))
    (testing/assert (not (nil? (string/find "[OK] 42" hist))) "eval printed [OK] 42 in transcript")
    (testing/assert-eq tv-txt hist ":text view reads the exact same transcript GtkTextBuffer")))

(deftest ui-repl/input-position-layouts-and-component-override
  (def fid (frame/window/current))
  (def orig-panes (length (frame/layout/panes fid)))
  (repl/popup)
  (defer (do
           (ui/component/unregister :repl :user)
           (input/normal-mode)
           (while (> (length (frame/layout/panes fid)) orig-panes)
             (pane/close-current))
           (repl/clear fid))
    (def pid (frame/focus/pane fid))
    (def bid (pane/buffer/get pid))

    # Default :bottom places output (:scroll) before input (:prompt-bar) vertically.
    (let [h0 (ui/pane/nodes pid)
          k0 (ui/node/children (h0 :root))]
      (testing/assert-eq (ui/node/get (h0 :root) :orientation) :vertical)
      (testing/assert (deep= k0 @[(h0 :scroll) (h0 :prompt-bar)]) ":bottom puts :scroll before :prompt-bar"))

    # :top places :prompt-bar before :scroll vertically.
    (ui/pane/set-props! pid @{:input-position :top :prompt "λ>" :wrap false})
    (let [h1 (ui/pane/nodes pid)
          k1 (ui/node/children (h1 :root))]
      (testing/assert-eq (ui/node/get (h1 :root) :orientation) :vertical)
      (testing/assert-eq (ui/node/get (h1 :prompt-lbl) :text) "λ>")
      (testing/assert-eq (ui/node/get (h1 :text) :wrap) :none)
      (testing/assert (deep= k1 @[(h1 :prompt-bar) (h1 :scroll)]) ":top puts :prompt-bar before :scroll"))

    # :left places :prompt-bar before :scroll horizontally; :right reverses.
    (ui/pane/set-props! pid @{:input-position :left})
    (let [h2 (ui/pane/nodes pid)]
      (testing/assert-eq (ui/node/get (h2 :root) :orientation) :horizontal)
      (testing/assert (deep= (ui/node/children (h2 :root)) @[(h2 :prompt-bar) (h2 :scroll)])
                       ":left puts :prompt-bar before :scroll horizontally"))

    (ui/pane/set-props! pid @{:input-position :right})
    (let [h3 (ui/pane/nodes pid)]
      (testing/assert-eq (ui/node/get (h3 :root) :orientation) :horizontal)
      (testing/assert (deep= (ui/node/children (h3 :root)) @[(h3 :scroll) (h3 :prompt-bar)])
                       ":right puts :scroll before :prompt-bar horizontally"))

    # :inline omits :prompt-bar and mounts :entry directly with :placeholder prompt.
    (ui/pane/set-props! pid @{:input-position :inline :prompt "eval>"})
    (let [h4 (ui/pane/nodes pid)]
      (testing/assert-eq (ui/node/get (h4 :root) :orientation) :vertical)
      (testing/assert (nil? (h4 :prompt-bar)) ":inline omits :prompt-bar")
      (testing/assert-eq (ui/node/get (h4 :entry) :placeholder) "eval>")
      (testing/assert (deep= (ui/node/children (h4 :root)) @[(h4 :scroll) (h4 :entry)])
                       ":inline places :scroll then :entry"))

    # Reset to default :bottom before user component override test.
    (ui/pane/set-props! pid @{:input-position :bottom :prompt ">" :wrap true})
    # User component override hot-swaps live mounted pane and unregister restores builtin.
    (def before-root (get (ui/pane/nodes pid) :root))
    (var custom-entry nil)
    (ui/component/override :repl
      @{:doc "Custom test REPL component"
        :build
        (fn [props ctx]
          (let [f (or (get ctx :frame) (get props :frame))
                b (or (get ctx :buf) (get props :buf))
                box (ui/node/new :box @{:frame f :orientation :vertical :css-class "custom-repl"})
                hdr (ui/node/new :label @{:frame f :text "CUSTOM-REPL"})
                tv (ui/node/new :text @{:frame f :buffer b :editable false})
                en (ui/node/new :entry @{:frame f :editor-buffer b :route-keys :modes})]
            (set custom-entry en)
            (ui/node/append! box hdr)
            (ui/node/append! box tv)
            (ui/node/append! box en)
            box))})
    (testing/assert (not (ui/node/alive? before-root)) "old :repl root destroyed on override")
    (def ov-nodes (ui/pane/nodes pid))
    (testing/assert (ui/node/alive? (ov-nodes :root)) "overridden :repl root mounted")
    (def ov-kids (ui/node/children (ov-nodes :root)))
    (testing/assert-eq (length ov-kids) 3)
    (testing/assert-eq (ui/node/get (first ov-kids) :text) "CUSTOM-REPL")
    (testing/assert (ui/node/alive? custom-entry) "custom entry alive")
    (ui/node/set! custom-entry @{:text "(override-ok)"})
    (testing/assert-eq (editor/text bid) "(override-ok)")

    (ui/component/unregister :repl :user)
    (def restored (ui/pane/nodes pid))
    (testing/assert (and restored (ui/node/alive? (restored :prompt-bar)))
                    "builtin :repl restored after unregister")
    (testing/assert-eq (editor/text bid) "(override-ok)"
                    "in-flight EditorModel text preserved across override/unregister")))

(deftest ui-repl/inline-completion-hover-scroll-accept-and-focus
  (def fid (frame/window/current))
  (def orig-panes (length (frame/layout/panes fid)))
  (repl/popup)
  (defer (do
           (completion/hide fid)
           (input/normal-mode)
           (while (> (length (frame/layout/panes fid)) orig-panes)
             (pane/close-current))
           (repl/clear fid))
    (def pid (frame/focus/pane fid))
    (def h (ui/pane/nodes pid))

    (testing/assert (repl/input/focus fid) "repl/input/focus succeeds")
    (testing/assert-eq (input/mode) :passthrough)

    (test/repl/text fid "doc/")
    (test/events/drain)
    (testing/assert (completion/visible? fid) "completion popup visible for doc/")
    (def st0 (test/completion/state fid))
    (testing/assert (> (st0 :count) 1) "doc/ matches multiple symbols")
    (testing/assert (<= (st0 :count) 16) "completion popup caps at 16 items")
    (testing/assert-eq (st0 :selected-idx) 0)

    (testing/assert (completion/move 1 fid) "completion/move advances selection")
    (testing/assert-eq (get (test/completion/state fid) :selected-idx) 1)
    (testing/assert (completion/move (- (st0 :count)) fid) "completion/move wraps cleanly")
    (testing/assert-eq (get (test/completion/state fid) :selected-idx) 1)

    (testing/assert (test/completion/hover fid 0) "hover shows doc popup")
    (testing/assert (completion/doc-visible? fid) "completion/doc-visible? true")
    (testing/assert (completion/doc-scroll 40 fid) "completion/doc-scroll succeeds")

    (def comp-nid (ui/frame/node fid :completion))
    (testing/assert (and (number? comp-nid) (ui/node/alive? comp-nid)) ":completion float registered")
    (def scroll-box (first (ui/node/children comp-nid)))
    (def list-box (first (ui/node/children scroll-box)))
    (def row-nodes (ui/node/children list-box))
    (testing/assert-eq (length row-nodes) (st0 :count) "row count matches candidates")

    (test/ui/emit (row-nodes 0) :click {})
    (test/events/drain)
    (testing/assert (not (completion/visible? fid)) "clicking completion row accepts and hides popup")
    (testing/assert (string/has-prefix? "doc/" (editor/text (h :buf))) "accepted symbol inserted into entry")

    (testing/assert (= :err (try (apply repl/output/append @[]) ([_ _] :err))) "0-arg repl/output/append rejects cleanly")
    (test/repl/eval fid "(for i 0 30 (repl/output/append (frame/window/current) (string \"line-\" i \"\\n\")))")
    (test/events/drain)
    (def max-before (or (ui/node/get (h :scroll) :scroll-max) 0))
    (if (> max-before 0)
      (do
        (ui/node/set! (h :scroll) @{:scroll-end true})
        (def y-end (or (ui/node/get (h :scroll) :scroll-y) 0))
        (testing/assert (> y-end 0) "scroll-end moves transcript to bottom")
        (testing/assert (repl/history/scroll -120 fid) "repl/history/scroll scrolls up")
        (def y-up (or (ui/node/get (h :scroll) :scroll-y) 0))
        (testing/assert (< y-up y-end) "repl/history/scroll decreases transcript scroll-y")
        (testing/assert (repl/history/scroll 40 fid) "repl/history/scroll scrolls down")
        (testing/assert (> (or (ui/node/get (h :scroll) :scroll-y) 0) y-up)
                        "repl/history/scroll increases transcript scroll-y"))
      (testing/assert (repl/history/scroll -120 fid) "repl/history/scroll succeeds"))
    (testing/assert (repl/input/exit fid) "repl/input/exit returns to capture mode")
    (testing/assert-eq (input/mode) :capture)))
