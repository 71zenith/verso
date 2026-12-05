<p align="center">
  <img src="assets/icon.png" alt="verso" width="96">
</p>

# verso

verso is a document reader for PDF, EPUB and CBZ files. A single IPC daemon owns the workspace, so files opened from the shell or the desktop land in the same session. Keymaps, themes and settings are written in [Janet](https://janet-lang.org).

## Showcase

![Reader with the audio player](assets/showcase.png)

![Calibre series grid](assets/showcase2.png)

![Analytics and REPL](assets/showcase3.png)

## Features

- PDF, EPUB and CBZ with continuous scroll, zoom/fit modes, search, TOC, chapters and bookmarks
- Split panes, multiple frames, saved sessions, jump list, link hints and a local library with a Calibre series grid
- Offline text-to-speech with word highlighting and a mini player
- Yomitan dictionary lookup, OCR, reading analytics and Discord presence
- Base16 themes, dark/sepia recoloring and a circular magnifier
- Janet config at `~/.config/verso/init.janet` (reloads on save), built-in `C-h` help, and a live REPL

## Build

```sh
nix develop
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build -j$(nproc)
ctest --test-dir build --output-on-failure
```

Install the package with `nix profile install .`; it provides `verso`, `verso-bake` (the offline TTS baker), a desktop entry and an icon.

## Run

```sh
verso book.pdf                     # open in the daemon session
verso -e '(buf/lifecycle/list)'    # evaluate Janet through the daemon
verso --dump-api --json            # inspect live commands, options, hooks, modes, components
verso-bake --help                  # offline TTS baker
```

A minimal config:

```janet
(set-opt :theme/name :sepia)
(set-opt :ui/startup/view :library)
```

Options use hierarchical compound keys (`:theme/name`, `:ui/typography/size-text`, ...).
`(get-opt :ui/typography)` returns a group snapshot and `(set-opt :ui/typography {:size-text 18})`
updates several leaves at once.

## Documentation

- [docs/README.md](docs/README.md) — CLI reference, paths, and live help discovery (`C-h` & `--dump-api`)
- [AGENTS.md](AGENTS.md) — contributor and agent architecture guide
- [docs/migration.md](docs/migration.md) — directory layout and command alias map
