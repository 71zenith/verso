# runtime/core/errors.janet — Structured Policy Error Containment, Handlers & Buffers.
# Ownership: global daemon service (error history ring, category handlers, *Warnings* and *Messages* buffers).
# Public API: errors/guard, errors/raise, errors/handle, errors/report,
#             errors/install-handlers, errors/last, errors/set-log-fn,
#             errors/warn, errors/message, errors/open-warnings,
#             errors/warnings-buffer-id, errors/messages-buffer-id,
#             errors/on-cpp-error, debug-on-error.

(import core/context :prefix "")
(import core/hooks :prefix "")
(import core/vars :prefix "")
(import core/util :prefix "")

(defvar debug-on-error false
  "When true, open the *Warnings* buffer with stack traces whenever a policy error occurs."
  {:type :bool})

(def errors/history @[])
(def errors/max-history 200)
(def errors/handlers @{})
(var errors/log-fn nil)
(var errors/handlers-installed false)
(var errors/in-error-hook false)
(var errors/in-handler false)
(var errors/in-warning-hook false)
(var errors/warnings-buf-id nil)
(var errors/messages-buf-id nil)
(def errors/warnings-log @[])
(def errors/messages-log @[])
(def errors/max-buf-lines 500)

(defn errors/set-log-fn
  "Register the log sink function `(fn [level msg] ...)` used by `errors/report`."
  [f]
  (set errors/log-fn f))

(defn- emit-log [level msg]
  (def sink (or errors/log-fn (dyn :verso/log-fn)))
  (if sink
    (try
      (sink level msg)
      ([err _fib]
       (eprintf "verso [%s]: %s (log sink failed: %v)\n" (string level) (string msg) err)))
    (eprintf "verso [%s]: %s\n" (string level) (string msg))))

(defn- format-stack [fib err]
  (if fib
    (try
      (let [buf @""]
        (with-dyns [:err buf :err-color false]
          (debug/stacktrace fib err ""))
        (string/trim (string buf)))
      ([_ _] ""))
    ""))

(defn- append-text-buffer [buf-id lines-store title line &opt color-hex]
  (array/push lines-store line)
  (when (> (length lines-store) errors/max-buf-lines)
    (array/remove lines-store 0 (- (length lines-store) errors/max-buf-lines)))
  (def col (or color-hex "#e6e6e6"))
  (try
    (when (util/buf-alive? buf-id)
      (text/content/markup-append
        buf-id
        (string "<span foreground=\"" col "\">" (util/pango-escape line) "</span>")))
    ([_ _] nil))
  line)

(defn- ensure-text-buf [cur-id title lines-store &opt color-hex]
  (if (try (util/buf-alive? cur-id) ([_ _] nil))
    cur-id
    (let [bid (try (buf/lifecycle/create :text {:title title :internal true :content ""})
                   ([_ _] nil))]
      (when bid
        (def col (or color-hex "#e6e6e6"))
        (each ln lines-store
          (try
            (text/content/markup-append
              bid
              (string "<span foreground=\"" col "\">" (util/pango-escape ln) "</span>"))
            ([_ _] nil))))
      bid)))

(defn errors/warnings-buffer-id
  "Return (lazily creating) the *Warnings* text buffer id."
  []
  (set errors/warnings-buf-id
       (ensure-text-buf errors/warnings-buf-id "*Warnings*" errors/warnings-log "#ffaf00"))
  errors/warnings-buf-id)

(defn errors/messages-buffer-id
  "Return (lazily creating) the *Messages* text buffer id."
  []
  (set errors/messages-buf-id
       (ensure-text-buf errors/messages-buf-id "*Messages*" errors/messages-log "#e6e6e6"))
  errors/messages-buf-id)

(defn errors/open-warnings
  "Open or display the *Warnings* buffer in the current frame's focused pane."
  []
  (when-let [bid (errors/warnings-buffer-id)]
    (try
      (when-let [fid (frame/window/current)
                 pid (frame/focus/pane fid)]
        (pane/buffer/set pid bid)
        (hook/run :on-buf-switch bid))
      ([_ _] nil))
    bid))

(defn errors/message
  "Append MSG to the *Messages* buffer and return the recorded line."
  [msg]
  (def bid (errors/messages-buffer-id))
  (def line (string (string msg) "\n"))
  (append-text-buffer bid errors/messages-log "*Messages*" line "#cfcfcf")
  line)

(defn errors/warn
  "Log a warning MSG with optional CONTEXT, record it in *Warnings*, and fire `:on-policy-warning`."
  [msg &opt context]
  (def s (string msg))
  (def line (if context (string "[WARN] [" (string context) "] " s "\n") (string "[WARN] " s "\n")))
  (def bid (errors/warnings-buffer-id))
  (append-text-buffer bid errors/warnings-log "*Warnings*" line "#ffaf00")
  (emit-log :warn (if context (string "[" (string context) "] " s) s))
  (unless errors/in-warning-hook
    (set errors/in-warning-hook true)
    (defer (set errors/in-warning-hook false)
      (try (hook/run :on-policy-warning s context) ([_ _] nil))))
  line)

(defn errors/raise
  "Raise a categorized policy error signaling CATEGORY, MESSAGE, and optional DATA."
  [category message &opt data]
  (error @{:verso/error true
           :category (or category :policy)
           :message (string message)
           :data data}))

(defn errors/handle
  "Register (or clear when FN is nil) a handler function `(fn [entry] ...)` for CATEGORY."
  [category f]
  (if (nil? f)
    (put errors/handlers category nil)
    (put errors/handlers category f))
  f)

(defn- run-category-handlers [entry]
  (unless errors/in-handler
    (set errors/in-handler true)
    (defer (set errors/in-handler false)
      (each k [(entry :category) :all]
        (when-let [h (get errors/handlers k)]
          (try
            (h entry)
            ([herr _fib]
             (emit-log :error (string "error handler for " (string k) " failed: " herr)))))))))

(defn errors/report
  "Record ERR with CONTEXT and optional FIB/CATEGORY, log it, append to *Warnings*,
   run category handlers, fire `:on-error`, and open *Warnings* if `debug-on-error` is true."
  [err &opt context fib category]
  (def structured? (and (or (table? err) (struct? err)) (true? (get err :verso/error))))
  (def cat (if structured? (or (get err :category) category :policy) (or category :policy)))
  (def msg (if structured? (string (or (get err :message) err)) (string err)))
  (def data (when structured? (get err :data)))
  (def stack (format-stack fib err))
  (def entry @{:at (os/time)
               :category cat
               :message msg
               :stack stack
               :context context
               :data data})
  (array/push errors/history entry)
  (when (> (length errors/history) errors/max-history)
    (array/remove errors/history 0 (- (length errors/history) errors/max-history)))
  (def formatted (if context (string "[" (string context) "] " msg) msg))
  (emit-log :error (if (= cat :policy) formatted (string formatted " [" (string cat) "]")))
  (def wline (string "[" (string cat) "] " formatted
                     (if (empty? stack) "\n" (string "\n" stack "\n"))))
  (append-text-buffer (errors/warnings-buffer-id) errors/warnings-log "*Warnings*" wline "#ff5f87")
  (run-category-handlers entry)
  (unless errors/in-error-hook
    (set errors/in-error-hook true)
    (defer (set errors/in-error-hook false)
      (try
        (hook/run :on-error entry context)
        ([herr _fib]
         (emit-log :error (string "on-error hook failed: " herr))))
      (when (true? (var/get "debug-on-error"))
        (errors/open-warnings))))
  entry)

(defn errors/on-cpp-error
  "Bridge used by C++ `App::report_policy_error` to record uncaught runtime/VM errors cleanly."
  [err &opt context]
  (try
    (do
      (errors/report err (or context "cpp") nil :runtime)
      true)
    ([_ _] false)))

(defn errors/install-handlers
  "Wire global policy error containment handlers (hook runner + VM error bridge)."
  []
  (hooks/set-error-fn errors/report)
  (set errors/handlers-installed true)
  true)

(defn errors/guard
  "Invoke F with ARGS under error containment. Returns `{:ok bool :value v :error rec}`."
  [context f & args]
  (try
    @{:ok true :value (f ;args) :error nil}
    ([err fib]
     (def rec (errors/report err context fib :policy))
     @{:ok false :value nil :error rec})))

(defn errors/last
  "Return the most recent N (default 20) recorded error entries."
  [&opt n]
  (def limit (max 0 (math/round (or n 20))))
  (def total (length errors/history))
  (if (or (= limit 0) (= total 0))
    @[]
    (array/slice errors/history (max 0 (- total limit)) total)))
