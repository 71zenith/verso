# runtime/plugins/ocr.janet — Tesseract 5.5.4 + Leptonica Asynchronous OCR Plugin

(import commands :prefix "")
(import config :prefix "")
(import log :prefix "")

(defn- cur-buf []
  (when-let [fid (frame/current)
             pid (frame/active-pane fid)]
    (pane/get-buf pid)))

(defn- pango-esc [s]
  (->> (string (or s ""))
       (string/replace-all "&" "&amp;")
       (string/replace-all "<" "&lt;")
       (string/replace-all ">" "&gt;")))

(defn- show-ocr-popover [bid bbox page hdr-label txt]
  (def pal (theme/palette))
  (def body (if (empty? txt) "(No text recognized)" txt))
  (def markup
    (string "<span foreground=\"" (pal :base06) "\"><b>" (pango-esc hdr-label) "</b></span>  "
            "<span foreground=\"" (pal :base04) "\">· " (length txt) " chars copied</span>\n\n"
            "<span foreground=\"" (pal :base05) "\">" (pango-esc body) "</span>"))
  (ui/popover-show bid bbox
    {:page page
     :markup true
     :text markup
     :max-w 620}))

(defn- execute-region-ocr [bid p r]
  (def lang (or (get-opt :ocr-language) "eng"))
  (ui/notify :info (string/format "Running OCR region on page %d (%s)..." p lang) {:timeout-ms 1200})
  (ocr/region bid p r lang
    (fn [res]
      (if-let [err (res :error)]
        (ui/notify :error (string "OCR region failed: " err))
        (let [txt (string/trim (or (res :text) ""))]
          (when (not (empty? txt)) (input/clipboard-set txt))
          (log/append :info (string/format "OCR region p.%d: %d chars" p (length txt)))
          (ui/notify :info (string/format "OCR region: %d chars copied" (length txt)))
          (show-ocr-popover bid r p (string/format "OCR Region · Page %d" p) txt))))))

(defcmd ocr/run-page "Run Tesseract OCR on current document page" []
  (when-let [bid (cur-buf)
             _is-doc (= (buf/type bid) :document)
             info (doc/info bid)]
    (def page (info :page))
    (def lang (or (get-opt :ocr-language) "eng"))
    (ui/notify :info (string/format "Running OCR on page %d (%s)..." page lang) {:timeout-ms 1500})
    (ocr/page bid page lang
      (fn [res]
        (if-let [err (res :error)]
          (ui/notify :error (string "OCR failed: " err))
          (let [txt (string/trim (or (res :text) ""))]
            (when (not (empty? txt))
              (input/clipboard-set txt))
            (ui/notify :info (string/format "OCR page %d: %d chars copied" page (length txt)))
            (show-ocr-popover bid [40 70 200 90] page (string/format "OCR · Page %d" page) txt)))))))

(defcmd ocr/run-region "Select a page region interactively (or pass page/bbox) and OCR with Tesseract" [&opt page bbox]
  (when-let [bid (cur-buf)
             _is-doc (= (buf/type bid) :document)]
    (if (and page bbox)
      (execute-region-ocr bid page bbox)
      (do
        (doc/cancel-region-select bid)
        (if (doc/select-region bid (fn [rbid rpage rbbox]
                                     (execute-region-ocr rbid rpage rbbox)))
          (ui/notify :info "Drag a region to OCR (ESC / Right-click to cancel)" {:timeout-ms 2500})
          (ui/notify :warn "Unable to start OCR region selection" {:timeout-ms 1500}))))))

(defcmd ocr/run-document "Run Tesseract OCR across full document into FTS5 index" []
  (when-let [bid (cur-buf)
             _is-doc (= (buf/type bid) :document)]
    (def lang (or (get-opt :ocr-language) "eng"))
    (ui/notify :info (string "Starting full-document OCR (" lang ")..."))
    (ocr/document bid lang
      (fn [count]
        (ui/notify :info (string/format "Full OCR complete: %d pages indexed" count))))))
