# runtime/repl.janet — Completion Popup, REPL Buffer, Print Primitives & Direct Eval

(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")
(import modes :prefix "")
(import log :prefix "")
(import util :prefix "")

(var repl/root-env nil)
(var repl/buf-id nil)
(var repl/last-exit 0)

(defn repl/status [] @{:exit repl/last-exit})

(defn repl/set-env [env]
  (set repl/root-env env))

(defn repl/init-schema []
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS repl_history (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       cmd TEXT NOT NULL,
       created_at INTEGER NOT NULL
     );")
  (db/sql/exec "CREATE INDEX IF NOT EXISTS idx_repl_hist_id ON repl_history(id);"))

(defn repl/load-history [&opt limit]
  (def lim (max 1 (or limit 500)))
  (try
    (do
      (def rows
        (db/sql/query
          "SELECT cmd FROM (SELECT id, cmd FROM repl_history ORDER BY id DESC LIMIT ?1) ORDER BY id ASC;"
          @[lim]))
      (map |(get $ :cmd) rows))
    ([_ _] @[])))

(defn repl/record-command [cmd]
  (def c (string/trim (string (or cmd ""))))
  (when (not (empty? c))
    (try
      (do
        (def last-row (db/sql/query "SELECT cmd FROM repl_history ORDER BY id DESC LIMIT 1;"))
        (when (or (empty? last-row) (not= (get (last-row 0) :cmd) c))
          (db/sql/exec "INSERT INTO repl_history(cmd, created_at) VALUES(?1, ?2);" @[c (os/time)])))
      ([_ _] nil))))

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
  (or fid (frame/window/current)))

(defn repl/color
  "Print styled line in the REPL buffer using a palette keyword or hex color."
  [col & args]
  (when-let [fid (frame/window/current)]
    (def pal (theme/palette))
    (def fg (resolve-color col pal))
    (def txt (ensure-nl (string/join (map string args) " ")))
    (repl/output/markup-append fid (string "<span foreground=\"" (util/pango-escape fg) "\">" (util/pango-escape txt) "</span>"))
    txt))

(defn repl/print
  "Print formatted text (no trailing newline required) directly into REPL output."
  [& args]
  (def txt (string/join (map string args) " "))
  (when-let [fid (frame/window/current)]
    (repl/output/append fid txt))
  nil)

(defn repl/println
  "Print line to REPL output followed by a newline."
  [& args]
  (def txt (string (string/join (map string args) " ") "\n"))
  (when-let [fid (frame/window/current)]
    (repl/output/append fid txt))
  nil)

(defn repl/printf
  "Format string cleanly with `string/format` and print to REPL output."
  [fmt & args]
  (def txt (ensure-nl (string/format fmt ;args)))
  (when-let [fid (frame/window/current)]
    (repl/output/append fid txt))
  nil)

(defn repl/pp
  "Pretty-print any Janet value cleanly to REPL output."
  [val &opt fid]
  (def buf @"")
  (with-dyns [:out buf] (pp val))
  (def txt (ensure-nl (string buf)))
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base07) "\">" (util/pango-escape txt) "</span>")))
  val)

(defn repl/ok [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base0D) "\" weight=\"bold\">[OK]</span> "
              "<span foreground=\"" (pal :base05) "\">" (util/pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/info [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base04) "\">" (util/pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/warn [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base09) "\" weight=\"bold\">[WARN]</span> "
              "<span foreground=\"" (pal :base06) "\">" (util/pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/err [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base0A) "\" weight=\"bold\">[ERR]</span> "
              "<span foreground=\"" (pal :base0A) "\">" (util/pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/hr [&opt ch width fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (def unit (or ch "─"))
    (def w (max 8 (min 120 (or width 48))))
    (def line (string/repeat unit w))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base03) "\">" (util/pango-escape line) "\n</span>"))))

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
        (repl/output/markup-append f
          (string "<span foreground=\"" (pal :base06) "\" weight=\"bold\">" (util/pango-escape hdr) "</span>\n"
                  "<span foreground=\"" (pal :base03) "\">" (util/pango-escape sep) "</span>\n"))
        (each r rows
          (repl/output/append f (string (fmt-row |(get r $ "")) "\n")))))))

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
    (repl/output/append fid (ensure-nl (get r :stdout ""))))
  (when (not (empty? (get r :stderr "")))
    (repl/warn (get r :stderr "") fid))
  (set repl/last-exit (if (get r :ok) 0 1))
  (if (get r :ok)
    (repl/ok (get r :formatted "nil") fid)
    (repl/err (get r :err "error") fid))
  r)

(defn window/split-and-switch
  "Split the current pane and show `buf-id` in the new one. Direction defaults
   to :horizontal (a window below the current one)."
  [buf-id &opt dir]
  (def fid (frame/window/current))
  (def pid (pane/focus/current))
  (when (and fid pid buf-id)
    (def ratio (if (= (or dir :horizontal) :horizontal)
                 (or (get-opt :repl-popup-ratio 0.7) 0.7) 0.5))
    (if-let [npid (pane/layout/split pid (or dir :horizontal) nil ratio)]
      (do
        (pane/buffer/set npid buf-id)
        (pane/focus/id npid)
        npid))))

(defn repl/ensure-buffer []
  (def alive? (util/buf-alive? repl/buf-id))
  (unless alive?
    (set repl/buf-id (buf/lifecycle/create :repl {:title "*REPL*" :internal true})))
  repl/buf-id)

(defcmd repl/popup "Open *REPL* in a new pane below the current one" []
  (window/split-and-switch (repl/ensure-buffer) :horizontal))

(var repl/return-buf nil)

(defn- find-repl-pane [fid]
  (when-let [bid repl/buf-id]
    (find (fn [pid] (= (pane/buffer/get pid) bid)) (frame/layout/panes fid))))

(defn- repl/open-buffer [&opt fid]
  "Open REPL as a normal buffer in the current pane. Never creates panes and
   never steals focus for the input entry."
  (when-let [f (or fid (frame/window/current))
             pid (frame/focus/pane f)]
    (def rbid (repl/ensure-buffer))
    (unless (mode/active? rbid :repl-mode)
      (mode/enable rbid :repl-mode))
    (def cur (pane/buffer/get pid))
    (if (and cur (= cur rbid))
      rbid
      (do
        (when (and cur (not= cur rbid)) (set repl/return-buf cur))
        (pane/buffer/set pid rbid)
        rbid))))

(defn- repl/close-buffer [&opt fid pid]
  (when-let [f (or fid (frame/window/current))
             rbid repl/buf-id
             target (or pid (frame/focus/pane f))]
    (when (= (pane/buffer/get target) rbid)
      (def back (or (and repl/return-buf (find |(= $ repl/return-buf) (buf/lifecycle/list)) repl/return-buf)
                    (find |(and (number? $) (not= $ rbid) (not= (buf/state/title $) "scratch")) (buf/lifecycle/list))))
      (when back (pane/buffer/set target back))
      (set repl/return-buf nil)
      back)))

(defcmd repl/toggle "Open or close the REPL buffer in the current pane" [&opt fid]
  (when-let [f (or fid (frame/window/current))]
    (if-let [pid (find-repl-pane f)]
      (repl/close-buffer f pid)
      (repl/open-buffer f))))

# Insert-mode key handling for the entry. The C++ key controller only fires a
# generic :repl-key hook; this table is the :repl-mode insert keymap that the
# hook consults. Normal-mode keys stay in the :repl-mode :keymap below.
(defn- repl/insert-navigate [delta]
  (cond
    (completion/doc-visible?) (completion/doc-scroll (* delta 56))
    (completion/visible?) (completion/move delta)
    :else (repl/history/move delta)))

(defn- repl/insert-tab [back?]
  (if (completion/visible?)
    (completion/move (if back? -1 1))
    (completion/show)))

(defn- repl/insert-updown [delta]
  (if (completion/visible?)
    (completion/move delta)
    (repl/history/move delta)))

(defn- repl/insert-return []
  (when (completion/visible?) (completion/accept)))

# ESC/C-g dismiss a visible completion popup *first* and keep insert mode
# intact. The :on-cancel hook applies the same policy on the normal key path;
# doing it here too keeps simulated entry keys and real GTK keys consistent.
(defn- repl/insert-escape []
  (if (or (completion/doc-visible?) (completion/visible?))
    (completion/hide)
    (repl/input/exit)))

(defn- repl/enter-insert []
  # Ensure the REPL buffer/view (and therefore its entry widget) exists and the
  # pane is focused before leaving capture mode. Focusing the pane installs the
  # frame's active entry; repl/input/focus then grabs keyboard focus and flips
  # capture off. All of this is idempotent when already in a REPL pane.
  (def fid (frame/window/current))
  (when fid
    (repl/open-buffer fid)
    (when-let [pid (find (fn [p] (= (pane/buffer/get p) repl/buf-id))
                         (frame/layout/panes fid))]
      (when (not= pid (frame/focus/pane fid))
        (pane/focus/id pid))))
  (or (repl/input/focus fid)
      (do
        # Last resort: never leave capture mode silently failing. The entry's
        # focus controller will take over as soon as the widget is realized.
        (input/mode :passthrough)
        false)))

# Normal-mode word motions. :pos/:len from repl/cursor/state are UTF-8
# character indices, so classify one entry per codepoint (not per byte) and
# index the resulting array with those same character indices.
(defn- repl/codepoints [s]
  (def cps @[])
  (def n (length s))
  (var i 0)
  (while (< i n)
    (def b0 (s i))
    (cond
      (< b0 0x80)
      (do (array/push cps b0) (++ i))

      (and (>= b0 0xC0) (< b0 0xE0) (< (+ i 1) n))
      (do (array/push cps (bor (blshift (band b0 0x1F) 6)
                               (band (s (+ i 1)) 0x3F)))
          (+= i 2))

      (and (>= b0 0xE0) (< b0 0xF0) (< (+ i 2) n))
      (do (array/push cps (bor (blshift (band b0 0x0F) 12)
                               (blshift (band (s (+ i 1)) 0x3F) 6)
                               (band (s (+ i 2)) 0x3F)))
          (+= i 3))

      (and (>= b0 0xF0) (< (+ i 3) n))
      (do (array/push cps (bor (blshift (band b0 0x07) 18)
                               (blshift (band (s (+ i 1)) 0x3F) 12)
                               (blshift (band (s (+ i 2)) 0x3F) 6)
                               (band (s (+ i 3)) 0x3F)))
          (+= i 4))

      true (do (array/push cps b0) (++ i))))
  cps)

(defn- repl/word-class [cp]
  (cond
    (or (and (>= cp 48) (<= cp 57))
        (and (>= cp 65) (<= cp 90))
        (and (>= cp 97) (<= cp 122))
        (= cp 95)
        (> cp 127)) :word
    (or (= cp 32) (= cp 9) (= cp 10) (= cp 11) (= cp 12) (= cp 13)
        (= cp 0x3000)) :space
    :punct))

(defn- repl/word-forward [st]
  (def pos (get st :pos 0))
  (def len (get st :len 0))
  (if (>= pos len) len
    (do
      (def cls (map repl/word-class (repl/codepoints (get st :text ""))))
      (defn kind [i] (get cls i :space))
      (var i pos)
      (def k (kind i))
      # skip the current run (word/punct/space), then any separating spaces
      (while (and (< i len) (= (kind i) k)) (++ i))
      (while (and (< i len) (= (kind i) :space)) (++ i))
      i)))

(defn- repl/word-backward [st]
  (def pos (get st :pos 0))
  (if (<= pos 0) 0
    (do
      (def cls (map repl/word-class (repl/codepoints (get st :text ""))))
      (defn kind [i] (get cls i :space))
      (var i (dec pos))
      (while (and (>= i 0) (= (kind i) :space)) (-- i))
      (if (< i 0) 0
        (do
          (def k (kind i))
          (while (and (>= i 0) (= (kind i) k)) (-- i))
          (inc i))))))

(defn- repl/move-to-edge [end?]
  (when-let [st (repl/cursor/state)]
    (repl/cursor/move (if end?
                        (- (get st :len 0) (get st :pos 0))
                        (- 0 (get st :pos 0))))))

(defn- repl/move-word [forward?]
  (when-let [st (repl/cursor/state)]
    (def to (if forward? (repl/word-forward st) (repl/word-backward st)))
    (repl/cursor/move (- to (get st :pos 0)))))

(def repl/insert-keymap
  @{"ESC" (fn [_ _] (repl/insert-escape))
    "C-g" (fn [_ _] (repl/insert-escape))
    "C-l" (fn [_ _] (repl/display/clear))
    "PGUP" (fn [_ _] (repl/history/scroll -80))
    "PGDN" (fn [_ _] (repl/history/scroll 80))
    "C-n" (fn [_ _] (repl/insert-navigate 1))
    "C-p" (fn [_ _] (repl/insert-navigate -1))
    "TAB" (fn [_ _] (repl/insert-tab false))
    "S-TAB" (fn [_ _] (repl/insert-tab true))
    "UP" (fn [_ _] (repl/insert-updown -1))
    "DOWN" (fn [_ _] (repl/insert-updown 1))
    "RET" (fn [_ _] (repl/insert-return))})

(defmode :repl-mode
  {:keymap @{"i" (fn [_ _] (repl/enter-insert))
             "RET" (fn [_ _] (repl/enter-insert))
             # vim motions: h/l move the input cursor, j/k walk command history.
             "h" (fn [c _] (for _ 0 c (repl/cursor/move -1)))
             "l" (fn [c _] (for _ 0 c (repl/cursor/move 1)))
             "j" (fn [c _] (for _ 0 c (repl/history/move 1)))
             "k" (fn [c _] (for _ 0 c (repl/history/move -1)))
             # line/word motions, all computed in Janet from cursor state.
             "0" (fn [_ _] (repl/move-to-edge false))
             "$" (fn [_ _] (repl/move-to-edge true))
             "w" (fn [c _] (for _ 0 c (repl/move-word true)))
             "b" (fn [c _] (for _ 0 c (repl/move-word false)))
             # append/insert: move the input cursor, then enter insert mode.
             "A" (fn [_ _] (repl/move-to-edge true) (repl/enter-insert))
             "I" (fn [_ _] (repl/move-to-edge false) (repl/enter-insert))
             "q" "repl/toggle"}
   :modeline "REPL"})

(hook/add :repl-key :repl-insert-keymap
  (fn [handled fid key]
    (if handled
      handled
      (when-let [action (get repl/insert-keymap key)]
        (if (action fid key) true nil)))))

(hook/add :on-frame-new :repl-frame-setup
  (fn [fid]
    (repl/history/set fid (repl/load-history 500))
    (def msg (string/trim (string (or (get-opt :repl-welcome-message) ""))))
    (when (not (empty? msg))
      (def cur-hist (repl/history/text fid))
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
  "Return completion candidates [{:sym :kind :doc}] matching `prefix`."
  [prefix]
  (def pfx (or prefix ""))
  (def lo-pfx (string/ascii-lower pfx))
  (def seen @{})
  (def raw @[])

  # Collect runtime + root bindings
  (walk-env-symbols (or repl/root-env (curenv)) seen raw)

  # Add registered prompt commands not already present
  (eachp [cname entry] commands/registry
    (unless (get seen cname)
      (put seen cname true)
      (array/push raw {:sym cname :kind "cmd" :doc (or (entry :desc) "")})))

  # Add :option keywords from config/options when prefix begins with ":".
  # `(string :keyword)` drops the leading colon, so re-add it explicitly.
  (when (string/has-prefix? ":" pfx)
    (eachp [okw meta] config/options
      (def okey (string ":" okw))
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
  (def fid (frame/window/current))
  (def pid (when fid (frame/focus/pane fid)))
  (def bid (when pid (pane/buffer/get pid)))
  (def info (when (and bid (= (buf/state/type bid) :document)) (doc/state/info bid)))
  @{ :frame fid
     :pane pid
     :buf bid
     :type (when bid (string (buf/state/type bid)))
     :title (when bid (buf/state/title bid))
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
  (db/sql/query "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name;"))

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
    (db/sql/query (string "SELECT count(*) AS n FROM " name ";"))
    :invalid-table-name))

(defn buf/find [text]
  (def q (string/ascii-lower (or text "")))
  (map (fn [bid] @{:id bid :title (buf/state/title bid) :type (string (buf/state/type bid))})
       (filter (fn [bid]
                 (or (empty? q)
                     (string/find q (string/ascii-lower (string (buf/state/title bid))))))
               (buf/lifecycle/list))))

(defn doc/outline [&opt bid]
  (def target (or bid (get (state/current) :buf)))
  (when (and target (= (buf/state/type target) :document))
    (map (fn [e] @{:page (get e :page) :title (get e :title)}) (doc/content/toc target))))

(defn log/tail [&opt n]
  (def lines (string/split "\n" (log/get-text)))
  (def k (min (length lines) (or n 20)))
  (string/join (array/slice lines (- (length lines) k)) "\n"))

(defn repl/history []
  (if-let [fid (frame/window/current)]
    (repl/history/text fid)
    ""))

(defn repl/clear [&opt fid]
  (repl/history/clear fid))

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
  @{:audio (audio/playback/state) :tts st})

(defcmd eval/expression "Evaluate a Janet expression cleanly without opening REPL" []
  (overlay/session/open
    {:mode :eval
     :preset :wide
     :placeholder "Eval expression"
     :history (repl/load-history 200)
     :items (fn [tok]
              (map (fn [c]
                     (def docline (one-line (c :doc)))
                     {:id (c :sym)
                      :title (c :sym)
                      :sub (c :kind)
                      :hint (if (> (length docline) 42)
                              (string (string/slice docline 0 41) "…")
                              docline)})
                   (repl/complete tok)))
     :on-select (fn [code]
                  (def trimmed (string/trim (string (or code ""))))
                  (when (not (empty? trimmed))
                    (repl/record-command trimmed)
                    (repl/history/set nil (repl/load-history 500))
                    (when-let [fid (frame/window/current)]
                      (repl/output/append fid (string "> " trimmed "\n")))
                    (def r (repl/eval-captured trimmed))
                    (when-let [fid (frame/window/current)]
                      (when (not (empty? (get r :stdout "")))
                        (repl/output/append fid (ensure-nl (get r :stdout ""))))
                      (when (not (empty? (get r :stderr "")))
                        (repl/warn (get r :stderr "") fid))
                      (set repl/last-exit (if (get r :ok) 0 1))
                      (if (get r :ok)
                        (repl/ok (get r :formatted "nil") fid)
                        (repl/err (get r :err "error") fid))
                      (hook/run :on-header-refresh))
                    (if (get r :ok)
                      (let [out-txt (string/trim (get r :stdout ""))
                            msg (if (not (empty? out-txt))
                                  (string out-txt "  => " (get r :formatted "nil"))
                                  (string "=> " (get r :formatted "nil")))]
                        (ui/notification/send :info msg {:timeout-ms 2500}))
                      (ui/notification/send :error (string "Eval error: " (get r :err "error")) {:timeout-ms 3200}))))}))
