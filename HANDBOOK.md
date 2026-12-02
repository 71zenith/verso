# verso handbook

verso is a GTK4 document reader for PDF, EPUB and CBZ files. This guide describes the
current architecture and behavior: what the daemon owns, what Janet decides, what keys do,
and how to extend or test the system.

## 1. Overview and mental model

There is exactly one long-lived **daemon** per user socket. It owns the whole workspace:

- OS windows (`frame/*`), split trees (`pane/*`), buffers (`buf/*`) and their views.
- The Janet VM, its registries (options, commands, modes, hooks), all timers and file watches.
- SQLite state, GPU textures, the IPC server, and the worker pool.

Everything else is a **thin client**: `verso book.pdf`, `verso -e '...'` and desktop file
activation connect to the daemon's Unix socket, send one Janet expression, print the reply,
and exit. A client never builds a workspace of its own. If no daemon is listening, an
ordinary client spawns one in the background and waits for the socket; `--client` turns that
fallback into an error.

**Division of responsibility**

| Layer | Owns |
| --- | --- |
| C++ (`src/core`, `src/doc`, `src/ui`) | GTK widgets, MuPDF/CBZ backends, rendering, SQLite, IPC, worker threads, timers, textures, validated native primitives |
| Janet (`runtime/*.janet`, `runtime/plugins/*.janet`) | Options, commands, keymaps, modes, hooks, completion/ranking, sessions, policy, all "what should happen" decisions |
| Extensions (`src/ext/*.cpp`) | Native cfuns for HTTP, JSON, fuzzy matching, images, ZIP/Yomitan dictionaries, crypto/hash, file watching, portals, OCR, Discord, audio, processes |

C++ fires generic hooks (`:on-cancel`, `:on-page-turn`, `:on-doc-open`, `:on-selection`,
`:on-link-click`, …) with only key names and state flags. Key handling goes through one
dispatcher: C++ names the key and the focused context, Janet's `input/handle` decides what it
means (see §4). The same applies to rendering values: C++ rejects physically invalid geometry,
but option specs in Janet choose colors, zoom limits, paddings and font stacks.

## 2. Getting started

### Build, run, install

```sh
nix develop
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build -j$(nproc)
ctest --test-dir build --output-on-failure

./build/verso book.pdf
./build/verso -e '(buf/lifecycle/list)'
```

`nix develop` supplies GTK4, MuPDF, SQLite, libcurl, yyjson, libzip, xxhash, gdk-pixbuf,
graphene, OpenSSL, Tesseract/Leptonica and PulseAudio, and sets `TESSDATA_PREFIX`,
`VERSO_RUNTIME_DIR` and `LD_LIBRARY_PATH` for an in-tree build. `nix profile install .`
installs `verso`, the offline TTS baker `verso-bake`, a desktop entry, an icon, the runtime
Janet files and a user systemd unit (`verso --daemon`, `Type=forking`; exit code 2 from a
permanent runtime/init error suppresses restart loops).

### First config file

On first start verso writes a fully commented template to
`~/.config/verso/init.janet` (or `$XDG_CONFIG_HOME/verso/init.janet`) and loads it. A
broken config is reported to stderr but never prevents the daemon from starting. A minimal
config:

```janet
(set-opt :theme/name :sepia)
(set-opt :ui/startup/view :library)     # :welcome | :library | :session
```

Saving the file triggers a debounced hot reload (180 ms) via `fs/watch/set`. Use
`config/reload` (`SPC f R`) to reload explicitly.

### Paths and environment

| Path | Resolution |
| --- | --- |
| Runtime Janet dir | `VERSO_RUNTIME_DIR` if it contains `init.janet`; else `<exe>/runtime`, `<exe>/../runtime`, `<exe>/../share/verso/runtime`; then the compile-time source or install dir |
| Config | `$XDG_CONFIG_HOME/verso/init.janet`, else `~/.config/verso/init.janet`; override with `--init-file` |
| SQLite DB | `VERSO_DB_PATH`, else `$XDG_DATA_HOME/verso/verso.db`, else `~/.local/share/verso/verso.db` (WAL mode) |
| IPC socket | `$XDG_RUNTIME_DIR/verso.sock`, else `/tmp/verso-<uid>.sock`; override with `--socket` |
| Cover cache | `$XDG_CACHE_HOME/verso/covers/<doc-hash>.png` |
| TTS cache | `:tts/audio-dir` or `$XDG_CACHE_HOME/verso/tts/<doc-hash>/` |
| Yomitan dictionaries | `:yomitan/dict-dir`, default `$XDG_DATA_HOME/verso/yomitan` |

Useful test/escape-hatch environment variables: `VERSO_NO_AUTO_DOWNLOAD=1` (skip default
dictionary downloads), `VERSO_AUDIO_NULL=1` (no real audio device), `VERSO_TEST_MODE=1`
(exposes `test/*` cfuns).

## 3. Configuration

### Option groups

Options live in named groups registered with `config/defgroup`. Canonical storage keys are
compound keywords such as `:theme/palette/base0B`, `:ui/typography/size-text` and
`:image/viewer/zoom-step`; there are no aliases for the old flat names. A group spec carries
`:doc`, an `:options` map of leaf specs, an optional `:derive` function and an optional `:css`
map from CSS variable to a leaf or derived key. Each leaf spec declares `:default` and may
declare `:doc`, `:type` (`:bool`, `:int`, `:number`, `:string`, `:keyword`, `:color`, `:any`),
`:min`, `:max`, `:validate`, `:coerce`, `:css-format` and `:on-change`:

```janet
(config/defgroup :my
  {:doc "My feature"
   :options
   {:wrap {:default true :type :bool
           :doc "Wrap long lines in my view"
           :on-change (fn [v] (ui/notification/send :info (string "wrap=" v)))}}})

(set-opt :my/wrap false)        ; a compound leaf key
```

`set-opt` validates and coerces the value against its spec (`:type`, `:min`/`:max`,
`:validate`, `:coerce`) before storing it; a rejected value falls back to the declared
default. It then calls the leaf's `:on-change` and fires `:on-opt-change`. While the user init
file is being evaluated, callbacks are suppressed and recorded; they are fired once afterwards
by `config/apply-init-opts` (theme/CSS callbacks are skipped because the theme is loaded once,
after all options are applied).

`get-opt` takes a compound leaf key (with an optional fallback) or a group keyword, which
returns a snapshot table keyed by leaf name. `set-opt` also accepts a group keyword plus a
table of leaves for a bulk update; validation and callbacks run once per changed leaf.

```janet
(get-opt :theme/name :dark)                             ; value, default, or fallback
(get-opt :ui/typography)                                ; snapshot table of leaves
(set-opt :ui/typography {:size-text 18 :size-meta 18})  ; bulk update
(config/group-options :ui/typography)                   ; leaf → spec table
(config/reset-group :ui/typography)                     ; restore a group to defaults
(config/list-options)                                   ; [{:name :group :leaf :value :default :doc} ...]
```

### Themes and colors

Themes are Base16 palettes. Built-ins are `:dark`, `:light` and `:sepia`; custom themes use
`define-theme :name {...}` with Base16 slot names (`:base00`…`:base0F` inside the theme spec)
and `:recolor` (`:none`, `:dark`, `:sepia`). `theme/load` rebuilds CSS, recolors every document
buffer, fires `:on-theme-change`, and updates progress/sidebar/overlay sizing. `theme/select`
is the live preview picker (`SPC t c`).

User color overrides are **Base16 slots only** and apply only to the theme configured as the
default. They are leaves of the `:theme/palette` group, not bare slot keywords:

```janet
(set-opt :theme/name :dark)
(set-opt :theme/palette/base07 "#00afaf")   # #RRGGBB only; invalid values fall back
```

Other color-ish options behave the same way: `util/valid-css-color` and native hex parsing
accept `#RRGGBB` (and `#RRGGBBAA` where alpha is meaningful) and ignore anything else.
Document recoloring is GPU-based: `doc/recolor-dark`, `doc/recolor-sepia` (`C-r`, `SPC t d/s`)
toggle `:dark-mode`/`:sepia-mode` minor modes; `:theme/dark-mode-contrast` scales it. CBZ buffers
skip recoloring when `:comic/disable-recolor` is true.

### CSS-variable typography

`config/build-theme-css` emits only `:root` custom properties; structural rules live in
`src/ui/theme.css` and are compiled into the embedded fallback stylesheet at configure time.
It walks every registered group in `config/group-order`, reads that group's `:css` map, and
formats each referenced leaf (or derived key) with the spec's `:css-format` or a default based
on `:type`. `:theme/palette` is rendered from the active theme plus user overrides; `:derive`
supplies computed values such as the audio tokens and the spacing scale. The mapped variables
include:

- `:ui/typography/font-sans` → `--font-sans`, `:ui/typography/font-mono` → `--font-mono`
- `:ui/typography/size-text` / `:ui/typography/size-meta` / `:ui/typography/size-hint` →
  `--fs-text`, `--fs-meta`, `--fs-hint` (plus derived `--fs-counter`)
- `:ui/chrome/icon-size` → `--icon-size`, `:ui/chrome/bar-height` → `--bar-h`
- `:ui/chrome/padding-scale` → `--sp-1` … `--sp-54` (derived)

A bare font family name is quoted and given a generic fallback; stacks containing commas or
quotes are used verbatim. Changing any of these options reloads the theme CSS live. EPUB
reflow uses a separate builder: `config/build-epub-css` / `config/apply-epub-layout` turn
`:epub/font-family`, `:epub/font-size`, `:epub/font-path`, `:epub/line-height`,
`:epub/margin-x`, `:epub/margin-y`, `:epub/text-align`, `:epub/ignore-publisher-css` and
`:epub/custom-css` into injected layout CSS and call `doc/epub/layout-set`.

## 4. Keys and modes

### Defining modes

Modes are composable keymaps attached to a buffer. The newest enabled mode wins.

```janet
(defmode :my-mode
  {:keymap @{"g" @{"g" "doc/goto-top" :_label "+go"}
             "x" (fn [count key-str] ...)}
   :on-enable (fn [buf-id] ...)
   :on-disable (fn [buf-id] ...)
   :modeline "MY"})

(mode/enable bid :my-mode)
(mode/toggle bid :my-mode)
(mode/active? bid :my-mode)
```

`:keymap` values may be command names, functions `(fn [count key-str] ...)`, or nested
tables for prefixes. `:_label` labels a prefix in the key-hints popup. A `:any` entry acts
as a catch-all (used by `:hint-mode`). `bind-global` installs into the global map; the
`SPC` leader tree is a global prefix map, and key hints are derived from it.

### Dispatch — the `input/handle` contract

There is one key entry point. A window-level `GtkEventControllerKey` in `Frame::on_key_pressed`
(`src/ui/frame.cpp`) normalizes the key to a name and builds a context table:

```janet
{:frame <id> :pane <id> :buf <id> :view :document|:canvas|:list|:grid|:text|:repl
 :key "j" :capture? true|false :overlay? true|false :overlay-mode <keyword-or-nil>}
```

It calls `(input/handle ctx)` (`runtime/input.janet`) synchronously. The result is always
`{:consumed <bool> :insert <string-or-nil> :forward <bool>}`: C++ applies `:insert` to the
focused input surface first (overlay prompt, REPL editor or text buffer), then treats
`:consumed` as "handled"; if neither applies, the key falls through to GTK/IME as printable
input. No C++ readline/keybinding table remains (`src/ui/readline_keys.hpp` is gone) — C++
only names keys and supplies focus context, and every key-to-command decision lives in Janet.
`dispatch-key` is retained as a compatibility wrapper that builds the same context and returns
the `:consumed` flag.

Resolution order inside `input/handle` is: overlay map → active buffer modes (newest first) →
global map. Digits accumulate a count (clamped to 1…100) and are passed as the first argument
to functions; named commands are invoked that many times (when a prompting command is missing a
required argument and receives a prefix count `N`, it prompts once and executes `N` times with
the entered argument). A prefix match waits for the next key and shows a hints popup after
`:keys/hints-delay-ms` (default 280 ms). `M-x` opens the command prompt; `SPC` opens the leader
tree; `C-h` opens the help prefix (`C-h k` or `SPC h k` describes the next key sequence through
the same binding lookup).

ESC / C-g dismiss a visible completion first, then a popover, then a pending prefix or count;
this policy lives in `input/handle`. `input/normal-mode` also leaves insert mode. The legacy
`:on-cancel` hook still has a handler in `runtime/overlay.janet`, but live dismissal is driven
by `input/handle` and `Frame::handle_cancel_action` (which re-dispatches ESC through
`dispatch-key`).

### Core key maps

| Context | Keys |
| --- | --- |
| Documents | `h/j/k/l` scroll, `J/K` or `PGDN/PGUP` pages, `d/u`/`C-d/C-u` half screen, `[`/`]` chapters, `gg`/`G` first/last, `C-o/C-i` jump list, `+/-/0` zoom, `s/W/a/H/c` fit modes, `/` search, `n/N` next/prev match, `f/F/;` link hints, `v` caret, `y` copy, `m` magnifier, `g k` peek, `TAB` TOC, `C-r` recolor, `ESC` exit modes |
| Library / gallery | `h/j/k/l` and arrows move, `RET` open, `v` layout toggle, `/` filter, `[`/`]` sections, `gg/G/HOME/END` bounds, `d/u` half page, `C-f/C-b/PGDN/PGUP` full page |
| Image viewer | `h/j/k/l` pan, `+/-/0` zoom/fit, `n/N` next/prev image, `m` lens, `o` OCR, `q/ESC` back to gallery; gallery `g` layout, `q` close |
| REPL normal (`:repl-mode`) | `i`/`RET` insert, `h/l` cursor, `j/k` history, `0/$` line edges, `w/b` words, `A/I` append/insert, `v` transcript visual, `q` close |
| Insert (`:insert-mode`) | `ESC`/`C-g` dismiss completion or call `input/normal-mode`; `C-a/C-e/C-b/C-f`, `C-d`, `C-h` (backspace), `C-k/C-u` line editing; `TAB`/`S-TAB` completion; `UP`/`DOWN`/`C-p`/`C-n` completion or history; `PGUP`/`PGDN` scroll; `C-l` clear display |
| Global | `C-h c/f/v/o/m/h/k/b/w/a/e` help prefix, `C-w v/s/h/j/k/l/H/J/K/L/…` and `SPC w` pane/window tree, `M-RIGHT/LEFT/UP/DOWN` resize, `C-=` zoom in, `C--` out, `C-0` reset, `C-c` copy, `F11` zen, `M-x` commands, `M-:` eval |

`:insert-mode` is a real buffer mode defined with `defmode` in `runtime/modes.janet`; its
catch-all `:any` binding inserts printable characters through the dispatcher's `:insert`
result. `input/insert-mode` enables it and switches to passthrough; `input/normal-mode`
disables it (and `:repl-visual-mode`) and returns to capture. The native `input/mode
:capture|:passthrough` switch only describes that state — it no longer decides key meaning.
Zen mode (`F11`, `SPC t z`) hides chrome and optionally fullscreens, with per-frame state saved
and restored.

## 5. Core workflows

### Opening documents and arranging the workspace

```janet
(verso/open-path "/path/book.pdf")   ; dedupes, restores page/zoom, prompts for PDF passwords
(frame/window/new {:title "Book" :buf bid})
(pane/layout/split pid :horizontal nil 0.5)
(pane/buffer/set pid bid)
```

`ipc/open-files` calls `verso/open-path` for each CLI file and attaches each buffer to the
current pane, creating a window if none exists. Encrypted PDFs produce a `:needs-password`
status and a `:password` overlay; `doc/security/unlock` retries in place.

Commands: `pane/split-horizontal`, `pane/split-vertical`, `pane/close-current`,
`pane/maximize`, `pane/focus-left/down/up/right`, `pane/swap-*`, `pane/resize-*`,
`pane/layout/balance`, `pane/layout/undo/redo`, `frame/new-window`, `buf/next/prev`,
`buf/kill`. Layout serialization (`frame/layout/serialize`) is the basis of sessions.

### Reading, search, TOC, bookmarks

`(doc/state/info bid)` returns `:kind` (`:pdf`, `:epub`, `:comic`), `:page`, `:pages`,
`:zoom`, `:recolor`, `:reflowable`, `:path`, `:title`, `:viewport-h`, etc. Navigation uses
`doc/navigation/goto`, `doc/navigation/scroll`, `doc/zoom/set` and `doc/view/fit` with
`:best-fit`, `:fit-width`, `:fit-height`, `:fit-content` or `:original`. View limits come
from `:ui/navigation/zoom-min`/`:ui/navigation/zoom-max`/`:ui/navigation/zoom-step`/`:ui/navigation/default-fit-mode`; smooth scrolling is enabled
by `:ui/navigation/smooth-scroll`.

`completion/open-search` (`/`, `SPC s s`) runs a debounced (`:search/debounce-ms`) search via
`doc/search/run`, groups hits by chapter, highlights all matches with an overlay layer and
previews on highlight; `n`/`N` use `:search/wrap`, `:search/case-mode` and `:search/regex`.
`SPC t t` toggles the TOC sidebar; `SPC t j` opens the TOC jump picker with preview;
`[`/`]` step chapters. `bookmark/add` (`SPC s m`) stores a titled bookmark at the current
page; `completion/open-bookmarks` (`SPC s b`) lists them.

Selection is explicit: mouse drag stores a selection in state but never touches the
clipboard. `v` cycles CARET → VISUAL → off; `h/j/k/l/w/b/0/$` move the character cursor and
`y` (or `C-c`) copies via `clipboard/record`, which also records the text in the clipboard
ring.

### Sessions, recents and library

Document progress is keyed by `util/doc-hash` (XXH3 of resolved path + size + mtime) in
`documents`, `sessions`, `bookmarks`, `clipboard_ring`, `library_books` and `library_fts`.
The whole frame/pane tree is saved as JSON in `workspace_sessions` (debounced by
`:session/save-debounce-ms`, flushed on quit); `:session/auto-restore` or
`:ui/startup/view :session` restores it at daemon start. `session/save` / `session/restore`
are available under `SPC Q`.

`completion/open-recents` (`SPC f r`) browses recent documents; `SPC ,` is the unified
switcher (`b` buffers, `r` recents, `m` bookmarks; all by default). Picker ranking combines
orderless matching with SQLite frecency (`completion_history`).

The `*Library*` buffer is a `:grid` buffer grouped by series with cached cover thumbnails.
`library/open` (`SPC f l`), `library/refresh`, `library/toggle-view`, `library/filter`,
`library/clear-filter`. Calibre metadata is read from `metadata.db` under the directory set by
`:library/path` with an `ATTACH DATABASE` query (`calibre/load-library`) and merged into the
local catalog;
series index controls ordering.

### Links and footnotes

`hint/activate` (`f`, `F`, `;`) labels visible links with `asdfghjklqwertyuiopzxcvbnm` and
follows typed prefixes; external URIs go through `portal/uri/open`. A single click on an
internal link peeks the target via `footnote/peek-link` (rendered PDF region or extracted
EPUB text); double-click jumps. `footnote/peek-at-point` is `SPC s p`, and `g k`
(`smart/peek-or-lookup`) peeks a link or falls back to Yomitan. `:dialogue/quote-pairs`
drives the `:dialogue-highlight-mode` minor mode (`SPC t q`) that highlights quoted speech
and can dim narration.

## 6. REPL

`repl/toggle` (`SPC t r`) opens or reuses one `*REPL*` `:repl` buffer in the current pane;
`repl/popup` (`SPC r b`) shows it in a pane below with ratio `:repl/popup-ratio`. Its view is
a `LispReadReplView` per buffer (see *How views are drawn*), backed by the buffer's
`EditorModel`. Both normal and insert key policies are Janet `defmode`s driven by the single
`input/handle` dispatcher: there is no `:repl-key` hook and no C++ REPL keymap.

| Mode | Keys |
| --- | --- |
| `:repl-mode` (normal) | `i` / `RET` enter insert via `repl/enter-insert`; `h`/`l` char; `j`/`k` history; `0`/`$` line edges; `w`/`b` word motions; `A`/`I` append/insert at edge; `v` transcript visual; `q` close |
| `:insert-mode` (insert) | `ESC`/`C-g` dismiss suggestions first, otherwise `input/normal-mode`; `TAB`/`S-TAB` show or move completion; `RET` accept completion or submit; `UP`/`DOWN` and `C-p`/`C-n` completion or history; `PGUP`/`PGDN` scroll history; `C-l` clear display |

Command history is persisted in SQLite (`history_events`; the legacy `repl_history` table is
migrated on startup) and loaded per frame into the `repl/history/*` cfuns; `EditorModel` also
keeps a per-buffer history exposed as
`editor/history/push` and `editor/history/move`. The single `history/*` service in
`runtime/history.janet` is now imported and initialized at startup (see §13): new history
state goes into its `history_events` table, while the `repl/history/*` cfuns remain as
wrappers for the live entry/transcript. Do not add another independent store. Completion
draws from the root environment, registered commands and the compound option keys in
`config/options`
(`:theme/name`, `:ui/typography/size-text`, …); exact prefix matches rank ahead of substring
matches. Useful exploration:

```janet
(describe/functions "buf/")       ; or any prefix
(config/list-options)
(commands/list "doc/")
(hook/list :on-page-turn)
(repl/pp (state/current))
```

`eval/expression` (`M-:`, `SPC :`, `SPC r e`) is a one-shot overlay evaluator with the same
completion and shared history; results appear both as a toast and in REPL output. Native
cfuns for REPL internals live under `repl/*` (cursor, history, output, input, display).

## 7. Image viewer and gallery

The image viewer is implemented with two buffers: a `:grid` `*Gallery*` and a `:canvas`
`*Image*`. Supported extensions: png, webp, jpg/jpeg, gif, bmp, tif/tiff, avif.

| Command | Effect |
| --- | --- |
| `(image/open &opt path)` / `(image/viewer-open &opt path)` | Open a file or scan a directory into a gallery; no argument uses `:image/viewer/default-dir` or the unified switcher |
| `image/toggle` | Switch between gallery and full image view (`q`/`ESC` in image mode) |
| `image/next`, `image/prev` | Step through the gallery (`n`/`N` in image mode) |
| `image/zoom-in`, `image/zoom-out`, `image/fit` | Zoom by `:image/viewer/zoom-step`, clamp 0.05…8; fit to viewport (`+`/`-`/`0`) |
| `image/pan-left/right/up/down` | Pan by `:image/viewer/pan-step` pixels (`h/j/k/l` in image mode) |
| `image/layout-toggle` | Sectioned grid ↔ sectioned list (`g` in gallery) |
| `image/magnifier-toggle` | Whole-image zoom lens (`m`) |
| `image/ocr` | OCR the current file with `:ocr/language`, copy text, report word/char counts (`o`) |
| `image/close` | Destroy gallery and image buffers and free textures (`q` in gallery) |

Images decode off-thread through `img/texture/load`, which passes a texture id and
`{:w :h}` to a main-loop callback. Janet keeps an LRU of at most `:image/viewer/cache-limit`
(24) textures, never evicting the one on screen, and uses a generation counter plus a
`zoom-pending` flag so late async loads cannot overwrite a zoom or a closed gallery. Every
texture must be released with `img/texture/free`; `image/close` and the `:on-doc-close` hook
do this.

The canvas renderer supports `clear`, `rect`, `roundedrect`, `border`, `line`, `text`, `image`
and Pango markup. The image magnifier is drawn as a centered rounded rectangle with a
second, larger image draw plus a border: it magnifies the current pan focus, **not** the
mouse position, because the canvas view has no pointer-following lens.
`:magnifier/radius`, `:magnifier/zoom`, `:magnifier/border-width` and
`:magnifier/border-color` apply to the document magnifier; the image lens uses its own fixed
geometry.

## 8. Other features

### TTS read-along and mini player

Audio is baked offline and played back in the daemon:

1. `tts/bake-chapter` (`SPC a b`) or `tts/bake-book` (`SPC a B`) writes a JSON manifest and
   spawns `verso-bake` (`:tts/baker-cmd`) through `proc/lines/spawn`.
2. The baker emits JSON lines (`progress`, `log`, `done`, `error`); the daemon imports the
   aligned audio, `tts_cast`, `tts_chapters` and `tts_words` rows transactionally.
3. `tts/toggle-play` (`SPC a p`) loads baked audio for the current chapter and plays it with
   miniaudio. Word bboxes are drawn on a `:tts` overlay layer while a 30 ms timer keeps the
   highlight, auto-scroll and audio bar in sync. Each speaker gets a cast color.

Other commands: `tts/stop`, `tts/seek-back`/`seek-forward` (±10 s),
`tts/speed-up`/`speed-down`, `tts/prev-chapter`, `tts/chapter-picker`,
`tts/toggle-bar`, `tts/cast-editor` (voice/speed/color/rename/lock), `tts/rebake`,
`tts/recast`, `tts/inspect`, `tts/export`, `tts/voices`, `tts/status`, `tts/library`,
`tts/doctor`, `tts/clear`. All baker subcommands run through the job/process layer and log to
`*Logs*`.

### OCR, dictionaries, magnifier, presence

- **OCR** (`ocr/page/run`, `ocr/region/run`, `ocr/document/run`, `ocr/file/run`; `SPC d o/r/O`)
  uses Tesseract + Leptonica off-thread. Results are copied to the clipboard, shown in a
  popover, or indexed into SQLite FTS5. Region selection is interactive with
  `:ocr/min-drag` and fill/border colors.
- **Yomitan** imports `.zip` dictionaries (`yomitan/import-file`, `yomitan/download-prompt`,
  `yomitan/download-defaults`) into SQLite, routes Latin vs CJK lookups with inflections, and
  shows a Base16 popover. Hover and `g k` / `SPC d d` trigger lookups;
  `:yomitan/auto-download` and `VERSO_NO_AUTO_DOWNLOAD` control startup downloads.
- **Magnifier** (`m`, `SPC t m`) is a circular document lens; `+/-` zoom and `[/]` radius in
  `:magnifier-mode`.
- **Discord Rich Presence** is opt-in (`:discord/rpc-enabled`, `:discord/client-id`); the
  native extension connects to the local Discord RPC socket and syncs title, chapter and page
  on document/buffer/page hooks with backoff and reconnect.
- **Portal** integration provides `portal/file/open` (native GDBus FileChooser with in-app
  browser fallback) and `portal/uri/open` (OpenURI or `xdg-open` fallback); both are used by
  `file/open-portal` and external links.
- **Comix** (`SPC m s/o/d`) searches comix.to and opens or downloads chapters as CBZ using
  HTTP, crypto and ZIP extensions.
- **Analytics** records filtered page dwells in `page_events`/`book_stats` and draws a
  Base16 canvas dashboard (`analytics/open`, `SPC h a`) with KPIs, activity calendar, time of
  day and dwell histograms. **Logs** are a colorized `*Logs*` buffer (`log/open`, `SPC h l`)
  with vim-style scrolling/search and `log/copy-all`.

## 9. IPC and CLI reference

```
Usage: verso [OPTIONS] [FILES...]
  --daemon                Start the IPC server in the background
  --restart               Stop running daemon (if any) and start a fresh one
  --stop                  Stop the running daemon gracefully
  --status                Check whether daemon is running on --socket
  --init-file <path>      Load alternate init.janet config file
  -q, --no-init           Start without creating or loading user init.janet
  --debug-init            Print Janet stack trace if init.janet fails
  --check-config          Validate config policy, print report, and exit
  --json                  Emit JSON report when combined with --check-config
  -e, --eval <expr>       Evaluate Janet S-expression
  --socket <path>         Unix domain socket path
  --client                Fail instead of spawning daemon when unreachable
  --version               Print version and exit
  -h, --help              Show this help
```

`--config <path>` is accepted as an alias of `--init-file` but is not shown in `--help`.
`-q` / `--no-init` skips creating and loading `init.janet` as well as `<config-dir>/lisp`
setup and load-path watching, applying defaults cleanly via `config/finalize`.
`--debug-init` sets `config/debug-init` so init evaluation failures print a full Janet stack
trace to stderr and open `*Warnings*` when a frame exists. `--check-config` (optionally
paired with `--json`) runs in-process before binding the IPC socket, running
`on-daemon-start`, or opening any window: it evaluates the target init file (capturing any
syntax/load errors), runs `config/check`, prints the formatted `:text` or single-line `:json`
report to stderr via `config/format-check`, and exits with code `0` when `:ok` is true, `1`
when any `:error` is found, or `2` on a fatal runtime startup error.
`--daemon`, `--restart` and `--stop` are handled before any launch decision; `--client`
cannot be combined with `--daemon`/`--restart`. `--daemon-child` is the internal detached
daemon mode. A bare first argument of `restart`, `stop` or `status` is also accepted when it
is not an existing file (so a file literally named `status` still opens as a document).

Client behavior:

- With `-e`, send the expression wrapped in `(do (ipc/set-activation-token "...") <expr>)`
  when `XDG_ACTIVATION_TOKEN` is set; otherwise send the expression as-is.
- With files, send `(ipc/open-files @["/abs/path" ...] "<token>")`.
- With neither, send `(ipc/open-default "<token>")`, which focuses the current window or
  restores a session / opens `:ui/startup/view`.
- The server evaluates the payload in the daemon's root Janet environment and replies with
  the formatted value plus a newline, or `ERROR: <message>` on stderr with exit code 1.

The daemon forks into its own session with stdio detached; startup stderr is captured in a
0600 temp log and replayed to the caller if the daemon exits before binding. Stale sockets
(`ECONNREFUSED`/`ENOENT`) are unlinked before bind; a live listener refuses a second daemon.
Requests are capped at 1 MiB and replies at 64 MiB. `--status` probes with `:ok`; `--stop`
and `--restart` send `(ipc/daemon/quit)` and wait for the socket to disappear.

Native IPC cfuns are minimal by design: `(ipc/daemon/quit)`,
`(ipc/activation/token-set tok)`. Everything else is ordinary Janet evaluated over the
socket, so the same commands work interactively in the REPL and from the shell:

```sh
verso -e '(frame/window/list)'
verso -e '(config/list-options)'
verso -e '(commands/list "image/")'
```

## 10. How views are drawn

verso has four display paths. Document, canvas and REPL buffers get custom `GtkWidget`s with
a `snapshot()` method; the document and canvas views draw their own content, while the REPL
view's `snapshot()` only forwards to its stock child widgets, so it has no draw-op list or
tiles. List/grid buffers get a custom `GtkBox` that composes stock GTK list widgets. Knowing
which path a buffer uses tells you where to look when changing rendering, invalidation or key
handling. The widget for a buffer is chosen by its `BufType` when a pane builds its content.

### Document buffers → `LispReadDocView` (`src/doc/doc_view.cpp`)

A document buffer owns `buf->doc`, a `shared_ptr<IDocBackend>` (MuPDF for PDF/EPUB, CBZ for
comics). Its view is the final `GtkWidget` `LispReadDocView` declared in
`src/doc/doc_view.hpp` and implemented in `src/doc/doc_view.cpp`
(`G_DEFINE_FINAL_TYPE(LispReadDocView, lr_doc_view, GTK_TYPE_WIDGET)`). `lr_doc_view_new(buf_id,
pane_id)` creates one and registers it in the static `g_live_doc_views` set;
`lr_doc_view_invalidate` / `lr_doc_view_invalidate_all` only call `gtk_widget_queue_draw`.

`lr_doc_view_snapshot` (`src/doc/doc_view.cpp:1224`) does the following on every frame:

1. Append the dark background rectangle for the whole widget.
2. Bail out if there is no document or no pages.
3. `rebuild_layout_if_needed` and `clamp_scroll` (layout depends on zoom, fit mode and
   EPUB CSS generation).
4. For each page `p`, compute its screen origin with `page_screen_origin`, skip pages more
   than 260 px outside the viewport, and call `draw_single_page`.
5. If an OCR region drag is armed, append the fill/border rectangle using the App's OCR
   colors.
6. If the magnifier is active, call `draw_magnifier`.

`draw_single_page` computes page bounds from `doc->page_rect(p)` times `impl->zoom`, appends
the page background, and then:

- **Recolor** is a GPU color-matrix node. When `buf->doc_recolor != None`,
  `push_doc_recolor` computes `DocRecolorParams` from the buffer's recolor background,
  foreground and contrast (`compute_doc_recolor_params` in `src/doc/doc_backend.hpp`, shared
  with the CPU `doc/region/render` path), calls `gtk_snapshot_push_color_matrix`, and pops it
  after the tiles are appended. The page background is also swapped to the recolor bg.
- **Tiles** are the only page image source. Each page is split into a grid of
  `IDocBackend::kTileSize` (2048) physical-pixel tiles. For every tile the view calls
  `buf->doc->get_or_request_tile(page_1b, scale_bucket, tile_x, tile_y, pool, on_ready)`,
  which returns a cached `GdkTexture*` or `nullptr` and schedules an async render on the
  worker pool when missing. `gtk_snapshot_append_texture` draws whatever is present; a
  queued redraw draws the tile on a later frame. Both backends implement the same
  `IDocBackend` tile protocol.
- **Page layers** are appended last by `draw_page_layers`, iterating `buf->page_layers`
  (a name → ops map, e.g. `"selection"`) with `rect`, `border` and `text` ops parsed by
  `parse_page_layer_ops` in `src/ui/buffer.cpp`. A page border is drawn between tiles and
  layers.

`TileCache` (`src/doc/tile_cache.hpp`) is a main-thread-only LRU keyed by
`TileKey {gen, page, scale_bucket, tile_x, tile_y}` and capped by
`IDocBackend::kMaxTileBytes` (160 MiB). `begin_request()` returns an epoch that the
completion callback must match; `clear()` bumps the epoch and empties the in-flight and
failed sets so tiles rendered before a reload or CSS change are discarded rather than
displayed. Both backends also expose `search_async`, `render_region_async`,
`set_epub_css_async`, `reload_async`, `stext_*` and TOC/links through `IDocBackend`; only
`get_or_request_tile` and geometry are called from the snapshot path.

### Canvas buffers → `LispReadCanvasView` (`src/ui/canvas_view.cpp`)

Canvas buffers are the retained-mode path. The view is the final `GtkWidget`
`LispReadCanvasView` (`G_DEFINE_FINAL_TYPE(LispReadCanvasView, lr_canvas_view,
GTK_TYPE_WIDGET)`), created by `lr_canvas_view_new` and tracked in `g_live_canvas_views`.
There is no per-backend document here: `lr_canvas_view_snapshot` fills a dark background
and then replays `buf->canvas_ops` in order.

Those ops are not parsed from Janet at draw time. Janet calls `canvas/render/draw`, which
parses a Janet array/tuple into `std::vector<CanvasDrawOp>` with `parse_canvas_ops` in
`src/ui/buffer.cpp`. Supported kinds:

| Op | Shape |
| --- | --- |
| `clear` | `["clear" color]` |
| `rect` | `["rect" x y w h color]` |
| `rounded-rect` | `["rounded-rect" x y w h radius color]` (radius forced to 0 in the snapshot) |
| `border` | `["border" x y w h width color]` |
| `line` | `["line" x1 y1 x2 y2 width color]` (drawn via a Cairo node) |
| `text` | `["text" x y str {:color :size :font :bold :markup :align}]` via Pango |
| `image` | `["image" x y w h tex-id]` resolved through `App::get_texture` |

Each `canvas/render/draw` replaces the entire op list; `lr_canvas_view_invalidate[_all]`
queues a redraw after resize, theme change or state change. `size_allocate` stores
`buf->canvas_w/h` and posts an `:on-canvas-resize` hook to the main loop, which is how the
welcome dashboard, analytics view and image viewer rebuild their retained drawing. TTS
word highlights are a `:tts` page layer on document buffers, not canvas ops.

### List/grid buffers → `LispReadListView` (`src/ui/list_view.cpp`)

`LispReadListView` is a final `GtkBox` (`G_DEFINE_FINAL_TYPE(..., GTK_TYPE_BOX)`) that
wraps one of three backends: `GtkGridView`, `GtkListView`, or a sectioned tree of
`GtkBox`/`GtkFlowBox` (`build_sectioned_view`). The choice comes from `buf->type`
(`:grid` vs `:list`) and `buf->list_sectioned`. Rows are `LispReadListItem` GObjects bound
through a `GtkItemFactory`; every card is a `GtkPicture` plus text widgets.

Thumbnails are decoded off-thread by `start_async_thumb` with
`gdk_pixbuf_new_from_file_at_scale` on the cover-cache PNG, then marshalled back with
`WorkerPool::post_main` and wrapped in `gdk_memory_texture_new`. Two guards stop stale
results from landing on a recycled card:

- `GWeakRef`s to the `LispReadListItem` and the `GtkPicture`, so a disposed item or widget
  is simply skipped in the completion callback.
- `cw->bind_gen`, incremented on every `bind_card_widgets` and compared against the
  `expected_gen` captured by the background job before `gtk_picture_set_paintable` runs.

The decoded texture is cached on the item (`impl->thumb`) so re-binding is instant.
`build_sectioned_view` groups items by their `:section` string (falling back to
`"Standalone"`) into section blocks; keyboard navigation uses flat indices into
`section_cards`. The same view powers `*Library*`, `*Gallery*`, the completion pickers and
the clipboard ring.

### REPL buffers → `LispReadReplView` (`src/ui/repl_view.cpp`)

The REPL is a first-class `BufType::Repl` buffer. When a pane builds that buffer's leaf it
calls `lr_repl_view_new(buf_id, pane_id)`, which creates the final `GtkWidget`
`LispReadReplView` (`G_DEFINE_FINAL_TYPE(LispReadReplView, lr_repl_view, GTK_TYPE_WIDGET)`).
Its `snapshot()` and `size_allocate()` only lay out its single child: a vertical `GtkBox`
holding a scrolled, non-editable `GtkTextView` plus a horizontal prompt bar (`GtkLabel` `>`
and a `GtkEntry`). There is no `canvas_ops` list and no document backend; theme recolor and
`canvas/render/draw` cannot affect it. Styling uses CSS classes (`lr-repl-pane`,
`lr-repl-history`, `lr-repl-entry`) applied through `ui/css/load`.

The transcript is **buffer-scoped**: `repl_output_for_buffer(buf_id)` (`src/ui/editor.cpp`)
lazily creates a `GtkTextBuffer` on the `:repl` buffer, and the view binds its `GtkTextView`
to that buffer. Input is likewise buffer-scoped: `buf->editor` is an `EditorModel`
(`src/ui/editor.hpp`) owning the input `GtkTextBuffer`, cursor/selection marks and a small
per-editor history. The view attaches its `GtkEntry` to that model and syncs text in both
directions; Janet reaches the primitives through the `editor/*` cfuns (`editor/text`,
`editor/cursor`, `editor/cursor/set`, `editor/insert`, `editor/delete`, `editor/home`,
`editor/end`, `editor/history/push`, `editor/history/move`, `editor/clipboard/set-image`).

Keys come from the same window-level router as every other view: `Frame::on_key_pressed`
fills the `input/handle` context from the focused pane (`:view :repl`) and Janet chooses the
action; a returned `:insert` is applied to the buffer's `EditorModel` by
`Frame::insert_into_focused_input`. There is no REPL-specific GTK key controller, no
`readline_keys.hpp` table and no separate `repl-key` hook — `:repl-mode`, `:insert-mode` and
`:repl-visual-mode` are ordinary buffer `defmode`s, so buffer-scoped hooks and minor modes
work here as elsewhere. The `repl/history/*` wrappers still accept an optional frame id for
the live editor/transcript, while the shared `history/*` service holds the canonical entries;
prefer that service for new history state.

## 11. Extending verso

All public names in runtime modules are namespace-qualified because every module is
imported with `:prefix ""` from `runtime/init.janet`. Prefix your own names (`my/...`) so
they cannot collide with built-ins.

### Concrete Janet building blocks

**An option group.** `config/defgroup` (`runtime/config.janet:75`) registers a group of leaf
specs; its keys are compound (`<group>/<leaf>`). Specs declare defaults, types, bounds and
optional validation/coercion plus `:on-change`. Callbacks are suppressed while the user init
file loads, then fired once by `config/apply-init-opts`; any `set-opt` outside init also fires
`:on-opt-change`.

```janet
(config/defgroup :my
  {:doc "My feature"
   :options
   {:wrap {:default true :type :bool
           :doc "Wrap long lines in my view"
           :on-change (fn [v] (ui/notification/send :info (string "my/wrap=" v)))}}})

(get-opt :my/wrap true)     ; value, declared default, or supplied fallback
(set-opt :my/wrap false)    ; returns the effective value
(config/group-options :my)  ; introspect the specs
```

**A command.** `defcmd` (`runtime/commands.janet:14`) defines a function and registers it
for `M-x` and key bindings. A named command invoked through a count is called that many
times; a keymap function receives `(fn [count key-str] ...)` instead.

```janet
(defcmd my/toggle-wrap "Toggle my wrap setting" []
  (set-opt :my/wrap (not (get-opt :my/wrap true))))

(my/toggle-wrap)            ; callable directly from Janet
(commands/run "my/toggle-wrap")
```

**A mode.** `defmode` (`runtime/modes.janet:27`) creates a composable keymap on a buffer.
The newest enabled mode wins. Keymap values may be command-name strings, functions, nested
prefix tables (with `:_label` for key hints), or `:any` as a catch-all.

```janet
(defmode :my-mode
  {:keymap @{"w" "my/toggle-wrap"
             "g" @{"w" my/show-wrap :_label "+wrap"}
             :any (fn [count key-str]
                    (ui/notification/send :info (string "unbound: " key-str)))}
   :on-enable  (fn [bid] (ui/notification/send :info "my-mode on"))
   :on-disable (fn [bid] (ui/notification/send :info "my-mode off"))
   :modeline "MY"})

(mode/enable bid :my-mode)     ; prepends, so this mode has priority
(mode/toggle bid :my-mode)
(mode/active? bid :my-mode)
```

**A hook.** Normal hooks run in ascending priority; filter hooks thread an accumulator
through the same ordered list. A throwing filter is skipped and logged, so one broken
filter cannot discard earlier results. `:buf` scopes a handler to a live buffer id found
among the hook arguments.

```janet
(hook/add :on-page-turn :my-page
          (fn [bid page] (my/record bid page))
          {:priority 60 :buf bid})

(hook/add :filter-modeline :my-modeline
          (fn [segs fid] (array/push segs [:my (get-opt :my/wrap)]) segs)
          {:priority 50})

(hook/run-filter :filter-modeline segs fid)   ; => threaded segments
(hook/list :on-page-turn)                    ; introspection
```

**A native cfun.** Heavy work and validated primitives live in C++ and are called from
Janet policy. A minimal registration in `src/ext/my_ext.cpp` looks like this:

```cpp
#include "janet/helpers.hpp"
extern "C" Janet cfun_my_double(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    return lr::jhelp::safe_cfun([&]() {
        double n = lr::jhelp::bounded_number(janet_unwrap_number(argv[0]), -1e9, 1e9, 0.0);
        return janet_wrap_number(n * 2.0);
    });
}

const JanetReg my_cfuns[] = {
    {"double", cfun_my_double, "(my/double n)\nDouble a bounded number."},
    {nullptr, nullptr, nullptr},
};

void register_my_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "my", my_cfuns);
}
```

Declare `register_my_ext` in `src/ext/extensions.hpp`, call it from
`register_janet_bindings`, add the `.cpp` file to `verso_core` in `CMakeLists.txt`, then
call it from Janet:

```janet
(my/double 21)   ; => 42
```

Import a plugin file from `runtime/init.janet` with `(import plugins/my_plugin :prefix "")`
and expose its state through prefixed names (`my/...`). Because all runtime modules use
`:prefix ""`, every public name must be namespace-qualified.

### Complete plugin skeleton

```janet
# runtime/plugins/my_plugin.janet
(import config :prefix "")
(import commands :prefix "")
(import modes :prefix "")
(import hooks :prefix "")
(import ui :prefix "")

(config/defgroup :my
  {:doc "My feature"
   :options
   {:enabled {:default false :type :bool
              :doc "Enable my feature"
              :on-change (fn [v] (ui/notification/send :info (string "my/enabled=" v)))}}})

(var my/last-buffer nil)

(defn my/record [bid page]
  (set my/last-buffer bid))

(defcmd my/toggle "Toggle my feature" []
  (set-opt :my/enabled (not (get-opt :my/enabled false))))

(defmode :my-mode
  {:keymap @{"m" "my/toggle"
             "g" @{"m" my/toggle :_label "+my"}}
   :modeline "MY"})

(hook/add :on-page-turn :my-page my/record {:priority 60})
(hook/add :filter-modeline :my-modeline
          (fn [segs fid] (if (get-opt :my/enabled) (array/push segs [:my "on"]) segs)))

(put (get modes/global-map "SPC") "m" "my/toggle")
```

Load it by adding `(import plugins/my_plugin :prefix "")` to `runtime/init.janet`. Reload
with `config/reload` (`SPC f R`) after editing.

### Policy substrate: context, vars, scopes, commands, advice, hooks, help, and errors

- **Context & scoped variables (`runtime/context.janet`, `runtime/vars.janet`):** `(context/current)` derives `{:frame :pane :buf :view :command ...}` dynamically (via `(context/with-buffer bid ...)`, `(context/with-context ctx ...)`, or live focus). Variables declared with `(defvar name default opts)` / `(var/define ...)` and options (`get-opt-local` / `set-opt-local`) resolve in order: dynamic `var/with` override → buffer-local → frame/pane-local → global default. Writes to dead buffer scopes are dropped safely, and closing a buffer or scope cleans up its local bindings.
- **Scopes, effects & prompts (`runtime/scope.janet`, `runtime/effect.janet`, `runtime/prompt.janet`):** Resource lifetimes attach to scopes (`scope/open`, `scope/ensure`, `scope/register`, `scope/on-close`, `scope/with`, `scope/timer`, `scope/watch`), releasing resources LIFO when closed. Async timers, watches, `effect/after` / `effect/queue`, and `prompt/read*` capture `(context/snapshot)` at creation time and restore that caller context when callbacks run—even if focus has moved to another buffer. Queued prompts drain strictly FIFO through `OverlayMode::Prompt` (`:prompt`) and cancel with `nil` if their owning scope closes.
- **Commands, args & history (`runtime/commands.janet`):** `defcommand` (and backwards-compatible `defcmd` / `defcmd-meta`) supports structured `:args` / `:arg-spec`, `:arg-source`, and `:doc`. Use `(commands/call name & args)` for strict synchronous calls (throws on missing required arguments), `(commands/invoke name args opts)` for interactive prompting on missing args (with prefix counts prompting once and executing `count` times), and `(commands/run name args)` for synchronous invocation through `commands/invoke` returning the result. `this-command`, `last-command`, `commands/history`, `commands/repeat`, `:before-command`, `:after-command`, and `:on-command-error` track invocations automatically.
- **Advice (`runtime/advice.janet`):** `(advice/add target how id fn opts)` attaches `:before`, `:after`, or `:around` wrappers to commands (`"doc/next-page"`), hooks (`:on-buf-switch`), or global bindings (`"dispatch-key"` via `sys/binding/get` and `sys/binding/set`). Removing the last advice restores the original global binding verbatim, `advice/enable` toggles entries in place, and `advice/max-depth` (default `32`) stops runaway self-recursion.
- **Hooks (`runtime/hooks.janet`):** Beyond `hook/add` and `hook/run` / `hook/run-filter`, hooks support metadata definitions (`hook/define`), single-shot handlers (`:once true`), per-handler enable/disable (`:disabled`, `hook/enable`, `hook/disable`), scope-owned auto-removal (`:owner scope-id`), selective/bulk cleanup (`hook/remove`, `hook/clear`), short-circuiting runners (`hook/run-until`, `hook/run-until-failure`), and `hook/describe`. M6-T2 adds `:on-frame-focus`, `:on-frame-resize` (coalesced), `:on-pane-focus`, `:on-pane-layout`, `:on-buffer-attach`, `:on-buffer-detach`, `:on-before-buffer-close`, `:on-doc-load`, `:on-doc-load-error`, `:on-zoom`, `:on-scroll` (coalesced), `:on-key-raw` (observational only), and `:on-command-error`.
- **Help & `C-h` prefix (`runtime/help.janet`, `runtime/vim.janet`):** `C-h` opens the global `+help` prefix tree (`c` `describe/command`, `f` `describe/function`, `v` `describe/variable`, `o` `describe/option`, `m` `describe/mode`, `h` `describe/hook`, `k` `help/describe-key`, `b` `describe/keymap`, `w` `where-is`, `a` `apropos`, `e` `describe/errors`). Output opens in the navigable `*Help*` buffer with clickable `[[kind:target]]` links (`RET` follows, `b` goes back, `q` closes). Pane focus stays on `C-w h/j/k/l` and `SPC w`; insert mode keeps `C-h` as backspace.

### Layered configuration, features, reload, and validation (M4)

- **Config layout & load path (`runtime/features.janet`, `runtime/config.janet`):** `config/user-init-path` stays at `$XDG_CONFIG_HOME/verso/init.janet` (overridable via `--init-file`). `(config/load-path)` returns the ordered, deduplicated search path: `<config-dir>/lisp`, `<config-dir>/plugins`, and `:`-separated entries from `$VERSO_LOAD_PATH`. On normal startup (`init-user-config` without `-q`/`--no-init` and without `--init-file`), `config/ensure-load-path-dirs` creates `<config-dir>/lisp` and `config/ensure-default-init` seeds `init.janet`.
- **Feature registry (`runtime/features.janet`):** `(feature/provide :ns/name &opt path)` marks a feature as loaded; `(feature/require :foo/bar &opt {:reload true})` resolves `foo/bar.janet` or `foo/bar/init.janet` along `config/load-path`, detects circular requires cleanly, evaluates files inside `config/user-env`, and records loaded modules for `feature/loaded?`, `feature/list`, and `feature/path`. Built-in runtime modules are pre-registered as `:verso/*` (`:builtin`) on startup without mutating frozen plugins.
- **Deferred loading:** `(after-load feature fn &opt {:scope sid})` and `(with-eval-after-load feature & body)` defer customization until `feature` is provided; if `feature` is already loaded, callbacks run on the next main-loop turn via `effect/now` (never synchronously). Pending entries attach to the active `scope/current` and cancel cleanly if a buffer scope closes first; callbacks capture caller context and run under `errors/guard`.
- **Transactional reload & rollback (`config/load-file`, `config/reload-file`, `config/reload-all`):** Every policy file evaluation runs inside `config/user-env` guarded by `config/snapshot` / `config/restore` on the outermost load. A rollback restores `config/values` (and synced `vars/global` option vars), `config/init-changed`, `config/user-color-overrides`, `config/default-theme`, `theme/registry`, `commands/registry` + `commands/key-hints`, `modes/registry` (with deep-cloned `:keymap`s) + `modes/buffer-modes`, `hook/table` + `hook/defs` (unregistering newly added scope handles), `open/handlers`, `advice/table` (unwrapping newly wrapped globals), `modes/global-map` / `modes/overlay-map` / `keymaps/registry` / `keymaps/locals` (in place to preserve shared table identities, plus `keymaps/invalidate`), `vars/defs`, and `features/registry` / `features/load-order` / `features/duplicate-paths` / `features/after-load-hooks`. `config/reload-all` rescans the load path and reloads tracked feature files in dependency order before reloading active `init.janet`.
- **Unified option finalization (`config/finalize`):** Both startup and hot reloads apply theme palettes, view options, EPUB layout, overlay width/meta style, REPL height, `:on-change` callbacks (in sorted key order, skipping batch-handled leaves), `:on-opt-change` hooks, and header refreshes through one idempotent diff against `config/applied`. Repeat calls with unchanged values are no-ops.
- **Per-file watcher limits (`config/watch`, `config/unwatch`, `config/scan-load-path`):** Watching uses GIO's per-file `fs/watch/set` (`g_file_monitor_file`) with a `180` ms per-file `scope/timer :global` debounce—not directory monitoring or polling. It detects `:changed`, `:created`, and `:renamed` (re-attaching after atomic editor saves) and auto-unwatches on `:deleted`, ignoring dotfiles and `*~`, `*.swp`, `*.swo`, and `*.tmp` temp files. Brand-new `.janet` files created under `config/load-path` after startup are not auto-discovered until the next `config/reload-all` (or explicit `config/watch` / `feature/require`).
- **Policy validation (`config/check`, `config/format-check`):** `config/check` validates init/syntax errors, unknown options, out-of-range/invalid option values, keymap references to missing commands, keymap priority conflicts, differing mode redefinitions, missing advice targets, undocumented hooks, missing rule/profile targets (when `auto-rule/registry` is present), and shadowed feature paths. Passing `{:path file}` performs an isolated dry-run evaluation and rolls back cleanly via `config/restore`. `config/format-check` formats results as `:text` or single-line `:json` (matching `--check-config` / `--json`).
- **Deferred scope (v2):** Interactive `customize` (`M4-T4`, `runtime/customize.janet`, `*Customize*`, `custom.janet`), named profiles, and per-folder policy files are explicitly deferred from v1.

### Auto-rules and document activation (M5)

Document major modes and per-document option defaults are selected declaratively through
`runtime/auto-mode.janet` (`:on-doc-open` hook `:auto-mode-doc-open` at priority `20`,
running right after `:attach-doc-visual` at priority `15` and skipping encrypted buffers with
`:needs-password`).

- **Defining rules (`auto-rule/define`):** `(auto-rule/define name spec)` registers or replaces
  rule `name` (`auto-rule/registry`, included in `config/snapshot`/`config/restore`).
  Supported `spec` keys:
  - `:doc` — human-readable description string.
  - `:priority` — numeric priority (user default `0`; built-in rules use `-100`).
  - `:match` — `(fn [ctx] ...)` predicate receiving `@{:buf :path :kind :title :reflowable :metadata :info}`
    (`:reflowable` normalizes to `:kind :epub`; missing doc info falls back to file extension
    and never throws).
  - `:apply` — `(fn [buf-id ctx] ...)` returning `nil` or a table `@{:modes @[...] :options @{...} :replace-modes bool}`.
  - `:scope` — defaults to `:global` (kept for future v2 scoping).
- **Precedence, buffer-local scoping & containment:**
  - Rules evaluate from highest `:priority` to lowest (`:order` breaks ties) under
    `errors/guard`, so a throwing `:match` or `:apply` logs once and never blocks later rules.
  - Matching `:modes` and `:options` merge from lowest priority to highest priority (with
    later-registered rules winning equal-priority ties): higher-priority `:options` override
    lower-priority ones, and `:replace-modes true` clears accumulated lower-priority modes.
  - Matched modes are enabled idempotently via `mode/enable buf-id mode-kw` in returned order;
    options are applied strictly **buffer-locally** via `set-opt-local k v {:buffer buf-id}`
    (never globally) so multiple open documents remain isolated.
  - Unknown mode keywords or unknown option keys log a warning once per `(rule, key)` and are
    skipped without crashing.
  - Management & dry-run API: `auto-rule/remove`, `auto-rule/list`, `auto-rule/describe`,
    `auto-rule/context`, `auto-rule/run`, and non-mutating `auto-rule/explain` (which sets
    `:explain? true` in `ctx` and skips side effects).

#### Built-in rules (`-100` priority)

| Rule | Priority | Match | Effect |
|---|---|---|---|
| `:builtin/pdf` | `-100` | `:kind :pdf` (and not `:reflowable`) | Enables `:pdf-mode` |
| `:builtin/epub` | `-100` | `:kind :epub` or `:reflowable` | Calls `config/apply-epub-layout buf-id` (skipped during `auto-rule/explain`) and enables `:epub-mode` |
| `:builtin/comic` | `-100` | `:kind :comic` | Enables `:comic-mode` |

`:attach-doc-visual` in `runtime/vim.janet` installs only VISUAL/CARET handlers; image buffers
keep owning `:gallery-mode`/`:image-mode` in `runtime/plugins/image_viewer.janet`.

#### Overriding a built-in rule in `init.janet`

Because user rules default to priority `0` (higher than built-ins at `-100`), a user rule can
either add modes/buffer-local options on top of a built-in or replace the built-in mode list:

```janet
# Add a custom mode and buffer-local option while keeping :pdf-mode:
(auto-rule/define :user/papers-pdf
  {:doc "Tweak search debounce and attach custom mode for papers/"
   :match (fn [ctx] (and (= (ctx :kind) :pdf)
                         (not (nil? (string/find "papers/" (ctx :path))))))
   :apply (fn [_bid _ctx]
            {:modes @[:my-notes-mode]
             :options @{:search/debounce-ms 350}})})

# Or replace the built-in mode list completely with :replace-modes true:
(auto-rule/define :user/plain-pdf
  {:match (fn [ctx] (= (ctx :kind) :pdf))
   :apply (fn [_bid _ctx] {:modes @[:my-pdf-mode] :replace-modes true})})
```

- **Deferred scope (v2):** Named profiles (`M5-T3`, `runtime/profile.janet`), per-folder /
  per-document `.verso.janet` policy and trust prompts (`M5-T4`, `runtime/policy.janet`), and
  policy introspection (`policy/export`, `policy/import`, `policy/explain`, `policy/why`,
  `M5-T5`) are deferred to v2.

### Module conventions, logging, and error containment

Every new runtime module starts with a 3-line header stating its purpose, state ownership scope, and public API:

```janet
# runtime/foo.janet — one-line purpose.
# Ownership: which scope owns state created here.
# Public API: foo/bar, foo/baz.
```

Use the standard `*Logs*` wrappers (`log/info`, `log/warn`, `log/error` over `log/append`) for diagnostics. Policy callbacks run inside `(errors/guard context fn & args)` (`runtime/errors.janet`), which logs failures once, records structured entries in `errors/history`, appends to `*Warnings*`, dispatches category handlers registered via `errors/handle` (fed by `(errors/raise category message &opt data)`), fires `:on-error` with recursion containment, and opens `*Warnings*` with stack traces when `debug-on-error` is true. `errors/warn` appends to `*Warnings*`, `errors/message` appends to `*Messages*`, `describe/errors` (`C-h e`) formats recent errors with source links, and C++ `call_vm_global_safe` / `App::report_policy_error` bridges uncaught VM/runtime errors back into `errors/on-cpp-error` so a policy error cannot abort the daemon.

### Add a native primitive

1. Write `extern "C" Janet cfun_my_thing(int32_t argc, Janet *argv)` in
   `src/janet/bindings.cpp` (or a new `src/ext/my_ext.cpp`). Validate inputs with
   `janet_fixarity`/`janet_arity` and `jhelp::bounded_number` before casting; wrap the body
   in `jhelp::safe_cfun` so errors become Janet errors instead of crashes.
2. Add a `const JanetReg my_cfuns[] = {{"thing/op", cfun_my_thing, "(my/thing-op ...)"},
   {nullptr, nullptr, nullptr}};` entry.
3. Call `janet_cfuns_prefix(env, "my", my_cfuns)` from `register_janet_bindings` (add a
   `register_my_ext` declaration in `src/ext/extensions.hpp` and a call there for a separate
   extension).
4. Add the `.cpp` file to `verso_core` in `CMakeLists.txt`.
5. Call the cfun from Janet policy; keep decisions, strings, ordering and key handling in
   Janet, and heavy work (rendering, decoding, network, SQLite, long loops) in C++ on the
   worker pool with a main-loop callback.

For the common off-thread pattern, use `asyncjob::async_job<Result>` from
`src/ext/async_job.hpp` — now the single helper shared by the HTTP, batch-HTTP, image, OCR,
ZIP, ZIP-write and Discord extensions. It takes the worker callable, a `to_janet` conversion
and an `Options<Result>` describing the callback shape and job/progress behavior, so
extensions no longer hand-roll store-callback → background → main-loop → pcall plumbing.

## 12. Walkthroughs

These are end-to-end sequences you can perform with the default config. Each names the
Janet call and the default key, so you can drive them from the REPL, from `verso -e`, or
from the keyboard.

### Open a PDF and navigate

1. Start or connect: `./build/verso /path/book.pdf`. The client sends
   `(ipc/open-files @["/path/book.pdf" ""])`; `verso/open-path` dedupes the file, restores
   page/zoom from the `documents` table and attaches the buffer to the current pane (or
   creates a window if none exists). Encrypted PDFs get a `:needs-password` status and a
   `:password` overlay; unlock with `doc/security/unlock`.
2. Inspect state in the REPL: `(doc/state/info (first (buf/lifecycle/list)))` returns
   `:kind`, `:page`, `:pages`, `:zoom`, `:path`, `:title`, `:viewport-h`.
3. Scroll by a screenful with `d`/`u` (`doc/scroll-half-down` / `doc/scroll-half-up`), by a
   page with `J`/`K` or `PGDN`/`PGUP` (`doc/next-page` / `doc/prev-page`), and line-by-line
   with `j`/`k` (`doc/scroll-down` / `doc/scroll-up`, `:ui/navigation/scroll-step` pixels). Mouse wheel
   scrolls by `:ui/navigation/move-screen-ratio`; `h`/`l` pan horizontally.
4. Jump to chapter boundaries with `]`/`[` (`doc/next-chapter` / `doc/prev-chapter`) or to
   document bounds with `gg`/`G` (`doc/goto-top` / `doc/goto-bottom`). Follow links with
   `f`/`F`/`;` (`hint/activate`); single-click peeks, double-click jumps. `C-o`/`C-i` move
   back/forward in the jump list.
5. Change zoom with `+`/`-`/`0` (`doc/zoom-in`, `doc/zoom-out`, `doc/zoom-reset`) and fit with
   `s`/`W`/`a`/`H`/`c` (`doc/fit-best`, `doc/fit-width`, `doc/fit-height`, `doc/fit-content`,
   `doc/zoom-reset`). Limits come from `:ui/navigation/zoom-min`/`:ui/navigation/zoom-max`/`:ui/navigation/zoom-step` and
   `:ui/navigation/default-fit-mode`.
6. Search with `/` (`completion/open-search`, debounced by `:search/debounce-ms`) and move
   between hits with `n`/`N` (`completion/search-next` / `completion/search-prev`). Toggle
   the TOC sidebar with `SPC t t` (`ui/toggle-toc`) or jump through it with `SPC t j`
   (`completion/open-toc-jump`). `TAB` opens the TOC; `SPC s m` (`bookmark/add`) saves a
   bookmark at the current page.

### Build a library grid

1. Import books by opening them once: `verso/open-path` indexes them through the
   `:on-doc-open` storage hook into `library_books`/`library_fts`. To merge a Calibre
   catalog, set `:library/path`; `calibre/load-library` attaches its `metadata.db`
   and merges series metadata.
2. Open the grid with `SPC f l` (`library/open`). The `*Library*` buffer is a `:grid`
   buffer driven by `LispReadListView` with sectioned grouping by series. Covers come from
   `$XDG_CACHE_HOME/verso/covers/<doc-hash>.png`, decoded asynchronously by
   `start_async_thumb`.
3. Navigate with `h/j/k/l` or arrows; `RET` opens the selected book. `v`
   (`library/toggle-view`) switches grid ↔ list, `g` cycles sections in the gallery,
   `[`/`]` step sections, and `gg`/`G`/`HOME`/`END` jump to bounds.
4. Filter with `/` (`library/filter`), which queries `library_fts` and ranks by orderless
   matching plus frecency; `library/clear-filter` resets it. `library/refresh` rescans the
   catalog and re-extracts missing covers. If the layout looks wrong after adding books,
   `list/items/set` and `list/layout/set` rebuild the buffer contents.

### Bake and play TTS

1. Configure voices/speed with `:tts/engine`, `:tts/model`, `:tts/narrator-voice`,
   `:tts/voice-pools`, `:tts/default-speed` and `:tts/speed-cycle`. Use `tts/cast-editor`
   (`SPC a c`) to assign per-speaker voice, speed and color.
2. Bake a chapter with `SPC a b` (`tts/bake-chapter`) or the whole book with `SPC a B`
   (`tts/bake-book`). This writes a JSON manifest and spawns `verso-bake`
   (`:tts/baker-cmd`) via `proc/lines/spawn`; the baker emits `progress`, `log`, `done` and
   `error` JSON lines that the daemon imports into `tts_audio`, `tts_cast`,
   `tts_chapters` and `tts_words` in one transaction. Watch progress in `*Logs*`.
3. Play with `SPC a p` (`tts/toggle-play`). Baked audio is played by miniaudio; word
   bboxes are drawn on a `:tts` page layer and a 30 ms timer keeps the highlight,
   auto-scroll and mini player in sync. Use `tts/seek-back` / `tts/seek-forward` (±10 s),
   `tts/speed-up` / `tts/speed-down`, `tts/prev-chapter`, `tts/toggle-bar` and `tts/stop`.
4. Troubleshooting commands: `tts/status`, `tts/inspect`, `tts/voices`, `tts/library`,
   `tts/doctor`, `tts/rebake`, `tts/recast`, `tts/export`, `tts/clear`. For a dry run set
   `:tts/dry-run` true and inspect the manifest without calling the baker.

### Run OCR on a page and an image file

1. Page: with a document buffer focused, run `SPC d o` (`ocr/run-page`, backed by the
   `ocr/page/run` cfun) to OCR the current page. For a crop, use `SPC d r` (`ocr/run-region`
   / `ocr/region/run`), then drag a rectangle — the fill/border colors come from
   `:ocr/fill-color` / `:ocr/border-color` and a drag shorter than `:ocr/min-drag` is
   ignored. `SPC d O` (`ocr/run-document` / `ocr/document/run`) indexes the whole document
   into SQLite FTS5 as a background job.
2. All OCR runs are off-thread Tesseract/Leptonica. Results are copied to the clipboard,
   shown in a popover, or indexed; `:ocr/language` selects the language (Tesseract data is
   supplied by `TESSDATA_PREFIX` under `nix develop`).
3. Image file from disk: `(ocr/file/run "/path/scan.png" "eng")` (the `ocr/file/run` cfun)
   OCRs an arbitrary image file via Leptonica + Tesseract and returns the text with word
   and character counts. The image viewer's `o` binding (`image/ocr`) calls the same path
   on the currently displayed file.
4. Inspect or re-run from the REPL: `(ocr/page/run bid 1 "eng" (fn [txt] (print txt)))`.
   Every cfun takes an optional callback invoked on the main loop with the result.

### Open the image gallery and switch to image mode

1. `M-x image/open` or `(image/open "/path/photos")` scans a directory into a `:grid`
   `*Gallery*` buffer; with no argument it uses `:image/viewer/default-dir` or the unified
   switcher. Supported extensions: png, webp, jpg/jpeg, gif, bmp, tif/tiff, avif.
2. The gallery uses `LispReadListView`: `h/j/k/l` moves, `RET` opens, `g`
   (`image/layout-toggle`) switches sectioned grid ↔ sectioned list, `q` closes and frees
   textures (`image/close`).
3. `RET` on an image opens `*Image*`, a `:canvas` buffer, and enters image mode. `n`/`N`
   (`image/next` / `image/prev`) step through the gallery. `+`/`-`/`0` zoom and fit by
   `:image/viewer/zoom-step`, clamped to 0.05…8; `h/j/k/l` pan by `:image/viewer/pan-step`. `m`
   (`image/magnifier-toggle`) draws the centered lens (it magnifies the pan focus, not the
   mouse position). `o` runs OCR, and `q`/`ESC` returns to the gallery.
4. Textures decode off-thread via `img/texture/load`; Janet keeps an LRU of at most
   `:image/viewer/cache-limit` (24) textures, never evicting the on-screen one. A generation
   counter and `zoom-pending` flag stop late loads from overwriting a zoom or a closed
   gallery; `image/close` and the `:on-doc-close` hook release every texture.

### Use the REPL for config experiments

1. `SPC t r` (`repl/toggle`) opens `*REPL*` in the current pane, or `SPC r b`
   (`repl/popup`) splits a pane below it with ratio `:repl/popup-ratio`. Press `i`/`RET` to
   run `repl/enter-insert` (which enables `:insert-mode` via `input/insert-mode`); type an
   expression and press `RET` to evaluate it.
2. Inspect the environment before changing it:

   ```janet
   (config/list-options)          ; compound keys with :name/:group/:leaf/:value/:default/:doc
   (get-opt :theme/name :dark)    ; current value with fallback
   (config/group-options :ui/typography)
   (commands/list "doc/")         ; interactive commands by prefix
   (describe/functions "buf/")    ; native cfuns by prefix
   (hook/list :on-page-turn)      ; registered handlers
   (repl/pp (state/current))      ; pretty-print buffer/app state
   ```

3. Try a live change: `(set-opt :theme/name :sepia)` recolors every document and reloads CSS;
   `(set-opt :ui/navigation/scroll-step 120)` takes effect on the next `j`/`k`;
   `(set-opt :ui/navigation/smooth-scroll false)` changes scrolling immediately. Or bulk-set a
   group: `(set-opt :ui/typography {:size-text 18})`. `:on-change` callbacks and the
   `:on-opt-change` hook fire for each changed leaf outside init loading.
4. History is persistent: `j`/`k` in normal mode step through it, `C-p`/`C-n` and
   `UP`/`DOWN` complete or recall, and it survives restarts via the `history_events` table.
   The per-buffer input editor also exposes `editor/history/push` and `editor/history/move`;
   history state now goes through the single `history/*` service described in §13, so avoid
   new ad-hoc stores. `M-:` (`eval/expression`, also `SPC :` / `SPC r e`) is a one-shot
   overlay evaluator with the same completion and shared history.
5. To make an experiment permanent, paste the working expression into
   `~/.config/verso/init.janet` and press `SPC f R` (`config/reload`) to hot-reload it.

## 13. Debugging

### Daemon startup and its log

The daemon is launched detached: the launcher forks, calls `setsid`, and redirects stdio.
Before forking it creates a temp log with `mkstemp()` (mode 0600, preferably under
`XDG_RUNTIME_DIR`) and `dup2`s the child's stderr onto it. If the daemon exits before the
socket is bound, or the launch times out, the launcher reads the tail of that log and
replays it to the caller under a `verso: daemon startup log:` header, then unlinks it. This
is how a broken `init.janet`, a missing runtime dir or a failed DB open surfaces. When the
daemon starts successfully the log is discarded — ongoing logs live in the `*Logs*`
buffer, not on stderr.

Practical sequence:

```sh
verso --status --socket /tmp/verso-debug.sock       # is anything listening?
verso --socket /tmp/verso-debug.sock --daemon        # start detached; watch stderr on failure
verso --socket /tmp/verso-debug.sock book.pdf        # connect to that daemon
verso --socket /tmp/verso-debug.sock -e '(config/list-options)'
```

### Useful flags and fallbacks

Flag reference from `src/main.cpp`: `-h` / `--help` prints usage, `--version` prints the
version, `-e` / `--eval` evaluates one expression, `--init-file` (also accepted as
`--config`, an alias not shown in `--help`) selects an alternate config, and `--socket`
selects the Unix socket. A bare first argument of `restart`, `stop` or `status` is accepted
as a synonym of `--restart`, `--stop`, `--status` when it is not an existing file.

- `--client` makes a connection failure an error instead of spawning a daemon. Use it to
  detect a dead daemon without accidentally starting a new one:
  `verso --client -e '(frame/window/list)'`.
- `--socket <path>` isolates a test/debug daemon from your normal one (default
  `$XDG_RUNTIME_DIR/verso.sock`, else `/tmp/verso-<uid>.sock`). `--daemon-child` is the
  internal detached-daemon mode and is not meant to be typed by hand.
- `--status` probes with `:ok`; `--stop` and `--restart` send `(ipc/daemon/quit)` and wait
  for the socket to disappear. Control flags are handled before any launch decision, and
  `--client` cannot be combined with `--daemon`/`--restart`.

### Log and state introspection

`log/open` (`SPC h l`) shows the colorized `*Logs*` buffer with vim-style scrolling and
search; `log/copy-all` copies it. From Janet or the shell:

```janet
(log/get-text)                 ; full log text as a string
(log/info "msg")               ; append [INFO] / [WARN] / [ERROR] via log/warn, log/error
(errors/last 10)               ; recent contained policy errors from errors/guard
(config/list-options)
(commands/list "")
(describe/functions "doc/")
(hook/list)
(frame/window/list)
(buf/lifecycle/list)
```

A `:filter-modeline` handler is a good way to surface debug state without opening a pane:

```janet
(hook/add :filter-modeline :debug-modeline
  (fn [segs fid]
    (array/push segs [:debug (string "bufs=" (length (buf/lifecycle/list)))])))
```

Filters receive the accumulated segments and frame id and must return the (possibly
modified) accumulator. Disable a debug handler by deleting its `hook/add` line from your
config and reloading (`config/reload`), or by overwriting its entry in `hook/table`.
`:on-canvas-resize` and `:on-page-turn` hooks are similarly useful for confirming that the
view path you expect is actually firing. If a modeline filter throws, it is skipped and
logged rather than breaking the UI.

### Help flags in Janet

`help/bindings` (`SPC h b` style) lists keymaps, `help/describe-key` (`SPC h k`) describes the
next key sequence, `describe/functions "prefix"` lists native cfuns, `commands/list
"prefix"` lists interactive commands, and `config/list-options` lists options. `M-x`
(`command-prompt`) is the entry point for any registered command.

### The single history service

`runtime/history.janet` consolidates history-like state into one SQLite table,
`history_events(domain, item_key, payload, use_count, last_used, created_at)`, with a primary
key on `(domain, item_key)` and an index on `(domain, last_used)`. `history/domains` lists
`:repl`, `:overlay`, `:completion`, `:recent`, `:jump`, `:search` and `:clipboard`. An optional
`subkey` namespaces items (a buffer id or picker scope) and a JSON `payload` carries
structured data; cursors and drafts stay in Janet-side tables, and every DB write is guarded
so a broken database cannot break the UI.

The API is `history/push`, `history/list`, `history/recent`, `history/payload`,
`history/value`, `history/cursor`, `history/set-cursor`, `history/set-draft`, `history/draft`,
`history/entry`, `history/prev`, `history/next`, `history/pop`, `history/drop-oldest`,
`history/truncate`, `history/clear` and `history/init-schema`. The last one creates the
table/index and migrates legacy `repl_history`, `completion_history` and
`documents`/`sessions`/`library_books` rows once.

`runtime/init.janet` imports the module and calls `history/init-schema`. REPL, overlay, jump,
completion, recents and clipboard call sites now use `history/push`, `history/list`,
`history/recent`, `history/prev` and `history/next`; the `repl/history/*` cfuns remain thin
compatibility wrappers that keep the live entry and transcript in sync. When debugging a
"missing history" report, check whether the path reads the shared table or a C++ editor
buffer.

## 14. Testing

`ctest --test-dir build --output-on-failure` runs `verso_core_tests` (`tests/test_core.cpp`).
Fixtures are generated separately, before running the suites:

```sh
python3 tests/generate_fixtures.py        # writes build/test_fixtures
ctest --test-dir build --output-on-failure
./tests/test_ipc_e2e.sh                   # requires a display/GDK backend
./tests/test_robustness.sh
python3 tests/test_portal_dbus.py
./tests/test_user_library.sh              # opt-in, needs a real Calibre library
./tests/test_visual_audit.sh
```

### What each test exercises

- `tests/test_core.cpp` (`verso_core_tests`) is a single binary with plain `test_*`
  functions called in order from `main()`. `test_janet_vm_gc_and_pcall` checks VM embedding,
  GC and protected calls; `test_orderless_json_crypto` covers fuzzy matching, JSON and
  hashing/codecs; `test_sqlite_wal_fts5` checks WAL mode and full-text search;
  `test_mupdf_pdf_epub_and_render_region` covers PDF/EPUB opening, text extraction and
  CPU region rendering; `test_cbz_encrypted_and_reload` covers encrypted CBZ and reload;
  `test_async_http_and_fs_watch` covers worker-pool HTTP and `fs/watch/set`;
  `test_verso_janet_runtime` loads the full runtime and exercises commands, options, modes
  and hooks; `test_streaming_http_and_yomitan_auto_download` covers streaming responses and
  dictionary import; `test_discord_rpc_mock` runs a local mock RPC socket;
  `test_audio_proc_and_tts` checks miniaudio (null device), process spawning and TTS state.
  It sets an isolated per-process `VERSO_DB_PATH`, XDG dirs, `VERSO_TEST_MODE`,
  `VERSO_AUDIO_NULL` and `VERSO_NO_AUTO_DOWNLOAD`, then tears everything down even on
  failure.
- `tests/test_ipc_e2e.sh` (1189 lines) drives a real daemon over a private socket with
  helper functions `wait_daemon_ready`, `wait_daemon_gone`, `wait_overlay_open` and a
  `cleanup` trap. It covers stale-socket recovery, `-e` IPC eval, `init.janet` export,
  startup views, theme/CSS reload, key dispatch, overlays and the popover/completion stack.
  It uses `test/input/key` and `test/frame/screenshot` from `VERSO_TEST_MODE`, and tracks
  the real `--daemon-child` process by socket rather than the launcher PID.
- `tests/test_robustness.sh` is a table-driven script: malformed Janet, nil/NaN/CRLF and
  deeply nested inputs are sent over IPC and the daemon must stay alive. Every assertion
  adds to `FAIL`; on failure it dumps the daemon's `*Logs*` buffer.
- `tests/test_portal_dbus.py` compiles a small mock GDBus portal in C and checks the three
  tiers: desktop portal, NixOS/dfiles-style portal and in-app fallback for file chooser and
  URI open (`portal/file/open`, `portal/uri/open`).
- `tests/test_policy_*.sh` and `tests/policy/` (`ctest -L policy`) run end-to-end policy and
  substrate tests over IPC, including the Janet `deftest` runner in `runtime/testing.janet`
  (loaded under `VERSO_TEST_MODE`, using `testing/assert` / `testing/assert-eq` and `testing/run-all`).
- `tests/test_visual_audit.sh` starts a daemon with its own socket and captures screenshots
  of representative states through the test cfuns into a temp `shots/` directory.
- `tests/test_user_library.sh` is opt-in against the maintainer's real Calibre directory
  (`~/docs/books/Kindle` or `kindle`) and a CBZ folder under `~/dl`; it prints `SKIP` and
  exits 0 when those files are absent.

`tests/generate_fixtures.py` creates the PDFs, EPUB, CBZ, encrypted PDF, WAV audio, Calibre
mock and Yomitan ZIP consumed through `VERSO_FIXTURES_DIR` (default `build/test_fixtures`).
Regenerate them after changing fixture inputs:

```sh
python3 tests/generate_fixtures.py
VERSO_FIXTURES_DIR=build/test_fixtures ctest --test-dir build --output-on-failure
```

### Running one test section manually

`test_core.cpp` has no per-test filter flag, so to isolate a section you either comment out
the unwanted calls in `main()` and rebuild, or use `gdb`/`lldb` to break on the desired
`test_*` function. The shell suites can be narrowed by calling their helper functions from
an interactive shell after sourcing them, or by setting their socket/XDG variables and
replaying a single `verso -e` payload against a daemon you started yourself:

```sh
SOCK=/tmp/verso-one.sock
verso --socket "$SOCK" --daemon
verso --socket "$SOCK" -e '(commands/list "doc/")'   # one IPC assertion
verso --socket "$SOCK" --stop
```

The robustness suite is deliberately table-driven: edit its input table to a single row to
run one malformed-input case. All suites export private XDG dirs and `VERSO_DB_PATH`, so
they are safe to run in parallel with a live desktop daemon as long as each uses its own
`--socket`.

## 15. Architecture notes and caveats

- **Threading.** `WorkerPool` runs blocking work off-thread;
  `WorkerPool::post_main` marshals results back to the GLib main loop. HTTP, OCR, image
  decode, directory scans, document rendering and process I/O use this pattern. Never touch
  GTK or the Janet VM from a worker.
- **Janet VM is main-thread only.** Async callbacks must be posted to the main loop before
  invoking a cfun that calls into Janet. `JanetRoot` roots callbacks until completion;
  `MainCallbackStore` owns transient ones. `sys/job/spawn` tracks long-running jobs in
  `JobRegistry` and fires `:on-job-done` / `:on-job-error`.
- **Texture lifetimes.** A texture id from `img/texture/load` or `doc/region/render` is owned
  by the caller until `img/texture/free`; `App` also frees all textures at shutdown. The
  image viewer's LRU, footnote previews and TTS overlays each manage their own textures;
  stale async results must be freed when their generation/buffer is gone.
- **Untrusted input.** Client payloads, file metadata, dictionaries, OCR text and Pango
  markup are untrusted. Pango text is escaped with `util/pango-escape`; SQL values are bound
  parameters (identifiers are validated separately); numeric inputs are clamped before
  integer casts; paths are canonicalized for deduplication; IPC buffers are size-capped.
- **Colors are Base16-only for themes.** Arbitrary CSS is not accepted as a theme; the only
  free-form CSS hooks are the explicit `:epub/custom-css` option and generated custom
  properties, both emitted through validated values.
- **Document sessions and workspace sessions are separate.** Per-document page/zoom is keyed
  by file hash; workspace snapshots store the layout tree plus document paths. Restoring a
  session reopens files that still exist and skips missing ones.
- **Canvas is retained-mode.** `canvas/render/draw` replaces a buffer's draw-op list; areas
  such as the welcome dashboard, analytics, image viewer and TTS word highlight redraw the
  whole surface on resize, theme change or state change.

### State ownership (M2)

Per-buffer and singleton runtime state follows explicit ownership boundaries established in M2:

| Pattern | Owner | Examples | Notes |
|---|---|---|---|
| **Mode slots** | `modes/instances` (`bid -> mode-kw -> instance`) | `:hint-mode`, `:dialogue-highlight-mode` | Scoped to `:buffer bid`; cleaned up automatically on scope close. |
| **C++ per-buffer state** | `DocEngine` / buffer record | `magnifier` (`doc/magnifier/set`, `doc/magnifier/active?`) | Per-buffer lens activity lives in C++; radius/zoom/border are global options. |
| **Singleton services** | Module globals (`*Gallery*` / `*Image*`, etc.) | `image_viewer` (`ensure-gallery`, `ensure-image`); deferred: `library`, `welcome`, `log`, `analytics`, `repl` | Intentionally single-instance across the session; only one UI buffer pair exists. |
| **One-at-a-time globals** | Module `last-hover` / popover state | `yomitan`, `footnote` | Guarded by `:buf-id`; only one popover texture/cache can be active at once. |
| **Per-buffer tables** | Module table keyed by `bid` | `selection` (`selection/domains`) | Cleaned on buffer close; keeps `selection/set-mode-fns` for C++ invocation. |
| **Frozen v1 plugins** | Existing plugin state (unmodified) | `tts`, `comix` | Hard-frozen for v1; behavior preserved unchanged. |

## 16. Command and option reference by domain

Use `(config/list-options)` and `(commands/list "prefix")` for the authoritative,
always-current lists. The tables below group the most useful names by domain; "command"
means a `defcmd` entry in `commands/registry` (available to `M-x` and key bindings), while
"option" is a leaf registered by `config/defgroup` and read with `get-opt` / `set-opt` under
its compound `<group>/<leaf>` key.

### Theme and typography

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:theme/name` | option | `:dark` | Base16 palette: `:dark`, `:light`, `:sepia` or a `define-theme` name |
| `:theme/palette/base00`…`:theme/palette/base0F` | option | Base16 defaults | Slot overrides on the configured default theme; the group's `:derive` also emits audio/shadow CSS tokens |
| `:theme/dark-mode-contrast` | option | `1.0` | GPU recolor contrast scale |
| `:theme/selection-color` | option | `""` | Document selection highlight color |
| `:ui/typography/font-sans` / `:ui/typography/font-mono` | option | `"Inter", …` / `"Helix …"` | `--font-sans` / `--font-mono` |
| `:ui/typography/size-text`, `:ui/typography/size-meta`, `:ui/typography/size-hint` | option | `13.5`, `12`, `10.5` | `--fs-text`, `--fs-meta`, `--fs-hint` (plus derived `--fs-counter`) |
| `:ui/chrome/icon-size`, `:ui/chrome/bar-height`, `:ui/chrome/padding-scale` | option | `18`, `28`, `1.0` | Icon size, bar height, derived spacing scale |
| `:epub/font-family`, `:epub/font-size`, `:epub/font-path` | option | `"serif"`, `16`, `""` | EPUB reflow typography |
| `:epub/line-height`, `:epub/margin-x`, `:epub/margin-y`, `:epub/text-align` | option | `1.5`, `2rem`, `1.5rem`, `"left"` | EPUB layout CSS |
| `:epub/ignore-publisher-css`, `:epub/custom-css` | option | `false`, `""` | Suppress publisher CSS / inject custom CSS |
| `theme/select` | command | — | Live theme picker (`SPC t c`) |
| `doc/recolor-dark`, `doc/recolor-sepia` | command | — | Toggle recolor minor modes (`C-r`, `SPC t d/s`) |
| `ui/toggle-zen` | command | — | Zen mode (`F11`, `SPC t z`) |

### Keys, modes and chrome

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:keys/hints-delay-ms` | option | `280` | Delay before prefix key hints appear |
| `:ui/hover/delay-ms` | option | `250` | Word-hover lookup delay |
| `:ui/header/show-headerline`, `:ui/header/show-modeline` | option | `true`, `true` | Chrome visibility |
| `:ui/header/line-format`, `:ui/header/modeline-format` | option | `:default` | Chrome templates |
| `:ui/header/progress-mode`, `:ui/header/progress-ticks` | option | `:book`, `true` | Reading progress display |
| `:ui/chrome/sidebar-width`, `:ui/chrome/overlay-width` | option | `260`, `620` | TOC sidebar and completion popup widths |
| `:ui/navigation/zen-fullscreen` | option | `true` | Fullscreen when entering zen mode |
| `:ui/chrome/meta-style` | option | `:compact` | Library/list metadata density |
| `help/bindings`, `help/describe-key` | command | — | Key documentation (`SPC h b/k`) |
| `command-prompt`, `eval/expression` | command | — | `M-x`, `M-:` one-shot evaluation |
| `vim/exit-modes` | command | — | Leave active minor modes (`ESC`) |
| `ui/toggle-progress`, `ui/toggle-toc` | command | — | Toggle progress bar / TOC sidebar |

### Documents and reading

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:ui/navigation/scroll-step`, `:ui/navigation/move-screen-ratio` | option | `96`, `0.5` | Line scroll and wheel/page ratio |
| `:ui/navigation/smooth-scroll`, `:ui/navigation/wheel-zoom-on-cursor` | option | `true`, `true` | Scroll feel |
| `:ui/navigation/zoom-step`, `:ui/navigation/zoom-min`, `:ui/navigation/zoom-max` | option | `1.15`, `0.25`, `5.0` | Zoom limits/step |
| `:ui/navigation/default-fit-mode` | option | `:best-fit` | Initial fit |
| `:search/debounce-ms`, `:search/wrap`, `:search/regex` | option | `200`, `true`, `false` | Search behavior |
| `:search/case-mode` | option | `:smart` | `:smart`, `:insensitive`, `:sensitive` |
| `:search/highlight-all` | option | `true` | Highlight every match |
| `:file/auto-reload`, `:file/auto-reload-debounce-ms` | option | `true`, `300` | File-change reload via `fs/watch/set` |
| `:comic/disable-recolor`, `:comic/default-fit-mode` | option | `true`, `:best-fit` | CBZ rendering |
| `doc/goto-top`, `doc/goto-bottom` | command | — | `gg`, `G` |
| `doc/next-page`, `doc/prev-page` | command | — | `J`/`K`, `PGDN`/`PGUP` |
| `doc/scroll-up/down/left/right`, `doc/scroll-half-up/down` | command | — | `h/j/k/l`, `d/u`, `C-d/C-u` |
| `doc/zoom-in/out/reset`, `doc/fit-*` | command | — | `+/-/0`, `s/W/a/H/c` |
| `doc/reload-active` | command | — | Force reload current document |
| `hint/activate` | command | — | `f`, `F`, `;` link following |
| `smart/peek-or-lookup` | command | — | `g k` peek, falls back to Yomitan |
| `bookmark/add` | command | — | `SPC s m` |

### Library and sessions

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:ui/startup/view` | option | `:welcome` | `:welcome`, `:library`, `:session` |
| `:library/path` | option | `~/docs/books/kindle` | Calibre `metadata.db` directory |
| `:session/auto-restore` | option | `false` | Restore workspace at daemon start |
| `:session/save-debounce-ms` | option | `1500` | Workspace save debounce |
| `library/open`, `library/refresh` | command | — | Open/rebuild `*Library*` |
| `library/toggle-view`, `library/filter`, `library/clear-filter` | command | — | Grid/list toggle and FTS filtering |
| `session/save`, `session/restore` | command | — | Explicit workspace snapshots (`SPC Q`) |
| `completion/open-recents`, `completion/open-unified-switcher` | command | — | `SPC f r`, `SPC ,` |
| `completion/open-bookmarks`, `completion/open-clipboard-ring` | command | — | Bookmark and clipboard pickers |

### REPL

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:repl/popup-ratio` | option | `0.7` | Split ratio for `repl/popup` |
| `:repl/height`, `:repl/welcome-message` | option | `260`, `"REPL ready."` | Pane height / banner |
| `repl/toggle`, `repl/popup` | command | — | `SPC t r`, `SPC r b` |
| `repl/enter-insert`, `repl/enter-visual` | command | — | Enter `:insert-mode` / `:repl-visual-mode` |
| `input/insert-mode`, `input/normal-mode` | command | — | Enable/disable `:insert-mode` on a buffer |
| `eval/expression` | command | — | `M-:`, `SPC :`, `SPC r e` |
| `describe/functions`, `commands/list`, `config/list-options` | command | — | Introspection helpers |

### TTS

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:tts/engine`, `:tts/model`, `:tts/narrator-voice` | option | `:pocket`, `""`, `"alba"` | Baker voice/model selection |
| `:tts/voice-pools`, `:tts/speed-cycle` | option | — , `@[1.0 …]` | Per-speaker pools and speed cycling |
| `:tts/default-speed` | option | `1.0` | Playback speed |
| `:tts/pause-dialogue-ms`, `:tts/pause-paragraph-ms` | option | `180`, `350` | Baked pauses |
| `:tts/baker-cmd`, `:tts/audio-dir`, `:tts/db-path` | option | `"verso-bake"`, `""`, `""` | Baker command and storage overrides |
| `:tts/dry-run`, `:tts/force`, `:tts/fresh-audio` | option | `false` | Baker behavior flags |
| `:tts/attribution-mode`, `:tts/llm-endpoint`, `:tts/llm-model` | option | `:llm`, local endpoint | Speaker attribution via LLM |
| `:tts/decision-endpoint`, `:tts/decision-model` | option | `""`, `""` | Second-pass attribution overrides |
| `tts/bake-chapter`, `tts/bake-book` | command | — | `SPC a b/B` |
| `tts/toggle-play`, `tts/stop` | command | — | `SPC a p`, stop playback |
| `tts/seek-back/forward`, `tts/speed-up/down` | command | — | ±10 s, speed steps |
| `tts/cast-editor`, `tts/rebake`, `tts/recast` | command | — | Voice/color editing and rebaking |
| `tts/status`, `tts/inspect`, `tts/voices`, `tts/library`, `tts/doctor`, `tts/export`, `tts/clear` | command | — | Diagnostics and management |

### OCR

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:ocr/language` | option | `"eng"` | Tesseract language |
| `:ocr/min-drag` | option | `6` | Minimum region drag in pixels |
| `:ocr/fill-color`, `:ocr/border-color` | option | `#ffaf0024`, `#ffaf00f2` | Region selection colors |
| `ocr/run-page`, `ocr/run-region`, `ocr/run-document` | command | — | `SPC d o/r/O` |
| `ocr/page/run`, `ocr/region/run`, `ocr/document/run`, `ocr/file/run` | cfun | — | Underlying `ocr/*` primitives |

### Yomitan

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:yomitan/dict-dir` | option | `$XDG_DATA_HOME/verso/yomitan` | Dictionary storage |
| `:yomitan/auto-download`, `:yomitan/default-dicts` | option | `true`, list | Startup downloads (disabled by `VERSO_NO_AUTO_DOWNLOAD`) |
| `:yomitan/auto-script-route` | option | `true` | Route Latin vs CJK lookups |
| `:yomitan/max-results` | option | `8` | Popover result cap |
| `yomitan/import-file`, `yomitan/download-prompt`, `yomitan/download-defaults` | command | — | Dictionary management |
| `yomitan/lookup-at-point`, `yomitan/lookup-prompt` | command | — | `SPC d d`, hover and `g k` fallback |
| `yomitan/dict/import` | cfun | — | Native ZIP dictionary importer |

### Image gallery and viewer

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:image/viewer/default-dir` | option | `""` | Directory scanned by bare `image/open` |
| `:image/viewer/zoom-step`, `:image/viewer/pan-step` | option | `1.25`, `80` | Viewer zoom/pan increments (zoom clamped 0.05…8) |
| `:image/viewer/cache-limit` | option | `24` | Texture LRU size |
| `:magnifier/radius`, `:magnifier/zoom` | option | `120`, `2.5` | Document magnifier geometry |
| `:magnifier/border-width`, `:magnifier/border-color` | option | `2.0`, `nil` | Document magnifier border |
| `image/open`, `image/viewer-open` | command | — | Scan directory / open one file |
| `image/toggle`, `image/next`, `image/prev`, `image/close` | command | — | Gallery ↔ image mode, stepping, teardown |
| `image/zoom-in/out`, `image/fit`, `image/pan-*` | command | — | `+/-/0`, `h/j/k/l` |
| `image/layout-toggle`, `image/magnifier-toggle`, `image/ocr` | command | — | `g`, `m`, `o` |
| `magnifier/toggle`, `magnifier/zoom-in/out`, `magnifier/radius-up/down` | command | — | Document lens controls (`m`, `+/-`, `[/]`) |

### Discord, portal and network

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:discord/rpc-enabled` | option | `false` | Opt-in Rich Presence |
| `:discord/client-id` | option | `""` | Discord application id |
| `:discord/show-title`, `:discord/show-chapter`, `:discord/show-page`, `:discord/idle-text` | option | `true`, `"On …"` | Presence fields |
| `:analytics/min-dwell-sec`, `:analytics/max-dwell-sec`, `:analytics/default-pages-per-min` | option | `5`, `120`, `1.0` | Dwell filtering and KPI baseline |
| `discord/toggle` | command | — | Toggle presence |
| `file/open-portal`, `portal/file/open`, `portal/uri/open` | command/cfun | — | Native portal with in-app fallback |
| `analytics/open` | command | — | `SPC h a` canvas dashboard |
| `log/open`, `log/copy-all` | command | — | `SPC h l` log buffer |
| `dialogue/toggle` | command | — | `SPC t q` dialogue highlighting |

### IPC and system

| Item | Kind | Purpose |
| --- | --- | --- |
| `ipc/daemon/quit`, `ipc/activation/token-set` | cfun | Minimal native IPC surface |
| `sys/job/spawn`, `sys/dir/scan`, `sys/timer/set/cancel`, `sys/cli/opts` | cfun | Jobs, scans, timers, CLI options |
| `db/sql/exec`, `db/sql/query` | cfun | Bound-parameter SQLite access |
| `ui/css/load`, `ui/notification/send`, `ui/popover/*` | cfun | Chrome, toasts, popovers |
| `editor/text`, `editor/cursor`, `editor/cursor/set`, `editor/insert`, `editor/delete`, `editor/history/push`, `editor/history/move` | cfun | Per-buffer input editor primitives |
| `history/*` | Janet | Single history service in `runtime/history.janet` (see §13) |
| `frame/layout/serialize` | cfun | Workspace snapshot source |
| `verso -e '<expr>'` | CLI | Evaluate one expression over the socket |
| `verso --status/--stop/--restart` | CLI | Daemon control |

## 17. Appendix: environment, paths and native cfuns

### Environment variables

| Variable | Effect |
| --- | --- |
| `VERSO_RUNTIME_DIR` | Override runtime dir **only if** it contains `init.janet` |
| `VERSO_DB_PATH` | Override SQLite DB path |
| `VERSO_FIXTURES_DIR` | Point tests at generated fixture files (default `build/test_fixtures`) |
| `VERSO_TEST_MODE` | Exposes the `test/*` cfuns (`test/input/key`, `test/frame/screenshot`, …) |
| `VERSO_LOAD_PATH` | `:`-separated extra policy/feature directories appended to `config/load-path` |
| `VERSO_AUDIO_NULL` | Use a null audio device (no real output) |
| `VERSO_NO_AUTO_DOWNLOAD` | Skip default Yomitan dictionary downloads |
| `XDG_CONFIG_HOME` / `XDG_DATA_HOME` / `XDG_CACHE_HOME` / `XDG_RUNTIME_DIR` | Standard XDG bases for config, DB/dictionaries, covers/audio, socket |
| `XDG_ACTIVATION_TOKEN` | Wraps `-e` payloads in `(ipc/set-activation-token "…")` for window activation |
| `TESSDATA_PREFIX` | Tesseract language data location (set by `nix develop`) |
| `LD_LIBRARY_PATH` | In-tree library path (set by `nix develop`) |

### Paths

| Path | Resolution |
| --- | --- |
| Runtime Janet dir | `VERSO_RUNTIME_DIR` → `<exe>/runtime` → `<exe>/../runtime` → `<exe>/../share/verso/runtime` → compile-time source/install dir |
| User config | `$XDG_CONFIG_HOME/verso/init.janet`, else `~/.config/verso/init.janet`; override `--init-file` / `--config` |
| Config load path | `<config-dir>/lisp`, `<config-dir>/plugins`, and `:`-separated `$VERSO_LOAD_PATH` entries (`config/load-path`) |
| SQLite DB | `VERSO_DB_PATH`, else `$XDG_DATA_HOME/verso/verso.db`, else `~/.local/share/verso/verso.db` (WAL) |
| IPC socket | `--socket`, else `$XDG_RUNTIME_DIR/verso.sock`, else `/tmp/verso-<uid>.sock` |
| Cover cache | `$XDG_CACHE_HOME/verso/covers/<doc-hash>.png` |
| TTS cache | `:tts/audio-dir` or `$XDG_CACHE_HOME/verso/tts/<doc-hash>/` |
| Yomitan dictionaries | `:yomitan/dict-dir`, default `$XDG_DATA_HOME/verso/yomitan` |
| Comix cache/download | `:comix/cache-dir`, `:comix/download-dir` |
| Startup log | 0600 temp file under `XDG_RUNTIME_DIR`, replayed on early daemon exit, then unlinked |

### Native cfuns by prefix

Core bindings are registered in `register_janet_bindings` (`src/janet/bindings.cpp`);
extensions are registered from `src/ext/*` via `janet_cfuns_prefix`. Each suffix below is
appended to its prefix, e.g. `frame` + `window/new` → `frame/window/new`.

| Prefix | Cfuns (suffixes) |
| --- | --- |
| `frame` | `window/new`, `window/close`, `window/current`, `window/focus`, `title/set`, `layout/panes`, `focus/pane`, `window/list`, `fullscreen/set`, `chrome/state`, `layout/serialize` |
| `pane` | `layout/split`, `layout/close`, `layout/close-others`, `layout/balance`, `focus/dir`, `swap/dir`, `layout/undo`, `layout/redo`, `layout/resize`, `buffer/set`, `buffer/get`, `focus/id`, `focus/current` |
| `buf` | `lifecycle/create`, `lifecycle/destroy`, `lifecycle/list`, `state/internal?`, `state/type`, `focus/current`, `state/info`, `state/title` |
| `text` | `content/set`, `content/markup-append`, `content/get`, `scroll/by`, `scroll/to`, `view/size`, `search/run`, `search/clear` |
| `doc` | `lifecycle/open`, `security/unlock`, `state/info`, `page/size`, `navigation/goto`, `navigation/scroll`, `zoom/set`, `view/opts-set`, `view/fit`, `recolor/set`, `epub/layout-set`, `region/render`, `cover/extract`, `content/toc`, `search/run`, `stext/range`, `stext/hit`, `stext/char`, `stext/words`, `content/links`, `region/screen-point`, `page/visible`, `state/caret-anchor`, `magnifier/set`, `magnifier/active?`, `magnifier/opts-set`, `selection/color-set`, `hover/delay-set`, `ocr/opts-set`, `lifecycle/reload`, `region/select`, `region/cancel` |
| `canvas` | `render/draw`, `view/size` |
| `list` | `items/set`, `layout/set`, `activation/set`, `on-select/set`, `selection/move`, `activation/trigger`, `selection/index`, `navigation/page`, `navigation/section` |
| `overlay` | `list/scroll`, `selection/move`, `selection/activate`, `history/prev`, `history/next`, `completion/accept`, `completion/refresh`, `input/focus`, `session/open`, `session/close`, `state/open?`, `items/set`, `meta/cycle`, `meta/style-set`, `width/set`, `layer/draw`, `state/get` |
| `ui` | `headerline/set`, `progress/set`, `progress/ticks-set`, `progress/ticks-toggle`, `progress/colors-set`, `modeline/set`, `modeline/toggle`, `sidebar/set`, `sidebar/width-set`, `topbar/toggle`, `notification/send`, `css/load`, `popover/show`, `popover/hide`, `popover/scroll`, `audio-bar/set`, `audio-bar/on-action` |
| `input` | `mode`, `clipboard/set`, `clipboard/get` |
| `editor` | `text`, `cursor`, `cursor/set`, `insert`, `delete`, `home`, `end`, `history/push`, `history/move`, `clipboard/set-image` |
| `completion` | `visible?`, `doc-visible?`, `move`, `accept`, `hide`, `show`, `doc-scroll` |
| `sys` | `job/spawn`, `dir/scan`, `timer/set`, `timer/cancel`, `cli/opts` |
| `db` | `sql/exec`, `sql/query` |
| `ipc` | `daemon/quit`, `activation/token-set` |
| `repl` | `input/exit`, `input/focus`, `display/clear`, `display/height-set`, `history/move`, `history/scroll`, `history/text`, `history/clear`, `history/set`, `cursor/move`, `cursor/state`, `output/append`, `output/markup-append` |
| `test` (`VERSO_TEST_MODE` only) | `frame/screenshot`, `input/key`, `repl/text`, `repl/eval`, `input/pointer`, `completion/hover`, `completion/state` |

Extensions, one line each (prefix → suffixes):

| Extension (source) | Prefix → cfuns |
| --- | --- |
| `http_ext.cpp` | `http` → `request/send` |
| `http_batch_ext.cpp` | `http` → `request-batch` |
| `json_ext.cpp` | `json` → `value/decode`, `value/encode` |
| `fs_watch_ext.cpp` | `fs` → `watch/set`, `watch/cancel` |
| `fuzzy_ext.cpp` | `orderless` → `filter/apply` |
| `img_ext.cpp` | `img` → `texture/load`, `texture/free` |
| `zip_ext.cpp` | `yomitan` → `dict/import` |
| `zip_write_ext.cpp` | `zip` → `archive/create` |
| `crypto_ext.cpp` | `crypto` → `hash/xxhash` |
| `hash_ext.cpp` | `crypto` → `hash/sha256`; `encoding` → `base64/encode`, `base64/decode` |
| `portal_ext.cpp` | `portal` → `file/open`, `uri/open` |
| `ocr_ext.cpp` | `ocr` → `page/run`, `region/run`, `document/run`, `file/run` |
| `discord_ext.cpp` | `discord` → `session/connect`, `activity/set`, `activity/clear`, `session/disconnect`, `session/status` |
| `audio_ext.cpp` | `audio` → `playback/load`, `playback/play`, `playback/pause`, `playback/stop`, `seek`, `playback/position`, `playback/duration`, `speed/set`, `playback/state` |
| `proc_ext.cpp` | `proc` → `lines/spawn`, `process/kill` |

M1 substrate additions in `src/janet/bindings.cpp` expose `sys/main-thread?`, `sys/binding/get`, and `sys/binding/set`.

### Policy API (M1)

| Module | Public symbols |
| --- | --- |
| `runtime/context.janet` | `context/locate-buffer`, `context/normalize`, `context/bind`, `with-context`, `context/current`, `context/snapshot`, `context/buffer`, `context/frame`, `context/pane`, `context/view`, `context/command`, `context/with-buffer`, `context/assert-main-thread` |
| `runtime/vars.janet` & `runtime/config.janet` | `vars/defs`, `vars/scope-alive?`, `var/define`, `defvar`, `var/default`, `var/resolve`, `var/get`, `var/set-local`, `var/set`, `var/unset-local`, `var/with`, `var/buffer-table`, `var/describe`, `var/list`, `vars/serialize-buffer`, `vars/restore-buffer`, `get-opt-local`, `set-opt-local`, `config/set-env`, `config/set-post-reload-fn`, `config/set-active-init-path`, `config/snapshot`, `config/restore`, `config/finalize`, `config/load-file`, `config/reload-file`, `config/reload-all`, `config/watch`, `config/unwatch`, `config/scan-load-path`, `config/check`, `config/format-check`, `config/debug-init`, `config/init-error` |
| `runtime/features.janet` | `config/load-path`, `config/ensure-load-path-dirs`, `feature/provide`, `feature/require`, `feature/loaded?`, `feature/list`, `feature/path`, `after-load`, `with-eval-after-load`, `after-load/run`, `after-load/clear-file`, `features/current-file`, `features/push-file!`, `features/pop-file!`, `features/set-env`, `features/set-file-loader-fn` |
| `runtime/auto-mode.janet` | `auto-rule/registry`, `auto-rule/define`, `auto-rule/remove`, `auto-rule/list`, `auto-rule/describe`, `auto-rule/context`, `auto-rule/run`, `auto-rule/explain` |
| `runtime/scope.janet` | `scope/alive?`, `scope/open`, `scope/ensure`, `scope/current`, `scope/register`, `scope/unregister`, `scope/on-close`, `scope/close`, `scope/with`, `scope/list`, `scope/describe`, `scope/timer`, `scope/watch` |
| `runtime/effect.janet` | `effect/after`, `effect/now`, `effect/cancel`, `effect/queue` |
| `runtime/prompt.janet` & `runtime/history.janet` | `prompt/active?`, `prompt/current`, `prompt/queue`, `prompt/key-capture-active?`, `prompt/history-move`, `prompt/handle-key`, `prompt/read`, `prompt/read-string`, `prompt/read-number`, `prompt/read-choice`, `prompt/read-file`, `prompt/read-key`, `prompt/y-or-n-p`, `prompt/yes-or-no-p`, `prompt/close`, `history/register-domain` |
| `runtime/commands.janet` | `defcommand`, `defcmd`, `defcmd-meta`, `commands/register`, `commands/has-flag?`, `commands/set-key-hint`, `commands/collect-args`, `commands/call`, `commands/invoke`, `commands/invoke-interactive`, `commands/run`, `commands/repeat`, `commands/history`, `commands/list`, `this-command`, `last-command` |
| `runtime/advice.janet` | `advice/add`, `advice/remove`, `advice/enable`, `advice/list`, `advice/install`, `advice/uninstall`, `advice/max-depth` |
| `runtime/hooks.janet` | `hook/define`, `hook/add`, `hook/remove`, `hook/enable`, `hook/disable`, `hook/clear`, `hook/list`, `hook/describe`, `hook/run`, `hook/run-filter`, `hook/run-until`, `hook/run-until-failure` |
| `runtime/help.janet` | `help/open`, `help/render`, `help/get-text`, `help/follow-link`, `help/back`, `help/close`, `describe/command`, `describe/function`, `describe/variable`, `describe/option`, `describe/mode`, `describe/hook`, `describe/keymap`, `describe/buffer`, `describe/key`, `describe/errors`, `apropos`, `where-is` |
| `runtime/errors.janet` | `debug-on-error`, `errors/history`, `errors/guard`, `errors/raise`, `errors/handle`, `errors/report`, `errors/warn`, `errors/message`, `errors/open-warnings`, `errors/warnings-buffer-id`, `errors/messages-buffer-id`, `errors/on-cpp-error`, `errors/install-handlers`, `errors/last` |
| `runtime/testing.janet` (`VERSO_TEST_MODE`) | `testing/registry`, `testing/clear`, `testing/register`, `deftest`, `testing/assert`, `testing/assert-eq`, `testing/run-all`, `run-all` |
