#include "ext/extensions.hpp"

#include <deque>
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <gio/gio.h>
#include <gtk/gtk.h>
#ifdef GDK_WINDOWING_WAYLAND
#include <gdk/wayland/gdkwayland.h>
#endif
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>
#include <unordered_set>
#include <utility>
#include <vector>

namespace lr {

namespace {

struct FilterSpec {
    std::string name;
    std::vector<std::string> globs;
};

struct PortalOpenSpec {
    std::string token;
    std::string request_path;
    std::string title = "Open Document";
    std::string dir;
    bool multiple = false;
    std::vector<FilterSpec> filters;
};

struct PortalFileReq {
    uint64_t cb_id = 0;
    PortalOpenSpec spec;
    GDBusConnection *bus = nullptr;
    guint sub_id = 0;
    guint export_timeout_id = 0;
    GtkWindow *parent_win = nullptr;
    std::string wayland_handle;
    std::string parent_window_id;
    std::vector<std::string> impl_backends;
    size_t impl_idx = 0;
    std::string initial_err;
    bool dispatched = false;
    bool finished = false;
};

std::string sanitize_dbus_sender(const char *unique_name) {
    if (!unique_name) return {};
    std::string out = unique_name;
    if (!out.empty() && out[0] == ':') out.erase(out.begin());
    for (char &c : out) {
        if (c == '.') c = '_';
    }
    return out;
}

PortalOpenSpec build_open_file_spec(const char *sender_unique_name, uint64_t seq, Janet opts) {
    PortalOpenSpec s;
    s.token = "verso_" + std::to_string(static_cast<long long>(::getpid())) + "_" + std::to_string(seq);
    std::string sender = sanitize_dbus_sender(sender_unique_name);
    if (!sender.empty()) {
        s.request_path = "/org/freedesktop/portal/desktop/request/" + sender + "/" + s.token;
    } else {
        s.request_path = "/org/freedesktop/portal/desktop/request/self/" + s.token;
    }

    if (auto t = jhelp::opt_string_field(opts, "title")) s.title = *t;
    if (auto d = jhelp::opt_string_field(opts, "dir")) s.dir = *d;
    if (auto m = jhelp::opt_bool_field(opts, "multiple")) s.multiple = *m;

    Janet fval = jhelp::opt_field(opts, "filters");
    const Janet *farr = nullptr;
    int32_t flen = 0;
    if (janet_indexed_view(fval, &farr, &flen) && flen > 0) {
        for (int32_t i = 0; i < flen; ++i) {
            if (janet_checktype(farr[i], JANET_TABLE) || janet_checktype(farr[i], JANET_STRUCT)) {
                FilterSpec fs;
                fs.name = jhelp::opt_string_field(farr[i], "name").value_or("Files");
                Janet gval = jhelp::opt_field(farr[i], "globs");
                const Janet *garr = nullptr;
                int32_t glen = 0;
                if (janet_indexed_view(gval, &garr, &glen)) {
                    for (int32_t j = 0; j < glen; ++j) {
                        std::string g = jhelp::to_std_string(garr[j]);
                        if (!g.empty()) fs.globs.push_back(std::move(g));
                    }
                }
                if (!fs.globs.empty()) s.filters.push_back(std::move(fs));
            }
        }
    }

    if (s.filters.empty()) {
        s.filters.push_back({"Documents (*.pdf, *.epub, *.cbz)", {"*.pdf", "*.epub", "*.cbz"}});
        s.filters.push_back({"All Files", {"*"}});
    }
    return s;
}

static std::deque<PortalFileReq *> g_retired_reqs;
constexpr size_t kMaxRetiredReqs = 64;

void cleanup_portal_req(PortalFileReq *req) {
    if (!req) return;
    if (req->export_timeout_id != 0) {
        g_source_remove(req->export_timeout_id);
        req->export_timeout_id = 0;
    }
    if (req->sub_id != 0 && req->bus) {
        g_dbus_connection_signal_unsubscribe(req->bus, req->sub_id);
        req->sub_id = 0;
    }
#ifdef GDK_WINDOWING_WAYLAND
    if (!req->wayland_handle.empty() && req->parent_win && GTK_IS_WIDGET(req->parent_win)) {
        if (GdkSurface *surf = gtk_native_get_surface(GTK_NATIVE(req->parent_win))) {
            if (GDK_IS_WAYLAND_TOPLEVEL(surf)) {
                gdk_wayland_toplevel_drop_exported_handle(GDK_WAYLAND_TOPLEVEL(surf), req->wayland_handle.c_str());
            }
        }
        req->wayland_handle.clear();
    }
#endif
    if (req->parent_win) {
        g_object_unref(req->parent_win);
        req->parent_win = nullptr;
    }
    if (req->bus) {
        g_object_unref(req->bus);
        req->bus = nullptr;
    }
    g_retired_reqs.push_back(req);
    while (g_retired_reqs.size() > kMaxRetiredReqs) { delete g_retired_reqs.front(); g_retired_reqs.pop_front(); }
}

void finish_portal_req(PortalFileReq *req, Janet arg) {
    if (!req || req->finished) return;
    req->finished = true;
    JanetRoot cb = MainCallbackStore::instance().take(req->cb_id);
    if (JanetFunction *fn = cb.as_function()) {
        JanetVm::instance().pcall(fn, 1, &arg);
    }
    cleanup_portal_req(req);
}

void on_portal_response(GDBusConnection * /*conn*/,
                        const gchar * /*sender_name*/,
                        const gchar * /*object_path*/,
                        const gchar * /*interface_name*/,
                        const gchar * /*signal_name*/,
                        GVariant *parameters,
                        gpointer user_data) {
    auto *req = static_cast<PortalFileReq *>(user_data);
    if (!req || req->finished) return;

    guint32 response_code = 1;
    GVariant *results = nullptr;
    g_variant_get(parameters, "(u@a{sv})", &response_code, &results);

    Janet out_arg = janet_wrap_nil();
    if (response_code == 0 && results) {
        GVariant *uris_v = g_variant_lookup_value(results, "uris", G_VARIANT_TYPE_STRING_ARRAY);
        if (uris_v) {
            JanetArray *paths = janet_array(4);
            GVariantIter iter;
            const char *uri = nullptr;
            g_variant_iter_init(&iter, uris_v);
            while (g_variant_iter_next(&iter, "&s", &uri)) {
                if (!uri) continue;
                GError *err = nullptr;
                char *fpath = g_filename_from_uri(uri, nullptr, &err);
                if (fpath) {
                    janet_array_push(paths, jhelp::make_str(fpath));
                    g_free(fpath);
                } else {
                    janet_array_push(paths, jhelp::make_str(uri));
                }
                if (err) g_error_free(err);
            }
            if (paths->count > 0) {
                out_arg = janet_wrap_array(paths);
            }
            g_variant_unref(uris_v);
        }
    }
    if (results) g_variant_unref(results);
    finish_portal_req(req, out_arg);
}

std::string trim_ws(std::string s) {
    auto not_space = [](unsigned char c) { return !std::isspace(c); };
    s.erase(s.begin(), std::find_if(s.begin(), s.end(), not_space));
    s.erase(std::find_if(s.rbegin(), s.rend(), not_space).base(), s.end());
    return s;
}

void push_unique_backend(std::vector<std::string> &out, std::unordered_set<std::string> &seen, const std::string &name) {
    if (name.empty() || name == "none" || name == "*") return;
    std::string full = (name.find('.') != std::string::npos)
                           ? name
                           : ("org.freedesktop.impl.portal.desktop." + name);
    if (seen.insert(full).second) {
        out.push_back(std::move(full));
    }
}

void parse_portals_conf_file(const std::filesystem::path &path,
                             std::vector<std::string> &out,
                             std::unordered_set<std::string> &seen) {
    std::error_code ec;
    if (!std::filesystem::is_regular_file(path, ec)) return;
    std::ifstream in(path);
    if (!in.is_open()) return;
    std::string line;
    while (std::getline(in, line)) {
        std::string t = trim_ws(line);
        if (t.empty() || t[0] == '#' || t[0] == '[') continue;
        auto eq = t.find('=');
        if (eq == std::string::npos) continue;
        std::string key = trim_ws(t.substr(0, eq));
        std::string val = trim_ws(t.substr(eq + 1));
        if (key == "org.freedesktop.impl.portal.FileChooser" || key == "default") {
            size_t start = 0;
            while (start < val.size()) {
                size_t semi = val.find(';', start);
                std::string tok = trim_ws(semi == std::string::npos ? val.substr(start) : val.substr(start, semi - start));
                push_unique_backend(out, seen, tok);
                if (semi == std::string::npos) break;
                start = semi + 1;
            }
        }
    }
}

std::vector<std::string> discover_impl_file_chooser_backends(GDBusConnection *bus) {
    std::vector<std::string> backends;
    std::unordered_set<std::string> seen;

    std::vector<std::filesystem::path> conf_dirs;
    if (const char *xdg_cfg = std::getenv("XDG_CONFIG_HOME"); xdg_cfg && *xdg_cfg) {
        conf_dirs.push_back(std::filesystem::path(xdg_cfg) / "xdg-desktop-portal");
    } else if (const char *home = std::getenv("HOME"); home && *home) {
        conf_dirs.push_back(std::filesystem::path(home) / ".config" / "xdg-desktop-portal");
    }
    conf_dirs.emplace_back("/etc/xdg-desktop-portal");

    for (const auto &dir : conf_dirs) {
        std::error_code ec;
        if (!std::filesystem::is_directory(dir, ec)) continue;
        for (const auto &entry : std::filesystem::directory_iterator(dir, ec)) {
            std::string fn = entry.path().filename().string();
            if (fn.size() >= 12 && fn.rfind("portals.conf") == fn.size() - 12) {
                parse_portals_conf_file(entry.path(), backends, seen);
            }
        }
    }

    if (bus) {
        const char *methods[2] = {"ListNames", "ListActivatableNames"};
        for (const char *method : methods) {
            GError *err = nullptr;
            GVariant *res = g_dbus_connection_call_sync(
                bus,
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                method,
                nullptr,
                G_VARIANT_TYPE("(as)"),
                G_DBUS_CALL_FLAGS_NONE,
                1000,
                nullptr,
                &err);
            if (err) g_error_free(err);
            if (res) {
                GVariantIter *iter = nullptr;
                g_variant_get(res, "(as)", &iter);
                const char *name = nullptr;
                while (iter && g_variant_iter_next(iter, "&s", &name)) {
                    if (!name) continue;
                    std::string s = name;
                    if (s.rfind("org.freedesktop.impl.portal.desktop.", 0) == 0 &&
                        s != "org.freedesktop.impl.portal.desktop.verso") {
                        push_unique_backend(backends, seen, s);
                    }
                }
                if (iter) g_variant_iter_free(iter);
                g_variant_unref(res);
            }
        }
    }

    return backends;
}

GVariant *build_file_chooser_opts(const PortalOpenSpec &spec, bool include_token) {
    GVariantBuilder opts;
    g_variant_builder_init(&opts, G_VARIANT_TYPE_VARDICT);
    if (include_token) {
        g_variant_builder_add(&opts, "{sv}", "handle_token", g_variant_new_string(spec.token.c_str()));
    }
    g_variant_builder_add(&opts, "{sv}", "modal", g_variant_new_boolean(TRUE));
    g_variant_builder_add(&opts, "{sv}", "multiple", g_variant_new_boolean(spec.multiple ? TRUE : FALSE));

    if (!spec.dir.empty()) {
        GVariant *folder_v = g_variant_new_fixed_array(
            G_VARIANT_TYPE_BYTE, spec.dir.c_str(), spec.dir.size() + 1, sizeof(gchar));
        g_variant_builder_add(&opts, "{sv}", "current_folder", folder_v);
    }

    if (!spec.filters.empty()) {
        GVariantBuilder farr;
        g_variant_builder_init(&farr, G_VARIANT_TYPE("a(sa(us))"));
        for (const auto &fs : spec.filters) {
            GVariantBuilder pat_b;
            g_variant_builder_init(&pat_b, G_VARIANT_TYPE("a(us)"));
            for (const auto &glob : fs.globs) {
                g_variant_builder_add(&pat_b, "(us)", static_cast<guint32>(0), glob.c_str());
            }
            g_variant_builder_add(&farr, "(s@a(us))", fs.name.c_str(), g_variant_builder_end(&pat_b));
        }
        g_variant_builder_add(&opts, "{sv}", "filters", g_variant_builder_end(&farr));
    }

    return g_variant_builder_end(&opts);
}

void try_next_impl_backend(PortalFileReq *req);

void on_impl_open_file_done(GObject *source, GAsyncResult *res, gpointer user_data) {
    auto *req = static_cast<PortalFileReq *>(user_data);
    if (!req || req->finished) return;
    GError *err = nullptr;
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), res, &err);
    if (!reply) {
        if (err) g_error_free(err);
        try_next_impl_backend(req);
        return;
    }

    guint32 response_code = 1;
    GVariant *results = nullptr;
    g_variant_get(reply, "(u@a{sv})", &response_code, &results);

    Janet out_arg = janet_wrap_nil();
    if (response_code == 0 && results) {
        GVariant *uris_v = g_variant_lookup_value(results, "uris", G_VARIANT_TYPE_STRING_ARRAY);
        if (uris_v) {
            JanetArray *paths = janet_array(4);
            GVariantIter iter;
            const char *uri = nullptr;
            g_variant_iter_init(&iter, uris_v);
            while (g_variant_iter_next(&iter, "&s", &uri)) {
                if (!uri) continue;
                GError *ferr = nullptr;
                char *fpath = g_filename_from_uri(uri, nullptr, &ferr);
                if (fpath) {
                    janet_array_push(paths, jhelp::make_str(fpath));
                    g_free(fpath);
                } else {
                    janet_array_push(paths, jhelp::make_str(uri));
                }
                if (ferr) g_error_free(ferr);
            }
            if (paths->count > 0) {
                out_arg = janet_wrap_array(paths);
            }
            g_variant_unref(uris_v);
        }
    }
    if (results) g_variant_unref(results);
    g_variant_unref(reply);
    finish_portal_req(req, out_arg);
}

void try_next_impl_backend(PortalFileReq *req) {
    if (!req || req->finished) return;
    if (!req->bus || req->impl_idx >= req->impl_backends.size()) {
        std::string msg = req->initial_err.empty()
                              ? "Desktop portal unavailable; opening built-in file browser"
                              : ("Portal unavailable (" + req->initial_err + "); opening built-in file browser");
        App::instance().notify("warn", msg, 3500);
        finish_portal_req(req, janet_ckeywordv("fallback"));
        return;
    }

    const std::string backend = req->impl_backends[req->impl_idx++];
    g_dbus_connection_call(
        req->bus,
        backend.c_str(),
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.impl.portal.FileChooser",
        "OpenFile",
        g_variant_new("(osss@a{sv})",
                      req->spec.request_path.c_str(),
                      "verso",
                      req->parent_window_id.c_str(),
                      req->spec.title.c_str(),
                      build_file_chooser_opts(req->spec, false)),
        G_VARIANT_TYPE("(ua{sv})"),
        G_DBUS_CALL_FLAGS_NONE,
        G_MAXINT,
        nullptr,
        on_impl_open_file_done,
        req);
}

void on_open_file_call_done(GObject *source, GAsyncResult *res, gpointer user_data) {
    auto *req = static_cast<PortalFileReq *>(user_data);
    // req may already be freed: check finished before touching any field.
    if (!req || req->finished) return;
    GError *err = nullptr;
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), res, &err);
    if (!reply) {
        req->initial_err = (err && err->message) ? err->message : "unknown failure";
        if (err) g_error_free(err);
        if (req->sub_id != 0 && req->bus) {
            g_dbus_connection_signal_unsubscribe(req->bus, req->sub_id);
            req->sub_id = 0;
        }
        req->impl_backends = discover_impl_file_chooser_backends(req->bus);
        req->impl_idx = 0;
        try_next_impl_backend(req);
        return;
    }

    const char *actual_path = nullptr;
    g_variant_get(reply, "(&o)", &actual_path);
    if (actual_path && *actual_path && req->spec.request_path != actual_path && !req->finished) {
        if (req->sub_id != 0) {
            g_dbus_connection_signal_unsubscribe(req->bus, req->sub_id);
        }
        req->spec.request_path = actual_path;
        req->sub_id = g_dbus_connection_signal_subscribe(
            req->bus,
            "org.freedesktop.portal.Desktop",
            "org.freedesktop.portal.Request",
            "Response",
            req->spec.request_path.c_str(),
            nullptr,
            G_DBUS_SIGNAL_FLAGS_NONE,
            on_portal_response,
            req,
            nullptr);
    }
    g_variant_unref(reply);
}

void dispatch_dbus_open_file(PortalFileReq *req, const std::string &parent_window_id) {
    if (!req || req->dispatched || req->finished) return;
    req->dispatched = true;
    req->parent_window_id = parent_window_id;
    if (req->export_timeout_id != 0) {
        g_source_remove(req->export_timeout_id);
        req->export_timeout_id = 0;
    }

    GError *err = nullptr;
    req->bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &err);
    if (!req->bus) {
        std::string msg = "Portal session D-Bus unavailable: ";
        msg += (err && err->message) ? err->message : "session bus unavailable";
        if (err) g_error_free(err);
        App::instance().notify("warn", msg + "; opening built-in file browser", 3500);
        finish_portal_req(req, janet_ckeywordv("fallback"));
        return;
    }

    const char *unique_name = g_dbus_connection_get_unique_name(req->bus);
    std::string sanitized = sanitize_dbus_sender(unique_name);
    if (!sanitized.empty()) {
        req->spec.request_path = "/org/freedesktop/portal/desktop/request/" + sanitized + "/" + req->spec.token;
    }

    // Subscribe BEFORE issuing OpenFile so fast responses cannot race the handler
    req->sub_id = g_dbus_connection_signal_subscribe(
        req->bus,
        "org.freedesktop.portal.Desktop",
        "org.freedesktop.portal.Request",
        "Response",
        req->spec.request_path.c_str(),
        nullptr,
        G_DBUS_SIGNAL_FLAGS_NONE,
        on_portal_response,
        req,
        nullptr);

    g_dbus_connection_call(
        req->bus,
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.portal.FileChooser",
        "OpenFile",
        g_variant_new("(ss@a{sv})",
                      parent_window_id.c_str(),
                      req->spec.title.c_str(),
                      build_file_chooser_opts(req->spec, true)),
        G_VARIANT_TYPE("(o)"),
        G_DBUS_CALL_FLAGS_NONE,
        -1,
        nullptr,
        on_open_file_call_done,
        req);
}

#ifdef GDK_WINDOWING_WAYLAND
void on_wayland_handle_exported(GdkToplevel * /*toplevel*/, const char *handle, gpointer user_data) {
    auto *req = static_cast<PortalFileReq *>(user_data);
    if (!req || req->dispatched || req->finished) return;
    if (handle && *handle) {
        req->wayland_handle = handle;
        dispatch_dbus_open_file(req, std::string("wayland:") + handle);
    } else {
        dispatch_dbus_open_file(req, "");
    }
}
#endif

gboolean on_wayland_export_timeout(gpointer user_data) {
    auto *req = static_cast<PortalFileReq *>(user_data);
    if (!req) return G_SOURCE_REMOVE;
    req->export_timeout_id = 0;
    if (!req->dispatched && !req->finished) {
        dispatch_dbus_open_file(req, "");
    }
    return G_SOURCE_REMOVE;
}

std::atomic<uint64_t> g_portal_seq{1};

extern "C" Janet cfun_portal_open_file(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    Janet opts = janet_wrap_nil();
    Janet cb_val = janet_wrap_nil();
    if (argc == 1) {
        cb_val = janet_wrap_function(janet_getfunction(argv, 0));
    } else if (janet_checktype(argv[0], JANET_FUNCTION)) {
        // Also tolerate (portal/file/open cb opts)
        cb_val = argv[0];
        opts = argv[1];
    } else {
        opts = argv[0];
        cb_val = janet_wrap_function(janet_getfunction(argv, 1));
    }

    return jhelp::safe_cfun([&]() -> Janet {
        uint64_t seq = g_portal_seq.fetch_add(1, std::memory_order_relaxed);
        auto *req = new PortalFileReq();
        req->cb_id = MainCallbackStore::instance().store(cb_val);
        req->spec = build_open_file_spec(nullptr, seq, opts);

        GtkWindow *parent = nullptr;
        if (Frame *f = App::instance().current_frame()) {
            parent = f->gtk_window();
        }
        if (parent) {
            req->parent_win = GTK_WINDOW(g_object_ref(parent));
#ifdef GDK_WINDOWING_WAYLAND
            if (GdkSurface *surf = gtk_native_get_surface(GTK_NATIVE(parent));
                surf && GDK_IS_WAYLAND_TOPLEVEL(surf)) {
                if (gdk_wayland_toplevel_export_handle(
                        GDK_WAYLAND_TOPLEVEL(surf), on_wayland_handle_exported, req, nullptr)) {
                    req->export_timeout_id = g_timeout_add(150, on_wayland_export_timeout, req);
                    return janet_wrap_true();
                }
            }
#endif
        }
        dispatch_dbus_open_file(req, "");
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_portal_build_spec(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 2);
    Janet opts = argc >= 1 ? argv[0] : janet_wrap_nil();
    const char *sender = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? janet_getcstring(argv, 1) : ":1.42";
    return jhelp::safe_cfun([&]() -> Janet {
        uint64_t seq = g_portal_seq.fetch_add(1, std::memory_order_relaxed);
        PortalOpenSpec s = build_open_file_spec(sender, seq, opts);

        JanetTable *out = janet_table(5);
        janet_table_put(out, janet_ckeywordv("token"), jhelp::make_str(s.token));
        janet_table_put(out, janet_ckeywordv("request-path"), jhelp::make_str(s.request_path));
        janet_table_put(out, janet_ckeywordv("title"), jhelp::make_str(s.title));
        janet_table_put(out, janet_ckeywordv("multiple"), janet_wrap_boolean(s.multiple ? 1 : 0));

        JanetArray *farr = janet_array(static_cast<int32_t>(s.filters.size()));
        for (const auto &fs : s.filters) {
            JanetTable *ft = janet_table(2);
            janet_table_put(ft, janet_ckeywordv("name"), jhelp::make_str(fs.name));
            JanetArray *garr = janet_array(static_cast<int32_t>(fs.globs.size()));
            for (const auto &g : fs.globs) janet_array_push(garr, jhelp::make_str(g));
            janet_table_put(ft, janet_ckeywordv("globs"), janet_wrap_array(garr));
            janet_array_push(farr, janet_wrap_table(ft));
        }
        janet_table_put(out, janet_ckeywordv("filters"), janet_wrap_array(farr));
        return janet_wrap_table(out);
    });
}

struct PortalUriReq {
    uint64_t cb_id = 0;
    std::string uri;
};

bool spawn_xdg_open_uri(const std::string &uri) {
    if (uri.empty()) return false;
    gchar *argv[3] = {const_cast<gchar *>("xdg-open"), const_cast<gchar *>(uri.c_str()), nullptr};
    GError *err = nullptr;
    gboolean ok = g_spawn_async(nullptr, argv, nullptr, G_SPAWN_SEARCH_PATH, nullptr, nullptr, nullptr, &err);
    if (err) g_error_free(err);
    return ok == TRUE;
}

void on_open_uri_done(GObject *source, GAsyncResult *res, gpointer user_data) {
    auto *ureq = static_cast<PortalUriReq *>(user_data);
    JanetRoot cb = MainCallbackStore::instance().take(ureq->cb_id);
    std::string uri = std::move(ureq->uri);
    delete ureq;

    GError *err = nullptr;
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), res, &err);
    bool ok = (reply != nullptr);
    std::string err_str = err ? err->message : "";
    if (err) g_error_free(err);
    if (reply) g_variant_unref(reply);
    if (!ok) {
        if (spawn_xdg_open_uri(uri)) {
            ok = true;
            err_str.clear();
        } else if (!err_str.empty()) {
            App::instance().notify("error", "Portal OpenURI error: " + err_str, 4000);
        }
    }

    if (JanetFunction *fn = cb.as_function()) {
        Janet args[2] = {janet_wrap_boolean(ok ? 1 : 0),
                         err_str.empty() ? janet_wrap_nil() : jhelp::make_str(err_str)};
        JanetVm::instance().pcall(fn, 2, args);
    }
}

extern "C" Janet cfun_portal_open_uri(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const char *uri_c = janet_getcstring(argv, 0);
    Janet cb_val = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL))
                       ? janet_wrap_function(janet_getfunction(argv, 1))
                       : janet_wrap_nil();

    return jhelp::safe_cfun([&]() -> Janet {
        std::string uri = uri_c ? uri_c : "";
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        GError *err = nullptr;
        GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &err);
        if (!bus) {
            std::string msg = err ? err->message : "D-Bus session unavailable";
            if (err) g_error_free(err);
            bool spawned = spawn_xdg_open_uri(uri);
            if (!spawned) {
                App::instance().notify("error", "Portal OpenURI error: " + msg, 4000);
            }
            JanetRoot cb = MainCallbackStore::instance().take(cb_id);
            if (JanetFunction *fn = cb.as_function()) {
                Janet args[2] = {janet_wrap_boolean(spawned ? 1 : 0),
                                 spawned ? janet_wrap_nil() : jhelp::make_str(msg)};
                JanetVm::instance().pcall(fn, 2, args);
            }
            return janet_wrap_boolean(spawned ? 1 : 0);
        }
        auto *ureq = new PortalUriReq{cb_id, uri};
        GVariantBuilder opts;
        g_variant_builder_init(&opts, G_VARIANT_TYPE_VARDICT);
        g_dbus_connection_call(
            bus,
            "org.freedesktop.portal.Desktop",
            "/org/freedesktop/portal/desktop",
            "org.freedesktop.portal.OpenURI",
            "OpenURI",
            g_variant_new("(ss@a{sv})", "", uri.c_str(), g_variant_builder_end(&opts)),
            G_VARIANT_TYPE("(o)"),
            G_DBUS_CALL_FLAGS_NONE,
            -1,
            nullptr,
            on_open_uri_done,
            ureq);
        g_object_unref(bus);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_portal_discover_backends(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        GError *err = nullptr;
        GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &err);
        if (err) g_error_free(err);
        auto names = discover_impl_file_chooser_backends(bus);
        if (bus) g_object_unref(bus);
        JanetArray *arr = janet_array(static_cast<int32_t>(names.size()));
        for (const auto &n : names) {
            janet_array_push(arr, jhelp::make_str(n));
        }
        return janet_wrap_array(arr);
    });
}

const JanetReg portal_cfuns[] = {
    {"file/open", cfun_portal_open_file, "(portal/file/open &opt opts callback)\nOpen native Wayland portal FileChooser via GDBus."},
    {"uri/open", cfun_portal_open_uri, "(portal/uri/open uri &opt callback)\nOpen an external URI via org.freedesktop.portal.OpenURI or xdg-open fallback."},
    {"file/spec", cfun_portal_build_spec, "(portal/file/spec &opt opts sender)\nConstruct portal OpenFile request metadata for testing/inspection."},
    {"backend/discover", cfun_portal_discover_backends, "(portal/backend/discover)\nDiscover configured or running org.freedesktop.impl.portal.FileChooser backends."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_portal_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "portal", portal_cfuns);
}

} // namespace lr
