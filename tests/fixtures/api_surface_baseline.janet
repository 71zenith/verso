# tests/fixtures/api_surface_baseline.janet
# Frozen baseline compatibility surface from 00-current-state.md §7.
# Verified separately by category in tests/api_surface_test.sh.

(def api-surface/macros
  ['defcmd 'defcmd-meta 'defmode 'define-theme])

(def api-surface/tables
  ['modes/global-map 'modes/overlay-map 'commands/registry 'config/options
   'config/groups 'hook/table 'selection/domains 'history/domains])

(def api-surface/functions
  [
   # Commands
   'commands/register 'commands/has-flag? 'commands/set-key-hint
   'commands/run 'commands/list
   # Modes
   'modes/register 'bind-global 'mode/enable 'mode/disable
   'mode/list 'mode/active? 'mode/toggle
   'modes/derive-key-hints 'modes/start-describe-key
   'modes/short-label 'modes/collect-bindings
   # Config
   'config/defgroup 'get-opt 'set-opt 'config/group-options
   'config/reset-group 'config/list-options 'config/reload
   'config/build-theme-css 'theme/register 'theme/palette 'theme/load
   # Hooks
   'hook/add 'hook/run 'hook/run-filter 'hook/list
   # Input
   'input/handle 'dispatch-key 'input/result 'input/reset
   'input/overlay-handler
   # Overlay native primitives
   'overlay/session/open 'overlay/session/close
   'overlay/state/open? 'overlay/state/get
   'overlay/items/set 'overlay/selection/move 'overlay/selection/activate
   # Open
   'open/register 'open/resolve
   # Selection
   'selection/table 'selection/state 'selection/start 'selection/move
   'selection/range 'selection/anchor 'selection/cursor 'selection/active?
   'selection/clear 'selection/register-visual 'selection/unregister-visual
   'selection/visual-handler? 'selection/register-caret
   'selection/unregister-caret 'selection/set-mode-fns
   'selection/caret-toggle 'selection/list-point-copy
   'selection/list-visual-copy 'selection/list-exit
   'selection/register-list-policy
   # History
   'history/push 'history/list 'history/recent 'history/payload
   'history/value 'history/cursor 'history/set-cursor
   'history/set-draft 'history/draft 'history/prev 'history/next
   'history/pop 'history/drop-oldest 'history/clear
   # Clipboard
   'clipboard/set 'clipboard/get 'clipboard/ring/record
   'clipboard/ring/list 'clipboard/copy
   # Buffer lifecycle close hook (buf/replacement is optional and tested dynamically)
   'buf/on-last-closed])

(def api-surface/commands
  ["analytics/open" "bookmark/add" "buf/kill" "buf/next" "buf/prev"
   "comix/download-only" "comix/open-url" "comix/search" "command-prompt"
   "completion/clear-search" "completion/open-all-buffers"
   "completion/open-bookmarks" "completion/open-buffers"
   "completion/open-clipboard-ring" "completion/open-recents"
   "completion/open-search" "completion/open-toc-jump"
   "completion/open-unified-switcher" "completion/search-next"
   "completion/search-prev" "config/reload" "copy" "describe/functions"
   "dialogue/toggle" "discord/toggle" "doc/fit-best" "doc/fit-content"
   "doc/fit-height" "doc/fit-width" "doc/goto-bottom" "doc/goto-top"
   "doc/next-chapter" "doc/next-page" "doc/prev-chapter" "doc/prev-page"
   "doc/recolor-dark" "doc/recolor-sepia" "doc/reload-active"
   "doc/scroll-down" "doc/scroll-half-down" "doc/scroll-half-up"
   "doc/scroll-left" "doc/scroll-right" "doc/scroll-up" "doc/zoom-in"
   "doc/zoom-out" "doc/zoom-reset" "eval/expression" "file/open-portal"
   "file/picker" "footnote/peek-at-point" "frame/new-window" "help/bindings"
   "help/describe-key" "hint/activate" "image/close" "image/fit"
   "image/fullscreen-toggle" "image/gallery-visual-copy"
   "image/gallery-visual-enter" "image/gallery-visual-exit"
   "image/info-toggle" "image/layout-toggle" "image/magnifier-down"
   "image/magnifier-left" "image/magnifier-right" "image/magnifier-toggle"
   "image/magnifier-up" "image/magnifier-zoom-in" "image/magnifier-zoom-out"
   "image/next" "image/ocr" "image/open" "image/pan-down" "image/pan-left"
   "image/pan-right" "image/pan-up" "image/picker" "image/prev"
   "image/toggle" "image/viewer-open" "image/visual-copy"
   "image/visual-enter" "image/visual-exit" "image/zoom-in" "image/zoom-out"
   "input/insert-mode" "input/normal-mode" "jump/back" "jump/forward"
   "library/clear-filter" "library/filter" "library/grid-mode" "library/open"
   "library/point-copy" "library/refresh" "library/toggle-view"
   "library/visual-copy" "library/visual-enter" "library/visual-exit"
   "log/close" "log/copy-all" "log/open" "log/point-copy" "log/visual-copy"
   "log/visual-enter" "log/visual-exit" "magnifier/disable"
   "magnifier/radius-down" "magnifier/radius-up" "magnifier/toggle"
   "magnifier/zoom-in" "magnifier/zoom-out" "ocr/run-document"
   "ocr/run-page" "ocr/run-region" "pane/close-current" "pane/focus-down"
   "pane/focus-left" "pane/focus-right" "pane/focus-up"
   "pane/layout/balance" "pane/layout/redo" "pane/layout/undo"
   "pane/maximize" "pane/resize-narrower" "pane/resize-shorter"
   "pane/resize-taller" "pane/resize-wider" "pane/split-horizontal"
   "pane/split-vertical" "pane/swap-down" "pane/swap-left" "pane/swap-right"
   "pane/swap-up" "popover/scroll-down" "popover/scroll-up"
   "repl/enter-insert" "repl/enter-visual" "repl/popup" "repl/toggle"
   "repl/visual-copy" "selection/caret-toggle" "session/restore"
   "session/save" "smart/peek-or-lookup" "theme/select" "tts/bake-book"
   "tts/bake-chapter" "tts/cast-editor" "tts/chapter-picker" "tts/clear"
   "tts/doctor" "tts/export" "tts/inspect" "tts/library" "tts/prev-chapter"
   "tts/rebake" "tts/recast" "tts/seek-back" "tts/seek-forward"
   "tts/speed-down" "tts/speed-up" "tts/status" "tts/stop" "tts/toggle-bar"
   "tts/toggle-play" "tts/voices" "ui/toggle-progress" "ui/toggle-toc"
   "ui/toggle-zen" "vim/exit-modes" "vim/toggle-caret" "welcome/open"
   "yomitan/download-defaults" "yomitan/download-prompt"
   "yomitan/import-file" "yomitan/lookup-at-point" "yomitan/lookup-prompt"])

(def api-surface/option-groups
  [:analytics :comic :comix :dialogue :discord :epub :file :image/viewer
   :keys :library :magnifier :ocr :repl :search :session :theme
   :theme/palette :tts :ui/chrome :ui/header :ui/hover :ui/navigation
   :ui/startup :ui/typography :yomitan])

(def api-surface/options
  [:analytics/default-pages-per-min :analytics/max-dwell-sec
   :analytics/min-dwell-sec :comic/default-fit-mode :comic/disable-recolor
   :comix/cache-dir :comix/chapter-limit :comix/download-dir
   :comix/parallelism :comix/retries :comix/search-limit
   :dialogue/dim-narration :dialogue/quote-pairs :discord/client-id
   :discord/idle-text :discord/rpc-enabled :discord/show-chapter
   :discord/show-page :discord/show-title :epub/custom-css
   :epub/font-family :epub/font-path :epub/font-size
   :epub/ignore-publisher-css :epub/line-height :epub/margin-x
   :epub/margin-y :epub/page-height :epub/page-width :epub/text-align
   :file/auto-reload :file/auto-reload-debounce-ms
   :image/viewer/cache-limit :image/viewer/default-dir
   :image/viewer/pan-step :image/viewer/zoom-step :keys/hints-delay-ms
   :library/path :magnifier/border-color :magnifier/border-width
   :magnifier/radius :magnifier/zoom :ocr/border-color :ocr/fill-color
   :ocr/language :ocr/min-drag :repl/height :repl/popup-ratio
   :repl/welcome-message :search/case-mode :search/debounce-ms
   :search/highlight-all :search/regex :search/wrap :session/auto-restore
   :session/save-debounce-ms :theme/dark-mode-contrast :theme/name
   :theme/palette/base00 :theme/palette/base01 :theme/palette/base02
   :theme/palette/base03 :theme/palette/base04 :theme/palette/base05
   :theme/palette/base06 :theme/palette/base07 :theme/palette/base08
   :theme/palette/base09 :theme/palette/base0A :theme/palette/base0B
   :theme/palette/base0C :theme/palette/base0D :theme/palette/base0E
   :theme/palette/base0F :theme/selection-color :tts/attribution-mode
   :tts/audio-dir :tts/baker-cmd :tts/db-path :tts/decision-endpoint
   :tts/decision-model :tts/default-speed :tts/dry-run :tts/engine
   :tts/force :tts/fresh-audio :tts/keep-attribution :tts/llm-endpoint
   :tts/llm-model :tts/model :tts/narrator-voice :tts/pause-dialogue-ms
   :tts/pause-paragraph-ms :tts/reuse-spans :tts/span-cache :tts/speed-cycle
   :tts/voice-pools :ui/chrome/bar-height :ui/chrome/icon-size
   :ui/chrome/meta-style :ui/chrome/overlay-width :ui/chrome/padding-scale
   :ui/chrome/sidebar-width :ui/header/line-format
   :ui/header/modeline-format :ui/header/progress-mode
   :ui/header/progress-ticks :ui/header/show-headerline
   :ui/header/show-modeline :ui/hover/delay-ms
   :ui/navigation/default-fit-mode :ui/navigation/move-screen-ratio
   :ui/navigation/scroll-step :ui/navigation/smooth-scroll
   :ui/navigation/wheel-zoom-on-cursor :ui/navigation/zen-fullscreen
   :ui/navigation/zoom-max :ui/navigation/zoom-min :ui/navigation/zoom-step
   :ui/startup/dashboard-accent-color :ui/startup/dashboard-username
   :ui/startup/view :ui/typography/font-mono :ui/typography/font-sans
   :ui/typography/size-hint :ui/typography/size-meta
   :ui/typography/size-text :yomitan/auto-download
   :yomitan/auto-script-route :yomitan/default-dicts :yomitan/dict-dir
   :yomitan/max-results])

# Every global binding except ["C-h"] (intentionally reserved for help prefix in M1-T8).
(def api-surface/global-bindings
  [[["C--"] "doc/zoom-out"]
   [["C-0"] "doc/zoom-reset"]
   [["C-="] "doc/zoom-in"]
   [["C-c"] "copy"]
   [["C-j"] "pane/focus-down"]
   [["C-k"] "pane/focus-up"]
   [["C-l"] "pane/focus-right"]
   [["C-n"] "popover/scroll-down"]
   [["C-p"] "popover/scroll-up"]
   [["C-w" "+"] "pane/resize-taller"]
   [["C-w" "-"] "pane/resize-shorter"]
   [["C-w" "<"] "pane/resize-narrower"]
   [["C-w" "="] "pane/layout/balance"]
   [["C-w" ">"] "pane/resize-wider"]
   [["C-w" "H"] "pane/swap-left"]
   [["C-w" "J"] "pane/swap-down"]
   [["C-w" "K"] "pane/swap-up"]
   [["C-w" "L"] "pane/swap-right"]
   [["C-w" "U"] "pane/layout/redo"]
   [["C-w" "c"] "pane/close-current"]
   [["C-w" "h"] "pane/focus-left"]
   [["C-w" "j"] "pane/focus-down"]
   [["C-w" "k"] "pane/focus-up"]
   [["C-w" "l"] "pane/focus-right"]
   [["C-w" "n"] "frame/new-window"]
   [["C-w" "o"] "pane/maximize"]
   [["C-w" "q"] "pane/close-current"]
   [["C-w" "s"] "pane/split-horizontal"]
   [["C-w" "u"] "pane/layout/undo"]
   [["C-w" "v"] "pane/split-vertical"]
   [["F11"] "ui/toggle-zen"]
   [["M-:"] "eval/expression"]
   [["M-DOWN"] "pane/resize-shorter"]
   [["M-LEFT"] "pane/resize-narrower"]
   [["M-RIGHT"] "pane/resize-wider"]
   [["M-UP"] "pane/resize-taller"]
   [["M-x"] "command-prompt"]
   [["SPC" ","] "completion/open-unified-switcher"]
   [["SPC" "/"] "completion/open-search"]
   [["SPC" ":"] "eval/expression"]
   [["SPC" "<"] "completion/open-all-buffers"]
   [["SPC" "Q" "r"] "session/restore"]
   [["SPC" "Q" "s"] "session/save"]
   [["SPC" "SPC"] "command-prompt"]
   [["SPC" "a" "+"] "tts/speed-up"]
   [["SPC" "a" "-"] "tts/speed-down"]
   [["SPC" "a" "B"] "tts/bake-book"]
   [["SPC" "a" "L"] "tts/library"]
   [["SPC" "a" "R"] "tts/recast"]
   [["SPC" "a" "S"] "tts/status"]
   [["SPC" "a" "V"] "tts/voices"]
   [["SPC" "a" "b"] "tts/bake-chapter"]
   [["SPC" "a" "c"] "tts/cast-editor"]
   [["SPC" "a" "d"] "tts/doctor"]
   [["SPC" "a" "e"] "tts/export"]
   [["SPC" "a" "h"] "tts/seek-back"]
   [["SPC" "a" "i"] "tts/inspect"]
   [["SPC" "a" "j"] "tts/chapter-picker"]
   [["SPC" "a" "l"] "tts/seek-forward"]
   [["SPC" "a" "p"] "tts/toggle-play"]
   [["SPC" "a" "r"] "tts/rebake"]
   [["SPC" "a" "s"] "tts/stop"]
   [["SPC" "a" "v"] "tts/toggle-bar"]
   [["SPC" "a" "x"] "tts/clear"]
   [["SPC" "b" "a"] "completion/open-all-buffers"]
   [["SPC" "b" "b"] "completion/open-buffers"]
   [["SPC" "b" "k"] "buf/kill"]
   [["SPC" "b" "n"] "buf/next"]
   [["SPC" "b" "p"] "buf/prev"]
   [["SPC" "b" "w"] "welcome/open"]
   [["SPC" "d" "D"] "yomitan/download-prompt"]
   [["SPC" "d" "O"] "ocr/run-document"]
   [["SPC" "d" "d"] "yomitan/lookup-at-point"]
   [["SPC" "d" "i"] "yomitan/import-file"]
   [["SPC" "d" "o"] "ocr/run-page"]
   [["SPC" "d" "r"] "ocr/run-region"]
   [["SPC" "d" "u"] "yomitan/download-defaults"]
   [["SPC" "f" "R"] "config/reload"]
   [["SPC" "f" "e"] "doc/reload-active"]
   [["SPC" "f" "f"] "file/open-portal"]
   [["SPC" "f" "g"] "library/grid-mode"]
   [["SPC" "f" "i"] "image/picker"]
   [["SPC" "f" "l"] "library/open"]
   [["SPC" "f" "p"] "file/picker"]
   [["SPC" "f" "r"] "completion/open-recents"]
   [["SPC" "h" "a"] "analytics/open"]
   [["SPC" "h" "b"] "help/bindings"]
   [["SPC" "h" "k"] "help/describe-key"]
   [["SPC" "h" "l"] "log/open"]
   [["SPC" "m" "d"] "comix/download-only"]
   [["SPC" "m" "o"] "comix/open-url"]
   [["SPC" "m" "s"] "comix/search"]
   [["SPC" "r" "b"] "repl/popup"]
   [["SPC" "r" "e"] "eval/expression"]
   [["SPC" "s" "b"] "completion/open-bookmarks"]
   [["SPC" "s" "c"] "completion/clear-search"]
   [["SPC" "s" "m"] "bookmark/add"]
   [["SPC" "s" "p"] "footnote/peek-at-point"]
   [["SPC" "s" "s"] "completion/open-search"]
   [["SPC" "s" "y"] "completion/open-clipboard-ring"]
   [["SPC" "t" "D"] "discord/toggle"]
   [["SPC" "t" "P"] "ui/toggle-progress"]
   [["SPC" "t" "c"] "theme/select"]
   [["SPC" "t" "d"] "doc/recolor-dark"]
   [["SPC" "t" "j"] "completion/open-toc-jump"]
   [["SPC" "t" "m"] "magnifier/toggle"]
   [["SPC" "t" "q"] "dialogue/toggle"]
   [["SPC" "t" "r"] "repl/toggle"]
   [["SPC" "t" "s"] "doc/recolor-sepia"]
   [["SPC" "t" "t"] "ui/toggle-toc"]
   [["SPC" "t" "z"] "ui/toggle-zen"]
   [["SPC" "w" "+"] "pane/resize-taller"]
   [["SPC" "w" "-"] "pane/resize-shorter"]
   [["SPC" "w" "<"] "pane/resize-narrower"]
   [["SPC" "w" "="] "pane/layout/balance"]
   [["SPC" "w" ">"] "pane/resize-wider"]
   [["SPC" "w" "C-r"] "pane/layout/redo"]
   [["SPC" "w" "H"] "pane/swap-left"]
   [["SPC" "w" "J"] "pane/swap-down"]
   [["SPC" "w" "K"] "pane/swap-up"]
   [["SPC" "w" "L"] "pane/swap-right"]
   [["SPC" "w" "U"] "pane/layout/redo"]
   [["SPC" "w" "c"] "pane/close-current"]
   [["SPC" "w" "h"] "pane/focus-left"]
   [["SPC" "w" "j"] "pane/focus-down"]
   [["SPC" "w" "k"] "pane/focus-up"]
   [["SPC" "w" "l"] "pane/focus-right"]
   [["SPC" "w" "n"] "frame/new-window"]
   [["SPC" "w" "o"] "pane/maximize"]
   [["SPC" "w" "q"] "pane/close-current"]
   [["SPC" "w" "s"] "pane/split-horizontal"]
   [["SPC" "w" "u"] "pane/layout/undo"]
   [["SPC" "w" "v"] "pane/split-vertical"]])
