# runtime/modes.janet — Composable Modes, Keymaps, Count Prefixes, key-hints & Help

(import context :prefix "")
(import hooks :prefix "")
(import commands :prefix "")
(import selection :prefix "")

(def modes/registry @{})
(def modes/buffer-modes @{})
(def modes/global-map @{})
(def modes/overlay-map @{})

# Describe-key state lives here so `help/describe-key` can start it; the
# dispatcher in runtime/input.janet consumes it. All other transient key state
# (counts, prefixes, hint timers) is owned by input.janet.
(var modes/describe-key-active false)
(var modes/describe-prefix-keys @[])
(var modes/describe-key-fn nil)
(var modes/key-hints-delay-ms 280)
(var modes/reset-input nil)

(defn modes/set-describe-key-fn
  "Register callback `(fn [path res] ...)` run when one-shot key description resolves."
  [f]
  (set modes/describe-key-fn f))
(defn modes/register [name spec]
  (put modes/registry name
       {:name name
        :doc (or (spec :doc) "")
        :priority (spec :priority)
        :slots (spec :slots)
        :local-vars (spec :local-vars)
        :hooks (spec :hooks)
        :keymap (or (spec :keymap) @{})
        :on-enable (spec :on-enable)
        :on-disable (spec :on-disable)
        :modeline (or (spec :modeline) (string name))}))

(defmacro defmode
  "Define a composable mode with :keymap, :on-enable, :on-disable, :modeline."
  [name spec]
  ~(modes/register ,name ,spec))

(defn mode/list [buf-id] (or (get modes/buffer-modes buf-id) @[]))
(defn mode/active? [buf-id mode-kw] (not (nil? (find |(= $ mode-kw) (mode/list buf-id)))))
(defn mode/enable "Enable `mode-kw` on `buf-id`, prepending it so the newest mode takes precedence."
  [buf-id mode-kw]
  (def list (or (get modes/buffer-modes buf-id) @[]))
  (put modes/buffer-modes buf-id list)
  (unless (find |(= $ mode-kw) list)
    (array/insert list 0 mode-kw)
    (when-let [spec (get modes/registry mode-kw)
               on-en (spec :on-enable)]
      (on-en buf-id))
    (hook/run :on-mode-change buf-id mode-kw true))
  true)

(defn mode/disable [buf-id mode-kw]
  (when-let [list (get modes/buffer-modes buf-id)]
    (when (find |(= $ mode-kw) list)
      (put modes/buffer-modes buf-id (filter |(not= $ mode-kw) list))
      (when-let [spec (get modes/registry mode-kw)
                 on-dis (spec :on-disable)]
        (on-dis buf-id))
      (hook/run :on-mode-change buf-id mode-kw false)
      true)))

# selection.janet is imported above, before these mode/* functions exist, so it
# cannot import them back (circular import) and cannot name them directly at
# compile time. This explicit injection is REQUIRED, not a load-order thunk: the
# C++ key path runs `input/handle` in a call_global fiber whose (curenv) does
# not reach this module env or the root env. Register at load time, before any
# key event, so the shared CARET->VISUAL transition works from every call path.
(selection/set-mode-fns mode/enable mode/disable mode/active?)

(defn mode/toggle [buf-id mode-kw]
  (if (mode/active? buf-id mode-kw)
    (do (mode/disable buf-id mode-kw) false)
    (do (mode/enable buf-id mode-kw) true)))

(defn- insert-nested-key [root keys action]
  (var cur root)
  (for i 0 (- (length keys) 1)
    (def k (keys i))
    (def nxt (get cur k))
    (unless (table? nxt)
      (def sub @{})
      (put cur k sub)
      (set cur sub))
    (when (table? nxt) (set cur nxt)))
  (put cur (last keys) action))

(defn bind-global [key-spec action]
  # Bindings are the single source of truth. Key hints are derived from the
  # finished keymaps by `modes/derive-key-hints`, never hand-maintained here.
  (if (or (tuple? key-spec) (array? key-spec))
    (insert-nested-key modes/global-map key-spec action)
    (put modes/global-map key-spec action)))

(defn- add-derived-hint [action key-path]
  (when (or (string? action) (symbol? action) (keyword? action))
    (def name (string action))
    (def hint key-path)
    (def old (get commands/key-hints name))
    (when (and (not (empty? hint))
               (or (nil? old) (not (string/find hint old))))
      (commands/set-key-hint name (if (or (nil? old) (empty? old))
                                    hint
                                    (string old " | " hint))))))

(defn- walk-hints [kmap prefix]
  (when (or (table? kmap) (struct? kmap))
    (eachp [k v] kmap
      (when (string? k)
        (def path (if (empty? prefix) k (string prefix " " k)))
        (if (or (table? v) (struct? v))
          (walk-hints v path)
          (add-derived-hint v path))))))

(defn modes/derive-key-hints
  "Derive every command key hint from the actual mode and global keymaps.
   Walks the same nested tables as `modes/collect-bindings` (including the
   SPC leader map): no hint string is maintained in a second place. Idempotent;
   call once after all modes and bindings have been registered."
  []
  (eachp [_ spec] modes/registry (walk-hints (spec :keymap) ""))
  (walk-hints modes/global-map "")
  true)

(defn modes/start-describe-key []
  (set modes/describe-key-active true)
  (array/clear modes/describe-prefix-keys)
  (ui/notification/send :info "Describe key: press any key sequence..." {:timeout-ms 4000}))

(var modes/*explicit-count* nil)

# ---------- text-entry mode transitions & primitives ----------

(defn- input-ctx [] (context/current))
(defn- input-bid [] (context/buffer))
(defn- editor-move [delta]
  (when-let [bid (input-bid)]
    (def st (or (editor/cursor bid) @{:pos 0 :len 0}))
    (def len (get st :len 0))
    (editor/cursor/set (max 0 (min len (+ (get st :pos 0) delta))) bid)))

(defn- editor-delete [delta] (when-let [bid (input-bid)] (editor/delete delta bid)))
(defn- editor-kill-to-end []
  (when-let [bid (input-bid)]
    (def st (or (editor/cursor bid) @{:pos 0 :len 0}))
    (editor/delete (- (get st :len 0) (get st :pos 0)) bid)))

(defn- editor-kill-to-start []
  (when-let [bid (input-bid)]
    (def st (or (editor/cursor bid) @{:pos 0 :len 0}))
    (editor/delete (- 0 (get st :pos 0)) bid)))

(defcmd input/normal-mode "Leave insert mode and return to normal key dispatch" [&opt bid]
  # When called from IPC/eval there is no :input/ctx, so fall back to the
  # focused buffer; otherwise a mode can stay active and swallow the next key.
  (def target (or bid (input-bid) (buf/focus/current)))
  (when target
    (mode/disable target :insert-mode)
    (mode/disable target :repl-visual-mode)
    (selection/clear :repl target))
  (when (= :passthrough (input/mode)) (input/mode :capture))
  # input.janet is imported after modes.janet and installs its reset here.
  (when modes/reset-input (modes/reset-input))
  true)

(defcmd input/insert-mode "Enter text-entry mode on the focused buffer" [&opt bid]
  (def target (or bid (input-bid)))
  (when target (mode/enable target :insert-mode))
  (input/mode :passthrough)
  true)

(defn- insert-escape []
  (if (or (completion/doc-visible?) (completion/visible?))
    (do (completion/hide) true)
    (do (input/normal-mode) true)))

(defn- insert-tab [back?]
  (if (completion/visible?)
    (completion/move (if back? -1 1))
    (completion/show))
  true)

(defn- insert-updown [delta]
  (if (completion/visible?)
    (completion/move delta)
    (repl/history/move delta))
  true)

(defn- insert-navigate [delta]
  (cond
    (completion/doc-visible?) (completion/doc-scroll (* delta 56))
    (completion/visible?) (completion/move delta)
    :else (repl/history/move delta))
  true)

(defn- insert-return []
  # With no visible completion, leave the key unconsumed so the entry activates
  # (submits the line) through GTK/IME.
  (when (completion/visible?) (completion/accept) true))

(defn- insert-any [_cnt key-str]
  # C++ names the space key "SPC"; everything else printable is one character.
  (def ch (if (= key-str "SPC") " " key-str))
  (if (and (= (length ch) 1) (>= (ch 0) 32))
    @{:consumed true :insert ch :forward false}
    @{:consumed false :insert nil :forward true}))

(defmode :insert-mode
  {:keymap @{"ESC" (fn [_ _] (insert-escape))
             "C-g" (fn [_ _] (insert-escape))
             "C-a" (fn [_ _] (when-let [b (input-bid)] (editor/home b)) true)
             "C-e" (fn [_ _] (when-let [b (input-bid)] (editor/end b)) true)
             "C-b" (fn [_ _] (editor-move -1) true)
             "C-f" (fn [_ _] (editor-move 1) true)
             "C-d" (fn [_ _] (editor-delete 1) true)
             "C-h" (fn [_ _] (editor-delete -1) true)
             "BS" (fn [_ _] (editor-delete -1) true)
             "DEL" (fn [_ _] (editor-delete 1) true)
             "C-k" (fn [_ _] (editor-kill-to-end) true)
             "C-u" (fn [_ _] (editor-kill-to-start) true)
             "C-l" (fn [_ _] (repl/display/clear) true)
             "PGUP" (fn [_ _] (repl/history/scroll -80) true)
             "PGDN" (fn [_ _] (repl/history/scroll 80) true)
             "C-n" (fn [_ _] (insert-navigate 1))
             "C-p" (fn [_ _] (insert-navigate -1))
             "TAB" (fn [_ _] (insert-tab false))
             "S-TAB" (fn [_ _] (insert-tab true))
             "UP" (fn [_ _] (insert-updown -1))
             "DOWN" (fn [_ _] (insert-updown 1))
             "RET" (fn [_ _] (insert-return))
             :any insert-any}
   :modeline "INSERT"})

(defmode :repl-visual-mode
  # Same keymap as every VISUAL buffer. repl/enter-visual registers the :repl
  # handlers that give h/j/k/l (and arrows), y and ESC/C-g/v their REPL meaning.
  # The legacy keyword stays so existing REPL transitions/E2E checks hold.
  {:keymap selection/visual-keymap :modeline "VISUAL"})

(def modes/short-labels
  @{"command-prompt" "commands"
    "completion/open-unified-switcher" "switch"
    "completion/open-all-buffers" "all buffers"
    "completion/open-search" "search"
    "file/open-portal" "open"
    "library/grid-mode" "grid"
    "file/picker" "files"
    "image/picker" "images"
    "library/open" "library"
    "completion/open-recents" "recents"
    "config/reload" "reload cfg"
    "doc/reload-active" "reload doc"
    "completion/open-buffers" "buffers"
    "buf/kill" "kill"
    "buf/next" "next"
    "buf/prev" "prev"
    "welcome/open" "welcome"
    "pane/focus-left" "left"
    "pane/focus-down" "down"
    "pane/focus-up" "up"
    "pane/focus-right" "right"
    "pane/swap-left" "swap L"
    "pane/swap-down" "swap D"
    "pane/swap-up" "swap U"
    "pane/swap-right" "swap R"
    "pane/split-vertical" "vsplit"
    "pane/split-horizontal" "hsplit"
    "pane/close-current" "close"
    "pane/maximize" "only"
    "pane/layout/balance" "balance"
    "pane/resize-wider" "wider"
    "pane/resize-narrower" "narrower"
    "pane/resize-taller" "taller"
    "pane/resize-shorter" "shorter"
    "pane/layout/undo" "undo"
    "pane/layout/redo" "redo"
    "frame/new-window" "new frame"
    "ui/toggle-toc" "toc"
    "completion/open-toc-jump" "toc jump"
    "doc/recolor-dark" "dark"
    "doc/recolor-sepia" "sepia"
    "theme/select" "theme"
    "ui/toggle-progress" "progress"
    "dialogue/toggle" "dialogue"
    "magnifier/toggle" "magnifier"
    "discord/toggle" "discord"
    "ui/toggle-zen" "zen"
    "repl/toggle" "repl"
    "repl/popup" "repl popup"
    "eval/expression" "eval"
    "completion/open-bookmarks" "bookmarks"
    "bookmark/add" "add mark"
    "completion/open-clipboard-ring" "clipboard"
    "completion/clear-search" "clear"
    "yomitan/lookup-at-point" "lookup"
    "yomitan/import-file" "import"
    "yomitan/download-prompt" "dl url"
    "yomitan/download-defaults" "dl EN+JP"
    "ocr/run-page" "ocr page"
    "ocr/run-region" "ocr region"
    "ocr/run-document" "ocr doc"
    "log/open" "log"
    "analytics/open" "analytics"
    "help/describe-key" "key help"
    "help/bindings" "bindings"
    "describe/function" "describe fn"
    "describe/command" "describe cmd"
    "describe/variable" "describe var"
    "describe/option" "describe opt"
    "describe/mode" "describe mode"
    "describe/hook" "describe hook"
    "describe/buffer" "describe buf"
    "describe/errors" "errors"
    "where-is" "where is"
    "apropos" "apropos"
    "session/save" "save"
    "session/restore" "restore"
    "doc/goto-top" "first page"
    "tts/toggle-play" "play/pause"
    "tts/stop" "stop"
    "tts/bake-chapter" "bake chap"
    "tts/bake-book" "bake book"
    "tts/cast-editor" "cast"
    "tts/chapter-picker" "chapters"
    "tts/seek-back" "-10s"
    "tts/seek-forward" "+10s"
    "tts/speed-up" "faster"
    "tts/speed-down" "slower"
    "tts/toggle-bar" "toggle bar"
    "tts/rebake" "rebake"
    "tts/recast" "recast"
    "tts/inspect" "inspect"
    "tts/export" "export"
    "tts/voices" "voices"
    "tts/status" "status"
    "tts/library" "library"
    "tts/doctor" "doctor"
    "tts/clear" "clear"})

(defn modes/short-label [val]
  (cond
    (or (table? val) (struct? val))
    (let [lbl (string (or (get val :_label) "+prefix"))]
      (if (> (length lbl) 16) (string/slice lbl 0 16) lbl))
    (or (string? val) (symbol? val) (keyword? val))
    (let [s (string val)]
      (or (get modes/short-labels s)
          (let [slashes (or (string/find-all "/" s) @[])
                tail (if (> (length slashes) 0)
                       (string/slice s (+ (last slashes) 1))
                       s)
                clean (->> tail
                           (string/replace-all "-" " ")
                           (string/trim))]
            (if (> (length clean) 16)
              (string/slice clean 0 16)
              clean))))
    (function? val) "fn"
    true (let [s (string val)] (if (> (length s) 16) (string/slice s 0 16) s))))

(defn- describe-action [val]
  (cond
    (or (table? val) (struct? val)) (or (get val :_label) "+prefix")
    (or (string? val) (symbol? val) (keyword? val))
    (if-let [c (get commands/registry (string val))]
      (if (empty? (c :desc))
        (c :name)
        (string (c :name) " — " (c :desc)))
      (string val))
    (function? val) "lambda"
    (string val)))

(defn modes/collect-bindings [&opt frame-id]
  (def fid (or frame-id (frame/window/current)))
  (def pid (when fid (frame/focus/pane fid)))
  (def bid (when pid (pane/buffer/get pid)))
  (def out @[])
  (def seen @{})
  (defn walk [kmap prefix src]
    (when (or (table? kmap) (struct? kmap))
      (eachp [k v] kmap
        (when (string? k)
          (def key-seq (if (empty? prefix) k (string prefix " " k)))
          (if (or (table? v) (struct? v))
            (walk v key-seq src)
            (unless (get seen key-seq)
              (put seen key-seq true)
              (array/push out {:id key-seq
                               :title key-seq
                               :hint src
                               :sub (describe-action v)
                               :meta (string "[" src "] " (describe-action v))})))))))
  (when bid
    (each mode-kw (mode/list bid)
      (when-let [spec (get modes/registry mode-kw)] (walk (spec :keymap) "" (string mode-kw)))))
  (walk modes/global-map "" "global")
  (sort out (fn [a b] (< (a :title) (b :title))))
  out)
