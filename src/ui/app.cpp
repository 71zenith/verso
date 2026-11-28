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

namespace lr {

App &App::instance() {
    static App inst;
    return inst;
}

void App::init_css() {
    if (css_provider_) return;
    if (GtkSettings *settings = gtk_settings_get_default()) {
        g_object_set(settings, "gtk-cursor-blink", FALSE, nullptr);
    }
    css_provider_ = gtk_css_provider_new();
    gtk_css_provider_load_from_string(css_provider_, kDefaultThemeCss);
    if (GdkDisplay *disp = gdk_display_get_default()) {
        gtk_style_context_add_provider_for_display(
            disp,
            GTK_STYLE_PROVIDER(css_provider_),
            GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    }
}

void App::load_css(const std::string &css) {
    init_css();
    if (css_provider_) {
        gtk_css_provider_load_from_string(css_provider_, css.c_str());
    }
}

bool App::run_startup_scripts(std::string &err_out) {
    auto &vm = JanetVm::instance();
    for (const auto &lf : launch_opts_.load_files) {
        std::filesystem::path p(lf);
        if (!std::filesystem::exists(p)) {
            err_out = "load file not found: " + lf;
            return false;
        }
        if (!vm.eval_file(p, nullptr, &err_out)) {
            return false;
        }
    }
    if (!launch_opts_.eval_expr.empty()) {
        Janet out = janet_wrap_nil();
        if (!vm.eval_string(launch_opts_.eval_expr, "<cli-eval>", &out, &err_out, /*report=*/false)) {
            return false;
        }
    }
    return true;
}

void App::call_hook_safe(const char *hook_name, const std::vector<Janet> &args) {
    auto &vm = JanetVm::instance();
    if (!vm.env()) return;
    Janet binding = janet_wrap_nil();
    if (janet_resolve(vm.env(), janet_csymbol("hook/run"), &binding) != JANET_BINDING_NONE &&
        janet_checktype(binding, JANET_FUNCTION)) {
        std::vector<Janet> full;
        full.reserve(args.size() + 1);
        full.push_back(janet_ckeywordv(hook_name));
        full.insert(full.end(), args.begin(), args.end());
        vm.pcall(janet_unwrap_function(binding), static_cast<int32_t>(full.size()), full.data());
    }
}

void App::on_app_activate(GtkApplication *gtk_app, gpointer user_data) {
    auto *self = static_cast<App *>(user_data);
    if (self->held_) return;
    g_application_hold(G_APPLICATION(gtk_app));
    self->held_ = true;
    self->quitting_ = false;
    self->daemon_running_ = true;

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
    if (!vm.init()) {
        self->exit_code_ = 1;
        self->quit();
        return;
    }
    register_janet_bindings(vm.env());

    if (self->runtime_dir_.empty() || !std::filesystem::exists(self->runtime_dir_ / "init.janet")) {
        std::fprintf(stderr, "verso: fatal: runtime/init.janet not found in '%s'\n",
                     self->runtime_dir_.c_str());
        self->exit_code_ = 1;
        self->quit();
        return;
    }

    std::string rt_err;
    if (!vm.load_runtime(self->runtime_dir_, &rt_err)) {
        std::fprintf(stderr,
                     "verso: fatal Janet error during startup:\n%s\n"
                     "(Use -q / --no-init-file to start without user config)\n",
                     rt_err.c_str());
        self->exit_code_ = 2; // distinct from transient failures so systemd will not restart forever
        self->quit();
        return;
    }

    vm.set_error_sink([self](const std::string &err) {
        self->log_to_janet("error", err);
        if (Frame *f = self->current_frame()) {
            f->append_repl_line("[ERR] " + err);
            f->push_toast("error", err, 5000);
        }
    });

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

    std::string script_err;
    if (!self->run_startup_scripts(script_err)) {
        std::fprintf(stderr, "verso: startup script error: %s\n", script_err.c_str());
        self->exit_code_ = 1;
        self->quit();
        return;
    }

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

    timers_.clear();
    watches_.clear();
    frames_.clear();
    buffers_.clear();
    buffer_order_.clear();
    pane_to_frame_.clear();
    for (auto &[id, tex] : textures_) {
        if (tex) g_object_unref(tex);
    }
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
    if (gtk_app_) {
        g_object_unref(gtk_app_);
        gtk_app_ = nullptr;
    }
    daemon_running_ = false;
    return exit_code_ != 0 ? exit_code_ : status;
}

int App::run_daemon(const std::filesystem::path &sock_path,
                    const std::filesystem::path &runtime_dir,
                    const AppLaunchOpts &opts) {
    return run_gtk_lifecycle(sock_path, runtime_dir, opts);
}

void App::quit() {
    if (quitting_) return;
    quitting_ = true;
    if (JanetVm::instance().env()) {
        call_hook_safe("on-daemon-quit", {});
    }
    if (gtk_app_) {
        std::vector<FrameId> fids;
        fids.reserve(frames_.size());
        for (const auto &[fid, _] : frames_) fids.push_back(fid);
        for (FrameId fid : fids) {
            close_frame(fid);
        }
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
    for (const auto &[fid, _] : frames_) out.push_back(fid);
    std::sort(out.begin(), out.end());
    return out;
}

void App::set_capture_mode(bool capture) {
    capture_mode_ = capture;
}

FrameId App::create_frame(const std::string &title, int width, int height, BufId buf_id) {
    if (!gtk_app_) return 0;
    if (buf_id == 0 || !get_buffer(buf_id)) {
        buf_id = create_buffer(BufType::Text, "scratch", true);
    }

    FrameId fid = next_handle_id();
    PaneId pid = next_handle_id();
    pane_to_frame_[pid] = fid;

    auto frame = std::make_unique<Frame>(fid, gtk_app_, title, width, height, buf_id, pid);
    if (!activation_token_.empty()) {
        frame->present_with_token(activation_token_);
        activation_token_.clear();
    }
    frames_.emplace(fid, std::move(frame));
    current_frame_id_ = fid;

    call_hook_safe("on-frame-new", {jhelp::make_id(fid)});
    call_hook_safe("on-buf-switch", {jhelp::make_id(buf_id)});
    return fid;
}

bool App::close_frame(FrameId fid) {
    auto it = frames_.find(fid);
    if (it == frames_.end()) return false;

    std::vector<PaneId> pids;
    it->second->panes().collect_panes(pids);
    for (PaneId pid : pids) {
        if (auto *pn = it->second->panes().find_pane(pid)) {
            detach_pane_from_buffer(pid, pn->buf_id);
        }
        pane_to_frame_.erase(pid);
    }

    auto owned = std::move(it->second);
    frames_.erase(it);
    if (current_frame_id_ == fid) {
        current_frame_id_ = frames_.empty() ? 0 : frames_.begin()->first;
    }

    owned->close_window();
    call_hook_safe("on-frame-close", {jhelp::make_id(fid)});
    return true;
}

void App::on_frame_destroyed(FrameId fid) {
    auto it = frames_.find(fid);
    if (it == frames_.end()) return;

    std::vector<PaneId> pids;
    it->second->panes().collect_panes(pids);
    for (PaneId pid : pids) {
        if (auto *pn = it->second->panes().find_pane(pid)) {
            detach_pane_from_buffer(pid, pn->buf_id);
        }
        pane_to_frame_.erase(pid);
    }

    auto owned = std::move(it->second);
    frames_.erase(it);
    if (current_frame_id_ == fid) {
        current_frame_id_ = frames_.empty() ? 0 : frames_.begin()->first;
    }
    call_hook_safe("on-frame-close", {jhelp::make_id(fid)});
}

Frame *App::get_frame(FrameId fid) {
    auto it = frames_.find(fid);
    return it == frames_.end() ? nullptr : it->second.get();
}

Frame *App::current_frame() {
    if (current_frame_id_ != 0) {
        if (Frame *f = get_frame(current_frame_id_)) return f;
    }
    return frames_.empty() ? nullptr : frames_.begin()->second.get();
}

void App::set_current_frame(FrameId fid) {
    if (frames_.contains(fid)) {
        current_frame_id_ = fid;
    }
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
    for (PaneId pid : pids) {
        pane_to_frame_[pid] = fid;
    }
}

PaneId App::split_pane(PaneId pane_id, bool horizontal, BufId new_buf_id) {
    Frame *f = nullptr;
    PaneNode *pn = find_pane(pane_id, &f);
    if (!pn || !f) return 0;

    if (new_buf_id == 0 || !get_buffer(new_buf_id)) {
        new_buf_id = pn->buf_id;
    }
    PaneId new_pid = next_handle_id();
    pane_to_frame_[new_pid] = f->id();
    if (!f->panes().split_pane(pane_id, horizontal, new_pid, new_buf_id)) {
        pane_to_frame_.erase(new_pid);
        return 0;
    }
    f->set_focused_pane(new_pid);
    FrameId fid = f->id();
    WorkerPool::post_main([this, fid]() { redraw_frame_panes(fid); });
    return new_pid;
}

bool App::close_pane(PaneId pane_id) {
    Frame *f = nullptr;
    if (!find_pane(pane_id, &f) || !f) return false;
    PaneId fallback = 0;
    if (!f->panes().close_pane(pane_id, fallback)) return false;
    pane_to_frame_.erase(pane_id);
    if (f->focused_pane() == pane_id && fallback != 0) {
        f->set_focused_pane(fallback);
    }
    FrameId fid = f->id();
    WorkerPool::post_main([this, fid]() { redraw_frame_panes(fid); });
    return true;
}

bool App::close_other_panes(PaneId pane_id) {
    Frame *f = nullptr;
    if (!find_pane(pane_id, &f) || !f) return false;
    if (!f->panes().close_others(pane_id)) return false;
    sync_frame_panes(f->id());
    f->set_focused_pane(pane_id);
    FrameId fid = f->id();
    WorkerPool::post_main([this, fid]() { redraw_frame_panes(fid); });
    return true;
}

void App::balance_panes(FrameId fid) {
    if (Frame *f = get_frame(fid)) {
        f->panes().balance();
        redraw_frame_panes(fid);
    }
}

bool App::resize_pane_dir(PaneId pane_id, const std::string &dir, int delta_px) {
    Frame *f = nullptr;
    if (!find_pane(pane_id, &f) || !f) return false;
    if (!f->panes().resize_pane(pane_id, dir, delta_px)) return false;
    FrameId fid = f->id();
    WorkerPool::post_main([this, fid]() {
        redraw_frame_panes(fid);
        call_hook_safe("on-header-refresh", {});
    });
    return true;
}

bool App::set_pane_ratio(PaneId pane_id, double ratio) {
    Frame *f = nullptr;
    if (!find_pane(pane_id, &f) || !f) return false;
    if (!f->panes().set_split_ratio(pane_id, ratio)) return false;
    FrameId fid = f->id();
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
    if (f->root_overlay()) {
        gtk_widget_queue_allocate(GTK_WIDGET(f->root_overlay()));
    }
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
    return true;
}

bool App::undo_pane_layout(FrameId fid) {
    Frame *f = get_frame(fid);
    if (!f) return false;
    PaneId focus = 0;
    if (!f->panes().undo(focus)) return false;
    sync_frame_panes(fid);
    if (focus != 0) f->set_focused_pane(focus);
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
    WorkerPool::post_main([this, fid]() { redraw_frame_panes(fid); });
    return true;
}

bool App::set_pane_buf(PaneId pane_id, BufId buf_id) {
    Frame *f = nullptr;
    auto buf = get_buffer(buf_id);
    if (!find_pane(pane_id, &f) || !f || !buf) return false;
    f->panes().set_pane_buffer(pane_id, buf_id);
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
    if (type == BufType::List || type == BufType::Grid) {
        buf->list_store = g_list_store_new(LR_TYPE_LIST_ITEM);
    } else if (type == BufType::Text) {
        buf->text_buffer = gtk_text_buffer_new(nullptr);
    }
    buffers_.emplace(id, buf);
    buffer_order_.push_back(id);
    call_hook_safe("on-buf-create", {jhelp::make_id(id)});
    return id;
}

BufId App::open_document_buffer(const std::string &path, std::string &err_out) {
    std::error_code ec;
    auto canon_p = std::filesystem::weakly_canonical(path, ec);
    std::string canon = ec ? path : canon_p.string();

    // Deduplicate already-open documents
    for (BufId bid : buffer_order_) {
        if (auto existing = get_buffer(bid);
            existing && existing->type == BufType::Document && existing->canonical_path == canon) {
            call_hook_safe("on-buf-switch", {jhelp::make_id(bid)});
            return bid;
        }
    }

    auto doc = open_document_backend(canon, err_out);
    if (!doc) return 0;

    BufId id = next_handle_id();
    auto buf = std::make_shared<BufferModel>();
    buf->id = id;
    buf->type = BufType::Document;
    buf->canonical_path = canon;
    buf->title = doc->title();
    buf->doc = std::move(doc);

    buffers_.emplace(id, buf);
    buffer_order_.push_back(id);
    call_hook_safe("on-buf-create", {jhelp::make_id(id)});
    if (!buf->doc->needs_password()) {
        call_hook_safe("on-doc-open", {jhelp::make_id(id), jhelp::make_str(canon)});
    }
    return id;
}

void App::notify_doc_unlocked(BufId bid) {
    if (auto buf = get_buffer(bid); buf && buf->doc) {
        buf->title = buf->doc->title();
        redraw_buffer_panes(bid);
        call_hook_safe("on-doc-open", {jhelp::make_id(bid), jhelp::make_str(buf->canonical_path)});
    }
}

bool App::destroy_buffer(BufId bid) {
    auto it = buffers_.find(bid);
    if (it == buffers_.end()) return false;

    std::vector<PaneId> affected_panes = it->second->attached_panes;
    if (!affected_panes.empty()) {
        // Choose replacement buffer: MRU non-internal, then MRU internal, then Janet fallback, then scratch
        BufId replacement = 0;
        for (auto rit = buffer_order_.rbegin(); rit != buffer_order_.rend(); ++rit) {
            if (*rit == bid) continue;
            if (auto cand = get_buffer(*rit); cand && !cand->internal) {
                replacement = *rit;
                break;
            }
        }
        if (replacement == 0) {
            auto &vm = JanetVm::instance();
            if (vm.env()) {
                Janet fn = janet_wrap_nil();
                if (janet_resolve(vm.env(), janet_csymbol("buf/on-last-closed"), &fn) != JANET_BINDING_NONE &&
                    janet_checktype(fn, JANET_FUNCTION)) {
                    Janet out = janet_wrap_nil();
                    if (vm.pcall(janet_unwrap_function(fn), 0, nullptr, &out) &&
                        janet_checktype(out, JANET_NUMBER)) {
                        BufId cand = static_cast<BufId>(janet_unwrap_number(out));
                        if (cand != bid && get_buffer(cand)) replacement = cand;
                    }
                }
            }
        }
        if (replacement == 0) {
            for (auto rit = buffer_order_.rbegin(); rit != buffer_order_.rend(); ++rit) {
                if (*rit != bid && get_buffer(*rit)) {
                    replacement = *rit;
                    break;
                }
            }
        }
        if (replacement == 0) {
            replacement = create_buffer(BufType::Text, "*Library*", true);
        }
        for (PaneId pid : affected_panes) {
            set_pane_buf(pid, replacement);
        }
    }

    auto owned = it->second;
    if (owned->type == BufType::Document && owned->doc) {
        call_hook_safe("on-doc-close", {jhelp::make_id(bid), jhelp::make_str(owned->doc->path())});
    }
    buffers_.erase(bid);
    std::erase(buffer_order_, bid);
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
        }
    }
}

void App::detach_pane_from_buffer(PaneId pid, BufId bid) {
    if (auto buf = get_buffer(bid)) {
        std::erase(buf->attached_panes, pid);
    }
}

void App::redraw_buffer_panes(BufId bid) {
    auto buf = get_buffer(bid);
    if (!buf) return;
    for (PaneId pid : buf->attached_panes) {
        if (PaneNode *pn = find_pane(pid); pn && pn->view_widget) {
            if (LR_IS_DOC_VIEW(pn->view_widget)) {
                lr_doc_view_invalidate(LR_DOC_VIEW(pn->view_widget));
            } else if (LR_IS_CANVAS_VIEW(pn->view_widget)) {
                lr_canvas_view_invalidate(LR_CANVAS_VIEW(pn->view_widget));
            } else if (LR_IS_LIST_VIEW(pn->view_widget)) {
                lr_list_view_sync_layout(LR_LIST_VIEW(pn->view_widget));
            } else {
                gtk_widget_queue_draw(pn->view_widget);
            }
        }
    }
}

void App::log_to_janet(const std::string &level, const std::string &msg) {
    if (notifying_) return;
    auto &vm = JanetVm::instance();
    if (!vm.env()) return;
    Janet fn = janet_wrap_nil();
    if (janet_resolve(vm.env(), janet_csymbol("log/append"), &fn) != JANET_BINDING_NONE &&
        janet_checktype(fn, JANET_FUNCTION)) {
        notifying_ = true;
        Janet argv[2] = {janet_ckeywordv(level.c_str()), jhelp::make_str(msg)};
        vm.pcall(janet_unwrap_function(fn), 2, argv);
        notifying_ = false;
    }
}

void App::notify(const std::string &level, const std::string &msg, int timeout_ms) {
    log_to_janet(level, msg);
    if (Frame *f = current_frame()) {
        f->push_toast(level, msg, timeout_ms);
    } else {
        std::fprintf(stderr, "verso [%s]: %s\n", level.c_str(), msg.c_str());
    }
}

void App::clipboard_set(const std::string &text) {
    if (GdkDisplay *disp = gdk_display_get_default()) {
        if (GdkClipboard *cb = gdk_display_get_clipboard(disp)) {
            gdk_clipboard_set_text(cb, text.c_str());
        }
    }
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
    if (JanetFunction *fn = ctx->callback.as_function()) {
        JanetVm::instance().pcall(fn, 1, &arg);
    }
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

std::string App::clipboard_get_sync() {
    GdkDisplay *disp = gdk_display_get_default();
    if (!disp) return {};
    GdkClipboard *cb = gdk_display_get_clipboard(disp);
    if (!cb) return {};
    struct SyncState {
        bool done = false;
        std::string text;
    } state;
    gdk_clipboard_read_text_async(
        cb, nullptr,
        [](GObject *src, GAsyncResult *res, gpointer ud) {
            auto *st = static_cast<SyncState *>(ud);
            GError *err = nullptr;
            char *t = gdk_clipboard_read_text_finish(GDK_CLIPBOARD(src), res, &err);
            if (err) g_error_free(err);
            if (t) {
                st->text = t;
                g_free(t);
            }
            st->done = true;
        },
        &state);
    int spins = 0;
    while (!state.done && spins < 50) {
        g_main_context_iteration(nullptr, TRUE);
        ++spins;
    }
    return state.text;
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
    entry->id = id;
    entry->callback.reset(callback);

    auto *ctx = new std::pair<App *, TimerId>(this, id);
    entry->source_id = g_timeout_add(
        static_cast<guint>(std::max(1, ms)),
        [](gpointer ud) -> gboolean {
            auto *p = static_cast<std::pair<App *, TimerId> *>(ud);
            App *app = p->first;
            TimerId tid = p->second;
            delete p;

            auto it = app->timers_.find(tid);
            if (it == app->timers_.end()) return G_SOURCE_REMOVE;
            auto entry_owned = std::move(it->second);
            app->timers_.erase(it);
            if (JanetFunction *fn = entry_owned->callback.as_function()) {
                JanetVm::instance().pcall(fn, 0, nullptr);
            }
            return G_SOURCE_REMOVE;
        },
        ctx);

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
        if (we->last_changed_us > 0 && (now - we->last_changed_us) < 500000) {
            return;
        }
        we->last_changed_us = now;
    } else if (ev == G_FILE_MONITOR_EVENT_CHANGED) {
        we->last_changed_us = now;
    } else {
        we->last_changed_us = 0;
    }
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
    entry->id = id;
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
