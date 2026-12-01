#!/usr/bin/env bash
# tests/test_policy_modes.sh — M2a mode objects, slots, inheritance, priority, and serialization.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-modes"
UI_IPC_REPORT_NAME="test_policy_modes.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

DOC="$FIXTURES/sample.pdf"
[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"
[[ -f "$DOC" ]] || fail "missing fixture: $DOC"

start_daemon
ev '(ipc/open-default)' >/dev/null

SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (pane/layout/close-others p1)
  (def b1 (buf/lifecycle/create :text {:title \"MODES-B1\" :content \"one\"}))
  (def b2 (buf/lifecycle/create :text {:title \"MODES-B2\" :content \"two\"}))
  (pane/buffer/set p1 b1)
  (def p2 (pane/layout/split p1 :vertical b2))
  (pane/focus/id p1)
  (string fid \" \" p1 \" \" p2 \" \" b1 \" \" b2))")
SETUP=$(unquote "$SETUP")
read -r FID P1 P2 B1 B2 <<< "$SETUP"
for v in "$FID" "$P1" "$P2" "$B1" "$B2"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

# ---------- M2-T1: Mode schema, instances and slots ----------

check "two buffers have independent slot values and slot accessors work" "(do
  (defmode :test/slot-mode
    {:doc \"Per-buffer slot isolation test mode\"
     :priority 420
     :modeline \"TSLOT\"
     :slots @{:rtl false :zoom 1.0 :tags @[\"init\"] :nested @{:count 0} :flag false}})
  (assert (true? (mode/enable $B1 :test/slot-mode)))
  (assert (true? (mode/enable $B2 :test/slot-mode)))
  (defer (do
           (mode/disable $B1 :test/slot-mode)
           (mode/disable $B2 :test/slot-mode)
           (put modes/registry :test/slot-mode nil))
    (assert (table? (mode/instance $B1 :test/slot-mode)))
    (assert (= (mode/instance $B1 :test/slot-mode) (mode/state $B1 :test/slot-mode)))
    (assert (not= (mode/instance $B1 :test/slot-mode) (mode/instance $B2 :test/slot-mode)))
    (assert (= (mode/priority :test/slot-mode) 420))
    (assert (= (get (mode/spec :test/slot-mode) :modeline) \"TSLOT\"))
    # false slot value must not trigger fallback
    (assert (false? (mode/slot $B1 :test/slot-mode :flag :unexpected)))
    (assert (= (mode/slot $B1 :test/slot-mode :missing :fallback-val) :fallback-val))
    # Mutate slots on B1 only (including nested array/table defaults)
    (mode/set-slot $B1 :test/slot-mode :rtl true)
    (mode/update $B1 :test/slot-mode :zoom + 0.5)
    (array/push (mode/slot $B1 :test/slot-mode :tags) \"b1-only\")
    (put (mode/slot $B1 :test/slot-mode :nested) :count 7)
    (assert (true? (mode/slot $B1 :test/slot-mode :rtl)))
    (assert (= (mode/slot $B1 :test/slot-mode :zoom) 1.5))
    (assert (deep= (mode/slot $B1 :test/slot-mode :tags) @[\"init\" \"b1-only\"]))
    (assert (= (get (mode/slot $B1 :test/slot-mode :nested) :count) 7))
    # B2 stays completely isolated at defaults
    (assert (false? (mode/slot $B2 :test/slot-mode :rtl)))
    (assert (= (mode/slot $B2 :test/slot-mode :zoom) 1.0))
    (assert (deep= (mode/slot $B2 :test/slot-mode :tags) @[\"init\"]))
    (assert (= (get (mode/slot $B2 :test/slot-mode :nested) :count) 0))
    # mode/slots returns a copy, mode/with-slot restores even on throw
    (def snap (mode/slots $B1 :test/slot-mode))
    (put snap :zoom 99.0)
    (assert (= (mode/slot $B1 :test/slot-mode :zoom) 1.5))
    (var inner-zoom nil)
    (try
      (mode/with-slot $B1 :test/slot-mode :zoom 3.25
        (set inner-zoom (mode/slot $B1 :test/slot-mode :zoom))
        (error \"unwind-slot\"))
      ([_ _] nil))
    (and (= inner-zoom 3.25)
         (= (mode/slot $B1 :test/slot-mode :zoom) 1.5))))"

check "disabling a mode preserves callback order and removes local vars, hooks, timers, and instance" "(do
  (def trace @[])
  (var timer-ran false)
  (var hook-hits 0)
  (defvar test/mode-local-var :global-default \"mode local var test\" {:type :keyword})
  (defmode :test/lifecycle-mode
    {:slots @{:step 42}
     :local-vars @{\"test/mode-local-var\" :mode-override}
     :hooks @{:on-page-turn (fn [bid pg inst]
                              (++ hook-hits)
                              (array/push trace [:hook bid pg (get inst :step)]))}
     :on-enable (fn [bid inst]
                  (array/push trace [:enable bid (mode/active? bid :test/lifecycle-mode) (get inst :step)]))
     :on-disable (fn [bid inst]
                   (array/push trace [:disable bid (mode/active? bid :test/lifecycle-mode)
                                      (mode/slot bid :test/lifecycle-mode :step) (get inst :step)]))})
  (mode/enable $B1 :test/lifecycle-mode)
  (defer (put modes/registry :test/lifecycle-mode nil)
    (assert (= (context/with-buffer $B1 (var/get 'test/mode-local-var)) :mode-override))
    (assert (= (context/with-buffer $B2 (var/get 'test/mode-local-var)) :global-default))
    (hook/run :on-page-turn $B1 3)
    (assert (= hook-hits 1))
    (def msid (mode/scope-id $B1 :test/lifecycle-mode))
    (assert (scope/alive? msid))
    (def tid (scope/timer msid 400 (fn [] (set timer-ran true))))
    (assert (number? tid))
    (assert (true? (mode/disable $B1 :test/lifecycle-mode)))
    (assert (not (mode/active? $B1 :test/lifecycle-mode)))
    (assert (nil? (mode/instance $B1 :test/lifecycle-mode)))
    (assert (nil? (mode/state $B1 :test/lifecycle-mode)))
    (assert (not (scope/alive? msid)))
    # sys/timer/cancel returns false because scope/close on disable already cancelled tid
    (assert (false? (sys/timer/cancel tid)))
    (assert (false? timer-ran))
    (assert (= (context/with-buffer $B1 (var/get 'test/mode-local-var)) :global-default))
    (hook/run :on-page-turn $B1 4)
    (assert (= hook-hits 1))
    (deep= trace @[[:enable $B1 true 42]
                   [:hook $B1 3 42]
                   [:disable $B1 false 42 42]])))"

check "closing buffer cancels mode-owned timer and cleans up instances, hooks, and buffer-modes" "(do
  (var timer-ran false)
  (var hook-hits 0)
  (def tb (buf/lifecycle/create :text {:title \"MODES-CLOSE\" :content \"tmp\"}))
  (defmode :test/close-mode
    {:slots @{:k :v}
     :local-vars @{\"test/close-var\" 99}
     :hooks @{:on-page-turn (fn [_bid _pg] (++ hook-hits))}})
  (defer (put modes/registry :test/close-mode nil)
    (mode/enable tb :test/close-mode)
    (def msid (mode/scope-id tb :test/close-mode))
    (def tid (scope/timer msid 400 (fn [] (set timer-ran true))))
    (assert (number? tid))
    (assert (table? (mode/instance tb :test/close-mode)))
    (buf/lifecycle/destroy tb)
    (assert (false? (sys/timer/cancel tid)))
    (assert (false? timer-ran))
    (assert (not (scope/alive? msid)))
    (assert (nil? (get modes/instances tb)))
    (assert (nil? (get modes/buffer-modes tb)))
    (assert (nil? (get modes/meta tb)))
    (hook/run :on-page-turn tb 1)
    (= hook-hits 0)))"

check "enabling twice is idempotent and defer-on-enable runs callback once on demand" "(do
  (var en-count 0)
  (var def-count 0)
  (defmode :test/idem-mode
    {:slots @{:x 1}
     :on-enable (fn [_bid _inst] (++ en-count))})
  (defmode :test/defer-mode
    {:slots @{:y 10}
     :on-enable (fn [_bid inst] (++ def-count) (put inst :seen-y (get inst :y)))})
  (defer (do
           (mode/disable $B1 :test/idem-mode)
           (mode/disable $B1 :test/defer-mode)
           (put modes/registry :test/idem-mode nil)
           (put modes/registry :test/defer-mode nil))
    (assert (true? (mode/enable $B1 :test/idem-mode)))
    (mode/set-slot $B1 :test/idem-mode :x 77)
    (assert (true? (mode/enable $B1 :test/idem-mode)))
    (assert (= en-count 1))
    (assert (= (mode/slot $B1 :test/idem-mode :x) 77))
    (assert (true? (mode/enable $B1 :test/defer-mode {:defer-on-enable true})))
    (assert (= def-count 0))
    (mode/set-slot $B1 :test/defer-mode :y 99)
    (modes/run-on-enable $B1 :test/defer-mode)
    (and (= def-count 1)
         (= (mode/slot $B1 :test/defer-mode :seen-y) 99))))"

check "one-argument :on-enable and :on-disable callbacks keep working (custom and dialogue)" "(do
  (var seen-en nil)
  (var seen-dis nil)
  (defmode :test/one-arg-mode
    {:on-enable (fn [bid] (set seen-en bid))
     :on-disable (fn [bid] (set seen-dis bid))})
  (mode/enable $B1 :test/one-arg-mode)
  (mode/disable $B1 :test/one-arg-mode)
  (put modes/registry :test/one-arg-mode nil)
  (assert (= seen-en $B1))
  (assert (= seen-dis $B1))
  # Real 1-arg plugin mode: :dialogue-highlight-mode
  (def dbid (doc/lifecycle/open \"$DOC\"))
  (defer (buf/lifecycle/destroy dbid)
    (assert (true? (mode/enable dbid :dialogue-highlight-mode)))
    (assert (mode/active? dbid :dialogue-highlight-mode))
    (assert (table? (mode/instance dbid :dialogue-highlight-mode)))
    (assert (true? (mode/disable dbid :dialogue-highlight-mode)))
    (not (mode/active? dbid :dialogue-highlight-mode))))"

# ---------- M2-T2: Inheritance and derived modes ----------

check "derived mode inherits parent slots, local vars, keymap, priority, and mode/parents chain" "(do
  (def trace @[])
  (defvar test/drv-var-a :global-a \"drv a\" {:type :keyword})
  (defvar test/drv-var-b :global-b \"drv b\" {:type :keyword})
  (defmode :test/drv-base
    {:doc \"Base mode\"
     :priority 350
     :slots @{:rtl false :spread :single :zoom 1.0}
     :local-vars @{\"test/drv-var-a\" :base-a \"test/drv-var-b\" :base-b}
     :keymap @{\"a\" (fn [_ _] (array/push trace :base-a) true)
               \"b\" (fn [_ _] (array/push trace :base-b) true)
               \"g\" @{\"g\" (fn [_ _] (array/push trace :base-gg) true)
                     \"x\" (fn [_ _] (array/push trace :base-gx) true)
                     :_label \"+goto\"}}
     :on-enable (fn [_bid inst] (put inst :base-enabled true))})
  (define-derived-mode :test/drv-mid :test/drv-base \"Middle mode\"
    {:slots @{:rtl true}
     :local-vars @{\"test/drv-var-b\" :mid-b}
     :keymap @{\"b\" (fn [_ _] (array/push trace :mid-b) true)
               \"g\" @{\"x\" (fn [_ _] (array/push trace :mid-gx) true)}}})
  (define-derived-mode :test/drv-leaf :test/drv-mid \"Leaf mode\"
    {:slots @{:spread :double :leaf-only 42}
     :modeline \"LEAF\"}
    (parent)
    (put inst :leaf-body-ran true))
  (defer (do
           (mode/disable $B1 :test/drv-leaf)
           (put modes/registry :test/drv-leaf nil)
           (put modes/registry :test/drv-mid nil)
           (put modes/registry :test/drv-base nil))
    (assert (deep= (mode/parents :test/drv-base) @[]))
    (assert (deep= (mode/parents :test/drv-mid) @[:test/drv-base]))
    (assert (deep= (mode/parents :test/drv-leaf) @[:test/drv-mid :test/drv-base]))
    (assert (= (mode/priority :test/drv-leaf) 350))
    (mode/enable $B1 :test/drv-leaf)
    # Parent slots visible; child overrides win
    (assert (true? (mode/slot $B1 :test/drv-leaf :rtl)))
    (assert (= (mode/slot $B1 :test/drv-leaf :spread) :double))
    (assert (= (mode/slot $B1 :test/drv-leaf :zoom) 1.0))
    (assert (= (mode/slot $B1 :test/drv-leaf :leaf-only) 42))
    # Body ran as :on-enable and (parent) invoked parent's :on-enable
    (assert (true? (mode/slot $B1 :test/drv-leaf :base-enabled)))
    (assert (true? (mode/slot $B1 :test/drv-leaf :leaf-body-ran)))
    # Local vars inherited & child override wins
    (assert (= (context/with-buffer $B1 (var/get 'test/drv-var-a)) :base-a))
    (assert (= (context/with-buffer $B1 (var/get 'test/drv-var-b)) :mid-b))
    # Parent keymap bindings (including nested prefix) visible; child overrides win
    (assert (true? ((input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key \"a\" :capture? true}) :consumed)))
    (assert (true? ((input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key \"b\" :capture? true}) :consumed)))
    (assert (true? ((input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key \"g\" :capture? true}) :consumed)))
    (assert (true? ((input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key \"g\" :capture? true}) :consumed)))
    (assert (true? ((input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key \"g\" :capture? true}) :consumed)))
    (assert (true? ((input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key \"x\" :capture? true}) :consumed)))
    (deep= trace @[:base-a :mid-b :base-gg :mid-gx])))"

check "derived mode hook rule: inherit unoverridden hooks, replace same-named hooks, override priority" "(do
  (def hook-trace @[])
  (defmode :test/hk-parent
    {:priority 310
     :hooks @{:on-page-turn (fn [_bid pg] (array/push hook-trace [:parent-page pg]))
              :on-buf-switch (fn [_bid] (array/push hook-trace :parent-switch))}})
  (define-derived-mode :test/hk-child :test/hk-parent \"Derived hook override\"
    {:priority 450
     :hooks @{:on-page-turn (fn [_bid pg] (array/push hook-trace [:child-page pg]))}})
  (defer (do
           (mode/disable $B1 :test/hk-child)
           (put modes/registry :test/hk-child nil)
           (put modes/registry :test/hk-parent nil))
    (assert (= (mode/priority :test/hk-child) 450))
    (mode/enable $B1 :test/hk-child)
    (hook/run :on-page-turn $B1 9)
    (hook/run :on-buf-switch $B1)
    (deep= hook-trace @[[:child-page 9] :parent-switch])))"

# ---------- M2-T3: Explicit priority and removal of VISUAL special case ----------

if grep -q "visual-keymap-source" "$ROOT_DIR/runtime/input.janet"; then
    bad "runtime/input.janet still contains visual-keymap-source" "found in input.janet"
else
    pass "runtime/input.janet has no visual-keymap-source special case"
fi

check "built-in modes declare expected explicit priority bands" "(do
  (and (= (mode/priority :insert-mode) 1000)
       (= (mode/priority :visual-mode) 900)
       (= (mode/priority :caret-mode) 900)
       (= (mode/priority :repl-visual-mode) 900)
       (= (mode/priority :gallery-visual-mode) 900)
       (= (mode/priority :dialogue-highlight-mode) 400)
       (= (mode/priority :hint-mode) 400)
       (= (mode/priority :magnifier-mode) 400)
       (= (mode/priority :image-magnifier-mode) 400)
       (= (mode/priority :dark-mode) 400)
       (= (mode/priority :sepia-mode) 400)
       (= (mode/priority :pdf-mode) 300)
       (= (mode/priority :epub-mode) 300)
       (= (mode/priority :comic-mode) 300)
       (= (mode/priority :gallery-mode) 300)
       (= (mode/priority :image-mode) 300)
       (= (mode/priority :repl-mode) 300)
       (= (mode/priority :library-mode) 300)
       (= (mode/priority :log-mode) 300)
       (= (mode/priority :help-mode) 300)))"

check "priority ordering (insert > visual/caret > minor > document), tie breaking, and non-mutation of mode/list" "(do
  (def hits @[])
  (defmode :test/p-doc   {:priority 300 :keymap @{\"k\" (fn [_ _] (array/push hits :doc) true)}})
  (defmode :test/p-minor {:priority 400 :keymap @{\"k\" (fn [_ _] (array/push hits :minor) true)}})
  (defmode :test/p-tie-a {:priority 400 :keymap @{\"t\" (fn [_ _] (array/push hits :tie-a) true)}})
  (defmode :test/p-tie-b {:priority 400 :keymap @{\"t\" (fn [_ _] (array/push hits :tie-b) true)}})
  (defer (do
           (each m [:insert-mode :visual-mode :caret-mode :pdf-mode :test/p-doc :test/p-minor :test/p-tie-a :test/p-tie-b]
             (when (mode/active? $B1 m) (mode/disable $B1 m)))
           (each m [:test/p-doc :test/p-minor :test/p-tie-a :test/p-tie-b]
             (put modes/registry m nil)))
    # Enable minor first, then doc second: minor (400) still beats doc (300)
    (mode/enable $B1 :test/p-minor)
    (mode/enable $B1 :test/p-doc)
    # Historical newest-first mode/list order is preserved
    (assert (deep= (mode/list $B1) @[:test/p-doc :test/p-minor]))
    # Sorted order puts minor (400) ahead of doc (300) and is deterministic
    (def s1 (modes/sorted-active $B1))
    (def s2 (modes/sorted-active $B1))
    (assert (deep= s1 @[:test/p-minor :test/p-doc]))
    (assert (deep= s1 s2))
    (assert (deep= (mode/active-sorted $B1) s1))
    # mode/list was NOT mutated
    (assert (deep= (mode/list $B1) @[:test/p-doc :test/p-minor]))
    (input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key \"k\" :capture? true})
    (assert (deep= hits @[:minor]))
    # Ties break by most-recent enable order
    (mode/enable $B1 :test/p-tie-a)
    (mode/enable $B1 :test/p-tie-b)
    (input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key \"t\" :capture? true})
    (assert (deep= hits @[:minor :tie-b]))
    # Re-enabling :pdf-mode AFTER :visual-mode does NOT shadow VISUAL
    (mode/enable $B1 :visual-mode)
    (mode/enable $B1 :pdf-mode)
    (assert (= ((mode/list $B1) 0) :pdf-mode))
    (assert (= ((modes/sorted-active $B1) 0) :visual-mode))
    # 'j' is bound in both :visual-mode and :pdf-mode; VISUAL (900) wins without mutating doc
    (def j-res (input/handle {:frame $FID :pane $P1 :buf $B1 :view :document :key \"j\" :capture? true}))
    (assert (true? (j-res :consumed)))
    # 'a' is not in visual-keymap; visual :any returns false so it does not leak to :pdf-mode
    (def a-vis (input/handle {:frame $FID :pane $P1 :buf $B1 :view :document :key \"a\" :capture? true}))
    (assert (false? (a-vis :consumed)))
    # Insert mode (1000) beats visual (900) and receives printable keys
    (mode/enable $B1 :insert-mode)
    (assert (= ((modes/sorted-active $B1) 0) :insert-mode))
    (def a-ins (input/handle {:frame $FID :pane $P1 :buf $B1 :view :text :key \"a\" :capture? false}))
    (and (true? (a-ins :consumed))
         (= (a-ins :insert) \"a\"))))"

# ---------- M2-T4: Mode serialization and session restore ----------

check "mode/serialize-buffer and mode/restore-buffer round-trip JSON, skip transient/unknown modes, and enable ascending" "(do
  (def restore-order @[])
  (def seen-slots @{})
  (def en-counts @{:doc 0 :minor 0})
  (defmode :test/ser-doc
    {:priority 300
     :slots @{:rtl false :spread :single :zoom 1.0 :tmp \"transient\"}
     :serialize (fn [inst] @{:rtl (inst :rtl) :spread (inst :spread) :zoom (inst :zoom)})
     :on-enable (fn [_bid inst]
                  (put en-counts :doc (+ (en-counts :doc) 1))
                  (array/push restore-order :doc)
                  (put seen-slots :doc (table/clone inst)))})
  (defmode :test/ser-minor
    {:priority 400
     :slots @{:level 1 :ephemeral 0}
     :serialize (fn [inst] @{:level (inst :level)})
     :on-enable (fn [_bid inst]
                  (put en-counts :minor (+ (en-counts :minor) 1))
                  (array/push restore-order :minor)
                  (put seen-slots :minor (table/clone inst)))})
  (defmode :test/ser-nil
    {:priority 350
     :slots @{:a 1}
     :serialize (fn [_inst] nil)})
  (defmode :test/ser-none
    {:priority 360
     :slots @{:b 2}})
  (defer (do
           (each m [:test/ser-doc :test/ser-minor :test/ser-nil :test/ser-none]
             (when (mode/active? $B1 m) (mode/disable $B1 m))
             (put modes/registry m nil)))
    (mode/enable $B1 :test/ser-doc)
    (mode/enable $B1 :test/ser-minor)
    (mode/enable $B1 :test/ser-nil)
    (mode/enable $B1 :test/ser-none)
    (mode/set-slot $B1 :test/ser-doc :rtl true)
    (mode/set-slot $B1 :test/ser-doc :spread :double)
    (mode/set-slot $B1 :test/ser-doc :zoom 1.75)
    (mode/set-slot $B1 :test/ser-doc :tmp \"dirty\")
    (mode/set-slot $B1 :test/ser-minor :level 5)
    (def ser (mode/serialize-buffer $B1))
    # Only :test/ser-minor (400) and :test/ser-doc (300) serialize, in descending priority order
    (assert (= (length ser) 2))
    (assert (= ((ser 0) :mode) :test/ser-minor))
    (assert (= ((ser 1) :mode) :test/ser-doc))
    (assert (nil? (get-in ser [1 :slots :tmp])))
    # Round-trip through JSON and inject an unknown mode into versioned payload
    (def json-str (json/value/encode @{:v 1 :modes ser}))
    (def decoded (json/value/decode json-str))
    (array/push (decoded :modes) @{:v 1 :mode \"test/nonexistent-mode\" :slots @{:foo 1}})
    # Reset buffer state
    (each m [:test/ser-doc :test/ser-minor :test/ser-nil :test/ser-none]
      (mode/disable $B1 m))
    (array/clear restore-order)
    (put en-counts :doc 0)
    (put en-counts :minor 0)
    (def warns-before (length errors/warnings-log))
    (mode/restore-buffer $B1 decoded)
    (def new-warns (array/slice errors/warnings-log warns-before))
    (assert (some |(not (nil? (string/find \"test/nonexistent-mode\" $))) new-warns))
    # Ascending priority order: doc (300) before minor (400), on-enable called once each after slots restored
    (assert (deep= restore-order @[:doc :minor]))
    (assert (= (en-counts :doc) 1))
    (assert (= (en-counts :minor) 1))
    (assert (true? (get-in seen-slots [:doc :rtl])))
    (assert (= (get-in seen-slots [:doc :spread]) :double))
    (assert (= (get-in seen-slots [:doc :zoom]) 1.75))
    (assert (= (get-in seen-slots [:doc :tmp]) \"transient\"))
    (assert (= (get-in seen-slots [:minor :level]) 5))
    (assert (not (mode/active? $B1 :test/ser-nil)))
    (assert (not (mode/active? $B1 :test/ser-none)))
    (and (true? (mode/slot $B1 :test/ser-doc :rtl))
         (= (mode/slot $B1 :test/ser-doc :spread) :double)
         (= (mode/slot $B1 :test/ser-doc :zoom) 1.75)
         (= (mode/slot $B1 :test/ser-doc :tmp) \"transient\")
         (= (mode/slot $B1 :test/ser-minor :level) 5))))"

check "session/save and session/restore persist leaf :modes and run :on-enable after doc open and vars restore" "(do
  (defvar test/mode-sess-var \"unset\" \"session mode ordering var\" {:type :string :session true})
  (var sess-en-count 0)
  (var seen-doc-info nil)
  (var seen-sess-var nil)
  (defmode :test/sess-doc
    {:priority 310
     :slots @{:rtl false :spread :single :zoom 1.0 :scratch \"clean\"}
     :serialize (fn [inst] @{:rtl (inst :rtl) :spread (inst :spread) :zoom (inst :zoom)})
     :on-enable (fn [bid _inst]
                  (++ sess-en-count)
                  (set seen-doc-info (doc/state/info bid))
                  (set seen-sess-var (var/get 'test/mode-sess-var {:buffer bid})))})
  (defer (do
           (each b (buf/lifecycle/list)
             (when (mode/active? b :test/sess-doc) (mode/disable b :test/sess-doc)))
           (put modes/registry :test/sess-doc nil))
    (def p1 (frame/focus/pane $FID))
    (def dbid (doc/lifecycle/open \"$DOC\"))
    (pane/buffer/set p1 dbid)
    (var/set-local 'test/mode-sess-var \"from-session\" {:buffer dbid})
    (mode/enable dbid :test/sess-doc)
    (mode/set-slot dbid :test/sess-doc :rtl true)
    (mode/set-slot dbid :test/sess-doc :spread :double)
    (mode/set-slot dbid :test/sess-doc :zoom 2.25)
    (mode/set-slot dbid :test/sess-doc :scratch \"transient\")
    (session/save true)
    (def rows (db/sql/query \"SELECT payload FROM workspace_sessions WHERE name = 'default';\"))
    (assert (> (length rows) 0))
    (assert (not (nil? (string/find \"test/sess-doc\" ((rows 0) :payload)))))
    # Close doc buffer and restore session
    (pane/buffer/set p1 $B1)
    (buf/lifecycle/destroy dbid)
    (set sess-en-count 0)
    (set seen-doc-info nil)
    (set seen-sess-var nil)
    (assert (true? (session/restore true)))
    (def rp (frame/focus/pane $FID))
    (def rbid (pane/buffer/get rp))
    (assert (and (number? rbid) (not= rbid $B1) (= (buf/state/type rbid) :document)))
    (assert (= sess-en-count 1))
    (assert (not (nil? seen-doc-info)))
    (assert (= seen-sess-var \"from-session\"))
    (assert (true? (mode/active? rbid :test/sess-doc)))
    (and (true? (mode/slot rbid :test/sess-doc :rtl))
         (= (mode/slot rbid :test/sess-doc :spread) :double)
         (= (mode/slot rbid :test/sess-doc :zoom) 2.25)
         (= (mode/slot rbid :test/sess-doc :scratch) \"clean\"))))"

check "old session payloads without :modes still restore cleanly" "(do
  (defn strip-modes [node]
    (when (table? node)
      (put node :modes nil)
      (strip-modes (get node :first))
      (strip-modes (get node :second))))
  (def rows (db/sql/query \"SELECT payload FROM workspace_sessions WHERE name = 'default';\"))
  (assert (> (length rows) 0))
  (def snap (json/value/decode ((rows 0) :payload)))
  (each f (get snap :frames @[])
    (strip-modes (get f :tree)))
  (db/sql/exec \"UPDATE workspace_sessions SET payload = ?1 WHERE name = 'default';\"
               @[(json/value/encode snap)])
  (def rp0 (frame/focus/pane $FID))
  (def old-doc (pane/buffer/get rp0))
  (pane/buffer/set rp0 $B1)
  (when (and old-doc (not= old-doc $B1) (= (buf/state/type old-doc) :document))
    (buf/lifecycle/destroy old-doc))
  (def err-before (length errors/history))
  (assert (true? (session/restore true)))
  (def rp1 (frame/focus/pane $FID))
  (def rbid (pane/buffer/get rp1))
  (and (number? rbid)
       (= (buf/state/type rbid) :document)
       (= (var/get 'test/mode-sess-var {:buffer rbid}) \"from-session\")
       (= (length errors/history) err-before)))"

assert_alive "final"
exit "$FAILED"
