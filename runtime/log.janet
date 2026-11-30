# runtime/log.janet — Unified Colorized *Logs* Buffer

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")
(import util :prefix "")
(import clipboard :prefix "")
(import selection :prefix "")

(var log/buf-id nil)
# Set once the two-stage caret policy is defined below; log/buffer-id is
# defined earlier in this file and registers the policy when it creates a buffer.
(var log/register-caret-fn nil)
(def log/entries @[])
(def log/markup-entries @[])
(def log/max-entries 2000)
# Rebuild the text buffer in batches instead of on every append once full.
(def log/trim-batch 200)
(def log/search-state @{:query "" :idx 0 :count 0 :matches @[]})
(defn log/stats []
  (var info 0)
  (var errors 0)
  (each line log/entries
    (when (string/find "[INFO]" line) (++ info))
    (when (or (string/find "[ERROR]" line) (string/find "[ERR]" line) (string/find "[FAIL]" line))
      (++ errors)))
  @{:info info :errors errors :total (length log/entries)})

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

(defn- ensure-log-mode [bid] (when bid (unless (mode/active? bid :log-mode) (mode/enable bid :log-mode))))
(defn log/buffer-id []
  (unless (util/buf-alive? log/buf-id)
    (def bid (buf/lifecycle/create :text {:title "*Logs*" :internal true :content ""}))
    (set log/buf-id bid)
    (ensure-log-mode bid)
    (when log/register-caret-fn (log/register-caret-fn bid)))
  log/buf-id)

(defn log/append "Append a colorized, level-tagged, timestamped entry to *Logs*." [level msg]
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
        "<span foreground=\"" (pal :base04) "\">[" (util/pango-escape ts) "]</span> "
        "<span foreground=\"" lvl-col "\" weight=\"bold\">[" (util/pango-escape lvl) "]</span> "
        "<span foreground=\"" msg-col "\">" (util/pango-escape text-msg) "</span>\n"))
    (array/push log/markup-entries markup)
    (when (> (length log/entries) (+ log/max-entries log/trim-batch))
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
    # L2: a VISUAL/CARET selection can outlive the entries it points at. Drop it
    # with the text so a later yank cannot index a stale line.
    (selection/clear :log bid)
    (text/content/set bid "")
    (ensure-log-mode bid)))

(defn log/get-text []
  (if-let [bid (log/buffer-id)]
    (or (text/content/get bid) "")
    ""))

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
     :on-cancel (fn [] (log/apply-search "" 0))}))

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

(defn log/clear-search [] (log/apply-search "" 0))
(defcmd log/copy-all "Copy *Logs* contents to system clipboard" []
  (def txt (log/get-text))
  (clipboard/copy txt (log/buffer-id) 1)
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

# ---- Log VISUAL selection --------------------------------------------------
# The :log domain holds a line index into log/entries; all state goes through
# the shared selection service and the shared :visual-mode keymap.
(defn- log/visual-move [cnt dx dy]
  (when-let [bid (log/buffer-id)]
    (def n (length log/entries))
    (when (> n 0)
      (def cur (or (selection/cursor :log bid) 0))
      (def step (if (not= dy 0) dy dx))
      (selection/move :log (max 0 (min (dec n) (+ cur (* (max 1 cnt) step)))) bid))))

(defn- log/visual-word [cnt dir]
  "Move one log line (or CNT lines) forward/backward."
  (when-let [bid (log/buffer-id)]
    (def n (length log/entries))
    (when (> n 0)
      (def cur (or (selection/cursor :log bid) 0))
      (def idx (max 0 (min (dec n) (+ cur (* (max 1 (or cnt 1)) (if (neg? dir) -1 1))))))
      (selection/move :log idx bid))))

(defn- log/visual-edge [end?]
  "Jump to the first (or last) log line."
  (when-let [bid (log/buffer-id)]
    (def n (length log/entries))
    (when (> n 0)
      (selection/move :log (if end? (dec n) 0) bid))))

(defn- log/visual-copy-fn [] (commands/run "log/visual-copy"))
(defn- log/visual-exit-fn [&opt _bid] (commands/run "log/visual-exit"))

(defn- log/point-copy-fn [&opt _bid]
  "Copy ONLY the current log line (CARET y), then leave CARET."
  (def bid (or _bid (log/buffer-id)))
  (when (and bid (util/buf-alive? bid))
    (def idx (or (selection/cursor :log bid) 0))
    (when-let [line (get log/entries idx)]
      (def txt (string/trimr line "\n"))
      (unless (empty? txt)
        (clipboard/copy txt bid 1)
        (ui/notification/send :info "Copied 1 log line" {:timeout-ms 1500})
        (log/visual-exit-fn bid)))))

(def log/visual-handlers
  @{:move log/visual-move :word log/visual-word :edge log/visual-edge
    :copy log/visual-copy-fn :exit log/visual-exit-fn})

(defn- log/register-caret [bid]
  "Hand this buffer's two-stage CARET -> VISUAL policy to the shared service."
  # Keep the direct VISUAL registration working too: the same table is the
  # VISUAL stage of the shared two-stage toggle.
  (selection/register-visual bid log/visual-handlers)
  (selection/register-caret bid
    @{:domain :log
      :position (fn [&opt _b] (or (selection/cursor :log bid) 0))
      :move (fn [cnt dx dy &opt _b] (log/visual-move cnt dx dy))
      :point-copy log/point-copy-fn
      :visual log/visual-handlers
      :visual-mode :visual-mode
      # log.janet loads before ui.janet: go through the hook ui registers for
      # exactly this (avoids a circular import / forward-symbol compile error).
      :on-enter (fn [&opt _b] (hook/run :on-header-refresh))
      :on-exit log/visual-exit-fn})
  true)
(set log/register-caret-fn log/register-caret)

(defcmd log/visual-enter "Enter VISUAL line selection in *Logs*" []
  (when-let [bid (log/buffer-id)]
    # Register this buffer's domain policy, then let the shared command own
    # every stage: normal -> CARET -> VISUAL -> exit. Kept as a compat wrapper
    # for callers that used to invoke it directly.
    (log/register-caret bid)
    (selection/caret-toggle))
  true)

(defcmd log/visual-exit "Leave *Logs* VISUAL selection" []
  (when-let [bid (log/buffer-id)]
    (mode/disable bid :visual-mode)
    (mode/disable bid :caret-mode)
    (selection/clear :log bid)
    (hook/run :on-header-refresh))
  true)

(defcmd log/visual-copy "Copy the visually selected log lines" []
  (when-let [bid (log/buffer-id)]
    (when (util/buf-alive? bid)
      (cond
        # CARET stage has no range yet: y copies just the current line.
        (and (mode/active? bid :caret-mode) (not (mode/active? bid :visual-mode)))
        (log/point-copy-fn bid)
        (mode/active? bid :visual-mode)
        (do
          (def n (length log/entries))
          (when (> n 0)
            (def rng (or (selection/range :log bid) @{:start 0 :end 0}))
            (def a (max 0 (min (rng :start) (dec n))))
            (def b (max a (min (rng :end) (dec n))))
            (def lines @[])
            (for i a (inc b) (array/push lines (string/trimr (or (log/entries i) "") "\n")))
            (def txt (string/join lines "\n"))
            (unless (empty? txt)
              (clipboard/copy txt bid 1)
              (ui/notification/send :info
                (string "Copied " (length lines) " log line(s)")
                {:timeout-ms 1500})))
          (log/visual-exit)))))
  true)

(defcmd log/point-copy "Copy the current *Logs* line (all log text outside CARET)" []
  (if-let [bid (log/buffer-id)]
    (if (and (mode/active? bid :caret-mode) (not (mode/active? bid :visual-mode)))
      (log/point-copy-fn bid)
      (commands/run "log/copy-all")))
  true)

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
             "g" @{"g" (fn [_cnt _] (text/scroll/to (log/buffer-id) :top)) :_label "+goto"}
             "HOME" (fn [_cnt _] (text/scroll/to (log/buffer-id) :top))
             "G" (fn [_cnt _] (text/scroll/to (log/buffer-id) :bottom))
             "END" (fn [_cnt _] (text/scroll/to (log/buffer-id) :bottom))
             "/" (fn [_ _] (log/search-prompt))
             "n" (fn [cnt _] (log/search-next cnt))
             "N" (fn [cnt _] (log/search-prev cnt))
             "ESC" (fn [_ _] (log/clear-search))
             "C-g" (fn [_ _] (log/clear-search))
             "v" "selection/caret-toggle"
             "y" "log/point-copy"
             "q" "log/close"}
   :modeline "LOG"})

(defcmd log/open "Open unified *Logs* buffer" []
  (def bid (log/buffer-id))
  (ensure-log-mode bid)
  # `v` goes straight to the shared command, so make sure this buffer's
  # two-stage policy is registered even if the buffer predates the definition.
  (when log/register-caret-fn (log/register-caret-fn bid))
  (when-let [fid (frame/window/current)
             pid (frame/focus/pane fid)]
    (pane/buffer/set pid bid)
    (hook/run :on-buf-switch bid))
  bid)

(defn log/init []
  (log/buffer-id)
  (setdyn :verso/log-fn log/append)
  log/buf-id)
