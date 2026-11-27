#include "ui/frame.hpp"
#include "doc/doc_view.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"

#include <algorithm>
#include <cctype>

namespace lr {

namespace {

std::string normalize_key_event(guint keyval, GdkModifierType state) {
    switch (keyval) {
    case GDK_KEY_Shift_L:
    case GDK_KEY_Shift_R:
    case GDK_KEY_Control_L:
    case GDK_KEY_Control_R:
    case GDK_KEY_Alt_L:
    case GDK_KEY_Alt_R:
    case GDK_KEY_Meta_L:
    case GDK_KEY_Meta_R:
    case GDK_KEY_Super_L:
    case GDK_KEY_Super_R:
    case GDK_KEY_Caps_Lock:
    case GDK_KEY_ISO_Level3_Shift:
        return {};
    default:
        break;
    }

    bool ctrl = (state & GDK_CONTROL_MASK) != 0;
    bool alt = (state & GDK_ALT_MASK) != 0;

    std::string base;
    switch (keyval) {
    case GDK_KEY_space: base = "SPC"; break;
    case GDK_KEY_Escape: base = "ESC"; break;
    case GDK_KEY_Return:
    case GDK_KEY_KP_Enter: base = "RET"; break;
    case GDK_KEY_Tab:
    case GDK_KEY_ISO_Left_Tab: base = "TAB"; break;
    case GDK_KEY_BackSpace: base = "BS"; break;
    case GDK_KEY_Delete: base = "DEL"; break;
    case GDK_KEY_Up: base = "UP"; break;
    case GDK_KEY_Down: base = "DOWN"; break;
    case GDK_KEY_Left: base = "LEFT"; break;
    case GDK_KEY_Right: base = "RIGHT"; break;
    case GDK_KEY_Home: base = "HOME"; break;
    case GDK_KEY_End: base = "END"; break;
    case GDK_KEY_Page_Up: base = "PGUP"; break;
    case GDK_KEY_Page_Down: base = "PGDN"; break;
    default: {
        guint32 uc = gdk_keyval_to_unicode(keyval);
        if (uc >= 32 && uc != 127) {
            if ((ctrl || alt) && uc >= 'A' && uc <= 'Z') {
                uc = static_cast<guint32>(std::tolower(static_cast<unsigned char>(uc)));
            }
            char utf8[8] = {0};
            int len = g_unichar_to_utf8(uc, utf8);
            base.assign(utf8, static_cast<size_t>(len));
        } else {
            const char *name = gdk_keyval_name(keyval);
            if (name) base = name;
        }
        break;
    }
    }

    if (base.empty()) return {};
    std::string prefix;
    if (ctrl) prefix += "C-";
    if (alt) prefix += "M-";
    return prefix + base;
}

bool is_sym_char(char c) {
    unsigned char u = static_cast<unsigned char>(c);
    return std::isalnum(u) || c == '-' || c == '_' || c == '/' || c == '*' ||
           c == '?' || c == '!' || c == '+' || c == '<' || c == '>' || c == '=';
}

} // namespace

Frame::Frame(FrameId id,
             GtkApplication *app,
             const std::string &title,
             int width,
             int height,
             BufId initial_buf,
             PaneId initial_pane)
    : id_(id), focused_pane_(initial_pane) {
    build_ui(app, title, width, height, initial_buf, initial_pane);
}

Frame::~Frame() {
    if (window_ && !closing_) {
        closing_ = true;
        gtk_window_destroy(GTK_WINDOW(window_));
        window_ = nullptr;
    }
}

void Frame::build_ui(GtkApplication *app, const std::string &title, int width, int height, BufId initial_buf, PaneId initial_pane) {
    window_ = gtk_application_window_new(app);
    gtk_window_set_title(GTK_WINDOW(window_), title.empty() ? "λ" : title.c_str());
    gtk_window_set_default_size(GTK_WINDOW(window_), width > 0 ? width : 1360, height > 0 ? height : 860);
    gtk_window_set_decorated(GTK_WINDOW(window_), TRUE);
    gtk_widget_add_css_class(window_, "lr-window");
    if (!App::instance().scrollbars_visible()) {
        gtk_widget_add_css_class(window_, "vr-hide-scrollbars");
    }

    root_overlay_ = gtk_overlay_new();
    g_signal_connect(root_overlay_, "get-child-position", G_CALLBACK(get_overlay_child_position), this);
    gtk_window_set_child(GTK_WINDOW(window_), root_overlay_);

    main_vbox_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_overlay_set_child(GTK_OVERLAY(root_overlay_), main_vbox_);

    // Minimalist zero-button headerbar: λ + Book Title + Chapter Name + integrated progress bar
    header_wrap_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(header_wrap_, "lr-header-wrap");

    topbar_ = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_widget_add_css_class(topbar_, "lr-topbar");

    GtkWidget *lambda_lbl = gtk_label_new("λ");
    gtk_widget_add_css_class(lambda_lbl, "lr-topbar-lambda");
    gtk_box_append(GTK_BOX(topbar_), lambda_lbl);

    topbar_title_ = gtk_label_new(title.empty() ? "" : title.c_str());
    gtk_label_set_ellipsize(GTK_LABEL(topbar_title_), PANGO_ELLIPSIZE_END);
    gtk_label_set_xalign(GTK_LABEL(topbar_title_), 0.0f);
    gtk_widget_add_css_class(topbar_title_, "lr-topbar-title");
    gtk_box_append(GTK_BOX(topbar_), topbar_title_);

    GtkWidget *spacer = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_set_hexpand(spacer, TRUE);
    gtk_box_append(GTK_BOX(topbar_), spacer);

    topbar_chapter_ = gtk_label_new("");
    gtk_label_set_ellipsize(GTK_LABEL(topbar_chapter_), PANGO_ELLIPSIZE_END);
    gtk_label_set_xalign(GTK_LABEL(topbar_chapter_), 1.0f);
    gtk_widget_add_css_class(topbar_chapter_, "lr-topbar-chapter");
    gtk_box_append(GTK_BOX(topbar_), topbar_chapter_);

    gtk_box_append(GTK_BOX(header_wrap_), topbar_);

    progress_bar_ = gtk_drawing_area_new();
    gtk_widget_set_size_request(progress_bar_, -1, 3);
    gtk_widget_set_hexpand(progress_bar_, TRUE);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(progress_bar_), draw_progress_bar, this, nullptr);
    gtk_box_append(GTK_BOX(header_wrap_), progress_bar_);

    gtk_box_append(GTK_BOX(main_vbox_), header_wrap_);

    // Center area (collapsible left sidebar + pane tree)
    center_hbox_ = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_set_hexpand(center_hbox_, TRUE);
    gtk_widget_set_vexpand(center_hbox_, TRUE);
    gtk_box_append(GTK_BOX(main_vbox_), center_hbox_);

    sidebar_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(sidebar_box_, "lr-sidebar");
    gtk_widget_set_size_request(sidebar_box_, sidebar_width_, -1);
    gtk_widget_set_visible(sidebar_box_, FALSE);

    sidebar_header_ = gtk_label_new("CONTENTS");
    gtk_label_set_xalign(GTK_LABEL(sidebar_header_), 0.0f);
    gtk_widget_add_css_class(sidebar_header_, "lr-section-label");
    gtk_box_append(GTK_BOX(sidebar_box_), sidebar_header_);

    sidebar_scroll_ = gtk_scrolled_window_new();
    gtk_widget_set_vexpand(sidebar_scroll_, TRUE);
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(sidebar_scroll_), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    sidebar_list_ = gtk_list_box_new();
    gtk_list_box_set_selection_mode(GTK_LIST_BOX(sidebar_list_), GTK_SELECTION_SINGLE);
    gtk_widget_add_css_class(sidebar_list_, "lr-sidebar-list");
    g_signal_connect(sidebar_list_, "row-activated", G_CALLBACK(on_sidebar_row_activated), this);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(sidebar_scroll_), sidebar_list_);
    gtk_box_append(GTK_BOX(sidebar_box_), sidebar_scroll_);

    gtk_box_append(GTK_BOX(center_hbox_), sidebar_box_);

    workspace_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_hexpand(workspace_box_, TRUE);
    gtk_widget_set_vexpand(workspace_box_, TRUE);
    gtk_box_append(GTK_BOX(center_hbox_), workspace_box_);

    panes_.init_root(workspace_box_, id_, initial_pane, initial_buf);
    panes_.update_focus_styles(focused_pane_);

    // Bottom Modeline
    modeline_box_ = gtk_center_box_new();
    gtk_widget_add_css_class(modeline_box_, "lr-modeline");
    modeline_left_ = gtk_label_new("");
    modeline_center_ = gtk_label_new("");
    modeline_right_ = gtk_label_new("NORMAL");
    gtk_widget_add_css_class(modeline_left_, "lr-modeline-label");
    gtk_widget_add_css_class(modeline_center_, "lr-modeline-label");
    gtk_widget_add_css_class(modeline_right_, "lr-modeline-right");
    gtk_center_box_set_start_widget(GTK_CENTER_BOX(modeline_box_), modeline_left_);
    gtk_center_box_set_center_widget(GTK_CENTER_BOX(modeline_box_), modeline_center_);
    gtk_center_box_set_end_widget(GTK_CENTER_BOX(modeline_box_), modeline_right_);
    gtk_box_append(GTK_BOX(main_vbox_), modeline_box_);

    // REPL drawer: plain GtkBox hidden via set_visible so collapsed height == 0px
    repl_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(repl_box_, "lr-repl-drawer");
    gtk_widget_set_vexpand(repl_box_, FALSE);
    gtk_widget_set_size_request(repl_box_, -1, 220);
    gtk_widget_set_visible(repl_box_, FALSE);

    GtkWidget *repl_scroll = gtk_scrolled_window_new();
    gtk_widget_set_vexpand(repl_scroll, TRUE);
    repl_history_buf_ = gtk_text_buffer_new(nullptr);
    repl_history_view_ = gtk_text_view_new_with_buffer(repl_history_buf_);
    g_object_unref(repl_history_buf_);
    gtk_text_view_set_editable(GTK_TEXT_VIEW(repl_history_view_), FALSE);
    gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(repl_history_view_), FALSE);
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(repl_history_view_), GTK_WRAP_WORD_CHAR);
    gtk_widget_add_css_class(repl_history_view_, "lr-repl-history");
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(repl_scroll), repl_history_view_);
    gtk_box_append(GTK_BOX(repl_box_), repl_scroll);

    GtkWidget *prompt_bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_widget_add_css_class(prompt_bar, "lr-repl-prompt-bar");
    GtkWidget *prompt_lbl = gtk_label_new("λ >");
    gtk_widget_add_css_class(prompt_lbl, "lr-repl-prompt-label");
    repl_entry_ = gtk_entry_new();
    gtk_widget_set_hexpand(repl_entry_, TRUE);
    gtk_widget_add_css_class(repl_entry_, "lr-repl-entry");
    gtk_box_append(GTK_BOX(prompt_bar), prompt_lbl);
    gtk_box_append(GTK_BOX(prompt_bar), repl_entry_);
    gtk_box_append(GTK_BOX(repl_box_), prompt_bar);
    gtk_box_append(GTK_BOX(main_vbox_), repl_box_);

    g_signal_connect(repl_entry_, "changed", G_CALLBACK(on_repl_changed), this);
    g_signal_connect(repl_entry_, "activate", G_CALLBACK(on_repl_activate), this);
    GtkEventController *repl_key = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(repl_key, GTK_PHASE_CAPTURE);
    g_signal_connect(repl_key, "key-pressed", G_CALLBACK(on_repl_key), this);
    gtk_widget_add_controller(repl_entry_, repl_key);

    // Corfu-style REPL completion popup
    corfu_popup_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(corfu_popup_, "lr-corfu-popup");
    gtk_widget_set_visible(corfu_popup_, FALSE);
    gtk_widget_set_halign(corfu_popup_, GTK_ALIGN_START);
    gtk_widget_set_valign(corfu_popup_, GTK_ALIGN_START);
    GtkWidget *corfu_scroll = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(corfu_scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(corfu_scroll), 220);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(corfu_scroll), TRUE);
    corfu_list_ = gtk_list_box_new();
    gtk_list_box_set_selection_mode(GTK_LIST_BOX(corfu_list_), GTK_SELECTION_SINGLE);
    gtk_widget_add_css_class(corfu_list_, "lr-corfu-list");
    g_signal_connect(corfu_list_, "row-activated", G_CALLBACK(on_corfu_row_activated), this);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(corfu_scroll), corfu_list_);
    gtk_box_append(GTK_BOX(corfu_popup_), corfu_scroll);
    gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), corfu_popup_);

    // Unified Vertico/Consult Overlay + Anchored Popover + Toast Stack
    overlay_ = std::make_unique<OverlayPanel>();
    gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), overlay_->widget());

    popover_ = std::make_unique<AnchoredPopover>(GTK_OVERLAY(root_overlay_));

    toast_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    gtk_widget_set_halign(toast_box_, GTK_ALIGN_END);
    gtk_widget_set_valign(toast_box_, GTK_ALIGN_START);
    gtk_widget_set_margin_top(toast_box_, 52);
    gtk_widget_set_margin_end(toast_box_, 16);
    gtk_widget_set_can_target(toast_box_, FALSE);
    gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), toast_box_);

    g_signal_connect(window_, "close-request", G_CALLBACK(on_close_request), this);
    g_signal_connect(window_, "notify::is-active", G_CALLBACK(on_is_active_notify), this);

    GtkEventController *win_key = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(win_key, GTK_PHASE_CAPTURE);
    g_signal_connect(win_key, "key-pressed", G_CALLBACK(on_key_pressed), this);
    gtk_widget_add_controller(window_, win_key);

    append_repl_line("[OK] Janet 1.43.1 VM + MuPDF + GTK 4 Vulkan ready.");
    gtk_window_present(GTK_WINDOW(window_));
}

void Frame::draw_progress_bar(GtkDrawingArea * /*area*/, cairo_t *cr, int width, int height, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    cairo_set_source_rgba(cr, self->prog_track_.r, self->prog_track_.g, self->prog_track_.b, self->prog_track_.a);
    cairo_rectangle(cr, 0, 0, width, height);
    cairo_fill(cr);

    double frac = std::clamp(self->progress_fraction_, 0.0, 1.0);
    if (frac > 0.0) {
        cairo_set_source_rgba(cr, self->prog_fill_.r, self->prog_fill_.g, self->prog_fill_.b, self->prog_fill_.a);
        cairo_rectangle(cr, 0, 0, std::max(1.0, width * frac), height);
        cairo_fill(cr);
    }

    if (self->show_progress_ticks_) {
        cairo_set_source_rgba(cr, self->prog_tick_.r, self->prog_tick_.g, self->prog_tick_.b, self->prog_tick_.a);
        for (double t : self->progress_ticks_) {
            if (t > 0.0 && t < 1.0) {
                double x = std::floor(t * width);
                cairo_rectangle(cr, x, 0, 1.0, height);
                cairo_fill(cr);
            }
        }
    }
}

gboolean Frame::get_overlay_child_position(GtkOverlay *overlay, GtkWidget *widget, GdkRectangle *alloc, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (self->popover_ && widget == self->popover_->widget()) {
        return self->popover_->compute_position(overlay, alloc) ? TRUE : FALSE;
    }
    if (widget == self->corfu_popup_ && self->corfu_visible_) {
        int ow = gtk_widget_get_width(GTK_WIDGET(overlay));
        int oh = gtk_widget_get_height(GTK_WIDGET(overlay));
        int w = std::min(460, std::max(260, ow - 40));
        GtkRequisition min_r{}, nat_r{};
        gtk_widget_get_preferred_size(self->corfu_popup_, &min_r, &nat_r);
        int h = std::clamp(nat_r.height > 0 ? nat_r.height : 140, 36, 230);
        int x = 44;
        int y = std::max(16, oh - self->repl_height() - h - 4);
        if (self->repl_entry_) {
            graphene_rect_t eb{};
            if (gtk_widget_compute_bounds(self->repl_entry_, GTK_WIDGET(overlay), &eb)) {
                x = std::clamp(static_cast<int>(eb.origin.x), 12, std::max(12, ow - w - 12));
                y = std::max(16, static_cast<int>(eb.origin.y) - h - 6);
            }
        }
        alloc->x = x;
        alloc->y = y;
        alloc->width = w;
        alloc->height = h;
        return TRUE;
    }
    return FALSE;
}

void Frame::set_focused_pane(PaneId pid) {
    if (panes_.find_pane(pid)) {
        focused_pane_ = pid;
        panes_.update_focus_styles(pid);
    }
}

void Frame::set_title(const std::string &title) {
    if (window_) {
        gtk_window_set_title(GTK_WINDOW(window_), title.empty() ? "λ" : title.c_str());
    }
    if (topbar_title_) {
        gtk_label_set_text(GTK_LABEL(topbar_title_), title.c_str());
    }
}

void Frame::set_headerline(const std::string &book_title, const std::string &chapter_name) {
    if (window_) {
        gtk_window_set_title(GTK_WINDOW(window_), book_title.empty() ? "λ" : book_title.c_str());
    }
    if (topbar_title_) {
        gtk_label_set_text(GTK_LABEL(topbar_title_), book_title.c_str());
    }
    if (topbar_chapter_) {
        gtk_label_set_text(GTK_LABEL(topbar_chapter_), chapter_name.c_str());
    }
}

void Frame::set_progress(double fraction) {
    progress_fraction_ = std::clamp(fraction, 0.0, 1.0);
    if (progress_bar_) gtk_widget_queue_draw(progress_bar_);
}

void Frame::set_progress_ticks(const std::vector<double> &ticks) {
    progress_ticks_ = ticks;
    if (progress_bar_) gtk_widget_queue_draw(progress_bar_);
}

void Frame::set_progress_ticks_visible(bool visible) {
    show_progress_ticks_ = visible;
    if (progress_bar_) gtk_widget_queue_draw(progress_bar_);
}

void Frame::set_progress_colors(const RgbaColor &track, const RgbaColor &fill, const RgbaColor &tick) {
    prog_track_ = track;
    prog_fill_ = fill;
    prog_tick_ = tick;
    if (progress_bar_) gtk_widget_queue_draw(progress_bar_);
}

void Frame::set_topbar_visible(bool visible) {
    topbar_visible_ = visible;
    if (header_wrap_) {
        gtk_widget_set_visible(header_wrap_, visible ? TRUE : FALSE);
    }
}

void Frame::set_modeline_visible(bool visible) {
    modeline_visible_ = visible;
    if (modeline_box_) {
        gtk_widget_set_visible(modeline_box_, visible ? TRUE : FALSE);
    }
}

void Frame::set_modeline(const std::string &left, const std::string &center, const std::string &right, bool is_markup) {
    auto apply_lbl = [&](GtkWidget *lbl, const std::string &txt) {
        if (!lbl) return;
        if (is_markup) gtk_label_set_markup(GTK_LABEL(lbl), txt.c_str());
        else gtk_label_set_text(GTK_LABEL(lbl), txt.c_str());
    };
    apply_lbl(modeline_left_, left);
    apply_lbl(modeline_center_, center);
    apply_lbl(modeline_right_, right);
}

void Frame::set_sidebar_width(int px) {
    sidebar_width_ = std::clamp(px, 180, 640);
    if (sidebar_box_) {
        gtk_widget_set_size_request(sidebar_box_, sidebar_width_, -1);
    }
}

void Frame::set_sidebar(const std::string &mode, const std::vector<SidebarItem> &items, int active_idx) {
    sidebar_mode_ = mode;
    sidebar_items_ = items;

    while (GtkWidget *child = gtk_widget_get_first_child(sidebar_list_)) {
        gtk_list_box_remove(GTK_LIST_BOX(sidebar_list_), child);
    }

    if (mode == "none") {
        gtk_widget_set_visible(sidebar_box_, FALSE);
        return;
    }

    gtk_label_set_text(GTK_LABEL(sidebar_header_), mode == "search" ? "SEARCH RESULTS" : "CONTENTS");
    for (const auto &it : items) {
        GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
        gtk_widget_set_margin_start(row, it.depth * 16);

        GtkWidget *lbl = gtk_label_new(it.title.c_str());
        gtk_label_set_xalign(GTK_LABEL(lbl), 0.0f);
        gtk_label_set_ellipsize(GTK_LABEL(lbl), PANGO_ELLIPSIZE_END);
        gtk_widget_set_hexpand(lbl, TRUE);
        gtk_box_append(GTK_BOX(row), lbl);

        std::string meta = it.meta.empty() ? std::to_string(it.page) : it.meta;
        GtkWidget *pg = gtk_label_new(meta.c_str());
        gtk_widget_add_css_class(pg, "lr-sidebar-meta");
        gtk_box_append(GTK_BOX(row), pg);

        gtk_list_box_append(GTK_LIST_BOX(sidebar_list_), row);
    }

    if (active_idx >= 0 && active_idx < static_cast<int>(items.size())) {
        if (GtkListBoxRow *row = gtk_list_box_get_row_at_index(GTK_LIST_BOX(sidebar_list_), active_idx)) {
            gtk_list_box_select_row(GTK_LIST_BOX(sidebar_list_), row);
            gtk_widget_grab_focus(GTK_WIDGET(row));
        }
    }
    gtk_widget_set_visible(sidebar_box_, TRUE);
}

void Frame::toggle_repl(bool show) {
    repl_open_ = show;
    gtk_widget_set_visible(repl_box_, show ? TRUE : FALSE);
    if (show) {
        App::instance().set_capture_mode(false);
        gtk_widget_grab_focus(repl_entry_);
    } else {
        hide_corfu();
        App::instance().set_capture_mode(true);
        if (PaneNode *p = panes_.find_pane(focused_pane_); p && p->view_widget) {
            gtk_widget_grab_focus(p->view_widget);
        }
    }
}

int Frame::repl_height() const {
    if (!repl_open_ || !repl_box_ || !gtk_widget_get_visible(repl_box_)) {
        return 0;
    }
    return gtk_widget_get_height(repl_box_);
}

void Frame::append_repl_line(const std::string &line) {
    if (!window_ || !repl_history_buf_) return;
    GtkTextIter end;
    gtk_text_buffer_get_end_iter(repl_history_buf_, &end);
    std::string text = line + "\n";
    gtk_text_buffer_insert(repl_history_buf_, &end, text.c_str(), static_cast<gint>(text.size()));
    if (repl_history_view_) {
        gtk_text_buffer_get_end_iter(repl_history_buf_, &end);
        gtk_text_view_scroll_to_iter(GTK_TEXT_VIEW(repl_history_view_), &end, 0.0, FALSE, 0.0, 1.0);
    }
}

void Frame::set_scrollbars_visible(bool visible) {
    if (!window_) return;
    if (visible) {
        gtk_widget_remove_css_class(window_, "vr-hide-scrollbars");
    } else {
        gtk_widget_add_css_class(window_, "vr-hide-scrollbars");
    }
}

void Frame::set_fullscreen(bool fs) {
    fullscreen_ = fs;
    if (!window_) return;
    if (fs) gtk_window_fullscreen(GTK_WINDOW(window_));
    else gtk_window_unfullscreen(GTK_WINDOW(window_));
}

namespace {
struct ToastCleanup {
    GtkWidget *box = nullptr;
    GtkWidget *toast = nullptr;
};

gboolean dismiss_toast_cb(gpointer user_data) {
    auto *tc = static_cast<ToastCleanup *>(user_data);
    if (tc->box && tc->toast && GTK_IS_BOX(tc->box) && gtk_widget_get_parent(tc->toast) == tc->box) {
        gtk_box_remove(GTK_BOX(tc->box), tc->toast);
    }
    delete tc;
    return G_SOURCE_REMOVE;
}
} // namespace

void Frame::push_toast(const std::string &level, const std::string &msg, int timeout_ms) {
    if (!toast_box_) return;
    GtkWidget *toast = gtk_label_new(msg.c_str());
    gtk_label_set_wrap(GTK_LABEL(toast), TRUE);
    gtk_label_set_max_width_chars(GTK_LABEL(toast), 56);
    gtk_label_set_xalign(GTK_LABEL(toast), 0.0f);
    gtk_widget_add_css_class(toast, "lr-toast");
    if (level == "error") gtk_widget_add_css_class(toast, "lr-toast-error");
    else if (level == "warn") gtk_widget_add_css_class(toast, "lr-toast-warn");
    else gtk_widget_add_css_class(toast, "lr-toast-info");

    gtk_box_append(GTK_BOX(toast_box_), toast);
    int ms = std::max(500, timeout_ms);
    g_timeout_add(static_cast<guint>(ms), dismiss_toast_cb, new ToastCleanup{toast_box_, toast});
}

void Frame::present_with_token(const std::string &activation_token) {
    if (!window_) return;
    if (!activation_token.empty()) {
        gtk_window_set_startup_id(GTK_WINDOW(window_), activation_token.c_str());
    }
    gtk_window_present(GTK_WINDOW(window_));
}

void Frame::close_window() {
    if (closing_) return;
    closing_ = true;
    if (window_) {
        gtk_window_destroy(GTK_WINDOW(window_));
        window_ = nullptr;
    }
}

std::string Frame::current_repl_token(int *out_start_pos) const {
    const char *txt = repl_entry_ ? gtk_editable_get_text(GTK_EDITABLE(repl_entry_)) : "";
    std::string s = txt ? txt : "";
    int pos = repl_entry_ ? gtk_editable_get_position(GTK_EDITABLE(repl_entry_)) : static_cast<int>(s.size());
    pos = std::clamp(pos, 0, static_cast<int>(s.size()));
    int start = pos;
    while (start > 0 && is_sym_char(s[static_cast<size_t>(start - 1)])) {
        --start;
    }
    if (out_start_pos) *out_start_pos = start;
    return s.substr(static_cast<size_t>(start), static_cast<size_t>(pos - start));
}

void Frame::hide_corfu() {
    if (!corfu_visible_) return;
    corfu_visible_ = false;
    corfu_items_.clear();
    corfu_selected_ = -1;
    gtk_widget_set_visible(corfu_popup_, FALSE);
}

void Frame::update_corfu_completions() {
    std::string prefix = current_repl_token();
    if (prefix.size() < 2) {
        hide_corfu();
        return;
    }

    auto &vm = JanetVm::instance();
    if (!vm.env()) return;
    Janet binding = janet_wrap_nil();
    if (janet_resolve(vm.env(), janet_csymbol("repl/complete"), &binding) == JANET_BINDING_NONE ||
        !janet_checktype(binding, JANET_FUNCTION)) {
        return;
    }

    Janet arg = jhelp::make_str(prefix);
    Janet out = janet_wrap_nil();
    if (!vm.pcall(janet_unwrap_function(binding), 1, &arg, &out)) {
        hide_corfu();
        return;
    }

    corfu_items_.clear();
    const Janet *arr = nullptr;
    int32_t len = 0;
    if (janet_indexed_view(out, &arr, &len)) {
        int lim = std::min<int>(len, 16);
        for (int i = 0; i < lim; ++i) {
            CorfuItem ci;
            if (janet_checktype(arr[i], JANET_STRING)) {
                ci.sym = jhelp::to_std_string(arr[i]);
            } else {
                ci.sym = jhelp::opt_string_field(arr[i], "sym").value_or("");
                ci.kind = jhelp::opt_string_field(arr[i], "kind").value_or("");
                ci.doc = jhelp::opt_string_field(arr[i], "doc").value_or("");
            }
            if (!ci.sym.empty()) corfu_items_.push_back(std::move(ci));
        }
    }

    while (GtkWidget *c = gtk_widget_get_first_child(corfu_list_)) {
        gtk_list_box_remove(GTK_LIST_BOX(corfu_list_), c);
    }
    if (corfu_items_.empty()) {
        hide_corfu();
        return;
    }

    for (const auto &it : corfu_items_) {
        GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 14);
        GtkWidget *sym = gtk_label_new(it.sym.c_str());
        gtk_label_set_xalign(GTK_LABEL(sym), 0.0f);
        gtk_widget_set_hexpand(sym, TRUE);
        gtk_widget_add_css_class(sym, "lr-corfu-sym");
        gtk_box_append(GTK_BOX(row), sym);

        std::string meta = !it.doc.empty() ? it.doc : it.kind;
        if (!meta.empty()) {
            GtkWidget *m = gtk_label_new(meta.c_str());
            gtk_label_set_ellipsize(GTK_LABEL(m), PANGO_ELLIPSIZE_END);
            gtk_label_set_max_width_chars(GTK_LABEL(m), 32);
            gtk_widget_add_css_class(m, "lr-corfu-meta");
            gtk_box_append(GTK_BOX(row), m);
        }
        gtk_list_box_append(GTK_LIST_BOX(corfu_list_), row);
    }

    corfu_selected_ = 0;
    if (GtkListBoxRow *r = gtk_list_box_get_row_at_index(GTK_LIST_BOX(corfu_list_), 0)) {
        gtk_list_box_select_row(GTK_LIST_BOX(corfu_list_), r);
    }
    corfu_visible_ = true;
    gtk_widget_set_visible(corfu_popup_, TRUE);
    gtk_widget_queue_allocate(root_overlay_);
}

void Frame::move_corfu_selection(int delta) {
    if (!corfu_visible_ || corfu_items_.empty()) return;
    int n = static_cast<int>(corfu_items_.size());
    corfu_selected_ = (corfu_selected_ + delta + n) % n;
    if (GtkListBoxRow *r = gtk_list_box_get_row_at_index(GTK_LIST_BOX(corfu_list_), corfu_selected_)) {
        gtk_list_box_select_row(GTK_LIST_BOX(corfu_list_), r);
    }
}

void Frame::accept_corfu_selection() {
    if (!corfu_visible_ || corfu_selected_ < 0 || corfu_selected_ >= static_cast<int>(corfu_items_.size())) return;
    const std::string sym = corfu_items_[static_cast<size_t>(corfu_selected_)].sym;
    int start = 0;
    current_repl_token(&start);
    const char *txt = gtk_editable_get_text(GTK_EDITABLE(repl_entry_));
    std::string s = txt ? txt : "";
    int pos = std::clamp(gtk_editable_get_position(GTK_EDITABLE(repl_entry_)), start, static_cast<int>(s.size()));

    std::string next = s.substr(0, static_cast<size_t>(start)) + sym + s.substr(static_cast<size_t>(pos));
    updating_repl_entry_ = true;
    gtk_editable_set_text(GTK_EDITABLE(repl_entry_), next.c_str());
    gtk_editable_set_position(GTK_EDITABLE(repl_entry_), start + static_cast<int>(sym.size()));
    updating_repl_entry_ = false;
    hide_corfu();
}

void Frame::on_corfu_row_activated(GtkListBox * /*box*/, GtkListBoxRow *row, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!row) return;
    self->corfu_selected_ = gtk_list_box_row_get_index(row);
    self->accept_corfu_selection();
}

gboolean Frame::on_close_request(GtkWindow * /*win*/, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    self->closing_ = true;
    self->window_ = nullptr;
    FrameId fid = self->id_;
    App::instance().on_frame_destroyed(fid);
    return FALSE;
}

void Frame::on_is_active_notify(GObject *obj, GParamSpec * /*pspec*/, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (gtk_window_is_active(GTK_WINDOW(obj))) {
        App::instance().set_current_frame(self->id_);
    }
}

gboolean Frame::on_key_pressed(GtkEventControllerKey * /*ctrl*/, guint keyval, guint /*keycode*/, GdkModifierType state, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    std::string key_str = normalize_key_event(keyval, state);
    if (key_str.empty()) return FALSE;

    if (!App::instance().is_capture_mode()) {
        if (key_str == "ESC" || key_str == "C-g") {
            if (self->popover_->is_visible()) {
                self->popover_->hide();
                return TRUE;
            }
            if (self->overlay_->is_open()) {
                self->overlay_->close(true);
                return TRUE;
            }
            if (self->corfu_visible_) {
                self->hide_corfu();
                return TRUE;
            }
            if (self->repl_open_) {
                self->toggle_repl(false);
                return TRUE;
            }
        }
        return FALSE;
    }

    if (self->popover_->is_visible() && (key_str == "ESC" || key_str == "C-g" || key_str == "q")) {
        self->popover_->hide();
        return TRUE;
    }

    auto &vm = JanetVm::instance();
    if (!vm.env()) return FALSE;
    Janet binding = janet_wrap_nil();
    if (janet_resolve(vm.env(), janet_csymbol("dispatch-key"), &binding) != JANET_BINDING_NONE &&
        janet_checktype(binding, JANET_FUNCTION)) {
        Janet argv[2] = {jhelp::make_id(self->id_), jhelp::make_str(key_str)};
        Janet out = janet_wrap_nil();
        vm.pcall(janet_unwrap_function(binding), 2, argv, &out);
    }
    return TRUE;
}

void Frame::on_sidebar_row_activated(GtkListBox * /*box*/, GtkListBoxRow *row, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!row) return;
    int idx = gtk_list_box_row_get_index(row);
    if (idx < 0 || idx >= static_cast<int>(self->sidebar_items_.size())) return;
    const auto &it = self->sidebar_items_[static_cast<size_t>(idx)];
    if (PaneNode *pane = self->panes_.find_pane(self->focused_pane_)) {
        if (pane->view_widget && LR_IS_DOC_VIEW(pane->view_widget)) {
            lr_doc_view_goto(LR_DOC_VIEW(pane->view_widget), it.page, 0.0);
            gtk_widget_grab_focus(pane->view_widget);
        }
    }
}

void Frame::on_repl_changed(GtkEditable * /*editable*/, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (self->updating_repl_entry_ || !self->repl_open_) return;
    self->update_corfu_completions();
}

void Frame::on_repl_activate(GtkEntry *entry, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (self->corfu_visible_) {
        self->accept_corfu_selection();
        return;
    }
    const char *txt = gtk_editable_get_text(GTK_EDITABLE(entry));
    std::string code = txt ? txt : "";
    if (code.empty()) return;

    self->repl_cmd_history_.push_back(code);
    self->repl_history_cursor_ = static_cast<int>(self->repl_cmd_history_.size());
    self->append_repl_line("λ > " + code);
    self->updating_repl_entry_ = true;
    gtk_editable_set_text(GTK_EDITABLE(entry), "");
    self->updating_repl_entry_ = false;

    Janet out = janet_wrap_nil();
    std::string err;
    if (JanetVm::instance().eval_string(code, "<repl>", &out, &err)) {
        self->append_repl_line("[OK] " + JanetVm::instance().format_value(out));
    } else {
        self->append_repl_line("[ERR] " + err);
    }
}

gboolean Frame::on_repl_key(GtkEventControllerKey * /*ctrl*/, guint keyval, guint /*keycode*/, GdkModifierType state, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    bool ctrl = (state & GDK_CONTROL_MASK) != 0;
    if (self->corfu_visible_) {
        if (keyval == GDK_KEY_Tab || keyval == GDK_KEY_Down || (ctrl && keyval == GDK_KEY_n)) {
            self->move_corfu_selection(1);
            return TRUE;
        }
        if (keyval == GDK_KEY_ISO_Left_Tab || keyval == GDK_KEY_Up || (ctrl && keyval == GDK_KEY_p)) {
            self->move_corfu_selection(-1);
            return TRUE;
        }
        if (keyval == GDK_KEY_Escape || (ctrl && (keyval == GDK_KEY_g || keyval == GDK_KEY_G))) {
            self->hide_corfu();
            return TRUE;
        }
        if (keyval == GDK_KEY_Return || keyval == GDK_KEY_KP_Enter) {
            self->accept_corfu_selection();
            return TRUE;
        }
    } else if (keyval == GDK_KEY_Tab) {
        self->update_corfu_completions();
        return TRUE;
    }

    if (keyval == GDK_KEY_Escape || (ctrl && (keyval == GDK_KEY_g || keyval == GDK_KEY_G))) {
        self->toggle_repl(false);
        return TRUE;
    }
    if (keyval == GDK_KEY_Up && !self->repl_cmd_history_.empty()) {
        if (self->repl_history_cursor_ < 0) self->repl_history_cursor_ = static_cast<int>(self->repl_cmd_history_.size());
        if (self->repl_history_cursor_ > 0) --self->repl_history_cursor_;
        self->updating_repl_entry_ = true;
        gtk_editable_set_text(GTK_EDITABLE(self->repl_entry_), self->repl_cmd_history_[static_cast<size_t>(self->repl_history_cursor_)].c_str());
        gtk_editable_set_position(GTK_EDITABLE(self->repl_entry_), -1);
        self->updating_repl_entry_ = false;
        return TRUE;
    }
    if (keyval == GDK_KEY_Down && !self->repl_cmd_history_.empty()) {
        self->updating_repl_entry_ = true;
        if (self->repl_history_cursor_ + 1 < static_cast<int>(self->repl_cmd_history_.size())) {
            ++self->repl_history_cursor_;
            gtk_editable_set_text(GTK_EDITABLE(self->repl_entry_), self->repl_cmd_history_[static_cast<size_t>(self->repl_history_cursor_)].c_str());
        } else {
            self->repl_history_cursor_ = static_cast<int>(self->repl_cmd_history_.size());
            gtk_editable_set_text(GTK_EDITABLE(self->repl_entry_), "");
        }
        gtk_editable_set_position(GTK_EDITABLE(self->repl_entry_), -1);
        self->updating_repl_entry_ = false;
        return TRUE;
    }
    return FALSE;
}

} // namespace lr
