# runtime/core/util.janet — Small shared helpers used across the Janet runtime.
#
# Every name is `util/`-qualified so this module can be imported with
# `:prefix ""` alongside the other runtime modules without collisions.

(defn util/pango-escape
  "Escape S for Pango markup. Quotes are escaped too, so the result is safe in
   both text nodes and quoted attribute values." [s] (->> (string (or s "")) (string/replace-all "&" "&amp;")
       (string/replace-all "<" "&lt;") (string/replace-all ">" "&gt;") (string/replace-all "\"" "&quot;")))

(defn util/expand-home "Expand a leading `~` or `~/` in P using $HOME; leave all other paths as-is." [p]
  (def s (string/trim (string (or p "")))) (if (or (= s "~") (string/has-prefix? "~/" s))
    (string (or (os/getenv "HOME") "") (string/slice s 1)) s))

(defn util/mkdir-p "Create DIR along with any missing parents. Creation races are ignored." [dir]
  (var cur (if (string/has-prefix? "/" dir) "/" "")) (each part (string/split "/" dir) (unless (empty? part)
      (set cur (cond (= cur "/") (string "/" part) (empty? cur) part (string cur "/" part)))
      (unless (os/stat cur) (try (os/mkdir cur) ([_ _] nil))))))

(defn util/valid-css-color "Return COL when it is a `#RRGGBB` hex color, otherwise FALLBACK." [col fallback]
  (def c (if (string? col) col "")) (var ok (and (= (length c) 7) (= (c 0) 35))) (when ok (for i 1 7
      (def ch (c i)) (unless (or (and (>= ch 48) (<= ch 57)) (and (>= ch 97) (<= ch 102))
                  (and (>= ch 65) (<= ch 70))) (set ok false)))) (if ok c fallback))

(defn util/buf-alive? "Return BID when it still names a live buffer, otherwise nil." [bid]
  (and bid (find |(= $ bid) (buf/lifecycle/list))))

(defn util/finite-num? "Return true when X is a finite number (neither NaN nor +/-infinity)." [x]
  (and (number? x) (= x x) (not= x math/inf) (not= x math/-inf)))

(defn util/frame-alive? "Return true when FID identifies an open window frame." [fid]
  (and (number? fid) (not (nil? (frame/chrome/state fid)))))

(def util/default-quote-pairs
  @[["\"" "\""] ["\u201c" "\u201d"] ["\u300c" "\u300d"] ["\u300e" "\u300f"] ["\u00ab" "\u00bb"] ["\u2039" "\u203a"]])

(defn util/utf8-byte-step
  "Byte width of the UTF-8 sequence starting at B0. Truncated/leading bytes
   are classified by their high bits so callers can clamp to the string end." [b0]
  (cond (< b0 0x80) 1 (< b0 0xE0) 2 (< b0 0xF0) 3 true 4))

(defn util/codepoints
  "Decode the UTF-8 bytes of S into codepoints. Invalid or truncated leading
   bytes are skipped; with KEEP-INVALID? they are pushed as their raw byte
   instead (used by REPL word motions, which index by character position)."
  [s &opt keep-invalid?]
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
      (do (when keep-invalid? (array/push cps b0)) (++ i))))
  cps)

(defn util/utf8-prefix-slices
  "Longest-to-shortest UTF-8-safe prefixes of S, up to MAX-CHARS characters
   (excluding the whole string; an empty string yields no slices)." [s max-chars]
  (def offsets @[0])
  (var i 0)
  (def n (length s))
  (while (and (< i n) (< (length offsets) (+ max-chars 1)))
    (def b0 (s i))
    (+= i (util/utf8-byte-step b0))
    (when (<= i n) (array/push offsets i)))
  (def out @[])
  (var k (- (length offsets) 1))
  (while (> k 0)
    (array/push out (string/slice s 0 (offsets k)))
    (-= k 1))
  out)

(defn util/safe-exec
  "Execute SQL with optional PARAMS, returning nil on a database error." [sql &opt params]
  (try
    (if params (db/sql/exec sql params) (db/sql/exec sql))
    ([_ _] nil)))

(defn util/safe-query
  "Query SQL with optional PARAMS, returning an empty array on error." [sql &opt params]
  (try
    (if params (db/sql/query sql params) (db/sql/query sql))
    ([_ _] @[])))

(defn util/selected-text
  "Trim the text from a picker selection: plain strings pass through, tables
   use :title (or KEY when supplied, falling back to :title)." [sel &opt key]
  (string/trim
    (if (string? sel) sel
      (if key (or (get sel key) (get sel :title) "") (get sel :title "")))))

(defn util/doc-hash
  "Identity hash matching compute_doc_hash() in the baker: xxh3 of
   `resolved-path\\0size\\0mtime-seconds`. Returns nil when PATH is not a file.
   Only os/stat is used: os/execute yields inside a hook fiber." [path] (when-let [st (os/stat path)]
    (def resolved (or (try (os/realpath path) ([_ _] nil)) (string path))) (crypto/hash/xxhash
      (string resolved "\0" (string/format "%d" (or (st :size) 0)) "\0"
              (string/format "%d" (math/round (or (st :modified) 0)))))))

(defn- eval-sym-byte? [b]
  (or (and (>= b 0x30) (<= b 0x39))
      (and (>= b 0x41) (<= b 0x5a))
      (and (>= b 0x61) (<= b 0x7a))
      (= b 0x3a) (= b 0x2d) (= b 0x5f) (= b 0x2f)
      (= b 0x2a) (= b 0x3f) (= b 0x21) (= b 0x2b)
      (= b 0x3c) (= b 0x3e) (= b 0x3d)))

(defn util/utf8-char-len
  "Count Unicode scalar characters in UTF-8 string S."
  [s]
  (var cnt 0)
  (for i 0 (length s)
    (when (not= (band (s i) 0xc0) 0x80)
      (++ cnt)))
  cnt)

(defn- utf8-char->byte [s char-idx]
  (def len (length s))
  (if (or (nil? char-idx) (< char-idx 0))
    len
    (do
      (var chars 0)
      (var i 0)
      (while (and (< i len) (< chars char-idx))
        (+= i 1)
        (while (and (< i len) (= (band (s i) 0xc0) 0x80))
          (+= i 1))
        (++ chars))
      i)))

(defn- utf8-byte->char [s byte-idx]
  (def lim (min byte-idx (length s)))
  (var chars 0)
  (for i 0 lim
    (when (not= (band (s i) 0xc0) 0x80)
      (++ chars)))
  chars)

(defn util/sym-token-at
  "Extract the Janet symbol token immediately preceding UTF-8 character index CHAR-POS in S."
  [s &opt char-pos]
  (let [str (string (or s ""))
        cursor-b (utf8-char->byte str char-pos)]
    (var start-b cursor-b)
    (while (and (> start-b 0) (eval-sym-byte? (str (- start-b 1))))
      (-= start-b 1))
    @{:text str
      :token (string/slice str start-b cursor-b)
      :start-byte start-b
      :cursor-byte cursor-b
      :start-char (utf8-byte->char str start-b)}))
