# runtime/analytics.janet — KOReader Dwell Analytics & Base16 *Analytics* Canvas

(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")
(import storage :prefix "")

(var analytics/buf-id nil)
(var analytics/active-session nil)

(defn analytics/init-schema []
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS page_events (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       doc_hash TEXT NOT NULL,
       page INTEGER NOT NULL,
       ts_start INTEGER NOT NULL,
       duration_sec INTEGER NOT NULL,
       day_key TEXT NOT NULL
     );")
  (db/sql/exec "CREATE INDEX IF NOT EXISTS idx_pe_day ON page_events(day_key);")
  (db/sql/exec "CREATE INDEX IF NOT EXISTS idx_pe_doc ON page_events(doc_hash);")
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS book_stats (
       doc_hash TEXT PRIMARY KEY,
       title TEXT DEFAULT '',
       total_pages INTEGER DEFAULT 0,
       total_sec INTEGER DEFAULT 0,
       filtered_pages INTEGER DEFAULT 0,
       last_page INTEGER DEFAULT 1,
       last_read_ts INTEGER DEFAULT 0
     );"))

(defn analytics/day-key [&opt unix-ts]
  (def d (os/date (or unix-ts (os/time)) true))
  (string/format "%04d-%02d-%02d"
                 (get d :year 1970)
                 (+ 1 (get d :month 0))
                 (+ 1 (get d :month-day 0))))

(defn analytics/filter-dwell
  "KOReader dwell filter: ignore <min dwell skim/flip noise; cap >max dwell idle time."
  [raw-sec]
  (def dmin (max 1 (or (get-opt :analytics-min-dwell-sec) 5)))
  (def dmax (max dmin (or (get-opt :analytics-max-dwell-sec) 120)))
  (when (and (number? raw-sec) (>= raw-sec dmin))
    (math/round (min dmax raw-sec))))

(defn analytics/record-dwell
  "Record a page dwell event if >=min dwell (capped at max dwell)."
  [doc-hash page raw-sec &opt title total-pages ts-start]
  (def dur (analytics/filter-dwell raw-sec))
  (when (and dur doc-hash (not (empty? doc-hash)))
    (def ts (or ts-start (- (os/time) dur)))
    (def day (analytics/day-key ts))
    (db/sql/exec
      "INSERT INTO page_events(doc_hash, page, ts_start, duration_sec, day_key)
       VALUES(?1, ?2, ?3, ?4, ?5);"
      @[doc-hash (or page 1) ts dur day])
    (db/sql/exec
      "INSERT INTO book_stats(doc_hash, title, total_pages, total_sec, filtered_pages, last_page, last_read_ts)
       VALUES(?1, ?2, ?3, ?4, 1, ?5, ?6)
       ON CONFLICT(doc_hash) DO UPDATE SET
         title=CASE WHEN excluded.title != '' THEN excluded.title ELSE book_stats.title END,
         total_pages=CASE WHEN excluded.total_pages > 0 THEN excluded.total_pages ELSE book_stats.total_pages END,
         total_sec=book_stats.total_sec + excluded.total_sec,
         filtered_pages=book_stats.filtered_pages + 1,
         last_page=excluded.last_page,
         last_read_ts=excluded.last_read_ts;"
      @[doc-hash (or title "") (or total-pages 0) dur (or page 1) (+ ts dur)]))
  dur)

(defn analytics/avg-sec-per-page [doc-hash]
  (def fallback (/ 60.0 (max 0.1 (or (get-opt :default-pages-per-min) 1.0))))
  (if (and doc-hash (not (empty? doc-hash)))
    (let [rows (db/sql/query
                 "SELECT total_sec, filtered_pages FROM book_stats WHERE doc_hash = ?1;"
                 @[doc-hash])]
      (if (and (> (length rows) 0) (> (get (rows 0) :filtered_pages 0) 0))
        (/ (get (rows 0) :total_sec 0) (max 1 (get (rows 0) :filtered_pages 0)))
        fallback))
    fallback))

(defn analytics/global-sec-per-page []
  (def rows (db/sql/query "SELECT COALESCE(SUM(total_sec), 0) AS s, COALESCE(SUM(filtered_pages), 0) AS p FROM book_stats;"))
  (def r (if (> (length rows) 0) (rows 0) @{}))
  (def total-sec (get r :s 0))
  (def pages (get r :p 0))
  (if (> pages 0)
    (/ total-sec pages)
    (/ 60.0 (max 0.1 (or (get-opt :default-pages-per-min) 1.0)))))

(defn analytics/format-eta [total-sec]
  (cond
    (<= total-sec 0) ""
    (< total-sec 60) "<1m"
    (< total-sec 3600) (string/format "%dm" (math/round (/ total-sec 60)))
    true (let [hrs (math/floor (/ total-sec 3600))
               mins (math/round (/ (mod total-sec 3600) 60))]
           (string/format "%dh %02dm" hrs mins))))

(defn analytics/book-eta [doc-hash cur-page total-pages]
  (if (or (nil? total-pages) (<= total-pages 0) (<= total-pages cur-page))
    ""
    (let [rem-pages (- total-pages cur-page)
          spp
          (if (and doc-hash (not (empty? doc-hash)))
            (let [rows (db/sql/query
                          "SELECT total_sec, filtered_pages FROM book_stats WHERE doc_hash = ?1;"
                          @[doc-hash])]
              (if (and (> (length rows) 0) (>= (get (rows 0) :filtered_pages 0) 3))
                (/ (get (rows 0) :total_sec 0) (get (rows 0) :filtered_pages 1))
                (analytics/global-sec-per-page)))
            (analytics/global-sec-per-page))]
      (analytics/format-eta (* rem-pages spp)))))

(defn analytics/flush-active []
  (when-let [s analytics/active-session]
    (def now (os/time))
    (def raw (- now (s :ts-start)))
    (analytics/record-dwell (s :doc-hash) (s :page) raw (s :title) (s :total-pages) (s :ts-start))
    (put s :ts-start now)))

(defn- start-tracking [buf-id &opt explicit-page]
  (when-let [info (doc/state/info buf-id)
             h (storage/doc-hash buf-id)]
    (unless (info :needs-password)
      (set analytics/active-session
           @{:buf-id buf-id
             :doc-hash h
             :page (or explicit-page (info :page))
             :title (or (info :title) (info :path))
             :total-pages (info :pages)
             :ts-start (os/time)}))))

(defn- streak-days []
  (def rows (db/sql/query "SELECT DISTINCT day_key FROM page_events ORDER BY day_key DESC;"))
  (if (empty? rows)
    0
    (do
      (var streak 0)
      (var check-ts (os/time))
      (def today (analytics/day-key check-ts))
      (def yest (analytics/day-key (- check-ts 86400)))
      (def day-set @{})
      (each r rows (put day-set (r :day_key) true))
      (var cur-ts (cond (get day-set today) check-ts (get day-set yest) (- check-ts 86400) nil))
      (when cur-ts
        (while (get day-set (analytics/day-key cur-ts))
          (+= streak 1)
          (-= cur-ts 86400)))
      streak)))

(defn analytics/draw [&opt bid]
  (def target (or bid analytics/buf-id))
  (when (and target (= (buf/state/type target) :canvas))
    (def pal (theme/palette))
    (def sans (or (get-opt :ui-font-sans) "Inter, IBM Plex Sans, sans-serif"))
    (def mono (or (get-opt :ui-font-mono) "Helix Mono, IBM Plex Mono, monospace"))
    (def sz (canvas/view/size target))
    (def cw (max 760 (get sz :w 980)))
    (def pad 30)
    (def ops @[[:clear (pal :base00)]])

    (def tot-row (let [r (db/sql/query "SELECT COALESCE(SUM(total_sec), 0) AS s, COALESCE(SUM(filtered_pages), 0) AS p, COUNT(*) AS b FROM book_stats;")]
                   (if (> (length r) 0) (r 0) @{:s 0 :p 0 :b 0})))
    (def tot-sec (get tot-row :s 0))
    (def tot-hrs (string/format "%.1fh" (/ tot-sec 3600.0)))
    (def tot-pages (string (math/round (get tot-row :p 0))))
    (def tot-books (string (math/round (get tot-row :b 0))))
    (def cur-streak (string (streak-days) "d"))

    (array/push ops [:text pad 22 "ANALYTICS" {:color (pal :base06) :size 15 :font sans :bold true}])
    (def card-w (/ (- cw (* 2 pad) (* 3 12)) 4))
    (def card-y 52)
    (def card-h 68)
    (def kpis @[ ["TOTAL TIME" tot-hrs (pal :base06)]
                 ["BOOKS TRACKED" tot-books (pal :base06)]
                 ["PAGES LOGGED" tot-pages (pal :base06)]
                 ["DAY STREAK" cur-streak (pal :base07)] ])
    (for i 0 4
      (def x (+ pad (* i (+ card-w 12))))
      (def [lbl val col] (kpis i))
      (array/push ops [:rect x card-y card-w card-h (pal :base01)])
      (array/push ops [:border x card-y card-w card-h 1 (pal :base02)])
      (array/push ops [:text (+ x 14) (+ card-y 12) lbl {:color (pal :base04) :size 11 :font mono}])
      (array/push ops [:text (+ x 14) (+ card-y 34) val {:color col :size 19 :font mono :bold true}]))

    (def day-rows (db/sql/query "SELECT day_key, SUM(duration_sec) AS sec FROM page_events GROUP BY day_key;"))
    (def day-map @{})
    (each r day-rows (put day-map (r :day_key) (r :sec)))

    (def cal-y (+ card-y card-h 24))
    (array/push ops [:text pad cal-y "DAILY ACTIVITY (18 WEEKS)" {:color (pal :base04) :size 11.5 :font mono :bold true}])
    (def weeks 18)
    (def cell 14)
    (def gap 4)
    (def cal-top (+ cal-y 24))
    (def now (os/time))
    (def dnow (os/date now true))
    (def wday-today (get dnow :week-day 0))
    (def start-ts (- now (* (+ (* (- weeks 1) 7) wday-today) 86400)))
    (for w 0 weeks
      (for wd 0 7
        (def ts (+ start-ts (* (+ (* w 7) wd) 86400)))
        (def sec (get day-map (analytics/day-key ts) 0))
        (def col
          (cond
            (<= sec 0) (pal :base01)
            (< sec 600) "#134747"
            (< sec 1800) "#0a7272"
            (< sec 3600) (pal :base07)
            true (pal :base08)))
        (def cx (+ pad (* w (+ cell gap))))
        (def cy (+ cal-top (* wd (+ cell gap))))
        (array/push ops [:rect cx cy cell cell col])
        (array/push ops [:border cx cy cell cell 1 (pal :base02)])))

    (def tod-x (+ pad (* weeks (+ cell gap)) 40))
    (def tod-inline (< (+ tod-x (* 24 14)) (- cw pad)))
    (def tx (if tod-inline tod-x pad))
    (def ty (if tod-inline cal-y (+ cal-top (* 7 (+ cell gap)) 28)))
    (array/push ops [:text tx ty "TIME OF DAY (WEEKDAY x HOUR)" {:color (pal :base04) :size 11.5 :font mono :bold true}])
    (def all-events (db/sql/query "SELECT ts_start, duration_sec FROM page_events ORDER BY id DESC LIMIT 4000;"))
    (def grid @{})
    (each ev all-events
      (def d (os/date (ev :ts_start) true))
      (def k (+ (* (get d :week-day 0) 24) (get d :hours 0)))
      (put grid k (+ (get grid k 0) (ev :duration_sec))))
    (def tcell 12)
    (def tgap 3)
    (for wd 0 7
      (for hr 0 24
        (def sec (get grid (+ (* wd 24) hr) 0))
        (def col
          (cond
            (<= sec 0) (pal :base01)
            (< sec 300) "#254466"
            (< sec 900) "#3e78b2"
            (< sec 1800) (pal :base0B)
            true (pal :base0F)))
        (array/push ops [:rect (+ tx (* hr (+ tcell tgap))) (+ ty 24 (* wd (+ tcell tgap))) tcell tcell col])))

    (def chart-y (+ (if tod-inline cal-top (+ ty 24)) (* 7 (+ cell gap)) 38))
    (def col-w (/ (- cw (* 2 pad) 24) 2))
    (array/push ops [:text pad chart-y "WEEKLY HOURS (8 WEEKS)" {:color (pal :base04) :size 11.5 :font mono :bold true}])
    (array/push ops [:rect pad (+ chart-y 22) col-w 160 (pal :base01)])
    (array/push ops [:border pad (+ chart-y 22) col-w 160 1 (pal :base02)])
    (def wk-bins (array/new-filled 8 0))
    (each ev all-events
      (def age-wk (math/floor (/ (max 0 (- now (ev :ts_start))) (* 7 86400))))
      (when (< age-wk 8)
        (def bin (- 7 age-wk))
        (put wk-bins bin (+ (wk-bins bin) (ev :duration_sec)))))
    (var wk-max 1)
    (each s wk-bins (when (> s wk-max) (set wk-max s)))
    (def bw (/ (- col-w 32) 8))
    (for i 0 8
      (def frac (/ (wk-bins i) wk-max))
      (def bh (max 3 (* frac 114)))
      (def bx (+ pad 16 (* i bw) 4))
      (def by (+ chart-y 22 140 (- bh)))
      (array/push ops [:rect bx by (max 8 (- bw 8)) bh (pal :base0B)]))

    (def hx (+ pad col-w 24))
    (array/push ops [:text hx chart-y "DWELL TIME (SEC/PAGE)" {:color (pal :base04) :size 11.5 :font mono :bold true}])
    (array/push ops [:rect hx (+ chart-y 22) col-w 160 (pal :base01)])
    (array/push ops [:border hx (+ chart-y 22) col-w 160 1 (pal :base02)])
    (def dbins (array/new-filled 5 0))
    (each ev all-events
      (def ds (ev :duration_sec))
      (def bi (cond (< ds 15) 0 (< ds 30) 1 (< ds 60) 2 (< ds 90) 3 4))
      (put dbins bi (+ (dbins bi) 1)))
    (var dmax 1)
    (each c dbins (when (> c dmax) (set dmax c)))
    (def dlabels ["5-15" "15-30" "30-60" "60-90" "90-120"])
    (def dbw (/ (- col-w 32) 5))
    (for i 0 5
      (def frac (/ (dbins i) dmax))
      (def bh (max 3 (* frac 98)))
      (def bx (+ hx 16 (* i dbw) 6))
      (def by (+ chart-y 22 122 (- bh)))
      (array/push ops [:rect bx by (max 10 (- dbw 12)) bh (pal :base07)])
      (array/push ops [:text bx (+ chart-y 150) (dlabels i) {:color (pal :base04) :size 11 :font mono}]))

    (canvas/render/draw target ops)))

(defn analytics/buffer-id []
  (unless (and analytics/buf-id (find |(= $ analytics/buf-id) (buf/lifecycle/list)))
    (set analytics/buf-id (buf/lifecycle/create :canvas {:title "*Analytics*" :internal true})))
  analytics/buf-id)

(defcmd analytics/open "Open Base16 *Analytics* reading dashboard" []
  (analytics/flush-active)
  (def bid (analytics/buffer-id))
  (when-let [fid (frame/window/current)
             pid (frame/focus/pane fid)]
    (pane/buffer/set pid bid))
  (analytics/draw bid)
  bid)

(hook/add :on-page-turn :analytics-turn
  (fn [buf-id page]
    (analytics/flush-active)
    (start-tracking buf-id page))
  {:priority 70})

(hook/add :on-buf-switch :analytics-switch
  (fn [buf-id]
    (analytics/flush-active)
    (if (= (buf/state/type buf-id) :document)
      (start-tracking buf-id)
      (set analytics/active-session nil))
    (when (= buf-id analytics/buf-id)
      (analytics/draw analytics/buf-id)))
  {:priority 70})

(hook/add :on-canvas-resize :analytics-resize
  (fn [buf-id _w _h]
    (when (= buf-id analytics/buf-id)
      (analytics/draw analytics/buf-id)))
  {:priority 70})

(hook/add :on-theme-change :analytics-theme
  (fn [_t] (analytics/draw))
  {:priority 70})

(hook/add :on-doc-close :analytics-close
  (fn [buf-id _path]
    (when (and analytics/active-session (= (analytics/active-session :buf-id) buf-id))
      (analytics/flush-active)
      (set analytics/active-session nil)))
  {:priority 70})
