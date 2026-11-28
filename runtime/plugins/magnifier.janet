# runtime/plugins/magnifier.janet — Circular Magnifier Lens Plugin

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")

(defn- active-doc-buf []
  (when-let [fid (frame/window/current)
             pid (frame/focus/pane fid)
             bid (pane/buffer/get pid)]
    (when (= (buf/state/type bid) :document)
      bid)))

(defn magnifier/sync-opts []
  (def pal (theme/palette))
  (def r (max 48 (min 320 (or (get-opt :magnifier-radius) 120))))
  (def z (max 1.25 (min 6.0 (or (get-opt :magnifier-zoom) 2.5))))
  (def bw (max 1.0 (min 6.0 (or (get-opt :magnifier-border-width) 2.0))))
  (def bc (let [v (get-opt :magnifier-border-color nil)]
            (if (and (string? v) (not (empty? v))) v (or (pal :base0B) "#5fafff"))))
  (doc/magnifier/opts-set {:radius r :zoom z :border-color bc :border-width bw}))

(defcmd magnifier/disable "Turn off circular magnifier lens" []
  (when-let [bid (active-doc-buf)]
    (doc/magnifier/set bid false)
    (mode/disable bid :magnifier-mode)))

(defcmd magnifier/toggle "Toggle circular magnifier lens on active document" []
  (when-let [bid (active-doc-buf)]
    (magnifier/sync-opts)
    (def nxt (not (doc/magnifier/active? bid)))
    (doc/magnifier/set bid nxt)
    (if nxt
      (mode/enable bid :magnifier-mode)
      (mode/disable bid :magnifier-mode))
    nxt))

(defcmd magnifier/zoom-in "Increase magnifier lens zoom factor" []
  (def cur (or (get-opt :magnifier-zoom) 2.5))
  (def nxt (min 6.0 (+ cur 0.5)))
  (set-opt :magnifier-zoom nxt)
  (magnifier/sync-opts))

(defcmd magnifier/zoom-out "Decrease magnifier lens zoom factor" []
  (def cur (or (get-opt :magnifier-zoom) 2.5))
  (def nxt (max 1.5 (- cur 0.5)))
  (set-opt :magnifier-zoom nxt)
  (magnifier/sync-opts))

(defcmd magnifier/radius-up "Increase magnifier lens radius" []
  (def cur (or (get-opt :magnifier-radius) 120))
  (def nxt (min 280 (+ cur 20)))
  (set-opt :magnifier-radius nxt)
  (magnifier/sync-opts))

(defcmd magnifier/radius-down "Decrease magnifier lens radius" []
  (def cur (or (get-opt :magnifier-radius) 120))
  (def nxt (max 60 (- cur 20)))
  (set-opt :magnifier-radius nxt)
  (magnifier/sync-opts))

(defmode :magnifier-mode
  {:keymap @{"+" "magnifier/zoom-in"
             "=" "magnifier/zoom-in"
             "-" "magnifier/zoom-out"
             "_" "magnifier/zoom-out"
             "]" "magnifier/radius-up"
             "[" "magnifier/radius-down"
             "m" "magnifier/disable"
             "ESC" "magnifier/disable"
             "C-g" "magnifier/disable"}
   :modeline "MAG"})

(hook/add :on-opt-change :magnifier-opts
  (fn [k _v]
    (when (or (= k :magnifier-radius)
              (= k :magnifier-zoom)
              (= k :magnifier-border-width)
              (= k :magnifier-border-color))
      (magnifier/sync-opts)))
  {:priority 70})

(hook/add :on-theme-change :magnifier-theme
  (fn [_t] (magnifier/sync-opts))
  {:priority 70})

(magnifier/sync-opts)
