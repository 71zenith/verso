# runtime/session.janet — Workspace Session Persistence (Frames, Splits, Docs & View State)

(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")
(import storage :prefix "")

(var session/save-timer nil)
(var session/restoring false)

(storage/register-schema :session
  @["CREATE TABLE IF NOT EXISTS workspace_sessions (
       name TEXT PRIMARY KEY,
       payload TEXT NOT NULL,
       updated_at INTEGER NOT NULL
     );"])

# Thin idempotent wrapper: the schema is registered at import time above.
(defn session/init-schema [] true)

(defn session/collect-snapshot []
  (def frames-out @[])
  (each fid (frame/window/list)
    (when-let [f (frame/layout/serialize fid)]
      (array/push frames-out f)))
  @{:version 1
    :current-frame (frame/window/current)
    :frames frames-out})

(defcmd session/save "Save current Frame/Pane workspace layout & documents to SQLite" [&opt silent]
  (session/init-schema)
  (def snap (session/collect-snapshot))
  (when (> (length (snap :frames)) 0)
    (def payload (json/value/encode snap))
    (db/sql/exec
      "INSERT INTO workspace_sessions(name, payload, updated_at)
       VALUES(?1, ?2, ?3)
       ON CONFLICT(name) DO UPDATE SET payload=excluded.payload, updated_at=excluded.updated_at;"
      @["default" payload (os/time)])
    (unless silent
      (ui/notification/send :info "Workspace session saved" {:timeout-ms 1500})))
  true)

(defn- apply-leaf-state [pid node doc-cache]
  (def btype (get node :buf-type "text"))
  (def path (get node :path))
  (cond
    (and (= btype "document") (string? path) (not (empty? path))
         (= :file ((or (os/stat path) {}) :mode)))
    (try
      (let [res (or (get doc-cache path) (doc/lifecycle/open path))]
        (when (number? res)
          (put doc-cache path res)
          (pane/buffer/set pid res)
          (when-let [z (get node :zoom)] (doc/zoom/set res z))
          (when-let [rc (get node :recolor)]
            (let [k (keyword rc)]
              (when (not= k :none) (doc/recolor/set res k))))
          (when-let [p (get node :page)]
            (doc/navigation/goto res p))))
      ([_ _] nil))

    true
    (let [title (or (get node :title) "scratch")]
      (when-let [match-bid (find |(= (buf/state/title $) title) (buf/lifecycle/list))]
        (pane/buffer/set pid match-bid)))))

(defn- restore-tree [pid node old-focused doc-cache]
  (if (get node :leaf)
    (do
      (apply-leaf-state pid node doc-cache)
      (if (= (get node :pane-id) old-focused) pid nil))
    (let [orient-str (get node :orient "vertical")
          orient (if (= orient-str "horizontal") :horizontal :vertical)
          pid2 (pane/layout/split pid orient)]
      (def f1 (when-let [ch1 (get node :first)] (restore-tree pid ch1 old-focused doc-cache)))
      (def f2 (when-let [ch2 (get node :second)] (restore-tree pid2 ch2 old-focused doc-cache)))
      (or f1 f2))))

(defcmd session/restore "Restore saved workspace layout & open documents from SQLite" [&opt quiet]
  (session/init-schema)
  (def rows (db/sql/query "SELECT payload FROM workspace_sessions WHERE name = 'default';"))
  (if (empty? rows)
    (do
      (unless quiet (ui/notification/send :info "No saved workspace session found" {:timeout-ms 1500}))
      false)
    (let [snap (try (json/value/decode ((rows 0) :payload))
                    ([err _fib]
                     (ui/notification/send :error (string "Session restore error: " err))
                     nil))
          fspecs (get snap :frames @[])]
      (if (empty? fspecs)
        false
        (do
          (set session/restoring true)
          (def doc-cache @{})
          (defer (set session/restoring false)
            (try
              (do
                (def existing-frames (frame/window/list))
                (def restored-frames @[])
                (for i 0 (length fspecs)
                  (def fspec (fspecs i))
                  (def fid
                    (if (< i (length existing-frames))
                      (existing-frames i)
                      (frame/window/new {:title "verso"
                                  :width (or (get fspec :width) 1360)
                                  :height (or (get fspec :height) 860)})))
                  (array/push restored-frames fid)
                  (def root-pid (first (frame/layout/panes fid)))
                  (when root-pid
                    (pane/layout/close-others root-pid)
                    (def tree (get fspec :tree))
                    (when tree
                      (def focus-pid (restore-tree root-pid tree (get fspec :focused-pane) doc-cache))
                      (when focus-pid (pane/focus/id focus-pid)))))
                # Focus the saved current frame when it survived the restore;
                # fall back to the first restored frame otherwise. Snapshots
                # without :current-frame take the same fallback path.
                (def saved-cur (get snap :current-frame))
                (def cf (or (when saved-cur (find |(= $ saved-cur) restored-frames))
                            (first restored-frames)))
                (when cf (frame/window/focus cf))
                (unless quiet
                  (ui/notification/send :info "Workspace session restored" {:timeout-ms 1500}))
                true)
              ([err _fib]
               (ui/notification/send :error (string "Session restore error: " err))
               false))))))))

(defn session/schedule-save []
  (unless session/restoring
    (when session/save-timer
      (sys/timer/cancel session/save-timer)
      (set session/save-timer nil))
    (def ms (max 250 (or (get-opt :session/save-debounce-ms) 1500)))
    (set session/save-timer
         (sys/timer/set ms (fn []
                         (set session/save-timer nil)
                         (session/save true))))))

(hook/add :on-page-turn :session-debounce (fn [_ _] (session/schedule-save)) {:priority 95})
(hook/add :on-doc-open :session-debounce (fn [_ _] (session/schedule-save)) {:priority 95})
(hook/add :on-doc-close :session-debounce (fn [_ _] (session/schedule-save)) {:priority 95})
(hook/add :on-buf-switch :session-debounce (fn [_] (session/schedule-save)) {:priority 95})
(hook/add :on-daemon-quit :session-flush
  (fn []
    (when session/save-timer
      (sys/timer/cancel session/save-timer)
      (set session/save-timer nil))
    (session/save true))
  {:priority 10})
