#!/usr/bin/env bash
# tests/policy/test_decorations.sh — M2b decoration registry, hints, dialogue, and magnifier isolation.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-decorations"
UI_IPC_REPORT_NAME="test_decorations.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../support/ipc_harness.sh"

DOC="$FIXTURES/sample.pdf"
DOC_B="$FIXTURES/sample.cbz"
[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"
[[ -f "$DOC" ]] || fail "missing fixture: $DOC"
[[ -f "$DOC_B" ]] || fail "missing fixture: $DOC_B"

start_daemon
ev '(ipc/open-default)' >/dev/null

SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (pane/layout/close-others p1)
  (def d1 (doc/lifecycle/open \"${DOC//\"/\\\"}\"))
  (def d2 (doc/lifecycle/open \"${DOC_B//\"/\\\"}\"))
  (def tb (buf/lifecycle/create :text {:title \"DEC-TEXT\" :content \"plain\"}))
  (pane/buffer/set p1 d1)
  (def p2 (pane/layout/split p1 :vertical d2))
  (pane/focus/id p1)
  (string fid \" \" p1 \" \" p2 \" \" d1 \" \" d2 \" \" tb))")
SETUP=$(unquote "$SETUP")
read -r FID P1 P2 D1 D2 TB <<< "$SETUP"
for v in "$FID" "$P1" "$P2" "$D1" "$D2" "$TB"; do
    [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

# ---------- M2-T5: Decoration registry ----------

check "two providers on different layers compute ops in priority order (ties by id)" "(do
  (def eval-order @[])
  (decorations/register
    @{:id :test/dec-low
      :layer :test/layer-low
      :priority 20
      :scope :global
      :draw (fn [ctx]
              (array/push eval-order :test/dec-low)
              @[[:rect (ctx :page) 10 10 20 20 \"#ff000080\"]])})
  (decorations/register
    @{:id :test/dec-high-b
      :layer :test/layer-high-b
      :priority 100
      :scope :global
      :draw (fn [ctx]
              (array/push eval-order :test/dec-high-b)
              @[[:rect (ctx :page) 30 30 40 40 \"#00ff0080\"]])})
  (decorations/register
    @{:id :test/dec-high-a
      :layer :test/layer-high-a
      :priority 100
      :scope :global
      :draw (fn [ctx]
              (array/push eval-order :test/dec-high-a)
              @[[:rect (ctx :page) 50 50 60 60 \"#0000ff80\"]])})
  (defer (do
           (decorations/unregister :test/dec-low)
           (decorations/unregister :test/dec-high-b)
           (decorations/unregister :test/dec-high-a))
    (def provs (map |($ :id) (decorations/providers $D1)))
    (def idx-a (find-index |(= $ :test/dec-high-a) provs))
    (def idx-b (find-index |(= $ :test/dec-high-b) provs))
    (def idx-l (find-index |(= $ :test/dec-low) provs))
    (assert (and idx-a idx-b idx-l (< idx-a idx-b) (< idx-b idx-l)))
    (def res (decorations/compute $D1 1))
    (and (deep= eval-order @[:test/dec-high-a :test/dec-high-b :test/dec-low])
         (= (length (get res :test/layer-low)) 1)
         (= (length (get res :test/layer-high-a)) 1)
         (= (length (get res :test/layer-high-b)) 1))))"

check "duplicate provider id and duplicate layer ownership are rejected via errors/raise" "(do
  (decorations/register
    @{:id :test/dup-one
      :layer :test/dup-layer
      :draw (fn [_ctx] @[])})
  (defer (decorations/unregister :test/dup-one)
    (var dup-id-err nil)
    (var dup-layer-err nil)
    (try
      (decorations/register @{:id :test/dup-one :layer :test/other-layer :draw (fn [_] @[])})
      ([err _] (set dup-id-err err)))
    (try
      (decorations/register @{:id :test/dup-two :layer :test/dup-layer :draw (fn [_] @[])})
      ([err _] (set dup-layer-err err)))
    (and (table? dup-id-err)
         (= (dup-id-err :category) :decorations)
         (table? dup-layer-err)
         (= (dup-layer-err :category) :decorations)
         (nil? (get decorations/registry :test/dup-two)))))"

check "predicate false, nil draw, and :pages filter produce @[] for stale layer clearing" "(do
  (var allow true)
  (decorations/register
    @{:id :test/pred-prov
      :layer :test/pred-layer
      :predicate (fn [_ctx] allow)
      :pages (fn [ctx] (= (ctx :page) 1))
      :draw (fn [ctx] @[[:rect (ctx :page) 1 2 3 4 \"#112233ff\"]])})
  (decorations/register
    @{:id :test/nil-prov
      :layer :test/nil-layer
      :draw (fn [_ctx] nil)})
  (defer (do
           (decorations/unregister :test/pred-prov)
           (decorations/unregister :test/nil-prov))
    (def c1 (decorations/compute $D1 1))
    (assert (= (length (get c1 :test/pred-layer)) 1))
    (assert (deep= (get c1 :test/nil-layer) @[]))
    # Page 2 does not match :pages filter
    (def c2 (decorations/compute $D1 2))
    (assert (deep= (get c2 :test/pred-layer) @[]))
    # Predicate false yields @[] even on page 1
    (set allow false)
    (def c3 (decorations/compute $D1 1))
    (deep= (get c3 :test/pred-layer) @[])))"

check "buffer-scoped provider is removed on buffer close and unregister clears layer" "(do
  (def tmp-doc \"$TMP_ROOT/tmp_scope.pdf\")
  (spit tmp-doc (slurp \"${DOC//\"/\\\"}\"))
  (def dtmp (doc/lifecycle/open tmp-doc))
  (assert (not= dtmp $D1))
  (decorations/register
    @{:id :test/buf-scoped
      :layer :test/buf-layer
      :scope {:buffer dtmp}
      :draw (fn [ctx] @[[:rect (ctx :page) 0 0 10 10 \"#ffffff88\"]])})
  (assert (not (nil? (find |(= ($ :id) :test/buf-scoped) (decorations/providers dtmp)))))
  (assert (nil? (find |(= ($ :id) :test/buf-scoped) (decorations/providers $D1))))
  (assert (= (length (get (decorations/compute dtmp 1) :test/buf-layer)) 1))
  (buf/lifecycle/destroy dtmp)
  (assert (nil? (get decorations/registry :test/buf-scoped)))
  (assert (nil? (get decorations/layers :test/buf-layer)))
  # Safe on closed buffer and non-document buffer
  (assert (nil? (decorations/draw dtmp 1)))
  (assert (nil? (decorations/refresh dtmp)))
  (assert (nil? (decorations/draw $TB 1)))
  (assert (nil? (decorations/refresh $TB)))
  # Unregister removes global provider and frees its layer for reuse
  (decorations/register
    @{:id :test/unreg-prov
      :layer :test/unreg-layer
      :draw (fn [_ctx] @[[:rect 1 2 2 8 8 \"#abcdef88\"]])})
  (decorations/draw $D1 1)
  (assert (true? (decorations/unregister :test/unreg-prov)))
  (assert (false? (decorations/unregister :test/unreg-prov)))
  (assert (nil? (get decorations/registry :test/unreg-prov)))
  (assert (nil? (get decorations/layers :test/unreg-layer)))
  (decorations/register
    @{:id :test/unreg-reused
      :layer :test/unreg-layer
      :draw (fn [_ctx] @[])})
  (decorations/unregister :test/unreg-reused)
  true)"

check "on-opt-change refreshes only providers whose :invalidate returns true" "(do
  (var inv-draws 0)
  (var plain-draws 0)
  (decorations/register
    @{:id :test/opt-inv
      :layer :test/opt-inv-layer
      :invalidate (fn [_ctx ev] (and (= (ev :event) :opt-change) (= (ev :key) :test/dec-opt)))
      :draw (fn [_ctx] (++ inv-draws) @[])})
  (decorations/register
    @{:id :test/opt-plain
      :layer :test/opt-plain-layer
      :draw (fn [_ctx] (++ plain-draws) @[])})
  (defer (do
           (decorations/unregister :test/opt-inv)
           (decorations/unregister :test/opt-plain))
    (hook/run :on-opt-change :test/unrelated-opt 1)
    (assert (= inv-draws 0))
    (assert (= plain-draws 0))
    (hook/run :on-opt-change :test/dec-opt 2)
    (and (> inv-draws 0) (= plain-draws 0))))"

check "throwing provider does not break decorations/compute and logs once" "(do
  (decorations/register
    @{:id :test/boom-prov
      :layer :test/boom-layer
      :priority 90
      :draw (fn [_ctx] (error \"boom-decoration\"))})
  (decorations/register
    @{:id :test/ok-after-boom
      :layer :test/ok-after-boom-layer
      :priority 10
      :draw (fn [ctx] @[[:rect (ctx :page) 1 1 5 5 \"#00ff00ff\"]])})
  (defer (do
           (decorations/unregister :test/boom-prov)
           (decorations/unregister :test/ok-after-boom))
    (def err-before (length errors/history))
    (def c1 (decorations/compute $D1 1))
    (def c2 (decorations/compute $D1 1))
    (def c3 (decorations/compute $D1 1))
    (def err-after (length errors/history))
    (and (= (- err-after err-before) 1)
         (deep= (get c1 :test/boom-layer) @[])
         (deep= (get c2 :test/boom-layer) @[])
         (deep= (get c3 :test/boom-layer) @[])
         (= (length (get c1 :test/ok-after-boom-layer)) 1))))"

# ---------- M2-T6.1: Hints migration ----------

if grep -q "hint/state" "$ROOT_DIR/runtime/workspace/vim.janet"; then
    bad "runtime/vim.janet still references hint/state" "found hint/state in vim.janet"
else
    pass "runtime/vim.janet removed hint/state global"
fi

if grep -q "overlay/layer/draw.*:hints" "$ROOT_DIR/runtime/workspace/vim.janet"; then
    bad "runtime/vim.janet still draws :hints directly" "found direct overlay/layer/draw :hints"
else
    pass "runtime/vim.janet has no direct :hints overlay/layer/draw calls"
fi

check "hints: enable :hint-mode, set slots, compute :hints ops, filter prefix, isolate buffers, disable clears" "(do
  (assert (nil? (get (curenv) (quote hint/state))))
  (assert (not (nil? (get decorations/registry :hint-labels))))
  (assert (= (get decorations/layers :hints) :hint-labels))
  (mode/enable $D1 :hint-mode)
  (mode/enable $D2 :hint-mode)
  (defer (do
           (when (mode/active? $D1 :hint-mode) (mode/disable $D1 :hint-mode))
           (when (mode/active? $D2 :hint-mode) (mode/disable $D2 :hint-mode)))
    (mode/set-slot $D1 :hint-mode :ordered
      @[@{:page 1 :label \"a\" :link @{:bbox [10 20 30 40] :page 1}}
        @{:page 1 :label \"b\" :link @{:bbox [50 60 70 80] :page 1}}])
    (mode/set-slot $D1 :hint-mode :items
      @{\"a\" @{:page 1 :label \"a\" :link @{:bbox [10 20 30 40] :page 1}}
        \"b\" @{:page 1 :label \"b\" :link @{:bbox [50 60 70 80] :page 1}}})
    (mode/set-slot $D2 :hint-mode :ordered
      @[@{:page 1 :label \"z\" :link @{:bbox [1 1 5 5] :page 1}}])
    # Two links -> 2 rects + 2 labels = 4 ops on D1 page 1; D2 has 2 ops; D1 page 2 has 0 ops
    (def ops-d1 (get (decorations/compute $D1 1) :hints))
    (def ops-d1-p2 (get (decorations/compute $D1 2) :hints))
    (def ops-d2 (get (decorations/compute $D2 1) :hints))
    (assert (= (length ops-d1) 4))
    (assert (deep= ops-d1-p2 @[]))
    (assert (= (length ops-d2) 2))
    # Prefix filter narrows ops on D1 without touching D2
    (mode/set-slot $D1 :hint-mode :prefix \"a\")
    (assert (= (length (get (decorations/compute $D1 1) :hints)) 2))
    (assert (= (length (get (decorations/compute $D2 1) :hints)) 2))
    # Disabling :hint-mode clears :hints ops
    (mode/disable $D1 :hint-mode)
    (assert (deep= (get (decorations/compute $D1 1) :hints) @[]))
    (assert (= (length (get (decorations/compute $D2 1) :hints)) 2))
    true))"

check "hints: real hint/activate populates slots, computes :hints ops, and ESC clears" "(do
  (pane/focus/id $P1)
  (pane/buffer/set $P1 $D1)
  (commands/run \"hint/activate\")
  (assert (true? (mode/active? $D1 :hint-mode)))
  (def ordered (mode/slot $D1 :hint-mode :ordered))
  (assert (> (length ordered) 0))
  (def ops (get (decorations/compute $D1 1) :hints))
  (assert (> (length ops) 0))
  (dispatch-key $FID \"ESC\")
  (assert (not (mode/active? $D1 :hint-mode)))
  (deep= (get (decorations/compute $D1 1) :hints) @[]))"

# ---------- M2-T6.5: Dialogue migration ----------

if grep -q "overlay/layer/draw" "$ROOT_DIR/runtime/plugins/dialogue.janet"; then
    bad "runtime/plugins/dialogue.janet still calls overlay/layer/draw directly" "found direct overlay/layer/draw"
else
    pass "runtime/plugins/dialogue.janet has no direct overlay/layer/draw calls"
fi

check "dialogue: enable, refresh, compute :dialogue ops, toggle dim-narration, isolate buffers, disable clears" "(do
  (def prov (get decorations/registry :dialogue-highlight))
  (assert (not (nil? prov)))
  (assert (= (get decorations/layers :dialogue) :dialogue-highlight))
  (assert (true? ((prov :invalidate) nil {:event :opt-change :key :dialogue/dim-narration})))
  (assert (true? ((prov :invalidate) nil {:event :opt-change :key :dialogue/quote-pairs})))
  (assert (false? ((prov :invalidate) nil {:event :opt-change :key :ui/chrome/overlay-width})))
  (def orig-dim (get-opt :dialogue/dim-narration false))
  (defer (do
           (set-opt :dialogue/dim-narration orig-dim)
           (when (mode/active? $D1 :dialogue-highlight-mode)
             (mode/disable $D1 :dialogue-highlight-mode)))
    (set-opt :dialogue/dim-narration false)
    (mode/enable $D1 :dialogue-highlight-mode)
    (def span-cnt (dialogue/refresh $D1 1))
    (assert (and (number? span-cnt) (>= span-cnt 2)))
    (assert (= (mode/slot $D1 :dialogue-highlight-mode :page) 1))
    (assert (= (length (mode/slot $D1 :dialogue-highlight-mode :spans)) span-cnt))
    (def ops-plain (get (decorations/compute $D1 1) :dialogue))
    (assert (> (length ops-plain) 0))
    # D2 does not have :dialogue-highlight-mode active
    (assert (deep= (get (decorations/compute $D2 1) :dialogue) @[]))
    # Enabling narration dimming adds dimming rects
    (set-opt :dialogue/dim-narration true)
    (def ops-dim (get (decorations/compute $D1 1) :dialogue))
    (assert (> (length ops-dim) (length ops-plain)))
    (assert (true? (mode/slot $D1 :dialogue-highlight-mode :dim-narration)))
    # Disable clears :dialogue ops
    (mode/disable $D1 :dialogue-highlight-mode)
    (deep= (get (decorations/compute $D1 1) :dialogue) @[])))"

# ---------- M2-T6.4: Magnifier per-buffer verification (no plugin rewrite) ----------

check "magnifier: C++ lens activity is per-buffer while radius and zoom remain global options" "(do
  (def orig-zoom (get-opt-local :magnifier/zoom :global))
  (def orig-radius (get-opt-local :magnifier/radius :global))
  (pane/buffer/set $P1 $D1)
  (pane/buffer/set $P2 $D2)
  (defer (do
           (doc/magnifier/set $D1 false)
           (when (mode/active? $D1 :magnifier-mode) (mode/disable $D1 :magnifier-mode))
           (set-opt :magnifier/zoom orig-zoom)
           (set-opt :magnifier/radius orig-radius)
           (magnifier/sync-opts))
    (assert (false? (doc/magnifier/active? $D1)))
    (assert (false? (doc/magnifier/active? $D2)))
    (mode/enable $D1 :magnifier-mode)
    (doc/magnifier/set $D1 true)
    (assert (true? (doc/magnifier/active? $D1)))
    (assert (false? (doc/magnifier/active? $D2)))
    (assert (true? (mode/active? $D1 :magnifier-mode)))
    (assert (not (mode/active? $D2 :magnifier-mode)))
    # Changing radius/zoom uses global options, no per-buffer slots or local option vars
    (commands/run \"magnifier/zoom-in\")
    (commands/run \"magnifier/radius-up\")
    (def g-zoom (get-opt-local :magnifier/zoom :global))
    (def g-rad (get-opt-local :magnifier/radius :global))
    (assert (not= g-zoom orig-zoom))
    (assert (not= g-rad orig-radius))
    (assert (= (context/with-buffer $D1 (get-opt :magnifier/zoom)) g-zoom))
    (assert (= (context/with-buffer $D2 (get-opt :magnifier/zoom)) g-zoom))
    (assert (= (context/with-buffer $D1 (get-opt :magnifier/radius)) g-rad))
    (assert (= (context/with-buffer $D2 (get-opt :magnifier/radius)) g-rad))
    (assert (empty? (mode/slots $D1 :magnifier-mode)))
    (assert (nil? (get (var/buffer-table $D1) \"option/magnifier/zoom\")))
    (assert (nil? (get (var/buffer-table $D2) \"option/magnifier/zoom\")))
    (assert (nil? (get (var/buffer-table $D1) \"option/magnifier/radius\")))
    (assert (nil? (get (var/buffer-table $D2) \"option/magnifier/radius\")))
    # Disable on A; both A and B are false
    (doc/magnifier/set $D1 false)
    (mode/disable $D1 :magnifier-mode)
    (and (false? (doc/magnifier/active? $D1))
         (false? (doc/magnifier/active? $D2))
         (not (mode/active? $D1 :magnifier-mode)))))"

mkdir -p "$TMP_ROOT/img-singleton"
printf 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=' | base64 -d > "$TMP_ROOT/img-singleton/a.png"
cp "$TMP_ROOT/img-singleton/a.png" "$TMP_ROOT/img-singleton/b.png"

check "M2-T7: image viewer keeps a single *Gallery* and *Image* buffer across repeated opens" "(do
  (defn find-by-prefix [pfx]
    (filter |(string/has-prefix? pfx (or (try (buf/state/title $) ([_ _] \"\")) \"\"))
            (buf/lifecycle/list)))
  (pane/focus/id $P1)
  (defer (do
           (pane/buffer/set $P1 $D1)
           (each bid [;(find-by-prefix \"*Image*\") ;(find-by-prefix \"*Gallery*\")]
             (try (buf/lifecycle/destroy bid) ([_ _] nil))))
    (commands/run \"image/open\" \"$TMP_ROOT/img-singleton\")
    (def g1 (find-by-prefix \"*Gallery*\"))
    (commands/run \"image/open\" \"$TMP_ROOT/img-singleton\")
    (def g2 (find-by-prefix \"*Gallery*\"))
    (commands/run \"image/toggle\")
    (def i1 (find-by-prefix \"*Image*\"))
    (commands/run \"image/open\" \"$TMP_ROOT/img-singleton\")
    (def g3 (find-by-prefix \"*Gallery*\"))
    (def i2 (find-by-prefix \"*Image*\"))
    (and (= (length g1) 1)
         (deep= g1 g2)
         (deep= g1 g3)
         (= (length i1) 1)
         (deep= i1 i2))))"

assert_alive "final"
exit "$FAILED"
