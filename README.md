<p align="center">
  <img src="assets/icon.png" alt="verso" width="96">
</p>

# verso

verso reads PDF, EPUB and CBZ files. It runs as one background process, so files opened from the shell or the desktop land in the same session. Keymaps, themes and settings are written in Janet.

## Showcase

![Reader with the audio player](assets/showcase.png)

![Calibre series grid](assets/showcase2.png)

![Analytics and REPL](assets/showcase3.png)

## Features

- PDF, EPUB and CBZ with tiled rendering, smooth scrolling, zoom and fit modes
- Dark and sepia page colors, Base16 themes and a magnifier
- Search, table of contents, chapters, bookmarks, jump list and link hints
- Split panes, multiple frames, saved sessions and a local library
- Calibre series grid, Yomitan dictionaries, OCR, Discord presence and reading statistics
- Text to speech with word highlighting and a small player at the bottom of the window
- A live REPL and a config file at `~/.config/verso/init.janet`

## Build

```sh
nix develop
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build -j$(nproc)
ctest --test-dir build --output-on-failure
```

You can also install the package with `nix profile install .`. It installs `verso`, `verso-bake`, a desktop entry and an icon.

```sh
verso book.pdf
verso -e '(buf/list)'
verso-bake --help
```

The config file is `~/.config/verso/init.janet`. It reloads when you save it.

```janet
(set-opt :theme :sepia)
(set-opt :startup-view :calibre)
```

`HANDBOOK.md` has the full list of options, commands and internals.
