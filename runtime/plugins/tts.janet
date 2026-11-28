# runtime/plugins/tts.janet — Offline Bake-and-Play Multi-Voice TTS Read-Along & Mini Player

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")
(import storage :prefix "")
(import completion :prefix "")
(import log :prefix "")
(import ui :prefix "")

(defn- cur-fid [] (frame/window/current))
(defn- cur-pid [] (when-let [fid (cur-fid)] (frame/focus/pane fid)))
(defn- cur-buf [] (when-let [pid (cur-pid)] (pane/buffer/get pid)))

(def tts/default-quote-pairs
  @[["\"" "\""] ["\u201c" "\u201d"] ["\u300c" "\u300d"] ["\u300e" "\u300f"] ["\u00ab" "\u00bb"] ["\u2039" "\u203a"]])

(def tts/voice-pools
  @{:pocket @["alba" "fantine" "cosette" "eponine" "azelma" "marius" "javert" "jean"]
    :kitten @["Bella" "Luna" "Rosie" "Kiki" "Jasper" "Bruno" "Hugo" "Leo"]})

(def tts/speed-cycle @[1.0 1.25 1.5 1.75 2.0 0.75])

(def tts/state
  @{:status :stopped
    :buf-id nil
    :doc-hash nil
    :chapter-idx nil
    :chapter-title ""
    :start-page 1
    :end-page 1
    :audio-path ""
    :duration-ms 0
    :speed 1.0
    :user-speed nil
    :words @[]
    :cast-colors @{}
    :last-seq -1
    :last-ops @[]
    :speaker ""
    :speaker-color "#5fafff"
    :bar-visible false
    :bar-user-hidden false
    :tick-timer nil
    :last-bar-sync 0.0
    :zen-saved-bar @{}
    :bake-proc-id nil})

(var tts/start-chapter-fn nil)

# ---------- Schema & Path Helpers ----------

(defn tts/init-schema []
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS tts_cast (
       doc_hash     TEXT NOT NULL,
       speaker      TEXT NOT NULL,
       aliases_json TEXT DEFAULT '[]',
       voice_id     TEXT NOT NULL,
       speed        REAL DEFAULT 1.0,
       color_hex    TEXT,
       locked       INTEGER DEFAULT 0,
       PRIMARY KEY (doc_hash, speaker)
     );")
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS tts_chapters (
       doc_hash    TEXT NOT NULL,
       chapter_idx INTEGER NOT NULL,
       title       TEXT,
       start_page  INTEGER,
       end_page    INTEGER,
       audio_path  TEXT NOT NULL,
       duration_ms INTEGER NOT NULL,
       engine      TEXT,
       updated_at  INTEGER,
       PRIMARY KEY (doc_hash, chapter_idx)
     );")
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS tts_words (
       doc_hash    TEXT NOT NULL,
       chapter_idx INTEGER NOT NULL,
       seq         INTEGER NOT NULL,
       start_ms    INTEGER NOT NULL,
       end_ms      INTEGER NOT NULL,
       page        INTEGER NOT NULL,
       word_idx    INTEGER NOT NULL,
       speaker     TEXT NOT NULL,
       bboxes_json TEXT NOT NULL,
       PRIMARY KEY (doc_hash, chapter_idx, seq)
     );")
  (db/sql/exec "CREATE INDEX IF NOT EXISTS idx_tts_words_time ON tts_words(doc_hash, chapter_idx, start_ms);")
  (db/sql/exec "CREATE INDEX IF NOT EXISTS idx_tts_words_page ON tts_words(doc_hash, page, word_idx);"))

(defn- expand-home [p]
  (def s (string/trim (or p "")))
  (if (or (= s "~") (string/has-prefix? "~/" s))
    (string (or (os/getenv "HOME") "") (string/slice s 1))
    s))

(defn- trim-trailing-slash [p]
  (var res p)
  (while (and (> (length res) 1) (string/has-suffix? "/" res))
    (set res (string/slice res 0 (- (length res) 1))))
  res)

(defn tts/audio-dir []
  (def configured (expand-home (get-opt :tts-audio-dir "")))
  (if (not (empty? configured))
    (trim-trailing-slash configured)
    (let [xdg (or (os/getenv "XDG_CACHE_HOME")
                  (string (or (os/getenv "HOME") "/tmp") "/.cache"))]
      (string (trim-trailing-slash xdg) "/verso/tts"))))

(defn- mkdir-p [dir]
  (var cur (if (string/has-prefix? "/" dir) "/" ""))
  (each seg (string/split "/" dir)
    (unless (empty? seg)
      (set cur (cond (= cur "/") (string "/" seg) (empty? cur) seg (string cur "/" seg)))
      (unless (os/stat cur)
        (try (os/mkdir cur) ([_ _] nil))))))

(defn- tts/parse-cmd
  "Split shell-style command string into argv array supporting single/double quotes."
  [cmd-str]
  (def s (string/trim (or cmd-str "")))
  (def argv @[])
  (var cur @"")
  (var in-token false)
  (var quote nil)
  (var esc false)
  (for i 0 (length s)
    (def ch (s i))
    (cond
      esc
      (do
        (buffer/push-byte cur ch)
        (set in-token true)
        (set esc false))

      (and (= ch 92) (not= quote 39)) # backslash outside single quotes
      (set esc true)

      quote
      (if (= ch quote)
        (set quote nil)
        (do
          (buffer/push-byte cur ch)
          (set in-token true)))

      (or (= ch 34) (= ch 39))
      (do
        (set quote ch)
        (set in-token true))

      (or (= ch 32) (= ch 9) (= ch 10) (= ch 13))
      (when in-token
        (array/push argv (string cur))
        (buffer/clear cur)
        (set in-token false))

      true
      (do
        (buffer/push-byte cur ch)
        (set in-token true))))
  (when in-token
    (array/push argv (string cur)))
  argv)

# ---------- Color & TOC Helpers ----------

(defn- pango-escape [s]
  (->> (string (or s ""))
       (string/replace-all "&" "&amp;")
       (string/replace-all "<" "&lt;")
       (string/replace-all ">" "&gt;")
       (string/replace-all "\"" "&quot;")))

(defn- valid-hex6 [c &opt fallback]
  (def dflt (or fallback ((theme/palette :dark) :base0B)))
  (if (and (string? c) (= (length c) 7) (= (c 0) 35))
    c
    dflt))

(defn- hex-with-alpha [col &opt alpha]
  (def base (valid-hex6 col))
  (string base (or alpha "38")))

(defn tts/chapter-ranges
  "Compute flat chapter {:idx :title :start-page :end-page} ranges matching baker.py."
  [buf-id]
  (def info (or (doc/state/info buf-id) @{}))
  (def total (max 1 (or (get info :pages) 1)))
  (def toc (doc/content/toc buf-id))
  (if (or (nil? toc) (empty? toc))
    @[@{:idx 0
        :title (let [t (or (get info :title) "")]
                 (if (empty? t) "Full Document" t))
        :start-page 1
        :end-page total}]
    (let [entries (if (and (= (length toc) 1)
                           (not (empty? (or (get (toc 0) :children) @[]))))
                    (get (toc 0) :children)
                    toc)
          out @[]]
      (for i 0 (length entries)
        (def e (entries i))
        (def sp (max 1 (min total (or (get e :page) 1))))
        (def ep
          (if (< (+ i 1) (length entries))
            (let [nxt-p (max sp (min total (or (get (entries (+ i 1)) :page) sp)))]
              (if (> nxt-p sp) (- nxt-p 1) sp))
            total))
        (def raw-t (string/trim (string (or (get e :title) ""))))
        (array/push out @{:idx i
                          :title (if (empty? raw-t) (string "Chapter " (+ i 1)) raw-t)
                          :start-page sp
                          :end-page (max sp ep)}))
      out)))

(defn tts/find-chapter-for-page [ranges page]
  (var best (when (not (empty? ranges)) (ranges 0)))
  (each ch ranges
    (when (and (<= (ch :start-page) page) (>= (ch :end-page) page))
      (set best ch)
      (break))
    (when (<= (ch :start-page) page)
      (set best ch)))
  best)

# ---------- SQLite Cast, Ingestion & Queries ----------

(defn tts/load-cast [doc-hash]
  (def rows
    (db/sql/query
      "SELECT speaker, aliases_json, voice_id, speed, color_hex, locked
       FROM tts_cast WHERE doc_hash = ?1 ORDER BY speaker ASC;"
      @[doc-hash]))
  (map (fn [r]
         (def aliases
           (try (json/value/decode (or (get r :aliases_json) "[]")) ([_ _] @[])))
         @{:speaker (or (get r :speaker) "Narrator")
           :aliases (if (indexed? aliases) aliases @[])
           :voice_id (or (get r :voice_id) (or (get-opt :tts-narrator-voice) "alba"))
           :speed (or (get r :speed) 1.0)
           :color_hex (valid-hex6 (get r :color_hex))
           :locked (= (or (get r :locked) 0) 1)})
       rows))

(defn tts/ingest-aligned
  "Bulk-insert aligned JSON output into SQLite inside a single transaction, preserving locked=1 cast rows."
  [doc-hash chapter-idx title start-page end-page aligned-path]
  (def raw (slurp aligned-path))
  (def aligned-doc (json/value/decode raw))
  (def now (os/time))
  (def audio-path (or (get aligned-doc :audio_path) ""))
  (def dur-ms (math/round (or (get aligned-doc :duration_ms) 0)))
  (def engine (string (or (get aligned-doc :engine) (get-opt :tts-engine :pocket))))
  (def cast-list (or (get aligned-doc :cast) @[]))
  (def words-list (or (get aligned-doc :words) @[]))

  (db/sql/exec "BEGIN TRANSACTION;")
  (try
    (do
      (each c cast-list
        (def aliases-json (json/value/encode (or (get c :aliases) @[])))
        (db/sql/exec
          "INSERT INTO tts_cast (doc_hash, speaker, aliases_json, voice_id, speed, color_hex, locked)
           VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
           ON CONFLICT(doc_hash, speaker) DO UPDATE SET
             aliases_json = CASE WHEN locked = 1 THEN aliases_json ELSE excluded.aliases_json END,
             voice_id     = CASE WHEN locked = 1 THEN voice_id     ELSE excluded.voice_id     END,
             speed        = CASE WHEN locked = 1 THEN speed        ELSE excluded.speed        END,
             color_hex    = CASE WHEN locked = 1 THEN color_hex    ELSE excluded.color_hex    END;"
          @[doc-hash
            (or (get c :speaker) "Narrator")
            aliases-json
            (or (get c :voice_id) (or (get-opt :tts-narrator-voice) "alba"))
            (or (get c :speed) 1.0)
            (valid-hex6 (get c :color_hex))
            (if (true? (get c :locked)) 1 0)]))
      (db/sql/exec
        "INSERT OR REPLACE INTO tts_chapters
           (doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine, updated_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);"
        @[doc-hash chapter-idx (or title (string "Chapter " (+ chapter-idx 1)))
          start-page end-page audio-path dur-ms engine now])
      (db/sql/exec
        "DELETE FROM tts_words WHERE doc_hash = ?1 AND chapter_idx = ?2;"
        @[doc-hash chapter-idx])
      (for wseq 0 (length words-list)
        (def w (words-list wseq))
        (db/sql/exec
          "INSERT INTO tts_words
             (doc_hash, chapter_idx, seq, start_ms, end_ms, page, word_idx, speaker, bboxes_json)
           VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);"
          @[doc-hash chapter-idx wseq
            (math/round (or (get w :start_ms) 0))
            (math/round (or (get w :end_ms) 0))
            (math/round (or (get w :page) start-page))
            (math/round (or (get w :word_idx) 0))
            (or (get w :speaker) "Narrator")
            (json/value/encode (or (get w :bboxes) @[]))]))
      (db/sql/exec "COMMIT;"))
    ([err fib]
     (try (db/sql/exec "ROLLBACK;") ([_ _] nil))
     (propagate err fib)))
  aligned-doc)

(defn- query-chapter-words [doc-hash chapter-idx]
  (def rows
    (db/sql/query
      "SELECT seq, start_ms, end_ms, page, word_idx, speaker, bboxes_json
       FROM tts_words WHERE doc_hash = ?1 AND chapter_idx = ?2 ORDER BY seq ASC;"
      @[doc-hash chapter-idx]))
  (map (fn [r]
         (def bboxes
           (try (json/value/decode (or (get r :bboxes_json) "[]")) ([_ _] @[])))
         @{:seq (math/round (or (get r :seq) 0))
           :start_ms (math/round (or (get r :start_ms) 0))
           :end_ms (math/round (or (get r :end_ms) 0))
           :page (math/round (or (get r :page) 1))
           :word_idx (math/round (or (get r :word_idx) 0))
           :speaker (or (get r :speaker) "Narrator")
           :bboxes (if (indexed? bboxes) bboxes @[])})
       rows))

(defn- query-cast-colors [doc-hash]
  (def m @{})
  (each c (tts/load-cast doc-hash)
    (put m (c :speaker) (c :color_hex)))
  m)

# ---------- Mini Audio Bar Sync & Highlights ----------

(defn- sync-audio-bar-frames []
  (def vis? (and (true? (tts/state :bar-visible))
                 (not (true? (tts/state :bar-user-hidden)))))
  (def playing? (= (tts/state :status) :playing))
  (def pos-ms (if (= (tts/state :status) :stopped) 0 (or (audio/playback/position) 0)))
  (def spk (or (tts/state :speaker) ""))
  (def scol (valid-hex6 (tts/state :speaker-color)))
  (each fid (frame/window/list)
    (def zen? (not (nil? (get ui/zen-state fid))))
    (ui/audio-bar/set fid
      {:visible (and vis? (not zen?))
       :playing playing?
       :pos-ms pos-ms
       :duration-ms (or (tts/state :duration-ms) 0)
       :speed (or (tts/state :speed) 1.0)
       :speaker spk
       :speaker-color scol
       :title (or (tts/state :chapter-title) "")})))

(defn tts/find-word-at-ms
  "Binary search in-memory words array for active word covering `pos-ms`."
  [words pos-ms]
  (def n (length words))
  (if (<= n 0)
    nil
    (do
      (var lo 0)
      (var hi (- n 1))
      (var cand nil)
      (while (<= lo hi)
        (def mid (math/floor (* 0.5 (+ lo hi))))
        (def w (words mid))
        (if (<= (w :start_ms) pos-ms)
          (do
            (set cand w)
            (set lo (+ mid 1)))
          (set hi (- mid 1))))
      (when (and cand (<= pos-ms (cand :end_ms)))
        cand))))

(defn- draw-word-highlight [bid w]
  (def spk (or (w :speaker) "Narrator"))
  (def dflt-col ((theme/palette :dark) :base0B))
  (def scol (or (get (tts/state :cast-colors) spk) dflt-col))
  (def fill-col (hex-with-alpha scol "38"))
  (def page (w :page))
  (def ops @[])
  (each b (w :bboxes)
    (when (and (indexed? b) (>= (length b) 4))
      (array/push ops
        [:rect page (b 0) (b 1)
         (max 2.0 (- (b 2) (b 0)))
         (max 4.0 (- (b 3) (b 1)))
         fill-col])))
  (put tts/state :speaker spk)
  (put tts/state :speaker-color scol)
  (put tts/state :last-ops ops)
  (overlay/layer/draw bid :tts ops))

(defn- ensure-word-in-viewport [bid w]
  (def page (w :page))
  (when-let [info (doc/state/info bid)]
    (when (not= (info :page) page)
      (doc/navigation/goto bid page 0.0)))
  (def bboxes (w :bboxes))
  (when (and (indexed? bboxes) (> (length bboxes) 0))
    (when-let [sp (doc/region/screen-point bid page (bboxes 0))
               info (doc/state/info bid)]
      (def vh (max 200 (or (get info :viewport-h) 760)))
      (def bottom (+ (sp :y) (sp :h)))
      (cond
        (> bottom (* 0.80 vh))
        (doc/navigation/scroll bid 0 (- bottom (* 0.45 vh)) {:smooth true})

        (< (sp :y) 24)
        (doc/navigation/scroll bid 0 (- (sp :y) 48) {:smooth true})))))

(defn tts/sync-highlight [&opt force-bar?]
  (def bid (tts/state :buf-id))
  (def words (tts/state :words))
  (def pos-ms (or (audio/playback/position) 0))
  (def active (tts/find-word-at-ms words pos-ms))
  (def next-seq (if active (active :seq) -1))
  (var bar-dirty? (true? force-bar?))
  (when (not= next-seq (tts/state :last-seq))
    (put tts/state :last-seq next-seq)
    (if active
      (do
        (when (and bid (find |(= $ bid) (buf/lifecycle/list)) (= (buf/state/type bid) :document))
          (draw-word-highlight bid active)
          (ensure-word-in-viewport bid active))
        (set bar-dirty? true)
        (ui/refresh-chrome))
      (when (and bid (find |(= $ bid) (buf/lifecycle/list)) (= (buf/state/type bid) :document))
        (put tts/state :last-ops @[])
        (overlay/layer/draw bid :tts @[]))))
  (def now (os/clock))
  (when (or bar-dirty? (>= (- now (tts/state :last-bar-sync)) 0.20))
    (put tts/state :last-bar-sync now)
    (sync-audio-bar-frames)))

(defn- cancel-tick-timer []
  (when-let [tid (tts/state :tick-timer)]
    (try (sys/timer/cancel tid) ([_ _] nil))
    (put tts/state :tick-timer nil)))

(var schedule-tick-timer nil)
(set schedule-tick-timer
  (fn []
    (cancel-tick-timer)
    (when (= (tts/state :status) :playing)
      (put tts/state :tick-timer
           (sys/timer/set 30
             (fn []
               (put tts/state :tick-timer nil)
               (when (= (tts/state :status) :playing)
                 (tts/sync-highlight false)
                 (schedule-tick-timer))))))))

# ---------- Playback Commands ----------

(defn- resolve-start-ms-for-buf [bid dh ch-row]
  (def cidx (ch-row :chapter_idx))
  (def cstate (dyn :verso/caret-state))
  (def sstate (dyn :verso/selection-state))
  (var target-page nil)
  (var target-bbox nil)
  (var fallback-ms nil)
  (cond
    (and (mode/active? bid :caret-mode) cstate (get cstate bid))
    (let [cs (get cstate bid)
          pg (cs :page)
          info (doc/stext/char bid pg (cs :cursor))]
      (set target-page pg)
      (set target-bbox (or (get info :word-bbox) (get info :char-bbox))))

    (and sstate (get sstate bid))
    (let [ms (get sstate bid)
          pg (ms :page)
          rng (ms :range)
          info (when rng (doc/stext/char bid pg (or (rng :start) 0)))]
      (set target-page pg)
      (set target-bbox (or (when info (or (get info :word-bbox) (get info :char-bbox))))))

    true
    (let [pg (or (get (or (doc/state/info bid) @{}) :page) 1)
          sp (or (get ch-row :start_page) pg)]
      (when (> pg sp)
        (def pr (db/sql/query
                  "SELECT start_ms FROM tts_words
                   WHERE doc_hash = ?1 AND chapter_idx = ?2 AND page >= ?3
                   ORDER BY page ASC, word_idx ASC LIMIT 1;"
                  @[dh cidx pg]))
        (when (> (length pr) 0)
          (set fallback-ms ((pr 0) :start_ms))))))
  (if (and target-page target-bbox)
    (let [cx (* 0.5 (+ (target-bbox 0) (target-bbox 2)))
          cy (* 0.5 (+ (target-bbox 1) (target-bbox 3)))]
      (var matched-idx nil)
      (each w (doc/stext/words bid target-page)
        (each b (w :bboxes)
          (when (and (>= cx (- (b 0) 2)) (<= cx (+ (b 2) 2))
                     (>= cy (- (b 1) 2)) (<= cy (+ (b 3) 2)))
            (set matched-idx (w :idx))
            (break)))
        (when matched-idx (break)))
      (or
        (if matched-idx
          (let [rows (db/sql/query
                       "SELECT start_ms FROM tts_words
                        WHERE doc_hash = ?1 AND page = ?2 AND word_idx >= ?3
                        ORDER BY word_idx ASC LIMIT 1;"
                       @[dh target-page matched-idx])]
            (when (> (length rows) 0)
              ((rows 0) :start_ms)))
          (let [rows (db/sql/query
                       "SELECT start_ms, bboxes_json FROM tts_words
                        WHERE doc_hash = ?1 AND chapter_idx = ?2 AND page = ?3
                        ORDER BY word_idx ASC;"
                       @[dh cidx target-page])
                hit (find (fn [r]
                            (def bs (try (json/value/decode (or (get r :bboxes_json) "[]")) ([_ _] @[])))
                            (some (fn [b]
                                    (and (indexed? b) (>= (length b) 4)
                                         (>= cx (- (b 0) 3)) (<= cx (+ (b 2) 3))
                                         (>= cy (- (b 1) 3)) (<= cy (+ (b 3) 3))))
                                  bs))
                          rows)]
            (when hit (hit :start_ms))))
        fallback-ms))
    fallback-ms))

(defcmd tts/stop "Stop TTS playback and hide mini audio player bar" []
  (cancel-tick-timer)
  (audio/playback/stop)
  (when-let [bid (tts/state :buf-id)]
    (when (and (find |(= $ bid) (buf/lifecycle/list)) (= (buf/state/type bid) :document))
      (overlay/layer/draw bid :tts @[])))
  (put tts/state :status :stopped)
  (put tts/state :chapter-idx nil)
  (put tts/state :words @[])
  (put tts/state :last-seq -1)
  (put tts/state :last-ops @[])
  (put tts/state :speaker "")
  (put tts/state :bar-visible false)
  (put tts/state :bar-user-hidden false)
  (sync-audio-bar-frames)
  (ui/refresh-chrome))

(defn- find-next-baked-chapter [doc-hash cur-idx]
  (def rows
    (db/sql/query
      "SELECT doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine
       FROM tts_chapters WHERE doc_hash = ?1 AND chapter_idx > ?2 ORDER BY chapter_idx ASC LIMIT 1;"
      @[doc-hash cur-idx]))
  (when (> (length rows) 0) (rows 0)))

(defn- find-prev-baked-chapter [doc-hash cur-idx]
  (def rows
    (db/sql/query
      "SELECT doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine
       FROM tts_chapters WHERE doc_hash = ?1 AND chapter_idx < ?2 ORDER BY chapter_idx DESC LIMIT 1;"
      @[doc-hash cur-idx]))
  (when (> (length rows) 0) (rows 0)))

(set tts/start-chapter-fn
  (fn [bid dh ch-row &opt start-ms show-bar?]
    (def cidx (math/round (ch-row :chapter_idx)))
    (def apath (ch-row :audio_path))
    (def speed (max 0.5 (min 3.0 (or (tts/state :user-speed) (get-opt :tts-default-speed) 1.0))))
    (audio/speed/set speed)
    (def ok
      (audio/playback/load apath
        {:on-end (fn []
                   (when (= (tts/state :status) :playing)
                     (if-let [nxt (find-next-baked-chapter dh cidx)]
                       (do
                         (when (and bid (find |(= $ bid) (buf/lifecycle/list)) (number? (nxt :start_page)))
                           (doc/navigation/goto bid (math/round (nxt :start_page)) 0.0))
                         (tts/start-chapter-fn bid dh nxt 0 false))
                       (tts/stop))))}))
    (if (not ok)
      (do
        (ui/notification/send :error (string "Failed loading TTS audio: " apath))
        false)
      (do
        (def words (query-chapter-words dh cidx))
        (def cast-colors (query-cast-colors dh))
        (put tts/state :buf-id bid)
        (put tts/state :doc-hash dh)
        (put tts/state :chapter-idx cidx)
        (put tts/state :chapter-title (or (ch-row :title) (string "Chapter " (+ cidx 1))))
        (put tts/state :start-page (math/round (or (ch-row :start_page) 1)))
        (put tts/state :end-page (math/round (or (ch-row :end_page) 1)))
        (put tts/state :audio-path apath)
        (def real-dur (or (audio/playback/duration) 0))
        (put tts/state :duration-ms (if (> real-dur 0) real-dur (math/round (or (ch-row :duration_ms) 0))))
        (put tts/state :speed speed)
        (put tts/state :words words)
        (put tts/state :cast-colors cast-colors)
        (put tts/state :last-seq -1)
        (put tts/state :last-ops @[])
        (if (> (length words) 0)
          (let [first-spk (or ((words 0) :speaker) "Narrator")
                dflt-col ((theme/palette :dark) :base0B)]
            (put tts/state :speaker first-spk)
            (put tts/state :speaker-color (or (get cast-colors first-spk) dflt-col)))
          (do
            (put tts/state :speaker "")
            (put tts/state :speaker-color ((theme/palette :dark) :base0B))))
        (when (and start-ms (> start-ms 0))
          (audio/seek start-ms))
        (audio/playback/play)
        (put tts/state :status :playing)
        (when (not= show-bar? false)
          (put tts/state :bar-user-hidden false))
        (put tts/state :bar-visible true)
        (tts/sync-highlight true)
        (schedule-tick-timer)
        (ui/refresh-chrome)
        true))))

(defn- find-chapter-in-db-for-page [dh page]
  (def exact
    (db/sql/query
      "SELECT doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine
       FROM tts_chapters
       WHERE doc_hash = ?1 AND ((start_page <= ?2 AND end_page >= ?2) OR (start_page IS NULL AND end_page IS NULL))
       ORDER BY chapter_idx ASC LIMIT 1;"
      @[dh page]))
  (if (> (length exact) 0)
    (exact 0)
    (let [preceding (db/sql/query
                      "SELECT doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine
                       FROM tts_chapters WHERE doc_hash = ?1 AND start_page <= ?2
                       ORDER BY start_page DESC LIMIT 1;"
                      @[dh page])]
      (when (> (length preceding) 0) (preceding 0)))))

(defcmd tts/toggle-play "Play or pause TTS read-along for current chapter / caret word" []
  (def bid (cur-buf))
  (if (or (nil? bid) (not= (buf/state/type bid) :document))
    (cond
      (= (tts/state :status) :playing)
      (do
        (audio/playback/pause)
        (cancel-tick-timer)
        (put tts/state :status :paused)
        (sync-audio-bar-frames)
        (ui/refresh-chrome))

      (= (tts/state :status) :paused)
      (do
        (audio/playback/play)
        (put tts/state :status :playing)
        (schedule-tick-timer)
        (sync-audio-bar-frames)
        (ui/refresh-chrome))

      true
      (ui/notification/send :info "Open a document to play TTS" {:timeout-ms 1600}))
    (let [dh (storage/doc-hash bid)
          info (or (doc/state/info bid) @{})
          page (or (get info :page) 1)
          ch-row (find-chapter-in-db-for-page dh page)]
      (if (nil? ch-row)
        (ui/notification/send :info "No baked audio for this chapter (SPC a b to bake)" {:timeout-ms 2200})
        (let [cidx (math/round (ch-row :chapter_idx))
              same-ch? (and (= (tts/state :doc-hash) dh)
                            (= (tts/state :chapter-idx) cidx)
                            (not= (tts/state :status) :stopped))]
          (if same-ch?
            (if (= (tts/state :status) :playing)
              (do
                (audio/playback/pause)
                (cancel-tick-timer)
                (put tts/state :status :paused)
                (sync-audio-bar-frames)
                (ui/refresh-chrome))
              (do
                (when-let [seek-target (resolve-start-ms-for-buf bid dh ch-row)]
                  (when (or (mode/active? bid :caret-mode) (get (or (dyn :verso/selection-state) @{}) bid))
                    (audio/seek seek-target)
                    (put tts/state :last-seq -1)))
                (audio/playback/play)
                (put tts/state :status :playing)
                (put tts/state :buf-id bid)
                (put tts/state :bar-visible true)
                (tts/sync-highlight true)
                (schedule-tick-timer)
                (ui/refresh-chrome)))
            (let [seek-target (resolve-start-ms-for-buf bid dh ch-row)]
              (tts/start-chapter-fn bid dh ch-row (or seek-target 0) true))))))))

(defn- seek-relative [delta-ms]
  (when (not= (tts/state :status) :stopped)
    (def dur (max 0 (or (tts/state :duration-ms) 0)))
    (def cur (or (audio/playback/position) 0))
    (def target (max 0 (min dur (+ cur delta-ms))))
    (audio/seek target)
    (put tts/state :last-seq -1)
    (tts/sync-highlight true)))

(defcmd tts/seek-back "Seek TTS playback backward 10 seconds" [] (seek-relative -10000))
(defcmd tts/seek-forward "Seek TTS playback forward 10 seconds" [] (seek-relative 10000))

(defn- set-tts-speed [factor]
  (def clamped (max 0.5 (min 3.0 factor)))
  (put tts/state :speed clamped)
  (put tts/state :user-speed clamped)
  (audio/speed/set clamped)
  (sync-audio-bar-frames)
  (ui/refresh-chrome)
  clamped)

(defcmd tts/speed-up "Increase TTS playback speed (+0.25x)" []
  (set-tts-speed (+ (or (tts/state :speed) (get-opt :tts-default-speed) 1.0) 0.25)))

(defcmd tts/speed-down "Decrease TTS playback speed (-0.25x)" []
  (set-tts-speed (- (or (tts/state :speed) (get-opt :tts-default-speed) 1.0) 0.25)))

(defn tts/cycle-speed []
  (def cycle (or (get-opt :tts-speed-cycle) tts/speed-cycle))
  (when (> (length cycle) 0)
    (def cur (or (tts/state :speed) 1.0))
    (var idx nil)
    (for i 0 (length cycle)
      (when (< (math/abs (- (cycle i) cur)) 0.03)
        (set idx i)
        (break)))
    (set-tts-speed (if idx (cycle (mod (+ idx 1) (length cycle))) (cycle 0)))))

(defcmd tts/prev-chapter "Jump to previous baked chapter and play" []
  (when-let [dh (tts/state :doc-hash)]
    (def bid (tts/state :buf-id))
    (def cur-idx (or (tts/state :chapter-idx) 0))
    (if (> (or (audio/playback/position) 0) 3000)
      (do
        (audio/seek 0)
        (put tts/state :last-seq -1)
        (tts/sync-highlight true))
      (if-let [prev (find-prev-baked-chapter dh cur-idx)]
        (do
          (when (and bid (find |(= $ bid) (buf/lifecycle/list)) (number? (prev :start_page)))
            (doc/navigation/goto bid (math/round (prev :start_page)) 0.0))
          (tts/start-chapter-fn bid dh prev 0 true))
        (do
          (audio/seek 0)
          (put tts/state :last-seq -1)
          (tts/sync-highlight true))))))

(defcmd tts/toggle-bar "Toggle mini TTS player bar visibility" []
  (def currently-open (and (true? (tts/state :bar-visible))
                           (not (true? (tts/state :bar-user-hidden)))))
  (if currently-open
    (do
      (put tts/state :bar-user-hidden true)
      (put tts/state :bar-visible false))
    (do
      (put tts/state :bar-user-hidden false)
      (put tts/state :bar-visible true)))
  (sync-audio-bar-frames))

# ---------- Baker CLI Invocation ----------

(defn- tts/bake-progress-colors [active?]
  (def pal (theme/palette))
  (each fid (frame/window/list)
    (ui/progress/colors-set fid (pal :base02)
                            (if active? (pal :base0D) (pal :base0B))
                            (pal :base07))))

(defn- bake-single-chapter [buf-id dh chap &opt on-complete]
  (def cidx (chap :idx))
  (def sp (chap :start-page))
  (def ep (chap :end-page))
  (def all-words @[])
  (for p sp (+ ep 1)
    (each w (doc/stext/words buf-id p)
      (array/push all-words w)))
  (if (empty? all-words)
    (do
      (ui/notification/send :warn (string "No extractable text in " (chap :title)) {:timeout-ms 1800})
      (when on-complete (on-complete false "empty chapter")))
    (do
      (def out-dir (string (tts/audio-dir) "/" dh))
      (mkdir-p out-dir)
      (def manifest-path (string out-dir "/ch_" cidx ".manifest.json"))
      (def book-title
        (if-let [bid (cur-buf)]
          (string (or (get (or (doc/state/info bid) @{}) :title) ""))
          ""))
      (def manifest
        @{:doc_hash dh
          :chapter_idx cidx
          :book_title book-title
          :chapter_title (string (or (chap :title) ""))
          :words all-words
          :cast (tts/load-cast dh)
          :config @{:engine (string (or (get-opt :tts-engine) :pocket))
                    :model (or (get-opt :tts-model) "")
                    :attribution_mode (string (or (get-opt :tts-attribution-mode) :llm))
                    :llm_endpoint (or (get-opt :tts-llm-endpoint) "http://127.0.0.1:52625/v1")
                    :llm_model (or (get-opt :tts-llm-model) "")
                    :narrator_voice (or (get-opt :tts-narrator-voice) "alba")
                    :pause_dialogue_ms (math/round (or (get-opt :tts-pause-dialogue-ms) 180))
                    :pause_paragraph_ms (math/round (or (get-opt :tts-pause-paragraph-ms) 350))
                    :quote_pairs (or (get-opt :dialogue-quote-pairs) tts/default-quote-pairs)
                    :strict_llm (true? (get-opt :tts-strict-llm false))
                    :reuse_spans (true? (get-opt :tts-reuse-spans false))
                    :use_span_cache (true? (get-opt :tts-span-cache true))
                    :dry_run (true? (get-opt :tts-dry-run false))}})
      (spit manifest-path (json/value/encode manifest))
      (def cmd-argv (tts/parse-cmd (or (get-opt :tts-baker-cmd)
                                       "verso-bake")))
      (def argv (array/concat @[] cmd-argv @["--manifest" manifest-path "--output-dir" out-dir]))
      (var done-emitted false)
      (var err-emitted false)
      (ui/notification/send :info (string "Baking: " (chap :title) "...") {:timeout-ms 2000})
      (tts/bake-progress-colors true)
      (def pid
        (proc/lines/spawn argv
          {:on-line (fn [line]
                      (def trimmed (string/trim line))
                      (unless (empty? trimmed)
                        (try
                          (let [ev (json/value/decode trimmed)
                                tp (get ev :type)]
                            (cond
                              (= tp "progress")
                              (let [f (min 1.0 (max 0.0 (or (get ev :fraction) 0.0)))]
                                (each fid (frame/window/list)
                                  (ui/progress/set fid f)))

                              (= tp "log")
                              (log/append (keyword (or (get ev :level) :info))
                                          (string "[TTS] " (or (get ev :msg) "")))

                              (= tp "done")
                              (let [ap (get ev :aligned_path)]
                                (tts/bake-progress-colors false)
                                (if (and (string? ap) (not (empty? ap)))
                                  (do
                                    (def ok?
                                      (try
                                        (do (tts/ingest-aligned dh cidx (chap :title) sp ep ap) true)
                                        ([err _fib]
                                         (set err-emitted true)
                                         (log/append :error (string "[TTS] Alignment import failed: " err))
                                         (ui/notification/send :error (string "TTS bake failed: " err) {:timeout-ms 4000})
                                         false)))
                                    (when ok?
                                      (set done-emitted true)
                                      (when (and (= (tts/state :doc-hash) dh)
                                                 (= (tts/state :chapter-idx) cidx))
                                        (put tts/state :cast-colors (query-cast-colors dh)))
                                      (ui/notification/send :info (string "Baked: " (chap :title)) {:timeout-ms 2200})))
                                  (do
                                    (set err-emitted true)
                                    (log/append :error "[TTS] Baker reported done without alignment data")
                                    (ui/notification/send :error "TTS bake failed: no alignment data" {:timeout-ms 4000}))))
                              (= tp "error")
                              (do
                                (set err-emitted true)
                                (tts/bake-progress-colors false)
                                (def m (or (get ev :msg) "TTS bake error"))
                                (log/append :error (string "[TTS] " m))
                                (ui/notification/send :error (string "TTS bake failed: " m) {:timeout-ms 4000}))))
                          ([err _fib]
                           (log/append :warn (string "[TTS] Unparsed baker output: " trimmed " (" err ")"))))))
           :on-done (fn [exit-code stderr-str]
                      (put tts/state :bake-proc-id nil)
                      (tts/bake-progress-colors false)
                      (ui/refresh-chrome)
                      (when (and (not= exit-code 0) (not err-emitted))
                        (def tail (let [t (string/trim (or stderr-str ""))]
                                    (if (> (length t) 220) (string/slice t (- (length t) 220)) t)))
                        (log/append :error (string "[TTS] Baker exited " exit-code ": " tail))
                        (ui/notification/send :error (string "TTS baker failed (exit " exit-code ")") {:timeout-ms 3500}))
                      (when on-complete
                        (on-complete (and (= exit-code 0) done-emitted) stderr-str)))}))
      (put tts/state :bake-proc-id pid)
      pid)))

(defcmd tts/bake-chapter "Bake current chapter audio & word alignment asynchronously" []
  (when-let [bid (cur-buf)]
    (if (not= (buf/state/type bid) :document)
      (ui/notification/send :warn "Active buffer is not a document" {:timeout-ms 1500})
      (if (tts/state :bake-proc-id)
        (ui/notification/send :warn "A TTS bake job is already running" {:timeout-ms 1800})
        (let [dh (storage/doc-hash bid)
              info (or (doc/state/info bid) @{})
              page (or (get info :page) 1)
              ranges (tts/chapter-ranges bid)
              chap (tts/find-chapter-for-page ranges page)]
          (when chap
            (bake-single-chapter bid dh chap)))))))

(defcmd tts/bake-book "Sequentially bake all unbaked chapters of current document" []
  (when-let [bid (cur-buf)]
    (if (not= (buf/state/type bid) :document)
      (ui/notification/send :warn "Active buffer is not a document" {:timeout-ms 1500})
      (if (tts/state :bake-proc-id)
        (ui/notification/send :warn "A TTS bake job is already running" {:timeout-ms 1800})
        (let [dh (storage/doc-hash bid)
              baked-rows (db/sql/query "SELECT chapter_idx FROM tts_chapters WHERE doc_hash = ?1;" @[dh])
              baked-set @{}]
          (each r baked-rows
            (put baked-set (math/round (r :chapter_idx)) true))
          (def pending (if (true? (get-opt :tts-force false))
                         (tts/chapter-ranges bid)
                         (filter |(nil? (get baked-set ($ :idx))) (tts/chapter-ranges bid))))
          (if (empty? pending)
            (ui/notification/send :info "All chapters are already baked" {:timeout-ms 1800})
            (do
              (var run-idx nil)
              (set run-idx
                (fn [i]
                  (if (>= i (length pending))
                    (ui/notification/send :info (string "Baked " (length pending) " chapters") {:timeout-ms 2200})
                    (bake-single-chapter bid dh (pending i)
                      (fn [ok _err]
                        (when ok
                          (run-idx (+ i 1))))))))
              (run-idx 0))))))))

# ---------- Cast Editor & Chapter Picker Overlays ----------

(defn- format-ms-short [ms]
  (def sec (max 0 (math/round (/ ms 1000))))
  (string/format "%02d:%02d" (math/floor (/ sec 60)) (mod sec 60)))

(defn- open-voice-assign-overlay [dh speaker cur-voice]
  (def eng (keyword (or (get-opt :tts-engine) :pocket)))
  (def pools (or (get-opt :tts-voice-pools) tts/voice-pools))
  (def pool (or (get pools eng) (get pools :pocket) @[]))
  (def items
    (map (fn [v]
           @{:id v
             :title v
             :sub (if (= v cur-voice) "current voice" "")})
         pool))
  (overlay/session/open
    {:mode :picker
     :preset :default
     :placeholder (string "Voice for " speaker)
     :items (completion/rank-items "tts-voice" "" items)
     :on-change (fn [q]
                  (def ranked (completion/rank-items "tts-voice" q items))
                  (def exact? (some |(= (string/ascii-lower ($ :title)) (string/ascii-lower (string/trim q))) ranked))
                  (when (and (not exact?) (not (empty? (string/trim q))))
                    (array/push ranked @{:id (string/trim q) :title (string/trim q) :sub "custom voice"}))
                  (overlay/items/set ranked (string (length ranked))))
     :on-select (fn [sel]
                  (def chosen (string/trim (if (string? sel) sel (or (get sel :id) (get sel :title) ""))))
                  (when (not (empty? chosen))
                    (completion/record-usage "tts-voice" chosen)
                    (db/sql/exec
                      "INSERT INTO tts_cast (doc_hash, speaker, voice_id, color_hex, locked)
                       VALUES (?1, ?2, ?3, ?4, 1)
                       ON CONFLICT(doc_hash, speaker) DO UPDATE SET voice_id = excluded.voice_id, locked = 1;"
                      @[dh speaker chosen ((theme/palette :dark) :base0B)])
                    (ui/notification/send :info (string "Locked " speaker " -> " chosen) {:timeout-ms 1800})))}))

(defn- tts/cast-prompt [prompt-text apply-fn]
  (overlay/session/open
    {:mode :picker
     :preset :compact
     :placeholder prompt-text
     :items @[]
     :on-select (fn [q]
                  (def v (string/trim (if (string? q) q "")))
                  (when (not (empty? v)) (apply-fn v)))}))

(defn- tts/cast-actions [dh c]
  (def speaker (c :speaker))
  (def actions
    @[@{:id "voice" :title "Set voice" :sub (c :voice_id)}
      @{:id "speed" :title "Set speed" :sub (string (c :speed) "x")}
      @{:id "color" :title "Set highlight color" :sub (c :color_hex)}
      @{:id "rename" :title "Rename / merge speaker"}
      @{:id "unlock" :title "Unlock voice" :sub (if (c :locked) "locked" "unlocked")}])
  (overlay/session/open
    {:mode :picker
     :preset :default
     :placeholder (string "Edit " speaker)
     :items actions
     :on-select (fn [sel]
                  (def act (if (string? sel) sel (get sel :id)))
                  (cond
                    (= act "voice")
                    (sys/timer/set 10 (fn [] (open-voice-assign-overlay dh speaker (c :voice_id))))

                    (= act "speed")
                    (tts/cast-prompt (string "Speed for " speaker) (fn [v]
                      (try
                        (when-let [n (scan-number v)]
                          (do
                            (def s (max 0.5 (min 3.0 n)))
                            (db/sql/exec "UPDATE tts_cast SET speed = ?, locked = 1 WHERE doc_hash = ? AND speaker = ?" @[s dh speaker])
                            (ui/notification/send :info (string speaker " speed: " s "x") {:timeout-ms 1600})))
                        ([_ _] (ui/notification/send :warn "Invalid speed" {:timeout-ms 1200})))))

                    (= act "color")
                    (tts/cast-prompt (string "Hex color for " speaker) (fn [v]
                      (if-let [col (valid-hex6 v nil)]
                        (do
                          (db/sql/exec "UPDATE tts_cast SET color_hex = ?, locked = 1 WHERE doc_hash = ? AND speaker = ?" @[col dh speaker])
                          (ui/notification/send :info (string speaker " color: " col) {:timeout-ms 1600}))
                        (ui/notification/send :warn "Expected #RRGGBB" {:timeout-ms 1200}))))

                    (= act "rename")
                    (tts/cast-prompt (string "Rename " speaker " to") (fn [v]
                      (try
                        (do
                          (db/sql/exec "BEGIN TRANSACTION;")
                          (try
                            (do
                              (db/sql/exec "UPDATE tts_cast SET speaker = ? WHERE doc_hash = ? AND speaker = ?" @[v dh speaker])
                              (db/sql/exec "UPDATE tts_words SET speaker = ? WHERE doc_hash = ? AND speaker = ?" @[v dh speaker])
                              (db/sql/exec "COMMIT;"))
                            ([err fib]
                             (try (db/sql/exec "ROLLBACK;") ([_ _] nil))
                             (propagate err fib)))
                          (ui/notification/send :info (string speaker " -> " v) {:timeout-ms 1600}))
                        ([_ _] (ui/notification/send :warn "Rename failed (name already exists?)" {:timeout-ms 1500}))))))

                    (= act "unlock")
                    (do
                      (db/sql/exec "UPDATE tts_cast SET locked = 0 WHERE doc_hash = ? AND speaker = ?" @[dh speaker])
                      (ui/notification/send :info (string speaker " unlocked") {:timeout-ms 1400})))}))

(defcmd tts/cast-editor "Inspect and edit character voice assignments (SPC a c)" []
  (when-let [bid (cur-buf)]
    (if (not= (buf/state/type bid) :document)
      (ui/notification/send :info "Open a document first" {:timeout-ms 1400})
      (let [dh (storage/doc-hash bid)
            cast (tts/load-cast dh)]
        (if (empty? cast)
          (ui/notification/send :info "No cast entries yet (bake a chapter first)" {:timeout-ms 2000})
          (let [items (map (fn [c]
                             @{:id (c :speaker)
                               :title (c :speaker)
                               :sub (string (c :voice_id) " · " (c :speed) "x" (if (c :locked) " [locked]" ""))
                               :cast c})
                           cast)]
            (overlay/session/open
              {:mode :picker
               :preset :default
               :items (completion/rank-items "tts-cast" "" items)
               :on-change (fn [q]
                            (def r (completion/rank-items "tts-cast" q items))
                            (overlay/items/set r (string (length r) " / " (length items))))
               :on-select (fn [sel]
                            (when-let [c (get sel :cast)]
                              (completion/record-usage "tts-cast" (c :speaker))
                              (sys/timer/set 10 (fn [] (tts/cast-actions dh c)))))})))))))

(defcmd tts/chapter-picker "Jump to and play a baked chapter (SPC a j)" []
  (when-let [bid (cur-buf)]
    (if (not= (buf/state/type bid) :document)
      (ui/notification/send :info "Open a document first" {:timeout-ms 1400})
      (let [dh (storage/doc-hash bid)
            rows (db/sql/query
                   "SELECT doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine
                    FROM tts_chapters WHERE doc_hash = ?1 ORDER BY chapter_idx ASC;"
                   @[dh])]
        (if (empty? rows)
          (ui/notification/send :info "No baked chapters found for this book" {:timeout-ms 2000})
          (let [items (map (fn [r]
                             (def cidx (math/round (r :chapter_idx)))
                             @{:id (string cidx)
                               :title (or (get r :title) (string "Chapter " (+ cidx 1)))
                               :sub (string (format-ms-short (or (get r :duration_ms) 0))
                                            " · p." (math/round (or (get r :start_page) 1)))
                               :row r})
                           rows)]
            (overlay/session/open
              {:mode :picker
               :preset :default
               :items (completion/rank-items "tts-chapter" "" items)
               :on-change (fn [q]
                            (def r (completion/rank-items "tts-chapter" q items))
                            (overlay/items/set r (string (length r) " / " (length items))))
               :on-select (fn [sel]
                            (when-let [ch-row (get sel :row)]
                              (completion/record-usage "tts-chapter" (sel :id))
                              (when (number? (ch-row :start_page))
                                (doc/navigation/goto bid (math/round (ch-row :start_page)) 0.0))
                              (tts/start-chapter-fn bid dh ch-row 0 true)))})))))))

# ---------- Baker Subcommand Runners ----------

(defn- tts/doc-file-path []
  (when-let [bid (cur-buf)]
    (get (or (doc/state/info bid) @{}) :path)))

(defn- tts/baker-base-argv []
  (tts/parse-cmd (or (get-opt :tts-baker-cmd) "verso-bake")))

(defn- tts/baker-db-flags []
  (def db (string/trim (or (get-opt :tts-db-path) "")))
  (if (empty? db) @[] @["--database" db]))

(defn- tts/push-opt [argv flag key &opt fallback]
  (def raw (get-opt key))
  (def val (if (string? raw) (string/trim raw) (string (or raw ""))))
  (cond
    (not (empty? val)) (array/push argv flag val)
    fallback (array/push argv flag fallback)))

(defn- tts/baker-bake-flags []
  (def argv @[])
  (tts/push-opt argv "--engine" :tts-engine "pocket")
  (tts/push-opt argv "--model" :tts-model)
  (tts/push-opt argv "--voice" :tts-narrator-voice "alba")
  (tts/push-opt argv "--attribution" :tts-attribution-mode "llm")
  (tts/push-opt argv "--llm-endpoint" :tts-llm-endpoint "http://127.0.0.1:52625/v1")
  (tts/push-opt argv "--llm-model" :tts-llm-model)
  (tts/push-opt argv "--decision-model" :tts-decision-model)
  (when-let [ep (string/trim (or (get-opt :tts-decision-endpoint) ""))]
    (unless (empty? ep) (array/push argv "--decision-endpoint" ep)))
  (when (true? (get-opt :tts-strict-llm false)) (array/push argv "--strict-llm"))
  (array/concat argv (tts/baker-db-flags))
  argv)

(defn- tts/current-chapter-idx []
  (when-let [bid (cur-buf)]
    (def page (or (get (or (doc/state/info bid) @{}) :page) 1))
    (def chap (tts/find-chapter-for-page (tts/chapter-ranges bid) page))
    (if chap (math/round (chap :idx)) 0)))

(defn- tts/run-baker-sub [status-label args &opt on-done]
  (if (some |(empty? (string $)) args)
    (do
      (ui/notification/send :error "TTS baker: empty argument; check the baker command and options" {:timeout-ms 2500})
      nil)
    (if (tts/state :bake-proc-id)
    (ui/notification/send :warn "A TTS baker job is already running" {:timeout-ms 1800})
    (do
      (ui/notification/send :info status-label {:timeout-ms 1600})
      (def argv (array/concat (tts/baker-base-argv) args))
      (def pid
        (proc/lines/spawn argv
          {:on-line (fn [line]
                      (def trimmed (string/trim line))
                      (unless (empty? trimmed)
                        (log/append :info (string "[TTS] " trimmed))))
           :on-done (fn [exit-code stderr-str]
                      (put tts/state :bake-proc-id nil)
                      (tts/bake-progress-colors false)
                      (ui/refresh-chrome)
                      (when (not= exit-code 0)
                        (def tail (string/trim (or stderr-str "")))
                        (log/append :error (string "[TTS] Baker exited " exit-code ": " tail))
                        (ui/notification/send :error (string "TTS baker failed (exit " exit-code ")") {:timeout-ms 3500}))
                      (when on-done (on-done exit-code)))}))
      (put tts/state :bake-proc-id pid)
      pid))))

(defcmd tts/rebake "Force rebake the current chapter with the baker CLI" []
  (when-let [path (tts/doc-file-path)]
    (def argv @["rebake" path "--chapters" (string (or (tts/current-chapter-idx) 0))])
    (array/concat argv (tts/baker-bake-flags))
    (when (true? (get-opt :tts-keep-attribution false)) (array/push argv "--keep-attribution"))
    (when (true? (get-opt :tts-fresh-audio false)) (array/push argv "--fresh-audio"))
    (tts/run-baker-sub "Rebaking chapter..." argv)))

(defcmd tts/recast "Fast voice swap for baked chapters" []
  (when-let [path (tts/doc-file-path)]
    (def argv @["recast" path "--chapters" (string (or (tts/current-chapter-idx) 0))])
    (tts/push-opt argv "--engine" :tts-engine "pocket")
    (tts/push-opt argv "--model" :tts-model)
    (tts/push-opt argv "--voice" :tts-narrator-voice "alba")
    (array/concat argv (tts/baker-db-flags))
    (tts/run-baker-sub "Recasting voices..." argv)))

(defcmd tts/inspect "Show attributed spans for the current chapter in *Log*" []
  (when-let [path (tts/doc-file-path)]
    (tts/run-baker-sub "Inspecting spans..."
      @["inspect" path "--chapter" (string (or (tts/current-chapter-idx) 0)) "--limit" "40"])))

(defcmd tts/export "Export baked audio for the current chapter" []
  (when-let [path (tts/doc-file-path)]
    (overlay/session/open
      {:mode :picker
       :preset :compact
       :placeholder "Export directory"
       :items @[]
       :on-select (fn [q]
                    (def dest (expand-home (string/trim (if (string? q) q ""))))
                    (unless (empty? dest)
                      (def argv @["export" path dest "--chapters" (string (or (tts/current-chapter-idx) 0))])
                      (array/concat argv (tts/baker-db-flags))
                      (tts/run-baker-sub "Exporting chapter..." argv)))})))

(defcmd tts/voices "Preview a TTS voice" []
  (def pools (or (get-opt :tts-voice-pools) tts/voice-pools))
  (def pool (or (get pools (keyword (or (get-opt :tts-engine) :pocket))) (get pools :pocket) @[]))
  (def items (map |@{:id $ :title $} pool))
  (overlay/session/open
    {:mode :picker
     :preset :default
     :placeholder "Voice to preview"
     :items (completion/rank-items "tts-voice" "" items)
     :on-select (fn [sel]
                  (def vid (string/trim (if (string? sel) sel (or (get sel :id) ""))))
                  (when (not (empty? vid))
                    (def argv @["voices" "--preview-voice" vid])
                    (tts/push-opt argv "--engine" :tts-engine "pocket")
                    (tts/push-opt argv "--model" :tts-model)
                    (tts/run-baker-sub (string "Previewing voice " vid "...") argv)))}))

(defcmd tts/status "Show baked chapter status in *Log*" []
  (when-let [path (tts/doc-file-path)]
    (def argv @["status" path])
    (array/concat argv (tts/baker-db-flags))
    (tts/run-baker-sub "Reading TTS status..." argv)))

(defcmd tts/library "List all baked books in *Log*" []
  (def argv @["library"])
  (array/concat argv (tts/baker-db-flags))
  (tts/run-baker-sub "Listing TTS library..." argv))

(defcmd tts/doctor "Check FastFlowLM and baker configuration" []
  (def argv @["doctor"])
  (tts/push-opt argv "--llm-endpoint" :tts-llm-endpoint "http://127.0.0.1:52625/v1")
  (tts/push-opt argv "--llm-model" :tts-llm-model)
  (array/concat argv (tts/baker-db-flags))
  (tts/run-baker-sub "Running TTS doctor..." argv))

(defcmd tts/clear "Delete baked audio for the current book" []
  (when-let [path (tts/doc-file-path)]
    (overlay/session/open
      {:mode :picker
       :preset :compact
       :placeholder "Delete baked audio for this book? (yes / no)"
       :items @[@{:id "yes" :title "Yes, delete baked audio"}
                @{:id "no" :title "Cancel"}]
       :on-select (fn [sel]
                    (when (= "yes" (if (string? sel) sel (get sel :id)))
                      (def argv @["clear" path])
                      (array/concat argv (tts/baker-db-flags))
                      (tts/run-baker-sub "Clearing baked audio..." argv)))})))

# ---------- Frame Bar Actions, Modeline & Lifecycle Hooks ----------

(defn- handle-bar-action [act val]
  (cond
    (= act :play-pause) (tts/toggle-play)
    (= act :stop) (tts/stop)
    (= act :skip-back) (tts/seek-back)
    (= act :skip-fwd) (tts/seek-forward)
    (= act :prev-chapter) (tts/prev-chapter)
    (= act :cycle-speed) (tts/cycle-speed)
    (= act :seek-ms)
    (when (and (number? val) (not= (tts/state :status) :stopped))
      (audio/seek val)
      (put tts/state :last-seq -1)
      (tts/sync-highlight true))))

(defn- attach-frame-audio-bar [fid]
  (ui/audio-bar/on-action fid handle-bar-action)
  (sync-audio-bar-frames))

(hook/add :on-frame-new :tts-audio-bar-bind
  (fn [fid] (attach-frame-audio-bar fid))
  {:priority 40})

(each fid (frame/window/list)
  (attach-frame-audio-bar fid))

(hook/add :on-zen-toggle :tts-zen-bar
  (fn [fid entering?]
    (if entering?
      (do
        (put (tts/state :zen-saved-bar) fid (tts/state :bar-visible))
        (ui/audio-bar/set fid {:visible false}))
      (let [was-vis (get (tts/state :zen-saved-bar) fid)]
        (put (tts/state :zen-saved-bar) fid nil)
        (when (and was-vis
                   (not= (tts/state :status) :stopped)
                   (not (true? (tts/state :bar-user-hidden))))
          (sync-audio-bar-frames)))))
  {:priority 60})

(hook/add :filter-modeline :tts-modeline-segment
  (fn [segs _fid]
    (def st (tts/state :status))
    (if (or (= st :playing) (= st :paused))
      (let [pal (theme/palette)
            sp (or (tts/state :speed) 1.0)
            sp-str (if (< (math/abs (- (* sp 10) (math/round (* sp 10)))) 0.05)
                     (string/format "%.1fx" sp)
                     (string/format "%.2fx" sp))
            spk (or (tts/state :speaker) "")
            raw-seg (if (empty? spk)
                      (string "TTS " sp-str)
                      (string "TTS " sp-str " · " spk))
            sep (string "<span foreground=\"" (pal :base03) "\"> · </span>")
            cur-right (or (get segs :right) "")]
        (if (true? (get segs :markup true))
          (let [scol (valid-hex6 (tts/state :speaker-color) (pal :base0B))
                mk (string "<span foreground=\"" (pango-escape scol) "\">" (pango-escape raw-seg) "</span>")]
            (put segs :right (if (empty? cur-right) mk (string mk sep cur-right))))
          (put segs :right (if (empty? cur-right) raw-seg (string raw-seg " · " cur-right))))
        segs)
      segs))
  {:priority 50})

(hook/add :on-daemon-quit :tts-cleanup
  (fn []
    (cancel-tick-timer)
    (audio/playback/stop)
    (when-let [pid (tts/state :bake-proc-id)]
      (proc/process/kill pid)
      (put tts/state :bake-proc-id nil)))
  {:priority 20})
