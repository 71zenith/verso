# Migration & Rename Notes

This document summarizes the usage-based repository reorganization, C++ module renames, documentation cleanup, and user-facing compatibility aliases introduced alongside self-documenting introspection. No runtime behavior changed.

## Removed Documents

- `HANDBOOK.md` — removed; replaced by live introspection (`./build/verso --dump-api` and `C-h` / `describe/*` in-editor help), [AGENTS.md](../AGENTS.md), and [docs/README.md](README.md).
- `REPORT.md` — historical audit removed from repository root.

## Directory Reorganization (`git mv`)

### Runtime Janet (`runtime/`)

Subdivided from flat `runtime/*.janet` files into four usage directories while updating `module/paths` in `src/janet/vm.cpp` so existing imports (including frozen plugins) continue to resolve transparently:

- **`runtime/core/`**: `advice.janet`, `auto_mode.janet` (was `auto-mode.janet`), `commands.janet`, `config.janet`, `context.janet`, `effect.janet`, `errors.janet`, `features.janet`, `history.janet`, `hooks.janet`, `input.janet`, `keymaps.janet`, `modes.janet`, `schema.janet`, `scope.janet`, `testing.janet`, `util.janet`, `vars.janet`
- **`runtime/ui/`**: `chrome.janet` (was `ui.janet`, re-exported by `runtime/ui/init.janet` shim), `components.janet` (was `ui_components.janet`), `nodes.janet` (was `ui_nodes.janet`), `sources.janet` (was `ui_sources.janet`), `views.janet` (was `ui_views.janet`), `completion.janet`, `decorations.janet`, `help.janet`, `log.janet`, `overlay.janet`, `prompt.janet`, `welcome.janet`
- **`runtime/workspace/`**: `analytics.janet`, `buffer.janet`, `clipboard.janet`, `footnote.janet`, `library.janet`, `open.janet`, `repl.janet`, `selection.janet`, `session.janet`, `storage.janet`, `vim.janet`
- **`runtime/plugins/`**: kept in place (`calibre.janet`, `dialogue.janet`, `discord.janet`, `image_viewer.janet`, `magnifier.janet`, `ocr.janet`, `yomitan.janet`, plus frozen `tts.janet` and `comix.janet`)

### C++ UI Modules (`src/ui/`)

| Old Path / Symbol | New Path / Symbol | Notes |
| --- | --- | --- |
| `src/ui/ui_helpers.hpp` | `src/ui/input_codec.hpp` | Key normalization & overlay mode table |
| `src/ui/virtual_list.{hpp,cpp}` (`VirtualListView`) | `src/ui/virtual_view.{hpp,cpp}` (`VirtualView`) | Shared virtualized list & grid view |

### Tests & Fixtures (`tests/`)

| Old Path / CTest Target | New Path / CTest Target |
| --- | --- |
| `tests/test_core.cpp` (`verso_core_tests`) | `tests/unit/test_core.cpp` (`verso_unit_core`) |
| `tests/check_token_stability.sh` (`verso_token_stability_buffer`) | `tests/unit/check_token_stability.sh` (`verso_unit_buffer_token_stability`) |
| `tests/fixtures/v04_command_surface.janet`, `tests/fixtures/v04_theme_css.janet` | `tests/fixtures/command_surface.janet`, `tests/fixtures/theme_css.janet` (`tests/fixtures/api_surface_baseline.janet` kept in place) |
| `tests/ipc_harness_common.sh`, `tests/ui_harness_common.sh`, `tests/generate_fixtures.py` | `tests/support/ipc_harness.sh`, `tests/support/ui_harness.sh`, `tests/support/generate_fixtures.py` |
| `tests/test_ipc_e2e.sh`, `tests/test_commands_b.sh`, `tests/test_commands_c.sh`, `tests/test_robustness.sh`, `tests/test_portal_dbus.py` | `tests/integration/test_ipc_e2e.sh`, `tests/integration/test_command_behavior.sh`, `tests/integration/test_fullscreen_toggle.sh`, `tests/integration/test_robustness.sh`, `tests/integration/test_portal_dbus.py` (`verso_integration_*`) |
| `tests/test_pickers_grid.sh`, `tests/test_ui_real.sh`, `tests/test_ui_visual_nsxiv.sh`, `tests/test_visual_audit.sh`, `tests/test_user_library.sh` | `tests/e2e/test_pickers_grid.sh`, `tests/e2e/test_ui_real.sh`, `tests/e2e/test_visual_nsxiv.sh`, `tests/e2e/test_visual_audit.sh`, `tests/e2e/test_user_library.sh` (`verso_e2e_pickers_grid`) |
| `tests/policy/run_policy_suite.sh` | `tests/policy/run_suite.sh` |
| `tests/api_surface_test.sh` (`verso_api_surface_test`) | `tests/policy/test_api_surface.sh` (`verso_policy_api_surface`) |
| `tests/test_policy_*.sh` (`verso_policy_*_test`) | `tests/policy/test_*.sh` (`verso_policy_*`) |
| `tests/policy/test_m1_substrate.janet` (`verso_policy_m1_substrate_test`) | `tests/policy/test_substrate.janet` (`verso_policy_substrate`) |
| `tests/policy/test_m1_gate.sh` (`verso_policy_m1_gate_test`) | `tests/policy/test_substrate_gate.sh` (`verso_policy_substrate_gate`) |
| `tests/policy/test_ui_*.janet` (`verso_policy_ui_*_test`) | `tests/policy/test_ui_*.janet` (`verso_policy_ui_*`) |

## Command Compatibility Aliases (`commands/alias`)

Original user-facing command names remain intact and registered; canonical usage-based names dispatch directly to them via `commands/alias`:

| Canonical Alias | Target Command |
| --- | --- |
| `command/prompt` | `command-prompt` |
| `buf/switch` | `completion/open-buffers` |
| `buf/switch-all` | `completion/open-all-buffers` |
| `file/recent` | `completion/open-recents` |
| `switcher/open` | `completion/open-unified-switcher` |
| `search/clear` | `completion/clear-search` |
| `search/open` | `completion/open-search` |
| `search/next` | `completion/search-next` |
| `search/prev` | `completion/search-prev` |
| `doc/toc-jump` | `completion/open-toc-jump` |
| `bookmark/jump` | `completion/open-bookmarks` |
| `clipboard/pick` | `completion/open-clipboard-ring` |
| `help/where-is` | `where-is` |
| `help/apropos` | `apropos` |
| `help/key` | `help/describe-key` |
