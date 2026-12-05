# runtime/core/features.janet — Config load path resolution and feature registry.
# Ownership: global daemon service (features/registry, load order, duplicate paths, loading stack).
# Public API: config/load-path, config/ensure-load-path-dirs,
#             feature/provide, feature/require, feature/loaded?, feature/list, feature/path,
#             after-load, with-eval-after-load, after-load/run, after-load/clear-file,
#             features/set-env, features/set-file-loader-fn.

(import core/context :prefix "")
(import core/scope :prefix "")
(import core/effect :prefix "")
(import core/errors :prefix "")
(import core/util :prefix "")

(def features/registry @{})         # keyword -> @{:name :path :builtin? :order}
(def features/load-order @[])       # ordered list of loaded feature keywords
(def features/loading-stack @[])    # active require chain for circularity detection
(def features/file-stack @[])       # active loading file path stack (survives dofile child fibers)
(def features/duplicate-paths @{})  # keyword -> @[distinct non-nil paths seen]
(def features/after-load-hooks @{}) # keyword -> @[pending after-load entries]

(var features/eval-env nil)
(var features/file-loader-fn nil)
(var features/after-load-run-fn nil)
(var features/seq 0)
(var features/after-load-seq 0)

(defn features/current-file
  "Return the currently evaluating policy/feature file path (works across dofile fibers), or nil."
  []
  (or (when (not (empty? features/file-stack)) (last features/file-stack))
      (dyn :verso/loading-file)))

(defn features/push-file!
  "Push PATH onto the active loading-file stack."
  [path]
  (array/push features/file-stack path))

(defn features/pop-file!
  "Pop the top entry from the active loading-file stack."
  []
  (unless (empty? features/file-stack)
    (array/pop features/file-stack)))

(defn features/set-env
  "Register the Janet environment table used when evaluating required feature files."
  [env]
  (set features/eval-env env))

(defn features/set-file-loader-fn
  "Register transactional file loader `(fn [path] ...)` used by `feature/require`."
  [f]
  (set features/file-loader-fn f))

(defn- normalize-dir [raw]
  (let [exp (util/expand-home raw)]
    (when (not (empty? exp))
      (var s exp)
      # Collapse repeated slashes cleanly without regexp.
      (while (string/find "//" s)
        (set s (string/replace-all "//" "/" s)))
      (when (and (> (length s) 1) (string/has-suffix? "/" s))
        (set s (string/slice s 0 (- (length s) 1))))
      s)))

(defn- config-home-dir []
  (let [x (os/getenv "XDG_CONFIG_HOME")]
    (if (and x (not (empty? (string/trim x))))
      (string/trim x)
      "~/.config")))

(defn config/load-path
  "Return the ordered, deduplicated list of directories searched by `feature/require`.
   Includes ~/.config/verso/lisp (under XDG_CONFIG_HOME), plugins/, then $VERSO_LOAD_PATH entries.
   Pure and side-effect free: does not create missing directories."
  []
  (def base (config-home-dir))
  (def raw-entries @[ (string base "/verso/lisp")
                      (string base "/verso/plugins") ])
  (when-let [env-lp (os/getenv "VERSO_LOAD_PATH")]
    (each part (string/split ":" env-lp)
      (unless (empty? (string/trim part))
        (array/push raw-entries part))))
  (def out @[])
  (def seen @{})
  (each entry raw-entries
    (when-let [norm (normalize-dir entry)]
      (unless (get seen norm)
        (put seen norm true)
        (array/push out norm))))
  out)

(defn config/ensure-load-path-dirs
  "Ensure the default user lisp/ directory exists under XDG_CONFIG_HOME (first-run setup)."
  []
  (let [lisp-dir (normalize-dir (string (config-home-dir) "/verso/lisp"))]
    (when lisp-dir
      (util/mkdir-p lisp-dir))
    lisp-dir))

(defn- normalize-feature-name [name]
  (unless (or (keyword? name) (string? name) (symbol? name))
    (errors/raise :features "Feature name must be a keyword, string, or symbol" {:feature name}))
  (let [raw (string/trim (string name))
        trimmed (if (string/has-prefix? ":" raw) (string/slice raw 1) raw)]
    (when (empty? trimmed)
      (errors/raise :features "Feature name must not be empty" {:feature name}))
    (keyword trimmed)))

(defn- record-duplicate-path! [kw prev-path new-path]
  (when (and (string? prev-path) (string? new-path) (not= prev-path new-path))
    (let [lst (or (get features/duplicate-paths kw) @[prev-path])]
      (unless (find |(= $ new-path) lst)
        (array/push lst new-path))
      (put features/duplicate-paths kw lst))))

(defn feature/provide
  "Mark feature NAME as loaded (recording optional PATH) and run any queued `after-load` handlers."
  [name &opt path]
  (def kw (normalize-feature-name name))
  (def prev (get features/registry kw))
  (def old-path (when prev (prev :path)))
  (def eff-path (or path (features/current-file) old-path))
  (record-duplicate-path! kw old-path eff-path)
  (unless prev
    (array/push features/load-order kw))
  (put features/registry kw
       @{:name kw
         :path eff-path
         :builtin? (= eff-path :builtin)
         :order (if prev (prev :order) (++ features/seq))})
  (when features/after-load-run-fn
    (features/after-load-run-fn kw))
  kw)

(defn feature/loaded?
  "Return true when feature NAME has been provided."
  [name]
  (not (nil? (get features/registry (normalize-feature-name name)))))

(defn feature/path
  "Return the file path (or :builtin) recorded for loaded feature NAME, or nil."
  [name]
  (get-in features/registry [(normalize-feature-name name) :path]))

(defn feature/list
  "Return a sorted array of all loaded feature keywords."
  []
  (def out @[;(keys features/registry)])
  (sort out (fn [a b] (< (string a) (string b))))
  out)

(defn- feature-rel-path [kw]
  (def rel (string kw))
  (def parts (string/split "/" rel))
  (when (some |(or (empty? $) (= $ "..") (= $ ".")) parts)
    (errors/raise :features (string "Invalid feature path component in " kw) {:feature kw}))
  rel)

(defn- regular-file? [p]
  (and (string? p)
       (= :file (get (or (os/stat p) {}) :mode))))

(defn feature/require
  "Load feature NAME once from `config/load-path` (resolving `<name>.janet` or `<name>/init.janet`).
   Pass `{:reload true}` to re-evaluate an already-loaded feature."
  [name &opt opts]
  (def kw (normalize-feature-name name))
  (def reload? (cond
                 (or (table? opts) (struct? opts)) (true? (get opts :reload false))
                 (boolean? opts) opts
                 false))
  (when (find |(= $ kw) features/loading-stack)
    (def chain @[;features/loading-stack kw])
    (errors/raise :features
      (string "Circular feature require: " (string/join (map |(string ":" $) chain) " -> "))
      {:feature kw :chain chain}))
  (if (and (not reload?) (feature/loaded? kw))
    kw
    (do
      (def rel (feature-rel-path kw))
      (def tried @[])
      (var found-path nil)
      (each dir (config/load-path)
        (each cand [(string dir "/" rel ".janet")
                    (string dir "/" rel "/init.janet")]
          (array/push tried cand)
          (when (and (nil? found-path) (regular-file? cand))
            (set found-path cand)
            (break)))
        (when found-path (break)))
      (when (and (nil? found-path) reload?)
        (let [old-p (feature/path kw)]
          (when (string? old-p)
            (array/push tried old-p)
            (when (regular-file? old-p)
              (set found-path old-p)))))
      (unless found-path
        (errors/raise :features
          (string "Feature :" kw " not found; tried: " (string/join tried ", "))
          {:feature kw :tried tried}))
      (array/push features/loading-stack kw)
      (features/push-file! found-path)
      (defer (do (features/pop-file!) (array/pop features/loading-stack))
        (with-dyns [:verso/loading-file found-path]
          (if features/file-loader-fn
            (features/file-loader-fn found-path)
            (if features/eval-env
              (dofile found-path :env features/eval-env)
              (dofile found-path)))))
      (feature/provide kw found-path)
      kw)))

# ---------- Deferred configuration hooks (M4-T2) ----------

(defn after-load/clear-file
  "Cancel and remove pending `after-load` entries whose `:owner-file` equals PATH."
  [path]
  (when (string? path)
    (def remove-feats @[])
    (eachp [kw entries] features/after-load-hooks
      (def kept @[])
      (each e entries
        (if (and (not (e :fired)) (= (e :owner-file) path))
          (put e :cancelled true)
          (array/push kept e)))
      (if (empty? kept)
        (array/push remove-feats kw)
        (put features/after-load-hooks kw kept)))
    (each kw remove-feats
      (put features/after-load-hooks kw nil)))
  nil)

(defn after-load/run
  "Execute and clear all pending `after-load` entries queued for FEATURE."
  [feature]
  (def kw (normalize-feature-name feature))
  (when-let [entries (get features/after-load-hooks kw)]
    (put features/after-load-hooks kw nil)
    (each e entries
      (when (and (not (e :cancelled))
                 (not (e :fired))
                 (scope/alive? (e :scope)))
        (put e :fired true)
        (with-context (e :context)
          (errors/guard {:phase :after-load :feature kw :id (e :id)} (e :fn))))))
  nil)

(set features/after-load-run-fn after-load/run)

(defn after-load
  "Run F when FEATURE is loaded (on the next main-loop turn if already loaded).
   Optional OPTS accepts `:scope` (defaults to `(scope/current)`)."
  [feature f &opt opts]
  (unless (or (function? f) (cfunction? f))
    (errors/raise :features "after-load callback must be callable" {:feature feature :fn f}))
  (def kw (normalize-feature-name feature))
  (def sid (or (when (or (table? opts) (struct? opts)) (get opts :scope))
               (scope/current)))
  (when (scope/alive? sid)
    (def snap (context/snapshot))
    (def entry @{:id (++ features/after-load-seq)
                 :feature kw
                 :fn f
                 :scope sid
                 :owner-file (features/current-file)
                 :fired false
                 :cancelled false
                 :context snap})
    (if (feature/loaded? kw)
      (effect/now
        (fn []
          (when (and (not (entry :cancelled))
                     (not (entry :fired))
                     (scope/alive? sid))
            (put entry :fired true)
            (with-context snap
              (errors/guard {:phase :after-load :feature kw :id (entry :id)} f))))
        sid)
      (do
        (def list (or (get features/after-load-hooks kw) @[]))
        (array/push list entry)
        (put features/after-load-hooks kw list)
        (when (not= sid :global)
          (scope/on-close sid
            (fn [_]
              (put entry :cancelled true)
              (when-let [cur (get features/after-load-hooks kw)]
                (def kept (filter |(not= $ entry) cur))
                (if (empty? kept)
                  (put features/after-load-hooks kw nil)
                  (put features/after-load-hooks kw kept))))))))
    entry))

(defmacro with-eval-after-load
  "Evaluate BODY once FEATURE is loaded (on the next main-loop turn if already loaded)."
  [feature & body]
  ~(after-load ,feature (fn [] ,;body)))
