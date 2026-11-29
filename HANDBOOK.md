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

C++ fires generic hooks (`:repl-key`, `:overlay-key`, `:on-cancel`, `:on-page-turn`,
`:on-doc-open`, `:on-selection`, `:on-link-click`, …) with only key names and state flags.
The *meaning* of a key or event is assigned in Janet. The same applies to rendering values:
C++ rejects physically invalid geometry, but Janet chooses colors, zoom limits, paddings and
font stacks.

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
(set-opt :theme :sepia)
(set-opt :startup-view :calibre)     # :welcome | :library | :session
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
| TTS cache | `:tts-audio-dir` or `$XDG_CACHE_HOME/verso/tts/<doc-hash>/` |
| Yomitan dictionaries | `:yomitan-dict-dir`, default `$XDG_DATA_HOME/verso/yomitan` |

Useful test/escape-hatch environment variables: `VERSO_NO_AUTO_DOWNLOAD=1` (skip default
dictionary downloads), `VERSO_AUDIO_NULL=1` (no real audio device), `VERSO_TEST_MODE=1`
(exposes `test/*` cfuns).

## 3. Configuration

### Options

Options are declared with `defopt` (or `config/register-opt`) and read/written with
`get-opt`/`set-opt`. An option spec may carry `:doc` and `:on-change`:

```janet
(defopt :scroll-step 96 {:doc "Pixels per j/k press"})

(defopt :my-wrap true
  {:doc "Wrap my feature"
   :on-change (fn [v] (ui/notification/send :info (string "wrap=" v)))})
```

While the user init file is being evaluated, `on-change` callbacks are suppressed and
recorded; they are fired once afterwards by `config/apply-init-opts` (theme callbacks are
skipped because the theme is loaded once, after all options are applied). An `:on-opt-change`
hook also runs for every `set-opt` outside init loading.

Introspection:

```janet
(config/list-options)          # [{:name :value :default :doc} ...]
(get-opt :theme :dark)         # value, declared default, or supplied fallback
(set-opt :zoom-max 4.0)        # returns the effective value
```

### Themes and colors

Themes are Base16 palettes. Built-ins are `:dark`, `:light` and `:sepia`; custom themes use
`define-theme :name {...}` with `:base00`…`:base0F` and `:recolor` (`:none`, `:dark`,
`:sepia`). `theme/load` rebuilds CSS, recolors every document buffer, fires
`:on-theme-change`, and updates progress/sidebar/overlay sizing. `theme/select` is the live
preview picker (`SPC t c`).

User color overrides are **Base16 slots only** and apply only to the theme configured as the
default:

```janet
(set-opt :theme :dark)
(set-opt :base07 "#00afaf")     # #RRGGBB only; invalid values fall back
```

Other color-ish options behave the same way: `util/valid-css-color` and native hex parsing
accept `#RRGGBB` (and `#RRGGBBAA` where alpha is meaningful) and ignore anything else.
Document recoloring is GPU-based: `doc/recolor-dark`, `doc/recolor-sepia` (`C-r`, `SPC t d/s`)
toggle `:dark-mode`/`:sepia-mode` minor modes; `:dark-mode-contrast` scales it. CBZ buffers
skip recoloring when `:comic-disable-recolor` is true.

### CSS-variable typography

`config/build-theme-css` emits only custom properties; structural rules live in
`src/ui/theme.css` and are compiled into the embedded fallback stylesheet at configure time.
Janet options map to CSS variables:

- `:ui-font-sans` → `--font-sans`, `:ui-font-mono` → `--font-mono`
- `:ui-font-size-text/meta/hint` → `--fs-text`, `--fs-meta`, `--fs-hint` (and derived `--fs-counter`)
- `:ui-icon-size` → `--icon-size`, `:ui-bar-height` → `--bar-h`
- `:ui-padding-scale` → `--sp-1` … `--sp-54`

A bare font family name is quoted and given a generic fallback; stacks containing commas or
quotes are used verbatim. Changing any of these options reloads the theme CSS live. EPUB
reflow uses a separate builder: `config/build-epub-css` / `config/apply-epub-layout` turn
`:epub-font-*`, `:epub-line-height`, `:epub-margin-*`, `:epub-text-align`,
`:epub-ignore-publisher-css` and `:epub-custom-css` into injected layout CSS and call
`doc/epub/layout-set`.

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

### Dispatch

GTK's capture controller calls `(dispatch-key frame-id key-string)` synchronously.
Resolution order is: overlay map → active buffer modes (newest first) → global map.
Digits accumulate a count (clamped to 1…100) and are passed as the first argument to
functions; named commands are invoked that many times. A prefix match waits for the next
key and shows a hints popup after `:key-hints-delay-ms` (default 280 ms). `M-x` opens the
command prompt; `SPC` opens the leader tree; `help/describe-key` (`SPC h k`) describes the
next sequence.

ESC / C-g cancel a pending prefix or count. Frame-level dismissal lives in the
`:on-cancel` filter hook: a visible completion popup is dismissed first, then a popover,
then an overlay; otherwise the key continues to the REPL insert path or normal dispatch.

### Core key maps

| Context | Keys |
| --- | --- |
| Documents | `h/j/k/l` scroll, `J/K` or `PGDN/PGUP` pages, `d/u`/`C-d/C-u` half screen, `[`/`]` chapters, `gg`/`G` first/last, `C-o/C-i` jump list, `+/-/0` zoom, `s/W/a/H/c` fit modes, `/` search, `n/N` next/prev match, `f/F/;` link hints, `v` caret, `y` copy, `m` magnifier, `g k` peek, `TAB` TOC, `C-r` recolor, `ESC` exit modes |
| Library / gallery | `h/j/k/l` and arrows move, `RET` open, `v` layout toggle, `/` filter, `[`/`]` sections, `gg/G/HOME/END` bounds, `d/u` half page, `C-f/C-b/PGDN/PGUP` full page |
| Image viewer | `h/j/k/l` pan, `+/-/0` zoom/fit, `n/N` next/prev image, `m` lens, `o` OCR, `q/ESC` back to gallery; gallery `g` layout, `q` close |
| REPL normal | `i`/`RET` insert, `h/l` cursor, `j/k` history, `0/$` line edges, `w/b` words, `A/I` append/insert, `q` close |
| Global | `C-h/j/k/l` pane focus, `C-w v/s/h/j/k/l/H/J/K/L/…` window tree, `M-RIGHT/LEFT/UP/DOWN` resize, `C-=` zoom in, `C--` out, `C-0` reset, `C-c` copy, `F11` zen, `M-x` commands, `M-:` eval |

`input/mode :capture|:passthrough` controls whether keys go through `dispatch-key` or reach
GTK entries directly. Zen mode (`F11`, `SPC t z`) hides chrome and optionally fullscreens,
with per-frame state saved and restored.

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
from `:zoom-min`/`:zoom-max`/`:zoom-step`/`:default-fit-mode`; smooth scrolling is enabled
by `:smooth-scroll`.

`completion/open-search` (`/`, `SPC s s`) runs a debounced (`:search-debounce-ms`) search via
`doc/search/run`, groups hits by chapter, highlights all matches with an overlay layer and
previews on highlight; `n`/`N` use `:search-wrap`, `:search-case-mode` and `:search-regex`.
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
`:session-save-debounce-ms`, flushed on quit); `:session-auto-restore` or
`:startup-view :session` restores it at daemon start. `session/save` / `session/restore`
are available under `SPC Q`.

`completion/open-recents` (`SPC f r`) browses recent documents; `SPC ,` is the unified
switcher (`b` buffers, `r` recents, `m` bookmarks; all by default). Picker ranking combines
orderless matching with SQLite frecency (`completion_history`).

The `*Library*` buffer is a `:grid` buffer grouped by series with cached cover thumbnails.
`library/open` (`SPC f l`), `library/refresh`, `library/toggle-view`, `library/filter`,
`library/clear-filter`. Calibre metadata is read from `:calibre-library-path/metadata.db`
with an `ATTACH DATABASE` query (`calibre/load-library`) and merged into the local catalog;
series index controls ordering.

### Links and footnotes

`hint/activate` (`f`, `F`, `;`) labels visible links with `asdfghjklqwertyuiopzxcvbnm` and
follows typed prefixes; external URIs go through `portal/uri/open`. A single click on an
internal link peeks the target via `footnote/peek-link` (rendered PDF region or extracted
EPUB text); double-click jumps. `footnote/peek-at-point` is `SPC s p`, and `g k`
(`smart/peek-or-lookup`) peeks a link or falls back to Yomitan. `:dialogue-quote-pairs`
drives the `:dialogue-highlight-mode` minor mode (`SPC t q`) that highlights quoted speech
and can dim narration.

## 6. REPL

`repl/toggle` (`SPC t r`) opens `*REPL*` in the current pane; `repl/popup` (`SPC r b`) splits
a pane below with ratio `:repl-popup-ratio`. The entry is a native GTK entry; the normal-mode
keymap handles capture-mode keys and the `:repl-key` hook supplies the insert keymap. Unlike
documents, canvas and list buffers, the REPL is not a custom snapshot widget — see
*How views are drawn* for the frame-level state implications.

| Mode | Keys |
| --- | --- |
| Normal | `i` / `RET` enter insert; `h`/`l` char; `j`/`k` history; `0`/`$` line edges; `w`/`b` word motions; `A`/`I` append/insert at edge; `q` close |
| Insert | `ESC`/`C-g` dismiss suggestions first, otherwise leave insert; `TAB`/`S-TAB` show or move completion; `RET` accept completion; `UP`/`DOWN` and `C-p`/`C-n` completion or history; `M-p`/`M-n` history in eval overlay; `PGUP`/`PGDN` scroll history; `C-l` clear display |

Command history is persisted in SQLite (`repl_history`) and loaded per frame. Completion
draws from the root environment, registered commands and `:option` keywords; exact prefix
matches rank ahead of substring matches. Useful exploration:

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
| `(image/open &opt path)` / `(image/viewer-open &opt path)` | Open a file or scan a directory into a gallery; no argument uses `:image-default-dir` or the unified switcher |
| `image/toggle` | Switch between gallery and full image view (`q`/`ESC` in image mode) |
| `image/next`, `image/prev` | Step through the gallery (`n`/`N` in image mode) |
| `image/zoom-in`, `image/zoom-out`, `image/fit` | Zoom by `:image-zoom-step`, clamp 0.05…8; fit to viewport (`+`/`-`/`0`) |
| `image/pan-left/right/up/down` | Pan by `:image-pan-step` pixels (`h/j/k/l` in image mode) |
| `image/layout-toggle` | Sectioned grid ↔ sectioned list (`g` in gallery) |
| `image/magnifier-toggle` | Whole-image zoom lens (`m`) |
| `image/ocr` | OCR the current file with `:ocr-language`, copy text, report word/char counts (`o`) |
| `image/close` | Destroy gallery and image buffers and free textures (`q` in gallery) |

Images decode off-thread through `img/texture/load`, which passes a texture id and
`{:w :h}` to a main-loop callback. Janet keeps an LRU of at most `:image-cache-limit`
(24) textures, never evicting the one on screen, and uses a generation counter plus a
`zoom-pending` flag so late async loads cannot overwrite a zoom or a closed gallery. Every
texture must be released with `img/texture/free`; `image/close` and the `:on-doc-close` hook
do this.

The canvas renderer supports `clear`, `rect`, `roundedrect`, `border`, `line`, `text`, `image`
and Pango markup. The image magnifier is drawn as a centered rounded rectangle with a
second, larger image draw plus a border: it magnifies the current pan focus, **not** the
mouse position, because the canvas view has no pointer-following lens. `:magnifier-radius`,
`:magnifier-zoom` and `:magnifier-border-*` apply to the document magnifier; the image lens
uses its own fixed geometry.

## 8. Other features

### TTS read-along and mini player

Audio is baked offline and played back in the daemon:

1. `tts/bake-chapter` (`SPC a b`) or `tts/bake-book` (`SPC a B`) writes a JSON manifest and
   spawns `verso-bake` (`:tts-baker-cmd`) through `proc/lines/spawn`.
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
  `:ocr-min-drag` and fill/border colors.
- **Yomitan** imports `.zip` dictionaries (`yomitan/import-file`, `yomitan/download-prompt`,
  `yomitan/download-defaults`) into SQLite, routes Latin vs CJK lookups with inflections, and
  shows a Base16 popover. Hover and `g k` / `SPC d d` trigger lookups;
  `:yomitan-auto-download` and `VERSO_NO_AUTO_DOWNLOAD` control startup downloads.
- **Magnifier** (`m`, `SPC t m`) is a circular document lens; `+/-` zoom and `[/]` radius in
  `:magnifier-mode`.
- **Discord Rich Presence** is opt-in (`:discord-rpc-enabled`, `:discord-client-id`); the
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
  --daemon               Start the IPC server in the background
  --restart              Stop running daemon (if any) and start a fresh one
  --stop                 Stop the running daemon gracefully
  --status               Check whether daemon is running on --socket
  --init-file <path>     Load alternate init.janet config file
  -e, --eval <expr>      Evaluate Janet S-expression
  --socket <path>        Unix domain socket path
  --client               Fail instead of spawning daemon when unreachable
  --version              Print version and exit
  -h, --help             Show this help
```

`--config <path>` is accepted as an alias of `--init-file` but is not shown in `--help`.
`--daemon`, `--restart` and `--stop` are handled before any launch decision; `--client`
cannot be combined with `--daemon`/`--restart`. `--daemon-child` is the internal detached
daemon mode. A bare first argument of `restart`, `stop` or `status` is also accepted when it
is not an existing file (so a file literally named `status` still opens as a document).

Client behavior:

- With `-e`, send the expression wrapped in `(do (ipc/set-activation-token "...") <expr>)`
  when `XDG_ACTIVATION_TOKEN` is set; otherwise send the expression as-is.
- With files, send `(ipc/open-files @["/abs/path" ...] "<token>")`.
- With neither, send `(ipc/open-default "<token>")`, which focuses the current window or
  restores a session / opens `:startup-view`.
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

verso has four display paths. Three are custom GTK widgets with a `snapshot()`
implementation; the REPL is the exception — it is a composite of stock widgets.
Knowing which path a buffer uses tells you where to look when changing rendering,
invalidation or key handling. The widget for a buffer is chosen by its `BufType` when a
pane builds its content.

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

### REPL → not a custom snapshot widget

`repl/toggle` / `repl/popup` build their pane in `Frame::create_repl_pane_widget`
(`src/ui/frame.cpp:830`). The result is a vertical `GtkBox` containing a scrolled,
non-editable `GtkTextView` for history plus a horizontal prompt bar (`GtkLabel` `>` and a
`GtkEntry`). There is no `snapshot()` override, no REPL entry in `buf->canvas_ops`, and no
document backend.

Every `Frame` owns one `repl_history_buf_` — created at frame construction
(`src/ui/frame.cpp:278`) with an `lr-repl-end` mark. Each pane's `GtkTextView` is created
with `gtk_text_view_new_with_buffer(repl_history_buf_)`, so all REPL panes of a frame show
the same history buffer.

Keys are handled by a `GtkEventControllerKey` attached to the entry in the **capture**
phase (`GTK_PHASE_CAPTURE`). `Frame::on_repl_key` (`src/ui/frame.cpp:2158`) normalizes the
key to a name and calls `hook/run-filter :repl-key false frame-id key-name`; a truthy
result from any filter consumes the key. Otherwise C++ performs only readline byte editing
(`handle_readline_entry_key` with `repl_kill_ring_`) and lets the rest fall through to the
entry. The insert keymap itself is pure Janet — the `:repl-key` hook in
`runtime/repl.janet:465` — while normal-mode REPL keys go through the ordinary dispatch
path.

**Implication:** REPL state is frame-level, not buffer-model-level. History text, the end
mark, kill ring, cursor and scroll helpers live on `Frame`, not on a `BufferModel`.

- Multiple REPL panes in one frame (a popup plus a dedicated pane) share one history
  buffer and show the same output; they are views of the same frame state, not independent
  buffers.
- There is no "REPL buffer id" to attach a buffer-scoped hook or minor mode to. Customize
  REPL behavior through `:repl-key`, `:on-frame-new` and the global/overlay maps, or
  through the `repl/*` cfuns — not through `defmode` on a buffer.
- The REPL never enters the tile or canvas pipeline, so theme recolor and
  `canvas/render/draw` changes cannot affect it. Styling is CSS classes (`lr-repl-pane`,
  `lr-repl-history`, `lr-repl-entry`) applied through `ui/css/load`.

## 11. Extending verso

All public names in runtime modules are namespace-qualified because every module is
imported with `:prefix ""` from `runtime/init.janet`. Prefix your own names (`my/...`) so
they cannot collide with built-ins.

### Concrete Janet building blocks

**An option.** `defopt` (`runtime/config.janet:35`) registers a default and optional
metadata. `:on-change` callbacks are suppressed while the user init file loads, then fired
once by `config/apply-init-opts`; any `set-opt` outside init also fires `:on-opt-change`.

```janet
(defopt :my-wrap true
  {:doc "Wrap long lines in my view"
   :on-change (fn [v] (ui/notification/send :info (string "my-wrap=" v)))})

(get-opt :my-wrap true)     ; value, declared default, or supplied fallback
(set-opt :my-wrap false)    ; returns the effective value
```

**A command.** `defcmd` (`runtime/commands.janet:14`) defines a function and registers it
for `M-x` and key bindings. A named command invoked through a count is called that many
times; a keymap function receives `(fn [count key-str] ...)` instead.

```janet
(defcmd my/toggle-wrap "Toggle my wrap setting" []
  (set-opt :my-wrap (not (get-opt :my-wrap true))))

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
          (fn [segs fid] (array/push segs [:my (get-opt :my-wrap)]) segs)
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

(defopt :my-enabled false
  {:doc "Enable my feature"
   :on-change (fn [v] (ui/notification/send :info (string "my-enabled=" v)))})

(var my/last-buffer nil)

(defn my/record [bid page]
  (set my/last-buffer bid))

(defcmd my/toggle "Toggle my feature" []
  (set-opt :my-enabled (not (get-opt :my-enabled false))))

(defmode :my-mode
  {:keymap @{"m" "my/toggle"
             "g" @{"m" my/toggle :_label "+my"}}
   :modeline "MY"})

(hook/add :on-page-turn :my-page my/record {:priority 60})
(hook/add :filter-modeline :my-modeline
          (fn [segs fid] (if (get-opt :my-enabled) (array/push segs [:my "on"]) segs)))

(put (get modes/global-map "SPC") "m" "my/toggle")
```

Load it by adding `(import plugins/my_plugin :prefix "")` to `runtime/init.janet`. Reload
with `config/reload` (`SPC f R`) after editing.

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
   with `j`/`k` (`doc/scroll-down` / `doc/scroll-up`, `:scroll-step` pixels). Mouse wheel
   scrolls by `:move-screen-ratio`; `h`/`l` pan horizontally.
4. Jump to chapter boundaries with `]`/`[` (`doc/next-chapter` / `doc/prev-chapter`) or to
   document bounds with `gg`/`G` (`doc/goto-top` / `doc/goto-bottom`). Follow links with
   `f`/`F`/`;` (`hint/activate`); single-click peeks, double-click jumps. `C-o`/`C-i` move
   back/forward in the jump list.
5. Change zoom with `+`/`-`/`0` (`doc/zoom-in`, `doc/zoom-out`, `doc/zoom-reset`) and fit with
   `s`/`W`/`a`/`H`/`c` (`doc/fit-best`, `doc/fit-width`, `doc/fit-height`, `doc/fit-content`,
   `doc/zoom-reset`). Limits come from `:zoom-min`/`:zoom-max`/`:zoom-step` and
   `:default-fit-mode`.
6. Search with `/` (`completion/open-search`, debounced by `:search-debounce-ms`) and move
   between hits with `n`/`N` (`completion/search-next` / `completion/search-prev`). Toggle
   the TOC sidebar with `SPC t t` (`ui/toggle-toc`) or jump through it with `SPC t j`
   (`completion/open-toc-jump`). `TAB` opens the TOC; `SPC s m` (`bookmark/add`) saves a
   bookmark at the current page.

### Build a library grid

1. Import books by opening them once: `verso/open-path` indexes them through the
   `:on-doc-open` storage hook into `library_books`/`library_fts`. To merge a Calibre
   catalog, set `:calibre-library-path`; `calibre/load-library` attaches its `metadata.db`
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

1. Configure voices/speed with `:tts-engine`, `:tts-model`, `:tts-narrator-voice`,
   `:tts-voice-pools`, `:tts-default-speed` and `:tts-speed-cycle`. Use `tts/cast-editor`
   (`SPC a c`) to assign per-speaker voice, speed and color.
2. Bake a chapter with `SPC a b` (`tts/bake-chapter`) or the whole book with `SPC a B`
   (`tts/bake-book`). This writes a JSON manifest and spawns `verso-bake`
   (`:tts-baker-cmd`) via `proc/lines/spawn`; the baker emits `progress`, `log`, `done` and
   `error` JSON lines that the daemon imports into `tts_audio`, `tts_cast`,
   `tts_chapters` and `tts_words` in one transaction. Watch progress in `*Logs*`.
3. Play with `SPC a p` (`tts/toggle-play`). Baked audio is played by miniaudio; word
   bboxes are drawn on a `:tts` page layer and a 30 ms timer keeps the highlight,
   auto-scroll and mini player in sync. Use `tts/seek-back` / `tts/seek-forward` (±10 s),
   `tts/speed-up` / `tts/speed-down`, `tts/prev-chapter`, `tts/toggle-bar` and `tts/stop`.
4. Troubleshooting commands: `tts/status`, `tts/inspect`, `tts/voices`, `tts/library`,
   `tts/doctor`, `tts/rebake`, `tts/recast`, `tts/export`, `tts/clear`. For a dry run set
   `:tts-dry-run` true and inspect the manifest without calling the baker.

### Run OCR on a page and an image file

1. Page: with a document buffer focused, run `SPC d o` (`ocr/run-page`, backed by the
   `ocr/page/run` cfun) to OCR the current page. For a crop, use `SPC d r` (`ocr/run-region`
   / `ocr/region/run`), then drag a rectangle — the fill/border colors come from
   `:ocr-fill-color` / `:ocr-border-color` and a drag shorter than `:ocr-min-drag` is
   ignored. `SPC d O` (`ocr/run-document` / `ocr/document/run`) indexes the whole document
   into SQLite FTS5 as a background job.
2. All OCR runs are off-thread Tesseract/Leptonica. Results are copied to the clipboard,
   shown in a popover, or indexed; `:ocr-language` selects the language (Tesseract data is
   supplied by `TESSDATA_PREFIX` under `nix develop`).
3. Image file from disk: `(ocr/file/run "/path/scan.png" "eng")` (the `ocr/file/run` cfun)
   OCRs an arbitrary image file via Leptonica + Tesseract and returns the text with word
   and character counts. The image viewer's `o` binding (`image/ocr`) calls the same path
   on the currently displayed file.
4. Inspect or re-run from the REPL: `(ocr/page/run bid 1 "eng" (fn [txt] (print txt)))`.
   Every cfun takes an optional callback invoked on the main loop with the result.

### Open the image gallery and switch to image mode

1. `M-x image/open` or `(image/open "/path/photos")` scans a directory into a `:grid`
   `*Gallery*` buffer; with no argument it uses `:image-default-dir` or the unified
   switcher. Supported extensions: png, webp, jpg/jpeg, gif, bmp, tif/tiff, avif.
2. The gallery uses `LispReadListView`: `h/j/k/l` moves, `RET` opens, `g`
   (`image/layout-toggle`) switches sectioned grid ↔ sectioned list, `q` closes and frees
   textures (`image/close`).
3. `RET` on an image opens `*Image*`, a `:canvas` buffer, and enters image mode. `n`/`N`
   (`image/next` / `image/prev`) step through the gallery. `+`/`-`/`0` zoom and fit by
   `:image-zoom-step`, clamped to 0.05…8; `h/j/k/l` pan by `:image-pan-step`. `m`
   (`image/magnifier-toggle`) draws the centered lens (it magnifies the pan focus, not the
   mouse position). `o` runs OCR, and `q`/`ESC` returns to the gallery.
4. Textures decode off-thread via `img/texture/load`; Janet keeps an LRU of at most
   `:image-cache-limit` (24) textures, never evicting the on-screen one. A generation
   counter and `zoom-pending` flag stop late loads from overwriting a zoom or a closed
   gallery; `image/close` and the `:on-doc-close` hook release every texture.

### Use the REPL for config experiments

1. `SPC t r` (`repl/toggle`) opens `*REPL*` in the current pane, or `SPC r b`
   (`repl/popup`) splits a pane below it with ratio `:repl-popup-ratio`. Press `i`/`RET` to
   enter insert mode; type an expression and press `RET` to evaluate it.
2. Inspect the environment before changing it:

   ```janet
   (config/list-options)          ; every option with :name/:value/:default/:doc
   (get-opt :theme :dark)         ; current value with fallback
   (commands/list "doc/")         ; interactive commands by prefix
   (describe/functions "buf/")    ; native cfuns by prefix
   (hook/list :on-page-turn)      ; registered handlers
   (repl/pp (state/current))      ; pretty-print buffer/app state
   ```

3. Try a live change: `(set-opt :theme :sepia)` recolors every document and reloads CSS;
   `(set-opt :scroll-step 120)` takes effect on the next `j`/`k`; `(set-opt :smooth-scroll
   false)` changes scrolling immediately. `:on-change` callbacks and the `:on-opt-change`
   hook fire for each `set-opt` outside init loading.
4. History is persistent: `j`/`k` in normal mode step through it, `C-p`/`C-n` and
   `UP`/`DOWN` complete or recall, and it survives restarts via the `repl_history` table.
   `M-:` (`eval/expression`, also `SPC :` / `SPC r e`) is a one-shot overlay evaluator with
   the same completion and shared history.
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
  free-form CSS hooks are the explicit `:epub-custom-css` option and generated custom
  properties, both emitted through validated values.
- **Document sessions and workspace sessions are separate.** Per-document page/zoom is keyed
  by file hash; workspace snapshots store the layout tree plus document paths. Restoring a
  session reopens files that still exist and skips missing ones.
- **Canvas is retained-mode.** `canvas/render/draw` replaces a buffer's draw-op list; areas
  such as the welcome dashboard, analytics, image viewer and TTS word highlight redraw the
  whole surface on resize, theme change or state change.

## 16. Command and option reference by domain

Use `(config/list-options)` and `(commands/list "prefix")` for the authoritative,
always-current lists. The tables below group the most useful names by domain; "command"
means a `defcmd` entry in `commands/registry` (available to `M-x` and key bindings), while
"option" is a `defopt` entry read with `get-opt` / `set-opt`.

### Theme and typography

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:theme` | option | `:dark` | Base16 palette: `:dark`, `:light`, `:sepia` or a `define-theme` name |
| `:base00`…`:base0F` | color key | — | Per-theme Base16 slot overrides via `set-opt` (not declared with `defopt`) |
| `:dark-mode-contrast` | option | `1.0` | GPU recolor contrast scale |
| `:selection-color` | option | `""` | Document selection highlight color |
| `:ui-font-sans` / `:ui-font-mono` | option | `"Inter", …` / `"Helix …"` | `--font-sans` / `--font-mono` |
| `:ui-font-size-text/meta/hint` | option | `13.5` / `12` / `10.5` | `--fs-text`, `--fs-meta`, `--fs-hint` |
| `:ui-icon-size`, `:ui-bar-height`, `:ui-padding-scale` | option | `18`, `28`, `1.0` | Icon size, bar height, spacing scale |
| `:epub-font-family/size/path` | option | `"serif"`, `16`, `""` | EPUB reflow typography |
| `:epub-line-height`, `:epub-margin-x/y`, `:epub-text-align` | option | `1.5`, `2rem`, `1.5rem`, `"left"` | EPUB layout CSS |
| `:epub-ignore-publisher-css`, `:epub-custom-css` | option | `false`, `""` | Suppress publisher CSS / inject custom CSS |
| `theme/select` | command | — | Live theme picker (`SPC t c`) |
| `doc/recolor-dark`, `doc/recolor-sepia` | command | — | Toggle recolor minor modes (`C-r`, `SPC t d/s`) |
| `ui/toggle-zen` | command | — | Zen mode (`F11`, `SPC t z`) |

### Keys, modes and chrome

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:key-hints-delay-ms` | option | `280` | Delay before prefix key hints appear |
| `:hover-delay-ms` | option | `250` | Word-hover lookup delay |
| `:show-headerline`, `:show-modeline` | option | `true`, `true` | Chrome visibility |
| `:headerline-format`, `:modeline-format` | option | `:default` | Chrome templates |
| `:header-progress-mode`, `:header-progress-ticks` | option | `:book`, `true` | Reading progress display |
| `:sidebar-width`, `:overlay-width` | option | `260`, `620` | TOC sidebar and completion popup widths |
| `:zen-fullscreen` | option | `true` | Fullscreen when entering zen mode |
| `:meta-style` | option | `:compact` | Library/list metadata density |
| `help/bindings`, `help/describe-key` | command | — | Key documentation (`SPC h b/k`) |
| `command-prompt`, `eval/expression` | command | — | `M-x`, `M-:` one-shot evaluation |
| `vim/exit-modes` | command | — | Leave active minor modes (`ESC`) |
| `ui/toggle-progress`, `ui/toggle-toc` | command | — | Toggle progress bar / TOC sidebar |

### Documents and reading

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:scroll-step`, `:move-screen-ratio` | option | `96`, `0.5` | Line scroll and wheel/page ratio |
| `:smooth-scroll`, `:wheel-zoom-on-cursor` | option | `true`, `true` | Scroll feel |
| `:zoom-step`, `:zoom-min`, `:zoom-max` | option | `1.15`, `0.25`, `5.0` | Zoom limits/step |
| `:default-fit-mode` | option | `:best-fit` | Initial fit |
| `:search-debounce-ms`, `:search-wrap`, `:search-regex` | option | `200`, `true`, `false` | Search behavior |
| `:search-case-mode` | option | `:smart` | `:smart`, `:insensitive`, `:sensitive` |
| `:search-highlight-all` | option | `true` | Highlight every match |
| `:auto-reload`, `:auto-reload-debounce-ms` | option | `true`, `300` | File-change reload via `fs/watch/set` |
| `:comic-disable-recolor`, `:comic-default-fit-mode` | option | `true`, `:best-fit` | CBZ rendering |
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
| `:startup-view` | option | `:welcome` | `:welcome`, `:library`, `:session`, `:calibre` |
| `:calibre-library-path` | option | `~/docs/books/kindle` | Calibre `metadata.db` directory |
| `:session-auto-restore` | option | `false` | Restore workspace at daemon start |
| `:session-save-debounce-ms` | option | `1500` | Workspace save debounce |
| `library/open`, `library/refresh` | command | — | Open/rebuild `*Library*` |
| `library/toggle-view`, `library/filter`, `library/clear-filter` | command | — | Grid/list toggle and FTS filtering |
| `session/save`, `session/restore` | command | — | Explicit workspace snapshots (`SPC Q`) |
| `completion/open-recents`, `completion/open-unified-switcher` | command | — | `SPC f r`, `SPC ,` |
| `completion/open-bookmarks`, `completion/open-clipboard-ring` | command | — | Bookmark and clipboard pickers |

### REPL

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:repl-popup-ratio` | option | `0.7` | Split ratio for `repl/popup` |
| `:repl-height`, `:repl-welcome-message` | option | `260`, `"REPL …"` | Pane height / banner |
| `repl/toggle`, `repl/popup` | command | — | `SPC t r`, `SPC r b` |
| `eval/expression` | command | — | `M-:`, `SPC :`, `SPC r e` |
| `describe/functions`, `commands/list`, `config/list-options` | command | — | Introspection helpers |

### TTS

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:tts-engine`, `:tts-model`, `:tts-narrator-voice` | option | `:pocket`, `""`, `"alba"` | Baker voice/model selection |
| `:tts-voice-pools`, `:tts-speed-cycle` | option | — , `@[1.0 …]` | Per-speaker pools and speed cycling |
| `:tts-default-speed` | option | `1.0` | Playback speed |
| `:tts-pause-dialogue-ms`, `:tts-pause-paragraph-ms` | option | `180`, `350` | Baked pauses |
| `:tts-baker-cmd`, `:tts-audio-dir`, `:tts-db-path` | option | `"verso-bake"`, `""`, `""` | Baker command and storage overrides |
| `:tts-dry-run`, `:tts-force`, `:tts-fresh-audio` | option | `false` | Baker behavior flags |
| `:tts-attribution-mode`, `:tts-llm-endpoint/-model`, `:tts-decision-endpoint/-model` | option | `:llm`, local endpoint | Speaker attribution via LLM |
| `tts/bake-chapter`, `tts/bake-book` | command | — | `SPC a b/B` |
| `tts/toggle-play`, `tts/stop` | command | — | `SPC a p`, stop playback |
| `tts/seek-back/forward`, `tts/speed-up/down` | command | — | ±10 s, speed steps |
| `tts/cast-editor`, `tts/rebake`, `tts/recast` | command | — | Voice/color editing and rebaking |
| `tts/status`, `tts/inspect`, `tts/voices`, `tts/library`, `tts/doctor`, `tts/export`, `tts/clear` | command | — | Diagnostics and management |

### OCR

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:ocr-language` | option | `"eng"` | Tesseract language |
| `:ocr-min-drag` | option | `6` | Minimum region drag in pixels |
| `:ocr-fill-color`, `:ocr-border-color` | option | `#ffaf0024`, `#ffaf00f2` | Region selection colors |
| `ocr/run-page`, `ocr/run-region`, `ocr/run-document` | command | — | `SPC d o/r/O` |
| `ocr/page/run`, `ocr/region/run`, `ocr/document/run`, `ocr/file/run` | cfun | — | Underlying `ocr/*` primitives |

### Yomitan

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:yomitan-dict-dir` | option | `$XDG_DATA_HOME/verso/yomitan` | Dictionary storage |
| `:yomitan-auto-download`, `:yomitan-default-dicts` | option | `true`, list | Startup downloads (disabled by `VERSO_NO_AUTO_DOWNLOAD`) |
| `:yomitan-auto-script-route` | option | `true` | Route Latin vs CJK lookups |
| `:yomitan-max-results` | option | `8` | Popover result cap |
| `yomitan/import-file`, `yomitan/download-prompt`, `yomitan/download-defaults` | command | — | Dictionary management |
| `yomitan/lookup-at-point`, `yomitan/lookup-prompt` | command | — | `SPC d d`, hover and `g k` fallback |
| `yomitan/dict/import` | cfun | — | Native ZIP dictionary importer |

### Image gallery and viewer

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:image-default-dir` | option | `""` | Directory scanned by bare `image/open` |
| `:image-zoom-step`, `:image-pan-step` | option | `1.25`, `80` | Viewer zoom/pan increments (zoom clamped 0.05…8) |
| `:image-cache-limit` | option | `24` | Texture LRU size |
| `:magnifier-radius`, `:magnifier-zoom` | option | `120`, `2.5` | Document magnifier geometry |
| `:magnifier-border-width/color` | option | `2.0`, `nil` | Document magnifier border |
| `image/open`, `image/viewer-open` | command | — | Scan directory / open one file |
| `image/toggle`, `image/next`, `image/prev`, `image/close` | command | — | Gallery ↔ image mode, stepping, teardown |
| `image/zoom-in/out`, `image/fit`, `image/pan-*` | command | — | `+/-/0`, `h/j/k/l` |
| `image/layout-toggle`, `image/magnifier-toggle`, `image/ocr` | command | — | `g`, `m`, `o` |
| `magnifier/toggle`, `magnifier/zoom-in/out`, `magnifier/radius-up/down` | command | — | Document lens controls (`m`, `+/-`, `[/]`) |

### Discord, portal and network

| Item | Kind | Default | Purpose |
| --- | --- | --- | --- |
| `:discord-rpc-enabled` | option | `false` | Opt-in Rich Presence |
| `:discord-client-id` | option | `""` | Discord application id |
| `:discord-show-title/chapter/page`, `:discord-idle-text` | option | `true`, `"On …"` | Presence fields |
| `:analytics-min/max-dwell-sec`, `:default-pages-per-min` | option | `5`/`120`, `1.0` | Dwell filtering and KPI baseline |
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
| SQLite DB | `VERSO_DB_PATH`, else `$XDG_DATA_HOME/verso/verso.db`, else `~/.local/share/verso/verso.db` (WAL) |
| IPC socket | `--socket`, else `$XDG_RUNTIME_DIR/verso.sock`, else `/tmp/verso-<uid>.sock` |
| Cover cache | `$XDG_CACHE_HOME/verso/covers/<doc-hash>.png` |
| TTS cache | `:tts-audio-dir` or `$XDG_CACHE_HOME/verso/tts/<doc-hash>/` |
| Yomitan dictionaries | `:yomitan-dict-dir`, default `$XDG_DATA_HOME/verso/yomitan` |
| Comix cache/download | `:comix-cache-dir`, `:comix-download-dir` |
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
