# Policy test: U3b-lite floating :toast and :audio-bar Janet components under :float.

(deftest ui-floats/toast-stack-levels-click-through-and-targeted-timeout
  (def fid (frame/window/current))
  (testing/assert (number? fid) "expected active frame")
  (ui/toast/clear! fid)

  (defer (ui/toast/clear! fid)
    (def toast-root (ui/frame/node fid :toast))
    (testing/assert (and (number? toast-root) (ui/node/alive? toast-root)) ":toast root mounted")
    (testing/assert (not (nil? (find |(= $ toast-root) (ui/region/get fid :float)))) ":toast mounted in :float")
    (testing/assert-eq (ui/node/get toast-root :pointer-events) :none ":toast root is click-through")

    (def logs-before (length log/entries))
    (testing/assert (ui/notification/send :info "Toast info" {:timeout-ms 700}) "info notification sent")
    (testing/assert (ui/notification/send :warn "Toast warn" {:timeout-ms 80}) "warn notification sent")
    (testing/assert (ui/notification/send :error "Toast error" {:timeout-ms 700}) "error notification sent")
    (testing/assert (ui/notification/send :info "Toast default timeout") "notification sent with omitted opts")
    (testing/assert-eq (- (length log/entries) logs-before) 4 "logging happened once per notification")

    (def items (ui/toast/items fid))
    (testing/assert-eq (length items) 4 "four active toast entries stacked")
    (def n-info ((items 0) :node))
    (def n-warn ((items 1) :node))
    (def n-error ((items 2) :node))
    (def n-default ((items 3) :node))
    (testing/assert (and (ui/node/alive? n-info) (ui/node/alive? n-warn) (ui/node/alive? n-error) (ui/node/alive? n-default))
                    "all four toast label nodes alive")
    (testing/assert-eq (ui/node/get n-info :css-class) "lr-toast lr-toast-info")
    (testing/assert-eq (ui/node/get n-warn :css-class) "lr-toast lr-toast-warn")
    (testing/assert-eq (ui/node/get n-error :css-class) "lr-toast lr-toast-error")
    (testing/assert-eq (ui/node/get n-info :pointer-events) :none ":info toast click-through")
    (testing/assert-eq (ui/node/get n-warn :pointer-events) :none ":warn toast click-through")
    (testing/assert-eq (ui/node/get n-error :pointer-events) :none ":error toast click-through")

    (var elapsed 0)
    (while (and (ui/node/alive? n-warn) (< elapsed 20))
      (test/events/drain)
      (os/sleep 0.02)
      (++ elapsed))

    (testing/assert (not (ui/node/alive? n-warn)) "middle 80ms :warn toast dismissed cleanly")
    (testing/assert (ui/node/alive? n-info) "700ms :info toast stays alive")
    (testing/assert (ui/node/alive? n-error) "700ms :error toast stays alive")
    (testing/assert (ui/node/alive? n-default) "default-timeout :info toast stays alive")
    (testing/assert-eq (length (ui/toast/items fid)) 3 "targeted timeout removed only expired item")))

(deftest ui-floats/audio-bar-state-actions-drag-zen-and-frame-close
  (def fid1 (frame/window/current))
  (def prev-zen-fs (get-opt :ui/navigation/zen-fullscreen true))
  (def bid (buf/lifecycle/create :text {:title "*U3b-Floats*" :internal true :content "audio test"}))
  (var fid2 (frame/window/new {:title "u3b-floats" :buf bid}))

  (defer (do
           (set-opt :ui/navigation/zen-fullscreen prev-zen-fs)
           (when (number? fid2)
             (try (frame/window/close fid2) ([_ _] nil))
             (set fid2 nil))
           (test/events/drain)
           (try (buf/lifecycle/destroy bid) ([_ _] nil))
           (when (number? fid1)
             (ui/toast/clear! fid1)))
    (testing/assert (number? fid2) "created isolated second frame")
    (test/events/drain)

    (def ab-root (ui/frame/node fid2 :audio-bar))
    (testing/assert (and (number? ab-root) (ui/node/alive? ab-root)) ":audio-bar root mounted")
    (testing/assert (not (nil? (find |(= $ ab-root) (ui/region/get fid2 :float)))) ":audio-bar mounted in :float")

    (def cs0 (frame/chrome/state fid2))
    (testing/assert-eq (cs0 :audio-bar) false "audio bar starts hidden")
    (testing/assert-eq (cs0 :audio-bar-height) 0 "hidden audio bar height is 0")

    (ui/audio-bar/set fid2 nil)
    (ui/audio-bar/set fid2 {:pos-ms "bad" :duration-ms @[] :speed :nope :speaker 123 :title @[]})
    (test/events/drain)
    (def cs-bad (frame/chrome/state fid2))
    (testing/assert-eq (cs-bad :audio-bar) false "malformed opts keep audio bar hidden")
    (testing/assert-eq (cs-bad :audio-bar-height) 0 "malformed opts keep audio bar height 0")

    (def events @[])
    (ui/audio-bar/on-action fid2 (fn [act val] (array/push events [act val])))
    (ui/audio-bar/set fid2
      {:visible true
       :playing true
       :pos-ms 15000
       :duration-ms 60000
       :speed 1.25
       :speaker "Alice"
       :speaker-color "#00afaf"
       :title "Ch 1"})
    (test/events/drain)

    (def cs1 (frame/chrome/state fid2))
    (testing/assert-eq (cs1 :audio-bar) true "chrome state reflects visible audio bar")
    (testing/assert (> (cs1 :audio-bar-height) 0) "visible audio bar reports positive height")

    (def ab (ui/audio-bar/nodes fid2))
    (testing/assert (table? ab) "audio-bar child handles accessible")
    (testing/assert-eq (ui/node/get (ab :play-btn) :text) "⏸")
    (testing/assert-eq (ui/node/get (ab :time-lbl) :text) "00:15 / 01:00")
    (testing/assert-eq (ui/node/get (ab :speed-btn) :text) "1.25x")
    (testing/assert-eq (ui/node/get (ab :speaker-lbl) :visible) true)

    (ui/audio-bar/set fid2 {:pos-ms -500 :speed 0.1})
    (test/events/drain)
    (testing/assert-eq (ui/node/get (ab :time-lbl) :text) "00:00 / 01:00" "negative pos-ms clamped to 0 in Janet")
    (testing/assert-eq (ui/node/get (ab :speed-btn) :text) "0.5x" "low speed clamped to 0.5x in Janet")
    (ui/audio-bar/set fid2 {:speed 9.0})
    (test/events/drain)
    (testing/assert-eq (ui/node/get (ab :speed-btn) :text) "3.0x" "high speed clamped to 3.0x in Janet")
    (ui/audio-bar/set fid2 {:pos-ms 15000 :speed 1.25})
    (test/events/drain)

    (test/ui/emit (ab :skip-back-btn) :click {})
    (test/ui/emit (ab :play-btn) :click {})
    (test/ui/emit (ab :skip-fwd-btn) :click {})
    (test/ui/emit (ab :speed-btn) :click {})
    (test/events/drain)
    (testing/assert-eq events
      @[[:skip-back nil] [:play-pause nil] [:skip-fwd nil] [:cycle-speed nil]]
      "transport buttons emit exact TTS action keywords")

    (array/clear events)
    (test/ui/emit (ab :seek) :drag {:phase :begin :x 20 :w 200})
    (test/ui/emit (ab :seek) :drag {:phase :update :x 60 :w 200})
    (test/events/drain)
    (testing/assert-eq (length events) 0 "drag begin/update do not emit premature :seek-ms")
    (test/ui/emit (ab :seek) :drag {:phase :end :x 100 :w 200})
    (test/events/drain)
    (testing/assert-eq events @[[:seek-ms 30000]] "drag end emits exact :seek-ms")
    (os/sleep 0.01)
    (test/events/drain)

    (array/clear events)
    (test/ui/emit (ab :seek) :click {:x 50 :w 200})
    (test/events/drain)
    (testing/assert-eq events @[[:seek-ms 15000]] "seek click emits exact :seek-ms")

    (set-opt :ui/navigation/zen-fullscreen false)
    (ui/toggle-zen fid2)
    (test/events/drain)
    (testing/assert-eq ((frame/chrome/state fid2) :audio-bar) false "zen mode hides audio bar")

    (ui/toggle-zen fid2)
    (ui/audio-bar/set fid2 {:visible true})
    (test/events/drain)
    (testing/assert-eq ((frame/chrome/state fid2) :audio-bar) true "audio bar visible again before frame close")

    (ui/toast/clear! fid2)
    (def f2-toast-root (ui/frame/node fid2 :toast))
    (testing/assert (ui/toast/push! fid2 :info "closing toast" 5000) "pushed pending toast on fid2")
    (def items2 (ui/toast/items fid2))
    (testing/assert-eq (length items2) 1 "fid2 has pending toast before close")
    (def f2-toast-lbl ((items2 0) :node))

    (def closing-fid fid2)
    (set fid2 nil)
    (frame/window/close closing-fid)
    (test/events/drain)
    (testing/assert (not (ui/node/alive? f2-toast-root)) "frame close destroys :toast root")
    (testing/assert (not (ui/node/alive? f2-toast-lbl)) "frame close destroys pending toast node")
    (testing/assert (not (ui/node/alive? ab-root)) "frame close destroys :audio-bar root")
    (testing/assert (empty? (ui/toast/items closing-fid)) "frame close clears pending toast state")))
