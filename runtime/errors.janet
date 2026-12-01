# runtime/errors.janet — Structured policy error containment and reporting helper.
# Ownership: global daemon service (recent-error ring and log sink).
# Public API: errors/guard, errors/report, errors/last, errors/set-log-fn.

(import hooks :prefix "")

(def errors/history @[])
(def errors/max-history 200)
(var errors/log-fn nil)
(var errors/in-error-hook false)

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

(defn errors/report
  "Record ERR with CONTEXT and optional FIB/CATEGORY, log it, and fire `:on-error`."
  [err &opt context fib category]
  (def msg (string err))
  (def entry @{:at (os/time)
               :category (or category :policy)
               :message msg
               :stack (format-stack fib err)
               :context context})
  (array/push errors/history entry)
  (when (> (length errors/history) errors/max-history)
    (array/remove errors/history 0 (- (length errors/history) errors/max-history)))
  (emit-log :error (if context (string "[" (string context) "] " msg) msg))
  (unless errors/in-error-hook
    (set errors/in-error-hook true)
    (defer (set errors/in-error-hook false)
      (hook/run :on-error entry context)))
  entry)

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
