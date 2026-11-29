# runtime/selection.janet — one {anchor,cursor} state service.
#
# Each domain owns a table keyed by buffer id (`:global` when there is no
# buffer). The caret/mouse tables are exposed under their legacy names so
# existing callers and E2E assertions keep working, but every selection is
# created, moved, queried and cleared through the API below.

(def selection/domains @{})

(defn selection/table
  "Return (creating if needed) the per-buffer state table for DOMAIN."
  [domain]
  (def k (keyword domain))
  (or (get selection/domains k)
      (do (put selection/domains k @{}) (get selection/domains k))))

# Legacy names are the real backing stores, not copies.
(def caret/state (selection/table :caret))
(def selection/mouse-state (selection/table :mouse))

(defn selection/state [domain &opt buf-id]
  (get (selection/table domain) (or buf-id :global)))

(defn selection/start
  "Begin (or restart) a selection at POSITION, merging optional EXTRA fields."
  [domain position &opt buf-id extra]
  (def st (merge @{:anchor position :cursor position} (or extra {})))
  (put (selection/table domain) (or buf-id :global) st)
  st)

(defn selection/move
  "Move the cursor to POSITION, starting a selection there if none is active."
  [domain position &opt buf-id]
  (if-let [st (selection/state domain buf-id)]
    (do (put st :cursor position) st)
    (selection/start domain position buf-id)))

(defn selection/range
  "Return normalized `:start`/`:end` plus the raw `:anchor`/`:cursor`."
  [domain &opt buf-id]
  (when-let [st (selection/state domain buf-id)]
    @{:anchor (st :anchor)
      :cursor (st :cursor)
      :start (min (st :anchor) (st :cursor))
      :end (max (st :anchor) (st :cursor))}))

(defn selection/anchor [domain &opt buf-id]
  (get (selection/state domain buf-id) :anchor))

(defn selection/cursor [domain &opt buf-id]
  (get (selection/state domain buf-id) :cursor))

(defn selection/active? [domain &opt buf-id]
  (not (or (nil? (selection/state domain buf-id))
           (false? (selection/state domain buf-id)))))

(defn selection/clear [domain &opt buf-id]
  (put (selection/table domain) (or buf-id :global) nil)
  true)

# ---------- Shared VISUAL mode ----------
#
# One keymap and one mode keyword (:visual-mode, registered by vim.janet) serve
# every interaction mode: documents, REPL, library/gallery, image and log.
# "VISUAL" therefore stays the single modeline badge. Only the *meaning* of a
# motion/yank differs per buffer; that is supplied by handlers registered here.
# All selection state still flows through selection/start/move/range/clear
# above -- handlers must never keep a second anchor/cursor of their own.

(def selection/visual-handlers @{})

(defn selection/register-visual
  "Bind BUF-ID's visual handlers. Expected keys: :move (cnt dx dy),
   :word (cnt dir), :edge (end?), :copy, :exit."
  [buf-id handlers]
  (put selection/visual-handlers buf-id handlers)
  handlers)

(defn selection/unregister-visual [buf-id]
  (put selection/visual-handlers buf-id nil)
  true)

(defn- visual/bid []
  (or (get (or (dyn :input/ctx) {}) :buf)
      (buf/focus/current)))

(defn- visual/handlers [&opt bid]
  (get selection/visual-handlers (or bid (visual/bid))))

(defn selection/visual-handler? [bid]
  (not (nil? (get selection/visual-handlers bid))))

(defn visual/move [cnt dx dy]
  (when-let [h (visual/handlers)]
    (when-let [f (h :move)] (f (max 1 (or cnt 1)) dx dy)))
  true)

(defn visual/word [cnt dir]
  (when-let [h (visual/handlers)]
    (when-let [f (h :word)] (f (max 1 (or cnt 1)) dir)))
  true)

(defn visual/edge [end?]
  (when-let [h (visual/handlers)]
    (when-let [f (h :edge)] (f end?)))
  true)

(defn visual/copy []
  (when-let [h (visual/handlers)]
    (when-let [f (h :copy)] (f)))
  true)

(defn visual/exit []
  (when-let [h (visual/handlers)]
    (when-let [f (h :exit)] (f)))
  true)

# The generic keymap. Normal-mode keymaps bind "v" to their mode's enter
# command; this map owns "v"/ESC/C-g for leaving VISUAL and h/j/k/l (+ arrows)
# for moving. :any keeps unrelated keys from leaking into the underlying normal
# mode while a selection is active.
(def selection/visual-keymap
  @{"h" (fn [c _] (visual/move c -1 0))
    "l" (fn [c _] (visual/move c 1 0))
    "j" (fn [c _] (visual/move c 0 1))
    "k" (fn [c _] (visual/move c 0 -1))
    "LEFT" (fn [c _] (visual/move c -1 0))
    "RIGHT" (fn [c _] (visual/move c 1 0))
    "DOWN" (fn [c _] (visual/move c 0 1))
    "UP" (fn [c _] (visual/move c 0 -1))
    "w" (fn [c _] (visual/word c 1))
    "b" (fn [c _] (visual/word c -1))
    "0" (fn [_ _] (visual/edge false))
    "$" (fn [_ _] (visual/edge true))
    "y" (fn [_ _] (visual/copy))
    "C-c" "copy"
    "v" (fn [_ _] (visual/exit))
    "ESC" (fn [_ _] (visual/exit))
    "C-g" (fn [_ _] (visual/exit))
    :any (fn [_ _] false)})

# Native cfunctions are registered as flat symbols in the root env by
# janet_cfuns_prefix. Checking before *mentioning* a not-yet-landed primitive
# keeps this file loadable while the matching C++ agent is still landing it.
(defn selection/native? [name]
  (def v (get (curenv) name))
  (not (or (nil? v) (false? v))))

(defn selection/native-call [name & args]
  # janet_cfuns_prefix registers cfuns as doc tables {:doc ... :value <cfunction>},
  # not bare callables. Unwrap :value so the guard works for newer Janet builds
  # that expose the descriptor rather than the raw function.
  (when-let [entry (get (curenv) name)]
    (def f (if (or (table? entry) (struct? entry)) (get entry :value) entry))
    (when (or (function? f) (cfunction? f)) (f ;args))))
