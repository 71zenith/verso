# runtime/ui/floats.janet — Built-in :toast and :audio-bar Floats

(import ui/nodes :prefix "")
(import ui/components :prefix "")
(import core/hooks :prefix "")
(import core/scope :prefix "")
(import core/errors :prefix "")
(import core/util :prefix "")
(import ui/log :prefix "")

(def- frame-toast-state @{})
(def- audio-bar-child-refs @{})
(def- frame-audio-bar-cbs @{})

# ---------- :toast component & notifications ----------

(defn- ensure-toast-state [fid]
  (or (get frame-toast-state fid)
      (let [st @{:root nil :items @[] :seq 0 :max-width-chars 56}]
        (put frame-toast-state fid st)
        st)))

(defn- toast-live-items [fid]
  (if-let [st (get frame-toast-state fid)]
    (map (fn [it] @{:id (it :id) :level (it :level) :msg (it :msg) :node (it :node)})
         (get st :items @[]))
    @[]))

(defn- toast-css-class [level]
  (case (keyword (or level :info))
    :error "lr-toast lr-toast-error"
    :warn  "lr-toast lr-toast-warn"
    "lr-toast lr-toast-info"))

(defn- sync-toast-override-items! [fid st]
  (let [mounted-root (ui/frame/node fid :toast)]
    (when (and mounted-root (not= (get st :root) mounted-root))
      (ui/layout/set-state! fid :toast @{:items (toast-live-items fid)}))))

(defn- dismiss-toast-item! [fid item-id &opt from-timer?]
  (when-let [st (get frame-toast-state fid)]
    (let [items (get st :items @[])
          idx (find-index |(= ($ :id) item-id) items)]
      (when (not (nil? idx))
        (let [it (items idx)
              nid (get it :node)
              tid (get it :timer)]
          (array/remove items idx)
          (when (and tid (not from-timer?))
            (scope/unregister fid tid)
            (try (sys/timer/cancel tid) ([_ _] nil)))
          (when (and (number? nid) (ui/node/alive? nid))
            (ui/node/destroy! nid))
          (sync-toast-override-items! fid st)
          true)))))

(defn ui/toast/items
  "Return an array of active toast entries `@{:id :level :msg :node}` on frame FID."
  [fid]
  (toast-live-items fid))

(defn ui/toast/clear!
  "Cancel all pending toast timers and destroy active toast nodes on frame FID."
  [fid]
  (when-let [st (get frame-toast-state fid)]
    (let [items @[;(get st :items @[])]]
      (array/clear (st :items))
      (each it items
        (when-let [tid (get it :timer)]
          (scope/unregister fid tid)
          (try (sys/timer/cancel tid) ([_ _] nil)))
        (when-let [nid (get it :node)]
          (when (ui/node/alive? nid)
            (ui/node/destroy! nid))))
      (sync-toast-override-items! fid st)
      true)))

(defn ui/toast/push!
  "Display a non-logged toast notification of LEVEL (`:info`, `:warn`, `:error`) with MSG and optional TIMEOUT-MS on frame FID."
  [fid level msg &opt timeout-ms]
  (unless (and (number? fid) (scope/alive? fid))
    (break false))
  (let [st (ensure-toast-state fid)
        builtin-root (get st :root)
        mounted-root (ui/frame/node fid :toast)
        builtin-active? (and (number? builtin-root) (ui/node/alive? builtin-root) (= builtin-root mounted-root))
        override-active? (and (not builtin-active?) (number? mounted-root) (ui/node/alive? mounted-root))]
    (unless (or builtin-active? override-active?)
      (break false))
    (let [lvl (keyword (or level :info))
          msg-str (if (nil? msg) "" (string msg))
          max-chars (max 12 (math/round (or (get st :max-width-chars) 56)))
          item-id (+ (get st :seq 0) 1)
          _ (put st :seq item-id)
          lbl (when builtin-active?
                (let [n (ui/node/new :label @{:frame fid
                                              :text msg-str
                                              :wrap true
                                              :max-width-chars max-chars
                                              :xalign 0.0
                                              :css-class (toast-css-class lvl)
                                              :pointer-events :none})]
                  (ui/node/append! builtin-root n)
                  n))
          ms (if (and (util/finite-num? timeout-ms) (> timeout-ms 0))
               (max 20 (min 600000 (math/round timeout-ms)))
               3000)
          entry @{:id item-id :level lvl :msg msg-str :node lbl :timer nil}]
      (array/push (st :items) entry)
      (let [tid (scope/timer fid ms (fn [] (dismiss-toast-item! fid item-id true)))]
        (put entry :timer tid))
      (when override-active?
        (ui/layout/set-state! fid :toast @{:items (toast-live-items fid)}))
      true)))

(var- notify-in-progress? false)

(defn ui/notification/send
  "Log and show a floating toast notification on the current frame."
  [level msg &opt opts]
  (let [lvl (keyword (or level :info))
        msg-str (if (nil? msg) "" (string msg))
        o (if (or (table? opts) (struct? opts)) opts @{})
        raw-ms (get o :timeout-ms)
        timeout-ms (if (util/finite-num? raw-ms) (max 0 (min 600000 (math/round raw-ms))) 3000)]
    (unless notify-in-progress?
      (set notify-in-progress? true)
      (defer (set notify-in-progress? false)
        (try (log/append lvl msg-str) ([_ _] nil))))
    (if-let [fid (frame/window/current)]
      (true? (ui/toast/push! fid lvl msg-str timeout-ms))
      false)))

(ui/component/register :toast
  @{:doc "Floating notification toast stack component rendered in `:float` with click-through and per-item timers."
    :frame-slot :toast
    :state-key :toast
    :state-init (fn [fid] @{:items (toast-live-items fid)})
    :props @{:spacing 6 :max-width-chars 56}
    :build
    (fn [props ctx]
      (let [fid (ctx :frame)
            sp (max 0 (math/round (or (get props :spacing) 6)))
            mc (max 12 (math/round (or (get props :max-width-chars) 56)))
            root (ui/node/new :box @{:frame fid
                                     :orientation :vertical
                                     :spacing sp
                                     :pointer-events :none})
            st (ensure-toast-state fid)]
        (put st :root root)
        (put st :max-width-chars mc)
        root))
    :update
    (fn [node props _old ctx]
      (let [fid (ctx :frame)
            sp (max 0 (math/round (or (get props :spacing) 6)))
            mc (max 12 (math/round (or (get props :max-width-chars) 56)))]
        (ui/node/set! node @{:spacing sp :pointer-events :none})
        (when-let [st (get frame-toast-state fid)]
          (put st :max-width-chars mc))))
    :destroy
    (fn [node ctx]
      (let [fid (ctx :frame)]
        (when-let [st (get frame-toast-state fid)]
          (when (= (get st :root) node)
            (ui/toast/clear! fid)
            (put st :root nil)))))}
  :builtin)

# ---------- :audio-bar component & playback controls ----------

(defn- format-audio-ms [ms]
  (let [total-sec (math/floor (/ (max 0 (if (number? ms) ms 0)) 1000))
        hrs (math/floor (/ total-sec 3600))
        mins (math/floor (/ (mod total-sec 3600) 60))
        secs (mod total-sec 60)]
    (if (> hrs 0)
      (string/format "%d:%02d:%02d" hrs mins secs)
      (string/format "%02d:%02d" mins secs))))

(defn- format-speed-label [sp]
  (let [s (string/format "%.2fx" (if (number? sp) sp 1.0))
        n (length s)]
    (if (and (>= n 4)
             (string/has-suffix? "0x" s)
             (not= (s (- n 3)) 46))
      (string (string/slice s 0 (- n 2)) "x")
      s)))

(defn- sync-audio-bar-seek-draw! [seek-nid pos-ms duration-ms]
  (when (and (number? seek-nid) (ui/node/alive? seek-nid))
    (let [pal (or (try (theme/palette) ([_ _] nil)) @{})
          track (util/valid-css-color (get pal :base02) "#3a3a3a")
          fill (util/valid-css-color (get pal :base0B) "#5fafff")
          dur (if (number? duration-ms) (max 0 duration-ms) 0)
          pos (if (number? pos-ms) (max 0 pos-ms) 0)
          frac (if (> dur 0) (min 1.0 (max 0.0 (/ pos dur))) 0.0)
          ops @[[:line-rel 0.0 0.5 1.0 0.5 3.0 track]]]
      (when (> frac 0.0)
        (array/push ops [:line-rel 0.0 0.5 frac 0.5 3.0 fill]))
      (ui/node/set! seek-nid @{:draw ops}))))

(defn- sync-audio-bar-nodes! [root refs props old-props ctx]
  (let [fid (get ctx :frame)
        vis? (true? (get props :visible false))
        was-vis? (true? (get old-props :visible false))
        playing? (true? (get props :playing false))
        dur (max 0 (if (number? (get props :duration-ms)) (get props :duration-ms) 0))
        pos (max 0 (if (number? (get props :pos-ms)) (get props :pos-ms) 0))
        sp (if (number? (get props :speed)) (min 3.0 (max 0.5 (get props :speed))) 1.0)
        title (string (or (get props :title) ""))
        spk (string (or (get props :speaker) ""))
        scol (util/valid-css-color (get props :speaker-color) "#5fafff")
        eff-pos (if (true? (get refs :scrubbing?))
                  (or (get refs :scrub-pos-ms) pos)
                  pos)]
    (ui/node/set! root @{:visible vis?
                         :tooltip (if (empty? title) nil title)})
    (ui/node/set! (refs :play-btn) @{:text (if playing? "⏸" "▶")})
    (ui/node/set! (refs :time-lbl) @{:text (string (format-audio-ms eff-pos) " / " (format-audio-ms dur))})
    (if (empty? spk)
      (ui/node/set! (refs :speaker-lbl) @{:visible false :text "" :markup false})
      (let [mk (string "<span foreground=\"" (util/pango-escape scol) "\">"
                       (util/pango-escape spk) "</span>")]
        (ui/node/set! (refs :speaker-lbl) @{:text mk :markup true :visible true})))
    (ui/node/set! (refs :speed-btn) @{:text (format-speed-label sp)})
    (sync-audio-bar-seek-draw! (refs :seek) eff-pos dur)
    (when (and vis? (number? fid))
      (let [cur-h (get (or (ui/node/rect root) @{}) :h 0)]
        (when (or (not was-vis?) (<= cur-h 0))
          (when-let [pl (get ctx :place)]
            (ui/node/place root pl)))))))

(defn ui/audio-bar/emit-action
  "Invoke the registered audio-bar action callback on frame FID with ACTION keyword and optional VALUE."
  [fid action &opt value]
  (when-let [cb (get frame-audio-bar-cbs fid)]
    (when (function? cb)
      (errors/guard {:phase :ui-audio-bar-action :frame fid :action action}
        cb (keyword action) value))))

(defn- seek-audio-bar-from-x! [fid refs x emit?]
  (let [seek (refs :seek)
        rect-w (get (or (ui/node/rect seek) @{}) :w 0)
        w (if (> (get refs :last-w 0) 0) (get refs :last-w) rect-w)]
    (when (> w 0)
      (let [st (ui/layout/get-state fid :audio-bar)
            frac (min 1.0 (max 0.0 (/ x w)))
            dur (max 0 (get st :duration-ms 0))
            ms (math/round (* frac dur))]
        (put refs :scrub-pos-ms ms)
        (put st :pos-ms ms)
        (ui/node/set! (refs :time-lbl) @{:text (string (format-audio-ms ms) " / " (format-audio-ms dur))})
        (sync-audio-bar-seek-draw! seek ms dur)
        (when emit?
          (ui/audio-bar/emit-action fid :seek-ms ms))))))

(defn- audio-bar-default-state [_fid]
  @{:visible false
    :playing false
    :pos-ms 0
    :duration-ms 0
    :speed 1.0
    :speaker ""
    :speaker-color "#5fafff"
    :title ""})

(ui/component/register :audio-bar
  @{:doc "Floating TTS audio playback control bar with transport buttons, seekbar canvas, speaker label, and speed control."
    :frame-slot :audio-bar
    :state-key :audio-bar
    :state-init audio-bar-default-state
    :props @{:visible false
             :playing false
             :pos-ms 0
             :duration-ms 0
             :speed 1.0
             :speaker ""
             :speaker-color "#5fafff"
             :title ""}
    :build
    (fn [props ctx]
      (let [fid (ctx :frame)
            root (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 8 :css-class "lr-audio-bar" :visible false})
            btns (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 2})
            skip-back-btn (ui/node/new :button @{:frame fid :text "«" :focusable false :tooltip "Skip back 10s" :css-class "lr-audio-btn"})
            play-btn (ui/node/new :button @{:frame fid :text "▶" :focusable false :tooltip "Play / Pause" :css-class "lr-audio-btn lr-audio-play"})
            skip-fwd-btn (ui/node/new :button @{:frame fid :text "»" :focusable false :tooltip "Skip forward 10s" :css-class "lr-audio-btn"})
            seek (ui/node/new :canvas @{:frame fid :hexpand true :valign :center :width 180 :height 26})
            right (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 10})
            time-lbl (ui/node/new :label @{:frame fid :text "00:00 / 00:00" :css-class "lr-audio-time"})
            speaker-lbl (ui/node/new :label @{:frame fid :text "" :markup true :visible false :css-class "lr-audio-speaker"})
            speed-btn (ui/node/new :button @{:frame fid :text "1.0x" :focusable false :tooltip "Cycle playback speed" :css-class "lr-audio-speed"})
            refs @{:frame fid
                   :skip-back-btn skip-back-btn
                   :play-btn play-btn
                   :skip-fwd-btn skip-fwd-btn
                   :seek seek
                   :time-lbl time-lbl
                   :speaker-lbl speaker-lbl
                   :speed-btn speed-btn
                   :scrubbing? false
                   :suppress-click? false
                   :last-w 0}]
        (ui/node/append! btns skip-back-btn)
        (ui/node/append! btns play-btn)
        (ui/node/append! btns skip-fwd-btn)
        (ui/node/append! root btns)
        (ui/node/append! root seek)
        (ui/node/append! right time-lbl)
        (ui/node/append! right speaker-lbl)
        (ui/node/append! right speed-btn)
        (ui/node/append! root right)

        (ui/node/on skip-back-btn :click (fn [_ev] (ui/audio-bar/emit-action fid :skip-back nil)))
        (ui/node/on play-btn :click (fn [_ev] (ui/audio-bar/emit-action fid :play-pause nil)))
        (ui/node/on skip-fwd-btn :click (fn [_ev] (ui/audio-bar/emit-action fid :skip-fwd nil)))
        (ui/node/on speed-btn :click (fn [_ev] (ui/audio-bar/emit-action fid :cycle-speed nil)))

        (ui/node/on seek :drag
          (fn [ev]
            (let [ph (get ev :phase)
                  ev-w (get ev :w 0)]
              (when (> ev-w 0) (put refs :last-w ev-w))
              (case ph
                :begin
                (do
                  (put refs :scrubbing? true)
                  (put refs :suppress-click? true)
                  (seek-audio-bar-from-x! fid refs (get ev :x 0) false))

                :update
                (when (true? (get refs :scrubbing?))
                  (seek-audio-bar-from-x! fid refs (get ev :x 0) false))

                :end
                (when (true? (get refs :scrubbing?))
                  (put refs :scrubbing? false)
                  (seek-audio-bar-from-x! fid refs (get ev :x 0) true)
                  (when (scope/alive? fid)
                    (scope/timer fid 0 (fn [] (put refs :suppress-click? false)))))

                :cancel
                (do
                  (put refs :scrubbing? false)
                  (put refs :suppress-click? false))))))

        (ui/node/on seek :click
          (fn [ev]
            (if (true? (get refs :suppress-click?))
              (put refs :suppress-click? false)
              (let [ev-w (get ev :w 0)]
                (when (> ev-w 0) (put refs :last-w ev-w))
                (seek-audio-bar-from-x! fid refs (get ev :x 0) true)))))

        (put audio-bar-child-refs root refs)
        (sync-audio-bar-nodes! root refs props @{} ctx)
        root))
    :update
    (fn [node props old-props ctx]
      (when-let [refs (get audio-bar-child-refs node)]
        (sync-audio-bar-nodes! node refs props old-props ctx)))
    :destroy
    (fn [node _ctx]
      (put audio-bar-child-refs node nil))}
  :builtin)

(defn ui/audio-bar/set
  "Update floating TTS audio control bar state and visibility on FRAME-ID."
  [fid opts]
  (when (util/frame-alive? fid)
    (let [o (if (or (table? opts) (struct? opts)) opts @{})
          patch @{}]
      (when (has-key? o :visible)
        (put patch :visible (true? (get o :visible))))
      (when (has-key? o :playing)
        (put patch :playing (true? (get o :playing))))
      (when (util/finite-num? (get o :pos-ms))
        (put patch :pos-ms (max 0 (min 1e12 (math/round (get o :pos-ms))))))
      (when (util/finite-num? (get o :duration-ms))
        (put patch :duration-ms (max 0 (min 1e12 (math/round (get o :duration-ms))))))
      (when (util/finite-num? (get o :speed))
        (put patch :speed (min 3.0 (max 0.5 (get o :speed)))))
      (when (string? (get o :speaker))
        (put patch :speaker (get o :speaker)))
      (when (string? (get o :speaker-color))
        (put patch :speaker-color (get o :speaker-color)))
      (when (string? (get o :title))
        (put patch :title (get o :title)))
      (ui/layout/set-state! fid :audio-bar patch)))
  nil)

(defn ui/audio-bar/on-action
  "Register audio bar button click callback on FRAME-ID."
  [fid cb]
  (when (util/frame-alive? fid)
    (if (function? cb)
      (put frame-audio-bar-cbs fid cb)
      (put frame-audio-bar-cbs fid nil)))
  nil)

(when-let [t (dyn :runtime/seam-impl-table)]
  (put t :ui/audio-bar/set ui/audio-bar/set)
  (put t :ui/audio-bar/on-action ui/audio-bar/on-action)
  (put t :ui/notification/send ui/notification/send))

(defn ui/audio-bar/nodes
  "Return child node handles (`:root`, `:skip-back-btn`, `:play-btn`, `:skip-fwd-btn`, `:seek`, `:time-lbl`, `:speaker-lbl`, `:speed-btn`) for the mounted `:audio-bar` on frame FID, or nil."
  [fid]
  (when-let [root (ui/frame/node fid :audio-bar)
             refs (get audio-bar-child-refs root)]
    @{:root root
      :skip-back-btn (get refs :skip-back-btn)
      :play-btn (get refs :play-btn)
      :skip-fwd-btn (get refs :skip-fwd-btn)
      :seek (get refs :seek)
      :time-lbl (get refs :time-lbl)
      :speaker-lbl (get refs :speaker-lbl)
      :speed-btn (get refs :speed-btn)}))

(hook/add :on-theme-change :ui-audio-bar-theme
  (fn [_theme]
    (ui/layout/refresh-state! nil :audio-bar))
  {:priority 85})

(hook/add :on-frame-close :ui-floats-cleanup
  (fn [fid]
    (when (number? fid)
      (ui/toast/clear! fid)
      (put frame-toast-state fid nil)
      (put frame-audio-bar-cbs fid nil)))
  {:priority 85})
