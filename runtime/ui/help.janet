# runtime/ui/help.janet — Self-Documenting Help System (*Help* buffer, describe/*, apropos, where-is).
# Ownership: global *Help* buffer, help navigation history, and link cross-references.
# Public API: help/open, help/render, help/follow-link, help/back, help/close, help/dump-api,
#             describe/command, describe/function, describe/variable, describe/option,
#             describe/mode, describe/hook, describe/keymap, describe/buffer, describe/component,
#             describe/key, describe/errors, apropos, where-is.

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/vars :prefix "")
(import core/scope :prefix "")
(import core/commands :prefix "")
(import core/advice :prefix "")
(import core/modes :prefix "")
(import core/keymaps :prefix "")
(import core/input :prefix "")
(import core/config :prefix "")
(import ui/prompt :prefix "")
(import core/errors :prefix "")
(import workspace/repl :prefix "")
(import ui/components :prefix "")
(import core/util :prefix "")
(import ui/links :prefix "")

(var help/buf-id nil)
(var help/return-buf nil)
(var help/lines @[])
(var help/line-offsets @[])
(var help/cursor-line 0)
(def help/history @[])
(var help/last-text "")
(var help/last-title "*Help*")

(defn- pp-short [v]
  (def buf @"")
  (with-dyns [:out buf] (pp v))
  (string/trimr (string buf) "\n"))

(defn- normalize-kw [name]
  (def s (string/trim (string (or name ""))))
  (def clean (if (string/has-prefix? ":" s) (string/slice s 1) s))
  (keyword clean))

(defn- normalize-str-name [name]
  (def s (string/trim (string (or name ""))))
  (if (string/has-prefix? ":" s) (string/slice s 1) s))

(defn- ensure-help-buffer []
  (unless (util/buf-alive? help/buf-id)
    (def bid (buf/lifecycle/create :text {:title "*Help*" :internal true :content ""}))
    (set help/buf-id bid)
    (mode/enable bid :help-mode)
    (scope/on-close (scope/ensure :buffer bid :global)
      (fn [_]
        (set help/buf-id nil))
      40))
  help/buf-id)

(defn- render-line-markup [line pal]
  (def accent (util/valid-css-color (get pal :base0B) "#5fafff"))
  (def hdr (util/valid-css-color (get pal :base09) "#ffaf00"))
  (def text-col (util/valid-css-color (get pal :base05) "#e6e6e6"))
  (def s (string (or line "")))
  (cond
    (or (string/has-prefix? "===" s) (string/has-prefix? "---" s))
    (string "<span foreground=\"" hdr "\" weight=\"bold\">" (util/pango-escape s) "</span>")
    (string/find "[[" s)
    (let [out @[]
          n (length s)]
      (var pos 0)
      (while (< pos n)
        (if-let [open-idx (string/find "[[" s pos)
                 close-idx (string/find "]]" s (+ open-idx 2))]
          (do
            (when (> open-idx pos)
              (array/push out (string "<span foreground=\"" text-col "\">"
                                      (util/pango-escape (string/slice s pos open-idx))
                                      "</span>")))
            (def link-txt (string/slice s open-idx (+ close-idx 2)))
            (array/push out (string "<span foreground=\"" accent "\" underline=\"single\">"
                                    (util/pango-escape link-txt)
                                    "</span>"))
            (set pos (+ close-idx 2)))
          (do
            (array/push out (string "<span foreground=\"" text-col "\">"
                                    (util/pango-escape (string/slice s pos))
                                    "</span>"))
            (set pos n))))
      (string/join out ""))
    (string "<span foreground=\"" text-col "\">" (util/pango-escape s) "</span>")))

(var describe-cmd-fn nil)
(var describe-fn-fn nil)
(var describe-var-fn nil)
(var describe-opt-fn nil)
(var describe-mode-fn nil)
(var describe-hook-fn nil)
(var describe-keymap-fn nil)
(var describe-buf-fn nil)
(var describe-component-fn nil)
(var describe-errors-fn nil)

(defn- follow-help-target [tgt]
  (when (and (string? tgt) (not (empty? tgt)))
    (cond
      (string/has-prefix? "cmd:" tgt)
      (when describe-cmd-fn (describe-cmd-fn (string/slice tgt 4)))
      (string/has-prefix? "fn:" tgt)
      (when describe-fn-fn (describe-fn-fn (string/slice tgt 3)))
      (string/has-prefix? "var:" tgt)
      (when describe-var-fn (describe-var-fn (string/slice tgt 4)))
      (string/has-prefix? "opt:" tgt)
      (when describe-opt-fn (describe-opt-fn (string/slice tgt 4)))
      (string/has-prefix? "mode:" tgt)
      (when describe-mode-fn (describe-mode-fn (string/slice tgt 5)))
      (string/has-prefix? "hook:" tgt)
      (when describe-hook-fn (describe-hook-fn (string/slice tgt 5)))
      (string/has-prefix? "keymap:" tgt)
      (when describe-keymap-fn (describe-keymap-fn (string/slice tgt 7)))
      (string/has-prefix? "buf:" tgt)
      (when describe-buf-fn (describe-buf-fn (scan-number (string/slice tgt 4))))
      (string/has-prefix? "component:" tgt)
      (when describe-component-fn (describe-component-fn (normalize-kw (string/slice tgt 10))))
      (string/has-prefix? "errors" tgt)
      (when describe-errors-fn (describe-errors-fn))
      (get commands/registry tgt)
      (when describe-cmd-fn (describe-cmd-fn tgt))
      (get config/options (normalize-kw tgt))
      (when describe-opt-fn (describe-opt-fn (normalize-kw tgt)))
      (get vars/defs tgt)
      (when describe-var-fn (describe-var-fn tgt))
      (get modes/registry (normalize-kw tgt))
      (when describe-mode-fn (describe-mode-fn (normalize-kw tgt)))
      (or (get hook/defs (normalize-kw tgt)) (get hook/table (normalize-kw tgt)))
      (when describe-hook-fn (describe-hook-fn (normalize-kw tgt)))
      (ui/component/get (normalize-kw tgt))
      (when describe-component-fn (describe-component-fn (normalize-kw tgt)))
      (when describe-fn-fn (describe-fn-fn tgt)))))

(defn- register-help-links [bid]
  (links/clear bid :help)
  (def offsets @[])
  (var byte-off 0)
  (for i 0 (length help/lines)
    (array/push offsets byte-off)
    (def ln (string (or (help/lines i) "")))
    (def n (length ln))
    (var pos 0)
    (while (< pos n)
      (if-let [open-idx (string/find "[[" ln pos)
               close-idx (string/find "]]" ln (+ open-idx 2))]
        (do
          (def tgt (string/slice ln (+ open-idx 2) close-idx))
          (when (not (empty? tgt))
            (links/register bid
              @{:id (string "help:" i ":" open-idx)
                :start (+ byte-off open-idx)
                :end (+ byte-off close-idx 2)
                :target @{:function (fn [_spec] (follow-help-target tgt))}
                :help tgt
                :owner :help
                :priority 100}))
          (set pos (+ close-idx 2)))
        (set pos n)))
    (+= byte-off (+ n 1)))
  (set help/line-offsets offsets))

(defn help/render
  "Write TEXT safely into the *Help* buffer without changing pane focus. Returns TEXT."
  [text &opt title]
  (def raw (string (or text "")))
  (def ttl (string (or title "*Help*")))
  (when (and (not (empty? help/last-text)) (not= raw help/last-text))
    (array/push help/history @{:text help/last-text :title help/last-title})
    (when (> (length help/history) 30)
      (array/remove help/history 0)))
  (set help/last-text raw)
  (set help/last-title ttl)
  (set help/lines (string/split "\n" raw))
  (set help/cursor-line 0)
  (def bid (ensure-help-buffer))
  (when bid
    (try (buf/state/title bid ttl) ([_ _] nil))
    (unless (mode/active? bid :help-mode) (mode/enable bid :help-mode))
    (def pal (theme/palette))
    (text/content/set bid "")
    (each ln help/lines
      (text/content/markup-append bid (string (render-line-markup ln pal) "\n")))
    (register-help-links bid)
    (try (text/scroll/to bid :top) ([_ _] nil)))
  raw)

(defn help/open
  "Open TEXT in the *Help* buffer and display it in the focused pane when a frame exists.
   Safely escapes Pango markup and renders `[[target]]` cross-reference links. Returns TEXT."
  [text &opt title]
  (def rendered (help/render text title))
  (when-let [bid help/buf-id
             fid (try (frame/window/current) ([_ _] nil))
             pid (try (frame/focus/pane fid) ([_ _] nil))]
    (def cur (try (pane/buffer/get pid) ([_ _] nil)))
    (when (and cur (not= cur bid))
      (set help/return-buf cur))
    (pane/buffer/set pid bid)
    (hook/run :on-buf-switch bid))
  rendered)

(defn help/get-text "Return the last rendered *Help* text." [] help/last-text)

(defn- extract-link-from-line [line]
  (when (string? line)
    (when-let [s (string/find "[[" line)
               e (string/find "]]" line (+ s 2))]
      (string/slice line (+ s 2) e))))

(defn- find-link-at-or-after [start-line]
  (def n (length help/lines))
  (var found nil)
  (var i (max 0 (min (- n 1) start-line)))
  (while (and (< i n) (nil? found))
    (set found (extract-link-from-line (help/lines i)))
    (+= i 1))
  (unless found
    (set i 0)
    (while (and (< i (min n start-line)) (nil? found))
      (set found (extract-link-from-line (help/lines i)))
      (+= i 1)))
  found)

(defn- find-registered-link-at-or-after [bid line-idx]
  (when (util/buf-alive? bid)
    (def n (length help/lines))
    (def clamped (if (> n 0) (max 0 (min (- n 1) line-idx)) 0))
    (def line-start (or (get help/line-offsets clamped) 0))
    (def line-len (if (< clamped n) (length (string (or (help/lines clamped) ""))) 0))
    (def line-end (+ line-start line-len))
    (or (links/at bid line-start)
        (let [all (links/list bid)]
          (var on-line nil)
          (var after nil)
          (var before nil)
          (each s all
            (def st (s :start))
            (cond
              (and (>= st line-start) (< st line-end))
              (when (or (nil? on-line) (< st (on-line :start)))
                (set on-line s))
              (>= st line-start)
              (when (or (nil? after) (< st (after :start)))
                (set after s))
              (< st line-start)
              (when (or (nil? before) (< st (before :start)))
                (set before s))))
          (when-let [pick (or on-line after before)]
            (links/at bid (pick :start)))))))

(defn help/follow-link
  "Follow explicit TARGET or the `[[target]]` cross-reference at/after the *Help* cursor line."
  [&opt target]
  (if (and (string? target) (not (empty? target)))
    (follow-help-target target)
    (if-let [spec (find-registered-link-at-or-after help/buf-id help/cursor-line)]
      (links/activate help/buf-id (spec :id))
      (when-let [tgt (find-link-at-or-after help/cursor-line)]
        (follow-help-target tgt)))))

(defn help/back
  "Return to the previous page in *Help* navigation history."
  []
  (when (> (length help/history) 0)
    (def prev (array/pop help/history))
    (def cur help/last-text)
    (set help/last-text "")
    (def out (help/open (prev :text) (prev :title)))
    out))

(defn help/close
  "Close *Help* and return the focused pane to its previous buffer."
  []
  (when-let [bid help/buf-id
             fid (try (frame/window/current) ([_ _] nil))
             pid (try (frame/focus/pane fid) ([_ _] nil))]
    (def back
      (or (when (and help/return-buf (util/buf-alive? help/return-buf) (not= help/return-buf bid))
            help/return-buf)
          (find |(and (not= $ bid) (not= (buf/state/title $) "scratch")) (buf/lifecycle/list))))
    (when back
      (pane/buffer/set pid back)
      (hook/run :on-buf-switch back))
    true))

(defn- help/move-line [delta]
  (def max-i (max 0 (- (length help/lines) 1)))
  (set help/cursor-line (max 0 (min max-i (+ help/cursor-line delta))))
  (when help/buf-id
    (try (text/scroll/by help/buf-id 0 (* 24 delta)) ([_ _] nil))))

(defmode :help-mode
  {:doc "Mode for navigating *Help* documentation and cross-reference links."
   :priority 300
   :modeline "HELP"
   :keymap @{"j" (fn [cnt _] (help/move-line (max 1 (or cnt 1))))
             "k" (fn [cnt _] (help/move-line (- (max 1 (or cnt 1)))))
             "DOWN" (fn [cnt _] (help/move-line (max 1 (or cnt 1))))
             "UP" (fn [cnt _] (help/move-line (- (max 1 (or cnt 1)))))
             "RET" (fn [_ _] (help/follow-link))
             "b" (fn [_ _] (help/back))
             "BS" (fn [_ _] (help/back))
             "q" (fn [_ _] (help/close))
             "ESC" (fn [_ _] (help/close))
             "HOME" (fn [_ _] (set help/cursor-line 0) (when help/buf-id (text/scroll/to help/buf-id :top)))
             "END" (fn [_ _] (set help/cursor-line (max 0 (- (length help/lines) 1)))
                     (when help/buf-id (text/scroll/to help/buf-id :bottom)))
             "g" @{"g" (fn [_ _] (set help/cursor-line 0) (when help/buf-id (text/scroll/to help/buf-id :top)))
                   :_label "+goto"}
             "G" (fn [_ _] (set help/cursor-line (max 0 (- (length help/lines) 1)))
                   (when help/buf-id (text/scroll/to help/buf-id :bottom)))}})

# ---------- Keymap & Resolution Helpers ----------

(defn- collect-map-entries [kmap prefix acc]
  (when (or (table? kmap) (struct? kmap))
    (eachp [k v] kmap
      (when (string? k)
        (def kseq (if (empty? prefix) k (string prefix " " k)))
        (if (or (table? v) (struct? v))
          (collect-map-entries v kseq acc)
          (array/push acc @{:seq kseq :action v}))))))

(defn- find-command-bindings [cmd-str]
  (def hits @[])
  (defn scan-map [kmap source &opt kind]
    (each e (keymap/bindings kmap true)
      (def act (e :action))
      (when (and (or (string? act) (symbol? act) (keyword? act))
                 (= (string act) cmd-str))
        (array/push hits @{:key (e :key) :source source :kind (or kind :keymap)}))))
  (scan-map modes/overlay-map "overlay" :keymap)
  (when-let [bid (context/buffer)]
    (when (keymap/local? bid)
      (scan-map (keymap/local bid) "local" :keymap)))
  (each mkw (sort (keys modes/registry) |(< (string $0) (string $1)))
    (when-let [spec (get modes/registry mkw)]
      (scan-map (spec :keymap) (string mkw) :mode)))
  (scan-map modes/global-map "global" :keymap)
  hits)

(defn- format-advice-lines [target lines]
  (def advs (advice/list target))
  (if (empty? advs)
    (array/push lines "  (none)")
    (each a advs
      (array/push lines
        (string/format "  - [%v] id=%v priority=%v%s%s%s"
                       (a :how)
                       (a :id)
                       (a :priority)
                       (if (a :disabled) " (disabled)" "")
                       (if (a :once) " (once)" "")
                       (if (empty? (a :doc)) "" (string " — " (a :doc))))))))

(defn- resolve-env-entry [sym-str]
  (def sym (symbol sym-str))
  (var cur (or repl/root-env (curenv)))
  (var found nil)
  (while (and cur (nil? found))
    (def e (get cur sym))
    (when (table? e) (set found e))
    (set cur (table/getproto cur)))
  found)

(defn- format-source-loc [entry val]
  (def sm (or (when entry (get entry :source-map))
              (when (function? val) (try ((disasm val :source-map) 0) ([_ _] nil)))))
  (cond
    (and (indexed? sm) (>= (length sm) 2))
    (string (sm 0) ":" (sm 1))
    (and (string? (get entry :source)) (not (empty? (get entry :source))))
    (get entry :source)
    nil))

(defn- split-key-seq [key-seq]
  (cond
    (indexed? key-seq) @[;key-seq]
    (string? key-seq) (filter |(not (empty? $)) (string/split " " (string/trim key-seq)))
    @[ (string key-seq) ]))

(defn- lookup-path-in-map [kmap path]
  (prompt :done
    (when (nil? kmap) (return :done nil))
    (var cur kmap)
    (each k path
      (if (or (table? cur) (struct? cur))
        (set cur (or (get cur k) (get cur :any)))
        (return :done nil)))
    cur))

(defn- format-action-label [act]
  (cond
    (or (table? act) (struct? act)) (string (or (get act :_label) "+prefix"))
    (or (string? act) (symbol? act) (keyword? act))
    (let [nm (string act)]
      (if (get commands/registry nm)
        (string "[[cmd:" nm "]]")
        nm))
    (function? act) "lambda"
    (cfunction? act) "cfunction"
    (string act)))

# ---------- Public Introspection Commands ----------

(defcommand where-is
  {:doc "Show keybindings for a command."
   :module "help"
   :args @[{:name :command :type :choice :prompt "Where is command"
            :choices (fn [] (map |{:label ($ :id) :value ($ :id) :sub ($ :desc)} (commands/list)))}]}
  [command]
  (def cmd-str (string command))
  (def live-hits (keymap/where-is cmd-str (context/buffer)))
  (def hits (if (empty? live-hits) (find-command-bindings cmd-str) live-hits))
  (def text
    (if (empty? hits)
      (string cmd-str " is not bound to any key.")
      (string cmd-str " is bound to: "
              (string/join
                (map (fn [h]
                       (if (get h :shadowed?)
                         (string (h :key) " [" (h :source) " (shadowed by " (h :shadowed-by) ")]")
                         (string (h :key) " [" (h :source) "]")))
                     hits)
                ", "))))
  (try (ui/notification/send :info text {:timeout-ms 3500}) ([_ _] nil))
  text)
(commands/alias "help/where-is" "where-is")

(defcommand describe/command
  {:doc "Display full documentation, arguments, bindings, and advice for a command."
   :module "help"
   :args @[{:name :name :type :choice :prompt "Describe command"
            :choices (fn [] (map |{:label ($ :id) :value ($ :id) :sub ($ :desc)} (commands/list)))}]}
  [name]
  (def nm (string name))
  (def entry (get commands/registry nm))
  (def text
    (if (nil? entry)
      (string "=== Unknown command: " nm " ===\nCommand is not registered in `commands/registry`.")
      (let [lines @[]
            bindings (find-command-bindings nm)
            env-entry (resolve-env-entry nm)
            fn-val (or (get entry :fn) (when env-entry (get env-entry :value)))
            src (or (get entry :source) (format-source-loc env-entry fn-val))
            alias-of (get-in entry [:flags :alias-of])]
        (array/push lines (string "=== Command: " nm " ==="))
        (array/push lines (string "Module: " (or (get entry :module) "-")
                                  "  Version: " (or (get entry :version) "-")
                                  "  Arg-source: " (string (get entry :arg-source :interactive))))
        (array/push lines (string "Flags: " (pp-short (get entry :flags {}))))
        (when alias-of (array/push lines (string "Alias of: [[cmd:" alias-of "]]")))
        (when src (array/push lines (string "Source: " src)))
        (array/push lines "")
        (array/push lines "Documentation:")
        (array/push lines (string "  " (if (empty? (get entry :desc "")) "(undocumented)" (entry :desc))))
        (array/push lines "")
        (array/push lines "Arguments:")
        (def arg-spec (or (get entry :arg-spec) @[]))
        (if (empty? arg-spec)
          (array/push lines "  (none)")
          (each sp arg-spec
            (array/push lines
              (string/format "  - %v (%v)%s%s"
                             (or (get sp :name) :arg)
                             (or (get sp :type) :string)
                             (if (get sp :optional) " [optional]" "")
                             (if (get sp :prompt) (string " prompt=\"" (get sp :prompt) "\"") "")))))
        (array/push lines "")
        (array/push lines "Keybindings:")
        (if (empty? bindings)
          (array/push lines "  (not bound)")
          (each b bindings
            (def src-lbl (if (= (b :kind) :mode)
                           (string "[[mode:" (b :source) "]]")
                           (string "[[keymap:" (b :source) "]]")))
            (array/push lines (string "  - " (b :key) " in " src-lbl))))
        (array/push lines "")
        (array/push lines "Advice:")
        (format-advice-lines nm lines)
        (array/push lines "")
        (array/push lines (string "See also: [[fn:" nm "]]"))
        (string/join lines "\n"))))
  (help/open text (string "*Help: cmd " nm "*")))

(defcommand describe/function
  {:doc "Display documentation, arity, source location, and advice for a function or command."
   :module "help"
   :args @[{:name :name :type :choice :prompt "Describe function"
            :choices (fn []
                       (map |{:label ($ :sym) :value ($ :sym) :sub (string ($ :kind) " — " ($ :doc))}
                            (repl/complete "")))}]}
  [name]
  (def nm (string name))
  (def cmd-entry (get commands/registry nm))
  (def env-entry (resolve-env-entry nm))
  (def val (or (when env-entry (or (get env-entry :value) (when-let [r (get env-entry :ref)] (get r 0))))
               (when cmd-entry (get cmd-entry :fn))
               (try (sys/binding/get nm) ([_ _] nil))))
  (def text
    (if (and (nil? cmd-entry) (nil? env-entry) (nil? val))
      (string "=== Unknown function: " nm " ===")
      (let [lines @[]
            kind (cond
                   (and env-entry (get env-entry :macro)) "macro"
                   (cfunction? val) "cfunction"
                   (function? val) "function"
                   (not (nil? cmd-entry)) "command"
                   "value")
            doc-str (or (when (and env-entry (string? (get env-entry :doc)) (not (empty? (get env-entry :doc))))
                          (get env-entry :doc))
                        (when cmd-entry (get cmd-entry :desc))
                        "(undocumented)")
            src (format-source-loc env-entry val)]
        (array/push lines (string "=== Function: " nm " ==="))
        (array/push lines (string "Kind: " kind))
        (when (function? val)
          (def min-a (try (disasm val :min-arity) ([_ _] nil)))
          (def max-a (try (disasm val :max-arity) ([_ _] nil)))
          (when (not (nil? min-a))
            (array/push lines (string "Arity: " min-a " .. " (or max-a "variadic")))))
        (when src (array/push lines (string "Source: " src)))
        (array/push lines "")
        (array/push lines "Documentation:")
        (array/push lines (string "  " doc-str))
        (array/push lines "")
        (when cmd-entry
          (array/push lines (string "Interactive command: [[cmd:" nm "]]"))
          (def bs (find-command-bindings nm))
          (when (not (empty? bs))
            (array/push lines (string "Keybindings: " (string/join (map |($ :key) bs) ", "))))
          (array/push lines ""))
        (array/push lines "Advice:")
        (format-advice-lines nm lines)
        (string/join lines "\n"))))
  (help/open text (string "*Help: fn " nm "*")))

(defcommand describe/variable
  {:doc "Display current value, default, resolution tier, doc, and local overrides for a variable."
   :module "help"
   :args @[{:name :name :type :choice :prompt "Describe variable"
            :choices (fn [] (map |{:label ($ :name) :value ($ :name) :sub ($ :doc)} (var/list)))}]}
  [name]
  (def nm (string name))
  (def info (vars/describe nm))
  (def lines @[])
  (array/push lines (string "=== Variable: " nm " ==="))
  (array/push lines (string "Defined: " (info :defined?)
                            "  Type: " (string (info :type))
                            "  Session: " (info :session)))
  (array/push lines (string "Current Value: " (pp-short (info :value))
                            "  (from scope: " (string (info :source)) ")"))
  (array/push lines (string "Global Value:  " (pp-short (info :global))))
  (array/push lines (string "Default Value: " (pp-short (info :default))))
  (array/push lines (string "Scope Set:     " (pp-short (info :scope-set))))
  (when (string/has-prefix? "option/" nm)
    (array/push lines (string "Option:        [[opt:" (string/slice nm 7) "]]")))
  (array/push lines "")
  (array/push lines "Documentation:")
  (array/push lines (string "  " (if (empty? (get info :doc "")) "(undocumented)" (info :doc))))
  (array/push lines "")
  (array/push lines "Local Instances:")
  (def locals (get info :locals {}))
  (var any-local false)
  (each scope-kw [:buffer :pane :frame]
    (when-let [tbl (get locals scope-kw)]
      (eachp [sid sval] tbl
        (set any-local true)
        (def link-part (if (= scope-kw :buffer) (string "[[buf:" sid "]]") (string sid)))
        (array/push lines (string "  - " (string scope-kw) " " link-part ": " (pp-short sval))))))
  (unless any-local
    (array/push lines "  (none)"))
  (help/open (string/join lines "\n") (string "*Help: var " nm "*")))

(defn- option-css-vars [group-kw leaf-kw]
  (def out @[])
  (when-let [gspec (get config/groups group-kw)
             css (get gspec :css)]
    (each [cvar ref] (pairs css)
      (def target-k (if (indexed? ref) (get ref 0) ref))
      (when (= target-k leaf-kw)
        (array/push out cvar))))
  (sort out))

(defcommand describe/option
  {:doc "Display metadata, values, local overrides, CSS mapping, and change handlers for an option."
   :module "help"
   :args @[{:name :key :type :choice :prompt "Describe option"
            :choices (fn [] (map |{:label (string ($ :name)) :value ($ :name) :sub ($ :doc)}
                                 (config/list-options)))}]}
  [opt-key]
  (def k (normalize-kw opt-key))
  (def spec (get config/options k))
  (def text
    (if (nil? spec)
      (string "=== Unknown option: :" (string k) " ===")
      (let [lines @[]
            vname (config/opt-var-name k)
            vinfo (vars/describe vname)
            gkw (get spec :group)
            lkw (get spec :leaf)
            css-vars (if (and gkw lkw) (option-css-vars gkw lkw) @[])]
        (array/push lines (string "=== Option: :" (string k) " ==="))
        (array/push lines (string "Group: :" (string gkw) "  Type: " (string (get spec :type :any))))
        (when (or (not (nil? (get spec :min))) (not (nil? (get spec :max))) (get spec :choices))
          (array/push lines (string "Constraints: min=" (pp-short (get spec :min))
                                    " max=" (pp-short (get spec :max))
                                    " choices=" (pp-short (get spec :choices)))))
        (array/push lines (string "Default Value:   " (pp-short (get spec :default))))
        (array/push lines (string "Global Value:    " (pp-short (get-opt-local k :global))))
        (array/push lines (string "Effective Value: " (pp-short (get-opt k))))
        (array/push lines (string "Backing Var:     [[var:" vname "]]"))
        (array/push lines (string "On-change Hook:  " (if (get spec :on-change) "registered" "none")))
        (array/push lines (string "CSS Variables:   " (if (empty? css-vars) "(none)" (string/join css-vars ", "))))
        (array/push lines "")
        (array/push lines "Documentation:")
        (array/push lines (string "  " (if (empty? (get spec :doc "")) "(undocumented)" (spec :doc))))
        (array/push lines "")
        (array/push lines "Local Overrides:")
        (def locals (get vinfo :locals {}))
        (var any-local false)
        (each sk [:buffer :pane :frame]
          (when-let [tbl (get locals sk)]
            (eachp [sid sval] tbl
              (set any-local true)
              (def sref (if (= sk :buffer) (string "[[buf:" sid "]]") (string sid)))
              (array/push lines (string "  - " (string sk) " " sref ": " (pp-short sval))))))
        (unless any-local
          (array/push lines "  (none)"))
        (string/join lines "\n"))))
  (help/open text (string "*Help: option :" (string k) "*")))

(defn- format-keymap-section [kmap lines]
  (def entries @[])
  (collect-map-entries kmap "" entries)
  (sort entries (fn [a b] (< (a :seq) (b :seq))))
  (if (empty? entries)
    (array/push lines "  (empty)")
    (each e entries
      (array/push lines (string "  " (e :seq) " -> " (format-action-label (e :action)))))))

(defcommand describe/mode
  {:doc "Display documentation, priority, keymap bindings, and active buffers for a mode."
   :module "help"
   :args @[{:name :mode :type :choice :prompt "Describe mode"
            :choices (fn []
                       (sort (map (fn [mkw]
                                    {:label (string mkw)
                                     :value mkw
                                     :sub (get-in modes/registry [mkw :modeline] "")})
                                  (keys modes/registry))
                             |(< (string ($0 :label)) (string ($1 :label)))))}]}
  [mode]
  (def mkw (normalize-kw mode))
  (def spec (get modes/registry mkw))
  (def text
    (if (nil? spec)
      (string "=== Unknown mode: :" (string mkw) " ===")
      (let [lines @[]
            active-bufs (filter |(mode/active? $ mkw) (try (buf/lifecycle/list) ([_ _] @[])))]
        (array/push lines (string "=== Mode: :" (string mkw) " ==="))
        (array/push lines (string "Modeline: " (pp-short (get spec :modeline))
                                  "  Priority: " (pp-short (get spec :priority :default))))
        (when (get spec :parent)
          (array/push lines (string "Parent: [[mode:" (string (spec :parent)) "]]")))
        (array/push lines "")
        (array/push lines "Documentation:")
        (array/push lines (string "  " (if (empty? (get spec :doc "")) "(undocumented)" (spec :doc))))
        (array/push lines "")
        (array/push lines "Slots / Local Vars / Hooks:")
        (array/push lines (string "  Slots:      " (pp-short (or (get spec :slots) {}))))
        (array/push lines (string "  Local vars: " (pp-short (or (get spec :local-vars) {}))))
        (array/push lines (string "  Hooks:      " (pp-short (or (keys (or (get spec :hooks) {})) @[]))))
        (array/push lines "")
        (array/push lines "Active Buffers:")
        (if (empty? active-bufs)
          (array/push lines "  (none)")
          (each bid active-bufs
            (def title (or (try (buf/state/title bid) ([_ _] nil)) (string "buf-" bid)))
            (array/push lines (string "  - [[buf:" bid "]] (" title ")"))))
        (array/push lines "")
        (array/push lines "Keymap Bindings:")
        (format-keymap-section (get spec :keymap) lines)
        (string/join lines "\n"))))
  (help/open text (string "*Help: mode :" (string mkw) "*")))

(defcommand describe/hook
  {:doc "Display documentation, signature, advice, and handlers for a hook event."
   :module "help"
   :args @[{:name :name :type :choice :prompt "Describe hook"
            :choices (fn []
                       (def seen @{})
                       (each k (keys hook/defs) (put seen k true))
                       (each k (keys hook/table) (put seen k true))
                       (sort (map (fn [hkw]
                                    {:label (string hkw)
                                     :value hkw
                                     :sub (get-in hook/defs [hkw :doc] "")})
                                  (keys seen))
                             |(< (string ($0 :label)) (string ($1 :label)))))}]}
  [name]
  (def hkw (normalize-kw name))
  (def hd (hook/describe hkw))
  (def lines @[])
  (array/push lines (string "=== Hook: :" (string hkw) " ==="))
  (array/push lines (string "Defined: " (hd :defined?)
                            "  Args: " (pp-short (hd :args))))
  (array/push lines "")
  (array/push lines "Documentation:")
  (array/push lines (string "  " (if (empty? (get hd :doc "")) "(undocumented)" (hd :doc))))
  (array/push lines "")
  (array/push lines "Advice:")
  (format-advice-lines hkw lines)
  (array/push lines "")
  (array/push lines (string "Handlers (" (length (hd :handlers)) "):"))
  (if (empty? (hd :handlers))
    (array/push lines "  (none)")
    (each h (hd :handlers)
      (array/push lines
        (string/format "  - id=%v priority=%v scope=%s owner=%v%s%s%s"
                       (h :id)
                       (h :priority)
                       (if (h :buf) (string "[[buf:" (h :buf) "]]") "global")
                       (h :owner)
                       (if (h :once) " [once]" "")
                       (if (h :disabled) " [disabled]" "")
                       (if (empty? (h :doc)) "" (string " — " (h :doc)))))))
  (help/open (string/join lines "\n") (string "*Help: hook :" (string hkw) "*")))

(defcommand describe/keymap
  {:doc "Inspect bindings in a keymap (`global`, `overlay`, mode name, registered keymap, or table)."
   :module "help"
   :args @[{:name :keymap :type :choice :prompt "Describe keymap"
            :choices (fn []
                       (def seen @{"global" true "overlay" true})
                       (def out @[ @{:label "global" :value "global" :sub "Global keymap"}
                                   @{:label "overlay" :value "overlay" :sub "Overlay override keymap"} ])
                       (each mkw (sort (keys modes/registry) |(< (string $0) (string $1)))
                         (def name-str (string mkw))
                         (put seen name-str true)
                         (array/push out @{:label name-str
                                           :value name-str
                                           :sub (string "Mode keymap :" name-str)}))
                       (each kkw (sort (keys keymaps/registry) |(< (string $0) (string $1)))
                         (def name-str (string kkw))
                         (unless (get seen name-str)
                           (put seen name-str true)
                           (array/push out @{:label name-str
                                             :value name-str
                                             :sub (string "Registered keymap :" name-str)})))
                       out)}]}
  [map-or-name]
  (def km-label (cond
                  (or (table? map-or-name) (struct? map-or-name))
                  (or (when-let [nm (get-in map-or-name [:_meta :name])] (string nm)) "(anonymous keymap)")
                  (string (normalize-str-name map-or-name))))
  (def text (keymap/describe map-or-name format-action-label))
  (help/open text (string "*Help: keymap " km-label "*")))

(defcommand describe/buffer
  {:doc "Inspect buffer state, active modes, local variables, scope resources, and document info."
   :module "help"
   :args @[{:name :buf-id :type :int :optional true}]}
  [&opt bid]
  (def target (or bid (context/buffer) (try (buf/focus/current) ([_ _] nil))))
  (def text
    (if (or (nil? target) (not (util/buf-alive? target)))
      (string "=== No live target buffer (" (pp-short target) ") ===")
      (let [lines @[]
            btype (try (buf/state/type target) ([_ _] :unknown))
            btitle (or (try (buf/state/title target) ([_ _] nil)) (string "buf-" target))
            internal? (try (buf/state/internal? target) ([_ _] false))
            active-modes (mode/list target)
            bvars (or (get vars/buffer target) @{})
            sc (scope/describe target)
            dinfo (when (= btype :document) (try (doc/state/info target) ([_ _] nil)))]
        (array/push lines (string "=== Buffer: " target " (" btitle ") ==="))
        (array/push lines (string "Type: " (string btype) "  Internal: " internal?))
        (array/push lines "")
        (array/push lines "Active Modes:")
        (if (empty? active-modes)
          (array/push lines "  (none)")
          (each m active-modes
            (array/push lines (string "  - [[mode:" (string m) "]]"))))
        (array/push lines "")
        (array/push lines "Buffer-Local Variables:")
        (if (empty? bvars)
          (array/push lines "  (none)")
          (each k (sort (keys bvars) |(< (string $0) (string $1)))
            (array/push lines (string "  - [[var:" k "]] = " (pp-short (var/get k {:buffer target}))))))
        (array/push lines "")
        (array/push lines "Resource Scope:")
        (if sc
          (do
            (array/push lines (string "  Parent: " (pp-short (sc :parent))
                                      "  On-close callbacks: " (sc :on-close-count)
                                      "  Children: " (pp-short (sc :children))))
            (if (empty? (sc :resources))
              (array/push lines "  Resources: (none)")
              (each r (sc :resources)
                (array/push lines (string "  - type=" (r :type) " handle=" (pp-short (r :handle)))))))
          (array/push lines "  (no scope open)"))
        (when dinfo
          (array/push lines "")
          (array/push lines "Document Info:")
          (array/push lines (string/format "  Page: %v/%v  Zoom: %v  Recolor: %v  Kind: %v"
                                           (get dinfo :page) (get dinfo :pages)
                                           (get dinfo :zoom) (get dinfo :recolor) (get dinfo :kind)))
          (array/push lines (string "  Path: " (or (get dinfo :path) ""))))
        (string/join lines "\n"))))
  (help/open text (string "*Help: buffer " (or target "-") "*")))

(defn- format-key-description [key-seq &opt bid]
  (def path (split-key-seq key-seq))
  (def path-str (string/join path " "))
  (def target-bid (or bid (context/buffer)))
  (def resolved (keymap/binding {:buf target-bid} path))
  (def candidates (or (when resolved (resolved :chain)) @[]))
  (def lines @[])
  (array/push lines (string "=== Key: " path-str " ==="))
  (if (empty? candidates)
    (array/push lines (string path-str " is unbound."))
    (let [win (candidates 0)
          act (win :action)]
      (array/push lines (string "Winner Source: " (win :source)))
      (array/push lines (string "Binding:       " (format-action-label act)))
      (when (and (or (string? act) (symbol? act) (keyword? act))
                 (get commands/registry (string act)))
        (def c (get commands/registry (string act)))
        (array/push lines (string "Documentation: " (if (empty? (c :desc)) "(none)" (c :desc))))
        (array/push lines "")
        (array/push lines "Advice:")
        (format-advice-lines (string act) lines))
      (when (> (length candidates) 1)
        (array/push lines "")
        (array/push lines "Shadowed By Winner:")
        (for i 1 (length candidates)
          (def sh (candidates i))
          (array/push lines (string "  - [" (sh :source) "] " (format-action-label (sh :action))))))))
  (array/push lines "")
  (array/push lines "Precedence Order:")
  (array/push lines "  overlay -> active buffer modes -> global")
  (string/join lines "\n"))

(defcommand describe/key
  {:doc "Explain what KEY-SEQ resolves to across overlay, active mode, and global keymaps."
   :module "help"
   :args @[{:name :key-seq :type :string :prompt "Describe key sequence"}]}
  [key-seq]
  (def text (format-key-description key-seq))
  (help/open text (string "*Help: key " (string/join (split-key-seq key-seq) " ") "*")))

(defcommand describe/component
  {:doc "Inspect a registered UI component's tier, default props, lifecycle hooks, and live mounts."
   :module "help"
   :args @[{:name :component :type :choice :prompt "Describe UI component"
            :choices (fn []
                       (map (fn [ckw]
                              (def spec (or (ui/component/get ckw) @{}))
                              {:label (string ckw)
                               :value ckw
                               :sub (string "tier=" (or (get spec :tier) :builtin))})
                            (ui/component/list)))}]}
  [comp]
  (def ckw (normalize-kw comp))
  (def spec (ui/component/get ckw))
  (def text
    (if (nil? spec)
      (string "=== Unknown component: :" (string ckw) " ===")
      (let [lines @[]
            lhooks @[]]
        (each hk [:build :update :destroy :key :serialize :deserialize]
          (when (get spec hk) (array/push lhooks hk)))
        (array/push lines (string "=== Component: :" (string ckw) " ==="))
        (array/push lines (string "Active Tier: :" (string (get spec :tier :builtin))
                                  "  Generation: " (string (get spec :gen 0))
                                  "  Preserve Node: " (true? (get spec :preserve-node?))))
        (when-let [ov-user (ui/component/get ckw :user)]
          (array/push lines (string "User Override: present (gen=" (get ov-user :gen 0) ")")))
        (when-let [ov-plugin (ui/component/get ckw :plugin)]
          (array/push lines (string "Plugin Override: present (gen=" (get ov-plugin :gen 0) ")")))
        (array/push lines (string "Lifecycle Hooks: " (if (empty? lhooks) "(none)" (pp-short lhooks))))
        (array/push lines "")
        (array/push lines "Default Props:")
        (def dprops (get spec :props))
        (if (or (nil? dprops) (empty? dprops))
          (array/push lines "  (none)")
          (each k (sort (keys dprops) |(< (string $0) (string $1)))
            (array/push lines (string "  - " (string k) ": " (pp-short (get dprops k))))))
        (array/push lines "")
        (array/push lines "Mounted Instances:")
        (var any-mount false)
        (each fid (try (frame/window/list) ([_ _] @[]))
          (when-let [st (ui/layout/stats fid)
                     mounted (get st :mounted)]
            (each reg ui/layout-regions
              (each m (or (get mounted reg) @[])
                (when (= (get m :component) ckw)
                  (set any-mount true)
                  (array/push lines (string "  - frame=" fid " region=:" reg " key=" (pp-short (m :key)) " node=" (m :node))))))))
        (unless any-mount
          (array/push lines "  (none)"))
        (string/join lines "\n"))))
  (help/open text (string "*Help: component :" (string ckw) "*")))

(defcommand apropos
  {:doc "Search commands, variables, options, modes, hooks, UI components, functions, and keybindings matching PATTERN."
   :module "help"
   :args @[{:name :pattern :type :string :prompt "Apropos pattern"}]}
  [pattern]
  (def q (string/ascii-lower (string/trim (string (or pattern "")))))
  (defn match? [& fields]
    (or (empty? q)
        (some (fn [f]
                (and (not (nil? f))
                     (not (nil? (string/find q (string/ascii-lower (string f)))))))
              fields)))
  (def lines @[])
  (array/push lines (string "=== Apropos: \"" pattern "\" ==="))
  (var total 0)

  # 1. Commands
  (def cmd-hits @[])
  (eachp [_ c] commands/registry
    (when (match? (c :name) (c :desc) (c :module))
      (array/push cmd-hits c)))
  (sort cmd-hits |(< ($0 :name) ($1 :name)))
  (when (> (length cmd-hits) 0)
    (+= total (length cmd-hits))
    (array/push lines "")
    (array/push lines (string "Commands (" (length cmd-hits) "):"))
    (each c cmd-hits
      (array/push lines (string "  [[cmd:" (c :name) "]]"
                                (if (empty? (get c :desc "")) "" (string " — " (c :desc)))))))

  # 2. Variables
  (def var-hits (filter |(match? ($ :name) ($ :doc)) (var/list)))
  (when (> (length var-hits) 0)
    (+= total (length var-hits))
    (array/push lines "")
    (array/push lines (string "Variables (" (length var-hits) "):"))
    (each v var-hits
      (array/push lines (string "  [[var:" (v :name) "]]"
                                (if (empty? (get v :doc "")) "" (string " — " (v :doc)))))))

  # 3. Options
  (def opt-hits (filter |(match? ($ :name) ($ :doc)) (config/list-options)))
  (when (> (length opt-hits) 0)
    (+= total (length opt-hits))
    (array/push lines "")
    (array/push lines (string "Options (" (length opt-hits) "):"))
    (each o opt-hits
      (array/push lines (string "  [[opt:" (string (o :name)) "]]"
                                (if (empty? (get o :doc "")) "" (string " — " (o :doc)))))))

  # 4. Modes
  (def mode-hits @[])
  (each mkw (sort (keys modes/registry) |(< (string $0) (string $1)))
    (def spec (get modes/registry mkw))
    (when (match? (string mkw) (get spec :doc) (get spec :modeline))
      (array/push mode-hits spec)))
  (when (> (length mode-hits) 0)
    (+= total (length mode-hits))
    (array/push lines "")
    (array/push lines (string "Modes (" (length mode-hits) "):"))
    (each m mode-hits
      (array/push lines (string "  [[mode:" (string (m :name)) "]]"
                                (if (empty? (get m :doc "")) "" (string " — " (get m :doc)))))))

  # 5. Hooks
  (def hook-names @{})
  (each k (keys hook/defs) (put hook-names k true))
  (each k (keys hook/table) (put hook-names k true))
  (def hook-hits @[])
  (each hkw (sort (keys hook-names) |(< (string $0) (string $1)))
    (def d (get hook/defs hkw))
    (when (match? (string hkw) (when d (get d :doc)))
      (array/push hook-hits @{:name hkw :doc (if d (get d :doc "") "")})))
  (when (> (length hook-hits) 0)
    (+= total (length hook-hits))
    (array/push lines "")
    (array/push lines (string "Hooks (" (length hook-hits) "):"))
    (each h hook-hits
      (array/push lines (string "  [[hook:" (string (h :name)) "]]"
                                (if (empty? (h :doc)) "" (string " — " (h :doc)))))))

  # 6. UI Components
  (def comp-hits @[])
  (each ckw (ui/component/list)
    (def spec (ui/component/get ckw))
    (when (match? (string ckw) (when spec (get spec :tier)))
      (array/push comp-hits @{:name ckw :tier (when spec (get spec :tier))})))
  (when (> (length comp-hits) 0)
    (+= total (length comp-hits))
    (array/push lines "")
    (array/push lines (string "Components (" (length comp-hits) "):"))
    (each c comp-hits
      (array/push lines (string "  [[component:" (string (c :name)) "]] (tier :" (string (c :tier)) ")"))))

  # 7. Functions (non-command public symbols with matching name or doc)
  (def fn-hits @[])
  (each f (repl/all-symbols)
    (when (and (or (= (f :kind) "fn") (= (f :kind) "cfun") (= (f :kind) "macro"))
               (nil? (get commands/registry (f :sym)))
               (match? (f :sym) (f :doc)))
      (array/push fn-hits f)))
  (when (> (length fn-hits) 0)
    (+= total (length fn-hits))
    (array/push lines "")
    (array/push lines (string "Functions (" (length fn-hits) "):"))
    (each f (array/slice fn-hits 0 (min 80 (length fn-hits)))
      (def line-doc (first (string/split "\n" (or (f :doc) ""))))
      (array/push lines (string "  [[fn:" (f :sym) "]]"
                                (if (empty? line-doc) "" (string " — " line-doc))))))

  # 8. Keybindings
  (def kb-hits @[])
  (each b (modes/collect-bindings)
    (when (match? (b :title) (b :sub) (b :hint))
      (array/push kb-hits b)))
  (when (> (length kb-hits) 0)
    (+= total (length kb-hits))
    (array/push lines "")
    (array/push lines (string "Keybindings (" (length kb-hits) "):"))
    (each b kb-hits
      (array/push lines (string "  " (b :title) " [" (b :hint) "] -> " (b :sub)))))

  (when (= total 0)
    (array/push lines "")
    (array/push lines "No matches found."))
  (help/open (string/join lines "\n") (string "*Help: apropos " pattern "*")))
(commands/alias "help/apropos" "apropos")

(defn- sanitize-json-value [v &opt depth]
  (def d (or depth 0))
  (cond
    (> d 6) nil
    (nil? v) nil
    (boolean? v) v
    (number? v) (if (and (= v v) (not= v math/inf) (not= v math/-inf)) v (string v))
    (string? v) v
    (or (keyword? v) (symbol? v)) (string v)
    (indexed? v) (map |(sanitize-json-value $ (+ d 1)) v)
    (or (table? v) (struct? v))
    (let [out @{}]
      (eachp [k val] v
        (put out (string k) (sanitize-json-value val (+ d 1))))
      out)
    (pp-short v)))

(defn help/dump-api
  "Return a deterministic live API and schema snapshot from runtime registries.
   FORMAT may be `:text` (default) or `:json`. SECTION may be `:all` (default),
   `:commands`, `:options`, `:hooks`, `:modes`, `:components`, `:vars`, `:functions`, or `:keymaps`."
  [&opt format section]
  (def fmt (keyword (or format :text)))
  (def sec (keyword (or section :all)))
  (def want-all? (= sec :all))
  (def data @{:version 1})

  (when (or want-all? (= sec :commands))
    (def cmds @[])
    (each nm (sort (keys commands/registry))
      (def c (get commands/registry nm))
      (array/push cmds @{:name nm
                         :desc (or (get c :desc) "")
                         :module (when (get c :module) (string (get c :module)))
                         :hint (or (get c :hint) "")
                         :flags (sanitize-json-value (or (get c :flags) {}))
                         :alias-of (get-in c [:flags :alias-of])
                         :args (map (fn [sp] @{:name (string (or (get sp :name) "arg"))
                                               :type (string (or (get sp :type) :string))
                                               :optional (true? (get sp :optional))})
                                    (or (get c :arg-spec) @[]))}))
    (put data :commands cmds))

  (when (or want-all? (= sec :options))
    (def opts @[])
    (each o (config/list-options)
      (array/push opts @{:name (string ":" (o :name))
                         :group (string ":" (o :group))
                         :default (sanitize-json-value (o :default))
                         :doc (or (o :doc) "")}))
    (put data :options opts))

  (when (or want-all? (= sec :hooks))
    (def hnames @{})
    (each k (keys hook/defs) (put hnames k true))
    (each k (keys hook/table) (put hnames k true))
    (def hs @[])
    (each hkw (sort (keys hnames) |(< (string $0) (string $1)))
      (def d (get hook/defs hkw))
      (array/push hs @{:name (string ":" hkw)
                       :args (map string (or (when d (get d :args)) @[]))
                       :doc (or (when d (get d :doc)) "")
                       :handler-count (length (or (get hook/table hkw) @[]))}))
    (put data :hooks hs))

  (when (or want-all? (= sec :modes))
    (def ms @[])
    (each mkw (sort (keys modes/registry) |(< (string $0) (string $1)))
      (def spec (get modes/registry mkw))
      (def kbs (map |($ :key) (keymap/bindings (get spec :keymap) false)))
      (array/push ms @{:name (string ":" mkw)
                       :modeline (or (get spec :modeline) "")
                       :priority (or (get spec :priority) 0)
                       :parent (when (get spec :parent) (string ":" (get spec :parent)))
                       :doc (or (get spec :doc) "")
                       :bindings kbs}))
    (put data :modes ms))

  (when (or want-all? (= sec :components))
    (def cs @[])
    (each ckw (ui/component/list)
      (def spec (or (ui/component/get ckw) @{}))
      (def hooks (filter |(not (nil? (get spec $))) [:build :update :destroy :key :serialize :deserialize]))
      (array/push cs @{:name (string ":" ckw)
                       :tier (string ":" (get spec :tier :builtin))
                       :props (sanitize-json-value (or (get spec :props) {}))
                       :hooks (map |(string ":" $) hooks)}))
    (put data :components cs))

  (when (or want-all? (= sec :vars))
    (def vs @[])
    (each v (var/list)
      (array/push vs @{:name (v :name)
                       :type (string (v :type))
                       :default (sanitize-json-value (v :default))
                       :doc (or (v :doc) "")}))
    (put data :vars vs))

  (when (or want-all? (= sec :functions))
    (def fns @[])
    (each f (repl/all-symbols)
      (when (or (= (f :kind) "fn") (= (f :kind) "cfun") (= (f :kind) "macro"))
        (array/push fns @{:name (f :sym)
                          :kind (f :kind)
                          :doc (or (f :doc) "")})))
    (put data :functions fns))

  (when (or want-all? (= sec :keymaps))
    (def kms @{})
    (def gbs @[])
    (each b (keymap/bindings modes/global-map false)
      (array/push gbs @{:key (b :key) :action (format-action-label (b :action))}))
    (put kms :global gbs)
    (when-let [le (resolve-env-entry "leader-map")
               lm (get le :value)]
      (def lbs @[])
      (each b (keymap/bindings lm false)
        (array/push lbs @{:key (string "SPC " (b :key)) :action (format-action-label (b :action))}))
      (put kms :leader lbs))
    (put data :keymaps kms))

  (if (= fmt :json)
    (json/value/encode data true)
    (let [lines @[]]
      (when-let [cmds (get data :commands)]
        (array/push lines (string "=== Commands (" (length cmds) ") ==="))
        (each c cmds
          (def al (when (c :alias-of) (string " [alias -> " (c :alias-of) "]")))
          (array/push lines (string "  " (c :name) (or al "") " — " (first (string/split "\n" (c :desc)))))))
      (when-let [opts (get data :options)]
        (array/push lines "")
        (array/push lines (string "=== Options (" (length opts) ") ==="))
        (each o opts
          (array/push lines (string "  " (o :name) " (default=" (pp-short (o :default)) ") — " (o :doc)))))
      (when-let [hs (get data :hooks)]
        (array/push lines "")
        (array/push lines (string "=== Hooks (" (length hs) ") ==="))
        (each h hs
          (array/push lines (string "  " (h :name) " (" (string/join (h :args) " ") ") — " (h :doc)))))
      (when-let [ms (get data :modes)]
        (array/push lines "")
        (array/push lines (string "=== Modes (" (length ms) ") ==="))
        (each m ms
          (array/push lines (string "  " (m :name) " [modeline=" (pp-short (m :modeline)) "] — " (m :doc)))))
      (when-let [cs (get data :components)]
        (array/push lines "")
        (array/push lines (string "=== UI Components (" (length cs) ") ==="))
        (each c cs
          (array/push lines (string "  " (c :name) " (tier=" (c :tier) ", hooks=" (string/join (c :hooks) " ") ")"))))
      (when-let [vs (get data :vars)]
        (array/push lines "")
        (array/push lines (string "=== Variables (" (length vs) ") ==="))
        (each v vs
          (array/push lines (string "  " (v :name) " — " (v :doc)))))
      (when-let [fns (get data :functions)]
        (array/push lines "")
        (array/push lines (string "=== Functions & Macros (" (length fns) ") ==="))
        (each f fns
          (array/push lines (string "  [" (f :kind) "] " (f :name) " — " (first (string/split "\n" (f :doc)))))))
      (when-let [kms (get data :keymaps)]
        (array/push lines "")
        (array/push lines "=== Keymaps ===")
        (each b (or (get kms :global) @[])
          (array/push lines (string "  " (b :key) " -> " (b :action))))
        (each b (or (get kms :leader) @[])
          (array/push lines (string "  " (b :key) " -> " (b :action)))))
      (string/join lines "\n"))))

(defcommand describe/errors
  {:doc "Inspect recent policy errors recorded in `errors/history`."
   :module "help"
   :args @[{:name :count :type :int :optional true}]}
  [&opt n]
  (def errs (errors/last (or n 20)))
  (def lines @[ (string "=== Policy Errors (" (length errs) ") ===") "" ])
  (if (empty? errs)
    (array/push lines "No policy errors recorded.")
    (each e errs
      (def ctx (get e :context))
      (def cmd-name (when (or (table? ctx) (struct? ctx)) (or (get ctx :command) (get ctx :target))))
      (array/push lines
        (string "- [" (string (get e :category :policy)) "] " (get e :message "")
                (if cmd-name (string " (source: [[cmd:" cmd-name "]])") "")
                (if ctx (string " context=" (pp-short ctx)) "")))
      (def st (string (or (get e :stack "") "")))
      (unless (empty? st)
        (array/push lines (string "    " (string/replace-all "\n" "\n    " st))))))
  (help/open (string/join lines "\n") "*Help: errors*"))

(set describe-cmd-fn describe/command)
(set describe-fn-fn describe/function)
(set describe-var-fn describe/variable)
(set describe-opt-fn describe/option)
(set describe-mode-fn describe/mode)
(set describe-hook-fn describe/hook)
(set describe-keymap-fn describe/keymap)
(set describe-buf-fn describe/buffer)
(set describe-component-fn describe/component)
(set describe-errors-fn describe/errors)

(modes/set-describe-key-fn
  (fn [path _res]
    (help/render (format-key-description path) (string "*Help: key " (string/join path " ") "*"))))
