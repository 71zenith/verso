# runtime/plugins/discord.janet — Native Discord Rich Presence Integration

(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")
(import ui :prefix "")

(var discord/connected? false)
(var discord/connecting? false)
(var discord/last-connect-attempt 0)
(var discord/timer nil)
(var discord/last-activity-key nil)
(var discord/reconnect-backoff-sec 30)

(defn- log-rpc [lvl msg]
  (try
    (if-let [lfn (dyn :verso/log-fn)]
      (lfn lvl msg)
      (eprintf "[%s] %s\n" (string lvl) (string msg)))
    ([_ _] nil)))

(defn discord/build-activity
  "Build the current Discord Rich Presence payload for the active or specified buffer."
  [&opt buf-id]
  (def bid
    (or buf-id
        (when-let [fid (frame/window/current)
                   pid (frame/focus/pane fid)]
          (pane/buffer/get pid))))
  (def info (when (and bid (= (buf/state/type bid) :document)) (doc/state/info bid)))
  (if (and info (not (info :needs-password)))
    (let [raw-title (or (info :title) "")
          title (if (empty? raw-title) (or (buf/state/title bid) "Untitled") raw-title)
          show-title? (true? (get-opt :discord-show-title true))
          show-chap? (true? (get-opt :discord-show-chapter true))
          show-page? (true? (get-opt :discord-show-page true))
          details (if show-title? (string "Reading " title) "Reading in verso")
          pages (max 1 (get info :pages 1))
          page (max 1 (min pages (get info :page 1)))
          chap (when show-chap? (ui/find-active-chapter (doc/content/toc bid) page pages))
          parts @[]]
      (when (and chap (not (empty? (or (chap :title) ""))))
        (array/push parts (chap :title)))
      (when show-page?
        (array/push parts (string/format "Page %d / %d" page pages)))
      (def state (if (empty? parts) "In document" (string/join parts " · ")))
      @{:details details
        :state state
        :large-image "verso"
        :large-text (if show-title? title "verso")})
    @{:details "verso"
      :state (or (get-opt :discord-idle-text) "On the dashboard")
      :large-image "verso"
      :large-text "verso"}))

(defn discord/sync-now [&opt force]
  (if (not (true? (get-opt :discord-rpc-enabled false)))
    (when (or discord/connected? ((discord/session/status) :connected))
      (try (discord/activity/clear) ([_ _] nil))
      (try (discord/session/disconnect) ([_ _] nil))
      (set discord/connected? false)
      (set discord/last-activity-key nil)
      nil)
    (let [cid (string/trim (string (or (get-opt :discord-client-id) "")))]
      (if (empty? cid)
        (do
          (log-rpc :warn "Discord RPC enabled but :discord-client-id is empty")
          nil)
        (let [st (try (discord/session/status) ([_ _] {:connected false}))]
          (if (true? (st :connected))
            (do
              (set discord/connected? true)
              (def act (discord/build-activity))
              (def akey (string (act :details) "|" (act :state)))
              (when (or force (not= akey discord/last-activity-key))
                (set discord/last-activity-key akey)
                (discord/activity/set act
                  (fn [ok err]
                    (if ok
                      (log-rpc :rpc (string "Updated activity: " (act :details) " — " (act :state)))
                      (do
                        (set discord/connected? false)
                        (set discord/last-activity-key nil)
                        (when err
                          (log-rpc :warn (string "Discord RPC update failed: " err)))))))))
            (let [now (os/time)]
              (when (and (not discord/connecting?)
                         (or force (>= (- now discord/last-connect-attempt) discord/reconnect-backoff-sec)))
                (set discord/connecting? true)
                (set discord/last-connect-attempt now)
                (discord/session/connect cid nil
                  (fn [ok err]
                    (set discord/connecting? false)
                    (if ok
                      (do
                        (set discord/connected? true)
                        (set discord/last-activity-key nil)
                        (log-rpc :rpc "Discord Rich Presence connected")
                        (discord/sync-now true))
                      (do
                        (set discord/connected? false)
                        (log-rpc :warn (string "Discord RPC connect failed: " (or err "socket unavailable")))))))))))))))

(defn discord/schedule-sync [&opt delay-ms force]
  (when discord/timer
    (try (sys/timer/cancel discord/timer) ([_ _] nil))
    (set discord/timer nil))
  (set discord/timer
       (sys/timer/set (max 10 (or delay-ms 1500))
         (fn []
           (set discord/timer nil)
           (discord/sync-now force)))))

(defcmd discord/toggle "Toggle Discord Rich Presence on or off" []
  (def nxt (not (true? (get-opt :discord-rpc-enabled false))))
  (set-opt :discord-rpc-enabled nxt)
  (if nxt
    (if (empty? (string/trim (string (or (get-opt :discord-client-id) ""))))
      (ui/notification/send :warn "Discord RPC enabled; set :discord-client-id to connect")
      (do
        (set discord/last-connect-attempt 0)
        (discord/sync-now true)
        (ui/notification/send :info "Discord RPC enabled" {:timeout-ms 1200})))
    (do
      (discord/sync-now true)
      (ui/notification/send :info "Discord RPC disabled" {:timeout-ms 1200})))
  nxt)

(defcmd discord/show-status "Show Discord Rich Presence connection status" []
  (def st (try (discord/session/status) ([_ _] {:connected false})))
  (def enabled? (true? (get-opt :discord-rpc-enabled false)))
  (def msg
    (cond
      (not enabled?) "Discord RPC: disabled"
      (true? (st :connected)) "Discord RPC: connected"
      true "Discord RPC: enabled (waiting for Discord IPC socket)"))
  (ui/notification/send :info msg {:timeout-ms 1800})
  st)

(hook/add :on-daemon-start :discord-start
  (fn []
    (when (true? (get-opt :discord-rpc-enabled false))
      (discord/schedule-sync 500 true))))

(hook/add :on-buf-switch :discord-buf
  (fn [_bid]
    (when (true? (get-opt :discord-rpc-enabled false))
      (discord/schedule-sync 1500))))

(hook/add :on-doc-open :discord-open
  (fn [_bid _p]
    (when (true? (get-opt :discord-rpc-enabled false))
      (discord/schedule-sync 1500))))

(hook/add :on-page-turn :discord-page
  (fn [_bid _pg]
    (when (true? (get-opt :discord-rpc-enabled false))
      (discord/schedule-sync 1500))))

(hook/add :on-doc-close :discord-close
  (fn [_bid _p]
    (when (true? (get-opt :discord-rpc-enabled false))
      (discord/schedule-sync 1500))))

(hook/add :on-discord-opt-change :discord-opt
  (fn [_k _v]
    (discord/schedule-sync 150 true)))

(hook/add :on-daemon-quit :discord-quit
  (fn []
    (when discord/timer
      (try (sys/timer/cancel discord/timer) ([_ _] nil))
      (set discord/timer nil))
    (try (discord/activity/clear) ([_ _] nil))
    (try (discord/session/disconnect) ([_ _] nil))
    (set discord/connected? false)))
