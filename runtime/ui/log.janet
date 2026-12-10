# runtime/ui/log.janet — Unified colorized *Logs* buffer and level helpers.
# Ownership: global daemon service (*Logs* buffer, entries, search state).
# Public API: log/init, log/append, log/error, log/warn, log/info, log/clear, log/get-text, log/stats, log/open, log/close, log/copy-all.

(import core/hooks :prefix "")
(import core/errors :prefix "")
(import core/commands :prefix "")
(import core/modes :prefix "")
(import core/config :prefix "")
(import core/util :prefix "")
(import workspace/clipboard :prefix "")
(import workspace/selection :prefix "")

(var log/buf-id nil)
(def log/entries @[])
(def log/markup-entries @[])
(def log/max-entries 2000)
# Rebuild the text buffer in batches instead of on every append once full.
(def log/trim-batch 200)
(def log/search-state @{:query "" :idx 0 :count 0 :matches @[]})
(defn log/stats
  "Return `{:info :errors :total}` line counts from the in-memory `*Logs*` buffer."
  []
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

# ---- Log two-stage CARET/VISUAL policy -------------------------------------
# The :log domain holds a line index into log/entries; selection.janet owns the
# handler/state machine, this module only describes the line list and keeps the
# command wrappers. Plain domain-cursor motion is the factory's default.
(defn- log/current-index [bid] (or (selection/cursor :log bid) 0))

(def log/list-spec
  @{ :domain :log
     :name "log"
     :count-fn (fn [] (length log/entries))
     :index-fn (fn [bid] (log/current-index bid))
     :set-index-fn (fn [bid idx] (selection/move :log idx bid))
     :point-text-fn (fn [_bid idx]
                      (when-let [line (get log/entries idx)]
                        (def txt (string/trimr line "\n"))
                        (unless (empty? txt) txt)))
     :range-text-fn (fn [_bid a b]
                      (def lines @[])
                      (for i a (inc b)
                        (array/push lines (string/trimr (or (get log/entries i) "") "\n")))
                      (string/join lines "\n"))
     :page-fn (fn [_idx] 1)
     :notify-single "Copied 1 log line"
     :notify-multi "Copied %d log line(s)"
     :timeout-ms 1500
     :on-refresh (fn [] (hook/run :on-header-refresh))
     :clipboard-fn clipboard/copy
     :notify-fn (fn [msg] (ui/notification/send :info msg {:timeout-ms 1500}))
     :mode-active-fn mode/active?
     :mode-disable-fn mode/disable
     :alive-fn (fn [bid] (util/buf-alive? bid))
     # Unlike the library's native list, log motion/edge/word never guard on
     # buffer liveness (log/buffer-id creates it on demand).
     :motion-alive-fn (fn [_bid] true) })

(defn- log/register-caret [bid]
  "Hand this buffer's policy to the shared two-stage selection service."
  (selection/register-list-policy log/list-spec bid)
  true)

(defn- ensure-log-mode [bid] (when bid (unless (mode/active? bid :log-mode) (mode/enable bid :log-mode))))
(defn log/buffer-id
  "Return the `*Logs*` buffer id, creating and initializing it if needed."
  []
  (unless (util/buf-alive? log/buf-id)
    (def bid (buf/lifecycle/create :text {:title "*Logs*" :internal true :content ""}))
    (set log/buf-id bid)
    (ensure-log-mode bid)
    (log/register-caret bid))
  log/buf-id)

(put log/list-spec :bid-fn (fn [] (log/buffer-id)))

(defn- log/clear-links [bid]
  (when-let [clear-fn (try (sys/binding/get "links/clear") ([_ _] nil))]
    (clear-fn bid :log)))

(defn- log/activate-link-at-point []
  (when-let [bid (log/buffer-id)
             at-fn (try (sys/binding/get "links/at") ([_ _] nil))
             list-fn (try (sys/binding/get "links/list") ([_ _] nil))
             act-fn (try (sys/binding/get "links/activate") ([_ _] nil))]
    (let [n (length log/entries)]
      (if (= n 0)
        false
        (let [idx (max 0 (min (- n 1) (log/current-index bid)))]
          (var line-start 0)
          (for i 0 idx
            (+= line-start (length (or (get log/entries i) ""))))
          (def line-end (+ line-start (length (or (get log/entries idx) ""))))
          (def hit
            (or (at-fn bid line-start)
                (do
                  (var cand nil)
                  (each s (or (list-fn bid) @[])
                    (def st (get s :start))
                    (when (and (number? st) (>= st line-start) (< st line-end))
                      (when (or (nil? cand) (< st (cand :start)))
                        (set cand s))))
                  (when cand (at-fn bid (cand :start))))))
          (if hit
            (act-fn bid (hit :id))
            false))))))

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
      (log/clear-links bid)
      (text/content/set bid "")
      (each m log/markup-entries (text/content/markup-append bid m))
      (set trimmed? true))
    (unless trimmed? (text/content/markup-append bid markup)))
  line)

(defn log/error "Append an ERROR entry to *Logs*." [msg] (log/append :error msg))
(defn log/warn "Append a WARN entry to *Logs*." [msg] (log/append :warn msg))
(defn log/info "Append an INFO entry to *Logs*." [msg] (log/append :info msg))

(defn log/clear
  "Clear `*Logs*` entries, search state, active selection, and buffer contents."
  []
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
    (log/clear-links bid)
    (text/content/set bid "")
    (ensure-log-mode bid)))

(defn log/get-text
  "Return the plain-text contents of `*Logs*` (or empty string)."
  []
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

(defn log/search-prompt
  "Open incremental text search overlay targeting the `*Logs*` buffer."
  []
  (overlay/session/open
    {:mode :search
     :preset :wide
     :on-change (fn [q] (log/apply-search q 0))
     :on-select (fn [_item] (overlay/session/close))
     :on-cancel (fn [] (log/apply-search "" 0))}))

(defn log/search-next
  "Jump forward COUNT matches in the current `*Logs*` search."
  [&opt count]
  (def q (get log/search-state :query ""))
  (when (not (empty? q))
    (def step (max 1 (or count 1)))
    (log/apply-search q (+ (get log/search-state :idx 0) step))))

(defn log/search-prev
  "Jump backward COUNT matches in the current `*Logs*` search."
  [&opt count]
  (def q (get log/search-state :query ""))
  (when (not (empty? q))
    (def step (max 1 (or count 1)))
    (log/apply-search q (- (get log/search-state :idx 0) step))))

(defn log/clear-search
  "Clear active search highlights and query state on `*Logs*`."
  []
  (log/apply-search "" 0))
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

(defcmd log/visual-enter "Enter VISUAL line selection in *Logs*" []
  (when-let [bid (log/buffer-id)]
    # Register this buffer's domain policy, then let the shared command own
    # every stage: normal -> CARET -> VISUAL -> exit. Kept as a compat wrapper
    # for callers that used to invoke it directly.
    (log/register-caret bid)
    (selection/caret-toggle))
  true)

(defcmd log/visual-exit "Leave *Logs* VISUAL selection" []
  (selection/list-exit log/list-spec)
  true)

(defcmd log/visual-copy "Copy the visually selected log lines" []
  (selection/list-visual-copy log/list-spec)
  true)

(defcmd log/point-copy "Copy the current *Logs* line (all log text outside CARET)" []
  (if-let [bid (log/buffer-id)]
    (if (and (mode/active? bid :caret-mode) (not (mode/active? bid :visual-mode)))
      (selection/list-point-copy log/list-spec bid)
      (commands/run "log/copy-all")))
  true)

(defmode :log-mode
  {:doc "Major mode for viewing, searching, and yanking entries in the `*Logs*` buffer."
   :keymap @{"j" (fn [cnt _] (text/scroll/by (log/buffer-id) 0 (* 48 (max 1 (or cnt 1)))))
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
             "RET" (fn [_ _] (log/activate-link-at-point))
             "q" "log/close"}
   :priority 300
   :modeline "LOG"})

(defcmd log/open "Open unified *Logs* buffer" []
  (def bid (log/buffer-id))
  (ensure-log-mode bid)
  # `v` goes straight to the shared command, so re-register this buffer's
  # two-stage policy on every open (its handlers may have been dropped on close).
  (log/register-caret bid)
  (when-let [fid (frame/window/current)
             pid (frame/focus/pane fid)]
    (pane/buffer/set pid bid)
    (hook/run :on-buf-switch bid))
  bid)

(defn log/init
  "Create `*Logs*`, wire `:verso/log-fn` and `errors/set-log-fn`, and return its buffer id."
  []
  (log/buffer-id)
  (setdyn :verso/log-fn log/append)
  (errors/set-log-fn log/append)
  log/buf-id)
