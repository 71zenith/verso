# runtime/plugins/comix.janet — comix.to reader plugin (signed API + CBZ download)
#
# All site logic lives here in Janet; the native side only supplies generic
# crypto/hash/sha256, encoding/base64/*, http/request/send and zip/archive/create helpers.

(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")

# ---------------------------------------------------------------------------
# Key material (1088 bytes derived from comix.to's client bundle)
# ---------------------------------------------------------------------------

(def comix/key-b64
  "ZzMmlMEANFXj07QYf9xJfECU+HzmmCY99az0TlJUcmQ44Gw7iJXeDqPbYrNJRv8TmSZ6zwEp7496DP0qzbbwlECGTXYdU85Ggl+IOWeEyfrQlJGSQZNyluBeNOhMBbPizz6UW/srnWXX52nM2OoNGxqC7xiq8BvcB8a0r1m6RQc6LVTBeQoWNYz5C9LMwsBqImXV89Qpe2JKYS5I1WAKaMqcnzmWO55wPoj54K8n9HbdVUQRdR2+0lcnxCU4F+Fi8iriMfy/ysmDwQRoEtX9wcDPDKICplOtBYoGlFZuDC6ZzYVyeQCLfiOWbNTd+vGRhs4ilSZTBCSUGTOMY4/f6Otl7ysuxKUACF+jqj5kxWnSCC2htjPUZexh3UDrotV+76iJ+KNI0JzgPUQuPrAHkJBfIE9dHL3+7iF0H8rxDiNT2mxvlzFarZ8Dtn6MwgPB4CGoRgsk6/Um0IC2yUMzZzec1i/My2HF/BLYGEGwZFX5a/HBi1kfsWL1jX8X2g1hD4mtA6oeckV1VGkGAJbMNkjXZvFjaTf7g0LgJgckZpiJYeIeVmlGLujeDvKrd06LX2+4JC8HIyyQFdKDdG/SWht66xSlFkVgI1s7DZMe0utqyTXXTFpqQc2yRL6EP4vkXf/hQhGhn06t4k8Lyn3QNp/al/CKkJk8f6u7PTOad8Fl6s6kTTSPOIJHzxYbY/abWqdcTZJSQXCbvYj7IYlSLxnpxH+QY//h+61iuTAD6JmnqSNZGvi2+WBlSDfXWgm/27P+vPecnbM4wtAKbDYhPwuNXDk9SsClQqa1VC8Ir3MAznejiKbAKjlkMWWrFMU0UDdaWLm6ZbeAtU0GYuts0CReHJHmYCvLI42yBV/w4tlHnOtPQeFhv8lQWpnLhbLIUH0SdB2DxYq/kjVPHWoahydJ9dRQlYqAehdhnYItay+VdMuTlIsPJHmc3bqU92NxfOF7qFEImWbEbF4Sn4D81mUW2mkxzFufOaQkgDOWEi5UlnNfwXxb7LpUJ9fuZYB08MWfAUNPPKd3bbMP3UL2X1IedVvMMtQ16SvZpPVvLPScpStG73D1iLtdhkLc+9IrQjRpAly2YJn5ZDQPCiIM6uHpeePmwloe3B6UsVT1Li6nzgtHMkAjRmJg/qdV3DyPH78bbEe08h1nFzr1y/4voGEJ8RhFgdAkAvUC2SavAz39fiGP2yMJUlUV6RQVL6SMhPBVBvR/JxlGxM+XAp0kitl4EtLLGRa51i8Ysx2ecCumHiKTpjdQB88JZgV0QkrePIi22lYvodKGUDkWX0ot9/BVxW2sTScd2V8iZLb0oezc8JD77vj6rUF2L8Z52z8KrJ9DUaP+TdRDHfF0fsmBXpg9F5y2tG/EmfXh2mvzxi+8cwlcbm0rAHqN9saF8QmBXHqmc4er5Mj2HntTPWPCA780f91ZExabmlud58RWKmw=")

(def comix/key (encoding/base64/decode comix/key-b64 {:alphabet :standard}))
(def comix/api-base "https://comix.to/api/v1")
(def comix/ua
  "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36")
(def comix/hex-digits "0123456789ABCDEF")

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
  (string "fnu." (string/slice encoded 0 16)))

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
  (def signed (comix/signed-url path pairs))
  (def sep (if (string/find "?" signed) "&_=" "?_="))
  (def url (string comix/api-base (comix/url-encode signed) sep (comix/token signed)))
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
                  (if (or (< status 200) (>= status 300))
                    (callback nil (string "comix.to HTTP " status))
                    (comix/handle-body (or (get resp :body) "") callback)))
       :on-error (fn [e] (callback nil (string "comix.to request: " e)))})
    ([e _] (callback nil (string "comix.to request: " e)))))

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
  "Download chapter CID into a cached CBZ and open it.
  Optional callback receives (path err)."
  [cid &opt callback]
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
              (def dir (comix/cache-dir))
              (comix/ensure-dir dir)
              (def num (string/replace-all "." "_"
                                           (string (or (get result :number) "0"))))
              (def cbz (string dir "/chapter_" rid "_" num ".cbz"))
              (if (comix/file-exists? cbz)
                (do
                  (ui/notification/send :info (string "Opening cached comix.to chapter " rid)
                             {:timeout-ms 2000})
                  (comix/open-cbz cbz)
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
                    (array/push requests @{:method :get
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
                              (ui/notification/send :info
                                         (string/format "comix.to: opened %d pages"
                                                        (length entries))
                                         {:timeout-ms 2500})
                              (comix/open-cbz cbz)
                              (when callback (callback cbz nil))))))))
                  # Native curl_multi transfers with an independent retry
                  # budget per page. Site specifics stay in Janet; the helper
                  # only knows URLs, output paths and limits.
                  (ui/notification/send :info
                             (string/format "Downloading %d comix.to pages (%d at a time, %d retries)"
                                            (length pages) parallel (get-opt :comix-retries 3))
                             {:timeout-ms 2500})
                  (http/request-batch requests
                    {:parallel parallel
                     :retries (get-opt :comix-retries 3)
                     :retry-delay-ms 300
                     # Image CDNs rate-limit impersonated TLS fingerprints;
                     # plain libcurl with only our UA is both faster and reliable.
                     :impersonate false
                     :on-done (fn [results]
                                (var first-err nil)
                                (each r results
                                  (when (and (nil? first-err) (get r :error))
                                    (set first-err (string "comix.to page: " (get r :error)))))
                                (if first-err
                                  (do
                                    (ui/notification/send :error first-err)
                                    (comix/cleanup-pages chapter-dir entries)
                                    (when callback (callback nil first-err)))
                                  (finish-zip)))
                     :on-error (fn [e]
                                 (def msg (string "comix.to batch: " e))
                                 (ui/notification/send :error msg)
                                 (comix/cleanup-pages chapter-dir entries)
                                 (when callback (callback nil msg)))}))))))))))

(defn- comix/chapters-picker [hid title]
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
                  (comix/download-chapter (string sel))

                  (or (table? sel) (struct? sel))
                  (when-let [cid (get sel :cid)]
                    (unless (empty? cid) (comix/download-chapter cid)))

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
