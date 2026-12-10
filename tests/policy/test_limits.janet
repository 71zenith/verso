# tests/policy/test_limits.janet — U2d-lite C++ resource limits & lowerable policy clamps.

(defn- pump-until
  [pred &opt max-ms]
  (def limit-ms (or max-ms 1500))
  (def start (os/clock))
  (var done (pred))
  (while (and (not done) (< (* 1000.0 (- (os/clock) start)) limit-ms))
    (try (test/events/drain) ([_ _] nil))
    (os/sleep 0.005)
    (try (test/events/drain) ([_ _] nil))
    (set done (pred)))
  done)

(defn- hex->bytes
  [hex]
  (def buf @"")
  (var i 0)
  (while (< i (length hex))
    (buffer/push-byte buf (scan-number (string "0x" (string/slice hex i (+ i 2)))))
    (+= i 2))
  (string buf))

(defn- u16le [n]
  (string/from-bytes (band n 0xff) (band (brshift n 8) 0xff)))

(defn- u32le [n]
  (def b0 (math/floor (% n 256)))
  (def b1 (math/floor (% (/ n 256) 256)))
  (def b2 (math/floor (% (/ n 65536) 256)))
  (def b3 (math/floor (% (/ n 16777216) 256)))
  (string/from-bytes b0 b1 b2 b3))

(defn- write-single-entry-zip!
  "Write a minimal spec-valid single-entry ZIP file to PATH."
  [path entry-name comp-data method uncomp-size crc32]
  (def nlen (length entry-name))
  (def clen (length comp-data))
  # Local File Header (30 bytes + entry-name + comp-data)
  (def lfh
    (string
      "\x50\x4b\x03\x04"
      (u16le 20) (u16le 0) (u16le method)
      (u16le 0) (u16le 0)
      (u32le crc32) (u32le clen) (u32le uncomp-size)
      (u16le nlen) (u16le 0)
      entry-name
      comp-data))
  (def cd-offset (length lfh))
  # Central Directory Header (46 bytes + entry-name)
  (def cdh
    (string
      "\x50\x4b\x01\x02"
      (u16le 20) (u16le 20) (u16le 0) (u16le method)
      (u16le 0) (u16le 0)
      (u32le crc32) (u32le clen) (u32le uncomp-size)
      (u16le nlen) (u16le 0) (u16le 0)
      (u16le 0) (u16le 0) (u32le 0) (u32le 0)
      entry-name))
  (def cd-size (length cdh))
  # End of Central Directory (22 bytes)
  (def eocd
    (string
      "\x50\x4b\x05\x06"
      (u16le 0) (u16le 0) (u16le 1) (u16le 1)
      (u32le cd-size) (u32le cd-offset) (u16le 0)))
  (spit path (string lfh cdh eocd)))

(deftest limits/json-depth-and-size-and-ceiling-clamps
  (def orig-json (get-opt :limits/json-max-bytes 33554432))
  (def orig-http (get-opt :limits/http-max-bytes 536870912))
  (defer (do
           (set-opt :limits/json-max-bytes orig-json)
           (set-opt :limits/http-max-bytes orig-http))
    # Depth 64 succeeds; depth 65 raises typed :limit error
    (def ok64 (string (string/repeat "[" 64) "1" (string/repeat "]" 64)))
    (testing/assert (indexed? (json/value/decode ok64)) "depth 64 JSON decodes cleanly")

    (def bad65 (string (string/repeat "[" 65) "1" (string/repeat "]" 65)))
    (var depth-err nil)
    (try
      (json/value/decode bad65)
      ([err] (set depth-err err)))
    (testing/assert (or (table? depth-err) (struct? depth-err)) "depth 65 raises typed error")
    (testing/assert-eq (get depth-err :category) :limit)
    (testing/assert-eq (get depth-err :kind) :json-depth)

    # Lowering :limits/json-max-bytes tightens enforcement
    (set-opt :limits/json-max-bytes 64)
    (testing/assert-eq (get (sys/limits/get) :json-max-bytes) 64)
    (def big-str (string "\"" (string/repeat "x" 128) "\""))
    (var sz-err nil)
    (try
      (json/value/decode big-str)
      ([err] (set sz-err err)))
    (testing/assert (or (table? sz-err) (struct? sz-err)) "oversized JSON string throws typed error")
    (testing/assert-eq (get sz-err :category) :limit)
    (testing/assert-eq (get sz-err :kind) :json-size)

    # Raising above hard ceilings clamps at 32 MiB / 512 MiB
    (set-opt :limits/json-max-bytes 999999999)
    (testing/assert (<= (get-opt :limits/json-max-bytes) 33554432))
    (sys/limits/set @{:json-max-bytes 999999999})
    (testing/assert (<= (get (sys/limits/get) :json-max-bytes) 33554432))

    (set-opt :limits/http-max-bytes 4096)
    (testing/assert-eq (get (sys/limits/get) :http-max-bytes) 4096)
    (set-opt :limits/http-max-bytes 9999999999)
    (testing/assert (<= (get-opt :limits/http-max-bytes) 536870912))
    (sys/limits/set @{:http-max-bytes 9999999999})
    (testing/assert (<= (get (sys/limits/get) :http-max-bytes) 536870912))

    # Fixed HTTP limits visible via sys/limits/get
    (def lims (sys/limits/get))
    (testing/assert-eq (get lims :json-max-depth) 64)
    (testing/assert-eq (get lims :http-max-redirects) 10)
    (testing/assert-eq (get lims :http-connect-timeout-ms) 30000)
    (testing/assert-eq (get lims :http-total-timeout-ms) 120000)))

(deftest limits/zip-traversal-ratio-and-image-100mp
  (def tag (string (os/time) "-" (math/floor (* 1000 (os/clock)))))
  (def trav-cbz (string "/tmp/verso_u2d_trav_" tag ".cbz"))
  (def bomb-cbz (string "/tmp/verso_u2d_bomb_" tag ".cbz"))
  (def huge-img (string "/tmp/verso_u2d_huge_" tag ".ppm"))
  (defer (do
           (each p [trav-cbz bomb-cbz huge-img]
             (try (os/rm p) ([_ _] nil))))
    # 1. ZIP path traversal rejected on CBZ open
    (write-single-entry-zip! trav-cbz "../evil.png" "PNG" 0 3 0x0)
    (var trav-err nil)
    (try
      (doc/lifecycle/open trav-cbz)
      ([err] (set trav-err err)))
    (testing/assert (not (nil? trav-err)) "CBZ traversal archive rejected")
    (testing/assert (not (nil? (string/find "unsafe path" (string trav-err))))
                    (string "traversal error reported cleanly: " trav-err))

    # 2. ZIP 100x compression ratio bomb rejected (204,800 zero bytes in 215 compressed bytes ~ 952x)
    (def def-bytes
      (hex->bytes
        (string
          "edc1010d000000c2a0f74f6d0f07140000000000000000000000000000000000"
          "0000000000000000000000000000000000000000000000000000000000000000"
          "0000000000000000000000000000000000000000000000000000000000000000"
          "0000000000000000000000000000000000000000000000000000000000000000"
          "0000000000000000000000000000000000000000000000000000000000000000"
          "0000000000000000000000000000000000000000000000000000000000000000"
          "0000000000000000000000000000000000000000004f06")))
    (write-single-entry-zip! bomb-cbz "01.png" def-bytes 8 204800 0xd5374f3f)
    (var bomb-err nil)
    (try
      (doc/lifecycle/open bomb-cbz)
      ([err] (set bomb-err err)))
    (testing/assert (not (nil? bomb-err)) "CBZ >100x compression ratio archive rejected")
    (testing/assert (not (nil? (string/find "ratio" (string bomb-err))))
                    (string "ratio limit error reported: " bomb-err))

    # 3. Crafted 20000x10000 (200 MP > 100 MP) PPM header rejected cleanly by img/texture/load
    (spit huge-img "P6\n20000 10000\n255\n\x00\x00\x00")
    (var img-done false)
    (var img-tex nil)
    (var img-err nil)
    (img/texture/load huge-img @{}
      (fn [tex extra]
        (set img-tex tex)
        (set img-err extra)
        (set img-done true)))
    (testing/assert (pump-until (fn [] img-done) 1000) "oversized image load settles")
    (testing/assert (nil? img-tex) "200 MP image texture rejected")
    (testing/assert (not (nil? (string/find "100 MP" (string img-err))))
                    (string "100 MP image limit reported cleanly: " img-err))))

(deftest limits/search-results-and-clipboard-ring
  (def orig-search (get-opt :search/max-results 5000))
  (def orig-clip (get-opt :limits/clipboard-ring-max 1000))
  (defer (do
           (set-opt :search/max-results orig-search)
           (set-opt :limits/clipboard-ring-max orig-clip))
    # 1. Search results cap (lowerable + clamped at 5000)
    (set-opt :search/max-results 1)
    (testing/assert-eq (get (sys/limits/get) :search-max-results) 1)
    (set-opt :search/max-results 999999)
    (testing/assert (<= (get-opt :search/max-results) 5000))
    (sys/limits/set @{:search-max-results 999999})
    (testing/assert (<= (get (sys/limits/get) :search-max-results) 5000))

    (def pdf-path (string (os/cwd) "/build/test_fixtures/sample.pdf"))
    (when (= :file ((or (os/stat pdf-path) {}) :mode))
      (set-opt :search/max-results 1)
      (def bid (doc/lifecycle/open pdf-path))
      (defer (try (buf/lifecycle/destroy bid) ([_ _] nil))
        (var hits-got nil)
        (doc/search/run bid "Page" @{:max-results 1}
          (fn [hits] (set hits-got hits)))
        (testing/assert (pump-until (fn [] (not (nil? hits-got))) 1500) "search completes")
        (testing/assert (<= (length hits-got) 1)
                        (string "search results capped to <= 1, got " (length hits-got)))))

    # 2. Clipboard ring cap (lowerable + clamped at 1000)
    (set-opt :limits/clipboard-ring-max 3)
    (for i 0 5
      (clipboard/ring/record (string "u2d-clip-entry-" i)))
    (def cnt-rows (db/sql/query "SELECT COUNT(*) AS n FROM clipboard_ring;"))
    (def cnt (get (first cnt-rows) :n))
    (testing/assert (<= cnt 3) (string "clipboard_ring pruned to <= 3 rows, got " cnt))
    (set-opt :limits/clipboard-ring-max 50000)
    (testing/assert (<= (get-opt :limits/clipboard-ring-max) 1000))))
