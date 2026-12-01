#!/usr/bin/env bash
# tests/test_policy_auto_rules.sh — M5 auto-rule engine, built-ins, and document activation.
# shellcheck disable=SC2034
UI_IPC_TAG="policy-auto-rules"
UI_IPC_REPORT_NAME="test_policy_auto_rules.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

DOC_PDF="$FIXTURES/sample.pdf"
DOC_EPUB="$FIXTURES/sample.epub"
DOC_CBZ="$FIXTURES/sample.cbz"
DOC_ENC="$FIXTURES/encrypted.pdf"
[[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 || fail "verso binary not executable: $BIN"
for f in "$DOC_PDF" "$DOC_EPUB" "$DOC_CBZ" "$DOC_ENC"; do
  [[ -f "$f" ]] || fail "missing fixture: $f"
done

start_daemon
ev '(ipc/open-default)' >/dev/null

SETUP=$(ev "(do
  (def fid (frame/window/current))
  (def p1 (frame/focus/pane fid))
  (pane/layout/close-others p1)
  (def b1 (buf/lifecycle/create :text {:title \"AR-B1\" :content \"one\"}))
  (def b2 (buf/lifecycle/create :text {:title \"AR-B2\" :content \"two\"}))
  (def b3 (buf/lifecycle/create :text {:title \"AR-B3\" :content \"three\"}))
  (pane/buffer/set p1 b1)
  (def p2 (pane/layout/split p1 :vertical b2))
  (pane/focus/id p1)
  (string fid \" \" p1 \" \" p2 \" \" b1 \" \" b2 \" \" b3))")
SETUP=$(unquote "$SETUP")
read -r FID P1 P2 B1 B2 B3 <<< "$SETUP"
for v in "$FID" "$P1" "$P2" "$B1" "$B2" "$B3"; do
  [[ "$v" =~ ^[0-9]+$ ]] || fail "setup returned invalid id: [$SETUP]"
done

# ---------- M5-T1: Auto-rule engine ----------

check "M5-T1: context derivation handles extensions, :reflowable -> :epub, and missing info without throwing" "(do
  (def c-nil (auto-rule/context nil))
  (assert (nil? (c-nil :kind)))
  (assert (deep= (c-nil :metadata) @{}))
  (assert (= (c-nil :path) \"\"))
  (def c-pdf (auto-rule/context $B1 \"/books/sicp.PDF\"))
  (assert (= (c-pdf :kind) :pdf))
  (def c-cbz (auto-rule/context $B1 \"/manga/vol1.cbz\"))
  (assert (= (c-cbz :kind) :comic))
  (def c-reflow (auto-rule/context $B1 @{:path \"/books/unknown\" :reflowable true}))
  (assert (= (c-reflow :kind) :epub))
  (assert (true? (c-reflow :reflowable)))
  (def c-img (auto-rule/context $B1 \"/pics/cover.png\"))
  (assert (= (c-img :kind) :image))
  true)"

check "M5-T1: match on :kind, path substring, and metadata; buffer-local options stay isolated" "(do
  (defmode :m5t1/kind-mode {:priority 310 :slots @{:tag :k}})
  (defmode :m5t1/path-mode {:priority 320 :slots @{:tag :p}})
  (defmode :m5t1/meta-mode {:priority 330 :slots @{:tag :m}})
  (auto-rule/define :m5t1/by-kind
    {:doc \"Match comic kind\"
     :priority 10
     :match (fn [c] (= (c :kind) :comic))
     :apply (fn [_b _c] {:modes @[:m5t1/kind-mode] :options @{:search/debounce-ms 350}})})
  (auto-rule/define :m5t1/by-path
    {:doc \"Match path substring\"
     :priority 20
     :match (fn [c] (not (nil? (string/find \"manga\" (string/ascii-lower (c :path))))))
     :apply (fn [_b _c] {:modes @[:m5t1/path-mode]})})
  (auto-rule/define :m5t1/by-meta
    {:doc \"Match metadata tag\"
     :priority 30
     :match (fn [c] (= (get-in c [:metadata :lang]) \"ja\"))
     :apply (fn [_b _c] {:modes @[:m5t1/meta-mode] :options @{:search/wrap false}})})
  (defer (do
           (mode/disable $B1 :m5t1/kind-mode)
           (mode/disable $B1 :m5t1/path-mode)
           (mode/disable $B1 :m5t1/meta-mode)
           (var/unset-local (config/opt-var-name :search/debounce-ms) {:buffer $B1})
           (var/unset-local (config/opt-var-name :search/wrap) {:buffer $B1})
           (auto-rule/remove :m5t1/by-kind)
           (auto-rule/remove :m5t1/by-path)
           (auto-rule/remove :m5t1/by-meta)
           (put modes/registry :m5t1/kind-mode nil)
           (put modes/registry :m5t1/path-mode nil)
           (put modes/registry :m5t1/meta-mode nil))
    (def res (auto-rule/run $B1 @{:path \"/library/Manga/one_piece.cbz\"
                                  :metadata @{:lang \"ja\"}}))
    (assert (deep= (map |($ :id) (res :matched)) @[:m5t1/by-meta :m5t1/by-path :m5t1/by-kind]))
    (assert (mode/active? $B1 :m5t1/kind-mode))
    (assert (mode/active? $B1 :m5t1/path-mode))
    (assert (mode/active? $B1 :m5t1/meta-mode))
    # Options are strictly buffer-local on B1, never global or B2
    (assert (= (get-opt-local :search/debounce-ms {:buffer $B1}) 350))
    (assert (false? (get-opt-local :search/wrap {:buffer $B1})))
    (assert (= (get-opt-local :search/debounce-ms {:buffer $B2}) 200))
    (assert (true? (get-opt-local :search/wrap {:buffer $B2})))
    (assert (= (get-opt-local :search/debounce-ms :global) 200))
    (assert (true? (get-opt-local :search/wrap :global)))
    (assert (= (context/with-buffer $B3 (get-opt :search/debounce-ms)) 200))
    (assert (true? (context/with-buffer $B3 (get-opt :search/wrap))))))"

check "M5-T1: priority order overrides options and registration order breaks ties" "(do
  (auto-rule/define :m5t1/tie-first
    {:priority 50
     :match (fn [c] (= (c :kind) :pdf))
     :apply (fn [_b _c] {:options @{:search/debounce-ms 511 :comic/disable-recolor false}})})
  (auto-rule/define :m5t1/tie-second
    {:priority 50
     :match (fn [c] (= (c :kind) :pdf))
     :apply (fn [_b _c] {:options @{:search/debounce-ms 522}})})
  (auto-rule/define :m5t1/high-prio
    {:priority 90
     :match (fn [c] (= (c :kind) :pdf))
     :apply (fn [_b _c] {:options @{:comic/disable-recolor true}})})
  (auto-rule/define :m5t1/nil-apply
    {:priority 75
     :match (fn [c] (= (c :kind) :pdf))
     :apply (fn [_b _c] nil)})
  (defer (do
           (var/unset-local (config/opt-var-name :search/debounce-ms) {:buffer $B1})
           (var/unset-local (config/opt-var-name :comic/disable-recolor) {:buffer $B1})
           (auto-rule/remove :m5t1/tie-first)
           (auto-rule/remove :m5t1/tie-second)
           (auto-rule/remove :m5t1/high-prio)
           (auto-rule/remove :m5t1/nil-apply))
    (def res (auto-rule/run $B1 @{:path \"/books/test.pdf\"}))
    (assert (deep= (map |($ :id) (res :matched))
                   @[:m5t1/high-prio :m5t1/nil-apply :m5t1/tie-first :m5t1/tie-second]))
    # Equal priority: later-registered overrides earlier (522 > 511)
    (assert (= (get-opt-local :search/debounce-ms {:buffer $B1}) 522))
    # Higher priority wins regardless of earlier lower-priority tie
    (assert (true? (get-opt-local :comic/disable-recolor {:buffer $B1})))
    # Global defaults untouched
    (assert (= (get-opt-local :search/debounce-ms :global) 200))
    (assert (true? (get-opt-local :comic/disable-recolor :global)))))"

check "M5-T1: throwing :match or :apply is contained and remaining rules still run" "(do
  (def hist-before (length errors/history))
  (auto-rule/define :m5t1/throw-match
    {:priority 100
     :match (fn [_c] (error \"boom-in-match\"))
     :apply (fn [_b _c] {:options @{:search/debounce-ms 999}})})
  (auto-rule/define :m5t1/throw-apply
    {:priority 90
     :match (fn [_c] true)
     :apply (fn [_b _c] (error \"boom-in-apply\"))})
  (auto-rule/define :m5t1/survivor
    {:priority 10
     :match (fn [_c] true)
     :apply (fn [_b _c] {:options @{:search/debounce-ms 777}})})
  (defer (do
           (var/unset-local (config/opt-var-name :search/debounce-ms) {:buffer $B1})
           (auto-rule/remove :m5t1/throw-match)
           (auto-rule/remove :m5t1/throw-apply)
           (auto-rule/remove :m5t1/survivor))
    (def res (auto-rule/run $B1 @{:path \"/tmp/doc.pdf\"}))
    (assert (= (get-opt-local :search/debounce-ms {:buffer $B1}) 777))
    (assert (deep= (map |($ :id) (res :matched)) @[:m5t1/throw-apply :m5t1/survivor]))
    (assert (>= (length errors/history) (+ hist-before 2)))))"

check "M5-T1: auto-rule/run twice is idempotent and preserves mode instances" "(do
  (defmode :m5t1/idem-a {:priority 310 :slots @{:hits 0}})
  (defmode :m5t1/idem-b {:priority 310 :slots @{:label \"ok\"}})
  (auto-rule/define :m5t1/idem
    {:priority 5
     :match (fn [c] (= (c :kind) :epub))
     :apply (fn [_b _c] {:modes @[:m5t1/idem-a :m5t1/idem-b]})})
  (defer (do
           (mode/disable $B1 :m5t1/idem-a)
           (mode/disable $B1 :m5t1/idem-b)
           (auto-rule/remove :m5t1/idem)
           (put modes/registry :m5t1/idem-a nil)
           (put modes/registry :m5t1/idem-b nil))
    (auto-rule/run $B1 @{:path \"/books/novel.epub\"})
    (def inst1 (mode/instance $B1 :m5t1/idem-a))
    (mode/set-slot $B1 :m5t1/idem-a :hits 42)
    (def len1 (length (mode/list $B1)))
    (auto-rule/run $B1 @{:path \"/books/novel.epub\"})
    (assert (= (length (mode/list $B1)) len1))
    (assert (= (mode/instance $B1 :m5t1/idem-a) inst1))
    (assert (= (mode/slot $B1 :m5t1/idem-a :hits) 42))
    (assert (= 1 (length (filter |(= $ :m5t1/idem-a) (mode/list $B1)))))
    (assert (= 1 (length (filter |(= $ :m5t1/idem-b) (mode/list $B1)))))))"

check "M5-T1: auto-rule/explain reports matched rules and final effects without mutating clean buffer" "(do
  (defmode :m5t1/exp-mode {:priority 310})
  (auto-rule/define :m5t1/exp-low
    {:doc \"low rule\"
     :priority 5
     :match (fn [c] (= (c :kind) :pdf))
     :apply (fn [_b _c] {:modes @[:m5t1/exp-mode] :options @{:search/debounce-ms 301 :search/wrap false}})})
  (auto-rule/define :m5t1/exp-high
    {:doc \"high rule\"
     :priority 15
     :match (fn [c] (= (c :kind) :pdf))
     :apply (fn [_b _c] {:options @{:search/debounce-ms 602}})})
  (defer (do
           (auto-rule/remove :m5t1/exp-low)
           (auto-rule/remove :m5t1/exp-high)
           (put modes/registry :m5t1/exp-mode nil))
    (def modes-before @[;(mode/list $B3)])
    (def exp (auto-rule/explain $B3 @{:path \"/books/clean.pdf\"}))
    (assert (deep= (map |($ :id) (exp :matched)) @[:m5t1/exp-high :m5t1/exp-low]))
    (assert (not (nil? (find |(= $ :m5t1/exp-mode) (exp :modes)))))
    (assert (= (get-in exp [:options :search/debounce-ms]) 602))
    (assert (false? (get-in exp [:options :search/wrap])))
    # Clean buffer B3 must not have been mutated
    (assert (deep= (mode/list $B3) modes-before))
    (assert (not (mode/active? $B3 :m5t1/exp-mode)))
    (assert (= (get-opt-local :search/debounce-ms {:buffer $B3}) 200))
    (assert (true? (get-opt-local :search/wrap {:buffer $B3})))))"

check "M5-T1: unknown mode and unknown option warn once per rule/key and skip safely" "(do
  (def warns-before (length errors/warnings-log))
  (auto-rule/define :m5t1/bad-targets
    {:priority 25
     :match (fn [_c] true)
     :apply (fn [_b _c]
              {:modes @[:m5t1/nonexistent-mode]
               :options @{:m5t1/nonexistent-opt 123
                          :search/debounce-ms 444}})})
  (defer (do
           (var/unset-local (config/opt-var-name :search/debounce-ms) {:buffer $B1})
           (auto-rule/remove :m5t1/bad-targets))
    (auto-rule/run $B1 @{:path \"/tmp/any.pdf\"})
    (assert (= (get-opt-local :search/debounce-ms {:buffer $B1}) 444))
    (def added1 (- (length errors/warnings-log) warns-before))
    (assert (= added1 2))
    (def recent (string/join (array/slice errors/warnings-log warns-before) \"\"))
    (assert (not (nil? (string/find \"m5t1/bad-targets\" recent))))
    (assert (not (nil? (string/find \"nonexistent-mode\" recent))))
    (assert (not (nil? (string/find \"nonexistent-opt\" recent))))
    # Second run does not spam duplicate warnings
    (auto-rule/run $B1 @{:path \"/tmp/any.pdf\"})
    (assert (= (length errors/warnings-log) (+ warns-before 2)))))"

check "M5-T1: list, describe, replace, remove, :needs-password skip, and snapshot/restore rollback" "(do
  (assert (false? (auto-rule/remove :m5t1/never-defined)))
  (auto-rule/define :m5t1/dup {:priority 12 :doc \"v1\" :match (fn [_] true) :apply (fn [_ _] nil)})
  (auto-rule/define :m5t1/dup {:priority 44 :doc \"v2\" :match (fn [_] true) :apply (fn [_ _] nil)})
  (defer (auto-rule/remove :m5t1/dup)
    (def d (auto-rule/describe :m5t1/dup))
    (assert (= (d :priority) 44))
    (assert (= (d :doc) \"v2\"))
    (def listed (auto-rule/list))
    (assert (= 1 (length (filter |(= ($ :id) :m5t1/dup) listed))))
    # Verify list sorted descending by priority
    (for i 0 (- (length listed) 1)
      (assert (>= ((listed i) :priority) ((listed (+ i 1)) :priority))))
    # :needs-password skips all rule evaluation
    (def locked-exp (auto-rule/explain $B1 @{:kind :pdf :info @{:kind :pdf :needs-password true}}))
    (assert (empty? (locked-exp :matched)))
    # Snapshot / restore rolls back registry changes cleanly
    (def snap (config/snapshot))
    (auto-rule/define :m5t1/temp-snap {:priority 1 :match (fn [_] true) :apply (fn [_ _] nil)})
    (auto-rule/remove :m5t1/dup)
    (assert (not (nil? (auto-rule/describe :m5t1/temp-snap))))
    (assert (nil? (auto-rule/describe :m5t1/dup)))
    (config/restore snap)
    (assert (nil? (auto-rule/describe :m5t1/temp-snap)))
    (assert (= (get (auto-rule/describe :m5t1/dup) :priority) 44))))"

assert_alive "m5-t1"
exit "$FAILED"
