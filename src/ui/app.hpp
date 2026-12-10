#pragma once

#include "core/ipc.hpp"
#include "core/types.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/buffer.hpp"
#include "ui/frame.hpp"

#include <gio/gio.h>
#include <gtk/gtk.h>

#include <algorithm>
#include <cmath>
#include <filesystem>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

namespace lr {

struct TimerEntry {
    guint source_id = 0;
    JanetRoot callback;
};

struct WatchEntry {
    std::string path;
    GFileMonitor *monitor = nullptr;
    gint64 last_changed_us = 0;
    JanetRoot callback;
};

struct AppLaunchOpts {
    std::filesystem::path init_file;
    bool no_init = false;
    bool debug_init = false;
    bool check_config = false;
    bool check_json = false;
};

class App {
public:
    static App &instance();

    int run_daemon(const std::filesystem::path &sock_path,
                   const std::filesystem::path &runtime_dir,
                   const AppLaunchOpts &opts = {});
    int run_dump_api(const std::filesystem::path &runtime_dir,
                     const std::string &section = "all",
                     bool as_json = false,
                     const AppLaunchOpts &opts = {});
    void quit();
    void set_exit_code(int code) { exit_code_ = code; }
    int exit_code() const { return exit_code_; }

    WorkerPool &worker_pool() { return pool_; }
    const AppLaunchOpts &cli_opts() const { return launch_opts_; }

    bool is_capture_mode() const { return capture_mode_; }
    void set_capture_mode(bool capture);
    void load_css(const std::string &css);
    void set_view_opts(double zoom_min,
                       double zoom_max,
                       bool wheel_zoom_on_cursor,
                       bool smooth_scroll = true,
                       double zoom_step = 1.15) {
        // Reject non-finite/unsorted zoom to avoid div-by-zero; limits are Janet policy.
        double lo = std::isfinite(zoom_min) ? std::max(zoom_min, 0.001) : 0.25;
        double hi = std::isfinite(zoom_max) ? zoom_max : 5.0;
        zoom_min_ = lo;
        zoom_max_ = std::max(hi, lo);
        wheel_zoom_on_cursor_ = wheel_zoom_on_cursor;
        smooth_scroll_ = smooth_scroll;
        zoom_step_ = std::isfinite(zoom_step) ? std::clamp(zoom_step, 1.001, 32.0) : 1.15;
    }
    double zoom_min() const { return zoom_min_; }
    double zoom_max() const { return zoom_max_; }
    double zoom_step() const { return zoom_step_; }
    bool wheel_zoom_on_cursor() const { return wheel_zoom_on_cursor_; }
    bool smooth_scroll() const { return smooth_scroll_; }
    void set_magnifier_opts(double radius, double zoom, const RgbaColor *border_color, float border_width) {
        // Values are Janet's; C++ rejects only physically invalid geometry.
        mag_radius_ = std::isfinite(radius) ? std::max(radius, 1.0) : 120.0;
        mag_zoom_ = std::isfinite(zoom) ? std::max(zoom, 0.001) : 2.5;
        if (border_color) mag_border_color_ = *border_color;
        mag_border_width_ = std::isfinite(border_width) ? std::max(0.0f, border_width) : 2.0f;
    }
    double mag_radius() const { return mag_radius_; }
    double mag_zoom() const { return mag_zoom_; }
    RgbaColor mag_border_color() const { return mag_border_color_; }
    float mag_border_width() const { return mag_border_width_; }

    // Rendering values supplied by Janet; C++ holds them but does not choose them.
    void set_selection_color(const RgbaColor &c) { selection_color_ = c; }
    RgbaColor selection_color() const { return selection_color_; }
    void set_hover_delay_ms(int ms) { hover_delay_ms_ = ms; }
    int hover_delay_ms() const { return hover_delay_ms_; }
    void set_ocr_min_drag(double px) { ocr_min_drag_ = px; }
    double ocr_min_drag() const { return ocr_min_drag_; }
    void set_ocr_fill_color(const RgbaColor &c) { ocr_fill_color_ = c; }
    RgbaColor ocr_fill_color() const { return ocr_fill_color_; }
    void set_ocr_border_color(const RgbaColor &c) { ocr_border_color_ = c; }
    RgbaColor ocr_border_color() const { return ocr_border_color_; }

    void set_activation_token(const std::string &tok) { activation_token_ = tok; }
    const std::string &activation_token() const { return activation_token_; }

    FrameId create_frame(const std::string &title, int width, int height, BufId buf_id);
    bool close_frame(FrameId fid);
    Frame *get_frame(FrameId fid);
    Frame *current_frame();
    FrameId current_frame_id() const { return current_frame_id_; }
    Frame *frame_for_pane(PaneId pid);
    Frame *frame_for_widget(GtkWidget *w);
    void clear_last_focused_pane(PaneId pid);
    std::vector<FrameId> frame_ids() const;
    void set_current_frame(FrameId fid);
    void on_frame_destroyed(FrameId fid);

    PaneId split_pane(PaneId pane_id, bool horizontal, BufId new_buf_id, double first_ratio = 0.5);
    bool close_pane(PaneId pane_id);
    bool close_other_panes(PaneId pane_id);
    void balance_panes(FrameId fid);
    bool resize_pane_dir(PaneId pane_id, const std::string &dir, int delta_px);
    void redraw_frame_panes(FrameId fid);
    bool focus_pane_dir(FrameId fid, const std::string &dir);
    bool swap_pane_dir(FrameId fid, const std::string &dir);
    bool undo_pane_layout(FrameId fid);
    bool redo_pane_layout(FrameId fid);
    void sync_frame_panes(FrameId fid);
    bool set_pane_buf(PaneId pane_id, BufId buf_id);
    bool focus_pane_by_id(PaneId pane_id);
    void notify_pane_focused(PaneId pid);
    PaneNode *find_pane(PaneId pane_id, Frame **out_frame = nullptr);

    BufId create_buffer(BufType type, const std::string &title = "", bool is_internal = false);
    BufId open_document_buffer(const std::string &path, std::string &err_out);
    void notify_doc_unlocked(BufId bid);
    bool destroy_buffer(BufId bid, const char *reason = "user");
    std::shared_ptr<BufferModel> get_buffer(BufId bid);
    std::vector<BufId> list_buffers() const;
    void attach_pane_to_buffer(PaneId pid, BufId bid);
    void detach_pane_from_buffer(PaneId pid, BufId bid);
    void redraw_buffer_panes(BufId bid);
    void redraw_all_windows();

    // Toast primitive only; Janet decides log/stderr routing.
    bool show_toast(const std::string &level, const std::string &msg, int timeout_ms);
    // Kept as a toast-only alias for in-process C++ callers (e.g. portal_ext).
    void notify(const std::string &level, const std::string &msg, int timeout_ms) {
        show_toast(level, msg, timeout_ms);
    }
    void log_to_janet(const std::string &level, const std::string &msg);
    void clipboard_set(const std::string &text);
    void clipboard_get_async(Janet callback);
    std::string clipboard_get_sync();

    TexId register_texture(GdkTexture *tex);
    GdkTexture *get_texture(TexId id);
    bool free_texture(TexId id);

    TimerId add_timer(int ms, Janet callback);
    bool cancel_timer(TimerId id);

    WatchId add_watch(const std::string &path, Janet callback, std::string &err_out);
    bool remove_watch(WatchId id);

    // Error containment and active C++ -> Janet call context tracking.
    struct ScopedCallContext {
        explicit ScopedCallContext(const char *ctx)
            : app_(App::instance()), prev_(app_.active_call_ctx_) {
            if (ctx && *ctx) app_.active_call_ctx_ = ctx;
        }
        ~ScopedCallContext() { app_.active_call_ctx_ = prev_; }
        ScopedCallContext(const ScopedCallContext &) = delete;
        ScopedCallContext &operator=(const ScopedCallContext &) = delete;
    private:
        App &app_;
        const char *prev_;
    };
    void report_policy_error(const std::string &err, const char *ctx = nullptr);

    template <typename... Args>
    void fire_hook(const char *name, Args &&...args) {
        auto &vm = JanetVm::instance();
        if (!vm.is_ready() || !vm.is_main_thread() || !name || !*name) return;
        ScopedCallContext call_ctx(name);
        try {
            if constexpr (sizeof...(Args) == 0) {
                vm.call_hook_global(name, 0, nullptr);
            } else {
                Janet argv[sizeof...(Args)] = {jhelp::to_janet(std::forward<Args>(args))...};
                vm.call_hook_global(name, static_cast<int>(sizeof...(Args)), argv);
            }
        } catch (const std::exception &e) {
            report_policy_error(e.what(), name);
        } catch (...) {
            report_policy_error("unknown C++ exception", name);
        }
    }
    void call_hook_safe(const char *hook_name, const std::vector<Janet> &args);
    bool pre_init_hook_ignored() const { return pre_init_hook_ignored_; }

private:
    App() = default;
    ~App() = default;

    int run_gtk_lifecycle(const std::filesystem::path &sock_path,
                          const std::filesystem::path &runtime_dir,
                          const AppLaunchOpts &opts);
    static void on_app_activate(GtkApplication *gtk_app, gpointer user_data);
    void init_css();
    // Ask a Janet policy function for an id; returns 0 when absent/failed/invalid.
    uint64_t ask_janet_id(const char *fn_name, Janet arg, const std::vector<uint64_t> &valid);

    WorkerPool pool_;
    IpcServer ipc_;
    std::filesystem::path sock_path_;
    std::filesystem::path runtime_dir_;
    AppLaunchOpts launch_opts_;
    int exit_code_ = 0;
    guint sigint_id_ = 0;
    guint sigterm_id_ = 0;

    GtkApplication *gtk_app_ = nullptr;
    GtkCssProvider *css_provider_ = nullptr;
    GtkCssProvider *css_vars_provider_ = nullptr;
    bool held_ = false;
    bool quitting_ = false;
    bool capture_mode_ = true;
    // Defaults mirror runtime/config.janet :ui/navigation until Janet opts in.
    double zoom_min_ = 0.25;
    double zoom_max_ = 5.0;
    double zoom_step_ = 1.15;
    bool wheel_zoom_on_cursor_ = true;
    bool smooth_scroll_ = true;
    double mag_radius_ = 120.0;
    double mag_zoom_ = 2.5;
    RgbaColor mag_border_color_{0.3725f, 0.6863f, 1.0f, 0.95f};
    float mag_border_width_ = 2.0f;
    // Defaults match the pre-existing rendering so nothing changes until Janet opts in.
    RgbaColor selection_color_{0.88f, 0.72f, 0.36f, 0.28f};
    int hover_delay_ms_ = 250;
    double ocr_min_drag_ = 6.0;
    RgbaColor ocr_fill_color_{1.0f, 0.6863f, 0.0f, 0.14f};
    RgbaColor ocr_border_color_{1.0f, 0.6863f, 0.0f, 0.95f};
    bool notifying_ = false;
    bool reporting_error_ = false;
    bool pre_init_hook_ignored_ = false;
    const char *active_call_ctx_ = nullptr;
    std::string activation_token_;

    std::unordered_map<FrameId, std::unique_ptr<Frame>> frames_;
    FrameId current_frame_id_ = 0;
    PaneId last_focused_pane_id_ = 0;

    std::unordered_map<BufId, std::shared_ptr<BufferModel>> buffers_;
    std::vector<BufId> buffer_order_;
    std::unordered_set<BufId> closing_buffers_;
    // Coalesces tile/texture redraw requests; guarded because workers also post.
    std::mutex redraw_mu_;
    std::unordered_set<BufId> pending_redraws_;
    std::unordered_map<PaneId, FrameId> pane_to_frame_;

    std::unordered_map<TexId, GdkTexture *> textures_;
    std::unordered_map<TimerId, std::unique_ptr<TimerEntry>> timers_;
    std::unordered_map<WatchId, std::unique_ptr<WatchEntry>> watches_;
};

} // namespace lr
