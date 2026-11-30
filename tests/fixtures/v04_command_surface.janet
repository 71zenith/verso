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
