#!/usr/bin/env bash
# tests/test_policy_events.sh — M6 C++ hook dispatch, event surface, and buffer close policy tests.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-events"
UI_IPC_REPORT_NAME="test_policy_events.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"

start_daemon
ev '(ipc/open-default)' >/dev/null

check "M6-T1: hook fired before VM init is ignored cleanly" '(do
  (assert (true? (test/hook/pre-init-ignored?)) "pre-init hook should be ignored")
  (> (hook/dispatch-count) 0))'

check "M6-T1: hook/dispatch-count increments by exactly 1 per event" '(do
  (hook/clear :on-m6-t1-count)
  (var hits @[])
  (hook/add :on-m6-t1-count :rec (fn [a b] (array/push hits [a b])))
  (defer (hook/clear :on-m6-t1-count)
    (def c0 (hook/dispatch-count))
    (assert (true? (test/hook/fire :on-m6-t1-count "x" 7)))
    (def c1 (hook/dispatch-count))
    (assert (= (- c1 c0) 1) (string "expected delta 1, got " (- c1 c0)))
    (def b (buf/lifecycle/create :text {:title "m6-t1-cnt"}))
    (def c2 (hook/dispatch-count))
    (assert (= (- c2 c1) 1) (string "expected buffer-create delta 1, got " (- c2 c1)))
    (buf/lifecycle/destroy b)
    (deep= hits @[["x" 7]])))'

check "M6-T1: throwing handler does not abort C++ caller or next handler and fires :on-error once" '(do
  # Ensure lazy *Warnings* buffer is already created before measuring dispatch delta.
  (errors/warnings-buffer-id)
  (hook/clear :on-m6-t1-err)
  (var err-count 0)
  (var second-seen @[])
  (hook/add :on-error :m6-t1-err-cnt (fn [& _] (+= err-count 1)) {:priority 90})
  (hook/add :on-m6-t1-err :first-throws (fn [_x] (error "boom-m6-t1")) {:priority 10})
  (hook/add :on-m6-t1-err :second-runs (fn [x] (array/push second-seen x)) {:priority 20})
  (defer (do
           (hook/clear :on-m6-t1-err)
           (hook/remove :on-error :m6-t1-err-cnt))
    (def c0 (hook/dispatch-count))
    (def res (test/hook/fire :on-m6-t1-err 42))
    (def c1 (hook/dispatch-count))
    (assert (true? res) "C++ caller should return cleanly after isolated handler failure")
    (assert (deep= second-seen @[42]) "second handler should still receive payload")
    (assert (= err-count 1) (string "expected 1 :on-error notification, got " err-count))
    (assert (= (- c1 c0) 1) (string "expected dispatch-count delta 1, got " (- c1 c0)))
    true))'

check "M6-T1: throwing :on-error handler and failing hook/run do not recurse or unwind across C++" '(do
  (hook/clear :on-m6-t1-nested)
  (var err-calls 0)
  (hook/add :on-error :m6-t1-throwing-err
    (fn [& _]
      (+= err-calls 1)
      (error "on-error-nested-boom"))
    {:priority 95})
  (hook/add :on-m6-t1-nested :boom (fn [] (error "outer-hook-boom")))
  (def orig-binding (get (curenv) (quote hook/run)))
  (defer (do
           (put (curenv) (quote hook/run) orig-binding)
           (hook/clear :on-m6-t1-nested)
           (hook/remove :on-error :m6-t1-throwing-err))
    (assert (true? (test/hook/fire :on-m6-t1-nested)))
    (assert (= err-calls 1) (string "expected non-recursive :on-error call count 1, got " err-calls))
    # Also exercise call_hook_global pcall failure when hook/run itself throws
    (put (curenv) (quote hook/run) @{:value (fn [& _] (error "hook-runner-boom"))})
    (def c0 (hook/dispatch-count))
    (def res (test/hook/fire :on-m6-t1-runner-fail 1))
    (def c1 (hook/dispatch-count))
    (assert (false? res) "call_hook_global must return false on runner failure without throwing")
    (assert (= (- c1 c0) 1))
    (assert (= err-calls 2) (string "expected runner failure to report once, got " err-calls))
    true))'

cp "$FIXTURES/sample.pdf" "$TMP_ROOT/m6_order.pdf"

check "M6-T2: hook/define declares all new M6 events" '(do
  (each ev [:on-frame-focus :on-frame-resize :on-pane-focus :on-pane-layout
            :on-buffer-attach :on-buffer-detach :on-before-buffer-close
            :on-doc-load :on-doc-load-error :on-zoom :on-scroll
            :on-key-raw :on-command-error]
    (def d (hook/describe ev))
    (assert (true? (d :defined?)) (string "missing hook/define for " ev)))
  true)'

check "M6-T2: open, load, attach, page-turn, close ordering and doc load error" '(do
  (def events @[])
  (each ev [:on-buffer-create :on-doc-open :on-doc-load :on-doc-load-error
            :on-buffer-attach :on-page-turn :on-before-buffer-close
            :on-buffer-detach :on-buf-close :on-doc-close]
    (hook/add ev :m6-t2-rec (fn [& args] (array/push events [ev ;args])) {:priority 5}))
  (def fid (frame/window/current))
  (def pid (frame/focus/pane fid))
  (def orig-buf (pane/buffer/get pid))
  (defer (do
           (each ev [:on-buffer-create :on-doc-open :on-doc-load :on-doc-load-error
                     :on-buffer-attach :on-page-turn :on-before-buffer-close
                     :on-buffer-detach :on-buf-close :on-doc-close]
             (hook/remove ev :m6-t2-rec))
           (when (find |(= $ orig-buf) (buf/lifecycle/list)) (pane/buffer/set pid orig-buf)))
    (def err-open (try (doc/lifecycle/open "/nonexistent/verso-m6-missing.pdf") ([e _] [:threw e])))
    (assert (indexed? err-open))
    (def err-ev (find |(= ($ 0) :on-doc-load-error) events))
    (assert err-ev "expected :on-doc-load-error event")
    (assert (nil? (err-ev 1)) "failed open should pass nil bid")
    (assert (= (err-ev 2) "/nonexistent/verso-m6-missing.pdf"))
    (assert (and (string? (err-ev 3)) (not (empty? (err-ev 3)))))

    (def bid (doc/lifecycle/open "'"$TMP_ROOT"'/m6_order.pdf"))
    (assert (number? bid))
    (pane/buffer/set pid bid)
    (doc/navigation/goto bid 2)
    (test/events/drain)
    (assert (= (length (frame/layout/panes fid)) 1))
    (buf/lifecycle/destroy bid)
    (test/events/drain)

    (def for-bid (filter |(and (> (length $) 1) (= ($ 1) bid)) events))
    (def names (map |($ 0) for-bid))
    (def expected-seq [:on-buffer-create :on-doc-open :on-doc-load
                       :on-buffer-attach :on-page-turn
                       :on-before-buffer-close :on-buffer-detach
                       :on-buf-close :on-doc-close])
    (var prev -1)
    (each want expected-seq
      (var found nil)
      (for i (max 0 (+ prev 1)) (length names)
        (when (= (names i) want)
          (set found i)
          (break)))
      (assert found (string "missing/out-of-order event " want " in " (string/format "%q" names)))
      (set prev found))
    (def turn-ev (find |(= ($ 0) :on-page-turn) for-bid))
    (assert (= (turn-ev 2) 2) (string "expected page 2, got " (turn-ev 2)))
    true))'

check "M6-T2: buffer attach/detach, zoom, and coalesced frame-resize & scroll" '(do
  (def events @[])
  (each ev [:on-buffer-attach :on-buffer-detach :on-zoom :on-scroll :on-frame-resize]
    (hook/add ev :m6-t2-coal (fn [& args] (array/push events [ev ;args])) {:priority 5}))
  (def fid (frame/window/current))
  (def pid (frame/focus/pane fid))
  (def orig-buf (pane/buffer/get pid))
  (def prev-smooth (get-opt :ui/navigation/smooth-scroll true))
  (set-opt :ui/navigation/smooth-scroll false)
  (test/events/drain)
  (array/clear events)

  (def b1 (buf/lifecycle/create :text {:title "M6-ATT-1" :content "a"}))
  (def b2 (buf/lifecycle/create :text {:title "M6-ATT-2" :content "b"}))
  (def doc-bid (doc/lifecycle/open "'"$TMP_ROOT"'/m6_order.pdf"))
  (defer (do
           (each ev [:on-buffer-attach :on-buffer-detach :on-zoom :on-scroll :on-frame-resize]
             (hook/remove ev :m6-t2-coal))
           (set-opt :ui/navigation/smooth-scroll prev-smooth)
           (when (find |(= $ orig-buf) (buf/lifecycle/list)) (pane/buffer/set pid orig-buf))
           (buf/lifecycle/destroy doc-bid)
           (buf/lifecycle/destroy b1)
           (buf/lifecycle/destroy b2))
    (pane/buffer/set pid b1)
    (pane/buffer/set pid b2)
    (assert (find |(and (= ($ 0) :on-buffer-attach) (= ($ 1) b1) (= ($ 2) pid)) events) "b1 attached")
    (assert (find |(and (= ($ 0) :on-buffer-detach) (= ($ 1) b1) (= ($ 2) pid)) events) "b1 detached")
    (assert (find |(and (= ($ 0) :on-buffer-attach) (= ($ 1) b2) (= ($ 2) pid)) events) "b2 attached")

    # Coalesced frame resize
    (test/events/drain)
    (array/clear events)
    (test/frame/resize fid 910 710)
    (test/frame/resize fid 920 720)
    (test/frame/resize fid 930 730)
    (test/frame/resize fid 940 740)
    (test/frame/resize fid 950 750)
    (test/events/drain)
    (def resizes (filter |(= ($ 0) :on-frame-resize) events))
    (assert (= (length resizes) 1) (string "expected 1 coalesced resize event, got " (length resizes)))
    (assert (deep= (resizes 0) [:on-frame-resize fid 950 750])
            (string "unexpected resize payload: " (string/format "%q" (resizes 0))))

    # Document zoom + coalesced scroll
    (pane/buffer/set pid doc-bid)
    (test/events/drain)
    (array/clear events)
    (doc/zoom/set doc-bid 1.5)
    (def zooms (filter |(= ($ 0) :on-zoom) events))
    (assert (= (length zooms) 1))
    (assert (= ((zooms 0) 1) doc-bid))
    (assert (< (math/abs (- ((zooms 0) 2) 1.5)) 0.001))

    (array/clear events)
    (for _ 0 5 (doc/navigation/scroll doc-bid 0 40 {:smooth false}))
    (test/events/drain)
    (def scrolls (filter |(= ($ 0) :on-scroll) events))
    (assert (= (length scrolls) 1) (string "expected 1 coalesced scroll event, got " (length scrolls)))
    (assert (= ((scrolls 0) 1) doc-bid))
    (assert (> ((scrolls 0) 3) 0) (string "expected y > 0, got " ((scrolls 0) 3)))
    true))'

check "M6-T2: pane focus/layout, frame focus, observational :on-key-raw, and :on-command-error" '(do
  (def events @[])
  (each ev [:on-pane-focus :on-pane-layout :on-frame-focus :on-key-raw :on-command-error]
    (hook/add ev :m6-t2-ui (fn [& args] (array/push events [ev ;args])) {:priority 5}))
  # Test that :on-key-raw returning truthy still lets input/handle process the key
  (hook/add :on-key-raw :m6-t2-consume-attempt (fn [_fid _k] true) {:priority 1})
  (var cmd-ran 0)
  (commands/register "test/m6-raw-key-cmd" "M6 test cmd" (fn [] (+= cmd-ran 1) true))
  (commands/register "test/m6-boom-cmd" "M6 throwing cmd" (fn [] (error "m6-cmd-boom")))
  (def orig-f9 (get modes/global-map "F9"))
  (put modes/global-map "F9" "test/m6-raw-key-cmd")

  (def f1 (frame/window/current))
  (def p1 (frame/focus/pane f1))
  (var f2 nil)
  (defer (do
           (each ev [:on-pane-focus :on-pane-layout :on-frame-focus :on-key-raw :on-command-error]
             (hook/remove ev :m6-t2-ui))
           (hook/remove :on-key-raw :m6-t2-consume-attempt)
           (put modes/global-map "F9" orig-f9)
           (put commands/registry "test/m6-raw-key-cmd" nil)
           (put commands/registry "test/m6-boom-cmd" nil)
           (when (and f2 (find |(= $ f2) (frame/window/list)))
             (frame/window/close f2)
             (test/events/drain))
           (frame/window/focus f1)
           (pane/layout/close-others p1))
    # Pane split, balance, close -> :on-pane-layout + :on-pane-focus
    (def p2 (pane/layout/split p1 :horizontal))
    (assert (number? p2))
    (pane/layout/balance f1)
    (pane/layout/close p2)
    (assert (>= (length (filter |(and (= ($ 0) :on-pane-layout) (= ($ 1) f1)) events)) 3))
    (assert (find |(and (= ($ 0) :on-pane-focus) (= ($ 1) p2)) events) "p2 focus recorded")
    (assert (find |(and (= ($ 0) :on-pane-focus) (= ($ 1) p1)) events) "p1 refocus recorded")

    # Frame focus switch
    (def b-f2 (buf/lifecycle/create :text {:title "M6-F2"}))
    (set f2 (frame/window/new {:title "M6-F2" :buf b-f2}))
    (frame/window/focus f1)
    (frame/window/close f2)
    (set f2 nil)
    (test/events/drain)
    (buf/lifecycle/destroy b-f2)
    (assert (find |(and (= ($ 0) :on-frame-focus) (= ($ 1) f1)) events) "f1 focus recorded")

    # :on-key-raw observational only
    (array/clear events)
    (assert (true? (test/input/key f1 "F9")) "key should still be consumed by input/handle")
    (assert (= cmd-ran 1) "command bound to F9 should execute even when :on-key-raw returns true")
    (def raw-f9 (find |(and (= ($ 0) :on-key-raw) (= ($ 1) f1) (= ($ 2) "F9")) events))
    (assert raw-f9 "expected :on-key-raw event with [fid key]")

    # :on-command-error fires once on command error and unknown command
    (array/clear events)
    (commands/run "test/m6-boom-cmd")
    (def boom-errs (filter |(and (= ($ 0) :on-command-error) (= ($ 1) "test/m6-boom-cmd")) events))
    (assert (= (length boom-errs) 1) (string "expected 1 command-error event, got " (length boom-errs)))
    (assert (string/find "m6-cmd-boom" ((boom-errs 0) 2)))

    (commands/run "test/m6-missing-cmd")
    (def miss-errs (filter |(and (= ($ 0) :on-command-error) (= ($ 1) "test/m6-missing-cmd")) events))
    (assert (= (length miss-errs) 1) (string "expected 1 unknown-cmd error event, got " (length miss-errs)))
    true))'

check "M6-T3: MRU replacement, last-buffer library fallback, and :ui/close/keep-empty" '(do
  (each bid (buf/lifecycle/list)
    (when (not (buf/state/internal? bid)) (buf/lifecycle/destroy bid)))
  (def fid (frame/window/current))
  (def pid (frame/focus/pane fid))
  (def orig-buf (pane/buffer/get pid))
  (def orig-keep (get-opt :ui/close/keep-empty false))
  (set-opt :ui/close/keep-empty false)

  (def b-old (buf/lifecycle/create :text {:title "M6-MRU-OLD"}))
  (def b-mid (buf/lifecycle/create :text {:title "M6-MRU-MID"}))
  (def b-cur (buf/lifecycle/create :text {:title "M6-MRU-CUR"}))
  (def b-bg  (buf/lifecycle/create :text {:title "M6-BG"}))
  (defer (do
           (set-opt :ui/close/keep-empty orig-keep)
           (each bid @[b-old b-mid b-cur b-bg]
             (when (find |(= $ bid) (buf/lifecycle/list))
               (try (buf/lifecycle/destroy bid) ([_ _] nil))))
           (when (find |(= $ orig-buf) (buf/lifecycle/list))
             (pane/buffer/set pid orig-buf)))
    (pane/buffer/set pid b-old)
    (pane/buffer/set pid b-mid)
    (pane/buffer/set pid b-cur)
    # Closing b-cur replaces with b-mid (most recently used in same pane), not b-old or b-bg
    (assert (true? (buf/lifecycle/destroy b-cur)))
    (assert (= (pane/buffer/get pid) b-mid) "expected MRU replacement b-mid")

    # Direct buf/replacement wrapper returns next MRU candidate b-old
    (assert (= (buf/replacement b-mid) b-old) "expected buf/replacement wrapper to return b-old")

    # Remove remaining non-internal buffers until closing the last one -> *Library*
    (buf/lifecycle/destroy b-old)
    (buf/lifecycle/destroy b-bg)
    (assert (true? (buf/lifecycle/destroy b-mid)))
    (def lib-bid (pane/buffer/get pid))
    (assert (number? lib-bid) "last buffer close should populate pane with *Library*")
    (assert (= (buf/state/title lib-bid) "*Library*"))

    # With :ui/close/keep-empty true, closing last non-internal buffer leaves pane empty
    (set-opt :ui/close/keep-empty true)
    (def b-last (buf/lifecycle/create :text {:title "M6-EMPTY"}))
    (pane/buffer/set pid b-last)
    (assert (true? (buf/lifecycle/destroy b-last)))
    (assert (nil? (pane/buffer/get pid)) "expected empty pane when :ui/close/keep-empty is true")
    true))'

check "M6-T3: close policy :cancel, :hide, self-replacement guard, and throwing policy isolation" '(do
  (def fid (frame/window/current))
  (def pid (frame/focus/pane fid))
  (def orig-buf (pane/buffer/get pid))
  (def orig-pol (get (curenv) (quote buffer/close-policy)))
  (def b1 (buf/lifecycle/create :text {:title "M6-POL-1"}))
  (var closed-events @[])
  (var seen-reasons @[])
  (var err-cnt 0)
  (hook/add :on-buf-close :m6-t3-close (fn [bid] (array/push closed-events bid)))
  (hook/add :on-error :m6-t3-err (fn [& _] (+= err-cnt 1)) {:priority 90})
  (pane/buffer/set pid b1)
  (defer (do
           (put (curenv) (quote buffer/close-policy) orig-pol)
           (hook/remove :on-buf-close :m6-t3-close)
           (hook/remove :on-error :m6-t3-err)
           (when (find |(= $ b1) (buf/lifecycle/list))
             (try (buf/lifecycle/destroy b1) ([_ _] nil)))
           (when (find |(= $ orig-buf) (buf/lifecycle/list))
             (pane/buffer/set pid orig-buf)))
    # 1. :cancel keeps buffer open and forwards reason
    (put (curenv) (quote buffer/close-policy)
         @{:value (fn [bid reason] (array/push seen-reasons [bid reason]) @{:action :cancel})})
    (assert (false? (buf/lifecycle/destroy b1 :replace)))
    (assert (find |(= $ b1) (buf/lifecycle/list)) "canceled close must keep buffer alive")
    (assert (= (pane/buffer/get pid) b1) "canceled close must stay in pane")
    (assert (empty? (filter |(= $ b1) closed-events)) "canceled close must not fire :on-buf-close")
    (assert (deep= seen-reasons @[[b1 :replace]]))

    # 2. :hide detaches buffer from pane while keeping buffer alive
    (put (curenv) (quote buffer/close-policy)
         @{:value (fn [_bid _reason] @{:action :hide})})
    (assert (false? (buf/lifecycle/destroy b1)))
    (assert (nil? (pane/buffer/get pid)) ":hide must detach buffer from pane")
    (assert (find |(= $ b1) (buf/lifecycle/list)) ":hide must keep buffer alive")

    # 3. Self-replacement is rejected cleanly -> degrades to :close
    (pane/buffer/set pid b1)
    (put (curenv) (quote buffer/close-policy)
         @{:value (fn [bid _reason] @{:action :replace :replacement bid})})
    (assert (true? (buf/lifecycle/destroy b1)))
    (assert (nil? (find |(= $ b1) (buf/lifecycle/list))) "self-replacement must close cleanly")
    (assert (nil? (pane/buffer/get pid)))

    # 4. Throwing policy reports error once and still closes cleanly
    (def b2 (buf/lifecycle/create :text {:title "M6-POL-THROW"}))
    (pane/buffer/set pid b2)
    (put (curenv) (quote buffer/close-policy)
         @{:value (fn [_bid _reason] (error "m6-close-policy-boom"))})
    (assert (true? (buf/lifecycle/destroy b2)))
    (assert (nil? (find |(= $ b2) (buf/lifecycle/list))) "throwing policy must still close buffer")
    (assert (= err-cnt 1) (string "expected 1 policy error reported, got " err-cnt))
    true))'
