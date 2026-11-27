# runtime/session.janet — Workspace Session Persistence (Frames, Splits, Docs & View State)

(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")

(var session/save-timer nil)
(var session/restoring false)

(defn session/init-schema []
  (sys/db-exec
    "CREATE TABLE IF NOT EXISTS workspace_sessions (
       name TEXT PRIMARY KEY,
       payload TEXT NOT NULL,
       updated_at INTEGER NOT NULL
     );"))

(defn session/collect-snapshot []
  (def frames-out @[])
  (each fid (frame/list)
    (when-let [f (frame/serialize fid)]
      (array/push frames-out f)))
  @{:version 1
    :current-frame (frame/current)
    :frames frames-out})

(defcmd session/save "Save current Frame/Pane workspace layout & documents to SQLite" [&opt silent]
  (session/init-schema)
  (def snap (session/collect-snapshot))
  (when (> (length (snap :frames)) 0)
    (def payload (json/encode snap))
    (sys/db-exec
      "INSERT INTO workspace_sessions(name, payload, updated_at)
       VALUES(?1, ?2, ?3)
       ON CONFLICT(name) DO UPDATE SET payload=excluded.payload, updated_at=excluded.updated_at;"
      @["default" payload (os/time)])
    (unless silent
      (ui/notify :info "Workspace session saved" {:timeout-ms 1500})))
  true)

(defn- apply-leaf-state [pid node doc-cache]
  (def btype (get node :buf-type "text"))
  (def path (get node :path))
  (cond
    (and (= btype "document") (string? path) (not (empty? path))
         (= :file ((or (os/stat path) {}) :mode)))
    (try
      (let [res (or (get doc-cache path) (doc/open path))]
        (when (number? res)
          (put doc-cache path res)
          (pane/set-buf pid res)
          (when-let [z (get node :zoom)] (doc/set-zoom res z))
          (when-let [sm (get node :scroll-mode)]
            (doc/set-mode res (if (= sm "paged") :paged :continuous)))
          (when-let [rc (get node :recolor)]
            (let [k (keyword rc)]
              (when (not= k :none) (doc/set-recolor res k))))
          (when-let [p (get node :page)]
            (doc/goto res p))))
      ([_ _] nil))

    true
    (let [title (or (get node :title) "scratch")]
      (when-let [match-bid (find |(= (buf/title $) title) (buf/list))]
        (pane/set-buf pid match-bid)))))

(defn- restore-tree [pid node old-focused doc-cache]
  (if (get node :leaf)
    (do
      (apply-leaf-state pid node doc-cache)
      (if (= (get node :pane-id) old-focused) pid nil))
    (let [orient-str (get node :orient "vertical")
          orient (if (= orient-str "horizontal") :horizontal :vertical)
          pid2 (pane/split pid orient)
          f1 (when-let [ch1 (get node :first)] (restore-tree pid ch1 old-focused doc-cache))
          f2 (when-let [ch2 (get node :second)] (restore-tree pid2 ch2 old-focused doc-cache))]
      (or f1 f2))))

(defcmd session/restore "Restore saved workspace layout & open documents from SQLite" [&opt quiet]
  (session/init-schema)
  (def rows (sys/db-query "SELECT payload FROM workspace_sessions WHERE name = 'default';"))
  (if (empty? rows)
    (do
      (unless quiet (ui/notify :info "No saved workspace session found" {:timeout-ms 1500}))
      false)
    (let [snap (json/decode ((rows 0) :payload))
          fspecs (get snap :frames @[])]
      (if (empty? fspecs)
        false
        (do
          (set session/restoring true)
          (def doc-cache @{})
          (defer (set session/restoring false)
            (try
              (do
                (def existing-frames (frame/list))
                (for i 0 (length fspecs)
                  (def fspec (fspecs i))
                  (def fid
                    (if (< i (length existing-frames))
                      (existing-frames i)
                      (frame/new {:title "verso"
                                  :width (or (get fspec :width) 1360)
                                  :height (or (get fspec :height) 860)})))
                  (def root-pid (first (frame/panes fid)))
                  (when root-pid
                    (pane/close-others root-pid)
                    (def tree (get fspec :tree))
                    (when tree
                      (def focus-pid (restore-tree root-pid tree (get fspec :focused-pane) doc-cache))
                      (when focus-pid (pane/focus focus-pid)))))
                (when-let [cf (first (frame/list))]
                  (frame/focus cf))
                (unless quiet
                  (ui/notify :info "Workspace session restored" {:timeout-ms 1500}))
                true)
              ([err _fib]
               (ui/notify :error (string "Session restore error: " err))
               false))))))))

(defn session/schedule-save []
  (unless session/restoring
    (when session/save-timer
      (sys/timer-cancel session/save-timer)
      (set session/save-timer nil))
    (def ms (max 250 (or (get-opt :session-save-debounce-ms) 1500)))
    (set session/save-timer
         (sys/timer ms (fn []
                         (set session/save-timer nil)
                         (session/save true))))))

(hook/add :on-page-turn :session-debounce (fn [_ _] (session/schedule-save)) {:priority 95})
(hook/add :on-doc-open :session-debounce (fn [_ _] (session/schedule-save)) {:priority 95})
(hook/add :on-doc-close :session-debounce (fn [_ _] (session/schedule-save)) {:priority 95})
(hook/add :on-buf-switch :session-debounce (fn [_] (session/schedule-save)) {:priority 95})
(hook/add :on-daemon-quit :session-flush
  (fn []
    (when session/save-timer
      (sys/timer-cancel session/save-timer)
      (set session/save-timer nil))
    (session/save true))
  {:priority 10})
