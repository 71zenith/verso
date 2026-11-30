# runtime/selection.janet — one {anchor,cursor} state service.
#
# Each domain owns a table keyed by buffer id (`:global` when there is no
# buffer). The caret/mouse tables are exposed under their legacy names so
# existing callers and E2E assertions keep working, but every selection is
# created, moved, queried and cleared through the API below.

(import commands :prefix "")
(import hooks :prefix "")

(def selection/domains @{})
(defn selection/table "Return (creating if needed) the per-buffer state table for DOMAIN." [domain]
  (def k (keyword domain))
  (or (get selection/domains k) (do (put selection/domains k @{}) (get selection/domains k))))

# Legacy names are the real backing stores, not copies.
(def caret/state (selection/table :caret))
(def selection/mouse-state (selection/table :mouse))
(defn selection/state [domain &opt buf-id] (get (selection/table domain) (or buf-id :global)))
(defn selection/start "Begin (or restart) a selection at POSITION, merging optional EXTRA fields."
  [domain position &opt buf-id extra]
  (def st (merge @{:anchor position :cursor position} (or extra {})))
  (put (selection/table domain) (or buf-id :global) st)
  st)

(defn selection/move "Move the cursor to POSITION, starting a selection there if none is active."
  [domain position &opt buf-id]
  (if-let [st (selection/state domain buf-id)]
    (do (put st :cursor position) st)
    (selection/start domain position buf-id)))

(defn selection/range "Return normalized `:start`/`:end` plus the raw `:anchor`/`:cursor`."
  [domain &opt buf-id]
  (when-let [st (selection/state domain buf-id)]
    @{:anchor (st :anchor)
      :cursor (st :cursor)
      :start (min (st :anchor) (st :cursor))
      :end (max (st :anchor) (st :cursor))}))

(defn selection/anchor [domain &opt buf-id] (get (selection/state domain buf-id) :anchor))
(defn selection/cursor [domain &opt buf-id] (get (selection/state domain buf-id) :cursor))
(defn selection/active? [domain &opt buf-id]
  (not (or (nil? (selection/state domain buf-id)) (false? (selection/state domain buf-id)))))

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

(defn- visual/bid [] (or (get (or (dyn :input/ctx) {}) :buf) (buf/focus/current)))
(defn- visual/handlers [&opt bid] (get selection/visual-handlers (or bid (visual/bid))))
(defn selection/visual-handler? [bid] (not (nil? (get selection/visual-handlers bid))))
(defn visual/move [cnt dx dy]
  (when-let [h (visual/handlers)] (when-let [f (h :move)] (f (max 1 (or cnt 1)) dx dy)))
  true)

(defn visual/word [cnt dir]
  (when-let [h (visual/handlers)] (when-let [f (h :word)] (f (max 1 (or cnt 1)) dir)))
  true)

(defn visual/edge [end?]
  (when-let [h (visual/handlers)] (when-let [f (h :edge)] (f end?)))
  true)

(defn visual/copy []
  (when-let [h (visual/handlers)] (when-let [f (h :copy)] (f)))
  true)

(defn visual/exit []
  (when-let [h (visual/handlers)] (when-let [f (h :exit)] (f)))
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

# ---------- Shared two-stage CARET -> VISUAL selection service ----------
#
# `v` is a single command everywhere: normal -> CARET (point) -> VISUAL
# (range) -> exit. Each buffer domain supplies its own policy through
# selection/register-caret; the shared command and keymap below only dispatch.
# All anchor/cursor state still flows through selection/start/move/range/clear
# above -- handlers must never keep a second selection of their own.

(def selection/caret-handlers @{})

(defn selection/register-caret
  "Bind BUF-ID's two-stage selection handlers. Expected keys: :domain,
   :position (fn [] pos), :move (fn [cnt dx dy]), :point-copy (fn []),
   :visual (the visual-handlers table), :visual-mode (default :visual-mode),
   :on-enter / :on-exit (optional fns). Returns HANDLERS."
  [buf-id handlers]
  (put selection/caret-handlers buf-id handlers)
  handlers)

(defn selection/unregister-caret [buf-id]
  (put selection/caret-handlers buf-id nil)
  true)

(defn selection/caret-handler? [buf-id]
  (not (nil? (get selection/caret-handlers buf-id))))

# mode/*, commands/register and ui/notification/send live in modules loaded
# after this one (or are native cfuns). Look them up at call time via the
# environment prototype chain so this file stays loadable from modes.janet,
# which imports selection before defining any mode/* function.
(defn- caret/root-fn [name]
  (when-let [entry (get (curenv) name)]
    (def f (if (or (table? entry) (struct? entry)) (get entry :value) entry))
    (when (or (function? f) (cfunction? f)) f)))

# modes.janet imports selection *before* defining mode/enable, mode/disable and
# mode/active?, so this file cannot import them back (circular import). Instead
# modes.janet registers them explicitly at load time, before any key event can
# arrive. That is the reliable path for the C++ Frame::on_key_pressed ->
# JanetVm::call_global("input/handle", ...) fiber, where (curenv) does not reach
# the root environment. The (curenv) lookup below is kept only as a fallback for
# callers that evaluate in the root env (e.g. IPC `--client -e` dispatch).
(var caret/mode-fns @{})

(defn selection/set-mode-fns
  "Register the mode/* functions used by the shared CARET selection service.
   ENABLE, DISABLE and ACTIVE? are the mode/enable, mode/disable and
   mode/active? functions from modes.janet. Call at load time, before key
   events. Returns the registered table."
  [enable disable active?]
  (set caret/mode-fns @{:enable enable :disable disable :active? active?})
  caret/mode-fns)

(defn- caret/mode-fn [key name]
  (or (get caret/mode-fns key) (caret/root-fn name)))

(defn- caret/mode-active? [bid kw]
  (if-let [f (caret/mode-fn :active? 'mode/active?)] (f bid kw) false))
(defn- caret/mode-enable [bid kw]
  (when-let [f (caret/mode-fn :enable 'mode/enable)] (f bid kw))
  true)
(defn- caret/mode-disable [bid kw]
  (when-let [f (caret/mode-fn :disable 'mode/disable)] (f bid kw))
  true)
(defn- caret/notify [msg]
  (when-let [f (caret/root-fn 'ui/notification/send)]
    (f :warn msg {:timeout-ms 1200}))
  true)

(defn caret/bid [] (or (get (or (dyn :input/ctx) {}) :buf) (buf/focus/current)))

(defn caret/handlers [&opt bid]
  (get selection/caret-handlers (or bid (caret/bid))))

(defn caret/move [cnt dx dy]
  (when-let [h (caret/handlers)]
    (when-let [f (h :move)] (f (max 1 (or cnt 1)) dx dy))
    # Keep the domain cursor in step with the current item so promoting the
    # point to a range in caret-toggle sees the right :cursor.
    (when-let [domain (h :domain)]
      (when-let [pos-fn (h :position)]
        (try
          (when-let [pos (pos-fn)] (selection/move (keyword domain) pos (caret/bid)))
          ([_ _] nil)))))
  true)

(defn caret/exit []
  (when-let [h (caret/handlers)]
    (when-let [f (h :on-exit)] (f))
    (when-let [domain (h :domain)] (selection/clear (keyword domain) (caret/bid))))
  (caret/mode-disable (caret/bid) :caret-mode)
  true)

(defn caret/point-copy []
  (when-let [h (caret/handlers)]
    (when-let [f (h :point-copy)] (f))
    # A CARET yank copies the current item and returns to normal mode, uniformly
    # across all buffers (documents, REPL, library, gallery, image, logs).
    (caret/exit))
  true)

# Word/edge motions are supplied by the domain's VISUAL handlers even while
# CARET is active (VISUAL handlers are only registered on promotion).
(defn- caret/visual-fn [key]
  (def h (caret/handlers))
  (def vh (and h (h :visual)))
  (get vh key))

(defn- caret/word [cnt dir]
  (when-let [f (caret/visual-fn :word)] (f (max 1 (or cnt 1)) dir))
  true)

(defn- caret/edge [end?]
  (when-let [f (caret/visual-fn :edge)] (f end?))
  true)

(defn selection/caret-toggle
  "The single `v` command: normal -> CARET -> VISUAL -> exit."
  []
  (def bid (caret/bid))
  (if-let [h (caret/handlers bid)]
    (let [domain (keyword (or (h :domain) :caret))
          vmode (or (h :visual-mode) :visual-mode)
          vh (h :visual)
          visual-active (or (caret/mode-active? bid :visual-mode)
                            (caret/mode-active? bid vmode))]
      (cond
        visual-active
        (do
          (def exit-fn (or (get vh :exit)
                           (get (or (get selection/visual-handlers bid) {}) :exit)))
          (when exit-fn (exit-fn))
          (selection/clear domain bid)
          (caret/mode-disable bid vmode)
          (caret/mode-disable bid :visual-mode)
          (caret/mode-disable bid :caret-mode)
          true)

        (caret/mode-active? bid :caret-mode)
        (do
          (when (table? vh) (selection/register-visual bid vh))
          (when-let [st (selection/state domain bid)]
            (put st :anchor (get st :cursor)))
          (caret/mode-disable bid :caret-mode)
          (caret/mode-enable bid vmode)
          true)

        (do
          (def pos
            (if-let [pos-fn (h :position)]
              (try (or (pos-fn) 0) ([_ _] (or (selection/cursor domain bid) 0)))
              0))
          (selection/start domain pos bid)
          (caret/mode-enable bid :caret-mode)
          (when-let [f (h :on-enter)] (f))
          true)))
    (do (caret/notify "No caret handlers registered for this buffer") true))
  true)

(def selection/caret-keymap
  @{"h" (fn [c _] (caret/move c -1 0))
    "l" (fn [c _] (caret/move c 1 0))
    "j" (fn [c _] (caret/move c 0 1))
    "k" (fn [c _] (caret/move c 0 -1))
    "LEFT" (fn [c _] (caret/move c -1 0))
    "RIGHT" (fn [c _] (caret/move c 1 0))
    "DOWN" (fn [c _] (caret/move c 0 1))
    "UP" (fn [c _] (caret/move c 0 -1))
    "w" (fn [c _] (caret/word c 1))
    "b" (fn [c _] (caret/word c -1))
    "0" (fn [_ _] (caret/edge false))
    "$" (fn [_ _] (caret/edge true))
    "y" (fn [_ _] (caret/point-copy))
    "C-c" "copy"
    "v" (fn [_ _] (selection/caret-toggle))
    "ESC" (fn [_ _] (caret/exit))
    "C-g" (fn [_ _] (caret/exit))
    :any (fn [_ _] false)})

# Normal-mode keymaps name this command as a string; register it at load time.
(commands/register "selection/caret-toggle"
                   "Two-stage selection: CARET -> VISUAL -> exit"
                   selection/caret-toggle)

# Buffer ids are recycled. Drop every per-id spec/state for BID. Shared by the
# generic on-buf-close hook (fires for ALL buffer types) and the legacy
# on-doc-close hook (docs only), so a stale spec (e.g. :repl) cannot stage the
# wrong domain on a new buffer that reuses the id.
(defn- selection/drop-bid-handlers [bid]
  (selection/unregister-caret bid)
  (selection/unregister-visual bid)
  (each [_ table] (pairs selection/domains) (put table bid nil))
  true)

(hook/add :on-buf-close :selection-drop-handlers-all
          (fn [bid] (selection/drop-bid-handlers bid))
          {:priority 20})

# Kept for documents: harmless duplicate cleanup, but on-doc-close also carries
# the path that other doc subscribers rely on.
(hook/add :on-doc-close :selection-drop-handlers
          (fn [bid _path] (selection/drop-bid-handlers bid))
          {:priority 20})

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
