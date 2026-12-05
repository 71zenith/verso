#include "ui/frame.hpp"
#include "doc/doc_view.hpp"
#include "ext/extensions.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"
#include "ui/editor.hpp"
#include "ui/repl_view.hpp"
#include "ui/input_codec.hpp"
#include "ui/widget_helpers.hpp"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <filesystem>
#include <stdexcept>
#include <unordered_set>

namespace lr {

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
  if (const char *special = special_key_name(keyval)) { base = special; } else {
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
  }

  if (base.empty()) return {};
  std::string prefix;
  if (ctrl) prefix += "C-";
  if (alt) prefix += "M-";
  return prefix + base;
}

std::string normalize_overlay_key_event(guint keyval, GdkModifierType state) {
  std::string key = normalize_key_event(keyval, state);
  if (key.empty() || (state & GDK_SHIFT_MASK) == 0) return key;

  // ISO_Left_Tab and Tab both normalize to "TAB"; keep them distinguishable.
  if (keyval == GDK_KEY_ISO_Left_Tab || keyval == GDK_KEY_Tab) return "S-TAB";
  // Shift+Return submits the raw entry text (e.g. a typed directory path)
  // instead of activating the highlighted list item.
  if (keyval == GDK_KEY_Return || keyval == GDK_KEY_KP_Enter) return "S-RET";

  // Encode Shift as "S-" so lowercasing modified letters can't merge C-N with
  // C-n.
  bool modified = (state & (GDK_CONTROL_MASK | GDK_ALT_MASK)) != 0;
  if (modified && key.size() >= 3 && (key.rfind("C-", 0) == 0 || key.rfind("M-", 0) == 0)) {
    return key.substr(0, 2) + "S-" + key.substr(2);
  }
  return key;
}

namespace {

bool is_sym_codepoint(gunichar cp) {
  // Completion tokens are ASCII; non-ASCII codepoints end the token.
  return cp < 0x80 && is_eval_sym_char(static_cast<char>(cp));
}

// The header, sidebar and completion chrome all use the same label shape.
GtkWidget *make_ellipsized_label(const char *text, float xalign, const char *css_class = nullptr) {
  GtkWidget *lbl = gtk_label_new(text);
  gtk_label_set_xalign(GTK_LABEL(lbl), xalign);
  gtk_label_set_ellipsize(GTK_LABEL(lbl), PANGO_ELLIPSIZE_END);
  if (css_class) gtk_widget_add_css_class(lbl, css_class);
  return lbl;
}

// Every chrome scroller is vertical-only with automatic vertical scrolling.
GtkWidget *make_vertical_scroller() {
  GtkWidget *sw = gtk_scrolled_window_new();
  gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(sw), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
  return sw;
}

void clear_list_box(GtkWidget *list) {
  while (GtkWidget *child = gtk_widget_get_first_child(list)) gtk_list_box_remove(GTK_LIST_BOX(list), child);
}

GtkAdjustment *widget_vadjustment(GtkWidget *sw) {
  return sw ? gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(sw)) : nullptr;
}

} // namespace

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
    } else { break; }
  }
  if (rem.empty()) return false;

  bool shift = (state_bits & GDK_SHIFT_MASK) != 0;
  if (rem == "ISO_Left_Tab") {
    keyval_out = GDK_KEY_ISO_Left_Tab;
    state_bits |= GDK_SHIFT_MASK;
  } else if (guint special = special_keyval_for_name(rem)) {
    keyval_out = special;
    if (rem == "TAB" && shift) keyval_out = GDK_KEY_ISO_Left_Tab;
  } else {
    const char *p = rem.c_str();
    const char *next = g_utf8_next_char(p);
    if (next && *next == '\0') {
      gunichar uc = g_utf8_get_char(p);
      keyval_out = gdk_unicode_to_keyval(uc);
      if (uc >= 'A' && uc <= 'Z') state_bits |= GDK_SHIFT_MASK;
    } else { keyval_out = gdk_keyval_from_name(rem.c_str()); }
  }

  state_out = static_cast<GdkModifierType>(state_bits);
  return keyval_out != 0 && keyval_out != GDK_KEY_VoidSymbol;
}

Frame::Frame(FrameId id, GtkApplication *app, const std::string &title,
             int width, int height, BufId initial_buf, PaneId initial_pane)
    : id_(id), focused_pane_(initial_pane) { build_ui(app, title, width, height, initial_buf, initial_pane); }

Frame::~Frame() {
  // A pending deferred teardown must not fire with a dangling `this`.
  if (destroy_idle_id_ != 0) {
    g_source_remove(destroy_idle_id_);
    destroy_idle_id_ = 0;
  }
  if (size_notify_idle_id_ != 0) {
    g_source_remove(size_notify_idle_id_);
    size_notify_idle_id_ = 0;
  }
  destroying_ = true;
  if (audio_bar_cb_id_ != 0) {
    MainCallbackStore::instance().erase(audio_bar_cb_id_);
    audio_bar_cb_id_ = 0;
  }
  if (window_ && !closing_) {
    closing_ = true;
    gtk_window_destroy(GTK_WINDOW(window_));
    window_ = nullptr;
  }
  UiNodeRegistry::instance().destroy_frame_nodes(id_);
  modal_stack_.clear();
  focused_node_ = 0;
  region_nodes_.clear();
  named_nodes_.clear();
}

void Frame::build_ui(GtkApplication *app, const std::string &title, int width,
                     int height, BufId initial_buf, PaneId initial_pane) {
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

  top_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_box_append(GTK_BOX(main_vbox_), top_box_);

  header_wrap_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_widget_add_css_class(header_wrap_, "lr-header-wrap");

  topbar_ = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
  gtk_widget_add_css_class(topbar_, "lr-topbar");

  topbar_title_ = make_ellipsized_label(title.empty() ? "" : title.c_str(), 0.0f, "lr-topbar-title");
  gtk_box_append(GTK_BOX(topbar_), topbar_title_);

  GtkWidget *spacer = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
  gtk_widget_set_hexpand(spacer, TRUE);
  gtk_box_append(GTK_BOX(topbar_), spacer);

  topbar_chapter_ = make_ellipsized_label("", 1.0f, "lr-topbar-chapter");
  gtk_box_append(GTK_BOX(topbar_), topbar_chapter_);

  gtk_box_append(GTK_BOX(header_wrap_), topbar_);

  progress_bar_ = gtk_drawing_area_new();
  gtk_widget_set_size_request(progress_bar_, -1, 3);
  gtk_widget_set_hexpand(progress_bar_, TRUE);
  gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(progress_bar_), draw_progress_bar, this, nullptr);
  gtk_box_append(GTK_BOX(header_wrap_), progress_bar_);

  gtk_box_append(GTK_BOX(top_box_), header_wrap_);

  center_hbox_ = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
  gtk_widget_set_hexpand(center_hbox_, TRUE);
  gtk_widget_set_vexpand(center_hbox_, TRUE);
  gtk_box_append(GTK_BOX(main_vbox_), center_hbox_);

  left_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_box_append(GTK_BOX(center_hbox_), left_box_);

  sidebar_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_widget_add_css_class(sidebar_box_, "lr-sidebar");
  gtk_widget_set_vexpand(sidebar_box_, TRUE);
  gtk_widget_set_size_request(sidebar_box_, sidebar_width_, -1);
  gtk_widget_set_visible(sidebar_box_, FALSE);

  sidebar_header_ = make_ellipsized_label("CONTENTS", 0.0f, "lr-section-label");
  gtk_box_append(GTK_BOX(sidebar_box_), sidebar_header_);

  sidebar_scroll_ = make_vertical_scroller();
  gtk_widget_set_vexpand(sidebar_scroll_, TRUE);
  sidebar_list_ = gtk_list_box_new();
  gtk_list_box_set_selection_mode(GTK_LIST_BOX(sidebar_list_), GTK_SELECTION_SINGLE);
  gtk_widget_add_css_class(sidebar_list_, "lr-sidebar-list");
  g_signal_connect(sidebar_list_, "row-activated", G_CALLBACK(on_sidebar_row_activated), this);
  gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(sidebar_scroll_), sidebar_list_);
  gtk_box_append(GTK_BOX(sidebar_box_), sidebar_scroll_);

  gtk_box_append(GTK_BOX(left_box_), sidebar_box_);

  center_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_widget_set_hexpand(center_box_, TRUE);
  gtk_widget_set_vexpand(center_box_, TRUE);
  gtk_box_append(GTK_BOX(center_hbox_), center_box_);

  workspace_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_widget_set_hexpand(workspace_box_, TRUE);
  gtk_widget_set_vexpand(workspace_box_, TRUE);
  gtk_box_append(GTK_BOX(center_box_), workspace_box_);

  right_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_box_append(GTK_BOX(center_hbox_), right_box_);

  panes_.init_root(workspace_box_, id_, initial_pane, initial_buf);
  panes_.update_focus_styles(focused_pane_);

  // Compact float audio player, centered above the bottom chrome.
  audio_bar_ = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
  gtk_widget_add_css_class(audio_bar_, "lr-audio-bar");
  gtk_widget_set_halign(audio_bar_, GTK_ALIGN_FILL);
  gtk_widget_set_valign(audio_bar_, GTK_ALIGN_FILL);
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
  make_audio_btn("«", "skip-back", "Skip back 10s");
  audio_play_btn_ = make_audio_btn("▶", "play-pause", "Play / Pause");
  gtk_widget_add_css_class(audio_play_btn_, "lr-audio-play");
  make_audio_btn("»", "skip-fwd", "Skip forward 10s");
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

  bottom_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_box_append(GTK_BOX(main_vbox_), bottom_box_);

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
  gtk_box_append(GTK_BOX(bottom_box_), modeline_box_);

  completion_popup_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_widget_add_css_class(completion_popup_, "lr-completion-popup");
  gtk_widget_set_visible(completion_popup_, FALSE);
  gtk_widget_set_halign(completion_popup_, GTK_ALIGN_FILL);
  gtk_widget_set_valign(completion_popup_, GTK_ALIGN_FILL);
  completion_scroll_ = make_vertical_scroller();
  gtk_scrolled_window_set_min_content_width( GTK_SCROLLED_WINDOW(completion_scroll_), 240);
  gtk_scrolled_window_set_max_content_height( GTK_SCROLLED_WINDOW(completion_scroll_), 220);
  gtk_scrolled_window_set_propagate_natural_width( GTK_SCROLLED_WINDOW(completion_scroll_), TRUE);
  gtk_scrolled_window_set_propagate_natural_height( GTK_SCROLLED_WINDOW(completion_scroll_), TRUE);
  gtk_widget_set_hexpand(completion_scroll_, TRUE);
  gtk_widget_set_vexpand(completion_scroll_, TRUE);
  completion_list_ = gtk_list_box_new();
  gtk_list_box_set_selection_mode(GTK_LIST_BOX(completion_list_), GTK_SELECTION_SINGLE);
  gtk_widget_add_css_class(completion_list_, "lr-completion-list");
  g_signal_connect(completion_list_, "row-activated", G_CALLBACK(on_completion_row_activated), this);
  GtkEventController *completion_motion = gtk_event_controller_motion_new();
  g_signal_connect(completion_motion, "motion", G_CALLBACK(on_completion_motion), this);
  g_signal_connect(completion_motion, "leave", G_CALLBACK(on_completion_leave), this);
  gtk_widget_add_controller(completion_list_, completion_motion);
  gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(completion_scroll_), completion_list_);
  gtk_box_append(GTK_BOX(completion_popup_), completion_scroll_);
  gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), completion_popup_);

  completion_doc_popup_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
  gtk_widget_add_css_class(completion_doc_popup_, "lr-completion-doc-popup");
  gtk_widget_set_visible(completion_doc_popup_, FALSE);
  gtk_widget_set_halign(completion_doc_popup_, GTK_ALIGN_FILL);
  gtk_widget_set_valign(completion_doc_popup_, GTK_ALIGN_FILL);
  gtk_widget_set_can_target(completion_doc_popup_, TRUE);
  completion_doc_title_ = make_ellipsized_label("", 0.0f, "lr-completion-doc-title");
  gtk_label_set_max_width_chars(GTK_LABEL(completion_doc_title_), 44);
  gtk_label_set_selectable(GTK_LABEL(completion_doc_title_), FALSE);
  gtk_box_append(GTK_BOX(completion_doc_popup_), completion_doc_title_);

  completion_doc_scroll_ = make_vertical_scroller();
  gtk_scrolled_window_set_max_content_height( GTK_SCROLLED_WINDOW(completion_doc_scroll_), 240);
  gtk_scrolled_window_set_propagate_natural_height( GTK_SCROLLED_WINDOW(completion_doc_scroll_), TRUE);
  gtk_widget_set_vexpand(completion_doc_scroll_, TRUE);

  completion_doc_body_ = gtk_label_new("");
  gtk_label_set_xalign(GTK_LABEL(completion_doc_body_), 0.0f);
  gtk_label_set_yalign(GTK_LABEL(completion_doc_body_), 0.0f);
  gtk_label_set_wrap(GTK_LABEL(completion_doc_body_), TRUE);
  gtk_label_set_wrap_mode(GTK_LABEL(completion_doc_body_), PANGO_WRAP_WORD_CHAR);
  gtk_label_set_max_width_chars(GTK_LABEL(completion_doc_body_), 48);
  gtk_label_set_selectable(GTK_LABEL(completion_doc_body_), FALSE);
  gtk_widget_set_can_focus(completion_doc_body_, FALSE);
  gtk_widget_add_css_class(completion_doc_body_, "lr-completion-doc-body");
  gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(completion_doc_scroll_), completion_doc_body_);
  gtk_box_append(GTK_BOX(completion_doc_popup_), completion_doc_scroll_);
  gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), completion_doc_popup_);

  overlay_ = std::make_unique<OverlayPanel>();
  gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), overlay_->widget());

  popover_ = std::make_unique<AnchoredPopover>(GTK_OVERLAY(root_overlay_));

  toast_box_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
  gtk_widget_set_halign(toast_box_, GTK_ALIGN_FILL);
  gtk_widget_set_valign(toast_box_, GTK_ALIGN_FILL);
  gtk_widget_set_can_target(toast_box_, FALSE);
  gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), toast_box_);

  for (GtkWidget *fw : {audio_bar_, completion_popup_, completion_doc_popup_, overlay_->widget(), toast_box_}) {
    if (fw) gtk_overlay_set_measure_overlay(GTK_OVERLAY(root_overlay_), fw, FALSE);
  }

  auto &reg = UiNodeRegistry::instance();
  auto reg_region_node = [&](const char *name, GtkWidget *w, UiRegion r) {
    NodeId nid = reg.register_native(id_, w, name, /*builtin=*/true);
    if (UiNode *n = reg.get(nid)) {
      n->region = r;
      if (r == UiRegion::Float) {
        n->float_order = reg.next_float_order();
      }
    }
    named_nodes_.emplace(name, nid);
    if (r != UiRegion::None) {
      region_nodes_[r].push_back(nid);
    }
    return nid;
  };

  reg_region_node("header", header_wrap_, UiRegion::Top);
  reg_region_node("topbar", topbar_, UiRegion::None);
  reg_region_node("sidebar", sidebar_box_, UiRegion::Left);
  reg_region_node("workspace", workspace_box_, UiRegion::Center);
  reg_region_node("modeline", modeline_box_, UiRegion::Bottom);
  reg_region_node("modeline-left", modeline_left_, UiRegion::None);
  reg_region_node("modeline-center", modeline_center_, UiRegion::None);
  reg_region_node("modeline-right", modeline_right_, UiRegion::None);
  reg_region_node("bottom-region", bottom_box_, UiRegion::None);
  reg_region_node("audio-bar", audio_bar_, UiRegion::Float);
  reg_region_node("completion", completion_popup_, UiRegion::Float);
  reg_region_node("completion-doc", completion_doc_popup_, UiRegion::Float);
  reg_region_node("overlay", overlay_->widget(), UiRegion::Float);
  reg_region_node("toast", toast_box_, UiRegion::Float);

  reg.link_native_child(named_node("header"), named_node("topbar"));
  NodeId modeline_nid = named_node("modeline");
  reg.link_native_child(modeline_nid, named_node("modeline-left"));
  reg.link_native_child(modeline_nid, named_node("modeline-center"));
  reg.link_native_child(modeline_nid, named_node("modeline-right"));

  g_signal_connect(window_, "close-request", G_CALLBACK(on_close_request), this);
  g_signal_connect(window_, "destroy", G_CALLBACK(on_window_destroy), this);
  g_signal_connect(window_, "notify::is-active", G_CALLBACK(on_is_active_notify), this);
  g_signal_connect(window_, "notify::focus-widget", G_CALLBACK(on_focus_widget_notify), this);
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

  auto ibuf = App::instance().get_buffer(initial_buf);
  bool is_reader = (ibuf && ibuf->type == BufType::Document);
  set_topbar_visible(is_reader);
  set_modeline_visible(is_reader);

  gtk_window_present(GTK_WINDOW(window_));
}

void Frame::draw_progress_bar(GtkDrawingArea * /*area*/, cairo_t *cr, int width, int height, gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  draw_progress_fraction(cr, width, height, self->progress_fraction_, self->prog_track_, self->prog_fill_);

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

bool Frame::compute_float_placement(UiNode &node, int ow, int oh, GdkRectangle *alloc, int depth) {
  if (!node.widget || !gtk_widget_get_visible(node.widget) || ow <= 0 || oh <= 0 || !alloc) {
    return false;
  }

  const UiPlacement &p = node.placement;
  const int ml = std::max(0, p.margin_left);
  const int mr = std::max(0, p.margin_right);
  const int mt = std::max(0, p.margin_top);
  const int mb = std::max(0, p.margin_bottom);
  const int avail_w = std::max(1, ow - ml - mr);
  const int avail_h = std::max(1, oh - mt - mb);

  int min_w = 0, nat_w = 0;
  gtk_widget_measure(node.widget, GTK_ORIENTATION_HORIZONTAL, -1, &min_w, &nat_w, nullptr, nullptr);
  int w = (p.width >= 0) ? p.width : (nat_w + p.extra_width);
  int upper_w = avail_w;
  if (p.max_width >= 0) upper_w = std::min(upper_w, p.max_width);
  int lower_w = 0;
  if (p.min_width >= 0) lower_w = std::min(p.min_width, ow);
  upper_w = std::max(upper_w, lower_w);
  w = std::clamp(w, lower_w, std::max(lower_w, upper_w));
  if (min_w > 0) w = std::max(w, std::min(min_w, ow));
  w = std::clamp(w, 0, ow);

  int min_h = 0, nat_h = 0;
  gtk_widget_measure(node.widget, GTK_ORIENTATION_VERTICAL, w > 0 ? w : -1, &min_h, &nat_h, nullptr, nullptr);
  int h = (p.height >= 0) ? p.height : nat_h;
  int upper_h = avail_h;
  if (p.max_height >= 0) upper_h = std::min(upper_h, p.max_height);
  int lower_h = 0;
  if (p.min_height >= 0) lower_h = std::min(p.min_height, oh);
  upper_h = std::max(upper_h, lower_h);
  h = std::clamp(h, lower_h, std::max(lower_h, upper_h));
  if (min_h > 0) h = std::max(h, std::min(min_h, oh));
  h = std::clamp(h, 0, oh);

  const int ox = p.offset_x;
  const int oy = p.offset_y;
  int x = (ow - w) / 2 + ox;
  int y = mt + oy;

  auto place_relative_to_rect = [&](int ax, int ay, int aw, int ah) {
    auto align_x = [&]() -> int {
      switch (p.align) {
      case UiAlign::Start: return ax + ox;
      case UiAlign::Center: return ax + (aw - w) / 2 + ox;
      case UiAlign::End: return ax + aw - w + ox;
      }
      return ax + ox;
    };
    auto align_y = [&]() -> int {
      switch (p.align) {
      case UiAlign::Start: return ay + oy;
      case UiAlign::Center: return ay + (ah - h) / 2 + oy;
      case UiAlign::End: return ay + ah - h + oy;
      }
      return ay + oy;
    };
    switch (p.edge) {
    case UiEdge::Top:
      x = align_x();
      y = ay - h + oy;
      if (p.flip && y < mt && (ay + ah - oy + h <= oh - mb)) {
        y = ay + ah - oy;
      }
      break;
    case UiEdge::Bottom:
      x = align_x();
      y = ay + ah + oy;
      if (p.flip && y + h > oh - mb && (ay - oy - h >= mt)) {
        y = ay - oy - h;
      }
      break;
    case UiEdge::Left:
      x = ax - w + ox;
      y = align_y();
      if (p.flip && x < ml && (ax + aw - ox + w <= ow - mr)) {
        x = ax + aw - ox;
      }
      break;
    case UiEdge::Right:
      x = ax + aw + ox;
      y = align_y();
      if (p.flip && x + w > ow - mr) {
        int flipped_x = ax - ox - w;
        if (flipped_x >= ml || (ax - ml) >= (ow - mr - (ax + aw))) {
          x = flipped_x;
        }
      }
      break;
    case UiEdge::Center:
      x = ax + (aw - w) / 2 + ox;
      y = ay + (ah - h) / 2 + oy;
      break;
    }
  };

  switch (p.anchor) {
  case UiAnchorKind::Top:
    x = (ow - w) / 2 + ox;
    y = mt + oy;
    break;
  case UiAnchorKind::Bottom:
    x = (ow - w) / 2 + ox;
    y = oh - mb - h + oy;
    break;
  case UiAnchorKind::Left:
    x = ml + ox;
    y = (oh - h) / 2 + oy;
    break;
  case UiAnchorKind::Right:
    x = ow - mr - w + ox;
    y = (oh - h) / 2 + oy;
    break;
  case UiAnchorKind::Center:
    x = (ow - w) / 2 + ox;
    y = (oh - h) / 2 + oy;
    break;
  case UiAnchorKind::TopLeft:
    x = ml + ox;
    y = mt + oy;
    break;
  case UiAnchorKind::TopRight:
    x = ow - mr - w + ox;
    y = mt + oy;
    break;
  case UiAnchorKind::BottomLeft:
    x = ml + ox;
    y = oh - mb - h + oy;
    break;
  case UiAnchorKind::BottomRight:
    x = ow - mr - w + ox;
    y = oh - mb - h + oy;
    break;
  case UiAnchorKind::Point:
    if (p.has_x || p.has_y) {
      if (p.has_edge) {
        place_relative_to_rect(p.x, p.y, 0, 0);
      } else {
        x = p.x + ox;
        y = p.y + oy;
      }
    } else if (p.has_fallback) {
      x = p.fallback_x;
      y = oh - h - p.fallback_y_from_bottom;
    }
    break;
  case UiAnchorKind::Cursor: {
    int px = ow / 2;
    int py = oh / 2;
    if (window_ && root_overlay_) {
      if (GtkNative *nat = gtk_widget_get_native(window_)) {
        if (GdkSurface *surf = gtk_native_get_surface(nat)) {
          if (GdkDisplay *disp = gtk_widget_get_display(window_)) {
            if (GdkSeat *seat = gdk_display_get_default_seat(disp)) {
              if (GdkDevice *ptr = gdk_seat_get_pointer(seat)) {
                double sx = 0.0, sy = 0.0;
                if (gdk_surface_get_device_position(surf, ptr, &sx, &sy, nullptr)) {
                  double ox_off = 0.0, oy_off = 0.0;
                  gtk_native_get_surface_transform(nat, &ox_off, &oy_off);
                  graphene_point_t src = GRAPHENE_POINT_INIT(
                      static_cast<float>(sx - ox_off), static_cast<float>(sy - oy_off));
                  graphene_point_t dst{};
                  if (gtk_widget_compute_point(window_, root_overlay_, &src, &dst)) {
                    px = static_cast<int>(std::lround(dst.x));
                    py = static_cast<int>(std::lround(dst.y));
                  }
                }
              }
            }
          }
        }
      }
    }
    if (p.has_edge) {
      place_relative_to_rect(px, py, 0, 0);
    } else {
      x = px + ox;
      y = py + oy;
    }
    break;
  }
  case UiAnchorKind::Node: {
    bool resolved = false;
    int ax = 0, ay = 0, aw = 0, ah = 0;
    if (p.anchor_node != 0) {
      if (UiNode *target = UiNodeRegistry::instance().get(p.anchor_node)) {
        if (target->frame_id == id_ && target->widget) {
          if (target->region == UiRegion::Float && target->has_placement && depth < 4) {
            GdkRectangle tr{};
            if (compute_float_placement(*target, ow, oh, &tr, depth + 1)) {
              ax = tr.x;
              ay = tr.y;
              aw = tr.width;
              ah = tr.height;
              resolved = true;
            }
          } else if (root_overlay_) {
            graphene_rect_t tb{};
            if (gtk_widget_compute_bounds(target->widget, root_overlay_, &tb)) {
              ax = static_cast<int>(std::lround(tb.origin.x));
              ay = static_cast<int>(std::lround(tb.origin.y));
              aw = static_cast<int>(std::lround(tb.size.width));
              ah = static_cast<int>(std::lround(tb.size.height));
              resolved = true;
            } else if (target->widget == bottom_box_) {
              ax = 0;
              ay = oh;
              aw = ow;
              ah = 0;
              resolved = true;
            }
          }
        }
      }
    } else if (GtkWidget *aw_w = p.anchor_widget.lock()) {
      if (root_overlay_) {
        graphene_rect_t wb{};
        if (gtk_widget_compute_bounds(aw_w, root_overlay_, &wb)) {
          ax = static_cast<int>(std::lround(wb.origin.x));
          ay = static_cast<int>(std::lround(wb.origin.y));
          aw = static_cast<int>(std::lround(wb.size.width));
          ah = static_cast<int>(std::lround(wb.size.height));
          resolved = true;
        }
      }
      g_object_unref(aw_w);
    }

    if (resolved) {
      place_relative_to_rect(ax, ay, aw, ah);
    } else if (p.has_fallback) {
      x = p.fallback_x;
      y = oh - h - p.fallback_y_from_bottom;
    } else {
      x = (ow - w) / 2 + ox;
      y = oh - mb - h + oy;
    }
    break;
  }
  }

  const int min_x = std::min(ml, std::max(0, ow - w));
  const int max_x = std::max(min_x, ow - mr - w);
  const int min_y = std::min(mt, std::max(0, oh - h));
  const int max_y = std::max(min_y, oh - mb - h);
  x = std::clamp(x, min_x, max_x);
  y = std::clamp(y, min_y, max_y);

  alloc->x = x;
  alloc->y = y;
  alloc->width = w;
  alloc->height = h;
  node.last_rect = UiRect{x, y, w, h};
  return true;
}

void Frame::refresh_node_placement_rect(UiNode &node) {
  if (!node.has_placement || !node.widget || !gtk_widget_get_visible(node.widget)) return;
  int ow = root_overlay_ ? gtk_widget_get_width(root_overlay_) : 0;
  int oh = root_overlay_ ? gtk_widget_get_height(root_overlay_) : 0;
  if ((ow <= 0 || oh <= 0) && window_) {
    gtk_window_get_default_size(GTK_WINDOW(window_), &ow, &oh);
  }
  if (ow <= 0) ow = 1360;
  if (oh <= 0) oh = 860;
  GdkRectangle r{};
  compute_float_placement(node, ow, oh, &r, 0);
}

gboolean Frame::get_overlay_child_position(GtkOverlay *overlay, GtkWidget *widget, GdkRectangle *alloc,
                                           gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!self || self->closing_) return FALSE;
  if (self->popover_ && widget == self->popover_->widget()) {
    return self->popover_->compute_position(overlay, alloc) ? TRUE : FALSE;
  }
  if (UiNode *node = UiNodeRegistry::instance().find_by_widget(widget)) {
    if (node->frame_id == self->id_ && node->has_placement) {
      int ow = gtk_widget_get_width(GTK_WIDGET(overlay));
      int oh = gtk_widget_get_height(GTK_WIDGET(overlay));
      if (self->compute_float_placement(*node, ow, oh, alloc, 0)) {
        node->placement_dirty = false;
        return TRUE;
      }
      return FALSE;
    }
  }
  return FALSE;
}

void Frame::set_focused_pane(PaneId pid) {
  if (PaneNode *pn = panes_.find_pane(pid)) {
    focused_pane_ = pid;
    focused_node_ = 0;
    panes_.update_focus_styles(pid);
    if (pn->view_type == BufType::Repl && pn->view_widget) {
      // Focus the history view, not the entry, so global vim/SPC keymaps keep
      // receiving keys. The entry is focused explicitly (via repl/input/focus).
      if (GtkWidget *tv = lr_repl_view_text_view(pn->view_widget)) {
        if (GTK_IS_TEXT_VIEW(tv)) gtk_widget_grab_focus(tv);
      }
    }
    if (!overlay_ || !overlay_->is_open()) {
      App::instance().set_capture_mode(true);
      if (pn->view_type != BufType::Repl && pn->view_widget) { gtk_widget_grab_focus(pn->view_widget); }
    }
    App::instance().notify_pane_focused(pid);
  }
}

void Frame::set_focused_pane_from_entry(PaneId pid) {
  if (pid == 0 || pid == focused_pane_ || !panes_.find_pane(pid)) return;
  focused_pane_ = pid;
  panes_.update_focus_styles(pid);
  App::instance().notify_pane_focused(pid);
}

void Frame::set_title(const std::string &title) {
  if (window_) { gtk_window_set_title(GTK_WINDOW(window_), title.empty() ? "verso" : title.c_str()); }
  if (topbar_title_) { gtk_label_set_text(GTK_LABEL(topbar_title_), title.c_str()); }
}

void Frame::set_headerline(const std::string &book_title, const std::string &chapter_name) {
  set_title(book_title);
  if (topbar_chapter_) { gtk_label_set_text(GTK_LABEL(topbar_chapter_), chapter_name.c_str()); }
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
  if (header_wrap_) { gtk_widget_set_visible(header_wrap_, visible ? TRUE : FALSE); }
}

void Frame::set_modeline_visible(bool visible) {
  modeline_visible_ = visible;
  if (modeline_box_) { gtk_widget_set_visible(modeline_box_, visible ? TRUE : FALSE); }
  if (NodeId ml = named_node("modeline"); ml != 0) {
    if (UiNode *n = UiNodeRegistry::instance().get(ml);
        n && n->alive && n->widget && n->widget != modeline_box_) {
      gtk_widget_set_visible(n->widget, visible ? TRUE : FALSE);
    }
  }
  if (!in_modeline_shim_ && !is_closing() &&
      JanetVm::instance().is_ready() && JanetVm::instance().is_main_thread()) {
    struct ShimGuard {
      bool &flag;
      explicit ShimGuard(bool &f) : flag(f) { flag = true; }
      ~ShimGuard() { flag = false; }
    } guard(in_modeline_shim_);
    Janet argv[2] = {jhelp::make_id(id_), janet_wrap_boolean(visible ? 1 : 0)};
    JanetVm::instance().call_global("ui/layout/on-modeline-visible", 2, argv, nullptr);
  }
}

void Frame::set_modeline(const std::string &left, const std::string &center, const std::string &right, bool is_markup) {
  auto apply_lbl = [&](GtkWidget *lbl, const std::string &txt) {
    if (!lbl || !GTK_IS_LABEL(lbl)) return;
    if (is_markup) gtk_label_set_markup(GTK_LABEL(lbl), txt.c_str());
    else gtk_label_set_text(GTK_LABEL(lbl), txt.c_str());
  };
  apply_lbl(modeline_left_, left);
  apply_lbl(modeline_center_, center);
  apply_lbl(modeline_right_, right);

  if (!in_modeline_shim_ && !is_closing() &&
      JanetVm::instance().is_ready() && JanetVm::instance().is_main_thread()) {
    struct ShimGuard {
      bool &flag;
      explicit ShimGuard(bool &f) : flag(f) { flag = true; }
      ~ShimGuard() { flag = false; }
    } guard(in_modeline_shim_);
    Janet argv[5] = {
        jhelp::make_id(id_),
        jhelp::make_str(left),
        jhelp::make_str(center),
        jhelp::make_str(right),
        janet_wrap_boolean(is_markup ? 1 : 0),
    };
    JanetVm::instance().call_global("ui/layout/on-modeline-set", 5, argv, nullptr);
  }
}

void Frame::set_sidebar_width(int px) {
  sidebar_width_ = std::clamp(px, 180, 640);
  if (sidebar_box_) { gtk_widget_set_size_request(sidebar_box_, sidebar_width_, -1); }
}

void Frame::set_sidebar(const std::string &mode, const std::vector<SidebarItem> &items, int active_idx) {
  if (mode == "none") {
    if (sidebar_mode_ != "none") { clear_list_box(sidebar_list_); }
    sidebar_mode_ = "none";
    sidebar_items_.clear();
    sidebar_active_idx_ = -1;
    gtk_widget_set_visible(sidebar_box_, FALSE);
    return;
  }

  bool same_items = (mode == sidebar_mode_ && items.size() == sidebar_items_.size());
  if (same_items) {
    for (size_t i = 0; i < items.size(); ++i) {
      if (items[i].title != sidebar_items_[i].title || items[i].page != sidebar_items_[i].page ||
          items[i].depth != sidebar_items_[i].depth || items[i].meta != sidebar_items_[i].meta) {
        same_items = false;
        break;
      }
    }
  }

  if (same_items) {
    if (active_idx != sidebar_active_idx_) {
      if (active_idx >= 0 && active_idx < static_cast<int>(items.size())) {
        if (GtkListBoxRow *row = gtk_list_box_get_row_at_index( GTK_LIST_BOX(sidebar_list_), active_idx)) {
          gtk_list_box_select_row(GTK_LIST_BOX(sidebar_list_), row);
        }
      } else { gtk_list_box_unselect_all(GTK_LIST_BOX(sidebar_list_)); }
      sidebar_active_idx_ = active_idx;
    }
    gtk_widget_set_visible(sidebar_box_, TRUE);
    return;
  }

  sidebar_mode_ = mode;
  sidebar_items_ = items;
  sidebar_active_idx_ = active_idx;

  clear_list_box(sidebar_list_);

  gtk_label_set_text(GTK_LABEL(sidebar_header_), mode == "search" ? "SEARCH RESULTS" : "CONTENTS");
  for (const auto &it : items) {
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    gtk_widget_set_margin_start(row, it.depth * 16);

    GtkWidget *lbl = make_ellipsized_label(it.title.c_str(), 0.0f);
    gtk_widget_set_hexpand(lbl, TRUE);
    gtk_box_append(GTK_BOX(row), lbl);

    std::string meta = it.meta.empty() ? std::to_string(it.page) : it.meta;
    GtkWidget *pg = gtk_label_new(meta.c_str());
    gtk_widget_add_css_class(pg, "lr-sidebar-meta");
    gtk_box_append(GTK_BOX(row), pg);

    gtk_list_box_append(GTK_LIST_BOX(sidebar_list_), row);
  }

  if (active_idx >= 0 && active_idx < static_cast<int>(items.size())) {
    if (GtkListBoxRow *row = gtk_list_box_get_row_at_index( GTK_LIST_BOX(sidebar_list_), active_idx)) {
      gtk_list_box_select_row(GTK_LIST_BOX(sidebar_list_), row);
    }
  }
  gtk_widget_set_visible(sidebar_box_, TRUE);
}

std::shared_ptr<BufferModel> Frame::focused_repl_buffer() {
  if (PaneNode *pn = panes_.find_pane(focused_pane_)) {
    if (pn->view_type == BufType::Repl) {
      auto buf = App::instance().get_buffer(pn->buf_id);
      if (buf && buf->type == BufType::Repl) return buf;
    }
  }
  // A REPL pane may exist without being focused (e.g. output written from a
  // non-REPL pane); fall back to the first REPL pane in this frame.
  std::vector<PaneId> pids;
  panes_.collect_panes(pids);
  for (PaneId pid : pids) {
    PaneNode *pn = panes_.find_pane(pid);
    if (!pn || pn->view_type != BufType::Repl) continue;
    auto buf = App::instance().get_buffer(pn->buf_id);
    if (buf && buf->type == BufType::Repl) return buf;
  }
  return nullptr;
}

GtkWidget *Frame::active_repl_entry_widget() const {
  const PaneNode *pn = panes_.find_pane(focused_pane_);
  if (!pn || pn->view_type != BufType::Repl || !pn->view_widget) return nullptr;
  GtkWidget *entry = lr_repl_view_entry(pn->view_widget);
  if (entry && GTK_IS_ENTRY(entry) && gtk_widget_get_visible(entry)) return entry;
  return nullptr;
}

GtkWidget *Frame::active_repl_scroll_widget() const {
  const PaneNode *pn = panes_.find_pane(focused_pane_);
  if (!pn || pn->view_type != BufType::Repl || !pn->view_widget) return nullptr;
  GtkWidget *sw = lr_repl_view_scroll(pn->view_widget);
  if (sw && GTK_IS_SCROLLED_WINDOW(sw) && gtk_widget_get_visible(sw)) return sw;
  return nullptr;
}

namespace {

std::string format_audio_ms(int64_t ms) {
  int64_t total_sec = std::max<int64_t>(0, ms) / 1000;
  int64_t hrs = total_sec / 3600;
  int64_t mins = (total_sec % 3600) / 60;
  int64_t secs = total_sec % 60;
  char buf[32];
  if (hrs > 0) {
    std::snprintf(buf, sizeof(buf), "%lld:%02lld:%02lld", static_cast<long long>(hrs), static_cast<long long>(mins),
                  static_cast<long long>(secs));
  } else {
    std::snprintf(buf, sizeof(buf), "%02lld:%02lld", static_cast<long long>(mins), static_cast<long long>(secs));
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
  if (audio_scrubbing_) { audio_bar_state_.pos_ms = kept_pos; }
  audio_bar_visible_ = state.visible;
  if (audio_bar_) {
    gtk_widget_set_visible(audio_bar_, state.visible ? TRUE : FALSE);
    if (!state.title.empty()) { gtk_widget_set_tooltip_text(audio_bar_, state.title.c_str()); } else {
      gtk_widget_set_tooltip_text(audio_bar_, nullptr);
    }
  }
  if (audio_play_btn_) { gtk_button_set_label(GTK_BUTTON(audio_play_btn_), state.playing ? "⏸" : "▶"); }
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
      std::string col = parse_hex_color(state.speaker_color, parsed)
                            ? state.speaker_color
                            : "#5fafff";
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
  if (audio_seek_area_) { gtk_widget_queue_draw(audio_seek_area_); }
  if (state.visible) {
    if (UiNode *ab = UiNodeRegistry::instance().get(named_node("audio-bar"))) {
      ab->placement_dirty = true;
      refresh_node_placement_rect(*ab);
    }
  }
  if (root_overlay_) { gtk_widget_queue_allocate(root_overlay_); }
}

void Frame::set_audio_bar_action_cb(uint64_t cb_id) {
  if (audio_bar_cb_id_ != 0 && audio_bar_cb_id_ != cb_id) { MainCallbackStore::instance().erase(audio_bar_cb_id_); }
  audio_bar_cb_id_ = cb_id;
}

int Frame::audio_bar_height() const {
  if (!audio_bar_visible_ || !audio_bar_ || !gtk_widget_get_visible(audio_bar_)) { return 0; }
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
  if (emit_action) { invoke_audio_bar_action("seek-ms", janet_wrap_number(static_cast<double>(ms))); }
}

void Frame::draw_audio_seekbar(GtkDrawingArea * /*area*/, cairo_t *cr, int width, int height, gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  double track_h = 3.0;
  double track_y = (static_cast<double>(height) - track_h) * 0.5;
  cairo_set_source_rgba(cr, self->prog_track_.r, self->prog_track_.g, self->prog_track_.b, self->prog_track_.a);
  cairo_rectangle(cr, 0.0, track_y, static_cast<double>(width), track_h);
  cairo_fill(cr);

  double frac = 0.0;
  if (self->audio_bar_state_.duration_ms > 0) {
    frac = std::clamp(static_cast<double>(self->audio_bar_state_.pos_ms) /
                       static_cast<double>(self->audio_bar_state_.duration_ms), 0.0, 1.0);
  }
  double fill_w = frac * static_cast<double>(width);
  if (fill_w > 0.0) {
    cairo_set_source_rgba(cr, self->prog_fill_.r, self->prog_fill_.g, self->prog_fill_.b, self->prog_fill_.a);
    cairo_rectangle(cr, 0.0, track_y, fill_w, track_h);
    cairo_fill(cr);
  }
}

void Frame::on_audio_seek_pressed(GtkGestureClick * /*gesture*/, int /*n_press*/, double x, double /*y*/,
                                  gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  self->seek_audio_from_x(x, true);
}

void Frame::on_audio_seek_drag_begin(GtkGestureDrag * /*gesture*/, double start_x, double /*start_y*/,
                                     gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  self->audio_scrubbing_ = true;
  self->audio_drag_start_x_ = start_x;
}

void Frame::on_audio_seek_drag_update(GtkGestureDrag * /*gesture*/, double offset_x, double /*offset_y*/,
                                      gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!self->audio_scrubbing_) return;
  self->seek_audio_from_x(self->audio_drag_start_x_ + offset_x, false);
}

void Frame::on_audio_seek_drag_end(GtkGestureDrag * /*gesture*/, double offset_x, double /*offset_y*/,
                                   gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!self->audio_scrubbing_) return;
  self->audio_scrubbing_ = false;
  self->seek_audio_from_x(self->audio_drag_start_x_ + offset_x, true);
}

void Frame::on_audio_btn_clicked(GtkButton *btn, gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  const char *act = static_cast<const char *>( g_object_get_data(G_OBJECT(btn), "lr-audio-act"));
  self->invoke_audio_bar_action(act, janet_wrap_nil());
}

void Frame::scroll_repl_to_bottom() {
  auto buf = focused_repl_buffer();
  if (!buf) return;
  GtkTextBuffer *tb = repl_output_for_buffer(buf->id);
  if (!tb) return;
  GtkTextIter end;
  gtk_text_buffer_get_end_iter(tb, &end);
  GtkTextMark *mark = gtk_text_buffer_get_mark(tb, "lr-repl-end");
  if (!mark) { mark = gtk_text_buffer_create_mark(tb, "lr-repl-end", &end, FALSE); } else {
    gtk_text_buffer_move_mark(tb, mark, &end);
  }
  for (PaneId pid : buf->attached_panes) {
    PaneNode *pn = panes_.find_pane(pid);
    if (!pn || pn->view_type != BufType::Repl || !pn->view_widget) continue;
    GtkWidget *sw = lr_repl_view_scroll(pn->view_widget);
    GtkWidget *tv = lr_repl_view_text_view(pn->view_widget);
    if (tv && GTK_IS_TEXT_VIEW(tv)) { gtk_text_view_scroll_to_mark(GTK_TEXT_VIEW(tv), mark, 0.0, TRUE, 0.0, 1.0); }
    if (sw && GTK_IS_SCROLLED_WINDOW(sw)) {
      if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(sw))) {
        double upper = gtk_adjustment_get_upper(vadj);
        double page = gtk_adjustment_get_page_size(vadj);
        if (upper > page && page > 1.0) { set_adjustment_value_clamped(vadj, upper); }
      }
    }
  }
}

void Frame::scroll_repl_by(double dy) {
  if (GtkAdjustment *vadj = widget_vadjustment(active_repl_scroll_widget())) scroll_adjustment_by(vadj, dy);
}

void Frame::insert_repl_buffer_impl(const char *data, size_t len, bool is_markup) {
  auto buf = focused_repl_buffer();
  if (!window_ || !buf || !data || len == 0) return;
  GtkTextBuffer *tb = repl_output_for_buffer(buf->id);
  if (!tb) return;

  auto is_pinned = [](GtkWidget *sw) {
    if (!sw || !GTK_IS_SCROLLED_WINDOW(sw)) return false;
    GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(sw));
    if (!vadj) return true;
    double upper = gtk_adjustment_get_upper(vadj);
    double page = gtk_adjustment_get_page_size(vadj);
    return (upper <= page + 4.0) || (gtk_adjustment_get_value(vadj) >= adjustment_max_value(vadj) - 24.0);
  };
  bool pinned = true;
  bool any_view = false;
  for (PaneId pid : buf->attached_panes) {
    PaneNode *pn = panes_.find_pane(pid);
    if (!pn || pn->view_type != BufType::Repl || !pn->view_widget) continue;
    GtkWidget *sw = lr_repl_view_scroll(pn->view_widget);
    if (!sw || !GTK_IS_SCROLLED_WINDOW(sw)) continue;
    any_view = true;
    if (!is_pinned(sw)) pinned = false;
  }
  if (!any_view) pinned = true;

  GtkTextIter end;
  gtk_text_buffer_get_end_iter(tb, &end);
  if (is_markup) {
    std::string mk(data, len);
    gtk_text_buffer_insert_markup(tb, &end, mk.c_str(), static_cast<gint>(mk.size()));
  } else { gtk_text_buffer_insert(tb, &end, data, static_cast<gint>(len)); }

  if (pinned) { scroll_repl_to_bottom(); }
}

void Frame::append_repl_line(const std::string &line) {
  std::string text = line + "\n";
  insert_repl_buffer_impl(text.data(), text.size(), false);
}

void Frame::append_repl_markup(const std::string &markup) {
  insert_repl_buffer_impl(markup.data(), markup.size(), true);
}

void Frame::append_repl_raw(const std::string &text) { insert_repl_buffer_impl(text.data(), text.size(), false); }

void Frame::clear_repl_display() {
  auto buf = focused_repl_buffer();
  if (!buf) return;
  GtkTextBuffer *tb = repl_output_for_buffer(buf->id);
  if (!tb) return;
  gtk_text_buffer_set_text(tb, "", 0);
  GtkTextIter end;
  gtk_text_buffer_get_end_iter(tb, &end);
  GtkTextMark *mark = gtk_text_buffer_get_mark(tb, "lr-repl-end");
  if (!mark) { gtk_text_buffer_create_mark(tb, "lr-repl-end", &end, FALSE); } else {
    gtk_text_buffer_move_mark(tb, mark, &end);
  }
}

void Frame::scroll_completion_doc(double dy) {
  if (GtkAdjustment *vadj = widget_vadjustment(completion_doc_scroll_)) scroll_adjustment_by(vadj, dy);
}

double Frame::completion_doc_scroll_value() const {
  if (GtkAdjustment *vadj = widget_vadjustment(completion_doc_scroll_)) return gtk_adjustment_get_value(vadj);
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
  // Each weak ref must be released independently: either widget may have died
  // earlier, and its weak notify has already cleared that pointer. Leaving a
  // surviving weak notify registered would call back into a deleted tc.
  if (tc->box) { g_object_weak_unref(G_OBJECT(tc->box), toast_box_weak_notify, tc); }
  if (tc->toast) {
    g_object_weak_unref(G_OBJECT(tc->toast), toast_weak_notify, tc);
    if (tc->box && gtk_widget_get_parent(tc->toast) == tc->box) { gtk_box_remove(GTK_BOX(tc->box), tc->toast); }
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
  else if (level == "warn")
    gtk_widget_add_css_class(toast, "lr-toast-warn");
  else gtk_widget_add_css_class(toast, "lr-toast-info");

  gtk_widget_set_can_target(toast, gtk_widget_get_can_target(toast_box_));
  gtk_box_append(GTK_BOX(toast_box_), toast);
  int ms = std::max(500, timeout_ms);
  auto *cleanup = new ToastCleanup{toast_box_, toast};
  // Weak refs prevent UAF if the frame/widgets die before the timeout.
  g_object_weak_ref(G_OBJECT(toast_box_), toast_box_weak_notify, cleanup);
  g_object_weak_ref(G_OBJECT(toast), toast_weak_notify, cleanup);
  g_timeout_add(static_cast<guint>(ms), dismiss_toast_cb, cleanup);
}

void Frame::present_with_token(const std::string &activation_token) {
  if (!window_) return;
  if (!activation_token.empty()) { gtk_window_set_startup_id(GTK_WINDOW(window_), activation_token.c_str()); }
  gtk_window_present(GTK_WINDOW(window_));
}

void Frame::schedule_destroy_notification() {
  if (destroying_ || destroy_idle_id_ != 0) return;
  // Defer Frame teardown until GTK finishes emitting "destroy" for the widget
  // tree.
  destroy_idle_id_ = g_idle_add( [](gpointer data) -> gboolean {
        auto *frame = static_cast<Frame *>(data);
        frame->destroy_idle_id_ = 0;
        App::instance().on_frame_destroyed(frame->id_);
        return G_SOURCE_REMOVE;
      }, this);
}

void Frame::close_window() {
  if (closing_) return;
  closing_ = true;
  if (window_) {
    gtk_window_destroy(GTK_WINDOW(window_));
    window_ = nullptr;
  } else {
    // No widget to emit "destroy"; still defer so App cannot free us
    // synchronously.
    schedule_destroy_notification();
  }
}

std::string Frame::current_repl_token(int *out_start_pos) const {
  auto buf = const_cast<Frame *>(this)->focused_repl_buffer();
  GtkWidget *ew = active_repl_entry_widget();
  std::string s;
  int pos = 0;
  if (buf) {
    EditorModel::State st = buf->editor.state();
    s = st.text;
    pos = st.pos;
  } else if (ew) {
    const char *txt = gtk_editable_get_text(GTK_EDITABLE(ew));
    s = txt ? txt : "";
    pos = gtk_editable_get_position(GTK_EDITABLE(ew));
  }
  int char_len = static_cast<int>(g_utf8_strlen(s.c_str(), -1));
  pos = std::clamp(pos, 0, char_len);
  const char *cursor_byte = g_utf8_offset_to_pointer(s.c_str(), pos);
  size_t byte_pos = static_cast<size_t>(cursor_byte - s.c_str());

  // Walk bytes backward over symbol chars; report start in GTK char offsets.
  int start = pos;
  const char *begin = s.c_str();
  const char *p = begin + byte_pos;
  while (p > begin) {
    const char *prev = g_utf8_find_prev_char(begin, p);
    if (!prev) break;
    if (!is_sym_codepoint(g_utf8_get_char(prev))) break;
    --start;
    p = prev;
  }
  const char *start_byte_ptr = g_utf8_offset_to_pointer(s.c_str(), start);
  size_t start_byte = static_cast<size_t>(start_byte_ptr - s.c_str());
  if (out_start_pos)
    *out_start_pos = start;
  return s.substr(start_byte, byte_pos - start_byte);
}

void Frame::hide_completion() {
  completion_hovered_ = -1;
  if (completion_doc_popup_) gtk_widget_set_visible(completion_doc_popup_, FALSE);
  if (UiNode *comp = UiNodeRegistry::instance().get(named_node("completion"))) {
    comp->placement.anchor_widget.clear();
  }
  if (!completion_visible_) return;
  completion_visible_ = false;
  completion_items_.clear();
  completion_selected_ = -1;
  gtk_widget_set_visible(completion_popup_, FALSE);
}

void Frame::update_completion_completions() {
  std::string prefix = current_repl_token();
  if (prefix.size() < 2) {
    hide_completion();
    return;
  }

  auto &vm = JanetVm::instance();
  if (!vm.env()) return;
  Janet out = janet_wrap_nil();
  if (!call_vm_global("repl/complete", &out, jhelp::make_str(prefix))) {
    hide_completion();
    return;
  }

  completion_items_.clear();
  const Janet *arr = nullptr;
  int32_t len = 0;
  if (janet_indexed_view(out, &arr, &len)) {
    int lim = std::min<int>(len, 16);
    for (int i = 0; i < lim; ++i) {
      CompletionItem ci;
      if (janet_checktype(arr[i], JANET_STRING)) { ci.sym = jhelp::to_std_string(arr[i]); } else {
        ci.sym = jhelp::opt_string_field(arr[i], "sym").value_or("");
        ci.kind = jhelp::opt_string_field(arr[i], "kind").value_or("");
        ci.doc = jhelp::opt_string_field(arr[i], "doc").value_or("");
      }
      if (!ci.sym.empty()) completion_items_.push_back(std::move(ci));
    }
  }

  clear_list_box(completion_list_);
  if (completion_items_.empty()) {
    hide_completion();
    return;
  }

  for (const auto &it : completion_items_) {
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    GtkWidget *sym = make_ellipsized_label(it.sym.c_str(), 0.0f, "lr-completion-sym");
    gtk_label_set_width_chars(GTK_LABEL(sym), 26);
    gtk_widget_set_hexpand(sym, TRUE);
    gtk_box_append(GTK_BOX(row), sym);
    gtk_list_box_append(GTK_LIST_BOX(completion_list_), row);
  }

  completion_hovered_ = -1;
  if (completion_doc_popup_) gtk_widget_set_visible(completion_doc_popup_, FALSE);
  completion_selected_ = 0;
  if (GtkListBoxRow *r = gtk_list_box_get_row_at_index(GTK_LIST_BOX(completion_list_), 0)) {
    gtk_list_box_select_row(GTK_LIST_BOX(completion_list_), r);
  }
  completion_visible_ = true;
  gtk_widget_set_visible(completion_popup_, TRUE);
  if (UiNode *comp = UiNodeRegistry::instance().get(named_node("completion"))) {
    comp->placement.anchor = UiAnchorKind::Node;
    comp->placement.anchor_node = 0;
    comp->placement.anchor_widget.set(active_repl_entry_widget());
    comp->has_placement = true;
    comp->placement_dirty = true;
    refresh_node_placement_rect(*comp);
  }
  update_completion_doc_popup(0);
  if (GtkAdjustment *vadj = widget_vadjustment(completion_scroll_)) scroll_adjustment_to_start(vadj);
  gtk_widget_queue_allocate(root_overlay_);
}

void Frame::move_completion_selection(int delta) {
  if (!completion_visible_ || completion_items_.empty()) return;
  int n = static_cast<int>(completion_items_.size());
  completion_selected_ = (completion_selected_ + delta + n) % n;
  update_completion_doc_popup(completion_selected_);
  if (GtkListBoxRow *r = gtk_list_box_get_row_at_index( GTK_LIST_BOX(completion_list_), completion_selected_)) {
    gtk_list_box_select_row(GTK_LIST_BOX(completion_list_), r);
    if (GtkAdjustment *vadj = widget_vadjustment(completion_scroll_)) {
      double page = gtk_adjustment_get_page_size(vadj);
      double upper = gtk_adjustment_get_upper(vadj);
      graphene_rect_t b{};
      if (page > 1.0 && gtk_widget_compute_bounds(GTK_WIDGET(r), completion_list_, &b) && b.size.height > 0.0f) {
        ensure_adjustment_visible(vadj, b.origin.y, b.size.height);
      } else if (upper > page && n > 0) {
        double val = gtk_adjustment_get_value(vadj);
        double row_h = upper / static_cast<double>(n);
        double ry = static_cast<double>(completion_selected_) * row_h;
        if (ry < val) { set_adjustment_value_clamped(vadj, ry); } else if (ry + row_h > val + page) {
          set_adjustment_value_clamped(vadj, ry + row_h - page);
        }
      }
    }
  }
}

void Frame::accept_completion_selection() {
  if (!completion_visible_ || completion_selected_ < 0 ||
      completion_selected_ >= static_cast<int>(completion_items_.size()))
    return;
  auto buf = focused_repl_buffer();
  if (!buf || !active_repl_entry_widget()) return;
  const std::string sym = completion_items_[static_cast<size_t>(completion_selected_)].sym;
  int start = 0;
  current_repl_token(&start);
  std::string s = buf->editor.text();
  int char_len = static_cast<int>(g_utf8_strlen(s.c_str(), -1));
  int pos = std::clamp(buf->editor.state().pos, start, char_len);
  const char *start_ptr = g_utf8_offset_to_pointer(s.c_str(), start);
  const char *pos_ptr = g_utf8_offset_to_pointer(s.c_str(), pos);
  size_t start_byte = static_cast<size_t>(start_ptr - s.c_str());
  size_t pos_byte = static_cast<size_t>(pos_ptr - s.c_str());

  std::string next = s.substr(0, start_byte) + sym + s.substr(pos_byte);
  int new_cursor = start + static_cast<int>(g_utf8_strlen(sym.c_str(), -1));
  buf->editor.set_text(next, new_cursor);
  hide_completion();
}

void Frame::on_completion_row_activated(GtkListBox * /*box*/, GtkListBoxRow *row, gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!row) return;
  self->completion_selected_ = gtk_list_box_row_get_index(row);
  self->accept_completion_selection();
}

bool Frame::update_completion_doc_popup(int idx) {
  if (!completion_visible_ || !completion_doc_popup_) return false;
  completion_hovered_ = idx;
  if (idx < 0 || idx >= static_cast<int>(completion_items_.size())) {
    gtk_widget_set_visible(completion_doc_popup_, FALSE);
    return false;
  }
  const auto &it = completion_items_[static_cast<size_t>(idx)];
  if (it.doc.empty() && it.kind.empty()) {
    gtk_widget_set_visible(completion_doc_popup_, FALSE);
    return false;
  }
  std::string title = it.sym;
  if (!it.kind.empty()) title += "  [" + it.kind + "]";
  gtk_label_set_text(GTK_LABEL(completion_doc_title_), title.c_str());
  if (!it.doc.empty()) {
    gtk_label_set_text(GTK_LABEL(completion_doc_body_), it.doc.c_str());
    if (completion_doc_scroll_) gtk_widget_set_visible(completion_doc_scroll_, TRUE);
    gtk_widget_set_visible(completion_doc_body_, TRUE);
  } else {
    gtk_label_set_text(GTK_LABEL(completion_doc_body_), "");
    if (completion_doc_scroll_) gtk_widget_set_visible(completion_doc_scroll_, FALSE);
    gtk_widget_set_visible(completion_doc_body_, FALSE);
  }
  if (GtkAdjustment *vadj = widget_vadjustment(completion_doc_scroll_)) scroll_adjustment_to_start(vadj);
  gtk_widget_set_visible(completion_doc_popup_, TRUE);
  if (UiNode *doc_node = UiNodeRegistry::instance().get(named_node("completion-doc"))) {
    doc_node->placement_dirty = true;
    refresh_node_placement_rect(*doc_node);
  }
  gtk_widget_queue_allocate(root_overlay_);
  return true;
}

void Frame::on_completion_motion(GtkEventControllerMotion * /*ctrl*/, double /*x*/, double y, gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!self || !self->completion_visible_ || !self->completion_doc_popup_) return;
  GtkListBoxRow *row = gtk_list_box_get_row_at_y( GTK_LIST_BOX(self->completion_list_), static_cast<int>(y));
  int idx = row ? gtk_list_box_row_get_index(row) : -1;
  if (idx == self->completion_hovered_) return;
  self->update_completion_doc_popup(idx);
}

bool Frame::is_completion_doc_visible() const {
  return completion_visible_ && completion_doc_popup_ && gtk_widget_get_visible(completion_doc_popup_);
}

GtkWidget *Frame::ensure_repl_entry_for_sim() {
  if (GtkWidget *ew = active_repl_entry_widget()) return ew;
  call_vm_global("repl/toggle", nullptr, jhelp::make_id(id_));
  return active_repl_entry_widget();
}

bool Frame::simulate_repl_text(const std::string &text) {
  GtkWidget *ew = ensure_repl_entry_for_sim();
  if (!ew) return false;
  auto buf = focused_repl_buffer();
  if (!buf) return false;
  buf->editor.set_text(text);
  update_completion_completions();
  return true;
}

bool Frame::simulate_repl_eval(const std::string &code) {
  GtkWidget *ew = ensure_repl_entry_for_sim();
  if (!ew) return false;
  auto buf = focused_repl_buffer();
  if (!buf) return false;
  hide_completion();
  buf->editor.set_text(code);
  repl_entry_activate(GTK_ENTRY(ew), buf->id);
  return true;
}

void Frame::clear_repl_transcript() {
  auto buf = focused_repl_buffer();
  clear_repl_display();
  if (buf) buf->editor.set_text("");
  hide_completion();
}

std::string Frame::repl_transcript_text() const {
  auto buf = const_cast<Frame *>(this)->focused_repl_buffer();
  if (!buf || !buf->repl_output) return {};
  GtkTextIter start, end;
  gtk_text_buffer_get_start_iter(buf->repl_output, &start);
  gtk_text_buffer_get_end_iter(buf->repl_output, &end);
  char *txt = gtk_text_buffer_get_text(buf->repl_output, &start, &end, FALSE);
  std::string out = txt ? txt : "";
  if (txt) g_free(txt);
  return out;
}

double Frame::repl_scroll_value() const {
  if (GtkAdjustment *vadj = widget_vadjustment(active_repl_scroll_widget())) return gtk_adjustment_get_value(vadj);
  return 0.0;
}

double Frame::completion_scroll_value() const {
  if (GtkAdjustment *vadj = widget_vadjustment(completion_scroll_)) return gtk_adjustment_get_value(vadj);
  return 0.0;
}

bool Frame::simulate_completion_hover(int idx) { return update_completion_doc_popup(idx); }

void Frame::on_completion_leave(GtkEventControllerMotion * /*ctrl*/, gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!self) return;
  self->completion_hovered_ = -1;
  if (self->completion_doc_popup_) { gtk_widget_set_visible(self->completion_doc_popup_, FALSE); }
}

gboolean Frame::on_close_request(GtkWindow * /*win*/, gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!self || self->closing_) return FALSE;
  // Do NOT free the Frame: child "destroy" handlers still hold `self`; teardown
  // is deferred.
  self->closing_ = true;
  return FALSE;
}

void Frame::on_window_destroy(GtkWidget * /*widget*/, gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!self || self->destroying_ || self->destroy_idle_id_ != 0) return;
  self->closing_ = true;
  self->window_ = nullptr;
  self->schedule_destroy_notification();
}

void Frame::on_is_active_notify(GObject *obj, GParamSpec * /*pspec*/, gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (gtk_window_is_active(GTK_WINDOW(obj))) { App::instance().set_current_frame(self->id_); }
}

void Frame::on_focus_widget_notify(GObject * /*obj*/, GParamSpec * /*pspec*/, gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!self || self->is_closing() || !self->window_) return;
  GtkWidget *fw = gtk_window_get_focus(GTK_WINDOW(self->window_));
  self->focused_node_ = self->node_from_focus_widget(fw);
}

void Frame::on_window_size_notify(GObject * /*obj*/, GParamSpec * /*pspec*/, gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!self || self->closing_ || self->size_notify_idle_id_ != 0) return;
  // Both default-width and default-height feed this handler; coalesce them
  // into one redraw instead of paying for a full pane repaint twice.
  self->size_notify_idle_id_ = g_idle_add( [](gpointer data) -> gboolean {
        auto *frame = static_cast<Frame *>(data);
        frame->size_notify_idle_id_ = 0;
        if (frame->closing_) return G_SOURCE_REMOVE;
        if (frame->root_overlay_) gtk_widget_queue_allocate(frame->root_overlay_);
        if (frame->main_vbox_) gtk_widget_queue_allocate(frame->main_vbox_);
        frame->panes_.redraw_all();
        int w = 0, h = 0;
        if (frame->window_) {
          gtk_window_get_default_size(GTK_WINDOW(frame->window_), &w, &h);
          if (w <= 0) w = gtk_widget_get_width(frame->window_);
          if (h <= 0) h = gtk_widget_get_height(frame->window_);
        }
        if (w > 0 && h > 0 && (w != frame->last_reported_w_ || h != frame->last_reported_h_)) {
          frame->last_reported_w_ = w;
          frame->last_reported_h_ = h;
          App::instance().fire_hook("on-frame-resize", jhelp::make_id(frame->id_), w, h);
        }
        return G_SOURCE_REMOVE;
      }, self);
}

gboolean Frame::on_key_pressed(GtkEventControllerKey * /*ctrl*/, guint keyval, guint /*keycode*/, GdkModifierType state,
                               gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!self || self->closing_) return FALSE;

  // The single key entry point. C++ only names the key and describes focus;
  // every key-to-command decision lives in Janet's (input/handle ctx).
  // Overlays keep their historical Shift-encoded names (S-TAB, C-S-n, ...)
  // so the existing overlay keymaps still match; everything else uses the
  // canonical normalize_key_event spelling.
  const bool overlay_for_key = self->overlay_ && self->overlay_->is_open();
  const std::string key_str = overlay_for_key
                                  ? normalize_overlay_key_event(keyval, state)
                                  : normalize_key_event(keyval, state);
  if (key_str.empty()) return FALSE;

  // Observational only: observers cannot consume or alter key dispatch.
  App::instance().fire_hook("on-key-raw", jhelp::make_id(self->id_), key_str);

  PaneId pid = self->focused_pane_;
  BufId bid = 0;
  const char *view_kw = "text";
  if (PaneNode *pn = self->panes_.find_pane(pid)) {
    bid = pn->buf_id;
    switch (pn->view_type) {
    case BufType::Document: view_kw = "document"; break;
    case BufType::Canvas:   view_kw = "canvas";   break;
    case BufType::List:     view_kw = "list";     break;
    case BufType::Grid:     view_kw = "grid";     break;
    case BufType::Text:     view_kw = "text";     break;
    case BufType::Repl:     view_kw = "repl";     break;
    }
  }

  const bool overlay_open = overlay_for_key;
  NodeId modal_id = self->active_modal_node();
  NodeId fnid = self->focused_node_id();
  std::vector<NodeId> node_path = self->focused_node_path();
  if (modal_id != 0 && std::find(node_path.begin(), node_path.end(), modal_id) == node_path.end()) {
    fnid = modal_id;
    node_path.clear();
    node_path.push_back(modal_id);
  }
  const uint32_t gdk_mods = static_cast<uint32_t>(state);
  JanetTable *mods_tbl = janet_table(4);
  janet_table_put(mods_tbl, janet_ckeywordv("ctrl"), janet_wrap_boolean((gdk_mods & GDK_CONTROL_MASK) != 0));
  janet_table_put(mods_tbl, janet_ckeywordv("shift"), janet_wrap_boolean((gdk_mods & GDK_SHIFT_MASK) != 0));
  janet_table_put(mods_tbl, janet_ckeywordv("alt"), janet_wrap_boolean((gdk_mods & GDK_ALT_MASK) != 0));
  janet_table_put(mods_tbl, janet_ckeywordv("super"),
                  janet_wrap_boolean((gdk_mods & (GDK_SUPER_MASK | GDK_META_MASK)) != 0));

  JanetTable *ctx = janet_table(14);
  janet_table_put(ctx, janet_ckeywordv("frame"), jhelp::make_id(self->id_));
  janet_table_put(ctx, janet_ckeywordv("pane"), jhelp::make_id(pid));
  janet_table_put(ctx, janet_ckeywordv("buf"), jhelp::make_id(bid));
  janet_table_put(ctx, janet_ckeywordv("view"), janet_ckeywordv(view_kw));
  janet_table_put(ctx, janet_ckeywordv("key"), jhelp::make_str(key_str));
  janet_table_put(ctx, janet_ckeywordv("capture?"), janet_wrap_boolean(App::instance().is_capture_mode() ? 1 : 0));
  janet_table_put(ctx, janet_ckeywordv("overlay?"), janet_wrap_boolean(overlay_open ? 1 : 0));
  janet_table_put(ctx, janet_ckeywordv("overlay-mode"), overlay_open ? janet_ckeywordv(self->overlay_->mode_keyword())
                               : janet_wrap_nil());
  janet_table_put(ctx, janet_ckeywordv("node"), fnid != 0 ? jhelp::make_id(fnid) : janet_wrap_nil());
  janet_table_put(ctx, janet_ckeywordv("node-path"), jhelp::make_id_array(node_path));
  janet_table_put(ctx, janet_ckeywordv("modal"), modal_id != 0 ? jhelp::make_id(modal_id) : janet_wrap_nil());
  janet_table_put(ctx, janet_ckeywordv("mods"), janet_wrap_table(mods_tbl));

  Janet result = janet_wrap_nil();
  if (!call_vm_global("input/handle", &result, janet_wrap_table(ctx))) return FALSE;

  // Janet's result may carry BOTH :consumed true and :insert (its insert-any
  // handler does), so apply the insert first; :consumed only means "handled"
  // when there is no text to insert.
  if (auto insert = jhelp::opt_string_field(result, "insert")) {
    if (self->insert_into_focused_input(*insert)) return TRUE;
    // No editable target (e.g. a Document/Canvas/List view). Janet's insert
    // handlers set :forward false because they expect the insert to consume
    // the key; once it cannot be applied the key must still be forwarded to
    // GTK/IME instead of being swallowed with no visible effect.
    return FALSE;
  }
  // An explicit :forward wins: the dispatcher asked the widget to receive
  // this key (also the default when nothing was consumed).
  if (janet_truthy(jhelp::opt_field(result, "forward"))) return FALSE;
  if (janet_truthy(jhelp::opt_field(result, "consumed"))) return TRUE;
  // Unconsumed: let GTK/IME deliver printable input to the focused widget.
  return FALSE;
}

bool Frame::insert_into_focused_input(const std::string &text) {
  if (text.empty()) return false;
  if (NodeId fnid = focused_node_id(); fnid != 0) {
    UiNode *fn = UiNodeRegistry::instance().get(fnid);
    if (fn && !fn->builtin && fn->widget && GTK_IS_EDITABLE(fn->widget) &&
        gtk_editable_get_editable(GTK_EDITABLE(fn->widget))) {
      int pos = gtk_editable_get_position(GTK_EDITABLE(fn->widget));
      gtk_editable_insert_text(GTK_EDITABLE(fn->widget), text.data(), static_cast<int>(text.size()), &pos);
      gtk_editable_set_position(GTK_EDITABLE(fn->widget), pos);
      return true;
    }
  }
  if (overlay_ && overlay_->is_open()) {
    EditorModel &ed = overlay_->editor();
    ed.insert(text);
    return true;
  }
  if (PaneNode *pn = panes_.find_pane(focused_pane_)) {
    if (pn->view_type == BufType::Repl) {
      auto buf = App::instance().get_buffer(pn->buf_id);
      if (buf) {
        buf->editor.insert(text);
        return true;
      }
    }
    if (pn->view_type == BufType::Text) {
      auto buf = App::instance().get_buffer(pn->buf_id);
      if (buf && buf->text_buffer) {
        GtkTextIter at;
        GtkTextMark *mark = gtk_text_buffer_get_mark(buf->text_buffer, "insert");
        if (mark) { gtk_text_buffer_get_iter_at_mark(buf->text_buffer, &at, mark); } else {
          gtk_text_buffer_get_end_iter(buf->text_buffer, &at);
        }
        gtk_text_buffer_insert(buf->text_buffer, &at, text.data(), static_cast<gint>(text.size()));
        return true;
      }
    }
  }
  return false;
}

void Frame::on_right_click_pressed(GtkGestureClick *gesture, int /*n_press*/, double x, double y,
                                   gpointer user_data) {
  auto *self = static_cast<Frame *>(user_data);
  if (!self) return;
  if (self->root_overlay_) {
    GtkWidget *picked = gtk_widget_pick(GTK_WIDGET(self->root_overlay_), x, y, GTK_PICK_DEFAULT);
    if (picked && UiNodeRegistry::instance().has_ancestor_event(picked, UI_EV_CONTEXT_MENU)) {
      return;
    }
  }
  if (self->handle_cancel_action()) { gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED); }
}

bool Frame::handle_cancel_action() {
  bool did_cancel = false;
  if (popover_ && popover_->is_visible()) {
    popover_->hide();
    did_cancel = true;
  }
  if (overlay_ && overlay_->is_open()) {
    if (overlay_->mode() == OverlayMode::WhichKey) {
      call_vm_global("dispatch-key", nullptr, jhelp::make_id(id_), jhelp::make_str("ESC"));
      return true;
    }
    overlay_->close(true);
    return true;
  }
  if (completion_visible_) {
    hide_completion();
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
  if (call_vm_global("dispatch-key", nullptr, jhelp::make_id(id_), jhelp::make_str("ESC"))) return true;
  return did_cancel;
}

bool Frame::simulate_key_str(const std::string &key_str) {
  guint keyval = 0;
  GdkModifierType state = static_cast<GdkModifierType>(0);
  if (!parse_key_str(key_str, keyval, state)) { return false; }
  // Simulation feeds the very same window-level router as a real key press;
  // there is no separate REPL/overlay key controller any more.
  return on_key_pressed(nullptr, keyval, 0, state, this) == TRUE;
}

namespace {

// Nested main-loop iteration below must never re-enter the screenshot path.
bool &screenshot_in_progress() {
  static bool active = false;
  return active;
}

struct GObjectRefGuard {
  explicit GObjectRefGuard(GtkWidget *w) : ptr(w) { if (ptr) g_object_ref(ptr); }
  ~GObjectRefGuard() { if (ptr) g_object_unref(ptr); }
  GObjectRefGuard(const GObjectRefGuard &) = delete;
  GObjectRefGuard &operator=(const GObjectRefGuard &) = delete;
  GtkWidget *ptr = nullptr;
};

} // namespace

bool Frame::save_screenshot(const std::string &out_png_path) {
  if (screenshot_in_progress()) return false;
  screenshot_in_progress() = true;
  struct ResetGuard {
    ~ResetGuard() { screenshot_in_progress() = false; }
  } reset_guard;

  GtkWidget *window = window_;
  if (!window || out_png_path.empty()) return false;
  std::error_code ec;
  auto parent = std::filesystem::path(out_png_path).parent_path();
  if (!parent.empty()) { std::filesystem::create_directories(parent, ec); }

  // Take local refs before nested main-loop iteration can destroy this Frame;
  // after the loop only these locals (never `this`) are touched.
  GObjectRefGuard window_ref(window);
  GtkWidget *target = root_overlay_ ? root_overlay_ : window;
  GObjectRefGuard target_ref(target != window ? target : nullptr);
  for (int i = 0; i < 16 && g_main_context_pending(nullptr); ++i) { g_main_context_iteration(nullptr, FALSE); }
  if (!GTK_IS_WIDGET(window) || !GTK_IS_WIDGET(target)) return false;

  int w = gtk_widget_get_width(target);
  int h = gtk_widget_get_height(target);
  if (w <= 0 || h <= 0) {
    target = window;
    w = gtk_widget_get_width(window);
    h = gtk_widget_get_height(window);
  }
  if (w <= 0 || h <= 0) return false;

  GtkNative *native = gtk_widget_get_native(window);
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

void Frame::repl_entry_changed(BufId bid) {
  auto buf = App::instance().get_buffer(bid);
  if (!buf) return;
  // EditorModel is already synced from the entry by the REPL view.
  update_completion_completions();
}

void Frame::repl_entry_activate(GtkEntry *entry, BufId bid) {
  if (!entry) return;
  auto buf = App::instance().get_buffer(bid);
  if (!buf || buf->type != BufType::Repl) return;
  EditorModel &ed = buf->editor;
  if (completion_visible_) {
    accept_completion_selection();
    return;
  }
  std::string code = ed.text();
  bool only_ws = std::all_of(code.begin(), code.end(), [](unsigned char c) {
    return std::isspace(c) != 0;
  });
  if (only_ws) return;

  // The command is recorded once by `repl/record-command` in the canonical
  // history service; the editor keeps only its in-flight draft.
  append_repl_raw("> " + code + "\n");
  ed.set_text("");

  auto &vm = JanetVm::instance();
  call_vm_global("repl/record-command", nullptr, jhelp::make_str(code));
  if (vm.env()) {
    // Keep the resolve/function check here: a failing eval-line call must not
    // fall through to the C++ evaluator and run the same code twice.
    Janet eval_fn = janet_wrap_nil();
    if (janet_resolve(vm.env(), janet_csymbol("repl/eval-line"), &eval_fn) != JANET_BINDING_NONE &&
        janet_checktype(eval_fn, JANET_FUNCTION)) {
      Janet argv[2] = {jhelp::make_id(id_), jhelp::make_str(code)};
      vm.pcall(janet_unwrap_function(eval_fn), 2, argv);
      return;
    }
  }

  Janet out = janet_wrap_nil();
  std::string err;
  if (vm.eval_string(code, "<repl>", &out, &err, /*report=*/false)) {
    append_repl_line("[OK] " + vm.format_value(out));
  } else { append_repl_line("[ERR] " + err); }
}

void Frame::exit_repl_input() {
  // Escape/C-g dismiss only the suggestion; the REPL pane stays open.
  hide_completion();
  App::instance().set_capture_mode(true);
  if (PaneNode *pn = panes_.find_pane(focused_pane_)) {
    if (GtkWidget *tv = lr_repl_view_text_view(pn->view_widget)) {
      if (GTK_IS_TEXT_VIEW(tv)) gtk_widget_grab_focus(tv);
    }
  }
}

bool Frame::focus_repl_input() {
  GtkWidget *ew = active_repl_entry_widget();
  if (!ew || !gtk_widget_get_visible(ew)) return false;
  focused_node_ = 0;
  App::instance().set_capture_mode(false);
  gtk_widget_grab_focus(ew);
  return true;
}

void Frame::repl_exit_input() { exit_repl_input(); }

void Frame::repl_cursor_move(int delta) {
  auto buf = focused_repl_buffer();
  if (!buf) return;
  EditorModel::State st = buf->editor.state();
  buf->editor.set_cursor(st.pos + delta);
}

int Frame::repl_cursor_pos() const {
  auto buf = const_cast<Frame *>(this)->focused_repl_buffer();
  return buf ? buf->editor.state().pos : 0;
}

int Frame::repl_cursor_len() const {
  auto buf = const_cast<Frame *>(this)->focused_repl_buffer();
  return buf ? buf->editor.state().len : 0;
}

std::string Frame::repl_entry_text() const {
  auto buf = const_cast<Frame *>(this)->focused_repl_buffer();
  return buf ? buf->editor.text() : std::string();
}

GtkWidget *Frame::region_container(UiRegion r) const {
  switch (r) {
  case UiRegion::Top: return top_box_;
  case UiRegion::Bottom: return bottom_box_;
  case UiRegion::Left: return left_box_;
  case UiRegion::Right: return right_box_;
  case UiRegion::Center: return center_box_;
  case UiRegion::Float: return root_overlay_;
  case UiRegion::None: return nullptr;
  }
  return nullptr;
}

NodeId Frame::named_node(const std::string &name) const {
  auto it = named_nodes_.find(name);
  return it == named_nodes_.end() ? 0 : it->second;
}

void Frame::set_named_node(const std::string &name, NodeId id) {
  if (name.empty()) return;
  if (id == 0) named_nodes_.erase(name);
  else named_nodes_[name] = id;
}

std::vector<NodeId> Frame::region_get(UiRegion r) const {
  auto it = region_nodes_.find(r);
  if (it == region_nodes_.end()) return {};
  std::vector<NodeId> out;
  out.reserve(it->second.size());
  const auto &reg = UiNodeRegistry::instance();
  for (NodeId nid : it->second) {
    if (reg.alive(nid)) out.push_back(nid);
  }
  return out;
}

void Frame::detach_from_region(NodeId id) {
  pop_modal_if_present(id);
  for (NodeId cur = focused_node_; cur != 0;) {
    if (cur == id) {
      focused_node_ = 0;
      break;
    }
    cur = UiNodeRegistry::instance().parent_of(cur);
  }
  for (auto &[reg_key, vec] : region_nodes_) {
    (void)reg_key;
    vec.erase(std::remove(vec.begin(), vec.end(), id), vec.end());
  }
  if (UiNode *n = UiNodeRegistry::instance().get(id)) {
    n->region = UiRegion::None;
    detach_widget_from_gtk_parent(n->widget);
  }
}

void Frame::reorder_float_siblings() {
  if (is_closing() || !root_overlay_ || !GTK_IS_OVERLAY(root_overlay_)) return;
  auto it = region_nodes_.find(UiRegion::Float);
  if (it == region_nodes_.end() || it->second.empty()) return;

  auto &reg = UiNodeRegistry::instance();
  std::vector<NodeId> sorted;
  sorted.reserve(it->second.size());
  for (NodeId nid : it->second) {
    UiNode *n = reg.get(nid);
    if (n && n->widget && gtk_widget_get_parent(n->widget) == root_overlay_) {
      sorted.push_back(nid);
    }
  }
  std::stable_sort(sorted.begin(), sorted.end(), [&](NodeId a, NodeId b) {
    const UiNode *na = reg.get(a);
    const UiNode *nb = reg.get(b);
    int za = na ? na->placement.z : 0;
    int zb = nb ? nb->placement.z : 0;
    if (za != zb) return za < zb;
    uint64_t oa = na ? na->float_order : 0;
    uint64_t ob = nb ? nb->float_order : 0;
    return oa < ob;
  });

  GtkWidget *after = main_vbox_;
  for (NodeId nid : sorted) {
    UiNode *n = reg.get(nid);
    if (!n || !n->widget || gtk_widget_get_parent(n->widget) != root_overlay_) continue;
    if (gtk_widget_get_prev_sibling(n->widget) != after) {
      gtk_widget_insert_after(n->widget, root_overlay_, after);
    }
    after = n->widget;
  }
  it->second = std::move(sorted);
}

bool Frame::region_set(UiRegion r, const std::vector<NodeId> &nodes) {
  if (is_closing() || r == UiRegion::None) return false;
  auto &reg = UiNodeRegistry::instance();

  std::unordered_set<NodeId> seen;
  for (NodeId nid : nodes) {
    UiNode *n = reg.get(nid);
    if (!n || !n->alive || !n->widget) {
      throw std::runtime_error("ui/region/set: node is not alive");
    }
    if (n->frame_id != id_) {
      throw std::runtime_error("ui/region/set: cross-frame node rejected");
    }
    if (!seen.insert(nid).second) {
      throw std::runtime_error("ui/region/set: duplicate node in region");
    }
  }

  GtkWidget *container = region_container(r);
  if (r != UiRegion::Float && (!container || !GTK_IS_BOX(container))) return false;
  if (r == UiRegion::Float && (!root_overlay_ || !GTK_IS_OVERLAY(root_overlay_))) return false;

  std::vector<NodeId> old_nodes = region_nodes_[r];
  region_nodes_[r].clear();
  for (NodeId old_id : old_nodes) {
    if (UiNode *on = reg.get(old_id)) {
      on->region = UiRegion::None;
      detach_widget_from_gtk_parent(on->widget);
    }
  }

  for (NodeId nid : nodes) {
    UiNode *n = reg.get(nid);
    if (!n || !n->widget) continue;
    if (n->parent != 0) {
      reg.remove(nid);
    } else if (n->region != UiRegion::None) {
      detach_from_region(nid);
    } else {
      detach_widget_from_gtk_parent(n->widget);
    }

    if (r != UiRegion::Float) {
      gtk_box_append(GTK_BOX(container), n->widget);
    } else {
      gtk_widget_set_halign(n->widget, GTK_ALIGN_FILL);
      gtk_widget_set_valign(n->widget, GTK_ALIGN_FILL);
      gtk_widget_set_margin_top(n->widget, 0);
      gtk_widget_set_margin_bottom(n->widget, 0);
      gtk_widget_set_margin_start(n->widget, 0);
      gtk_widget_set_margin_end(n->widget, 0);
      gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), n->widget);
      gtk_overlay_set_measure_overlay(GTK_OVERLAY(root_overlay_), n->widget, FALSE);
      if (n->float_order == 0) {
        n->float_order = reg.next_float_order();
      }
    }
    n->region = r;
    n->parent = 0;
    region_nodes_[r].push_back(nid);
  }

  if (r == UiRegion::Float) {
    reorder_float_siblings();
  }
  if (main_vbox_) gtk_widget_queue_allocate(main_vbox_);
  if (root_overlay_) gtk_widget_queue_allocate(root_overlay_);
  return true;
}

bool Frame::place_node(NodeId id, const UiPlacement &placement) {
  if (is_closing()) return false;
  UiNode *node = UiNodeRegistry::instance().get(id);
  if (!node || !node->alive || !node->widget || node->frame_id != id_) {
    throw std::runtime_error("ui/node/place: invalid or cross-frame node");
  }
  const bool z_changed = (node->region == UiRegion::Float && (!node->has_placement || node->placement.z != placement.z));
  node->placement = placement;
  node->has_placement = true;
  if (node->region == UiRegion::Float) {
    gtk_widget_set_halign(node->widget, GTK_ALIGN_FILL);
    gtk_widget_set_valign(node->widget, GTK_ALIGN_FILL);
    gtk_widget_set_margin_top(node->widget, 0);
    gtk_widget_set_margin_bottom(node->widget, 0);
    gtk_widget_set_margin_start(node->widget, 0);
    gtk_widget_set_margin_end(node->widget, 0);
    apply_pointer_events(node->widget, placement.pointer_events);
    if (z_changed) reorder_float_siblings();
    node->placement_dirty = true;
    refresh_node_placement_rect(*node);
    if (root_overlay_) gtk_widget_queue_allocate(root_overlay_);
  }
  return true;
}

namespace {

GtkWidget *find_editable_in_subtree(GtkWidget *root, bool skip_self) {
  if (!root || !gtk_widget_get_visible(root) || !gtk_widget_get_sensitive(root)) return nullptr;
  if (!skip_self && GTK_IS_ENTRY(root)) return root;
  for (GtkWidget *child = gtk_widget_get_first_child(root); child != nullptr;
       child = gtk_widget_get_next_sibling(child)) {
    if (GtkWidget *found = find_editable_in_subtree(child, false)) return found;
  }
  return nullptr;
}

GtkWidget *find_focusable_in_subtree(GtkWidget *root, bool skip_self) {
  if (!root || !gtk_widget_get_visible(root) || !gtk_widget_get_sensitive(root)) return nullptr;
  if (!skip_self && gtk_widget_get_focusable(root)) return root;
  for (GtkWidget *child = gtk_widget_get_first_child(root); child != nullptr;
       child = gtk_widget_get_next_sibling(child)) {
    if (GtkWidget *found = find_focusable_in_subtree(child, false)) return found;
  }
  return nullptr;
}

GtkWidget *pick_modal_focus_target(GtkWidget *root) {
  if (GtkWidget *ed = find_editable_in_subtree(root, false)) return ed;
  if (GtkWidget *fc = find_focusable_in_subtree(root, true)) return fc;
  return find_focusable_in_subtree(root, false);
}

} // namespace

NodeId Frame::node_from_focus_widget(GtkWidget *fw) const {
  if (!fw) return 0;
  auto &reg = UiNodeRegistry::instance();
  for (GtkWidget *cur = fw; cur != nullptr; cur = gtk_widget_get_parent(cur)) {
    if (UiNode *n = reg.find_by_widget(cur)) {
      if (n->alive && n->frame_id == id_) {
        if (!n->builtin || cur == fw) return n->id;
        return 0;
      }
    }
  }
  return 0;
}

bool Frame::focus_node(NodeId id) {
  if (is_closing() || !window_) return false;
  UiNode *n = UiNodeRegistry::instance().get(id);
  if (!n || !n->alive || !n->widget || n->frame_id != id_) return false;
  if (!gtk_widget_get_focusable(n->widget)) {
    gtk_widget_set_focusable(n->widget, TRUE);
  }
  gtk_widget_grab_focus(n->widget);
  focused_node_ = id;
  return true;
}

NodeId Frame::focused_node_id() const {
  if (window_) {
    if (GtkWidget *fw = gtk_window_get_focus(GTK_WINDOW(window_))) {
      if (NodeId live = node_from_focus_widget(fw); live != 0) return live;
    }
  }
  if (focused_node_ != 0 && UiNodeRegistry::instance().alive(focused_node_)) {
    return focused_node_;
  }
  return 0;
}

std::vector<NodeId> Frame::focused_node_path() const {
  std::vector<NodeId> out;
  auto &reg = UiNodeRegistry::instance();
  NodeId cur = focused_node_id();
  int depth = 0;
  while (cur != 0 && depth < 256) {
    out.push_back(cur);
    cur = reg.parent_of(cur);
    ++depth;
  }
  return out;
}

NodeId Frame::active_modal_node() {
  auto &reg = UiNodeRegistry::instance();
  while (!modal_stack_.empty()) {
    UiNode *n = reg.get(modal_stack_.back().node_id);
    if (n && n->alive && n->widget && gtk_widget_get_visible(n->widget)) {
      return n->id;
    }
    modal_stack_.pop_back();
  }
  return 0;
}

void Frame::focus_into_modal(UiNode &node) {
  if (!node.widget) return;
  if (GtkWidget *target_w = pick_modal_focus_target(node.widget)) {
    NodeId target_nid = node_from_focus_widget(target_w);
    if (target_nid == 0) target_nid = node.id;
    gtk_widget_grab_focus(target_w);
    focused_node_ = target_nid;
  } else {
    focus_node(node.id);
  }
}

void Frame::pop_modal_if_present(NodeId id) {
  auto it = std::find_if(modal_stack_.begin(), modal_stack_.end(),
                         [id](const ModalEntry &e) { return e.node_id == id; });
  if (it == modal_stack_.end()) return;
  const bool was_top = (std::next(it) == modal_stack_.end());
  WeakWidgetRef prev_w = std::move(it->prev_focus_widget);
  NodeId prev_node = it->prev_focus_node;
  modal_stack_.erase(it);
  if (!was_top || is_closing()) return;

  if (!modal_stack_.empty()) {
    if (UiNode *top_modal = UiNodeRegistry::instance().get(modal_stack_.back().node_id)) {
      focus_into_modal(*top_modal);
    }
    return;
  }
  if (prev_node != 0 && UiNodeRegistry::instance().alive(prev_node)) {
    focus_node(prev_node);
    return;
  }
  if (GtkWidget *pw = prev_w.lock()) {
    bool restored = false;
    if (window_ && gtk_widget_get_visible(pw) && gtk_widget_get_root(pw) == GTK_ROOT(window_)) {
      gtk_widget_grab_focus(pw);
      focused_node_ = node_from_focus_widget(pw);
      restored = true;
    }
    g_object_unref(pw);
    if (restored) return;
  }
  focused_node_ = 0;
  if (focused_pane_ != 0) set_focused_pane(focused_pane_);
}

bool Frame::open_float(NodeId id, const UiPlacement &placement) {
  if (is_closing() || !root_overlay_ || !GTK_IS_OVERLAY(root_overlay_)) return false;
  auto &reg = UiNodeRegistry::instance();
  UiNode *node = reg.get(id);
  if (!node || !node->alive || !node->widget || node->frame_id != id_) {
    throw std::runtime_error("ui/float/open: invalid or cross-frame node");
  }

  const bool was_in_float =
      (node->region == UiRegion::Float && gtk_widget_get_parent(node->widget) == root_overlay_);
  const bool z_changed = (!was_in_float || !node->has_placement || node->placement.z != placement.z);
  const bool is_builtin_overlay = (node->builtin && overlay_ && node->widget == overlay_->widget());
  const bool track_modal = placement.modal && !is_builtin_overlay;

  if (track_modal) {
    auto mit = std::find_if(modal_stack_.begin(), modal_stack_.end(),
                            [id](const ModalEntry &e) { return e.node_id == id; });
    if (mit == modal_stack_.end()) {
      ModalEntry entry;
      entry.node_id = id;
      entry.prev_focus_node = focused_node_id();
      if (window_) {
        if (GtkWidget *fw = gtk_window_get_focus(GTK_WINDOW(window_))) {
          entry.prev_focus_widget.set(fw);
        }
      }
      modal_stack_.push_back(std::move(entry));
    } else if (std::next(mit) != modal_stack_.end()) {
      ModalEntry moved = std::move(*mit);
      modal_stack_.erase(mit);
      modal_stack_.push_back(std::move(moved));
    }
  } else {
    pop_modal_if_present(id);
  }

  if (!was_in_float) {
    if (node->parent != 0) {
      reg.remove(id);
    } else if (node->region != UiRegion::None) {
      detach_from_region(id);
    } else {
      detach_widget_from_gtk_parent(node->widget);
    }
    gtk_overlay_add_overlay(GTK_OVERLAY(root_overlay_), node->widget);
    gtk_overlay_set_measure_overlay(GTK_OVERLAY(root_overlay_), node->widget, FALSE);
    node->region = UiRegion::Float;
    node->parent = 0;
    if (node->float_order == 0) {
      node->float_order = reg.next_float_order();
    }
    auto &fl = region_nodes_[UiRegion::Float];
    if (std::find(fl.begin(), fl.end(), id) == fl.end()) {
      fl.push_back(id);
    }
  }

  gtk_widget_set_halign(node->widget, GTK_ALIGN_FILL);
  gtk_widget_set_valign(node->widget, GTK_ALIGN_FILL);
  gtk_widget_set_margin_top(node->widget, 0);
  gtk_widget_set_margin_bottom(node->widget, 0);
  gtk_widget_set_margin_start(node->widget, 0);
  gtk_widget_set_margin_end(node->widget, 0);

  node->placement = placement;
  node->has_placement = true;
  node->placement_dirty = true;
  apply_pointer_events(node->widget, placement.pointer_events);
  gtk_widget_set_visible(node->widget, TRUE);
  if (z_changed) reorder_float_siblings();
  refresh_node_placement_rect(*node);
  gtk_widget_queue_allocate(root_overlay_);
  if (track_modal) {
    if (UiNode *modal_node = reg.get(id)) focus_into_modal(*modal_node);
  }
  return true;
}

bool Frame::close_float(NodeId id) {
  if (is_closing()) return false;
  UiNode *node = UiNodeRegistry::instance().get(id);
  if (!node || !node->alive || !node->widget || node->frame_id != id_) {
    return false;
  }
  if (overlay_ && node->widget == overlay_->widget() && overlay_->is_open()) {
    overlay_->close(true);
    return true;
  }
  gtk_widget_set_visible(node->widget, FALSE);
  if (!node->builtin && node->region == UiRegion::Float) {
    detach_from_region(id);
    detach_widget_from_gtk_parent(node->widget);
  } else {
    pop_modal_if_present(id);
  }
  if (root_overlay_) gtk_widget_queue_allocate(root_overlay_);
  return true;
}

} // namespace lr
