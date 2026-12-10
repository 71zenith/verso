# tests/policy/test_links.janet — U1c-lite buffer link registry, targets, help/RET & close cleanup.

(deftest links/register-validation-overlap-priority-and-clear
  (def bid (buf/lifecycle/create :text {:title "*U1c-Links-Basic*" :internal true :content "abcdef012345"}))
  (defer (try (buf/lifecycle/destroy bid) ([_ _] nil))
    # Bad specs return nil without throwing
    (testing/assert (nil? (links/register nil @{:start 0 :end 3 :target @{:command "doc/next-page"}})))
    (testing/assert (nil? (links/register bid "not-a-table")))
    (testing/assert (nil? (links/register bid @{:start -1 :end 3 :target @{:command "doc/next-page"}})))
    (testing/assert (nil? (links/register bid @{:start 5 :end 5 :target @{:command "doc/next-page"}})))
    (testing/assert (nil? (links/register bid @{:start 6 :end 2 :target @{:command "doc/next-page"}})))
    (testing/assert (nil? (links/register bid @{:start 0.5 :end 3 :target @{:command "doc/next-page"}})))
    (testing/assert (nil? (links/register bid @{:start 0 :end 3 :target "bad"})))
    (testing/assert (nil? (links/register bid @{:start 0 :end 3 :id "" :target @{:command "doc/next-page"}})))
    (testing/assert (empty? (links/list bid)) "invalid specs never register")

    # Overlapping ranges: priority -> narrower span -> later registration; half-open [start, end)
    (def id-wide (links/register bid @{:id "wide" :start 0 :end 10 :priority 10 :owner :user :target @{:function (fn [_] nil)}}))
    (def id-mid (links/register bid @{:id "mid" :start 2 :end 8 :priority 10 :owner :help :target @{:function (fn [_] nil)}}))
    (def id-hi (links/register bid @{:id "hi" :start 4 :end 7 :priority 50 :owner :user :target @{:function (fn [_] nil)}}))
    (testing/assert-eq id-wide "wide")
    (testing/assert-eq id-mid "mid")
    (testing/assert-eq id-hi "hi")
    (testing/assert-eq (length (links/list bid)) 3)

    (testing/assert-eq (get (links/at bid 0) :id) "wide")
    (testing/assert-eq (get (links/at bid 2) :id) "mid" "narrower span wins same priority")
    (testing/assert-eq (get (links/at bid 5) :id) "hi" "higher priority wins overlap")
    (testing/assert (nil? (links/at bid 10)) "end bound is exclusive")

    # Later registration breaks exact priority+span ties
    (def id-tie2 (links/register bid @{:id "tie2" :start 2 :end 8 :priority 10 :owner :help :target @{:function (fn [_] nil)}}))
    (testing/assert-eq id-tie2 "tie2")
    (testing/assert-eq (get (links/at bid 3) :id) "tie2" "later registration wins same priority+span")

    # Owner-scoped clear leaves other owners intact
    (testing/assert-eq (links/clear bid :help) 2 "cleared only :help links")
    (testing/assert-eq (length (links/list bid)) 2)
    (testing/assert-eq (links/clear bid) 2 "full clear removes remaining links")
    (testing/assert (empty? (links/list bid)))))

(deftest links/targets-command-buffer-function-url-and-unknown
  (def fid (frame/window/current))
  (def pid (frame/focus/pane fid))
  (def orig-bid (pane/buffer/get pid))
  (def pdf-path (string (os/cwd) "/build/test_fixtures/sample.pdf"))
  (def has-pdf? (= :file ((or (os/stat pdf-path) {}) :mode)))
  (def b1 (buf/lifecycle/create :text {:title "*U1c-Host*" :internal true :content "host"}))
  (def b2 (if has-pdf?
            (doc/lifecycle/open pdf-path)
            (buf/lifecycle/create :text {:title "*U1c-Target*" :internal true :content "target"})))
  (var ran-args nil)
  (defcommand test/u1c-cmd
    {:doc "Test U1c link command target"
     :module "testing"
     :args @[{:name :x :type :int} {:name :y :type :string}]}
    [x y]
    (set ran-args [x y]))

  (defer (do
           (put commands/registry "test/u1c-cmd" nil)
           (pane/buffer/set pid orig-bid)
           (try (buf/lifecycle/destroy b1) ([_ _] nil))
           (try (buf/lifecycle/destroy b2) ([_ _] nil)))
    (pane/buffer/set pid b1)

    # Command link activation
    (def cid (links/register b1 @{:start 0 :end 4 :target @{:command "test/u1c-cmd" :args @[42 "ok"]}}))
    (testing/assert (true? (links/activate b1 cid)) "command link activated")
    (testing/assert-eq ran-args [42 "ok"] "command received :args")

    # Function link activation passes spec; throwing function is caught cleanly
    (var fn-seen-id nil)
    (def fn-id (links/register b1 @{:start 0 :end 4 :target @{:function (fn [sp] (set fn-seen-id (sp :id)))}}))
    (testing/assert (true? (links/activate b1 fn-id)))
    (testing/assert-eq fn-seen-id fn-id "function link receives spec")
    (def err-id (links/register b1 @{:start 0 :end 4 :target @{:function (fn [_] (error "boom"))}}))
    (testing/assert (false? (links/activate b1 err-id)) "throwing function link returns false")

    # Buffer target switches focused pane and optionally navigates page
    (def bid-id (links/register b1 (if has-pdf?
                                     @{:start 0 :end 4 :target @{:buffer b2 :page 2}}
                                     @{:start 0 :end 4 :target @{:buffer b2}})))
    (testing/assert (true? (links/activate b1 bid-id)))
    (testing/assert-eq (pane/buffer/get pid) b2 "buffer link opened target buffer")
    (when has-pdf?
      (testing/assert-eq (get (doc/state/info b2) :page) 2 "buffer link navigated to :page"))

    # URL link calls open/resolve and logs missing :url handler warning once when none exists
    (def logs-before (length log/entries))
    (def uid1 (links/register b1 @{:start 0 :end 4 :target @{:url "https://example.com/1"}}))
    (def uid2 (links/register b1 @{:start 0 :end 4 :target @{:url "https://example.com/2"}}))
    (testing/assert (false? (links/activate b1 uid1)))
    (testing/assert (false? (links/activate b1 uid2)))
    (def url-warns (filter |(not (nil? (string/find "no :url handler" $)))
                           (array/slice log/entries logs-before)))
    (testing/assert-eq (length url-warns) 1 "missing :url handler logged once")

    # Unknown target type logs once per type and returns false
    (def unk-before (length log/entries))
    (def uk1 (links/register b1 @{:start 0 :end 4 :target @{:bogus-u1c 1}}))
    (def uk2 (links/register b1 @{:start 0 :end 4 :target @{:bogus-u1c 2}}))
    (testing/assert (false? (links/activate b1 uk1)))
    (testing/assert (false? (links/activate b1 uk2)))
    (testing/assert-eq (- (length log/entries) unk-before) 1 "unknown target logged once per type")))

(deftest links/help-ret-and-buffer-close-cleanup
  (def fid (frame/window/current))
  (def pid (frame/focus/pane fid))
  (def orig-bid (pane/buffer/get pid))
  (var txt-hit false)
  (def btxt (buf/lifecycle/create :text {:title "*U1c-TextRet*" :internal true :content "activate me"}))

  (defer (do
           (when (= (pane/buffer/get pid) help/buf-id)
             (try (help/close) ([_ _] nil)))
           (pane/buffer/set pid orig-bid)
           (try (buf/lifecycle/destroy btxt) ([_ _] nil)))
    # Help registers links on render and follows them through the registry on RET
    (help/open "U1c Help\nFollow: [[cmd:doc/next-page]]" "*Help*")
    (def hlinks (links/list help/buf-id))
    (testing/assert (not (empty? hlinks)) "*Help* registered links on render")
    (testing/assert-eq (get (first hlinks) :owner) :help)
    (testing/assert-eq (get (first hlinks) :help) "cmd:doc/next-page")

    (testing/assert (test/input/key fid "j"))
    (testing/assert (test/input/key fid "RET"))
    (testing/assert (not (nil? (string/find "=== Command: doc/next-page ===" (help/get-text))))
                    "RET in *Help* followed link via registry")

    # Generic :text RET activates link at offset 0 via global fallback
    (pane/buffer/set pid btxt)
    (links/register btxt @{:start 0 :end 8 :target @{:function (fn [_] (set txt-hit true))}})
    (testing/assert (test/input/key fid "RET"))
    (testing/assert (true? txt-hit) "RET in generic :text buffer activated link at point")

    # Closing the buffer clears all registered links via :on-buf-close
    (testing/assert (= (length (links/list btxt)) 1))
    (pane/buffer/set pid orig-bid)
    (buf/lifecycle/destroy btxt)
    (testing/assert (empty? (links/list btxt)) ":on-buf-close cleared links on buffer close")))
