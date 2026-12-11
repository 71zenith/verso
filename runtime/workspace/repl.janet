# runtime/workspace/repl.janet — Completion Popup, REPL Buffer, Print Primitives & Direct Eval

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/commands :prefix "")
(import core/config :prefix "")
(import core/modes :prefix "")
(import ui/log :prefix "")
(import core/util :prefix "")
(import core/history :prefix "")
(import core/input :prefix "")
(import ui/nodes :prefix "")
(import ui/components :prefix "")
(import workspace/selection :prefix "")
(import workspace/clipboard :prefix "")

(var repl/root-env nil)
(var repl/buf-id nil)
(var repl/last-exit 0)

# The two remaining C++ history primitives are pure UI accessors: one returns
# the REPL transcript, the other clears the live transcript/entry. Neither
# stores history any more — history.janet owns that state.
(def repl/history/text-cfun repl/history/text)
(def repl/history/clear-cfun repl/history/clear)
(defn repl/status
  "Return the exit status table `@{:exit n}` from the last REPL command evaluation."
  []
  @{:exit repl/last-exit})
(defn repl/set-env
  "Set the root Janet environment table used for REPL evaluation and symbol completion."
  [env]
  (set repl/root-env env))
(defn repl/load-history
  "Load up to LIMIT recent REPL input strings from persistent history."
  [&opt limit]
  (def lim (max 1 (or limit 500)))
  (map |(get $ :item_key) (history/recent :repl lim)))

(defn repl/record-command
  "Persist non-empty CMD to `:repl` history (deduplicated against last entry) and advance cursor."
  [cmd]
  (def c (string/trim (string (or cmd ""))))
  (unless (empty? c)
    (def last-cmd (get (first (history/recent :repl 1)) :item_key))
    (when (not= last-cmd c) (history/push :repl c))
    # H2: direct entry activation (src/ui/frame.cpp calls this) used to push
    # without moving the history cursor. After walking back with k and then
    # submitting from the GTK entry, the cursor stayed at the old index and
    # the next k skipped the newest commands. Keep the cursor at the draft
    # end whenever a command is recorded. `history/push` itself never touches
    # the cursor, and `repl/history/set` (which pushes directly) is unaffected.
    (history/set-cursor :repl (length (history/list :repl)))))

# Compatibility wrappers: the canonical store is `history/push :repl` and the
# navigation cursor lives in history.janet. C++ only renders the chosen value
# into the live entry (or the transcript for `text`).
(defn- repl/entry-text-set [text fid]
  (if (nil? fid)
    (repl/entry/text-set text)
    (repl/entry/text-set text fid)))

(defn- repl/entry-text [fid]
  (def st (if (nil? fid) (repl/cursor/state) (repl/cursor/state fid)))
  (string (or (get st :text) "")))

(defn repl/history/move
  "Step REPL entry history backward/forward by DELTA entries while preserving the active draft."
  [delta &opt fid]
  (def n (min 1000 (if (< delta 0) (- delta) delta)))
  (def total (length (history/list :repl)))
  # The first step back saves the in-flight draft; C++ no longer keeps one.
  (when (and (> n 0) (< delta 0) (= (get (history/cursor :repl) :index total) total))
    (history/set-draft :repl (repl/entry-text fid)))
  (for _ 0 n
    (if-let [value (if (< delta 0) (history/prev :repl) (history/next :repl))]
      (repl/entry-text-set value fid)
      # At the draft end, stepping forward again restores the saved draft.
      (when (and (> delta 0) (= (get (history/cursor :repl) :index total) total))
        (when-let [draft (history/draft :repl)] (repl/entry-text-set draft fid)))))
  true)

(when-let [t (dyn :runtime/seam-impl-table)]
  (put t :repl/history/move repl/history/move))

(defn repl/history/text
  "Return the visible transcript text in the REPL buffer for frame FID (or current frame)."
  [&opt fid]
  (if (nil? fid)
    (repl/history/text-cfun)
    (repl/history/text-cfun fid)))

(defn repl/history/clear
  "Clear persistent `:repl` history entries and reset the REPL transcript/entry for FID."
  [&opt fid]
  (history/clear :repl)
  (history/set-cursor :repl 0)
  (if (nil? fid)
    (repl/history/clear-cfun)
    (repl/history/clear-cfun fid)))

(defn repl/history/set
  "Replace persistent `:repl` history with the string items in ARGS and reset cursor to end."
  [& args]
  (def items (last args))
  (when (indexed? items)
    (history/clear :repl)
    (each it items
      (def s (string/trim (string (or it ""))))
      (unless (empty? s) (history/push :repl s)))
    (history/set-cursor :repl (length (history/list :repl))))
  true)

(defn- resolve-color [c pal]
  (cond
    (keyword? c)
    (case c
      :ok (pal :base0D)
      :info (pal :base07)
      :warn (pal :base09)
      :err (pal :base0A)
      :error (pal :base0A)
      :muted (pal :base04)
      :accent (pal :base09)
      (or (get pal c) (pal :base05)))
    (string? c) c
    (pal :base05)))

(defn- ensure-nl [s] (if (or (empty? s) (string/has-suffix? "\n" s)) s (string s "\n")))
(defn- target-frame [fid] (or fid (frame/window/current)))
(defn repl/color "Print styled line in the REPL buffer using a palette keyword or hex color." [col & args]
  (when-let [fid (frame/window/current)]
    (def pal (theme/palette))
    (def fg (resolve-color col pal))
    (def txt (ensure-nl (string/join (map string args) " ")))
    (repl/output/markup-append fid (string "<span foreground=\"" (util/pango-escape fg) "\">" (util/pango-escape txt) "</span>"))
    txt))

(defn repl/print "Print formatted text (no trailing newline required) directly into REPL output." [& args]
  (def txt (string/join (map string args) " "))
  (when-let [fid (frame/window/current)] (repl/output/append fid txt))
  nil)

(defn repl/println "Print line to REPL output followed by a newline." [& args]
  (def txt (string (string/join (map string args) " ") "\n"))
  (when-let [fid (frame/window/current)] (repl/output/append fid txt))
  nil)

(defn repl/printf "Format string cleanly with `string/format` and print to REPL output." [fmt & args]
  (def txt (ensure-nl (string/format fmt ;args)))
  (when-let [fid (frame/window/current)] (repl/output/append fid txt))
  nil)

(defn repl/pp "Pretty-print any Janet value cleanly to REPL output." [val &opt fid]
  (def buf @"")
  (with-dyns [:out buf] (pp val))
  (def txt (ensure-nl (string buf)))
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base07) "\">" (util/pango-escape txt) "</span>")))
  val)

(defn repl/ok
  "Append an `[OK]` status line containing MSG to the REPL output for frame FID."
  [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base0D) "\" weight=\"bold\">[OK]</span> "
              "<span foreground=\"" (pal :base05) "\">" (util/pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/info
  "Append a muted informational line MSG to the REPL output for frame FID."
  [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base04) "\">" (util/pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/warn
  "Append a highlighted `[WARN]` line MSG to the REPL output for frame FID."
  [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base09) "\" weight=\"bold\">[WARN]</span> "
              "<span foreground=\"" (pal :base06) "\">" (util/pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/err
  "Append a highlighted `[ERR]` error line MSG to the REPL output for frame FID."
  [msg &opt fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base0A) "\" weight=\"bold\">[ERR]</span> "
              "<span foreground=\"" (pal :base0A) "\">" (util/pango-escape (ensure-nl (string msg))) "</span>")))
  msg)

(defn repl/hr
  "Append a horizontal rule of CH repeated WIDTH times (default 48) to the REPL output."
  [&opt ch width fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (def unit (or ch "─"))
    (def w (max 8 (min 120 (or width 48))))
    (def line (string/repeat unit w))
    (repl/output/markup-append f
      (string "<span foreground=\"" (pal :base03) "\">" (util/pango-escape line) "\n</span>"))))

(defn repl/table "Render a sequence of structs/tables or tuples as an aligned monospace table in REPL."
  [rows &opt cols fid]
  (when-let [f (target-frame fid)]
    (def pal (theme/palette))
    (if (empty? rows)
      (repl/info "(empty)" f)
      (do
        (def ks
          (if cols
            cols
            (let [r0 (first rows)]
              (if (or (table? r0) (struct? r0))
                (sort (keys r0) |(< (string $0) (string $1)))
                (range (length r0))))))
        (def widths @{})
        (each k ks (put widths k (length (string k))))
        (each r rows
          (each k ks
            (def s (string (get r k "")))
            (put widths k (max (get widths k 0) (min 40 (length s))))))
        (defn fmt-row [getter]
          (string/join
            (seq [k :in ks]
              (def w (get widths k 8))
              (def s (string (getter k)))
              (def clipped (if (> (length s) w) (string (string/slice s 0 (max 1 (- w 1))) "…") s))
              (string clipped (string/repeat " " (max 0 (- w (length clipped))))))
            "  "))
        (def hdr (fmt-row |(string $)))
        (def sep (string/repeat "─" (length hdr)))
        (repl/output/markup-append f
          (string "<span foreground=\"" (pal :base06) "\" weight=\"bold\">" (util/pango-escape hdr) "</span>\n"
                  "<span foreground=\"" (pal :base03) "\">" (util/pango-escape sep) "</span>\n"))
        (each r rows (repl/output/append f (string (fmt-row |(get r $ "")) "\n")))))))

(defn- format-val-short [v]
  (def buf @"")
  (with-dyns [:out buf] (pp v))
  (string/trimr (string buf) "\n"))

(defn repl/eval-captured "Evaluate Janet source string in the root env while capturing stdout and stderr."
  [code]
  (def src (string (or code "")))
  (def env (or repl/root-env (curenv)))
  (def out-buf @"")
  (def err-buf @"")
  (try
    (do
      (def p (parser/new))
      (parser/consume p src)
      (parser/eof p)
      (var res nil)
      (with-dyns [:out out-buf :err err-buf]
        (while (parser/has-more p)
          (def form (parser/produce p))
          (set res (eval form env))))
      (if (= (parser/status p) :error)
        @{:ok false :stdout (string out-buf) :stderr (string err-buf) :err (or (parser/error p) "parse error")}
        @{:ok true :value res :formatted (format-val-short res) :stdout (string out-buf) :stderr (string err-buf)}))
    ([err _fib] @{:ok false :stdout (string out-buf) :stderr (string err-buf) :err (string err)})))

(defn repl/eval-line
  "Evaluate `code` inside the interactive REPL on frame `fid` with captured I/O and formatted output."
  [fid code]
  (def r (repl/eval-captured code))
  (when (not (empty? (get r :stdout ""))) (repl/output/append fid (ensure-nl (get r :stdout ""))))
  (when (not (empty? (get r :stderr ""))) (repl/warn (get r :stderr "") fid))
  (set repl/last-exit (if (get r :ok) 0 1))
  (if (get r :ok)
    (repl/ok (get r :formatted "nil") fid)
    (repl/err (get r :err "error") fid))
  r)

(defn repl/submit
  "Submit the current input line from REPL buffer BID on frame FID (or accept an active completion)."
  [fid bid]
  (when (and (number? fid) (number? bid))
    (if (completion/visible? fid)
      (do
        (completion/accept fid)
        true)
      (let [code (string (or (editor/text bid) ""))
            trimmed (string/trim code)]
        (if (empty? trimmed)
          false
          (do
            (repl/output/append fid (string "> " code "\n"))
            (repl/entry/text-set "" bid)
            (repl/record-command code)
            (repl/eval-line fid code)
            true))))))

(defn window/split-and-switch
  "Split the current pane and show `buf-id` in the new one. Direction defaults
   to :horizontal (a window below the current one)."
  [buf-id &opt dir]
  (def fid (frame/window/current))
  (def pid (pane/focus/current))
  (when (and fid pid buf-id)
    (def ratio (if (= (or dir :horizontal) :horizontal) (or (get-opt :repl/popup-ratio 0.7) 0.7) 0.5))
    (if-let [npid (pane/layout/split pid (or dir :horizontal) nil ratio)]
      (do
        (pane/buffer/set npid buf-id)
        (pane/focus/id npid)
        npid))))

# Editor cursor positions are UTF-8 *character* offsets (GTK iter offsets),
# while string/slice takes byte offsets. Slice [a,b) by character index.
(defn- repl/slice-chars [s a b]
  (def n (length s))
  (var i 0)
  (var bi 0)
  (var bs nil)
  (var be nil)
  (while (< bi n)
    (when (= i a) (set bs bi))
    (when (= i b) (set be bi) (break))
    (def c (s bi))
    (+= bi (cond (< c 0x80) 1 (< c 0xE0) 2 (< c 0xF0) 3 true 4))
    (++ i))
  (set be (or be n))
  (if (nil? bs) "" (string/slice s bs be)))

(defn- repl/visual-bid [bid]
  (or (when (dyn :verso/context) (context/buffer)) bid))

(defn- repl/exit-visual [bid]
  (mode/disable bid :caret-mode)
  (mode/disable bid :repl-visual-mode)
  (selection/clear :repl bid)
  true)

(defn- repl/visual-move [bid cnt dx dy]
  (def b (repl/visual-bid bid))
  (if (not= dx 0)
    (for _ 0 cnt
      (let [s (or (editor/cursor b) @{:pos 0 :len 0})]
        (editor/cursor/set
          (max 0 (min (get s :len 0) (+ (get s :pos 0) dx))) b)))
    (for _ 0 cnt (repl/history/move dy)))
  (selection/move :repl (get (or (editor/cursor b) @{:pos 0}) :pos 0) b))

(defn- repl/visual-edge [bid end?]
  (def b (repl/visual-bid bid))
  (def s (or (editor/cursor b) @{:pos 0 :len 0}))
  (editor/cursor/set (if end? (get s :len 0) 0) b)
  (selection/move :repl (get (or (editor/cursor b) @{:pos 0}) :pos 0) b))

# Word motions for normal/CARET/VISUAL modes. :pos/:len from
# repl/cursor/state are UTF-8 character indices, so classify one entry per
# codepoint (not per byte) and index the resulting array with those same
# character indices.
(defn- repl/codepoints [s] (util/codepoints s true))

(defn- repl/word-class [cp]
  (cond
    (or (and (>= cp 48) (<= cp 57))
        (and (>= cp 65) (<= cp 90))
        (and (>= cp 97) (<= cp 122))
        (= cp 95)
        (> cp 127)) :word
    (or (= cp 32) (= cp 9) (= cp 10) (= cp 11) (= cp 12) (= cp 13) (= cp 0x3000)) :space
    :punct))

(defn- repl/word-forward [txt pos len]
  (if (>= pos len) len
    (do
      (def cls (map repl/word-class (repl/codepoints txt)))
      (defn kind [i] (get cls i :space))
      (var i pos)
      (def k (kind i))
      # skip the current run (word/punct/space), then any separating spaces
      (while (and (< i len) (= (kind i) k)) (++ i))
      (while (and (< i len) (= (kind i) :space)) (++ i))
      i)))

(defn- repl/word-backward [txt pos]
  (if (<= pos 0) 0
    (do
      (def cls (map repl/word-class (repl/codepoints txt)))
      (defn kind [i] (get cls i :space))
      (var i (dec pos))
      (while (and (>= i 0) (= (kind i) :space)) (-- i))
      (if (< i 0) 0
        (do
          (def k (kind i))
          (while (and (>= i 0) (= (kind i) k)) (-- i))
          (inc i))))))

(defn- repl/word-bounds [txt pos]
  "Character-index [start end) bounds of the word/punctuation run at POS."
  (def cls (map repl/word-class (repl/codepoints txt)))
  (def n (length cls))
  (defn kind [i] (get cls i :space))
  (var p (max 0 (min n pos)))
  # On whitespace, snap back to the preceding word (or stay put at BOF).
  (when (and (< p n) (= (kind p) :space))
    (var q p)
    (while (and (> q 0) (= (kind (dec q)) :space)) (-- q))
    (set p (if (> q 0) (dec q) q)))
  (when (and (< p n) (not= (kind p) :space))
    (def k (kind p))
    (var s p)
    (while (and (> s 0) (= (kind (dec s)) k)) (-- s))
    (var e p)
    (while (and (< e n) (= (kind e) k)) (++ e))
    @[s e]))

(defn- repl/visual-word [bid cnt dir]
  "Move CNT word(s) forward/backward within the REPL entry (CARET + VISUAL)."
  (def b (repl/visual-bid bid))
  (for _ 0 (max 1 (or cnt 1))
    (def st (or (editor/cursor b) @{:pos 0 :len 0}))
    (def txt (string (or (editor/text b) "")))
    (def to (if (neg? dir)
              (repl/word-backward txt (get st :pos 0))
              (repl/word-forward txt (get st :pos 0) (get st :len 0))))
    (editor/cursor/set to b))
  (selection/move :repl (get (or (editor/cursor b) @{:pos 0}) :pos 0) b))

(defn- repl/point-copy [bid]
  "CARET y: copy the word under the caret (not a single char), then leave CARET."
  (def b (repl/visual-bid bid))
  (def st (or (editor/cursor b) @{:pos 0 :len 0}))
  (def pos (get st :pos 0))
  (def txt (string (or (editor/text b) "")))
  (def bounds (repl/word-bounds txt pos))
  (def start (if bounds (bounds 0) pos))
  (def end (if bounds (bounds 1) (inc pos)))
  (def sel (repl/slice-chars txt start end))
  (unless (empty? sel)
    (clipboard/copy sel b 1)
    (ui/notification/send :info (string "Copied " (length sel) " chars") {:timeout-ms 1800})
    (repl/exit-visual bid))
  sel)

(defn- repl/make-visual-handlers [bid]
  @{:move (fn [cnt dx dy] (repl/visual-move bid cnt dx dy))
    :word (fn [cnt dir] (repl/visual-word bid cnt dir))
    :edge (fn [end?] (repl/visual-edge bid end?))
    :copy (fn [] (commands/run "repl/visual-copy"))
    :exit (fn [] (repl/exit-visual bid))})

# REPL's legacy :repl-visual-mode keyword stays visible to E2E and the modeline,
# but all cursor/selection state flows through the shared :repl domain.
(defn- repl/register-caret [bid]
  (def visual (repl/make-visual-handlers bid))
  # Keep the legacy direct-registration path working too; the same table is
  # handed to the generic caret toggle as its VISUAL stage.
  (selection/register-visual bid visual)
  (selection/register-caret bid
    @{:domain :repl
      :position (fn [&opt _b] (get (or (editor/cursor bid) (repl/cursor/state)) :pos 0))
      :move (fn [cnt dx dy &opt _b] (repl/visual-move bid cnt dx dy))
      :point-copy (fn [&opt _b] (repl/point-copy bid))
      :visual visual
      :visual-mode :repl-visual-mode
      :on-exit (fn [&opt _b] (repl/exit-visual bid))})
  visual)

# Plain alias for legacy callers (the E2E probe uses this name). Unlike the old
# thunk this is bound at load time, so `repl/ensure-buffer` can call the real
# function directly and no `(set ...)` after definition is involved.
(def repl/register-caret-fn repl/register-caret)

(defn repl/ensure-buffer
  "Ensure the internal `*REPL*` buffer exists with caret policy registered, returning its buffer id."
  []
  (def alive? (util/buf-alive? repl/buf-id))
  (unless alive? (set repl/buf-id (buf/lifecycle/create :repl {:title "*REPL*" :internal true})))
  # The `v` binding calls selection/caret-toggle directly, so the REPL policy
  # must already be registered when the buffer comes into existence.
  (repl/register-caret repl/buf-id)
  repl/buf-id)

(defcmd repl/popup "Open *REPL* in a new pane below the current one" []
  (window/split-and-switch (repl/ensure-buffer) :horizontal))

(var repl/return-buf nil)
(defn- find-repl-pane [fid]
  (when-let [bid repl/buf-id] (find (fn [pid] (= (pane/buffer/get pid) bid)) (frame/layout/panes fid))))

(defn- repl/open-buffer [&opt fid]
  "Open REPL as a normal buffer in the current pane. Never creates panes and
   never steals focus for the input entry."
  (when-let [f (or fid (frame/window/current))
             pid (frame/focus/pane f)]
    (def rbid (repl/ensure-buffer))
    (unless (mode/active? rbid :repl-mode) (mode/enable rbid :repl-mode))
    (def cur (pane/buffer/get pid))
    (if (and cur (= cur rbid))
      rbid
      (do
        (when (and cur (not= cur rbid)) (set repl/return-buf cur))
        (pane/buffer/set pid rbid)
        rbid))))

(defn- repl/close-buffer [&opt fid pid]
  (when-let [f (or fid (frame/window/current))
             rbid repl/buf-id
             target (or pid (frame/focus/pane f))]
    (when (= (pane/buffer/get target) rbid)
      (def back (or (and repl/return-buf (find |(= $ repl/return-buf) (buf/lifecycle/list)) repl/return-buf)
                    (find |(and (number? $) (not= $ rbid) (not= (buf/state/title $) "scratch")) (buf/lifecycle/list))))
      (when back (pane/buffer/set target back))
      (set repl/return-buf nil)
      back)))

(defcmd repl/toggle "Open or close the REPL buffer in the current pane" [&opt fid]
  (when-let [f (or fid (frame/window/current))]
    (if-let [pid (find-repl-pane f)]
      (repl/close-buffer f pid)
      (repl/open-buffer f))))

(defcmd repl/enter-insert "Enter INSERT mode in the REPL entry" []
  # Ensure the REPL buffer/view (and therefore its entry widget) exists and the
  # pane is focused. Focusing the pane installs the frame's active entry;
  # repl/input/focus then grabs keyboard focus and flips capture off. Both are
  # idempotent when already in a REPL pane. Key policy lives in :insert-mode.
  (def fid (frame/window/current))
  (when fid
    (repl/open-buffer fid)
    (when-let [pid (find (fn [p] (= (pane/buffer/get p) repl/buf-id))
                         (frame/layout/panes fid))]
      (when (not= pid (frame/focus/pane fid)) (pane/focus/id pid)))
    (repl/input/focus fid))
  (when-let [pid (when fid (frame/focus/pane fid))]
    (when-let [bid (pane/buffer/get pid)] (mode/enable bid :insert-mode)))
  true)

# :repl-mode binds "v" to the command *name* "selection/caret-toggle". The
# shared service normally registers that name itself; ensure it exists in case
# it was loaded before commands/register was reachable from its environment.
(unless (get (get commands/registry "selection/caret-toggle") :fn)
  (commands/register "selection/caret-toggle"
                     "Two-stage selection: CARET -> VISUAL -> exit"
                     selection/caret-toggle))

(defcmd repl/enter-visual "Compat: stage REPL CARET, then let the shared toggle promote to VISUAL" []
  (when-let [fid (frame/window/current)]
    (when-let [pid (frame/focus/pane fid)]
      (when-let [bid (pane/buffer/get pid)]
        (repl/register-caret bid)
        (selection/caret-toggle))))
  true)

(defcmd repl/visual-copy "Copy the selected REPL transcript text" []
  (when-let [fid (frame/window/current)]
    (when-let [pid (frame/focus/pane fid)]
      (when-let [bid (pane/buffer/get pid)]
        (def line (string (or (editor/text bid) "")))
        (def rng (selection/range :repl bid))
        # H3: VISUAL is no longer cosmetic. selection/range :repl is the single
        # source of the anchor/cursor, and editor positions are insertion
        # offsets, so [start,end) is exactly the highlighted text. A zero-width
        # or absent selection keeps the old fallback (entry line, or the whole
        # transcript when the entry is blank) so existing REPL flows still work.
        (def txt
          (if (and rng (> (rng :end) (rng :start)))
            (repl/slice-chars line (rng :start) (rng :end))
            (if (empty? (string/trim line)) (repl/history/text fid) line)))
        (unless (empty? txt)
          (clipboard/copy txt bid 1)
          (ui/notification/send :info (string "Copied " (length txt) " chars") {:timeout-ms 1800}))
        (mode/disable bid :caret-mode)
        (mode/disable bid :repl-visual-mode)
        (selection/clear :repl bid)
        txt))))


(defn- repl/active-bid []
  (context/buffer))

(defn- repl/cursor-step [delta]
  (when-let [bid (repl/active-bid)]
    (def st (or (editor/cursor bid) @{:pos 0 :len 0}))
    (editor/cursor/set (max 0 (min (get st :len 0) (+ (get st :pos 0) delta))) bid)))

(defn- repl/move-to-edge [end?]
  (when-let [bid (repl/active-bid)]
    (def st (or (editor/cursor bid) @{:pos 0 :len 0}))
    (editor/cursor/set (if end? (get st :len 0) 0) bid)))

(defn- repl/move-word [forward?]
  (when-let [bid (repl/active-bid)]
    (def st (or (editor/cursor bid) @{:pos 0 :len 0}))
    (def txt (string (or (editor/text bid) "")))
    (def to (if forward?
              (repl/word-forward txt (get st :pos 0) (get st :len 0))
              (repl/word-backward txt (get st :pos 0))))
    (editor/cursor/set to bid)))

(defmode :repl-mode
  {:doc "Major mode for the interactive `*REPL*` buffer (normal navigation, insert prompt, and history)."
   :keymap @{"i" "repl/enter-insert"
             "RET" "repl/enter-insert"
             # vim motions: h/l move the input cursor, j/k walk command history.
             "h" (fn [c _] (for _ 0 c (repl/cursor-step -1)) true)
             "l" (fn [c _] (for _ 0 c (repl/cursor-step 1)) true)
             "j" (fn [c _] (for _ 0 c (repl/history/move 1)) true)
             "k" (fn [c _] (for _ 0 c (repl/history/move -1)) true)
             # line/word motions, all computed in Janet from editor primitives.
             "0" (fn [_ _] (repl/move-to-edge false) true)
             "$" (fn [_ _] (repl/move-to-edge true) true)
             "w" (fn [c _] (for _ 0 c (repl/move-word true)) true)
             "b" (fn [c _] (for _ 0 c (repl/move-word false)) true)
             # append/insert: move the input cursor, then enter insert mode.
             "A" (fn [_ _] (repl/move-to-edge true) (repl/enter-insert))
             "I" (fn [_ _] (repl/move-to-edge false) (repl/enter-insert))
             "v" "selection/caret-toggle"
             "q" "repl/toggle"
             "ESC" "input/normal-mode"
             "C-g" "input/normal-mode"}
   :priority 300
   :modeline "REPL"})

(hook/add :on-frame-new :repl-frame-setup
  (fn [fid]
    (history/set-cursor :repl (length (history/list :repl)))
    (def msg (string/trim (string (or (get-opt :repl/welcome-message) ""))))
    (when (not (empty? msg))
      (def cur-hist (repl/history/text fid))
      (when (empty? cur-hist) (repl/info msg fid))))
  {:priority 40})

(defn- resolve-root-val [sym-str]
  (def sym (symbol sym-str))
  (var cur (or repl/root-env (curenv)))
  (var found nil)
  (while (and cur (nil? found))
    (def entry (get cur sym))
    (when (table? entry) (set found (get entry :value)))
    (set cur (table/getproto cur)))
  found)

(defn- walk-env-symbols [env seen out]
  (var cur env)
  (while cur
    (eachp [k v] cur
      (when (symbol? k)
        (def sname (string k))
        (unless (or (string/has-prefix? "_" sname) (get seen sname))
          (put seen sname true)
          (def meta (if (table? v) v @{}))
          (def val (get meta :value))
          (def kind
            (cond
              (cfunction? val) "cfun"
              (function? val) "fn"
              (get meta :macro) "macro"
              "var"))
          (def doc-str (or (get meta :doc) ""))
          (array/push out {:sym sname :kind kind :doc (if (string? doc-str) doc-str "")}))))
    (set cur (table/getproto cur))))

(defn repl/all-symbols
  "Return sorted `[{:sym :kind :doc}]` entries for every non-private binding in `repl/root-env`."
  []
  (def seen @{})
  (def out @[])
  (walk-env-symbols (or repl/root-env (curenv)) seen out)
  (sort out (fn [a b] (< (a :sym) (b :sym))))
  out)

(defn repl/complete "Return completion candidates [{:sym :kind :doc}] matching `prefix`." [prefix]
  (def pfx (or prefix ""))
  (def lo-pfx (string/ascii-lower pfx))
  (def seen @{})
  (def raw @[])
  # Collect runtime + root bindings
  (walk-env-symbols (or repl/root-env (curenv)) seen raw)
  # Add registered prompt commands not already present
  (eachp [cname entry] commands/registry
    (unless (get seen cname)
      (put seen cname true)
      (array/push raw {:sym cname :kind "cmd" :doc (or (entry :desc) "")})))
  # Add :option keywords from config/options when prefix begins with ":".
  # `(string :keyword)` drops the leading colon, so re-add it explicitly.
  (when (string/has-prefix? ":" pfx)
    (eachp [okw meta] config/options
      (def okey (string ":" okw))
      (unless (get seen okey)
        (put seen okey true)
        (array/push raw {:sym okey :kind "opt" :doc (or (get meta :doc) "")}))))
  # Rank exact prefix matches ahead of substring matches
  (def prefix-hits @[])
  (def sub-hits @[])
  (each item raw
    (def s (item :sym))
    (def slo (string/ascii-lower s))
    (cond
      (or (empty? lo-pfx) (string/has-prefix? lo-pfx slo))
      (array/push prefix-hits item)
      (string/find lo-pfx slo)
      (array/push sub-hits item)))
  (sort prefix-hits (fn [a b] (< (a :sym) (b :sym))))
  (sort sub-hits (fn [a b] (< (a :sym) (b :sym))))
  (def combined @[;prefix-hits ;sub-hits])
  (if (> (length combined) 32)
    (array/slice combined 0 32)
    combined))

(defn- one-line [s] (string/trim (string/replace-all "\n" " " (string (or s "")))))
(defcmd describe/functions "List matching functions with one-line docs in REPL" [&opt prefix]
  (each line
        (map (fn [c]
               (string (c :sym) " [" (c :kind) "]"
                       (if (empty? (c :doc)) "" (string " - " (one-line (c :doc))))))
             (repl/complete (or prefix "")))
    (repl/println line))
  true)

(defn state/current
  "Return a table describing the focused frame, pane, buffer, document state, and active modes."
  []
  (def fid (frame/window/current))
  (def pid (when fid (frame/focus/pane fid)))
  (def bid (when pid (pane/buffer/get pid)))
  (def info (when (and bid (= (buf/state/type bid) :document)) (doc/state/info bid)))
  @{ :frame fid
     :pane pid
     :buf bid
     :type (when bid (string (buf/state/type bid)))
     :title (when bid (buf/state/title bid))
     :page (get info :page)
     :pages (get info :pages)
     :zoom (get info :zoom)
     :recolor (get info :recolor)
     :modes (when bid (mode/list bid))})

(defn cmd/find
  "Filter registered commands matching substring QUERY across id, subtitle, and key hint."
  [query]
  (def q (string/ascii-lower (or query "")))
  (filter (fn [c]
            (or (empty? q)
                (string/find q (string/ascii-lower (string (c :id))))
                (string/find q (string/ascii-lower (string (c :sub))))
                (string/find q (string/ascii-lower (string (c :hint))))))
          (commands/list)))

(defn opt/find
  "Filter registered configuration options matching substring QUERY in name or doc."
  [query]
  (def q (string/ascii-lower (or query "")))
  (filter (fn [o]
            (or (empty? q)
                (string/find q (string/ascii-lower (string (o :name))))
                (string/find q (string/ascii-lower (string (o :doc))))))
          (config/list-options)))

(defn db/tables
  "Return sorted list of SQLite table names in verso's database."
  []
  (db/sql/query "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name;"))
(defn db/count
  "Return the row count for safe SQL identifier TABLE (or `:invalid-table-name`)."
  [table]
  (def name (string table))
  (var ok (> (length name) 0))
  (when ok
    (for i 0 (length name)
      (def ch (name i))
      (unless (or (and (>= ch 65) (<= ch 90))
                  (and (>= ch 97) (<= ch 122))
                  (and (>= ch 48) (<= ch 57))
                  (= ch 95))
        (set ok false))))
  (if ok
    (db/sql/query (string "SELECT count(*) AS n FROM " name ";"))
    :invalid-table-name))

(defn buf/find
  "Return open buffer `{:id :title :type}` records whose title contains TEXT."
  [text]
  (def q (string/ascii-lower (or text "")))
  (map (fn [bid] @{:id bid :title (buf/state/title bid) :type (string (buf/state/type bid))})
       (filter (fn [bid]
                 (or (empty? q)
                     (string/find q (string/ascii-lower (string (buf/state/title bid))))))
               (buf/lifecycle/list))))

(defn doc/outline
  "Return simplified `{:page :title}` TOC entries for document buffer BID (or current buffer)."
  [&opt bid]
  (def target (or bid (get (state/current) :buf)))
  (when (and target (= (buf/state/type target) :document))
    (map (fn [e] @{:page (get e :page) :title (get e :title)}) (doc/content/toc target))))

(defn log/tail
  "Return the last N lines (default 20) of text from `*Logs*`."
  [&opt n]
  (def lines (string/split "\n" (log/get-text)))
  (def k (min (length lines) (or n 20)))
  (string/join (array/slice lines (- (length lines) k)) "\n"))

(defn repl/history
  "Return the visible REPL transcript string for the current frame."
  []
  (if-let [fid (frame/window/current)]
    (repl/history/text fid)
    ""))

(defn repl/clear
  "Clear REPL history and transcript text for FID (or current frame)."
  [&opt fid]
  (repl/history/clear fid))
(defn theme/swatches
  "Return a table mapping `:base00`..`:base0F` hex color strings from the active theme palette."
  []
  (def pal (theme/palette))
  (def out @{})
  (eachp [k v] pal (when (string/has-prefix? "base" (string k)) (put out (string k) v)))
  out)

(defn session/dump
  "Return the current serialized workspace session snapshot table."
  []
  (when-let [f (resolve-root-val "session/collect-snapshot")] (when (function? f) (f))))
(defn tts/status-full
  "Return combined audio playback state and resolved `tts/state` table for diagnostics."
  []
  (def st (resolve-root-val "tts/state"))
  @{:audio (audio/playback/state) :tts st})

(defcmd eval/expression "Evaluate a Janet expression cleanly without opening REPL" []
  (history/set-cursor :overlay (length (history/list :overlay)))
  (overlay/session/open
    {:mode :eval
     :preset :wide
     :placeholder "Eval expression"
     :items (fn [tok]
              (map (fn [c]
                     (def docline (one-line (c :doc)))
                     {:id (c :sym)
                      :title (c :sym)
                      :sub (c :kind)
                      :hint (if (> (length docline) 42)
                              (string (string/slice docline 0 41) "…")
                              docline)})
                   (repl/complete tok)))
     :on-select (fn [code]
                  (def trimmed (string/trim (string (or code ""))))
                  (when (not (empty? trimmed))
                    (repl/record-command trimmed)
                    (history/push :overlay trimmed)
                    (history/set-cursor :repl (length (history/list :repl)))
                    (when-let [fid (frame/window/current)]
                      (repl/output/append fid (string "> " trimmed "\n")))
                    (def r (repl/eval-captured trimmed))
                    (when-let [fid (frame/window/current)]
                      (when (not (empty? (get r :stdout "")))
                        (repl/output/append fid (ensure-nl (get r :stdout ""))))
                      (when (not (empty? (get r :stderr "")))
                        (repl/warn (get r :stderr "") fid))
                      (set repl/last-exit (if (get r :ok) 0 1))
                      (if (get r :ok)
                        (repl/ok (get r :formatted "nil") fid)
                        (repl/err (get r :err "error") fid))
                      (hook/run :on-header-refresh))
                    (if (get r :ok)
                      (let [out-txt (string/trim (get r :stdout ""))
                            msg (if (not (empty? out-txt))
                                  (string out-txt "  => " (get r :formatted "nil"))
                                  (string "=> " (get r :formatted "nil")))]
                        (ui/notification/send :info msg {:timeout-ms 2500}))
                      (ui/notification/send :error (string "Eval error: " (get r :err "error")) {:timeout-ms 3200}))))}))

# ---------- :repl pane widget ----------

(def- repl-instances @{})

(defn- normalize-repl-input-position [raw]
  (let [pos (keyword (or raw :bottom))]
    (if (find |(= $ pos) [:bottom :top :left :right :inline])
      pos
      :bottom)))

(defn- build-repl-component [props ctx]
  (let [fid (or (get ctx :frame) (get props :frame) (frame/window/current))
        pid (or (get ctx :pane) (get props :pane))
        bid (or (get ctx :buf) (get props :buf))
        input-pos (normalize-repl-input-position (get props :input-position))
        prompt-str (string (or (get props :prompt) ">"))
        wrap-val (if (nil? (get props :wrap)) true (get props :wrap))
        on-submit (get props :on-submit)
        on-change (get props :on-change)
        horiz? (or (= input-pos :left) (= input-pos :right))
        inline? (= input-pos :inline)
        input-first? (or (= input-pos :top) (= input-pos :left))
        root (ui/node/new :box @{:frame fid
                                 :orientation (if horiz? :horizontal :vertical)
                                 :spacing 0
                                 :hexpand true
                                 :vexpand true
                                 :css-class "lr-repl-pane"})
        scroll (ui/node/new :scroll @{:frame fid
                                      :hpolicy :never
                                      :vpolicy :automatic
                                      :propagate-natural-width false
                                      :propagate-natural-height false
                                      :hexpand true
                                      :vexpand true})
        tv-props @{:frame fid
                   :editable false
                   :cursor-visible false
                   :focusable true
                   :wrap wrap-val
                   :hexpand true
                   :vexpand true
                   :css-class "lr-repl-history"}
        _ (when (number? bid) (put tv-props :buffer bid))
        text-view (ui/node/new :text tv-props)
        entry-props @{:frame fid
                      :hexpand true
                      :route-keys :modes
                      :css-class "lr-repl-entry"}
        _ (when (number? bid) (put entry-props :editor-buffer bid))
        _ (when inline? (put entry-props :placeholder prompt-str))
        entry (ui/node/new :entry entry-props)
        st @{:root root
             :scroll scroll
             :text text-view
             :entry entry
             :prompt-bar nil
             :prompt-lbl nil
             :input-position input-pos
             :prompt prompt-str
             :wrap wrap-val
             :buf bid
             :pane pid
             :frame fid}]
    (ui/node/append! scroll text-view)
    (ui/node/on text-view :press
      (fn [_ev]
        (when-let [cur-pid (get st :pane)]
          (when (> cur-pid 0)
            (pane/focus/id cur-pid)))))
    (ui/node/on entry :focus-in
      (fn [_ev]
        (when-let [cur-pid (get st :pane)]
          (when (and (number? fid) (> cur-pid 0))
            (native/ui/pane/focus-from-entry fid cur-pid)))
        (input/mode :passthrough)))
    (ui/node/on entry :change
      (fn [ev]
        (when (function? on-change)
          (on-change ev))
        (when (number? fid)
          (completion/show fid))))
    (ui/node/on entry :activate
      (fn [ev]
        (if (function? on-submit)
          (on-submit ev)
          (when (and (number? fid) (number? bid))
            (repl/submit fid bid)))))
    (var prompt-bar nil)
    (var prompt-lbl nil)
    (when (not inline?)
      (set prompt-bar
           (ui/node/new :box @{:frame fid
                               :orientation :horizontal
                               :spacing 6
                               :hexpand (not horiz?)
                               :valign (if horiz? :start :fill)
                               :css-class "lr-repl-prompt-bar"}))
      (set prompt-lbl
           (ui/node/new :label @{:frame fid
                                 :text prompt-str
                                 :css-class "lr-repl-prompt-label"}))
      (ui/node/append! prompt-bar prompt-lbl)
      (ui/node/append! prompt-bar entry)
      (put st :prompt-bar prompt-bar)
      (put st :prompt-lbl prompt-lbl))
    (if inline?
      (do
        (ui/node/append! root scroll)
        (ui/node/append! root entry))
      (if input-first?
        (do
          (ui/node/append! root prompt-bar)
          (ui/node/append! root scroll))
        (do
          (ui/node/append! root scroll)
          (ui/node/append! root prompt-bar))))
    (put repl-instances root st)
    root))

(ui/component/register :repl
  @{:doc "Built-in interactive REPL pane component (`:input-position`, `:prompt`, `:wrap`)."
    :props @{:input-position :bottom :prompt ">" :wrap true}
    :build build-repl-component
    :destroy
    (fn [node _ctx]
      (put repl-instances node nil))
    :on-pane-rebind
    (fn [node new-pid]
      (when-let [st (get repl-instances node)]
        (put st :pane new-pid)))
    :nodes
    (fn [node]
      (or (get repl-instances node) @{}))}
  :builtin)
