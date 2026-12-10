# runtime/workspace/storage.janet — SQLite WAL Persistence, Bookmarks & Debounced Auto-Reload

(import core/hooks :prefix "")
(import core/scope :prefix "")
(import core/commands :prefix "")
(import core/config :prefix "")
(import core/util :prefix "")
(import core/history :prefix "")
(import core/schema :prefix "")

(def storage/doc-hashes @{})
(def storage/file-watches @{})
(def storage/reload-timers @{})

(defn storage/register-schema "Register DOMAIN's schema with the shared `schema_migrations` ledger."
  [domain ddl &opt migration-fn]
  (schema/register domain ddl migration-fn))

(defn- storage/migrate-legacy []
  # One-shot data migrations: legacy clipboard rows and older library columns.
  (util/safe-exec "INSERT INTO clipboard_ring(doc_hash, page, text, created_at)
              SELECT doc_hash, page, text, created_at FROM yank_history
              WHERE NOT EXISTS (SELECT 1 FROM clipboard_ring);")
  (util/safe-exec "ALTER TABLE library_books ADD COLUMN series TEXT DEFAULT '';")
  (util/safe-exec "ALTER TABLE library_books ADD COLUMN total_pages INTEGER DEFAULT 0;")
  (util/safe-exec "ALTER TABLE library_books ADD COLUMN added_at INTEGER DEFAULT 0;"))

(schema/register :storage
  @["CREATE TABLE IF NOT EXISTS documents (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       hash TEXT UNIQUE NOT NULL,
       path TEXT NOT NULL,
       title TEXT,
       updated_at INTEGER NOT NULL
     );"
    "CREATE TABLE IF NOT EXISTS sessions (
       doc_hash TEXT PRIMARY KEY,
       page INTEGER NOT NULL DEFAULT 1,
       y_offset REAL NOT NULL DEFAULT 0.0,
       zoom REAL NOT NULL DEFAULT 1.0,
       scroll_mode TEXT NOT NULL DEFAULT 'continuous',
       recolor TEXT NOT NULL DEFAULT 'none',
       updated_at INTEGER NOT NULL
     );"
    "CREATE TABLE IF NOT EXISTS bookmarks (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       doc_hash TEXT NOT NULL,
       page INTEGER NOT NULL,
       title TEXT NOT NULL,
       note TEXT DEFAULT '',
       created_at INTEGER NOT NULL
     );"
    "CREATE TABLE IF NOT EXISTS clipboard_ring (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       doc_hash TEXT,
       page INTEGER,
       text TEXT NOT NULL,
       created_at INTEGER NOT NULL
     );"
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
     );"
    "CREATE VIRTUAL TABLE IF NOT EXISTS library_fts USING fts5(title, author, tags, path);"]
  storage/migrate-legacy)

(defn storage/doc-hash
  "Compute and cache the canonical document hash string for open document buffer BUF-ID."
  [buf-id]
  (or (get storage/doc-hashes buf-id)
      (when-let [info (doc/state/info buf-id)
                 path (info :path)
                 h (util/doc-hash path)]
        (put storage/doc-hashes buf-id h)
        h)))

(defn storage/upsert-library-book
  "Insert or update metadata for PATH in `library_books` and refresh `library_fts` if indexed fields changed."
  [path title &opt author series tags thumb-path total-pages]
  (when (and path (not (empty? path)))
    (def now (os/time))
    (def old (db/sql/query "SELECT title, author, tags FROM library_books WHERE path = ?1;" @[path]))
    (def prev (if (empty? old) @{} (old 0)))
    (def prev-title (if (or (nil? (prev :title)) (empty? (prev :title))) path (prev :title)))
    (def prev-author (or (prev :author) ""))
    (def prev-tags (or (prev :tags) ""))
    # Empty metadata means "keep the stored value" (see the CASE clauses
    # below). Compare against those effective values so page turns, which
    # pass empty metadata, never rewrite library_fts.
    (def eff-title (if (or (nil? title) (empty? title)) prev-title title))
    (def eff-author (if (or (nil? author) (empty? author)) prev-author author))
    (def eff-tags (if (or (nil? tags) (empty? tags)) prev-tags tags))
    (def fts-changed?
      (or (empty? old)
          (not= prev-title eff-title)
          (not= prev-author eff-author)
          (not= prev-tags eff-tags)))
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
    # FTS rows are only rewritten when the indexed metadata actually changes;
    # page turns call this with empty metadata and must not delete/reinsert it.
    (when fts-changed?
      (db/sql/exec "DELETE FROM library_fts WHERE path = ?1;" @[path])
      (db/sql/exec
        "INSERT INTO library_fts(title, author, tags, path) VALUES(?1, ?2, ?3, ?4);"
        @[eff-title eff-author eff-tags path]))))

(defn storage/save-session
  "Persist page, scroll offset, zoom, recolor, and recent-document history for buffer BUF-ID."
  [buf-id]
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
        @[h (info :page) (info :y-offset) (info :zoom) "continuous" (string (info :recolor)) now])
      (history/push :recent h
                    {:hash h
                     :path (info :path)
                     :title (or (info :title) (info :path))
                     :updated_at now
                     :page (info :page)
                     :total_pages (info :pages)})
      (storage/upsert-library-book (info :path) (or (info :title) (info :path)) "" "" "" "" (info :pages)))))

(defn storage/restore-session
  "Restore saved zoom, recolor, and page position for document buffer BUF-ID; return true if restored."
  [buf-id]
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
              (when (or (nil? info) (not= (info :kind) :comic) (not (get-opt :comic/disable-recolor true)))
                (doc/recolor/set buf-id k))))
          (when-let [p (r :page)] (doc/navigation/goto buf-id p))
          true)
        false))
    false))

(defn storage/list-recent-docs
  "Return up to LIMIT most recently opened documents (default 60) from `:recent` history."
  [&opt limit]
  # Same row shape as the old documents/sessions/library_books join, now
  # served from the shared :recent history domain.
  (def rows (history/list :recent))
  (def lim (max 0 (or limit 60)))
  (def start (max 0 (- (length rows) lim)))
  (def out @[])
  (var i (dec (length rows)))
  (while (>= i start)
    (when-let [r (history/payload (rows i))]
      (array/push out
                  @{:hash (get r :hash (get (rows i) :item_key))
                    :path (get r :path "")
                    :title (get r :title "")
                    :updated_at (get r :updated_at 0)
                    :page (get r :page 1)
                    :total_pages (get r :total_pages 0)}))
    (-- i))
  out)

(defn storage/add-bookmark
  "Save a persistent bookmark with TITLE and optional NOTE at the current page of BUF-ID."
  [buf-id title &opt note]
  (when-let [info (doc/state/info buf-id)
             h (storage/doc-hash buf-id)]
    (db/sql/exec
      "INSERT INTO bookmarks(doc_hash, page, title, note, created_at) VALUES(?1, ?2, ?3, ?4, ?5);"
      @[h (info :page) title (or note "") (os/time)])
    (info :page)))

(defn storage/list-bookmarks
  "List saved bookmarks for document buffer BUF-ID ordered by page ascending."
  [buf-id]
  (if-let [h (storage/doc-hash buf-id)]
    (db/sql/query "SELECT id, page, title, note FROM bookmarks WHERE doc_hash = ?1 ORDER BY page ASC, id DESC;" @[h])
    @[]))

(defn storage/list-all-bookmarks
  "List up to LIMIT recent bookmarks across all documents joined with document path and title."
  [&opt limit]
  (db/sql/query
    "SELECT b.id, b.doc_hash, b.page, b.title, b.note, d.path, COALESCE(d.title, d.path) AS doc_title
     FROM bookmarks b
     LEFT JOIN documents d ON d.hash = b.doc_hash
     ORDER BY b.created_at DESC, b.id DESC
     LIMIT ?1;"
    @[(or limit 100)]))

(defn storage/ring/record
  "Append non-empty copied TEXT (with BUF-ID and PAGE context) to the persistent clipboard ring table,
   enforcing `:limits/clipboard-ring-max` (hard ceiling 1000)."
  [buf-id page text]
  (when (and text (not (empty? text)))
    (def h (if buf-id (or (storage/doc-hash buf-id) "") ""))
    (def max-keep (min 1000 (max 1 (math/round (or (get-opt :limits/clipboard-ring-max 1000) 1000)))))
    (db/sql/exec
      "INSERT INTO clipboard_ring(doc_hash, page, text, created_at) VALUES(?1, ?2, ?3, ?4);"
      @[h (or page 0) text (os/time)])
    (db/sql/exec
      "DELETE FROM clipboard_ring WHERE id NOT IN (SELECT id FROM clipboard_ring ORDER BY id DESC LIMIT ?1);"
      @[max-keep])))

(defn storage/ring/list
  "Return the 100 most recent entries from `clipboard_ring`."
  []
  (db/sql/query "SELECT id, doc_hash, page, text, created_at FROM clipboard_ring ORDER BY id DESC LIMIT 100;"))

(defn storage/reload-buffer
  "Asynchronously reload document buffer BUF-ID from disk and invoke optional CB `(ok err)`."
  [buf-id &opt cb]
  (when (and (util/buf-alive? buf-id) (= (buf/state/type buf-id) :document))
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
    (scope/unregister buf-id old)
    (try (sys/timer/cancel old) ([_ _] nil))
    (put storage/reload-timers buf-id nil))
  (when (true? (get-opt :file/auto-reload true))
    (def delay-ms (max 50 (or (get-opt :file/auto-reload-debounce-ms) 300)))
    (def sid (scope/ensure :buffer buf-id :global))
    (put storage/reload-timers buf-id
         (scope/timer sid delay-ms
           (fn []
             (put storage/reload-timers buf-id nil)
             (storage/reload-buffer buf-id))))))

(def storage/pending-page-saves @{})
(defn- cancel-pending-page-save [buf-id]
  (when-let [tid (get storage/pending-page-saves buf-id)]
    (scope/unregister buf-id tid)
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
                            (get-opt :comic/default-fit-mode :best-fit)
                            (get-opt :ui/navigation/default-fit-mode :best-fit))))
      (doc/view/fit buf-id fmode)
      (theme/apply-to-buffer buf-id))
    (try
      (let [sid (scope/ensure :buffer buf-id :global)
            wid (scope/watch sid path
                  (fn [_p ev]
                    (when (or (= ev :changed) (= ev :created) (= ev :renamed))
                      (schedule-debounced-reload buf-id))))]
        (put storage/file-watches buf-id wid))
      ([_err _f] nil)))
  {:priority 20})

(hook/add :on-page-turn :storage-page-save
  (fn [buf-id _page]
    (cancel-pending-page-save buf-id)
    (def sid (scope/ensure :buffer buf-id :global))
    (put storage/pending-page-saves buf-id
         (scope/timer sid 300
           (fn []
             (put storage/pending-page-saves buf-id nil)
             (when (doc/state/info buf-id) (storage/save-session buf-id))))))
  {:priority 80})

(hook/add :on-doc-close :storage-close
  (fn [buf-id _path]
    (cancel-pending-page-save buf-id)
    (storage/save-session buf-id)
    (put storage/doc-hashes buf-id nil)
    (when-let [tid (get storage/reload-timers buf-id)]
      (scope/unregister buf-id tid)
      (try (sys/timer/cancel tid) ([_ _] nil))
      (put storage/reload-timers buf-id nil))
    (when-let [wid (get storage/file-watches buf-id)]
      (scope/unregister buf-id wid)
      (try (fs/watch/cancel wid) ([_ _] nil))
      (put storage/file-watches buf-id nil)))
  {:priority 80})
