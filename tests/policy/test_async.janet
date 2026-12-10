# tests/policy/test_async.janet — U2d-lite scoped cooperative async API, cancellation, timeouts, and progress coalescing.

(defn- pump-until
  [pred &opt max-ms]
  (def limit-ms (or max-ms 1500))
  (def start (os/clock))
  (var done (pred))
  (while (and (not done) (< (* 1000.0 (- (os/clock) start)) limit-ms))
    (try (test/events/drain) ([_ _] nil))
    (set done (pred))
    (unless done
      (os/sleep 0.005)
      (try (test/events/drain) ([_ _] nil))
      (set done (pred))))
  done)

(defn- pump-ms
  [ms]
  (pump-until (fn [] false) ms))

(deftest async/cancel-before-start-and-during-work
  (var pre-started 0)
  (var pre-then nil)
  (var pre-on-cancel false)
  (def h1
    (async/run
      @{:name "u2d-cancel-before-start"
        :fn (fn [ctrl]
              (++ pre-started)
              ((ctrl :on-cancel) (fn [] (set pre-on-cancel true)))
              ((ctrl :done) :should-not-run))}
      (fn [res] (set pre-then res))))

  # Cancel synchronously before event loop dispatches the spawned job
  (testing/assert-eq (async/cancel h1) true)
  (testing/assert-eq (async/cancelled? h1) true)
  (testing/assert-eq (async/cancel h1) false "second cancel returns false")
  (testing/assert-eq (length (filter |(= ($ :id) (h1 :id)) (async/list))) 0)

  (pump-ms 40)
  (testing/assert-eq pre-started 0 "task fn never starts when cancelled before dispatch")
  (testing/assert (nil? pre-then) "continuation suppressed when cancelled before start")
  (testing/assert-eq pre-on-cancel false)

  # Cancel mid-flight while awaiting an async timer
  (var mid-started false)
  (var mid-on-cancel false)
  (var mid-then nil)
  (var inner-tid nil)
  (def h2
    (async/run
      @{:name "u2d-cancel-during-work"
        :fn (fn [ctrl]
              (set mid-started true)
              ((ctrl :on-cancel) (fn []
                                   (set mid-on-cancel true)
                                   (when inner-tid
                                     (try (sys/timer/cancel inner-tid) ([_ _] nil)))))
              (set inner-tid
                   (sys/timer/set 80
                     (fn []
                       (unless ((ctrl :cancelled?))
                         ((ctrl :done) :late))))))}))
  (async/then h2 (fn [res] (set mid-then res)))

  (testing/assert (pump-until (fn [] mid-started) 500) "task reaches running state")
  (testing/assert-eq (async/cancel h2) true)
  (testing/assert-eq (async/cancelled? h2) true)
  (testing/assert-eq mid-on-cancel true "on-cancel cleanup ran")
  (pump-ms 120)
  (testing/assert (nil? mid-then) "no callback fires after cancel")

  # Cancel a real C++ attached job (doc/search/run)
  (def pdf-path (string (os/cwd) "/build/test_fixtures/sample.pdf"))
  (when (= :file ((or (os/stat pdf-path) {}) :mode))
    (def bid (doc/lifecycle/open pdf-path))
    (defer (try (buf/lifecycle/destroy bid) ([_ _] nil))
      (var search-cb-fired false)
      (var attached-jid nil)
      (var jid-cancelled false)
      (var h3 nil)
      (set h3
        (async/run
          @{:name "u2d-cancel-doc-search"
            :fn (fn [ctrl]
                  (def jid
                    (doc/search/run bid "a" @{:max-results 500}
                      (fn [_hits]
                        (set search-cb-fired true)
                        (unless ((ctrl :cancelled?))
                          ((ctrl :done) :searched)))))
                  (set attached-jid jid)
                  ((ctrl :attach-job) jid)
                  (unless (number? jid)
                    ((ctrl :fail) "doc/search/run did not return JobId"))
                  (async/cancel h3)
                  (set jid-cancelled (sys/job/cancelled? jid)))}
          (fn [_res] (set search-cb-fired true))))
      (testing/assert (pump-until (fn [] (number? attached-jid)) 500) "doc/search/run JobId attached")
      (testing/assert jid-cancelled "underlying C++ JobId cancelled")
      (pump-ms 100)
      (testing/assert (not search-cb-fired) "attached job callback never fires after cancel"))))

(deftest async/cancel-after-completion-and-scope-close
  # Cancel after completion returns false; late async/then delivers immediately
  (var first-res nil)
  (def h-done
    (async/run @{:name "u2d-done-task"
                 :fn (fn [] 42)}
               (fn [res] (set first-res res))))
  (testing/assert (pump-until (fn [] (not (nil? first-res))) 800) "task settles")
  (testing/assert-eq (get first-res :ok) true)
  (testing/assert-eq (get first-res :value) 42)
  (testing/assert-eq (async/cancel h-done) false "cancel after completion is false")
  (testing/assert-eq (async/cancelled? h-done) false)
  (var late-res nil)
  (async/then h-done (fn [res] (set late-res res)))
  (testing/assert-eq (get late-res :value) 42 "late continuation gets settled result")

  # Scope close cancels active handles owned by that scope
  (def sid :u2d-test-async-scope)
  (scope/open :custom sid)
  (defer (try (scope/close sid) ([_ _] nil))
    (var scope-cancel-ran false)
    (var scope-then-ran false)
    (def h-scoped
      (async/run
        @{:name "u2d-scoped-task"
          :scope sid
          :fn (fn [ctrl]
                ((ctrl :on-cancel) (fn [] (set scope-cancel-ran true)))
                # Stay active until cancelled
                nil)}
        (fn [_] (set scope-then-ran true))))
    (testing/assert-eq (length (async/list sid)) 1 "active handle listed under scope")
    (pump-until (fn [] (= (get h-scoped :status) :running)) 500)
    (scope/close sid)
    (testing/assert-eq (async/cancelled? h-scoped) true "scope close cancels handle")
    (testing/assert-eq scope-cancel-ran true "scope close invokes cancel cleanup")
    (testing/assert-eq (length (async/list sid)) 0 "scope close removes handle from active list")
    (pump-ms 40)
    (testing/assert (not scope-then-ran) "continuation never fires after scope close")))

(deftest async/errors-timeouts-and-progress-coalescing
  (def seen-errors @[])
  (hook/add :on-error :u2d-test-err-hook
    (fn [entry &opt _ctx]
      (array/push seen-errors entry)))
  (defer (try (hook/remove :on-error :u2d-test-err-hook) ([_ _] nil))
    # 1. Task failure routes through errors once
    (var fail-res nil)
    (async/run @{:name "u2d-fail-task"
                 :fn (fn [] (error "boom-u2d-async"))}
               (fn [res] (set fail-res res)))
    (testing/assert (pump-until (fn [] (not (nil? fail-res))) 800) "failing task settles")
    (testing/assert-eq (get fail-res :ok) false)
    (testing/assert-eq (length (filter |(string/find "boom-u2d-async" (string ($ :message))) seen-errors)) 1
                       ":on-error fired exactly once for task failure")

    # 2. Timeout cancels underlying work and reports :timeout once
    (var to-res nil)
    (var to-cancelled false)
    (def h-to
      (async/run
        @{:name "u2d-timeout-task"
          :timeout-ms 40
          :fn (fn [ctrl]
                ((ctrl :on-cancel) (fn [] (set to-cancelled true)))
                nil)}
        (fn [res] (set to-res res))))
    (testing/assert (pump-until (fn [] (not (nil? to-res))) 800) "timeout task settles")
    (testing/assert-eq (get to-res :ok) false)
    (testing/assert-eq (get-in to-res [:error :category]) :timeout)
    (testing/assert-eq to-cancelled true "timeout ran cancel cleanup")
    (testing/assert-eq (length (filter |(and (= ($ :category) :timeout)
                                             (string/find "u2d-timeout-task" (string ($ :message))))
                                       seen-errors))
                       1
                       ":on-error fired once on timeout"))

  # 3. Progress coalescing (~20/s): rapid burst delivers bounded callbacks, never after cancel
  (var burst-done nil)
  (def burst-events @[])
  (def h-prog
    (async/run
      @{:name "u2d-progress-coalesce"
        :on-progress (fn [p] (array/push burst-events p))
        :fn (fn [ctrl]
              (for i 0 40
                ((ctrl :progress) i))
              (sys/timer/set 80
                (fn []
                  (unless ((ctrl :cancelled?))
                    ((ctrl :done) :ok)))))}
      (fn [res] (set burst-done res))))
  (testing/assert (pump-until (fn [] (not (nil? burst-done))) 1000) "progress task completes")
  (testing/assert (>= (length burst-events) 1) "at least leading progress callback delivered")
  (testing/assert (<= (length burst-events) 4)
                  (string "40 rapid pushes coalesced to <= 4 callbacks, got " (length burst-events)))
  (testing/assert-eq (last burst-events) 39 "latest progress payload delivered")

  # Progress cancelled before trailing timer fires
  (var p-cancel-done nil)
  (def p-cancel-events @[])
  (var h-pc nil)
  (set h-pc
    (async/run
      @{:name "u2d-progress-cancel"
        :on-progress (fn [p] (array/push p-cancel-events p))
        :fn (fn [ctrl]
              ((ctrl :progress) :first)
              ((ctrl :progress) :second)
              (async/cancel h-pc))}
      (fn [res] (set p-cancel-done res))))
  (pump-ms 90)
  (testing/assert-eq (async/cancelled? h-pc) true)
  (testing/assert (nil? p-cancel-done) "cancelled progress task never calls then")
  (testing/assert (<= (length p-cancel-events) 1) "trailing progress never delivered after cancel"))
