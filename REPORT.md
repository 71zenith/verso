# Independent Code Audit — `verso`

**Scope:** all first-party source in the repository (C++, Janet runtime, Python tooling, shell/Python tests, build/packaging files). Vendored code (`third_party/`), build artefacts (`build/`), and `HANDBOOK.md` were deliberately excluded from both reading and all conclusions.

**Method:** clean-room reading from first principles (no design documents consulted), repo-wide cross-referencing of every registered native binding and config option against actual call sites, static duplication scans, and five independent subsystem passes cross-checked against my own reading. Findings below were verified by `grep` against `src/`, `runtime/`, `tests/`, `tools/` and build files.

**Size baseline (first-party LOC):**

| Area | LOC |
|---|---:|
| `src/` (C++ + CSS) | 22,648 |
| `runtime/` (Janet) | 7,804 |
| `tools/` (Python) | 2,376 |
| `tests/` | 3,108 |
| **Total** | **35,936** |

8% of the codebase ≈ **2,875 LOC**. Section 6 documents a de-duplicated, conservative shaving plan totalling **≈3,133 LOC (8.7%)**, with a realistic ceiling of ≈3,400 LOC (9.5%), with no feature loss.

> Note on working tree: at the start of the audit, uncommitted edits existed in `CMakeLists.txt`, `runtime/config.janet`, `runtime/init.janet` and test files, with a staged CSS-split refactor in `src/ui/*`. During the audit these were committed as `b61ddb2` ("release 0.7.0 — single-source CSS, Base16 audio tokens, resilient startup"). They were treated as the current state of the code and audited as such; I did not modify or commit any source file.

---

## 1. Executive summary

The architecture is coherent and unusually disciplined for its size: a single-process IPC daemon owns the workspace; C++ owns rendering and primitives; Janet owns key policy, commands, themes and plugins; extensions register native cfuns into a prefix-namespace. That is a genuinely good design.

The problems are of a different character:

1. **A small number of severe safety bugs** in edge paths (a portal use-after-free, unbounded JSON recursion, unbounded downloads, a pipe hang at shutdown, SSRF in the scraper, a broken TTS "clone voice" feature).
2. **The test suite cannot be trusted as a signal**: `tests/test_robustness.sh` always exits 0, and most E2E assertions depend on sleeps.
3. **Large amounts of dead surface** accumulated across "trim" releases: a whole job-registry subsystem, an unused Python scraper (606 LOC), ~20 registered native cfuns with no call sites, ~9 dead config options, a synchronous Yomitan importer duplicated in two languages.
4. **Systematic duplication** of "glue" code: nine near-identical async wrappers, eight copies of GtkAdjustment clamping, a dozen `hook/run` lookups, two full HTTP implementations, two document backends with copy-pasted tile caches.
5. **A user-visible regression in the in-progress CSS refactor**: six advertised config options silently stopped working (and four more are suppressed at startup by a separate mechanism).
6. **Janet-runtime policy gaps**: REPL option completion is dead, a documented startup view is unimplemented, session restore ignores the saved frame, and ~120 public symbols share one flat namespace.

The codebase could be reduced by roughly 9% with mostly mechanical, low-risk edits; the highest-value edits are deletions of already-unreferenced code, not redesign.

---

## 2. Critical and High severity findings

### C1. Use-after-free in desktop portal requests
`src/ext/portal_ext.cpp:112-145`, callbacks at `:157`, `:341`, `:419`, `:518`, `:530`.

`g_retired_reqs` keeps at most 64 `PortalFileReq *`; past that, `cleanup_portal_req()` **deletes** the oldest pointer (`:143-144`). Raw `req` pointers are also handed to long-lived/infinite-timeout GDBus calls (`:399-416` uses `G_MAXINT`, `:499-514` uses `-1`) and Wayland export callbacks. The comment at `:421` — "req may already be freed: check finished before touching any field" — is not a fix: reading `req->finished` *is* the use-after-free once the object has been evicted and its memory reused. Triggerable by repeatedly opening/cancelling file dialogs. **Fix:** reference-counted lease tokens, cancel in-flight calls on eviction, or never evict live-async requests.

### H1. Unbounded recursion in JSON decode → process crash
`src/ext/json_ext.cpp:15-61` (`yyjson_to_janet`) recurses per array/object with **no depth limit**, while the encoder guards at 128 (`:63-66`). A deeply nested JSON body returned by `http/request/send` (or a local dictionary file) overflows the stack. **Fix:** thread a `depth` parameter and reject >128 on decode too.

### H2. Unbounded, redirect-unsafe downloads in HTTP batches
`src/ext/http_batch_ext.cpp:149-167`. In output-path mode `CURLOPT_WRITEDATA` is set to a `FILE*` but no `WRITEFUNCTION` is installed, so libcurl's default writer runs with **no byte cap** and **no suppression of 3xx response bodies**. Contrast `http_ext.cpp:104-113` (2 GiB cap, skip 3xx bodies). A hostile CDN can fill the disk. `:152` also `create_directories()` on a script-derived path without containment, though `O_NOFOLLOW|O_EXCL` is used correctly for the file itself.

### H3. Child-process pipe hang deadlocks shutdown
`src/ext/proc_ext.cpp:166-232`, `:275-315`. The reader loop waits for EOF on both pipes. A child that forks a daemon inheriting stdout/stderr keeps the pipes open forever. `shutdown_proc_ext()` gives up after ~2 s (`:310-311`), then `App` calls `pool_.shutdown()` (`src/ui/app.cpp:213`) which **joins the still-blocked worker** → GUI freeze. **Fix:** `waitpid(WNOHANG)` in the poll loop and break when the direct child is reaped, or close read ends on escalation.

### H4. SSRF / local-file read in the Comix scraper
`tools/comix_scraper/comix.py:299-327`. `page["url"]` comes from a remote API response (`:294`) and is passed directly to `urllib.request.Request`/`urlopen` (`:321-322`). A hostile response can return `file:///etc/passwd` or `http://169.254.169.254/...`, and the contents are packaged into a CBZ handed to the user. No scheme/host allowlist, no redirect restriction. (Note: this tool is itself dead code — see D1 — so deleting it also removes the issue.)

### H5. Advertised TTS voice cloning is silently broken
`tools/verso_tts_baker/baker.py:57-62`: `normalize_voice()` maps **any** ID not in the two hard-coded catalogs to `"alba"`/`"Eleanor"`. It is applied to every cast voice at `:1052` and inside both synthesizers (`:932`, `:961`). Consequently `voices --preview-voice /path/clip.wav` (`:1634`) and `cast --set-voice Speaker=/path/clip.wav` (`:1432-1440`) can never do zero-shot cloning. **Fix:** allow allowlisted local paths / `safetensors` IDs through normalization.

### H6. Document identity is the path string, not the content
`tools/verso_tts_baker/baker.py:185-186` hashes `str(path.resolve())`. In-place edits keep the hash, so baked audio/spans are silently reused against changed text; renames invalidate all audio. The same mistake is mirrored in `runtime/storage.janet:88` and `runtime/library.janet:43` (`crypto/hash/xxhash path`). **Fix:** hash `(size, mtime_ns)` or a content digest, with a separate stable ID for rename resilience.

### H7. Robustness suite always reports success
`tests/test_robustness.sh:3` uses `set -uo pipefail` — **no `-e`**. Every `assert_no_crash` (`:53-68`) returns 1 on failure but no caller checks it; `:70` unconditionally prints `ALL ROBUSTNESS TESTS PASSED`. The daemon-readiness loop (`:34-37`) never verifies readiness, so a dead daemon makes every `ev` call time out while the script still exits 0. **Fix:** aggregate a `FAIL` flag and `exit $FAIL`.

### H8. Reload re-enables publisher CSS when custom CSS is empty
`src/doc/mupdf_doc.cpp:263-281`: `fz_set_use_document_css(ctx, use_doc_css)` is called **only inside** `if (user_css && *user_css)`. `set_epub_css_async()` (`:1348-1359`) correctly applies it unconditionally. If the user sets "ignore publisher CSS" with no custom CSS (the default binding value, `src/janet/bindings.cpp:1058`), a later reload builds a fresh context where MuPDF's default (`true`) wins, while `use_doc_css_` still says `false`. Layout, page count and rects then disagree with Janet-visible state. **Fix:** one-line move of `fz_set_use_document_css` outside the `if`; add a regression test.

### H9. Silent state corruption on rejected EPUB CSS rollback
`src/doc/mupdf_doc.cpp:1366-1368` discards the rollback call's result. If it throws, the live document keeps the rejected CSS while cached `user_css_`/layout state is restored. **Fix:** check the result and force a known-good reload on failure.

### H10. Yomitan SQLite errors ignored / success misreported
`src/ext/ocr_ext.cpp:343-354` (and the correctly-handled analogue at `src/ext/zip_ext.cpp:385-393`): `Database::exec()` results and error strings are discarded, then `JobRegistry::complete()` reports success even if FTS creation/inserts failed.

### H11. User `init.janet` option callbacks are suppressed at startup
`config.janet:67-72` suppresses `:on-change` callbacks while `config/loading-init` is true, and `init-user-config` (`init.janet:115-151`) only reapplies theme/view/overlay/magnifier/key-hints settings. The native setters attached to `:selection-color` (`:345-348`), `:hover-delay-ms` (`:349-350`), the three `:ocr-*` options (`:351-356`) and `:repl-height` (`:400`) are never reapplied; `config/reload` only patches `:repl-height` (`:687`). A user who writes `(set-opt :selection-color "#ff0000")` in their init file sees **no effect**. **Fix:** after evaluating user init, fire all on-change callbacks once with `loading-init` temporarily false, or add an explicit `sync-native-opts` mirroring the existing `sync-view-opts`.

### H12. REPL `:option` keyword completion is completely non-functional
`repl.janet:413-419` stores option keys as `(string okw)`, but Janet keyword strings omit the leading colon (verified in `third_party/janet/janet.c`). The completion prefix is `":th"` while the candidate is `"theme"`, so `string/has-prefix?` (`:428`) and `string/find` (`:430`) can never match. **Fix:** prefix `":"` when building `:sym` and the `seen` key.

---

## 3. Medium severity findings

### Bugs and robustness

- **M1. `extract_glossary_str()` length-cap underflow** — `src/ext/zip_ext.cpp:283-297`: `4096 - joined.size()` is `size_t`; once `joined` exceeds 4096 it underflows and `substr` appends the entire next part. A crafted ZIP can grow the field to the 256 MiB entry limit despite the nominal 4 KiB cap.
- **M2. NaN/overflow → UB in numeric casts** — `fuzzy_ext.cpp:151,212`; `audio_ext.cpp:145-152` (`std::clamp(NaN,...)` returns NaN to `ma_sound_set_pitch`) and `:323-329` (`llround(NaN)`); `discord_ext.cpp:460`; `img_ext.cpp:34-35`. `jhelp::bounded_number()` (`src/janet/helpers.hpp:23`) already exists but is not used here.
- **M3. `start_delay` stalls the whole batch and compounds on retries** — `http_batch_ext.cpp:325-327,389-392`: inline sleep up to 60 s before `curl_multi_perform`, re-applied per retry. Use absolute deadlines outside the poll loop.
- **M4. Missing OOM/null checks** — `img_ext.cpp:62-65,80-83`: `g_malloc()` result goes straight to `memcpy`; `gdk_memory_texture_new()` result goes straight to `App::register_texture()`.
- **M5. Two sources of truth for the Yomitan schema** — `zip_ext.cpp:398-425` duplicates `runtime/plugins/yomitan.janet:30-59` and omits `idx_yt_read_lo` (which `yomitan/preload-async` checks at `:21`). It works only because `init.janet:34` runs first.
- **M6. IP validity mismatch on open/reload** — `mupdf_doc.cpp:635` accepts `n_pages == 0`; both reload paths (`:691`, `:769`) reject it. Empty PDFs open but can never be reloaded.
- **M7. Scroll/click work on the UI thread** — `doc_view.cpp:772` (`links()` re-decodes links on every click), `:996,1029,1180` (stext built on first hover per page), `mupdf_doc.cpp:644-646` (loads every page at open). Visible hitches on large files.
- **M8. Every tile completion redraws every window** — `doc_view.cpp:546-548,673-675` → `App::redraw_buffer_panes(bid)`, which ignores `bid` (`app.cpp:670-674`) and calls `redraw_all_windows()`. Combined with M9 this is a redraw storm.
- **M9. CBZ tiles scale the whole image** — `cbz_doc.cpp:509-545` calls `gdk_pixbuf_scale_simple()` on the full page for every 2048² tile. Four tiles of a 4000×6000 comic scale four ~96 MB pixbufs instead of producing four ~16 MB tiles.
- **M10. Async generation/cache-clear window** — `cbz_doc.cpp:375-392`, `mupdf_doc.cpp:774-800,1354-1381`: state changes on the worker, tile cache cleared later on the main thread; intervening redraws render tiles that are immediately discarded.
- **M11. Clipboard holder leak** — `app.cpp:771-829`: `SyncClipboardHolder` is only deleted in `on_sync_clipboard_ready`; the 1 s deadline (`:791-798`) sets `cancelled` but never frees it.
- **M12. Toast weak-unref asymmetry** — `frame.cpp:1327-1353`: weak refs are added on both box and child (`:1376-1377`) but removed only if both are still non-null (`:1344-1346`); an early death of one leaves a weak-notify pointing at the `delete`d `ToastCleanup`.
- **M13. Duplicate size notifications** — `frame.cpp:518-521` connects the same handler to `notify::default-width` and `notify::default-height`, doubling a full pane redraw on resize.
- **M14. `check_status` ignores write failure** — `ipc.cpp:574-582`: `bool ok = write_all(...)` is only used to gate the drain loop; the function still prints "daemon running" and returns 0.
- **M15. `AnchoredPopover::is_selectable()` always false** — `popover.cpp:35` makes the label non-selectable and nothing ever sets it true; the Janet-visible `selectable` key (`bindings.cpp:2683`) is a constant lie.
- **M16. Unbounded regex search** — `mupdf_doc.cpp:1216-1227,1297-1306`: user regex over concatenated page text with no step/time budget; a catastrophic pattern pegs a worker forever and leaves the callback pending.
- **M17. Baker resource leaks and stale spans** — `baker.py:776` leaks an `httpx.Client`; `:1162,1293` never close PyMuPDF docs; nine `sqlite3` connections are unclosed; `:1011-1020` reuses spans based on list *length* only; `:1073-1144` concatenates audio at mixed sample rates, corrupting speed/pitch.
- **M18. Parameter injection in Comix API URLs** — `comix.py:158-172` builds query strings with `quote(..., safe="/?=&[]")`, leaving `&`/`=` literal; `parse_hid()`/`parse_chapter_id()` (`:201-212`) return unvalidated strings interpolated into paths.
- **M19. Temp/partial archive leaks** — `comix.py:310-344` has no `try/finally` around `mkdtemp()` and `.part.<pid>`.
- **M20. Flaky/blocking tests** — `test_portal_dbus.py:194-203` uses blocking `readline()` inside a deadline loop; `test_ipc_e2e.sh` has many `sleep`-based assertions (`:258-288,509-562,637-650`); `test_core.cpp` writes plain `bool`/vector flags from workers and polls them on the main thread (15 sites) — a real data race (UB).
- **M21. `span_id = -1` misattributed to span 1** — `baker.py:563-581`: `re.sub(r"[^0-9]", "", "-1")` yields `"1"`.
- **M22. WorkerPool's process-global stop flag** — `worker_pool.cpp:12-17,37,96`: `s_main_stopping` is static; constructing a second pool resets it, and shutting one pool blocks `post_main` for all. Safe today because there is a single `App`, but it is a latent hazard and an unnecessary global.

### Design / extensibility caveats

- **M23. `JobRegistry` is entirely dead and also runs on the wrong thread.** `sys/job/spawn` has zero call sites in `runtime/`, `tests/` or C++ string literals. `JobRegistry::spawn_janet_job()` (`jobs.cpp:122`) posts to `WorkerPool::post_main`, i.e. executes the "job" synchronously on the GTK main loop. The `on-job-done`/`on-job-error` hooks have no listeners anywhere. Delete the subsystem (see §6).
- **M24. Production binary ships a UI test harness.** `bindings.cpp:2466-2702` (237 LOC of `cfun_sim_*`) plus `Frame::simulate_*` and `doc_view` sim entry points (~450-550 LOC total) exist only for shell E2E tests. Gating behind a build flag would shrink the shipped binary; moving them to a test-only translation unit would also shrink source.
- **M25. Nine near-identical async wrappers.** `img`, `zip`, `zip_write`, `ocr`, `audio`, `discord`, `proc`, `portal`, `http` each re-implement "store callback id → post background → post main → take callback → pcall → complete/fail". A single `AsyncJob<Result>` template would remove several hundred LOC, but that is a redesign, not a pure trim (not counted in §6).
- **M26. Extension registration is centralized (good), but adding an extension touches four files** — `CMakeLists.txt`, `bindings.cpp` registration list, `extensions.hpp` (shutdown), and `runtime/init.janet`. A self-registering registry or a single manifest would improve extensibility.
- **M27. Fragile cross-TU cfun** — `hash_ext.cpp:239-240` declares `cfun_crypto_sha256_file` implemented in `crypto_ext.cpp:39-71` via `extern "C"`, purely to register it from a different file. The feature is unused anyway (D4).
- **M28. Extensible config surface broken by the staged CSS refactor.** `config/build-theme-css` (`runtime/config.janet:139-185`) now emits only custom properties; structural CSS moved to `src/ui/theme.css`. But `:ui-font-size-title`, `:ui-font-size-body`, `:ui-font-size-mono`, `:ui-font-size-log`, `:ui-bar-height`, `:ui-padding-scale` (defopts at `:361-372`) are no longer read by any code, and `theme.css` hardcodes `14.5px`, `13.5px`, `12.5px`, `16px`, `28px`, `4px 12px` respectively. Six advertised options silently stopped working. Also, audio-bar rounding and the hardcoded dark audio palette were replaced by palette-derived values, and `frame.cpp:349` now compensates with a magic `gtk_widget_set_margin_bottom(audio_bar_, 52)`.
- **M29. Hand-rolled layout serialization/undo** — `pane.cpp:168-257` (`LayoutSnap`, 32-deep stacks) rebuilds the whole GTK widget tree to undo a split/close. Remembering pane↔buffer assignments would be roughly a third of the code.
- **M30. `destroy_buffer` holds policy in C++** — `app.cpp:602-645` (`buf/replacement` hook + `buf/on-last-closed` special case + C++ `candidates.front()` fallback) contradicts the otherwise consistent "C++ owns primitives, Janet owns policy" split.
- **M31. Commentary drift** — `app.cpp:137` tells users to use `-q / --no-init-file`, flags that do not exist (`main.cpp:49-64`); `--debug-init` is parsed, forwarded and exposed via `sys/cli/opts` but never read (A1 in UI pass); `comix.py:10` documents a `--json` flag that argparse does not define; `test_core.cpp:371` claims to test Calibre ingestion in a function that never calls Calibre.

### Janet runtime specifics

- **M32. Documented `:startup-view :calibre` is unimplemented** — `config.janet:383` advertises `:welcome, :library, :calibre, :session`; `init.janet:75-93` only branches on `:session` and `:library`, so `:calibre` silently falls through to welcome. `ui.janet:212` even checks for a `*Calibre*` buffer that can never exist. Implement it or drop the value from the docs/template.
- **M33. Session restore ignores the saved current frame** — `session.janet:24` writes `:current-frame`, but `session/restore` unconditionally focuses `(first (frame/window/list))` (`:113-114`). With multiple frames, the wrong window is focused. The field has no reader anywhere.
- **M34. Search/TOC cancel loses the original Y offset** — `completion.janet:390,481` bind `orig-y`, but the `:on-close` handlers (`:454-461,509-511`) only restore the page; `orig-y` is never read. The same pattern in `open-buffer-picker` (`:159,175-177`) does use `orig-bid` correctly, so this is an oversight.
- **M35. `yomitan/preload-async` is synchronous** — `yomitan.janet:11-25` runs up to six synchronous `db/sql/query` calls, and `init.janet:104-110` invokes it directly on `:on-daemon-start`, blocking startup. Also notable: the obvious "fix" (moving it to `sys/job/spawn`) would revive the dead subsystem of M23/D2 — that subsystem is dead for a reason; prefer a single combined query on a worker.
- **M36. FTS index rewritten on every page turn** — `storage/save-session` (`:111-129`) always calls `upsert-library-book` with empty metadata, which deletes and reinserts the `library_fts` row (`:92-109`); the hook is debounced only 300 ms (`:268-277`). Guard the FTS update on metadata change or move it to `library/refresh`.
- **M37. Hook dispatch caveats** — `hooks.janet:66-75` logs filter-hook errors but silently keeps the stale accumulator; `matching-entries` (`:42-49`) derives a buffer id only from the first argument, so buffer-scoped modeline filters (cf. `ui.janet:258`) can never match. Latent today (no such hooks registered), but fragile.
- **M38. Flat namespace and triple key-binding sources** — all 24 runtime modules are imported with `:prefix ""` (`init.janet:3-25`), putting ~120 public symbols in one env alongside generic REPL helpers (`state/current`, `db/tables`, `buf/find`, `session/dump`, `log/tail`). Bindings are expressed in keymap tables, `*key-hint` strings and `dyn` fallbacks — three parallel sources of truth. This is the main extensibility liability of the runtime.
- **M39. TTS state machine over-engineering** — `plugins/tts.janet:19-22` uses a 20-field mutable global with three flags (`:bar-visible`, `:bar-user-hidden`, `:zen-saved-bar`) to encode one concept. It works but is hard to reason about and modify safely.

---

## 4. Dead code (verified by repo-wide search)

**Status (final):** all Tier-A deletions below were already landed in the consolidation commits. `tools/comix_scraper/` was KEPT per the user's explicit instruction (it is a maintained standalone tool, not dead code). `src/core/jobs.*` and `sys/job/spawn` were also KEPT per the user's instruction to keep the job system (the `async_job` helper uses `JobRegistry` for completion/fail tracking). `fuzzy/filter`, `crypto/hash/sha256-file`, `quickmarks`, dead config options and the unused cfuns are gone; the remaining references are only test comments asserting their absence. `img/texture/load` became live when the native canvas lens landed. The table below is retained as the historical audit record.

| ID | Item | Location | Evidence |
|---|---|---|---|
| D1 | **Whole `tools/comix_scraper/`** (`comix.py` 415 + `keyderive.py` 191) | — | Zero references from `runtime/`, `src/`, build files, flake or README. `runtime/plugins/comix.janet:133-436` reimplements the key derivation independently. |
| D2 | **Job registry subsystem** | `src/core/jobs.{cpp,hpp}` (229 LOC), `bindings.cpp:2261-2275`, `jobs.cpp:99-117` helpers | No `sys/job/*` or `on-job-*` reference anywhere in runtime/tests. |
| D3 | `fuzzy/filter/apply` and its matcher | `fuzzy_ext.cpp:15-23,31-88,134-191,316-319` | Only `tests/test_core.cpp:94`. |
| D4 | `crypto/hash/sha256-file` (+ cross-TU bridge) | `crypto_ext.cpp:17-26,39-71`, `hash_ext.cpp:239-240,273-275` | No references anywhere. |
| D5 | `audio/playback/available?` + side-effecting `is_ready()` | `audio_ext.cpp:182-185,360-365,377` | No references anywhere. |
| D6 | `portal/backend/discover`, `portal/file/spec` | `portal_ext.cpp:585-611,703-717,722-723` | Test-only or unreferenced. |
| D7 | `img/texture/load`, `ocr/image/run` | `img_ext.cpp:17-100`; `ocr_ext.cpp:239-296` | Test-only; runtime uses `doc/region/render`. |
| D8 | `zip/archive/list` + `zip/entry/read` and pure-Janet `yomitan/import-zip` | `zip_ext.cpp:80-228`; `yomitan.janet:68-110` | Janet importer only used by `tests/test_core.cpp:596`; duplicates the C++ importer synchronously and without zip-bomb limits. |
| D9 | Six unused sim cfuns | `bindings.cpp:2484-2544,2564-2610,2645-2689` (`test/input/click`, `test/view/zoom-at`, `test/repl/state`, `test/overlay/state`, `test/popover/state`, `test/input/drag-region`) | No call sites in any runtime, test or shell script (verified with `test/sim` / `test/input` greps). |
| D10 | Seven unused native cfuns | `frame/fullscreen/active?`, `pane/ratio/set`, `buf/keymap/set`, `canvas/input/on-click`, `canvas/input/on-hover`, `ui/notification/toast`, `sys/stderr/write` (`bindings.cpp:2714,2735,2752,2807-2808,2926,2953`) | No call sites outside their own registration arrays. |
| D11 | `App::run_startup_scripts()` + `AppLaunchOpts::eval_expr/load_files` on the daemon side | `app.cpp:52-71`, `app.hpp:38-39` | `-l/-e` are delivered via IPC payload (`ipc.cpp:464-479`); the daemon's copies are always empty. |
| D12 | `--debug-init` plumbing | `main.cpp:57,98-99,127`, `app.hpp:36`, `bindings.cpp:2299` | No consumer. |
| D13 | Quickmarks table + `storage/set-quickmark`/`get-quickmark` | `storage.janet:47-53,184-195` | Zero callers. |
| D14 | Nine dead config options | `config.janet:349-355,361-372` + commented samples | `:hover-delay-ms`, `:ocr-*`, `:ui-font-size-title/body/mono`, `:ui-padding-scale`, `:ui-bar-height` (see M28). |
| D15 | `CachedDisplayList::mediabox` + `out_mb` plumbing | `mupdf_doc.hpp:131`, `mupdf_doc.cpp:201,225,918-922` | Written, never read. |
| D16 | Misc | `App::notify` alias (`app.hpp:140`), unused `<cstring>` in `app.cpp:16` and `mupdf_doc.cpp:8`, local `sync-zoom` (`storage.janet:256`), cbz `__MACOSX` redundant clause (`cbz_doc.cpp:75`), three dead CSS classes (`theme.css:35,39,51`), `zip_write` `(void)owned`/one-shot `call_main()` | grep-verified. |
| D17 | Unreferenced baker subcommands | `baker.py:1291-1329` (`chapters`, `book`), `:1384-1464` (`cast`), `:1548-1579` (`play`) | `runtime/plugins/tts.janet:536-577` invokes only `rebake`, `recast`, `inspect`, `export`, `voices`, `status`, `library`, `doctor`, `clear` and manifest mode. These are plausible user-facing CLIs — confirm with maintainers before deleting. |
| D18 | REPL convenience helpers | `repl.janet:468-540` (23 `defn`s, ~73 LOC) | No call sites, but they are *interactively typed* in the REPL, so likely intentional API. Listed for review, not recommended for deletion without user input. |
| D19 | Additional dead Janet surface | `theme/toggle`+`theme/rotate` (28 LOC, `config.janet:230-255`); `calibre/group-by-series`/`format-book-title`/`format-series-index` (30 LOC, `plugins/calibre.janet:65-94`); `hook/remove` (9, `hooks.janet:25-33`); `bind-overlay` and `modes/pre-key-hooks`/`key-interceptor` (9, `modes.janet`); `config/last-css` (2); `analytics/avg-sec-per-page` (10); unbound commands `discord/show-status`, `completion/cycle-meta`, `ui/toggle-headerline`, `ui/toggle-statusline`, `log/clear-all` (21); dead locals `orig-y`×2, `:current-frame` | Test-only or no callers; ~110 LOC unique after excluding D13/D14/D18. |

---

## 5. Redundancy and simplification

**Status (final):** the duplication items below were largely resolved — HTTP was unified into `http_common.hpp`, the two tile caches were shared into `doc/tile_cache.hpp`, doc small helpers moved to `doc_backend.hpp`, UI `hook/run` and adjustment clamping were factored, Janet helper duplication (`pango-escape`, `expand-home`, `mkdir-p`, colour validation) was routed through `util/*`, and a ~11.8% behavior-preserving trim landed in `f9ba265`. Remaining: no standalone `theme/color` module, modeline providers still per-BufType, and the deferred search/list-widget unification. See §12 for the verified final state and the compaction verification note.

| Area | Details | Est. LOC |
|---|---|---:|
| Two HTTP implementations | `random_hex`, `header_cb`, header-table parsing, curl setup, method/body setup, part-file creation, response-table building duplicated between `http_ext.cpp` and `http_batch_ext.cpp` (~88 duplicated lines); shared `http_common.hpp` nets ~65 saved. | 65 |
| Tile caches in two backends | `clear_tiles`, `evict_tiles_if_needed`, `get_or_request_tile`, members and callbacks duplicated in `cbz_doc.cpp` and `mupdf_doc.cpp` (~306 → ~150). | 155 |
| Sync/async reload | `mupdf_doc.cpp:650-725` vs `:727-804`; one `prepare_reload()` returning context/doc/rects/title/meta. | 60 |
| MuPDF safe-wrapper boilerplate | 18 `[[gnu::noinline]]` wrappers (`mupdf_doc.cpp:17-372`, 356 LOC) → generic `fz_call()` + typed helpers. Higher risk (longjmp rules). | ~140 |
| Doc small helpers | `bounded_dim` ×3, `finite_clamp` ×2, `ascii_lower` ×2, recolor math ×2, viewport fallback ×2. | 52 |
| UI `hook/run` boilerplate | `app.cpp:73-85,682-709`; `frame.cpp:1849-1945`; `canvas_view.cpp:178-189`; `doc_view.cpp:209,291,762,805,1185` — add `JanetVm::call_global()`. | 120-150 |
| UI adjustment clamping | 8 copies across `frame.cpp`, `overlay.cpp`, `popover.cpp`, `list_view.cpp`. | 60 |
| UI key-name tables | `frame.cpp:40-101` and `:170-213` encode the same 14 names in two directions. | 45 |
| Overlay child positioning / open-mode matrix | `frame.cpp:572-659`; `overlay.cpp:122-256`. | 70 |
| UI misc | `build_ui` helpers, title assignment, symbol predicate, click handlers, `OverlayMode`↔string table. | ~80 |
| Test surfaces | Version-tagged Janet assertion blocks duplicated between `test_core.cpp:532-756` and `test_ipc_e2e.sh:397-506,864-891`; two loopback HTTP mocks in `test_core.cpp`; repeated `var → callback → pump_until → eval` pattern at 15 sites. | ~250 |
| Baker | `book`/`rebake` option sets duplicated (~40 LOC); `strict` flag plumbed through 3 layers but never used (~20); overlapping stopword/catalog tables. | ~70 |
| Portal URI processing | `portal_ext.cpp:172-195` vs `:357-382`. | 25 |
| OCR word extraction / `to_hex` / audio position | `ocr_ext.cpp:81-97,268-278`; `crypto_ext.cpp:17-26` vs `hash_ext.cpp:100-109`; `audio_ext.cpp:128-138,157-165`. | 31 |
| Janet helper duplication | 8× `pango-escape` (~35), 5× `expand-home` (~16), 5× `mkdir-p` (~25), 3× colour validation (~15), 5× `ensure-buffer` (~30) — total ~121 LOC, ~90 net saved. | 90 |
| Janet keymaps / key hints | CARET vs VISUAL maps (~12), `recolor-dark` vs `recolor-sepia` (~18), manual `commands/set-key-hint` block duplicating leader-map (~18). | 48 |
| Janet init template | `config.janet:507-644` repeats every option name/doc as commented `set-opt` lines; generate from `config/options` (~100, optional/riskier). | 100 |

Not counted above (would inflate the estimate without real deletion): `#ifdef`-gating the sim harness (§M24), and the generic `AsyncJob<Result>` redesign (§M25).

---

## 6. Code-shaving plan (≥8% of LOC)

All figures are conservative, de-duplicated estimates of **source LOC removed** (not merely compiled out). "Tier A" is deletion of unreferenced code; "Tier B" is behaviour-preserving factoring.

| # | Change | LOC saved |
|---:|---|---:|
| A1 | Delete `tools/comix_scraper/` (D1) | 606 |
| A2 | Delete `JobRegistry` subsystem + `sys/job/spawn` binding (D2) | 245 |
| A3 | Delete unused ext features: fuzzy matcher, sha256-file, audio availability, portal spec/discover, img texture load, OCR image run, zip list/read + Janet importer (D3-D8) | 592 |
| A4 | Delete unused native cfuns (D9, D10) — excludes the job binding already in A2 | 150 |
| A5 | Delete dead config options + commented cheat-sheet (D14, and the 50-line sample block at `config.janet:595-644`) | 80 |
| A6 | Misc dead code: quickmarks, `run_startup_scripts` + fields, `--debug-init`, dead CSS/includes, `mediabox` plumbing, sync-zoom, aliases (D11,D12,D13,D15,D16) | 90 |
| A7 | Additional dead Janet surface (D19) | 110 |
| | **Tier A subtotal** | **1,873** |
| B1 | Doc: shared tile cache (155) + reload dedup (60) + small helpers (52) + default async stubs (24) | 291 |
| B2 | UI: `call_global` (135) + adjustment helper (60) + key tables (45) + overlay helpers (70) + misc UI factoring (80) | 390 |
| B3 | HTTP: shared `http_common.hpp` | 65 |
| B4 | Test-suite dedup (shared Janet fixtures, single mock server, table-driven robustness script) | 250 |
| B5 | Baker: shared command options, remove `strict` plumbing, table-driven catalogs | 70 |
| B6 | Portal URI helper + OCR/`to_hex` helpers | 56 |
| B7 | Janet helper/keymap factoring (`pango-escape`, `expand-home`, `mkdir-p`, colour validation, `ensure-buffer`, CARET/VISUAL maps, key-hint generation) | 138 |
| | **Tier B subtotal** | **1,260** |
| | **Grand total** | **3,133 ≈ 8.7%** |

With the higher end of the factoring estimates (the subsystem passes give 440 for doc and 900-1,050 for UI), and optionally generating the 100-line init template from the options registry, the realistic ceiling is ~3,400 LOC ≈ **9.5%**.

**Ordering advice:** A1-A7 first — they are pure deletions with no behavioural risk and already get you to 5.2%. Then B2/B4/B7, which pay back immediately in maintenance. B1 (tile cache) should be paired with fixes M8/M9 because the duplication is why those bugs exist in two places.

**Deleting features vs. trimming code:** Every item in the table above is unreferenced code or internal refactoring. Two *additional* candidates — D17 (unreferenced baker CLI subcommands, ~150 LOC) and D18 (REPL convenience helpers, ~73 LOC) — would remove user-visible surface and should be confirmed with maintainers before being counted; they are deliberately excluded from the total.

---

## 7. Caveats and limitations

- This is a **static audit**. No runtime profiling, fuzzing, sanitizer run or full E2E suite was performed; the build directory was already built (`ninja: no work to do`) and I did not alter it.
- "Dead" means *no literal reference found* in `src/`, `runtime/`, `tests/`, `tools/` or build files. Dynamic dispatch via computed Janet symbols cannot be fully excluded; I checked the obvious string-building sites (`ipc.cpp`, `jobs.cpp`, `tts.janet`) explicitly. Items in §4 that are plausibly interactive API (D17, D18) are flagged for confirmation rather than asserted.
- LOC savings are engineering estimates from the cited line ranges, not measured diffs. Overlaps between subsystem reports were removed manually; the totals in §6 do not double-count.
- The `src/ui` CSS split and `runtime/config.janet` edits were in flight during the audit and landed as commit `b61ddb2` midway through. M28/M37 describe the state as audited; the options may be intentionally deprecated rather than accidentally broken.
- I did not read `HANDBOOK.md` at any point, and no finding relies on it.
- **Post-audit implementation note (not a finding):** the findings below deliberately describe the tree as audited. Since then the option surface has been reorganized into hierarchical groups (`config/defgroup`, compound keys such as `:theme/name` and `:ui/typography/size-text`, with no flat aliases), keys now go through the single `input/handle` dispatcher, the REPL is a per-buffer `LispReadReplView` backed by `EditorModel`, and `src/ext/async_job.hpp` and `runtime/history.janet` have landed. Option names such as `:selection-color`, `:ui-font-size-*` and `:repl-height` in H11/M28/D14 are audit-time names; their current keys are `:theme/selection-color`, `:ui/typography/size-*` and `:repl/height`. See §§8–10 for consolidation status; no finding above has been rewritten.

---

## 8. Future consolidation plan — history

At audit time history was seven unrelated mechanisms: REPL command history (C++ vector in `Frame` + SQLite `repl_history` + Janet array), REPL transcript (frame-level `GtkTextBuffer`), overlay/eval history (C++ vector in `OverlayPanel`), completion frecency (`completion_history` table), recent documents (`documents` + `sessions` tables), jump list (Janet `jump/stacks`), and sessions/bookmarks/clipboard ring/analytics (separate SQLite tables). Layout undo/redo is C++ widget-snapshot state and should stay separate.

1. Add `runtime/history.janet`: one API — `history/push`, `history/list`, `history/prev`, `history/next`, `history/cursor`, `history/clear` — with domain keys `:repl :overlay :completion :recent :jump :search :clipboard`.
2. Migrate REPL: retire the legacy `repl_history` table and DB→Janet→C++ triple copy; `repl/history/*` become thin wrappers over `history/*`; `repl/record-command` calls `history/push :repl`.
3. Migrate overlay: delete `OverlayPanel::history_*` fields and the `overlay/history/prev|next` cfuns; overlay keymaps call `(history/prev :overlay)` / `(history/next :overlay)`.
4. Migrate jump list: replace `jump/stacks` with domain `:jump`, keeping `jump/back|forward` working.
5. Unify frecency + recents into one `history_events(domain, item_key, payload, use_count, last_used, created_at)` table with a primary key on `(domain, item_key)`.
6. Keep structurally different stores separate for now: `workspace_sessions`, `bookmarks`, `clipboard_ring`, `page_events`, `book_stats`.
7. Keep pane layout undo/redo in C++.
8. Estimated size: ~200 LOC new module + migration, ~250 LOC changed, ~150 LOC removed; net ~+150 LOC but one coherent abstraction and one test target.

**Implementation status (post-audit):** all of items 1–5 have landed. History is now fully consolidated through `runtime/history.janet` (imported by `runtime/init.janet`) and the single `history_events(domain, item_key, payload, use_count, last_used, created_at)` table, which backs `:repl`, `:overlay`, `:completion`, `:recent`, `:jump`, `:search` and `:clipboard`. The no-op `history/init-schema` and `repl/init-schema` hooks are gone; schema registration happens at import time via `schema/register :history` (DDL plus a one-shot `migrate-legacy!` recorded in the shared `schema_migrations` ledger). Legacy `repl_history` and `completion_history` rows are migrated on first import and there are no remaining writers for either table, so item 2's table retirement is complete. `repl/record-command` calls `history/push :repl`; jump/back-forward, completion, recents and clipboard call sites use `history/push`, `history/list` and `history/recent`; and `repl/history/*` are thin compatibility wrappers over the shared service. The legacy C++ history vectors are retired — `Frame::repl_cmd_history()` and the `OverlayPanel` history fields are gone, leaving C++ only the pure UI accessors (`repl/history/text`, `repl/history/clear`) plus the per-buffer `EditorModel` input-history vector behind `editor/history/push|move`.

### 9. High-value consolidation (low risk)

1. **Async wrapper duplication (C++):** `img`, `zip`, `zip_write`, `ocr`, `audio`, `discord`, `proc`, `portal`, `http` all repeat store-callback → `post_background` → `post_main` → take-callback → `pcall` → `JobRegistry::complete/fail`. One `AsyncJob<Result>` helper with a typed `result_to_janet` callback removes ~300–500 LOC and a class of callback-lifetime bugs.
2. **Schema registration (Janet):** replace per-module `init-schema` calls from `init.janet` with `(storage/register-schema domain ddl migration-fn)` plus a `schema_migrations` table. ~60–100 LOC; removes ordering dependencies.
3. **Key-hint generation (Janet):** derive all hints from mode/keymap tables; delete the manual leader-map hint block. ~50–80 LOC; removes binding/display drift.
4. **Color/theme helpers:** unify `theme/palette`, `config/color-keys`, `util/valid-css-color`, `valid-hex6` in `vim.janet`, `css-font-stack` and C++ `parse_color_or` into one `theme/color` module plus one C++ `parse_color`. ~60–100 LOC.

**Implementation status (post-audit):** item 1 is implemented via `asyncjob::async_job<Result>` in `src/ext/async_job.hpp`, covering `http` and `http_batch` (both through `src/ext/http_common.hpp`), `img`, `ocr`, `zip`, `zip_write` and `discord`. `audio`, `proc` and `portal` were investigated and intentionally keep bespoke paths: `audio` is a long-lived miniaudio playback engine with audio-thread end callbacks and a generation guard, `proc` streams child stdout/stderr through pipes and `poll()` with incremental `on-line` callbacks, and `portal` is a GLib/GDBus state machine (async callbacks, `g_source` timeouts, `g_spawn` fallback) — none can adopt a one-shot job helper without changing behavior. Item 2 has landed: `schema/register` (publicly `storage/register-schema`) applies idempotent DDL from a single `schema_migrations` ledger and runs one-shot migrations; modules register at import time and `init.janet` no longer sequences `init-schema` calls. Item 3 is implemented in `input/handle`, whose prefix-hint popup derives labels from the overlay/mode/global keymaps (preferring the shared VISUAL keymap). Item 4 is partly addressed: `config/defgroup` group specs (`:css` maps, `:derive`, per-option `:css-format`), `config/build-theme-css` and `util/valid-css-color` cover the Janet side, and C++ now has one `parse_color` in `src/ui/color.hpp`, but there is still no standalone `theme/color` module.

### 10. Medium-value consolidation (medium risk)

1. **Open-path unification:** `verso/open-path`, `ipc/open-files`, `file/open-portal`, `file/open-browser` and completion pickers → one `(open/resolve path opts)` in Janet; C++ supplies primitives only. ~80–120 LOC.
2. **Selection abstraction:** caret/visual, REPL visual, list selection, gallery visual and overlay selection all track `{:anchor :cursor}` separately; one `selection/*` domain completes the `input` + `history` + `selection` state-service trio. ~100–150 LOC.
3. **Modeline/headerline providers:** replace `ui/refresh-chrome`'s per-`BufType` branches with provider functions returning `{:left :center :right :markup}` through one composition pipeline. ~80 LOC.
4. **Clipboard:** `input/clipboard/set|get`, `clipboard_ring`, yank history and `storage/ring/*` → one `clipboard/*` API with a ring backend. ~60 LOC.

**Implementation status (post-audit):** items 1, 2 and 4 have landed. `runtime/open.janet` provides `open/resolve` as the single path-opening policy entry point, with native cfuns left as primitives and kind handlers registered for document/directory/image/library. `runtime/selection.janet` provides one `{:anchor :cursor}` state service (`:caret`, `:mouse`, `:overlay`, `:repl`, `:log`, `:library`, `:gallery` and `:image` domains, with legacy names kept as the real backing stores) and the shared `selection/visual-keymap`. `runtime/clipboard.janet` unifies system clipboard access with the persistent ring (`clipboard/set|get|copy`, `clipboard/ring/record|list`) over the `input/clipboard/*` and `storage/ring/*` primitives. Item 3 is partly landed: `ui/register-modeline-provider` and `ui/register-modeline-segment-provider` now feed one `ui/refresh-chrome` composition pipeline (base provider → segment providers → `:modeline-format` → `:filter-modeline` hooks), but providers remain keyed per BufType rather than a source-agnostic interface. The other related consolidations that landed are the unified `input/handle` dispatcher, the per-buffer `EditorModel`/`LispReadReplView` REPL path, hierarchical `config/defgroup` options, and the §8 history service.

### 11. Deferred but worth adding

1. **Search unification:** document text search, `text/search/*`, completion's orderless ranking, OCR FTS5 and bookmark/library filters are five search implementations. A `search/*` interface over sources (document, editor, FTS, list items) gives one ranking/counting/navigation contract. ~200+ LOC and user-visible, so it is a project of its own rather than a cleanup.
2. **Two list widgets:** `OverlayPanel` uses `GtkListBox` + a which-key `GtkFlowBox`, while `LispReadListView` uses `GtkListView`/`GtkGridView`/sectioned `GtkFlowBox`. Unifying them would give one item contract, one async thumbnail loader with generation guards, one keyboard/selection model, and one grid/list layout implementation — so features like visual selection or image-copy work identically in pickers and gallery buffers. High regression risk; treat as a deliberate UI rewrite, not a trim.

Document-backend sharing is intentionally not proposed: the remaining MuPDF/CBZ overlap is small and correctness-sensitive (MuPDF exceptions, GLib object lifetimes).

Recommended order after the input redesign: High-value 1 → 2 → 3 → 4, then Medium-value 1 → 2 → 3 → 4.

---

## 12. Post-audit consolidation status (final)

The pending work described above has since landed (notably in commit `1c57ac2`, "stopgap consolidation"). Verified highlights:

- **HTTP unification:** `src/ext/http_common.hpp` owns the shared curl/write callbacks, response marshalling and `asyncjob` plumbing; `http_ext.cpp` (`launch_single`) and `http_batch_ext.cpp` (`launch_batch`) are thin binding layers over it.
- **Document backends:** CBZ and MuPDF now share `doc/doc_backend.hpp` (`IDocBackend`, `commit_doc_reload`, `doc_reload_async`) and `doc/tile_cache.hpp`. Async reload uses a monotonic request ticket (`claim_reload_seq` / `is_latest_reload_seq`) plus layout-generation checks so stale off-thread results and tiles are discarded before install.
- **Visual mode everywhere:** one `selection/visual-keymap` and `:visual-mode` now serve documents, REPL, library, log and gallery/image buffers (`:repl-visual-mode` / `:gallery-visual-mode` survive only as legacy aliases), and `input/handle` prefers the shared VISUAL keymap when resolving a bound key.
- **Image viewer:** nsxiv conventions (`n`/`SPC`/`Right` next, `p`/`Left` prev, `q`/`ESC` back, `+`/`-` zoom, `0` fit) alongside pan/zoom/fullscreen/visual/OCR commands; native canvas primitives (`canvas/view/size`, `canvas/pointer`, `[:image-region ...]`, `[:circle-clip ...]`, `[:pop]`, `canvas/render/draw`) landed in `src/ui/buffer.cpp` and the Janet bindings.
- **Real-input harnesses:** `tests/test_ui_real.sh` and `tests/test_ui_visual_nsxiv.sh` drive the focused window with actual `wtype` keystrokes and verify state via IPC plus per-frame `test/frame/screenshot` captures, rather than simulated dispatch keys.

Known remaining limitations: there is still no standalone `theme/color` module (Janet color handling stays in `config/defgroup` / `config/build-theme-css` / `util/valid-css-color`, although C++ has a single `parse_color`); modeline providers are composed through one pipeline but are still registered per BufType; and the circular magnifier lens remains a keyboard-driven masked crop (`h/l/j/k` to move focus, `+/-` to zoom) rather than a free pointer-driven lens.

**Compaction verification note:** The 11.8% trim in commit `f9ba265` combined pure layout compaction (token-identical for `src/janet/bindings.cpp` and the layout-only reflows, which make up most of the touched files) with a few small behavior-preserving factorings: `src/ui/frame.cpp` gained the `make_ellipsized_label` / vertical-scroller helpers and `src/doc/mupdf_doc.cpp` gained the `fz_value_safe` / `fz_void_safe` wrappers. Those two files are **not** token-identical to the pre-trim commit (`f9ba265^`), so the commit message's blanket claim that "`git diff --word-diff` shows no token changes for the compaction passes" is inaccurate for them. A reusable token-level checker now exists at `tests/check_token_stability.sh` (usage: `bash tests/check_token_stability.sh <file> <git-ref>`); it strips whitespace and comments while preserving literal contents and prints `TOKEN-IDENTICAL`/`TOKEN-DIFF` with the first differing token (exit 0/1). It is wired into CTest as `verso_token_stability_buffer` and `verso_token_stability_vm`, which assert that `src/ui/buffer.cpp` and `src/janet/vm.cpp` stay token-identical to the pre-trim commit so a future token-level change is caught automatically. (`bindings.cpp` was also token-identical at trim time, but later intentional helper consolidation — `frame_arg`/`opt_callback`/`make_id_array` — changed it, so it is no longer a valid guard target.) Verified: `src/ui/buffer.cpp` and `src/janet/vm.cpp` vs `f9ba265^` → `TOKEN-IDENTICAL` (exit 0); `src/ui/frame.cpp` vs `f9ba265^` → `TOKEN-DIFF` at token 548 (exit 1). Other small helper extractions in the same commit (e.g. `src/doc/cbz_doc.cpp`) are likewise token diffs, so "token-identical" holds only for the pure-layout subset, not for every file in the trim.
