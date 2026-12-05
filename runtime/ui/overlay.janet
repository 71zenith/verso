# runtime/ui/overlay.janet — All key-to-command policy for the interactive
# completion overlay and for frame-level cancellation.
#
# C++ only translates keyvals into key strings and builds a context table for
# `(input/handle ctx)`. Every semantic meaning assigned to a key lives in the
# tables and handlers below. The old :overlay-key hook is gone.

(import core/hooks :prefix "")
(import core/history :prefix "")
(import workspace/selection :prefix "")
(import ui/prompt :prefix "")

# Overlay prompt history lives in history.janet's `:overlay` domain. C++ only
# renders the chosen value into the live entry; it stores no history itself.
(defn- overlay/history-move [delta]
  (def items (history/list :overlay))
  (if (empty? items)
    false
    (do
      (when (= (get (history/cursor :overlay) :index (length items)) (length items))
        (history/set-draft :overlay (or (editor/text) "")))
      (if-let [value (if (< delta 0) (history/prev :overlay) (history/next :overlay))]
        (overlay/entry/text-set value)
        (when (and (> delta 0)
                   (= (get (history/cursor :overlay) :index (length items)) (length items)))
          (when-let [draft (history/draft :overlay)] (overlay/entry/text-set draft))))
      true)))

(defn overlay/history/prev
  "Move backward to an older entry in the active overlay prompt history."
  []
  (overlay/history-move -1))
(defn overlay/history/next
  "Move forward toward newer history or the saved draft in the active overlay prompt."
  []
  (overlay/history-move 1))

# ---------- result helper (same shape as input.janet) ----------

(defn- ov-result [&opt consumed insert forward]
  @{:consumed (not (or (nil? consumed) (false? consumed)))
    :insert (when (string? insert) insert)
    :forward (if (nil? forward)
               (or (nil? consumed) (false? consumed))
               (not (or (nil? forward) (false? forward))))})

(defn- printable? [k] (or (= k "SPC") (and (string? k) (= (length k) 1) (>= (k 0) 32))))
(defn- text-input [ctx]
  (def k (or (get ctx :key) ""))
  (if (printable? k)
    (ov-result true (if (= k "SPC") " " k) false)
    (ov-result false nil true)))

# ---------- narrow overlay primitives ----------

(defn- ov-close [_ctx] (overlay/session/close) (selection/clear :overlay) (ov-result true))
(defn- ov-cycle [_ctx] (overlay/meta/cycle) (ov-result true))
(defn- ov-scroll [dy] (fn [_ctx] (overlay/list/scroll dy) (ov-result true)))
(defn- ov-move [n] (fn [_ctx]
                      (overlay/selection/move n)
                      (selection/move :overlay (+ n (or (selection/cursor :overlay) 0)))
                      (ov-result true)))
(defn- ov-activate [_ctx] (overlay/selection/activate) (selection/clear :overlay) (ov-result true))

# S-RET submits the raw entry text (e.g. a typed directory path) as the
# selection; RET keeps activating the highlighted list item. This lets a
# picker accept a path that does not match any listed item.
(defn- ov-activate-raw [_ctx]
  # Read the live entry: prefer the narrow getter, else the query the pickers
  # keep in sync through `entry/text-set`.
  (def item (try (overlay/entry/text)
                 ([_ _] (get (overlay/state/get) :query))))
  # Primary path: the cfun calls on-select with the raw string. Fallback for
  # builds without that cfun: clearing the C++ item list drops the selected
  # index, so `activate` uses the entry text (the raw string) as its payload.
  (try
    (overlay/activate-raw)
    ([_ _]
     (when (string? item) (overlay/items/set @[]))
     (overlay/selection/activate)))
  (selection/clear :overlay)
  (ov-result true))

(defn- ov-count [] (or (get (overlay/state/get) :count) 0))

# ---------- eval-mode helpers ----------

(defn- eval-tab [_ctx]
  (if (> (ov-count) 0)
    (overlay/completion/accept)
    (overlay/completion/refresh))
  (ov-result true))

(defn- eval-up [_ctx]
  (if (and (= (ov-count) 0) (overlay/history/prev))
    (ov-result true)
    (do (overlay/selection/move -1) (ov-result true))))

(defn- eval-down [_ctx]
  (if (and (= (ov-count) 0) (overlay/history/next))
    (ov-result true)
    (do (overlay/selection/move 1) (ov-result true))))

(defn- eval-hist-prev [_ctx] (overlay/history/prev) (ov-result true))
(defn- eval-hist-next [_ctx] (overlay/history/next) (ov-result true))

# ---------- keymaps ----------

# Key strings are the output of normalize_overlay_key_event / normalize_key_event
# in C++: ESC, RET, S-RET, TAB, S-TAB, UP, DOWN, PGUP, PGDN, BS, C-n, C-S-n,
# C-p, C-S-p, M-a, M-S-a, M-p, M-S-p, M-n, M-S-n, M-v, M-S-v.
(defn- base-keymap []
  @{ "ESC" ov-close
     "C-g" ov-close
     "M-a" ov-cycle
     "M-S-a" ov-cycle
     "C-S-n" (ov-scroll 64)
     "C-S-p" (ov-scroll -64)
     "RET" ov-activate
     # S-RET submits the raw entry text (e.g. a typed directory path) instead
     # of the highlighted list item that RET activates.
     "S-RET" ov-activate-raw
     "DOWN" (ov-move 1)
     "UP" (ov-move -1)
     "C-n" (ov-move 1)
     "C-p" (ov-move -1)
     "TAB" (ov-move 1)
     "S-TAB" (ov-move -1)
     "PGDN" (ov-move 8)
     "PGUP" (ov-move -8)
     "M-v" (ov-move -8)
     "M-S-v" (ov-move -8)
     # Plain text (including digits) is inserted by C++ through the contract;
     # anything else falls through to native GTK/IME behaviour.
     :any text-input})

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

(defn- prompt-hist-prev [_ctx] (prompt/history-move -1) (ov-result true))
(defn- prompt-hist-next [_ctx] (prompt/history-move 1) (ov-result true))
(defn- prompt-up [ctx]
  (if (and (= (ov-count) 0) (prompt/history-move -1))
    (ov-result true)
    ((ov-move -1) ctx)))
(defn- prompt-down [ctx]
  (if (and (= (ov-count) 0) (prompt/history-move 1))
    (ov-result true)
    ((ov-move 1) ctx)))

(defn- prompt-keymap []
  (def m (base-keymap))
  (put m "UP" prompt-up)
  (put m "DOWN" prompt-down)
  (put m "M-p" prompt-hist-prev)
  (put m "M-S-p" prompt-hist-prev)
  (put m "M-n" prompt-hist-next)
  (put m "M-S-n" prompt-hist-next)
  m)

(def overlay/keymaps
  {:picker (base-keymap)
   :search (base-keymap)
   :password (base-keymap)
   :eval (eval-keymap)
   :prompt (prompt-keymap)
   :key-hints (base-keymap)})

# ---------- dispatcher entry point used by input.janet ----------

(defn input/overlay-handler "Resolve an overlay key through `overlay/keymaps` for the overlay mode in ctx."
  [ctx]
  (def mode (or (get ctx :overlay-mode) (when (overlay/state/open?) (get (overlay/state/get) :mode))))
  (if (and (= mode :prompt) (prompt/key-capture-active?))
    (do
      (prompt/handle-key ctx)
      (ov-result true))
    (let [kmap (or (get overlay/keymaps mode) (get overlay/keymaps :picker))
          action (or (get kmap (get ctx :key)) (get kmap :any))]
      (if action
        (action ctx)
        (ov-result false nil true)))))

# ---------- legacy cancellation hook (still fired by older C++ paths) ----------

# Called by Frame::on_key_pressed for every non-overlay key with the frame id,
# key string and plain state flags (capture?, popover-visible?, overlay-open?).
# This hook owns the ESC/C-g/q dismissal policy.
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
        # input/handle handle mode/prefix cancellation as usual.
        (and capture? pop? (or (= key "ESC") (= key "C-g") (= key "q")))
        (do (ui/popover/hide) true)
        :else false))))
