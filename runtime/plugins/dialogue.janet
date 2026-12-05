# runtime/plugins/dialogue.janet — Quoted Dialogue Highlighting & Optional Narration Dimming
(import core/hooks :prefix "")
(import core/commands :prefix "")
(import core/modes :prefix "")
(import ui/decorations :prefix "")
(import core/config :prefix "")
(import core/util :prefix "")
(defn- extract-page-codepoints [buf-id page] (def r0 (doc/stext/range buf-id page 0 -1))
(def total (or (get r0 :total) 0)) (def chars (array/new-filled total "")) (when (> total 0)
(var i 0) (while (< i total) (def info (doc/stext/char buf-id page i))
(def le (min total (max (+ i 1) (or (get info :line-end) (+ i 1)))))
(def lr (doc/stext/range buf-id page i le)) (def txt (or (get lr :text) "")) (var b 0)
(def blen (length txt)) (var k i) (while (and (< b blen) (< k le)) (def c0 (txt b))
(def stop (min blen (+ b (util/utf8-byte-step c0))))
(put chars k (string/slice txt b stop)) (set b stop) (+= k 1)) (set i le))) chars)
(defn dialogue/find-spans
"Find matching quoted spans [[start end] ...] in sequence of single-char strings." [chars pairs]
(def spans @[]) (def n (length chars)) (var active-close nil) (var open-idx -1) (for i 0 n
(def ch (chars i)) (if active-close (when (= ch active-close) (array/push spans [open-idx i])
(set active-close nil) (set open-idx -1)) (each pair pairs (when (= ch (pair 0))
(set active-close (pair 1)) (set open-idx i) (break))))) spans)
(defn dialogue/build-ops
  "Build :dialogue layer rect ops for `buf-id` on `page` from SPANS, PAIRS, and DIM-NARRATION."
  [buf-id page spans _pairs dim-narration &opt total-chars]
  (def ops @[])
  (when (true? dim-narration)
    (def total (or total-chars (get (doc/stext/range buf-id page 0 -1) :total) 0))
    (when (> total 0)
      (var cursor 0)
      (each [s e] spans
        (when (> s cursor)
          (def nr (doc/stext/range buf-id page cursor s))
          (each q (get nr :quads @[])
            (array/push ops [:rect page (q 0) (q 1) (max 1 (- (q 2) (q 0))) (max 1 (- (q 3) (q 1))) "#0C0C0C64"])))
        (set cursor (+ e 1)))
      (when (< cursor total)
        (def nr (doc/stext/range buf-id page cursor total))
        (each q (get nr :quads @[])
          (array/push ops [:rect page (q 0) (q 1) (max 1 (- (q 2) (q 0))) (max 1 (- (q 3) (q 1))) "#0C0C0C64"])))))
  (def pal (theme/palette))
  (def raw-hl (or (get pal :base09 "#ffaf00") "#ffaf00"))
  (def hl-col (if (= 7 (length raw-hl)) (string raw-hl "34") raw-hl))
  (each [s e] spans
    (def dr (doc/stext/range buf-id page s (+ e 1)))
    (each q (get dr :quads @[])
      (array/push ops [:rect page (q 0) (q 1) (max 1 (- (q 2) (q 0))) (max 1 (- (q 3) (q 1))) hl-col])))
  ops)

(defn dialogue/refresh
  "Recompute quoted dialogue spans for PAGE of BUF-ID and refresh the `:dialogue` overlay layer."
  [&opt buf-id page]
  (when-let [bid (or buf-id (when-let [fid (frame/window/current) pid (frame/focus/pane fid)] (pane/buffer/get pid)))]
    (when (and (= (buf/state/type bid) :document) (mode/active? bid :dialogue-highlight-mode))
      (when-let [info (doc/state/info bid)]
        (def pg (or page (info :page)))
        (def chars (extract-page-codepoints bid pg))
        (def pairs (or (get-opt :dialogue/quote-pairs) util/default-quote-pairs))
        (def dim-narration (true? (get-opt :dialogue/dim-narration)))
        (def spans (dialogue/find-spans chars pairs))
        (mode/set-slot bid :dialogue-highlight-mode :page pg)
        (mode/set-slot bid :dialogue-highlight-mode :spans spans)
        (mode/set-slot bid :dialogue-highlight-mode :pairs pairs)
        (mode/set-slot bid :dialogue-highlight-mode :dim-narration dim-narration)
        (decorations/refresh bid pg)
        (length spans)))))

(defn dialogue/highlight-page
  "Compute/refresh :dialogue highlights on `buf-id` for `page`. Returns span count."
  [buf-id page]
  (if (and (= (try (buf/state/type buf-id) ([_ _] nil)) :document)
           (mode/active? buf-id :dialogue-highlight-mode))
    (or (dialogue/refresh buf-id page) 0)
    (let [chars (extract-page-codepoints buf-id page)
          pairs (or (get-opt :dialogue/quote-pairs) util/default-quote-pairs)]
      (length (dialogue/find-spans chars pairs)))))

(defmode :dialogue-highlight-mode
  {:doc "Minor mode highlighting quoted dialogue and optionally dimming surrounding narration."
   :keymap @{}
   :priority 400
   :modeline "DLG"
   :slots @{:page nil :spans @[] :pairs nil :dim-narration false}
   :on-enable (fn [buf-id _inst] (dialogue/refresh buf-id))
   :on-disable (fn [buf-id _inst] (decorations/refresh buf-id))})

(decorations/register
  @{:id :dialogue-highlight
    :layer :dialogue
    :priority 50
    :scope :global
    :doc "Quoted dialogue highlights and optional narration dimming."
    :predicate (fn [ctx]
                 (def bid (ctx :buf))
                 (and (number? bid)
                      (= (try (buf/state/type bid) ([_ _] nil)) :document)
                      (mode/active? bid :dialogue-highlight-mode)))
    :invalidate (fn [_ctx ev]
                  (and (= (get ev :event) :opt-change)
                       (or (= (get ev :key) :dialogue/quote-pairs)
                           (= (get ev :key) :dialogue/dim-narration))))
    :draw (fn [ctx]
            (def bid (ctx :buf))
            (def pg (ctx :page))
            (def inst ((ctx :mode) :dialogue-highlight-mode))
            (def cur-pairs (or (get-opt :dialogue/quote-pairs) util/default-quote-pairs))
            (def cur-dim? (true? (get-opt :dialogue/dim-narration)))
            (if (and inst
                     (= (get inst :page) pg)
                     (= (true? (get inst :dim-narration)) cur-dim?)
                     (deep= (get inst :pairs) cur-pairs))
              (dialogue/build-ops bid pg (or (get inst :spans) @[]) cur-pairs cur-dim?)
              (let [chars (extract-page-codepoints bid pg)
                    spans (dialogue/find-spans chars cur-pairs)]
                (dialogue/build-ops bid pg spans cur-pairs cur-dim? (length chars)))))})

(defcmd dialogue/toggle "Toggle dialogue quotation highlighting minor mode" []
  (when-let [fid (frame/window/current) pid (frame/focus/pane fid) bid (pane/buffer/get pid)]
    (if (= (buf/state/type bid) :document)
      (let [on (mode/toggle bid :dialogue-highlight-mode)]
        (hook/run :on-header-refresh)
        (ui/notification/send :info (if on "Dialogue highlight ON" "Dialogue highlight OFF") {:timeout-ms 1500}))
      (ui/notification/send :warn "Dialogue highlight works only in document buffers"))))

(hook/add :on-page-turn :dialogue-page
  (fn [buf-id page]
    (when (mode/active? buf-id :dialogue-highlight-mode) (dialogue/refresh buf-id page)))
  {:priority 65})

(hook/add :on-doc-open :dialogue-open
  (fn [buf-id _path]
    (when (mode/active? buf-id :dialogue-highlight-mode) (dialogue/refresh buf-id)))
  {:priority 65})

(hook/add :on-opt-change :dialogue-opt
  (fn [k _v]
    (when (or (= k :dialogue/quote-pairs) (= k :dialogue/dim-narration))
      (each bid (or (try (buf/lifecycle/list) ([_ _] @[])) @[])
        (when (and (= (try (buf/state/type bid) ([_ _] nil)) :document)
                   (mode/active? bid :dialogue-highlight-mode))
          (dialogue/refresh bid)))))
  {:priority 65})
