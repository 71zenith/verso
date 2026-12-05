# runtime/core/testing.janet — In-process policy test registry and runner (VERSO_TEST_MODE only).
# Ownership: global daemon test harness (reset via testing/clear).
# Public API: testing/registry, testing/clear, testing/register, deftest,
#             testing/assert, testing/assert-eq, testing/run-all, run-all.

(def testing/registry @[])
(def testing/index @{})

(defn testing/clear
  "Remove all registered `deftest` entries."
  []
  (array/clear testing/registry)
  (table/clear testing/index)
  true)

(defn testing/register
  "Register (or replace by NAME) test thunk FUNC with optional METADATA."
  [name func &opt meta]
  (def k (string name))
  (def entry @{:name k
               :fn func
               :meta (or meta {})})
  (if-let [idx (get testing/index k)]
    (put testing/registry idx entry)
    (do
      (put testing/index k (length testing/registry))
      (array/push testing/registry entry)))
  k)

(defmacro deftest
  "Define a named policy test registered with `testing/registry`."
  [name & body]
  (def k (string name))
  ~(testing/register ,k (fn [] ,;body)))

(defn testing/assert
  "Assert PRED is truthy; raise an assertion failure with optional MSG otherwise."
  [pred &opt msg]
  (unless pred
    (error (string "Assertion failed" (if msg (string ": " (string msg)) ""))))
  true)

(defn testing/assert-eq
  "Assert ACTUAL equals EXPECTED (using `=` or `deep=`)."
  [actual expected &opt msg]
  (def eq? (or (= actual expected) (deep= actual expected)))
  (unless eq?
    (error (string "Assertion failed"
                   (if msg (string " (" (string msg) ")") "")
                   ": expected " (string/format "%q" expected)
                   ", got " (string/format "%q" actual))))
  true)

(defn- format-failure-stack [fib err]
  (if fib
    (try
      (let [buf @""]
        (with-dyns [:err buf :err-color false]
          (debug/stacktrace fib err ""))
        (string/trim (string buf)))
      ([_ _] ""))
    ""))

(defn testing/run-all
  "Run registered tests matching optional substring PATTERN.
   Returns `@{:passed n :failed n :total n :failures @[...] :results @[...] :exit-code 0|1}`."
  [&opt pattern]
  (def pat (when (and pattern (not (empty? (string pattern)))) (string pattern)))
  (def results @[])
  (def failures @[])
  (var passed 0)
  (var failed 0)
  (each entry testing/registry
    (def nm (entry :name))
    (when (or (nil? pat) (not (nil? (string/find pat nm))))
      (try
        (do
          ((entry :fn))
          (++ passed)
          (array/push results @{:name nm :ok true}))
        ([err fib]
         (++ failed)
         (def st (format-failure-stack fib err))
         (def fail-rec @{:name nm :ok false :error (string err) :stack st})
         (array/push results fail-rec)
         (array/push failures fail-rec)))))
  (def total (+ passed failed))
  (def exit-code (if (= failed 0) 0 1))
  @{:passed passed
    :failed failed
    :total total
    :failures failures
    :results results
    :exit-code exit-code})

(def run-all
  "Alias for `testing/run-all`."
  testing/run-all)
