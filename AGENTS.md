# AGENTS.md — Contributor & Agent Guide

Welcome to `verso`. Prefer reading source code and querying live introspection over prose documentation.

## Orient in 30 Seconds

1. Read [README.md](README.md) and [docs/README.md](docs/README.md).
2. Query the live API/schema directly from the compiled binary:
   ```sh
   ./build/verso --dump-api                  # human-readable summary of all sections
   ./build/verso --dump-api --json           # full JSON (commands, options, hooks, modes, components, vars, functions, keymaps)
   ./build/verso --dump-api commands         # one section: commands|options|hooks|modes|components|vars|functions|keymaps
   ```
3. Inside the editor, press `C-h` for live help (`C-h c` command, `C-h C` UI component, `C-h f` function, `C-h v` variable, `C-h o` option, `C-h m` mode, `C-h h` hook, `C-h B` buffer, `C-h k` key, `C-h b` bindings, `C-h e` errors, `C-h w` where-is, `C-h a` apropos).

## Repository Layout & Policy/Primitive Boundary

```
src/
  core/       IPC server/client, SQLite database (WAL), async jobs, dir scanner, worker pool
  doc/        MuPDF & CBZ backends, tile cache, document viewport widget
  ext/        Native Janet cfuns (http, json, fuzzy, img, zip, crypto, hash, fs_watch, portal, ocr, discord, audio, proc)
  janet/      Embedded Janet VM lifecycle (`vm.*`), C++ <-> Janet bindings (`bindings.*`, `helpers.hpp`)
  ui/         GTK4 Frame, PaneTree, Canvas/Text/List views, retained node substrate (`node.*`), virtualized views (`virtual_view.*`)
runtime/
  init.janet  Daemon bootstrap, feature registration, IPC entry points, init watcher
  core/       Engine primitives & registries: config, commands, modes, keymaps, hooks, input, scope, errors, testing, etc.
  ui/         UI chrome & substrate: chrome, nodes, sources, views, components, completion, decorations, overlay, prompt, help, log, welcome
  workspace/  User workflows & buffer modes: vim, open, buffer, selection, clipboard, library, session, repl, analytics, footnote, storage
  plugins/    Optional/domain modules (calibre, comix, dialogue, discord, image_viewer, magnifier, ocr, tts, yomitan)
tests/
  unit/       C++ unit executable (`verso_unit_core`) & stability checks (`verso_unit_buffer_token_stability`)
  policy/     Janet/IPC policy contract tests (`ctest -L policy`)
  integration/Multi-process IPC, robustness, fullscreen, portal DBus tests
  e2e/        End-to-end UI visual & gallery/library suites (`tests/support/` harnesses)
  fixtures/   Shared test fixtures (`api_surface_baseline.janet`, sample media)
docs/         Entry point (`docs/README.md`) and rename/layout notes (`docs/migration.md`)
```

**Core boundary rule:** C++ (`src/`) provides validated mechanisms, GTK widgets, rendering, and low-level cfuns (`native/ui/*`, `buf/*`, `doc/*`, `frame/*`, `pane/*`, `text/*`, `list/*`, `canvas/*`). **All** product policy, keybindings, command UX, layout assembly, component specs, and defaults live in Janet (`runtime/`). Never embed policy decisions in C++.

`src/janet/vm.cpp` (`JanetVm::load_runtime`) configures `module/paths` so unqualified module names resolve cleanly across `core/`, `ui/`, and `workspace/`. Internal `runtime/ui/init.janet` re-exports `ui/chrome`. Prefer qualified imports like `(import ui/chrome :prefix "")` in new files.

## Build & Test

Always configure/build inside `nix develop` so toolchain, GTK4, MuPDF, and `VERSO_RUNTIME_DIR` match:

```sh
nix develop --command cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
nix develop --command cmake --build build -j$(nproc)
ctest --test-dir build --output-on-failure
ctest --test-dir build -L policy --output-on-failure
```

Note: Do **not** run `pkill verso` or touch `/run/user/$UID/verso.sock`; tests use isolated temp directories (`VERSO_TEST_MODE=1`, `--socket`, `VERSO_DB_PATH`).

## Extending `verso`

- **Add a command:** Use `defcmd` (simple) or `defcommand` (rich metadata: `:doc`, `:args`, `:flags`, `:module`) in the appropriate `runtime/{core,ui,workspace,plugins}/*.janet` module; derive key hints automatically via `modes/derive-key-hints`. If adding a canonical slash name for a legacy command, register an alias with `(commands/alias "new/name" "legacy-name")`.
- **Add an option:** Register it in `config/defgroup` inside `runtime/core/config.janet` with `:default`, `:type`, and `:doc`. Compound keys follow `:group/leaf`.
- **Add a hook / mode / UI component:** Declare hooks with `(hook/define :name "doc" [:arg])`, modes with `(defmode :name {:doc "..." :keymap ...})`, and composite components in `runtime/ui/components.janet` with `:doc`.
- **Docstrings:** Every public Janet `defn`/`defmacro`/`defmode`/`defcmd` and every C++ `JanetReg` table entry (`"(sig)\nDescription."`) must carry a concise docstring/signature comment so `describe/*`, `apropos`, and `--dump-api` stay complete.
- **Add a policy test:** Add `tests/policy/test_<topic>.sh` or `.janet`, use `tests/support/ipc_harness.sh` or `ui_harness.sh`, and register it in `CMakeLists.txt` with label `policy`.

## Frozen & Protected Areas

Do **not** modify these unless explicitly instructed:

- **TTS (frozen):** `runtime/plugins/tts.janet`, `src/ext/audio_ext.cpp`, `tools/verso_tts_baker/`
- **Comix (frozen):** `runtime/plugins/comix.janet`, `tools/comix_scraper/`
- **Token-locked renderer:** `src/ui/buffer.cpp` (checked by `verso_unit_buffer_token_stability` against historical baseline)
- **Public API baseline:** `tests/fixtures/api_surface_baseline.janet` (keep public symbols backward-compatible; existing user commands/options/hooks should retain compatibility shims/aliases when renamed)

## Conventions

- Commits: concise imperative subject prefixed with `refactor:`, `docs:`, `feat:`, or `fix:`, kept cleanly scoped per logical change.
- Verify with `--dump-api --json`, full build (`-DVERSO_WERROR=ON` clean with 0 warnings), `ctest`, and `ctest -L policy` before finishing.

## Agent skills

### Issue tracker

Issues and specs are tracked as local markdown files under `.scratch/<feature-slug>/`. See `docs/agents/issue-tracker.md`.

### Triage labels

Default five canonical triage roles (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). See `docs/agents/triage-labels.md`.

### Domain docs

Single-context layout (`GLOSSARY.md` and `docs/adr/` at the repo root, created lazily). See `docs/agents/domain.md`.
