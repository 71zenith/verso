#include "ui/frame.hpp"
#include "doc/doc_view.hpp"
#include "ext/extensions.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"
#include "ui/readline_keys.hpp"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <filesystem>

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
    return std::isalnum(u) || c == ':' || c == '-' || c == '_' || c == '/' || c == '*' ||
           c == '?' || c == '!' || c == '+' || c == '<' || c == '>' || c == '=';
}

bool parse_key_str(const std::string &key_str, guint &keyval_out, GdkModifierType &state_out) {
    keyval_out = 0;
    int state_bits = 0;
    std::string rem = key_str;
    while (rem.size() >= 2) {
        if (rem.rfind("C-", 0) == 0) {
            state_bits |= GDK_CONTROL_MASK;
            rem.erase(0, 2);
        } else if (rem.rfind("M-", 0) == 0) {
            state_bits |= GDK_ALT_MASK;
            rem.erase(0, 2);
        } else if (rem.rfind("S-", 0) == 0) {
            state_bits |= GDK_SHIFT_MASK;
            rem.erase(0, 2);
        } else {
            break;
        }
    }
    if (rem.empty()) return false;

    bool shift = (state_bits & GDK_SHIFT_MASK) != 0;
    if (rem == "SPC") keyval_out = GDK_KEY_space;
    else if (rem == "ESC") keyval_out = GDK_KEY_Escape;
    else if (rem == "RET") keyval_out = GDK_KEY_Return;
    else if (rem == "TAB") keyval_out = shift ? GDK_KEY_ISO_Left_Tab : GDK_KEY_Tab;
    else if (rem == "ISO_Left_Tab") { keyval_out = GDK_KEY_ISO_Left_Tab; state_bits |= GDK_SHIFT_MASK; }
    else if (rem == "BS") keyval_out = GDK_KEY_BackSpace;
    else if (rem == "DEL") keyval_out = GDK_KEY_Delete;
    else if (rem == "UP") keyval_out = GDK_KEY_Up;
    else if (rem == "DOWN") keyval_out = GDK_KEY_Down;
    else if (rem == "LEFT") keyval_out = GDK_KEY_Left;
    else if (rem == "RIGHT") keyval_out = GDK_KEY_Right;
    else if (rem == "HOME") keyval_out = GDK_KEY_Home;
    else if (rem == "END") keyval_out = GDK_KEY_End;
    else if (rem == "PGUP") keyval_out = GDK_KEY_Page_Up;
    else if (rem == "PGDN") keyval_out = GDK_KEY_Page_Down;
    else {
        const char *p = rem.c_str();
        const char *next = g_utf8_next_char(p);
        if (next && *next == '\0') {
            gunichar uc = g_utf8_get_char(p);
            keyval_out = gdk_unicode_to_keyval(uc);
            if (uc >= 'A' && uc <= 'Z') state_bits |= GDK_SHIFT_MASK;
        } else {
            keyval_out = gdk_keyval_from_name(rem.c_str());
        }
    }

    state_out = static_cast<GdkModifierType>(state_bits);
    return keyval_out != 0 && keyval_out != GDK_KEY_VoidSymbol;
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
    if (audio_bar_cb_id_ != 0) {
        MainCallbackStore::instance().erase(audio_bar_cb_id_);
        audio_bar_cb_id_ = 0;
    }
    active_repl_entry_ = nullptr;
    active_repl_scroll_ = nullptr;
    if (repl_history_buf_) {
        g_clear_object(&repl_history_buf_);
    }
    if (window_ && !closing_) {
        closing_ = true;
        gtk_window_destroy(GTK_WINDOW(window_));
        window_ = nullptr;
    }
}

void Frame::build_ui(GtkApplication *app, const std::string &title, int width, int height, BufId initial_buf, PaneId initial_pane) {
    window_ = gtk_application_window_new(app);
    gtk_window_set_title(GTK_WINDOW(window_), title.empty() ? "verso" : title.c_str());
    gtk_window_set_default_size(GTK_WINDOW(window_), width > 0 ? width : 1360, height > 0 ? height : 860);
    gtk_window_set_decorated(GTK_WINDOW(window_), TRUE);
    gtk_widget_add_css_class(window_, "lr-window");
    gtk_widget_add_css_class(window_, "vr-hide-scrollbars");

    root_overlay_ = gtk_overlay_new();
    g_signal_connect(root_overlay_, "get-child-position", G_CALLBACK(get_overlay_child_position), this);
    gtk_window_set_child(GTK_WINDOW(window_), root_overlay_);

    main_vbox_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_overlay_set_child(GTK_OVERLAY(root_overlay_), main_vbox_);

    // Minimalist zero-button headerbar: Book Title + Chapter Name + integrated progress bar
    header_wrap_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(header_wrap_, "lr-header-wrap");

    topbar_ = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_add_css_class(topbar_, "lr-topbar");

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

    // Compact float audio player, centered above the bottom chrome
    audio_bar_ = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_add_css_class(audio_bar_, "lr-audio-bar");
    gtk_widget_set_halign(audio_bar_, GTK_ALIGN_CENTER);
    gtk_widget_set_valign(audio_bar_, GTK_ALIGN_END);
    gtk_widget_set_visible(audio_bar_, FALSE);

    GtkWidget *audio_btns = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 2);
    auto make_audio_btn = [&](const char *glyph, const char *act, const char *tip) -> GtkWidget * {
        GtkWidget *b = gtk_button_new_with_label(glyph);
        gtk_widget_add_css_class(b, "lr-audio-btn");
        gtk_widget_set_focusable(b, FALSE);
        gtk_widget_set_tooltip_text(b, tip);
        g_object_set_data(G_OBJECT(b), "lr-audio-act", const_cast<char *>(act));
        g_signal_connect(b, "clicked", G_CALLBACK(on_audio_btn_clicked), this);
        gtk_box_append(GTK_BOX(audio_btns), b);
        return b;
    };
    make_audio_btn("|◀", "prev-chapter", "Previous chapter");
    make_audio_btn("«", "skip-back", "Skip back 10s");
    audio_play_btn_ = make_audio_btn("▶", "play-pause", "Play / Pause");
    gtk_widget_add_css_class(audio_play_btn_, "lr-audio-play");
    make_audio_btn("»", "skip-fwd", "Skip forward 10s");
    make_audio_btn("■", "stop", "Stop");
    gtk_box_append(GTK_BOX(audio_bar_), audio_btns);

    audio_seek_area_ = gtk_drawing_area_new();
    gtk_widget_set_hexpand(audio_seek_area_, TRUE);
    gtk_widget_set_valign(audio_seek_area_, GTK_ALIGN_CENTER);
    gtk_widget_set_size_request(audio_seek_area_, 180, 26);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(audio_seek_area_), draw_audio_seekbar, this, nullptr);

    GtkGesture *seek_click = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(seek_click), GDK_BUTTON_PRIMARY);
    g_signal_connect(seek_click, "pressed", G_CALLBACK(on_audio_seek_pressed), this);
    gtk_widget_add_controller(audio_seek_area_, GTK_EVENT_CONTROLLER(seek_click));

    GtkGesture *seek_drag = gtk_gesture_drag_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(seek_drag), GDK_BUTTON_PRIMARY);
    g_signal_connect(seek_drag, "drag-begin", G_CALLBACK(on_audio_seek_drag_begin), this);
    g_signal_connect(seek_drag, "drag-update", G_CALLBACK(on_audio_seek_drag_update), this);
    g_signal_connect(seek_drag, "drag-end", G_CALLBACK(on_audio_seek_drag_end), this);
    gtk_widget_add_controller(audio_seek_area_, GTK_EVENT_CONTROLLER(seek_drag));
    gtk_box_append(GTK_BOX(audio_bar_), audio_seek_area_);

    GtkWidget *audio_right = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    audio_time_lbl_ = gtk_label_new("00:00 / 00:00");
    gtk_widget_add_css_class(audio_time_lbl_, "lr-audio-time");
    gtk_box_append(GTK_BOX(audio_right), audio_time_lbl_);

    audio_speaker_lbl_ = gtk_label_new("");
    gtk_widget_add_css_class(audio_speaker_lbl_, "lr-audio-speaker");
    gtk_widget_set_visible(audio_speaker_lbl_, FALSE);
    gtk_box_append(GTK_BOX(audio_right), audio_speaker_lbl_);

    audio_speed_btn_ = gtk_button_new_with_label("1.0x");
    gtk_widget_add_css_class(audio_speed_btn_, "lr-audio-speed");
    gtk_widget_set_focusable(audio_speed_btn_, FALSE);
    gtk_widget_set_tooltip_text(audio_speed_btn_, "Cycle playback speed");
    g_object_set_data(G_OBJECT(audio_speed_btn_), "lr-audio-act", const_cast<char *>("cycle-speed"));
    g_signal_connect(audio_speed_btn_, "clicked", G_CALLBACK(on_audio_btn_clicked), this);
    gtk_box_append(GTK_BOX(audio_right), audio_speed_btn_);
    gtk_box_append(GTK_BOX(audio_bar_), audio_right);
    gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), audio_bar_);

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
    gtk_widget_set_size_request(repl_box_, -1, repl_preferred_height_);
    gtk_widget_set_visible(repl_box_, FALSE);

    repl_scroll_ = gtk_scrolled_window_new();
    gtk_widget_set_hexpand(repl_scroll_, TRUE);
    gtk_widget_set_vexpand(repl_scroll_, TRUE);
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(repl_scroll_), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(repl_scroll_), FALSE);
    gtk_scrolled_window_set_min_content_height(GTK_SCROLLED_WINDOW(repl_scroll_), 120);
    gtk_scrolled_window_set_kinetic_scrolling(GTK_SCROLLED_WINDOW(repl_scroll_), TRUE);

    repl_history_buf_ = gtk_text_buffer_new(nullptr);
    GtkTextIter repl_init_end;
    gtk_text_buffer_get_end_iter(repl_history_buf_, &repl_init_end);
    repl_end_mark_ = gtk_text_buffer_create_mark(repl_history_buf_, "lr-repl-end", &repl_init_end, FALSE);

    repl_history_view_ = gtk_text_view_new_with_buffer(repl_history_buf_);
    gtk_text_view_set_editable(GTK_TEXT_VIEW(repl_history_view_), FALSE);
    gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(repl_history_view_), FALSE);
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(repl_history_view_), GTK_WRAP_WORD_CHAR);
    gtk_widget_add_css_class(repl_history_view_, "lr-repl-history");
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(repl_scroll_), repl_history_view_);
    gtk_box_append(GTK_BOX(repl_box_), repl_scroll_);

    GtkWidget *prompt_bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_widget_add_css_class(prompt_bar, "lr-repl-prompt-bar");
    GtkEventController *repl_prompt_scroll = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_VERTICAL);
    g_signal_connect(repl_prompt_scroll, "scroll", G_CALLBACK(on_repl_prompt_scroll), this);
    gtk_widget_add_controller(prompt_bar, repl_prompt_scroll);
    GtkWidget *prompt_lbl = gtk_label_new(">");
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
    gtk_widget_set_halign(corfu_popup_, GTK_ALIGN_FILL);
    gtk_widget_set_valign(corfu_popup_, GTK_ALIGN_FILL);
    corfu_scroll_ = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(corfu_scroll_), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_min_content_width(GTK_SCROLLED_WINDOW(corfu_scroll_), 240);
    gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(corfu_scroll_), 220);
    gtk_scrolled_window_set_propagate_natural_width(GTK_SCROLLED_WINDOW(corfu_scroll_), TRUE);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(corfu_scroll_), TRUE);
    gtk_widget_set_hexpand(corfu_scroll_, TRUE);
    gtk_widget_set_vexpand(corfu_scroll_, TRUE);
    corfu_list_ = gtk_list_box_new();
    gtk_list_box_set_selection_mode(GTK_LIST_BOX(corfu_list_), GTK_SELECTION_SINGLE);
    gtk_widget_add_css_class(corfu_list_, "lr-corfu-list");
    g_signal_connect(corfu_list_, "row-activated", G_CALLBACK(on_corfu_row_activated), this);
    GtkEventController *corfu_motion = gtk_event_controller_motion_new();
    g_signal_connect(corfu_motion, "motion", G_CALLBACK(on_corfu_motion), this);
    g_signal_connect(corfu_motion, "leave", G_CALLBACK(on_corfu_leave), this);
    gtk_widget_add_controller(corfu_list_, corfu_motion);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(corfu_scroll_), corfu_list_);
    gtk_box_append(GTK_BOX(corfu_popup_), corfu_scroll_);
    gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), corfu_popup_);

    corfu_doc_popup_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    gtk_widget_add_css_class(corfu_doc_popup_, "lr-corfu-doc-popup");
    gtk_widget_set_visible(corfu_doc_popup_, FALSE);
    gtk_widget_set_halign(corfu_doc_popup_, GTK_ALIGN_FILL);
    gtk_widget_set_valign(corfu_doc_popup_, GTK_ALIGN_FILL);
    gtk_widget_set_can_target(corfu_doc_popup_, TRUE);
    corfu_doc_title_ = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(corfu_doc_title_), 0.0f);
    gtk_label_set_ellipsize(GTK_LABEL(corfu_doc_title_), PANGO_ELLIPSIZE_END);
    gtk_label_set_max_width_chars(GTK_LABEL(corfu_doc_title_), 44);
    gtk_label_set_selectable(GTK_LABEL(corfu_doc_title_), FALSE);
    gtk_widget_add_css_class(corfu_doc_title_, "lr-corfu-doc-title");
    gtk_box_append(GTK_BOX(corfu_doc_popup_), corfu_doc_title_);

    corfu_doc_scroll_ = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(corfu_doc_scroll_), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(corfu_doc_scroll_), 240);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(corfu_doc_scroll_), TRUE);
    gtk_widget_set_vexpand(corfu_doc_scroll_, TRUE);
    gtk_widget_add_css_class(corfu_doc_scroll_, "lr-corfu-doc-scroll");

    corfu_doc_body_ = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(corfu_doc_body_), 0.0f);
    gtk_label_set_yalign(GTK_LABEL(corfu_doc_body_), 0.0f);
    gtk_label_set_wrap(GTK_LABEL(corfu_doc_body_), TRUE);
    gtk_label_set_wrap_mode(GTK_LABEL(corfu_doc_body_), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_max_width_chars(GTK_LABEL(corfu_doc_body_), 48);
    gtk_label_set_selectable(GTK_LABEL(corfu_doc_body_), FALSE);
    gtk_widget_set_can_focus(corfu_doc_body_, FALSE);
    gtk_widget_add_css_class(corfu_doc_body_, "lr-corfu-doc-body");
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(corfu_doc_scroll_), corfu_doc_body_);
    gtk_box_append(GTK_BOX(corfu_doc_popup_), corfu_doc_scroll_);
    gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), corfu_doc_popup_);

    // Unified Vertico/Consult Overlay + Anchored Popover + Toast Stack
    overlay_ = std::make_unique<OverlayPanel>();
    gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), overlay_->widget());

    popover_ = std::make_unique<AnchoredPopover>(GTK_OVERLAY(root_overlay_));

    toast_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    gtk_widget_set_halign(toast_box_, GTK_ALIGN_END);
    gtk_widget_set_valign(toast_box_, GTK_ALIGN_START);
    gtk_widget_set_margin_top(toast_box_, 64);
    gtk_widget_set_margin_end(toast_box_, 16);
    gtk_widget_set_can_target(toast_box_, FALSE);
    gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), toast_box_);

    g_signal_connect(window_, "close-request", G_CALLBACK(on_close_request), this);
    g_signal_connect(window_, "notify::is-active", G_CALLBACK(on_is_active_notify), this);
    g_signal_connect(window_, "notify::default-width", G_CALLBACK(on_window_size_notify), this);
    g_signal_connect(window_, "notify::default-height", G_CALLBACK(on_window_size_notify), this);

    GtkEventController *win_key = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(win_key, GTK_PHASE_CAPTURE);
    g_signal_connect(win_key, "key-pressed", G_CALLBACK(on_key_pressed), this);
    gtk_widget_add_controller(window_, win_key);

    GtkGesture *rclick = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(rclick), 3);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(rclick), GTK_PHASE_CAPTURE);
    g_signal_connect(rclick, "pressed", G_CALLBACK(on_right_click_pressed), this);
    gtk_widget_add_controller(root_overlay_, GTK_EVENT_CONTROLLER(rclick));

    GtkEventController *root_motion = gtk_event_controller_motion_new();
    g_signal_connect(root_motion, "motion", G_CALLBACK(on_root_motion), this);
    gtk_widget_add_controller(root_overlay_, root_motion);

    auto ibuf = App::instance().get_buffer(initial_buf);
    bool is_reader = (ibuf && ibuf->type == BufType::Document);
    set_topbar_visible(is_reader);
    set_modeline_visible(is_reader);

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
        GtkRequisition min_r{}, nat_r{};
        gtk_widget_get_preferred_size(self->corfu_popup_, &min_r, &nat_r);
        int w = std::clamp(nat_r.width > 0 ? nat_r.width + 16 : 280, 260, std::max(260, std::min(620, ow - 40)));
        int h = std::clamp(nat_r.height > 0 ? nat_r.height : 120, 32, 220);
        int x = 36;
        int y = std::max(16, oh - self->repl_height() - h - 4);
        if (GtkWidget *ew = self->active_repl_entry_widget()) {
            graphene_rect_t eb{};
            if (gtk_widget_compute_bounds(ew, GTK_WIDGET(overlay), &eb)) {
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
    if (widget == self->corfu_doc_popup_ && self->corfu_visible_ && gtk_widget_get_visible(self->corfu_doc_popup_)) {
        int ow = gtk_widget_get_width(GTK_WIDGET(overlay));
        int oh = gtk_widget_get_height(GTK_WIDGET(overlay));
        GtkRequisition min_cr{}, nat_cr{};
        gtk_widget_get_preferred_size(self->corfu_popup_, &min_cr, &nat_cr);
        int cw = std::clamp(nat_cr.width > 0 ? nat_cr.width + 16 : 280, 260, std::max(260, std::min(620, ow - 40)));
        int ch = std::clamp(nat_cr.height > 0 ? nat_cr.height : 120, 32, 220);
        int cx = 36;
        int cy = std::max(16, oh - self->repl_height() - ch - 4);
        if (GtkWidget *ew = self->active_repl_entry_widget()) {
            graphene_rect_t eb{};
            if (gtk_widget_compute_bounds(ew, GTK_WIDGET(overlay), &eb)) {
                cx = std::clamp(static_cast<int>(eb.origin.x), 12, std::max(12, ow - cw - 12));
                cy = std::max(16, static_cast<int>(eb.origin.y) - ch - 6);
            }
        }
        GtkRequisition min_dr{}, nat_dr{};
        gtk_widget_get_preferred_size(self->corfu_doc_popup_, &min_dr, &nat_dr);
        int dw = std::clamp(nat_dr.width > 0 ? nat_dr.width + 16 : 340, 260, std::max(260, std::min(720, ow - 40)));
        int dh = std::clamp(nat_dr.height > 0 ? nat_dr.height : 72, 40, std::min(280, std::max(120, oh - 48)));
        int dx = (cx + cw + 6 + dw <= ow - 12) ? (cx + cw + 6) : std::max(12, cx - dw - 6);
        int dy = std::clamp(cy, 16, std::max(16, oh - dh - 16));
        alloc->x = dx;
        alloc->y = dy;
        alloc->width = dw;
        alloc->height = dh;
        return TRUE;
    }
    if (widget == self->audio_bar_ && self->audio_bar_visible_) {
        int ow = gtk_widget_get_width(GTK_WIDGET(overlay));
        int oh = gtk_widget_get_height(GTK_WIDGET(overlay));
        GtkRequisition min_req{}, req{};
        gtk_widget_get_preferred_size(self->audio_bar_, &min_req, &req);
        int max_w = std::max(420, std::min(720, ow - 24));
        int w = std::clamp(req.width > 0 ? req.width : 620, std::min(420, max_w), max_w);
        int h = std::clamp(req.height > 0 ? req.height : 52, 40, 72);
        int bottom = self->repl_height();
        if (self->modeline_box_ && gtk_widget_get_visible(self->modeline_box_)) {
            bottom += gtk_widget_get_height(self->modeline_box_);
        }
        alloc->x = std::max(12, (ow - w) / 2);
        alloc->y = std::max(12, oh - h - bottom - 30);
        alloc->width = w;
        alloc->height = h;
        return TRUE;
    }
    return FALSE;
}

void Frame::set_focused_pane(PaneId pid) {
    if (PaneNode *pn = panes_.find_pane(pid)) {
        focused_pane_ = pid;
        panes_.update_focus_styles(pid);
        if (pn->view_type == BufType::Repl && pn->view_widget) {
            GtkWidget *re = static_cast<GtkWidget *>(g_object_get_data(G_OBJECT(pn->view_widget), "lr-repl-entry"));
            GtkWidget *rs = static_cast<GtkWidget *>(g_object_get_data(G_OBJECT(pn->view_widget), "lr-repl-scroll"));
            if (re) active_repl_entry_ = re;
            if (rs) active_repl_scroll_ = rs;
            App::instance().set_capture_mode(false);
            if (re) gtk_widget_grab_focus(re);
        } else if (!repl_open_ && (!overlay_ || !overlay_->is_open())) {
            active_repl_entry_ = nullptr;
            active_repl_scroll_ = nullptr;
            App::instance().set_capture_mode(true);
            if (pn->view_widget) gtk_widget_grab_focus(pn->view_widget);
        }
    }
}

void Frame::set_title(const std::string &title) {
    if (window_) {
        gtk_window_set_title(GTK_WINDOW(window_), title.empty() ? "verso" : title.c_str());
    }
    if (topbar_title_) {
        gtk_label_set_text(GTK_LABEL(topbar_title_), title.c_str());
    }
}

void Frame::set_headerline(const std::string &book_title, const std::string &chapter_name) {
    if (window_) {
        gtk_window_set_title(GTK_WINDOW(window_), book_title.empty() ? "verso" : book_title.c_str());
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
    if (mode == "none") {
        if (sidebar_mode_ != "none") {
            while (GtkWidget *child = gtk_widget_get_first_child(sidebar_list_)) {
                gtk_list_box_remove(GTK_LIST_BOX(sidebar_list_), child);
            }
        }
        sidebar_mode_ = "none";
        sidebar_items_.clear();
        sidebar_active_idx_ = -1;
        gtk_widget_set_visible(sidebar_box_, FALSE);
        return;
    }

    bool same_items = (mode == sidebar_mode_ && items.size() == sidebar_items_.size());
    if (same_items) {
        for (size_t i = 0; i < items.size(); ++i) {
            if (items[i].title != sidebar_items_[i].title ||
                items[i].page != sidebar_items_[i].page ||
                items[i].depth != sidebar_items_[i].depth ||
                items[i].meta != sidebar_items_[i].meta) {
                same_items = false;
                break;
            }
        }
    }

    if (same_items) {
        if (active_idx != sidebar_active_idx_) {
            if (active_idx >= 0 && active_idx < static_cast<int>(items.size())) {
                if (GtkListBoxRow *row = gtk_list_box_get_row_at_index(GTK_LIST_BOX(sidebar_list_), active_idx)) {
                    gtk_list_box_select_row(GTK_LIST_BOX(sidebar_list_), row);
                }
            } else {
                gtk_list_box_unselect_all(GTK_LIST_BOX(sidebar_list_));
            }
            sidebar_active_idx_ = active_idx;
        }
        gtk_widget_set_visible(sidebar_box_, TRUE);
        return;
    }

    sidebar_mode_ = mode;
    sidebar_items_ = items;
    sidebar_active_idx_ = active_idx;

    while (GtkWidget *child = gtk_widget_get_first_child(sidebar_list_)) {
        gtk_list_box_remove(GTK_LIST_BOX(sidebar_list_), child);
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
        }
    }
    gtk_widget_set_visible(sidebar_box_, TRUE);
}

void Frame::toggle_repl(bool show) {
    repl_open_ = show;
    gtk_widget_set_visible(repl_box_, show ? TRUE : FALSE);
    if (show) {
        active_repl_entry_ = repl_entry_;
        active_repl_scroll_ = repl_scroll_;
        App::instance().set_capture_mode(false);
        scroll_repl_to_bottom();
        gtk_widget_grab_focus(repl_entry_);
    } else {
        if (active_repl_entry_ == repl_entry_) active_repl_entry_ = nullptr;
        if (active_repl_scroll_ == repl_scroll_) active_repl_scroll_ = nullptr;
        hide_corfu();
        App::instance().set_capture_mode(true);
        if (focused_pane_) {
            App::instance().focus_pane_by_id(focused_pane_);
        }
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

void Frame::set_repl_height(int px) {
    repl_preferred_height_ = std::clamp(px, 140, 720);
    if (repl_box_) {
        gtk_widget_set_size_request(repl_box_, -1, repl_preferred_height_);
    }
}

GtkWidget *Frame::active_repl_entry_widget() const {
    if (active_repl_entry_ && GTK_IS_ENTRY(active_repl_entry_) && gtk_widget_get_visible(active_repl_entry_)) {
        return active_repl_entry_;
    }
    return repl_entry_;
}

GtkWidget *Frame::active_repl_scroll_widget() const {
    if (active_repl_scroll_ && GTK_IS_SCROLLED_WINDOW(active_repl_scroll_) && gtk_widget_get_visible(active_repl_scroll_)) {
        return active_repl_scroll_;
    }
    return repl_scroll_;
}

GtkWidget *Frame::create_repl_pane_widget(PaneId pid, BufId /*bid*/) {
    GtkWidget *pane_box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(pane_box, "lr-repl-pane");
    gtk_widget_set_hexpand(pane_box, TRUE);
    gtk_widget_set_vexpand(pane_box, TRUE);

    GtkWidget *sw = gtk_scrolled_window_new();
    gtk_widget_set_hexpand(sw, TRUE);
    gtk_widget_set_vexpand(sw, TRUE);
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(sw), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_kinetic_scrolling(GTK_SCROLLED_WINDOW(sw), TRUE);

    GtkWidget *tv = gtk_text_view_new_with_buffer(repl_history_buf_);
    gtk_text_view_set_editable(GTK_TEXT_VIEW(tv), FALSE);
    gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(tv), FALSE);
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(tv), GTK_WRAP_WORD_CHAR);
    gtk_widget_add_css_class(tv, "lr-repl-history");
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(sw), tv);
    gtk_box_append(GTK_BOX(pane_box), sw);

    GtkWidget *prompt_bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_widget_add_css_class(prompt_bar, "lr-repl-prompt-bar");
    GtkWidget *prompt_lbl = gtk_label_new(">");
    gtk_widget_add_css_class(prompt_lbl, "lr-repl-prompt-label");
    GtkWidget *entry = gtk_entry_new();
    gtk_widget_set_hexpand(entry, TRUE);
    gtk_widget_add_css_class(entry, "lr-repl-entry");
    gtk_box_append(GTK_BOX(prompt_bar), prompt_lbl);
    gtk_box_append(GTK_BOX(prompt_bar), entry);
    gtk_box_append(GTK_BOX(pane_box), prompt_bar);

    g_object_set_data(G_OBJECT(pane_box), "lr-repl-entry", entry);
    g_object_set_data(G_OBJECT(pane_box), "lr-repl-scroll", sw);
    g_object_set_data(G_OBJECT(pane_box), "lr-repl-view", tv);
    g_object_set_data(G_OBJECT(entry), "lr-repl-pane-id", reinterpret_cast<gpointer>(static_cast<uintptr_t>(pid)));

    g_signal_connect(entry, "changed", G_CALLBACK(on_repl_changed), this);
    g_signal_connect(entry, "activate", G_CALLBACK(on_repl_activate), this);

    GtkEventController *rkey = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(rkey, GTK_PHASE_CAPTURE);
    g_signal_connect(rkey, "key-pressed", G_CALLBACK(on_repl_key), this);
    gtk_widget_add_controller(entry, rkey);

    auto *focus_ctrl = gtk_event_controller_focus_new();
    g_object_set_data(G_OBJECT(focus_ctrl), "lr-frame", this);
    g_object_set_data(G_OBJECT(focus_ctrl), "lr-sw", sw);
    g_signal_connect(focus_ctrl, "enter", G_CALLBACK(+[](GtkEventControllerFocus *fc, gpointer ed_ptr) {
        auto *self = static_cast<Frame *>(g_object_get_data(G_OBJECT(fc), "lr-frame"));
        auto *scroll_w = static_cast<GtkWidget *>(g_object_get_data(G_OBJECT(fc), "lr-sw"));
        GtkWidget *ed = GTK_WIDGET(ed_ptr);
        if (!self || self->closing_) return;
        self->active_repl_entry_ = ed;
        self->active_repl_scroll_ = scroll_w;
        PaneId pane_id = static_cast<PaneId>(reinterpret_cast<uintptr_t>(g_object_get_data(G_OBJECT(ed), "lr-repl-pane-id")));
        if (pane_id != 0 && self->focused_pane_ != pane_id) {
            self->focused_pane_ = pane_id;
            self->panes_.update_focus_styles(pane_id);
        }
        App::instance().set_capture_mode(false);
    }), entry);
    gtk_widget_add_controller(entry, GTK_EVENT_CONTROLLER(focus_ctrl));

    g_signal_connect(entry, "destroy", G_CALLBACK(+[](GtkWidget *w, gpointer ud) {
        auto *self = static_cast<Frame *>(ud);
        if (self && self->active_repl_entry_ == w) self->active_repl_entry_ = nullptr;
    }), this);
    g_signal_connect(sw, "destroy", G_CALLBACK(+[](GtkWidget *w, gpointer ud) {
        auto *self = static_cast<Frame *>(ud);
        if (self && self->active_repl_scroll_ == w) self->active_repl_scroll_ = nullptr;
    }), this);

    GtkGesture *tv_click = gtk_gesture_click_new();
    g_object_set_data(G_OBJECT(tv_click), "lr-entry", entry);
    g_signal_connect(tv_click, "pressed", G_CALLBACK(+[](GtkGestureClick *g, int, double, double, gpointer pane_ptr) {
        PaneId pane_id = static_cast<PaneId>(reinterpret_cast<uintptr_t>(pane_ptr));
        App::instance().focus_pane_by_id(pane_id);
        if (GtkWidget *ed = static_cast<GtkWidget *>(g_object_get_data(G_OBJECT(g), "lr-entry"))) {
            gtk_widget_grab_focus(ed);
        }
    }), reinterpret_cast<gpointer>(static_cast<uintptr_t>(pid)));
    gtk_widget_add_controller(tv, GTK_EVENT_CONTROLLER(tv_click));

    active_repl_entry_ = entry;
    active_repl_scroll_ = sw;
    scroll_repl_to_bottom();
    return pane_box;
}

namespace {

std::string format_audio_ms(int64_t ms) {
    int64_t total_sec = std::max<int64_t>(0, ms) / 1000;
    int64_t hrs = total_sec / 3600;
    int64_t mins = (total_sec % 3600) / 60;
    int64_t secs = total_sec % 60;
    char buf[32];
    if (hrs > 0) {
        std::snprintf(buf, sizeof(buf), "%lld:%02lld:%02lld",
                      static_cast<long long>(hrs), static_cast<long long>(mins), static_cast<long long>(secs));
    } else {
        std::snprintf(buf, sizeof(buf), "%02lld:%02lld",
                      static_cast<long long>(mins), static_cast<long long>(secs));
    }
    return std::string(buf);
}

std::string format_speed_label(double sp) {
    char buf[24];
    std::snprintf(buf, sizeof(buf), "%.2fx", sp);
    std::string out(buf);
    if (out.size() >= 4 && out.substr(out.size() - 2) == "0x" && out[out.size() - 3] != '.') {
        out.erase(out.size() - 2, 1);
    }
    return out;
}

} // namespace

void Frame::set_audio_bar(const AudioBarState &state) {
    int64_t kept_pos = audio_bar_state_.pos_ms;
    audio_bar_state_ = state;
    if (audio_scrubbing_) {
        audio_bar_state_.pos_ms = kept_pos;
    }
    audio_bar_visible_ = state.visible;
    if (audio_bar_) {
        gtk_widget_set_visible(audio_bar_, state.visible ? TRUE : FALSE);
        if (!state.title.empty()) {
            gtk_widget_set_tooltip_text(audio_bar_, state.title.c_str());
        } else {
            gtk_widget_set_tooltip_text(audio_bar_, nullptr);
        }
    }
    if (audio_play_btn_) {
        gtk_button_set_label(GTK_BUTTON(audio_play_btn_), state.playing ? "⏸" : "▶");
    }
    if (audio_time_lbl_) {
        std::string txt = format_audio_ms(audio_bar_state_.pos_ms) + " / " + format_audio_ms(state.duration_ms);
        gtk_label_set_text(GTK_LABEL(audio_time_lbl_), txt.c_str());
    }
    if (audio_speaker_lbl_) {
        if (state.speaker.empty()) {
            gtk_widget_set_visible(audio_speaker_lbl_, FALSE);
            gtk_label_set_text(GTK_LABEL(audio_speaker_lbl_), "");
        } else {
            RgbaColor parsed{};
            std::string col = parse_hex_color(state.speaker_color, parsed) ? state.speaker_color : "#5fafff";
            gchar *esc_col = g_markup_escape_text(col.c_str(), -1);
            gchar *esc_spk = g_markup_escape_text(state.speaker.c_str(), -1);
            gchar *markup = g_strdup_printf("<span foreground=\"%s\">%s</span>", esc_col, esc_spk);
            gtk_label_set_markup(GTK_LABEL(audio_speaker_lbl_), markup);
            g_free(markup);
            g_free(esc_spk);
            g_free(esc_col);
            gtk_widget_set_visible(audio_speaker_lbl_, TRUE);
        }
    }
    if (audio_speed_btn_) {
        std::string sp = format_speed_label(state.speed);
        gtk_button_set_label(GTK_BUTTON(audio_speed_btn_), sp.c_str());
    }
    if (audio_seek_area_) {
        gtk_widget_queue_draw(audio_seek_area_);
    }
}

void Frame::set_audio_bar_action_cb(uint64_t cb_id) {
    if (audio_bar_cb_id_ != 0 && audio_bar_cb_id_ != cb_id) {
        MainCallbackStore::instance().erase(audio_bar_cb_id_);
    }
    audio_bar_cb_id_ = cb_id;
}

int Frame::audio_bar_height() const {
    if (!audio_bar_visible_ || !audio_bar_ || !gtk_widget_get_visible(audio_bar_)) {
        return 0;
    }
    return gtk_widget_get_height(audio_bar_);
}

void Frame::invoke_audio_bar_action(const char *action, Janet value) {
    if (!action || audio_bar_cb_id_ == 0) return;
    JanetRoot cb = MainCallbackStore::instance().get(audio_bar_cb_id_);
    if (JanetFunction *fn = cb.as_function()) {
        Janet args[2] = {janet_ckeywordv(action), value};
        JanetVm::instance().pcall(fn, 2, args);
    }
}

void Frame::seek_audio_from_x(double x, bool emit_action) {
    if (!audio_seek_area_) return;
    int w = gtk_widget_get_width(audio_seek_area_);
    if (w <= 0) return;
    double frac = std::clamp(x / static_cast<double>(w), 0.0, 1.0);
    int64_t dur = std::max<int64_t>(0, audio_bar_state_.duration_ms);
    int64_t ms = static_cast<int64_t>(std::llround(frac * static_cast<double>(dur)));
    audio_bar_state_.pos_ms = ms;
    if (audio_time_lbl_) {
        std::string txt = format_audio_ms(ms) + " / " + format_audio_ms(dur);
        gtk_label_set_text(GTK_LABEL(audio_time_lbl_), txt.c_str());
    }
    gtk_widget_queue_draw(audio_seek_area_);
    if (emit_action) {
        invoke_audio_bar_action("seek-ms", janet_wrap_number(static_cast<double>(ms)));
    }
}

void Frame::draw_audio_seekbar(GtkDrawingArea * /*area*/, cairo_t *cr, int width, int height, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    double track_h = 4.0;
    double track_y = (static_cast<double>(height) - track_h) * 0.5;
    cairo_set_source_rgba(cr, 0.2275, 0.2275, 0.2275, 1.0); // #3a3a3a
    cairo_rectangle(cr, 0.0, track_y, static_cast<double>(width), track_h);
    cairo_fill(cr);

    double frac = 0.0;
    if (self->audio_bar_state_.duration_ms > 0) {
        frac = std::clamp(
            static_cast<double>(self->audio_bar_state_.pos_ms) /
                static_cast<double>(self->audio_bar_state_.duration_ms),
            0.0, 1.0);
    }
    double fill_w = frac * static_cast<double>(width);
    if (fill_w > 0.0) {
        cairo_set_source_rgba(cr, 0.3725, 0.6863, 1.0, 1.0); // #5fafff
        cairo_rectangle(cr, 0.0, track_y, fill_w, track_h);
        cairo_fill(cr);
    }
    double head_x = std::clamp(fill_w - 1.0, 0.0, std::max(0.0, static_cast<double>(width) - 2.0));
    double head_y = (static_cast<double>(height) - 12.0) * 0.5;
    cairo_set_source_rgba(cr, 1.0, 1.0, 1.0, 1.0);
    cairo_rectangle(cr, head_x, head_y, 2.0, 12.0);
    cairo_fill(cr);
}

void Frame::on_audio_seek_pressed(GtkGestureClick * /*gesture*/, int /*n_press*/, double x, double /*y*/, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    self->seek_audio_from_x(x, true);
}

void Frame::on_audio_seek_drag_begin(GtkGestureDrag * /*gesture*/, double start_x, double /*start_y*/, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    self->audio_scrubbing_ = true;
    self->audio_drag_start_x_ = start_x;
}

void Frame::on_audio_seek_drag_update(GtkGestureDrag * /*gesture*/, double offset_x, double /*offset_y*/, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!self->audio_scrubbing_) return;
    self->seek_audio_from_x(self->audio_drag_start_x_ + offset_x, false);
}

void Frame::on_audio_seek_drag_end(GtkGestureDrag * /*gesture*/, double offset_x, double /*offset_y*/, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!self->audio_scrubbing_) return;
    self->audio_scrubbing_ = false;
    self->seek_audio_from_x(self->audio_drag_start_x_ + offset_x, true);
}

void Frame::on_audio_btn_clicked(GtkButton *btn, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    const char *act = static_cast<const char *>(g_object_get_data(G_OBJECT(btn), "lr-audio-act"));
    self->invoke_audio_bar_action(act, janet_wrap_nil());
}

void Frame::scroll_repl_to_bottom() {
    if (!repl_history_buf_) return;
    GtkTextIter end;
    gtk_text_buffer_get_end_iter(repl_history_buf_, &end);
    if (!repl_end_mark_) {
        repl_end_mark_ = gtk_text_buffer_create_mark(repl_history_buf_, "lr-repl-end", &end, FALSE);
    } else {
        gtk_text_buffer_move_mark(repl_history_buf_, repl_end_mark_, &end);
    }
    auto scroll_one = [&](GtkWidget *sw, GtkWidget *tv) {
        if (tv && GTK_IS_TEXT_VIEW(tv)) {
            gtk_text_view_scroll_to_mark(GTK_TEXT_VIEW(tv), repl_end_mark_, 0.0, TRUE, 0.0, 1.0);
        }
        if (sw && GTK_IS_SCROLLED_WINDOW(sw)) {
            if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(sw))) {
                double lower = gtk_adjustment_get_lower(vadj);
                double upper = gtk_adjustment_get_upper(vadj);
                double page = gtk_adjustment_get_page_size(vadj);
                if (upper > page && page > 1.0) {
                    gtk_adjustment_set_value(vadj, std::max(lower, upper - page));
                }
            }
        }
    };
    scroll_one(repl_scroll_, repl_history_view_);
    if (active_repl_scroll_ && active_repl_scroll_ != repl_scroll_) {
        GtkWidget *tv = GTK_IS_SCROLLED_WINDOW(active_repl_scroll_)
            ? gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(active_repl_scroll_))
            : nullptr;
        scroll_one(active_repl_scroll_, tv);
    }
}

void Frame::scroll_repl_by(double dy) {
    GtkWidget *sw = active_repl_scroll_widget();
    if (!sw) return;
    GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(sw));
    if (!vadj) return;
    double lower = gtk_adjustment_get_lower(vadj);
    double upper = gtk_adjustment_get_upper(vadj);
    double page = gtk_adjustment_get_page_size(vadj);
    double max_val = std::max(lower, upper - page);
    double cur = gtk_adjustment_get_value(vadj);
    gtk_adjustment_set_value(vadj, std::clamp(cur + dy, lower, max_val));
}

void Frame::insert_repl_buffer_impl(const char *data, size_t len, bool is_markup) {
    if (!window_ || !repl_history_buf_ || !data || len == 0) return;
    auto is_pinned = [](GtkWidget *sw) {
        if (!sw || !GTK_IS_SCROLLED_WINDOW(sw)) return false;
        GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(sw));
        if (!vadj) return true;
        double lower = gtk_adjustment_get_lower(vadj);
        double upper = gtk_adjustment_get_upper(vadj);
        double page = gtk_adjustment_get_page_size(vadj);
        double max_val = std::max(lower, upper - page);
        return (upper <= page + 4.0) || (gtk_adjustment_get_value(vadj) >= max_val - 24.0);
    };
    bool pin_drawer = is_pinned(repl_scroll_);
    bool pin_split = active_repl_scroll_ && active_repl_scroll_ != repl_scroll_ && is_pinned(active_repl_scroll_);

    GtkTextIter end;
    gtk_text_buffer_get_end_iter(repl_history_buf_, &end);
    if (is_markup) {
        std::string mk(data, len);
        gtk_text_buffer_insert_markup(repl_history_buf_, &end, mk.c_str(), static_cast<gint>(mk.size()));
    } else {
        gtk_text_buffer_insert(repl_history_buf_, &end, data, static_cast<gint>(len));
    }

    if (pin_drawer || pin_split) {
        scroll_repl_to_bottom();
    }
}

void Frame::append_repl_line(const std::string &line) {
    std::string text = line + "\n";
    insert_repl_buffer_impl(text.data(), text.size(), false);
}

void Frame::append_repl_markup(const std::string &markup) {
    insert_repl_buffer_impl(markup.data(), markup.size(), true);
}

void Frame::append_repl_raw(const std::string &text) {
    insert_repl_buffer_impl(text.data(), text.size(), false);
}

void Frame::clear_repl_display() {
    if (!repl_history_buf_) return;
    gtk_text_buffer_set_text(repl_history_buf_, "", 0);
    GtkTextIter end;
    gtk_text_buffer_get_end_iter(repl_history_buf_, &end);
    if (repl_end_mark_) {
        gtk_text_buffer_move_mark(repl_history_buf_, repl_end_mark_, &end);
    } else {
        repl_end_mark_ = gtk_text_buffer_create_mark(repl_history_buf_, "lr-repl-end", &end, FALSE);
    }
}

void Frame::set_repl_cmd_history(const std::vector<std::string> &hist) {
    repl_cmd_history_ = hist;
    repl_history_cursor_ = static_cast<int>(repl_cmd_history_.size());
    repl_draft_.clear();
}

void Frame::scroll_corfu_doc(double dy) {
    if (!corfu_doc_scroll_) return;
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(corfu_doc_scroll_))) {
        double lower = gtk_adjustment_get_lower(vadj);
        double upper = gtk_adjustment_get_upper(vadj);
        double page = gtk_adjustment_get_page_size(vadj);
        double max_val = std::max(lower, upper - page);
        double next = std::clamp(gtk_adjustment_get_value(vadj) + dy, lower, max_val);
        gtk_adjustment_set_value(vadj, next);
    }
}

double Frame::corfu_doc_scroll_value() const {
    if (!corfu_doc_scroll_) return 0.0;
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(corfu_doc_scroll_))) {
        return gtk_adjustment_get_value(vadj);
    }
    return 0.0;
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

void toast_box_weak_notify(gpointer data, GObject *) {
    if (auto *tc = static_cast<ToastCleanup *>(data)) tc->box = nullptr;
}

void toast_weak_notify(gpointer data, GObject *) {
    if (auto *tc = static_cast<ToastCleanup *>(data)) tc->toast = nullptr;
}

gboolean dismiss_toast_cb(gpointer user_data) {
    auto *tc = static_cast<ToastCleanup *>(user_data);
    if (tc->box && tc->toast) {
        g_object_weak_unref(G_OBJECT(tc->box), toast_box_weak_notify, tc);
        g_object_weak_unref(G_OBJECT(tc->toast), toast_weak_notify, tc);
        if (gtk_widget_get_parent(tc->toast) == tc->box) {
            gtk_box_remove(GTK_BOX(tc->box), tc->toast);
        }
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
    auto *cleanup = new ToastCleanup{toast_box_, toast};
    // Frames can be destroyed before the timeout fires; weak refs keep us from
    // dereferencing stale GtkWidget pointers in the callback.
    g_object_weak_ref(G_OBJECT(toast_box_), toast_box_weak_notify, cleanup);
    g_object_weak_ref(G_OBJECT(toast), toast_weak_notify, cleanup);
    g_timeout_add(static_cast<guint>(ms), dismiss_toast_cb, cleanup);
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
    GtkWidget *ew = active_repl_entry_widget();
    const char *txt = ew ? gtk_editable_get_text(GTK_EDITABLE(ew)) : "";
    std::string s = txt ? txt : "";
    int pos = ew ? gtk_editable_get_position(GTK_EDITABLE(ew)) : static_cast<int>(s.size());
    pos = std::clamp(pos, 0, static_cast<int>(s.size()));
    int start = pos;
    while (start > 0 && is_sym_char(s[static_cast<size_t>(start - 1)])) {
        --start;
    }
    if (out_start_pos) *out_start_pos = start;
    return s.substr(static_cast<size_t>(start), static_cast<size_t>(pos - start));
}

void Frame::hide_corfu() {
    corfu_hovered_ = -1;
    if (corfu_doc_popup_) gtk_widget_set_visible(corfu_doc_popup_, FALSE);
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
        GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
        GtkWidget *sym = gtk_label_new(it.sym.c_str());
        gtk_label_set_xalign(GTK_LABEL(sym), 0.0f);
        gtk_label_set_width_chars(GTK_LABEL(sym), 26);
        gtk_label_set_ellipsize(GTK_LABEL(sym), PANGO_ELLIPSIZE_END);
        gtk_widget_set_hexpand(sym, TRUE);
        gtk_widget_add_css_class(sym, "lr-corfu-sym");
        gtk_box_append(GTK_BOX(row), sym);
        gtk_list_box_append(GTK_LIST_BOX(corfu_list_), row);
    }

    corfu_hovered_ = -1;
    if (corfu_doc_popup_) gtk_widget_set_visible(corfu_doc_popup_, FALSE);
    corfu_selected_ = 0;
    if (GtkListBoxRow *r = gtk_list_box_get_row_at_index(GTK_LIST_BOX(corfu_list_), 0)) {
        gtk_list_box_select_row(GTK_LIST_BOX(corfu_list_), r);
    }
    corfu_visible_ = true;
    gtk_widget_set_visible(corfu_popup_, TRUE);
    update_corfu_doc_popup(0);
    if (corfu_scroll_) {
        if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(corfu_scroll_))) {
            gtk_adjustment_set_value(vadj, 0.0);
        }
    }
    gtk_widget_queue_allocate(root_overlay_);
}

void Frame::move_corfu_selection(int delta) {
    if (!corfu_visible_ || corfu_items_.empty()) return;
    int n = static_cast<int>(corfu_items_.size());
    corfu_selected_ = (corfu_selected_ + delta + n) % n;
    update_corfu_doc_popup(corfu_selected_);
    if (GtkListBoxRow *r = gtk_list_box_get_row_at_index(GTK_LIST_BOX(corfu_list_), corfu_selected_)) {
        gtk_list_box_select_row(GTK_LIST_BOX(corfu_list_), r);
        if (corfu_scroll_) {
            if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(corfu_scroll_))) {
                double val = gtk_adjustment_get_value(vadj);
                double page = gtk_adjustment_get_page_size(vadj);
                double upper = gtk_adjustment_get_upper(vadj);
                graphene_rect_t b{};
                if (page > 1.0 && gtk_widget_compute_bounds(GTK_WIDGET(r), corfu_list_, &b) && b.size.height > 0.0f) {
                    if (b.origin.y < val) {
                        gtk_adjustment_set_value(vadj, std::max(0.0, static_cast<double>(b.origin.y)));
                    } else if (b.origin.y + b.size.height > val + page) {
                        gtk_adjustment_set_value(vadj, std::min(std::max(0.0, upper - page),
                                                                static_cast<double>(b.origin.y + b.size.height) - page));
                    }
                } else if (upper > page && n > 0) {
                    double row_h = upper / static_cast<double>(n);
                    double ry = static_cast<double>(corfu_selected_) * row_h;
                    if (ry < val) {
                        gtk_adjustment_set_value(vadj, std::max(0.0, ry));
                    } else if (ry + row_h > val + page) {
                        gtk_adjustment_set_value(vadj, std::min(std::max(0.0, upper - page), ry + row_h - page));
                    }
                }
            }
        }
    }
}

void Frame::accept_corfu_selection() {
    if (!corfu_visible_ || corfu_selected_ < 0 || corfu_selected_ >= static_cast<int>(corfu_items_.size())) return;
    GtkWidget *ew = active_repl_entry_widget();
    if (!ew) return;
    const std::string sym = corfu_items_[static_cast<size_t>(corfu_selected_)].sym;
    int start = 0;
    current_repl_token(&start);
    const char *txt = gtk_editable_get_text(GTK_EDITABLE(ew));
    std::string s = txt ? txt : "";
    int pos = std::clamp(gtk_editable_get_position(GTK_EDITABLE(ew)), start, static_cast<int>(s.size()));

    std::string next = s.substr(0, static_cast<size_t>(start)) + sym + s.substr(static_cast<size_t>(pos));
    updating_repl_entry_ = true;
    gtk_editable_set_text(GTK_EDITABLE(ew), next.c_str());
    gtk_editable_set_position(GTK_EDITABLE(ew), start + static_cast<int>(sym.size()));
    updating_repl_entry_ = false;
    hide_corfu();
}

void Frame::on_corfu_row_activated(GtkListBox * /*box*/, GtkListBoxRow *row, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!row) return;
    self->corfu_selected_ = gtk_list_box_row_get_index(row);
    self->accept_corfu_selection();
}

bool Frame::update_corfu_doc_popup(int idx) {
    if (!corfu_visible_ || !corfu_doc_popup_) return false;
    corfu_hovered_ = idx;
    if (idx < 0 || idx >= static_cast<int>(corfu_items_.size())) {
        gtk_widget_set_visible(corfu_doc_popup_, FALSE);
        return false;
    }
    const auto &it = corfu_items_[static_cast<size_t>(idx)];
    if (it.doc.empty() && it.kind.empty()) {
        gtk_widget_set_visible(corfu_doc_popup_, FALSE);
        return false;
    }
    std::string title = it.sym;
    if (!it.kind.empty()) title += "  [" + it.kind + "]";
    gtk_label_set_text(GTK_LABEL(corfu_doc_title_), title.c_str());
    if (!it.doc.empty()) {
        gtk_label_set_text(GTK_LABEL(corfu_doc_body_), it.doc.c_str());
        if (corfu_doc_scroll_) gtk_widget_set_visible(corfu_doc_scroll_, TRUE);
        gtk_widget_set_visible(corfu_doc_body_, TRUE);
    } else {
        gtk_label_set_text(GTK_LABEL(corfu_doc_body_), "");
        if (corfu_doc_scroll_) gtk_widget_set_visible(corfu_doc_scroll_, FALSE);
        gtk_widget_set_visible(corfu_doc_body_, FALSE);
    }
    if (corfu_doc_scroll_) {
        if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(corfu_doc_scroll_))) {
            gtk_adjustment_set_value(vadj, 0.0);
        }
    }
    gtk_widget_set_visible(corfu_doc_popup_, TRUE);
    gtk_widget_queue_allocate(root_overlay_);
    return true;
}

void Frame::on_corfu_motion(GtkEventControllerMotion * /*ctrl*/, double /*x*/, double y, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!self || !self->corfu_visible_ || !self->corfu_doc_popup_) return;
    GtkListBoxRow *row = gtk_list_box_get_row_at_y(GTK_LIST_BOX(self->corfu_list_), static_cast<int>(y));
    int idx = row ? gtk_list_box_row_get_index(row) : -1;
    if (idx == self->corfu_hovered_) return;
    self->update_corfu_doc_popup(idx);
}

bool Frame::is_corfu_doc_visible() const {
    return corfu_visible_ && corfu_doc_popup_ && gtk_widget_get_visible(corfu_doc_popup_);
}

bool Frame::simulate_repl_text(const std::string &text) {
    GtkWidget *ew = active_repl_entry_widget();
    bool has_visible_split = active_repl_entry_ && active_repl_entry_ != repl_entry_ && gtk_widget_get_visible(active_repl_entry_);
    if (!repl_open_ && !has_visible_split) {
        toggle_repl(true);
        ew = active_repl_entry_widget();
    }
    if (!ew) return false;
    updating_repl_entry_ = true;
    gtk_editable_set_text(GTK_EDITABLE(ew), text.c_str());
    gtk_editable_set_position(GTK_EDITABLE(ew), static_cast<int>(text.size()));
    updating_repl_entry_ = false;
    active_repl_entry_ = ew;
    update_corfu_completions();
    return true;
}

bool Frame::simulate_repl_eval(const std::string &code) {
    GtkWidget *ew = active_repl_entry_widget();
    bool has_visible_split = active_repl_entry_ && active_repl_entry_ != repl_entry_ && gtk_widget_get_visible(active_repl_entry_);
    if (!repl_open_ && !has_visible_split) {
        toggle_repl(true);
        ew = active_repl_entry_widget();
    }
    if (!ew) return false;
    hide_corfu();
    updating_repl_entry_ = true;
    gtk_editable_set_text(GTK_EDITABLE(ew), code.c_str());
    gtk_editable_set_position(GTK_EDITABLE(ew), static_cast<int>(code.size()));
    updating_repl_entry_ = false;
    active_repl_entry_ = ew;
    on_repl_activate(GTK_ENTRY(ew), this);
    return true;
}

void Frame::clear_repl_history() {
    clear_repl_display();
    repl_cmd_history_.clear();
    repl_history_cursor_ = 0;
    repl_draft_.clear();
    updating_repl_entry_ = true;
    if (repl_entry_) {
        gtk_editable_set_text(GTK_EDITABLE(repl_entry_), "");
        gtk_editable_set_position(GTK_EDITABLE(repl_entry_), -1);
    }
    if (active_repl_entry_ && active_repl_entry_ != repl_entry_ && GTK_IS_EDITABLE(active_repl_entry_)) {
        gtk_editable_set_text(GTK_EDITABLE(active_repl_entry_), "");
        gtk_editable_set_position(GTK_EDITABLE(active_repl_entry_), -1);
    }
    updating_repl_entry_ = false;
    hide_corfu();
}

std::string Frame::repl_history_text() const {
    if (!repl_history_buf_) return {};
    GtkTextIter start, end;
    gtk_text_buffer_get_start_iter(repl_history_buf_, &start);
    gtk_text_buffer_get_end_iter(repl_history_buf_, &end);
    char *txt = gtk_text_buffer_get_text(repl_history_buf_, &start, &end, FALSE);
    std::string out = txt ? txt : "";
    if (txt) g_free(txt);
    return out;
}

double Frame::repl_scroll_value() const {
    GtkWidget *sw = active_repl_scroll_widget();
    if (!sw) return 0.0;
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(sw))) {
        return gtk_adjustment_get_value(vadj);
    }
    return 0.0;
}

double Frame::corfu_scroll_value() const {
    if (!corfu_scroll_) return 0.0;
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(corfu_scroll_))) {
        return gtk_adjustment_get_value(vadj);
    }
    return 0.0;
}

bool Frame::simulate_corfu_hover(int idx) {
    return update_corfu_doc_popup(idx);
}

void Frame::on_corfu_leave(GtkEventControllerMotion * /*ctrl*/, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!self) return;
    self->corfu_hovered_ = -1;
    if (self->corfu_doc_popup_) {
        gtk_widget_set_visible(self->corfu_doc_popup_, FALSE);
    }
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

void Frame::on_window_size_notify(GObject * /*obj*/, GParamSpec * /*pspec*/, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!self || self->closing_) return;
    if (self->root_overlay_) {
        gtk_widget_queue_allocate(self->root_overlay_);
    }
    if (self->main_vbox_) {
        gtk_widget_queue_allocate(self->main_vbox_);
    }
    self->panes_.redraw_all();
}

gboolean Frame::on_key_pressed(GtkEventControllerKey * /*ctrl*/, guint keyval, guint /*keycode*/, GdkModifierType state, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);

    // Intercept navigation/activation keys whenever an interactive completion overlay is open.
    if (self->overlay_ && self->overlay_->is_open() && self->overlay_->mode() != OverlayMode::WhichKey) {
        if (self->overlay_->handle_key(keyval, state)) {
            return TRUE;
        }
        bool ctrl = (state & GDK_CONTROL_MASK) != 0;
        if (ctrl && (keyval == GDK_KEY_g || keyval == GDK_KEY_G)) {
            self->overlay_->close(true);
            return TRUE;
        }
        return FALSE;
    }

    std::string key_str = normalize_key_event(keyval, state);
    if (key_str.empty()) return FALSE;

    // `i` re-enters the REPL input from normal (post-ESC) mode in both drawer and
    // window presentations.
    if (self->repl_open_ && key_str == "i" && App::instance().is_capture_mode() &&
        self->focus_repl_input()) {
        return TRUE;
    }

    if (!App::instance().is_capture_mode()) {
        if (key_str == "ESC" || key_str == "C-g") {
            if (self->popover_ && self->popover_->is_visible()) {
                self->popover_->hide();
                return TRUE;
            }
            if (self->overlay_ && self->overlay_->is_open()) {
                self->overlay_->close(true);
                return TRUE;
            }
            // ESC/C-g never close the REPL. The REPL is closed only by its toggle.
            if (self->corfu_visible_) {
                self->hide_corfu();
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

void Frame::on_root_motion(GtkEventControllerMotion * /*ctrl*/, double /*x*/, double /*y*/, gpointer /*user_data*/) {
    // Popovers are anchored to the word (or centered); they never follow the pointer.
}

void Frame::on_right_click_pressed(GtkGestureClick *gesture, int /*n_press*/, double /*x*/, double /*y*/, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (self && self->handle_cancel_action()) {
        gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
    }
}

bool Frame::handle_cancel_action() {
    bool did_cancel = false;
    if (popover_ && popover_->is_visible()) {
        popover_->hide();
        did_cancel = true;
    }
    if (overlay_ && overlay_->is_open()) {
        if (overlay_->mode() == OverlayMode::WhichKey) {
            auto &vm = JanetVm::instance();
            Janet binding = janet_wrap_nil();
            if (vm.env() &&
                janet_resolve(vm.env(), janet_csymbol("dispatch-key"), &binding) != JANET_BINDING_NONE &&
                janet_checktype(binding, JANET_FUNCTION)) {
                Janet argv[2] = {jhelp::make_id(id_), jhelp::make_str("ESC")};
                Janet out = janet_wrap_nil();
                vm.pcall(janet_unwrap_function(binding), 2, argv, &out);
                return true;
            }
        }
        overlay_->close(true);
        return true;
    }
    if (repl_open_) {
        toggle_repl(false);
        return true;
    }
    if (corfu_visible_) {
        hide_corfu();
        return true;
    }
    if (PaneNode *pane = panes_.find_pane(focused_pane_)) {
        if (pane->view_widget && LR_IS_DOC_VIEW(pane->view_widget)) {
            if (lr_doc_view_region_select_active(LR_DOC_VIEW(pane->view_widget))) {
                lr_doc_view_cancel_region_select(LR_DOC_VIEW(pane->view_widget));
                did_cancel = true;
            }
            if (lr_doc_view_magnifier_active(LR_DOC_VIEW(pane->view_widget))) {
                lr_doc_view_set_magnifier(LR_DOC_VIEW(pane->view_widget), false);
                did_cancel = true;
            }
        }
    }
    auto &vm = JanetVm::instance();
    if (vm.env()) {
        Janet binding = janet_wrap_nil();
        if (janet_resolve(vm.env(), janet_csymbol("dispatch-key"), &binding) != JANET_BINDING_NONE &&
            janet_checktype(binding, JANET_FUNCTION)) {
            Janet argv[2] = {jhelp::make_id(id_), jhelp::make_str("ESC")};
            Janet out = janet_wrap_nil();
            vm.pcall(janet_unwrap_function(binding), 2, argv, &out);
            return true;
        }
    }
    return did_cancel;
}

bool Frame::simulate_key_str(const std::string &key_str) {
    guint keyval = 0;
    GdkModifierType state = static_cast<GdkModifierType>(0);
    if (!parse_key_str(key_str, keyval, state)) {
        return false;
    }

    if (overlay_ && overlay_->is_open() && overlay_->mode() != OverlayMode::WhichKey) {
        if (overlay_->handle_key(keyval, state)) {
            return true;
        }
        bool ctrl = (state & GDK_CONTROL_MASK) != 0;
        bool alt = (state & GDK_ALT_MASK) != 0;
        if (ctrl && (keyval == GDK_KEY_g || keyval == GDK_KEY_G)) {
            overlay_->close(true);
            return true;
        }
        if (keyval == GDK_KEY_BackSpace) {
            std::string q = overlay_->current_query();
            if (!q.empty()) {
                const char *p = q.c_str();
                const char *prev = g_utf8_find_prev_char(p, p + q.size());
                overlay_->set_query(prev ? std::string(p, static_cast<size_t>(prev - p)) : "");
            }
            return true;
        }
        if (!ctrl && !alt) {
            guint32 uc = gdk_keyval_to_unicode(keyval);
            if (uc >= 32 && uc != 127) {
                char utf8[8] = {0};
                int len = g_unichar_to_utf8(uc, utf8);
                overlay_->set_query(overlay_->current_query() + std::string(utf8, static_cast<size_t>(len)));
                return true;
            }
        }
        return true;
    }

    GtkWidget *re = active_repl_entry_widget();
    bool repl_active = repl_open_ || (active_repl_entry_ && active_repl_entry_ != repl_entry_ && gtk_widget_get_visible(active_repl_entry_));
    if (repl_active && re && on_repl_key(nullptr, keyval, 0, state, this) == TRUE) {
        return true;
    }

    return on_key_pressed(nullptr, keyval, 0, state, this) == TRUE;
}

bool Frame::save_screenshot(const std::string &out_png_path) {
    if (!window_ || out_png_path.empty()) return false;
    std::error_code ec;
    auto parent = std::filesystem::path(out_png_path).parent_path();
    if (!parent.empty()) {
        std::filesystem::create_directories(parent, ec);
    }

    for (int i = 0; i < 16 && g_main_context_pending(nullptr); ++i) {
        g_main_context_iteration(nullptr, FALSE);
    }

    GtkWidget *target = root_overlay_ ? root_overlay_ : window_;
    int w = gtk_widget_get_width(target);
    int h = gtk_widget_get_height(target);
    if (w <= 0 || h <= 0) {
        w = gtk_widget_get_width(window_);
        h = gtk_widget_get_height(window_);
        target = window_;
    }
    if (w <= 0 || h <= 0) return false;

    GtkNative *native = gtk_widget_get_native(window_);
    GskRenderer *renderer = native ? gtk_native_get_renderer(native) : nullptr;
    if (!renderer) return false;

    GdkPaintable *paintable = gtk_widget_paintable_new(target);
    GtkSnapshot *snap = gtk_snapshot_new();
    gdk_paintable_snapshot(paintable, snap, static_cast<double>(w), static_cast<double>(h));
    GskRenderNode *node = gtk_snapshot_free_to_node(snap);
    g_object_unref(paintable);
    if (!node) return false;

    graphene_rect_t vp = GRAPHENE_RECT_INIT(0.0f, 0.0f, static_cast<float>(w), static_cast<float>(h));
    GdkTexture *tex = gsk_renderer_render_texture(renderer, node, &vp);
    gsk_render_node_unref(node);
    if (!tex) return false;

    gboolean ok = gdk_texture_save_to_png(tex, out_png_path.c_str());
    g_object_unref(tex);
    return ok == TRUE;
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

gboolean Frame::on_repl_prompt_scroll(GtkEventControllerScroll *ctrl, double /*dx*/, double dy, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!self) return FALSE;
    GdkScrollUnit unit = gtk_event_controller_scroll_get_unit(ctrl);
    double step = (unit == GDK_SCROLL_UNIT_SURFACE) ? dy : (dy * 48.0);
    self->scroll_repl_by(step);
    return TRUE;
}

void Frame::on_repl_changed(GtkEditable *editable, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!self || self->updating_repl_entry_) return;
    GtkWidget *w = GTK_WIDGET(editable);
    if (!self->repl_open_ && w == self->repl_entry_) return;
    self->active_repl_entry_ = w;
    self->update_corfu_completions();
}

void Frame::on_repl_activate(GtkEntry *entry, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!self || !entry) return;
    self->active_repl_entry_ = GTK_WIDGET(entry);
    if (self->corfu_visible_) {
        self->accept_corfu_selection();
        return;
    }
    const char *txt = gtk_editable_get_text(GTK_EDITABLE(entry));
    std::string code = txt ? txt : "";
    bool only_ws = std::all_of(code.begin(), code.end(), [](unsigned char c) { return std::isspace(c) != 0; });
    if (only_ws) return;

    if (self->repl_cmd_history_.empty() || self->repl_cmd_history_.back() != code) {
        self->repl_cmd_history_.push_back(code);
    }
    self->repl_draft_.clear();
    self->repl_history_cursor_ = static_cast<int>(self->repl_cmd_history_.size());
    self->append_repl_raw("> " + code + "\n");
    self->updating_repl_entry_ = true;
    gtk_editable_set_text(GTK_EDITABLE(entry), "");
    self->updating_repl_entry_ = false;

    auto &vm = JanetVm::instance();
    if (vm.env()) {
        Janet rec_fn = janet_wrap_nil();
        if (janet_resolve(vm.env(), janet_csymbol("repl/record-command"), &rec_fn) != JANET_BINDING_NONE &&
            janet_checktype(rec_fn, JANET_FUNCTION)) {
            Janet arg = jhelp::make_str(code);
            vm.pcall(janet_unwrap_function(rec_fn), 1, &arg);
        }
        Janet eval_fn = janet_wrap_nil();
        if (janet_resolve(vm.env(), janet_csymbol("repl/eval-line"), &eval_fn) != JANET_BINDING_NONE &&
            janet_checktype(eval_fn, JANET_FUNCTION)) {
            Janet argv[2] = {jhelp::make_id(self->id_), jhelp::make_str(code)};
            vm.pcall(janet_unwrap_function(eval_fn), 2, argv);
            return;
        }
    }

    Janet out = janet_wrap_nil();
    std::string err;
    if (vm.eval_string(code, "<repl>", &out, &err, /*report=*/false)) {
        self->append_repl_line("[OK] " + vm.format_value(out));
    } else {
        self->append_repl_line("[ERR] " + err);
    }
}

bool Frame::dispatch_key_str(const std::string &key) {
    auto &vm = lr::JanetVm::instance();
    if (!vm.env()) return false;
    Janet fn = janet_wrap_nil();
    if (janet_resolve(vm.env(), janet_csymbol("dispatch-key"), &fn) == JANET_BINDING_NONE ||
        !janet_checktype(fn, JANET_FUNCTION)) return false;
    Janet args[2] = {jhelp::make_id(id_), jhelp::make_str(key)};
    Janet out = janet_wrap_nil();
    return vm.pcall(janet_unwrap_function(fn), 2, args, &out);
}

void Frame::exit_repl_input(GtkEntry *entry) {
    // Escape/C-g only dismiss the suggestion. The REPL (drawer or window buffer)
    // stays open until the user invokes repl/toggle.
    hide_corfu();
    App::instance().set_capture_mode(true);
    if (GtkWidget *sw = active_repl_scroll_widget()) {
        if (GtkWidget *tv = gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(sw))) {
            gtk_widget_grab_focus(tv);
        }
    }
    (void)entry;
}

bool Frame::focus_repl_input() {
    GtkWidget *ew = active_repl_entry_widget();
    if (!ew || !gtk_widget_get_visible(ew)) return false;
    App::instance().set_capture_mode(false);
    gtk_widget_grab_focus(ew);
    return true;
}

gboolean Frame::on_repl_key(GtkEventControllerKey * /*ctrl*/, guint keyval, guint /*keycode*/, GdkModifierType state, gpointer user_data) {
    auto *self = static_cast<Frame *>(user_data);
    if (!self) return FALSE;
    GtkEntry *entry = GTK_ENTRY(self->active_repl_entry_widget());
    if (!entry) return FALSE;

    bool ctrl = (state & GDK_CONTROL_MASK) != 0;
    bool alt = (state & GDK_ALT_MASK) != 0;
    bool shift = (state & GDK_SHIFT_MASK) != 0;

    // While typing in a REPL entry the app is in passthrough mode, so plain SPC is
    // text. Alt+Space reaches the SPC leader (which-key) without leaving the input.
    if (alt && !ctrl && keyval == GDK_KEY_space) {
        self->dispatch_key_str("SPC");
        return TRUE;
    }
    if (keyval == GDK_KEY_Escape || (ctrl && (keyval == GDK_KEY_g || keyval == GDK_KEY_G))) {
        self->exit_repl_input(entry);
        return TRUE;
    }
    if (ctrl && (shift || keyval == GDK_KEY_N) && (keyval == GDK_KEY_N || keyval == GDK_KEY_n)) {
        if (self->is_corfu_doc_visible()) {
            self->scroll_corfu_doc(56.0);
        } else if (self->corfu_visible_) {
            self->move_corfu_selection(1);
        } else {
            self->scroll_repl_by(80.0);
        }
        return TRUE;
    }
    if (ctrl && (shift || keyval == GDK_KEY_P) && (keyval == GDK_KEY_P || keyval == GDK_KEY_p)) {
        if (self->is_corfu_doc_visible()) {
            self->scroll_corfu_doc(-56.0);
        } else if (self->corfu_visible_) {
            self->move_corfu_selection(-1);
        } else {
            self->scroll_repl_by(-80.0);
        }
        return TRUE;
    }
    if (ctrl && !alt && (keyval == GDK_KEY_l || keyval == GDK_KEY_L)) {
        self->clear_repl_display();
        return TRUE;
    }
    if (keyval == GDK_KEY_Page_Up || keyval == GDK_KEY_Page_Down) {
        double step = 80.0;
        if (GtkWidget *sw = self->active_repl_scroll_widget()) {
            if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(sw))) {
                step = std::max(80.0, gtk_adjustment_get_page_size(vadj) * 0.8);
            }
        }
        self->scroll_repl_by(keyval == GDK_KEY_Page_Up ? -step : step);
        return TRUE;
    }
    if (handle_readline_entry_key(entry, keyval, state, self->repl_kill_ring_, true)) {
        return TRUE;
    }
    if (self->corfu_visible_) {
        if (keyval == GDK_KEY_Tab || keyval == GDK_KEY_Down || (ctrl && !shift && keyval == GDK_KEY_n)) {
            self->move_corfu_selection(1);
            return TRUE;
        }
        if (keyval == GDK_KEY_ISO_Left_Tab || keyval == GDK_KEY_Up || (ctrl && !shift && keyval == GDK_KEY_p)) {
            self->move_corfu_selection(-1);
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

    bool hist_prev = !self->corfu_visible_ &&
        (keyval == GDK_KEY_Up || (alt && !ctrl && (keyval == GDK_KEY_p || keyval == GDK_KEY_P)));
    bool hist_next = !self->corfu_visible_ &&
        (keyval == GDK_KEY_Down || (alt && !ctrl && (keyval == GDK_KEY_n || keyval == GDK_KEY_N)));

    if (hist_prev && !self->repl_cmd_history_.empty()) {
        int n = static_cast<int>(self->repl_cmd_history_.size());
        if (self->repl_history_cursor_ < 0 || self->repl_history_cursor_ >= n) {
            const char *cur = gtk_editable_get_text(GTK_EDITABLE(entry));
            self->repl_draft_ = cur ? cur : "";
            self->repl_history_cursor_ = n;
        }
        if (self->repl_history_cursor_ > 0) --self->repl_history_cursor_;
        self->updating_repl_entry_ = true;
        gtk_editable_set_text(GTK_EDITABLE(entry), self->repl_cmd_history_[static_cast<size_t>(self->repl_history_cursor_)].c_str());
        gtk_editable_set_position(GTK_EDITABLE(entry), -1);
        self->updating_repl_entry_ = false;
        return TRUE;
    }
    if (hist_next && !self->repl_cmd_history_.empty()) {
        int n = static_cast<int>(self->repl_cmd_history_.size());
        self->updating_repl_entry_ = true;
        if (self->repl_history_cursor_ + 1 < n) {
            ++self->repl_history_cursor_;
            gtk_editable_set_text(GTK_EDITABLE(entry), self->repl_cmd_history_[static_cast<size_t>(self->repl_history_cursor_)].c_str());
        } else {
            self->repl_history_cursor_ = n;
            gtk_editable_set_text(GTK_EDITABLE(entry), self->repl_draft_.c_str());
        }
        gtk_editable_set_position(GTK_EDITABLE(entry), -1);
        self->updating_repl_entry_ = false;
        return TRUE;
    }
    return FALSE;
}

} // namespace lr
