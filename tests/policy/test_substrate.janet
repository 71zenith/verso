# tests/policy/test_substrate.janet — Integrated M1 Emacs substrate tests (deftest).

(defn- test/buf-alive? [id]
  (and id (not (nil? (find |(= $ id) (buf/lifecycle/list))))))

(defn- make-test-bufs []
  (def fid (frame/window/current))
  (def pid (frame/focus/pane fid))
  (def orig (pane/buffer/get pid))
  (def b1 (buf/lifecycle/create :text {:title "*M1-A*" :internal true :content "alpha"}))
  (def b2 (buf/lifecycle/create :text {:title "*M1-B*" :internal true :content "beta"}))
  @{:fid fid :pid pid :orig orig :a b1 :b b2})

(defn- cleanup-test-bufs [st]
  (when (and (st :orig) (test/buf-alive? (st :orig)))
    (pane/buffer/set (st :pid) (st :orig)))
  (when (test/buf-alive? (st :a)) (buf/lifecycle/destroy (st :a)))
  (when (test/buf-alive? (st :b)) (buf/lifecycle/destroy (st :b))))

(deftest substrate/context-vars-and-option-scoping
  (def st (make-test-bufs))
  (defer (do
           (put vars/defs "m1/local-test" nil)
           (cleanup-test-bufs st))
    (var/define "m1/local-test" "g-default" {:doc "test local var" :local? true})
    (pane/buffer/set (st :pid) (st :a))
    (testing/assert-eq (context/buffer) (st :a) "focused pane resolves buffer A")
    (var/set-local "m1/local-test" "only-a" {:buffer (st :a)})
    (set-opt-local :ui/navigation/zoom-step 1.4 {:buffer (st :a)})
    (testing/assert-eq (context/with-buffer (st :a) (var/get "m1/local-test")) "only-a")
    (testing/assert-eq (context/with-buffer (st :b) (var/get "m1/local-test")) "g-default")
    (testing/assert-eq (get-opt-local :ui/navigation/zoom-step {:buffer (st :a)}) 1.4)
    (testing/assert (not= (get-opt-local :ui/navigation/zoom-step {:buffer (st :b)}) 1.4))
    (var inner-seen nil)
    (var/with {"m1/local-test" "dyn-override"}
      (set inner-seen (var/get "m1/local-test")))
    (testing/assert-eq inner-seen "dyn-override")
    (testing/assert-eq (var/get "m1/local-test") "only-a")
    # Destroying buffer drops dead-scope writes and cleans up local state.
    (def dead-b (st :b))
    (buf/lifecycle/destroy dead-b)
    (testing/assert (not (vars/scope-alive? {:buffer dead-b})))
    (var/set-local "m1/local-test" "never-stored" {:buffer dead-b})
    (testing/assert (empty? (var/buffer-table dead-b)))))

(deftest substrate/scopes-lifo-and-context-snapshot
  (def st (make-test-bufs))
  (defer (cleanup-test-bufs st)
    (pane/buffer/set (st :pid) (st :a))
    (def log @[])
    (def seen-bufs @[])
    (def sc :m1-sub)
    (scope/open :plugin sc (scope/ensure :buffer (st :a)))
    (scope/register sc :res1 [:r 1]
      (fn [_]
        (array/push seen-bufs (context/buffer))
        (array/push log :res1)))
    (scope/register sc :res2 [:r 2]
      (fn [_]
        (array/push seen-bufs (context/buffer))
        (array/push log :res2)))
    (scope/on-close sc
      (fn [_]
        (array/push seen-bufs (context/buffer))
        (array/push log :on-close)))
    # Move focus away to buffer B before closing scope.
    (pane/buffer/set (st :pid) (st :b))
    (testing/assert-eq (context/buffer) (st :b))
    (scope/close sc)
    (testing/assert (not (scope/alive? sc)))
    (testing/assert-eq log @[:on-close :res2 :res1] "scope closes on-close then LIFO resources")
    (testing/assert-eq seen-bufs @[(st :a) (st :a) (st :a)] "scope restored buffer A snapshot")
    # scope/with closes deterministically even when body throws.
    (var inner-alive false)
    (try
      (scope/with :plugin :m1-unwind
        (set inner-alive (true? (scope/alive? :m1-unwind)))
        (error "unwind"))
      ([_ _] nil))
    (testing/assert inner-alive)
    (testing/assert (not (scope/alive? :m1-unwind)))))

(deftest substrate/effects-and-prompt-snapshots
  (def st (make-test-bufs))
  (defer (do
           (prompt/close)
           (cleanup-test-bufs st))
    (pane/buffer/set (st :pid) (st :a))
    (def h1 (effect/after 500 (fn [] nil) (scope/ensure :buffer (st :a))))
    (def h2 (effect/now (fn [] nil) (scope/ensure :buffer (st :a))))
    (testing/assert-eq (get-in h1 [:context :buf]) (st :a))
    (def q (effect/queue))
    (testing/assert (not (nil? (find |(= ($ :id) (h1 :id)) q))))
    (testing/assert (not (nil? (find |(= ($ :id) (h2 :id)) q))))
    (testing/assert (effect/cancel h1))
    (testing/assert (effect/cancel h2))
    (testing/assert (nil? (find |(= ($ :id) (h1 :id)) (effect/queue))))

    # Prompt created while A focused still restores A even after focus moves to B.
    (var prompt-seen nil)
    (prompt/read-string "M1 Sub:"
      (fn [v]
        (set prompt-seen [v (context/buffer)])))
    (testing/assert (prompt/active?))
    (pane/buffer/set (st :pid) (st :b))
    (overlay/entry/text-set "hello-snapshot")
    (test/input/key (st :fid) "RET")
    (testing/assert (not (prompt/active?)))
    (testing/assert-eq prompt-seen ["hello-snapshot" (st :a)])

    # Prompt cancel via ESC delivers nil and queued prompt follows cleanly.
    (def seq-res @[])
    (prompt/read-string "Q1:" (fn [v] (array/push seq-res [:q1 v])))
    (prompt/read-string "Q2:" (fn [v] (array/push seq-res [:q2 v])))
    (test/input/key (st :fid) "ESC")
    (testing/assert (prompt/active?))
    (overlay/entry/text-set "second")
    (test/input/key (st :fid) "RET")
    (testing/assert-eq seq-res @[[:q1 nil] [:q2 "second"]])))

(deftest substrate/commands-args-count-and-history
  (def st (make-test-bufs))
  (def hits @[])
  (def hook-events @[])
  (defcommand m1/sub-echo
    {:doc "Test arg command"
     :module "testing"
     :args @[{:name :tag :type :string :prompt "Tag:"}
             {:name :mult :type :int :optional true :default 1}]}
    [tag &opt mult]
    (def n (or mult 1))
    (def s (string tag "x" n))
    (array/push hits [(var/get "this-command") s])
    s)
  (hook/add :before-command :m1-cmd-before
    (fn [nm _args] (when (= nm "m1/sub-echo") (array/push hook-events :before))))
  (hook/add :after-command :m1-cmd-after
    (fn [nm _args res] (when (= nm "m1/sub-echo") (array/push hook-events [:after res]))))
  (defer (do
           (prompt/close)
           (hook/remove :before-command :m1-cmd-before)
           (hook/remove :after-command :m1-cmd-after)
           (put commands/registry "m1/sub-echo" nil)
           (cleanup-test-bufs st))
    (testing/assert-eq (commands/run "m1/sub-echo" "sync" 2) "syncx2")
    (var missing-caught false)
    (try (commands/call "m1/sub-echo") ([_ _] (set missing-caught true)))
    (testing/assert missing-caught "commands/call rejects missing required arg")

    # Prefix count 3 on prompting command: prompt once, execute 3 times.
    (commands/invoke "m1/sub-echo" @[] {:count 3 :interactive true})
    (testing/assert (prompt/active?))
    (overlay/entry/text-set "cnt")
    (test/input/key (st :fid) "RET")
    (testing/assert (not (prompt/active?)))
    (testing/assert-eq (length hits) 4 "1 sync + 3 counted calls")
    (testing/assert-eq (last hits) ["m1/sub-echo" "cntx1"])
    (testing/assert-eq (var/get "last-command") "m1/sub-echo")
    (testing/assert (> (length (commands/history 5)) 0))
    (commands/repeat)
    (testing/assert-eq (length hits) 5)
    (testing/assert-eq (hook-events 0) :before)
    (testing/assert-eq (hook-events 1) [:after "syncx2"])))

(deftest substrate/advice-commands-hooks-globals-and-recursion
  (def saved-depth (var/get "advice/max-depth"))
  (def orig-fn (fn [x] (+ x 10)))
  (sys/binding/set "m1/adv-target" orig-fn {:allow-new true})
  (def trace @[])
  (defcommand m1/adv-cmd "Advised test cmd" [n] (* n 2))
  (defer (do
           (advice/remove "m1/adv-target" :before :a1)
           (advice/remove "m1/adv-target" :around :a2)
           (advice/remove "m1/adv-target" :after :a3)
           (advice/remove "m1/adv-cmd" :around :c1)
           (advice/remove :m1/adv-hook :before :h1)
           (hook/clear :m1/adv-hook)
           (put commands/registry "m1/adv-cmd" nil)
           (var/set "advice/max-depth" saved-depth))
    (advice/add "m1/adv-target" :before :a1 (fn [args] (array/push trace [:before ;args])))
    (advice/add "m1/adv-target" :around :a2 (fn [orig args] (array/push trace :around) (+ (orig ;args) 1)))
    (advice/add "m1/adv-target" :after :a3 (fn [args res] (array/push trace [:after ;args res])))
    (testing/assert-eq ((sys/binding/get "m1/adv-target") 5) 16)
    (testing/assert-eq trace @[[:before 5] :around [:after 5 16]])

    # Disable then re-remove restores exact original global binding.
    (advice/enable "m1/adv-target" :a2 false)
    (testing/assert-eq ((sys/binding/get "m1/adv-target") 5) 15)
    (advice/remove "m1/adv-target" :before :a1)
    (advice/remove "m1/adv-target" :around :a2)
    (advice/remove "m1/adv-target" :after :a3)
    (testing/assert-eq (sys/binding/get "m1/adv-target") orig-fn)

    # Command and hook advice.
    (advice/add "m1/adv-cmd" :around :c1 (fn [orig args] (+ (orig ;args) 5)))
    (testing/assert-eq (commands/run "m1/adv-cmd" 4) 13)

    (var hook-seen nil)
    (hook/add :m1/adv-hook :target (fn [v] (set hook-seen v)))
    (advice/add :m1/adv-hook :before :h1 (fn [args] (array/push trace [:hook-before ;args])))
    (hook/run :m1/adv-hook :ok)
    (testing/assert-eq hook-seen :ok)
    (testing/assert-eq (last trace) [:hook-before :ok])

    # Recursion guard trips cleanly once advice/max-depth is exceeded.
    (var/set "advice/max-depth" 4)
    (sys/binding/set "m1/rec-fn" (fn [n] n) {:allow-new true})
    (advice/add "m1/rec-fn" :around :rec
      (fn [_orig args] ((sys/binding/get "m1/rec-fn") (+ (args 0) 1))))
    (defer (advice/remove "m1/rec-fn" :around :rec)
      (var guard-tripped false)
      (try ((sys/binding/get "m1/rec-fn") 0)
        ([err _]
         (set guard-tripped (not (nil? (string/find "advice" (string/ascii-lower (string err))))))))
      (testing/assert guard-tripped "advice/max-depth stops runaway recursion"))))

(deftest substrate/hooks-lifecycle-once-owner-and-until
  (def st (make-test-bufs))
  (hook/define :m1/custom-hook "M1 substrate custom hook" [:x])
  (def seen @[])
  (def sc :m1-hook-owner)
  (scope/open :plugin sc)
  (defer (do
           (when (scope/alive? sc) (scope/close sc))
           (hook/clear :m1/custom-hook)
           (cleanup-test-bufs st))
    (hook/add :m1/custom-hook :h-slow (fn [x] (array/push seen [:slow x])) {:priority 50})
    (hook/add :m1/custom-hook :h-once (fn [x] (array/push seen [:once x])) {:priority 10 :once true})
    (hook/add :m1/custom-hook :h-owned (fn [x] (array/push seen [:owned x])) {:priority 20 :owner sc})
    (hook/run :m1/custom-hook 1)
    (testing/assert-eq seen @[[:once 1] [:owned 1] [:slow 1]])
    (array/clear seen)
    (scope/close sc)
    (hook/enable :m1/custom-hook :h-slow false)
    (hook/run :m1/custom-hook 2)
    (testing/assert-eq seen @[] ":once expired, :owner removed on scope/close, :disabled skipped")
    (hook/enable :m1/custom-hook :h-slow true)
    (hook/run :m1/custom-hook 3)
    (testing/assert-eq seen @[[:slow 3]])
    (testing/assert-eq ((hook/describe :m1/custom-hook) :doc) "M1 substrate custom hook")

    # run-until and run-until-failure
    (hook/clear :m1/custom-hook)
    (hook/add :m1/custom-hook :u1 (fn [_] nil) {:priority 10})
    (hook/add :m1/custom-hook :u2 (fn [x] (string "hit:" x)) {:priority 20})
    (hook/add :m1/custom-hook :u3 (fn [_] (error "must-not-run")) {:priority 30})
    (testing/assert-eq (hook/run-until :m1/custom-hook nil :val) "hit:val")

    (hook/clear :m1/custom-hook)
    (var ran3 false)
    (hook/add :m1/custom-hook :f1 (fn [_] true) {:priority 10})
    (hook/add :m1/custom-hook :f2 (fn [_] false) {:priority 20})
    (hook/add :m1/custom-hook :f3 (fn [_] (set ran3 true) true) {:priority 30})
    (testing/assert (not (hook/run-until-failure :m1/custom-hook :val)))
    (testing/assert (not ran3))))

(deftest substrate/help-links-and-ch-keymap-separation
  (def st (make-test-bufs))
  (defer (do
           (help/close)
           (cleanup-test-bufs st))
    (pane/buffer/set (st :pid) (st :a))
    (def cdoc (describe/command "doc/next-page"))
    (testing/assert (not (nil? (string/find "=== Command: doc/next-page ===" cdoc))))
    (testing/assert (not (nil? (string/find "not bound" (where-is "m1/unlikely-unbound-xyz")))))
    (testing/assert (not (nil? (string/find "C-h k" (where-is "help/describe-key")))))
    (testing/assert (not (nil? (string/find "[[cmd:doc/next-page]]" (apropos "next-page")))))
    (testing/assert (not (nil? (string/find "=== Hook:" (describe/hook :on-buf-switch)))))
    (testing/assert (not (nil? (string/find "=== Mode:" (describe/mode :pdf-mode)))))
    (testing/assert (not (nil? (string/find "=== Keymap: global ===" (describe/keymap "global")))))
    (testing/assert (not (nil? (string/find "=== Buffer:" (describe/buffer (st :a))))))
    (testing/assert (not (nil? (string/find "=== Variable:" (describe/variable "last-command")))))
    (testing/assert (not (nil? (string/find "=== Option:" (describe/option :ui/navigation/zoom-step)))))

    # Link navigation and history back inside *Help*
    (help/open "Link: [[cmd:doc/next-page]]" "*Help*")
    (testing/assert (help/follow-link "cmd:doc/next-page"))
    (testing/assert (not (nil? (string/find "=== Command: doc/next-page ===" (help/get-text)))))
    (testing/assert (help/back))
    (testing/assert (not (nil? (string/find "Link: [[cmd:doc/next-page]]" (help/get-text)))))
    (help/close)

    # C-h prefix vs C-w h pane focus vs insert-mode C-h backspace
    (testing/assert (table? (get modes/global-map "C-h")))
    (testing/assert-eq (get-in modes/global-map ["C-h" "k"]) "help/describe-key")
    (testing/assert-eq (get-in modes/global-map ["C-w" "h"]) "pane/focus-left")
    (repl/toggle (st :fid))
    (repl/enter-insert)
    (repl/entry/text-set "abc" (st :fid))
    (testing/assert (test/input/key (st :fid) "C-h"))
    (def after-bs ((repl/cursor/state (st :fid)) :text))
    (input/normal-mode)
    (repl/toggle (st :fid))
    (testing/assert-eq after-bs "ab")))

(deftest substrate/errors-containment-warnings-and-messages
  (def st (make-test-bufs))
  (var cat-hit nil)
  (errors/handle :m1/cat (fn [e] (set cat-hit (e :data)) (error "nested-handler")))
  (defer (do
           (var/set "debug-on-error" false)
           (errors/handle :m1/cat nil)
           (cleanup-test-bufs st))
    (def res (errors/guard {:phase :test :command "doc/next-page"}
               (fn [] (errors/raise :m1/cat "cat boom" {:code 42}))))
    (testing/assert (not (res :ok)))
    (testing/assert-eq cat-hit {:code 42})
    (errors/warn "sub-warn" "m1-sub")
    (errors/message "sub-msg")
    (testing/assert (not (nil? (string/find "sub-warn" (or (text/content/get (errors/warnings-buffer-id)) "")))))
    (testing/assert (not (nil? (string/find "sub-msg" (or (text/content/get (errors/messages-buffer-id)) "")))))
    (testing/assert (not (nil? (string/find "=== Policy Errors" (describe/errors 3)))))

    (pane/buffer/set (st :pid) (st :a))
    (var/set "debug-on-error" true)
    (errors/guard "m1-dbg" (fn [] (error "m1-open-warn")))
    (testing/assert-eq (pane/buffer/get (st :pid)) (errors/warnings-buffer-id))))
