# runtime/modes.janet — Composable Modes, Keymaps, Count Prefixes, which-key & Help

(import hooks :prefix "")
(import commands :prefix "")

(def modes/registry @{})
(def modes/buffer-modes @{})
(def modes/global-map @{})
(def modes/overlay-map @{})

# Per-dispatch transient state
(var key-count-str "")
(var pending-prefix-keys @[])
(var which-key-timer nil)
(var modes/which-key-delay-ms 280)
(var describe-key-active false)
(var describe-prefix-keys @[])
(def modes/pre-key-hooks @[])
(var modes/key-interceptor nil)

(defn modes/register [name spec]
  (put modes/registry name
       {:name name
        :keymap (or (spec :keymap) @{})
        :on-enable (spec :on-enable)
        :on-disable (spec :on-disable)
        :modeline (or (spec :modeline) (string name))}))

(defmacro defmode
  "Define a Nyxt-style composable mode with :keymap, :on-enable, :on-disable, :modeline."
  [name spec]
  ~(modes/register ,name ,spec))

(defn mode/list [buf-id]
  (or (get modes/buffer-modes buf-id) @[]))

(defn mode/active? [buf-id mode-kw]
  (not (nil? (find |(= $ mode-kw) (mode/list buf-id)))))

(defn mode/enable
  "Enable `mode-kw` on `buf-id`, prepending it so the newest mode takes precedence."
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
    (when (table? nxt)
      (set cur nxt)))
  (put cur (last keys) action))

(defn bind-global [key-spec action]
  (if (or (tuple? key-spec) (array? key-spec))
    (do
      (insert-nested-key modes/global-map key-spec action)
      (when (or (string? action) (symbol? action) (keyword? action))
        (commands/set-key-hint action (string/join key-spec " "))))
    (do
      (put modes/global-map key-spec action)
      (when (or (string? action) (symbol? action) (keyword? action))
        (commands/set-key-hint action key-spec)))))

(defn bind-overlay [key-str action]
  (put modes/overlay-map key-str action))

(defn bind-prefix-label [kmap path prefix-lbl]
  (var cur kmap)
  (each k path
    (def nxt (get cur k))
    (unless (table? nxt)
      (def sub @{})
      (put cur k sub)
      (set cur sub))
    (when (table? nxt)
      (set cur nxt)))
  (put cur :_label prefix-lbl))

(defn modes/start-describe-key []
  (set describe-key-active true)
  (array/clear describe-prefix-keys)
  (ui/notify :info "Describe key: press any key sequence..." {:timeout-ms 4000}))

(defn- cancel-which-key []
  (when which-key-timer
    (sys/timer-cancel which-key-timer)
    (set which-key-timer nil))
  (when (overlay/is-open)
    (overlay/close)))

(defn- reset-key-state []
  (set key-count-str "")
  (array/clear pending-prefix-keys)
  (cancel-which-key))

(defn- lookup-in-map [kmap path]
  (prompt :done
    (when (nil? kmap) (return :done nil))
    (var cur kmap)
    (each k path
      (if (or (table? cur) (struct? cur))
        (set cur (or (get cur k) (get cur :any)))
        (return :done nil)))
    cur))

(defn- resolve-binding-with-source [frame-id path]
  (prompt :resolved
    (def pid (frame/active-pane frame-id))
    (def bid (when pid (pane/get-buf pid)))
    (when-let [m (lookup-in-map modes/overlay-map path)]
      (return :resolved {:action m :source "overlay"}))
    (when bid
      (each mode-kw (mode/list bid)
        (when-let [spec (get modes/registry mode-kw)
                   m (lookup-in-map (spec :keymap) path)]
          (return :resolved {:action m :source (string mode-kw)})))
      (when-let [bmap (buf/get-keymap bid)
                 m (lookup-in-map bmap path)]
        (return :resolved {:action m :source "buffer"})))
    (when-let [m (lookup-in-map modes/global-map path)]
      (return :resolved {:action m :source "global"}))
    nil))

(defn- resolve-binding [frame-id path]
  (when-let [res (resolve-binding-with-source frame-id path)]
    (res :action)))

(var modes/*explicit-count* nil)

(def modes/short-labels
  @{"mx" "commands"
    "completion/open-unified-switcher" "switch"
    "completion/open-all-buffers" "all buffers"
    "completion/open-search" "search"
    "file/open-portal" "open"
    "file/open-browser" "browse"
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
    "pane/balance" "balance"
    "pane/resize-wider" "wider"
    "pane/resize-narrower" "narrower"
    "pane/resize-taller" "taller"
    "pane/resize-shorter" "shorter"
    "pane/undo" "undo"
    "pane/redo" "redo"
    "frame/new-window" "new frame"
    "ui/toggle-toc" "toc"
    "completion/open-toc-jump" "toc jump"
    "doc/recolor-dark" "dark"
    "doc/recolor-sepia" "sepia"
    "theme/toggle" "flip theme"
    "theme/select" "theme"
    "ui/toggle-progress" "progress"
    "dialogue/toggle" "dialogue"
    "magnifier/toggle" "magnifier"
    "discord/toggle" "discord"
    "ui/toggle-zen" "zen"
    "ui/toggle-repl-drawer" "repl"
    "repl/toggle-window" "repl window"
    "repl/toggle-mode" "repl mode"
    "eval/expression" "eval"
    "completion/open-bookmarks" "bookmarks"
    "bookmark/add" "add mark"
    "completion/open-yanks" "yanks"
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

(defn- show-which-key [frame-id prefix-path]
  (def pid (frame/active-pane frame-id))
  (def bid (when pid (pane/get-buf pid)))
  (def items @[])
  (def seen @{})
  (defn collect-from [kmap]
    (when-let [sub (lookup-in-map kmap prefix-path)]
      (when (or (table? sub) (struct? sub))
        (eachp [k v] sub
          (when (and (string? k) (not (get seen k)))
            (put seen k true)
            (array/push items {:id k
                               :hint k
                               :group (or (table? v) (struct? v))
                               :title (modes/short-label v)}))))))
  (collect-from modes/overlay-map)
  (when bid
    (each mode-kw (mode/list bid)
      (when-let [spec (get modes/registry mode-kw)]
        (collect-from (spec :keymap))))
    (collect-from (buf/get-keymap bid)))
  (collect-from modes/global-map)
  (sort items (fn [a b] (< (a :hint) (b :hint))))
  (when (> (length items) 0)
    (overlay/open {:mode :which-key
                   :preset :compact
                   :prompt (string/join prefix-path " ")
                   :items items})))

(defn modes/collect-bindings [&opt frame-id]
  (def fid (or frame-id (frame/current)))
  (def pid (when fid (frame/active-pane fid)))
  (def bid (when pid (pane/get-buf pid)))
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
                               :marginalia (string "[" src "] " (describe-action v))})))))))
  (when bid
    (each mode-kw (mode/list bid)
      (when-let [spec (get modes/registry mode-kw)]
        (walk (spec :keymap) "" (string mode-kw))))
    (walk (buf/get-keymap bid) "" "buffer"))
  (walk modes/global-map "" "global")
  (sort out (fn [a b] (< (a :title) (b :title))))
  out)

(defn- is-digit-key? [k]
  (and (= (length k) 1)
       (>= (k 0) (chr "0"))
       (<= (k 0) (chr "9"))))

(defn dispatch-key
  "Main synchronous key dispatch called from GTK 4 CAPTURE controller."
  [frame-id key-str]
  (each f modes/pre-key-hooks
    (try (f frame-id key-str) ([_ _] nil)))
  (cond
    # One-shot Help Describe Key inspection
    describe-key-active
    (if (or (= key-str "ESC") (= key-str "C-g"))
      (do
        (set describe-key-active false)
        (array/clear describe-prefix-keys)
        (ui/notify :info "Describe key cancelled" {:timeout-ms 1200})
        true)
      (let [path @[;describe-prefix-keys key-str]
            res (resolve-binding-with-source frame-id path)]
        (cond
          (nil? res)
          (do
            (set describe-key-active false)
            (array/clear describe-prefix-keys)
            (ui/notify :info (string "Key `" (string/join path " ") "` is unbound") {:timeout-ms 3500})
            true)

          (or (table? (res :action)) (struct? (res :action)))
          (do
            (set describe-prefix-keys path)
            (ui/notify :info (string "Key prefix: " (string/join path " ") " ...") {:timeout-ms 2500})
            true)

          true
          (do
            (set describe-key-active false)
            (array/clear describe-prefix-keys)
            (ui/notify :info (string "Key `" (string/join path " ") "` [" (res :source) "]: "
                                     (describe-action (res :action)))
                       {:timeout-ms 4500})
            true))))

    # Active buffer-local key interceptor (e.g. inline search / filter bar)
    (and modes/key-interceptor (modes/key-interceptor frame-id key-str))
    true

    # Cancel pending prefix/count on ESC or C-g
    (and (or (> (length pending-prefix-keys) 0) (> (length key-count-str) 0))
         (or (= key-str "ESC") (= key-str "C-g")))
    (do (reset-key-state) true)

    # Numeric count prefix accumulation (when not inside a prefix map)
    (and (= (length pending-prefix-keys) 0)
         (is-digit-key? key-str)
         (or (> (length key-count-str) 0) (not= key-str "0")))
    (do (set key-count-str (string key-count-str key-str)) true)

    true
    (let [path @[;pending-prefix-keys key-str]
          resolved (resolve-binding frame-id path)]
      (cond
        (nil? resolved)
        (do
          (when (> (length pending-prefix-keys) 0)
            (ui/notify :info (string "Unbound: " (string/join path " ")) {:timeout-ms 1500}))
          (reset-key-state)
          false)

        (or (table? resolved) (struct? resolved))
        (do
          (cancel-which-key)
          (set pending-prefix-keys path)
          (def snap-path @[;path])
          (set which-key-timer
               (sys/timer (max 50 modes/which-key-delay-ms)
                          (fn []
                            (set which-key-timer nil)
                            (show-which-key frame-id snap-path))))
          true)

        true
        (let [has-count? (> (length key-count-str) 0)
              cnt (if has-count? (scan-number key-count-str) 1)]
          (reset-key-state)
          (set modes/*explicit-count* (if has-count? cnt nil))
          (defer (set modes/*explicit-count* nil)
            (cond
              (function? resolved) (resolved cnt key-str)
              (or (string? resolved) (symbol? resolved) (keyword? resolved))
              (let [cname (string resolved)
                    entry (get commands/registry cname)]
                (when entry
                  (def f (entry :fn))
                  (for _ 0 (min (or cnt 1) 100)
                    (f))))
              true nil))
          true)))))
