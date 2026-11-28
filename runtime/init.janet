# runtime/init.janet — verso Main Janet Entrypoint

(import hooks :prefix "")
(import log :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")
(import repl :prefix "")
(import storage :prefix "")
(import session :prefix "")
(import analytics :prefix "")
(import dialogue :prefix "")
(import completion :prefix "")
(import plugins/footnote :prefix "")
(import plugins/yomitan :prefix "")
(import plugins/ocr :prefix "")
(import plugins/magnifier :prefix "")
(import plugins/calibre :prefix "")
(import plugins/discord :prefix "")
(import plugins/tts :prefix "")
(import welcome :prefix "")
(import library :prefix "")
(import ui :prefix "")
(import vim :prefix "")

# Initialize unified *Log* buffer and SQLite WAL schemas
(log/init)
(repl/init-schema)
(storage/init-schema)
(session/init-schema)
(analytics/init-schema)
(completion/init-schema)
(yomitan/init-schema)
(tts/init-schema)

# Give Corfu completion full access to all imported/core symbols
(repl/set-env (curenv))

(defn- apply-frame-chrome-opts [fid]
  (when (and fid (not (get ui/zen-state fid)))
    (def pid (frame/active-pane fid))
    (def bid (when pid (pane/get-buf pid)))
    (def reader? (and bid (= (buf/type bid) :document)))
    (if reader?
      (do
        (ui/toggle-topbar fid (true? (get-opt :show-headerline true)))
        (ui/toggle-modeline fid (true? (get-opt :show-modeline true))))
      (do
        (ui/toggle-topbar fid false)
        (ui/toggle-modeline fid false)))))

# IPC Handlers invoked by C++ daemon socket
(defn ipc/set-activation-token [tok]
  (when (and tok (not (empty? tok)))
    (daemon/set-activation-token tok)))

(defn ipc/open-files [paths &opt tok]
  (ipc/set-activation-token tok)
  (each p paths
    (verso/open-path p))
  (when-let [fid (frame/current)]
    (apply-frame-chrome-opts fid)
    (ui/refresh-chrome fid)
    fid))

(defn ipc/open-default [&opt tok]
  (ipc/set-activation-token tok)
  (if-let [fid (frame/current)]
    (do
      (frame/focus fid)
      (apply-frame-chrome-opts fid)
      (ui/refresh-chrome fid)
      fid)
    (let [sview (keyword (get-opt :startup-view :welcome))
          auto? (or (true? (get-opt :session-auto-restore false)) (= sview :session))]
      (if (and auto? (session/restore true) (frame/current))
        (let [rfid (frame/current)]
          (apply-frame-chrome-opts rfid)
          (ui/refresh-chrome rfid)
          rfid)
        (if (= sview :library)
          (let [lib-bid (library/ensure-buffer)]
            (library/refresh)
            (def fid (frame/new {:title "verso" :buf lib-bid}))
            (apply-frame-chrome-opts fid)
            (ui/refresh-chrome fid)
            fid)
          (let [wb (welcome/ensure-buffer)]
              (def fid (frame/new {:title "verso" :buf wb}))
              (apply-frame-chrome-opts fid)
              (ui/refresh-chrome fid)
              fid))))))

(hook/add :on-daemon-start :session-auto-restore
  (fn []
    (when (and (empty? (frame/list)) (true? (get-opt :session-auto-restore false)))
      (when (session/restore true)
        (each fid (frame/list)
          (apply-frame-chrome-opts fid)
          (ui/refresh-chrome fid)))))
  {:priority 25})

(hook/add :on-daemon-start :yomitan-preload-and-auto
  (fn []
    (yomitan/preload-async)
    (sys/timer 800
      (fn []
        (yomitan/ensure-default-dicts false))))
  {:priority 80})

# First-launch user init.janet auto-export + load + fs/watch hot-reload
(var user-init-reload-timer nil)

(defn- init-user-config []
  (def cli (or (try (sys/cli-opts) ([_ _] nil)) @{}))
  (def custom-init (string/trim (string (or (get cli :init-file) ""))))
  (do
    (def using-custom? (not (empty? custom-init)))
    (def user-init (if using-custom? custom-init (config/user-init-path)))
    (when (not using-custom?)
      (config/ensure-default-init))
    (when (= :file ((or (os/stat user-init) {}) :mode))
      # Abort startup on syntax/eval errors in user config instead of launching a broken zombie process.
      (config/eval-user-init user-init)
      (do
        (try
          (fs/watch user-init
            (fn [_p ev]
              (when (or (= ev :changed) (= ev :created) (= ev :renamed))
                (when user-init-reload-timer
                  (sys/timer-cancel user-init-reload-timer)
                  (set user-init-reload-timer nil))
                (set user-init-reload-timer
                  (sys/timer 180
                    (fn []
                      (set user-init-reload-timer nil)
                      (config/reload)))))))
          ([_err _f] nil)))))
  (doc/set-view-opts {:zoom-min (get-opt :zoom-min 0.25)
                      :zoom-max (get-opt :zoom-max 5.0)
                      :wheel-zoom-on-cursor (true? (get-opt :wheel-zoom-on-cursor true))
                      :smooth-scroll (true? (get-opt :smooth-scroll true))
                      :auto-resize-on-window (true? (get-opt :auto-resize-on-window true))})
  (overlay/set-marginalia-style (keyword (or (get-opt :marginalia-style) :compact)))
  (overlay/set-width (max 480 (or (get-opt :overlay-width) 620)))
  (set modes/which-key-delay-ms (or (get-opt :which-key-delay-ms) 280))
  (magnifier/sync-opts)
  (theme/load (get-opt :theme :dark) true))

(init-user-config)
