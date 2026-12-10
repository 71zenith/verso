#include "ui/app.hpp"
#include "core/database.hpp"
#include "core/jobs.hpp"
#include "doc/doc_view.hpp"
#include "ext/extensions.hpp"
#include "janet/bindings.hpp"
#include "janet/helpers.hpp"
#include "ui/canvas_view.hpp"
#include "ui/list_view.hpp"
#include "ui/theme_css.hpp"

#include <curl/curl.h>
#include <glib-unix.h>

#include <algorithm>
#include <csignal>
#include <cstdio>
#include <limits>
#include <memory>

namespace lr {

App &App::instance() {
    static App inst;
    return inst;
}

void App::init_css() {
    if (css_provider_) return;
    if (GtkSettings *settings = gtk_settings_get_default()) g_object_set(settings, "gtk-cursor-blink", FALSE, nullptr);
    css_provider_ = gtk_css_provider_new();
    gtk_css_provider_load_from_string(css_provider_, kDefaultThemeCss);
    css_vars_provider_ = gtk_css_provider_new();
    if (GdkDisplay *disp = gdk_display_get_default()) {
        gtk_style_context_add_provider_for_display(
            disp, GTK_STYLE_PROVIDER(css_provider_), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
        gtk_style_context_add_provider_for_display(
            disp, GTK_STYLE_PROVIDER(css_vars_provider_), GTK_STYLE_PROVIDER_PRIORITY_USER);
    }
}

void App::load_css(const std::string &css) {
    init_css();
    if (css_vars_provider_) gtk_css_provider_load_from_string(css_vars_provider_, css.c_str());
}

bool call_vm_global_safe(const char *name, Janet *out, int32_t argc, const Janet *argv) {
    auto &vm = JanetVm::instance();
    if (!vm.env() || !name) return false;
    App::ScopedCallContext call_ctx(name);
    try {
        return vm.call_global(name, argc, argv, out);
    } catch (const std::exception &e) {
        App::instance().report_policy_error(e.what(), name);
        return false;
    } catch (...) {
        App::instance().report_policy_error("unknown C++ exception", name);
        return false;
    }
}

void App::report_policy_error(const std::string &err, const char *ctx) {
    if (reporting_error_) return;
    reporting_error_ = true;
    const char *resolved_ctx = (ctx && *ctx) ? ctx : (active_call_ctx_ ? active_call_ctx_ : "vm");
    try {
        auto &vm = JanetVm::instance();
        bool handled_by_janet = false;
        if (vm.env()) {
            Janet argv[2] = {jhelp::make_str(err), jhelp::make_str(resolved_ctx)};
            Janet out = janet_wrap_nil();
            handled_by_janet = vm.call_global("errors/on-cpp-error", 2, argv, &out) && janet_truthy(out);
        }
        if (!handled_by_janet) {
            log_to_janet("error", err);
        }
        if (Frame *f = current_frame()) {
            f->append_repl_line("[ERR] " + err);
            show_toast("error", err, 5000);
        }
    } catch (...) {
        // Error reporter itself must never unwind through GTK callbacks.
    }
    reporting_error_ = false;
}

void App::call_hook_safe(const char *hook_name, const std::vector<Janet> &args) {
    auto &vm = JanetVm::instance();
    if (!vm.is_ready() || !vm.is_main_thread() || !hook_name || !*hook_name) return;
    ScopedCallContext call_ctx(hook_name);
    try {
        vm.call_hook_global(hook_name, static_cast<int>(args.size()), args.empty() ? nullptr : args.data());
    } catch (const std::exception &e) {
        report_policy_error(e.what(), hook_name);
    } catch (...) {
        report_policy_error("unknown C++ exception", hook_name);
    }
}

void App::on_app_activate(GtkApplication *gtk_app, gpointer user_data) {
    auto *self = static_cast<App *>(user_data);
    if (self->held_) return;
    g_application_hold(G_APPLICATION(gtk_app));
    self->held_ = true;
    self->quitting_ = false;

    self->sigint_id_ = g_unix_signal_add(
        SIGINT,
        [](gpointer ud) -> gboolean {
            auto *app = static_cast<App *>(ud);
            app->sigint_id_ = 0;
            app->quit();
            return G_SOURCE_REMOVE;
        },
        self);
    self->sigterm_id_ = g_unix_signal_add(
        SIGTERM,
        [](gpointer ud) -> gboolean {
            auto *app = static_cast<App *>(ud);
            app->sigterm_id_ = 0;
            app->quit();
            return G_SOURCE_REMOVE;
        },
        self);

    self->init_css();
    Database::instance().open();

    auto &vm = JanetVm::instance();
    {
        // Startup sentinel: verify hook dispatch before VM init is an ignored no-op.
        const uint64_t pre_count = vm.hook_dispatch_count();
        self->fire_hook("on-pre-vm-init", "sentinel", 1);
        self->pre_init_hook_ignored_ = (vm.hook_dispatch_count() == pre_count);
    }
    if (!vm.init()) {
        self->exit_code_ = 1;
        self->quit();
        return;
    }
    register_janet_bindings(vm.env());

    if (self->runtime_dir_.empty() || !std::filesystem::exists(self->runtime_dir_ / "init.janet")) {
        std::fprintf(stderr, "verso: fatal: runtime/init.janet not found in '%s'\n", self->runtime_dir_.c_str());
        self->exit_code_ = 1;
        self->quit();
        return;
    }

    std::string rt_err;
    if (!vm.load_runtime(self->runtime_dir_, &rt_err)) {
        std::fprintf(stderr,
                     "verso: fatal Janet error during startup:\n%s\n"
                     "(Check runtime/init.janet and your init file; --init-file <path> selects an alternate config)\n",
                     rt_err.c_str());
        self->exit_code_ = 2; // distinct from transient failures so systemd will not restart forever
        self->quit();
        return;
    }

    vm.set_error_sink([self](const std::string &err) {
        self->report_policy_error(err, nullptr);
    });

    if (self->launch_opts_.check_config) {
        self->quit();
        return;
    }

    {
        std::string ipc_err;
        if (!self->ipc_.start(self->sock_path_, ipc_err)) {
            std::fprintf(stderr, "verso: IPC error: %s\n", ipc_err.c_str());
            self->exit_code_ = 1;
            self->quit();
            return;
        }
    }

    self->call_hook_safe("on-daemon-start", {});
}

int App::run_gtk_lifecycle(const std::filesystem::path &sock_path,
                           const std::filesystem::path &runtime_dir,
                           const AppLaunchOpts &opts) {
    sock_path_ = sock_path;
    runtime_dir_ = runtime_dir;
    launch_opts_ = opts;
    exit_code_ = 0;
    quitting_ = false;
    curl_global_init(CURL_GLOBAL_DEFAULT);

    const char *app_id = "org.verso.Daemon";
    gtk_app_ = gtk_application_new(app_id, G_APPLICATION_NON_UNIQUE);
    g_signal_connect(gtk_app_, "activate", G_CALLBACK(on_app_activate), this);

    int status = g_application_run(G_APPLICATION(gtk_app_), 0, nullptr);

    if (sigint_id_ != 0) {
        g_source_remove(sigint_id_);
        sigint_id_ = 0;
    }
    if (sigterm_id_ != 0) {
        g_source_remove(sigterm_id_);
        sigterm_id_ = 0;
    }

    // Cancel GLib sources before dropping entries to avoid stale user_data pointers.
    while (!timers_.empty()) cancel_timer(timers_.begin()->first);
    while (!watches_.empty()) remove_watch(watches_.begin()->first);
    frames_.clear();
    buffers_.clear();
    buffer_order_.clear();
    pane_to_frame_.clear();
    for (auto &[id, tex] : textures_) if (tex) g_object_unref(tex);
    textures_.clear();

    ipc_.stop();
    shutdown_proc_ext();
    pool_.shutdown();
    JobRegistry::instance().clear();
    shutdown_audio_ext();
    MainCallbackStore::instance().clear();
    JanetVm::instance().shutdown();
    Database::instance().close();
    curl_global_cleanup();

    if (css_provider_) {
        g_object_unref(css_provider_);
        css_provider_ = nullptr;
    }
    if (css_vars_provider_) {
        g_object_unref(css_vars_provider_);
        css_vars_provider_ = nullptr;
    }
    if (gtk_app_) {
        g_object_unref(gtk_app_);
        gtk_app_ = nullptr;
    }
    return exit_code_ != 0 ? exit_code_ : status;
}

int App::run_daemon(const std::filesystem::path &sock_path,
                    const std::filesystem::path &runtime_dir,
                    const AppLaunchOpts &opts) {
    return run_gtk_lifecycle(sock_path, runtime_dir, opts);
}

int App::run_dump_api(const std::filesystem::path &runtime_dir,
                      const std::string &section,
                      bool as_json,
                      const AppLaunchOpts &opts) {
    if (runtime_dir.empty() || !std::filesystem::exists(runtime_dir / "init.janet")) {
        std::fprintf(stderr, "verso: fatal: runtime/init.janet not found in '%s'\n", runtime_dir.c_str());
        return 1;
    }

    launch_opts_ = opts;
    if (launch_opts_.init_file.empty()) {
        launch_opts_.no_init = true;
    }
    if (!Database::instance().open(":memory:")) {
        std::fprintf(stderr, "verso: failed to open in-memory database\n");
        return 1;
    }

    auto &vm = JanetVm::instance();
    if (!vm.init()) {
        Database::instance().close();
        return 1;
    }
    register_janet_bindings(vm.env());

    auto shutdown_headless = [&]() {
        pool_.shutdown();
        JobRegistry::instance().clear();
        shutdown_audio_ext();
        MainCallbackStore::instance().clear();
        vm.shutdown();
        buffers_.clear();
        buffer_order_.clear();
        pane_to_frame_.clear();
        Database::instance().close();
    };

    std::string err;
    if (!vm.load_runtime(runtime_dir, &err)) {
        std::fprintf(stderr, "verso: failed loading runtime: %s\n", err.c_str());
        shutdown_headless();
        return 1;
    }

    const std::string sec = section.empty() ? "all" : section;
    Janet argv[2] = {
        janet_ckeywordv(as_json ? "json" : "text"),
        janet_ckeywordv(sec.c_str()),
    };
    Janet out = janet_wrap_nil();
    if (!vm.call_global("help/dump-api", 2, argv, &out, &err)) {
        std::fprintf(stderr, "verso: help/dump-api failed: %s\n", err.c_str());
        shutdown_headless();
        return 1;
    }

    if (janet_checktype(out, JANET_STRING) || janet_checktype(out, JANET_BUFFER)) {
        std::string txt = jhelp::to_std_string(out);
        std::fwrite(txt.data(), 1, txt.size(), stdout);
        if (txt.empty() || txt.back() != '\n') std::fputc('\n', stdout);
    } else {
        std::string s = vm.format_value(out);
        std::printf("%s\n", s.c_str());
    }
    std::fflush(stdout);
    shutdown_headless();
    return 0;
}

void App::quit() {
    if (quitting_) return;
    quitting_ = true;
    if (JanetVm::instance().env()) call_hook_safe("on-daemon-quit", {});
    if (gtk_app_) {
        std::vector<FrameId> fids;
        fids.reserve(frames_.size());
        for (const auto &[fid, _] : frames_) fids.push_back(fid);
        for (FrameId fid : fids) close_frame(fid);
        if (held_) {
            g_application_release(G_APPLICATION(gtk_app_));
            held_ = false;
        }
        g_application_quit(G_APPLICATION(gtk_app_));
    }
}

std::vector<FrameId> App::frame_ids() const {
    std::vector<FrameId> out;
    out.reserve(frames_.size());
    for (const auto &[fid, frame] : frames_) if (frame && !frame->is_closing()) out.push_back(fid);
    std::sort(out.begin(), out.end());
    return out;
}

void App::set_capture_mode(bool capture) {
    capture_mode_ = capture;
}

FrameId App::create_frame(const std::string &title, int width, int height, BufId buf_id) {
    if (!gtk_app_) return 0;
    if (buf_id == 0 || !get_buffer(buf_id)) buf_id = create_buffer(BufType::Text, "scratch", true);

    FrameId fid = next_handle_id();
    PaneId pid = next_handle_id();
    pane_to_frame_[pid] = fid;

    auto frame = std::make_unique<Frame>(fid, gtk_app_, title, width, height, buf_id, pid);
    if (!activation_token_.empty()) {
        frame->present_with_token(activation_token_);
        activation_token_.clear();
    }
    FrameId prev_fid = current_frame_id_;
    frames_.emplace(fid, std::move(frame));
    if (Frame *f = get_frame(fid)) f->panes().mount_pending_components();
    current_frame_id_ = fid;

    call_hook_safe("on-frame-new", {jhelp::make_id(fid)});
    if (prev_fid != fid) fire_hook("on-frame-focus", jhelp::make_id(fid));
    notify_pane_focused(pid);
    call_hook_safe("on-buf-switch", {jhelp::make_id(buf_id)});
    return fid;
}

bool App::close_frame(FrameId fid) {
    auto it = frames_.find(fid);
    if (it == frames_.end()) return false;
    Frame *frame = it->second.get();

    // Teardown is deferred: child "destroy" handlers still reference the Frame.
    frame->close_window();
    if (current_frame_id_ == fid) {
        current_frame_id_ = 0;
        FrameId next_fid = 0;
        PaneId next_pid = 0;
        for (const auto &[other_fid, other] : frames_) {
            if (other_fid != fid && other && !other->is_closing()) {
                current_frame_id_ = other_fid;
                next_fid = other_fid;
                next_pid = other->focused_pane();
                break;
            }
        }
        if (next_fid != 0) {
            fire_hook("on-frame-focus", jhelp::make_id(next_fid));
            notify_pane_focused(next_pid);
        }
    }
    // Deferred destroy notification performs teardown exactly once.
    return true;
}

void App::on_frame_destroyed(FrameId fid) {
    auto it = frames_.find(fid);
    if (it == frames_.end()) return;

    std::vector<PaneId> pids;
    it->second->panes().collect_panes(pids);
    for (PaneId pid : pids) {
        if (pid == last_focused_pane_id_) last_focused_pane_id_ = 0;
        if (auto *pn = it->second->panes().find_pane(pid)) detach_pane_from_buffer(pid, pn->buf_id);
        pane_to_frame_.erase(pid);
    }

    auto owned = std::move(it->second);
    frames_.erase(it);
    if (current_frame_id_ == fid) {
        current_frame_id_ = 0;
        FrameId next_fid = 0;
        PaneId next_pid = 0;
        for (const auto &[other_fid, other] : frames_) {
            if (other && !other->is_closing()) {
                current_frame_id_ = other_fid;
                next_fid = other_fid;
                next_pid = other->focused_pane();
                break;
            }
        }
        if (next_fid != 0) {
            fire_hook("on-frame-focus", jhelp::make_id(next_fid));
            notify_pane_focused(next_pid);
        }
    }
    if (JanetVm::instance().env()) call_hook_safe("on-frame-close", {jhelp::make_id(fid)});
}

Frame *App::get_frame(FrameId fid) {
    auto it = frames_.find(fid);
    return it == frames_.end() ? nullptr : it->second.get();
}

Frame *App::current_frame() {
    if (current_frame_id_ != 0)
        if (Frame *f = get_frame(current_frame_id_); f && !f->is_closing()) return f;
    for (const auto &[fid, frame] : frames_) if (frame && !frame->is_closing()) return frame.get();
    return nullptr;
}

Frame *App::frame_for_pane(PaneId pid) {
    if (pid == 0) return nullptr;
    if (const UiNode *pn = UiNodeRegistry::instance().find_by_pane(pid)) {
        return get_frame(pn->frame_id);
    }
    auto it = pane_to_frame_.find(pid);
    if (it == pane_to_frame_.end()) return nullptr;
    return get_frame(it->second);
}

Frame *App::frame_for_widget(GtkWidget *w) {
    if (!w) return nullptr;
    GtkRoot *root = gtk_widget_get_root(w);
    if (!root) return nullptr;
    for (const auto &[fid, frame] : frames_) {
        (void)fid;
        if (frame && !frame->is_closing() && GTK_ROOT(frame->gtk_window()) == root) {
            return frame.get();
        }
    }
    return nullptr;
}

void App::clear_last_focused_pane(PaneId pid) {
    if (pid != 0 && last_focused_pane_id_ == pid) {
        last_focused_pane_id_ = 0;
    }
}

void App::set_current_frame(FrameId fid) {
    Frame *f = get_frame(fid);
    if (!f || f->is_closing() || current_frame_id_ == fid) return;
    current_frame_id_ = fid;
    fire_hook("on-frame-focus", jhelp::make_id(fid));
    if (f->focused_pane() != 0) notify_pane_focused(f->focused_pane());
}

void App::notify_pane_focused(PaneId pid) {
    if (pid == 0 || pid == last_focused_pane_id_) return;
    last_focused_pane_id_ = pid;
    fire_hook("on-pane-focus", jhelp::make_id(pid));
}

PaneNode *App::find_pane(PaneId pane_id, Frame **out_frame) {
    auto it = pane_to_frame_.find(pane_id);
    if (it == pane_to_frame_.end()) return nullptr;
    Frame *f = get_frame(it->second);
    if (!f) return nullptr;
    if (out_frame) *out_frame = f;
    return f->panes().find_pane(pane_id);
}

void App::sync_frame_panes(FrameId fid) {
    Frame *f = get_frame(fid);
    if (!f) return;
    for (auto it = pane_to_frame_.begin(); it != pane_to_frame_.end();) {
        if (it->second == fid) it = pane_to_frame_.erase(it);
        else ++it;
    }
    std::vector<PaneId> pids;
    f->panes().collect_panes(pids);
    for (PaneId pid : pids) pane_to_frame_[pid] = fid;
}

PaneId App::split_pane(PaneId pane_id, bool horizontal, BufId new_buf_id, double first_ratio) {
    Frame *f = nullptr;
    PaneNode *pn = find_pane(pane_id, &f);
    if (!pn || !f) return 0;

    if (new_buf_id == 0 || !get_buffer(new_buf_id)) new_buf_id = pn->buf_id;
    PaneId new_pid = next_handle_id();
    pane_to_frame_[new_pid] = f->id();
    if (!f->panes().split_pane(pane_id, horizontal, new_pid, new_buf_id, first_ratio)) {
        pane_to_frame_.erase(new_pid);
        return 0;
    }
    f->set_focused_pane(new_pid);
    FrameId fid = f->id();
    call_hook_safe("on-pane-new", {jhelp::make_id(new_pid), jhelp::make_id(fid)});
    fire_hook("on-pane-layout", jhelp::make_id(fid));
    WorkerPool::post_main([this, fid]() { redraw_frame_panes(fid); });
    return new_pid;
}

bool App::close_pane(PaneId pane_id) {
    Frame *f = nullptr;
    if (!find_pane(pane_id, &f) || !f) return false;
    PaneId structural = 0;
    if (!f->panes().close_pane(pane_id, structural)) return false;
    pane_to_frame_.erase(pane_id);
    if (last_focused_pane_id_ == pane_id) last_focused_pane_id_ = 0;
    if (f->focused_pane() == pane_id) {
        std::vector<PaneId> remaining;
        f->panes().collect_panes(remaining);
        std::vector<uint64_t> valid(remaining.begin(), remaining.end());
        Janet arg = janet_wrap_array(janet_array(static_cast<int32_t>(remaining.size())));
        for (PaneId p : remaining) janet_array_push(janet_unwrap_array(arg), jhelp::make_id(p));
        PaneId chosen = static_cast<PaneId>(ask_janet_id("pane/fallback", arg, valid));
        if (chosen == 0) chosen = structural;
        f->set_focused_pane(chosen);
    }
    call_hook_safe("on-pane-close", {jhelp::make_id(pane_id)});
    FrameId fid = f->id();
    fire_hook("on-pane-layout", jhelp::make_id(fid));
    WorkerPool::post_main([this, fid]() { redraw_frame_panes(fid); });
    return true;
}

bool App::close_other_panes(PaneId pane_id) {
    Frame *f = nullptr;
    if (!find_pane(pane_id, &f) || !f) return false;
    std::vector<PaneId> before_panes;
    f->panes().collect_panes(before_panes);
    if (!f->panes().close_others(pane_id)) return false;
    sync_frame_panes(f->id());
    for (PaneId old_pid : before_panes) {
        if (old_pid != pane_id) {
            if (last_focused_pane_id_ == old_pid) last_focused_pane_id_ = 0;
            call_hook_safe("on-pane-close", {jhelp::make_id(old_pid)});
        }
    }
    f->set_focused_pane(pane_id);
    FrameId fid = f->id();
    fire_hook("on-pane-layout", jhelp::make_id(fid));
    WorkerPool::post_main([this, fid]() { redraw_frame_panes(fid); });
    return true;
}

void App::balance_panes(FrameId fid) {
    if (Frame *f = get_frame(fid)) {
        f->panes().balance();
        fire_hook("on-pane-layout", jhelp::make_id(fid));
        redraw_frame_panes(fid);
    }
}

bool App::resize_pane_dir(PaneId pane_id, const std::string &dir, int delta_px) {
    Frame *f = nullptr;
    if (!find_pane(pane_id, &f) || !f) return false;
    if (!f->panes().resize_pane(pane_id, dir, delta_px)) return false;
    FrameId fid = f->id();
    fire_hook("on-pane-layout", jhelp::make_id(fid));
    WorkerPool::post_main([this, fid]() {
        redraw_frame_panes(fid);
        call_hook_safe("on-header-refresh", {});
    });
    return true;
}

void App::redraw_frame_panes(FrameId fid) {
    Frame *f = get_frame(fid);
    if (!f) return;
    f->panes().redraw_all();
    if (f->root_overlay()) gtk_widget_queue_allocate(GTK_WIDGET(f->root_overlay()));
}

bool App::focus_pane_dir(FrameId fid, const std::string &dir) {
    Frame *f = get_frame(fid);
    if (!f) return false;
    PaneId target = f->panes().find_neighbor(f->focused_pane(), dir);
    if (target == 0) return false;
    return focus_pane_by_id(target);
}

bool App::swap_pane_dir(FrameId fid, const std::string &dir) {
    Frame *f = get_frame(fid);
    if (!f) return false;
    PaneId cur = f->focused_pane();
    PaneId target = f->panes().find_neighbor(cur, dir);
    if (target == 0) return false;
    if (!f->panes().swap_panes(cur, target)) return false;
    f->set_focused_pane(target);
    fire_hook("on-pane-layout", jhelp::make_id(fid));
    return true;
}

bool App::undo_pane_layout(FrameId fid) {
    Frame *f = get_frame(fid);
    if (!f) return false;
    PaneId focus = 0;
    if (!f->panes().undo(focus)) return false;
    sync_frame_panes(fid);
    if (focus != 0) f->set_focused_pane(focus);
    fire_hook("on-pane-layout", jhelp::make_id(fid));
    WorkerPool::post_main([this, fid]() { redraw_frame_panes(fid); });
    return true;
}

bool App::redo_pane_layout(FrameId fid) {
    Frame *f = get_frame(fid);
    if (!f) return false;
    PaneId focus = 0;
    if (!f->panes().redo(focus)) return false;
    sync_frame_panes(fid);
    if (focus != 0) f->set_focused_pane(focus);
    fire_hook("on-pane-layout", jhelp::make_id(fid));
    WorkerPool::post_main([this, fid]() { redraw_frame_panes(fid); });
    return true;
}

bool App::set_pane_buf(PaneId pane_id, BufId buf_id) {
    Frame *f = nullptr;
    auto buf = get_buffer(buf_id);
    if (!find_pane(pane_id, &f) || !f || !buf) return false;
    f->panes().set_pane_buffer(pane_id, buf_id);
    // Re-apply focus after widget replacement; :repl focuses history, not entry.
    if (f->focused_pane() == pane_id) f->set_focused_pane(pane_id);
    call_hook_safe("on-buf-switch", {jhelp::make_id(buf_id)});
    return true;
}

bool App::focus_pane_by_id(PaneId pane_id) {
    Frame *f = nullptr;
    PaneNode *pn = find_pane(pane_id, &f);
    if (!pn || !f) return false;
    set_current_frame(f->id());
    f->set_focused_pane(pane_id);
    call_hook_safe("on-buf-switch", {jhelp::make_id(pn->buf_id)});
    return true;
}

BufId App::create_buffer(BufType type, const std::string &title, bool is_internal) {
    BufId id = next_handle_id();
    auto buf = std::make_shared<BufferModel>();
    buf->id = id;
    buf->type = type;
    buf->internal = is_internal;
    buf->title = title.empty() ? ("buf-" + std::to_string(id)) : title;
    if (type == BufType::List || type == BufType::Grid) buf->list_store = g_list_store_new(LR_TYPE_LIST_ITEM);
    else if (type == BufType::Text) buf->text_buffer = gtk_text_buffer_new(nullptr);
    buffers_.emplace(id, buf);
    buffer_order_.push_back(id);
    call_hook_safe("on-buffer-create", {jhelp::make_id(id)});
    return id;
}

BufId App::open_document_buffer(const std::string &path, std::string &err_out) {
    std::error_code ec;
    auto canon_p = std::filesystem::weakly_canonical(path, ec);
    std::string canon = ec ? path : canon_p.string();

    for (BufId bid : buffer_order_) {
        if (auto existing = get_buffer(bid);
            existing && existing->type == BufType::Document && existing->canonical_path == canon) {
            call_hook_safe("on-buf-switch", {jhelp::make_id(bid)});
            return bid;
        }
    }

    auto doc = open_document_backend(canon, err_out);
    if (!doc) {
        log_to_janet("error", "doc load failed (" + canon + "): " + err_out);
        fire_hook("on-doc-load-error", janet_wrap_nil(), canon, err_out);
        return 0;
    }

    BufId id = next_handle_id();
    auto buf = std::make_shared<BufferModel>();
    buf->id = id;
    buf->type = BufType::Document;
    buf->canonical_path = canon;
    buf->title = doc->title();
    buf->doc = std::move(doc);

    buffers_.emplace(id, buf);
    buffer_order_.push_back(id);
    call_hook_safe("on-buffer-create", {jhelp::make_id(id)});
    if (!buf->doc->needs_password()) {
        call_hook_safe("on-doc-open", {jhelp::make_id(id), jhelp::make_str(canon)});
        fire_hook("on-doc-load", jhelp::make_id(id), canon);
    }
    return id;
}

void App::notify_doc_unlocked(BufId bid) {
    if (auto buf = get_buffer(bid); buf && buf->doc) {
        buf->title = buf->doc->title();
        redraw_buffer_panes(bid);
        call_hook_safe("on-doc-open", {jhelp::make_id(bid), jhelp::make_str(buf->canonical_path)});
        fire_hook("on-doc-load", jhelp::make_id(bid), buf->canonical_path);
    }
}

bool App::destroy_buffer(BufId bid, const char *reason) {
    if (!buffers_.contains(bid) || closing_buffers_.contains(bid)) return false;
    closing_buffers_.insert(bid);
    struct ClosingGuard {
        std::unordered_set<BufId> &set;
        BufId id;
        ~ClosingGuard() { set.erase(id); }
    } closing_guard{closing_buffers_, bid};

    fire_hook("on-before-buffer-close", jhelp::make_id(bid));
    auto it = buffers_.find(bid);
    if (it == buffers_.end()) return false;

    const char *raw_reason = (reason && *reason) ? reason : "user";
    const char *reason_kw = (raw_reason[0] == ':') ? (raw_reason + 1) : raw_reason;
    if (!*reason_kw) reason_kw = "user";

    Janet decision = janet_wrap_nil();
    const bool ok = JanetVm::instance().is_ready() &&
                    call_vm_global("buffer/close-policy", &decision,
                                   jhelp::make_id(bid), janet_ckeywordv(reason_kw));

    std::string action = ok ? jhelp::opt_string_field(decision, "action").value_or("close") : "close";
    if (action == "cancel") return false;

    it = buffers_.find(bid);
    if (it == buffers_.end()) return false;
    auto owned = it->second;
    std::vector<PaneId> affected_panes = owned->attached_panes;

    BufId replacement = 0;
    if (action == "replace" || action == "hide") {
        if (auto rep_num = jhelp::opt_number_field(decision, "replacement")) {
            double n = *rep_num;
            if (std::isfinite(n) && n > 0 && n <= static_cast<double>(std::numeric_limits<BufId>::max())) {
                BufId cand = static_cast<BufId>(n);
                if (cand != bid && get_buffer(cand)) replacement = cand;
            }
        }
        if (action == "replace" && replacement == 0) action = "close";
    } else if (action != "close") {
        action = "close";
    }

    if (!affected_panes.empty()) {
        for (PaneId pid : affected_panes) {
            Frame *f = nullptr;
            if (!find_pane(pid, &f) || !f) continue;
            f->panes().set_pane_buffer(pid, replacement);
            if (replacement != 0 && f->focused_pane() == pid) f->set_focused_pane(pid);
        }
        if (replacement != 0) {
            // One switch notification for the whole replacement, not one per pane.
            call_hook_safe("on-buf-switch", {jhelp::make_id(replacement)});
        }
    }

    if (action == "hide") return false;

    buffers_.erase(bid);
    std::erase(buffer_order_, bid);

    // Every buffer (documents, REPL, library/gallery, image, log) fires this
    // generic hook so subscribers can drop per-id state before the id is
    // recycled. on-doc-close below stays doc-only because it carries the path.
    call_hook_safe("on-buf-close", {jhelp::make_id(bid)});
    if (owned->type == BufType::Document && owned->doc)
        call_hook_safe("on-doc-close", {jhelp::make_id(bid), jhelp::make_str(owned->doc->path())});
    return true;
}

std::shared_ptr<BufferModel> App::get_buffer(BufId bid) {
    auto it = buffers_.find(bid);
    return it == buffers_.end() ? nullptr : it->second;
}

std::vector<BufId> App::list_buffers() const {
    return buffer_order_;
}

void App::attach_pane_to_buffer(PaneId pid, BufId bid) {
    if (auto buf = get_buffer(bid)) {
        if (std::find(buf->attached_panes.begin(), buf->attached_panes.end(), pid) == buf->attached_panes.end()) {
            buf->attached_panes.push_back(pid);
            fire_hook("on-buffer-attach", jhelp::make_id(bid), jhelp::make_id(pid));
        }
    }
}

void App::detach_pane_from_buffer(PaneId pid, BufId bid) {
    if (auto buf = get_buffer(bid)) {
        if (std::erase(buf->attached_panes, pid) > 0) {
            fire_hook("on-buffer-detach", jhelp::make_id(bid), jhelp::make_id(pid));
        }
    }
}

void App::redraw_all_windows() {
    if (quitting_) return;
    lr_doc_view_invalidate_all();
    lr_canvas_view_invalidate_all();
}

void App::redraw_buffer_panes(BufId bid) {
    // Many tile completions can arrive for the same buffer. Coalesce them into a
    // single idle redraw of the live view set: holding a raw GtkWidget pointer
    // across the idle would be a use-after-free when a pane closes meanwhile.
    bool schedule = false;
    {
        std::lock_guard lk(redraw_mu_);
        schedule = pending_redraws_.insert(bid).second;
    }
    if (!schedule) return;
    WorkerPool::post_main([this]() {
        {
            std::lock_guard lk(redraw_mu_);
            pending_redraws_.clear();
        }
        redraw_all_windows();
    });
}

uint64_t App::ask_janet_id(const char *fn_name, Janet arg, const std::vector<uint64_t> &valid) {
    Janet out = janet_wrap_nil();
    if (!call_vm_global(fn_name, &out, arg) || !janet_checktype(out, JANET_NUMBER)) return 0;
    double n = janet_unwrap_number(out);
    if (!std::isfinite(n) || n < 0 || n > (double)std::numeric_limits<uint64_t>::max()) return 0;
    uint64_t id = static_cast<uint64_t>(n);
    for (uint64_t v : valid) if (v == id) return id;
    return 0;
}

void App::log_to_janet(const std::string &level, const std::string &msg) {
    if (notifying_) return;
    auto &vm = JanetVm::instance();
    if (!vm.env()) return;
    notifying_ = true;
    Janet argv[2] = {janet_ckeywordv(level.c_str()), jhelp::make_str(msg)};
    vm.call_global("log/append", 2, argv);
    notifying_ = false;
}

bool App::show_toast(const std::string &level, const std::string &msg, int timeout_ms) {
    Frame *f = current_frame();
    if (!f || f->is_closing()) return false;
    auto &vm = JanetVm::instance();
    if (!vm.is_ready() || !vm.is_main_thread()) return false;
    const char *lvl = level.empty() ? "info" : level.c_str();
    JanetRoot msg_root(jhelp::make_str(msg));
    Janet argv[4] = {
        jhelp::make_id(f->id()),
        janet_ckeywordv(lvl),
        msg_root.get(),
        janet_wrap_integer(timeout_ms),
    };
    Janet out = janet_wrap_nil();
    ScopedCallContext call_ctx("ui/toast/push!");
    if (!vm.call_global("ui/toast/push!", 4, argv, &out)) return false;
    return janet_truthy(out) != 0;
}

void App::clipboard_set(const std::string &text) {
    if (GdkDisplay *disp = gdk_display_get_default())
        if (GdkClipboard *cb = gdk_display_get_clipboard(disp)) gdk_clipboard_set_text(cb, text.c_str());
}

namespace {
struct ClipboardReadCtx {
    JanetRoot callback;
};

void on_clipboard_text_ready(GObject *src, GAsyncResult *res, gpointer user_data) {
    auto *ctx = static_cast<ClipboardReadCtx *>(user_data);
    GError *err = nullptr;
    char *txt = gdk_clipboard_read_text_finish(GDK_CLIPBOARD(src), res, &err);
    if (err) g_error_free(err);
    Janet arg = jhelp::make_str(txt ? txt : "");
    if (txt) g_free(txt);
    if (JanetFunction *fn = ctx->callback.as_function()) JanetVm::instance().pcall(fn, 1, &arg);
    delete ctx;
}
} // namespace

void App::clipboard_get_async(Janet callback) {
    if (GdkDisplay *disp = gdk_display_get_default()) {
        if (GdkClipboard *cb = gdk_display_get_clipboard(disp)) {
            auto *ctx = new ClipboardReadCtx();
            ctx->callback.reset(callback);
            gdk_clipboard_read_text_async(cb, nullptr, on_clipboard_text_ready, ctx);
            return;
        }
    }
    if (janet_checktype(callback, JANET_FUNCTION)) {
        Janet empty = jhelp::make_str("");
        JanetVm::instance().pcall(janet_unwrap_function(callback), 1, &empty);
    }
}

namespace {
// Shared state survives a late callback; the async user_data owns one shared_ptr
// reference and the caller owns another, so neither side can dangle.
struct SyncClipboardState {
    bool finished = false;
    std::string text;
};

void on_sync_clipboard_ready(GObject *src, GAsyncResult *res, gpointer user_data) {
    std::unique_ptr<std::shared_ptr<SyncClipboardState>> state(
        static_cast<std::shared_ptr<SyncClipboardState> *>(user_data));
    GError *err = nullptr;
    char *txt = gdk_clipboard_read_text_finish(GDK_CLIPBOARD(src), res, &err);
    if (err) g_error_free(err);
    if (txt && !(*state)->finished) {
        (*state)->text = txt;
        (*state)->finished = true;
    }
    if (txt) g_free(txt);
}
} // namespace

std::string App::clipboard_get_sync() {
    GdkDisplay *disp = gdk_display_get_default();
    if (!disp) return {};
    GdkClipboard *cb = gdk_display_get_clipboard(disp);
    if (!cb) return {};

    // Everything below runs on the GTK main thread (including nested iteration),
    // so no mutex or cancel flag is needed. Cancelling the read at the deadline
    // makes GDK complete the async call, which always releases its user_data.
    auto state = std::make_shared<SyncClipboardState>();
    GCancellable *cancellable = g_cancellable_new();
    gdk_clipboard_read_text_async(cb, cancellable, on_sync_clipboard_ready,
                                  new std::shared_ptr<SyncClipboardState>(state));
    // Our cancellable reference is transferred to the timeout source.
    guint deadline_id = g_timeout_add_full(
        G_PRIORITY_DEFAULT, 1000,
        [](gpointer ud) -> gboolean {
            g_cancellable_cancel(static_cast<GCancellable *>(ud));
            return G_SOURCE_CONTINUE; // removed explicitly below; avoids id reuse
        },
        cancellable,
        [](gpointer ud) { g_object_unref(static_cast<GCancellable *>(ud)); });

    for (int spins = 0; spins < 50 && !state->finished; ++spins) g_main_context_iteration(nullptr, TRUE);
    if (deadline_id != 0) g_source_remove(deadline_id);
    // Drain the cancellation completion so the callback's heap user_data is freed.
    for (int spins = 0; spins < 20 && !state->finished; ++spins) g_main_context_iteration(nullptr, FALSE);
    return state->text;
}

TexId App::register_texture(GdkTexture *tex) {
    if (!tex) return 0;
    TexId id = next_handle_id();
    textures_.emplace(id, tex);
    return id;
}

GdkTexture *App::get_texture(TexId id) {
    auto it = textures_.find(id);
    return it == textures_.end() ? nullptr : it->second;
}

bool App::free_texture(TexId id) {
    auto it = textures_.find(id);
    if (it == textures_.end()) return false;
    if (it->second) g_object_unref(it->second);
    textures_.erase(it);
    return true;
}

TimerId App::add_timer(int ms, Janet callback) {
    TimerId id = next_handle_id();
    auto entry = std::make_unique<TimerEntry>();
    entry->callback.reset(callback);

    auto *ctx = new std::pair<App *, TimerId>(this, id);
    // Destroy notify also frees user_data if cancel_timer removes an unfired source.
    entry->source_id = g_timeout_add_full(
        G_PRIORITY_DEFAULT,
        static_cast<guint>(std::max(1, ms)),
        [](gpointer ud) -> gboolean {
            auto *p = static_cast<std::pair<App *, TimerId> *>(ud);
            App *app = p->first;
            TimerId tid = p->second;

            auto it = app->timers_.find(tid);
            if (it == app->timers_.end()) return G_SOURCE_REMOVE;
            auto entry_owned = std::move(it->second);
            app->timers_.erase(it);
            if (JanetFunction *fn = entry_owned->callback.as_function()) JanetVm::instance().pcall(fn, 0, nullptr);
            return G_SOURCE_REMOVE;
        },
        ctx,
        [](gpointer ud) { delete static_cast<std::pair<App *, TimerId> *>(ud); });

    timers_.emplace(id, std::move(entry));
    return id;
}

bool App::cancel_timer(TimerId id) {
    auto it = timers_.find(id);
    if (it == timers_.end()) return false;
    if (it->second->source_id != 0) {
        g_source_remove(it->second->source_id);
        it->second->source_id = 0;
    }
    timers_.erase(it);
    return true;
}

namespace {
void on_file_monitor_changed(GFileMonitor * /*monitor*/, GFile *file, GFile * /*other_file*/, GFileMonitorEvent ev, gpointer ud) {
    auto *we = static_cast<WatchEntry *>(ud);
    if (ev != G_FILE_MONITOR_EVENT_CHANGED &&
        ev != G_FILE_MONITOR_EVENT_CHANGES_DONE_HINT &&
        ev != G_FILE_MONITOR_EVENT_CREATED &&
        ev != G_FILE_MONITOR_EVENT_DELETED &&
        ev != G_FILE_MONITOR_EVENT_RENAMED) {
        return;
    }
    gint64 now = g_get_monotonic_time();
    if (ev == G_FILE_MONITOR_EVENT_CHANGES_DONE_HINT) {
        if (we->last_changed_us > 0 && (now - we->last_changed_us) < 500000) return;
        we->last_changed_us = now;
    } else if (ev == G_FILE_MONITOR_EVENT_CHANGED) we->last_changed_us = now;
    else we->last_changed_us = 0;
    const char *ev_kw = "changed";
    switch (ev) {
    case G_FILE_MONITOR_EVENT_CREATED: ev_kw = "created"; break;
    case G_FILE_MONITOR_EVENT_DELETED: ev_kw = "deleted"; break;
    case G_FILE_MONITOR_EVENT_RENAMED: ev_kw = "renamed"; break;
    default: ev_kw = "changed"; break;
    }
    char *p = file ? g_file_get_path(file) : nullptr;
    std::string path_str = p ? p : we->path;
    if (p) g_free(p);

    if (JanetFunction *fn = we->callback.as_function()) {
        Janet argv[2] = {jhelp::make_str(path_str), janet_ckeywordv(ev_kw)};
        JanetVm::instance().pcall(fn, 2, argv);
    }
}
} // namespace

WatchId App::add_watch(const std::string &path, Janet callback, std::string &err_out) {
    GFile *gf = g_file_new_for_path(path.c_str());
    GError *gerr = nullptr;
    GFileMonitor *mon = g_file_monitor_file(gf, G_FILE_MONITOR_NONE, nullptr, &gerr);
    g_object_unref(gf);
    if (!mon) {
        err_out = gerr ? gerr->message : "failed to create GFileMonitor";
        if (gerr) g_error_free(gerr);
        return 0;
    }

    WatchId id = next_handle_id();
    auto entry = std::make_unique<WatchEntry>();
    entry->path = path;
    entry->monitor = mon;
    entry->callback.reset(callback);

    g_signal_connect(mon, "changed", G_CALLBACK(on_file_monitor_changed), entry.get());

    watches_.emplace(id, std::move(entry));
    return id;
}

bool App::remove_watch(WatchId id) {
    auto it = watches_.find(id);
    if (it == watches_.end()) return false;
    if (it->second->monitor) {
        g_file_monitor_cancel(it->second->monitor);
        g_object_unref(it->second->monitor);
        it->second->monitor = nullptr;
    }
    watches_.erase(it);
    return true;
}

} // namespace lr
