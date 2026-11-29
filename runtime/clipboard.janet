# runtime/clipboard.janet — the one API over the system clipboard and its
# persistent ring. Native `input/clipboard/*` and `storage/ring/*` remain the
# primitives; commands and pickers only use the names below.

(import storage :prefix "")
# `ui/notification/send` is intentionally resolved from the shared global env
# at call time: ui imports log/repl/library, so importing it here would cycle.

(defn clipboard/set
  "Write TEXT to the system clipboard."
  [text]
  (input/clipboard/set text))

(defn clipboard/get
  "Read the system clipboard."
  []
  (input/clipboard/get))

(defn clipboard/ring/record
  "Append TEXT to the persistent `clipboard_ring` table."
  [text &opt buf-id page]
  (when (and (string? text) (not (empty? text)))
    (storage/ring/record buf-id (or page 0) text)
    true))

(defn clipboard/ring/list
  "Most recent ring entries, newest first."
  []
  (storage/ring/list))

(defn clipboard/copy
  "Set the system clipboard, record TEXT in the ring and notify the user."
  [text &opt buf-id page]
  (when (and (string? text) (not (empty? text)))
    (clipboard/set text)
    (clipboard/ring/record text buf-id page)
    (ui/notification/send :info (string "Copied " (length text) " chars") {:timeout-ms 1800})
    true))
