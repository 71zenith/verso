# runtime/commands.janet — defcmd Macro, Command Registry & Key Hints

(def commands/registry @{})
(def commands/key-hints @{})
(var commands/open-path nil)
(var commands/file-browser nil)
(var commands/search-status-fn nil)

(defn commands/register [name desc func]
  (def k (string name))
  (put commands/registry k {:name k :desc (or desc "") :fn func})
  k)

(defmacro defcmd
  "Define a global interactive command registered for M-x and keybindings."
  [name desc args & body]
  (def name-str (string name))
  ~(upscope
     (defn ,name ,args ,;body)
     (commands/register ,name-str ,desc ,name)))

(defn commands/set-key-hint [cmd-name key-str]
  (put commands/key-hints (string cmd-name) key-str))

(defn commands/run [name & args]
  (def k (string name))
  (if-let [entry (get commands/registry k)]
    ((entry :fn) ;args)
    (ui/notification/send :warn (string "Unknown command: " k))))

(defn commands/list [&opt filter-prefix]
  (def out @[])
  (eachp [_ entry] commands/registry
    (def nm (entry :name))
    (when (or (nil? filter-prefix) (string/has-prefix? filter-prefix nm))
      (def hint (or (get commands/key-hints nm) ""))
      (def desc (or (entry :desc) ""))
      (def raw-meta (if (empty? hint)
                      desc
                      (string "[" hint "] " desc)))
      (def meta (if (> (length raw-meta) 44)
                  (string (string/slice raw-meta 0 41) "...")
                  raw-meta))
      (array/push out {:id nm
                       :title nm
                       :sub desc
                       :hint hint
                       :meta meta})))
  (sort out (fn [a b] (< (a :title) (b :title))))
  out)
