#!/usr/bin/env python3
"""Isolated D-Bus portal simulation tests for verso (Tier 1 Desktop, Tier 2 dfiles/NixOS, Tier 3 in-app fallback)."""

import base64
import glob
import json
import os
import re
import select
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

ROOT_DIR = Path(__file__).resolve().parent.parent
BIN = ROOT_DIR / "build" / "verso"
FIXTURES = ROOT_DIR / "build" / "test_fixtures"

MOCK_PORTAL_C = r"""
#include <gio/gio.h>
#include <stdio.h>
#include <string.h>

static char *g_mode = NULL;
static char *g_bus_name = NULL;
static char *g_uri = NULL;

static gchar *sanitize_sender(const char *s) {
    if (!s) return g_strdup("self");
    const char *p = (s[0] == ':') ? s + 1 : s;
    gchar *out = g_strdup(p);
    for (gchar *c = out; *c; ++c) {
        if (*c == '.') *c = '_';
    }
    return out;
}

typedef struct {
    GDBusConnection *conn;
    gchar *sender;
    gchar *req_path;
} EmitData;

static gboolean emit_response_idle(gpointer user_data) {
    EmitData *ed = (EmitData *)user_data;
    GVariantBuilder results;
    g_variant_builder_init(&results, G_VARIANT_TYPE_VARDICT);
    const gchar *uris[2] = {g_uri, NULL};
    g_variant_builder_add(&results, "{sv}", "uris", g_variant_new_strv(uris, 1));
    GError *err = NULL;
    g_dbus_connection_emit_signal(
        ed->conn,
        ed->sender,
        ed->req_path,
        "org.freedesktop.portal.Request",
        "Response",
        g_variant_new("(u@a{sv})", (guint32)0, g_variant_builder_end(&results)),
        &err);
    if (err) {
        g_printerr("emit signal err: %s\n", err->message);
        g_error_free(err);
    }
    g_dbus_connection_flush_sync(ed->conn, NULL, NULL);
    g_object_unref(ed->conn);
    g_free(ed->sender);
    g_free(ed->req_path);
    g_free(ed);
    return G_SOURCE_REMOVE;
}

static void on_method_call(GDBusConnection *conn,
                           const gchar *sender,
                           const gchar *object_path,
                           const gchar *interface_name,
                           const gchar *method_name,
                           GVariant *parameters,
                           GDBusMethodInvocation *invocation,
                           gpointer user_data) {
    (void)object_path;
    (void)user_data;
    if (g_strcmp0(interface_name, "org.freedesktop.portal.FileChooser") == 0 &&
        g_strcmp0(method_name, "OpenFile") == 0) {
        const gchar *parent = NULL, *title = NULL;
        GVariant *opts = NULL;
        g_variant_get(parameters, "(&s&s@a{sv})", &parent, &title, &opts);
        const gchar *tok = "t";
        if (opts) {
            g_variant_lookup(opts, "handle_token", "&s", &tok);
        }
        gchar *san = sanitize_sender(sender);
        gchar *rpath = g_strdup_printf("/org/freedesktop/portal/desktop/request/%s/%s", san, tok);
        g_dbus_method_invocation_return_value(invocation, g_variant_new("(o)", rpath));

        EmitData *ed = g_new0(EmitData, 1);
        ed->conn = g_object_ref(conn);
        ed->sender = g_strdup(sender);
        ed->req_path = rpath;
        g_timeout_add(30, emit_response_idle, ed);

        if (opts) g_variant_unref(opts);
        g_free(san);
        return;
    }

    if (g_strcmp0(interface_name, "org.freedesktop.impl.portal.FileChooser") == 0 &&
        g_strcmp0(method_name, "OpenFile") == 0) {
        GVariantBuilder results;
        g_variant_builder_init(&results, G_VARIANT_TYPE_VARDICT);
        const gchar *uris[2] = {g_uri, NULL};
        g_variant_builder_add(&results, "{sv}", "uris", g_variant_new_strv(uris, 1));
        g_dbus_method_invocation_return_value(
            invocation, g_variant_new("(u@a{sv})", (guint32)0, g_variant_builder_end(&results)));
        return;
    }

    g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method");
}

static const gchar introspection_xml[] =
    "<node>"
    "  <interface name='org.freedesktop.portal.FileChooser'>"
    "    <method name='OpenFile'>"
    "      <arg type='s' name='parent_window' direction='in'/>"
    "      <arg type='s' name='title' direction='in'/>"
    "      <arg type='a{sv}' name='options' direction='in'/>"
    "      <arg type='o' name='handle' direction='out'/>"
    "    </method>"
    "  </interface>"
    "  <interface name='org.freedesktop.impl.portal.FileChooser'>"
    "    <method name='OpenFile'>"
    "      <arg type='o' name='handle' direction='in'/>"
    "      <arg type='s' name='app_id' direction='in'/>"
    "      <arg type='s' name='parent_window' direction='in'/>"
    "      <arg type='s' name='title' direction='in'/>"
    "      <arg type='a{sv}' name='options' direction='in'/>"
    "      <arg type='u' name='response' direction='out'/>"
    "      <arg type='a{sv}' name='results' direction='out'/>"
    "    </method>"
    "  </interface>"
    "</node>";

static void on_bus_acquired(GDBusConnection *conn, const gchar *name, gpointer user_data) {
    (void)name;
    (void)user_data;
    GDBusNodeInfo *node = g_dbus_node_info_new_for_xml(introspection_xml, NULL);
    static const GDBusInterfaceVTable vtable = {on_method_call, NULL, NULL, {0}};
    const gchar *iface = (g_strcmp0(g_mode, "desktop") == 0)
                             ? "org.freedesktop.portal.FileChooser"
                             : "org.freedesktop.impl.portal.FileChooser";
    g_dbus_connection_register_object(
        conn, "/org/freedesktop/portal/desktop",
        g_dbus_node_info_lookup_interface(node, iface),
        &vtable, NULL, NULL, NULL);
    g_dbus_node_info_unref(node);
}

static void on_name_acquired(GDBusConnection *conn, const gchar *name, gpointer user_data) {
    (void)conn;
    (void)name;
    (void)user_data;
    printf("READY\n");
    fflush(stdout);
}

int main(int argc, char **argv) {
    if (argc < 4) return 2;
    g_mode = argv[1];
    g_bus_name = argv[2];
    g_uri = argv[3];
    GMainLoop *loop = g_main_loop_new(NULL, FALSE);
    g_bus_own_name(G_BUS_TYPE_SESSION, g_bus_name, G_BUS_NAME_OWNER_FLAGS_NONE,
                   on_bus_acquired, on_name_acquired, NULL, NULL, NULL);
    g_main_loop_run(loop);
    return 0;
}
"""


def pkg_config_gio(flag: str) -> list[str]:
    """Resolve gio-2.0 flags; fall back to Nix dev outputs outside `nix develop`."""
    try:
        return subprocess.check_output(
            ["pkg-config", flag, "gio-2.0"], text=True, stderr=subprocess.DEVNULL
        ).split()
    except subprocess.CalledProcessError:
        pass

    def with_pc_dir(pc_dir: str) -> list[str]:
        env = os.environ.copy()
        env["PKG_CONFIG_PATH"] = os.pathsep.join(
            part for part in (pc_dir, env.get("PKG_CONFIG_PATH", "")) if part
        )
        return subprocess.check_output(
            ["pkg-config", flag, "gio-2.0"], text=True, env=env, stderr=subprocess.DEVNULL
        ).split()

    # Let pkg-config report where its gio-2.0.pc lives when it can resolve the
    # package: deterministic, and it avoids guessing among Nix store revisions.
    try:
        pc_dir = subprocess.check_output(
            ["pkg-config", "--variable=pcfiledir", "gio-2.0"],
            text=True, stderr=subprocess.DEVNULL,
        ).strip()
        if pc_dir:
            try:
                return with_pc_dir(pc_dir)
            except subprocess.CalledProcessError:
                pass
    except subprocess.CalledProcessError:
        pass

    # Outside `nix develop`, scan both classic and multiarch Nix pkgconfig
    # layouts. Accept only a candidate that actually satisfies the query,
    # instead of blindly taking the lexicographically first store path.
    candidates = [
        Path(p)
        for pattern in ("/nix/store/*/lib/pkgconfig/gio-2.0.pc",
                        "/nix/store/*/lib/*/pkgconfig/gio-2.0.pc")
        for p in glob.glob(pattern)
        if Path(p).is_file()
    ]
    for pc in candidates:
        try:
            return with_pc_dir(str(pc.parent))
        except subprocess.CalledProcessError:
            continue
    raise RuntimeError(
        f"pkg-config could not resolve gio-2.0 {flag} "
        f"(tried {len(candidates)} Nix pkgconfig candidate(s))"
    )


def compile_mock(tmp_dir: Path) -> Path:
    src = tmp_dir / "mock_portal.c"
    exe = tmp_dir / "mock_portal"
    src.write_text(MOCK_PORTAL_C)
    cflags = pkg_config_gio("--cflags")
    libs = pkg_config_gio("--libs")
    subprocess.check_call(["cc", "-O2", str(src), "-o", str(exe), *cflags, *libs])
    return exe


def terminate_process(proc, *, kill: bool = False, timeout: float = 2.0) -> None:
    """Stop a child and reap it; killing without wait() leaves zombies."""
    if proc is None or proc.poll() is not None:
        return
    try:
        if kill:
            proc.kill()
        else:
            proc.terminate()
    except ProcessLookupError:
        return
    try:
        proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            proc.kill()
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            pass


def start_mock(exe: Path, mode: str, bus_name: str, uri: str, env: dict):
    proc = subprocess.Popen(
        [str(exe), mode, bus_name, uri],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    deadline = time.time() + 5.0
    while time.time() < deadline:
        # readline() on a pipe can block forever; wait for data with a deadline
        # first so a silent mock cannot stall the whole suite.
        remaining = max(0.0, deadline - time.time())
        readable, _, _ = select.select([proc.stdout], [], [], remaining)
        if not readable:
            break
        line = proc.stdout.readline().strip()
        if line == "READY":
            return proc
        if proc.poll() is not None:
            err = proc.stderr.read()
            raise RuntimeError(f"Mock exited early: {err}")
    terminate_process(proc, kill=True)
    raise RuntimeError("Timed out waiting for mock portal READY")


def ctl(sock: Path, expr: str, env: dict) -> str:
    res = subprocess.run(
        [str(BIN), "--client", "--socket", str(sock), "-e", expr],
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    if res.returncode != 0:
        raise RuntimeError(f"IPC eval failed ({res.returncode}): {expr}\nstderr={res.stderr}\nstdout={res.stdout}")
    return res.stdout.strip()


def wait_val(sock: Path, expr: str, pred, env: dict, timeout: float = 5.0) -> str:
    deadline = time.time() + timeout
    last = ""
    while time.time() < deadline:
        last = ctl(sock, expr, env)
        if pred(last):
            return last
        time.sleep(0.05)
    raise AssertionError(f"Timed out polling `{expr}`, last={last!r}")


def wait_for(pred, timeout: float = 10.0) -> bool:
    """Poll a local (filesystem) condition, e.g. an async download finishing."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        if pred():
            return True
        time.sleep(0.05)
    return bool(pred())


def wait_bus_name_unowned(bus_name: str, env: dict, timeout: float = 3.0) -> None:
    """Wait (bounded) until no client owns `bus_name` on the isolated session bus.

    Killing a mock process can leave its well-known name owned for a short
    while on dbus-daemon; asking the bus is more reliable than a fixed sleep
    before another mock claims the same name.
    """
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            res = subprocess.run(
                ["dbus-send", "--session", "--print-reply", "--dest=org.freedesktop.DBus",
                 "/org/freedesktop/DBus", "org.freedesktop.DBus.NameHasOwner",
                 f"string:{bus_name}"],
                env=env, capture_output=True, text=True, timeout=1,
            )
            if res.returncode == 0 and "boolean false" in res.stdout:
                return
        except (OSError, subprocess.SubprocessError):
            pass
        time.sleep(0.05)
    raise AssertionError(f"Timed out waiting for D-Bus name {bus_name} to be released")


def yomitan_counts(sock: Path, env: dict) -> tuple[int, int]:
    """Read the same yomitan_dicts / yomitan_terms tables as the core tests."""
    expr = (
        "(let [r (first (db/sql/query "
        '"SELECT (SELECT COUNT(*) FROM yomitan_dicts) AS dicts, (SELECT COUNT(*) FROM yomitan_terms) AS terms;"))] '
        "[(get r :dicts) (get r :terms)])"
    )
    nums = [int(n) for n in re.findall(r"-?\d+", ctl(sock, expr, env))]
    assert len(nums) == 2, f"Unexpected yomitan count result: {nums!r}"
    return nums[0], nums[1]


def test_yomitan_import_file(sock: Path, env: dict, tmp_dir: Path, mock_exe: Path) -> None:
    """`yomitan/import-file` must fetch the chosen .zip via the Tier-1 portal and import it."""
    zip_path = (FIXTURES / "yomitan_sample.zip").resolve()
    assert zip_path.is_file(), f"Missing fixture {zip_path}"
    ctl(sock, f'(do (set-opt :yomitan/dict-dir "{tmp_dir / "yomitan-dicts"}") true)', env)
    before = yomitan_counts(sock, env)

    # The very same mock used by Tier 1, now pointing at the Yomitan dictionary.
    mock_proc = start_mock(mock_exe, "desktop", "org.freedesktop.portal.Desktop", zip_path.as_uri(), env)
    try:
        ctl(sock, '(commands/run "yomitan/import-file")', env)
        deadline = time.time() + 12.0
        while time.time() < deadline:
            if yomitan_counts(sock, env)[1] > before[1]:
                break
            time.sleep(0.1)
    finally:
        terminate_process(mock_proc)

    after = yomitan_counts(sock, env)
    assert after[0] > before[0] and after[1] > before[1], (
        f"yomitan/import-file did not populate the DB: before={before} after={after}"
    )
    assert int(ctl(sock, '(length (yomitan/lookup "computer"))', env)) > 0, (
        "Imported Yomitan dictionary is not searchable"
    )
    print(
        f"[PASS] yomitan/import-file: Tier-1 portal returned {zip_path.name}; "
        f"yomitan_dicts {before[0]}->{after[0]}, yomitan_terms {before[1]}->{after[1]}"
    )


class ComixMockHandler(BaseHTTPRequestHandler):
    """Loopback stand-in for the signed comix.to API plus one page image."""

    def do_GET(self):  # noqa: N802 - BaseHTTPRequestHandler API
        url = urlparse(self.path)
        if url.path.startswith("/api/v1/chapters/"):
            cid = url.path.rsplit("/", 1)[-1]
            body = json.dumps(
                {
                    "status": "ok",
                    "result": {
                        "id": cid,
                        "number": "1",
                        "pages": {"items": [{"url": self.server.page_url}]},
                    },
                }
            ).encode()
            self.reply(200, "application/json", body)
        elif url.path == "/page/0001.png":
            self.reply(200, "image/png", (FIXTURES / "sample.png").read_bytes())
        else:
            self.reply(404, "text/plain", b"not found")

    def reply(self, status: int, content_type: str, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):  # quiet: async curl retries would spam stderr
        pass


def test_comix_commands(sock: Path, env: dict, tmp_dir: Path, cfg_home: Path, server) -> None:
    """`comix/download-only` saves a CBZ without opening it; `comix/open-url` opens one.

    The runtime copy used by the daemon has comix's site origin redirected to
    `server`, so all real signing / API / batch / zip code paths still run.
    """
    api_base = f"http://127.0.0.1:{server.server_port}/api/v1"
    assert api_base in ctl(sock, "comix/api-base", env), "comix API mock was not installed"

    # Seed the site-derived key via its normal cache file so no live bundle
    # fetch is needed; request signing / response handling is the real code.
    key_dir = cfg_home / ".cache" / "verso" / "comix"
    key_dir.mkdir(parents=True, exist_ok=True)
    (key_dir / "key-cache.json").write_text(
        json.dumps({"key": base64.b64encode(bytes(1088)).decode(), "kid": "mock-kid"})
    )
    download_dir = tmp_dir / "comix-downloads"
    cache_dir = tmp_dir / "comix-cache"
    download_dir.mkdir(exist_ok=True)
    cache_dir.mkdir(exist_ok=True)
    ctl(sock, f'(do (set-opt :comix/download-dir "{download_dir}") '
               f'(set-opt :comix/cache-dir "{cache_dir}") '
               "(set-opt :comix/parallelism 1) (set-opt :comix/retries 0) true)", env)

    # --- comix/download-only: picker -> chapter id -> saved CBZ, no buffer ---
    bids_before = ctl(sock, "(buf/lifecycle/list)", env)
    ctl(sock, '(commands/run "comix/download-only")', env)
    wait_val(sock, "(overlay/state/open?)", lambda s: s == "true", env, timeout=3.0)
    ctl(sock, '(do (overlay/entry/text-set "12345") (overlay/selection/activate) true)', env)
    saved_cbz = download_dir / "chapter_12345_1.cbz"
    assert wait_for(lambda: saved_cbz.is_file() and saved_cbz.stat().st_size > 0, timeout=12.0), (
        f"comix/download-only did not create {saved_cbz}"
    )
    with zipfile.ZipFile(saved_cbz) as archive:
        assert "0001.png" in archive.namelist(), f"Unexpected CBZ contents: {archive.namelist()}"
    assert ctl(sock, "(buf/lifecycle/list)", env) == bids_before, (
        "comix/download-only opened a document buffer"
    )
    assert not list(cache_dir.glob("*.cbz")), "comix/download-only wrote to the cache/open path"
    print(f"[PASS] comix/download-only: saved {saved_cbz.name} with no document buffer")

    # --- comix/open-url: URL -> chapter id -> cached CBZ opened in a buffer ---
    bids_before = ctl(sock, "(buf/lifecycle/list)", env)
    ctl(sock, '(commands/run "comix/open-url")', env)
    wait_val(sock, "(overlay/state/open?)", lambda s: s == "true", env, timeout=3.0)
    ctl(sock, '(do (overlay/entry/text-set "https://comix.to/title/demo/67890-chapter") '
               "(overlay/selection/activate) true)", env)
    opened_cbz = cache_dir / "chapter_67890_1.cbz"
    assert wait_for(lambda: opened_cbz.is_file() and opened_cbz.stat().st_size > 0, timeout=12.0), (
        f"comix/open-url did not create {opened_cbz}"
    )
    bids_after = ctl(sock, "(buf/lifecycle/list)", env)
    assert bids_after != bids_before, "comix/open-url did not open the downloaded CBZ"
    # Buffer titles drop the extension; the CBZ basename is still distinctive.
    assert "chapter_67890_1" in ctl(sock, "(string/join "
                                        "(map |(string (buf/state/title $)) (buf/lifecycle/list)) \",\")", env), (
        "No buffer titled for the chapter opened by comix/open-url"
    )
    print(f"[PASS] comix/open-url: opened {opened_cbz.name} in a document buffer")


def make_comix_mock_runtime(tmp_dir: Path, port: int) -> Path:
    """Copy the runtime with only comix's site URLs pointed at the loopback mock.

    Janet `def` constants are baked into compiled closures, so re-defining them
    from an IPC `-e` expression cannot redirect the already-loaded plugin.
    """
    runtime = tmp_dir / "runtime-comix-mock"
    shutil.copytree(ROOT_DIR / "runtime", runtime)
    src = runtime / "plugins" / "comix.janet"
    text = src.read_text()
    text, n_api = re.subn(
        r'\(def comix/api-base "[^"]+"\)',
        f'(def comix/api-base "http://127.0.0.1:{port}/api/v1")',
        text,
        count=1,
    )
    text, n_site = re.subn(
        r'\(def comix/site-base "[^"]+"\)',
        f'(def comix/site-base "http://127.0.0.1:{port}")',
        text,
        count=1,
    )
    assert n_api == 1 and n_site == 1, "comix.janet site constants not found (runtime layout changed)"
    src.write_text(text)
    return runtime


def main():
    if not BIN.exists():
        raise FileNotFoundError(f"Missing binary {BIN}")
    tmp_dir = Path(tempfile.mkdtemp(prefix="verso-portal-test-"))
    dbus_proc = None
    daemon_proc = None
    mock_proc = None
    comix_server = None
    comix_thread = None
    try:
        dbus_sock = tmp_dir / "dbus.sock"
        dbus_addr = f"unix:path={dbus_sock}"
        dbus_conf = tmp_dir / "dbus.conf"
        dbus_conf.write_text(
            f"""<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>{dbus_addr}</listen>
  <policy context="default">
    <allow send_destination="*"/>
    <allow receive_sender="*"/>
    <allow own="*"/>
    <allow user="*"/>
  </policy>
</busconfig>
"""
        )
        dbus_proc = subprocess.Popen(
            ["dbus-daemon", f"--config-file={dbus_conf}", "--nofork"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        deadline = time.time() + 5.0
        while not dbus_sock.exists():
            if time.time() > deadline:
                raise RuntimeError("dbus-daemon did not create socket")
            time.sleep(0.02)

        cfg_home = tmp_dir / "cfg"
        xdg_portal_dir = cfg_home / "xdg-desktop-portal"
        xdg_portal_dir.mkdir(parents=True)
        (xdg_portal_dir / "niri-portals.conf").write_text(
            "[preferred]\ndefault=gtk\norg.freedesktop.impl.portal.FileChooser=dfiles\n"
        )
        (tmp_dir / "cache").mkdir()
        (tmp_dir / "data").mkdir()

        env = os.environ.copy()
        env["DBUS_SESSION_BUS_ADDRESS"] = dbus_addr
        env["XDG_CONFIG_HOME"] = str(cfg_home)
        env["XDG_CACHE_HOME"] = str(tmp_dir / "cache")
        env["XDG_DATA_HOME"] = str(tmp_dir / "data")
        env["HOME"] = str(cfg_home)  # isolate plugin key caches (e.g. comix.to)
        env["VERSO_DB_PATH"] = str(tmp_dir / "portal.db")
        env["VERSO_NO_AUTO_DOWNLOAD"] = "1"

        # Loopback comix.to mock, live before the daemon loads the plugin.
        comix_server = ThreadingHTTPServer(("127.0.0.1", 0), ComixMockHandler)
        comix_server.page_url = f"http://127.0.0.1:{comix_server.server_port}/page/0001.png"
        comix_server.daemon_threads = True
        comix_thread = threading.Thread(target=comix_server.serve_forever, daemon=True)
        comix_thread.start()
        env["VERSO_RUNTIME_DIR"] = str(make_comix_mock_runtime(tmp_dir, comix_server.server_port))

        mock_exe = compile_mock(tmp_dir)
        verso_sock = tmp_dir / "verso.sock"
        daemon_proc = subprocess.Popen(
            [str(BIN), "--daemon", "--socket", str(verso_sock)],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        for _ in range(80):
            try:
                if ctl(verso_sock, "true", env) == "true":
                    break
            except Exception:
                time.sleep(0.05)
        else:
            rc = daemon_proc.poll()
            out_b, err_b = b"", b""
            try:
                out_b, err_b = daemon_proc.communicate(timeout=1)
            except Exception:
                pass
            raise RuntimeError(
                f"verso daemon failed to start (rc={rc}):\nstdout={out_b.decode(errors='replace')}\nstderr={err_b.decode(errors='replace')}"
            )

        ctl(verso_sock, "(ipc/open-default)", env)
        time.sleep(0.15)

        # Tier 1: org.freedesktop.portal.Desktop
        sample_pdf = (FIXTURES / "sample.pdf").resolve()
        mock_proc = start_mock(mock_exe, "desktop", "org.freedesktop.portal.Desktop", sample_pdf.as_uri(), env)
        ctl(verso_sock, "(upscope (var p-res nil) (portal/file/open {:title \"T1\"} (fn [p] (set p-res p))) true)", env)
        got = wait_val(verso_sock, "p-res", lambda s: s != "nil", env)
        assert str(sample_pdf) in got, f"Tier 1 failed: {got}"
        mock_proc.terminate()
        mock_proc.wait(timeout=3)
        mock_proc = None
        print("[PASS] Portal Tier 1: org.freedesktop.portal.Desktop OpenFile + Request::Response")

        # Wait briefly for bus name release on dbus-daemon
        time.sleep(0.1)

        # Tier 2: NixOS/Niri impl portal fallback (org.freedesktop.impl.portal.desktop.dfiles)
        sample_cbz = (FIXTURES / "sample.cbz").resolve()
        mock_proc = start_mock(
            mock_exe, "impl", "org.freedesktop.impl.portal.desktop.dfiles", sample_cbz.as_uri(), env
        )
        # The impl-portal backend is selected via portals.conf; no direct
        # discovery cfun is needed (and portal/backend/discover was removed).
        ctl(verso_sock, "(upscope (var p2-res nil) (portal/file/open {:title \"T2\"} (fn [p] (set p2-res p))) true)", env)
        got2 = wait_val(verso_sock, "p2-res", lambda s: s != "nil", env)
        assert str(sample_cbz) in got2, f"Tier 2 failed: {got2}"
        mock_proc.terminate()
        mock_proc.wait(timeout=3)
        mock_proc = None
        print("[PASS] Portal Tier 2: NixOS portals.conf dfiles direct impl.portal.FileChooser fallback")

        time.sleep(0.1)

        # Tier 3: Neither Desktop nor impl portal running -> :fallback -> in-app picker.
        # file/open-portal is the only command; file/open-browser is its internal helper.
        assert ctl(verso_sock, "(if (get commands/registry \"file/open-browser\") 1 0)", env) == "0"
        assert ctl(verso_sock, "(if (get commands/registry \"file/open-portal\") 1 0)", env) == "1"
        ctl(verso_sock, "(do (overlay/session/close) (commands/run \"file/open-portal\") true)", env)
        st = wait_val(verso_sock, "(overlay/state/get)", lambda s: ":open true" in s, env)
        assert ":mode :picker" in st, f"Tier 3 did not open picker overlay: {st}"
        ctl(verso_sock, "(overlay/session/close)", env)
        print("[PASS] Portal Tier 3: Zero portals available -> file/open-portal command falls back to internal file/open-browser picker")

        # Audit-uncovered commands that naturally depend on the mocked portal / HTTP surface.
        # The yomitan test re-claims Tier-1's well-known name; wait until the bus
        # has actually released it instead of hoping a fixed sleep is long enough.
        wait_bus_name_unowned("org.freedesktop.portal.Desktop", env)
        test_yomitan_import_file(verso_sock, env, tmp_dir, mock_exe)
        test_comix_commands(verso_sock, env, tmp_dir, cfg_home, comix_server)

        ctl(verso_sock, "(ipc/daemon/quit)", env)
        daemon_proc.wait(timeout=5)
        daemon_proc = None
        print("ALL PORTAL D-BUS FALLBACK TESTS PASSED")
    finally:
        terminate_process(mock_proc, kill=True)
        terminate_process(daemon_proc, kill=True)
        if comix_server is not None:
            comix_server.shutdown()
            comix_server.server_close()
        if comix_thread is not None:
            comix_thread.join(timeout=2)
        terminate_process(dbus_proc)
        shutil.rmtree(tmp_dir, ignore_errors=True)


if __name__ == "__main__":
    main()
