# runtime/commands.janet — defcmd Macro, Command Registry & Key Hints

(def commands/registry @{})
# Derived projection of the authoritative registry `:hint` values. Kept as a
# live table for readers (e.g. modes.janet) that still call
# `(get commands/key-hints name)`; `commands/register` and
# `commands/set-key-hint` keep it in sync. Do not treat it as a source of truth.
(def commands/key-hints @{})
(var commands/open-path nil)
(var commands/file-browser nil)
(var commands/search-status-fn nil)

(defn commands/register
  "Register a command. `opts` is optional and may carry `:module`, `:version`,
  `:flags` (a set/array of keywords) and `:hint`. All metadata is stored on the
  registry entry, which is the single source of truth for command metadata."
  [name desc func &opt opts]
  (def k (string name))
  (def meta (or opts @{}))
  # Normalize hint to "" so every entry really carries a :hint field (nil-valued
  # pairs are dropped by Janet table literals). commands/list already treated a
  # missing hint as "".
  (def hint (or (get meta :hint) ""))
  (put commands/registry k @{:name k
                            :desc (or desc "")
                            :fn func
                            :module (get meta :module)
                            :version (get meta :version)
                            :flags (or (get meta :flags) {})
                            :hint hint})
  (put commands/key-hints k hint)
  k)

(defmacro defcmd "Define a global interactive command registered for M-x and keybindings."
  [name desc args & body] (def name-str (string name)) ~(upscope (defn ,name ,args ,;body)
     (commands/register ,name-str ,desc ,name)))

(defmacro defcmd-meta
  "Like `defcmd`, but also registers metadata for the command:
  `(defcmd-meta name desc args {:module \"m\" :version \"1\" :flags {:safe true} :hint \"k\"} & body)`.
  `defcmd` is intentionally unchanged so its existing call sites stay valid."
  [name desc args opts & body]
  (def name-str (string name))
  ~(upscope (defn ,name ,args ,;body)
     (commands/register ,name-str ,desc ,name ,opts)))

(defn commands/has-flag?
  "Query a registered command's `:flags` metadata. Accepts set/table flags,
  array/tuple flags, and the default empty set."
  [name flag]
  (def flags (get (get commands/registry (string name)) :flags))
  (cond
    (or (table? flags) (struct? flags)) (if (get flags flag) true false)
    (or (array? flags) (tuple? flags)) (if (find |(= $ flag) flags) true false)
    true false))

(defn commands/set-key-hint [cmd-name key-str]
  (def k (string cmd-name))
  # The registry entry is authoritative; update it first, then refresh the
  # compatible derived view for callers still reading commands/key-hints.
  (def hint (or key-str ""))
  (when-let [entry (get commands/registry k)] (put entry :hint hint))
  (put commands/key-hints k hint))

(defn commands/run [name & args] (def k (string name)) (if-let [entry (get commands/registry k)]
    ((entry :fn) ;args) (ui/notification/send :warn (string "Unknown command: " k))))

(defn commands/list [&opt filter-prefix] (def out @[]) (eachp [_ entry] commands/registry
    (def nm (entry :name)) (when (or (nil? filter-prefix) (string/has-prefix? filter-prefix nm))
      (def hint (or (get entry :hint) "")) (def desc (or (entry :desc) ""))
      (def raw-meta (if (empty? hint) desc (string "[" hint "] " desc)))
      (def meta (if (> (length raw-meta) 44) (string (string/slice raw-meta 0 41) "...") raw-meta))
      (array/push out {:id nm :title nm :sub desc :hint hint :meta meta :flags (get entry :flags)})))
  (sort out (fn [a b] (< (a :title) (b :title)))) out)
