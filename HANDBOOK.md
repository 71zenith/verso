# verso — The Author's Handbook

> **Audience:** You want to extend or customize **verso** in **Janet** without modifying native
> engine code. This handbook documents the language idioms, runtime modules, native subsystems,
> configuration surfaces, and test suites that make up the application.
>
> **Scope:** verso 0.6 (`CMakeLists.txt`).
>
> **Maintenance rule:** This document is the canonical technical reference for verso. Whenever
> commands, options, APIs, or architecture change, update the matching section here directly.

---

## Table of contents

1. [What verso is](#1-what-verso-is)
2. [Build, run, and iterate](#2-build-run-and-iterate)
3. [Repository map](#3-repository-map)
4. [Janet bootcamp (for the code you will actually write)](#4-janet-bootcamp-for-the-code-you-will-actually-write)
5. [The runtime: module by module](#5-the-runtime-module-by-module)
6. [The C++ engine interface: core cfuns](#6-the-c-engine-interface-core-cfuns)
7. [The C++ engine interface: extension modules](#7-the-c-engine-interface-extension-modules)
8. [Data shapes cheat sheet](#8-data-shapes-cheat-sheet)
9. [The hook system](#9-the-hook-system)
10. [Commands, modes, keys, and key-hints](#10-commands-modes-keys-and-key-hints)
11. [Options and themes](#11-options-and-themes)
12. [Persistence: SQLite schemas](#12-persistence-sqlite-schemas)
13. [IPC, CLI, and the daemon](#13-ipc-cli-and-the-daemon)
14. [Testing, simulation, and screenshots](#14-testing-simulation-and-screenshots)
15. [Architecture and runtime conventions](#15-architecture-and-runtime-conventions)
16. [Recipes: how to add things](#16-recipes-how-to-add-things)
17. [Orchestration owned by Janet](#17-orchestration-owned-by-janet-native-core-stays-minimal)
18. [Quick reference and gotchas](#18-quick-reference-and-gotchas)

---

## 1. What verso is

verso is a document reader for PDF, EPUB and CBZ files. Two design choices shape the codebase:

1. **Application behavior lives in Janet, not C++.** Under `runtime/`, ~9,000 lines of Janet own
   command dispatch, keymaps, hooks, modes, completion, chrome layout, persistence policies, and
   integrations. The native engine under `src/` owns rendering, windowing, hardware-accelerated
   viewport compositing, background worker pools, IPC, desktop portals, and SQLite drivers.
2. **One long-lived daemon owns the workspace.** Short-lived CLI processes communicate with it
   over a Unix domain socket. `verso --daemon` starts the background process; other `verso ...`
   calls open files or evaluate Janet in that session.

```
 ┌─────────────────────────────────────────────────────────────────────────────┐
 │  CLI / desktop launcher / external tools                                    │
 │  verso [-e expr] [FILES...]        → Unix socket → ipc.cpp                  │
 └───────────────────────────────┬─────────────────────────────────────────────┘
                                 │
 ┌───────────────────────────────▼─────────────────────────────────────────────┐
 │  DAEMON PROCESS (src/)                                                      │
 │                                                                             │
 │  Native Core                                                                │
 │   Windowing & Views: Frame → Pane tree → Document/Canvas/List/Text views    │
 │   Document backends, GPU recoloring, texture cache, thread pool, timers     │
 │   SQLite (WAL), HTTP transfers, ZIP/JSON/XXH3, OCR, desktop portal, Discord │
 │                    │                                                        │
 │                    │  janet_cfuns_prefix("frame", ...), ...                  │
 │                    ▼                                                        │
 │  Janet VM  (third_party/janet, janet_core_env)                              │
 │                    │                                                        │
 │                    ▼                                                        │
 │  runtime/  (policy, keybindings, completion, persistence, plugins)          │
 └─────────────────────────────────────────────────────────────────────────────┘
```

### The three layers you need to think in

| Layer | What it owns | You touch it? |
|---|---|---|
| Native core (`src/`) | pixels, surfaces, worker threads, sockets, storage driver | no |
| Scripting bridge (`bindings.cpp` + `src/ext/`) | flat namespace of builtins (`doc/navigation/goto`, `ui/notification/send`, `db/sql/query`, `discord/*`) | you call these |
| Runtime (`runtime/*.janet`) | commands, hooks, keymaps, pickers, themes, options, plugins | you write these |

### Startup sequence (why order matters)

`src/main.cpp` → `App::run_daemon()` → `on_app_activate()` in `src/ui/app.cpp`:

1. Default application stylesheet is installed from `src/ui/theme_css.hpp` (`kDefaultThemeCss`).
2. SQLite is opened (see [§12](#12-persistence-sqlite-schemas)).
3. `JanetVm::init()` → `janet_init()`, `janet_core_env`, error-stacktrace helper.
4. `register_janet_bindings(env)` installs every core and extension cfun (`src/janet/bindings.cpp`).
5. `vm.load_runtime(<runtime-dir>)` prepends module search paths and evaluates `runtime/init.janet`.
6. IPC socket starts accepting clients.
7. `(hook/run :on-daemon-start)` fires.

`runtime/init.janet` imports every module in dependency order, initializes SQLite schemas, binds
the completion environment, evaluates the user's `~/.config/verso/init.janet`, configures view
options and theme, and schedules startup hooks (session auto-restore, Yomitan
dictionary sync, and Discord Rich Presence when enabled).

---

## 2. Build, run, and iterate

### Nix (the supported path)

```sh
nix develop          # dev shell: all native deps, TESSDATA_PREFIX, VERSO_RUNTIME_DIR=$PWD/runtime
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build -j$(nproc)
ctest --test-dir build --output-on-failure

nix run              # build + run packaged binary from flake.nix
```

`flake.nix` pins `nixpkgs/nixos-unstable`, builds via CMake/Ninja/pkg-config, and wraps the binary
with `TESSDATA_PREFIX` and `VERSO_RUNTIME_DIR` pointing at the installed runtime directory.
`shell.nix` provides an equivalent `nix-shell` environment.

**UI fonts are fetched at build time, not vendored.** `flake.nix` downloads Inter (OFL-1.1) from a
pinned commit of `google/fonts` and Helix Mono (OFL-1.1, HelixDB) from a pinned upstream commit,
installs them where fontconfig scans `$out/share/fonts/verso`, and ships both licenses under
`$out/share/doc/verso/fonts`. Inter is the freely-licensed stand-in for proprietary Google Sans;
Helix Mono is the genuine upstream family. The generated CSS leads with `"Inter", "Google Sans",
"IBM Plex Sans", sans-serif` and `"Helix Mono", "IBM Plex Mono", monospace` respectively. The Nix
package also installs `verso-bake` (the offline TTS baker) alongside `verso`.

Build dependencies resolved via `pkg-config`: `gtk4>=4.16`, `mupdf`, `sqlite3`, `curl-impersonate`
(headers and library supplied by the Nix derivation), `yyjson`, `libzip`, `libxxhash`,
`gdk-pixbuf-2.0`, `graphene-gobject-1.0`, `openssl`, `tesseract`, `lept`, and `libpulse`.

### Where the runtime comes from

`main.cpp::resolve_runtime_dir()` searches, in order:

1. `$VERSO_RUNTIME_DIR` (if it contains `init.janet`)
2. `<exe-dir>/runtime`, `<exe-dir>/../runtime`, `<exe-dir>/../share/verso/runtime`
3. compiled-in `VERSO_SOURCE_RUNTIME_DIR` / `VERSO_INSTALL_RUNTIME_DIR`

During development, the dev shell sets `VERSO_RUNTIME_DIR=$PWD/runtime`, so editing `.janet`
modules only requires restarting the daemon (or `SPC f R` / `config/reload` to reload user configuration).

### CLI

```
Usage: verso [OPTIONS] [FILES...]
  --daemon               Start the IPC server in the background
  --restart              Stop running daemon (if any) and start a fresh one
  --stop, --kill-daemon  Stop the running daemon gracefully
  --status               Check whether daemon is running on --socket
  --init-file <path>     Load alternate init.janet config file
  --debug-init           Enable verbose diagnostics during Janet init
  -l, --load <file>      Load Janet script file on startup
  -e, --eval <expr>      Evaluate Janet S-expression
  --socket <path>        Unix domain socket path
  --no-spawn             Fail instead of spawning daemon when unreachable
  --version              Print version and exit
  -h, --help             Show this help
```

Useful while developing:

```sh
verso -e '(buf/lifecycle/list)'             # list open buffer IDs via IPC
VERSO_TEST_MODE=1 verso -e '(test/frame/screenshot "/tmp/shot.png")'
verso -e '(each bid (buf/lifecycle/list) (print bid " " (buf/state/title bid)))'
verso -e '(hook/list :on-doc-open)'
verso-bake --help                           # offline multi-voice TTS baker (Nix `apps.verso-bake`)
```

Socket: `$XDG_RUNTIME_DIR/verso.sock`, else `/tmp/verso-<uid>.sock` (`src/core/ipc.cpp`).

### First launch

`config/ensure-default-init` writes a fully commented `~/.config/verso/init.janet` template
(`config/default-init-template` in `runtime/config.janet`). The file is watched with `fs/watch/set`;
saving changes triggers `config/reload` automatically.

---

## 3. Repository map

### Root / build / packaging

| File | Purpose |
|---|---|
| `CMakeLists.txt` | Builds `libjanet.a`, `libverso_core.a`, `verso`, `verso-tests`; defines runtime dirs; registers CTest |
| `flake.nix` / `flake.lock` | Nix flake package, app, and dev shell; wraps `TESSDATA_PREFIX` and `VERSO_RUNTIME_DIR` |
| `shell.nix` | Equivalent `nix-shell` environment |
| `packaging/verso.desktop` | Desktop application entry |
| `packaging/verso.service.in` | systemd user unit template (`--daemon`) |
| `.gitignore` | Ignores build artifacts |

### `runtime/` — userland policy and behavior

| File | Responsibility |
|---|---|
| `init.janet` | Entrypoint: module imports, schema init, user config load/watch, IPC handlers, startup hooks |
| `hooks.janet` | Priority-ordered normal & filter hook bus (`hook/add`, `hook/run`, `hook/run-filter`) |
| `commands.janet` | `defcmd` macro, command registry, key hints, late-bound path/browser vars, `commands/list` |
| `config.janet` | `defopt`, Base16 themes, `css-font-stack` normalization, stylesheet builder, EPUB CSS, template |
| `modes.janet` | Composable modes, keymaps, count prefixes, key-hints short labels, describe-key, dispatch |
| `vim.janet` | Navigation, zoom/fit, CARET/VISUAL selection, jump list, link hints, `SPC` leader keytree |
| `completion.janet` | Orderless + SQLite frecency ranking, `command-prompt`, pickers, debounced search, in-app file browser |
| `overlay.janet` | Core key-policy module: `:overlay-key` overlay keymaps and `:on-cancel` frame cancellation (imported by `completion.janet`) |
| `ui.janet` | Top headerline, monochrome modeline, TOC sidebar, chapter progress/ETA, Zen mode |
| `storage.janet` | SQLite persistence, debounced page-turn session save, bookmarks, quickmarks, clipboard ring, auto-reload |
| `session.janet` | Workspace snapshot and restore (frames, panes, open documents) |
| `analytics.janet` | Page dwell tracking, reading ETA estimation, canvas statistics dashboard |
| `plugins/dialogue.janet` | **Plugin**: dialogue quote-span detection and highlighting mode |
| `repl.janet` | Symbol completion, command history, print primitives, `:repl` buffer presentation (`repl/toggle`, `repl/popup`), eval bridge |
| `log.janet` | Unified colorized `*Log*` buffer (`:log-mode`); font size from `:ui-log-font-size` |
| `welcome.janet` | Minimal centered `*Welcome*` canvas dashboard with env username and rotating Base16 accents |
| `library.janet` | `*Library*` grid/list catalog browser, thumbnail cache, Calibre import merge |
| `footnote.janet` | **Core module** (not a plugin): link click/double-click handling, peek popovers (anchored to the word, hidden on buffer switch) |
| `plugins/yomitan.janet` | Auto-download EN+JP dictionaries, startup DB warm-up, zip import, script routing, deinflection lookup popover |
| `plugins/ocr.janet` | Page/region/document OCR command wrappers |
| `plugins/magnifier.janet` | Circular magnifier lens mode (`m` / `SPC t m`), lens zoom/radius adjustments |
| `plugins/calibre.janet` | Pure-Janet Calibre ingestion (`calibre/load-library`) plus series grouping / `#series_index` title formatting consumed by `*Library*` |
| `plugins/discord.janet` | Discord Rich Presence lifecycle, activity formatting, `1.5s` debounce, `30s` reconnect backoff |
| `plugins/tts.janet` | Offline bake-and-play multi-voice TTS read-along (`SPC a`), 30ms word highlights & mini player bar |

### `src/` — native core subsystems

| Directory | Files | Responsibility |
|---|---|---|
| `src/janet/` | `vm.*`, `bindings.*`, `helpers.hpp` | VM lifecycle, core & extension cfuns, Janet↔C++ bindings |
| `src/core/` | `types.hpp`, `database.*`, `jobs.*`, `ipc.*`, `worker_pool.*` | Typed IDs, SQLite WAL engine, job registry, socket IPC, thread pool |
| `src/doc/` | `doc_backend.hpp`, `mupdf_doc.*`, `cbz_doc.*`, `doc_view.*` | Document backends, GPU recoloring, hit-testing, viewport easing, selection |
| `src/ui/` | `app.*`, `frame.*`, `pane.*`, `buffer.*`, `overlay.*`, `popover.*`, `canvas_view.*`, `list_view.*`, `readline_keys.hpp`, `theme_css.hpp` | Frame window tree, mini audio bar, key/mouse dispatch, readline primitives, completion & hover popups, CSS |
| `src/ext/` | `http_impersonate_ext.cpp`, `json_ext.cpp`, `fs_watch_ext.cpp`, `fuzzy_ext.cpp`, `img_ext.cpp`, `zip_ext.cpp`, `zip_write_ext.cpp`, `crypto_ext.cpp`, `hash_ext.cpp`, `portal_ext.cpp`, `ocr_ext.cpp`, `discord_ext.cpp`, `audio_ext.cpp`, `proc_ext.cpp` | Asynchronous/extension builtins, miniaudio engine, line subprocess runner & IPC clients |
| `third_party/` | `janet/`, `miniaudio/` | Vendored Janet 1.43.1 amalgamation & miniaudio 0.11.21 (`FLAC`/`WAV`/`MP3`) |
| `src/main.cpp` | — | CLI parsing, runtime resolution, client/daemon fork handoff |

### `tests/`

`test_core.cpp` (C++/Janet test suite via CTest), `test_ipc_e2e.sh` (end-to-end daemon & keybind tests),
`test_portal_dbus.py` (3-tier isolated portal chooser test), `test_visual_audit.sh` (automated screenshot suite),
and `generate_fixtures.py` (PDF/EPUB/CBZ fixture builder).

---

## 4. Janet bootcamp (for the code you will actually write)

Janet is a small Lisp. If you know any Lisp/Scheme the syntax will feel familiar; if not, the rules
below plus the examples from this repository are enough.

### 4.1 Values and collections

```janet
nil                  # false-like; the only falsey values are nil and false
true  false
42   3.14             # numbers are doubles internally
"hello"              # string (immutable byte sequence)
'hello               # symbol
:hello               # keyword (self-evaluating, used as table keys and enum values)
@"hello"             # buffer (mutable string)
[1 2 3]              # tuple  (immutable array-like)
@[1 2 3]             # array  (mutable)
{:a 1 :b 2}          # struct (immutable table-like)
@{:a 1 :b 2}         # table  (mutable)
(fn [x] (+ x 1))     # function
```

Key distinctions used constantly in this repo:

- `(array? x)` / `(tuple? x)` → use `indexed?` when either is acceptable (cfuns usually accept both).
- `(table? x)` / `(struct? x)` → use `(or (table? x) (struct? x))` for option/row dictionaries,
  because `json/value/decode` returns tables but `frame/layout/serialize` rows may be structs.
- `@[...]` is mutable and can be `put`, `array/push`, `array/clear`; `[...]` cannot.
- `(:key table)` and `(get table :key)` both work; `(put table :key v)` mutates and returns `v`.
- `:_label` is a convention (not core): a nested keymap table's display label.

### 4.2 Definitions and scope

```janet
(def x 1)              # immutable binding, redefining in same scope is an error
(var y 0)              # mutable: (set y 1), (+= y 1), (-= y 1)
(defn f [a &opt b c]   # function; &opt optional args, &rest rest, &key kwargs
  (default b 10)
  (+ a b))
(defn- helper [] ...)  # private-ish: generated name is mangled (not exported by import)
(defmacro m [x] ...)   # macro; body builds code with ~(...) / ,x / ;splice
(def- private 5)       # module-private definition
```

Real examples: `defcmd` (`commands.janet`), `defopt` (`config.janet`), `defmode` (`modes.janet`),
`define-theme` (`config.janet`) are all macros that expand to `(upscope ...)` + a registration call.
`upscope` makes the generated `defn` visible in the *caller's* module.

### 4.3 Control flow

```janet
(if cond then else)
(when cond body...)          # if cond do...
(unless cond body...)        # if not cond do...
(if-let [x expr] then else)  # bind only when truthy
(when-let [x expr] body...)  # common idiom in this codebase
(cond (test1 body1) (test2 body2) true else)
(case value :a 1 :b 2 3)
(each x collection body...)  # iterate; returns nil
(eachp [k v] table body...)
(for i start end body...)    # end exclusive
(while cond body...)
(loop [[k v] :pairs table :when (> v 0)] body)  # generic loop
(try body ([err fiber] handler...))             # catch panics/errors
(defer cleanup body...)                         # run cleanup on exit (incl. early return)
(prompt :tag body...)  +  (return :tag value)    # non-local exit
(break) / (continue)                            # inside loop/each
```

`(prompt :done ...)` + `(return :done x)` is used as an early-exit mechanism in
`completion.janet` and `vim.janet` — treat it as "return from this function".

### 4.4 Threading, short functions, and other sugar

```janet
(-> x (f) (g))            # thread x as FIRST argument: (g (f x))
(->> x (f) (g))           # thread as LAST argument
(|(+ $ 1) 2)              # short anonymous function; $ $0 $1 are args
(;array)                  # splice array into argument list
(string/format "%d/%d" a b)
```

Real examples:

- `(->> tail (string/replace-all "-" " ") (string/trim))` in `modes.janet`
- `(map |($ :item) (array/slice dec 0 lim))` in `completion.janet`
- `(filter |(not (buf/state/internal? $)) (buf/lifecycle/list))` in `vim.janet`
- `(sort names |(< (string $0) (string $1)))` in `config.janet`

### 4.5 Core functions you will see everywhere

| Function | Meaning | Example from the repo |
|---|---|---|
| `get`, `put`, `has-key?`, `keys`, `merge` | table access/mutation | `(merge r @{})` in `library.janet` |
| `length`, `empty?`, `find`, `filter`, `map`, `sort` | sequence work | `(find \|(= $ bid) (buf/lifecycle/list))` |
| `string`, `symbol`, `keyword`, `number`, `string?`, `number?`, `table?`, `struct?`, `array?`, `tuple?`, `function?`, `cfunction?`, `nil?`, `indexed?` | conversions/predicates | `(keyword (get-opt :theme :dark))` |
| `scan-number`, `chr`, `error` | parse, codepoint, raise | `(scan-number key-count-str)` |
| `os/time`, `os/date`, `os/getenv`, `os/stat`, `os/mkdir`, `os/dir` | OS access | `(string/format "%04d-%02d-%02d" ...)` |
| `math/round`, `math/floor`, `math/log`, `min`, `max`, `mod`, `div` | math (`min`/`max` are core, not `math/`) | `(math/round (* 100 prog))` |
| `string/has-prefix?`, `has-suffix?`, `slice`, `split`, `join`, `replace-all`, `find`, `find-all`, `trim`, `triml`, `trimr`, `repeat`, `ascii-lower`, `ascii-upper` | string work | `(string/has-prefix? "file://" fpath)` |
| `array/push`, `array/pop`, `array/insert`, `array/remove`, `array/clear`, `array/concat`, `array/slice`, `array/new-filled` | array work | `(array/insert list 0 mode-kw)` |
| `buffer/push`, `table/getproto`, `table/clear` | buffer/table work | `(buffer/push buf "...")` in `config.janet` |
| `curenv`, `dyn`, `setdyn`, `dofile`, `import` | environment/dynamics/modules | `(setdyn :verso/open-path verso/open-path)` |
| `eprintf`, `spit` | printing / writing | `(eprintf "%s" msg)` in `hooks.janet` |

Janet's core library is available because `janet_core_env()` is the root environment; the app
adds cfuns and the runtime modules on top of it. `module/paths` is extended by `vm.load_runtime`
with `<runtime>/:all:.janet` and `<runtime>/:all:/init.janet`, which is why
`(import hooks :prefix "")` finds `runtime/hooks.janet`.

### 4.6 Modules and dynamic variables

```janet
(import hooks :prefix "")       # import runtime/hooks.janet, bind its exports with NO prefix
(import plugins/yomitan :prefix "")
```

With `:prefix ""`, all exported definitions of the module become global names (that is why you see
`hook/add` rather than `hooks/hook/add`). Without a prefix, the module name is the prefix.

Dynamic variables are a global, dynamically scoped key/value store:

```janet
(setdyn :verso/open-path verso/open-path)     # vim.janet
((or (dyn :verso/open-path) doc/lifecycle/open) path)   # completion.janet, library.janet
```

| Dyn var | Set in | Used by |
|---|---|---|
| `:verso/open-path` | `vim.janet` | completion/library pickers compatibility var (prefer `commands/open-path`) |
| `:verso/file-browser` | `vim.janet` | portal fallback var (prefer `commands/file-browser`) |
| `:verso/search-status-fn` | `completion.janet` | active buffer search match count query for `ui.janet` modeline |
| `:verso/log-fn` | `log.janet` (`log/init`) | `hook/run` error reporting in `hooks.janet` and `plugins/discord.janet` |
| `:err`, `:err-color` | engine VM helper | `debug/stacktrace` formatting |

### 4.7 Error handling rules of thumb

- Core cfuns **panic** on bad arity/type and on C++ exceptions (`jhelp::safe_cfun`). Wrap risky
  calls in `(try ... ([err fib] ...))` when failure is expected — e.g. `(try (os/stat p) ([_ _] nil))`.
- Async callbacks are invoked later on the main event loop thread through `JanetVm::pcall`; errors there
  are *reported* (stderr + REPL/toast) but never thrown into the original caller.
- `hook/run` catches handler errors per handler and logs them, so one bad hook cannot break a command.

### 4.8 Complete inventory of Janet core features used in this repo

Everything in this subsection is **Janet standard library** (from `janet_core_env()`), verified
against all 25 runtime files. Anything app-provided is listed at the end of this subsection so you
can tell the two apart.

#### 4.8.1 Reader syntax

| Syntax | Meaning | Real example | Gotcha |
|---|---|---|---|
| `:keyword` | Self-evaluating keyword; table keys / enum flags | `(get d :year 1970)` — `analytics.janet:37` | Distinct from strings; `(string :foo)` → `"foo"`. `(:key t)` ≡ `(get t :key)`. |
| `@[...]` | **Mutable array** | `(def ops @[[:clear (pal :base00)]])` — `analytics.janet:163` | `[]` is an immutable **tuple**; use `@[]` when you need `put`/`array/push`. |
| `[...]` | Immutable tuple | `(def dlabels ["5-15" ...])` — `analytics.janet:276` | `(tuple? x)` tests it. |
| `@{...}` | **Mutable table** | `(def day-map @{ })` — `analytics.janet:190` | `{}` is an immutable **struct**; prefer `@{}` for state. |
| `{...}` | Immutable struct | `{:name k :desc ""}` — `commands.janet:11` | Returned by many helpers; accepted anywhere read-only is fine. |
| `@""` | **Buffer** (mutable string) | `(def buf @"")` — `config.janet:399` | `buffer/push`, then `(string buf)`. |
| ```` ```...``` ```` | Long string (literal, no escaping) | `config/default-init-template` — `config.janet:661` | Backticks, not quotes. |
| `#` | Line comment | throughout | — |
| `\|(...)` | Short anonymous function | `(find \|(= $ analytics/buf-id) (buf/lifecycle/list))` — `analytics.janet:289` | `$` = arg 0; `$0`, `$1` = explicit positions. |
| `;` | Splice a sequence into a literal/call | `(def combined @[;prefix-hits ;sub-hits])` — `repl.janet:430`; `((entry :fn) ;args)` — `hooks.janet:61` | In macros: `,;` = unquote-splice. |
| `~` / `,` | Quasiquote / unquote | `~(upscope (defn ,name ,args ,;body) ...)` — `commands.janet:18` | Macro-building bread and butter. |
| `->>` | Thread-last | `(->> tail (string/replace-all "-" " ") (string/trim))` — `modes.janet:246` | `->` (thread-first) also appears, e.g. `plugins/calibre.janet:134`. |

**Not used at all** (so don't expect to see them): core `continue`, `false?`, `reduce`, `printf`,
`values`, and `all`, plus `table`/`struct` constructors. (`case`, `loop`, `->`, `pp`, and `slurp`
do appear in the plugin modules; `repl/printf`/`repl/pp` are app-defined helpers, not core.)

#### 4.8.2 Special forms and core macros

| Form | Meaning / example |
|---|---|
| `def` | Immutable binding, may be namespaced: `(def commands/registry @{ })` — `commands.janet:3` |
| `var` / `set` / `+=` / `-=` | Mutable binding and assignment: `(var streak 0)`, `(+= streak 1)` — `analytics.janet:141` |
| `defn` | Named function; `&opt` optional args, `&` rest args: `(defn hook/run [name & args] ...)` — `hooks.janet:58` |
| `defn-` / `def-` | Module-private function/value: `(defn- cur-buf [] ...)`, `(def- hint-alphabet "...")` — `vim.janet:24,715` |
| `defmacro` | Compile-time macro. Only four exist: `defcmd`, `defmode`, `defopt`, `define-theme` |
| `upscope` | Make a macro's generated `defn` visible in the caller's scope — `commands.janet:18` |
| `default` | Set a `var` only if nil: `(default opts {})` — `hooks.janet:9` |
| `fn` | Anonymous function: `(fn [buf-id page] ...)` — `analytics.janet:303` |
| `if` / `when` / `unless` / `cond` | Branching; `cond`'s final `true` acts as else — `analytics.janet:94` |
| `and` / `or` / `not` | Short-circuit; return **values**, not necessarily booleans — `analytics.janet:35,53` |
| `do` / `let` | Sequencing / sequential immutable locals — `analytics.janet:76` |
| `when-let` / `if-let` | Sequential bind + truth test: `(when-let [fid (frame/window/current) pid (frame/focus/pane fid)] ...)` — `library.janet:69` |
| `each` / `eachp` / `for` / `while` | Iteration; `for` end is **exclusive** — `analytics.janet:146` |
| `break` | Exit innermost loop — `plugins/dialogue.janet:54`, `ui.janet:51` |
| `try` | `(try (os/mkdir cur) ([_ _] nil))` — `config.janet:829`; handler is `([err fiber] ...)` |
| `defer` | Cleanup on scope exit (including early `return`) — `session.janet:91`, `modes.janet:413` |
| `prompt` / `return` | Non-local exit with a tag: `(prompt :done ... (return :done nil))` — `completion.janet:383`; other tags `:resolved` (`modes.janet:123`), `:jp` (`plugins/yomitan.janet:354`) |
| `import` | Load module: `(import hooks :prefix "")` |
| `=` `not=` `<` `<=` `>` `>=` `+` `-` `*` `/` `mod` `div` `band` `bor` `blshift` | Comparisons, arithmetic, bitwise. `(def a (div i n))` — `vim.janet:715`; UTF-8 decode uses `bor`/`blshift`/`band` — `plugins/yomitan.janet:322` |

#### 4.8.3 `string/*`

| Function | Meaning | Example |
|---|---|---|
| `string` | Convert any value → string | `(string (math/round ...))` — `analytics.janet:169` |
| `string/format` | printf-style; `%v` formats any value | `(string/format "hook %v (%v)" name id)` — `hooks.janet:63` |
| `string/join` | Join with separator (separator is 2nd arg) | `(string/join meta-parts " · ")` — `library.janet:82` |
| `string/slice` | Substring, **end exclusive**, **byte** offsets | `(string/slice trimmed 2)` — `completion.janet:221` |
| `string/split` | Split → array | `(each p (string/split "/" dir) ...)` — `config.janet:825` |
| `string/repeat` | Repeat N times | `(string/repeat "  " level)` — `completion.janet:484` |
| `string/find` | First index or nil — `0` is truthy! | `(string/find lo-pfx slo)` — `repl.janet:425` |
| `string/find-all` | All indices (array) | `(last (or (string/find-all "/" path) @[]))` — `config.janet:834` |
| `string/replace-all` | Replace all (returns a new string) | `runtime/plugins/yomitan.janet` `pango-escape` |
| `string/trim` / `triml` / `trimr` | Trim whitespace (optionally a char set) | `(string/trimr p "/")` — `completion.janet:561` |
| `string/has-prefix?` / `has-suffix?` | Prefix/suffix tests | `(string/has-suffix? ".pdf" lo)` — `completion.janet:570` |
| `string/ascii-lower` / `ascii-upper` | ASCII-only case conversion | `(string/ascii-lower name)` — `completion.janet:569` |

#### 4.8.4 `array/*` and `table/*`

| Function | Meaning | Example |
|---|---|---|
| `array/push` | Append; mutates and **returns the array** | `(array/push ops [:rect ...])` — `analytics.janet:184` |
| `array/pop` | Remove and return last | `(def dest (array/pop back))` — `vim.janet:83` |
| `array/concat` | Append all from other indexed collections | `(array/concat all-entries dirs priority-files other-files)` — `completion.janet:634` |
| `array/insert` | Insert at index | `(array/insert list 0 mode-kw)` — `modes.janet:46` |
| `array/remove` | Remove range (end exclusive) | `(array/remove log/entries 0 n)` — `log.janet:73` |
| `array/clear` | Empty in place | `(array/clear describe-prefix-keys)` — `modes.janet:97` |
| `array/slice` | Copy sub-range (does not mutate) | `(array/slice dec 0 lim)` — `completion.janet:71` |
| `array/new-filled` | N copies of a value | `(array/new-filled 8 0)` — `analytics.janet:249` |
| `table/getproto` | Walk a table's prototype chain | `(set cur (table/getproto cur))` — `repl.janet:368` |
| `table/clear` | Empty a table | `(table/clear library/calibre-cache)` — `library.janet:158` |
| `get` | Fetch with optional default | `(get d :year 1970)` — `analytics.janet:37` |
| `put` | Set key → value; **returns the value** | `(put s :ts-start now)` — `analytics.janet:122` |
| `has-key?` | Key presence (distinct from nil value) | `(unless (has-key? config/values k) ...)` — `config.janet:29` |
| `keys` | All keys (unspecified order — sort if needed) | `(sort (map keyword (keys theme/registry)) ...)` — `config.janet:379` |
| `merge` | New map, later maps override | `(merge config/default-base16 {...})` — `config.janet:114` |

#### 4.8.5 `math/*` and `os/*`

| Function | Meaning | Example |
|---|---|---|
| `math/round` | Nearest integer | `(math/round (* 100 prog))` — `library.janet:38` |
| `math/floor` | Round down (float) | `(math/floor (/ total-sec 3600))` — `analytics.janet:98` |
| `math/log` | Natural log | `(* 120.0 (math/log (+ 1.0 f)))` — `completion.janet:77` |
| `min` / `max` | Core (not `math/`) variadic clamping | `(min 1.0 (max 0.0 ...))` — `library.janet:37` |
| `os/time` | Unix epoch seconds | `(os/time)` — `analytics.janet:35` |
| `os/date` | Date fields; `:month` is **0-based**; 2nd arg `true` = local time | `(get d :month 0)` +1 — `analytics.janet:38` |
| `os/getenv` | Env var or nil | `(or (let [u (os/getenv "USER")] ... ) ... "reader")` — `welcome.janet:32` |
| `os/stat` | `:mode` (`:file`/`:directory`), `:size`; nil on failure | `(if (= :directory ((or (os/stat raw-dir) {}) :mode)) ...)` — `completion.janet:583` |
| `os/mkdir` | One level only; wrap in `try` | `config.janet:829` loops over path segments |
| `os/dir` | Array of names; wrap in `try` | `(sort (os/dir dir))` — `completion.janet:600` |
| `buffer/push` | Append to `@""` buffer; `(string buf)` to finish | `config/build-epub-css` — `config.janet:403` |

#### 4.8.6 Core sequence functions and predicates

| Function | Meaning | Example |
|---|---|---|
| `length` | Size; **byte length** for strings | `(> (length rows) 0)` — `analytics.janet:79` |
| `find` | First matching element or nil (**not** its index) | `(find \|(= $ bid) (buf/lifecycle/list))` — `analytics.janet:289` |
| `filter` / `map` / `sort` | New arrays; `sort` comparator returns truthy when `a` precedes `b` | `commands.janet:49`, `completion.janet:71` |
| `first` / `last` | nil on empty | `(first (frame/layout/panes fid))` — `session.janet:103` |
| `indexed?` | Array or tuple | `(and (indexed? paths) (> (length paths) 0))` — `vim.janet:422` |
| `scan-number` | Parse number or nil | `(scan-number key-count-str)` — `modes.janet:410` |
| `chr` | Codepoint ↔ char, both directions | `(>= (k 0) (chr "0"))` — `modes.janet:328` |
| `error` | Raise | `(error "Invalid Yomitan archive ...")` — `plugins/yomitan.janet:125` |
| `eprintf` | Formatted stderr write | `(eprintf "%s" msg)` — `hooks.janet:54` |
| `spit` | Write whole file | `(spit path body)` — `config.janet:840` |
| `dofile` | Evaluate a file in current env | `(dofile p)` — `config.janet:848` |
| `curenv` | Current environment (prototype chain) | `(repl/set-env (curenv))` — `init.janet:38` |
| `nil?` `empty?` `true?` `number?` `string?` `table?` `struct?` `array?` `tuple?` `function?` `cfunction?` `keyword?` `symbol?` `indexed?` | Predicates | `(or (table? item) (struct? item))` — `completion.janet:99`; `true?` means exactly `true`; `empty?` covers nil and zero-length collections |

#### 4.8.7 Dynamic variables and imports

| Dyn var | Set at | Read at | Purpose |
|---|---|---|---|
| `:verso/open-path` | `vim.janet:157` | `completion.janet:204/279/285/653/666`, `library.janet:188/244` | Overridable document-opening function |
| `:verso/file-browser` | `vim.janet:158` | `plugins/yomitan.janet:582` | In-app browser fallback when portal unavailable |
| `:verso/log-fn` | `log.janet:223` | `hooks.janet:52` | Hook-error logging callback |
| `:err`, `:err-color` | C++ VM helper | `debug/stacktrace` | Error formatting |

Every import uses `(import <module> :prefix "")`: symbols are bound **unqualified** (that is why
`hook/add`, `get-opt`, `theme/palette`, `defcmd` work everywhere). `defn-`/`def-` names are private
and therefore do not collide across modules in the shared flat namespace. A slash in the module name
maps to a subdirectory (`plugins/yomitan`). `modes/*explicit-count*` looks dynamic but is an
ordinary `var`.

#### 4.8.8 App-defined macros and non-core namespaces

App-defined macros (not core): `defcmd`, `defopt`, `define-theme`, `defmode`.

Non-core namespaces you will call but that are **not** Janet standard library: `sys/`, `doc/`,
`buf/`, `pane/`, `frame/`, `overlay/`, `canvas/`, `text/`, `list/`, `input/`, `ui/`, `json/`,
`orderless/`, `http/`, `fs/`, `crypto/`, `zip/`, `yomitan/`, `portal/`, `ocr/`, `calibre/`,
`img/`, `ipc/`, `db/`, `repl/`, `audio/`, `proc/`, `encoding/`. Test-only `test/*` cfuns are registered only when
`VERSO_TEST_MODE=1`. See [§6](#6-the-c-engine-interface-core-cfuns) and
[§7](#7-the-c-engine-interface-extension-modules).

#### 4.8.9 Beginner gotcha cheat-sheet

1. `@[]`/`@{}`/`@""` mutable; `[]`/`{}` immutable.
2. `(t :key)` = `(get t :key)` **without** a default — prefer the 3-arg `get`.
3. `put` → value; `array/push` → array.
4. `for i 0 n`, `string/slice`, `array/slice`, `array/remove` use **exclusive end**.
5. String `length`/`slice` are **byte**-based (see manual UTF-8 decode in `plugins/yomitan.janet:312`).
6. `os/date :month` is 0-based.
7. `|(...)` uses `$`, `$0`, `$1`; `;` splices; `~`/`,` are macro quote/unquote.
8. `try` handler is `([err fiber] ...)`; `defer` always runs; `prompt`/`return` provide early exit.
9. `and`/`or` return values; use `true?` for a real boolean.
10. `empty?` covers nil and all zero-length collections/strings.
11. `(or (table? x) (struct? x))` is the standard item check — callbacks deliver either.
12. `dyn` needs an `or`/`if-let` fallback.

---

## 5. The runtime: module by module

### `hooks.janet` — the event bus

`hook/add` stores `{:id :fn :buf :priority}` entries in `hook/table`, sorted by ascending priority.
`:buf` scopes a handler to a single buffer (matching uses the first numeric argument passed to
`hook/run`). `hook/run` invokes all matching handlers in priority order, catching errors;
`hook/run-filter` threads a value through them. See [§9](#9-the-hook-system) for the full hook catalog.

### `commands.janet` — the command registry

```janet
(defcmd name "Description" [args...] body...)   # defines a function and registers it
(commands/run "name" args...)
(commands/list)          # → [{:id :title :sub :hint :meta} ...]
(commands/set-key-hint "cmd" "SPC f f")
```

`M-x` uses `commands/list` as the item source; `SPC h b` uses `modes/collect-bindings`.

### `config.janet` — options and themes

```janet
(defopt :name default {:doc "..." :on-change (fn [v] ...)})
(get-opt :name fallback)
(set-opt :name value)       # fires :on-change callback and :on-opt-change hook
```

Options are declared in `config.janet` and mirrored in `config/default-init-template`. Themes are
Base16 palettes registered with `define-theme`; `theme/palette` returns a table of `:base00`…`:base0F`
plus `:recolor`. `css-font-stack` quotes unquoted multi-word font names cleanly, and
`config/build-theme-css` builds the application stylesheet loaded via `ui/css/load`.

### `modes.janet` — dispatch

Keymaps are nested tables. Resolution order for a key path:
**overlay map → buffer modes (newest first) → buffer keymap → global map**.
`dispatch-key` handles numeric counts, prefix accumulation, key-hints timers, describe-key, and
finally invokes a function or registered command name (repeating it `count` times).

### `vim.janet` — commands and behavior

The largest module. Contains:

- continuous document navigation/scroll/zoom/fit commands (`doc/next-page`, `doc/zoom-in`, `doc/fit-width`, …),
  including `J`/`K` next/prev page, `s` = fit-width, `a` = fit-best, `+`/`-` zoom, `0` reset, `m` magnifier toggle;
- pane/frame/buffer commands (`pane/split-*`, `buf/kill`, `file/open-portal`, …) plus late-bound
  `commands/open-path` and `commands/file-browser`; `file/open-browser` is now an internal fallback
  helper used by `file/open-portal`, not a command (`SPC f o` was removed);
- CARET → VISUAL two-stage selection (`v`) anchored at the active search hit or visible viewport content (`doc/state/caret-anchor`) with explicit copy via `copy` (`y` / `C-c`); mouse selection never auto-copies;
- jump list (`C-o`/`C-i`);
- hint-jump mode (`f`, `F`, `;`) with Nyxt-style labels positioned above links;
- smart lookup/peek (`g k`), footnote peek (`SPC s p`), Yomitan lookup (`SPC d d`), and `ESC` exiting modes/magnifier + quietly clearing active search highlights;
- `doc-common-keymap` shared by `:pdf-mode`, `:epub-mode`, `:comic-mode`;
- the `SPC` leader tree (`SPC r b` REPL popup, `SPC t m` magnifier, `SPC t D` Discord RPC toggle, `SPC h l` log buffer) and `commands/set-key-hint` registrations.

### `completion.janet` — pickers and frecency

**Frecency is implemented here.** `completion_history` (SQLite) stores `(scope, item_key, use_count,
last_used)`. `completion/frecency-map` scores `use_count / (1 + age_days)`.
`completion/rank-items` combines orderless match score with `120 * log(1 + frecency)`, so frequently
and recently used items float to the top of M-x, buffers, files, themes, bookmarks, TOC, library.
`completion/record-usage` is called on selection.

Pickers are all `overlay/session/open` with `:items` either an array or a `(fn [query] ...)` and callbacks
`:on-change`, `:on-highlight`, `:on-select`, `:on-close`. Live preview is done in `:on-highlight`
with rollback in `:on-close`. Live search highlights matches without toast spam and updates the
modeline search counter via `(dyn :verso/search-status-fn)`.

### `ui.janet` — chrome

Builds the modeline/headerline as Pango markup segments, computes chapter progress and ETA, manages
the TOC sidebar, and implements Zen mode (saving/restoring `frame/chrome/state`). Automatically hides
topbar and modeline chrome on `*Welcome*` (unless already in Zen mode), keeps mode indicators free of
background boxes, and places the search match counter leftmost on the right modeline section.

### `storage.janet`, `session.janet`, `analytics.janet`

Persistence (one-shot fit on document open and 300 ms debounced page-turn session saves) and dwell
analytics; see [§12](#12-persistence-sqlite-schemas).

### `footnote.janet` — core link/peek module

`footnote.janet` is a **core module**, not a plugin. On single-click on a link it shows a theme-aware
preview popover; double-click follows the link; right-click cancels. Preview textures are freed with
`img/texture/free` before a new one is shown.

### `plugins/dialogue.janet`, `repl.janet`, `log.janet`, `welcome.janet`, `library.janet`

Focused UI and helper modules: the **dialogue plugin's** quote highlighting; REPL command history,
print primitives (`repl/print`, `println`, `printf`, `pp`, `ok`, `info`, `warn`, `err`, `hr`, `table`,
`color`), `describe/functions` and `eval/expression`, `repl/toggle` (in-pane buffer swap) and
`repl/popup` (split-and-switch into a bottom pane); big colorized `*Logs*` buffer with `:log-mode`
vim keys (`j/k/h/l`, `d/u`, `J/K`, `gg/G`, `/`, `n/N`, `y` — no `c` binding; search stays in-buffer);
minimal centered canvas dashboard (username from env with non-repeating rotating Base16 accent
colors); `*Library*` grid (series-grouped, with Calibre metadata merged in).

### `plugins/`

- `yomitan.janet`: startup DB warm-up + auto-download EN+JP dictionaries, import zips into SQLite
  (invalidating lookup caches on completion), Unicode-script routing + deinflection, themed popover
  results. Result popovers are centered for normal lookups and anchored to the word for point lookups;
  they never follow the mouse and are hidden when the buffer changes.
- `ocr.janet`: command wrappers around `ocr/*` cfuns.
- `magnifier.janet`: circular magnifying lens mode (`m` / `SPC t m`, `:magnifier-mode`) wrapping
  `doc/magnifier/set` and `doc/magnifier/opts-set` with configurable lens zoom, radius, and border.
- `calibre.janet`: pure-Janet Calibre ingestion via `ATTACH DATABASE` + `db/sql/query`; helpers
  `calibre/group-by-series` and `calibre/format-book-title` feed the series-grouped `*Library*`
  `:sectioned-grid`, sorting each series by `:series-index` and titling cards `<Book Name> #<N>`
  (or `<Book Name>` when unnumbered). There is no separate `*Calibre*` grid command.
- `discord.janet`: Discord Rich Presence activity tracking (`discord/toggle`, `discord/show-status`),
  1.5 s debounced updates on open/switch/page-turn/opt changes, and 30 s reconnect backoff.
- `comix.janet`: comix.to reader — reproduces the site's signed API token and response stream
  cipher with `crypto/hash/sha256` + `encoding/base64/*`, then downloads a chapter's pages into a CBZ
  using native `curl_multi` batch transfers with per-page retries. Commands: `comix/search`,
  `comix/open-url` (`SPC m s` / `SPC m o`), `comix/download-only` (`SPC m d`, saves to
  `:comix-download-dir` without opening). Standalone: `(comix/download-to "6024431")`.
  Downloads fill the frame progress bar in the theme's orange (`:base09`); a single notification
  is shown when the download starts. Options: `:comix-cache-dir`, `:comix-download-dir`,
  `:comix-search-limit`, `:comix-chapter-limit`, `:comix-parallelism`, `:comix-retries`.

---

## 6. The C++ engine interface: core cfuns

This section is your API reference. Every function below is **already compiled into the daemon**;
there is nothing to link or import. Names follow the strict three-tier form
`<category>/<subsystem>/<action>`: `bindings.cpp` calls
`janet_cfuns_prefix(env, "<category>", <category>_cfuns)` and the registry entries supply the
`"<subsystem>/<action>"` half (for example `frame/window/new`, `doc/navigation/goto`).

### 6.0 How the boundary works (read this once)

- Every cfun body is wrapped in `jhelp::safe_cfun`, so a C++ exception becomes a **Janet panic**
  with the exception message. Use `(try ... ([err fib] ...))` where failure is expected.
- Argument errors are panics too (wrong arity/type). `janet_fixarity` / `janet_arity` enforce counts.
- **IDs** (`FrameId`, `PaneId`, `BufId`, `JobId`, `TimerId`, `WatchId`, `TexId`) are opaque **numbers**
  (non-zero `uint64`). Missing objects are represented by `nil` (`jhelp::make_id(0) → nil`).
- **Options are tables or structs with keyword keys** (`:title`, `:width`, …). Strings in a `:key`
  field also work for many helpers via `to_std_string` (which accepts string/symbol/keyword/buffer).
- **Callbacks are invoked on the main event loop thread**, never on a worker thread, via `JanetVm::pcall`.
  Errors in callbacks are reported to stderr / REPL / toast; they do not propagate to the original
  caller. `MainCallbackStore` roots callback values so GC cannot collect them.
- `sys/job/spawn` is an exception: its *task* also runs on the main thread — a long Janet job blocks
  the UI.
- Colors are hex strings: `#RGB`, `#RRGGBB`, or `#RRGGBBAA` (alpha suffix is used heavily for
  translucent page overlays, e.g. `"#5fafff24"`).

### 6.1 `frame/*` — OS windows

| Call | Returns | Notes |
|---|---|---|
| `(frame/window/new &opt {:title str :width int :height int :buf buf-id})` | `FrameId` | Defaults 1360×860, no initial buffer. Panics `"frame/window/new failed"` on failure. |
| `(frame/window/close frame-id)` | bool | |
| `(frame/window/current)` | `FrameId` or nil | Current focused frame. |
| `(frame/window/focus frame-id)` | bool | Presents window, consumes activation token. |
| `(frame/title/set frame-id title)` | nil | |
| `(frame/layout/panes frame-id)` | array of `PaneId` | |
| `(frame/focus/pane frame-id)` | `PaneId` or nil | |
| `(frame/window/list)` | array of `FrameId` | |
| `(frame/fullscreen/set frame-id &opt bool)` | bool | **No arg = toggle**; explicit arg sets state. |
| `(frame/fullscreen/active? frame-id)` | bool | |
| `(frame/chrome/state frame-id)` | table or nil | `:topbar :modeline :sidebar :fullscreen :audio-bar` (bool) and `:audio-bar-height` (`int`). |
| `(frame/layout/serialize frame-id)` | table or nil | `:frame-id :width :height :focused-pane :tree` — see [§8](#8-data-shapes-cheat-sheet). |
| `(test/frame/screenshot frame-id path)` / `(test/frame/screenshot path)` | bool | **Test-only** (`VERSO_TEST_MODE=1`); saves a PNG of the frame. |

### 6.2 `pane/*` — splits

| Call | Returns | Notes |
|---|---|---|
| `(pane/layout/split pane-id :horizontal\|:vertical &opt buf-id)` | new `PaneId` or nil | Only `:horizontal` is horizontal; everything else is vertical. |
| `(pane/layout/close pane-id)` / `(pane/layout/close-others pane-id)` | bool | |
| `(pane/layout/balance &opt frame-id)` | nil | Even split ratios. |
| `(pane/layout/resize pane-id :left\|:right\|:up\|:down\|:wider\|:narrower\|:taller\|:shorter &opt delta-px)` | bool | Janet-driven resize (`pane/resize-*` commands). |
| `(pane/ratio/set pane-id ratio)` | bool | Direct split ratio. |
| `(pane/focus/dir :left\|:right\|:up\|:down)` | bool | |
| `(pane/swap/dir :left\|:right\|:up\|:down)` | bool | |
| `(pane/layout/undo &opt frame-id)` / `(pane/layout/redo &opt frame-id)` | bool | Layout history. |
| `(pane/buffer/set pane-id buf-id)` | bool | Fires `:on-buf-switch`. |
| `(pane/buffer/get pane-id)` | `BufId` or nil | |
| `(pane/focus/id pane-id)` | bool | |
| `(pane/focus/current)` | `PaneId` or nil | Of current frame. |

### 6.3 `buf/*` — buffers

| Call | Returns | Notes |
|---|---|---|
| `(buf/lifecycle/create :document\|:canvas\|:list\|:grid\|:text\|:repl &opt opts)` | `BufId` | opts: `:title`, `:internal`, `:content` (text only). `:repl` creates the REPL buffer. A title like `*Log*` is auto-internal. Unknown kind panics. |
| `(buf/lifecycle/destroy buf-id)` | bool | `:on-doc-close` fires for documents. |
| `(buf/lifecycle/list)` | array of `BufId` | Creation order. |
| `(buf/focus/current)` | `BufId` or nil | Active pane's buffer. |
| `(buf/state/info buf-id)` | table | `{:id :title :type :internal :path}`. |
| `(buf/state/internal? buf-id)` | bool | Internal buffers are excluded from `SPC b b` and buffer cycling. |
| `(buf/state/type buf-id)` | keyword or nil | `:document :canvas :list :grid :text :repl`. |
| `(buf/state/title buf-id &opt new-title)` | string or nil | With 2 args it sets the title. |
| `(buf/keymap/set buf-id keymap-table)` | nil | Janet-side buffer keymaps (used by `modes.janet`). |
| `(buf/keymap/get buf-id)` | stored value or nil | |

### 6.4 `text/*` — text buffers

`(text/content/set buf-id str)`,
`(text/content/markup-append buf-id pango-markup)` → bool (also scrolls attached views to end);
`(text/content/get buf-id)` → string (raw UTF-8 bytes) or nil.

### 6.5 `doc/*` — documents (the biggest surface)

Most view-affecting calls resolve the active view by: focused pane of current frame if it shows the
buffer, else the first attached pane.

| Call | Returns / behavior |
|---|---|
| `(doc/lifecycle/open path)` | `BufId`; or `{:status :needs-password :buf id}`; **panics** on hard failure. Fires `:on-doc-open`. |
| `(doc/security/unlock buf-id password)` | bool; on success fires unlock notification. |
| `(doc/state/info buf-id)` | table (see [§8](#8-data-shapes-cheat-sheet)) or nil. |
| `(doc/page/size buf-id &opt page)` | `{:w :h}` or nil. |
| `(doc/navigation/goto buf-id page &opt y-offset)` | nil; 1-based page, fires `:on-page-turn` when the reported page changes. |
| `(doc/navigation/scroll buf-id dx dy &opt {:smooth true})` | nil; frame-clock easing with direction-reversal backlog cancellation and kinetic touchpad deceleration when smooth scrolling is enabled. |
| `(doc/zoom/set buf-id factor)` | nil; clamps to `zoom-min..zoom-max`. |
| `(doc/view/opts-set {:zoom-min :zoom-max :wheel-zoom-on-cursor :smooth-scroll})` | always true; global viewport settings. |
| `(doc/view/fit buf-id :fit-width\|:best-fit\|:fit-height\|:fit-content\|:original)` | nil; preserves current mid-page scroll fraction across zoom changes. |
| `(doc/magnifier/set buf-id bool)` | bool; toggles circular magnifying lens across attached document views. |
| `(doc/magnifier/active? buf-id)` | bool; returns active state on focused/first document view. |
| `(doc/magnifier/opts-set {:radius :zoom :border-color :border-width})` | true; updates lens geometry/border and redraws document panes. |
| `(doc/recolor/set buf-id :none\|:dark\|:sepia &opt {:bg hex :fg hex :contrast f})` | nil. |
| `(doc/epub/layout-set buf-id opts &opt callback)` | async; opts `:width :height :font-size :ignore-publisher-css :css`; callback `(ok, err)`. |
| `(doc/region/render buf-id page [x0 y0 x1 y1] scale callback)` | async; callback `(tex-id, {:w :h})` or `(nil, err)`; applies active buffer recolor theme. Free texture with `img/texture/free`. |
| `(doc/cover/extract src out-png &opt target-h callback)` | async; callback `(ok, out-path)`. |
| `(doc/content/toc buf-id)` | array of `{:title :page :children}` (recursive). |
| `(doc/search/run buf-id query &opt opts callback)` | async; callback gets **one** argument: array of hits. opts `:case-mode` (`:smart` default, `:sensitive`, `:insensitive`), `:regex`. Caps at 1500 hits. |
| `(doc/stext/range buf-id page start end)` | `{:text :quads :total}`; character indices. |
| `(doc/stext/hit buf-id page x y)` / `(doc/stext/char buf-id page idx)` | hit table (see [§8](#8-data-shapes-cheat-sheet)) or nil. |
| `(doc/stext/words buf-id page)` | array of `{:idx :page :block :line :text :bboxes}` with merged cross-line hyphens. |
| `(doc/state/caret-anchor buf-id)` | `{:page :char-idx}` for the visible viewport text start, or nil. |
| `(doc/content/links buf-id page)` | array of link tables. |
| `(doc/region/screen-point buf-id page bbox)` | `{:x :y :w :h}` in widget/root-overlay coordinates; bbox is `[x0 y0 x1 y1]` or `{:x0 :y0 :x1 :y1}`. |
| `(doc/page/visible buf-id)` | array of page numbers. |
| `(doc/lifecycle/reload buf-id &opt callback)` | sync (panics on error) or async with callback `(ok, err)`. |

### 6.6 `canvas/*` — immediate-mode canvas buffers

| Call | Returns |
|---|---|
| `(canvas/render/draw buf-id draw-ops)` | nil; parses ops, stores on the buffer, redraws panes |
| `(canvas/input/on-click buf-id callback)` | nil; callback `(x y 1)` (button hardcoded 1) |
| `(canvas/input/on-hover buf-id callback)` | nil; callback `(x y)` |
| `(canvas/view/size buf-id)` | `{:w :h}` (defaults 800×600) |

**Draw-op format** (top level is an array/tuple of ops; each op is a tuple whose first element is a
kind string, coordinates are widget pixels, colors are hex strings):

```janet
[:clear &opt color]
[:rect x y w h &opt color]
[:rounded-rect x y w h &opt ignored color]      # radius is forced to 0
[:border x y w h &opt line-width color]
[:line x1 y1 x2 y2 &opt line-width color]
[:text x y str &opt style]                      # style table: :color :size :font :bold :markup :align
[:image x y w h tex-id]                         # texture from img/texture/load or doc/region/render
```

Example from `runtime/analytics.janet`:

```janet
(def ops @[[:clear (pal :base00)]
           [:rect x card-y card-w card-h (pal :base01)]
           [:border x card-y card-w card-h 1 (pal :base02)]
           [:text (+ x 14) (+ card-y 12) lbl {:color (pal :base04) :size 11 :font mono}]])
(canvas/render/draw target ops)
```

Invalid ops are silently skipped; passing a non-indexed value clears the canvas.

### 6.7 `list/*` — list/grid buffers

| Call | Notes |
|---|---|
| `(list/items/set buf-id items-array)` | Each item table: `:id :section :title :sub :meta :thumb-path :progress`. Original Janet value is retained and passed to callbacks. |
| `(list/layout/set buf-id :list\|:grid\|:sectioned-grid &opt {:cols 4 :thumb-h 200})` | `:list`, flat `:grid`, or header-grouped `:sectioned-grid`. |
| `(list/activation/set buf-id callback)` / `(list/selection/set buf-id callback)` | Callback receives the raw item value. |
| `(list/selection/move buf-id delta)` / `(list/selection/move buf-id dx dy)` | nil. |
| `(list/activation/trigger buf-id)` | nil. |

### 6.8 `overlay/*` — minibuffer / picker panel

`(overlay/session/open opts)` → false if no current frame, else true. Options:

| Key | Meaning |
|---|---|
| `:mode` | `:search`, `:key-hints`, `:password`, `:eval`, else picker |
| `:preset` | `:wide` / `:compact` (affects width) |
| `:width` | px, clamped 460–1280 |
| `:prompt` | title text shown ONLY for `:key-hints`; suppressed on all input overlays |
| `:placeholder` | entry placeholder text shown until typing (defaults to `"Enter Password"` for `:password`; omitted on selection/search pickers) |
| `:query` | initial input text |
| `:count-label` | overrides `[cur / total]` (hidden automatically on password and text-only prompts) |
| `:items` | array **or** `(fn [query] ...)` recomputed on every keystroke |
| `:on-change` | `(query-string)` |
| `:on-highlight` | `(raw-item)` — used for picker-style live preview; group headers skipped |
| `:on-select` | `(item-or-entry-text)` — panel closes first |
| `:on-close` | `()` — runs on Escape / close |

Item format: string/symbol/keyword → title=id=string; table/struct keys `:group-header`, `:group`,
`:title` (or `:name`/`:snippet`), `:sub` (or `:desc`), `:meta` (or `:hint`/`:key`), `:id`.
Only the first 180 items are displayed; group headers are not selectable.

Other calls:

- `(overlay/session/close)` — with `:on-close`; `(overlay/state/open?)` → bool.
- `(overlay/items/set items &opt counter-str)` — resets selection.
- `(overlay/meta/cycle)` — Full → Compact → Hidden.
- `(overlay/meta/style-set :full|:compact|:hidden)` — global.
- `(overlay/width/set px)` — global, clamped 480–1200.
- `(overlay/layer/draw buf-id :layer-name ops)` — page-space overlay; empty ops **removes** the layer. Reserved layer: `:selection`.
- `(overlay/state/get)` → `{:open :mode :query :placeholder :prompt-visible :counter-visible :selected-idx :selected-title :count}` (no frame → only `:open :mode`).
- `(overlay/query/set q)`, `(overlay/selection/move delta)` → state table or false; `(overlay/selection/activate)` → bool.
- Narrow primitives used by `runtime/overlay.janet`: `(overlay/list/scroll dy)`,
  `(overlay/history/prev)`, `(overlay/history/next)`, `(overlay/completion/accept)`,
  `(overlay/completion/refresh)`, `(overlay/input/focus)`.

**Page-layer draw ops** — page number is always element 1:

```janet
[:rect page x y w h &opt color]                         # default color #e6d94f52
[:border page x y w h &opt line-width color]
[:text page x y label &opt color font-size bg border]   # alias :label
```

Real example (`vim.janet`, hint labels):

```janet
[:rect pg (b 0) (b 1) (max 10 (- (b 2) (b 0))) (max 10 (- (b 3) (b 1))) "#5fafff24"]
[:label pg (b 0) (max 0.0 (- (b 1) 2.0)) lbl "#121212" 10.5 bg "#ffffff"]
```

### 6.9 `ui/*` — chrome, notifications, popovers

| Call | Notes |
|---|---|
| `(ui/headerline/set frame-id book-title chapter-name)` | nil |
| `(ui/progress/set frame-id fraction)` | 0.0–1.0 |
| `(ui/progress/ticks-set frame-id fractions)` | array of 0.0–1.0 positions |
| `(ui/progress/ticks-toggle frame-id bool)` | nil |
| `(ui/progress/colors-set frame-id track-fill-tick)` | 3 hex strings |
| `(ui/modeline/set frame-id left center right &opt markup?)` | Pango markup when truthy |
| `(ui/modeline/toggle frame-id &opt show)` | bool; no arg = toggle |
| `(ui/sidebar/set frame-id :toc\|:search\|:none &opt data active-idx)` | data rows `{:title :page :meta :children}`, `active-idx` is **0-based** |
| `(ui/sidebar/width-set frame-id px)` | nil |
| `(ui/topbar/toggle frame-id &opt show)` | bool; no arg = toggle |
| `(ui/notification/send :info\|:warn\|:error msg &opt {:timeout-ms 3000})` | toast |
| `(ui/css/load css-string)` | global application stylesheet provider |
| `(ui/popover/show buf-id [x0 y0 x1 y1] {:page :text :tex-id :max-w :markup :center})` | anchor bbox is **document-space**; `:center true` centers the card for lookups with no word at point |
| `(ui/popover/hide)` | nil; also fires on `:on-buf-switch` so stale cards never linger |
| `(ui/audio-bar/set frame-id opts)` | show/hide & update docked mini player bar (`:visible :playing :pos-ms :duration-ms :speed :speaker :speaker-color :title`) |
| `(ui/audio-bar/on-action frame-id callback)` | callback `(action value)` for `:play-pause`, `:stop`, `:seek-ms`, `:skip-back`, `:skip-fwd`, `:prev-chapter`, `:cycle-speed` |

### 6.10 `input/*` — input mode & clipboard

- `(input/mode &opt :capture|:passthrough)` — with no argument returns `:capture` or `:passthrough`; passing a keyword sets it.
- `(input/clipboard/set text)` — nil.
- `(input/clipboard/get &opt callback)` — async form: callback gets one string (empty on error);
  without callback it spins the main loop briefly and returns the string.

### 6.11 `db/*` and `sys/*` — SQLite, jobs, timers

| Call | Returns / notes |
|---|---|
| `(db/sql/exec sql &opt params)` | `{:changes :last-id}`; panics on SQL error. Params are an array/tuple; `?1`, `?2` placeholders. |
| `(db/sql/query sql &opt params)` | array of rows keyed by **column name as keyword**; BLOB → buffer, NULL → nil. |
| `(sys/job/spawn name task-fn &opt on-progress on-done)` | `JobId`. Task runs on main thread; if it takes args it receives `(progress-fn done-fn)`. Hooks `:on-job-done` / `:on-job-error` fire. |
| `(sys/timer/set ms callback)` | `TimerId`; one-shot, callback takes no args, fires on main thread. |
| `(sys/timer/cancel timer-id)` | bool. |

### 6.12 `ipc/*` and `test/*` (test-only helpers)

- `(ipc/daemon/quit)` → true; `(ipc/activation/token-set token)` → nil.
- `(test/input/key frame-id key-str)` or `(test/input/key key-str)` → bool; injects a key into dispatch.
- `(test/input/click buf-id x y &opt button n-press)` → bool; right button (3) tries cancel-action first.
- `(test/input/pointer buf-id x y)` → bool; updates widget pointer coordinates for hover and circular magnifier center.
- `(test/input/drag-region buf-id x0 y0 x1 y1)` → bool; simulates a selection drag.
- `(test/view/zoom-at buf-id zoom anchor-x anchor-y)` → bool; anchored zoom clamped to view opts.
- `(test/repl/text [frame-id] text)` → bool; opens REPL if needed, sets entry text, refreshes completions.
- `(test/completion/hover [frame-id] idx)` → bool; updates hover documentation popup (`-1` hides).
- `(test/completion/state &opt frame-id)` → `{:visible :doc-visible :count}` or nil.
- `(test/repl/state &opt frame-id)` → `{:history :scroll-y :completion-scroll-y :completion-doc-scroll-y :cmd-history-count}` or nil.
- `(test/repl/eval [frame-id] code)` → bool; evaluates a string in the REPL.
- `(test/overlay/state &opt frame-id)` / `(test/popover/state &opt frame-id)` → overlay/popover inspection tables.

**Key-name grammar for `test/input/key`:** modifiers `C-` (ctrl), `M-` (alt), `S-` (shift); named keys
`SPC ESC RET TAB BS DEL UP DOWN LEFT RIGHT HOME END PGUP PGDN`; single Unicode chars; otherwise a
canonical windowing key symbol name (e.g. `F11`, `ISO_Left_Tab`).

### 6.13 `repl/*` and `completion/*` — REPL buffer & suggestion popup

The REPL is an ordinary `:repl` buffer; these cfuns drive its entry/history and the symbol-completion
popup. All take an optional trailing `frame-id` and default to the current frame.

| Call | Notes |
|---|---|
| `(repl/input/focus &opt frame-id)` | bool; focus the entry (`i` / `RET` in `:repl-mode`). |
| `(repl/input/exit &opt frame-id)` | leave input mode. |
| `(repl/display/clear &opt frame-id)` / `(repl/history/clear &opt frame-id)` | clear output / command history. |
| `(repl/history/move delta &opt frame-id)` / `(repl/history/scroll dy &opt frame-id)` | command history navigation. |
| `(repl/history/text &opt frame-id)` / `(repl/history/set items &opt frame-id)` | read / set command history. |
| `(repl/output/append &opt frame-id str)` / `(repl/output/markup-append &opt frame-id markup-str)` | raw / Pango-markup output. |
| `(repl/display/height-set &opt frame-id px)` | REPL pane height (from `:repl-height`). |
| `(completion/visible? &opt frame-id)` / `(completion/doc-visible? &opt frame-id)` | popup state. |
| `(completion/show &opt frame-id)` / `(completion/hide &opt frame-id)` / `(completion/accept &opt frame-id)` | popup control. |
| `(completion/move delta &opt frame-id)` / `(completion/doc-scroll dy &opt frame-id)` | candidate list / doc popup scrolling. |

---

## 7. The C++ engine interface: extension modules

These are registered by `register_janet_bindings` alongside the core cfuns. They are **not Janet
core** — `json` and `orderless` in particular are app-provided.

### 7.1 `http/request/send`

```janet
(http/request/send {:url "https://..." :method :get
               :headers {"Accept" "application/json"}
               :on-done (fn [resp] ...)
               :on-error (fn [err] ...)})
```

- Returns a `JobId` immediately; curl runs on the worker pool, callbacks fire on the main thread.
- Options: `:url` (required), `:method` (default `GET`), `:body`, `:output-path` (atomic `.part`
  download + rename; implies 300 s timeout), `:timeout-ms` (finite, clamped to 100…604800000 ms;
  default 30 s / 300 s for downloads), `:headers` (table), `:on-chunk(str)` (fires per chunk for
  both in-memory bodies and downloads; suppressed on 3xx redirects), `:on-done(resp)`,
  `:on-error(err-str)`.
- `:profile` (default `"chrome"`) selects the curl-impersonate browser fingerprint.
- By default **only the fingerprint** is applied: no browser default headers are injected, so no
  `Accept` (or browser `User-Agent`/`Accept-Encoding`) is sent unless the caller supplies one —
  this keeps the "no Accept by default" contract and avoids duplicate-header 403s. Set
  `:default-headers true` to opt into the impersonated browser's full default header set (caller
  `:headers` still win). Compressed responses are decoded transparently, so `:on-done` always sees
  plain bytes.
- Downloads write to a private `0600` temp file created with `O_EXCL|O_NOFOLLOW`, then atomically
  rename it into place on success; partial files are removed on failure.
- `resp` table: `:status` (HTTP code), `:headers` (lowercased name → value), `:body`, and for
  downloads `:path` and `:bytes`.
- Only downloads (`:output-path`) treat non-2xx as an error; plain requests report the status.
- `(http/request-batch requests &opt opts)` → `JobId`; bounded-parallel `curl_multi` transfers with
  independent per-request retries. `requests` is an array of `{:url :output-path? :method? :body?
  :headers? :timeout-ms?}`; `opts` is `{:parallel N :retries N :retry-delay-ms N :profile str
  :on-done (fn [results]) :on-error (fn [err])}`. Results align with requests:
  `{:status :headers :body|:path|:bytes}` or `{:error str}`.

### 7.2 `json/*`

- `(json/value/decode str)` → Janet value. JSON objects become **tables with keyword keys**; arrays become
  arrays; `null` → nil. Parse errors panic.
- `(json/value/encode val &opt pretty)` → JSON string. Keywords/symbols become plain string keys; nesting
  deeper than 128 panics.

### 7.3 `fs/*`

- `(fs/watch/set path callback)` → `WatchId`; callback `(path-string, event-keyword)` on the main loop.
  Events: `:changed`, `:created`, `:deleted`, `:renamed`.
- `(fs/watch/cancel watch-id)` → bool.

Used by `storage.janet` (auto-reload) and `init.janet` (user config hot-reload).

### 7.4 `fuzzy/*` and `orderless/*`

- `(fuzzy/filter/apply query items &opt {:key :title :limit 200})` → array of
  `{:item :score :indices}`. Case-insensitive unless the query contains uppercase; rewards start,
  separators, camelCase, adjacency; greedy subsequence.
- `(orderless/filter/apply query items &opt {:key :title :limit 250 :regex false})` → array of
  `{:item :score}`. Space-separated tokens may appear in any order; `!token` negates; `~pattern`
  (or `:regex true`) enables ECMAScript regex (invalid patterns simply never match). Searches
  `:title :name :sub :desc :author :series :tags :group :meta`.
- Both accept arrays/tuples of strings or tables; candidate text comes from `:key` (if given), then
  `:title`, `:name`, `:text`. `fuzzy/filter/apply` has `:indices`; `orderless/filter/apply` does not.

`completion.janet` uses `orderless/filter/apply` and then adds frecency to `:score`.

### 7.5 `img/*`

- `(img/texture/load path &opt {:width :height} callback)` → `JobId`; callback `(tex-id, {:w :h})`
  or `(nil, err)`. Decode happens on workers; texture creation on the main thread.
- `(img/texture/free tex-id)` → bool. Always free textures obtained here or from `doc/region/render`.

`footnote.janet` frees its preview texture with `img/texture/free` before showing a new one.

### 7.6 `zip/*` and `yomitan/*`

- `(zip/archive/list path &opt callback)` → array of `{:name :size :compressed-size :index}` synchronously,
  or `true` + callback `(entries, nil)` / `(nil, err)` asynchronously.
- `(zip/entry/read path name &opt callback)` → string synchronously, or `true` + callback
  `(data, nil)` / `(nil, err)`.
- `(zip/archive/create path entries &opt callback)` → sync without a callback, async with one;
  each entry is `{:name :path|:data}` (exactly one source; names are checked for path traversal).
- `(yomitan/dict/import zip-path &opt callback)` → `JobId`; callback
  `({:title :terms :meta}, nil)` or `(nil, err)`. Imports `term_bank_*` and `term_meta_bank_*`
  into SQLite; re-import by title is idempotent (old rows deleted).

### 7.7 `crypto/*`

`(crypto/hash/xxhash bytes)` → 16-hex-char XXH3; `(crypto/hash/sha256 bytes &opt state length-bias)`
→ 64-hex-char SHA-256 (with an optional 32-byte custom initial state and message-length bias, used
by the comix scraper); `(crypto/hash/sha256-file path)` streams a file. `encoding/base64/encode`
and `/decode` (standard/url/hex alphabets) are also extension cfuns.

`storage.janet` uses `crypto/hash/xxhash` of the document path as the document hash key.

### 7.8 `portal/*` — native file dialogs and URI opening

- `(portal/file/open &opt opts callback)` → true. Callback receives **one argument**:
  - an array of local path strings on success (nil if empty/cancelled), **or**
  - the keyword `:fallback` when no native chooser is available.
  - opts: `:title`, `:dir`, `:multiple`, `:filters` (`[{:name :globs}]`).
  - Tries the desktop portal, then implementation backends, then falls back.
- `(portal/uri/open uri &opt callback)` → bool; callback `(ok?, err-or-nil)`. Falls back to
  `xdg-open` when no session bus.
- `(portal/file/spec &opt opts sender)` → `{:token :request-path :title :multiple :filters}`
  (testing helper; note `:dir` is not returned).
- `(portal/backend/discover)` → array of bus names.

**The `:fallback` sentinel is important.** `vim.janet::file/open-portal` and
`yomitan.janet::yomitan/import-file` handle it by calling `(or commands/file-browser (dyn :verso/file-browser))`.

### 7.9 `ocr/*`

- `(ocr/page/run buf-id page &opt lang callback)` → `JobId`; callback gets one table
  `{:page :text :words}` or `{:error}`; words are `[{:text :bbox}...]` in document coordinates.
- `(ocr/region/run buf-id page [x0 y0 x1 y1] &opt lang callback)` → true; same result table.
- `(ocr/image/run path &opt lang callback)` → true; bboxes in pixel coordinates.
- `(ocr/document/run buf-id &opt lang callback)` → `JobId`; writes pages into the `ocr_pages_fts`
  FTS5 table and calls back with the **number** of pages OCR'd. Repeated runs append (no delete).

### 7.10 `calibre/load-library` (Janet)

`(calibre/load-library dir callback)` → true (expands leading `~/` and resolves segments
case-insensitively on disk so `"~/docs/books/kindle"` matches `Kindle`); callback
`(books-array, err-or-nil)`. Each book:
`{:id :calibre-id :title :author :series :series-index :format :tags :path :thumb-path}`.
`library.janet` merges these into the local SQLite library. `plugins/calibre.janet` supplies the
pure-Janet grouping/formatting helpers (`calibre/group-by-series`, `calibre/format-book-title`) used
by the series-grouped `*Library*` `:sectioned-grid`: series sorted by `:series-index` and cards titled
`<title> #<series_index>` (or `<title>` when standalone). There is no separate `*Calibre*` buffer or
`SPC f c` binding; Calibre books are merged into `*Library*` via `library/refresh`.

### 7.11 `discord/*` — Discord Rich Presence IPC

Native Unix domain socket client (`src/ext/discord_ext.cpp`) communicating over Discord's binary
RPC framing protocol on `$XDG_RUNTIME_DIR/discord-ipc-0..9` (and Flatpak/Snap variants):

| Call | Returns / behavior |
|---|---|
| `(discord/session/connect client-id &opt sock-path callback)` | async (`true`); performs handshake opcode 0 with `client_id`; callback `(ok?, err)` |
| `(discord/activity/set opts &opt callback)` | async (`true`); opts `:details :state :start-ts :large-image :large-text :small-image :small-text`; callback `(ok?, err)` |
| `(discord/activity/clear &opt callback)` | async (`true`); clears active presence payload; callback `(ok?, err)` |
| `(discord/session/disconnect)` | `true`; closes IPC socket cleanly |
| `(discord/session/status)` | `{:connected bool :client-id str :socket str :last-error str}` |

`runtime/plugins/discord.janet` layers `discord/toggle` (`SPC t D`), `discord/show-status`,
activity payload builder `discord/build-activity` (honoring `:discord-show-title`,
`:discord-show-chapter`, `:discord-show-page`, `:discord-idle-text`), `1.5s` debounced sync on
buffer/page/option events, and `30s` reconnect backoff on socket failure.

### 7.12 `audio/*` — Sample-accurate offline audio engine

Backed by vendored `miniaudio` (`src/ext/audio_ext.cpp`, `third_party/miniaudio/`), supporting native `.flac`, `.wav`, and `.mp3` decoding plus PipeWire/PulseAudio/ALSA playback (with automatic `ma_backend_null` fallback or forced via `VERSO_AUDIO_NULL=1`):

| Call | Returns / behavior |
|---|---|
| `(audio/playback/load path &opt {:on-end fn})` | bool; streams audio file, fires `:on-end` on GTK main thread |
| `(audio/playback/play)` / `(audio/playback/pause)` / `(audio/playback/stop)` | bool |
| `(audio/seek ms)` | bool; frame-accurate seek clamped `0..duration` |
| `(audio/playback/position)` / `(audio/playback/duration)` | integer milliseconds |
| `(audio/speed/set factor)` | bool; clamps `0.5`–`3.0` |
| `(audio/playback/state)` | `{:status :playing\|:paused\|:stopped :pos-ms N :duration-ms N :speed F :path str}` |

### 7.13 `proc/*` — Async line-streaming subprocess runner

Runs external CLI processes on `WorkerPool` (`src/ext/proc_ext.cpp`) so `sys/job/spawn`-style main-thread blocking never freezes the UI:

| Call | Returns / behavior |
|---|---|
| `(proc/lines/spawn argv &opt {:on-line fn :on-done fn :cwd str})` | returns `proc-id`; streams stdout lines (`(on-line line)`) via `g_idle_add`, invokes `(on-done exit-code stderr)` on completion |
| `(proc/process/kill proc-id)` | bool; sends `SIGTERM` cleanly |

---

## 8. Data shapes cheat sheet

### `doc/state/info`

```janet
{:kind :pdf|:epub|:comic
 :needs-password bool
 :pages number :page number :page-label string
 :zoom number :y-offset number
 :viewport-w number :viewport-h number
 :title string :path string
 :reflowable bool
 :recolor :none|:dark|:sepia}
```

### TOC node

```janet
{:title string :page number :children @[node ...]}
```

### Search hit

```janet
{:page number :bbox [x0 y0 x1 y1] :snippet string}
```

### Link

```janet
{:bbox [x0 y0 x1 y1] :target uri-string :external bool
 ;; present only for internal destinations:
 :page number :dest-x number :dest-y number}
```

### Structured-text hit (`doc/stext/hit`, `doc/stext/char`)

```janet
{:char-idx number :word string
 :word-bbox [x0 y0 x1 y1] :char-bbox [x0 y0 x1 y1]
 :word-start number :word-end number
 :line-start number :line-end number}
```

### Structured-text range (`doc/stext/range`)

```janet
{:text string :quads @[[x0 y0 x1 y1] ...] :total number}
```

### `frame/layout/serialize`

```janet
{:frame-id id :width int :height int :focused-pane id
 :tree {:leaf true|:false
        :pane-id id :buf-type :document|:canvas|:list|:grid|:text|:repl :title string
        ;; document leaves additionally:
        :path string :page number :zoom number :y-offset number
        :recolor "none"|"dark"|"sepia"
        ;; split nodes additionally:
        :orient "horizontal"|"vertical" :pos number :first node :second node}}
```

### Other shapes

| Source | Shape |
|---|---|
| `overlay/state/get` | `{:open :mode :query :placeholder :prompt-visible :counter-visible :selected-idx :selected-title :count}` |
| `ui/sidebar/set` row | `{:title :page :meta :children [...]}` (or `:snippet` instead of `:title`; flattened recursively) |
| `db/sql/query` row | keyword column names; nil/number/string/buffer values |
| Picker item | `{:id :title :sub :hint :meta :group-header ...}` plus any custom keys you want back in `:on-select` |
| `frame/chrome/state` | `{:topbar :modeline :sidebar :fullscreen :audio-bar :audio-bar-height}` |

**Idiom:** keep custom data on picker items (`:path`, `:page`, `:hit`, `:dir?`) and read it back in
`:on-select` — the raw item object is passed through unchanged.

---

## 9. The hook system

`hooks.janet` implements a small priority-ordered event bus.

```janet
(hook/add :on-page-turn :my-id (fn [buf-id page] ...) {:buf buf-id :priority 70})
(hook/remove :on-page-turn :my-id)
(hook/run :on-page-turn buf-id page)          ; normal hook
(hook/run-filter :filter-modeline segs fid)   ; filter hook: value threaded through handlers
```

Handlers run in **ascending priority**; errors are caught per handler and logged through
`(dyn :verso/log-fn)`. `:buf` scopes a handler to one buffer (matched against the first numeric
argument). `hook/add` with an existing `(:name, :id, :buf)` triple replaces that handler.

### Hook catalog

| Hook | Arguments | Fired from | Notable listeners |
|---|---|---|---|
| `:on-daemon-start` | — | `app.cpp` after runtime load | `init.janet`: session auto-restore (25), Yomitan auto-download (80), Discord RPC |
| `:on-daemon-quit` | — | App shutdown | `session.janet` (10), `discord.janet` clear/disconnect |
| `:on-doc-open` | `buf-id path` | `app.cpp` | vim (major mode, 15), storage (20, one-shot fit), ui (90), analytics, dialogue (65), discord, session (95) |
| `:on-doc-close` | `buf-id path` | `app.cpp` | storage (80), analytics (70), discord, session (95) |
| `:on-buf-switch` | `buf-id` | `app.cpp` | ui (90), analytics (70), welcome (40), discord, session (95) |
| `:on-page-turn` | `buf-id page` | `doc_view.cpp` when reported page changes | analytics (70), storage (80, 300ms debounce), ui (90), dialogue (65), discord, session (95) |
| `:on-selection` | `buf-id text page {:start :end}` | `doc_view.cpp` on mouse/text selection | vim (30) stores selection (never auto-copies) |
| `:on-selection-clear` | `buf-id` | `doc_view.cpp`, `vim/exit-modes` | vim (30) |
| `:on-word-hover` | `buf-id word bbox` | `doc_view.cpp` hover timer | yomitan (75), footnote (80) track last hover |
| `:on-link-click` | `buf-id link` | `doc_view.cpp` single click | footnote (40) → preview popover |
| `:on-link-activate` | `buf-id link` | `doc_view.cpp` double click | footnote (40) → jump / external URI |
| `:on-jump-record` | `buf-id &opt page` | footnote before following link | vim → jump list |
| `:on-canvas-resize` | `buf-id w h` | `canvas_view.cpp` | welcome (40), analytics (70) redraw |
| `:on-mode-change` | `buf-id mode on?` | `modes.janet` | ui (90) refresh chrome |
| `:on-opt-change` | `key value` | `config/set-opt` | ui (70), welcome (60), dialogue (65) |
| `:on-theme-change` | `theme-kw` | `theme/load` | ui (90), welcome (60), analytics (70) |
| `:on-header-refresh` | — | config handlers, `config/reload`, search updates | ui (90) → `ui/refresh-chrome` |
| `:on-discord-opt-change` | `key value` | `config.janet` (`:discord-*`) | `discord.janet` (150ms debounced sync) |
| `:on-job-done` / `:on-job-error` | `job-id result` / `job-id err` | `sys/job/spawn` | generic job tracking |
| `:on-frame-new` | `frame-id` | `app.cpp` after frame creation | repl (40, command history + greeting), tts (40, audio bar bind) |
| `:on-zen-toggle` | `frame-id on?` | `ui.janet` Zen mode | tts (mini player bar visibility) |
| `:overlay-key` | `handled frame-id mode key` | `frame.cpp` overlay key dispatch (`hook/run-filter`) | `overlay.janet`: per-mode overlay keymaps |
| `:repl-key` | `handled frame-id key` | `frame.cpp` REPL entry key dispatch (`hook/run-filter`) | `repl.janet`: insert-keymap; unconsumed keys go to C++ readline byte editing |
| `:on-cancel` | `handled frame-id key capture? popover? overlay?` | `frame.cpp` for every non-overlay key | `overlay.janet`: dismiss popover/overlay/completion suggestions, else defer to `dispatch-key` |
| `:filter-modeline` | `segments frame-id` | `ui/refresh-chrome` | tts modeline segment, user filter hooks |

### Mouse behavior you can rely on (implemented in native view layer)

- **Single click on link** → `:on-link-click` → theme-aware footnote preview popover ("dbl-click to jump").
- **Double click on link** → `:on-link-activate` → jump to internal target or `portal/uri/open`.
- **Right click** → `Frame::handle_cancel_action()`: hides popover, closes overlay (or sends `ESC`
  to key-hints), hides completion suggestions/REPL, then falls back to `dispatch-key ESC` (exits caret/visual/hint modes and clears search).
- **Middle/back/forward buttons (8/9)** → `jump/back` / `jump/forward`.
- **Double click on text** → word selection + `:on-selection`.

### Hook design note

`:on-header-refresh` synchronizes both headerline and modeline chrome whenever theme, chrome
visibility, or search state updates in `ui/refresh-chrome`.

---

## 10. Commands, modes, keys, and key-hints

### `defcmd` — defining a command

```janet
(defcmd doc/zoom-in "Zoom in by configured :zoom-step" []
  (when-let [bid (cur-buf) info (doc/state/info bid)]
    (def zf (max 1.01 (or (get-opt :zoom-step) 1.15)))
    (doc/zoom/set bid (* (info :zoom) zf))
    (ui/refresh-chrome)))
```

`defcmd` (in `commands.janet`) expands to a `defn` in the caller's scope plus
`(commands/register "name" "desc" function)`. That registration is what makes it appear in `M-x`
and in `help/bindings`. **Every command you want discoverable must be a `defcmd`.** Plain `defn`s
(e.g. `theme/load`, `file/open-browser`, `log/search-*`) remain callable from keymaps and tests but
are intentionally absent from the command registry / `M-x`.

Command names follow `<domain>/<verb>` (for example `doc/recolor-dark`, `tts/toggle-play`,
`pane/layout/undo`, `session/save`). The v0.4 command-surface trim leaves **~136 registered
commands**; helpers such as `theme/load`, `file/open-browser`, and `log/search-*` are deliberately
not commands.

### Modes

```janet
(defmode :my-mode
  {:keymap @{"g" @{"g" "my/go-top" :_label "+goto"}
             "x" (fn [count key-str] ...)}
   :on-enable (fn [bid] ...)
   :on-disable (fn [bid] ...)
   :modeline "MY"})
```

Modes are enabled per buffer with `(mode/enable buf-id :my-mode)`, disabled with `mode/disable`,
toggled with `mode/toggle`, queried with `mode/active?`. A mode's keymap is consulted **before** the
buffer keymap and global map; newer modes are prepended, so they take precedence. `mode/enable`
runs `:on-enable` and fires `:on-mode-change`.

There are two kinds:

- **Major modes** attached on document open by `:on-doc-open :attach-major-mode`: `:pdf-mode`,
  `:epub-mode`, `:comic-mode`. They share `doc-common-keymap`.
- **Minor/state modes**: `:dark-mode`, `:sepia-mode`, `:caret-mode`, `:visual-mode`, `:hint-mode`,
  `:magnifier-mode`, `:dialogue-highlight-mode`, `:library-mode`, `:log-mode`, `:repl-mode`.

### Key dispatch

`dispatch-key` (in `modes.janet`) is called by C++ for every captured key. Its logic:

1. If describe-key is active, describe the sequence and return.
2. `ESC` / `C-g` cancels a pending prefix or numeric count.
3. Digits accumulate a count (a leading `0` alone is not a count).
4. Resolve the path in precedence order: overlay → buffer modes → buffer keymap → global.
5. If the result is a table → store as pending prefix and start a key-hints timer
   (`modes/key-hints-delay-ms`, default 280 ms).
6. If the result is a function → call it with `(count key-str)`.
7. If it is a string/symbol/keyword → look up `commands/registry` and run it `count` times (max 100).
   `modes/*explicit-count*` is set to the typed count (`nil` when none) for count-sensitive commands,
   and cleared with `defer`.

Binding helpers:

```janet
(bind-global "M-x" "command-prompt")
(bind-global "C-w" @{"v" "pane/split-vertical" ... :_label "+window"})
(bind-overlay "M-A" (fn [_ _] (overlay/meta/cycle)))
```

`bind-global` also records a key hint via `commands/set-key-hint` for string/symbol/keyword actions.

### The `SPC` leader tree

Defined as `leader-map` in `vim.janet` and installed with
`(put modes/global-map "SPC" leader-map)`.

| Prefix | Leaves |
|---|---|
| `SPC SPC` | `command-prompt` (command palette) |
| `SPC ,` / `SPC <` | unified switcher / all buffers |
| `SPC /` | live search (`completion/open-search`; `n`/`N` run `completion/search-next`/`completion/search-prev`) |
| `SPC f` | `f` portal open, `l` library, `r` recents, `R` reload config, `e` reload doc |
| `SPC b` | `b` buffers, `a` all buffers, `k` kill, `n`/`p` next/prev, `w` welcome |
| `SPC w` | `h/j/k/l` focus, `H/J/K/L` swap, `v/s` split, `c/q` close, `o` only, `=/-/u/U` balance/undo/redo, `n` new frame |
| `SPC t` | `t` TOC, `j` TOC jump, `d` dark, `s` sepia, `c` theme select, `m` magnifier, `P` progress, `q` dialogue, `D` Discord RPC, `z` zen, `r` REPL toggle |
| `SPC s` | `s` search, `b` bookmarks, `m` add mark, `y` clipboard ring, `p` footnote/link peek at point, `c` clear search |
| `SPC d` | `d` Yomitan lookup, `i` import, `D` download URL, `u` download EN+JP defaults, `o`/`r`/`O` OCR page/region/document |
| `SPC m` | `s` comix.to search, `o` open comix.to URL/chapter id |
| `SPC r` | `b` REPL popup (`repl/popup`), `e` eval expression |
| `SPC h` | `l` log (`+`/`=`/`-`/`_`/`0`/`c` in `:log-mode`), `a` analytics, `k` describe-key, `b` bindings |
| `SPC a` | `p` play/pause, `s` stop, `b` bake chap, `B` bake book, `r` rebake, `R` recast, `i` inspect, `e` export, `c` cast, `V` voices, `j` chapters, `S` status, `L` library, `d` doctor, `x` clear, `h`/`l` `-10s`/`+10s`, `+`/`-` faster/slower, `v` toggle bar |
| `SPC Q` | `s` save session, `r` restore session |

`completion/open-unified-switcher` is kept alongside the separate `completion/open-buffers`
(`SPC b b`), `completion/open-recents` (`SPC f r`), and `completion/open-bookmarks` (`SPC s b`).

`C-w` is a parallel window-prefix map. `C-c` copies the active selection, `F11` toggles zen,
`C-h/j/k/l` focus panes. `SPC f o`, `SPC f c`, `SPC t T`, `SPC r s` and `SPC r m` were removed with
the command-surface trim.

### Document keymap highlights (`doc-common-keymap`)

`j/k/h/l` scroll, `d/u` and `C-d/C-u` half-screen, `C-f/C-b` next/prev page, arrows and `PGDN/PGUP`,
`HOME/END` first/last page, `TAB` TOC, `J` next page, `K` previous page, `]`/`[` chapters,
`C-o/C-i` jump list, `g g` top, `g k` smart lookup/peek, `G` goto page (with count), `+`/`=` in,
`-`/`_` out, `0` reset, `s`/`W` fit width, `a` fit best, `H` fit height, `c` fit content,
`z r` zoom reset, `m` circular magnifier toggle, `r` reload, `C-r` dark, `v` caret/visual (starts on active
search hit or visible viewport text via `doc/state/caret-anchor`), `y` copy, `/` search, `n`/`N`
next/prev match (`completion/search-next` / `completion/search-prev`), `f`/`F`/`;` hints, `ESC` exit
modes/magnifier & quietly clear search highlights.

### Minimal modeline, pickers, and REPL completion

The modeline is monochrome-first with concise foreground state accents:

- **dashboard hiding:** when `*Welcome*` is displayed, both the topbar and modeline are hidden
  automatically unless Zen mode is managing chrome explicitly.
- **zero mode background pills:** `NORMAL` (`base05`), `CARET` (`base08`), `VISUAL` (`base09`),
  and `HINT` (`base0E`) render via bold colored text only—no colored background pills.
- **left:** `<major>` · `<mode>` · minor badges (`DARK`, `SEPIA`, `MAG`, `ZEN`, `DLG`).
- **right (left-to-right):** `[current/total search match]` (leftmost module of the right side when
  active, cleared quietly by `ESC`/`C-g`, with zero search toast notifications) · ETA · zoom% ·
  `page/total` (far right).
- **special buffers:** `REPL`, `LOGS`, and `LIBRARY` keep both bars but replace the document
  modules. The left badge names the buffer (`REPL`/`LOGS`/`LIBRARY`); the right side carries
  only numbers. `REPL` shows the last evaluation exit code (green `0`, red non-zero), `LOGS`
  shows `info N · err N · all N`, and `LIBRARY` shows `books N · series N`. Headerlines are
  empty for `REPL` and `LOGS`; `LIBRARY` keeps a clean headerline with the counts at right.

Input overlays (`OverlayPanel`) keep the header uncluttered: no side label next to the entry bar,
in-entry `:placeholder` text only on password (`"Enter Password"`) and free-text/custom prompts
(hiding `[Enter / Esc]` and empty counters), and right-aligned `[n / m]` counters only on
selection pickers and live search.

The REPL is a **normal `:repl` buffer**, not a drawer, overlay, or minor mode. `repl/toggle`
(`SPC t r`) swaps the current pane's buffer to `*REPL*` (and back); `repl/popup` (`SPC r b`) splits
the current pane and switches into a new bottom pane via `window/split-and-switch`. In the buffer,
`i` (or `RET`) focuses the input, `j/k` scroll history, and `q` runs `repl/toggle`.

All key policy lives in Janet: the `:repl-key` hook consults `repl/insert-keymap`, the `:overlay-key`
hook consults `runtime/overlay.janet`'s per-mode keymaps, and `:on-cancel` decides dismissal. C++ only
normalizes key names and runs readline byte-editing for unconsumed keys in the entry
(`src/ui/readline_keys.hpp`).

The symbol-completion popup shows a compact **symbol-only** candidate list paired with a
hover-triggered, scrollable documentation popup. `C-n`/`C-p` scroll an open definition popover
(global keymap → `ui/popover/scroll`) and the completion list when no doc popup is shown;
`C-S-n`/`C-S-p` also work in the REPL entry. `ESC`/`C-g` **only dismisses suggestions** — it never
closes the REPL. Re-entering the input from normal mode and moving through REPL history are handled
by the `:repl-mode` keymap (Janet).

### Key-hints, short labels, and the "less text" pass

`show-key-hints` collects keys from all four maps into items with `:hint key`, `:group`, and
`:title (modes/short-label v)`; it opens an overlay with `:mode :key-hints :preset :compact`.

`modes/short-labels` is a lookup table of short command names (`"command-prompt" → "commands"`,
`"file/open-portal" → "open"`, `"yomitan/download-defaults" → "dl EN+JP"`, …). `modes/short-label`
falls back to the substring after the last `/`, replaces `-` with spaces, and truncates at 16
characters. Unit tests assert every `leader-map` label is ≤ 18 chars and contains no `" — "`.

### Hint mode

`f` / `F` / `;` starts hint mode: `doc/page/visible` + `doc/content/links` → labels from
`"asdfghjklqwertyuiopzxcvbnm"` (single letter for ≤26, two letters up to 26²). Labels and boxes are
drawn with `overlay/layer/draw` `[:rect ...]` + `[:label ...]` positioned above the link box
so anchor text stays clear. Typing a label's letters narrows the prefix; `BS` deletes one character;
`ESC`/`C-g` cancels. Activating a link fires `portal/uri/open` for external links or
`(hook/run :on-jump-record)` + `doc/navigation/goto` for internal ones.

---

## 11. Options and themes

### Options

`config.janet` declares ~113 options with `defopt`. Read them with `(get-opt :key fallback)`, write
with `(set-opt :key value)`. `set-opt` calls the option's `:on-change` callback (if any) and fires
`:on-opt-change`. `config/list-options` returns all specs. The user config at
`$XDG_CONFIG_HOME/verso/init.janet` (default `~/.config/verso/init.janet`) is auto-generated with a
commented copy of every option and reloaded on save via `fs/watch/set`.

Groups:

1. **Theme/colors**: `:theme`, `:toggle-themes` (internal config for the non-command theme helper, no key binding), `:dark-mode-contrast`, `:base00`…`:base0F`
2. **Typography/spacing**: `:ui-font-sans`, `:ui-font-mono`, `:ui-font-size-*`, `:ui-log-font-size` (`16`), `:ui-padding-scale`, `:ui-bar-height`, `:sidebar-width`, `:overlay-width`
3. **Chrome/Dashboard**: `:show-headerline`, `:show-modeline`, `:header-progress-mode`, `:header-progress-ticks`, `:headerline-format`, `:modeline-format`, `:startup-view`, `:dashboard-username` (`""` auto-resolves `$USER`/`$LOGNAME`/`$USERNAME`), `:dashboard-accent-color` (`""` rotates Base16 palette accents per visit)
4. **Scroll/zoom/layout**: `:smooth-scroll`, `:scroll-step`, `:move-screen-ratio`, `:default-fit-mode`, `:zoom-step`, `:zoom-min`, `:zoom-max`, `:wheel-zoom-on-cursor`
5. **EPUB**: `:epub-page-width/height`, `:epub-font-size/family/path`, `:epub-line-height`, `:epub-margin-x/y`, `:epub-text-align`, `:epub-ignore-publisher-css`, `:epub-custom-css`
6. **CBZ**: `:comic-disable-recolor`, `:comic-default-fit-mode`
7. **Search/completion**: `:search-case-mode`, `:search-regex`, `:search-wrap`, `:search-debounce-ms`, `:search-highlight-all`, `:meta-style`, `:key-hints-delay-ms`
8. **Sessions/reload/zen**: `:session-auto-restore`, `:session-save-debounce-ms`, `:auto-reload`, `:auto-reload-debounce-ms`, `:zen-fullscreen`
9. **Plugins**: `:calibre-library-path` (`"~/docs/books/kindle"`), `:yomitan-dict-dir`, `:yomitan-auto-download`, `:yomitan-default-dicts`, `:yomitan-auto-script-route`, `:yomitan-max-results`, `:ocr-language`, `:dialogue-quote-pairs`, `:dialogue-dim-narration`, `:analytics-min-dwell-sec`, `:analytics-max-dwell-sec`, `:default-pages-per-min`, `:magnifier-radius`, `:magnifier-zoom`, `:magnifier-border-width`, `:magnifier-border-color`
10. **Discord RPC**: `:discord-rpc-enabled`, `:discord-client-id`, `:discord-show-title`, `:discord-show-chapter`, `:discord-show-page`, `:discord-idle-text`
11. **REPL**: `:repl-height` (REPL pane height via `repl/display/height-set`), `:repl-welcome-message` ("REPL ready.")
12. **Offline Multi-Voice TTS**: `:tts-baker-cmd` (`"verso-bake"`; source checkouts can set the uv command), `:tts-audio-dir` (`""` -> `$XDG_CACHE_HOME/verso/tts`), `:tts-engine` (`:pocket` | `:kitten`), `:tts-model`, `:tts-attribution-mode` (`:llm` | `:heuristic` | `:narrator-only`), `:tts-llm-endpoint`, `:tts-llm-model`, `:tts-narrator-voice` (`"alba"`), `:tts-default-speed` (`1.0`), `:tts-pause-dialogue-ms` (`180`), `:tts-pause-paragraph-ms` (`350`)

### Themes and stylesheet generation

`:theme` styles **both** document rendering (`:recolor` `:dark`, `:sepia`, or `:none`) **and** UI
chrome/overlays/popovers via `(theme/palette theme-kw)` in `config/build-theme-css`. Built-in themes
are `:dark` (`:dark`), `:light` (`:none`), and `:sepia` (`:sepia`); the only interactive theme command
is `theme/select` (`SPC t c`), which previews candidates live. `theme/load` and `:toggle-themes` remain
as internal helpers only — `theme/toggle`, `theme/rotate`, and the `SPC t T` binding were removed.
Names are normalized via `(theme/canonical-name ...)`. User `:baseXX` overrides always apply
to the theme selected as the configured default, including when that default is set through an internal
`(theme/load :light)` call in `init.janet`. Inline footnote link peeks (`doc/region/render`) apply the buffer's active `:recolor`
matrix so peek previews match `:dark`, `:sepia`, or light rendering faithfully. `.lr-audio-bar` always
uses `(theme/palette :dark)` (`#262626` / `base02`) so the collapsible mini audio bar stays dark
regardless of active reading theme. Define more variants with `(define-theme :name (merge config/default-base16 {:recolor :sepia}))`.

`theme/palette` merges the default Base16 map, the registered theme, and user-set color overrides
(`:base00`–`:base0F` when `:dark` is active). `css-font-stack` automatically quotes unquoted
single multi-word font names (such as `"Helix Mono"` → `"\"Helix Mono\", monospace"`), ensuring custom
user font settings always parse reliably in the application stylesheet. The generated CSS leads with
`"Inter", "Google Sans", "IBM Plex Sans", sans-serif` and `"Helix Mono", "IBM Plex Mono", monospace`;
Inter (OFL-1.1) is a freely-licensed stand-in for proprietary Google Sans, Helix Mono is genuine
upstream, and both are fetched from pinned URLs at build time by `flake.nix` (not vendored here).

The UI is deliberately **monochrome-first**: greys for surfaces (`base00`–`base06`, `base0C`, `base0F`)
with restrained semantic accents — teal `base07 #00afaf`, cyan `base08`, amber `base09`, red
`base0A`, blue `base0B`, green `base0D`, purple `base0E`. `* { border-radius: 0px; }` keeps all
corners crisp and rectangular.

CSS classes you can target from a custom theme/CSS string (defined both in `src/ui/theme_css.hpp`
and regenerated by `config/build-theme-css`): `window.lr-window`, `.lr-header-wrap`, `.lr-topbar`,
`.lr-topbar-title`, `.lr-topbar-chapter`, `.lr-sidebar`, `.lr-section-label`, `.lr-sidebar-list`,
`.lr-sidebar-meta`, `.lr-pane-focused`, `.lr-pane-unfocused`, `.lr-modeline`,
`.lr-modeline-label`, `.lr-modeline-right`, `.lr-repl-history`,
`.lr-repl-prompt-bar`, `.lr-repl-prompt-label`, `.lr-repl-entry`, `.lr-completion-popup`,
`.lr-completion-list`, `.lr-completion-sym`, `.lr-completion-meta`, `.lr-completion-doc-popup`,
`.lr-completion-doc-title`, `.lr-completion-doc-kind`, `.lr-completion-doc-body`, `.lr-overlay-panel`,
`.lr-overlay-header` (+ `-compact`), `.lr-overlay-prompt`, `.lr-overlay-entry` (+ `-no-counter`), `.lr-overlay-counter`,
`.lr-overlay-list`, `.lr-overlay-group`, `.lr-overlay-item-title`, `.lr-overlay-item-sub`,
`.lr-overlay-item-hint`, `.lr-wk-key`, `.lr-wk-prefix-key`, `.lr-wk-group`, `.lr-wk-desc`,
`.lr-popover-card`, `.lr-popover-text`, `.lr-toast` (+ `-info/-warn/-error`), `.lr-text-scroll`,
`.lr-text-view`, `.lr-list-view`, `.lr-grid-view`, `.lr-sectioned-grid`, `.lr-series-header`,
`.lr-series-title`, `.lr-series-count`, `.lr-series-flow`, `.lr-list-card`, `.lr-list-title`,
`.lr-list-sub`, `.lr-list-meta`, `.lr-audio-bar`, `.lr-audio-btn`, `.lr-audio-time`,
`.lr-audio-speaker`, `.lr-audio-speed`.

> No application emblem appears in chrome (topbar shows document title only; REPL prompt is `">"`).

---

## 12. Persistence: SQLite schemas

Database path: `$VERSO_DB_PATH`, else `$XDG_DATA_HOME/verso/verso.db`, else
`$HOME/.local/share/verso/verso.db`. Opened with WAL, `synchronous=NORMAL`, `foreign_keys=ON`,
`busy_timeout=5000`. Tables are created by `*/init-schema` functions called from `init.janet`.

| Table | Created by | Purpose |
|---|---|---|
| `documents(hash, path, title, updated_at)` | `storage` | document registry, keyed by `crypto/hash/xxhash(path)` |
| `sessions(doc_hash, page, y_offset, zoom, scroll_mode, recolor, updated_at)` | `storage` | per-document view state |
| `bookmarks(id, doc_hash, page, title, note, created_at)` | `storage` | bookmarks |
| `quickmarks(doc_hash, mark, page, y_offset)` | `storage` | single-char marks |
| `yank_history(id, doc_hash, page, text, created_at)` | `storage` | clipboard history (`completion/open-clipboard-ring`); table name is historical |
| `library_books(id, path, title, author, series, tags, thumb_path, total_pages, added_at)` | `storage` | library catalog |
| `library_fts` (FTS5) | `storage` | full-text search over library |
| `workspace_sessions(name, payload, updated_at)` | `session` | JSON snapshot of frames/panes/docs |
| `page_events(id, doc_hash, page, ts_start, duration_sec, day_key)` | `analytics` | dwell events |
| `book_stats(doc_hash, title, total_pages, total_sec, filtered_pages, last_page, last_read_ts)` | `analytics` | aggregated stats |
| `completion_history(scope, item_key, use_count, last_used)` | `completion` | **frecency** for pickers |
| `yomitan_dicts`, `yomitan_terms`, `yomitan_meta`, `yomitan_auto_state` | `yomitan` | dictionaries + auto-download bookkeeping |
| `ocr_pages_fts` (FTS5) | C++ `ocr/document/run` | OCR text (append-only) |
| `tts_cast(doc_hash, speaker, aliases_json, voice_id, speed, color_hex, locked)` | `tts` | detected speakers, voice assignments & lock bit |
| `tts_chapters(doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine, updated_at)` | `tts` | baked chapter audio index |
| `tts_words(doc_hash, chapter_idx, seq, start_ms, end_ms, page, word_idx, speaker, bboxes_json)` | `tts` | word-level timestamps & bboxes (`idx_tts_words_time`, `idx_tts_words_page`) |

Use `db/sql/query` / `db/sql/exec` directly for anything custom. Always use `?1`-style parameters,
never string interpolation, and wrap optional schema migrations in `try`.

---

## 13. IPC, CLI, and the daemon

The wire protocol is deliberately tiny: **request = raw Janet source**, terminated by a NUL byte or
EOF; **reply = pretty-printed Janet value or `ERROR: <msg>`**, plain text, one request per connection.

Client payloads:

| Invocation | Expression sent |
|---|---|
| `-e "<expr>"` | expr verbatim |
| `-e` + `XDG_ACTIVATION_TOKEN` | `(do (ipc/set-activation-token "tok") <expr>)` |
| files | `(ipc/open-files @["abs1" "abs2"] "tok")` |
| nothing | `(ipc/open-default "tok")` |

Janet-side handlers live in `init.janet`. If the socket is unreachable, the client forks a daemon
(unless `--no-spawn`) and waits ~3 s. The systemd user unit runs `verso --daemon` as a `Type=forking`
service tied to `graphical-session.target`. Desktop activation passes file URIs as positional args.
A Janet startup/config error exits with status 2, which the unit lists in
`RestartPreventExitStatus` so a broken `init.janet` cannot cause a restart loop. Control flags
(`--status`, `--stop`, `--daemon`, `--restart`) are handled before the normal client path
decision; `--no-spawn` cannot be combined with the two flags that must spawn a daemon.

Useful probes:

```sh
verso --no-spawn -e '(frame/window/list)'
verso --no-spawn -e '(buf/lifecycle/list)'
verso --no-spawn -e '(hook/list :on-page-turn)'
verso --no-spawn -e '(config/list-options)'
verso --no-spawn -e '(commands/list "doc/")'
verso --no-spawn -e '(ipc/daemon/quit)'
```

---

## 14. Testing, simulation, and screenshots

### Test suites

| Command | What it covers |
|---|---|
| `ctest --test-dir build --output-on-failure` | `verso-tests` native + Janet core integration tests |
| `build/verso-tests` | standalone binary for core unit tests |
| `bash tests/test_ipc_e2e.sh` | full daemon lifecycle, IPC, keybindings, password PDFs, auto-reload, sessions, REPL buffer/split regressions |
| `bash tests/test_user_library.sh` | opt-in: real `~/docs/books/Kindle` Calibre merge and a real CBZ from `~/dl`; skips when absent |
| `python3 tests/test_portal_dbus.py` | 3-tier isolated D-Bus portal file chooser tests (desktop, impl backend, fallback) |
| `bash tests/test_visual_audit.sh` | headless capture of 4 focused screenshots (password prompt, M-x prompt, circular magnifier, Calibre series grid) |
| `python3 tests/generate_fixtures.py` | regenerates `build/test_fixtures` (needs `mutool`) |

`verso-tests` isolates `XDG_CONFIG_HOME`/`CACHE`/`DATA`, sets `VERSO_DB_PATH` to a temp DB, and sets
`VERSO_NO_AUTO_DOWNLOAD=1`. It asserts VM GC/pcall behavior, fuzzy/orderless/json/crypto/zip, SQLite
WAL + FTS5, PDF/EPUB/CBZ loading and password/reload, OCR, Calibre, portal spec, HTTP + fs/watch/set + img,
Discord RPC IPC mock framing, runtime config/theme/CSS/analytics/Yomitan/dialogue/counts/frecency/short labels,
colorized log markup/zoom, rotating dashboard accents, and quiet search clearance. The E2E shell test
exercises all registered commands (excluding destructive/blocking dialogs) and every leaf of `leader-map`.

### Real keyboard testing

`test/input/key` injects events through window dispatch and overlay handlers without exercising compositor
IME / text-input focus transitions directly. For Wayland keyboard input verification, focus the verso
window in your compositor and send synthetic keystrokes (for example with `wtype`). `OverlayPanel::set_items`
restores entry focus, end caret position, and empty text selection after every list rebuild so
type-ahead never clobbers the query.

### Simulation and visual auditing

`test/*` cfuns (including `test/frame/screenshot`) are registered only with `VERSO_TEST_MODE=1` and drive UI states directly from Janet for automated functional and
visual verification:

```janet
(def fid (frame/window/current))
(def bid (pane/buffer/get (frame/focus/pane fid)))

# keyboard & REPL/completion simulation
(test/input/key fid "SPC")
(test/input/key fid "f")
(test/input/key fid "o")
(test/repl/text fid "doc/")
(test/completion/hover fid 0)
(test/completion/state fid)

# pointer
(test/input/click bid 320 240)             # left click (link preview)
(test/input/click bid 320 240 1 2)         # double click (link activate)
(test/input/click bid 320 240 3)           # right click (cancel)

# zoom anchoring
(test/view/zoom-at bid 1.75 400 300)

# picker state inspection
(overlay/state/get)
(overlay/query/set "doc/zoom")
(overlay/selection/move 1)
(overlay/selection/activate)

# capture
(test/frame/screenshot fid "/tmp/verso-shot.png")
(test/frame/screenshot "/tmp/verso-shot.png")   # current frame
```

Key strings: modifiers `C-`, `M-`, `S-`; names `SPC ESC RET TAB BS DEL UP DOWN LEFT RIGHT HOME END
PGUP PGDN`; single characters; canonical key symbol names like `F11`. `test/input/click` button 3 runs
`Frame::handle_cancel_action`; buttons 8/9 are jump back/forward.

Inspection helpers for checking overlaps and chrome geometry:

- `doc/region/screen-point` — document bbox → widget rect (popover/hint placement).
- `doc/page/visible` — currently visible page numbers.
- `doc/state/caret-anchor` — visible viewport text anchor used by caret initialization.
- `overlay/state/get` — picker mode/query/selection/count.
- `test/completion/state` — completion/hover popup state.
- `frame/chrome/state` — visible chrome booleans.
- `config/last-css` — active generated stylesheet.
- `*Log*` buffer via `log/get-text` — timestamped event and error stream.

Run `bash tests/test_visual_audit.sh --keep` to capture 4 focused PNG checks (password prompt placeholder,
clean `M-x` overlay, circular magnifier lens, and series-grouped Calibre grid) for direct image review.

---

## 15. Architecture and runtime conventions

Key invariants maintained across the v0.4 codebase:

- **Chrome minimalism & dashboard hiding:** `*Welcome*` hides headerline and modeline automatically
  unless Zen mode is active. Mode badges (`NORMAL`, `CARET`, `VISUAL`, `HINT`) render as colored bold
  foreground text without background boxes. Search match counters appear as the leftmost module on
  the right side of the modeline, with zero search-match toast notifications, and clear silently on
  `ESC`/`C-g`. Input overlays suppress side labels and `[Enter / Esc]` boilerplate, using inside-entry
  placeholder text for password and custom text prompts and right-aligned `[n / m]` counters for pickers
  and search.
- **Dashboard identity & accents:** `welcome/resolve-username` honors non-empty `:dashboard-username`
  before falling back to `$USER`, `$LOGNAME`, `$USERNAME`, and `"reader"`. When `:dashboard-accent-color`
  is empty, `welcome/pick-next-accent` selects a non-repeating Base16 accent color per visit.
- **Continuous scroll & circular magnifier:** documents operate exclusively in continuous scroll mode;
  `doc_view.cpp` separates 1:1 surface scroll deltas (`GDK_SCROLL_UNIT_SURFACE`) from smooth wheel easing
  (`GDK_SCROLL_UNIT_WHEEL` governed by `:smooth-scroll`), uses frame-clock timestamps for easing, and defers
  `:on-page-turn` emission until easing settles; `storage.janet` applies one fit on document open and
  debounces session saves by 300 ms. `draw_magnifier` composites a GPU-clipped circular lens directly over
  visible pages using high-DPI tiles and active recolor shaders.
- **Navigation, peeking & viewport caret:** `J` / `K` step forward/backward by page; `g k` invokes
  smart lookup/peek and `SPC s p` peeks links at point. Inline previews (`doc/region/render`) apply
  the active `:dark`, `:sepia`, or `:none` recolor transform and match themed popover surfaces.
  `init-caret` anchors `v` on the active search hit or `(doc/state/caret-anchor bid)` inside the visible
  viewport rather than jumping to page index `0`.
- **REPL & symbol completions:** the completion list displays symbol names cleanly without inline doc
  bloat, revealing full documentation in a scrollable side hover popup (`.lr-completion-doc-popup`).
  `ESC`/`C-g` dismisses the suggestion only. The REPL is a normal `:repl` buffer: `repl/toggle`
  swaps the current pane's buffer, while `repl/popup` (`SPC r b`) splits and switches into a new bottom
  pane. All key semantics live in Janet hooks (`:repl-key`, `:overlay-key`, `:on-cancel`); C++ only
  normalizes keys and runs readline byte-editing.
- **Colorized `*Logs*`:** `log.janet` emits Pango-marked timestamped lines via
  `text/content/markup-append`; font size comes from `:ui-log-font-size` (default `16`), `:log-mode` provides
  vim-style scrolling/search/copy keys, and there is no `c` clear binding; log search uses in-buffer
  `/`, `n`, `N`, `ESC`/`C-g` (no command-registry entries).
- **3-tier file picker:** `portal/file/open` tries `org.freedesktop.portal.Desktop`, then discovered
  `org.freedesktop.impl.portal.desktop.*` backends (3 s timeout), then invokes `:fallback` so
  `commands/file-browser` opens the in-app navigator cleanly.
- **Discord Rich Presence:** native Unix socket RPC client (`discord/*`) driven by `plugins/discord.janet`
  with 1.5 s debounced updates and 30 s reconnect backoff.
- **Boundary conventions to keep in mind:**
  - `ocr/document/run` rows in `ocr_pages_fts` are append-only (repeated runs insert new rows).
  - `calibre/load-library` returns file path in `:id` and numeric row ID in `:calibre-id`.
  - `json/value/decode` emits keyword keys; `json/value/encode` emits plain string keys.
  - `os/date :month` is 0-based; `string/slice` and `length` operate on UTF-8 bytes.

---

## 16. Recipes: how to add things

### Add a command

1. `(defcmd my/command "One-line description" [&opt arg] ...)` in the most relevant runtime module,
   or in a new module imported from `init.janet`.
2. Bind it: `(bind-global "C-x" "my/command")` or add a leaf to `leader-map`.
3. Add a short label to `modes/short-labels` so key-hints stays terse.
4. It is automatically in `M-x` and `SPC h b`.

### Add a keybinding

- Single key in a mode's `:keymap` (string command name or function).
- Prefix: nested table with `:_label "+group"`.
- Use `bind-global` for globals, `bind-overlay` for overlay-only keys.
- Key names follow `parse_key_str` (see [§6.12](#612-ipc-and-test-test-only-helpers)).

### Add a hook listener

```janet
(hook/add :on-page-turn :my-feature
  (fn [buf-id page] ...)
  {:priority 70})
```

Pick a priority relative to existing listeners (lower runs first). Remove with
`(hook/remove :on-page-turn :my-feature)`. Use `:buf` to scope to one buffer.

### Add a config option

```janet
(defopt :my-option 42 {:doc "What it does" :on-change (fn [v] ...)})
```

Add it to `config/default-init-template` so generated user configs document it. If changing it must
redraw chrome, fire `(hook/run :on-header-refresh)` or use `:on-opt-change`.

### Add a picker with frecency

```janet
(defcmd my/picker "Pick something" []
  (let [items @[{:id "a" :title "Alpha" :frec-key "alpha"} ...]]
    (overlay/session/open {:mode :picker :preset :compact
                   :items (fn [q] (completion/rank-items "my-scope" q items 100))
                   :on-select (fn [item]
                                (completion/record-usage "my-scope" (or (item :frec-key) (item :id)))
                                ...)})))
```

### Add live preview with rollback

```janet
(var accepted false)
(def orig (get-opt :theme :dark))
(overlay/session/open {:mode :picker
               :on-highlight (fn [it] (theme/load (it :id) true))   # preview
               :on-select (fn [it] (set accepted true) (theme/load (it :id)))
               :on-close (fn [] (unless accepted (theme/load orig true)))})
```

### Add a minor mode

`(defmode :my-mode {:keymap @{} :modeline "MY" :on-enable ... :on-disable ...})`, then enable it on
an event with `(mode/enable buf-id :my-mode)`. To enable automatically for documents, add a
`:on-doc-open` hook.

### Add a canvas/overlay drawing feature

Build draw ops with `(def ops @[...])` and call `(canvas/render/draw buf-id ops)` or
`(overlay/layer/draw buf-id :my-layer ops)`. Use `theme/palette` for colors, add hex alpha for
translucency, redraw on `:on-canvas-resize` and `:on-theme-change`.

### Add a theme

`(define-theme :mine (merge config/default-base16 {:base00 "#..." :recolor :dark}))`, then
`(set-opt :theme :mine)`. Use monochrome grays for chrome and reserve accents (teal/amber/red/blue) for state.

### Test your change from Janet without rebuilding native code

```sh
verso --no-spawn -e '(my/command)'
VERSO_TEST_MODE=1 verso --no-spawn -e '(test/input/key (frame/window/current) "SPC")'
VERSO_TEST_MODE=1 verso --no-spawn -e '(test/frame/screenshot "/tmp/check.png")'
ctest --test-dir build --output-on-failure
```

---

## 17. Orchestration owned by Janet (native core stays minimal)

Recent v0.4 work deliberately moved policy out of C++ into Janet using existing primitives:

- **Split normalization is explicit:** `pane/layout/balance` is a Janet command (`SPC w =` /
  `C-w =`); the old 80 ms post-split rebalance timers were removed. `repl/popup` uses
  `window/split-and-switch` to split and focus the new bottom pane in one step.
- **Key policy is entirely in Janet:** `:repl-key` (`repl.janet`), `:overlay-key` and `:on-cancel`
  (`overlay.janet`), plus `dispatch-key` (`modes.janet`) decide every key's meaning. C++ only
  normalizes key strings and runs readline byte-editing for unconsumed REPL-entry keys
  (`src/ui/readline_keys.hpp`).
- **Definition popover scrolling:** global `C-n`/`C-p` bindings call `(ui/popover/scroll 72/-72)`;
  the old C++ key-controller branch was removed. The REPL entry keeps its own readline/completion bindings.
- **Popover width:** callers pass `:max-w (get-opt :overlay-width)` instead of hardcoded pixel widths.
- **Window title:** `ui.janet` calls `(ui/headerline/set …)` on `:on-buf-switch`/`:on-doc-open`;
  `Frame::set_headerline` only applies the string to GTK.
- **Buffer close fallback:** `buf/on-last-closed` in `library.janet` chooses `*Library*` when the last
  non-internal buffer is destroyed. Pane-close fallback remains structural (sibling pane) in C++.
- **Sharp UI:** every `border-radius` in generated and static CSS is `0px`, including the mini audio bar.

## 18. Quick reference and gotchas

### Namespace index

| Prefix | Provider | What it is |
|---|---|---|
| `frame/`, `pane/`, `buf/`, `text/`, `doc/`, `canvas/`, `list/`, `overlay/`, `ui/`, `input/`, `sys/`, `db/`, `ipc/`, `repl/` | `src/janet/bindings.cpp` | Native core cfuns (`test/*` only with `VERSO_TEST_MODE=1`) |
| `http/`, `json/`, `fs/`, `fuzzy/`, `orderless/`, `img/`, `zip/`, `yomitan/`, `crypto/`, `encoding/`, `portal/`, `ocr/`, `discord/`, `audio/`, `proc/` | `src/ext/*.cpp` | Extension cfuns |
| Calibre ingestion | `runtime/plugins/calibre.janet` | Pure Janet: `calibre/load-library` uses `ATTACH DATABASE` + `db/sql/query` |
| `hook/`, `commands/`, `modes/`, `config/`, `theme/`, `completion/`, `overlay/`, `storage/`, `session/`, `analytics/`, `log/`, `welcome/`, `library/`, `vim/`-helpers, `footnote/` (core) | `runtime/*.janet` | Janet runtime + core modules |
| `dialogue/`, `ocr/*`, `yomitan/*`, `calibre/*`, `comix/*`, `discord/*`, `magnifier/*`, `tts/*` | `runtime/plugins/*.janet` | Janet plugins |
| core (`string/*`, `array/*`, `table/*`, `math/*`, `os/*`, `buffer/*`, `sort`, `map`, `filter`, `find`, `get`, `put`, …) | Janet core env | Language standard library |

### Top gotchas

1. `@[]`/`@{}`/`@""` mutable; `[]`/`{}` immutable tuples/structs.
2. `(t :key)` has **no default**; use `(get t :key fallback)`.
3. `put` returns the value; `array/push` returns the array.
4. Ranges and slices use an **exclusive end**; `for i 0 n` stops before `n`.
5. String `length`/`slice` are **byte**-based, not Unicode-character-based.
6. `os/date` `:month` is 0-based.
7. `true?` means exactly `true`; other truthy values (including keywords) are not `true?`.
8. `and`/`or` return values, not booleans.
9. `string/find` returns an index — `0` is truthy in Janet.
10. `try` handlers are `([err fiber] ...)`; `defer` always runs; `prompt`/`return` give early exit.
11. `|` short functions: `$` / `$0` / `$1`; `;` splices; `~`/`,` are macro quote/unquote.
12. `json/value/decode` → keyword keys; `json/value/encode` → string keys.
13. `portal/file/open` may call back with `:fallback`; `json`/`orderless` are app-provided, not core.
14. IDs are numbers and `nil` means "missing"; callbacks run on the main event loop thread.
15. `defn-`/`def-` are private and survive `:prefix ""` imports without collisions.
16. Late-bound refs (`commands/open-path`, `commands/file-browser`) avoid dynamic-binding surprises across async callbacks.

### Where to look first

| Question | File |
|---|---|
| "What keys exist?" | `runtime/vim.janet` (`doc-common-keymap`, `leader-map`) |
| "Why didn't my command run?" | `runtime/commands.janet`, `runtime/modes.janet::dispatch-key` |
| "What data does `doc/state/info` have?" | §8 above; `cfun_doc_info` in `bindings.cpp` |
| "How do I style it?" | `config/build-theme-css`, `src/ui/theme_css.hpp`, §11 |
| "How do I persist it?" | §12; `storage.janet`, `session.janet` |
| "How do I test it?" | §14; `tests/test_core.cpp`, `tests/test_ipc_e2e.sh`, `tests/test_visual_audit.sh` |
| "What are the runtime invariants?" | §15 above |

---

*End of handbook. Update matching sections here whenever behavior or APIs evolve.*
