# runtime/plugins/ocr.janet — Tesseract 5.5.4 + Leptonica Asynchronous OCR Plugin

(import commands :prefix "")
(import config :prefix "")
(import log :prefix "")

(defn- cur-buf []
  (when-let [fid (frame/window/current)
             pid (frame/focus/pane fid)]
    (pane/buffer/get pid)))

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
  (ui/popover/show bid bbox
    {:page page
     :markup true
     :text markup
     :max-w 620}))

(defn- execute-region-ocr [bid p r]
  (def lang (or (get-opt :ocr-language) "eng"))
  (ui/notification/send :info (string/format "Running OCR region on page %d (%s)..." p lang) {:timeout-ms 1200})
  (ocr/region/run bid p r lang
    (fn [res]
      (if-let [err (res :error)]
        (ui/notification/send :error (string "OCR region failed: " err))
        (let [txt (string/trim (or (res :text) ""))]
          (when (not (empty? txt)) (input/clipboard/set txt))
          (log/append :info (string/format "OCR region p.%d: %d chars" p (length txt)))
          (ui/notification/send :info (string/format "OCR region: %d chars copied" (length txt)))
          (show-ocr-popover bid r p (string/format "OCR Region · Page %d" p) txt))))))

(defcmd ocr/run-page "Run Tesseract OCR on current document page" []
  (when-let [bid (cur-buf)
             _is-doc (= (buf/state/type bid) :document)
             info (doc/state/info bid)]
    (def page (info :page))
    (def lang (or (get-opt :ocr-language) "eng"))
    (ui/notification/send :info (string/format "Running OCR on page %d (%s)..." page lang) {:timeout-ms 1500})
    (ocr/page/run bid page lang
      (fn [res]
        (if-let [err (res :error)]
          (ui/notification/send :error (string "OCR failed: " err))
          (let [txt (string/trim (or (res :text) ""))]
            (when (not (empty? txt))
              (input/clipboard/set txt))
            (ui/notification/send :info (string/format "OCR page %d: %d chars copied" page (length txt)))
            (show-ocr-popover bid [40 70 200 90] page (string/format "OCR · Page %d" page) txt)))))))

(defcmd ocr/run-region "Select a page region interactively (or pass page/bbox) and OCR with Tesseract" [&opt page bbox]
  (when-let [bid (cur-buf)
             _is-doc (= (buf/state/type bid) :document)]
    (if (and page bbox)
      (execute-region-ocr bid page bbox)
      (do
        (doc/region/cancel bid)
        (if (doc/region/select bid (fn [rbid rpage rbbox]
                                     (execute-region-ocr rbid rpage rbbox)))
          (ui/notification/send :info "Drag a region to OCR (ESC / Right-click to cancel)" {:timeout-ms 2500})
          (ui/notification/send :warn "Unable to start OCR region selection" {:timeout-ms 1500}))))))

(defcmd ocr/run-document "Run Tesseract OCR across full document into FTS5 index" []
  (when-let [bid (cur-buf)
             _is-doc (= (buf/state/type bid) :document)]
    (def lang (or (get-opt :ocr-language) "eng"))
    (ui/notification/send :info (string "Starting full-document OCR (" lang ")..."))
    (ocr/document/run bid lang
      (fn [count]
        (ui/notification/send :info (string/format "Full OCR complete: %d pages indexed" count))))))
