# runtime/overlay.janet — All key-to-command policy for the interactive
# completion overlay and for frame-level cancellation.
#
# C++ only translates keyvals into key strings and fires the generic
# :overlay-key / :on-cancel hooks via hook/run-filter. Every semantic meaning
# assigned to a key lives in the tables and handlers below.

(import hooks :prefix "")

# ---------- narrow overlay primitives ----------

(defn- ov-close [] (overlay/session/close) true)
(defn- ov-cycle [] (overlay/meta/cycle) true)
(defn- ov-scroll [dy] (overlay/list/scroll dy) true)
(defn- ov-move [n] (overlay/selection/move n) true)
(defn- ov-activate [] (overlay/selection/activate) true)

(defn- ov-count []
  (or (get (overlay/state/get) :count) 0))

# ---------- eval-mode helpers ----------

(defn- eval-tab [_fid _key]
  (if (> (ov-count) 0)
    (overlay/completion/accept)
    (overlay/completion/refresh))
  true)

(defn- eval-up [_fid _key]
  (if (and (= (ov-count) 0) (overlay/history/prev))
    true
    (do (overlay/selection/move -1) true)))

(defn- eval-down [_fid _key]
  (if (and (= (ov-count) 0) (overlay/history/next))
    true
    (do (overlay/selection/move 1) true)))

(defn- eval-hist-prev [_fid _key]
  (overlay/history/prev))

(defn- eval-hist-next [_fid _key]
  (overlay/history/next))

# ---------- keymaps ----------

# Key strings are the output of normalize_overlay_key_event in frame.cpp:
#   ESC, RET, TAB, S-TAB, UP, DOWN, PGUP, PGDN, C-n, C-S-n, C-p, C-S-p,
#   M-a, M-S-a, M-p, M-S-p, M-n, M-S-n, M-v, M-S-v.
(defn- base-keymap []
  @{ "ESC" (fn [_ _] (ov-close))
     "C-g" (fn [_ _] (ov-close))
     "M-a" (fn [_ _] (ov-cycle))
     "M-S-a" (fn [_ _] (ov-cycle))
     "C-S-n" (fn [_ _] (ov-scroll 64))
     "C-S-p" (fn [_ _] (ov-scroll -64))
     "RET" (fn [_ _] (ov-activate))
     "DOWN" (fn [_ _] (ov-move 1))
     "UP" (fn [_ _] (ov-move -1))
     "C-n" (fn [_ _] (ov-move 1))
     "C-p" (fn [_ _] (ov-move -1))
     "TAB" (fn [_ _] (ov-move 1))
     "S-TAB" (fn [_ _] (ov-move -1))
     "PGDN" (fn [_ _] (ov-move 8))
     "PGUP" (fn [_ _] (ov-move -8))
     "M-v" (fn [_ _] (ov-move -8))
     "M-S-v" (fn [_ _] (ov-move -8))
     # Unhandled keys keep native GtkEntry behaviour; the only side effect is
     # an explicit focus request (a narrow widget mutation).
     :any (fn [_ _] (overlay/input/focus) false)})

(defn- eval-keymap []
  (def m (base-keymap))
  (put m "TAB" eval-tab)
  (put m "UP" eval-up)
  (put m "DOWN" eval-down)
  (put m "M-p" eval-hist-prev)
  (put m "M-S-p" eval-hist-prev)
  (put m "M-n" eval-hist-next)
  (put m "M-S-n" eval-hist-next)
  m)

(def overlay/keymaps
  {:picker (base-keymap)
   :search (base-keymap)
   :password (base-keymap)
   :eval (eval-keymap)})

# ---------- generic hook handlers ----------

# hook/run-filter calls this as (handled fid mode key); a truthy result means
# "consumed" and stops the key from reaching GTK or other dispatch layers.
(hook/add :overlay-key :overlay-keymap
  (fn [handled fid mode key]
    (if handled
      handled
      (when-let [kmap (get overlay/keymaps mode)]
        (when-let [action (or (get kmap key) (get kmap :any))]
          (action fid key))))))

# Called by Frame::on_key_pressed for every non-overlay key with the frame id,
# key string and plain state flags (capture?, popover-visible?, overlay-open?).
# The old C++ ESC/C-g/q dismissal policy is now here.
(hook/add :on-cancel :frame-cancel
  (fn [handled _fid key capture? pop? ov?]
    (if handled
      handled
      (cond
        # ESC/C-g always dismiss an open completion popup first (REPL suggestions).
        (and (completion/visible?) (or (= key "ESC") (= key "C-g")))
        (do (completion/hide) true)

        # Passthrough: ESC/C-g dismiss a visible popover, otherwise an open
        # overlay; if nothing was dismissed, REPL insert-mode gets the key.
        (and (not capture?) (or (= key "ESC") (= key "C-g")))
        (cond
          pop? (do (ui/popover/hide) true)
          ov? (do (overlay/session/close) true)
          :else false)

        # Capture mode: q/ESC/C-g dismiss a visible popover; otherwise let
        # dispatch-key handle mode/prefix cancellation as usual.
        (and capture? pop? (or (= key "ESC") (= key "C-g") (= key "q")))
        (do (ui/popover/hide) true)

        :else false))))
