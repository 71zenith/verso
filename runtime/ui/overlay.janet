# runtime/ui/overlay.janet — Unified Deep Overlay Module (Float sessions, specs, keymaps, history & eval completion).
# Owns all 7 Overlay modes (:picker, :search, :eval, :prompt, :password, :command, :key-hints).
# Page Layer rendering remains a pure C++ drawing primitive (`overlay/layer/draw`).

(import core/hooks :prefix "")
(import core/history :prefix "")
(import core/errors :prefix "")
(import core/scope :prefix "")
(import core/input :prefix "")
(import workspace/selection :prefix "")
(import ui/prompt :prefix "")
(import ui/nodes :prefix "")
(import ui/sources :prefix "")
(import ui/views :prefix "")
(import ui/components :prefix "")

# ---------- overlay state & defaults ----------

(def- frame-overlay-sessions @{})
(def- frame-overlay-prefs @{})
(def- picker-instances @{})
(def- which-key-instances @{})

(var- overlay-default-width
  (let [pending (try (get (dyn :overlay/impl-table) :pending-width) ([_ _] nil))]
    (if (number? pending) (min 1200 (max 480 (math/round pending))) 640)))

(var- overlay-default-meta
  (let [pending (try (get (dyn :overlay/impl-table) :pending-meta-style) ([_ _] nil))]
    (if pending (keyword pending) :full)))

(var- active-overlay-dispatch-session nil)

(defn- normalize-meta-mode [m]
  (case (keyword (or m :full))
    :compact :compact
    :hidden :hidden
    :full))

(defn- resolve-frame [frame-id]
  (or frame-id (frame/window/current)))

(defn- picker-resolve-session [fid]
  (or (get frame-overlay-sessions fid)
      (when (and active-overlay-dispatch-session
                 (= (get active-overlay-dispatch-session :frame) fid))
        active-overlay-dispatch-session)))

# ---------- UTF-8 & :eval completion token helpers ----------

(defn- eval-sym-byte?
  "Return true when ASCII byte B is valid inside a Janet completion symbol token."
  [b]
  (or (and (>= b 0x30) (<= b 0x39))   # 0-9
      (and (>= b 0x41) (<= b 0x5a))   # A-Z
      (and (>= b 0x61) (<= b 0x7a))   # a-z
      (= b 0x3a) (= b 0x2d) (= b 0x5f) (= b 0x2f) # : - _ /
      (= b 0x2a) (= b 0x3f) (= b 0x21) (= b 0x2b) # * ? ! +
      (= b 0x3c) (= b 0x3e) (= b 0x3d)))           # < > =

(defn- utf8-char-len
  "Count Unicode scalar characters in UTF-8 string S."
  [s]
  (var cnt 0)
  (for i 0 (length s)
    (when (not= (band (s i) 0xc0) 0x80)
      (++ cnt)))
  cnt)

(defn- utf8-char->byte
  "Convert 0-based UTF-8 character index CHAR-IDX in S to a byte offset."
  [s char-idx]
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

(defn- utf8-byte->char
  "Convert byte offset BYTE-IDX in S to a 0-based UTF-8 character index."
  [s byte-idx]
  (def lim (min byte-idx (length s)))
  (var chars 0)
  (for i 0 lim
    (when (not= (band (s i) 0xc0) 0x80)
      (++ chars)))
  chars)

(defn- current-eval-token
  "Extract the completion symbol token immediately preceding the entry cursor."
  [st]
  (let [entry (get st :entry)
        alive? (and (number? entry) (ui/node/alive? entry))
        s (or (when alive? (ui/node/get entry :text)) (get st :query) "")
        char-pos (when alive? (ui/node/get entry :cursor))
        cursor-b (utf8-char->byte s char-pos)]
    (var start-b cursor-b)
    (while (and (> start-b 0) (eval-sym-byte? (s (- start-b 1))))
      (-= start-b 1))
    @{:text s
      :token (string/slice s start-b cursor-b)
      :start-byte start-b
      :cursor-byte cursor-b
      :start-char (utf8-byte->char s start-b)}))

# ---------- :picker & :which-key implementation ----------

(defn- picker-empty-or-nil-items? [items]
  (or (nil? items) (and (indexed? items) (= (length items) 0))))

(defn- picker-compute-text-prompt? [mode ext-source? raw-items]
  (or (= mode :password)
      (and (not ext-source?)
           (or (= mode :picker) (= mode :prompt))
           (not (function? raw-items))
           (picker-empty-or-nil-items? raw-items))))

(defn- picker-unbind-ext-source! [st]
  (when-let [src (get st :ext-sub-source)
             sub (get st :ext-sub)]
    (try (ui/source/off-change src sub) ([_ _] nil)))
  (put st :ext-sub-source nil)
  (put st :ext-sub nil))

(defn- destroy-picker-state! [st]
  (when st
    (picker-unbind-ext-source! st)
    (when-let [root (get st :root)]
      (put picker-instances root nil))
    (when-let [lv (get st :list-view)]
      (when (ui/node/alive? lv)
        (ui/view/destroy! lv)))
    (when-let [owned (get st :owned-source)]
      (put st :owned-source nil)
      (when (ui/source/alive? owned)
        (ui/source/destroy! owned)))))

(defn- destroy-which-key-state! [st]
  (when st
    (when-let [root (get st :root)]
      (put which-key-instances root nil))
    (when-let [cells (get st :cells)]
      (array/clear cells))))

(defn- sync-picker-chrome! [st]
  (when (and st (not (get st :closed?)) (ui/node/alive? (get st :root)))
    (let [mode (get st :mode)
          text-prompt? (true? (get st :text-prompt?))
          hide-counter? (or (= mode :password) text-prompt?)
          lv (get st :list-view)
          stats (or (when (and (number? lv) (ui/node/alive? lv))
                      (ui/view/stats lv))
                    @{})
          total-count (get stats :count 0)
          show-list? (and (not text-prompt?) (> total-count 0))
          empty-txt (get st :empty-text)
          show-empty? (and (not text-prompt?) (= total-count 0)
                           (string? empty-txt) (not (empty? empty-txt)))
          header-cls (if (or show-list? show-empty?)
                       "lr-overlay-header"
                       "lr-overlay-header lr-overlay-header-compact")
          counter-lbl (get st :counter-lbl)
          empty-lbl (get st :empty-lbl)]
      (ui/node/set! (get st :header-box) @{:css-class header-cls})
      (when (and (number? lv) (ui/node/alive? lv))
        (ui/node/set! lv @{:visible show-list?}))
      (ui/node/set! empty-lbl @{:text (if (string? empty-txt) empty-txt "")
                                 :visible show-empty?})
      (if hide-counter?
        (do
          (put st :counter-visible? false)
          (ui/node/set! counter-lbl @{:text "" :visible false}))
        (let [ovr (get st :counter-override)
              txt (if (and (string? ovr) (not (empty? ovr)))
                    ovr
                    (let [cur-sel (get stats :selected-ordinal 0)
                          total-sel (get stats :selectable-count 0)]
                      (if (= total-sel 0)
                        "[0/0]"
                        (string "[" (max 1 cur-sel) "/" total-sel "]"))))]
          (put st :counter-visible? true)
          (ui/node/set! counter-lbl @{:text txt :visible true}))))))

(defn- picker-bind-ext-source! [st src]
  (picker-unbind-ext-source! st)
  (when (and (number? src) (ui/source/alive? src))
    (let [lv (get st :list-view)
          fid (get st :frame)
          sub (ui/source/on-change src
                (fn [_s]
                  (when (not (get st :closed?))
                    (let [sc (ui/source/count src)
                          vc (get (or (ui/view/stats lv) @{}) :count -1)]
                      (if (= sc vc)
                        (sync-picker-chrome! st)
                        (when (scope/alive? fid)
                          (scope/timer fid 0
                            (fn []
                              (when (not (get st :closed?))
                                (sync-picker-chrome! st))))))))))]
      (put st :ext-sub-source src)
      (put st :ext-sub sub))))

(defn- picker-set-text-silent! [st txt &opt cursor-pos]
  (let [entry (get st :entry)
        s (string (or txt ""))
        cpos (if (number? cursor-pos) cursor-pos -1)]
    (put st :query s)
    (when (and (number? entry) (ui/node/alive? entry))
      (put st :suppress-change? true)
      (defer (put st :suppress-change? false)
        (ui/node/set! entry @{:text s})
        (ui/node/set! entry @{:cursor cpos})))
    true))

(defn- picker-set-items! [st items &opt counter-override]
  (when (and st (not (get st :closed?)))
    (put st :counter-override (if (string? counter-override) counter-override ""))
    (let [fid (get st :frame)
          lv (get st :list-view)
          arr (if (indexed? items) @[;items] @[])
          filt (get st :filter-fn)
          patch @{:items arr :filter (when (function? filt) filt)}]
      (var owned (get st :owned-source))
      (unless (and (number? owned) (ui/source/alive? owned))
        (set owned (ui/source/new @{:kind :static :frame fid :owner fid :items @[]}))
        (put st :owned-source owned)
        (put st :lv-bound-owned? false))
      (put st :ext-source? false)
      (picker-unbind-ext-source! st)
      (put st :active-source owned)
      (ui/source/set! owned patch)
      (when (and (number? lv) (ui/node/alive? lv))
        (unless (true? (get st :lv-bound-owned?))
          (ui/view/set! lv @{:source owned})
          (put st :lv-bound-owned? true)))
      (sync-picker-chrome! st)
      (let [entry (get st :entry)]
        (when (and (number? entry) (ui/node/alive? entry))
          (let [need-focus? (not= (ui/node/focused fid) entry)]
            (when need-focus?
              (ui/node/focus! entry)
              (when (not (get st :editing-entry?))
                (ui/node/set! entry @{:cursor -1}))))))
      true)))

(defn- picker-refresh! [st &opt query]
  (when (and st (not (get st :closed?)))
    (let [fid (get st :frame)
          entry (get st :entry)
          mode (get st :mode)
          q (if (string? query)
              query
              (or (when (and (number? entry) (ui/node/alive? entry))
                    (ui/node/get entry :text))
                  (get st :query)
                  ""))
          lv (get st :list-view)]
      (cond
        (and (true? (get st :ext-source?)) (number? (get st :active-source)))
        (do
          (when (and (number? lv) (ui/node/alive? lv))
            (ui/view/refresh lv))
          (sync-picker-chrome! st)
          true)

        (function? (get st :items-source))
        (let [arg (if (= mode :eval)
                    (get (current-eval-token st) :token "")
                    q)]
          (if (and (= mode :eval) (empty? arg))
            (picker-set-items! st @[] (get st :counter-override))
            (let [res (errors/guard {:phase :ui-picker-items :frame fid}
                        (get st :items-source) arg)]
              (if (res :ok)
                (picker-set-items! st (res :value) (get st :counter-override))
                (sync-picker-chrome! st))))
          true)

        (indexed? (get st :items-source))
        (do
          (picker-set-items! st (get st :items-source) (get st :counter-override))
          true)

        (do
          (picker-set-items! st @[] (get st :counter-override))
          true)))))

(defn- picker-accept-eval-completion! [st]
  (when (and st (not (get st :closed?)) (= (get st :mode) :eval))
    (let [lv (get st :list-view)
          entry (get st :entry)
          sel (when (and (number? lv) (ui/node/alive? lv)) (ui/view/selection lv))]
      (if (or (nil? sel) (true? (get sel :group-header)))
        false
        (let [it (get sel :item)
              sym (if (or (table? it) (struct? it))
                    (string (or (get it :id) (get it :title) ""))
                    (string (or (get sel :title) it "")))]
          (if (empty? sym)
            false
            (let [tok-info (current-eval-token st)
                  s (get tok-info :text)
                  start-b (get tok-info :start-byte)
                  cursor-b (get tok-info :cursor-byte)
                  next-s (string (string/slice s 0 start-b) sym (string/slice s cursor-b))
                  new-cpos (+ (get tok-info :start-char) (utf8-char-len sym))]
              (put st :editing-entry? true)
              (defer (put st :editing-entry? false)
                (picker-set-text-silent! st next-s new-cpos)
                (picker-set-items! st @[] (get st :counter-override))
                (when (and (number? entry) (ui/node/alive? entry))
                  (ui/node/set! entry @{:cursor new-cpos})))
              true)))))))

(defn- finalize-session-close! [fid sess invoke-close?]
  (when (and sess (not (get sess :closed?)))
    (let [managed? (not= (get sess :managed? true) false)
          mode (get sess :mode)
          root (get sess :root)
          st (get sess :state)
          entry (when st (get st :entry))
          on-close (get sess :on-close)
          prev-cap? (get sess :prev-capture?)
          destroy-root? (true? (get sess :destroy-root? true))]
      (when managed?
        (put sess :closed? true)
        (when (= (get frame-overlay-sessions fid) sess)
          (put frame-overlay-sessions fid nil))
        (when st (put st :closed? true)))
      (when (and (= mode :password) st (number? entry) (ui/node/alive? entry))
        (picker-set-text-silent! st ""))
      (when (and managed? (= (ui/frame/node fid :overlay) root))
        (native/ui/frame/set-node! fid :overlay 0))
      (when (and (number? root) (ui/node/alive? root))
        (ui/float/close root)
        (when managed?
          (if (= mode :key-hints)
            (destroy-which-key-state! st)
            (destroy-picker-state! st))
          (when (and destroy-root? (ui/node/alive? root))
            (ui/node/destroy! root))))
      (when (and managed? (not (and (number? root) (ui/node/alive? root))))
        (if (= mode :key-hints)
          (destroy-which-key-state! st)
          (destroy-picker-state! st)))
      (when (and managed? (not= mode :key-hints))
        (input/mode (if prev-cap? :capture :passthrough)))
      (when (and invoke-close? (function? on-close))
        (errors/guard {:phase :ui-overlay-close :frame fid :mode mode} on-close))))
  true)

(defn- picker-activate-impl! [st force-raw?]
  (when (and st (not (get st :closed?)))
    (let [fid (get st :frame)
          sess (picker-resolve-session fid)
          entry (get st :entry)
          lv (get st :list-view)
          mode (get st :mode)
          raw-text (or (when (and (number? entry) (ui/node/alive? entry))
                         (ui/node/get entry :text))
                       (get st :query)
                       "")
          sel (when (and (number? lv) (ui/node/alive? lv))
                (ui/view/selection lv))
          use-raw? (or force-raw?
                       (= mode :eval)
                       (= mode :password)
                       (true? (get st :text-prompt?))
                       (nil? sel)
                       (true? (get sel :group-header)))
          payload (if use-raw? raw-text (get sel :item))
          cb (if use-raw?
               (or (get st :on-submit) (get st :on-select))
               (or (get st :on-select) (get st :on-submit)))]
      (if (and sess (= (get sess :state) st))
        (finalize-session-close! fid sess false)
        (when (ui/node/alive? (get st :root))
          (ui/float/close (get st :root))))
      (when (function? cb)
        (errors/guard {:phase :ui-picker-activate :frame fid} cb payload))
      true)))

(defn- apply-picker-props! [st props init?]
  (let [mode (keyword (or (get props :mode) :picker))
        prompt-str (string (or (get props :prompt) ""))
        header (get props :header)
        show-prompt? (or (and (string? header) (not (empty? header)))
                         (and (= mode :prompt) (not (empty? prompt-str))))
        prompt-text (if (and (string? header) (not (empty? header)))
                      header
                      (if show-prompt? prompt-str ""))
        raw-placeholder (string (or (get props :placeholder) ""))
        eff-placeholder (if (and (= mode :password) (empty? raw-placeholder))
                          "Enter Password"
                          raw-placeholder)
        ext-src (get props :source)
        has-ext? (and (number? ext-src) (ui/source/alive? ext-src))
        raw-items (get props :items)
        text-prompt? (picker-compute-text-prompt? mode has-ext? raw-items)
        footer (get props :footer)
        show-footer? (and (string? footer) (not (empty? footer)))
        empty-txt (get props :empty-text)
        init-query (if (= mode :password) "" (string (or (get props :query) "")))
        lv (get st :list-view)]
    (put st :mode mode)
    (put st :prompt prompt-str)
    (put st :prompt-visible? show-prompt?)
    (put st :placeholder eff-placeholder)
    (put st :text-prompt? text-prompt?)
    (put st :empty-text (when (string? empty-txt) empty-txt))
    (put st :counter-override (string (or (get props :count-label) "")))
    (put st :items-source raw-items)
    (put st :filter-fn (get props :filter))
    (put st :on-change (get props :on-change))
    (put st :on-highlight (get props :on-highlight))
    (put st :on-select (get props :on-select))
    (put st :on-submit (get props :on-submit))
    (put st :on-close (or (get props :on-close) (get props :on-cancel)))
    (when (has-key? props :meta-mode)
      (let [mm (get props :meta-mode)]
        (when (not (nil? mm))
          (let [nmm (normalize-meta-mode mm)]
            (put st :meta-mode nmm)
            (when (and (number? lv) (ui/node/alive? lv))
              (ui/view/set! lv @{:meta-mode nmm}))))))
    (ui/node/set! (get st :prompt-lbl) @{:text prompt-text :visible show-prompt?})
    (ui/node/set! (get st :entry) @{:placeholder eff-placeholder
                                    :password (= mode :password)})
    (ui/node/set! (get st :footer-lbl) @{:text (if show-footer? footer "")
                                         :visible show-footer?})
    (when (or init? (has-key? props :query))
      (picker-set-text-silent! st init-query))
    (if has-ext?
      (do
        (put st :ext-source? true)
        (put st :active-source ext-src)
        (put st :lv-bound-owned? false)
        (picker-bind-ext-source! st ext-src)
        (when (and (number? lv) (ui/node/alive? lv))
          (ui/view/set! lv @{:source ext-src}))
        (sync-picker-chrome! st))
      (picker-refresh! st (get st :query)))))

(defn- rebuild-which-key-cells! [st items]
  (let [fid (get st :frame)
        flow (get st :flow)
        cells (get st :cells)
        arr (if (indexed? items) @[;items] @[])]
    (each cell cells
      (when (ui/node/alive? cell)
        (ui/node/remove! cell)
        (ui/node/destroy! cell)))
    (array/clear cells)
    (put st :items arr)
    (when (ui/node/alive? flow)
      (each it arr
        (let [tbl? (or (table? it) (struct? it))
              title (if tbl?
                      (string (or (get it :title) (get it :name) (get it :snippet) ""))
                      (string (or it "")))
              key-str (if tbl?
                        (string (or (get it :hint) (get it :key) (get it :meta) (get it :id) ""))
                        title)
              group? (if tbl?
                       (or (true? (get it :group)) (string/has-prefix? "+" title))
                       false)
              row (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 12 :focusable false})
              key-lbl (ui/node/new :label @{:frame fid :text key-str :focusable false
                                            :css-class (if group? "lr-wk-prefix-key" "lr-wk-key")})
              desc-lbl (ui/node/new :label @{:frame fid :text title :ellipsize :end :focusable false
                                             :css-class (if group? "lr-wk-group" "lr-wk-desc")})]
          (ui/node/on row :click
            (fn [_ev]
              (when (not (get st :closed?))
                (if-let [cb (get st :on-select)]
                  (when (function? cb)
                    (errors/guard {:phase :ui-which-key-select :frame fid} cb it))
                  (when (not (empty? key-str))
                    (dispatch-key fid key-str))))))
          (ui/node/append! row key-lbl)
          (ui/node/append! row desc-lbl)
          (ui/node/append! flow row)
          (array/push cells row))))
    true))

# ---------- History navigation ----------

(defn- overlay/history-move [delta]
  (def items (history/list :overlay))
  (if (empty? items)
    false
    (do
      (when (= (get (history/cursor :overlay) :index (length items)) (length items))
        (history/set-draft :overlay (or (overlay/entry/text) "")))
      (if-let [value (if (< delta 0) (history/prev :overlay) (history/next :overlay))]
        (overlay/entry/text-set value)
        (when (and (> delta 0)
                   (= (get (history/cursor :overlay) :index (length items)) (length items)))
          (when-let [draft (history/draft :overlay)] (overlay/entry/text-set draft))))
      true)))

(defn overlay/history/prev
  "Move backward to an older entry in the active overlay prompt history."
  []
  (overlay/history-move -1))

(defn overlay/history/next
  "Move forward toward newer history or the saved draft in the active overlay prompt."
  []
  (overlay/history-move 1))

# ---------- Result helper & keymap actions ----------

(defn- ov-result [&opt consumed insert forward]
  @{:consumed (not (or (nil? consumed) (false? consumed)))
    :insert (when (string? insert) insert)
    :forward (if (nil? forward)
               (or (nil? consumed) (false? consumed))
               (not (or (nil? forward) (false? forward))))})

(defn- printable? [k] (or (= k "SPC") (and (string? k) (= (length k) 1) (>= (k 0) 32))))
(defn- text-input [ctx]
  (def k (or (get ctx :key) ""))
  (if (printable? k)
    (ov-result true (if (= k "SPC") " " k) false)
    (ov-result false nil true)))

(defn- ov-close [_ctx] (overlay/session/close) (selection/clear :overlay) (ov-result true))
(defn- ov-cycle [_ctx] (overlay/meta/cycle) (ov-result true))
(defn- ov-scroll [dy] (fn [_ctx] (overlay/list/scroll dy) (ov-result true)))
(defn- ov-move [n] (fn [_ctx]
                      (overlay/selection/move n)
                      (selection/move :overlay (+ n (or (selection/cursor :overlay) 0)))
                      (ov-result true)))
(defn- ov-activate [_ctx] (overlay/selection/activate) (selection/clear :overlay) (ov-result true))
(defn- ov-activate-raw [_ctx]
  (overlay/activate-raw)
  (selection/clear :overlay)
  (ov-result true))

(defn- ov-count [] (or (get (overlay/state/get) :count) 0))

(defn- eval-tab [_ctx]
  (if (> (ov-count) 0)
    (overlay/completion/accept)
    (overlay/completion/refresh))
  (ov-result true))

(defn- eval-up [_ctx]
  (if (and (= (ov-count) 0) (overlay/history/prev))
    (ov-result true)
    (do (overlay/selection/move -1) (ov-result true))))

(defn- eval-down [_ctx]
  (if (and (= (ov-count) 0) (overlay/history/next))
    (ov-result true)
    (do (overlay/selection/move 1) (ov-result true))))

(defn- eval-hist-prev [_ctx] (overlay/history/prev) (ov-result true))
(defn- eval-hist-next [_ctx] (overlay/history/next) (ov-result true))

(defn- prompt-hist-prev [_ctx] (prompt/history-move -1) (ov-result true))
(defn- prompt-hist-next [_ctx] (prompt/history-move 1) (ov-result true))
(defn- prompt-up [ctx]
  (if (and (= (ov-count) 0) (prompt/history-move -1))
    (ov-result true)
    ((ov-move -1) ctx)))
(defn- prompt-down [ctx]
  (if (and (= (ov-count) 0) (prompt/history-move 1))
    (ov-result true)
    ((ov-move 1) ctx)))

(defn- base-keymap []
  @{"ESC" ov-close
    "C-g" ov-close
    "M-a" ov-cycle
    "M-S-a" ov-cycle
    "C-S-n" (ov-scroll 64)
    "C-S-p" (ov-scroll -64)
    "RET" ov-activate
    "S-RET" ov-activate-raw
    "DOWN" (ov-move 1)
    "UP" (ov-move -1)
    "C-n" (ov-move 1)
    "C-p" (ov-move -1)
    "TAB" (ov-move 1)
    "S-TAB" (ov-move -1)
    "PGDN" (ov-move 8)
    "PGUP" (ov-move -8)
    "M-v" (ov-move -8)
    "M-S-v" (ov-move -8)
    :any text-input})

(defn- eval-keymap []
  (def m (base-keymap))
  (put m "TAB" eval-tab)
  (put m "UP" eval-up)
  (put m "DOWN" eval-down)
  (put m "M-p" eval-hist-prev)
  (put m "M-S-p" eval-hist-prev)
  (put m "M-n" eval-hist-next)
  (put m "M-S-n" eval-hist-next)
  m)

(defn- prompt-keymap []
  (def m (base-keymap))
  (put m "UP" prompt-up)
  (put m "DOWN" prompt-down)
  (put m "M-p" prompt-hist-prev)
  (put m "M-S-p" prompt-hist-prev)
  (put m "M-n" prompt-hist-next)
  (put m "M-S-n" prompt-hist-next)
  m)

(def overlay/keymaps
  "Per-mode keymaps mapping normalized key chords to overlay actions."
  {:picker (base-keymap)
   :search (base-keymap)
   :command (base-keymap)
   :password (base-keymap)
   :eval (eval-keymap)
   :prompt (prompt-keymap)
   :key-hints (base-keymap)})

(defn input/overlay-handler
  "Resolve an overlay key through `overlay/keymaps` for the overlay mode in CTX."
  [ctx]
  (def mode (or (get ctx :overlay-mode) (when (overlay/state/open?) (get (overlay/state/get) :mode))))
  (if (and (= mode :prompt) (prompt/key-capture-active?))
    (do
      (prompt/handle-key ctx)
      (ov-result true))
    (let [kmap (or (get overlay/keymaps mode) (get overlay/keymaps :picker))
          action (or (get kmap (get ctx :key)) (get kmap :any))]
      (if action
        (action ctx)
        (ov-result false nil true)))))

# ---------- Overlay component specs (:picker & :which-key) ----------

(ui/component/register :picker
  @{:doc "Interactive modal/popup picker for Overlay sessions (`:picker`, `:search`, `:eval`, `:prompt`, `:password`, `:command`)."
    :props @{:mode :picker
             :prompt ""
             :header nil
             :placeholder ""
             :query ""
             :items nil
             :source nil
             :filter nil
             :count-label ""
             :empty-text nil
             :footer nil
             :meta-mode nil
             :on-change nil
             :on-highlight nil
             :on-select nil
             :on-submit nil
             :on-close nil
             :on-cancel nil}
    :build
    (fn [props ctx]
      (let [fid (get ctx :frame)
            root (ui/node/new :box @{:frame fid :orientation :vertical :spacing 0 :css-class "lr-overlay-panel"})
            header-box (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 8 :css-class "lr-overlay-header"})
            prompt-lbl (ui/node/new :label @{:frame fid :text "" :visible false :css-class "lr-overlay-prompt"})
            entry (ui/node/new :entry @{:frame fid :hexpand true :css-class "lr-overlay-entry lr-overlay-entry-no-counter"})
            counter-lbl (ui/node/new :label @{:frame fid :text "" :halign :end :valign :center :visible false :css-class "lr-overlay-counter"})
            owned-src (ui/source/new @{:kind :static :frame fid :owner fid :items @[]})
            eff-meta (normalize-meta-mode (or (get props :meta-mode)
                                              (get frame-overlay-prefs fid)
                                              overlay-default-meta))
            st @{:frame fid
                 :root root
                 :header-box header-box
                 :prompt-lbl prompt-lbl
                 :entry entry
                 :counter-lbl counter-lbl
                 :owned-source owned-src
                 :active-source owned-src
                 :lv-bound-owned? true
                 :ext-source? false
                 :meta-mode eff-meta
                 :closed? false
                 :suppress-change? false
                 :editing-entry? false}
            lv (ui/view/new @{:present :list
                              :frame fid
                              :owner fid
                              :source owned-src
                              :css-class "lr-overlay-list"
                              :max-height 360
                              :propagate-natural-height true
                              :focusable false
                              :single-click-activate true
                              :meta-mode eff-meta
                              :visible false
                              :select (fn [_ev]
                                        (when (not (get st :closed?))
                                          (sync-picker-chrome! st)
                                          (let [sel (ui/view/selection (get st :list-view))]
                                            (when (and sel (not (get sel :group-header))
                                                       (function? (get st :on-highlight)))
                                              (errors/guard {:phase :ui-picker-highlight :frame fid}
                                                (get st :on-highlight) (get sel :item))))))
                              :activate (fn [_ev]
                                          (picker-activate-impl! st false))})
            empty-lbl (ui/node/new :label @{:frame fid :text "" :halign :start :visible false :css-class "lr-overlay-item-sub"})
            footer-lbl (ui/node/new :label @{:frame fid :text "" :halign :start :visible false :css-class "lr-overlay-item-sub"})]
        (put st :list-view lv)
        (put st :empty-lbl empty-lbl)
        (put st :footer-lbl footer-lbl)
        (ui/node/append! header-box prompt-lbl)
        (ui/node/append! header-box entry)
        (ui/node/append! header-box counter-lbl)
        (ui/node/append! root header-box)
        (ui/node/append! root lv)
        (ui/node/append! root empty-lbl)
        (ui/node/append! root footer-lbl)

        (ui/node/on entry :change
          (fn [ev]
            (when (and (not (get st :closed?)) (not (get st :suppress-change?)))
              (let [q (string (or (get ev :text) (ui/node/get entry :text) ""))]
                (put st :query q)
                (put st :editing-entry? true)
                (defer (put st :editing-entry? false)
                  (when (function? (get st :on-change))
                    (errors/guard {:phase :ui-picker-change :frame fid}
                      (get st :on-change) q))
                  (when (and (not (get st :closed?))
                             (or (function? (get st :items-source))
                                 (true? (get st :ext-source?))
                                 (function? (get st :filter-fn))))
                    (picker-refresh! st q)))))))

        (ui/node/on entry :activate
          (fn [_ev]
            (picker-activate-impl! st false)))

        (ui/node/on root :key
          (fn [ev]
            (when (not (get st :closed?))
              (let [prev-sess active-overlay-dispatch-session
                    cur-sess (or (get frame-overlay-sessions fid)
                                 @{:frame fid
                                   :mode (get st :mode)
                                   :root root
                                   :state st
                                   :on-close (get st :on-close)
                                   :managed? false
                                   :destroy-root? false})]
                (set active-overlay-dispatch-session cur-sess)
                (defer (set active-overlay-dispatch-session prev-sess)
                  (let [ov-ctx @{:frame fid
                                 :key (or (get ev :key) "")
                                 :mods (or (get ev :mods) @{:ctrl false :shift false :alt false :super false})
                                 :overlay? true
                                 :overlay-mode (get st :mode)}
                        res (input/overlay-handler ov-ctx)]
                    (when (and (not (get st :closed?))
                               (ui/node/alive? entry)
                               (or (string? (get res :insert)) (true? (get res :forward)))
                               (not= (ui/node/focused fid) entry))
                      (ui/node/focus! entry))
                    res))))))

        (put picker-instances root st)
        (apply-picker-props! st props true)
        root))
    :update
    (fn [node props _old _ctx]
      (when-let [st (get picker-instances node)]
        (when (not (get st :closed?))
          (apply-picker-props! st props false))))
    :destroy
    (fn [node _ctx]
      (when-let [st (get picker-instances node)]
        (put st :closed? true)
        (destroy-picker-state! st)))}
  :builtin)

(ui/component/register :which-key
  @{:doc "Non-modal bottom key-hints grid rendered over a `:flow` container with `.lr-wk-*` styling."
    :props @{:prompt "" :items nil :on-select nil :on-close nil}
    :build
    (fn [props ctx]
      (let [fid (get ctx :frame)
            prompt-str (string (or (get props :prompt) ""))
            show-prompt? (not (empty? prompt-str))
            root (ui/node/new :box @{:frame fid :orientation :vertical :spacing 0 :css-class "lr-overlay-panel"})
            header-box (ui/node/new :box @{:frame fid :orientation :horizontal :spacing 8
                                          :css-class "lr-overlay-header" :visible show-prompt?})
            prompt-lbl (ui/node/new :label @{:frame fid :text prompt-str :css-class "lr-overlay-prompt"})
            flow (ui/node/new :flow @{:frame fid
                                      :min-children-per-line 3
                                      :max-children-per-line 5
                                      :column-spacing 14
                                      :row-spacing 4
                                      :selection :none
                                      :focusable false})
            st @{:frame fid
                 :root root
                 :header-box header-box
                 :prompt-lbl prompt-lbl
                 :flow flow
                 :cells @[]
                 :prompt prompt-str
                 :items @[]
                 :on-select (get props :on-select)
                 :on-close (get props :on-close)
                 :closed? false}]
        (ui/node/append! header-box prompt-lbl)
        (ui/node/append! root header-box)
        (ui/node/append! root flow)
        (put which-key-instances root st)
        (rebuild-which-key-cells! st (get props :items))
        root))
    :update
    (fn [node props _old _ctx]
      (when-let [st (get which-key-instances node)]
        (when (not (get st :closed?))
          (let [prompt-str (string (or (get props :prompt) ""))
                show-prompt? (not (empty? prompt-str))]
            (put st :prompt prompt-str)
            (put st :on-select (get props :on-select))
            (put st :on-close (get props :on-close))
            (ui/node/set! (get st :prompt-lbl) @{:text prompt-str})
            (ui/node/set! (get st :header-box) @{:visible show-prompt?})
            (rebuild-which-key-cells! st (get props :items))))))
    :destroy
    (fn [node _ctx]
      (when-let [st (get which-key-instances node)]
        (put st :closed? true)
        (destroy-which-key-state! st)))}
  :builtin)

# ---------- Frame-scoped internal interface (used by Float/Node tests) ----------

(defn ui/overlay/open!
  "Open an Overlay session on frame FID from OPTS."
  [fid opts]
  (when (number? fid)
    (let [o (if (or (table? opts) (struct? opts)) opts @{})
          mode (keyword (or (get o :mode) :picker))]
      (when-let [existing (get frame-overlay-sessions fid)]
        (finalize-session-close! fid existing false))
      (let [prev-cap? (= :capture (input/mode))
            comp-name (if (= mode :key-hints) :which-key :picker)
            props (merge @{} o)
            _ (put props :mode mode)
            _ (when (and (not= mode :key-hints) (not (has-key? props :meta-mode)))
                (put props :meta-mode (or (get frame-overlay-prefs fid) overlay-default-meta)))
            base-place (ui/overlay/placement o overlay-default-width)
            placement (if (or (table? base-place) (struct? base-place))
                        (merge @{} base-place)
                        @{})
            root (ui/component/instantiate comp-name props @{:frame fid :place placement})
            st (if (= comp-name :which-key)
                 (get which-key-instances root)
                 (get picker-instances root))
            sess @{:frame fid
                   :mode mode
                   :component comp-name
                   :root root
                   :state st
                   :on-close (or (get o :on-close) (get o :on-cancel))
                   :prev-capture? prev-cap?
                   :closed? false
                   :managed? true
                   :destroy-root? true}]
        (put placement :on-close (fn [_nid] (finalize-session-close! fid sess true)))
        (put frame-overlay-sessions fid sess)
        (native/ui/frame/set-node! fid :overlay root)
        (input/mode (if (= mode :key-hints) :capture :passthrough))
        (ui/float/open fid root placement)
        (when (and (not= mode :key-hints) st (number? (get st :entry)) (ui/node/alive? (get st :entry)))
          (let [entry (get st :entry)]
            (ui/node/focus! entry)
            (ui/node/set! entry @{:cursor -1})))
        true))))

(defn ui/overlay/close!
  "Close any active Overlay session on frame FID, optionally invoking `:on-close`."
  [fid &opt invoke-close?]
  (if-let [sess (picker-resolve-session fid)]
    (finalize-session-close! fid sess (if (nil? invoke-close?) true invoke-close?))
    false))

(defn ui/overlay/open?
  "Return true when an Overlay session is open on frame FID."
  [fid]
  (if-let [sess (get frame-overlay-sessions fid)]
    (and (not (get sess :closed?))
         (number? (get sess :root))
         (ui/node/alive? (get sess :root)))
    false))

(defn ui/overlay/state
  "Return Overlay state table for active session on frame FID, or nil."
  [fid]
  (when-let [sess (get frame-overlay-sessions fid)]
    (when (and (not (get sess :closed?))
               (number? (get sess :root))
               (ui/node/alive? (get sess :root)))
      (let [mode (get sess :mode)
            st (get sess :state)]
        (if (= mode :key-hints)
          @{:open true
            :mode :key-hints
            :query ""
            :placeholder ""
            :prompt-visible (not (empty? (or (when st (get st :prompt)) "")))
            :counter-visible false
            :selected-idx -1
            :selected-title ""
            :count (length (or (when st (get st :items)) @[]))}
          (let [entry (when st (get st :entry))
                lv (when st (get st :list-view))
                q (or (when (and (number? entry) (ui/node/alive? entry))
                        (ui/node/get entry :text))
                      (when st (get st :query))
                      "")
                stats (or (when (and (number? lv) (ui/node/alive? lv))
                            (ui/view/stats lv))
                          @{})
                sel (when (and (number? lv) (ui/node/alive? lv))
                      (ui/view/selection lv))]
            @{:open true
              :mode mode
              :query q
              :placeholder (string (or (when st (get st :placeholder)) ""))
              :prompt-visible (true? (when st (get st :prompt-visible?)))
              :counter-visible (true? (when st (get st :counter-visible?)))
              :selected-idx (if sel (get sel :index -1) -1)
              :selected-title (if sel (string (or (get sel :title) "")) "")
              :count (get stats :count 0)}))))))

(defn ui/overlay/set-items!
  "Update items (and optional COUNTER label override) on the active Overlay for frame FID."
  [fid items &opt counter]
  (when-let [sess (picker-resolve-session fid)]
    (when (not (get sess :closed?))
      (let [st (get sess :state)]
        (if (= (get sess :mode) :key-hints)
          (rebuild-which-key-cells! st items)
          (picker-set-items! st items counter))))))

(defn ui/overlay/entry-text
  "Return the current entry text string for the active Overlay on frame FID, or nil."
  [fid]
  (when-let [sess (picker-resolve-session fid)]
    (when (not (get sess :closed?))
      (if (= (get sess :mode) :key-hints)
        ""
        (let [st (get sess :state)
              entry (when st (get st :entry))]
          (or (when (and (number? entry) (ui/node/alive? entry))
                (ui/node/get entry :text))
              ""))))))

(defn ui/overlay/entry-text-set!
  "Programmatically set entry TEXT without firing `:on-change` on frame FID."
  [fid text]
  (if-let [sess (picker-resolve-session fid)]
    (if (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
      (picker-set-text-silent! (get sess :state) text)
      false)
    false))

(defn ui/overlay/focus-input!
  "Focus the Overlay query entry (cursor at end) on frame FID."
  [fid]
  (if-let [sess (picker-resolve-session fid)]
    (let [st (get sess :state)
          entry (when st (get st :entry))]
      (if (and (not (get sess :closed?))
               (not= (get sess :mode) :key-hints)
               (number? entry)
               (ui/node/alive? entry))
        (do
          (ui/node/focus! entry)
          (ui/node/set! entry @{:cursor -1})
          true)
        false))
    false))

(defn ui/overlay/move-selection!
  "Move the highlighted item in frame FID's active Overlay list by DELTA rows."
  [fid delta]
  (if-let [sess (picker-resolve-session fid)]
    (let [st (get sess :state)
          lv (when st (get st :list-view))
          entry (when st (get st :entry))]
      (if (and (not (get sess :closed?))
               (not= (get sess :mode) :key-hints)
               (number? lv)
               (ui/node/alive? lv))
        (do
          (when (and (not= delta 0) (> (get (or (ui/view/stats lv) @{}) :count 0) 0))
            (ui/view/move! lv delta))
          (sync-picker-chrome! st)
          (when (and (number? entry) (ui/node/alive? entry)
                     (not= (ui/node/focused fid) entry))
            (ui/node/focus! entry))
          true)
        false))
    false))

(defn ui/overlay/activate!
  "Activate the selected item (or raw text for `:eval`/text/password prompts) in frame FID's Overlay."
  [fid]
  (if-let [sess (picker-resolve-session fid)]
    (if (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
      (truthy? (picker-activate-impl! (get sess :state) false))
      false)
    false))

(defn ui/overlay/activate-raw!
  "Submit the raw entry text on frame FID's active Overlay."
  [fid]
  (if-let [sess (picker-resolve-session fid)]
    (if (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
      (truthy? (picker-activate-impl! (get sess :state) true))
      false)
    false))

(defn ui/overlay/scroll-list!
  "Scroll frame FID's active Overlay list vertically by DY pixels."
  [fid dy]
  (if-let [sess (picker-resolve-session fid)]
    (let [st (get sess :state)
          lv (when st (get st :list-view))]
      (if (and (not (get sess :closed?))
               (not= (get sess :mode) :key-hints)
               (number? lv)
               (ui/node/alive? lv))
        (ui/view/scroll-by lv dy)
        false))
    false))

(defn ui/overlay/cycle-meta!
  "Cycle `:meta-mode` (`:full` -> `:compact` -> `:hidden` -> `:full`) on frame FID's Overlay."
  [fid]
  (when (number? fid)
    (let [cur (normalize-meta-mode (or (get frame-overlay-prefs fid) overlay-default-meta))
          nxt (case cur
                :full :compact
                :compact :hidden
                :full)]
      (put frame-overlay-prefs fid nxt)
      (when-let [sess (picker-resolve-session fid)]
        (when (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
          (let [st (get sess :state)
                lv (when st (get st :list-view))]
            (when st (put st :meta-mode nxt))
            (when (and (number? lv) (ui/node/alive? lv))
              (ui/view/set! lv @{:meta-mode nxt})))))
      nxt)))

(defn ui/overlay/set-meta-style!
  "Set default `:meta-mode` (`:full`, `:compact`, `:hidden`) across Overlay instances."
  [mode]
  (let [mm (normalize-meta-mode mode)]
    (set overlay-default-meta mm)
    (each fid (keys frame-overlay-prefs)
      (put frame-overlay-prefs fid mm))
    (eachp [_fid sess] frame-overlay-sessions
      (when (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
        (let [st (get sess :state)
              lv (when st (get st :list-view))]
          (when st (put st :meta-mode mm))
          (when (and (number? lv) (ui/node/alive? lv))
            (ui/view/set! lv @{:meta-mode mm})))))
    mm))

(defn ui/overlay/set-default-width!
  "Set default Overlay panel width PX (clamped to [480, 1200])."
  [px]
  (when (number? px)
    (set overlay-default-width (min 1200 (max 480 (math/round px))))
    overlay-default-width))

(defn ui/overlay/refresh!
  "Refresh completions/items on frame FID's active Overlay using current entry state."
  [fid]
  (if-let [sess (picker-resolve-session fid)]
    (if (and (not (get sess :closed?)) (not= (get sess :mode) :key-hints))
      (picker-refresh! (get sess :state))
      false)
    false))

(defn ui/overlay/accept-completion!
  "Insert selected `:eval` completion symbol into frame FID's Overlay entry at cursor."
  [fid]
  (if-let [sess (picker-resolve-session fid)]
    (if (and (not (get sess :closed?)) (= (get sess :mode) :eval))
      (truthy? (picker-accept-eval-completion! (get sess :state)))
      false)
    false))

(defn ui/overlay/nodes
  "Return handle table (`:root`, `:header`, `:prompt-lbl`, `:entry`, `:counter-lbl`, `:list-view`, `:empty-lbl`, `:footer-lbl`, `:source`, or `:flow`/`:cells`) for frame FID's active Overlay, or nil."
  [fid]
  (when-let [sess (get frame-overlay-sessions fid)]
    (when (and (not (get sess :closed?))
               (number? (get sess :root))
               (ui/node/alive? (get sess :root)))
      (let [st (get sess :state)]
        (if (= (get sess :mode) :key-hints)
          @{:root (get st :root)
            :header (get st :header-box)
            :prompt-lbl (get st :prompt-lbl)
            :flow (get st :flow)
            :cells @[;(or (get st :cells) @[])]}
          @{:root (get st :root)
            :header (get st :header-box)
            :prompt-lbl (get st :prompt-lbl)
            :entry (get st :entry)
            :counter-lbl (get st :counter-lbl)
            :list-view (get st :list-view)
            :empty-lbl (get st :empty-lbl)
            :footer-lbl (get st :footer-lbl)
            :source (get st :active-source)})))))

# ---------- Public Overlay interface (17 canonical symbols + Page Layer stays C++) ----------

(defn- closed-state-table []
  @{:open false
    :mode :none
    :query ""
    :placeholder ""
    :prompt-visible false
    :counter-visible false
    :selected-idx -1
    :selected-title ""
    :count 0})

(defn overlay/session/open
  "Open modal floating Overlay session (:command, :picker, :search, :key-hints, :prompt, :password, :eval)."
  [opts]
  (if-let [fid (resolve-frame nil)]
    (truthy? (ui/overlay/open! fid opts))
    false))

(defn overlay/session/close
  "Close the active Overlay session on the current frame."
  []
  (when-let [fid (resolve-frame nil)]
    (ui/overlay/close! fid true))
  nil)

(defn overlay/state/open?
  "Return true if an Overlay session is open on the current frame."
  []
  (if-let [fid (resolve-frame nil)]
    (truthy? (ui/overlay/open? fid))
    false))

(defn overlay/state/get
  "Return current Overlay mode, prompt/counter visibility, selection, item count, and entry text."
  []
  (if-let [fid (resolve-frame nil)]
    (or (ui/overlay/state fid) (closed-state-table))
    (closed-state-table)))

(defn overlay/items/set
  "Update result ITEMS and optional COUNTER-STR badge displayed in the active Overlay."
  [items &opt counter-str]
  (when-let [fid (resolve-frame nil)]
    (ui/overlay/set-items! fid items counter-str))
  nil)

(defn overlay/meta/cycle
  "Cycle Overlay item metadata display mode (:full -> :compact -> :hidden)."
  []
  (when-let [fid (resolve-frame nil)]
    (ui/overlay/cycle-meta! fid))
  nil)

(defn overlay/meta/style-set
  "Set Overlay item metadata layout style (:full, :compact, or :hidden)."
  [style]
  (ui/overlay/set-meta-style! style)
  nil)

(defn overlay/width/set
  "Set nominal Overlay panel width PX."
  [px]
  (ui/overlay/set-default-width! px)
  nil)

(defn overlay/list/scroll
  "Scroll the active Overlay result list vertically by DY pixels."
  [dy]
  (if-let [fid (resolve-frame nil)]
    (truthy? (ui/overlay/scroll-list! fid dy))
    false))

(defn overlay/selection/move
  "Move active selection in the Overlay result list by DELTA rows."
  [delta]
  (if-let [fid (resolve-frame nil)]
    (truthy? (ui/overlay/move-selection! fid delta))
    false))

(defn overlay/selection/activate
  "Activate the currently selected item in the active Overlay list."
  []
  (if-let [fid (resolve-frame nil)]
    (truthy? (ui/overlay/activate! fid))
    false))

(defn overlay/activate-raw
  "Submit raw entry text when activating prompt/password/search/eval Overlays."
  [&opt frame-id]
  (if-let [fid (resolve-frame frame-id)]
    (truthy? (ui/overlay/activate-raw! fid))
    false))

(defn overlay/entry/text-set
  "Set the Overlay entry text programmatically without firing `:on-change`."
  [text]
  (if-let [fid (resolve-frame nil)]
    (truthy? (ui/overlay/entry-text-set! fid text))
    false))

(defn overlay/entry/text
  "Return current text inside the active Overlay entry box on FRAME-ID (or current frame), or nil."
  [&opt frame-id]
  (when-let [fid (resolve-frame frame-id)]
    (ui/overlay/entry-text fid)))

(defn overlay/completion/accept
  "Insert selected `:eval`-mode completion symbol into the Overlay entry."
  []
  (if-let [fid (resolve-frame nil)]
    (truthy? (ui/overlay/accept-completion! fid))
    false))

(defn overlay/completion/refresh
  "Re-evaluate completion candidates for the current Overlay entry token."
  []
  (if-let [fid (resolve-frame nil)]
    (truthy? (ui/overlay/refresh! fid))
    false))

(defn overlay/input/focus
  "Focus the active Overlay query entry."
  []
  (if-let [fid (resolve-frame nil)]
    (truthy? (ui/overlay/focus-input! fid))
    false))

# Populate root forwarder table (set up early in init.janet for frozen/early plugins).
(when-let [tbl (dyn :overlay/impl-table)]
  (put tbl :session/open overlay/session/open)
  (put tbl :session/close overlay/session/close)
  (put tbl :state/open? overlay/state/open?)
  (put tbl :state/get overlay/state/get)
  (put tbl :items/set overlay/items/set)
  (put tbl :meta/cycle overlay/meta/cycle)
  (put tbl :meta/style-set overlay/meta/style-set)
  (put tbl :width/set overlay/width/set)
  (put tbl :list/scroll overlay/list/scroll)
  (put tbl :selection/move overlay/selection/move)
  (put tbl :selection/activate overlay/selection/activate)
  (put tbl :activate-raw overlay/activate-raw)
  (put tbl :entry/text-set overlay/entry/text-set)
  (put tbl :entry/text overlay/entry/text)
  (put tbl :completion/accept overlay/completion/accept)
  (put tbl :completion/refresh overlay/completion/refresh)
  (put tbl :input/focus overlay/input/focus))

# ---------- Frame cleanup & cancellation hooks ----------

(hook/add :on-frame-close :ui-overlay-cleanup
  (fn [fid]
    (when (number? fid)
      (when-let [sess (get frame-overlay-sessions fid)]
        (put frame-overlay-sessions fid nil)
        (put sess :closed? true)
        (let [st (get sess :state)
              mode (get sess :mode)]
          (when st
            (put st :closed? true)
            (if (= mode :key-hints)
              (destroy-which-key-state! st)
              (destroy-picker-state! st)))))
      (each k (keys picker-instances)
        (when-let [st (get picker-instances k)]
          (when (= (get st :frame) fid)
            (put st :closed? true)
            (destroy-picker-state! st))))
      (each k (keys which-key-instances)
        (when-let [st (get which-key-instances k)]
          (when (= (get st :frame) fid)
            (put st :closed? true)
            (destroy-which-key-state! st))))
      (put frame-overlay-prefs fid nil)))
  {:priority 79})

(hook/add :on-cancel :frame-cancel
  (fn [handled _fid key capture? pop? ov?]
    (if handled
      handled
      (cond
        (and (completion/visible?) (or (= key "ESC") (= key "C-g")))
        (do (completion/hide) true)
        (and (not capture?) (or (= key "ESC") (= key "C-g")))
        (cond
          pop? (do (ui/popover/hide) true)
          ov? (do (overlay/session/close) true)
          :else false)
        (and capture? pop? (or (= key "ESC") (= key "C-g") (= key "q")))
        (do (ui/popover/hide) true)
        :else false))))
