#!/usr/bin/env bash
# Opt-in test against the maintainer's real Calibre library and CBZ folder.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BIN="$ROOT/build/verso"
CALIBRE_DIR="$HOME/docs/books/Kindle"
[[ -f "$CALIBRE_DIR/metadata.db" ]] || CALIBRE_DIR="$HOME/docs/books/kindle"
CBZ_DIR=""
if [[ -d "$HOME/dl" ]]; then
    CBZ_DIR="$(find "$HOME/dl" -maxdepth 1 -type d -iname '*chainsaw*' 2>/dev/null | head -1 || true)"
fi
CBZ_FILE=""
if [[ -n "$CBZ_DIR" ]]; then
    CBZ_FILE="$(find "$CBZ_DIR" -maxdepth 1 -type f -iname '*.cbz' 2>/dev/null | sort | head -1 || true)"
fi

if [[ ! -f "$CALIBRE_DIR/metadata.db" || -z "$CBZ_FILE" ]]; then
    echo "SKIP: real library files not present (calibre=$CALIBRE_DIR, cbz=$CBZ_FILE)"
    exit 77
fi

T=$(mktemp -d /tmp/verso-userlib-XXXXXX)
SOCK="$T/sock"
export XDG_CONFIG_HOME="$T/cfg" XDG_CACHE_HOME="$T/cache" XDG_DATA_HOME="$T/data"
export VERSO_DB_PATH="$T/verso.db" VERSO_RUNTIME_DIR="$ROOT/runtime"
export VERSO_AUDIO_NULL=1 VERSO_NO_AUTO_DOWNLOAD=1 VERSO_TEST_MODE=1
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME"
SHOTS="$T/shots"; mkdir -p "$SHOTS"

cleanup() {
    set +e
    "$BIN" --client --socket "$SOCK" -e "(ipc/daemon/quit)" >/dev/null 2>&1
    if [[ -n "${PID:-}" ]]; then
        kill "$PID" 2>/dev/null || true
        wait "$PID" 2>/dev/null || true
    fi
    rm -rf "$T"
}
trap cleanup EXIT

ev() {
    local out
    out=$("$BIN" --client --socket "$SOCK" -e "$1" 2>&1)
    echo "$out" | tail -3
    if echo "$out" | grep -qE '^(ERROR:|.*assert failure)'; then return 1; fi
    return 0
}
ready() { for _ in $(seq 1 120); do "$BIN" --client --socket "$SOCK" -e true >/dev/null 2>&1 && return 0; sleep 0.05; done; return 1; }

"$BIN" --daemon --socket "$SOCK" >"$T/daemon.out" 2>"$T/daemon.err" & PID=$!
ready || { echo "FAIL: daemon not ready"; exit 1; }
ev "(ipc/open-default)" >/dev/null || { echo "FAIL: default view"; exit 1; }

echo "[INFO] Calibre: $CALIBRE_DIR"
echo "[INFO] CBZ: $CBZ_FILE"

CAL=$(ev "(do (var r nil) (calibre/load-library \"$CALIBRE_DIR\" (fn [b e] (set r [b e]))) (assert (nil? (r 1))) (assert (> (length (r 0)) 0)) (def b ((r 0) 0)) (assert (not (empty? (b :title)))) (assert (not (empty? (b :path)))) (string \"books=\" (length (r 0))))")
echo "[PASS] Calibre metadata.db ingestion: $CAL"

LIB=$(ev "(do (set-opt :library/path \"$CALIBRE_DIR\") (library/open) (assert (= (buf/state/title (pane/buffer/get (pane/focus/current))) \"*Library*\")) (assert (> (length library/items) 0)) (string \"items=\" (length library/items)))")
echo "[PASS] Calibre merged into *Library*: $LIB"

for k in j j k l h G g g ENTER; do ev "(dispatch-key (frame/window/current) \"$k\")" >/dev/null; done
for _ in $(seq 1 40); do
    if [[ "$(ev "(test/frame/screenshot (frame/window/current) \"$SHOTS/library.png\")" 2>/dev/null || true)" == "true" && -s "$SHOTS/library.png" ]]; then
        break
    fi
    sleep 0.05
done
test -s "$SHOTS/library.png"
echo "[PASS] Library hjkl/gg/G simulated; screenshot saved"

CBZ=$(ev "(do (def bid (verso/open-path \"$CBZ_FILE\")) (assert (number? bid)) (def inf (doc/state/info bid)) (assert (= (inf :kind) :comic)) (assert (> (inf :pages) 0)) (string \"pages=\" (inf :pages)))")
echo "[PASS] Real CBZ opened: $CBZ"

for k in j j J k K l h g g G; do ev "(dispatch-key (frame/window/current) \"$k\")" >/dev/null; done
for _ in $(seq 1 40); do
    if [[ "$(ev "(test/frame/screenshot (frame/window/current) \"$SHOTS/cbz.png\")" 2>/dev/null || true)" == "true" && -s "$SHOTS/cbz.png" ]]; then
        break
    fi
    sleep 0.05
done
test -s "$SHOTS/cbz.png"
echo "[PASS] CBZ hjkl/J/K simulated; screenshot saved"

ev '(ipc/daemon/quit)' >/dev/null 2>&1
echo "SHOTS=$SHOTS"
echo "ALL USER-LIBRARY TESTS PASSED"
