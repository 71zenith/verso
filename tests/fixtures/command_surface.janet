# Shared v0.4 command-surface / key-policy assertions.
# Spliced into a (do ...) form by both tests/test_core.cpp and
# tests/test_ipc_e2e.sh. Caller-specific assertions stay in the caller.
(each removed ["repl/toggle-window" "repl/toggle-pane" "repl/open-window" "repl/toggle-mode"
               "doc/copy-selection" "vim/copy-visual" "theme/load" "theme/rotate" "theme/toggle"
               "file/open-browser" "log/search-prompt" "log/search-next" "log/search-prev" "log/clear-search"]
  (assert (nil? (get commands/registry removed)) (string "Stale command registered: " removed)))
(each present ["repl/toggle" "repl/popup" "copy" "theme/select" "file/open-portal"
               "completion/open-unified-switcher" "completion/open-buffers" "completion/open-recents"
               "completion/open-bookmarks" "log/open" "log/copy-all"]
  (assert (get commands/registry present) (string "Missing command: " present)))
# Converted helpers remain callable but are no longer interactive commands.
(each helper [theme/load file/open-browser
              log/search-prompt log/search-next log/search-prev log/clear-search]
  (assert (function? helper)))
(assert (> (length (hook/list :on-cancel)) 0))
(assert (nil? (get config/options :auto-resize-on-window)))
# SPC leader reflects the trimmed command surface.
(assert (nil? (get-in leader-map ["t" "T"])))
(assert (= (get-in leader-map ["t" "c"]) "theme/select"))
(assert (= (get-in leader-map ["t" "r"]) "repl/toggle"))
(assert (= (get-in leader-map ["r" "b"]) "repl/popup"))
(assert (nil? (get-in leader-map ["f" "o"])))
(assert (= (get-in leader-map ["f" "f"]) "file/open-portal"))
# Emacs-era jargon is gone from public bindings.
(each stale ['doom-leader-map 'corfu-state 'marginalia-style 'which-key-map 'mx-state 'yank]
  (assert (nil? (get (curenv) stale)) (string "Stale jargon binding: " (string stale))))
# Registry metadata is the single source of truth: every entry carries :flags
# (default `{}`, the empty set) and :hint (default ""), so tests/plugins can
# query flags without reconstructing them from name strings.
(eachp [cname entry] commands/registry
  (assert (find |(= $ :flags) (keys entry)) (string "Missing :flags field on " cname))
  (assert (find |(= $ :hint) (keys entry)) (string "Missing :hint field on " cname)))
# Optional register opts are stored on the entry and mirrored to the legacy
# key-hints view; use an existing command and restore it so behavior is unchanged.
(def v04-meta-name "copy")
(def v04-meta-saved (get commands/registry v04-meta-name))
(def v04-meta-saved-hint (get commands/key-hints v04-meta-name))
(def v04-meta-flags {:safe true :v04-probe true})
(commands/register v04-meta-name "v04 metadata probe" (fn [] true)
                   {:module "v04-tests" :version "0.4" :flags v04-meta-flags :hint "V04"})
(def v04-meta-entry (get commands/registry v04-meta-name))
(assert (= (get v04-meta-entry :module) "v04-tests"))
(assert (= (get v04-meta-entry :version) "0.4"))
(assert (= (get v04-meta-entry :flags) v04-meta-flags))
(assert (commands/has-flag? v04-meta-name :v04-probe))
(assert (= (get commands/key-hints v04-meta-name) "V04"))
# commands/list surfaces the registry flags.
(def v04-meta-listed (find |(= ($ :id) v04-meta-name) (commands/list)))
(assert v04-meta-listed)
(assert (= (get v04-meta-listed :flags) v04-meta-flags))
# set-key-hint updates the authoritative registry entry, not just the view.
(commands/set-key-hint v04-meta-name "V04-updated")
(assert (= (get (get commands/registry v04-meta-name) :hint) "V04-updated"))
(assert (= (get commands/key-hints v04-meta-name) "V04-updated"))
# Restore the real command and hint: fixtures must not alter runtime behavior.
(put commands/registry v04-meta-name v04-meta-saved)
(put commands/key-hints v04-meta-name v04-meta-saved-hint)
