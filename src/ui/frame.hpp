#pragma once

#include "core/types.hpp"
#include "ui/node.hpp"
#include "ui/overlay.hpp"
#include "ui/pane.hpp"
#include "ui/popover.hpp"

#include <gtk/gtk.h>

#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace lr {

// Mechanical keyval -> key-string translation only; no command policy.
std::string normalize_key_event(guint keyval, GdkModifierType state);
// Also encodes Shift as "S-" in modified keys (C-S-n, S-TAB) to keep chords distinct.
std::string normalize_overlay_key_event(guint keyval, GdkModifierType state);
bool parse_key_str(const std::string &key_str, guint &keyval_out, GdkModifierType &state_out);

bool call_vm_global_safe(const char *name, Janet *out, int32_t argc, const Janet *argv);

// Pack already-wrapped Janet values and dispatch a VM global safely without
// allowing C++ exceptions or unreported policy errors to propagate out.
template <typename... Args> bool call_vm_global(const char *name, Janet *out, Args... args) {
  if constexpr (sizeof...(Args) == 0) {
    return call_vm_global_safe(name, out, 0, nullptr);
  } else {
    Janet argv[] = {args...};
    return call_vm_global_safe(name, out, static_cast<int32_t>(sizeof...(args)), argv);
  }
}

struct SidebarItem {
    std::string title;
    int page = 1;
    int depth = 0;
    std::string meta;
};

struct CompletionItem {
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

/// Top-level GTK application window owning the header bar, modeline, sidebars,
/// floating overlay container, recursive PaneTree, and active buffer views.
class Frame {
public:
    Frame(FrameId id, GtkApplication *app, const std::string &title, int width, int height, BufId initial_buf,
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
    void set_modeline(const std::string &left, const std::string &center,
                      const std::string &right, bool is_markup = false);

    void set_sidebar(const std::string &mode, const std::vector<SidebarItem> &items, int active_idx = -1);
    void set_sidebar_width(int px);
    bool is_sidebar_open() const { return sidebar_mode_ != "none"; }

    void append_repl_line(const std::string &line);
    void append_repl_markup(const std::string &markup);
    void append_repl_raw(const std::string &text);
    void clear_repl_display();
    void scroll_repl_by(double dy);
    void repl_cursor_move(int delta);
    int repl_cursor_pos() const;
    int repl_cursor_len() const;
    std::string repl_entry_text() const;
    void repl_exit_input();

    // Buffer-scoped REPL state. A frame may host two REPL panes; the focused
    // one decides which buffer's transcript/editor the legacy cfuns address.
    std::shared_ptr<BufferModel> focused_repl_buffer();
    // Called by the REPL view's focus controller without stealing focus back
    // to the transcript (unlike set_focused_pane).
    void set_focused_pane_from_entry(PaneId pid);
    // Signals from the REPL entry widget; the buffer's EditorModel is the
    // single source of truth for the input text.
    void repl_entry_changed(BufId bid);
    void repl_entry_activate(GtkEntry *entry, BufId bid);
    // Called by the single window-level key router when input/handle returns
    // an :insert string. Returns false when there is no editable target.
    bool insert_into_focused_input(const std::string &text);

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
    bool simulate_completion_hover(int idx);
    bool is_completion_visible() const { return completion_visible_; }
    bool is_completion_doc_visible() const;
    void completion_move(int delta) { move_completion_selection(delta); }
    void completion_accept() { accept_completion_selection(); }
    void completion_hide() { hide_completion(); }
    void completion_show() { update_completion_completions(); }
    void completion_doc_scroll(double dy) { scroll_completion_doc(dy); }
    int completion_count() const { return static_cast<int>(completion_items_.size()); }
    int completion_selected() const { return completion_selected_; }
    void scroll_completion_doc(double dy);
    double completion_doc_scroll_value() const;
    // Clears only the live transcript/entry; the canonical history service
    // (history.janet) owns the stored commands.
    void clear_repl_transcript();
    std::string repl_transcript_text() const;
    double repl_scroll_value() const;
    double completion_scroll_value() const;
    bool save_screenshot(const std::string &out_png_path);
    bool focus_repl_input();

    bool is_closing() const { return closing_ || destroying_; }

    GtkWidget *region_container(UiRegion r) const;
    NodeId named_node(const std::string &name) const;
    void set_named_node(const std::string &name, NodeId id);
    std::vector<NodeId> region_get(UiRegion r) const;
    bool region_set(UiRegion r, const std::vector<NodeId> &nodes);
    void detach_from_region(NodeId id);
    bool place_node(NodeId id, const UiPlacement &placement);
    bool open_float(NodeId id, const UiPlacement &placement);
    bool close_float(NodeId id);
    void reorder_float_siblings();

    bool focus_node(NodeId id);
    NodeId focused_node_id() const;
    std::vector<NodeId> focused_node_path() const;
    NodeId active_modal_node();

private:
    void build_ui(GtkApplication *app, const std::string &title, int width, int height,
                  BufId initial_buf, PaneId initial_pane);
    void schedule_destroy_notification();
    void update_completion_completions();
    bool update_completion_doc_popup(int idx);
    void hide_completion();
    void accept_completion_selection();
    void move_completion_selection(int delta);
    std::string current_repl_token(int *out_start_pos = nullptr) const;
    GtkWidget *active_repl_entry_widget() const;
    GtkWidget *active_repl_scroll_widget() const;
    void insert_repl_buffer_impl(const char *data, size_t len, bool is_markup);
    void exit_repl_input();
    // Simulations may precede the pane; open via Janet so the normal pane path runs.
    GtkWidget *ensure_repl_entry_for_sim();
    void invoke_audio_bar_action(const char *action, Janet value);
    void seek_audio_from_x(double x, bool emit_action);
    void scroll_repl_to_bottom();

    static void draw_progress_bar(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer user_data);
    static void draw_audio_seekbar(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer user_data);
    static void on_audio_seek_pressed(GtkGestureClick *gesture, int n_press, double x, double y, gpointer user_data);
    static void on_audio_seek_drag_begin(GtkGestureDrag *gesture, double start_x, double start_y, gpointer user_data);
    static void on_audio_seek_drag_update(GtkGestureDrag *gesture, double offset_x,
                                          double offset_y, gpointer user_data);
    static void on_audio_seek_drag_end(GtkGestureDrag *gesture, double offset_x, double offset_y, gpointer user_data);
    static void on_audio_btn_clicked(GtkButton *btn, gpointer user_data);
    static gboolean get_overlay_child_position(GtkOverlay *overlay, GtkWidget *widget,
                                               GdkRectangle *alloc, gpointer user_data);
    bool compute_float_placement(UiNode &node, int ow, int oh, GdkRectangle *alloc, int depth);
    void refresh_node_placement_rect(UiNode &node);
    NodeId node_from_focus_widget(GtkWidget *fw) const;
    void focus_into_modal(UiNode &node);
    void pop_modal_if_present(NodeId id);
    static void on_focus_widget_notify(GObject *obj, GParamSpec *pspec, gpointer user_data);
    static gboolean on_close_request(GtkWindow *win, gpointer user_data);
    static void on_window_destroy(GtkWidget *widget, gpointer user_data);
    static void on_is_active_notify(GObject *obj, GParamSpec *pspec, gpointer user_data);
    static void on_window_size_notify(GObject *obj, GParamSpec *pspec, gpointer user_data);
    static gboolean on_key_pressed(GtkEventControllerKey *ctrl, guint keyval,
                                   guint keycode, GdkModifierType state,
                                   gpointer user_data);
    static void on_right_click_pressed(GtkGestureClick *gesture, int n_press, double x, double y, gpointer user_data);
    static void on_sidebar_row_activated(GtkListBox *box, GtkListBoxRow *row, gpointer user_data);
    static void on_completion_row_activated(GtkListBox *box, GtkListBoxRow *row, gpointer user_data);
    static void on_completion_motion(GtkEventControllerMotion *ctrl, double x, double y, gpointer user_data);
    static void on_completion_leave(GtkEventControllerMotion *ctrl, gpointer user_data);

    FrameId id_ = 0;
    PaneId focused_pane_ = 0;
    bool closing_ = false;
    // Destructor sets this to stop "destroy" from scheduling teardown twice.
    bool destroying_ = false;
    guint destroy_idle_id_ = 0;
    // Coalesces the paired default-width/default-height notifications.
    guint size_notify_idle_id_ = 0;
    int last_reported_w_ = 0;
    int last_reported_h_ = 0;
    bool topbar_visible_ = true;
    bool modeline_visible_ = true;
    bool fullscreen_ = false;

    GtkWidget *window_ = nullptr;
    GtkWidget *root_overlay_ = nullptr;
    GtkWidget *main_vbox_ = nullptr;

    GtkWidget *top_box_ = nullptr;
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
    GtkWidget *left_box_ = nullptr;
    GtkWidget *center_box_ = nullptr;
    GtkWidget *right_box_ = nullptr;
    GtkWidget *bottom_box_ = nullptr;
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

    GtkWidget *completion_popup_ = nullptr;
    GtkWidget *completion_scroll_ = nullptr;
    GtkWidget *completion_list_ = nullptr;
    GtkWidget *completion_doc_popup_ = nullptr;
    GtkWidget *completion_doc_scroll_ = nullptr;
    GtkWidget *completion_doc_title_ = nullptr;
    GtkWidget *completion_doc_body_ = nullptr;
    std::vector<CompletionItem> completion_items_;
    int completion_selected_ = -1;
    int completion_hovered_ = -1;
    bool completion_visible_ = false;

    std::unique_ptr<OverlayPanel> overlay_;
    std::unique_ptr<AnchoredPopover> popover_;
    GtkWidget *toast_box_ = nullptr;

    struct ModalEntry {
        NodeId node_id = 0;
        WeakWidgetRef prev_focus_widget;
        NodeId prev_focus_node = 0;
    };

    std::unordered_map<UiRegion, std::vector<NodeId>> region_nodes_;
    std::unordered_map<std::string, NodeId> named_nodes_;
    std::vector<ModalEntry> modal_stack_;
    NodeId focused_node_ = 0;
    bool in_modeline_shim_ = false;
};

} // namespace lr
