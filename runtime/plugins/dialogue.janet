# runtime/plugins/dialogue.janet — Quoted Dialogue Highlighting & Optional Narration Dimming

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import config :prefix "")

(defn- extract-page-codepoints [buf-id page]
  (def r0 (doc/stext/range buf-id page 0 -1))
  (def total (or (get r0 :total) 0))
  (def chars (array/new-filled total ""))
  (when (> total 0)
    (var i 0)
    (while (< i total)
      (def info (doc/stext/char buf-id page i))
      (def le (min total (max (+ i 1) (or (get info :line-end) (+ i 1)))))
      (def lr (doc/stext/range buf-id page i le))
      (def txt (or (get lr :text) ""))
      (var b 0)
      (def blen (length txt))
      (var k i)
      (while (and (< b blen) (< k le))
        (def c0 (txt b))
        (def step (cond
                    (< c0 0x80) 1
                    (< c0 0xE0) 2
                    (< c0 0xF0) 3
                    true 4))
        (def stop (min blen (+ b step)))
        (put chars k (string/slice txt b stop))
        (set b stop)
        (+= k 1))
      (set i le)))
  chars)

(defn dialogue/find-spans
  "Find matching quoted spans [[start end] ...] in sequence of single-char strings."
  [chars pairs]
  (def spans @[])
  (def n (length chars))
  (var active-close nil)
  (var open-idx -1)
  (for i 0 n
    (def ch (chars i))
    (if active-close
      (when (= ch active-close)
        (array/push spans [open-idx i])
        (set active-close nil)
        (set open-idx -1))
      (each pair pairs
        (when (= ch (pair 0))
          (set active-close (pair 1))
          (set open-idx i)
          (break)))))
  spans)

(defn dialogue/highlight-page
  "Compute and apply :dialogue layer highlights on `buf-id` for `page`. Returns span count."
  [buf-id page]
  (def chars (extract-page-codepoints buf-id page))
  (def pairs (or (get-opt :dialogue-quote-pairs) @[["\"" "\""] ["“" "”"] ["«" "»"]]))
  (def dim-narration (true? (get-opt :dialogue-dim-narration)))
  (def spans (dialogue/find-spans chars pairs))
  (def ops @[])

  # Optional subtle dimming over non-dialogue prose spans
  (when (and dim-narration (> (length chars) 0))
    (var cursor 0)
    (each [s e] spans
      (when (> s cursor)
        (def nr (doc/stext/range buf-id page cursor s))
        (each q (get nr :quads @[])
          (array/push ops [:rect page (q 0) (q 1) (max 1 (- (q 2) (q 0))) (max 1 (- (q 3) (q 1))) "#0C0C0C64"])))
      (set cursor (+ e 1)))
    (when (< cursor (length chars))
      (def nr (doc/stext/range buf-id page cursor (length chars)))
      (each q (get nr :quads @[])
        (array/push ops [:rect page (q 0) (q 1) (max 1 (- (q 2) (q 0))) (max 1 (- (q 3) (q 1))) "#0C0C0C64"]))))

  # Sharp Base16 dialogue highlight rects
  (def pal (theme/palette))
  (def raw-hl (or (get pal :base09 "#ffaf00") "#ffaf00"))
  (def hl-col (if (= 7 (length raw-hl)) (string raw-hl "34") raw-hl))
  (each [s e] spans
    (def dr (doc/stext/range buf-id page s (+ e 1)))
    (each q (get dr :quads @[])
      (array/push ops [:rect page (q 0) (q 1) (max 1 (- (q 2) (q 0))) (max 1 (- (q 3) (q 1))) hl-col])))

  (overlay/layer/draw buf-id :dialogue ops)
  (length spans))

(defn dialogue/refresh [&opt buf-id page]
  (when-let [bid (or buf-id (when-let [fid (frame/window/current) pid (frame/focus/pane fid)] (pane/buffer/get pid)))]
    (when (and (= (buf/state/type bid) :document)
               (mode/active? bid :dialogue-highlight-mode))
      (when-let [info (doc/state/info bid)]
        (dialogue/highlight-page bid (or page (info :page)))))))

(defmode :dialogue-highlight-mode
  {:keymap @{}
   :modeline "DLG"
   :on-enable (fn [buf-id] (dialogue/refresh buf-id))
   :on-disable (fn [buf-id] (overlay/layer/draw buf-id :dialogue @[]))})

(defcmd dialogue/toggle "Toggle dialogue quotation highlighting minor mode" []
  (when-let [fid (frame/window/current)
             pid (frame/focus/pane fid)
             bid (pane/buffer/get pid)]
    (if (= (buf/state/type bid) :document)
      (let [on (mode/toggle bid :dialogue-highlight-mode)]
        (hook/run :on-header-refresh)
        (ui/notification/send :info (if on "Dialogue highlight ON" "Dialogue highlight OFF") {:timeout-ms 1500}))
      (ui/notification/send :warn "Dialogue highlight works only in document buffers"))))

(hook/add :on-page-turn :dialogue-page
  (fn [buf-id page]
    (when (mode/active? buf-id :dialogue-highlight-mode)
      (dialogue/refresh buf-id page)))
  {:priority 65})

(hook/add :on-doc-open :dialogue-open
  (fn [buf-id _path]
    (when (mode/active? buf-id :dialogue-highlight-mode)
      (dialogue/refresh buf-id)))
  {:priority 65})

(hook/add :on-opt-change :dialogue-opt
  (fn [k _v]
    (when (or (= k :dialogue-quote-pairs) (= k :dialogue-dim-narration))
      (dialogue/refresh)))
  {:priority 65})
