# runtime/core/input.janet — the ONE key dispatcher.
#
# C++ only names keys and supplies context; every key-to-command policy decision
# (count prefixes, nested prefixes, describe-key, key hints, mode stacking and
# insertion) is made here in Janet. The C++ entry point is `(input/handle ctx)`
# where ctx is:
#
#   {:frame id :pane id :buf id :view keyword :key string
#    :capture? bool :overlay? bool :overlay-mode keyword-or-nil}
#
# and the result is always a table:
#
#   {:consumed bool :insert string-or-nil :forward bool}

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/errors :prefix "")
(import core/scope :prefix "")
(import core/commands :prefix "")
(import core/modes :prefix "")
(import core/keymaps :prefix "")
(import ui/overlay :prefix "")

(var input/key-count-str "")
(var input/pending-prefix-keys @[])
(var input/key-hints-timer nil)
(var input/key-hints-scope nil)
# Context that *started* the pending count/prefix. See sync-key-state-ctx.
(var input/state-ctx-id nil)
(var input/node-key-dispatch nil)
(defn input/set-node-key-dispatch
  "Register Janet node/modal key dispatcher (called by runtime/ui/nodes.janet)."
  [f]
  (set input/node-key-dispatch f))
(defn- truthy [v] (not (or (nil? v) (false? v))))
(defn input/result "Build the canonical dispatcher result table." [&opt consumed insert forward]
  @{:consumed (truthy consumed)
    :insert (when (string? insert) insert)
    :forward (if (nil? forward) (not (truthy consumed)) (truthy forward))})

(defn- ctx-bid [ctx]
  (or (get ctx :buf)
      (when-let [pid (get ctx :pane)] (pane/buffer/get pid))
      (when-let [fid (get ctx :frame)] (when-let [pid (frame/focus/pane fid)] (pane/buffer/get pid)))))

(defn- inserting? [ctx]
  (def bid (ctx-bid ctx))
  (or (and bid (mode/active? bid :insert-mode))
      (and (or (= :repl (get ctx :view)) (= :repl-mode (get ctx :view))) (false? (get ctx :capture?)))))

(defn- cancel-key-hints []
  (when input/key-hints-timer
    (when input/key-hints-scope (scope/unregister input/key-hints-scope input/key-hints-timer))
    (try (sys/timer/cancel input/key-hints-timer) ([_ _] nil))
    (set input/key-hints-timer nil)
    (set input/key-hints-scope nil))
  (when (and (overlay/state/open?) (= :key-hints (get (overlay/state/get) :mode))) (overlay/session/close)))

(defn- reset-key-state []
  (set input/key-count-str "")
  (array/clear input/pending-prefix-keys)
  (cancel-key-hints))

# Pending counts/prefixes belong to the input context that started them. C++
# does not call input/reset on pane focus or buffer switches, and modes/reset-input
# is only reachable from normal-mode, so detect a context change on every key
# instead of relying on ESC/unbound/resolved-action cleanup. The key-hints
# overlay is informational (keys keep flowing through the normal keymap), so it
# is deliberately excluded from the identity.
(defn- ctx-state-id [ctx]
  (def ov-mode (get ctx :overlay-mode))
  (def ov-id (when (and (get ctx :overlay?) (not= :key-hints ov-mode)) ov-mode))
  (string (get ctx :frame) "\0" (get ctx :pane) "\0" (ctx-bid ctx) "\0" ov-id
          "\0" (get ctx :modal) "\0" (get ctx :node)))

(defn- sync-key-state-ctx [ctx]
  (def id (ctx-state-id ctx))
  (when (and input/state-ctx-id
             (not= id input/state-ctx-id)
             (or (> (length input/key-count-str) 0) (> (length input/pending-prefix-keys) 0)))
    (reset-key-state))
  (set input/state-ctx-id id))
(defn- show-key-hints [ctx prefix-path]
  (def items (keymaps/children ctx prefix-path))
  (when (and (> (length items) 0) (not (overlay/state/open?)))
    (overlay/session/open {:mode :key-hints
                           :preset :compact
                           :prompt (string/join prefix-path " ")
                           :items items})))

(defn- is-digit-key? [k]
  (and (= (length k) 1)
       (>= (k 0) (chr "0"))
       (<= (k 0) (chr "9"))))

(defn- normalize-result [res ctx]
  (cond
    (or (table? res) (struct? res))
    (input/result (get res :consumed) (get res :insert) (get res :forward))
    (false? res) (input/result false nil true)
    (nil? res)
    # Normal-mode actions historically consumed their key even when the action
    # produced no value; passthrough (entry) keys must fall through to GTK/IME.
    (if (get ctx :capture?) (input/result true) (input/result false nil true))
    :else (input/result true)))

(defn- invoke-action [action cnt key ctx]
  (cond
    (or (function? action) (cfunction? action))
    (with-context ctx
      # COMPAT SHIM (remove in M2): keep :input/ctx alias alongside :verso/context.
      (with-dyns [:input/ctx ctx]
        (def res (errors/guard {:phase :key-action :key key} action cnt key))
        (if (res :ok)
          (normalize-result (res :value) ctx)
          (input/result true))))
    (or (string? action) (symbol? action) (keyword? action))
    (do
      (with-context ctx
        # COMPAT SHIM (remove in M2): keep :input/ctx alias alongside :verso/context.
        (with-dyns [:input/ctx ctx]
          (commands/invoke (string action) @[] {:count (min (or cnt 1) 100) :interactive true})))
      (input/result true))
    :else (input/result false nil true)))

(defn- describe-key-handle [ctx key-str]
  (cond
    (or (= key-str "ESC") (= key-str "C-g"))
    (do
      (set modes/describe-key-active false)
      (array/clear modes/describe-prefix-keys)
      (ui/notification/send :info "Describe key cancelled" {:timeout-ms 1200})
      (input/result true))
    :else
    (let [path @[;modes/describe-prefix-keys key-str]
          res (keymap/binding ctx path)]
      (cond
        (nil? res)
        (do
          (set modes/describe-key-active false)
          (array/clear modes/describe-prefix-keys)
          (ui/notification/send :info (string "Key `" (string/join path " ") "` is unbound")
                                {:timeout-ms 3500})
          (input/result true))
        (or (table? (res :action)) (struct? (res :action)))
        (do
          (set modes/describe-prefix-keys path)
          (ui/notification/send :info (string "Key prefix: " (string/join path " ") " ...")
                                {:timeout-ms 2500})
          (input/result true))
        :else
        (let [action (res :action)
              text (cond
                     # table/struct actions are already handled above; only
                     # atomic actions reach this branch.
                     (or (string? action) (symbol? action) (keyword? action))
                     (if-let [c (get commands/registry (string action))]
                       (if (empty? (get c :desc))
                         (get c :name)
                         (string (get c :name) " — " (get c :desc)))
                       (string action))
                     (or (function? action) (cfunction? action)) "lambda"
                     :else (string action))]
          (set modes/describe-key-active false)
          (array/clear modes/describe-prefix-keys)
          (when modes/describe-key-fn
            (try (modes/describe-key-fn path res) ([_ _] nil)))
          (ui/notification/send :info (string "Key `" (string/join path " ") "` [" (res :source) "]: " text)
                                {:timeout-ms 4500})
          (input/result true))))))

(defn- normal-handle [ctx]
  (prompt :handled
    (def key-str (or (get ctx :key) ""))
    (def cancel? (or (= key-str "ESC") (= key-str "C-g")))
    # One-shot describe-key inspection owns the next complete sequence.
    (when (truthy modes/describe-key-active) (return :handled (describe-key-handle ctx key-str)))
    # Dismissal policy lives here too, so it works whether or not C++ still fires
    # the legacy :on-cancel hook. Hiding completion leaves insert mode intact.
    (when cancel?
      (when (or (completion/doc-visible?) (completion/visible?))
        (completion/hide)
        (return :handled (input/result true))))
    # Dismiss a visible definition popover before cancelling a prefix/mode.
    (when (and cancel? (ui/popover/visible?))
      (ui/popover/hide)
      (return :handled (input/result true)))
    # Cancel a pending prefix or count, or dismiss a visible key-hints panel.
    (when (and cancel?
               (or (> (length input/pending-prefix-keys) 0)
                   (> (length input/key-count-str) 0)
                   (and (overlay/state/open?) (= :key-hints (get (overlay/state/get) :mode)))))
      (reset-key-state)
      (return :handled (input/result true)))
    # Count prefixes are a normal-mode concept; in insert mode digits are text.
    (when (and (not (inserting? ctx))
               (= (length input/pending-prefix-keys) 0)
               (is-digit-key? key-str)
               (or (> (length input/key-count-str) 0) (not= key-str "0")))
      (set input/key-count-str (string input/key-count-str key-str))
      (return :handled (input/result true)))
    (def path @[;input/pending-prefix-keys key-str])
    (def resolved (keymaps/resolve-action ctx path))
    (cond
      (nil? resolved)
      (do
        (when (> (length input/pending-prefix-keys) 0)
          (ui/notification/send :info (string "Unbound: " (string/join path " "))
                                {:timeout-ms 1500}))
        (reset-key-state)
        (input/result false nil true))
      (or (table? resolved) (struct? resolved))
      (do
        (cancel-key-hints)
        (set input/pending-prefix-keys path)
        (def snap-path @[;path])
        # One-shot timer: a 0ms delay is honoured without a busy loop (it fires
        # on the next event-loop tick); the floor only rejects negative values.
        (let [sid (scope/current)]
          (set input/key-hints-scope sid)
          (set input/key-hints-timer
               (scope/timer sid (max 0 modes/key-hints-delay-ms)
                 (fn []
                   (set input/key-hints-timer nil)
                   (set input/key-hints-scope nil)
                   (show-key-hints ctx snap-path)))))
        (input/result true))
      :else
      (let [has-count? (> (length input/key-count-str) 0)
            cnt (if has-count?
                  (min 100 (max 1 (scan-number (string/slice input/key-count-str 0
                                                             (min 8 (length input/key-count-str))))))
                  1)]
        (reset-key-state)
        (set modes/*explicit-count* (if has-count? cnt nil))
        (defer (set modes/*explicit-count* nil) (invoke-action resolved cnt key-str ctx))))))
(defn input/handle "Single dispatcher called by C++ for every key event." [ctx]
  (with-context ctx
    # COMPAT SHIM (remove in M2): keep :input/ctx alias alongside :verso/context.
    (with-dyns [:input/ctx ctx]
      # Context change must be detected for overlay-routed keys too, and before
      # any action runs, so clear stale count/prefix state at dispatcher entry.
      (sync-key-state-ctx ctx)
      # Route modal/focused retained nodes through the same single router before
      # falling through to overlay or normal mode keymaps. Legacy OverlayPanel
      # keeps precedence when no modal UiNode float is active.
      (if-let [modal-node (get ctx :modal)
               node-res (when input/node-key-dispatch (input/node-key-dispatch ctx))]
        node-res
        (if (and (get ctx :overlay?) (not= :key-hints (get ctx :overlay-mode)))
          (input/overlay-handler ctx)
          (if-let [node-res (when (and input/node-key-dispatch (get ctx :node))
                              (input/node-key-dispatch ctx))]
            node-res
            (normal-handle ctx)))))))

(defn input/reset "Clear pending counts/prefixes and dismiss any key-hints overlay." []
  (reset-key-state)
  true)

(set modes/reset-input input/reset)
(defn dispatch-key
  "Compatibility wrapper for existing callers: (dispatch-key frame-id key-str).
   Builds the same context C++ supplies and returns the consumed flag."
  [frame-id key-str]
  (def pid (when frame-id (frame/focus/pane frame-id)))
  (def bid (when pid (pane/buffer/get pid)))
  (def ov-open? (and (overlay/state/open?) true))
  (def ov-mode (when ov-open? (get (overlay/state/get) :mode)))
  (def modal-node (when frame-id (try (native/ui/frame/modal-node frame-id) ([_ _] nil))))
  (def foc-node (when frame-id (try (native/ui/frame/focused-node frame-id) ([_ _] nil))))
  (def node-path @[])
  (when foc-node
    (var cur foc-node)
    (var d 0)
    (while (and cur (< d 256))
      (array/push node-path cur)
      (set cur (try (native/ui/node/parent cur) ([_ _] nil)))
      (+= d 1)))
  (when (and modal-node (nil? (find |(= $ modal-node) node-path)))
    (array/clear node-path)
    (array/push node-path modal-node))
  (def eff-node (if (and modal-node (not= foc-node (first node-path))) modal-node foc-node))
  (def ctx {:frame frame-id
            :pane pid
            :buf bid
            :view (when bid (keyword (string (buf/state/type bid))))
            :key key-str
            :capture? (= :capture (input/mode))
            :overlay? (and ov-open? (not= :key-hints ov-mode))
            :overlay-mode ov-mode
            :node (or eff-node modal-node)
            :node-path node-path
            :modal modal-node
            :mods @{:ctrl false :shift false :alt false :super false}})
  (def handler (or (try (sys/binding/get "input/handle") ([_ _] nil)) input/handle))
  (truthy ((handler ctx) :consumed)))
