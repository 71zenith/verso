# runtime/workspace/session.janet — Workspace Session Persistence (Frames, Splits, Docs & View State)

(import core/hooks :prefix "")
(import core/scope :prefix "")
(import core/vars :prefix "")
(import core/modes :prefix "")
(import core/commands :prefix "")
(import core/config :prefix "")
(import workspace/storage :prefix "")

(var session/save-timer nil)
(var session/restoring false)

(storage/register-schema :session
  @["CREATE TABLE IF NOT EXISTS workspace_sessions (
       name TEXT PRIMARY KEY,
       payload TEXT NOT NULL,
       updated_at INTEGER NOT NULL
     );"])

# Thin idempotent wrapper: the schema is registered at import time above.
(defn session/init-schema
  "Idempotent helper kept for callers; returns true since schema migrations run on module load."
  []
  true)
(defn- attach-leaf-vars [node doc-vars]
  (when (or (table? node) (struct? node))
    (if (get node :leaf)
      (when-let [pid (get node :pane-id)
                 bid (try (pane/buffer/get pid) ([_ _] nil))]
        (def bvars (vars/serialize-buffer bid))
        (def bmodes (mode/serialize-buffer bid))
        (def dh (when (= (keyword (get node :buf-type :text)) :document)
                  (storage/doc-hash bid)))
        (when dh (put node :doc-hash dh))
        (when (> (length bvars) 0)
          (put node :vars bvars)
          (when dh (put doc-vars dh bvars)))
        (when (> (length bmodes) 0)
          (put node :modes @{:v 1 :modes bmodes})))
      (do
        (attach-leaf-vars (get node :first) doc-vars)
        (attach-leaf-vars (get node :second) doc-vars)))))

(defn session/collect-snapshot
  "Serialize open frames, pane trees, buffer variables, and active modes into a session snapshot table."
  []
  (def frames-out @[])
  (def doc-vars @{})
  (each fid (frame/window/list)
    (when-let [f (frame/layout/serialize fid)]
      (attach-leaf-vars (get f :tree) doc-vars)
      (array/push frames-out f)))
  (def snap @{:version 1 :current-frame (frame/window/current) :frames frames-out})
  (when (> (length doc-vars) 0) (put snap :doc-vars doc-vars))
  snap)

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
    (unless silent (ui/notification/send :info "Workspace session saved" {:timeout-ms 1500})))
  true)

(defn- restore-leaf-vars [bid node doc-vars]
  (when bid
    (def dh (or (get node :doc-hash)
                (when (= (keyword (get node :buf-type :text)) :document)
                  (storage/doc-hash bid))))
    (def saved-vars
      (or (get node :vars)
          (when (and dh (or (table? doc-vars) (struct? doc-vars)))
            (or (get doc-vars (keyword dh)) (get doc-vars dh)))))
    (when (or (table? saved-vars) (struct? saved-vars))
      (vars/restore-buffer bid saved-vars)
      (eachp [vname vval] saved-vars
        (def ks (string vname))
        (when (string/has-prefix? "option/" ks)
          (def opt-k (keyword (string/slice ks (length "option/"))))
          (when (get config/options opt-k)
            (set-opt-local opt-k vval {:buffer bid})))))
    (when-let [saved-modes (get node :modes)]
      (mode/restore-buffer bid saved-modes))))

(defn- apply-leaf-state [pid node doc-cache &opt doc-vars]
  (def btype (get node :buf-type "text"))
  (def path (get node :path))
  (var target-bid nil)
  (cond
    (and (= btype "document") (string? path) (not (empty? path)) (= :file ((or (os/stat path) {}) :mode)))
    (try
      (let [res (or (get doc-cache path) (doc/lifecycle/open path))]
        (when (number? res)
          (set target-bid res)
          (put doc-cache path res)
          (pane/buffer/set pid res)
          (when-let [z (get node :zoom)] (doc/zoom/set res z))
          (when-let [rc (get node :recolor)]
            (let [k (keyword rc)] (when (not= k :none) (doc/recolor/set res k))))
          (when-let [p (get node :page)] (doc/navigation/goto res p))))
      ([_ _] nil))
    true
    (let [title (or (get node :title) "scratch")]
      (when-let [match-bid (find |(= (buf/state/title $) title) (buf/lifecycle/list))]
        (set target-bid match-bid)
        (pane/buffer/set pid match-bid))))
  (restore-leaf-vars target-bid node doc-vars))

(defn- restore-tree [pid node old-focused doc-cache &opt doc-vars]
  (if (get node :leaf)
    (do
      (apply-leaf-state pid node doc-cache doc-vars)
      (if (= (get node :pane-id) old-focused) pid nil))
    (let [orient-str (get node :orient "vertical")
          orient (if (= orient-str "horizontal") :horizontal :vertical)
          pid2 (pane/layout/split pid orient)]
      (def f1 (when-let [ch1 (get node :first)] (restore-tree pid ch1 old-focused doc-cache doc-vars)))
      (def f2 (when-let [ch2 (get node :second)] (restore-tree pid2 ch2 old-focused doc-cache doc-vars)))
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
          (def doc-vars (get snap :doc-vars))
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
                      (def focus-pid (restore-tree root-pid tree (get fspec :focused-pane) doc-cache doc-vars))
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

(defn session/schedule-save
  "Schedule a debounced asynchronous `session/save` unless a session restore is currently in flight."
  []
  (unless session/restoring
    (when session/save-timer
      (scope/unregister :global session/save-timer)
      (try (sys/timer/cancel session/save-timer) ([_ _] nil))
      (set session/save-timer nil))
    (def ms (max 250 (or (get-opt :session/save-debounce-ms) 1500)))
    (set session/save-timer
         (scope/timer :global ms
           (fn []
             (set session/save-timer nil)
             (session/save true))))))

(hook/add :on-page-turn :session-debounce (fn [_ _] (session/schedule-save)) {:priority 95})
(hook/add :on-doc-open :session-debounce (fn [_ _] (session/schedule-save)) {:priority 95})
(hook/add :on-doc-close :session-debounce (fn [_ _] (session/schedule-save)) {:priority 95})
(hook/add :on-buf-switch :session-debounce (fn [_] (session/schedule-save)) {:priority 95})
(hook/add :on-daemon-quit :session-flush
  (fn []
    (when session/save-timer
      (scope/unregister :global session/save-timer)
      (try (sys/timer/cancel session/save-timer) ([_ _] nil))
      (set session/save-timer nil))
    (session/save true))
  {:priority 10})
