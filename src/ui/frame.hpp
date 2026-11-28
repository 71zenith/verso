#pragma once

#include "core/types.hpp"
#include "ui/overlay.hpp"
#include "ui/pane.hpp"
#include "ui/popover.hpp"

#include <gtk/gtk.h>

#include <memory>
#include <string>
#include <vector>

namespace lr {

struct SidebarItem {
    std::string title;
    int page = 1;
    int depth = 0;
    std::string meta;
};

struct CorfuItem {
    std::string sym;
    std::string kind;
    std::string doc;
};

struct AudioBarState {
    bool visible = false;
    bool playing = false;
    int64_t pos_ms = 0;
    int64_t duration_ms = 0;
    double speed = 1.0;
    std::string speaker;
    std::string speaker_color = "#5fafff";
    std::string title;
};

class Frame {
public:
    Frame(FrameId id,
          GtkApplication *app,
          const std::string &title,
          int width,
          int height,
          BufId initial_buf,
          PaneId initial_pane);
    ~Frame();

    Frame(const Frame &) = delete;
    Frame &operator=(const Frame &) = delete;

    FrameId id() const { return id_; }
    GtkWindow *gtk_window() const { return GTK_WINDOW(window_); }
    GtkOverlay *root_overlay() const { return GTK_OVERLAY(root_overlay_); }

    PaneTree &panes() { return panes_; }
    const PaneTree &panes() const { return panes_; }

    PaneId focused_pane() const { return focused_pane_; }
    void set_focused_pane(PaneId pid);

    OverlayPanel &overlay() { return *overlay_; }
    AnchoredPopover &popover() { return *popover_; }

    void set_title(const std::string &title);
    void set_headerline(const std::string &book_title, const std::string &chapter_name);
    void set_progress(double fraction);
    void set_progress_ticks(const std::vector<double> &ticks);
    void set_progress_ticks_visible(bool visible);
    void set_progress_colors(const RgbaColor &track, const RgbaColor &fill, const RgbaColor &tick);
    void set_topbar_visible(bool visible);
    bool is_topbar_visible() const { return topbar_visible_; }

    void set_modeline_visible(bool visible);
    bool is_modeline_visible() const { return modeline_visible_; }
    void set_modeline(const std::string &left, const std::string &center, const std::string &right, bool is_markup = false);

    void set_sidebar(const std::string &mode, const std::vector<SidebarItem> &items, int active_idx = -1);
    void set_sidebar_width(int px);
    bool is_sidebar_open() const { return sidebar_mode_ != "none"; }

    void toggle_repl(bool show);
    bool is_repl_open() const { return repl_open_; }
    int repl_height() const;
    void set_repl_height(int px);
    void append_repl_line(const std::string &line);
    void append_repl_markup(const std::string &markup);
    void append_repl_raw(const std::string &text);
    void clear_repl_display();
    const std::vector<std::string> &repl_cmd_history() const { return repl_cmd_history_; }
    void set_repl_cmd_history(const std::vector<std::string> &hist);
    GtkWidget *create_repl_pane_widget(PaneId pid, BufId bid);
    void set_fullscreen(bool fs);
    bool is_fullscreen() const { return fullscreen_; }

    void set_audio_bar(const AudioBarState &state);
    void set_audio_bar_action_cb(uint64_t cb_id);
    bool is_audio_bar_visible() const { return audio_bar_visible_; }
    int audio_bar_height() const;
    const AudioBarState &audio_bar_state() const { return audio_bar_state_; }

    void push_toast(const std::string &level, const std::string &msg, int timeout_ms);
    void present_with_token(const std::string &activation_token);
    void close_window();

    bool handle_cancel_action();
    bool simulate_key_str(const std::string &key_str);
    bool simulate_repl_text(const std::string &text);
    bool simulate_repl_eval(const std::string &code);
    bool simulate_corfu_hover(int idx);
    bool is_corfu_visible() const { return corfu_visible_; }
    bool is_corfu_doc_visible() const;
    int corfu_count() const { return static_cast<int>(corfu_items_.size()); }
    void scroll_corfu_doc(double dy);
    double corfu_doc_scroll_value() const;
    void clear_repl_history();
    std::string repl_history_text() const;
    double repl_scroll_value() const;
    double corfu_scroll_value() const;
    bool save_screenshot(const std::string &out_png_path);
    bool focus_repl_input();

private:
    void build_ui(GtkApplication *app, const std::string &title, int width, int height, BufId initial_buf, PaneId initial_pane);
    void update_corfu_completions();
    bool update_corfu_doc_popup(int idx);
    void hide_corfu();
    void accept_corfu_selection();
    void move_corfu_selection(int delta);
    std::string current_repl_token(int *out_start_pos = nullptr) const;
    GtkWidget *active_repl_entry_widget() const;
    GtkWidget *active_repl_scroll_widget() const;
    void insert_repl_buffer_impl(const char *data, size_t len, bool is_markup);
    void exit_repl_input(GtkEntry *entry);
    bool dispatch_key_str(const std::string &key);
    void invoke_audio_bar_action(const char *action, Janet value);
    void seek_audio_from_x(double x, bool emit_action);
    void scroll_repl_to_bottom();
    void scroll_repl_by(double dy);

    static void draw_progress_bar(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer user_data);
    static void draw_audio_seekbar(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer user_data);
    static void on_audio_seek_pressed(GtkGestureClick *gesture, int n_press, double x, double y, gpointer user_data);
    static void on_audio_seek_drag_begin(GtkGestureDrag *gesture, double start_x, double start_y, gpointer user_data);
    static void on_audio_seek_drag_update(GtkGestureDrag *gesture, double offset_x, double offset_y, gpointer user_data);
    static void on_audio_seek_drag_end(GtkGestureDrag *gesture, double offset_x, double offset_y, gpointer user_data);
    static void on_audio_btn_clicked(GtkButton *btn, gpointer user_data);
    static gboolean get_overlay_child_position(GtkOverlay *overlay, GtkWidget *widget, GdkRectangle *alloc, gpointer user_data);
    static gboolean on_close_request(GtkWindow *win, gpointer user_data);
    static void on_is_active_notify(GObject *obj, GParamSpec *pspec, gpointer user_data);
    static void on_window_size_notify(GObject *obj, GParamSpec *pspec, gpointer user_data);
    static gboolean on_key_pressed(GtkEventControllerKey *ctrl, guint keyval, guint keycode, GdkModifierType state, gpointer user_data);
    static void on_root_motion(GtkEventControllerMotion *ctrl, double x, double y, gpointer user_data);
    static void on_right_click_pressed(GtkGestureClick *gesture, int n_press, double x, double y, gpointer user_data);
    static void on_sidebar_row_activated(GtkListBox *box, GtkListBoxRow *row, gpointer user_data);
    static void on_repl_changed(GtkEditable *editable, gpointer user_data);
    static void on_repl_activate(GtkEntry *entry, gpointer user_data);
    static gboolean on_repl_key(GtkEventControllerKey *ctrl, guint keyval, guint keycode, GdkModifierType state, gpointer user_data);
    static gboolean on_repl_prompt_scroll(GtkEventControllerScroll *ctrl, double dx, double dy, gpointer user_data);
    static void on_corfu_row_activated(GtkListBox *box, GtkListBoxRow *row, gpointer user_data);
    static void on_corfu_motion(GtkEventControllerMotion *ctrl, double x, double y, gpointer user_data);
    static void on_corfu_leave(GtkEventControllerMotion *ctrl, gpointer user_data);

    FrameId id_ = 0;
    PaneId focused_pane_ = 0;
    bool closing_ = false;
    bool topbar_visible_ = true;
    bool modeline_visible_ = true;
    bool repl_open_ = false;
    bool fullscreen_ = false;

    GtkWidget *window_ = nullptr;
    GtkWidget *root_overlay_ = nullptr;
    GtkWidget *main_vbox_ = nullptr;

    GtkWidget *header_wrap_ = nullptr;
    GtkWidget *topbar_ = nullptr;
    GtkWidget *topbar_title_ = nullptr;
    GtkWidget *topbar_chapter_ = nullptr;
    GtkWidget *progress_bar_ = nullptr;
    double progress_fraction_ = 0.0;
    std::vector<double> progress_ticks_;
    bool show_progress_ticks_ = true;
    RgbaColor prog_track_{0.2275f, 0.2275f, 0.2275f, 1.0f}; // #3a3a3a base02
    RgbaColor prog_fill_{0.3725f, 0.6863f, 1.0f, 1.0f};    // #5fafff base0B
    RgbaColor prog_tick_{0.0f, 0.6863f, 0.6863f, 1.0f};    // #00afaf base07

    GtkWidget *center_hbox_ = nullptr;
    GtkWidget *sidebar_box_ = nullptr;
    GtkWidget *sidebar_header_ = nullptr;
    GtkWidget *sidebar_scroll_ = nullptr;
    GtkWidget *sidebar_list_ = nullptr;
    int sidebar_width_ = 260;
    std::vector<SidebarItem> sidebar_items_;
    std::string sidebar_mode_ = "none";
    int sidebar_active_idx_ = -1;

    GtkWidget *workspace_box_ = nullptr;
    PaneTree panes_;

    GtkWidget *modeline_box_ = nullptr;
    GtkWidget *modeline_left_ = nullptr;
    GtkWidget *modeline_center_ = nullptr;
    GtkWidget *modeline_right_ = nullptr;

    GtkWidget *audio_bar_ = nullptr;
    GtkWidget *audio_play_btn_ = nullptr;
    GtkWidget *audio_seek_area_ = nullptr;
    GtkWidget *audio_time_lbl_ = nullptr;
    GtkWidget *audio_speaker_lbl_ = nullptr;
    GtkWidget *audio_speed_btn_ = nullptr;
    bool audio_bar_visible_ = false;
    bool audio_scrubbing_ = false;
    double audio_drag_start_x_ = 0.0;
    AudioBarState audio_bar_state_{};
    uint64_t audio_bar_cb_id_ = 0;

    GtkWidget *repl_box_ = nullptr;
    GtkWidget *repl_scroll_ = nullptr;
    GtkWidget *repl_history_view_ = nullptr;
    GtkTextBuffer *repl_history_buf_ = nullptr;
    GtkTextMark *repl_end_mark_ = nullptr;
    GtkWidget *repl_entry_ = nullptr;
    GtkWidget *active_repl_entry_ = nullptr;
    GtkWidget *active_repl_scroll_ = nullptr;
    int repl_preferred_height_ = 260;
    std::vector<std::string> repl_cmd_history_;
    int repl_history_cursor_ = -1;
    std::string repl_draft_;
    std::string repl_kill_ring_;
    bool updating_repl_entry_ = false;

    GtkWidget *corfu_popup_ = nullptr;
    GtkWidget *corfu_scroll_ = nullptr;
    GtkWidget *corfu_list_ = nullptr;
    GtkWidget *corfu_doc_popup_ = nullptr;
    GtkWidget *corfu_doc_scroll_ = nullptr;
    GtkWidget *corfu_doc_title_ = nullptr;
    GtkWidget *corfu_doc_body_ = nullptr;
    std::vector<CorfuItem> corfu_items_;
    int corfu_selected_ = -1;
    int corfu_hovered_ = -1;
    bool corfu_visible_ = false;

    std::unique_ptr<OverlayPanel> overlay_;
    std::unique_ptr<AnchoredPopover> popover_;
    GtkWidget *toast_box_ = nullptr;
};

} // namespace lr
