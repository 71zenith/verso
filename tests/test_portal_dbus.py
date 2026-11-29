#!/usr/bin/env python3
"""Isolated D-Bus portal simulation tests for verso (Tier 1 Desktop, Tier 2 dfiles/NixOS, Tier 3 in-app fallback)."""

import os
import select
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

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


def compile_mock(tmp_dir: Path) -> Path:
    src = tmp_dir / "mock_portal.c"
    exe = tmp_dir / "mock_portal"
    src.write_text(MOCK_PORTAL_C)
    cflags = subprocess.check_output(["pkg-config", "--cflags", "gio-2.0"], text=True).split()
    libs = subprocess.check_output(["pkg-config", "--libs", "gio-2.0"], text=True).split()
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


def main():
    if not BIN.exists():
        raise FileNotFoundError(f"Missing binary {BIN}")
    tmp_dir = Path(tempfile.mkdtemp(prefix="verso-portal-test-"))
    dbus_proc = None
    daemon_proc = None
    mock_proc = None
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
        env["VERSO_DB_PATH"] = str(tmp_dir / "portal.db")
        env["VERSO_RUNTIME_DIR"] = str(ROOT_DIR / "runtime")
        env["VERSO_NO_AUTO_DOWNLOAD"] = "1"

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

        ctl(verso_sock, "(ipc/daemon/quit)", env)
        daemon_proc.wait(timeout=5)
        daemon_proc = None
        print("ALL PORTAL D-BUS FALLBACK TESTS PASSED")
    finally:
        terminate_process(mock_proc, kill=True)
        terminate_process(daemon_proc, kill=True)
        terminate_process(dbus_proc)
        shutil.rmtree(tmp_dir, ignore_errors=True)


if __name__ == "__main__":
    main()
