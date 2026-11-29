# runtime/open.janet — the one policy entry point for opening paths.
#
# Native cfuns (doc/lifecycle/open, portal/file/open, list/*, ...) remain the
# primitives. Every "open a file / directory / image / library" decision goes
# through `open/resolve`, so commands and pickers share one dispatch policy.

(import util :prefix "")

(def open/handlers @{})

# Inference order for path-based resolution. A predicate may overlap with a
# broader one (e.g. a directory named "photos.jpg" matches both :directory and
# :image), so the more specific check must be authoritative rather than relying
# on table iteration order. Explicit `:kind` always bypasses inference.
(def open/kind-priority
  {:directory 10 :image 20 :document 30 :library 40})

(defn- open/priority [kind]
  (or (get open/kind-priority kind) 100))

(defn- open/sorted-kinds []
  (sort (keys open/handlers)
        (fn [a b]
          (if (= (open/priority a) (open/priority b))
            (< (string a) (string b))
            (< (open/priority a) (open/priority b))))))

(defn open/register
  "Register HANDLER for KIND. PREDICATE, when given, lets `open/resolve` infer
   the kind from a path; kinds without one are reached via an explicit `:kind`.
   PRIORITY optionally overrides the kind's default inference order (lower first)."
  [kind handler &opt predicate priority]
  (def k (keyword kind))
  (put open/handlers k {:handler handler
                        :predicate predicate
                        :priority (or priority (open/priority k))}))

(defn open/resolve
  "Single entry point for opening PATH. OPTS may carry `:kind` to force a
   handler (`:document`, `:directory`, `:image`, `:library`) and any
   handler-specific keys such as `:target-pid`."
  [path &opt opts]
  (def o (or opts {}))
  (def raw (if (string? path) (string/trim path) path))
  (def p (if (string? raw) (util/expand-home raw) raw))
  (def kind
    (if (o :kind)
      (keyword (o :kind))
      (prompt :found
        (each k (open/sorted-kinds)
          (when-let [pred (get (get open/handlers k) :predicate)]
            (when (pred p) (return :found k))))
        :document)))
  (if-let [entry (get open/handlers kind)]
    ((entry :handler) p o)
    (do
      (when (and (string? p) (not (empty? p)))
        (ui/notification/send :warn (string "No open handler for: " p) {:timeout-ms 1500}))
      nil)))
