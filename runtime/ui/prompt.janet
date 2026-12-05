# runtime/ui/prompt.janet — Reusable Continuation-Passing Prompt Service.
# Ownership: active/queued requests registered on caller scope (or :global); closed cleanly on scope teardown.
# Public API: prompt/read, prompt/read-string, prompt/read-number, prompt/read-choice,
#             prompt/read-file, prompt/read-key, prompt/y-or-n-p, prompt/yes-or-no-p,
#             prompt/close, prompt/active?, prompt/current, prompt/queue,
#             prompt/key-capture-active?, prompt/handle-key, prompt/history-move.

(import core/context :prefix "")
(import core/scope :prefix "")
(import core/effect :prefix "")
(import core/errors :prefix "")
(import core/history :prefix "")
(import core/util :prefix "")

(var prompt/active-req nil)
(def prompt/queue-list @[])
(var prompt/seq 0)
(var prompt/dispatching false)
(var prompt/closing-all false)

(defn prompt/active?
  "Return true when a prompt session is currently waiting for user input."
  []
  (not (nil? prompt/active-req)))

(defn prompt/current
  "Return a shallow descriptor of the active prompt request, or nil."
  []
  (when-let [r prompt/active-req]
    @{:id (r :id)
      :type (get-in r [:spec :type] :string)
      :prompt (get-in r [:spec :prompt] "")
      :scope (r :scope)
      :reprompt-err (r :reprompt-err)}))

(defn prompt/queue
  "Return shallow descriptors of currently queued prompt requests in FIFO order."
  []
  (map (fn [r]
         @{:id (r :id)
           :type (get-in r [:spec :type] :string)
           :prompt (get-in r [:spec :prompt] "")
           :scope (r :scope)})
       prompt/queue-list))

(defn prompt/key-capture-active?
  "Return true when the active prompt is capturing a single key sequence (`:type :key`)."
  []
  (and prompt/active-req (= (get-in prompt/active-req [:spec :type]) :key)))

(defn- resolve-prompt-scope [spec snap]
  (or (get spec :scope)
      (when-let [b (get snap :buf)]
        (when (util/buf-alive? b)
          (scope/ensure :buffer b :global)))
      :global))

(defn- eval-default [d]
  (if (or (function? d) (cfunction? d)) (d) d))

(defn- choice-items [spec]
  (def raw-fn (get spec :choices))
  (def list (if (or (function? raw-fn) (cfunction? raw-fn)) (raw-fn) (or raw-fn @[])))
  (def out @[])
  (for i 0 (length list)
    (def c (list i))
    (if (or (table? c) (struct? c))
      (let [lbl (string (or (get c :label) (get c :title) (get c :value) ""))
            sub (string (or (get c :sub) ""))
            hint (string (or (get c :hint) ""))
            val (if (has-key? c :value) (get c :value) (get c :id lbl))]
        (array/push out @{:id (string i)
                          :title lbl
                          :sub sub
                          :hint hint
                          :prompt-has-value true
                          :prompt-value val}))
      (let [s (string c)]
        (array/push out @{:id (string i)
                          :title s
                          :prompt-has-value true
                          :prompt-value c}))))
  out)

(defn- match-choice [choices raw]
  (cond
    (and (or (table? raw) (struct? raw)) (has-key? raw :prompt-has-value))
    {:ok true :value (get raw :prompt-value) :raw-str (string (or (get raw :title) (get raw :prompt-value) ""))}
    true
    (let [s (string/trim (string (if (or (table? raw) (struct? raw)) (get raw :title "") (or raw ""))))]
      (if-let [hit (find (fn [it]
                           (or (= (get it :title) s)
                               (= (string (get it :prompt-value)) s)
                               (= (string/ascii-lower (get it :title)) (string/ascii-lower s))))
                         choices)]
        {:ok true :value (get hit :prompt-value) :raw-str (get hit :title)}
        {:ok false :error (string "Invalid choice: " s)}))))

(defn- finite-number? [n]
  (and (number? n) (= n n) (not= n math/inf) (not= n (- math/inf))))

(defn- parse-and-validate [spec raw &opt choices]
  (def ptype (or (get spec :type) :string))
  (def raw-str
    (cond
      (and (or (table? raw) (struct? raw)) (has-key? raw :title)) (string (get raw :title))
      (nil? raw) ""
      (string raw)))
  (def trimmed (string/trim raw-str))
  (def has-default? (has-key? spec :default))
  (def parsed
    (case ptype
      :string
      (if (and (empty? raw-str) has-default?)
        (let [d (eval-default (get spec :default))]
          {:ok true :value d :raw-str (if (nil? d) "" (string d))})
        {:ok true :value raw-str :raw-str raw-str})
      :int
      (if (and (empty? trimmed) has-default?)
        (let [d (eval-default (get spec :default))]
          (if (and (finite-number? d) (= d (math/floor d)))
            {:ok true :value d :raw-str (string d)}
            {:ok false :error "Default value is not an integer"}))
        (let [n (try (scan-number trimmed) ([_ _] nil))]
          (if (and (finite-number? n) (= n (math/floor n)))
            {:ok true :value (math/floor n) :raw-str trimmed}
            {:ok false :error (string "Expected integer, got: " trimmed)})))
      :number
      (if (and (empty? trimmed) has-default?)
        (let [d (eval-default (get spec :default))]
          (if (finite-number? d)
            {:ok true :value d :raw-str (string d)}
            {:ok false :error "Default value is not a number"}))
        (let [n (try (scan-number trimmed) ([_ _] nil))]
          (if (finite-number? n)
            {:ok true :value n :raw-str trimmed}
            {:ok false :error (string "Expected number, got: " trimmed)})))
      :file
      (if (and (empty? trimmed) has-default?)
        (let [d (util/expand-home (string (eval-default (get spec :default))))]
          (if (empty? d)
            {:ok false :error "Expected a file path"}
            {:ok true :value d :raw-str d}))
        (let [exp (util/expand-home trimmed)]
          (if (empty? exp)
            {:ok false :error "Expected a file path"}
            {:ok true :value exp :raw-str exp})))
      :choice
      (if (and (string? raw) (empty? trimmed) has-default?)
        (let [d (eval-default (get spec :default))]
          {:ok true :value d :raw-str (string (or d ""))})
        (match-choice (or choices @[]) raw))
      :boolean
      (let [lo (string/ascii-lower trimmed)]
        (if (and (empty? lo) has-default?)
          (let [d (eval-default (get spec :default))]
            {:ok true :value (not (or (nil? d) (false? d))) :raw-str (if d "yes" "no")})
          (if (true? (get spec :strict-yes-no))
            (cond
              (= lo "yes") {:ok true :value true :raw-str "yes"}
              (= lo "no") {:ok true :value false :raw-str "no"}
              {:ok false :error "Please answer yes or no"})
            (cond
              (or (= lo "y") (= lo "yes") (= lo "true")) {:ok true :value true :raw-str lo}
              (or (= lo "n") (= lo "no") (= lo "false")) {:ok true :value false :raw-str lo}
              {:ok false :error "Please answer y/yes or n/no"}))))
      :key
      (if (empty? raw-str)
        {:ok false :error "Press any key"}
        {:ok true :value raw-str :raw-str raw-str})
      {:ok true :value raw-str :raw-str raw-str}))
  (if (not (parsed :ok))
    parsed
    (if-let [vfn (get spec :validate)]
      (let [vres (try (vfn (parsed :value)) ([err _fib] (string err)))]
        (cond
          (true? vres) parsed
          (string? vres) {:ok false :error vres}
          {:ok false :error "Invalid input"}))
      parsed)))

(var start-prompt! nil)

(defn- pump-queue! []
  (when (and (not prompt/closing-all)
             (not prompt/dispatching)
             (nil? prompt/active-req)
             (not (empty? prompt/queue-list)))
    (def nxt (prompt/queue-list 0))
    (array/remove prompt/queue-list 0)
    (if (scope/alive? (nxt :scope))
      (start-prompt! nxt)
      (do
        (put nxt :done true)
        (with-context (nxt :context)
          (errors/guard {:phase :prompt :prompt (nxt :id)} (nxt :k) nil))
        (pump-queue!)))))

(defn- deliver-result! [req value]
  (set prompt/dispatching true)
  (defer (do (set prompt/dispatching false) (pump-queue!))
    (with-context (req :context)
      (errors/guard {:phase :prompt :prompt (req :id)} (req :k) value))))

(defn- cancel-req! [req &opt from-close-all]
  (unless (req :done)
    (put req :done true)
    (scope/unregister (req :scope) (req :scope-handle))
    (when (= prompt/active-req req)
      (set prompt/active-req nil)
      (try (when (overlay/state/open?) (overlay/session/close)) ([_ _] nil)))
    (for i 0 (length prompt/queue-list)
      (when (= ((prompt/queue-list i) :id) (req :id))
        (array/remove prompt/queue-list i)
        (break)))
    (set prompt/dispatching true)
    (defer (do (set prompt/dispatching false)
               (unless from-close-all (pump-queue!)))
      (with-context (req :context)
        (errors/guard {:phase :prompt-cancel :prompt (req :id)} (req :k) nil)))))

(defn prompt/history-move
  "Step DELTA entries through the active prompt's history domain."
  [delta]
  (when-let [r prompt/active-req]
    (def dom (or (get-in r [:spec :history]) :prompt))
    (history/register-domain dom)
    (def items (history/list dom))
    (if (empty? items)
      false
      (do
        (when (= (get (history/cursor dom) :index (length items)) (length items))
          (history/set-draft dom (or (try (overlay/entry/text) ([_ _] "")) "")))
        (if-let [value (if (< delta 0) (history/prev dom) (history/next dom))]
          (overlay/entry/text-set value)
          (when (and (> delta 0)
                     (= (get (history/cursor dom) :index (length items)) (length items)))
            (when-let [draft (history/draft dom)]
              (overlay/entry/text-set draft))))
        true))))

(defn prompt/handle-key
  "Process key CTXs directly when a `:key` prompt is active."
  [ctx]
  (when-let [req prompt/active-req]
    (when (= (get-in req [:spec :type]) :key)
      (def key-str (or (get ctx :key) ""))
      (if (or (= key-str "ESC") (= key-str "C-g"))
        (try (overlay/session/close) ([_ _] (cancel-req! req)))
        (let [spec (req :spec)
              res (parse-and-validate spec key-str)]
          (if (res :ok)
            (do
              (put req :done true)
              (set prompt/active-req nil)
              (scope/unregister (req :scope) (req :scope-handle))
              (try (overlay/session/close) ([_ _] nil))
              (deliver-result! req (res :value)))
            (try (ui/notification/send :warn (res :error) {:timeout-ms 1800}) ([_ _] nil)))))
      true)))

(set start-prompt!
  (fn [req &opt query-override]
    (if (not (scope/alive? (req :scope)))
      (do
        (cancel-req! req)
        nil)
      (do
        (def spec (req :spec))
        (def ptype (or (spec :type) :string))
        (def ptext (string (or (get spec :prompt) "Input")))
        (def dflt (when (has-key? spec :default) (eval-default (get spec :default))))
        (def err-msg (get req :reprompt-err))
        (def placeholder
          (cond
            err-msg (string ptext " (" err-msg ")")
            (not (nil? dflt)) (string ptext " [" dflt "]")
            ptext))
        (def dom (or (get spec :history) :prompt))
        (history/register-domain dom)
        (history/set-cursor dom (length (history/list dom)))
        (def choices (when (= ptype :choice) (choice-items spec)))
        (def items-arg
          (cond
            (= ptype :choice)
            (fn [q]
              (def lq (string/ascii-lower (string/trim (or q ""))))
              (if (empty? lq)
                choices
                (filter (fn [it]
                          (or (string/find lq (string/ascii-lower (it :title)))
                              (string/find lq (string/ascii-lower (it :sub)))))
                        choices)))
            @[]))
        (def init-q
          (cond
            (string? query-override) query-override
            (and (= ptype :file) (not (nil? dflt))) (string dflt)
            ""))
        (set prompt/active-req req)
        (def opened
          (try
            (overlay/session/open
              {:mode :prompt
               :preset (if (= ptype :choice) :default :compact)
               :prompt ptext
               :placeholder placeholder
               :query init-q
               :items items-arg
               :on-select (fn [sel]
                            (unless (req :done)
                              (def res (parse-and-validate spec sel choices))
                              (if (res :ok)
                                (do
                                  (put req :done true)
                                  (put req :reprompt-err nil)
                                  (set prompt/active-req nil)
                                  (scope/unregister (req :scope) (req :scope-handle))
                                  (def rstr (string (or (res :raw-str) "")))
                                  (unless (empty? rstr)
                                    (when dom (history/push dom rstr))
                                    (history/push :prompt rstr))
                                  (deliver-result! req (res :value)))
                                (do
                                  (put req :reprompt-err (res :error))
                                  (try (ui/notification/send :warn (res :error) {:timeout-ms 2200}) ([_ _] nil))
                                  (def prev-txt (if (string? sel) sel (string (get sel :title ""))))
                                  (start-prompt! req prev-txt)))))
               :on-close (fn []
                           (unless (req :done)
                             (cancel-req! req prompt/closing-all)))})
            ([_ _] false)))
        (unless opened
          (cancel-req! req prompt/closing-all))
        (req :id)))))

(defn prompt/read
  "Open a prompt described by SPEC and invoke continuation K with the parsed value or nil on cancel.
   Captures the caller context snapshot and binds lifetime to SPEC :scope (or active buffer scope)."
  [spec k]
  (def sp (merge @{} (or spec {})))
  (def snap (context/snapshot))
  (def sid (resolve-prompt-scope sp snap))
  (def id (++ prompt/seq))
  (def sh [:prompt id])
  (def req @{:id id
             :spec sp
             :k (or k (fn [_] nil))
             :context snap
             :scope sid
             :scope-handle sh
             :done false
             :reprompt-err nil})
  (if (not (scope/alive? sid))
    (do
      (put req :done true)
      (with-context snap
        (errors/guard {:phase :prompt :prompt id} (req :k) nil))
      nil)
    (do
      (scope/register sid :prompt sh (fn [_] (cancel-req! req)))
      (if (or prompt/active-req prompt/dispatching (not (empty? prompt/queue-list)))
        (do
          (array/push prompt/queue-list req)
          id)
        (start-prompt! req)))))

(defn- split-opt-default-k [default-or-k k]
  (if (and (nil? k) (or (function? default-or-k) (cfunction? default-or-k)))
    [false nil default-or-k]
    [(not (nil? default-or-k)) default-or-k (or k (fn [_] nil))]))

(defn prompt/read-string
  "Prompt for a string value."
  [label &opt default-or-k k]
  (def [has-d dflt cont] (split-opt-default-k default-or-k k))
  (def sp @{:prompt label :type :string :history :prompt-string})
  (when has-d (put sp :default dflt))
  (prompt/read sp cont))

(defn prompt/read-number
  "Prompt for a numeric value."
  [label &opt default-or-k k]
  (def [has-d dflt cont] (split-opt-default-k default-or-k k))
  (def sp @{:prompt label :type :number :history :prompt-number})
  (when has-d (put sp :default dflt))
  (prompt/read sp cont))

(defn prompt/read-choice
  "Prompt to select an option from CHOICES (array of `{:value :label}` or values)."
  [label choices &opt default-or-k k]
  (def [has-d dflt cont] (split-opt-default-k default-or-k k))
  (def sp @{:prompt label :type :choice :choices choices :history :prompt-choice})
  (when has-d (put sp :default dflt))
  (prompt/read sp cont))

(defn prompt/read-file
  "Prompt for a file path starting at optional START-DIR."
  [label &opt start-dir-or-k k]
  (def [has-d dflt cont] (split-opt-default-k start-dir-or-k k))
  (def sp @{:prompt label :type :file :history :prompt-file})
  (when has-d (put sp :default dflt))
  (prompt/read sp cont))

(defn prompt/read-key
  "Prompt to capture a single key press."
  [label k]
  (prompt/read @{:prompt label :type :key} k))

(defn prompt/y-or-n-p
  "Prompt for a yes/no boolean accepting y/yes/n/no."
  [label k]
  (prompt/read @{:prompt label :type :boolean :strict-yes-no false :history :prompt-bool} k))

(defn prompt/yes-or-no-p
  "Prompt for a strict yes/no boolean requiring full 'yes' or 'no'."
  [label k]
  (prompt/read @{:prompt label :type :boolean :strict-yes-no true :history :prompt-bool} k))

(defn prompt/close
  "Cancel any active prompt and drain all queued prompts with nil in FIFO order."
  []
  (set prompt/closing-all true)
  (defer (set prompt/closing-all false)
    (when-let [cur prompt/active-req]
      (cancel-req! cur true))
    (while (not (empty? prompt/queue-list))
      (def q (prompt/queue-list 0))
      (array/remove prompt/queue-list 0)
      (cancel-req! q true)))
  true)
