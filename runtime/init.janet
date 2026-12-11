# runtime/init.janet — verso Main Janet Entrypoint

# Forwarders populated when `ui/overlay` loads after `ui/components`, so early
# and frozen modules resolve `overlay/*` cleanly from root-env without cycles.
(def overlay/impl @{})
(setdyn :overlay/impl-table overlay/impl)

(defn overlay/session/open
  "Open modal floating Overlay session (:command, :picker, :search, :key-hints, :prompt, :password, :eval)."
  [opts]
  (if-let [f (get overlay/impl :session/open)] (f opts) false))

(defn overlay/session/close
  "Close the active Overlay session on the current frame."
  []
  (when-let [f (get overlay/impl :session/close)] (f)))

(defn overlay/state/open?
  "Return true if an Overlay session is open on the current frame."
  []
  (if-let [f (get overlay/impl :state/open?)] (f) false))

(defn overlay/state/get
  "Return current Overlay mode, prompt/counter visibility, selection, item count, and entry text."
  []
  (if-let [f (get overlay/impl :state/get)]
    (f)
    @{:open false :mode :none :query "" :placeholder "" :prompt-visible false :counter-visible false :selected-idx -1 :selected-title "" :count 0}))

(defn overlay/items/set
  "Update result ITEMS and optional COUNTER-STR badge displayed in the active Overlay."
  [items &opt counter-str]
  (when-let [f (get overlay/impl :items/set)] (f items counter-str)))

(defn overlay/meta/cycle
  "Cycle Overlay item metadata display mode (:full -> :compact -> :hidden)."
  []
  (when-let [f (get overlay/impl :meta/cycle)] (f)))

(defn overlay/meta/style-set
  "Set Overlay item metadata layout style (:full, :compact, or :hidden)."
  [style]
  (if-let [f (get overlay/impl :meta/style-set)]
    (f style)
    (put overlay/impl :pending-meta-style style))
  nil)

(defn overlay/width/set
  "Set nominal Overlay panel width PX."
  [px]
  (if-let [f (get overlay/impl :width/set)]
    (f px)
    (put overlay/impl :pending-width px))
  nil)

(defn overlay/list/scroll
  "Scroll the active Overlay result list vertically by DY pixels."
  [dy]
  (if-let [f (get overlay/impl :list/scroll)] (f dy) false))

(defn overlay/selection/move
  "Move active selection in the Overlay result list by DELTA rows."
  [delta]
  (if-let [f (get overlay/impl :selection/move)] (f delta) false))

(defn overlay/selection/activate
  "Activate the currently selected item in the active Overlay list."
  []
  (if-let [f (get overlay/impl :selection/activate)] (f) false))

(defn overlay/activate-raw
  "Submit raw entry text when activating prompt/password/search/eval Overlays."
  [&opt frame-id]
  (if-let [f (get overlay/impl :activate-raw)] (f frame-id) false))

(defn overlay/entry/text-set
  "Set the Overlay entry text programmatically without firing `:on-change`."
  [text]
  (if-let [f (get overlay/impl :entry/text-set)] (f text) false))

(defn overlay/entry/text
  "Return current text inside the active Overlay entry box on FRAME-ID (or current frame), or nil."
  [&opt frame-id]
  (when-let [f (get overlay/impl :entry/text)] (f frame-id)))

(defn overlay/completion/accept
  "Insert selected `:eval`-mode completion symbol into the Overlay entry."
  []
  (if-let [f (get overlay/impl :completion/accept)] (f) false))

(defn overlay/completion/refresh
  "Re-evaluate completion candidates for the current Overlay entry token."
  []
  (if-let [f (get overlay/impl :completion/refresh)] (f) false))

(defn overlay/input/focus
  "Focus the active Overlay query entry."
  []
  (if-let [f (get overlay/impl :input/focus)] (f) false))

# Forwarders populated when `ui/components`, `ui/chrome`, `ui/floats`,
# `ui/panes`, and `workspace/repl` load, so early and frozen modules resolve
# cleanly from root-env.
(def runtime/seam-impl @{})
(setdyn :runtime/seam-impl-table runtime/seam-impl)

(defn frame/layout/serialize
  "Serialize FRAME-ID geometry and pane tree into a session table."
  [fid]
  (when-let [f (get runtime/seam-impl :frame/layout/serialize)] (f fid)))

(defn pane/layout/split
  "Split PANE-ID along :horizontal|:vertical with optional BUF-ID and FIRST-RATIO, returning the new PaneId."
  [pid dir &opt buf-id first-ratio]
  (when-let [f (get runtime/seam-impl :pane/layout/split)] (f pid dir buf-id first-ratio)))

(defn pane/layout/close
  "Close PANE-ID from its parent frame split tree."
  [pid]
  (if-let [f (get runtime/seam-impl :pane/layout/close)] (f pid) false))

(defn pane/layout/close-others
  "Close all panes in the frame except PANE-ID."
  [pid]
  (if-let [f (get runtime/seam-impl :pane/layout/close-others)] (f pid) false))

(defn pane/layout/balance
  "Reset split ratios in FRAME-ID so panes share space evenly."
  [&opt fid]
  (when-let [f (get runtime/seam-impl :pane/layout/balance)] (f fid)))

(defn pane/focus/dir
  "Move pane focus to the nearest neighbor in direction DIR (:left|:right|:up|:down)."
  [dir]
  (if-let [f (get runtime/seam-impl :pane/focus/dir)] (f dir) false))

(defn pane/swap/dir
  "Swap buffer contents with neighboring pane in direction DIR (:left|:right|:up|:down)."
  [dir]
  (if-let [f (get runtime/seam-impl :pane/swap/dir)] (f dir) false))

(defn pane/layout/undo
  "Restore the previous pane layout snapshot in FRAME-ID."
  [&opt fid]
  (if-let [f (get runtime/seam-impl :pane/layout/undo)] (f fid) false))

(defn pane/layout/redo
  "Redo an undone pane layout change in FRAME-ID."
  [&opt fid]
  (if-let [f (get runtime/seam-impl :pane/layout/redo)] (f fid) false))

(defn pane/layout/resize
  "Resize PANE-ID split boundary in direction DIR by DELTA-PX."
  [pid dir &opt delta-px]
  (if-let [f (get runtime/seam-impl :pane/layout/resize)] (f pid dir delta-px) false))

(defn pane/buffer/set
  "Display buffer BUF-ID inside PANE-ID."
  [pid bid]
  (if-let [f (get runtime/seam-impl :pane/buffer/set)] (f pid bid) false))

(defn ui/modeline/set
  "Update left/center/right modeline label text or Pango markup on FRAME-ID."
  [fid left center right &opt markup?]
  (when-let [f (get runtime/seam-impl :ui/modeline/set)] (f fid left center right markup?)))

(defn ui/modeline/toggle
  "Show, hide, or toggle modeline bar visibility on FRAME-ID."
  [fid &opt show]
  (if-let [f (get runtime/seam-impl :ui/modeline/toggle)] (f fid show) false))

(defn ui/sidebar/set
  "Populate and show/hide the left :toc|:search|:none sidebar on FRAME-ID."
  [fid mode &opt data active-idx]
  (when-let [f (get runtime/seam-impl :ui/sidebar/set)] (f fid mode data active-idx)))

(defn ui/sidebar/width-set
  "Set sidebar width PX on FRAME-ID."
  [fid px]
  (when-let [f (get runtime/seam-impl :ui/sidebar/width-set)] (f fid px)))

(defn ui/audio-bar/set
  "Update floating TTS audio control bar state and visibility on FRAME-ID."
  [fid opts]
  (when-let [f (get runtime/seam-impl :ui/audio-bar/set)] (f fid opts)))

(defn ui/audio-bar/on-action
  "Register audio bar button click callback on FRAME-ID."
  [fid cb]
  (when-let [f (get runtime/seam-impl :ui/audio-bar/on-action)] (f fid cb)))

(defn ui/notification/send
  "Log and show a floating toast notification on the current frame."
  [level msg &opt opts]
  (if-let [f (get runtime/seam-impl :ui/notification/send)] (f level msg opts) false))

(defn repl/history/move
  "Step REPL input history forward/backward by DELTA entries."
  [delta &opt fid]
  (if-let [f (get runtime/seam-impl :repl/history/move)] (f delta fid) false))

(defn repl/input/focus
  "Focus the interactive REPL entry node on FRAME-ID."
  [&opt fid]
  (if-let [f (get runtime/seam-impl :repl/input/focus)] (f fid) false))

(defn repl/input/exit
  "Leave the REPL entry node and return focus to the active transcript view."
  [&opt fid]
  (if-let [f (get runtime/seam-impl :repl/input/exit)] (f fid) false))

(defn repl/history/scroll
  "Scroll the REPL transcript view vertically by DY pixels."
  [dy &opt fid]
  (if-let [f (get runtime/seam-impl :repl/history/scroll)] (f dy fid) false))

(defn completion/visible?
  "Return true if the inline REPL/eval completion popup is visible."
  [&opt fid]
  (if-let [f (get runtime/seam-impl :completion/visible?)] (f fid) false))

(defn completion/doc-visible?
  "Return true if the secondary completion docstring popup is visible."
  [&opt fid]
  (if-let [f (get runtime/seam-impl :completion/doc-visible?)] (f fid) false))

(defn completion/move
  "Move the active selection inside the completion popup by DELTA rows."
  [delta &opt fid]
  (if-let [f (get runtime/seam-impl :completion/move)] (f delta fid) false))

(defn completion/accept
  "Insert the selected symbol from the completion popup into the REPL entry."
  [&opt fid]
  (if-let [f (get runtime/seam-impl :completion/accept)] (f fid) false))

(defn completion/hide
  "Hide the inline completion and doc popups."
  [&opt fid]
  (if-let [f (get runtime/seam-impl :completion/hide)] (f fid) false))

(defn completion/show
  "Refresh and display the inline completion popup for the current token."
  [&opt fid]
  (if-let [f (get runtime/seam-impl :completion/show)] (f fid) false))

(defn completion/doc-scroll
  "Scroll the completion documentation popup by DY pixels."
  [dy &opt fid]
  (if-let [f (get runtime/seam-impl :completion/doc-scroll)] (f dy fid) false))

(defn list/items/set
  "Replace items displayed in :list or :grid buffer BUF-ID."
  [buf-id items-array]
  (when-let [f (get runtime/seam-impl :list/items/set)] (f buf-id items-array)))

(defn list/layout/set
  "Switch item layout mode (:list, :grid, :sectioned-grid, :sectioned-list) and card options on BUF-ID."
  [buf-id kind &opt opts]
  (when-let [f (get runtime/seam-impl :list/layout/set)] (f buf-id kind opts)))

(defn list/activation/set
  "Register activation callback (item) invoked on Return or activation in BUF-ID."
  [buf-id callback]
  (when-let [f (get runtime/seam-impl :list/activation/set)] (f buf-id callback)))

(defn list/on-select/set
  "Register selection-change callback (item) for list/grid buffer BUF-ID."
  [buf-id callback]
  (when-let [f (get runtime/seam-impl :list/on-select/set)] (f buf-id callback)))

(defn list/selection/move
  "Move grid/list selection cursor by (DX, DY) steps in BUF-ID."
  [buf-id dx dy]
  (when-let [f (get runtime/seam-impl :list/selection/move)] (f buf-id dx dy)))

(defn list/activation/trigger
  "Invoke the activation callback for the currently selected item in BUF-ID."
  [buf-id]
  (when-let [f (get runtime/seam-impl :list/activation/trigger)] (f buf-id)))

(defn list/selection/index
  "Move selection to 0-based INDEX in list/grid buffer BUF-ID."
  [buf-id index]
  (when-let [f (get runtime/seam-impl :list/selection/index)] (f buf-id index)))

(defn list/selection/current
  "Return the 0-based integer index of the currently selected row/card in BUF-ID (or focused pane), or nil."
  [&opt buf-id]
  (when-let [f (get runtime/seam-impl :list/selection/current)] (f buf-id)))

(defn list/navigation/page
  "Scroll list/grid buffer BUF-ID by PAGES viewport heights (fractional ok)."
  [buf-id pages]
  (when-let [f (get runtime/seam-impl :list/navigation/page)] (f buf-id pages)))

(defn list/navigation/section
  "Jump forward or backward by DELTA section headers in sectioned list/grid buffer BUF-ID."
  [buf-id delta]
  (when-let [f (get runtime/seam-impl :list/navigation/section)] (f buf-id delta)))

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/vars :prefix "")
(import core/errors :prefix "")
(import core/scope :prefix "")
(import core/async :prefix "")
(import core/effect :prefix "")
(import core/schema :prefix "")
(import core/history :prefix "")
(import ui/prompt :prefix "")
(import ui/log :prefix "")
(import core/commands :prefix "")
(import core/advice :prefix "")
(import core/modes :prefix "")
(import core/keymaps :prefix "")
(import core/input :prefix "")
(import ui/decorations :prefix "")
(import core/features :prefix "")
(import workspace/open :prefix "")
(import ui/links :prefix "")
(import core/config :prefix "")
(import core/auto_mode :prefix "")
(import workspace/clipboard :prefix "")
(import workspace/selection :prefix "")
(import ui/nodes :prefix "")
(import ui/components :prefix "")
(import workspace/repl :prefix "")
(import workspace/storage :prefix "")
(import workspace/session :prefix "")
(import workspace/analytics :prefix "")
(import plugins/dialogue :prefix "")
(import ui/completion :prefix "")
(import workspace/footnote :prefix "")
(import plugins/yomitan :prefix "")
(import plugins/ocr :prefix "")
(import plugins/magnifier :prefix "")
(import plugins/calibre :prefix "")
(import plugins/image_viewer :prefix "")
(import ui/sources :prefix "")
(import ui/views :prefix "")
(import ui/welcome :prefix "")
(import workspace/library :prefix "")
(import workspace/buffer :prefix "")
(import ui/chrome :prefix "")
(import ui/floats :prefix "")
(import plugins/comix :prefix "")
(import plugins/discord :prefix "")
(import plugins/tts :prefix "")
(import ui/overlay :prefix "")
(import ui/panes :prefix "")
(ui/layout/bootstrap!)
(import ui/help :prefix "")
(import workspace/vim :prefix "")

# Register built-in runtime modules as provided features so `(feature/require :verso/tts)`
# and `with-eval-after-load` work consistently without mutating frozen plugins.
(each bkw
  [:verso/context :verso/hooks :verso/vars :verso/errors :verso/scope :verso/async
   :verso/effect :verso/schema :verso/history :verso/prompt :verso/log
   :verso/commands :verso/advice :verso/modes :verso/keymaps :verso/input
   :verso/overlay :verso/decorations :verso/features :verso/open :verso/links :verso/config :verso/auto-mode
   :verso/clipboard :verso/selection :verso/repl :verso/storage :verso/session
   :verso/analytics :verso/dialogue :verso/completion :verso/footnote
   :verso/yomitan :verso/ocr :verso/magnifier :verso/calibre :verso/comix
   :verso/discord :verso/tts :verso/image-viewer :verso/welcome :verso/library
   :verso/buffer :verso/ui :verso/ui-nodes :verso/ui-sources :verso/ui-views :verso/ui-components :verso/ui-floats :verso/ui-panes :verso/help :verso/vim]
  (feature/provide bkw :builtin))

# Initialize the unified *Log* buffer and install policy error handlers.
(log/init)
(errors/install-handlers)

# Give the completion popup full access to all imported/core symbols
(repl/set-env (curenv))

# IPC Handlers invoked by C++ daemon socket
(defn ipc/set-activation-token
  "Forward an XDG desktop activation token TOK to the UI host before raising/opening a frame."
  [tok]
  (when (and tok (not (empty? tok)))
    (ipc/activation/token-set tok)))

(defn ipc/open-files
  "IPC handler: open each filesystem path in PATHS using `open/resolve` and optional activation token TOK."
  [paths &opt tok]
  (ipc/set-activation-token tok)
  (each p paths
    # CLI/IPC paths arrive untyped: let the registered `open/resolve`
    # predicates choose the handler (directory -> directory browser,
    # image extension -> image gallery, anything else -> document).
    # Forcing :document here sent images to PDF mode and handed directories
    # to document-open as if they were files. verso/open-path stays as-is for
    # callers that explicitly want document handling.
    (open/resolve p {:target-pid nil}))
  (when-let [fid (frame/window/current)]
    (ui/refresh-chrome fid)
    fid))

(defn ipc/open-default
  "IPC handler: focus existing frame or open the startup buffer (`:welcome`, `:library`, or `:session`) on first launch."
  [&opt tok]
  (ipc/set-activation-token tok)
  (if-let [fid (frame/window/current)]
    (do
      (frame/window/focus fid)
      (ui/refresh-chrome fid)
      fid)
    # :ui/startup/view advertises only :welcome (the fallback), :library and
    # :session. Calibre metadata is merged into the *Library* buffer by
    # library/refresh, so there is no separate :calibre startup buffer.
    (let [sview (keyword (get-opt :ui/startup/view :welcome))
          auto? (or (true? (get-opt :session/auto-restore false)) (= sview :session))]
      (if (and auto? (session/restore true) (frame/window/current))
        (let [rfid (frame/window/current)]
          (ui/refresh-chrome rfid)
          rfid)
        (if (= sview :library)
          (let [lib-bid (library/ensure-buffer)]
            (library/refresh)
            (def fid (frame/window/new {:title "verso" :buf lib-bid}))
            (ui/refresh-chrome fid)
            fid)
          (let [wb (welcome/ensure-buffer)]
              (def fid (frame/window/new {:title "verso" :buf wb}))
              (ui/refresh-chrome fid)
              fid))))))

(hook/add :on-daemon-start :session-auto-restore
  (fn []
    (when (and (empty? (frame/window/list)) (true? (get-opt :session/auto-restore false)))
      (when (session/restore true)
        (each fid (frame/window/list)
          (ui/refresh-chrome fid)))))
  {:priority 25})

(hook/add :on-daemon-start :yomitan-preload-and-auto
  (fn []
    # Defer both SQLite touches off the startup path: the preload is a single
    # combined query, but COUNT(*) on a large dictionary table still costs
    # I/O. The bounded one-shot timer keeps startup non-blocking; no dead
    # sys/job/spawn is involved.
    (scope/timer :global 800
      (fn []
        (yomitan/preload)
        (yomitan/ensure-default-dicts false))))
  {:priority 80})

# First-launch user init.janet auto-export + load + per-file fs/watch/set hot-reload
(defn- init-user-config []
  (def cli (or (try (sys/cli/opts) ([_ _] nil)) @{}))
  (def custom-init (string/trim (string (or (get cli :init-file) ""))))
  (def no-init? (true? (get cli :no-init false)))
  (def check-config? (true? (get cli :check-config false)))
  (set config/debug-init (true? (get cli :debug-init false)))
  (set config/init-error nil)
  (when (not no-init?)
    (def using-custom? (not (empty? custom-init)))
    (def user-init (if using-custom? custom-init (config/user-init-path)))
    (config/set-active-init-path user-init)
    (when (not using-custom?)
      (config/ensure-load-path-dirs)
      (config/ensure-default-init))
    (if (= :file ((or (os/stat user-init) {}) :mode))
      (do
        # A broken user config must not prevent the daemon from starting.
        (try
          (config/eval-user-init user-init)
          ([err fib]
            (def st
              (try
                (let [buf @""]
                  (with-dyns [:err buf :err-color false]
                    (debug/stacktrace fib err ""))
                  (string/trim (string buf)))
                ([_ _] "")))
            (set config/init-error @{:path user-init :error (string err) :stack st})
            (if config/debug-init
              (do
                (eprintf "verso [--debug-init]: error in %s: %v\n%s\n" user-init err st)
                (errors/report err {:phase :init :path user-init} fib :config)
                (when (not (empty? (frame/window/list)))
                  (errors/open-warnings)))
              (unless check-config?
                (eprintf "verso: ignoring invalid user config %s: %v\n" user-init err)))))
        (unless check-config?
          (config/watch user-init)))
      (when (and check-config? using-custom?)
        (set config/init-error @{:path user-init :error (string "Init file not found: " user-init) :stack ""})))
    (unless check-config?
      (config/scan-load-path)))
  # Single startup path: config/finalize applies theme, view opts, overlay/REPL,
  # and changed option callbacks in deterministic order exactly once.
  (config/finalize))

(config/set-env (curenv))
(config/set-post-reload-fn
  (fn []
    (advice/install)
    (keymaps/invalidate)
    (modes/derive-key-hints)))
(init-user-config)
(advice/install)
(let [cli (or (try (sys/cli/opts) ([_ _] nil)) @{})]
  (when (true? (get cli :check-config false))
    (def chk (config/check))
    (def fmt (if (true? (get cli :json false)) :json :text))
    (eprintf "%s\n" (config/format-check chk fmt))
    (ipc/daemon/quit (if (chk :ok) 0 1))))
(let [tm (os/getenv "VERSO_TEST_MODE")]
  (when (and tm (not= tm "") (not= tm "0"))
    (import core/testing :prefix "")))
