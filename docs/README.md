# verso Documentation

- [Project Overview & Quickstart](../README.md) — build, run, minimal `~/.config/verso/init.janet`
- [Agent & Contributor Guide](../AGENTS.md) — architecture boundaries, build/test workflow, adding commands/options/policy modules, frozen surfaces
- [Rename & Layout Migration Notes](migration.md) — module/test/C++ reorganization map and command compatibility aliases

## Live Introspection (`--dump-api`)

Instead of static manuals that drift from the code, `verso` treats source docstrings, `config/defgroup` schemas, `defcommand` specs, `defmode` specs, `hook/define`, and `ui/component/*` specs as the single source of truth:

```sh
./build/verso --dump-api [section] [--json]
```

Supported sections: `all` (default), `commands`, `options`, `hooks`, `modes`, `components`, `vars`, `functions`, `keymaps`.

Inside a running `verso` window, press `C-h` to open interactive help (`C-h c` command, `C-h C` component, `C-h f` function, `C-h v` variable, `C-h o` option, `C-h m` mode, `C-h h` hook, `C-h B` buffer, `C-h k` key, `C-h b` bindings, `C-h e` errors, `C-h w` where-is, `C-h a` apropos).

## CLI Flags & Environment Resolution

- Daemon/client control: `--daemon`, `--restart`, `--stop`, `--status`, `--socket <path>`, `--client`, `-e <expr>` / `--eval <expr>`
- Configuration & validation: `--init-file <path>`, `-q` / `--no-init`, `--debug-init`, `--check-config [--json]`, `--dump-api [section] [--json]`
- Environment resolution:
  - `VERSO_RUNTIME_DIR` overrides runtime Janet path resolution (otherwise `<exe>/runtime`, `<exe>/../share/verso/runtime`, or build/install paths)
  - `$XDG_CONFIG_HOME/verso/init.janet` (fallback `~/.config/verso/init.janet`, hot-reloaded on save)
  - `VERSO_DB_PATH` overrides `$XDG_DATA_HOME/verso/verso.db`
  - `$XDG_RUNTIME_DIR/verso.sock` (fallback `/tmp/verso-<uid>.sock`)
  - Test escape hatches: `VERSO_NO_AUTO_DOWNLOAD=1`, `VERSO_AUDIO_NULL=1`, `VERSO_TEST_MODE=1`
