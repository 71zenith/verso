# runtime/util.janet — Small shared helpers used across the Janet runtime.
#
# Every name is `util/`-qualified so this module can be imported with
# `:prefix ""` alongside the other runtime modules without collisions.

(defn util/pango-escape
  "Escape S for Pango markup. Quotes are escaped too, so the result is safe in
   both text nodes and quoted attribute values."
  [s]
  (->> (string (or s ""))
       (string/replace-all "&" "&amp;")
       (string/replace-all "<" "&lt;")
       (string/replace-all ">" "&gt;")
       (string/replace-all "\"" "&quot;")))

(defn util/expand-home
  "Expand a leading `~` or `~/` in P using $HOME; leave all other paths as-is."
  [p]
  (def s (string/trim (string (or p ""))))
  (if (or (= s "~") (string/has-prefix? "~/" s))
    (string (or (os/getenv "HOME") "") (string/slice s 1))
    s))

(defn util/mkdir-p
  "Create DIR along with any missing parents. Creation races are ignored."
  [dir]
  (var cur (if (string/has-prefix? "/" dir) "/" ""))
  (each part (string/split "/" dir)
    (unless (empty? part)
      (set cur (cond (= cur "/") (string "/" part)
                     (empty? cur) part
                     (string cur "/" part)))
      (unless (os/stat cur)
        (try (os/mkdir cur) ([_ _] nil))))))

(defn util/valid-css-color
  "Return COL when it is a `#RRGGBB` hex color, otherwise FALLBACK."
  [col fallback]
  (def c (if (string? col) col ""))
  (var ok (and (= (length c) 7) (= (c 0) 35)))
  (when ok
    (for i 1 7
      (def ch (c i))
      (unless (or (and (>= ch 48) (<= ch 57))
                  (and (>= ch 97) (<= ch 102))
                  (and (>= ch 65) (<= ch 70)))
        (set ok false))))
  (if ok c fallback))

(defn util/buf-alive?
  "Return BID when it still names a live buffer, otherwise nil."
  [bid]
  (and bid (find |(= $ bid) (buf/lifecycle/list))))

(defn util/doc-hash
  "Identity hash matching compute_doc_hash() in the baker: xxh3 of
   `resolved-path\\0size\\0mtime-seconds`. Returns nil when PATH is not a file.
   Only os/stat is used: os/execute yields inside a hook fiber."
  [path]
  (when-let [st (os/stat path)]
    (def resolved (or (try (os/realpath path) ([_ _] nil)) (string path)))
    (crypto/hash/xxhash
      (string resolved "\0" (string/format "%d" (or (st :size) 0)) "\0"
              (string/format "%d" (math/round (or (st :modified) 0)))))))
