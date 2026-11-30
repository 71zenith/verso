#!/usr/bin/env bash
# tests/test_commands_c.sh — behavioral IPC assertions for the remaining
# S/N commands not covered by the other harnesses.
#
# Y COVERAGE (real IPC socket; no wtype / compositor interaction):
#   1. image/fullscreen-toggle — open the image viewer, read the :fullscreen
#      flag from (frame/chrome/state), run the command twice and assert the
#      flag flips false -> true -> false. This closes the gap that previously
#      forced tests/test_ui_visual_nsxiv.sh to skip the flag assertion: the
#      getter now exists (src/janet/bindings.cpp:161), so no skip is needed.
#
# DOCUMENTED SKIPS (no duplicate assertions here):
#   - ocr/run-region, interactive drag branch: headless IPC cannot drag a
#     pointer across a page; the explicit page/bbox branch is already asserted
#     behaviorally in tests/test_ipc_e2e.sh section 17d.
#   - comix/search: its first picker intentionally opens with :items @[] and
#     the result items arrive only from the signed live comix.to API. Both
#     comix/api-base and comix/key-cache-file are module constants that cannot
#     be `set` from IPC ("cannot set constant"), so a deterministic mock API
#     is not injectable without editing runtime (this file is the only
#     writable path). tests/test_pickers_grid.sh and tests/test_portal_dbus.py
#     cover other pickers / the D-Bus file portal, not this signed API flow.
#   - theme/select: behavioral coverage is owned by the other agent's section
#     18 harness; tests/test_ipc_e2e.sh only asserts registry/key presence via
#     tests/fixtures/v04_command_surface.janet. Skipped to avoid duplication.
#   - log/close, log/point-copy, log/visual-copy: already asserted in
#     tests/test_ipc_e2e.sh sections 17e/17f/17g.
# Parameters below are consumed by ipc_harness_common.sh when sourced.
# shellcheck disable=SC2034
UI_IPC_TAG="cmds-c"
UI_IPC_REPORT_NAME="test_commands_c.sh"
UI_IPC_WITH_IMG_DIR=1
UI_IPC_SHOW_SKIPPED=1
UI_IPC_COVERAGE_LINE="image/fullscreen-toggle"
source "$(dirname "${BASH_SOURCE[0]}")/ipc_harness_common.sh"

PNG="$FIXTURES/sample.png"

# ---------------------------------------------------------------------------
# preflight + startup
# ---------------------------------------------------------------------------
for _ in $(seq 1 120); do
    [[ -x "$BIN" ]] && "$BIN" --version >/dev/null 2>&1 && break
    sleep 0.5
done
[[ -x "$BIN" ]] || fail "verso binary not executable: $BIN"
[[ -f "$PNG" ]] || fail "missing fixture: $PNG"
cp "$PNG" "$IMG_DIR/a.png"
cp "$PNG" "$IMG_DIR/b.jpg"
start_daemon
ev '(ipc/open-default)' >/dev/null
[[ "$(raw_ev true 2>/dev/null)" == "true" ]] || fail "IPC not answering after startup"
note "daemon pid=$DAEMON_PID socket=$SOCK tmp=$TMP_ROOT"

require_cmd image/fullscreen-toggle || true
require_cmd image/open || true

# Document the skipped items in the live report as well as in the header.
skip "ocr/run-region interactive drag: headless IPC has no pointer drag; explicit page/bbox branch covered in test_ipc_e2e.sh section 17d"
skip "comix/search: typed-query picker with signed live comix.to API; api-base/key-cache-file are IPC constants, so no deterministic mock is injectable; other picker/portal harnesses do not cover it"
skip "theme/select: behavioral coverage owned by another agent's section 18 harness; skipped to avoid duplication"
skip "log/close, log/point-copy, log/visual-copy: covered in test_ipc_e2e.sh sections 17e/17f/17g"

# ---------------------------------------------------------------------------
# 1. image/fullscreen-toggle — assert the native chrome flag flips twice.
# ---------------------------------------------------------------------------
note "=== 1. image/fullscreen-toggle ==="

# Open a real image viewer (directory -> gallery, then the full image canvas).
IMG_BID=$(ev "(image/open \"$IMG_DIR\")")
IMG_BID=$(unquote "$IMG_BID")
[[ "$IMG_BID" =~ ^[0-9]+$ ]] || fail "image/open did not return a numeric buffer id: [$IMG_BID]"
wait_check "image viewer loaded the fixture directory" '(> (image-viewer/state :total) 0)' "$POLL_TRIES"

ev '(commands/run "image/toggle")' >/dev/null
CUR_TYPE=$(raw_ev '(buf/state/type (pane/buffer/get (pane/focus/current)))')
[[ "$CUR_TYPE" == ':canvas' ]] || fail "image/toggle did not focus the image canvas: [$CUR_TYPE]"

FID=$(raw_ev '(string (frame/window/current))')
FID=$(unquote "$FID")
[[ "$FID" =~ ^[0-9]+$ ]] || fail "frame/window/current did not return a numeric frame id: [$FID]"

# Deterministic starting point: the native setter is the ground truth and the
# chrome-state getter must observe it. Normalize before the command runs.
ev "(frame/fullscreen/set $FID false)" >/dev/null
check "fullscreen flag is observable and false before the first toggle" \
      "(= (get (frame/chrome/state $FID) :fullscreen) false)"

CMD1=$(ev '(commands/run "image/fullscreen-toggle")')
[[ "$CMD1" == "true" ]] && pass "image/fullscreen-toggle returned true (1st run)" \
                         || bad "image/fullscreen-toggle returned true (1st run)" "out=[$CMD1]"
check "image/fullscreen-toggle set :fullscreen to true" \
      "(= (get (frame/chrome/state $FID) :fullscreen) true)"

CMD2=$(ev '(commands/run "image/fullscreen-toggle")')
[[ "$CMD2" == "true" ]] && pass "image/fullscreen-toggle returned true (2nd run)" \
                         || bad "image/fullscreen-toggle returned true (2nd run)" "out=[$CMD2]"
check "image/fullscreen-toggle restored :fullscreen to false" \
      "(= (get (frame/chrome/state $FID) :fullscreen) false)"

# Leave the frame in the state we found it in before cleanup.
ev "(frame/fullscreen/set $FID false)" >/dev/null

# ---------------------------------------------------------------------------
# final sanity + result
# ---------------------------------------------------------------------------
assert_alive "final"
check "final: daemon still answers IPC" 'true'

if [[ "$FAILED" -ne 0 || ${#FAILED_ASSERTS[@]} -gt 0 ]]; then
    echo "FAIL: ${#FAILED_ASSERTS[@]} assertion(s) failed; see report above" >&2
    exit 1
fi
echo "[PASS] all commands_c behavior assertions passed"
exit 0
