# runtime/plugins/ocr.janet — Tesseract 5.5.4 + Leptonica Asynchronous OCR Plugin

(import commands :prefix "")
(import config :prefix "")
(import log :prefix "")

(defn- cur-buf []
  (when-let [fid (frame/current)
             pid (frame/active-pane fid)]
    (pane/get-buf pid)))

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
            (ui/popover-show bid [40 70 200 90]
              {:page page
               :text (if (empty? txt) "(No text recognized)" txt)
               :max-w 500})))))))

(defcmd ocr/run-region "Run Tesseract OCR on explicit page region" [&opt page bbox]
  (when-let [bid (cur-buf)
             _is-doc (= (buf/type bid) :document)]
    (def info (doc/info bid))
    (def p (or page (when info (info :page)) 1))
    (def r (or bbox [40 40 360 180]))
    (def lang (or (get-opt :ocr-language) "eng"))
    (ocr/region bid p r lang
      (fn [res]
        (if-let [err (res :error)]
          (ui/notify :error (string "OCR region failed: " err))
          (let [txt (string/trim (or (res :text) ""))]
            (when (not (empty? txt)) (input/clipboard-set txt))
            (ui/notify :info (string/format "OCR region: %d chars copied" (length txt)))
            (ui/popover-show bid r {:page p :text txt :max-w 460})))))))

(defcmd ocr/run-document "Run Tesseract OCR across full document into FTS5 index" []
  (when-let [bid (cur-buf)
             _is-doc (= (buf/type bid) :document)]
    (def lang (or (get-opt :ocr-language) "eng"))
    (ui/notify :info (string "Starting full-document OCR (" lang ")..."))
    (ocr/document bid lang
      (fn [count]
        (ui/notify :info (string/format "Full OCR complete: %d pages indexed" count))))))
