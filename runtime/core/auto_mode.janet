# runtime/core/auto_mode.janet — Declarative auto-rule engine for per-buffer mode and option activation.
# Ownership: global daemon service (auto-rule/registry, order sequence, warning dedup set).
# Public API: auto-rule/registry, auto-rule/define, auto-rule/remove, auto-rule/list,
#             auto-rule/describe, auto-rule/context, auto-rule/run, auto-rule/explain.

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/modes :prefix "")
(import core/config :prefix "")
(import core/errors :prefix "")
(import core/util :prefix "")

(def auto-rule/registry @{}) # keyword -> @{:id :doc :priority :match :apply :scope :order}
(var auto-rule/seq 0)
(def- auto-rule/warned @{})  # [rule-id kind key] -> true (warn once per rule+key)

(defn- normalize-rule-name [name]
  (unless (or (keyword? name) (string? name) (symbol? name))
    (errors/raise :auto-mode "Rule name must be a keyword, string, or symbol" {:rule name}))
  (let [raw (string/trim (string name))
        trimmed (if (string/has-prefix? ":" raw) (string/slice raw 1) raw)]
    (when (empty? trimmed)
      (errors/raise :auto-mode "Rule name must not be empty" {:rule name}))
    (keyword trimmed)))

(defn- clear-rule-warnings! [kw]
  (each k @[;(keys auto-rule/warned)]
    (when (and (indexed? k) (= (k 0) kw))
      (put auto-rule/warned k nil))))

(defn- warn-once! [rule-id kind item-key msg]
  (def wkey [rule-id kind item-key])
  (unless (get auto-rule/warned wkey)
    (put auto-rule/warned wkey true)
    (errors/warn msg :auto-mode)))

(defn- path-extension [p]
  (when (and (string? p) (not (empty? p)))
    (var clean p)
    (while (and (> (length clean) 1) (string/has-suffix? "/" clean))
      (set clean (string/slice clean 0 (- (length clean) 1))))
    (def slash-idx (last (or (string/find-all "/" clean) @[])))
    (def base (if slash-idx (string/slice clean (+ slash-idx 1)) clean))
    (def dot-idx (last (or (string/find-all "." base) @[])))
    (when (and dot-idx (> dot-idx 0) (< (+ dot-idx 1) (length base)))
      (string/ascii-lower (string/slice base (+ dot-idx 1))))))

(defn- kind-from-path [p]
  (def ext (path-extension p))
  (cond
    (= ext "pdf") :pdf
    (= ext "epub") :epub
    (or (= ext "cbz") (= ext "cbr") (= ext "cb7") (= ext "cbt")) :comic
    (or (= ext "png") (= ext "jpg") (= ext "jpeg") (= ext "webp")
        (= ext "gif") (= ext "bmp") (= ext "avif") (= ext "jxl")
        (= ext "svg") (= ext "tif") (= ext "tiff")) :image
    (and (string? p) (not (empty? p))
         (= :directory (get (try (os/stat p) ([_ _] {})) :mode))) :directory
    nil))

(defn auto-rule/context
  "Build a normalized matching context table for buffer BID without throwing on missing info.
   Optional PATH-OR-CTX may be a file path string or an override table/struct."
  [bid &opt path-or-ctx override-ctx]
  (def raw-info (when (and bid (number? bid))
                  (try (doc/state/info bid) ([_ _] nil))))
  (def ov (cond
            (or (table? override-ctx) (struct? override-ctx)) override-ctx
            (or (table? path-or-ctx) (struct? path-or-ctx)) path-or-ctx
            nil))
  (def path-arg (if (string? path-or-ctx) path-or-ctx nil))
  (def eff-info (if (and ov (has-key? ov :info)) (get ov :info) raw-info))
  (def eff-path
    (cond
      (and ov (string? (get ov :path))) (get ov :path)
      (string? path-arg) path-arg
      (and (or (table? eff-info) (struct? eff-info)) (string? (get eff-info :path))) (get eff-info :path)
      ""))
  (def eff-reflowable
    (true? (cond
             (and ov (has-key? ov :reflowable)) (get ov :reflowable)
             (or (table? eff-info) (struct? eff-info)) (get eff-info :reflowable)
             false)))
  (def explicit-kind
    (when (and ov (has-key? ov :kind) (not (nil? (get ov :kind))))
      (keyword (get ov :kind))))
  (def info-kind
    (when (and (or (table? eff-info) (struct? eff-info)) (not (nil? (get eff-info :kind))))
      (keyword (get eff-info :kind))))
  (def raw-kind (or explicit-kind info-kind (kind-from-path eff-path)))
  # Treat :reflowable as :epub for rule matching while preserving any explicit non-reflowable override.
  (def eff-kind
    (cond
      (= raw-kind :reflowable) :epub
      (and eff-reflowable (nil? explicit-kind)) :epub
      raw-kind))
  (def eff-title
    (cond
      (and ov (string? (get ov :title))) (get ov :title)
      (and (or (table? eff-info) (struct? eff-info)) (string? (get eff-info :title))) (get eff-info :title)
      ""))
  (def eff-meta @{})
  (when (or (table? eff-info) (struct? eff-info))
    (each fk [:title :path :kind :pages :reflowable :recolor :needs-password]
      (let [v (get eff-info fk)]
        (when (not (nil? v))
          (put eff-meta fk v))))
    (when-let [im (get eff-info :metadata)]
      (when (or (table? im) (struct? im))
        (eachp [k v] im (put eff-meta k v)))))
  (when (and ov (or (table? (get ov :metadata)) (struct? (get ov :metadata))))
    (eachp [k v] (get ov :metadata) (put eff-meta k v)))
  (def out @{})
  (when ov
    (eachp [k v] ov
      (put out k v)))
  (put out :buf bid)
  (put out :path eff-path)
  (put out :kind eff-kind)
  (put out :title eff-title)
  (put out :reflowable eff-reflowable)
  (put out :metadata eff-meta)
  (put out :info eff-info)
  out)

(defn auto-rule/define
  "Register (or replace) declarative auto-rule NAME.
   SPEC supports `:doc`, `:priority` (default 0; built-ins use -100), `:match`, `:apply`, `:scope`."
  [name spec]
  (def kw (normalize-rule-name name))
  (unless (or (table? spec) (struct? spec))
    (errors/raise :auto-mode "Rule spec must be a table or struct" {:rule kw :spec spec}))
  (def mfn (get spec :match))
  (def afn (get spec :apply))
  (unless (or (function? mfn) (cfunction? mfn))
    (errors/raise :auto-mode (string "Auto-rule :" kw " missing callable :match") {:rule kw}))
  (unless (or (function? afn) (cfunction? afn))
    (errors/raise :auto-mode (string "Auto-rule :" kw " missing callable :apply") {:rule kw}))
  (def raw-prio (get spec :priority))
  (def prio (if (number? raw-prio) raw-prio 0))
  (def sc (keyword (or (get spec :scope) :global)))
  (clear-rule-warnings! kw)
  (put auto-rule/registry kw
       @{:id kw
         :doc (string (or (get spec :doc) ""))
         :priority prio
         :match mfn
         :apply afn
         :scope sc
         :order (++ auto-rule/seq)})
  kw)

(defn auto-rule/remove
  "Remove auto-rule NAME from `auto-rule/registry`. Returns true if removed, false otherwise."
  [name]
  (def kw (normalize-rule-name name))
  (if (get auto-rule/registry kw)
    (do
      (put auto-rule/registry kw nil)
      (clear-rule-warnings! kw)
      true)
    false))

(defn auto-rule/list
  "Return `@[@{:id :priority :doc} ...]` sorted by priority descending then rule name."
  []
  (def items @[])
  (eachp [kw r] auto-rule/registry
    (array/push items @{:id kw :priority (r :priority) :doc (r :doc)}))
  (sort items
    (fn [a b]
      (if (not= (a :priority) (b :priority))
        (> (a :priority) (b :priority))
        (< (string (a :id)) (string (b :id))))))
  items)

(defn auto-rule/describe
  "Return a copy of the rule record for NAME, or nil if unknown."
  [name]
  (def kw (normalize-rule-name name))
  (when-let [r (get auto-rule/registry kw)]
    (table/clone r)))

(defn- eval-order-cmp [a b]
  (if (not= (a :priority) (b :priority))
    (> (a :priority) (b :priority))
    (< (a :order) (b :order))))

(defn- merge-order-cmp [a b]
  (def ra (a 0))
  (def rb (b 0))
  (if (not= (ra :priority) (rb :priority))
    (< (ra :priority) (rb :priority))
    (< (ra :order) (rb :order))))

(defn- evaluate-rules [bid ctx explain?]
  (def full-ctx (auto-rule/context bid ctx))
  (if (true? (get-in full-ctx [:info :needs-password] false))
    @{:matched @[] :modes @[] :options @{}}
    (do
      (when explain?
        (put full-ctx :explain? true))
      (def sorted-rules @[;(values auto-rule/registry)])
      (sort sorted-rules eval-order-cmp)
      (def matched-meta @[])
      (def applied-results @[])
      (each r sorted-rules
        (def mg (errors/guard (string "auto-rule/" (r :id) "/match") (r :match) full-ctx))
        (when (and (mg :ok) (truthy? (mg :value)))
          (array/push matched-meta @{:id (r :id) :priority (r :priority) :doc (r :doc)})
          (def ag
            (if (and (not explain?) bid (number? bid))
              (context/with-buffer bid
                (errors/guard (string "auto-rule/" (r :id) "/apply") (r :apply) bid full-ctx))
              (errors/guard (string "auto-rule/" (r :id) "/apply") (r :apply) bid full-ctx)))
          (when (and (ag :ok) (or (table? (ag :value)) (struct? (ag :value))))
            (array/push applied-results [r (ag :value)]))))
      # Merge lowest-priority -> highest-priority (and earlier -> later at equal priority)
      # so higher-priority rules always override lower-priority options cleanly.
      (sort applied-results merge-order-cmp)
      (var final-modes @[])
      (var seen-modes @{})
      (def final-options @{})
      (each [r res] applied-results
        (when (true? (get res :replace-modes false))
          (set final-modes @[])
          (set seen-modes @{}))
        (when-let [ms (get res :modes)]
          (when (indexed? ms)
            (each m ms
              (def mkw (keyword m))
              (if (nil? (get modes/registry mkw))
                (unless explain?
                  (warn-once! (r :id) :mode mkw
                    (string "auto-rule :" (r :id) ": unknown mode :" mkw)))
                (unless (get seen-modes mkw)
                  (put seen-modes mkw true)
                  (array/push final-modes mkw))))))
        (when-let [opts (get res :options)]
          (when (or (table? opts) (struct? opts))
            (eachp [ok ov] opts
              (def okw (keyword ok))
              (if (nil? (get config/options okw))
                (unless explain?
                  (warn-once! (r :id) :option okw
                    (string "auto-rule :" (r :id) ": unknown option :" okw)))
                (put final-options okw ov))))))
      @{:matched matched-meta :modes final-modes :options final-options})))

(defn auto-rule/explain
  "Evaluate all matching rules for BID/CTX in explain mode without mutating buffer state.
   Returns `@{:matched @[{:id :priority :doc} ...] :modes @[...] :options @{...}}`."
  [bid &opt ctx]
  (evaluate-rules bid ctx true))

(defn auto-rule/run
  "Evaluate and apply matching rules to buffer BID idempotently.
   Modes are enabled in returned order; options are applied buffer-locally via `set-opt-local`."
  [bid &opt ctx]
  (def res (evaluate-rules bid ctx false))
  (when (and bid (number? bid))
    (context/with-buffer bid
      (each mkw (res :modes)
        (mode/enable bid mkw))
      (each okw (sort (keys (res :options)) |(< (string $0) (string $1)))
        (set-opt-local okw (get (res :options) okw) {:buffer bid}))))
  res)

# Priority 20 runs right after the visual/caret registration hook (priority 15).
(hook/add :on-doc-open :auto-mode-doc-open
  (fn [buf-id path]
    (def info (try (doc/state/info buf-id) ([_ _] nil)))
    (unless (and info (true? (get info :needs-password false)))
      (auto-rule/run buf-id (auto-rule/context buf-id path))))
  {:priority 20})

# Built-in document activation rules (priority -100 so user rules at default 0 always win).
# Only :pdf-mode, :epub-mode, and :comic-mode are managed here; image_viewer owns image modes.
(auto-rule/define :builtin/pdf
  {:doc "Built-in PDF document activation: enables :pdf-mode."
   :priority -100
   :match (fn [ctx]
            (and (= (ctx :kind) :pdf)
                 (not (true? (get ctx :reflowable false)))))
   :apply (fn [_bid _ctx]
            {:modes @[:pdf-mode]})})

(auto-rule/define :builtin/epub
  {:doc "Built-in EPUB/reflowable document activation: enables :epub-mode and calls config/apply-epub-layout on the buffer (layout side effect skipped during auto-rule/explain)."
   :priority -100
   :match (fn [ctx]
            (or (= (ctx :kind) :epub)
                (true? (get ctx :reflowable false))))
   :apply (fn [bid ctx]
            (when (and bid (number? bid) (not (get ctx :explain? false)))
              (context/with-buffer bid
                (config/apply-epub-layout bid)))
            {:modes @[:epub-mode]})})

(auto-rule/define :builtin/comic
  {:doc "Built-in comic archive activation: enables :comic-mode."
   :priority -100
   :match (fn [ctx]
            (= (ctx :kind) :comic))
   :apply (fn [_bid _ctx]
            {:modes @[:comic-mode]})})
