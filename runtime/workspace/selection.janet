# runtime/workspace/selection.janet — one {anchor,cursor} state service.
#
# Each domain owns a table keyed by buffer id (`:global` when there is no
# buffer). The caret/mouse tables are exposed under their legacy names so
# existing callers and E2E assertions keep working, but every selection is
# created, moved, queried and cleared through the API below.

(import core/context :prefix "")
(import core/commands :prefix "")
(import core/hooks :prefix "")

(def selection/domains @{})
(defn selection/table "Return (creating if needed) the per-buffer state table for DOMAIN." [domain]
  (def k (keyword domain))
  (or (get selection/domains k) (do (put selection/domains k @{}) (get selection/domains k))))

# Legacy names are the real backing stores, not copies.
(def caret/state (selection/table :caret))
(def selection/mouse-state (selection/table :mouse))
(defn selection/state
  "Return the active selection state table for DOMAIN and optional BUF-ID (or `:global`)."
  [domain &opt buf-id]
  (get (selection/table domain) (or buf-id :global)))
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

(defn selection/anchor
  "Return the anchor position of the selection in DOMAIN for BUF-ID, or nil."
  [domain &opt buf-id]
  (get (selection/state domain buf-id) :anchor))
(defn selection/cursor
  "Return the cursor position of the selection in DOMAIN for BUF-ID, or nil."
  [domain &opt buf-id]
  (get (selection/state domain buf-id) :cursor))
(defn selection/active?
  "Return true if DOMAIN has an active selection on BUF-ID."
  [domain &opt buf-id]
  (not (or (nil? (selection/state domain buf-id)) (false? (selection/state domain buf-id)))))

(defn selection/clear
  "Clear the selection state for DOMAIN on BUF-ID."
  [domain &opt buf-id]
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

(defn selection/unregister-visual
  "Remove visual selection handlers registered for BUF-ID."
  [buf-id]
  (put selection/visual-handlers buf-id nil)
  true)

(defn- visual/bid [] (or (context/buffer) (buf/focus/current)))
(defn- visual/handlers [&opt bid] (get selection/visual-handlers (or bid (visual/bid))))
(defn selection/visual-handler?
  "Return true if visual selection handlers are registered for buffer BID."
  [bid]
  (not (nil? (get selection/visual-handlers bid))))
(defn visual/move
  "Dispatch a visual selection directional move `(CNT, DX, DY)` to the current buffer's handler."
  [cnt dx dy]
  (when-let [h (visual/handlers)] (when-let [f (h :move)] (f (max 1 (or cnt 1)) dx dy)))
  true)

(defn visual/word
  "Dispatch a visual word motion `(CNT, DIR)` to the current buffer's handler."
  [cnt dir]
  (when-let [h (visual/handlers)] (when-let [f (h :word)] (f (max 1 (or cnt 1)) dir)))
  true)

(defn visual/edge
  "Jump the active visual selection to start (`end?` false) or end (`end?` true) using buffer handlers."
  [end?]
  (when-let [h (visual/handlers)] (when-let [f (h :edge)] (f end?)))
  true)

(defn visual/copy
  "Yank the active visual selection via the current buffer's visual handler."
  []
  (when-let [h (visual/handlers)] (when-let [f (h :copy)] (f)))
  true)

(defn visual/exit
  "Exit VISUAL mode using the current buffer's registered `:exit` handler."
  []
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

(defn selection/unregister-caret
  "Remove CARET mode policy handlers registered for BUF-ID."
  [buf-id]
  (put selection/caret-handlers buf-id nil)
  true)

# mode/*, commands/register and ui/notification/send live in modules loaded
# after this one (or are native cfuns). The root cfuns are bound when this file
# compiles; the module functions below are injected explicitly (see
# selection/set-mode-fns). The (curenv) lookup here is only a fallback for
# callers that evaluate in the root env (e.g. IPC `--client -e` dispatch).
(defn- caret/root-fn [name]
  (when-let [entry (get (curenv) name)]
    (def f (if (or (table? entry) (struct? entry)) (get entry :value) entry))
    (when (or (function? f) (cfunction? f)) f)))

# This injection is REQUIRED, not a load-order workaround that can be removed
# by reordering: modes.janet imports selection at its line 5 and only defines
# mode/enable, mode/disable and mode/active? afterwards (lines 33-54). Importing
# modes back here would be circular, and referring to mode/* directly would be
# an unbound symbol when this file compiles. More importantly, the C++ key path
# (Frame::on_key_pressed -> JanetVm::call_global("input/handle", ...)) runs in a
# fiber whose (curenv) does not chain to this module's env or the root env, so
# a runtime lookup cannot find those functions either. modes.janet therefore
# calls selection/set-mode-fns at load time, before any key event can arrive.
# Do not remove it: IPC tests evaluate in the root env and would hide a C++
# fiber regression.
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

(defn caret/bid
  "Return the active buffer id used by shared CARET operations."
  []
  (or (context/buffer) (buf/focus/current)))

(defn caret/handlers
  "Return the registered CARET handler table for BID (or current buffer)."
  [&opt bid]
  (get selection/caret-handlers (or bid (caret/bid))))

(defn caret/move
  "Move the CARET point by `(DX, DY)` scaled by CNT and sync the domain cursor."
  [cnt dx dy]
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

(defn caret/exit
  "Run `:on-exit`, clear domain selection state, and disable `:caret-mode`."
  []
  (when-let [h (caret/handlers)]
    (when-let [f (h :on-exit)] (f))
    (when-let [domain (h :domain)] (selection/clear (keyword domain) (caret/bid))))
  (caret/mode-disable (caret/bid) :caret-mode)
  true)

(defn caret/point-copy
  "Copy the item or token at the CARET point and leave CARET mode."
  []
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

# ---------- Shared ordered-list CARET/VISUAL policy factory ----------
#
# Library and Logs are the same interaction: an ordered list of text items
# addressed by an integer index. The factory below builds BOTH the VISUAL and
# CARET handler tables from a small spec, so those modules only describe how
# to read/write their own data and keep their command wrappers. Selection state
# still flows exclusively through selection/start/move/range/clear above.

(defn- list/page [spec idx]
  (def pf (spec :page-fn))
  (if (or (function? pf) (cfunction? pf)) (pf idx) (or pf 1)))

(defn- list/bid [spec &opt _bid]
  (or _bid ((spec :bid-fn))))

(defn- list/alive? [spec bid]
  (if-let [f (spec :alive-fn)] (f bid) true))

(defn- list/motion-alive? [spec bid]
  (if-let [f (spec :motion-alive-fn)] (f bid) (list/alive? spec bid)))

(defn- list/set-index [spec bid idx]
  ((spec :set-index-fn) bid idx)
  true)

(defn- list/clipboard [spec text bid page]
  (if-let [f (spec :clipboard-fn)] (f text bid page)
    (when-let [f (caret/root-fn 'clipboard/copy)] (f text bid page))))

(defn- list/notify [spec msg]
  (if-let [f (spec :notify-fn)] (f msg)
    (when-let [f (caret/root-fn 'ui/notification/send)]
      (f :info msg {:timeout-ms (spec :timeout-ms)}))))

(defn- list/mode-active? [spec bid kw]
  (if-let [f (spec :mode-active-fn)] (f bid kw) (caret/mode-active? bid kw)))

(defn- list/exit-cmd [spec]
  (or (spec :exit-cmd)
      (string (or (spec :name) (string (spec :domain))) "/visual-exit")))

(defn- list/copy-cmd [spec]
  (or (spec :copy-cmd)
      (string (or (spec :name) (string (spec :domain))) "/visual-copy")))

# Handlers exit through the domain's registered command, exactly as before;
# the command body itself is the generic list-exit below. Keeping both paths
# distinct avoids recursion while preserving the original double-refresh on a
# CARET yank (point-copy exits, then caret/exit exits again).
(defn- list/exit-cmd-fn [spec]
  (or (spec :exit-fn) (fn [&opt _bid] (commands/run (list/exit-cmd spec)))))

(defn- list/word [spec cnt dir]
  (when-let [bid ((spec :bid-fn))]
    (when (list/motion-alive? spec bid)
      (def n (or ((spec :count-fn)) 0))
      (when (> n 0)
        (def cur (or ((spec :index-fn) bid) 0))
        (def idx (max 0 (min (dec n) (+ cur (* (max 1 (or cnt 1)) (if (neg? dir) -1 1))))))
        (list/set-index spec bid idx))))
  true)

(defn- list/edge [spec end?]
  (when-let [bid ((spec :bid-fn))]
    (when (list/motion-alive? spec bid)
      (def n (or ((spec :count-fn)) 0))
      (when (> n 0)
        (list/set-index spec bid (if end? (dec n) 0)))))
  true)

# Default motion: plain domain-cursor stepping (the Logs policy). A domain
# whose native list owns the highlight can override it through :extra :move-fn.
(defn- list/move [spec cnt dx dy]
  (when-let [bid ((spec :bid-fn))]
    (when (list/motion-alive? spec bid)
      (def n (or ((spec :count-fn)) 0))
      (when (> n 0)
        (def cur (or ((spec :index-fn) bid) 0))
        (def step (if (not= dy 0) dy dx))
        (list/set-index spec bid
                        (max 0 (min (dec n) (+ cur (* (max 1 (or cnt 1)) step))))))))
  true)

(defn selection/list-point-copy
  "CARET-stage y: copy the single item at the current index, then exit."
  [spec &opt _bid]
  (def bid (or _bid ((spec :bid-fn)) (buf/focus/current)))
  (when (and bid (list/alive? spec bid))
    (def idx (or ((spec :index-fn) bid) 0))
    (when-let [txt ((spec :point-text-fn) bid idx)]
      (list/clipboard spec txt bid (list/page spec idx))
      (list/notify spec (spec :notify-single))
      ((list/exit-cmd-fn spec) bid)))
  true)

(defn selection/list-visual-copy
  "VISUAL-stage y: copy the inclusive range a..b (or one item in CARET), then exit."
  [spec &opt _bid]
  (def bid (list/bid spec _bid))
  (when (and bid (list/alive? spec bid))
    (cond
      (and (list/mode-active? spec bid :caret-mode)
           (not (list/mode-active? spec bid :visual-mode)))
      (selection/list-point-copy spec bid)

      (list/mode-active? spec bid :visual-mode)
      (do
        (def n (or ((spec :count-fn)) 0))
        (when (> n 0)
          (def rng (or (selection/range (keyword (spec :domain)) bid)
                       @{:start 0 :end 0}))
          (def a (max 0 (min (rng :start) (dec n))))
          (def b (max a (min (rng :end) (dec n))))
          (def info ((spec :range-text-fn) bid a b))
          (def txt (if (string? info) info (get info :text)))
          (def cnt (if (string? info) (- (inc b) a) (or (get info :count) 0)))
          (unless (empty? txt)
            (list/clipboard spec txt bid (list/page spec a))
            (def notify (spec :notify-multi))
            (def msg (if (string? notify) (string/format notify cnt) (notify cnt)))
            (list/notify spec msg)))
        ((list/exit-cmd-fn spec) bid))))
  true)

(defn selection/list-exit
  "Body of <domain>/visual-exit: leave both stages, clear the selection, refresh."
  [spec]
  (def bid ((spec :bid-fn)))
  (when (and bid (list/motion-alive? spec bid))
    (def disable (or (spec :mode-disable-fn) caret/mode-disable))
    (disable bid :visual-mode)
    (disable bid :caret-mode)
    (selection/clear (keyword (spec :domain)) bid)
    ((spec :on-refresh)))
  true)

(defn selection/register-list-policy
  "Register the two-stage CARET -> VISUAL policy described by SPEC for BID
   (default: (SPEC :bid-fn)). Required spec keys: :domain :bid-fn :count-fn
   :index-fn :set-index-fn :point-text-fn :range-text-fn :page-fn
   :notify-single :notify-multi :timeout-ms :on-refresh. Optional: :name
   :visual-mode :extra (:move-fn override) :alive-fn :motion-alive-fn
   :clipboard-fn :notify-fn :mode-active-fn :mode-disable-fn :exit-cmd
   :copy-cmd. Returns @{ :visual ... :caret ... :bid ... }."
  [spec &opt bid]
  (def target (or bid ((spec :bid-fn))))
  (def custom-move (get (or (spec :extra) @{}) :move-fn))
  (def move-fn (if custom-move
                 (fn [cnt dx dy] (custom-move cnt dx dy))
                 (fn [cnt dx dy] (list/move spec cnt dx dy))))
  (def exit-fn (list/exit-cmd-fn spec))
  (def visual
    @{:move move-fn
      :word (fn [cnt dir] (list/word spec cnt dir))
      :edge (fn [end?] (list/edge spec end?))
      :copy (fn [] (commands/run (list/copy-cmd spec)))
      :exit exit-fn})
  (when target
    (selection/register-visual target visual)
    (selection/register-caret target
      @{:domain (keyword (spec :domain))
        :position (fn [&opt _b] (or ((spec :index-fn) target) 0))
        :move move-fn
        :point-copy (fn [&opt b] (selection/list-point-copy spec b))
        :visual visual
        :visual-mode (or (spec :visual-mode) :visual-mode)
        :on-enter (fn [&opt _b] ((spec :on-refresh)))
        :on-exit exit-fn}))
  @{ :visual visual :bid target})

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
(defn selection/native?
  "Return true if native C++ cfunction NAME is bound in the runtime environment."
  [name]
  (def v (get (curenv) name))
  (not (or (nil? v) (false? v))))

(defn selection/native-call
  "Invoke native C++ cfunction NAME with ARGS if bound (unwrapping Janet doc tables), or nil."
  [name & args]
  # janet_cfuns_prefix registers cfuns as doc tables {:doc ... :value <cfunction>},
  # not bare callables. Unwrap :value so the guard works for newer Janet builds
  # that expose the descriptor rather than the raw function.
  (when-let [entry (get (curenv) name)]
    (def f (if (or (table? entry) (struct? entry)) (get entry :value) entry))
    (when (or (function? f) (cfunction? f)) (f ;args))))
