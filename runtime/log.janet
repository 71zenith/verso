# runtime/log.janet — Unified Colorized *Logs* Buffer (font size from :ui-log-font-size)

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")

(var log/buf-id nil)
(def log/entries @[])
(def log/markup-entries @[])
(def log/max-entries 2000)
(def log/search-state @{:query "" :idx 0 :count 0 :matches @[]})

(defn log/stats []
  (var info 0)
  (var errors 0)
  (each line log/entries
    (when (string/find "[INFO]" line) (++ info))
    (when (or (string/find "[ERROR]" line) (string/find "[ERR]" line) (string/find "[FAIL]" line))
      (++ errors)))
  @{:info info :errors errors :total (length log/entries)})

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

(defn- ensure-log-mode [bid]
  (when bid
    (unless (mode/active? bid :log-mode)
      (mode/enable bid :log-mode))))

(defn log/buffer-id []
  (unless (and log/buf-id (find |(= $ log/buf-id) (buf/lifecycle/list)))
    (def bid (buf/lifecycle/create :text {:title "*Logs*"
                                :internal true
                                :content ""}))
    (set log/buf-id bid)
    (ensure-log-mode bid))
  log/buf-id)

(defn log/append
  "Append a colorized, level-tagged, timestamped entry to *Logs*."
  [level msg]
  (def bid (log/buffer-id))
  (def pal (theme/palette))
  (def ts (format-timestamp))
  (def lvl (string/ascii-upper (string (or level :log))))
  (def text-msg (string (or msg "")))
  (def line (string "[" ts "] [" lvl "] " text-msg "\n"))
  (array/push log/entries line)
  (var trimmed? false)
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
    (array/push log/markup-entries markup)
    (when (> (length log/entries) log/max-entries)
      (def drop (- (length log/entries) log/max-entries))
      (array/remove log/entries 0 drop)
      (array/remove log/markup-entries 0 drop)
      (text/content/set bid "")
      (each m log/markup-entries (text/content/markup-append bid m))
      (set trimmed? true))
    (unless trimmed? (text/content/markup-append bid markup)))
  line)

(defn log/clear []
  (array/clear log/entries)
  (array/clear log/markup-entries)
  (put log/search-state :query "")
  (put log/search-state :idx 0)
  (put log/search-state :count 0)
  (put log/search-state :matches @[])
  (when-let [bid (log/buffer-id)]
    (text/content/set bid "")
    (ensure-log-mode bid)))

(defn log/get-text []
  (if-let [bid (log/buffer-id)]
    (or (text/content/get bid) "")
    ""))

(defcmd log/clear-all "Clear all entries in *Logs*" []
  (log/clear)
  (ui/notification/send :info "Logs cleared" {:timeout-ms 900}))

(defn- log/apply-search [query idx]
  (when-let [bid (log/buffer-id)]
    (def q (string (or query "")))
    (put log/search-state :query q)
    (if (empty? q)
      (do
        (text/search/clear bid)
        (put log/search-state :idx 0)
        (put log/search-state :count 0)
        (put log/search-state :matches @[])
        0)
      (do
        (def res (text/search/run bid q idx))
        (def cnt (or (get res :count) 0))
        (def act (or (get res :active) 0))
        (put log/search-state :count cnt)
        (put log/search-state :idx (if (> cnt 0) act 0))
        (put log/search-state :matches (or (get res :matches) @[]))
        cnt))))

(defn log/search-prompt []
  (overlay/session/open
    {:mode :search
     :preset :wide
     :on-change (fn [q] (log/apply-search q 0))
     :on-select (fn [_item] (overlay/session/close))
     :on-cancel (fn []
                  (log/apply-search "" 0))}))

(defn log/search-next [&opt count]
  (def q (get log/search-state :query ""))
  (when (not (empty? q))
    (def step (max 1 (or count 1)))
    (log/apply-search q (+ (get log/search-state :idx 0) step))))

(defn log/search-prev [&opt count]
  (def q (get log/search-state :query ""))
  (when (not (empty? q))
    (def step (max 1 (or count 1)))
    (log/apply-search q (- (get log/search-state :idx 0) step))))

(defn log/clear-search []
  (log/apply-search "" 0))

(defcmd log/copy-all "Copy *Logs* contents to system clipboard" []
  (def txt (log/get-text))
  (input/clipboard/set txt)
  (ui/notification/send :info (string "Copied " (length txt) " chars to clipboard") {:timeout-ms 1200}))

(defcmd log/close "Close *Logs* pane or switch to previous buffer" []
  (let [fid (frame/window/current)
        pid (when fid (frame/focus/pane fid))]
    (if (and pid (> (length (frame/layout/panes fid)) 1))
      (pane/layout/close pid)
      (when-let [alt (find |(and (not= $ (log/buffer-id)) (not= (buf/state/title $) "scratch")) (buf/lifecycle/list))]
        (when pid
          (pane/buffer/set pid alt)
          (hook/run :on-buf-switch alt))))))

(defn- log/scroll-page [frac]
  (when-let [bid (log/buffer-id)]
    (def vp (or (text/view/size bid) @{:width 800 :height 600}))
    (text/scroll/by bid 0 (* frac (max 120 (get vp :height 600))))))

(defmode :log-mode
  {:keymap @{"j" (fn [cnt _] (text/scroll/by (log/buffer-id) 0 (* 48 (max 1 (or cnt 1)))))
             "k" (fn [cnt _] (text/scroll/by (log/buffer-id) 0 (* -48 (max 1 (or cnt 1)))))
             "h" (fn [cnt _] (text/scroll/by (log/buffer-id) (* -48 (max 1 (or cnt 1))) 0))
             "l" (fn [cnt _] (text/scroll/by (log/buffer-id) (* 48 (max 1 (or cnt 1))) 0))
             "DOWN" (fn [cnt _] (text/scroll/by (log/buffer-id) 0 (* 48 (max 1 (or cnt 1)))))
             "UP" (fn [cnt _] (text/scroll/by (log/buffer-id) 0 (* -48 (max 1 (or cnt 1)))))
             "LEFT" (fn [cnt _] (text/scroll/by (log/buffer-id) (* -48 (max 1 (or cnt 1))) 0))
             "RIGHT" (fn [cnt _] (text/scroll/by (log/buffer-id) (* 48 (max 1 (or cnt 1))) 0))
             "d" (fn [cnt _] (log/scroll-page (* 0.5 (max 1 (or cnt 1)))))
             "C-d" (fn [cnt _] (log/scroll-page (* 0.5 (max 1 (or cnt 1)))))
             "u" (fn [cnt _] (log/scroll-page (* -0.5 (max 1 (or cnt 1)))))
             "C-u" (fn [cnt _] (log/scroll-page (* -0.5 (max 1 (or cnt 1)))))
             "J" (fn [cnt _] (log/scroll-page (* 0.85 (max 1 (or cnt 1)))))
             "C-f" (fn [cnt _] (log/scroll-page (* 0.85 (max 1 (or cnt 1)))))
             "PGDN" (fn [cnt _] (log/scroll-page (* 0.85 (max 1 (or cnt 1)))))
             "K" (fn [cnt _] (log/scroll-page (* -0.85 (max 1 (or cnt 1)))))
             "C-b" (fn [cnt _] (log/scroll-page (* -0.85 (max 1 (or cnt 1)))))
             "PGUP" (fn [cnt _] (log/scroll-page (* -0.85 (max 1 (or cnt 1)))))
             "g" @{"g" (fn [_cnt _] (text/scroll/to (log/buffer-id) :top))
                   :_label "+goto"}
             "HOME" (fn [_cnt _] (text/scroll/to (log/buffer-id) :top))
             "G" (fn [_cnt _] (text/scroll/to (log/buffer-id) :bottom))
             "END" (fn [_cnt _] (text/scroll/to (log/buffer-id) :bottom))
             "/" (fn [_ _] (log/search-prompt))
             "n" (fn [cnt _] (log/search-next cnt))
             "N" (fn [cnt _] (log/search-prev cnt))
             "ESC" (fn [_ _] (log/clear-search))
             "C-g" (fn [_ _] (log/clear-search))
             "y" "log/copy-all"
             "q" "log/close"}
   :modeline "LOG"})

(defcmd log/open "Open unified *Logs* buffer" []
  (def bid (log/buffer-id))
  (ensure-log-mode bid)
  (when-let [fid (frame/window/current)
             pid (frame/focus/pane fid)]
    (pane/buffer/set pid bid)
    (hook/run :on-buf-switch bid))
  bid)

(defn log/init []
  (log/buffer-id)
  (setdyn :verso/log-fn log/append)
  log/buf-id)
