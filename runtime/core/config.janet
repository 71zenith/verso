# runtime/core/config.janet — Hierarchical option groups, Base16 themes, fonts & init.janet
#
# Options live in named groups. Canonical storage keys are compound keywords
# such as :theme/palette/base0B, :ui/typography/size-text and
# :image/viewer/zoom-step. `get-opt` / `set-opt` accept either a leaf key or a
# group keyword (the latter for atomic snapshot reads and bulk updates).

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/vars :prefix "")
(import core/scope :prefix "")
(import core/errors :prefix "")
(import core/commands :prefix "")
(import core/advice :prefix "")
(import core/modes :prefix "")
(import core/keymaps :prefix "")
(import core/features :prefix "")
(import workspace/open :prefix "")
(import core/util :prefix "")

(def config/options @{})
(def config/values @{})
(def config/groups @{})
(def config/group-order @[])
(def config/user-color-overrides @{})
(def theme/registry @{})
(def config/init-changed @{})
(def config/applied @{})
(var config/finalized-once? false)
(var config/default-theme :dark)
(var config/loading-init false)
(var config/debug-init false)
(var config/init-error nil)
(var config/record-issues? false)
(def config/recorded-issues @[])
(var config/user-env nil)
(var config/post-reload-fn nil)
(var config/active-init-path nil)

(defn config/set-env
  "Register the Janet environment table used when evaluating user `init.janet`."
  [env]
  (set config/user-env env)
  (features/set-env env))

(defn config/set-post-reload-fn
  "Register a callback invoked at the end of `config/reload` after option callbacks apply."
  [f]
  (set config/post-reload-fn f))

(defn config/set-active-init-path
  "Record the active init file path (`--init-file` or default XDG path)."
  [path]
  (set config/active-init-path path))
(defn theme/canonical-name "Normalize a theme name to a keyword (defaults to :dark)." [name]
  (keyword (or name :dark)))

# ---------- Option group engine ----------

(defn- compound-key [group leaf] (keyword (string group "/" leaf)))
(defn- hex-digit? [ch]
  (or (and (>= ch 48) (<= ch 57)) (and (>= ch 97) (<= ch 102)) (and (>= ch 65) (<= ch 70))))

(defn- valid-color?
  "Accept nil (unset), an empty string (use the default), or #RRGGBB/#RRGGBBAA."
  [v]
  (if (nil? v) true
    (if (not (string? v)) false
      (let [c (string/trim v)]
        (if (empty? c) true
          (if (and (= (c 0) 35) (or (= (length c) 7) (= (length c) 9)))
            (do (var ok true)
              (for i 1 (length c) (unless (hex-digit? (c i)) (set ok false)))
              ok)
            false))))))

(defn- parse-bool "Interpret common boolean spellings; :invalid means V is not a boolean-ish value." [v]
  (cond
    (boolean? v) v
    (= v 0) false
    (= v 1) true
    (string? v)
    (case (string/ascii-lower (string/trim v))
      "true" true
      "false" false
      "1" true
      "0" false
      "yes" true
      "no" false
      "on" true
      "off" false
      :invalid)
    :invalid))

(defn- parse-number "Accept a number or a numeric string; nil means V is not numeric." [v]
  (cond
    (number? v) v
    (string? v) (let [s (string/trim v)] (if (empty? s) nil (scan-number s)))
    nil))

(defn- record-issue! [entry]
  (when (or config/record-issues? config/loading-init)
    (array/push config/recorded-issues entry)))

(defn- current-loading-file []
  (features/current-file))

(defn- coerce-opt
  "Apply the validation/coercion declared by an option spec. Bool/int/number
   options also accept common string and numeric forms. Unparseable input falls
   back to the declared default and raises a warning notification (never throws)."
  [spec v fallback]
  (var invalid false)
  (var clamped false)
  (var out
       (case (or (spec :type) :any)
         :bool (let [b (parse-bool v)] (if (= b :invalid) (do (set invalid true) fallback) b))
         :int (let [n (parse-number v)] (if (nil? n) (do (set invalid true) fallback) (math/round n)))
         :number (let [n (parse-number v)] (if (nil? n) (do (set invalid true) fallback) n))
         :string (if (nil? v) "" (string v))
         :keyword (if (nil? v) nil (keyword v))
         :color (if (valid-color? v) v (do (set invalid true) fallback))
         v))
  (when-let [lo (spec :min)]
    (when (and (number? out) (< out lo))
      (set clamped true)
      (set out lo)))
  (when-let [hi (spec :max)]
    (when (and (number? out) (> out hi))
      (set clamped true)
      (set out hi)))
  (when-let [co (spec :coerce)] (set out (co out)))
  (when-let [ch (spec :choices)]
    (unless (find |(= $ out) ch)
      (set invalid true)
      (set out fallback)))
  (when-let [vf (spec :validate)]
    (unless (vf out) (set invalid true) (set out fallback)))
  (when invalid
    (record-issue! @{:category :invalid-option-value
                     :severity :error
                     :key (spec :key)
                     :value v
                     :file (current-loading-file)
                     :message (string "Invalid value for :" (or (spec :key) "option") ": " (string v))})
    (unless config/record-issues?
      (ui/notification/send :warn
        (string "Invalid value for " (or (spec :key) "option") ": " (string v) " (using default)"))))
  (when clamped
    (record-issue! @{:category :invalid-option-value
                     :severity :error
                     :key (spec :key)
                     :value v
                     :file (current-loading-file)
                     :message (string "Out-of-range value for :" (or (spec :key) "option") ": " (string v))}))
  out)

(defn config/opt-var-name
  "Return the variable name used by `runtime/core/vars.janet` for option K."
  [k]
  (string "option/" (string (keyword k))))

(defn- put-global-opt [k v]
  (put config/values k v)
  (var/set (config/opt-var-name k) v :global)
  v)

(defn config/coerce-and-validate
  "Coerce and validate VAL against option K's spec. Returns the effective value (or nil if K is unknown)."
  [k val]
  (def key (keyword k))
  (when-let [spec (get config/options key)]
    (coerce-opt spec val (get spec :default))))

(defn- invoke-on-change
  "Invoke `:on-change` callback CB safely across 1-arg `(v)`, 2-arg `(v old)`, and 3-arg `(v old where)` handlers."
  [cb eff old where]
  (def max-a
    (if (function? cb)
      (or (try (disasm cb :max-arity) ([_ _] nil)) 1)
      3))
  (cond
    (>= max-a 3) (cb eff old where)
    (= max-a 2) (cb eff old)
    (= max-a 1) (cb eff)
    (= max-a 0) (cb)
    (cb eff)))

(defn config/defgroup
  "Register an option group. SPEC is {:doc, :options {leaf {spec}}, :derive fn,
   :css {css-var leaf-or-derived-key}}. Each option spec may declare :default,
   :doc, :type, :min, :max, :validate, :coerce, :css-format, :session and :on-change."
  [group-name spec]
  (def g (keyword group-name))
  (def opts (or (spec :options) {}))
  (def group-css
    (or (spec :css)
        (do
          (def m @{})
          (each [leaf ospec] (pairs opts) (when-let [var (ospec :css)] (put m var leaf)))
          m)))
  (put config/groups g
       {:name g :doc (or (spec :doc) "") :options opts :derive (spec :derive) :css group-css})
  (array/push config/group-order g)
  (each [leaf ospec] (pairs opts)
    (def k (compound-key g leaf))
    (put config/options k (merge {:doc "" :type :any} ospec {:key k :group g :leaf leaf}))
    (var/define (config/opt-var-name k) (get ospec :default)
                {:doc (or (ospec :doc) "")
                 :type (or (ospec :type) :any)
                 :session (true? (get ospec :session false))})
    (unless (has-key? config/values k) (put-global-opt k (get ospec :default))))
  g)

(defn- opt-value [k &opt fallback where]
  (def local-fb
    (if (has-key? config/values k)
      (get config/values k)
      (if-let [spec (get config/options k)] (get spec :default) fallback)))
  (var/get (config/opt-var-name k) where local-fb))

(defn- palette-leaf? [k] (= (get-in config/options [k :group]) :theme/palette))
(defn get-opt "Read a compound leaf key, or pass a group keyword to get a snapshot table."
  [name &opt fallback]
  (def k (if (keyword? name) name (keyword name)))
  (if-let [gspec (get config/groups k)]
    (let [snap @{}]
      (each [leaf _] (pairs (gspec :options)) (put snap leaf (opt-value (compound-key k leaf)))) snap)
    (opt-value k fallback)))

(defn get-opt-local
  "Read option leaf or group NAME scoped at WHERE (:global, {:buffer bid}, {:pane pid}, {:frame fid}, or nil)."
  [name &opt where fallback]
  (def k (if (keyword? name) name (keyword name)))
  (if-let [gspec (get config/groups k)]
    (let [snap @{}]
      (each [leaf _] (pairs (gspec :options))
        (put snap leaf (opt-value (compound-key k leaf) nil where)))
      snap)
    (opt-value k fallback where)))

(defn set-opt
  "Set a compound leaf key, or bulk-update a group from a table of leaves.
   Validation/coercion and on-change callbacks are applied once per changed leaf."
  [name val]
  (def k (if (keyword? name) name (keyword name)))
  (if-let [gspec (get config/groups k)]
    (do
      (unless (table? val) (error (string "set-opt group " k " expects a table of leaves")))
      (each [leaf v] (pairs val)
        (if (has-key? (gspec :options) leaf)
          (set-opt (compound-key k leaf) v)
          (let [full-k (compound-key k leaf)]
            (record-issue! @{:category :unknown-option
                             :severity :error
                             :key full-k
                             :value v
                             :file (current-loading-file)
                             :message (string "Unknown option :" full-k)}))))
      (get-opt k))
    (do
      (if-let [spec (get config/options k)]
        (do
          (def old (opt-value k nil :global))
          (def eff (config/coerce-and-validate k val))
          (put-global-opt k eff)
          (when (not= old eff)
            # Remember what user init touched so callbacks can be fired exactly
            # once after it finishes loading (see config/apply-init-opts).
            (when config/loading-init (put config/init-changed k true))
            (when (= k :theme/name) (when config/loading-init (set config/default-theme eff)))
            (when (palette-leaf? k)
              (put config/user-color-overrides (spec :leaf) (if (string? eff) eff nil))
              (unless config/loading-init
                (set config/default-theme (theme/canonical-name (get-opt :theme/name :dark)))))
            (when-let [cb (spec :on-change)]
              (unless config/loading-init
                (try
                  (invoke-on-change cb eff old :global)
                  ([err _fib]
                   (ui/notification/send :error
                     (string "Option " k " handler error: " err))))))
            (unless config/loading-init
              (hook/run :on-opt-change k eff)
              (when config/finalized-once?
                (put config/applied k eff))))
          eff)
        (do
          (record-issue! @{:category :unknown-option
                           :severity :error
                           :key k
                           :value val
                           :file (current-loading-file)
                           :message (string "Unknown option :" k)})
          nil)))))

(defn set-opt-local
  "Set option leaf or group NAME at WHERE ({:buffer bid}, {:pane pid}, {:frame fid}, :global, or nil -> focused buffer).
   Drops writes to dead scopes without leaking; invokes `:on-change` with `(value old where)`."
  [name val &opt where]
  (def k (if (keyword? name) name (keyword name)))
  (def w (or where
             (when-let [b (context/buffer)] {:buffer b})
             :global))
  (if (= w :global)
    (set-opt k val)
    (if-let [gspec (get config/groups k)]
      (do
        (unless (or (table? val) (struct? val))
          (error (string "set-opt-local group " k " expects a table of leaves")))
        (when (vars/scope-alive? w)
          (each [leaf v] (pairs val)
            (when (has-key? (gspec :options) leaf)
              (set-opt-local (compound-key k leaf) v w))))
        (get-opt-local k w))
      (when (vars/scope-alive? w)
        (when-let [spec (get config/options k)]
          (def old (opt-value k nil w))
          (def eff (config/coerce-and-validate k val))
          (var/set-local (config/opt-var-name k) eff w)
          (when (not= old eff)
            (def scope-bid (or (get w :buffer) (get w :buf)))
            (defn notify-local []
              (when-let [cb (spec :on-change)]
                (try
                  (invoke-on-change cb eff old w)
                  ([err _fib]
                   (ui/notification/send :error
                     (string "Option " k " handler error: " err)))))
              (hook/run :on-opt-change k eff))
            (if scope-bid
              (context/with-buffer scope-bid (notify-local))
              (notify-local)))
          eff)))))

(defn config/normalize-opt-bindings
  "Normalize option bindings for `with-opt`, coercing values against option specs."
  [bindings]
  (def out @{})
  (def pairs-list
    (cond
      (or (table? bindings) (struct? bindings)) (pairs bindings)
      (indexed? bindings) bindings
      true (error (string/format "with-opt expects table/struct or array/tuple of pairs, got %v" (type bindings)))))
  (each item pairs-list
    (unless (and (indexed? item) (>= (length item) 2))
      (error (string/format "with-opt pair must be [key value], got %v" item)))
    (def raw-k (item 0))
    (def raw-v (item 1))
    (def k (keyword raw-k))
    (if-let [gspec (get config/groups k)]
      (do
        (unless (or (table? raw-v) (struct? raw-v))
          (error (string "with-opt group " k " expects a table of leaves")))
        (each [leaf lv] (pairs raw-v)
          (when (has-key? (gspec :options) leaf)
            (def lk (compound-key k leaf))
            (put out (config/opt-var-name lk) (config/coerce-and-validate lk lv)))))
      (put out (config/opt-var-name k)
           (if (get config/options k) (config/coerce-and-validate k raw-v) raw-v))))
  out)

(defmacro with-opt
  "Evaluate BODY with dynamic option BINDINGS (restored even if BODY throws)."
  [bindings & body]
  (with-syms [$b]
    ~(let [,$b (config/normalize-opt-bindings ,bindings)]
       (var/with ,$b ,;body))))

(defn config/group-options "Introspect the specs of GROUP (leaf key → option spec)." [group]
  (when-let [gspec (get config/groups (keyword group))]
    (def out @{})
    (each [leaf spec] (pairs (gspec :options))
      (put out leaf (merge spec {:key (compound-key group leaf)})))
    out))

(defn config/reset-group
  "Restore every leaf of GROUP to its declared default. Defaults are coerced,
   user-init changes are tracked, and callbacks/hooks fire only for leaves that
   actually change. Resetting :theme/palette also clears color overrides and
   restores the default theme those overrides target."
  [group]
  (def g (keyword group))
  (when-let [gspec (get config/groups g)]
    (def palette? (= g :theme/palette))
    (when palette?
      (each [leaf _] (pairs (gspec :options)) (put config/user-color-overrides leaf nil))
      (set config/default-theme :dark))
    (each [leaf spec] (pairs (gspec :options))
      (def k (compound-key g leaf))
      (def eff (coerce-opt (merge spec {:key k}) (get spec :default) (get spec :default)))
      (def old (opt-value k nil :global))
      (when (not= old eff)
        (put-global-opt k eff)
        (when config/loading-init (put config/init-changed k true))
        (when (and config/loading-init (= k :theme/name)) (set config/default-theme eff))
        (unless config/loading-init
          (when-let [cb (spec :on-change)]
            (try
              (invoke-on-change cb eff old :global)
              ([err _fib]
               (ui/notification/send :error (string "Option " k " handler error: " err)))))
          (hook/run :on-opt-change k eff)
          (when config/finalized-once?
            (put config/applied k eff)))))
    true))

(defn config/list-options
  "Return a sorted array of `{:name :group :leaf :value :default :doc}` tables for all registered options."
  []
  (def out @[])
  (eachp [k spec] config/options
    (array/push out {:name k :group (spec :group) :leaf (spec :leaf) :value (opt-value k)
                     :default (spec :default) :doc (spec :doc)}))
  (sort out (fn [a b] (< (string (a :name)) (string (b :name)))))
  out)

(defn- numeric-opt [k fallback-value lo hi]
  (let [v (opt-value k fallback-value)] (if (number? v) (max lo (min hi v)) fallback-value)))

# ---------- CSS generation from group specs ----------

(defn- px [val] (string (math/round val) "px"))
(defn- css-font-stack [val default-stack generic]
  (def raw (string/trim (string (or val ""))))
  (cond
    (empty? raw) default-stack
    (or (string/find "," raw) (string/find "\"" raw) (string/find "'" raw)) raw
    (or (= raw "monospace") (= raw "sans-serif") (= raw "serif")) raw
    true (string "\"" raw "\", " generic)))

(defn- css-format-for [g key derived?]
  (if derived?
    :raw
    (let [spec (get config/options (compound-key g key))]
      (or (spec :css-format) (case (spec :type) :color :color :number :px :int :px :raw)))))

(defn- format-css-value [fmt v fallback]
  (case fmt
    :color (util/valid-css-color v (or fallback "#000000"))
    :px (if (number? v) (px v) (string (or v "")))
    :font-sans (css-font-stack v "\"Inter\", \"Google Sans\", \"IBM Plex Sans\", sans-serif" "sans-serif")
    :font-mono (css-font-stack v "\"Helix Mono\", \"IBM Plex Mono\", monospace" "monospace")
    (string (or v ""))))

# ---------- Base16 Themes ----------

(def config/default-base16
  {:base00 "#121212" :base01 "#1c1c1c" :base02 "#2a2a2a" :base03 "#3e3e3e"
   :base04 "#9a9a9a" :base05 "#e6e6e6" :base06 "#ffffff" :base07 "#00afaf"
   :base08 "#5fd7d7" :base09 "#ffaf00" :base0A "#ff5f87" :base0B "#5fafff"
   :base0C "#cfcfcf" :base0D "#5faf5f" :base0E "#af87ff" :base0F "#b8b8b8"})

(defn theme/register
  "Register a Base16 theme SPEC struct under keyword NAME."
  [name spec] (def k (keyword name)) (put theme/registry k spec) k)

(defmacro define-theme
  "Define a verso theme using Base16 palette slots and :recolor mode."
  [name spec] ~(upscope (theme/register ,(keyword name) ,spec)))

(defn theme/palette
  "Return the resolved Base16 palette plus `:recolor` for THEME-KW (or active `:theme/name`), with user overrides applied."
  [&opt theme-kw]
  (def tname (theme/canonical-name (or theme-kw (get-opt :theme/name :dark))))
  (def base (merge config/default-base16 (or (get theme/registry tname) {})))
  (def pal @{})
  (def apply-user? (= tname config/default-theme))
  (each [k _] (pairs (get-in config/groups [:theme/palette :options]))
    (def base-v (get base k))
    (def user-v (get config/user-color-overrides k nil))
    # User color overrides redefine whichever mode was configured as the default theme.
    (put pal k (if (and apply-user? (string? user-v)) user-v base-v)))
  (put pal :recolor (or (get base :recolor) :none))
  pal)

(defn config/build-theme-css "Emit :root custom properties by walking every registered group's :css map."
  [&opt theme-kw]
  (def pal (theme/palette theme-kw))
  (def root-props @{})
  (each g config/group-order
    (when-let [gspec (get config/groups g)]
      (when-let [css (gspec :css)]
        (def group-vals (if (= g :theme/palette) pal (get-opt-local g :global)))
        (def derived (if-let [df (gspec :derive)] (df group-vals) {}))
        (each [var ref] (pairs css)
          (def key (if (indexed? ref) (get ref 0) ref))
          (def explicit (if (indexed? ref) (get ref 1) nil))
          (def derived? (has-key? derived key))
          (def raw (if derived? (get derived key) (get group-vals key)))
          (when (not (nil? raw))
            (def fmt (or explicit (css-format-for g key derived?)))
            (def fb (get config/default-base16 key))
            (put root-props var (format-css-value fmt raw fb)))))))
  (def names (sort (keys root-props)))
  (string ":root { " (string/join (map |(string $ ": " (get root-props $) ";") names) " ") " }\n"))

(defn theme/apply-to-buffer
  "Apply THEME-KW recolor mode and palette shaders to document buffer BUF-ID."
  [buf-id &opt theme-kw]
  (when (= (buf/state/type buf-id) :document)
    (def info (doc/state/info buf-id))
    (if (and info (= (info :kind) :comic)
             (true? (get-opt :comic/disable-recolor true)))
      (do
        (mode/disable buf-id :dark-mode)
        (mode/disable buf-id :sepia-mode)
        (doc/recolor/set buf-id :none))
      (let [pal (theme/palette theme-kw)
            rec (or (pal :recolor) :none)
            contrast (or (get-opt :theme/dark-mode-contrast) 1.0)]
        (cond
          (= rec :dark)
          (do (mode/disable buf-id :sepia-mode) (mode/enable buf-id :dark-mode))
          (= rec :sepia)
          (do (mode/disable buf-id :dark-mode) (mode/enable buf-id :sepia-mode))
          true
          (do (mode/disable buf-id :dark-mode) (mode/disable buf-id :sepia-mode)))
        (doc/recolor/set buf-id rec {:bg (pal :base00) :fg (pal :base05) :contrast contrast})))))

(defn theme/load
  "Activate THEME-KW globally, reload generated CSS, update open frames/buffers, and run `:on-theme-change`."
  [&opt theme-kw quiet]
  (def k (theme/canonical-name (or theme-kw (get-opt :theme/name :dark))))
  (if (get theme/registry k)
    (do
      (put-global-opt :theme/name k)
      # A theme chosen from the user init file is the configured default: colour
      # overrides must then target this theme, not whichever one shipped as default.
      (when config/loading-init (set config/default-theme k))
      (def css (config/build-theme-css k))
      (ui/css/load css)
      (def pal (theme/palette k))
      (each fid (frame/window/list)
        (ui/progress/colors-set fid (pal :base02) (pal :base0B) (pal :base07))
        (ui/sidebar/width-set fid (max 180 (or (get-opt :ui/chrome/sidebar-width) 260))))
      (overlay/width/set (numeric-opt :ui/chrome/overlay-width 620 480 4096))
      (overlay/meta/style-set (keyword (or (get-opt :ui/chrome/meta-style) :compact)))
      (each bid (buf/lifecycle/list) (theme/apply-to-buffer bid k))
      (hook/run :on-theme-change k)
      (unless quiet (ui/notification/send :info (string "Theme: " (string k)) {:timeout-ms 1500}))
      k)
    (do
      (ui/notification/send :warn (string "Unknown theme: " k))
      nil)))

# ---------- EPUB Layout & @font-face Builder ----------

(defn config/build-epub-css
  "Build the user EPUB CSS string from `:epub/*` typography, margin, and font options."
  []
  (def fpath (or (get-opt :epub/font-path) ""))
  (def ffam (or (get-opt :epub/font-family) "serif"))
  (def fsize (or (get-opt :epub/font-size) 16))
  (def lh (or (get-opt :epub/line-height) 1.5))
  (def mx (or (get-opt :epub/margin-x) "2rem"))
  (def my (or (get-opt :epub/margin-y) "1.5rem"))
  (def talign (or (get-opt :epub/text-align) "left"))
  (def extra (or (get-opt :epub/custom-css) ""))
  (def buf @"")
  (var effective-fam ffam)
  (when (and (string? fpath) (not (empty? (string/trim fpath))))
    (def url-path (if (string/has-prefix? "file://" fpath) fpath (string "file://" fpath)))
    (buffer/push buf
      (string/format "@font-face { font-family: \"verso-epub-custom\"; src: url(\"%s\"); }\n" url-path))
    (set effective-fam (string "\"verso-epub-custom\", " ffam)))
  (buffer/push buf
    (string/format
      "body { font-family: %s !important; font-size: %spx !important; line-height: %s !important; margin: %s %s !important; text-align: %s !important; }\n"
      effective-fam (string fsize) (string lh) my mx talign))
  (when (not (empty? (string/trim extra))) (buffer/push buf extra "\n"))
  (string buf))

(defn config/apply-epub-layout
  "Apply EPUB user stylesheet and viewport page-size options to TARGET-BID or all open reflowable buffers."
  [&opt target-bid cb]
  (def css (config/build-epub-css))
  (def fsize (or (get-opt :epub/font-size) 16))
  (def ignore-pub (true? (get-opt :epub/ignore-publisher-css)))
  (def def-w (or (get-opt :epub/page-width) 680))
  (def def-h (or (get-opt :epub/page-height) 900))
  (def targets
    (if target-bid
      @[target-bid]
      (filter (fn [bid]
                (and (= (buf/state/type bid) :document)
                     (let [info (doc/state/info bid)] (and info (info :reflowable)))))
              (buf/lifecycle/list))))
  (each bid targets
    (when-let [info (doc/state/info bid)]
      (when (info :reflowable)
        (def opts @{:width (max 360 (or (info :viewport-w) def-w))
                    :height (max 480 (or (info :viewport-h) def-h))
                    :font-size fsize
                    :ignore-publisher-css ignore-pub
                    :css css})
        (if cb
          (doc/epub/layout-set bid opts cb)
          (doc/epub/layout-set bid opts))))))

# ---------- Built-in Themes ----------

(define-theme :dark (merge config/default-base16 {:recolor :dark}))
(define-theme :light
  {:base00 "#F4F4F4" :base01 "#EAEAEA" :base02 "#D4D4D4" :base03 "#B0B0B0"
   :base04 "#4F4F4F" :base05 "#181818" :base06 "#000000" :base07 "#007A7A"
   :base08 "#006B8F" :base09 "#B25900" :base0A "#B02048" :base0B "#1D5FB8"
   :base0C "#9E2A6B" :base0D "#2E7D32" :base0E "#6A3FA0" :base0F "#0E6B8F"
   :recolor :none})

(define-theme :sepia
  {:base00 "#F4ECD8" :base01 "#EBE1C8" :base02 "#DDD0B0"
   :base03 "#B5A584" :base04 "#5B4A38" :base05 "#3B2F23" :base06 "#241910"
   :base07 "#007878" :base08 "#286E75" :base09 "#A65E00" :base0A "#A8324C"
   :base0B "#2D5F9A" :base0C "#8F3A62" :base0D "#3D6E3D" :base0E "#6C458E"
   :base0F "#2B6A88" :recolor :sepia})

# ---------- On-change helpers ----------

(defn- refresh-theme-soon [_ &opt _old where]
  (when (or (nil? where) (= where :global))
    (theme/load (get-opt-local :theme/name :global :dark) true)))
(defn- sync-view-opts [_]
  (doc/view/opts-set {:zoom-min (get-opt :ui/navigation/zoom-min 0.25)
                      :zoom-max (get-opt :ui/navigation/zoom-max 5.0)
                      :zoom-step (get-opt :ui/navigation/zoom-step 1.15)
                      :wheel-zoom-on-cursor (true? (get-opt :ui/navigation/wheel-zoom-on-cursor true))
                      :smooth-scroll (true? (get-opt :ui/navigation/smooth-scroll true))}))
# Public entry point: the single path that applies startup/reload view opts.
(def config/sync-view-opts sync-view-opts)

(defn- refresh-epub [_] (config/apply-epub-layout))
(defn- header-refresh [_] (hook/run :on-header-refresh))
(defn- meta-style-change [v] (overlay/meta/style-set (keyword v)))
(defn- overlay-width-change [v &opt _old where]
  (def scope-bid (when (or (table? where) (struct? where)) (or (get where :buffer) (get where :buf))))
  (when (or (nil? where) (= where :global) (nil? scope-bid) (= scope-bid (context/buffer)))
    (overlay/width/set (max 480 (or v 620)))))
(defn- selection-color-change [v]
  (def raw (string/trim (string (or v ""))))
  (doc/selection/color-set (if (empty? raw) "#e0b85c47" raw)))

(defn- hover-delay-change [v] (doc/hover/delay-set (max 1 (math/round v))))
(defn- ocr-min-drag-change [v] (doc/ocr/opts-set {:min-drag (max 1 (math/round v))}))
(defn- ocr-fill-change [v] (doc/ocr/opts-set {:fill-color v}))
(defn- ocr-border-change [v] (doc/ocr/opts-set {:border-color v}))
(defn- repl-height-change [v]
  (when (number? v) (each fid (frame/window/list) (repl/display/height-set fid (math/round v)))))

(defn- hints-delay-change [v] (set modes/key-hints-delay-ms (or v 280)))
(defn- discord-change [k] (fn [v] (hook/run :on-discord-opt-change k v)))

# ---------- Registered option groups ----------

# 1. Theme & Base16 palette
(config/defgroup :theme
  {:doc "Active theme and global appearance tuning."
   :options
   {:name {:default :dark :type :keyword :coerce theme/canonical-name
           :doc "Active theme (:dark, :light, :sepia, or custom)"
           :on-change (fn [v] (theme/load v true))}
    :dark-mode-contrast {:default 1.0 :type :number :min 0.5 :max 1.5
           :doc "GPU recolor contrast factor (0.5 to 1.5)"
           :on-change refresh-theme-soon}
    :selection-color {:default "" :type :color
           :doc "Optional hex color for selection/caret highlights (empty uses default amber)"
           :on-change selection-color-change}}})

(def theme/palette-options @{})
(eachp [k v] config/default-base16
  (put theme/palette-options k {:default v :type :color
                                :doc (string "Base16 color slot " k) :on-change refresh-theme-soon}))

(def theme/palette-css @{})
(each k (keys config/default-base16) (put theme/palette-css (string "--" k) k))
(each [k v] (pairs
              {"--audio-bg" [:audio-bg :color]
               "--audio-chip-bg" [:audio-chip-bg :color]
               "--audio-border" [:audio-border :color]
               "--audio-fg" [:audio-fg :color]
               "--audio-muted" [:audio-muted :color]
               "--audio-accent" [:audio-accent :color]
               "--audio-hover" [:audio-hover :color]
               "--audio-hover-fg" [:audio-hover-fg :color]
               "--audio-min-h" [:audio-min-h :raw]
               "--audio-btn-w" [:audio-btn-w :raw]
               "--audio-btn-h" [:audio-btn-h :raw]
               "--audio-play-w" [:audio-play-w :raw]
               "--audio-speed-h" [:audio-speed-h :raw]
               "--shadow-popup" [:shadow-popup :raw]
               "--shadow-panel" [:shadow-panel :raw]
               "--shadow-toast" [:shadow-toast :raw]
               "--shadow-audio" [:shadow-audio :raw]})
  (put theme/palette-css k v))

(defn- palette-derive [pal]
  (def d @{})
  (each [k slot] (pairs
                   {:audio-bg :base01 :audio-chip-bg :base01 :audio-border :base03
                    :audio-fg :base05 :audio-muted :base04 :audio-accent :base09
                    :audio-hover :base02 :audio-hover-fg :base06})
    (put d k (get pal slot)))
  (each [k v] (pairs
                {:audio-min-h "40px" :audio-btn-w "36px" :audio-btn-h "34px"
                 :audio-play-w "42px" :audio-speed-h "26px"
                 :shadow-popup "rgba(0,0,0,0.72)" :shadow-panel "rgba(0,0,0,0.78)"
                 :shadow-toast "rgba(0,0,0,0.65)" :shadow-audio "rgba(0,0,0,0.6)"})
    (put d k v))
  d)

(config/defgroup :theme/palette
  {:doc "Base16 palette slots. Setting a slot overrides it on the configured default theme."
   :options theme/palette-options
   :derive palette-derive
   :css theme/palette-css})

# 2. Typography (counter size is derived from the hint size)
(defn- typography-derive [t]
  (def hint (or (t :size-hint) 10.5)) @{ :counter (string (max 9 (min 13 (math/round (* hint 0.72)))) "px") })

(config/defgroup :ui/typography
  {:doc "UI font stacks and text sizes."
   :options
   {:font-sans {:default "\"Inter\", \"Google Sans\", \"IBM Plex Sans\", sans-serif"
               :type :string :doc "Sans-serif font stack for UI content"
               :on-change refresh-theme-soon}
    :font-mono {:default "\"Helix Mono\", \"IBM Plex Mono\", monospace"
               :type :string :doc "Monospace font stack for technical chrome"
               :on-change refresh-theme-soon}
    :size-text {:default 13.5 :type :number :min 8 :max 40
               :doc "Primary text: titles, rows, REPL, log, series headings (px)"
               :on-change refresh-theme-soon}
    :size-meta {:default 12 :type :number :min 8 :max 40
               :doc "Secondary / metadata text size (px)"
               :on-change refresh-theme-soon}
    :size-hint {:default 10.5 :type :number :min 8 :max 40
               :doc "Hints, small labels and counters (px)"
               :on-change refresh-theme-soon}}
   :derive typography-derive
   :css {"--font-sans" [:font-sans :font-sans]
         "--font-mono" [:font-mono :font-mono]
         "--fs-text" :size-text
         "--fs-meta" :size-meta
         "--fs-hint" :size-hint
         "--fs-counter" :counter}})

# 3. Chrome sizing, overlays and spacing (spacing scale is derived)
(defn- chrome-derive [c]
  (def scale (max 0 (min 3 (or (c :padding-scale) 1.0))))
  (def out @{})
  (each n [1 2 3 4 5 6 7 8 9 10 12 14 16 18 24 54]
    (put out (keyword (string "sp-" n)) (string (math/round (* n scale)) "px")))
  out)

(def chrome/css @{})
(each n [1 2 3 4 5 6 7 8 9 10 12 14 16 18 24 54]
  (put chrome/css (string "--sp-" n) (keyword (string "sp-" n))))
(put chrome/css "--icon-size" :icon-size)
(put chrome/css "--bar-h" :bar-height)

(config/defgroup :ui/chrome
  {:doc "UI chrome sizing, overlay defaults and detail density."
   :options
   {:icon-size {:default 18 :type :number :min 8 :max 64
                :doc "Icon and glyph size (px)" :on-change refresh-theme-soon}
    :bar-height {:default 28 :type :number :min 16 :max 96
                 :doc "Headerline and modeline minimum height (px)"
                 :on-change refresh-theme-soon}
    :padding-scale {:default 1.0 :type :number :min 0 :max 3
                    :doc "Global multiplier for UI padding and spacing"
                    :on-change refresh-theme-soon}
    :sidebar-width {:default 260 :type :int :min 180 :max 4096
                    :doc "TOC sidebar width in pixels" :on-change refresh-theme-soon}
    :overlay-width {:default 620 :type :int :min 480 :max 4096
                    :doc "Default overlay picker width in pixels"
                    :on-change overlay-width-change}
    :meta-style {:default :compact :type :keyword
                 :doc "Initial Detail density (:full, :compact, :hidden)"
                 :on-change meta-style-change}}
   :derive chrome-derive
   :css chrome/css})

(config/defgroup :ui/header
  {:doc "Headerline, modeline and progress bar chrome."
   :options
   {:show-headerline {:default true :type :bool
                      :doc "Show top headerline bar by default" :on-change header-refresh}
    :show-modeline {:default true :type :bool
                    :doc "Show bottom modeline bar by default" :on-change header-refresh}
    :progress-mode {:default :book :type :keyword
                    :doc "Header progress bar mode (:book or :chapter)"
                    :on-change header-refresh}
    :progress-ticks {:default true :type :bool
                     :doc "Show chapter boundary tick marks on progress bar"
                     :on-change header-refresh}
    :line-format {:default :default :type :any :doc "Headerline layout preset (:default or custom fn)"}
    :modeline-format {:default :default :type :any
                      :doc "Modeline layout preset (:default or custom fn)"}}})

(config/defgroup :ui/startup
  {:doc "Startup buffer and welcome dashboard identity."
   :options
   {:view {:default :welcome :type :keyword
           :doc "Initial buffer on bare startup (:welcome, :library, or :session)"}
    :dashboard-username {:default "" :type :string
                         :doc "Override username in *Welcome* dashboard (empty reads $USER)"}
    :dashboard-accent-color {:default "" :type :color
                             :doc "Optional fixed hex accent color for welcome dashboard (empty uses theme :base0B)"}}})

(config/defgroup :ui/hover
  {:doc "Word-hover lookup timing."
   :options
   {:delay-ms {:default 250 :type :int :min 1 :max 5000
               :doc "Word-hover delay before lookup popups (ms)"
               :on-change hover-delay-change}}})

(config/defgroup :ui/navigation
  {:doc "Scrolling, zoom and page-fitting behaviour."
   :options
   {:smooth-scroll {:default true :type :bool
                    :doc "Enable smooth animated scrolling" :on-change sync-view-opts}
    :scroll-step {:default 96 :type :int :min 16 :max 1024 :doc "Pixels scrolled per j/k/arrow keypress"}
    :move-screen-ratio {:default 0.5 :type :number :min 0.1 :max 1.0
                        :doc "Fraction of viewport scrolled by C-d/C-u"}
    :default-fit-mode {:default :best-fit :type :keyword
                       :doc "Initial zoom/fit mode (:best-fit, :fit-width, :fit-height, :fit-content, :original)"}
    :zoom-step {:default 1.15 :type :number :min 1.01 :max 4.0
                :doc "Multiplicative factor per zoom-in step" :on-change sync-view-opts}
    :zoom-min {:default 0.25 :type :number :min 0.01 :max 1.0
               :doc "Minimum zoom scale factor" :on-change sync-view-opts}
    :zoom-max {:default 5.0 :type :number :min 1.0 :max 32.0
               :doc "Maximum zoom scale factor" :on-change sync-view-opts}
    :wheel-zoom-on-cursor {:default true :type :bool
                           :doc "Anchor Ctrl+wheel zoom on pointer cursor"
                           :on-change sync-view-opts}
    :zen-fullscreen {:default true :type :bool
                     :doc "Toggle OS window fullscreen when entering zen-mode"}}})

(config/defgroup :ui/close
  {:doc "Buffer closing and replacement policy options."
   :options
   {:keep-empty {:default false :type :bool
                 :doc "When true, closing the last buffer leaves the pane empty instead of opening *Library*."}}})

(config/defgroup :keys
  {:doc "Key-hint popup timing."
   :options
   {:hints-delay-ms {:default 280 :type :int :min 0 :max 10000
                     :doc "Delay before key-hints popup appears (ms)"
                     :on-change hints-delay-change}}})

(config/defgroup :session
  {:doc "Workspace session persistence."
   :options
   {:auto-restore {:default false :type :bool
                   :doc "Auto-restore saved workspace session on daemon start"}
    :save-debounce-ms {:default 1500 :type :int :min 250 :max 60000
                       :doc "Debounce delay before auto-saving workspace session (ms)"}}})

(config/defgroup :file
  {:doc "External file-change watching."
   :options
   {:auto-reload {:default true :type :bool
                  :doc "Watch open files and auto-reload on external writes"}
    :auto-reload-debounce-ms {:default 300 :type :int :min 50 :max 60000
                              :doc "Debounce delay for file auto-reload (ms)"}}})

(config/defgroup :repl
  {:doc "REPL pane behaviour."
   :options
   {:welcome-message {:default "REPL ready." :type :string
                      :doc "Greeting line displayed when a REPL session starts (empty disables banner)"}
    :popup-ratio {:default 0.7 :type :number :min 0.1 :max 0.95
                  :doc "Fraction of the viewport kept for the document when REPL popup opens"}
    :height {:default 260 :type :int :min 140 :max 2000
             :doc "Reserved height in pixels of the REPL popup pane"
             :on-change repl-height-change}}})

(config/defgroup :library
  {:doc "Calibre library integration."
   :options
   {:path {:default "~/docs/books/kindle" :type :string :doc "Directory containing Calibre metadata.db"}}})

(config/defgroup :yomitan
  {:doc "Yomitan dictionary import and lookup."
   :options
   {:dict-dir {:default (string (or (os/getenv "XDG_DATA_HOME")
                                    (string (or (os/getenv "HOME") "") "/.local/share"))
                                "/verso/yomitan")
               :type :string
               :doc "Directory for downloaded/imported Yomitan zip dictionaries"}
    :auto-download {:default true :type :bool
                    :doc "Auto-download default EN + JP Yomitan dictionaries on startup"}
    :default-dicts {:default
                    @[{:id "jmdict-en"
                       :name "JMdict (JA-EN)"
                       :filename "JMdict_english_legacy.zip"
                       :url "https://github.com/yomidevs/jmdict-yomitan/releases/latest/download/JMdict_english_legacy.zip"}
                      {:id "kty-en-en"
                       :name "Kaikki (EN-EN)"
                       :filename "kty-en-en.zip"
                       :url "https://pub-c3d38cca4dc2403b88934c56748f5144.r2.dev/releases/latest/kty-en-en.zip"}]
                    :type :any
                    :doc "Default Yomitan dictionaries for automatic startup download"}
    :auto-script-route {:default true :type :bool
                        :doc "Route Latin vs CJK lookups automatically in Yomitan"}
    :max-results {:default 8 :type :int :min 1 :max 100
                  :doc "Maximum dictionary results displayed in popover"}}})

(config/defgroup :ocr
  {:doc "Tesseract OCR region selection."
   :options
   {:language {:default "eng" :type :string :doc "Tesseract OCR language code"}
    :min-drag {:default 6 :type :int :min 1 :max 200
               :doc "Minimum drag size in pixels for OCR region selection"
               :on-change ocr-min-drag-change}
    :fill-color {:default "#ffaf0024" :type :color
                 :doc "OCR region fill color" :on-change ocr-fill-change}
    :border-color {:default "#ffaf00f2" :type :color
                   :doc "OCR region border color" :on-change ocr-border-change}}})

(config/defgroup :dialogue
  {:doc "Dialogue-highlight-mode behaviour."
   :options
   {:quote-pairs {:default @[["\"" "\""] ["“" "”"] ["「" "」"] ["『" "』"] ["«" "»"] ["‹" "›"]]
                  :type :any
                  :doc "Quote delimiter pairs for dialogue-highlight-mode"}
    :dim-narration {:default false :type :bool
                    :doc "Dim non-dialogue narration text in dialogue-highlight-mode"}}})

(config/defgroup :analytics
  {:doc "Reading-speed analytics tuning."
   :options
   {:min-dwell-sec {:default 5 :type :int :min 1 :max 3600
                    :doc "Minimum page dwell time (sec) counted by analytics"}
    :max-dwell-sec {:default 120 :type :int :min 1 :max 86400
                    :doc "Maximum capped page dwell time (sec) in analytics"}
    :default-pages-per-min {:default 1.0 :type :number :min 0.1 :max 60.0
                            :doc "Default reading pace before analytics history builds"}}})

(config/defgroup :magnifier
  {:doc "Circular magnifier mode."
   :options
   {:radius {:default 120 :type :number :min 48 :max 320
             :doc "Circular magnifier lens radius (px)"}
    :zoom {:default 2.5 :type :number :min 1.25 :max 6.0
           :doc "Circular magnifier magnification multiplier"}
    :border-width {:default 2.0 :type :number :min 1.0 :max 6.0
                   :doc "Circular magnifier outline border width (px)"}
    :border-color {:default nil :type :color
                   :doc "Optional fixed hex outline color for circular magnifier (nil uses theme accent)"}}})

(config/defgroup :discord
  {:doc "Discord Rich Presence client."
   :options
   {:rpc-enabled {:default false :type :bool
                  :doc "Enable Discord Rich Presence IPC client"
                  :on-change (discord-change :discord/rpc-enabled)}
    :client-id {:default "" :type :string
                :doc "Discord Application Client ID for Rich Presence"
                :on-change (discord-change :discord/client-id)}
    :show-title {:default true :type :bool
                 :doc "Include document title in Discord Rich Presence"
                 :on-change (discord-change :discord/show-title)}
    :show-chapter {:default true :type :bool
                   :doc "Include active chapter title in Discord Rich Presence"
                   :on-change (discord-change :discord/show-chapter)}
    :show-page {:default true :type :bool
                :doc "Include current page / total in Discord Rich Presence"
                :on-change (discord-change :discord/show-page)}
    :idle-text {:default "On the dashboard" :type :string
                :doc "Activity status text when no document is open"
                :on-change (discord-change :discord/idle-text)}}})

(config/defgroup :tts
  {:doc "Offline multi-voice TTS baking and playback."
   :options
   {:baker-cmd {:default "verso-bake" :type :string
                :doc "External CLI command for TTS baking (source checkouts can set uv run --project tools/verso_tts_baker verso-bake)"}
    :audio-dir {:default "" :type :string
                :doc "Cache directory for baked TTS audio/manifests (empty uses $XDG_CACHE_HOME/verso/tts)"}
    :db-path {:default "" :type :string
              :doc "Path to the SQLite DB used by the TTS baker (empty uses the default)"}
    :engine {:default :pocket :type :keyword :doc "TTS synthesis engine (:pocket or :kitten)"}
    :model {:default "" :type :string :doc "Optional TTS engine model override"}
    :attribution-mode {:default :llm :type :keyword
                       :doc "Speaker attribution mode (:llm, :heuristic, or :narrator-only)"}
    :llm-endpoint {:default "http://127.0.0.1:52625/v1" :type :string
                   :doc "OpenAI-compatible FastFlowLM endpoint for speaker attribution"}
    :llm-model {:default "" :type :string :doc "FastFlowLM model ID override (blank auto-detects)"}
    :decision-model {:default "" :type :string
                     :doc "Optional FLM decision model for second-pass attribution (e.g. d3:mini)"}
    :decision-endpoint {:default "" :type :string
                        :doc "Optional decision endpoint override (empty reuses :tts/llm-endpoint)"}
    :narrator-voice {:default "alba" :type :string :doc "Default narrator voice ID"}
    :default-speed {:default 1.0 :type :number :min 0.5 :max 3.0
                    :doc "Default TTS playback speed factor (0.5 .. 3.0)"}
    :pause-dialogue-ms {:default 180 :type :int :min 0 :max 60000
                        :doc "Pause duration before/after dialogue turns (ms)"}
    :pause-paragraph-ms {:default 350 :type :int :min 0 :max 60000
                         :doc "Pause duration between paragraphs (ms)"}
    :reuse-spans {:default false :type :bool
                  :doc "Reuse saved FLM attribution spans instead of re-attributing"}
    :span-cache {:default true :type :bool :doc "Cache synthesized per-sentence span audio"}
    :dry-run {:default false :type :bool :doc "Segment and attribute only; do not synthesize audio"}
    :force {:default false :type :bool :doc "Include chapters that are already baked"}
    :keep-attribution {:default false :type :bool :doc "On rebake, keep saved speaker attribution"}
    :fresh-audio {:default false :type :bool :doc "On rebake, ignore cached span audio"}
    :voice-pools {:default
                  @{:pocket @["alba" "fantine" "cosette" "eponine" "azelma" "marius" "javert" "jean"]
                    :kitten @["Eleanor" "Martha" "Serena" "Iris" "Grace" "Edith" "Otis" "Vincent" "Max" "Danny"]}
                  :type :any
                  :doc "Voice IDs offered by the cast editor for each engine"}
    :speed-cycle {:default @[1.0 1.25 1.5 1.75 2.0 0.75] :type :any
                  :doc "Playback speeds cycled by SPC a + / SPC a -"}}})

(config/defgroup :epub
  {:doc "EPUB reflow layout and typography."
   :options
   {:page-width {:default 680 :type :int :min 360 :max 4096
                 :doc "Fallback EPUB reflow width (px)" :on-change refresh-epub}
    :page-height {:default 900 :type :int :min 480 :max 8192
                  :doc "Fallback EPUB reflow height (px)" :on-change refresh-epub}
    :font-size {:default 16 :type :number :min 8 :max 72
                :doc "EPUB base font size (px)" :on-change refresh-epub}
    :font-family {:default "serif" :type :string :doc "EPUB CSS font-family" :on-change refresh-epub}
    :font-path {:default "" :type :string
                :doc "Path to custom .ttf/.otf font for EPUB @font-face" :on-change refresh-epub}
    :line-height {:default 1.5 :type :number :min 0.8 :max 4.0
                  :doc "EPUB CSS line-height" :on-change refresh-epub}
    :margin-x {:default "2rem" :type :string
               :doc "EPUB CSS horizontal body margin" :on-change refresh-epub}
    :margin-y {:default "1.5rem" :type :string
               :doc "EPUB CSS vertical body margin" :on-change refresh-epub}
    :text-align {:default "left" :type :string
                 :doc "EPUB CSS text-align (left, justify)" :on-change refresh-epub}
    :ignore-publisher-css {:default false :type :bool
                           :doc "Ignore publisher stylesheets in EPUB" :on-change refresh-epub}
    :custom-css {:default "" :type :string
                 :doc "Extra CSS injected into EPUB layout" :on-change refresh-epub}}})

(config/defgroup :comic
  {:doc "CBZ comic rendering."
   :options
   {:disable-recolor {:default true :type :bool
                      :doc "Skip dark/sepia GPU recolor for CBZ comic pages"}
    :default-fit-mode {:default :best-fit :type :keyword :doc "Default fit mode for CBZ comics"}}})

(config/defgroup :search
  {:doc "Live search and completion behaviour."
   :options
   {:case-mode {:default :smart :type :keyword
                :doc "Search case matching (:smart, :insensitive, :sensitive)"}
    :regex {:default false :type :bool :doc "Use ECMAScript regex syntax in search queries"}
    :wrap {:default true :type :bool :doc "Wrap next/prev search navigation around document ends"}
    :debounce-ms {:default 200 :type :int :min 0 :max 10000 :doc "Debounced live search delay (ms)"}
    :highlight-all {:default true :type :bool :doc "Render all search matches on page"}
    :max-results {:default 5000 :type :int :min 1 :max 5000
                  :doc "Maximum document search results returned (hard ceiling 5000)"
                  :on-change (fn [v] (sys/limits/set {:search-max-results v}))}}})

(config/defgroup :comix
  {:doc "comix.to reader plugin."
   :options
   {:cache-dir {:default "~/.cache/verso/comix" :type :string
                :doc "Cache directory for downloaded comix.to CBZ chapters"}
    :search-limit {:default 20 :type :int :min 1 :max 200
                   :doc "Maximum number of comix.to search results to show"}
    :chapter-limit {:default 100 :type :int :min 1 :max 2000
                    :doc "Maximum number of comix.to chapters fetched per title"}
    :parallelism {:default 8 :type :int :min 1 :max 64
                  :doc "Number of comix.to page images downloaded concurrently"}
    :retries {:default 3 :type :int :min 0 :max 20
              :doc "Retries per failed comix.to page image before giving up"}
    :download-dir {:default "~/Downloads/comix" :type :string
                   :doc "Directory for comix.to chapters saved without opening"}}})

(config/defgroup :image/viewer
  {:doc "Image viewer defaults."
   :options
   {:default-dir {:default "" :type :string
                  :doc "Default directory/file opened by image/open when no path is given"}
    :zoom-step {:default 1.25 :type :number :min 1.01 :max 4.0
                :doc "Multiplicative zoom step for image/zoom-in and image/zoom-out"}
    :pan-step {:default 80 :type :int :min 1 :max 1024 :doc "Pixels pans move per image/pan-* command"}
    :cache-limit {:default 24 :type :int :min 1 :max 512
                  :doc "Maximum number of cached image textures before LRU eviction"}}})

(config/defgroup :limits
  {:doc "Hard-capped resource limits exposed to user policy (cannot exceed C++ ceilings)."
   :options
   {:json-max-bytes {:default 33554432 :type :int :min 64 :max 33554432
                     :doc "Maximum JSON payload/string/array byte budget (ceiling 32 MiB)"
                     :on-change (fn [v] (sys/limits/set {:json-max-bytes v}))}
    :http-max-bytes {:default 536870912 :type :int :min 64 :max 536870912
                     :doc "Maximum HTTP response/download byte budget (ceiling 512 MiB)"
                     :on-change (fn [v] (sys/limits/set {:http-max-bytes v}))}
    :clipboard-ring-max {:default 1000 :type :int :min 1 :max 1000
                         :doc "Maximum persisted entries kept in clipboard_ring (ceiling 1000)"}}})

# ---------- First-launch ~/.config/verso/init.janet template ----------

(defn config/user-init-path
  "Return the resolved path to the user's `init.janet` under `XDG_CONFIG_HOME` or `~/.config`."
  []
  (def cfg-home (or (os/getenv "XDG_CONFIG_HOME") (string (or (os/getenv "HOME") "") "/.config")))
  (string cfg-home "/verso/init.janet"))

# Derived from the live option registry so the template never drifts.
(defn- janet-literal [v]
  (def buf @"")
  (with-dyns [:out buf] (pp v))
  (string/trimr (string buf) "\n"))

(defn- generate-init-template []
  (def out @[])
  (array/push out
              "# ~/.config/verso/init.janet — verso configuration (reloaded via config/reload)\n"
              "# Call `(set-opt :group/leaf value)` to customize defaults cleanly.\n"
              "# A whole group can be set at once, e.g.\n"
              "#   (set-opt :ui/typography {:size-text 18 :size-meta 18})\n"
              "# (get-opt :ui/typography)      # snapshot table\n"
              "# (config/group-options :ui/typography)  # introspection\n"
              "# (config/reset-group :ui/typography)    # restore defaults\n"
              "# (config/list-options)          # all options with current values\n\n")
  (each g config/group-order
    (when-let [gspec (get config/groups g)]
      (array/push out "# ---- :" (string g) " ----\n")
      (each [leaf spec] (pairs (gspec :options))
        (def k (compound-key g leaf))
        (def option-doc (string/trim (string (or (spec :doc) ""))))
        (array/push out
                    "# (set-opt :" (string k) " "
                    (string/replace-all "\n" " " (janet-literal (get spec :default))) ") "
                    (if (empty? option-doc) "" (string "# " option-doc))
                    "\n"))
      (array/push out "\n")))
  (string ;out))

(def config/default-init-template (generate-init-template))
(defn config/ensure-default-init
  "Write the default commented `init.janet` template to TARGET-PATH (or `(config/user-init-path)`) if missing."
  [&opt target-path]
  (def path (or target-path (config/user-init-path)))
  (when (nil? (os/stat path))
    (def slash-idx (last (or (string/find-all "/" path) @[])))
    (when slash-idx (util/mkdir-p (string/slice path 0 slash-idx)))
    (let [body (if (string/has-suffix? "\n" config/default-init-template)
                 config/default-init-template (string config/default-init-template "\n"))]
      (spit path body))
    true))

(def config/tracked-files @{})  # normalized path -> @{:mtime m :hash h}
(def config/watches @{})        # normalized path -> @{:watch-id wid :mtime m :timer-id tid}
(var config/load-depth 0)

(defn- copy-table [t]
  (def out @{})
  (each [k v] (pairs t) (put out k v))
  out)

(defn- restore-table [dst src]
  (table/clear dst)
  (each [k v] (pairs src) (put dst k v))
  dst)

(defn- clone-keymap-val [v]
  (cond
    (table? v)
    (let [out @{}]
      (eachp [k sub] v
        (if (= k :_meta)
          (put out :_meta (if (table? sub) (copy-table sub) sub))
          (put out k (clone-keymap-val sub))))
      out)
    v))

(defn- restore-table-in-place! [dst src]
  (table/clear dst)
  (eachp [k v] src
    (put dst k (clone-keymap-val v)))
  dst)

(defn- snapshot-array-map [tbl]
  (def out @{})
  (eachp [k arr] tbl
    (put out k (map |(if (table? $) (copy-table $) $) arr)))
  out)

(defn config/snapshot
  "Take a transactional snapshot of all mutable policy registries and option values."
  []
  (def cmd-reg @{})
  (eachp [k v] commands/registry
    (let [c (if (table? v) (copy-table v) v)]
      (when (and (table? c) (indexed? (c :advice)))
        (put c :advice @[;(c :advice)]))
      (put cmd-reg k c)))
  (def mode-reg @{})
  (eachp [k spec] modes/registry
    (if (or (table? spec) (struct? spec))
      (let [c (copy-table spec)]
        (when (get spec :keymap)
          (put c :keymap (clone-keymap-val (spec :keymap))))
        (put mode-reg k c))
      (put mode-reg k spec)))
  (def mode-bm @{})
  (eachp [bid lst] modes/buffer-modes
    (put mode-bm bid @[;lst]))
  (def theme-reg @{})
  (eachp [k v] theme/registry
    (put theme-reg k (if (table? v) (copy-table v) v)))
  (def open-reg @{})
  (eachp [k v] open/handlers
    (put open-reg k (if (table? v) (copy-table v) v)))
  (def hook-handles @{})
  (eachp [_ lst] hook/table
    (each e lst
      (when (get e :scope-handle)
        (put hook-handles (e :scope-handle) true))))
  (def km-reg @{})
  (eachp [k tbl] keymaps/registry
    (put km-reg k {:tbl tbl :data (clone-keymap-val tbl)}))
  (def km-locs @{})
  (eachp [bid tbl] keymaps/locals
    (put km-locs bid {:tbl tbl :data (clone-keymap-val tbl)}))
  (def feat-reg @{})
  (eachp [k v] features/registry
    (put feat-reg k (if (table? v) (copy-table v) v)))
  (def auto-reg (try (sys/binding/get "auto-rule/registry") ([_ _] nil)))
  (def auto-snap
    (when (table? auto-reg)
      (let [d @{}]
        (eachp [k v] auto-reg
          (put d k (if (table? v) (copy-table v) v)))
        {:tbl auto-reg :data d})))
  @{:values (copy-table config/values)
    :overrides (copy-table config/user-color-overrides)
    :init-changed (copy-table config/init-changed)
    :default-theme config/default-theme
    :themes theme-reg
    :commands cmd-reg
    :command-hints (copy-table commands/key-hints)
    :modes mode-reg
    :buffer-modes mode-bm
    :hooks (snapshot-array-map hook/table)
    :hook-defs (snapshot-array-map hook/defs)
    :hook-handles hook-handles
    :open open-reg
    :advice (snapshot-array-map advice/table)
    :wrapped-globals (keys advice/wrapped-globals)
    :global-map (clone-keymap-val modes/global-map)
    :overlay-map (clone-keymap-val modes/overlay-map)
    :keymap-registry km-reg
    :keymap-locals km-locs
    :var-defs (let [vd @{}]
                (eachp [k v] vars/defs (put vd k (if (table? v) (copy-table v) v)))
                vd)
    :features feat-reg
    :feature-order @[;features/load-order]
    :feature-dups (snapshot-array-map features/duplicate-paths)
    :after-load (snapshot-array-map features/after-load-hooks)
    :auto-rules auto-snap})

(defn config/restore
  "Restore all mutable policy registries and option values from SNAPSHOT."
  [snap]
  # 1. Option values & themes
  (restore-table config/values (snap :values))
  (each [k spec] (pairs config/options)
    (var/set (config/opt-var-name k)
             (if (has-key? config/values k) (get config/values k) (spec :default))
             :global))
  (restore-table config/user-color-overrides (snap :overrides))
  (restore-table config/init-changed (snap :init-changed))
  (restore-table theme/registry (snap :themes))
  (set config/default-theme (snap :default-theme))
  # 2. Commands
  (restore-table commands/registry (snap :commands))
  (restore-table commands/key-hints (snap :command-hints))
  # 3. Modes
  (restore-table modes/registry (snap :modes))
  (restore-table modes/buffer-modes (snap :buffer-modes))
  # 4. Hooks (unregister newly added scope handles first)
  (let [prev-handles (snap :hook-handles)]
    (eachp [_ lst] hook/table
      (each e lst
        (let [sh (get e :scope-handle)]
          (when (and sh (not (get prev-handles sh)) (get e :owner))
            (try (scope/unregister (e :owner) sh) ([_ _] nil)))))))
  (restore-table hook/table (snap :hooks))
  (restore-table hook/defs (snap :hook-defs))
  # 5. Open handlers
  (restore-table open/handlers (snap :open))
  # 6. Advice (un-wrap newly wrapped globals, then restore table & sync command advice)
  (let [prev-wrapped @{}]
    (each nm (snap :wrapped-globals) (put prev-wrapped nm true))
    (each nm @[;(keys advice/wrapped-globals)]
      (unless (get prev-wrapped nm)
        (when-let [rec (get advice/wrapped-globals nm)]
          (when (try (sys/binding/get nm) ([_ _] nil))
            (try (sys/binding/set nm (rec :original)) ([_ _] nil)))
          (put advice/wrapped-globals nm nil)))))
  (restore-table advice/table (snap :advice))
  (when advice/installed?
    (advice/install))
  (eachp [k entry] commands/registry
    (when (table? entry)
      (put entry :advice (if-let [al (get advice/table k)] @[;al] @[]))))
  # 7. Keymaps (preserve shared table identities cleanly)
  (restore-table-in-place! modes/global-map (snap :global-map))
  (restore-table-in-place! modes/overlay-map (snap :overlay-map))
  (table/clear keymaps/registry)
  (eachp [k rec] (snap :keymap-registry)
    (def tbl (rec :tbl))
    (restore-table-in-place! tbl (rec :data))
    (put keymaps/registry k tbl))
  (table/clear keymaps/locals)
  (eachp [bid rec] (snap :keymap-locals)
    (def tbl (rec :tbl))
    (restore-table-in-place! tbl (rec :data))
    (put keymaps/locals bid tbl))
  (keymaps/invalidate)
  # 8. Variable definitions
  (restore-table vars/defs (snap :var-defs))
  # 9. Feature registry & queued after-load hooks
  (restore-table features/registry (snap :features))
  (array/clear features/load-order)
  (array/concat features/load-order (snap :feature-order))
  (restore-table features/duplicate-paths (snap :feature-dups))
  (restore-table features/after-load-hooks (snap :after-load))
  # 10. Auto-rule registry (preserve shared table identity and binding)
  (when-let [rs (snap :auto-rules)]
    (restore-table (rs :tbl) (rs :data))
    (try (sys/binding/set "auto-rule/registry" (rs :tbl)) ([_ _] nil)))
  true)

(defn- normalize-file-path [raw]
  (let [exp (util/expand-home raw)]
    (var s exp)
    (while (string/find "//" s)
      (set s (string/replace-all "//" "/" s)))
    (when (and (> (length s) 1) (string/has-suffix? "/" s))
      (set s (string/slice s 0 (- (length s) 1))))
    s))

(defn- ignored-watch-path? [path]
  (if (not (string? path))
    true
    (let [slashes (or (string/find-all "/" path) @[])
          base (if (> (length slashes) 0)
                 (string/slice path (+ (last slashes) 1))
                 path)]
      (or (empty? base)
          (string/has-prefix? "." base)
          (string/has-suffix? "~" base)
          (string/has-suffix? ".swp" base)
          (string/has-suffix? ".swo" base)
          (string/has-suffix? ".tmp" base)))))

(defn- regular-file? [p]
  (and (string? p)
       (= :file (get (or (os/stat p) {}) :mode))))

(defn- file-mtime-and-hash [path]
  (def st (os/stat path))
  (def m (when st (get st :modified)))
  (def content (try (slurp path) ([_ _] "")))
  [m (string (length content) ":" (hash content))])

(defn- batch-applied-opt?
  "True for options whose effect config/reload applies once as a batch after
   loading user init, so their per-leaf callbacks must not fire a second time."
  [k cb]
  (or (= k :theme/name)
      (= cb refresh-theme-soon) (= cb sync-view-opts) (= cb overlay-width-change)
      (= cb meta-style-change) (= cb repl-height-change) (= cb refresh-epub)
      (= cb header-refresh)))

(defn config/finalize
  "Diff current global options against last applied state (or defaults on first run),
   apply theme/view/EPUB/overlay/REPL and sorted `:on-change` callbacks once in deterministic
   order, and record applied values so repeat calls with no changes are no-ops."
  [&opt changed-keys]
  (def first? (not config/finalized-once?))
  (def diff-keys @{}) # key -> prev-val
  (each [k spec] (pairs config/options)
    (def cur (opt-value k nil :global))
    (def prev (if (has-key? config/applied k) (get config/applied k) (spec :default)))
    (when (not= cur prev)
      (put diff-keys k prev)))
  (when changed-keys
    (def candidate-keys (cond
                          (or (table? changed-keys) (struct? changed-keys)) (keys changed-keys)
                          (indexed? changed-keys) changed-keys
                          @[]))
    (each raw-k candidate-keys
      (def k (keyword raw-k))
      (when-let [spec (get config/options k)]
        (unless (has-key? diff-keys k)
          (def cur (opt-value k nil :global))
          (def prev (if (has-key? config/applied k) (get config/applied k) (spec :default)))
          (when (not= cur prev)
            (put diff-keys k prev))))))

  (var need-theme? (or first? (has-key? diff-keys :theme/name)))
  (var need-view? first?)
  (var need-epub? false)
  (var need-overlay-w? (or first? (has-key? diff-keys :ui/chrome/overlay-width)))
  (var need-meta-style? (or first? (has-key? diff-keys :ui/chrome/meta-style)))
  (var need-repl-h? (has-key? diff-keys :repl/height))
  (var need-header? false)
  (eachp [k _] diff-keys
    (when-let [cb (get-in config/options [k :on-change])]
      (cond
        (= cb refresh-theme-soon) (set need-theme? true)
        (= cb sync-view-opts) (set need-view? true)
        (= cb refresh-epub) (set need-epub? true)
        (= cb header-refresh) (set need-header? true))))
  (when (and first? (not (empty? (frame/window/list))))
    (set need-repl-h? true))

  # Deterministic startup & reload application order
  (when need-theme?
    (theme/load (get-opt :theme/name :dark) true))
  (when need-view?
    (sync-view-opts nil))
  (when need-epub?
    (config/apply-epub-layout))
  (when (and (not need-theme?) need-overlay-w?)
    (overlay/width/set (numeric-opt :ui/chrome/overlay-width 620 480 4096)))
  (when (and (not need-theme?) need-meta-style?)
    (overlay/meta/style-set (keyword (or (get-opt :ui/chrome/meta-style) :compact))))
  (when need-repl-h?
    (repl-height-change (or (get-opt :repl/height) 260)))

  (def sorted-diff (sort (keys diff-keys) |(< (string $0) (string $1))))
  (each k sorted-diff
    (def spec (get config/options k))
    (def cur (opt-value k nil :global))
    (def prev (get diff-keys k))
    (when-let [cb (spec :on-change)]
      (unless (batch-applied-opt? k cb)
        (try
          (invoke-on-change cb cur prev :global)
          ([err _fib]
           (ui/notification/send :error (string "Option " k " handler error: " err))))))
    (hook/run :on-opt-change k cur))

  (when need-header?
    (hook/run :on-header-refresh))

  (each [k _] (pairs config/options)
    (put config/applied k (opt-value k nil :global)))
  (table/clear config/init-changed)
  (set config/finalized-once? true)
  sorted-diff)

(defn config/apply-init-opts
  "Compatibility wrapper delegating to `config/finalize`."
  [&opt _skip-batch]
  (config/finalize config/init-changed))

(var config/load-file-fn nil)
(var config/reload-file-fn nil)

(defn config/unwatch
  "Stop watching PATH for live reloads and cancel any pending debounce timer. Returns true if removed."
  [path]
  (def norm (normalize-file-path path))
  (if-let [entry (get config/watches norm)]
    (do
      (when-let [tid (entry :timer-id)]
        (scope/unregister :global tid)
        (try (sys/timer/cancel tid) ([_ _] nil))
        (put entry :timer-id nil))
      (when-let [wid (entry :watch-id)]
        (scope/unregister :global wid)
        (try (fs/watch/cancel wid) ([_ _] nil)))
      (put config/watches norm nil)
      true)
    false))

(defn config/watch
  "Watch an existing policy file PATH via `scope/watch :global` (180ms per-file debounce).
   Ignores temporary files (`*~`, `.swp`, `.tmp`, dotfiles). Returns watch id or nil."
  [path]
  (def norm (normalize-file-path path))
  (cond
    (or (empty? norm) (ignored-watch-path? norm) (not (regular-file? norm))) nil
    (get config/watches norm) (get-in config/watches [norm :watch-id])
    (do
      (def [m _] (file-mtime-and-hash norm))
      (def entry @{:watch-id nil :mtime m :timer-id nil})
      (put config/watches norm entry)
      (def wid
        (try
          (scope/watch :global norm
            (fn [ev-path ev]
              (when (and (not (ignored-watch-path? (or ev-path norm)))
                         (or (= ev :changed) (= ev :created) (= ev :renamed) (= ev :deleted)))
                (if (or (= ev :deleted) (not (regular-file? norm)))
                  (config/unwatch norm)
                  (do
                    (when-let [cur (get config/watches norm)]
                      (when-let [tid (cur :timer-id)]
                        (scope/unregister :global tid)
                        (try (sys/timer/cancel tid) ([_ _] nil))
                        (put cur :timer-id nil))
                      (put cur :last-event ev)
                      (put cur :timer-id
                        (scope/timer :global 180
                          (fn []
                            (when-let [w (get config/watches norm)]
                              (put w :timer-id nil)
                              (if (not (regular-file? norm))
                                (config/unwatch norm)
                                (do
                                  (let [lev (w :last-event)]
                                    (when (or (= lev :created) (= lev :renamed))
                                      # Re-attach monitor on atomic rename-over-file replacements.
                                      (config/unwatch norm)
                                      (config/watch norm)))
                                  (when-let [w2 (get config/watches norm)]
                                    (let [[nm _] (file-mtime-and-hash norm)]
                                      (put w2 :mtime nm)))
                                  (def active-init (normalize-file-path (or config/active-init-path (config/user-init-path))))
                                  (if (= norm active-init)
                                    (commands/run "config/reload")
                                    (when config/reload-file-fn
                                      (config/reload-file-fn norm)))))))))))))))
          ([_ _] nil)))
      (if wid
        (do
          (put entry :watch-id wid)
          wid)
        (do
          (put config/watches norm nil)
          nil)))))

(defn config/scan-load-path
  "Prune deleted watches and attach per-file watches to every `*.janet` file under `config/load-path`."
  []
  (each norm @[;(keys config/watches)]
    (unless (regular-file? norm)
      (config/unwatch norm)))
  (defn scan-dir [dir depth]
    (when (and (< depth 8) (= :directory (get (or (os/stat dir) {}) :mode)))
      (each name (or (try (os/dir dir) ([_ _] @[])) @[])
        (unless (ignored-watch-path? name)
          (def full (normalize-file-path (string dir "/" name)))
          (def mode (get (or (os/stat full) {}) :mode))
          (cond
            (= mode :directory) (scan-dir full (+ depth 1))
            (and (= mode :file) (string/has-suffix? ".janet" name))
            (config/watch full))))))
  (each root (config/load-path)
    (scan-dir root 0))
  (length config/watches))

(defn config/load-file
  "Transactionally evaluate policy file PATH in `config/user-env`.
   On outermost failure, restores the full registry/option snapshot.
   OPTS: `{:reset-opts? false :throw? false :finalize? true :watch? true :quiet? false}`."
  [path &opt opts]
  (def o (or opts {}))
  (def norm (normalize-file-path path))
  (def throw? (true? (get o :throw? false)))
  (def quiet? (true? (get o :quiet? false)))
  (def watch? (if (has-key? o :watch?) (true? (get o :watch?)) true))
  (def reset-opts? (true? (get o :reset-opts? false)))
  (def do-finalize? (if (has-key? o :finalize?) (true? (get o :finalize?)) true))
  (if (not (regular-file? norm))
    (let [msg (string "Config file not found: " norm)]
      (when throw? (error msg))
      @{:ok false :path norm :error msg})
    (let [outermost? (= config/load-depth 0)
          snap (when outermost? (config/snapshot))
          prev-loading config/loading-init]
      (when (and outermost? reset-opts?)
        (unless config/record-issues?
          (array/clear config/recorded-issues)
          (array/clear modes/redefinitions))
        (table/clear config/user-color-overrides)
        (table/clear config/init-changed)
        (table/clear config/values)
        (each [k spec] (pairs config/options) (put-global-opt k (spec :default)))
        (set config/default-theme :dark))
      (set config/loading-init true)
      (+= config/load-depth 1)
      (var res nil)
      (var caught nil)
      (var caught-fib nil)
      (features/push-file! norm)
      (set modes/current-loading-file norm)
      (try
        (do
          (after-load/clear-file norm)
          (with-dyns [:verso/loading-file norm]
            (if config/user-env
              (dofile norm :env config/user-env)
              (dofile norm)))
          (def [m h] (file-mtime-and-hash norm))
          (put config/tracked-files norm @{:mtime m :hash h})
          (when watch? (config/watch norm))
          (when (and outermost? do-finalize?)
            (config/finalize)
            (when config/post-reload-fn (config/post-reload-fn)))
          (set res @{:ok true :path norm :mtime m :hash h}))
        ([err fib]
         (set caught err)
         (set caught-fib fib)))
      (features/pop-file!)
      (set modes/current-loading-file (features/current-file))
      (-= config/load-depth 1)
      (set config/loading-init prev-loading)
      (if (nil? caught)
        res
        (do
          (def stack
            (try
              (let [buf @""]
                (with-dyns [:err buf :err-color false]
                  (debug/stacktrace caught-fib caught ""))
                (string/trim (string buf)))
              ([_ _] "")))
          (when outermost?
            (config/restore snap))
          (when (and outermost? (not (and throw? quiet?)))
            (errors/report caught {:phase :config-load :path norm} caught-fib :config)
            (unless quiet?
              (ui/notification/send :error (string "Config error in " norm ": " caught))))
          (when throw?
            (if caught-fib
              (propagate caught caught-fib)
              (error caught)))
          @{:ok false :path norm :error (string caught) :stack stack})))))

(set config/load-file-fn config/load-file)

(defn config/reload-file
  "Reload a single policy file PATH transactionally (re-running its own `after-load` entries)."
  [path &opt opts]
  (config/load-file path (merge {:reset-opts? false :finalize? true :watch? true :throw? false} (or opts {}))))

(set config/reload-file-fn config/reload-file)

(defn config/reload-all
  "Rescan load path for watches and reload tracked feature files first, then active `init.janet`."
  []
  (config/scan-load-path)
  (def active-init (normalize-file-path (or config/active-init-path (config/user-init-path))))
  (def queue @[])
  (def queued @{})
  (each kw features/load-order
    (when-let [p (get-in features/registry [kw :path])]
      (when (string? p)
        (def np (normalize-file-path p))
        (when (and (not= np active-init) (regular-file? np) (not (get queued np)))
          (put queued np true)
          (array/push queue np)))))
  (each p (sort (keys config/tracked-files))
    (def np (normalize-file-path p))
    (when (and (not= np active-init) (regular-file? np) (not (get queued np)))
      (put queued np true)
      (array/push queue np)))
  (def snap (config/snapshot))
  (def reloaded @[])
  (var failed nil)
  (each np queue
    (def r (config/load-file np {:reset-opts? false :finalize? false :watch? true :quiet? true}))
    (if (r :ok)
      (array/push reloaded np)
      (do (set failed r) (break))))
  (when (nil? failed)
    (if (regular-file? active-init)
      (let [r (config/load-file active-init {:reset-opts? true :finalize? true :watch? true :quiet? true})]
        (if (r :ok)
          (array/push reloaded active-init)
          (set failed r)))
      (do
        (config/finalize)
        (when config/post-reload-fn (config/post-reload-fn)))))
  (if failed
    (do
      (config/restore snap)
      (ui/notification/send :error (string "Config reload-all failed in " (failed :path) ": " (failed :error)))
      @{:ok false :reloaded reloaded :error (failed :error) :path (failed :path)})
    @{:ok true :reloaded reloaded}))

(features/set-file-loader-fn
  (fn [p]
    (config/load-file p {:reset-opts? false :throw? true :finalize? (= config/load-depth 0) :watch? true :quiet? true})))

(defn config/eval-user-init
  "Evaluate user configuration file PATH, resetting options beforehand without final UI refresh."
  [path]
  (set config/active-init-path (normalize-file-path path))
  (config/load-file path {:reset-opts? true :throw? true :finalize? false :watch? false :quiet? true}))

(defcmd config/reload "Reload user ~/.config/verso/init.janet (or active --init-file)" []
  (def p (or config/active-init-path (config/user-init-path)))
  (if (regular-file? (normalize-file-path p))
    (let [r (config/reload-file p {:reset-opts? true :quiet? true})]
      (if (r :ok)
        (do
          (ui/notification/send :info "Reloaded init.janet")
          true)
        (do
          (ui/notification/send :error (string "init.janet error: " (r :error)))
          false)))
    (do
      (ui/notification/send :info (string "No config file at " p))
      false)))

# ---------- Policy validation (M4-T7) ----------

(defn- valid-live-option-value? [spec val]
  (def t (or (spec :type) :any))
  (def type-ok
    (case t
      :bool (boolean? val)
      :int (and (number? val) (= val (math/round val)))
      :number (number? val)
      :string (string? val)
      :keyword (or (keyword? val) (nil? val))
      :color (valid-color? val)
      true))
  (def min-ok (if-let [lo (spec :min)] (if (number? val) (>= val lo) true) true))
  (def max-ok (if-let [hi (spec :max)] (if (number? val) (<= val hi) true) true))
  (def choices-ok (if-let [ch (spec :choices)] (not (nil? (find |(= $ val) ch))) true))
  (def val-ok (if-let [vf (spec :validate)] (truthy? (vf val)) true))
  (and type-ok min-ok max-ok choices-ok val-ok))

(defn- collect-keymap-missing-commands! [errors]
  (def visited @{})
  (def scanned @{})
  (defn scan-km [src km]
    (var cur km)
    (var cur-src src)
    (while (and cur (or (table? cur) (struct? cur)) (not (get visited cur)))
      (put visited cur true)
      (each e (keymap/bindings cur false)
        (def act (e :action))
        (when (or (string? act) (symbol? act) (keyword? act))
          (def cname (string act))
          (when (and (nil? (get commands/registry cname))
                     (not (get scanned [cur-src (e :key) cname])))
            (put scanned [cur-src (e :key) cname] true)
            (array/push errors
              @{:category :missing-command
                :severity :error
                :source cur-src
                :key (e :key)
                :command cname
                :message (string "Keymap " cur-src " binds '" (e :key) "' to unknown command '" cname "'")}))))
      (set cur (keymap/parent cur))
      (when cur
        (set cur-src (or (when-let [nm (get-in cur [:_meta :name])] (string nm)) "parent-keymap")))))
  (scan-km "overlay" modes/overlay-map)
  (scan-km "global" modes/global-map)
  (eachp [kw tbl] keymaps/registry
    (unless (or (= kw :global) (= kw :overlay))
      (scan-km (string kw) tbl)))
  (eachp [bid tbl] keymaps/locals
    (scan-km (string "local:" bid) tbl))
  (each mkw (sort (keys modes/registry) |(< (string $0) (string $1)))
    (when-let [spec (get modes/registry mkw)
               km (get spec :keymap)]
      (scan-km (string mkw) km))))

(defn- scan-feature-duplicates! [warnings]
  (eachp [kw paths] features/duplicate-paths
    (array/push warnings
      @{:category :duplicate-feature
        :severity :warning
        :feature kw
        :paths @[;paths]
        :message (string "Feature :" kw " provided from multiple paths: " (string/join paths ", "))}))
  (def by-stem @{})
  (each dir (config/load-path)
    (when (= :directory (get (or (os/stat dir) {}) :mode))
      (defn walk-dir [cur rel depth]
        (when (< depth 6)
          (each name (or (try (os/dir cur) ([_ _] @[])) @[])
            (unless (ignored-watch-path? name)
              (def full (normalize-file-path (string cur "/" name)))
              (def mode (get (or (os/stat full) {}) :mode))
              (cond
                (= mode :directory)
                (walk-dir full (if (empty? rel) name (string rel "/" name)) (+ depth 1))
                (and (= mode :file) (string/has-suffix? ".janet" name))
                (let [stem (if (= name "init.janet")
                             rel
                             (let [s (string/slice name 0 (- (length name) 6))]
                               (if (empty? rel) s (string rel "/" s))))]
                  (unless (empty? stem)
                    (def lst (or (get by-stem stem) @[]))
                    (unless (find |(= $ full) lst)
                      (array/push lst full))
                    (put by-stem stem lst))))))))
      (walk-dir dir "" 0)))
  (eachp [stem paths] by-stem
    (when (> (length paths) 1)
      (unless (get features/duplicate-paths (keyword stem))
        (array/push warnings
          @{:category :duplicate-feature
            :severity :warning
            :feature (keyword stem)
            :paths paths
            :message (string "Feature :" stem " exists at multiple load-path locations: " (string/join paths ", "))})))))

(defn config/check
  "Validate policy state (or dry-run evaluate OPTS `:path` with full rollback).
   Returns `@{:ok bool :errors @[...] :warnings @[...]}`."
  [&opt opts]
  (def o (or opts {}))
  (def target-path (get o :path))
  (def errors @[])
  (def warnings @[])
  (var dry-snap nil)
  (var prev-issues nil)
  (var prev-redefs nil)
  (var prev-rec nil)
  (var dry-res nil)
  (when target-path
    (set dry-snap (config/snapshot))
    (set prev-issues @[;(map copy-table config/recorded-issues)])
    (set prev-redefs @[;(map copy-table modes/redefinitions)])
    (set prev-rec config/record-issues?)
    (array/clear config/recorded-issues)
    (array/clear modes/redefinitions)
    (set config/record-issues? true))
  (defer (when target-path
           (set config/record-issues? prev-rec)
           (array/clear config/recorded-issues)
           (array/concat config/recorded-issues prev-issues)
           (array/clear modes/redefinitions)
           (array/concat modes/redefinitions prev-redefs)
           (when dry-snap (config/restore dry-snap)))
    (when target-path
      (set dry-res (config/load-file target-path {:reset-opts? false :finalize? false :watch? false :quiet? true})))

    # 1. Syntax / load errors
    (when (and dry-res (not (dry-res :ok)))
      (array/push errors
        @{:category :syntax-error
          :severity :error
          :path (dry-res :path)
          :message (string "Syntax/load error in " (dry-res :path) ": " (dry-res :error))}))
    (when (and (nil? target-path) config/init-error)
      (array/push errors
        @{:category :syntax-error
          :severity :error
          :path (get config/init-error :path)
          :message (string "Init error in " (get config/init-error :path) ": " (get config/init-error :error))}))

    # 2 & 3. Recorded unknown options and invalid option values + live value validation
    (each iss config/recorded-issues
      (array/push (if (= (iss :severity) :warning) warnings errors) iss))
    (eachp [k v] config/values
      (when-let [spec (get config/options k)]
        (unless (valid-live-option-value? spec v)
          (array/push errors
            @{:category :invalid-option-value
              :severity :error
              :key k
              :value v
              :message (string "Option :" k " has invalid value: " (string v))}))))

    # 4. Keymaps binding missing commands
    (collect-keymap-missing-commands! errors)

    # 5. Keymap conflicts
    (each c (keymap/conflicts (get o :bid))
      (def winner (c :winner))
      (def shadowed-srcs (string/join (map |($ :source) (c :shadowed)) ", "))
      (array/push warnings
        @{:category :keymap-conflict
          :severity :warning
          :key (c :key)
          :winner (winner :source)
          :message (string "Key '" (c :key) "' in [" (winner :source) "] shadows [" shadowed-srcs "]")}))

    # 6. Duplicate mode redefinitions with different specs
    (each rd modes/redefinitions
      (array/push warnings
        @{:category :duplicate-mode
          :severity :warning
          :mode (rd :mode)
          :file (rd :file)
          :message (string "Mode :" (rd :mode) " redefined with a different spec"
                           (if (rd :file) (string " in " (rd :file)) ""))}))

    # 7. Advice targets that do not exist
    (eachp [tgt lst] advice/table
      (when (not (empty? lst))
        (def exists?
          (cond
            (keyword? tgt) (or (not (nil? (get hook/defs tgt))) (not (nil? (get hook/table tgt))))
            (string? tgt) (or (not (nil? (get commands/registry tgt)))
                              (try (not (nil? (sys/binding/get tgt))) ([_ _] false)))
            false))
        (unless exists?
          (array/push errors
            @{:category :missing-advice-target
              :severity :error
              :target tgt
              :message (string "Advice target does not exist: " (string tgt))}))))

    # 8. Undocumented hooks
    (eachp [hname _] hook/table
      (unless (get hook/defs hname)
        (array/push warnings
          @{:category :undocumented-hook
            :severity :warning
            :hook hname
            :message (string "Hook :" (string hname) " has handlers but no hook/define entry")})))

    # 9. Rules / profiles referencing missing modes or options (forward-ready for M5)
    (when-let [rules (try (sys/binding/get "auto-rule/registry") ([_ _] nil))]
      (when (or (table? rules) (struct? rules))
        (eachp [rname rspec] rules
          (when (or (table? rspec) (struct? rspec))
            (when-let [ms (get rspec :modes)]
              (each m ms
                (unless (get modes/registry (keyword m))
                  (array/push errors
                    @{:category :missing-rule-target
                      :severity :error
                      :rule rname
                      :mode m
                      :message (string "Rule :" rname " references unknown mode :" m)}))))
            (when-let [os (get rspec :options)]
              (when (or (table? os) (struct? os))
                (each [ok _] (pairs os)
                  (def okw (keyword ok))
                  (unless (or (get config/options okw) (get config/groups okw))
                    (array/push errors
                      @{:category :missing-rule-target
                        :severity :error
                        :rule rname
                        :option okw
                        :message (string "Rule :" rname " references unknown option :" okw)})))))))))

    # 10. Duplicate feature names / shadowed paths
    (scan-feature-duplicates! warnings))

  (def ok? (and (empty? errors)
                (or (not (true? (get o :strict false))) (empty? warnings))))
  @{:ok ok? :errors errors :warnings warnings})

(defn- format-check-json-item [it]
  (string "{\"category\":" (json/value/encode (string (get it :category "")))
          ",\"severity\":" (json/value/encode (string (get it :severity "")))
          ",\"message\":" (json/value/encode (string (get it :message ""))) "}"))

(defn config/format-check
  "Format a `config/check` result table as `:text` (default) or `:json`."
  [res &opt fmt]
  (if (= (keyword (or fmt :text)) :json)
    (string "{\"ok\":" (if (res :ok) "true" "false")
            ",\"errors\":[" (string/join (map format-check-json-item (get res :errors @[])) ",") "]"
            ",\"warnings\":[" (string/join (map format-check-json-item (get res :warnings @[])) ",") "]}")
    (let [lines @[ (string "verso config check: "
                           (if (res :ok) "OK" "FAIL")
                           " (" (length (res :errors)) " error(s), "
                           (length (res :warnings)) " warning(s))") ]]
      (each e (res :errors)
        (array/push lines (string "  [ERROR] [" (string (e :category)) "] " (e :message))))
      (each w (res :warnings)
        (array/push lines (string "  [WARN] [" (string (w :category)) "] " (w :message))))
      (string/join lines "\n"))))

(hook/add :on-buf-switch :config-sync-overlay-width
  (fn [bid]
    (context/with-buffer bid
      (overlay/width/set (numeric-opt :ui/chrome/overlay-width 620 480 4096))))
  {:priority 60})

(sys/limits/set @{:json-max-bytes (get-opt :limits/json-max-bytes 33554432)
                  :http-max-bytes (get-opt :limits/http-max-bytes 536870912)
                  :search-max-results (get-opt :search/max-results 5000)})
