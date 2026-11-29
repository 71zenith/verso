# runtime/plugins/yomitan.janet — Unified Yomitan Dictionary (English + Japanese Unicode Script Routing)
(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")
(import log :prefix "")
(import util :prefix "")
(import storage :prefix "")
(var yomitan/last-hover nil)
(var yomitan/auto-running false)
(var yomitan/schema-initialized false)
(var yomitan/internal-has-meta nil)
(def yomitan/lookup-cache @{})
(defn yomitan/preload
"Collect Yomitan table counts at startup with a single query. The tables are
registered at import time, so they always exist here."
[&opt callback]
(def started (os/clock)) (var dicts 0) (var terms 0)
(try (when-let [row (first (db/sql/query
  "SELECT (SELECT COUNT(*) FROM yomitan_dicts) AS dicts,
          (SELECT COUNT(*) FROM yomitan_terms) AS terms;"))]
  (set dicts (or (get row :dicts) 0))
  (set terms (or (get row :terms) 0)))
  ([_ _] nil))
(def result @{:dicts dicts :terms terms :elapsed-ms (math/round (* 1000 (- (os/clock) started)))})
(when callback (callback result)) result)
(defn yomitan/invalidate-cache [] (table/clear yomitan/lookup-cache)
(set yomitan/internal-has-meta nil))
(hook/add :on-word-hover :yomitan-track-hover (fn [buf-id word bbox]
(set yomitan/last-hover @{:buf-id buf-id :word word :bbox bbox})) {:priority 75})
(storage/register-schema :yomitan
@["CREATE TABLE IF NOT EXISTS yomitan_dicts (
         id INTEGER PRIMARY KEY AUTOINCREMENT,
         title TEXT UNIQUE NOT NULL,
         revision TEXT DEFAULT '',
         format INTEGER DEFAULT 3,
         imported_at INTEGER NOT NULL
       );"
  "CREATE TABLE IF NOT EXISTS yomitan_terms (
         id INTEGER PRIMARY KEY AUTOINCREMENT,
         dict_id INTEGER NOT NULL,
         expression TEXT NOT NULL,
         reading TEXT DEFAULT '',
         tags TEXT DEFAULT '',
         rules TEXT DEFAULT '',
         score INTEGER DEFAULT 0,
         glossary TEXT NOT NULL
       );"
  "CREATE INDEX IF NOT EXISTS idx_yt_expr ON yomitan_terms(expression);"
  "CREATE INDEX IF NOT EXISTS idx_yt_expr_lo ON yomitan_terms(LOWER(expression));"
  "CREATE INDEX IF NOT EXISTS idx_yt_read ON yomitan_terms(reading);"
  "CREATE INDEX IF NOT EXISTS idx_yt_read_lo ON yomitan_terms(LOWER(reading));"
  "CREATE TABLE IF NOT EXISTS yomitan_meta (
         id INTEGER PRIMARY KEY AUTOINCREMENT,
         dict_id INTEGER NOT NULL,
         expression TEXT NOT NULL,
         mode TEXT NOT NULL,
         data TEXT NOT NULL
       );"
  "CREATE INDEX IF NOT EXISTS idx_ym_expr ON yomitan_meta(expression);"
  "CREATE TABLE IF NOT EXISTS yomitan_auto_state (
         dict_id TEXT PRIMARY KEY,
         url TEXT NOT NULL,
         zip_path TEXT DEFAULT '',
         title TEXT DEFAULT '',
         installed_at INTEGER NOT NULL
       );"])
# Thin idempotent wrapper kept for the callers below; the schema is registered
# at import time above.
(defn yomitan/init-schema [] (set yomitan/schema-initialized true) true)
(defn yomitan/download-zip [url &opt dest-name on-done] (yomitan/init-schema)
(def dir (util/expand-home (get-opt :yomitan/dict-dir))) (util/mkdir-p dir)
(def fname (or dest-name "downloaded-yomitan.zip")) (def out-path (string dir "/" fname))
(ui/notification/send :info (string "Downloading Yomitan zip: " fname) {:timeout-ms 2500})
(http/request/send {:method :get :url url :output-path out-path :timeout-ms 300000
:on-done (fn [resp] (def fpath (or (resp :path) out-path)) (yomitan/dict/import fpath (fn [imp err]
(if err (ui/notification/send :error (string "Yomitan import error: " err)) (do
(yomitan/invalidate-cache) (ui/notification/send :info (string/format "Imported '%s': %d terms"
(get imp :title fname) (get imp :terms 0)) {:timeout-ms 2500}))) (when on-done (on-done imp err)))))
:on-error (fn [err] (ui/notification/send :error (string "Yomitan download failed: " err))
(when on-done (on-done nil err)))}))
(defn- dict-installed? [dict-id]
(def rows (db/sql/query "SELECT title FROM yomitan_auto_state WHERE dict_id = ?1;" @[dict-id]))
(if (empty? rows) false (let [t (or (get (rows 0) :title) "") drows (if (empty? t)
(db/sql/query "SELECT COUNT(*) AS c FROM yomitan_terms;" @[])
(db/sql/query "SELECT id FROM yomitan_dicts WHERE title = ?1;" @[t]))] (if (empty? t)
(> (get (drows 0) :c 0) 0) (> (length drows) 0)))))
(defn yomitan/ensure-default-dicts [&opt force on-all-done] (yomitan/init-schema)
(def no-env? (not (empty? (or (os/getenv "VERSO_NO_AUTO_DOWNLOAD") "")))) (cond
(and (not force) (or no-env? (not (true? (get-opt :yomitan/auto-download true)))))
(do (when on-all-done (on-all-done :skipped)) :skipped) yomitan/auto-running
(do (when on-all-done (on-all-done :busy)) :busy) true
(let [specs (or (get-opt :yomitan/default-dicts) @[])
pending (filter (fn [s] (and (or force (not (dict-installed? (s :id))))
(s :url) (not (empty? (s :url))))) specs)] (if (empty? pending)
(do (when on-all-done (on-all-done @[])) @[]) (do (set yomitan/auto-running true) (def results @[])
(var step-fn nil) (set step-fn (fn [idx] (if (>= idx (length pending)) (do
(set yomitan/auto-running false) (when on-all-done (on-all-done results))) (let [spec (pending idx)
did (string (or (spec :id) (string "dict-" idx))) nm (string (or (spec :name) did))
fnm (string (or (spec :filename) (string did ".zip")))
dir (util/expand-home (get-opt :yomitan/dict-dir)) zpath (string dir "/" fnm)] (util/mkdir-p dir)
(defn finish-entry [imp err] (yomitan/invalidate-cache) (if err
(ui/notification/send :warn (string "Yomitan " nm ": " err) {:timeout-ms 3000})
(let [ttl (string (or (when imp (get imp :title)) nm))] (db/sql/exec
"INSERT INTO yomitan_auto_state(dict_id, url, zip_path, title, installed_at)
                           VALUES(?1, ?2, ?3, ?4, ?5)
                           ON CONFLICT(dict_id) DO UPDATE SET
                             url=excluded.url, zip_path=excluded.zip_path, title=excluded.title, installed_at=excluded.installed_at;"
@[did (spec :url) zpath ttl (os/time)])
(array/push results @{:id did :title ttl :terms (get imp :terms 0)})
(ui/notification/send :info (string/format "Yomitan ready: %s (%d terms)" ttl (get imp :terms 0))
{:timeout-ms 2500}))) (step-fn (+ idx 1))) (def st (try (os/stat zpath) ([_ _] nil)))
(if (and st (= (st :mode) :file) (> (or (st :size) 0) 0)) (do
(ui/notification/send :info (string "Importing cached dictionary: " nm) {:timeout-ms 2000})
(yomitan/dict/import zpath finish-entry)) (do
(ui/notification/send :info (string "Downloading dictionary: " nm) {:timeout-ms 2500})
(http/request/send {:method :get :url (spec :url) :output-path zpath :timeout-ms 300000
:on-done (fn [resp] (yomitan/dict/import (or (resp :path) zpath) finish-entry)) :on-error (fn [err]
(ui/notification/send :warn (string "Dictionary download failed (" nm "): " err) {:timeout-ms 3000})
(step-fn (+ idx 1)))}))))))) (step-fn 0) :started)))))
(defcmd yomitan/download-defaults "Download & import default EN + JP Yomitan dictionaries" []
(yomitan/ensure-default-dicts true))
(defn- decode-utf8-codepoints [s] (def cps @[]) (var i 0) (def n (length s)) (while (< i n)
(def b0 (s i)) (cond (< b0 0x80) (do (array/push cps b0) (+= i 1))
(and (>= b0 0xC0) (< b0 0xE0) (< (+ i 1) n))
(do (array/push cps (bor (blshift (band b0 0x1F) 6) (band (s (+ i 1)) 0x3F))) (+= i 2))
(and (>= b0 0xE0) (< b0 0xF0) (< (+ i 2) n)) (do (array/push cps (bor (blshift (band b0 0x0F) 12)
(blshift (band (s (+ i 1)) 0x3F) 6) (band (s (+ i 2)) 0x3F))) (+= i 3))
(and (>= b0 0xF0) (< (+ i 3) n)) (do (array/push cps (bor (blshift (band b0 0x07) 18)
(blshift (band (s (+ i 1)) 0x3F) 12) (blshift (band (s (+ i 2)) 0x3F) 6) (band (s (+ i 3)) 0x3F)))
(+= i 4)) true (+= i 1))) cps)
(defn- utf8-prefix-slices [s max-chars] (def offsets @[0]) (var i 0) (def n (length s))
(while (and (< i n) (< (length offsets) (+ max-chars 1))) (def b0 (s i))
(def step (cond (< b0 0x80) 1 (< b0 0xE0) 2 (< b0 0xF0) 3 true 4)) (+= i step)
(when (<= i n) (array/push offsets i))) (def out @[]) (var k (- (length offsets) 1)) (while (> k 0)
(array/push out (string/slice s 0 (offsets k))) (-= k 1)) out)
(defn yomitan/japanese-script? [s] (prompt :jp (each cp (decode-utf8-codepoints s)
(when (or (and (>= cp 0x3040) (<= cp 0x309F)) (and (>= cp 0x30A0) (<= cp 0x30FF))
(and (>= cp 0x4E00) (<= cp 0x9FFF)) (and (>= cp 0x3400) (<= cp 0x4DBF))) (return :jp true))) false))
(def- jp-rules [["っています" "う"] ["ています" "る"] ["きました" "く"] ["ぎました" "ぐ"]
["しました" "す"] ["ちました" "つ"] ["にました" "ぬ"] ["びました" "ぶ"] ["みました" "む"] ["りました" "る"]
["ている" "る"] ["ていた" "る"] ["ます" "る"] ["ない" "る"] ["たい" "る"] ["られる" "る"] ["させる" "る"]
["かった" "い"] ["くて" "い"] ["くない" "い"] ["った" "う"] ["った" "つ"] ["った" "る"] ["って" "う"] ["って" "つ"] ["って" "る"]
["んだ" "む"] ["んだ" "ぶ"] ["んだ" "ぬ"] ["んで" "む"] ["んで" "ぶ"] ["んで" "ぬ"]
["した" "する"] ["して" "する"] ["いた" "く"] ["いて" "く"] ["て" "る"] ["た" "る"]])
(defn- strip-edge-punct [s] (var a 0) (var b (length s))
(defn punct? [ch] (or (<= ch 32) (not (nil? (find |(= $ ch) @[(chr ".") (chr ",") (chr "!") (chr "?") (chr ":") (chr ";") (chr "\"") (chr "'") (chr "(") (chr ")") (chr "[") (chr "]")])))))
(while (and (< a b) (punct? (s a))) (+= a 1)) (while (and (> b a) (punct? (s (- b 1)))) (-= b 1))
(string/slice s a b))
(defn yomitan/candidate-forms [raw-text] (def s (strip-edge-punct (string/trim (or raw-text ""))))
(def cands @[]) (def seen @{}) (defn add-c [c] (when (and (not (empty? c)) (not (get seen c)))
(put seen c true) (array/push cands c))) (unless (empty? s)
(def route-auto (true? (get-opt :yomitan/auto-script-route true)))
(if (and route-auto (yomitan/japanese-script? s)) (each pfx (utf8-prefix-slices s 12) (add-c pfx)
(each [suf rep] jp-rules (when (string/has-suffix? suf pfx)
(add-c (string (string/slice pfx 0 (- (length pfx) (length suf))) rep)))))
(let [lo (string/ascii-lower s)] (add-c s) (add-c lo)
(when (and (> (length lo) 4) (string/has-suffix? "ies" lo))
(add-c (string (string/slice lo 0 (- (length lo) 3)) "y")))
(when (and (> (length lo) 3) (string/has-suffix? "es" lo))
(add-c (string/slice lo 0 (- (length lo) 2))))
(when (and (> (length lo) 2) (string/has-suffix? "s" lo))
(add-c (string/slice lo 0 (- (length lo) 1))))
(when (and (> (length lo) 3) (string/has-suffix? "ed" lo))
(add-c (string/slice lo 0 (- (length lo) 2))) (add-c (string/slice lo 0 (- (length lo) 1)))
(add-c (string (string/slice lo 0 (- (length lo) 2)) "e")))
(when (and (> (length lo) 4) (string/has-suffix? "ing" lo))
(let [stem (string/slice lo 0 (- (length lo) 3)) slen (length stem)] (add-c stem)
(add-c (string stem "e")) (when (and (>= slen 2) (= (stem (- slen 1)) (stem (- slen 2))))
(add-c (string/slice stem 0 (- slen 1))))))))) cands)
(defn- yomitan/has-meta? [] (when (nil? yomitan/internal-has-meta)
(def r (db/sql/query "SELECT 1 FROM yomitan_meta LIMIT 1;"))
(set yomitan/internal-has-meta (> (length r) 0))) yomitan/internal-has-meta)
(defn- format-glossary-block [raw-gloss pal]
(def lines (string/split "\n" (string/trim (or raw-gloss ""))))
(def clean (filter |(not (empty? (string/trim $))) lines)) (cond (empty? clean) ""
(= (length clean) 1)
(string "<span foreground=\"" (pal :base05) "\">" (util/pango-escape (clean 0)) "</span>") true
(string/join (seq [i :range [0 (length clean)]]
(string "<span foreground=\"" (pal :base04) "\">" (+ i 1) ".</span> "
"<span foreground=\"" (pal :base05) "\">" (util/pango-escape (string/trim (clean i))) "</span>")) "\n")))
(defn- render-yomitan-popover [buf-id bbox page results max-res pal]
(def info (doc/state/info buf-id)) (def p (or page (when info (info :page)) 1)) (def blocks @[])
(def dim (fn [s] (string "<span foreground=\"" (pal :base04) "\">" (util/pango-escape s) "</span>")))
(each r (array/slice results 0 (min max-res (length results)))
(def rd (if (empty? (or (r :reading) "")) ""
(string "  <span foreground=\"" (pal :base07) "\">[" (util/pango-escape (r :reading)) "]</span>")))
(def tg (if (empty? (or (r :tags) "")) ""
(string "  <span foreground=\"" (pal :base09) "\" size=\"smaller\">" (util/pango-escape (r :tags)) "</span>")))
(def dict-s (if (empty? (or (r :dict_title) "")) ""
(string "  <span foreground=\"" (pal :base04) "\" size=\"smaller\">· " (util/pango-escape (r :dict_title)) "</span>")))
(def hdr (string "<span foreground=\"" (pal :base06) "\" size=\"large\"><b>" (util/pango-escape (r :expression)) "</b></span>" rd tg dict-s))
(var meta-line "") (when (> (length (or (r :meta) @[])) 0)
(def ms (map |(string ($ :mode) ": " ($ :data)) (r :meta)))
(set meta-line (string "\n" (dim (string/join ms "  ·  ")))))
(def gloss (format-glossary-block (r :glossary) pal))
(array/push blocks (string hdr meta-line (if (empty? gloss) "" (string "\n" gloss)))))
(ui/popover/show buf-id (or bbox [60 90 140 110])
{:page p :text (string/join blocks "\n\n") :markup true :center (nil? bbox) :follow-mouse false
:max-w (get-opt :ui/chrome/overlay-width 620)}))
(defn yomitan/lookup
"Look up `word` in imported SQLite Yomitan dictionaries with batched indexed SQL & Base16 popover."
[word &opt buf-id bbox page] (yomitan/init-schema) (def raw-w (string/trim (or word "")))
(def max-res (max 1 (or (get-opt :yomitan/max-results) 8)))
(def cache-key (string (string/ascii-lower raw-w) "|" max-res))
(def cached (get yomitan/lookup-cache cache-key)) (def pal (theme/palette)) (def results (if cached
cached (let [cands (yomitan/candidate-forms raw-w) lo-cands @[] lo-rank @{}] (each c cands
(def lo (string/ascii-lower c)) (unless (or (empty? lo) (has-key? lo-rank lo))
(put lo-rank lo (length lo-cands)) (array/push lo-cands lo))) (if (empty? lo-cands) @[]
(let [n (length lo-cands) ph (string/join (seq [i :range [1 (+ n 1)]] (string "?" i)) ",")
jp? (yomitan/japanese-script? raw-w) fetch-lim (* max-res 4) sql (if jp? (string
"SELECT id, expression, reading, tags, score, glossary, dict_title FROM ("
"  SELECT t.id, t.expression, t.reading, t.tags, t.score, t.glossary, d.title AS dict_title, 0 AS prio"
"  FROM yomitan_terms t JOIN yomitan_dicts d ON d.id = t.dict_id"
"  WHERE LOWER(t.expression) IN (" ph ")" "  UNION ALL"
"  SELECT t.id, t.expression, t.reading, t.tags, t.score, t.glossary, d.title AS dict_title, 1 AS prio"
"  FROM yomitan_terms t JOIN yomitan_dicts d ON d.id = t.dict_id"
"  WHERE LOWER(t.reading) IN (" ph ")" ") ORDER BY prio ASC, score DESC LIMIT ?" (+ n 1) ";")
(string "SELECT t.id, t.expression, t.reading, t.tags, t.score, t.glossary, d.title AS dict_title"
" FROM yomitan_terms t JOIN yomitan_dicts d ON d.id = t.dict_id"
" WHERE LOWER(t.expression) IN (" ph ")" " ORDER BY t.score DESC LIMIT ?" (+ n 1) ";"))
params @[;lo-cands fetch-lim] raw-rows (db/sql/query sql params)] (sort raw-rows (fn [a b]
(def ra (or (get lo-rank (string/ascii-lower (or (a :expression) "")))
(get lo-rank (string/ascii-lower (or (a :reading) ""))) 999))
(def rb (or (get lo-rank (string/ascii-lower (or (b :expression) "")))
(get lo-rank (string/ascii-lower (or (b :reading) ""))) 999)) (if (not= ra rb) (< ra rb)
(> (or (a :score) 0) (or (b :score) 0))))) (def picked @[]) (def seen-ids @{}) (def expr-set @{})
(each r raw-rows (when (and (< (length picked) max-res) (not (get seen-ids (r :id))))
(put seen-ids (r :id) true) (when-let [ex (r :expression)] (put expr-set ex true))
(array/push picked r))) (def meta-by-expr @{}) (when (and (> (length picked) 0) (yomitan/has-meta?))
(def exprs (keys expr-set)) (when (> (length exprs) 0)
(def mph (string/join (seq [i :range [1 (+ (length exprs) 1)]] (string "?" i)) ","))
(def mrows (db/sql/query (string "SELECT expression, mode, data FROM yomitan_meta WHERE expression IN (" mph ");") exprs))
(each m mrows (def ex (m :expression)) (unless (get meta-by-expr ex) (put meta-by-expr ex @[]))
(array/push (get meta-by-expr ex) @{:mode (m :mode) :data (m :data)}))))
(def out (map (fn [r] (merge r @{:meta (or (get meta-by-expr (r :expression)) @[])})) picked))
(when (> (length yomitan/lookup-cache) 512) (table/clear yomitan/lookup-cache))
(put yomitan/lookup-cache cache-key out) out))))) (when (and (> (length results) 0) buf-id)
(render-yomitan-popover buf-id bbox page results max-res pal)) results)
(defcmd yomitan/import-file "Import a Yomitan .zip dictionary via portal picker" []
(portal/file/open {:title "Import Yomitan Dictionary (.zip)" :multiple false
:filters @[{:name "Yomitan Dictionaries (*.zip)" :globs @["*.zip"]}
{:name "All Files" :globs @["*"]}]} (fn [paths] (cond (indexed? paths) (each p paths
(when (string/has-suffix? ".zip" (string/ascii-lower p)) (yomitan/dict/import p (fn [imp err]
(if err (ui/notification/send :error (string "Yomitan import failed: " err)) (do
(yomitan/invalidate-cache) (ui/notification/send :info (string/format "Imported '%s': %d terms"
(get imp :title p) (get imp :terms 0))))))))) (= paths :fallback)
(when-let [browser (or commands/file-browser (dyn :verso/file-browser))] (browser))))))
(defcmd yomitan/download-prompt "Download and import a Yomitan .zip dictionary URL" []
(overlay/session/open {:mode :picker :preset :wide :placeholder "Yomitan ZIP URL" :items @[]
:on-select (fn [u] (def url (string/trim (if (string? u) u (get u :title ""))))
(when (not (empty? url)) (yomitan/download-zip url)))}))
(defcmd yomitan/lookup-prompt "Look up word or term in Yomitan SQLite dictionaries" []
(overlay/session/open {:mode :picker :preset :compact :placeholder "Lookup Word" :items @[]
:on-select (fn [q-or-item] (def w (if (string? q-or-item) q-or-item (get q-or-item :title "")))
(when (not (empty? (string/trim w)))
(def bid (when-let [fid (frame/window/current) pid (frame/focus/pane fid)] (pane/buffer/get pid)))
(def hits (yomitan/lookup (string/trim w) bid)) (when (empty? hits)
(ui/notification/send :info (string "No Yomitan entry for: " w)))))}))
