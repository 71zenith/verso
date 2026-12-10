# runtime/plugins/ocr.janet — Tesseract 5.5.4 + Leptonica Asynchronous OCR Plugin
(import core/async :prefix "")
(import core/commands :prefix "")
(import core/config :prefix "")
(import core/scope :prefix "")
(import ui/log :prefix "")
(import core/util :prefix "")
(import workspace/clipboard :prefix "")

(defn- cur-buf []
  (when-let [fid (frame/window/current) pid (frame/focus/pane fid)]
    (pane/buffer/get pid)))

(defn- ocr/context-current? [bid page]
  # Results may only be applied to the buffer + page captured at dispatch.
  # A page turn, buffer switch or close during OCR must not copy text into a
  # different context; failures are silent (no UI side effects at all).
  (and (= (cur-buf) bid)
       (try (and (= (buf/state/type bid) :document)
                 (when-let [info (doc/state/info bid)] (= (info :page) page)))
            ([_ _] false))))

(defn- show-ocr-popover [bid bbox page hdr-label txt]
  (def pal (theme/palette))
  (def body (if (empty? txt) "(No text recognized)" txt))
  (def markup
    (string "<span foreground=\"" (pal :base06) "\"><b>" (util/pango-escape hdr-label) "</b></span>  "
            "<span foreground=\"" (pal :base04) "\">· " (length txt) " chars copied</span>\n\n"
            "<span foreground=\"" (pal :base05) "\">" (util/pango-escape body) "</span>"))
  (ui/popover/show bid bbox {:page page :markup true :text markup :max-w 620}))

(defn- execute-region-ocr [bid p r]
  (def lang (or (get-opt :ocr/language) "eng"))
  (ui/notification/send :info (string/format "Running OCR region on page %d (%s)..." p lang) {:timeout-ms 1200})
  (async/run
    @{:name (string "ocr-region:" bid ":" p)
      :scope (scope/ensure :buffer bid :global)
      :fn (fn [ctrl]
            (let [jid (ocr/region/run bid p r lang
                        (fn [res] ((ctrl :done) res)))]
              (when (number? jid) ((ctrl :attach-job) jid))))}
    (fn [ares]
      (when (and (ares :ok) (ocr/context-current? bid p))
        (let [res (ares :value)]
          (if-let [err (res :error)]
            (ui/notification/send :error (string "OCR region failed: " err))
            (let [txt (string/trim (or (res :text) ""))]
              (when (not (empty? txt)) (clipboard/set txt))
              (log/append :info (string/format "OCR region p.%d: %d chars" p (length txt)))
              (ui/notification/send :info (string/format "OCR region: %d chars copied" (length txt)))
              (show-ocr-popover bid r p (string/format "OCR Region · Page %d" p) txt))))))))

(defcmd ocr/run-page "Run Tesseract OCR on current document page" []
  (when-let [bid (cur-buf)
             _is-doc (= (buf/state/type bid) :document)
             info (doc/state/info bid)]
    (def page (info :page))
    (def lang (or (get-opt :ocr/language) "eng"))
    (ui/notification/send :info (string/format "Running OCR on page %d (%s)..." page lang) {:timeout-ms 1500})
    (async/run
      @{:name (string "ocr-page:" bid ":" page)
        :scope (scope/ensure :buffer bid :global)
        :fn (fn [ctrl]
              (let [jid (ocr/page/run bid page lang
                          (fn [res] ((ctrl :done) res)))]
                (when (number? jid) ((ctrl :attach-job) jid))))}
      (fn [ares]
        (when (and (ares :ok) (ocr/context-current? bid page))
          (let [res (ares :value)]
            (if-let [err (res :error)]
              (ui/notification/send :error (string "OCR failed: " err))
              (let [txt (string/trim (or (res :text) ""))]
                (when (not (empty? txt)) (clipboard/set txt))
                (ui/notification/send :info (string/format "OCR page %d: %d chars copied" page (length txt)))
                (show-ocr-popover bid [40 70 200 90] page (string/format "OCR · Page %d" page) txt)))))))))

(defcmd ocr/run-region "Select a page region interactively (or pass page/bbox) and OCR with Tesseract" [&opt page bbox]
  (when-let [bid (cur-buf) _is-doc (= (buf/state/type bid) :document)]
    (if (and page bbox)
      (execute-region-ocr bid page bbox)
      (do
        (doc/region/cancel bid)
        (if (doc/region/select bid (fn [rbid rpage rbbox] (execute-region-ocr rbid rpage rbbox)))
          (ui/notification/send :info "Drag a region to OCR (ESC / Right-click to cancel)" {:timeout-ms 2500})
          (ui/notification/send :warn "Unable to start OCR region selection" {:timeout-ms 1500}))))))

(defcmd ocr/run-document "Run Tesseract OCR across full document into FTS5 index" []
  (when-let [bid (cur-buf) _is-doc (= (buf/state/type bid) :document)]
    (def lang (or (get-opt :ocr/language) "eng"))
    (ui/notification/send :info (string "Starting full-document OCR (" lang ")..."))
    (async/run
      @{:name (string "ocr-doc:" bid)
        :scope (scope/ensure :buffer bid :global)
        :fn (fn [ctrl]
              (let [jid (ocr/document/run bid lang
                          (fn [res] ((ctrl :done) res)))]
                (when (number? jid) ((ctrl :attach-job) jid))))}
      (fn [ares]
        (when (and (ares :ok) (util/buf-alive? bid))
          (let [res (ares :value)]
            (if (number? res)
              (ui/notification/send :info (string/format "Full OCR complete: %d pages indexed" res))
              (when (and (or (table? res) (struct? res)) (res :error))
                (ui/notification/send :error (string "Full OCR failed: " (res :error)))))))))))
