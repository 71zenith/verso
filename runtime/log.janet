# runtime/log.janet — Single Unified *Log* Internal Buffer

(import hooks :prefix "")
(import commands :prefix "")

(var log/buf-id nil)
(def log/entries @[])
(def log/max-entries 2000)

(defn- format-timestamp [&opt unix-sec]
  (def d (os/date (or unix-sec (os/time)) true))
  (string/format "%02d:%02d:%02d"
                 (get d :hours 0)
                 (get d :minutes 0)
                 (get d :seconds 0)))

(defn log/buffer-id []
  (unless log/buf-id
    (set log/buf-id (buf/create :text {:title "*Log*"
                                       :internal true
                                       :content "verso *Log*\n\n"})))
  log/buf-id)

(defn log/append
  "Append a level-tagged, timestamped entry to the unified *Log* buffer."
  [level msg]
  (def bid (log/buffer-id))
  (def lvl (string/ascii-upper (string (or level :log))))
  (def line (string "[" (format-timestamp) "] [" lvl "] " (string msg) "\n"))
  (array/push log/entries line)
  (when (> (length log/entries) log/max-entries)
    (array/remove log/entries 0 (- (length log/entries) log/max-entries)))
  (when bid
    (text/append bid line))
  line)

(defn log/clear []
  (array/clear log/entries)
  (when-let [bid (log/buffer-id)]
    (text/set-content bid "verso *Log*\n\n")))

(defn log/get-text []
  (if-let [bid (log/buffer-id)]
    (or (text/get-content bid) "")
    ""))

(defcmd log/open "Open unified *Log* buffer" []
  (def bid (log/buffer-id))
  (when-let [fid (frame/current)
             pid (frame/active-pane fid)]
    (pane/set-buf pid bid))
  bid)

(defn log/init []
  (log/buffer-id)
  (setdyn :verso/log-fn log/append)
  log/buf-id)
