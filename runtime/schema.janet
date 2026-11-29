# runtime/schema.janet — one shared `schema_migrations` ledger for every
# Janet-owned SQLite schema.
#
# This module has no imports on purpose: `history` registers through it while
# `storage` is still loading, so keeping the primitive here avoids an import
# cycle. `storage/register-schema` is the public entry point for every other
# module; both names funnel into `schema/register`.

(def schema/domains @{})

(defn schema/register
  "Register DOMAIN's DDL statements and an optional one-shot MIGRATION-FN.
   DDL is idempotent (`CREATE TABLE/INDEX IF NOT EXISTS`) and is re-applied on
   every import; the ledger makes data migrations run exactly once per DB."
  [domain ddl &opt migration-fn]
  (def dom (string domain))
  (unless (get schema/domains dom)
    (put schema/domains dom true)
    (db/sql/exec
      "CREATE TABLE IF NOT EXISTS schema_migrations (
         domain TEXT PRIMARY KEY,
         applied_at INTEGER NOT NULL
       );")
    (each stmt ddl
      (db/sql/exec stmt))
    (when (empty? (db/sql/query
                    "SELECT domain FROM schema_migrations WHERE domain = ?1;"
                    @[dom]))
      (when migration-fn (migration-fn))
      (db/sql/exec
        "INSERT OR IGNORE INTO schema_migrations(domain, applied_at) VALUES(?1, ?2);"
        @[dom (os/time)])))
  true)
