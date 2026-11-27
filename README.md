# verso

verso is a document reader for PDF, EPUB, and CBZ files on Wayland. One background daemon keeps the workspace open; the `verso` command and the desktop launcher send it files and Janet expressions over a Unix socket. Keymaps, commands, themes, and other behavior live in the Janet files under `runtime/`.

## Features

- PDF, EPUB, and CBZ backends with page tiles rendered on a background worker pool
- Continuous and paged scrolling, fit width/height/page/content, zoom, and a circular magnifier
- Dark and sepia page recoloring with adjustable contrast
- Frame and pane layout with splits, focus movement, swapping, and balance/undo/redo
- Vim-style navigation, `SPC` leader keys, which-key hints, command palette (`M-x`), and a live REPL
- Search, table of contents, chapters, jump list, link hints, footnote/link peek, bookmarks, and quickmarks
- Caret and visual selection with yank, plus page and document OCR
- Base16 themes and a commented config file at `~/.config/verso/init.janet`, reloaded when saved
- Session, bookmark, and yank persistence in SQLite; library browser and Calibre series grid
- Reading progress and ETA, log buffer, analytics dashboard, and zen mode
- Desktop portal file picker, Yomitan dictionary lookup, and Discord Rich Presence
- CLI control of the running daemon with `verso -e '<janet expression>'`

## Requirements

- A Wayland session
- GTK 4.16 or newer, MuPDF, SQLite, curl, yyjson, libzip, xxhash, gdk-pixbuf, graphene, OpenSSL, Tesseract, Leptonica, and libarchive
- Nix, or CMake 3.24 with Ninja and pkg-config

## Build

With Nix:

```sh
nix develop
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build -j$(nproc)
ctest --test-dir build --output-on-failure
```

`nix develop` sets the runtime directory and Tesseract data path. `nix run` builds and starts the packaged binary directly. `shell.nix` provides the same environment for `nix-shell`.

Without Nix, install the dependencies listed above and run:

```sh
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build -j$(nproc)
cmake --install build --prefix ~/.local
```

## Run

From the development shell:

```sh
./build/verso --daemon          # start the daemon explicitly
./build/verso book.pdf          # open a file in the running daemon
./build/verso -e '(buf/list)'   # evaluate Janet in the daemon
./build/verso --version
./build/verso --help
```

With an installed build, use `verso` instead of `./build/verso`. Passing a file starts a daemon automatically if none is running; `--no-spawn` disables that. The socket is `$XDG_RUNTIME_DIR/verso.sock`, or `/tmp/verso-<uid>.sock` if `XDG_RUNTIME_DIR` is unset. Use `--socket PATH` to choose another path.

On first launch, verso writes a commented `~/.config/verso/init.janet` (or `$XDG_CONFIG_HOME/verso/init.janet`). Set options there, for example:

```janet
(set-opt :theme :sepia)
(set-opt :ui-font-size-body 14)
```

Saving the file reloads it; `SPC f R` reloads it manually. `HANDBOOK.md` documents all options, commands, and APIs.

## Keys

| Key | Action |
| --- | --- |
| `SPC SPC` | command palette |
| `SPC f f` | open file via desktop portal |
| `SPC /` | search |
| `h` `j` `k` `l` | scroll |
| `J` / `K` | next / previous page |
| `+` / `-` | zoom in / out |
| `m` | magnifier |
| `SPC t d` / `SPC t s` | dark / sepia recoloring |
| `SPC w` | window and split commands |
| `SPC b` | buffer commands |
| `SPC q q` | quit |

## Tests

```sh
ctest --test-dir build --output-on-failure
```

The `tests/` directory also contains end-to-end daemon and keybind tests, a portal/d-Bus test, an automated screenshot audit, and a fixture generator.
