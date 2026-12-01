# runtime/init.janet — verso Main Janet Entrypoint

(import context :prefix "")
(import hooks :prefix "")
(import vars :prefix "")
(import errors :prefix "")
(import scope :prefix "")
(import effect :prefix "")
(import schema :prefix "")
(import history :prefix "")
(import prompt :prefix "")
(import log :prefix "")
(import commands :prefix "")
(import advice :prefix "")
(import modes :prefix "")
(import keymaps :prefix "")
(import input :prefix "")
(import overlay :prefix "")
(import decorations :prefix "")
(import features :prefix "")
(import open :prefix "")
(import config :prefix "")
(import clipboard :prefix "")
(import selection :prefix "")
(import repl :prefix "")
(import storage :prefix "")
(import session :prefix "")
(import analytics :prefix "")
(import plugins/dialogue :prefix "")
(import completion :prefix "")
(import footnote :prefix "")
(import plugins/yomitan :prefix "")
(import plugins/ocr :prefix "")
(import plugins/magnifier :prefix "")
(import plugins/calibre :prefix "")
(import plugins/comix :prefix "")
(import plugins/discord :prefix "")
(import plugins/tts :prefix "")
(import plugins/image_viewer :prefix "")
(import welcome :prefix "")
(import library :prefix "")
(import ui :prefix "")
(import help :prefix "")
(import vim :prefix "")

# Register built-in runtime modules as provided features so `(feature/require :verso/tts)`
# and `with-eval-after-load` work consistently without mutating frozen plugins.
(each bkw
  [:verso/context :verso/hooks :verso/vars :verso/errors :verso/scope
   :verso/effect :verso/schema :verso/history :verso/prompt :verso/log
   :verso/commands :verso/advice :verso/modes :verso/keymaps :verso/input
   :verso/overlay :verso/decorations :verso/features :verso/open :verso/config
   :verso/clipboard :verso/selection :verso/repl :verso/storage :verso/session
   :verso/analytics :verso/dialogue :verso/completion :verso/footnote
   :verso/yomitan :verso/ocr :verso/magnifier :verso/calibre :verso/comix
   :verso/discord :verso/tts :verso/image-viewer :verso/welcome :verso/library
   :verso/ui :verso/help :verso/vim]
  (feature/provide bkw :builtin))

# Initialize the unified *Log* buffer and install policy error handlers.
(log/init)
(errors/install-handlers)

# Give the completion popup full access to all imported/core symbols
(repl/set-env (curenv))

# IPC Handlers invoked by C++ daemon socket
(defn ipc/set-activation-token [tok]
  (when (and tok (not (empty? tok)))
    (ipc/activation/token-set tok)))

(defn ipc/open-files [paths &opt tok]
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

(defn ipc/open-default [&opt tok]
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

# First-launch user init.janet auto-export + load + fs/watch/set hot-reload
(var user-init-reload-timer nil)

(defn- init-user-config []
  (def cli (or (try (sys/cli/opts) ([_ _] nil)) @{}))
  (def custom-init (string/trim (string (or (get cli :init-file) ""))))
  (do
    (def using-custom? (not (empty? custom-init)))
    (def user-init (if using-custom? custom-init (config/user-init-path)))
    (config/set-active-init-path user-init)
    (when (not using-custom?)
      (config/ensure-load-path-dirs)
      (config/ensure-default-init))
    (when (= :file ((or (os/stat user-init) {}) :mode))
      # A broken user config must not prevent the daemon from starting.
      (try
        (do
          (config/eval-user-init user-init)
          (config/apply-init-opts))
        ([err fib]
          (eprintf "verso: ignoring invalid user config %s: %v\n" user-init err)))
      (do
        (try
          (scope/watch :global user-init
            (fn [_p ev]
              (when (or (= ev :changed) (= ev :created) (= ev :renamed))
                (when user-init-reload-timer
                  (scope/unregister :global user-init-reload-timer)
                  (sys/timer/cancel user-init-reload-timer)
                  (set user-init-reload-timer nil))
                (set user-init-reload-timer
                  (scope/timer :global 180
                    (fn []
                      (set user-init-reload-timer nil)
                      (config/reload)))))))
          ([_err _f] nil)))))
  # Single startup path: config.janet's sync-view-opts applies the view opts
  # (the same path config/reload uses), so values are set exactly once here.
  (config/sync-view-opts nil)
  (overlay/meta/style-set (keyword (or (get-opt :ui/chrome/meta-style) :compact)))
  (overlay/width/set (max 480 (or (get-opt :ui/chrome/overlay-width) 620)))
  (set modes/key-hints-delay-ms (or (get-opt :keys/hints-delay-ms) 280))
  (magnifier/sync-opts)
  (theme/load (get-opt :theme/name :dark) true))

(config/set-env (curenv))
(config/set-post-reload-fn
  (fn []
    (advice/install)
    (keymaps/invalidate)
    (modes/derive-key-hints)))
(init-user-config)
(advice/install)
(let [tm (os/getenv "VERSO_TEST_MODE")]
  (when (and tm (not= tm "") (not= tm "0"))
    (import testing :prefix "")))
