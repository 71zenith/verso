# runtime/storage.janet — SQLite WAL Persistence, Bookmarks, Quickmarks & Debounced Auto-Reload

(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")

(def storage/doc-hashes @{})
(def storage/file-watches @{})
(def storage/reload-timers @{})

(defn- safe-exec [sql &opt params]
  (try
    (if params
      (db/sql/exec sql params)
      (db/sql/exec sql))
    ([_ _] nil)))

(defn storage/init-schema []
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS documents (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       hash TEXT UNIQUE NOT NULL,
       path TEXT NOT NULL,
       title TEXT,
       updated_at INTEGER NOT NULL
     );")
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS sessions (
       doc_hash TEXT PRIMARY KEY,
       page INTEGER NOT NULL DEFAULT 1,
       y_offset REAL NOT NULL DEFAULT 0.0,
       zoom REAL NOT NULL DEFAULT 1.0,
       scroll_mode TEXT NOT NULL DEFAULT 'continuous',
       recolor TEXT NOT NULL DEFAULT 'none',
       updated_at INTEGER NOT NULL
     );")
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS bookmarks (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       doc_hash TEXT NOT NULL,
       page INTEGER NOT NULL,
       title TEXT NOT NULL,
       note TEXT DEFAULT '',
       created_at INTEGER NOT NULL
     );")
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS quickmarks (
       doc_hash TEXT NOT NULL,
       mark TEXT NOT NULL,
       page INTEGER NOT NULL,
       y_offset REAL NOT NULL DEFAULT 0.0,
       PRIMARY KEY (doc_hash, mark)
     );")
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS clipboard_ring (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       doc_hash TEXT,
       page INTEGER,
       text TEXT NOT NULL,
       created_at INTEGER NOT NULL
     );")
  # Migrate clipboard history from the legacy table.
  (safe-exec "INSERT INTO clipboard_ring(doc_hash, page, text, created_at)
              SELECT doc_hash, page, text, created_at FROM yank_history
              WHERE NOT EXISTS (SELECT 1 FROM clipboard_ring);")
  (db/sql/exec
    "CREATE TABLE IF NOT EXISTS library_books (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       path TEXT UNIQUE NOT NULL,
       title TEXT NOT NULL,
       author TEXT DEFAULT '',
       series TEXT DEFAULT '',
       tags TEXT DEFAULT '',
       thumb_path TEXT DEFAULT '',
       total_pages INTEGER DEFAULT 0,
       added_at INTEGER DEFAULT 0
     );")
  (safe-exec "ALTER TABLE library_books ADD COLUMN series TEXT DEFAULT '';")
  (safe-exec "ALTER TABLE library_books ADD COLUMN total_pages INTEGER DEFAULT 0;")
  (safe-exec "ALTER TABLE library_books ADD COLUMN added_at INTEGER DEFAULT 0;")
  (db/sql/exec
    "CREATE VIRTUAL TABLE IF NOT EXISTS library_fts USING fts5(title, author, tags, path);"))

(defn storage/doc-hash [buf-id]
  (or (get storage/doc-hashes buf-id)
      (when-let [info (doc/state/info buf-id)
                 path (info :path)]
        (def h (crypto/hash/xxhash path))
        (put storage/doc-hashes buf-id h)
        h)))

(defn storage/upsert-library-book [path title &opt author series tags thumb-path total-pages]
  (when (and path (not (empty? path)))
    (def now (os/time))
    (db/sql/exec
      "INSERT INTO library_books(path, title, author, series, tags, thumb_path, total_pages, added_at)
       VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
       ON CONFLICT(path) DO UPDATE SET
         title=CASE WHEN excluded.title != '' THEN excluded.title ELSE library_books.title END,
         author=CASE WHEN excluded.author != '' THEN excluded.author ELSE library_books.author END,
         series=CASE WHEN excluded.series != '' THEN excluded.series ELSE library_books.series END,
         tags=CASE WHEN excluded.tags != '' THEN excluded.tags ELSE library_books.tags END,
         thumb_path=CASE WHEN excluded.thumb_path != '' THEN excluded.thumb_path ELSE library_books.thumb_path END,
         total_pages=CASE WHEN excluded.total_pages > 0 THEN excluded.total_pages ELSE library_books.total_pages END;"
      @[path (or title path) (or author "") (or series "") (or tags "") (or thumb-path "") (or total-pages 0) now])
    (db/sql/exec "DELETE FROM library_fts WHERE path = ?1;" @[path])
    (db/sql/exec
      "INSERT INTO library_fts(title, author, tags, path) VALUES(?1, ?2, ?3, ?4);"
      @[(or title path) (or author "") (or tags "") path])))

(defn storage/save-session [buf-id]
  (when-let [info (doc/state/info buf-id)
             h (storage/doc-hash buf-id)]
    (unless (info :needs-password)
      (def now (os/time))
      (db/sql/exec
        "INSERT INTO documents(hash, path, title, updated_at)
         VALUES(?1, ?2, ?3, ?4)
         ON CONFLICT(hash) DO UPDATE SET path=excluded.path, title=excluded.title, updated_at=excluded.updated_at;"
        @[h (info :path) (or (info :title) (info :path)) now])
      (db/sql/exec
        "INSERT INTO sessions(doc_hash, page, y_offset, zoom, scroll_mode, recolor, updated_at)
         VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)
         ON CONFLICT(doc_hash) DO UPDATE SET
           page=excluded.page, y_offset=excluded.y_offset, zoom=excluded.zoom,
           scroll_mode=excluded.scroll_mode, recolor=excluded.recolor, updated_at=excluded.updated_at;"
        @[h (info :page) (info :y-offset) (info :zoom)
          "continuous" (string (info :recolor)) now])
      (storage/upsert-library-book (info :path) (or (info :title) (info :path)) "" "" "" "" (info :pages)))))

(defn storage/restore-session [buf-id]
  (if-let [h (storage/doc-hash buf-id)]
    (let [rows (db/sql/query
                 "SELECT page, y_offset, zoom, scroll_mode, recolor FROM sessions WHERE doc_hash = ?1;"
                 @[h])]
      (if (> (length rows) 0)
        (let [r (rows 0)]
          (when-let [z (r :zoom)] (doc/zoom/set buf-id z))
          (when-let [rc (r :recolor)]
            (let [k (keyword rc)
                  info (doc/state/info buf-id)]
              (when (or (nil? info) (not= (info :kind) :comic) (not (get-opt :comic-disable-recolor true)))
                (doc/recolor/set buf-id k))))
          (when-let [p (r :page)]
            (doc/navigation/goto buf-id p (or (r :y-offset) 0.0)))
          true)
        false))
    false))

(defn storage/list-recent-docs [&opt limit]
  (db/sql/query
    "SELECT d.hash, d.path, d.title, d.updated_at,
            COALESCE(s.page, 1) AS page,
            COALESCE(lb.total_pages, 0) AS total_pages
     FROM documents d
     LEFT JOIN sessions s ON s.doc_hash = d.hash
     LEFT JOIN library_books lb ON lb.path = d.path
     ORDER BY d.updated_at DESC
     LIMIT ?1;"
    @[(or limit 60)]))

(defn storage/add-bookmark [buf-id title &opt note]
  (when-let [info (doc/state/info buf-id)
             h (storage/doc-hash buf-id)]
    (db/sql/exec
      "INSERT INTO bookmarks(doc_hash, page, title, note, created_at) VALUES(?1, ?2, ?3, ?4, ?5);"
      @[h (info :page) title (or note "") (os/time)])
    (info :page)))

(defn storage/list-bookmarks [buf-id]
  (if-let [h (storage/doc-hash buf-id)]
    (db/sql/query "SELECT id, page, title, note FROM bookmarks WHERE doc_hash = ?1 ORDER BY page ASC, id DESC;" @[h])
    @[]))

(defn storage/list-all-bookmarks [&opt limit]
  (db/sql/query
    "SELECT b.id, b.doc_hash, b.page, b.title, b.note, d.path, COALESCE(d.title, d.path) AS doc_title
     FROM bookmarks b
     LEFT JOIN documents d ON d.hash = b.doc_hash
     ORDER BY b.created_at DESC, b.id DESC
     LIMIT ?1;"
    @[(or limit 100)]))

(defn storage/set-quickmark [buf-id mark-char]
  (when-let [info (doc/state/info buf-id)
             h (storage/doc-hash buf-id)]
    (db/sql/exec
      "INSERT INTO quickmarks(doc_hash, mark, page, y_offset) VALUES(?1, ?2, ?3, ?4)
       ON CONFLICT(doc_hash, mark) DO UPDATE SET page=excluded.page, y_offset=excluded.y_offset;"
      @[h mark-char (info :page) (info :y-offset)])))

(defn storage/get-quickmark [buf-id mark-char]
  (when-let [h (storage/doc-hash buf-id)]
    (def rows (db/sql/query "SELECT page, y_offset FROM quickmarks WHERE doc_hash = ?1 AND mark = ?2;" @[h mark-char]))
    (when (> (length rows) 0) (rows 0))))

(defn storage/ring/record [buf-id page text]
  (when (and text (not (empty? text)))
    (def h (if buf-id (or (storage/doc-hash buf-id) "") ""))
    (db/sql/exec
      "INSERT INTO clipboard_ring(doc_hash, page, text, created_at) VALUES(?1, ?2, ?3, ?4);"
      @[h (or page 0) text (os/time)])))

(defn storage/ring/list []
  (db/sql/query "SELECT id, doc_hash, page, text, created_at FROM clipboard_ring ORDER BY id DESC LIMIT 100;"))

(defn storage/reload-buffer [buf-id &opt cb]
  (when (and buf-id (find |(= $ buf-id) (buf/lifecycle/list)) (= (buf/state/type buf-id) :document))
    (doc/lifecycle/reload buf-id
      (fn [ok err]
        (if ok
          (do
            (hook/run :on-header-refresh)
            (ui/notification/send :info "Reloaded document" {:timeout-ms 1500}))
          (ui/notification/send :warn (string "Reload skipped: " (or err "invalid file")) {:timeout-ms 1800}))
        (when cb (cb ok err))))))

(defcmd doc/reload-active "Reload active document asynchronously from disk" []
  (when-let [fid (frame/window/current)
             pid (frame/focus/pane fid)
             bid (pane/buffer/get pid)]
    (if (= (buf/state/type bid) :document)
      (storage/reload-buffer bid)
      (ui/notification/send :info "Active buffer is not a document" {:timeout-ms 1200}))))

(defn- schedule-debounced-reload [buf-id]
  (when-let [old (get storage/reload-timers buf-id)]
    (sys/timer/cancel old)
    (put storage/reload-timers buf-id nil))
  (when (true? (get-opt :auto-reload true))
    (def delay-ms (max 50 (or (get-opt :auto-reload-debounce-ms) 300)))
    (put storage/reload-timers buf-id
         (sys/timer/set delay-ms
           (fn []
             (put storage/reload-timers buf-id nil)
             (storage/reload-buffer buf-id))))))

(def storage/pending-page-saves @{})

(defn- cancel-pending-page-save [buf-id]
  (when-let [tid (get storage/pending-page-saves buf-id)]
    (try (sys/timer/cancel tid) ([_ _] nil))
    (put storage/pending-page-saves buf-id nil)))

(hook/add :on-doc-open :storage-open
  (fn [buf-id path]
    (storage/doc-hash buf-id)
    (def info (doc/state/info buf-id))
    (def restored (storage/restore-session buf-id))
    (unless restored
      (def is-comic (and info (= (info :kind) :comic)))
      (def fmode (keyword (if is-comic
                            (get-opt :comic-default-fit-mode :best-fit)
                            (get-opt :default-fit-mode :best-fit))))
      (doc/view/fit buf-id fmode)
      (def sync-zoom (get (or (doc/state/info buf-id) {}) :zoom 1.0))
      (theme/apply-to-buffer buf-id)
      )
    (try
      (let [wid (fs/watch/set path
                  (fn [_p ev]
                    (when (or (= ev :changed) (= ev :created) (= ev :renamed))
                      (schedule-debounced-reload buf-id))))]
        (put storage/file-watches buf-id wid))
      ([_err _f] nil)))
  {:priority 20})

(hook/add :on-page-turn :storage-page-save
  (fn [buf-id _page]
    (cancel-pending-page-save buf-id)
    (put storage/pending-page-saves buf-id
         (sys/timer/set 300
           (fn []
             (put storage/pending-page-saves buf-id nil)
             (when (doc/state/info buf-id)
               (storage/save-session buf-id))))))
  {:priority 80})

(hook/add :on-doc-close :storage-close
  (fn [buf-id _path]
    (cancel-pending-page-save buf-id)
    (storage/save-session buf-id)
    (when-let [tid (get storage/reload-timers buf-id)]
      (sys/timer/cancel tid)
      (put storage/reload-timers buf-id nil))
    (when-let [wid (get storage/file-watches buf-id)]
      (fs/watch/cancel wid)
      (put storage/file-watches buf-id nil)))
  {:priority 80})
