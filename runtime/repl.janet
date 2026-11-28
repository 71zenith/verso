# runtime/repl.janet — Corfu Completion, Split REPL Pane, Print Primitives & Direct Eval

(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")
(import modes :prefix "")
(import log :prefix "")

(var repl/root-env nil)
(var repl/buf-id nil)
(var repl/drawer-open? false)

# `i` re-enters input after ESC while the drawer REPL is open. This is a minor
# mode on the current buffer so no other buffer's `i` is affected.
(defmode :repl-drawer-mode
  {:keymap @{"i" "repl/focus-input"}
   :modeline ""})

(defn- repl/sync-drawer-mode [open?]
  (when-let [fid (frame/current)
             bid (pane/get-buf (pane/current))]
    (if open?
      (mode/enable bid :repl-drawer-mode)
      (mode/disable bid :repl-drawer-mode)))
  (set repl/drawer-open? open?))

(defn repl/set-env [env]
  (set repl/root-env env))

(defn repl/init-schema []
  (db/exec
    "CREATE TABLE IF NOT EXISTS repl_history (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       cmd TEXT NOT NULL,
       created_at INTEGER NOT NULL
     );")
  (db/exec "CREATE INDEX IF NOT EXISTS idx_repl_hist_id ON repl_history(id);"))

(defn repl/load-history [&opt limit]
  (def lim (max 1 (or limit 500)))
  (try
    (do
      (def rows
        (db/query
          "SELECT cmd FROM (SELECT id, cmd FROM repl_history ORDER BY id DESC LIMIT ?1) ORDER BY id ASC;"
          @[lim]))
      (map |(get $ :cmd) rows))
    ([_ _] @[])))

(defn repl/record-command [cmd]
  (def c (string/trim (string (or cmd ""))))
  (when (not (empty? c))
    (try
      (do
        (def last-row (db/query "SELECT cmd FROM repl_history ORDER BY id DESC LIMIT 1;"))
        (when (or (empty? last-row) (not= (get (last-row 0) :cmd) c))
          (db/exec "INSERT INTO repl_history(cmd, created_at) VALUES(?1, ?2);" @[c (os/time)])))
      ([_ _] nil))))

(defn- pango-escape [s]
  (->> (string (or s ""))
       (string/replace-all "&" "&amp;")
       (string/replace-all "<" "&lt;")
       (string/replace-all ">" "&gt;")))

(defn- resolve-color [c pal]
  (cond
    (keyword? c)
    (case c
      :ok (pal :base0D)
      :info (pal :base07)
      :warn (pal :base09)
      :err (pal :base0A)
      :error (pal :base0A)
      :muted (pal :base04)
      :accent (pal :base09)
      (or (get pal c) (pal :base05)))
    (string? c) c
    (pal :base05)))

(defn- ensure-nl [s]
  (if (or (empty? s) (string/has-suffix? "\n" s)) s (string s "\n")))

(defn- target-frame [fid]
  (or fid (frame/current)))

(defn repl/color
  "Print styled line in the REPL buffer using a palette keyword or hex color."
  [col & args]
  (when-let [fid (frame/current)]
    (def pal (theme/palette))
    (def fg (resolve-color col pal))
    (def txt (ensure-nl (string/join (map string args) " ")))
    (repl/append-markup fid (string "<span foreground=\"" (pango-escape fg) "\">" (pango-escape txt) "</span>"))
    txt))

(defn repl/print
  "Print formatted text (no trailing newline required) directly into REPL output."
  [& args]
  (def txt (string/join (map string args) " "))
  (when-let [fid (frame/current)]
    (repl/append fid txt))
  nil)

(defn repl/println
  "Print line to REPL output followed by a newline."
  [& args]
  (def txt (string (string/join (map string args) " ") "\n"))
  (when-let [fid (frame/current)]
    (repl/append fid txt))
  nil)

(defn repl/printf
  "Format string cleanly with `string/format` and print to REPL output."
  [fmt & args]
  (def txt (ensure-nl (string/format fmt ;args)))
  (when-let [fid (frame/current)]
    (repl/append fid txt))
  nil)

(defn repl/pp
  "Pretty-print any Janet value cleanly to REPL output."
  [val &opt fid]
  (def buf @"")
  (with-dyns [:out buf] (pp val))
  (def txt (ensure-nl (string buf)))
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/append-markup f
      (string "<span foreground=\"" (pal :base07) "\">" (pango-escape txt) "</span>")))
  val)

(defn repl/ok [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/append-markup f
      (string "<span foreground=\"" (pal :base0D) "\" weight=\"bold\">[OK]</span> "
              "<span foreground=\"" (pal :base05) "\">" (pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/info [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/append-markup f
      (string "<span foreground=\"" (pal :base04) "\">" (pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/warn [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/append-markup f
      (string "<span foreground=\"" (pal :base09) "\" weight=\"bold\">[WARN]</span> "
              "<span foreground=\"" (pal :base06) "\">" (pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/err [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/append-markup f
      (string "<span foreground=\"" (pal :base0A) "\" weight=\"bold\">[ERR]</span> "
              "<span foreground=\"" (pal :base0A) "\">" (pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/hr [&opt ch width fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (def unit (or ch "─"))
    (def w (max 8 (min 120 (or width 48))))
    (def line (string/repeat unit w))
    (repl/append-markup f
      (string "<span foreground=\"" (pal :base03) "\">" (pango-escape line) "\n</span>"))))

(defn repl/table
  "Render a sequence of structs/tables or tuples as an aligned monospace table in REPL."
  [rows &opt cols fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (if (empty? rows)
      (repl/info "(empty)" f)
      (do
        (def ks
          (if cols
            cols
            (let [r0 (first rows)]
              (if (or (table? r0) (struct? r0))
                (sort (keys r0) |(< (string $0) (string $1)))
                (range (length r0))))))
        (def widths @{})
        (each k ks
          (put widths k (length (string k))))
        (each r rows
          (each k ks
            (def s (string (get r k "")))
            (put widths k (max (get widths k 0) (min 40 (length s))))))
        (defn fmt-row [getter]
          (string/join
            (seq [k :in ks]
              (def w (get widths k 8))
              (def s (string (getter k)))
              (def clipped (if (> (length s) w) (string (string/slice s 0 (max 1 (- w 1))) "…") s))
              (string clipped (string/repeat " " (max 0 (- w (length clipped))))))
            "  "))
        (def hdr (fmt-row |(string $)))
        (def sep (string/repeat "─" (length hdr)))
        (repl/append-markup f
          (string "<span foreground=\"" (pal :base06) "\" weight=\"bold\">" (pango-escape hdr) "</span>\n"
                  "<span foreground=\"" (pal :base03) "\">" (pango-escape sep) "</span>\n"))
        (each r rows
          (repl/append f (string (fmt-row |(get r $ "")) "\n")))))))

(defn- format-val-short [v]
  (def buf @"")
  (with-dyns [:out buf] (pp v))
  (string/trimr (string buf) "\n"))

(defn repl/eval-captured
  "Evaluate Janet source string in the root env while capturing stdout and stderr."
  [code]
  (def src (string (or code "")))
  (def env (or repl/root-env (curenv)))
  (def out-buf @"")
  (def err-buf @"")
  (try
    (do
      (def p (parser/new))
      (parser/consume p src)
      (parser/eof p)
      (var res nil)
      (with-dyns [:out out-buf :err err-buf]
        (while (parser/has-more p)
          (def form (parser/produce p))
          (set res (eval form env))))
      (if (= (parser/status p) :error)
        @{:ok false :stdout (string out-buf) :stderr (string err-buf) :err (or (parser/error p) "parse error")}
        @{:ok true :value res :formatted (format-val-short res) :stdout (string out-buf) :stderr (string err-buf)}))
    ([err _fib]
     @{:ok false :stdout (string out-buf) :stderr (string err-buf) :err (string err)})))

(defn repl/eval-line
  "Evaluate `code` inside the interactive REPL on frame `fid` with captured I/O and formatted output."
  [fid code]
  (def r (repl/eval-captured code))
  (when (not (empty? (get r :stdout "")))
    (repl/append fid (ensure-nl (get r :stdout ""))))
  (when (not (empty? (get r :stderr "")))
    (repl/warn (get r :stderr "") fid))
  (if (get r :ok)
    (repl/ok (get r :formatted "nil") fid)
    (repl/err (get r :err "error") fid))
  r)

(defn repl/ensure-buffer []
  (def alive? (and repl/buf-id (find |(= $ repl/buf-id) (buf/list))))
  (unless alive?
    (set repl/buf-id (buf/create :repl {:title "*REPL*" :internal true})))
  repl/buf-id)

(var repl/return-buf nil)

(defn- repl-display-mode []
  (def m (keyword (or (get-opt :repl-display) :drawer)))
  (if (= m :split) :window m))

(defn- find-repl-pane [fid]
  (when-let [bid repl/buf-id]
    (find (fn [pid] (= (pane/get-buf pid) bid)) (frame/panes fid))))

(defn- repl/open-window-impl [&opt fid]
  "Open REPL as a normal buffer in the current pane. Split the pane manually first
   if a split layout is wanted; this command never creates panes by itself."
  (when-let [f (or fid (frame/current))
             pid (frame/active-pane f)]
    (ui/toggle-repl f false)
    (repl/sync-drawer-mode false)
    (def rbid (repl/ensure-buffer))
    (unless (mode/active? rbid :repl-mode)
      (mode/enable rbid :repl-mode))
    (def cur (pane/get-buf pid))
    (if (and cur (= cur rbid))
      rbid
      (do
        (when (and cur (not= cur rbid)) (set repl/return-buf cur))
        (pane/set-buf pid rbid)
        (hook/run :on-buf-switch rbid)
        rbid))))

(defn- repl/close-window [&opt fid]
  (when-let [f (or fid (frame/current))
             pid (frame/active-pane f)
             rbid repl/buf-id]
    (when (= (pane/get-buf pid) rbid)
      (def back (or (and repl/return-buf (find |(= $ repl/return-buf) (buf/list)) repl/return-buf)
                    (find |(and (number? $) (not= $ rbid) (not= (buf/title $) "scratch")) (buf/list))))
      (when back (pane/set-buf pid back))
      (set repl/return-buf nil)
      (hook/run :on-buf-switch back))))

(defcmd repl/open-window "Open REPL in the current pane (split manually first if desired)" [&opt fid]
  (repl/open-window-impl (or fid (frame/current))))

(defcmd repl/toggle-window "Toggle REPL in the current pane" [&opt fid]
  (when-let [f (or fid (frame/current))]
    (if-let [existing (find-repl-pane f)]
      (repl/close-window f)
      (repl/open-window-impl f))))

(defcmd repl/toggle-mode "Switch REPL presentation between :drawer and :window" []
  (def nxt (if (= (repl-display-mode) :drawer) :window :drawer))
  (set-opt :repl-display nxt)
  (when-let [fid (frame/current)]
    (ui/toggle-repl fid false)
    (repl/close-window fid)
    (repl/sync-drawer-mode false)
    (if (= nxt :window)
      (repl/open-window-impl fid)
      (do (repl/sync-drawer-mode true) (ui/toggle-repl fid true))))
  (ui/notify :info (string "REPL display: " (string nxt)) {:timeout-ms 1200}))

(defn repl/toggle [&opt fid]
  (when-let [f (or fid (frame/current))]
    (if (= (repl-display-mode) :window)
      (do
        (repl/sync-drawer-mode false)
        (if (find-repl-pane f) (repl/close-window f) (repl/open-window-impl f)))
      (do
        (repl/close-window f)
        (repl/sync-drawer-mode (not repl/drawer-open?))
        (ui/toggle-repl f)))))

(defmode :repl-mode
  {:keymap @{"i" "repl/focus-input"
             "ENTER" "repl/focus-input"
             "j" (fn [cnt _] (when-let [bid repl/buf-id] (text/scroll bid 0 (* 48 (max 1 (or cnt 1))))))
             "k" (fn [cnt _] (when-let [bid repl/buf-id] (text/scroll bid 0 (* -48 (max 1 (or cnt 1))))))
             "q" "repl/toggle"}
   :modeline "REPL"})

(hook/add :on-frame-new :repl-frame-setup
  (fn [fid]
    (repl/set-height fid (max 140 (math/round (or (get-opt :repl-height) 260))))
    (repl/set-cmd-history fid (repl/load-history 500))
    (def msg (string/trim (string (or (get-opt :repl-welcome-message) ""))))
    (when (not (empty? msg))
      (def cur-hist (repl/history-text fid))
      (when (empty? cur-hist)
        (repl/info msg fid))))
  {:priority 40})

(defn- resolve-root-val [sym-str]
  (def sym (symbol sym-str))
  (var cur (or repl/root-env (curenv)))
  (var found nil)
  (while (and cur (nil? found))
    (def entry (get cur sym))
    (when (table? entry)
      (set found (get entry :value)))
    (set cur (table/getproto cur)))
  found)

(defn- walk-env-symbols [env seen out]
  (var cur env)
  (while cur
    (eachp [k v] cur
      (when (symbol? k)
        (def sname (string k))
        (unless (or (string/has-prefix? "_" sname) (get seen sname))
          (put seen sname true)
          (def meta (if (table? v) v @{}))
          (def val (get meta :value))
          (def kind
            (cond
              (cfunction? val) "cfun"
              (function? val) "fn"
              (get meta :macro) "macro"
              "var"))
          (def doc-str (or (get meta :doc) ""))
          (array/push out {:sym sname :kind kind :doc (if (string? doc-str) doc-str "")}))))
    (set cur (table/getproto cur))))

(defn repl/complete
  "Return Corfu-ready completion candidates [{:sym :kind :doc}] matching `prefix`."
  [prefix]
  (def pfx (or prefix ""))
  (def lo-pfx (string/ascii-lower pfx))
  (def seen @{})
  (def raw @[])

  # Collect runtime + root bindings
  (walk-env-symbols (or repl/root-env (curenv)) seen raw)

  # Add registered M-x commands not already present
  (eachp [cname entry] commands/registry
    (unless (get seen cname)
      (put seen cname true)
      (array/push raw {:sym cname :kind "cmd" :doc (or (entry :desc) "")})))

  # Add :option keywords from config/options when prefix begins with ":"
  (when (string/has-prefix? ":" pfx)
    (eachp [okw meta] config/options
      (def okey (string okw))
      (unless (get seen okey)
        (put seen okey true)
        (array/push raw {:sym okey :kind "opt" :doc (or (get meta :doc) "")}))))

  # Rank exact prefix matches ahead of substring matches
  (def prefix-hits @[])
  (def sub-hits @[])
  (each item raw
    (def s (item :sym))
    (def slo (string/ascii-lower s))
    (cond
      (or (empty? lo-pfx) (string/has-prefix? lo-pfx slo))
      (array/push prefix-hits item)
      (string/find lo-pfx slo)
      (array/push sub-hits item)))

  (sort prefix-hits (fn [a b] (< (a :sym) (b :sym))))
  (sort sub-hits (fn [a b] (< (a :sym) (b :sym))))
  (def combined @[;prefix-hits ;sub-hits])
  (if (> (length combined) 32)
    (array/slice combined 0 32)
    combined))

(defn- one-line [s]
  (string/trim (string/replace-all "\n" " " (string (or s "")))))

(defcmd describe/functions "List matching functions with one-line docs in REPL" [&opt prefix]
  (each line
        (map (fn [c]
               (string (c :sym) " [" (c :kind) "]"
                       (if (empty? (c :doc)) "" (string " - " (one-line (c :doc))))))
             (repl/complete (or prefix "")))
    (repl/println line))
  true)

(defn state/current []
  (def fid (frame/current))
  (def pid (when fid (frame/active-pane fid)))
  (def bid (when pid (pane/get-buf pid)))
  (def info (when (and bid (= (buf/type bid) :document)) (doc/info bid)))
  @{ :frame fid
     :pane pid
     :buf bid
     :type (when bid (string (buf/type bid)))
     :title (when bid (buf/title bid))
     :page (get info :page)
     :pages (get info :pages)
     :zoom (get info :zoom)
     :recolor (get info :recolor)
     :modes (when bid (mode/list bid))})

(defn cmd/find [query]
  (def q (string/ascii-lower (or query "")))
  (filter (fn [c]
            (or (empty? q)
                (string/find q (string/ascii-lower (string (c :id))))
                (string/find q (string/ascii-lower (string (c :sub))))
                (string/find q (string/ascii-lower (string (c :hint))))))
          (commands/list)))

(defn opt/find [query]
  (def q (string/ascii-lower (or query "")))
  (filter (fn [o]
            (or (empty? q)
                (string/find q (string/ascii-lower (string (o :name))))
                (string/find q (string/ascii-lower (string (o :doc))))))
          (config/list-options)))

(defn db/tables []
  (db/query "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name;"))

(defn db/count [table]
  (def name (string table))
  (var ok (> (length name) 0))
  (when ok
    (for i 0 (length name)
      (def ch (name i))
      (unless (or (and (>= ch 65) (<= ch 90))
                  (and (>= ch 97) (<= ch 122))
                  (and (>= ch 48) (<= ch 57))
                  (= ch 95))
        (set ok false))))
  (if ok
    (db/query (string "SELECT count(*) AS n FROM " name ";"))
    :invalid-table-name))

(defn buf/find [text]
  (def q (string/ascii-lower (or text "")))
  (map (fn [bid] @{:id bid :title (buf/title bid) :type (string (buf/type bid))})
       (filter (fn [bid]
                 (or (empty? q)
                     (string/find q (string/ascii-lower (string (buf/title bid))))))
               (buf/list))))

(defn doc/outline [&opt bid]
  (def target (or bid (get (state/current) :buf)))
  (when (and target (= (buf/type target) :document))
    (map (fn [e] @{:page (get e :page) :title (get e :title)}) (doc/toc target))))

(defn log/tail [&opt n]
  (def lines (string/split "\n" (log/get-text)))
  (def k (min (length lines) (or n 20)))
  (string/join (array/slice lines (- (length lines) k)) "\n"))

(defn repl/history []
  (if-let [fid (frame/current)]
    (repl/history-text fid)
    ""))

(defn repl/clear [&opt fid]
  (repl/clear-history fid))

(defn theme/swatches []
  (def pal (theme/palette))
  (def out @{})
  (eachp [k v] pal
    (when (string/has-prefix? "base" (string k)) (put out (string k) v)))
  out)

(defn session/dump []
  (when-let [f (resolve-root-val "session/collect-snapshot")]
    (when (function? f) (f))))

(defn tts/status-full []
  (def st (resolve-root-val "tts/state"))
  @{:audio (audio/state) :tts st})

(defcmd eval/expression "Evaluate a Janet expression cleanly without opening REPL" []
  (overlay/open
    {:mode :eval
     :preset :wide
     :placeholder "Eval expression"
     :history (repl/load-history 200)
     :items (fn [tok]
              (map (fn [c]
                     (def doc (one-line (c :doc)))
                     {:id (c :sym)
                      :title (c :sym)
                      :sub (c :kind)
                      :hint (if (> (length doc) 42)
                              (string (string/slice doc 0 41) "…")
                              doc)})
                   (repl/complete tok)))
     :on-select (fn [code]
                  (def trimmed (string/trim (string (or code ""))))
                  (when (not (empty? trimmed))
                    (repl/record-command trimmed)
                    (repl/set-cmd-history nil (repl/load-history 500))
                    (when-let [fid (frame/current)]
                      (repl/append fid (string "> " trimmed "\n")))
                    (def r (repl/eval-captured trimmed))
                    (when-let [fid (frame/current)]
                      (when (not (empty? (get r :stdout "")))
                        (repl/append fid (ensure-nl (get r :stdout ""))))
                      (when (not (empty? (get r :stderr "")))
                        (repl/warn (get r :stderr "") fid))
                      (if (get r :ok)
                        (repl/ok (get r :formatted "nil") fid)
                        (repl/err (get r :err "error") fid)))
                    (if (get r :ok)
                      (let [out-txt (string/trim (get r :stdout ""))
                            msg (if (not (empty? out-txt))
                                  (string out-txt "  => " (get r :formatted "nil"))
                                  (string "=> " (get r :formatted "nil")))]
                        (ui/notify :info msg {:timeout-ms 2500}))
                      (ui/notify :error (string "Eval error: " (get r :err "error")) {:timeout-ms 3200}))))}))
