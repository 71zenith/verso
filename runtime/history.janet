# runtime/history.janet — one shared history state service.
#
# All history-like state lives in a single SQLite table:
#
#   history_events(domain, item_key, payload, use_count, last_used, created_at)
#   PRIMARY KEY (domain, item_key), INDEX (domain, last_used)
#
# `last_used` and `created_at` are both Unix seconds (created_at is floored to
# an integer); `history/list` orders by the indexed `last_used` column so the
# index is used and completion.janet's second-based frecency keeps working.
# `item_key` is optionaly namespaced by a caller supplied `subkey` (useful for
# per-buffer jump lists and per-picker frecency scopes). An empty-string subkey
# is treated as no subkey so no key ever gets a stray leading separator.
# `payload` is JSON. A Janet-side table keeps the cursor (and draft) for
# prev/next navigation. Every database write goes through a `try` so a broken
# DB never breaks UI, including schema registration at import time.

(import schema :prefix "")

(def history/sep "\x1f")

(def history/domains
  {:repl true :overlay true :completion true :recent true
   :jump true :search true :clipboard true})

(def history/cursor-states @{})
(var history/clock 0)

(defn- safe-exec [sql &opt params]
  (try
    (if params (db/sql/exec sql params) (db/sql/exec sql))
    ([_ _] nil)))

(defn- safe-query [sql &opt params]
  (try
    (if params (db/sql/query sql params) (db/sql/query sql))
    ([_ _] @[])))

(defn- next-stamp []
  # Monotonic Unix-seconds stamp: same unit as `last_used` (completion.janet
  # computes frecency against `os/time`), with sub-second resolution so several
  # commands in the same second still have a deterministic order.
  (set history/clock (max history/clock (os/time)))
  history/clock)

(defn- norm-subkey [subkey]
  # An empty subkey is just "no subkey"; storing it would prefix item_key with
  # a leading separator and leak that separator through `history/value`.
  (if (or (nil? subkey) (= "" (string subkey))) nil subkey))

(defn- state-key [domain subkey]
  (string (string domain) history/sep (string (or (norm-subkey subkey) ""))))

(defn- scoped-key [subkey value]
  (if-let [sk (norm-subkey subkey)]
    (string (string sk) history/sep (string value))
    (string value)))

(defn- scoped-prefix [subkey]
  (when-let [sk (norm-subkey subkey)]
    (string (string sk) history/sep)))

(defn history/push
  "Record VALUE in DOMAIN. Optional PAYLOAD is JSON encoded; optional SUBKEY
   namespaces the item (e.g. a buffer id or a completion scope). Re-recording
   an existing key bumps its use count and moves it to the end of the list."
  [domain value &opt payload subkey]
  (def raw (string (or value "")))
  (def key (scoped-key subkey raw))
  (when (and (not (empty? key)) (get history/domains domain))
    (def encoded
      (try
        (if (nil? payload) nil (json/value/encode payload))
        ([_ _] nil)))
    (def stamp (next-stamp))
    (safe-exec
      "INSERT INTO history_events(domain, item_key, payload, use_count, last_used, created_at)
       VALUES(?1, ?2, ?3, 1, ?4, ?5)
       ON CONFLICT(domain, item_key) DO UPDATE SET
         payload = CASE WHEN excluded.payload IS NULL
                        THEN history_events.payload ELSE excluded.payload END,
         use_count = history_events.use_count + 1,
         last_used = excluded.last_used,
         created_at = excluded.created_at;"
      @[(string domain) key encoded stamp (math/floor stamp)]))
  key)

(defn history/list
  "Return rows for DOMAIN in chronological order. Each row is
   {:item_key :payload :use_count :last_used :created_at}. LIMIT and SUBKEY
   are optional; SUBKEY restricts results to that namespace and LIMIT is
   applied after that restriction (so a scoped list is never short)."
  [domain &opt limit subkey]
  (def rows
    (safe-query
      "SELECT domain, item_key, payload, use_count, last_used, created_at
       FROM history_events WHERE domain = ?1
       ORDER BY last_used ASC, rowid ASC;"
      @[(string domain)]))
  (def filtered
    (if-let [prefix (scoped-prefix subkey)]
      (let [out @[]]
        (each r rows
          (when (string/has-prefix? prefix (get r :item_key ""))
            (array/push out r)))
        out)
      rows))
  (if limit (array/slice filtered 0 (max 0 limit)) filtered))

(defn history/recent
  "The newest LIMIT rows, still in chronological order."
  [domain limit &opt subkey]
  (def rows (history/list domain nil subkey))
  (def start (max 0 (- (length rows) (max 0 limit))))
  (array/slice rows start))

(defn history/payload
  "Decode a row's JSON payload (nil when absent or malformed)."
  [row]
  (def raw (get row :payload))
  (cond
    (table? raw) raw
    (struct? raw) raw
    (and (string? raw) (> (length raw) 0))
    (try (json/value/decode raw) ([_ _] nil))
    :else nil))

(defn history/value
  "The caller-facing value of a row, with a SUBKEY prefix removed. An empty
   SUBKEY is treated as nil, and legacy rows written with one still have their
   leading separator stripped."
  [row &opt subkey]
  (def k (string (get row :item_key "")))
  (if-let [prefix (scoped-prefix subkey)]
    (if (string/has-prefix? prefix k) (string/slice k (length prefix)) k)
    (if (string/has-prefix? history/sep k)
      (string/slice k (length history/sep))
      k)))

(defn- cursor-state [domain subkey]
  (def k (state-key domain subkey))
  (or (get history/cursor-states k)
      (let [s @{:index 0 :draft nil}]
        (put history/cursor-states k s)
        s)))

(defn history/cursor
  "Return {:index :draft :total} for DOMAIN (optionally scoped by SUBKEY)."
  [domain &opt subkey]
  (def total (length (history/list domain nil subkey)))
  (def st (cursor-state domain subkey))
  (def idx (get st :index total))
  @{ :index (max 0 (min total idx))
     :draft (get st :draft)
     :total total })

(defn history/set-cursor [domain index &opt subkey]
  (put (cursor-state domain subkey) :index index)
  index)

(defn history/set-draft [domain draft &opt subkey]
  (put (cursor-state domain subkey) :draft draft)
  draft)

(defn history/draft [domain &opt subkey]
  (get (cursor-state domain subkey) :draft))

(defn history/entry
  "Row under the current cursor, or nil when the cursor sits on the draft."
  [domain &opt subkey]
  (def items (history/list domain nil subkey))
  (def idx (get (cursor-state domain subkey) :index (length items)))
  (if (and (>= idx 0) (< idx (length items))) (items idx) nil))

(defn history/prev
  "Move the cursor one entry back and return its value (nil at the start)."
  [domain &opt subkey]
  (def items (history/list domain nil subkey))
  (def st (cursor-state domain subkey))
  (def idx (get st :index (length items)))
  (if (> idx 0)
    (let [ni (dec idx)]
      (put st :index ni)
      (history/value (items ni) subkey))
    nil))

(defn history/next
  "Move the cursor one entry forward. Return its value, or the saved draft
   when stepping past the newest entry (nil when already at the draft)."
  [domain &opt subkey]
  (def items (history/list domain nil subkey))
  (def total (length items))
  (def st (cursor-state domain subkey))
  (def idx (min total (get st :index total)))
  (if (< idx total)
    (let [ni (inc idx)]
      (put st :index ni)
      (if (< ni total) (history/value (items ni) subkey) (get st :draft)))
    nil))

(defn history/pop
  "Remove and return the decoded payload of the newest row in a domain (or
   namespace). Used by the jump list, which has explicit back/forward stacks."
  [domain &opt subkey]
  (if-let [row (last (history/list domain nil subkey))]
    (do
      (safe-exec "DELETE FROM history_events WHERE domain = ?1 AND item_key = ?2;"
                 @[(string domain) (get row :item_key)])
      (put (cursor-state domain subkey) :index 0)
      (history/payload row))
    nil))

(defn history/drop-oldest
  "Remove and return the decoded payload of the oldest row in a domain (or
   namespace). Used to cap per-buffer jump lists."
  [domain &opt subkey]
  (if-let [row (first (history/list domain nil subkey))]
    (do
      (safe-exec "DELETE FROM history_events WHERE domain = ?1 AND item_key = ?2;"
                 @[(string domain) (get row :item_key)])
      (put (cursor-state domain subkey) :index 0)
      (history/payload row))
    nil))

(defn history/truncate
  "Drop every entry after INDEX and place the cursor at INDEX."
  [domain index &opt subkey]
  (def items (history/list domain nil subkey))
  (for i (inc index) (length items)
    (safe-exec "DELETE FROM history_events WHERE domain = ?1 AND item_key = ?2;"
               @[(string domain) (get (items i) :item_key)]))
  (history/set-cursor domain (max 0 (min index (length items))) subkey)
  nil)

(defn history/clear
  "Clear a whole domain, or just one SUBKEY namespace, and reset its cursor."
  [domain &opt subkey]
  (if (nil? (norm-subkey subkey))
    (safe-exec "DELETE FROM history_events WHERE domain = ?1;" @[(string domain)])
    (each r (history/list domain nil subkey)
      (safe-exec "DELETE FROM history_events WHERE domain = ?1 AND item_key = ?2;"
                 @[(string domain) (get r :item_key)])))
  (put history/cursor-states (state-key domain subkey) nil)
  true)

(defn- domain-empty? [domain]
  (empty? (safe-query "SELECT item_key FROM history_events WHERE domain = ?1 LIMIT 1;"
                      @[(string domain)])))

(defn- migrate-legacy! []
  # Legacy repl_history -> :repl
  (when (domain-empty? :repl)
    (try
      (each r (safe-query "SELECT cmd, created_at FROM repl_history;")
        (def c (string/trim (string (or (get r :cmd) ""))))
        (unless (empty? c)
          (history/push :repl c)
          (def ts (or (get r :created_at) (os/time)))
          (safe-exec "UPDATE history_events SET use_count = 1, last_used = ?2, created_at = ?2
                      WHERE domain = 'repl' AND item_key = ?1;"
                     @[c ts])))
      ([_ _] nil)))
  # Legacy completion_history -> :completion (scope becomes the subkey)
  (when (domain-empty? :completion)
    (try
      (each r (safe-query "SELECT scope, item_key, use_count, last_used FROM completion_history;")
        (def scope (string (or (get r :scope) "")))
        (def item (string (or (get r :item_key) "")))
        (when (and (not (empty? scope)) (not (empty? item)))
          (history/push :completion item {:scope scope :item-key item} scope)
          (def ts (or (get r :last_used) (os/time)))
          (safe-exec "UPDATE history_events SET use_count = ?2, last_used = ?3, created_at = ?3
                      WHERE domain = 'completion' AND item_key = ?1;"
                     @[(scoped-key scope item) (get r :use_count 1) ts])))
      ([_ _] nil)))
  # Legacy documents/sessions/library_books -> :recent
  (when (domain-empty? :recent)
    (try
      (each r
        (safe-query
          "SELECT d.hash, d.path, d.title, d.updated_at,
                  COALESCE(s.page, 1) AS page,
                  COALESCE(lb.total_pages, 0) AS total_pages
           FROM documents d
           LEFT JOIN sessions s ON s.doc_hash = d.hash
           LEFT JOIN library_books lb ON lb.path = d.path
           ORDER BY d.updated_at DESC;")
        (def h (string (or (get r :hash) "")))
        (unless (empty? h)
          (def ts (or (get r :updated_at) (os/time)))
          (history/push :recent h
                        {:hash h
                         :path (get r :path "")
                         :title (or (get r :title) (get r :path) "")
                         :updated_at ts
                         :page (get r :page 1)
                         :total_pages (get r :total_pages 0)})
          (safe-exec "UPDATE history_events SET use_count = 1, last_used = ?2, created_at = ?2
                      WHERE domain = 'recent' AND item_key = ?1;"
                     @[h ts])))
      ([_ _] nil))))

# Registered at import time. `schema/register` is used directly (rather than
# `storage/register-schema`) because `storage` imports this module. Its DDL and
# ledger writes are unguarded, so the call itself is wrapped here: a broken DB
# must log and continue instead of panicking at import time.
#
# NOTE: `schema/domains` is process-local. If the DB path changes at runtime,
# `schema/register` still considers :history registered and will not re-apply
# the DDL or the one-shot migration to the new database. Documented here rather
# than redesigned in this module.
(try
  (schema/register :history
    @["CREATE TABLE IF NOT EXISTS history_events (
       domain TEXT NOT NULL,
       item_key TEXT NOT NULL,
       payload TEXT,
       use_count INTEGER NOT NULL DEFAULT 0,
       last_used INTEGER NOT NULL DEFAULT 0,
       created_at INTEGER NOT NULL DEFAULT 0,
       PRIMARY KEY (domain, item_key)
     );"
      "CREATE INDEX IF NOT EXISTS idx_history_events_domain_last_used
     ON history_events(domain, last_used);"]
    migrate-legacy!)
  ([err _]
    (eprintf "history: schema registration failed (history_events unavailable): %v\n" err)))
