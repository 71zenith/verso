# runtime/plugins/comix.janet — comix.to reader plugin (signed API + CBZ download)
#
# All site logic lives here in Janet; the native side only supplies generic
# crypto/hash/sha256, encoding/base64/*, http/request/send and zip/archive/create helpers.

(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")

# ---------------------------------------------------------------------------
# Site identity and runtime-derived key state
# ---------------------------------------------------------------------------

(def comix/api-base "https://comix.to/api/v1")
(def comix/site-base "https://comix.to")
(def comix/key-cache-file "~/.cache/verso/comix/key-cache.json")
(def comix/ua
  "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36")
(def comix/hex-digits "0123456789ABCDEF")

(var comix/key nil)
(var comix/kid nil)
(var comix/key-waiters @[])
(var comix/key-loading false)

(defopt :comix-cache-dir "~/.cache/verso/comix"
        {:doc "Cache directory for downloaded comix.to CBZ chapters"})
(defopt :comix-search-limit 20
        {:doc "Maximum number of comix.to search results to show"})
(defopt :comix-chapter-limit 100
        {:doc "Maximum number of comix.to chapters fetched per title"})
(defopt :comix-parallelism 8
        {:doc "Number of comix.to page images downloaded concurrently"})
(defopt :comix-retries 3
        {:doc "Retries per failed comix.to page image before giving up"})
(defopt :comix-download-dir "~/Downloads/comix"
        {:doc "Directory for comix.to chapters saved without opening"})

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

(defn- comix/expand-dir [raw]
  (def p (string/trim (string (or raw ""))))
  (if (string/has-prefix? "~/" p)
    (string (or (os/getenv "HOME") "") (string/slice p 1))
    p))

(defn- comix/cache-dir []
  (comix/expand-dir (get-opt :comix-cache-dir "~/.cache/verso/comix")))

(defn- comix/ensure-dir [dir]
  (var cur (if (string/has-prefix? "/" dir) "/" ""))
  (each part (string/split "/" dir)
    (unless (empty? part)
      (set cur (cond (= cur "/") (string "/" part)
                     (empty? cur) part
                     (string cur "/" part)))
      (unless (os/stat cur) (try (os/mkdir cur) ([_ _] nil))))))

(defn- comix/pad4 [n]
  (def s (string n))
  (string (string/repeat "0" (max 0 (- 4 (length s)))) s))

(defn- comix/digit? [c]
  (and (>= c 48) (<= c 57)))

(defn- comix/last-index-of [s ch]
  (var idx nil)
  (for i 0 (length s)
    (when (= (get s i) ch) (set idx i)))
  idx)

(defn- comix/digits-only? [s]
  (var ok (> (length s) 0))
  (var i 0)
  (while (and ok (< i (length s)))
    (when (not (comix/digit? (get s i))) (set ok false))
    (+= i 1))
  ok)

(defn- comix/alnum [s]
  (def out @"")
  (each c s
    (when (or (comix/digit? c)
              (and (>= c 97) (<= c 122))
              (and (>= c 65) (<= c 90)))
      (buffer/push-byte out c)))
  (string/ascii-lower (string out)))

(defn- comix/hid-from-url [s]
  (if-let [idx (string/find "/title/" s)]
    (let [rest (string/slice s (+ idx 7))
          slash (string/find "/" rest)
          seg (if slash (string/slice rest 0 slash) rest)]
      (comix/alnum seg))
    (string/ascii-lower (string/trim s))))

(defn- comix/chapter-in-url [s]
  (if-let [idx (string/find "-chapter" s)]
    (do
      (var end (- idx 1))
      (while (and (>= end 0) (comix/digit? (get s end))) (-- end))
      (def start (+ end 1))
      (if (= start idx) nil (string/slice s start idx)))
    nil))

(defn- comix/page-ext [url]
  # Strip query and fragment before looking at the extension.
  (def cut (min (or (string/find "?" url) (length url))
                (or (string/find "#" url) (length url))))
  (def seg (last (string/split "/" (string/slice url 0 cut))))
  (def dot (comix/last-index-of seg 46)) # '.'
  (def ext (if dot (string/ascii-lower (string/slice seg (+ dot 1))) ""))
  (if (or (= ext "jpg") (= ext "jpeg") (= ext "png") (= ext "webp"))
    (string "." ext)
    ".webp"))

(defn- comix/file-exists? [p]
  (def st (try (os/stat p) ([_ _] nil)))
  (and st (= :file (get st :mode)) (> (or (get st :size) 0) 0)))

(defn- comix/pick [items placeholder on-select]
  (overlay/session/open
    {:mode :picker
     :preset :compact
     :placeholder placeholder
     :items items
     :on-select on-select}))

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Runtime key derivation. The site builds its 1088-byte key from shards in its
# public JS bundle and rotates both key and token prefix on release. We derive
# the same values from the live bundle and cache the result; a `key_retired`
# response invalidates the cache and re-derives.
# ---------------------------------------------------------------------------

(defn- comix/hex-val [c]
  (cond
    (and (>= c 48) (<= c 57)) (- c 48)
    (and (>= c 97) (<= c 102)) (+ (- c 97) 10)
    (and (>= c 65) (<= c 70)) (+ (- c 65) 10)
    true nil))

(defn- comix/bundle-b64-decode [s]
  # The bundle's alphabet is the standard one with upper/lower cases swapped.
  (def out @"")
  (var acc 0)
  (var bits 0)
  (each c s
    (def v (cond
             (and (>= c 97) (<= c 122)) (- c 97)
             (and (>= c 65) (<= c 90)) (+ (- c 65) 26)
             (and (>= c 48) (<= c 57)) (+ (- c 48) 52)
             (= c 43) 62
             (= c 47) 63
             true nil))
    (when (and (not (nil? v)) (>= v 0))
      (set acc (bor (blshift acc 6) v))
      (+= bits 6)
      (when (>= bits 8)
        (-= bits 8)
        (buffer/push-byte out (band (brshift acc bits) 255)))))
  (string out))

(defn- comix/percent-decode [s]
  (def out @"")
  (var i 0)
  (while (< i (length s))
    (def c (get s i))
    (if (and (= c 37) (< (+ i 2) (length s)))
      (let [hi (comix/hex-val (get s (+ i 1)))
            lo (comix/hex-val (get s (+ i 2)))]
        (if (and hi lo)
          (do (buffer/push-byte out (+ (* hi 16) lo)) (+= i 3))
          (do (buffer/push-byte out c) (++ i))))
      (do (buffer/push-byte out c) (++ i))))
  (string out))

(defn- comix/j-string [table idx]
  (def k (- idx 175))
  (if (and (>= k 0) (< k (length table)))
    (comix/percent-decode (comix/bundle-b64-decode (get table k)))
    ""))

(defn- comix/parse-int-prefix [s]
  (def out @"")
  (var i 0)
  (while (and (< i (length s)) (comix/digit? (get s i)))
    (buffer/push-byte out (get s i))
    (++ i))
  (if (zero? (length out)) 0 (scan-number (string out))))

(defn- comix/match-end [s start open close]
  (var depth 0)
  (var i start)
  (var result nil)
  (while (and (< i (length s)) (nil? result))
    (def c (get s i))
    (cond
      (= c open) (++ depth)
      (= c close) (do (-- depth) (when (zero? depth) (set result i))))
    (++ i))
  result)

(defn comix/parse-string-table [js]
  (def start (string/find "function e()" js))
  (when (nil? start) (error "comix.to bundle: no string table"))
  (def open (string/find "{" js start))
  (def close (comix/match-end js open 123 125))
  (when (nil? close) (error "comix.to bundle: bad string table"))
  (def body (string/slice js start (+ close 1)))
  (def a (string/find "const uz=[" body))
  (def b (string/find "];return" body))
  (when (or (nil? a) (nil? b)) (error "comix.to bundle: no string array"))
  (json/value/decode (string/slice body (+ a (length "const uz=[")) b)))

(defn- comix/rotated-table [js]
  (var table (comix/parse-string-table js))
  (def idx @[647 1400 952 935 1003 1115 1356 509 799 1296])
  (var found false)
  (for _ 0 (+ (length table) 1)
    (def nums (map (fn [i] (comix/parse-int-prefix (comix/j-string table i))) idx))
    (def value
      (+ (* (nums 0) (/ (nums 1) 2))
         (- (/ (nums 2) 3)) (- (/ (nums 3) 4))
         (- (* (/ (nums 4) 5) (/ (nums 5) 6)))
         (- (* (/ (nums 6) 7) (/ (nums 7) 8)))
         (/ (nums 8) 9) (/ (nums 9) 10)))
    (when (< (math/abs (- value 139951)) 0.000001)
      (set found true)
      (break))
    (array/push table (array/remove table 0)))
  (unless found (error "comix.to bundle: checksum not found"))
  table)

(defn- comix/number-after [s token]
  (when-let [i (string/find token s)]
    (def start (+ i (length token)))
    (var end start)
    (while (and (< end (length s)) (comix/digit? (get s end))) (++ end))
    (if (> end start) (scan-number (string/slice s start end)) nil)))

(defn- comix/extract-shards [js jstr]
  (def shards @{})
  (var pos 0)
  (while (set pos (string/find "Bj[d4(" js pos))
    (def close (string/find ")" js pos))
    (when close
      (def kidx (scan-number (string/slice js (+ pos (length "Bj[d4(")) close)))
      (def eq (string/find "=" js close))
      (when eq
        (def rest (string/slice js (+ eq 1)))
        (cond
          (string/has-prefix? "[" rest)
          (let [end (comix/match-end rest 0 91 93)]
            (when end
              (def vals (map scan-number (filter |(not (empty? (string/trim $)))
                                              (string/split "," (string/slice rest 1 end)))))
              (put shards kidx vals)
              (set pos (+ eq 1 end 1))))
          (string/has-prefix? "d4(" rest)
          (let [end (string/find ")" rest)]
            (when end
              (put shards kidx (jstr (scan-number (string/slice rest 3 end))))
              (set pos (+ eq 1 end 1))))
          true
          (set pos (+ eq 1))))))
  shards)

(defn- comix/extract-objects [js jstr]
  (def objs @{})
  (var pos 0)
  (while (set pos (string/find ".id=d4(" js pos))
    (def close (string/find ")" js pos))
    (when close
      (var s (- pos 1))
      (while (and (>= s 0)
                  (let [c (get js s)]
                    (or (comix/digit? c)
                        (and (>= c 97) (<= c 122))
                        (and (>= c 65) (<= c 90))
                        (= c 95))))
        (-- s))
      (def name (string/slice js (+ s 1) pos))
      (def seg-end (or (string/find ";" js close) (length js)))
      (def seg (string/slice js close seg-end))
      (def off (comix/number-after seg "d4(369)]="))
      (def mask (comix/number-after seg "d4(1375)]="))
      (def mode (comix/number-after seg "d4(1098)]="))
      (when (and (not (nil? off)) (not (nil? mask)) (not (nil? mode)))
        (put objs name [(jstr (scan-number (string/slice js (+ pos (length ".id=d4(")) close)))
                         off mask mode]))
      (set pos seg-end)))
  objs)

(defn comix/derive-key [js]
  (def table (comix/rotated-table js))
  (defn jstr [i] (comix/j-string table i))
  (def shards (comix/extract-shards js jstr))
  (def objs (comix/extract-objects js jstr))
  (def by-id @{})
  (eachp [k v] shards (put by-id (jstr k) v))
  (def ci (string/find "var Cj=[" js))
  (when (nil? ci) (error "comix.to bundle: no shard list"))
  (def cj-end (string/find "]" js ci))
  (def order (filter |(has-key? objs $)
                      (map string/trim
                           (string/split "," (string/slice js (+ ci (length "var Cj=[")) cj-end)))))
  (def key (buffer/new-filled 1088 0))
  (each name order
    (def [ident off mask mode] (get objs name))
    (when-let [arr (get by-id ident)]
      (def xs (cond
                (= mode 1) (map |(- $ 33) arr)
                (= mode 2) (array/slice arr 1)
                true arr))
      (var k off)
      (each b xs
        (when (< k 1088)
          (put key k (band (bxor b mask) 255))
          (++ k)))))
  (var kid nil)
  (var pos 0)
  (while (set pos (string/find "ep[d4(" js pos))
    (def close (string/find ")" js pos))
    (when close
      (when (= (jstr (scan-number (string/slice js (+ pos (length "ep[d4(")) close))) "kid")
        (def eq (string/find "=" js close))
        (when eq
          (def rest (string/slice js (+ eq 1)))
          (when (string/has-prefix? "d4(" rest)
            (def end (string/find ")" rest))
            (when end
              (set kid (jstr (scan-number (string/slice rest 3 end))))))))
      (set pos close)))
  (unless kid (error "comix.to bundle: no token prefix"))
  @[key kid])

(defn- comix/get-text [url cb]
  (try
    (http/request/send
      {:method :get
       :url url
       :timeout-ms 30000
       :headers @{"User-Agent" comix/ua}
       :on-done (fn [r]
                  (def status (or (get r :status) 0))
                  (if (and (>= status 200) (< status 300))
                    (cb (get r :body))
                    (cb nil)))
       :on-error (fn [_] (cb nil))})
    ([_ _] (cb nil))))

(defn comix/derive-remote [cb]
  (comix/get-text comix/site-base
    (fn [home]
      (if (nil? home)
        (cb nil)
        (let [mi (string/find "type=\"module\"" home)
              si (if mi (string/find "src=\"" home mi) nil)]
          (if (nil? si)
            (cb nil)
            (let [s0 (+ si (length "src=\""))
                  e0 (string/find "\"" home s0)
                  path (string/slice home s0 e0)
                  main-url (if (string/has-prefix? "/" path)
                             (string comix/site-base path)
                             path)]
              (comix/get-text main-url
                (fn [mainjs]
                  (if (nil? mainjs)
                    (cb nil)
                    (if-let [ai (string/find "apicore-" mainjs)]
                      (do
                        (var q (- ai 1))
                        (while (and (>= q 0)
                                    (not (or (= (get mainjs q) 34) (= (get mainjs q) 39))))
                          (-- q))
                        (def dotjs (string/find ".js" mainjs ai))
                        (var end dotjs)
                        (while (and end (< end (length mainjs))
                                    (not (or (= (get mainjs end) 34) (= (get mainjs end) 39))))
                          (++ end))
                        (def chunk (string/slice mainjs (+ q 1) end))
                        (def slash (comix/last-index-of main-url 47))
                        (def base (string/slice main-url 0 (+ slash 1)))
                        (comix/get-text (string base chunk)
                          (fn [apicore]
                            (if apicore
                              (try (cb (comix/derive-key apicore)) ([_ _] (cb nil)))
                              (cb nil)))))
                      (cb nil))))))))))))

(defn- comix/key-cache-path []
  (comix/expand-dir comix/key-cache-file))

(defn- comix/save-key-cache []
  (try
    (do
      (def path (comix/key-cache-path))
    (def slash (comix/last-index-of path 47))
    (when slash (comix/ensure-dir (string/slice path 0 slash)))
    (spit path
          (string/format "%j" @{:key (string (encoding/base64/encode comix/key {:alphabet :standard}))
                                :kid comix/kid})))
    ([_ _] nil)))

(defn- comix/load-key-cache []
  (try
    (do
      (def obj (json/value/decode (slurp (comix/key-cache-path))))
    (def key (encoding/base64/decode (string (get obj :key)) {:alphabet :standard}))
    (def kid (string (get obj :kid)))
      (when (and (= (length key) 1088) (> (length kid) 0))
        @[key kid]))
    ([_ _] nil)))

(defn- comix/notify-waiters [err]
  (def waiters comix/key-waiters)
  (set comix/key-waiters @[])
  (each waiter waiters (waiter err)))

(defn- comix/finish-key [result]
  (set comix/key-loading false)
  (if result
    (do
      (set comix/key (result 0))
      (set comix/kid (result 1))
      (comix/save-key-cache)
      (comix/notify-waiters nil))
    (do
      (set comix/key nil)
      (set comix/kid nil)
      (comix/notify-waiters "could not derive comix.to key"))))

(defn- comix/load-key []
  (set comix/key-loading true)
  (if-let [cached (comix/load-key-cache)]
    (comix/finish-key cached)
    (comix/derive-remote (fn [result] (comix/finish-key result)))))

(defn- comix/with-key [cb]
  (if comix/key
    (cb nil)
    (do
      (array/push comix/key-waiters cb)
      (unless comix/key-loading (comix/load-key)))))

(defn- comix/refresh-key [cb]
  (try (os/rm (comix/key-cache-path)) ([_ _] nil))
  (set comix/key nil)
  (set comix/kid nil)
  (comix/derive-remote
    (fn [result]
      (if result
        (do
          (set comix/key (result 0))
          (set comix/kid (result 1))
          (comix/save-key-cache)
          (cb nil))
        (cb "could not refresh comix.to key")))))

# Signed URLs and response decryption
# ---------------------------------------------------------------------------

(defn- comix/token
  "Route-scoped `_=` token for a raw (unencoded) signed URL path."
  [signed]
  (def first-hex (crypto/hash/sha256 signed (buffer/slice comix/key 0 32) 64))
  (def first-raw (encoding/base64/decode first-hex {:alphabet :hex}))
  (def second-hex (crypto/hash/sha256 first-raw (buffer/slice comix/key 32 64) 64))
  (def second-raw (encoding/base64/decode second-hex {:alphabet :hex}))
  (def encoded (string (encoding/base64/encode second-raw {:alphabet :url :padding false})))
  (string comix/kid "." (string/slice encoded 0 16)))

(defn comix/decrypt
  "Decrypt a protected `{\"e\": \"...\"}` comix.to response into JSON text."
  [e-str]
  (def dec (encoding/base64/decode (string e-str) {:alphabet :url}))
  # The site codec reserves the first two output bytes; encoding/base64/decode does not,
  # so rebuild the buffer with two leading zero bytes.
  (def data (buffer/new (+ 2 (length dec))))
  (var j 2)
  (each b dec
    (put data j b)
    (+= j 1))
  (def len (length data))
  (when (< len 4) (error "comix.to: protected response too short"))
  (def rot (mod (+ (* 256 (get data 2)) (get data 3)) 1024))
  (defn- stream-byte [k]
    (get comix/key (+ 64 (mod (+ k rot) 1024))))
  (def words (math/floor (/ len 4)))
  (loop [i :range [1 words]
         :let [off (* 4 i)
               wkey (* 4 (mod (- i 1) 256))]]
    (loop [j :range [0 4]]
      (put data (+ off j)
           (bxor (get data (+ off j)) (stream-byte (+ wkey j))))))
  (loop [x :range [(* 4 words) len]]
    (put data x (bxor (get data x) (stream-byte (mod (- x 4) 1024)))))
  (string (buffer/slice data 4)))

(defn- comix/signed-url
  "Build `path?key=value&...` with keys sorted and brackets/spaces kept literal."
  [path pairs]
  (def sorted
    (sort (map (fn [p] [(string (p 0)) (string (p 1))]) pairs)
          (fn [a b] (< (a 0) (b 0)))))
  (def query (string/join (map (fn [p] (string (p 0) "=" (p 1))) sorted) "&"))
  (if (empty? query) path (string path "?" query)))

(defn- comix/url-encode
  "Percent-encode every byte outside the set urllib.parse.quote keeps with
  safe='/ ? = & [ ]'. The token must be computed on the RAW signed string;
  only the URL we transmit is encoded."
  [s]
  (def out @"")
  (each b s
    (if (or (and (>= b 48) (<= b 57))            # 0-9
            (and (>= b 65) (<= b 90))            # A-Z
            (and (>= b 97) (<= b 122))           # a-z
            (= b 45) (= b 46) (= b 95) (= b 126) # - . _ ~
            (= b 47) (= b 63) (= b 61) (= b 38)  # / ? = &
            (= b 91) (= b 93))                    # [ ]
      (buffer/push-byte out b)
      (do
        (buffer/push-byte out 37)                 # %
        (buffer/push-byte out (get comix/hex-digits (brshift b 4)))
        (buffer/push-byte out (get comix/hex-digits (band b 15))))))
  (string out))

(defn- comix/handle-body [body callback]
  (var parsed nil)
  (var err nil)
  (try
    (let [obj (json/value/decode body)]
      (if (and (table? obj) (has-key? obj :e) (= 1 (length obj)))
        (let [txt (comix/decrypt (string (get obj :e)))]
          (set parsed (json/value/decode txt)))
        (set parsed obj)))
    ([e _] (set err (string "comix.to response: " e))))
  (cond
    err
    (callback nil err)

    (and (or (table? parsed) (struct? parsed))
         (not (nil? (get parsed :status)))
         (not= "ok" (string (get parsed :status))))
    (let [msg (get parsed :message)]
      (callback nil (if (and (string? msg) (not (empty? msg)))
                        msg
                        (string (or (get parsed :status) "comix.to error")))))

    true
    (callback parsed nil)))

(defn comix/api
  "GET a comix.to v1 API path; calls (callback result err).
  PAIRS is an array of `[key value]` tuples; keys are sorted before signing."
  [path pairs callback]
  (comix/with-key
    (fn [key-err]
      (if key-err
        (callback nil (string "comix.to key: " key-err))
        (let [signed (comix/signed-url path pairs)
              sep (if (string/find "?" signed) "&_=" "?_=")
              url (string comix/api-base (comix/url-encode signed) sep (comix/token signed))]
          (defn send-request [attempt]
            (try
              (http/request/send
                {:method :get
                 :url url
                 :timeout-ms 30000
                 :headers @{"Accept" "application/json"
                            "User-Agent" comix/ua
                            "X-Requested-With" "XMLHttpRequest"
                            "Referer" "https://comix.to/"}
                 :on-done (fn [resp]
                            (def status (or (get resp :status) 0))
                            (def body (or (get resp :body) ""))
                            (if (and (= status 403)
                                     (string/find "key_retired" body)
                                     (= attempt 0))
                              (comix/refresh-key
                                (fn [err]
                                  (if err
                                    (callback nil (string "comix.to key: " err))
                                    (send-request 1))))
                              (if (or (< status 200) (>= status 300))
                                (callback nil (string "comix.to HTTP " status))
                                (comix/handle-body body callback))))
                 :on-error (fn [e] (callback nil (string "comix.to request: " e)))})
              ([e _] (callback nil (string "comix.to request: " e)))))
          (send-request 0))))))
# ---------------------------------------------------------------------------
# CBZ download and open
# ---------------------------------------------------------------------------

(defn- comix/open-cbz [path]
  (def open-fn (or commands/open-path (dyn :verso/open-path) doc/lifecycle/open))
  (open-fn path))

(defn- comix/cleanup-pages [chapter-dir entries]
  "Remove temporary page files once they are safely inside the CBZ."
  (each entry entries
    (try (os/rm (string chapter-dir "/" (get entry :name))) ([_ _] nil)))
  (try (os/rmdir chapter-dir) ([_ _] nil)))

(defn comix/download-chapter
  "Download chapter CID into a CBZ. Optional callback receives (path err).
  When SAVE-ONLY is true, save to :comix-download-dir without opening."
  [cid &opt callback save-only]
  (def cid-str (string cid))
  (comix/api
    (string "/chapters/" cid-str)
    @[["v" 0] ["w" 0]]
    (fn [obj err]
      (if err
        (do
          (ui/notification/send :error (string "comix.to chapter: " err))
          (when callback (callback nil err)))
        (let [result (or (get obj :result) @{})
              pages (get (or (get result :pages) @{}) :items @[])
              rid (string (or (get result :id) cid-str))]
          (if (empty? pages)
            (do
              (ui/notification/send :error "comix.to: chapter has no pages")
              (when callback (callback nil "chapter has no pages")))
            (do
              (def dir (if save-only
                         (comix/expand-dir (get-opt :comix-download-dir "~/Downloads/comix"))
                         (comix/cache-dir)))
              (comix/ensure-dir dir)
              (def num (string/replace-all "." "_"
                                           (string (or (get result :number) "0"))))
              (def cbz (string dir "/chapter_" rid "_" num ".cbz"))
              (if (comix/file-exists? cbz)
                (do
                  (if save-only
                    (ui/notification/send :info (string "comix.to chapter saved: " cbz)
                               {:timeout-ms 2500})
                    (do
                      (ui/notification/send :info (string "Opening cached comix.to chapter " rid)
                                 {:timeout-ms 2000})
                      (comix/open-cbz cbz)))
                  (when callback (callback cbz nil)))
                (let [chapter-dir (string dir "/" rid)
                      entries @[]
                      opt-parallel (get-opt :comix-parallelism 8)
                      parallel (min (if (number? opt-parallel) (max 1 (math/floor opt-parallel)) 8)
                                    (length pages))]
                  (comix/ensure-dir chapter-dir)
                  # Pre-build entries and request specs in page order: completion
                  # order must not affect the order of images inside the CBZ.
                  (def requests @[])
                  (loop [i :range [1 (+ 1 (length pages))]]
                    (def url (string (or (get (pages (- i 1)) :url) "")))
                    (def name (string (comix/pad4 i) (comix/page-ext url)))
                    (def path (string chapter-dir "/" name))
                    (array/push entries @{:name name :path path})
                    # Image CDNs reject browser-like Accept headers, so send
                    # only a browser UA (the batch helper injects no headers).
                    (array/push requests @{:method "GET"
                                           :url url
                                           :output-path path
                                           :timeout-ms 120000
                                           :headers @{"User-Agent" comix/ua}}))
                  (defn finish-zip []
                    (def tmp (string cbz ".part"))
                    (zip/archive/create tmp entries
                      (fn [_res zerr]
                        (if zerr
                          (do
                            (ui/notification/send :error (string "comix.to CBZ: " zerr))
                            (comix/cleanup-pages chapter-dir entries)
                            (when callback (callback nil zerr)))
                          (let [renamed?
                                (try
                                  (do (os/rename tmp cbz) true)
                                  ([e _]
                                   (def msg (string "comix.to cache rename: " e))
                                   (ui/notification/send :error msg)
                                   (comix/cleanup-pages chapter-dir entries)
                                   (when callback (callback nil msg))
                                   false))]
                            (when renamed?
                              (comix/cleanup-pages chapter-dir entries)
                              (if save-only
                                (ui/notification/send :info
                                           (string "comix.to chapter saved: " cbz)
                                           {:timeout-ms 2500})
                                (do
                                  (ui/notification/send :info
                                             (string/format "comix.to: opened %d pages"
                                                            (length entries))
                                             {:timeout-ms 2500})
                                  (comix/open-cbz cbz)))
                              (when callback (callback cbz nil))))))))
                  # Native curl_multi transfers with an independent retry
                  # budget per page. Site specifics stay in Janet; the helper
                  # only knows URLs, output paths and limits.
                  # One start notification; progress is shown by the frame's
                  # progress bar, filled with the theme's orange (:base09).
                  (def fid (frame/window/current))
                  (def pal (theme/palette))
                  (defn progress-color []
                    (when fid
                      (ui/progress/colors-set fid (pal :base02) (pal :base09) (pal :base09))))
                  (defn progress-reset []
                    (when fid
                      (ui/progress/set fid 0.0)
                      (ui/progress/colors-set fid (pal :base02) (pal :base0B) (pal :base07))))
                  (progress-color)
                  (ui/notification/send :info
                             (string/format "Downloading %d comix.to pages"
                                            (length pages))
                             {:timeout-ms 2000})
                  (http/request-batch requests
                    {:parallel parallel
                     :retries (get-opt :comix-retries 3)
                     :retry-delay-ms 300
                     :on-progress (fn [done total]
                                    (when fid
                                      (ui/progress/set fid (/ done total))))
                     :on-done (fn [results]
                                (var first-err nil)
                                (each r results
                                  (when (and (nil? first-err) (get r :error))
                                    (set first-err (string "comix.to page: " (get r :error)))))
                                (progress-reset)
                                (if first-err
                                  (do
                                    (ui/notification/send :error first-err)
                                    (comix/cleanup-pages chapter-dir entries)
                                    (when callback (callback nil first-err)))
                                  (finish-zip)))
                     :on-error (fn [e]
                                 (progress-reset)
                                 (def msg (string "comix.to batch: " e))
                                 (ui/notification/send :error msg)
                                 (comix/cleanup-pages chapter-dir entries)
                                 (when callback (callback nil msg)))}))))))))))

(defn- comix/chapters-picker [hid title &opt save-only]
  (ui/notification/send :info (string "Fetching comix.to chapters: " (or title hid))
             {:timeout-ms 2000})
  (comix/api
    (string "/manga/" hid "/chapters")
    @[["page" 1]
      ["limit" (get-opt :comix-chapter-limit 100)]
      ["order[number]" "desc"]
      ["v" 0]
      ["w" 0]]
    (fn [obj err]
      (if err
        (ui/notification/send :error (string "comix.to chapters: " err))
        (let [items (get (or (get obj :result) @{}) :items @[])]
          (if (empty? items)
            (ui/notification/send :info "No comix.to chapters found")
            (comix/pick
              (map (fn [c]
                     (def num (string (or (get c :number) "?")))
                     (def nm (string (or (get c :name) "")))
                     (def grp (string (or (get (or (get c :group) @{}) :name) "")))
                     @{:title (string "Ch. " num (if (empty? nm) "" (string " - " nm)))
                       :sub grp
                       :meta (string (or (get c :createdAtFormatted) ""))
                       :cid (string (or (get c :id) ""))
                       :number num})
                   items)
              "Select a comix.to chapter"
              (fn [sel]
                (cond
                  (and (bytes? sel) (comix/digits-only? (string sel)))
                  (comix/download-chapter (string sel) nil save-only)

                  (or (table? sel) (struct? sel))
                  (when-let [cid (get sel :cid)]
                    (unless (empty? cid) (comix/download-chapter cid nil save-only)))

                  true nil)))))))))

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

(defcmd comix/search "Search comix.to, pick a title and chapter, and open it as CBZ" []
  (overlay/session/open
    {:mode :picker
     :preset :compact
     :placeholder "Search comix.to"
     :items @[]
     :on-select (fn [sel]
                  (def q (string/trim (if (string? sel) sel (get sel :title ""))))
                  (unless (empty? q)
                    (ui/notification/send :info (string "Searching comix.to: " q) {:timeout-ms 2000})
                    (comix/api
                      "/manga"
                      @[["content_rating[0]" "safe"]
                        ["content_rating[1]" "suggestive"]
                        ["keyword" q]
                        ["limit" (get-opt :comix-search-limit 20)]
                        ["order[relevance]" "desc"]
                        ["page" 1]]
                      (fn [obj err]
                        (if err
                          (ui/notification/send :error (string "comix.to search: " err))
                          (let [items (get (or (get obj :result) @{}) :items @[])]
                            (if (empty? items)
                              (ui/notification/send :info "No comix.to results")
                              (comix/pick
                                (map (fn [m]
                                       (def hid (string (or (get m :hid) "")))
                                       (def raw-score (get m :ratedAvg))
                                       (def score (if (number? raw-score) raw-score 0))
                                       @{:title (string (or (get m :title) hid))
                                         :sub (string (or (get m :type) ""))
                                         :meta (string/format "%.2f" score)
                                         :hid hid})
                                     items)
                                "Select a comix.to title"
                                (fn [sel2]
                                  (when-let [hid (get sel2 :hid)]
                                    (unless (empty? hid)
                                      (comix/chapters-picker hid (get sel2 :title)))))))))))))}))

(defcmd comix/open-url "Open a comix.to title/chapter URL or a chapter id" []
  (overlay/session/open
    {:mode :picker
     :preset :compact
     :placeholder "comix.to URL or chapter id"
     :items @[]
     :on-select (fn [sel]
                  (def raw (string/trim (if (string? sel) sel (get sel :title ""))))
                  (unless (empty? raw)
                    (if-let [cid (comix/chapter-in-url raw)]
                      (comix/download-chapter cid)
                      (cond
                        (string/find "/title/" raw)
                        (comix/chapters-picker (comix/hid-from-url raw) raw)

                        (comix/digits-only? raw)
                        (comix/download-chapter raw)

                        true
                        (ui/notification/send :error "Not a comix.to URL or chapter id")))))}))

# Standalone/REPL entry point: `verso -e '(comix/download-to "6024431")'`.
(defn comix/download-to [cid &opt callback]
  (comix/download-chapter cid callback true))

(defcmd comix/download-only "Download a comix.to chapter to the download folder without opening" []
  (overlay/session/open
    {:mode :picker
     :preset :compact
     :placeholder "comix.to URL or chapter id (download only)"
     :items @[]
     :on-select (fn [sel]
                  (def raw (string/trim (if (string? sel) sel (get sel :title ""))))
                  (unless (empty? raw)
                    (if-let [cid (comix/chapter-in-url raw)]
                      (comix/download-chapter cid nil true)
                      (cond
                        (string/find "/title/" raw)
                        (comix/chapters-picker (comix/hid-from-url raw) raw true)
                        (comix/digits-only? raw)
                        (comix/download-chapter raw nil true)
                        true
                        (ui/notification/send :error "Not a comix.to URL or chapter id")))))}))
