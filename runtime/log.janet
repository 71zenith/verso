# runtime/log.janet — Unified Colorized *Log* Buffer (font size from :ui-log-font-size)

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")

(var log/buf-id nil)
(def log/entries @[])
(def log/max-entries 2000)

(defn- pango-escape [s]
  (->> (string (or s ""))
       (string/replace-all "&" "&amp;")
       (string/replace-all "<" "&lt;")
       (string/replace-all ">" "&gt;")))

(defn- format-timestamp [&opt unix-sec]
  (def d (os/date (or unix-sec (os/time)) true))
  (string/format "%02d:%02d:%02d"
                 (get d :hours 0)
                 (get d :minutes 0)
                 (get d :seconds 0)))

(defn- level-color [lvl pal]
  (case lvl
    "OK"      (pal :base0D)
    "INFO"    (pal :base07)
    "WARN"    (pal :base09)
    "WARNING" (pal :base09)
    "ERROR"   (pal :base0A)
    "ERR"     (pal :base0A)
    "FAIL"    (pal :base0A)
    "DEBUG"   (pal :base08)
    "TRACE"   (pal :base08)
    "RPC"     (pal :base0B)
    "DISCORD" (pal :base0B)
    "CMD"     (pal :base0E)
    (pal :base05)))

(defn- header-markup []
  (def pal (theme/palette))
  (string
    "<span foreground=\"" (pal :base07) "\" weight=\"bold\">verso *Log*</span>"
    "<span foreground=\"" (pal :base04) "\">   (c clear)</span>\n\n"))

(defn- ensure-log-mode [bid]
  (when bid
    (unless (mode/active? bid :log-mode)
      (mode/enable bid :log-mode))))

(defn log/buffer-id []
  (unless log/buf-id
    (def bid (buf/create :text {:title "*Log*"
                                :internal true
                                :content ""}))
    (set log/buf-id bid)
    (text/append-markup bid (header-markup))
    (ensure-log-mode bid))
  log/buf-id)

(defn log/append
  "Append a colorized, level-tagged, timestamped entry to *Log*."
  [level msg]
  (def bid (log/buffer-id))
  (def pal (theme/palette))
  (def ts (format-timestamp))
  (def lvl (string/ascii-upper (string (or level :log))))
  (def text-msg (string (or msg "")))
  (def line (string "[" ts "] [" lvl "] " text-msg "\n"))
  (array/push log/entries line)
  (when (> (length log/entries) log/max-entries)
    (array/remove log/entries 0 (- (length log/entries) log/max-entries)))
  (when bid
    (ensure-log-mode bid)
    (def lvl-col (level-color lvl pal))
    (def msg-col
      (cond
        (or (= lvl "ERROR") (= lvl "ERR") (= lvl "FAIL")) (pal :base0A)
        (= lvl "WARN") (pal :base06)
        true (pal :base05)))
    (def markup
      (string
        "<span foreground=\"" (pal :base04) "\">[" (pango-escape ts) "]</span> "
        "<span foreground=\"" lvl-col "\" weight=\"bold\">[" (pango-escape lvl) "]</span> "
        "<span foreground=\"" msg-col "\">" (pango-escape text-msg) "</span>\n"))
    (text/append-markup bid markup))
  line)

(defn log/clear []
  (array/clear log/entries)
  (when-let [bid (log/buffer-id)]
    (text/set-content bid "")
    (text/append-markup bid (header-markup))
    (ensure-log-mode bid)))

(defn log/get-text []
  (if-let [bid (log/buffer-id)]
    (or (text/get-content bid) "")
    ""))

(defcmd log/clear-cmd "Clear all entries in *Log*" []
  (log/clear)
  (ui/notify :info "*Log* cleared" {:timeout-ms 900}))

(defmode :log-mode
  {:keymap @{"c" "log/clear-cmd"}
   :modeline "LOG"})

(defcmd log/open "Open unified *Log* buffer" []
  (def bid (log/buffer-id))
  (ensure-log-mode bid)
  (when-let [fid (frame/current)
             pid (frame/active-pane fid)]
    (pane/set-buf pid bid)
    (hook/run :on-buf-switch bid))
  bid)

(defn log/init []
  (log/buffer-id)
  (setdyn :verso/log-fn log/append)
  log/buf-id)
