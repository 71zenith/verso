#include "ui/overlay.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"
#include "ui/readline_keys.hpp"

#include <algorithm>
#include <cctype>

namespace lr {

namespace {

bool is_eval_sym_char(char c) {
    unsigned char u = static_cast<unsigned char>(c);
    return std::isalnum(u) || c == ':' || c == '-' || c == '_' || c == '/' || c == '*' ||
           c == '?' || c == '!' || c == '+' || c == '<' || c == '>' || c == '=';
}

OverlayItem parse_overlay_item(Janet v) {
    OverlayItem item;
    item.raw.reset(v);
    if (janet_checktype(v, JANET_STRING) || janet_checktype(v, JANET_SYMBOL) || janet_checktype(v, JANET_KEYWORD)) {
        item.title = jhelp::to_std_string(v);
        item.id = item.title;
    } else if (janet_checktype(v, JANET_TABLE) || janet_checktype(v, JANET_STRUCT)) {
        if (auto gh = jhelp::opt_bool_field(v, "group-header")) item.group_header = *gh;
        if (auto gp = jhelp::opt_bool_field(v, "group")) item.group = *gp;
        if (auto t = jhelp::opt_string_field(v, "title")) item.title = *t;
        else if (auto n = jhelp::opt_string_field(v, "name")) item.title = *n;
        else if (auto s = jhelp::opt_string_field(v, "snippet")) item.title = *s;
        if (auto s = jhelp::opt_string_field(v, "sub")) item.sub = *s;
        else if (auto d = jhelp::opt_string_field(v, "desc")) item.sub = *d;
        if (auto m = jhelp::opt_string_field(v, "marginalia")) item.hint = *m;
        else if (auto h = jhelp::opt_string_field(v, "hint")) item.hint = *h;
        else if (auto k = jhelp::opt_string_field(v, "key")) item.hint = *k;
        if (auto id = jhelp::opt_string_field(v, "id")) item.id = *id;
        else item.id = item.title;
    }
    return item;
}

} // namespace

OverlayPanel::OverlayPanel() {
    root_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(root_, "lr-overlay-panel");
    gtk_widget_set_visible(root_, FALSE);
    gtk_widget_set_halign(root_, GTK_ALIGN_CENTER);
    gtk_widget_set_valign(root_, GTK_ALIGN_START);
    gtk_widget_set_margin_top(root_, 42);
    gtk_widget_set_size_request(root_, 640, -1);

    header_box_ = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_add_css_class(header_box_, "lr-overlay-header");

    prompt_lbl_ = gtk_label_new("");
    gtk_widget_add_css_class(prompt_lbl_, "lr-overlay-prompt");

    entry_ = gtk_entry_new();
    gtk_widget_set_hexpand(entry_, TRUE);
    gtk_widget_add_css_class(entry_, "lr-overlay-entry");

    counter_lbl_ = gtk_label_new("");
    gtk_widget_add_css_class(counter_lbl_, "lr-overlay-counter");
    gtk_widget_set_halign(counter_lbl_, GTK_ALIGN_END);
    gtk_widget_set_valign(counter_lbl_, GTK_ALIGN_CENTER);
    gtk_widget_set_margin_end(counter_lbl_, 10);
    gtk_widget_set_can_target(counter_lbl_, FALSE);

    GtkWidget *input_overlay = gtk_overlay_new();
    gtk_widget_set_hexpand(input_overlay, TRUE);
    gtk_overlay_set_child(GTK_OVERLAY(input_overlay), entry_);
    gtk_overlay_add_overlay(GTK_OVERLAY(input_overlay), counter_lbl_);

    gtk_box_append(GTK_BOX(header_box_), prompt_lbl_);
    gtk_box_append(GTK_BOX(header_box_), input_overlay);
    gtk_box_append(GTK_BOX(root_), header_box_);

    scroll_ = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll_), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(scroll_), 360);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(scroll_), TRUE);

    list_box_ = gtk_list_box_new();
    gtk_list_box_set_selection_mode(GTK_LIST_BOX(list_box_), GTK_SELECTION_SINGLE);
    gtk_widget_add_css_class(list_box_, "lr-overlay-list");
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll_), list_box_);
    gtk_box_append(GTK_BOX(root_), scroll_);

    which_grid_ = gtk_flow_box_new();
    gtk_flow_box_set_selection_mode(GTK_FLOW_BOX(which_grid_), GTK_SELECTION_NONE);
    gtk_flow_box_set_min_children_per_line(GTK_FLOW_BOX(which_grid_), 3);
    gtk_flow_box_set_max_children_per_line(GTK_FLOW_BOX(which_grid_), 5);
    gtk_flow_box_set_column_spacing(GTK_FLOW_BOX(which_grid_), 14);
    gtk_flow_box_set_row_spacing(GTK_FLOW_BOX(which_grid_), 4);
    gtk_widget_set_visible(which_grid_, FALSE);
    gtk_box_append(GTK_BOX(root_), which_grid_);

    g_signal_connect(entry_, "changed", G_CALLBACK(on_entry_changed), this);
    g_signal_connect(entry_, "activate", G_CALLBACK(on_entry_activate), this);
    g_signal_connect(list_box_, "row-selected", G_CALLBACK(on_row_selected), this);
    g_signal_connect(list_box_, "row-activated", G_CALLBACK(on_row_activated), this);

    GtkEventController *key_ctrl = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(key_ctrl, GTK_PHASE_CAPTURE);
    g_signal_connect(key_ctrl, "key-pressed", G_CALLBACK(on_entry_key), this);
    gtk_widget_add_controller(entry_, key_ctrl);
}

OverlayPanel::~OverlayPanel() {
    items_.clear();
}

void OverlayPanel::open(FrameId owner_frame, Janet opts) {
    owner_frame_ = owner_frame;
    if (mode_ == OverlayMode::None) {
        prev_capture_mode_ = App::instance().is_capture_mode();
    }

    std::string mode_str = "picker";
    if (auto m = jhelp::opt_string_field(opts, "mode")) mode_str = *m;

    if (mode_str == "search") mode_ = OverlayMode::Search;
    else if (mode_str == "which-key") mode_ = OverlayMode::WhichKey;
    else if (mode_str == "password") mode_ = OverlayMode::Password;
    else if (mode_str == "eval") mode_ = OverlayMode::Eval;
    else mode_ = OverlayMode::Picker;

    std::string preset = jhelp::opt_string_field(opts, "preset").value_or(
        (mode_ == OverlayMode::Search || mode_ == OverlayMode::Eval) ? "wide" : "compact");
    int panel_w = (preset == "wide" || mode_ == OverlayMode::Eval)
        ? std::max(760, default_width_ + 120)
        : std::max(600, default_width_);
    if (auto w = jhelp::opt_number_field(opts, "width")) {
        panel_w = std::clamp(static_cast<int>(*w), 460, 1280);
    }

    history_.clear();
    Janet hist_val = jhelp::opt_field(opts, "history");
    const Janet *hist_arr = nullptr;
    int32_t hist_len = 0;
    if (janet_indexed_view(hist_val, &hist_arr, &hist_len)) {
        for (int32_t i = 0; i < hist_len; ++i) {
            std::string h = jhelp::to_std_string(hist_arr[i]);
            if (!h.empty()) history_.push_back(std::move(h));
        }
    }
    history_cursor_ = static_cast<int>(history_.size());
    history_draft_.clear();

    std::string prompt = jhelp::opt_string_field(opts, "prompt").value_or("");
    const bool show_side_prompt = (mode_ == OverlayMode::WhichKey && !prompt.empty());
    gtk_label_set_text(GTK_LABEL(prompt_lbl_), show_side_prompt ? prompt.c_str() : "");
    gtk_widget_set_visible(prompt_lbl_, show_side_prompt);

    Janet raw_items = jhelp::opt_field(opts, "items");
    const Janet *arr_ptr = nullptr;
    int32_t arr_len = 0;
    const bool is_empty_or_nil_items =
        janet_checktype(raw_items, JANET_NIL) ||
        (janet_indexed_view(raw_items, &arr_ptr, &arr_len) && arr_len == 0);
    is_text_prompt_ = (mode_ == OverlayMode::Password) ||
                      (mode_ == OverlayMode::Picker &&
                       !janet_checktype(raw_items, JANET_FUNCTION) &&
                       is_empty_or_nil_items);

    placeholder_ = jhelp::opt_string_field(opts, "placeholder").value_or("");
    if (mode_ == OverlayMode::Password && placeholder_.empty()) {
        placeholder_ = "Enter Password";
    }
    gtk_entry_set_placeholder_text(GTK_ENTRY(entry_),
                                   placeholder_.empty() ? nullptr : placeholder_.c_str());

    const bool hide_counter =
        (mode_ == OverlayMode::WhichKey || mode_ == OverlayMode::Password || is_text_prompt_);
    if (hide_counter) {
        gtk_label_set_text(GTK_LABEL(counter_lbl_), "");
        gtk_widget_set_visible(counter_lbl_, FALSE);
        gtk_widget_add_css_class(entry_, "lr-overlay-entry-no-counter");
    } else {
        gtk_widget_set_visible(counter_lbl_, TRUE);
        gtk_widget_remove_css_class(entry_, "lr-overlay-entry-no-counter");
    }

    gtk_entry_set_visibility(GTK_ENTRY(entry_), mode_ == OverlayMode::Password ? FALSE : TRUE);
    if (mode_ == OverlayMode::Password) {
        gtk_entry_set_invisible_char(GTK_ENTRY(entry_), 0x2022);
    }

    counter_override_ = jhelp::opt_string_field(opts, "count-label").value_or("");
    items_source_.reset(raw_items);
    on_change_.reset(jhelp::opt_field(opts, "on-change"));
    on_highlight_.reset(jhelp::opt_field(opts, "on-highlight"));
    on_select_.reset(jhelp::opt_field(opts, "on-select"));
    on_close_.reset(jhelp::opt_field(opts, "on-close"));

    updating_text_ = true;
    std::string init_query = jhelp::opt_string_field(opts, "query").value_or("");
    gtk_editable_set_text(GTK_EDITABLE(entry_), mode_ == OverlayMode::Password ? "" : init_query.c_str());
    updating_text_ = false;

    if (mode_ == OverlayMode::WhichKey) {
        gtk_widget_remove_css_class(header_box_, "lr-overlay-header-compact");
        gtk_widget_set_valign(root_, GTK_ALIGN_END);
        gtk_widget_set_margin_top(root_, 0);
        gtk_widget_set_margin_bottom(root_, 52);
        gtk_widget_set_size_request(root_, 620, -1);
        gtk_widget_set_visible(entry_, FALSE);
        gtk_widget_set_visible(scroll_, FALSE);
        gtk_widget_set_visible(which_grid_, TRUE);
        App::instance().set_capture_mode(true);
    } else if (mode_ == OverlayMode::Search) {
        gtk_widget_set_valign(root_, GTK_ALIGN_END);
        gtk_widget_set_margin_top(root_, 0);
        gtk_widget_set_margin_bottom(root_, 52);
        gtk_widget_set_size_request(root_, panel_w, -1);
        gtk_widget_set_visible(entry_, TRUE);
        gtk_widget_set_visible(which_grid_, FALSE);
        App::instance().set_capture_mode(false);
    } else if (mode_ == OverlayMode::Password || is_text_prompt_) {
        gtk_widget_add_css_class(header_box_, "lr-overlay-header-compact");
        gtk_widget_set_valign(root_, GTK_ALIGN_START);
        gtk_widget_set_margin_top(root_, 84);
        gtk_widget_set_margin_bottom(root_, 0);
        gtk_widget_set_size_request(root_, std::max(460, default_width_ - 120), -1);
        gtk_widget_set_visible(entry_, TRUE);
        gtk_widget_set_visible(scroll_, FALSE);
        gtk_widget_set_visible(which_grid_, FALSE);
        App::instance().set_capture_mode(false);
    } else {
        gtk_widget_remove_css_class(header_box_, "lr-overlay-header-compact");
        gtk_widget_set_valign(root_, GTK_ALIGN_START);
        gtk_widget_set_margin_top(root_, 42);
        gtk_widget_set_margin_bottom(root_, 0);
        gtk_widget_set_size_request(root_, panel_w, -1);
        gtk_widget_set_visible(entry_, TRUE);
        gtk_widget_set_visible(which_grid_, FALSE);
        App::instance().set_capture_mode(false);
    }

    refresh_from_source(mode_ == OverlayMode::Password ? "" : init_query);
    gtk_widget_set_visible(root_, TRUE);

    if (mode_ != OverlayMode::WhichKey) {
        gtk_widget_grab_focus(entry_);
        gtk_editable_set_position(GTK_EDITABLE(entry_), -1);
    }
}

void OverlayPanel::close(bool invoke_callback) {
    if (mode_ == OverlayMode::None) return;
    OverlayMode old_mode = mode_;
    mode_ = OverlayMode::None;
    gtk_widget_set_visible(root_, FALSE);

    if (old_mode == OverlayMode::Password && entry_) {
        updating_text_ = true;
        gtk_editable_set_text(GTK_EDITABLE(entry_), "");
        gtk_entry_set_visibility(GTK_ENTRY(entry_), TRUE);
        updating_text_ = false;
    }
    if (entry_) {
        gtk_entry_set_placeholder_text(GTK_ENTRY(entry_), nullptr);
    }
    is_text_prompt_ = false;
    placeholder_.clear();

    if (old_mode != OverlayMode::WhichKey) {
        App::instance().set_capture_mode(prev_capture_mode_);
    }

    JanetRoot cb = std::move(on_close_);
    items_source_.reset();
    on_change_.reset();
    on_highlight_.reset();
    on_select_.reset();
    items_.clear();
    selected_idx_ = -1;
    history_.clear();
    history_cursor_ = -1;
    history_draft_.clear();

    if (invoke_callback) {
        if (JanetFunction *fn = cb.as_function()) {
            JanetVm::instance().pcall(fn, 0, nullptr);
        }
    }
}

int OverlayPanel::first_selectable_idx() const {
    size_t max_show = std::min<size_t>(items_.size(), 180);
    for (size_t i = 0; i < max_show; ++i) {
        if (!items_[i].group_header) return static_cast<int>(i);
    }
    return -1;
}

int OverlayPanel::last_selectable_idx() const {
    int max_show = static_cast<int>(std::min<size_t>(items_.size(), 180));
    for (int i = max_show - 1; i >= 0; --i) {
        if (!items_[static_cast<size_t>(i)].group_header) return i;
    }
    return -1;
}

void OverlayPanel::set_query(const std::string &query) {
    if (!entry_) return;
    updating_text_ = true;
    gtk_editable_set_text(GTK_EDITABLE(entry_), query.c_str());
    gtk_editable_set_position(GTK_EDITABLE(entry_), -1);
    updating_text_ = false;
    on_entry_changed(GTK_EDITABLE(entry_), this);
}

std::string OverlayPanel::selected_title() const {
    if (selected_idx_ >= 0 && selected_idx_ < static_cast<int>(items_.size())) {
        return items_[static_cast<size_t>(selected_idx_)].title;
    }
    return {};
}

void OverlayPanel::set_items(Janet items_val, const std::string &counter_override) {
    counter_override_ = counter_override;
    items_.clear();
    const Janet *arr = nullptr;
    int32_t len = 0;
    if (janet_indexed_view(items_val, &arr, &len)) {
        items_.reserve(static_cast<size_t>(len));
        for (int32_t i = 0; i < len; ++i) {
            items_.push_back(parse_overlay_item(arr[i]));
        }
    }
    selected_idx_ = first_selectable_idx();
    rebuild_rows();
    if (mode_ != OverlayMode::WhichKey && entry_ && gtk_widget_get_visible(entry_)) {
        if (!gtk_widget_has_focus(entry_)) {
            gtk_widget_grab_focus(entry_);
        }
        if (mode_ != OverlayMode::Eval) {
            gtk_editable_set_position(GTK_EDITABLE(entry_), -1);
            gtk_editable_select_region(GTK_EDITABLE(entry_), -1, -1);
        }
    }
}

std::string OverlayPanel::current_eval_token(int *out_start_byte, int *out_cursor_byte) const {
    std::string s = current_query();
    int char_pos = entry_ ? gtk_editable_get_position(GTK_EDITABLE(entry_)) : 0;
    size_t pos = detail::utf8_char_to_byte(s, char_pos);
    size_t start = pos;
    while (start > 0 && is_eval_sym_char(s[start - 1])) {
        --start;
    }
    if (out_start_byte) *out_start_byte = static_cast<int>(start);
    if (out_cursor_byte) *out_cursor_byte = static_cast<int>(pos);
    return s.substr(start, pos - start);
}

void OverlayPanel::refresh_from_source(const std::string &query) {
    Janet src = items_source_.get();
    if (janet_checktype(src, JANET_FUNCTION)) {
        std::string arg_str = query;
        if (mode_ == OverlayMode::Eval) {
            arg_str = current_eval_token();
            if (arg_str.empty()) {
                items_.clear();
                selected_idx_ = -1;
                rebuild_rows();
                return;
            }
        }
        Janet out = janet_wrap_nil();
        Janet arg = jhelp::make_str(arg_str);
        if (JanetVm::instance().pcall(janet_unwrap_function(src), 1, &arg, &out)) {
            set_items(out, counter_override_);
        }
    } else if (!janet_checktype(src, JANET_NIL)) {
        set_items(src, counter_override_);
    } else {
        items_.clear();
        selected_idx_ = -1;
        rebuild_rows();
    }
}

void OverlayPanel::update_counter() {
    if (mode_ == OverlayMode::WhichKey || mode_ == OverlayMode::Password || is_text_prompt_) {
        gtk_label_set_text(GTK_LABEL(counter_lbl_), "");
        gtk_widget_set_visible(counter_lbl_, FALSE);
        return;
    }
    gtk_widget_set_visible(counter_lbl_, TRUE);
    if (!counter_override_.empty()) {
        gtk_label_set_text(GTK_LABEL(counter_lbl_), counter_override_.c_str());
        return;
    }
    int total_sel = 0;
    int cur_sel = 0;
    for (int i = 0; i < static_cast<int>(items_.size()); ++i) {
        if (!items_[static_cast<size_t>(i)].group_header) {
            ++total_sel;
            if (i == selected_idx_) cur_sel = total_sel;
        }
    }
    if (total_sel == 0) {
        gtk_label_set_text(GTK_LABEL(counter_lbl_), "[0/0]");
    } else {
        std::string s = "[" + std::to_string(std::max(1, cur_sel)) + "/" + std::to_string(total_sel) + "]";
        gtk_label_set_text(GTK_LABEL(counter_lbl_), s.c_str());
    }
}

void OverlayPanel::rebuild_rows() {
    if (mode_ == OverlayMode::WhichKey) {
        gtk_widget_remove_css_class(header_box_, "lr-overlay-header-compact");
        while (GtkWidget *child = gtk_widget_get_first_child(which_grid_)) {
            gtk_flow_box_remove(GTK_FLOW_BOX(which_grid_), child);
        }
        for (const auto &it : items_) {
            GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
            bool is_group = it.group || (!it.title.empty() && it.title[0] == '+');
            GtkWidget *key_lbl = gtk_label_new(it.hint.empty() ? it.id.c_str() : it.hint.c_str());
            gtk_widget_add_css_class(key_lbl, is_group ? "lr-wk-prefix-key" : "lr-wk-key");
            GtkWidget *desc_lbl = gtk_label_new(it.title.c_str());
            gtk_widget_add_css_class(desc_lbl, is_group ? "lr-wk-group" : "lr-wk-desc");
            gtk_label_set_ellipsize(GTK_LABEL(desc_lbl), PANGO_ELLIPSIZE_END);
            gtk_box_append(GTK_BOX(row), key_lbl);
            gtk_box_append(GTK_BOX(row), desc_lbl);
            gtk_flow_box_insert(GTK_FLOW_BOX(which_grid_), row, -1);
        }
        update_counter();
        return;
    }

    if (mode_ == OverlayMode::Password || is_text_prompt_) {
        gtk_widget_add_css_class(header_box_, "lr-overlay-header-compact");
        gtk_widget_set_visible(scroll_, FALSE);
        update_counter();
        return;
    }

    while (GtkWidget *child = gtk_widget_get_first_child(list_box_)) {
        gtk_list_box_remove(GTK_LIST_BOX(list_box_), child);
    }

    size_t max_show = std::min<size_t>(items_.size(), 180);
    for (size_t i = 0; i < max_show; ++i) {
        const auto &it = items_[i];
        if (it.group_header) {
            GtkWidget *hdr = gtk_label_new(it.title.c_str());
            gtk_label_set_xalign(GTK_LABEL(hdr), 0.0f);
            gtk_widget_add_css_class(hdr, "lr-overlay-group");
            GtkWidget *row_wrap = gtk_list_box_row_new();
            gtk_list_box_row_set_selectable(GTK_LIST_BOX_ROW(row_wrap), FALSE);
            gtk_list_box_row_set_activatable(GTK_LIST_BOX_ROW(row_wrap), FALSE);
            gtk_list_box_row_set_child(GTK_LIST_BOX_ROW(row_wrap), hdr);
            gtk_list_box_append(GTK_LIST_BOX(list_box_), row_wrap);
            continue;
        }

        GtkWidget *row_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 16);
        GtkWidget *left = gtk_box_new(GTK_ORIENTATION_VERTICAL, 3);
        gtk_widget_set_hexpand(left, TRUE);

        GtkWidget *title = gtk_label_new(it.title.c_str());
        gtk_label_set_xalign(GTK_LABEL(title), 0.0f);
        gtk_label_set_ellipsize(GTK_LABEL(title), PANGO_ELLIPSIZE_END);
        gtk_widget_add_css_class(title, "lr-overlay-item-title");
        gtk_box_append(GTK_BOX(left), title);

        if (marginalia_ == MarginaliaMode::Full && !it.sub.empty()) {
            GtkWidget *sub = gtk_label_new(it.sub.c_str());
            gtk_label_set_xalign(GTK_LABEL(sub), 0.0f);
            gtk_label_set_ellipsize(GTK_LABEL(sub), PANGO_ELLIPSIZE_END);
            gtk_widget_add_css_class(sub, "lr-overlay-item-sub");
            gtk_box_append(GTK_BOX(left), sub);
        }

        gtk_box_append(GTK_BOX(row_box), left);

        if (marginalia_ != MarginaliaMode::Hidden && !it.hint.empty()) {
            GtkWidget *hint = gtk_label_new(it.hint.c_str());
            gtk_widget_set_valign(hint, GTK_ALIGN_CENTER);
            gtk_label_set_ellipsize(GTK_LABEL(hint), PANGO_ELLIPSIZE_END);
            gtk_widget_add_css_class(hint, "lr-overlay-item-hint");
            gtk_box_append(GTK_BOX(row_box), hint);
        }

        gtk_list_box_append(GTK_LIST_BOX(list_box_), row_box);
    }

    bool show_list = (max_show > 0);
    if (show_list) {
        gtk_widget_remove_css_class(header_box_, "lr-overlay-header-compact");
    } else {
        gtk_widget_add_css_class(header_box_, "lr-overlay-header-compact");
    }
    gtk_widget_set_visible(scroll_, show_list);
    if (show_list && selected_idx_ >= 0 && selected_idx_ < static_cast<int>(max_show)) {
        if (GtkListBoxRow *r = gtk_list_box_get_row_at_index(GTK_LIST_BOX(list_box_), selected_idx_)) {
            gtk_list_box_select_row(GTK_LIST_BOX(list_box_), r);
        }
    }
    update_counter();
}

void OverlayPanel::fire_highlight() {
    if (selected_idx_ < 0 || selected_idx_ >= static_cast<int>(items_.size())) return;
    if (items_[static_cast<size_t>(selected_idx_)].group_header) return;
    if (JanetFunction *fn = on_highlight_.as_function()) {
        Janet arg = items_[static_cast<size_t>(selected_idx_)].raw.get();
        JanetVm::instance().pcall(fn, 1, &arg);
    }
}

void OverlayPanel::ensure_selected_visible() {
    if (!scroll_ || !list_box_ || selected_idx_ < 0) return;
    GtkListBoxRow *row = gtk_list_box_get_row_at_index(GTK_LIST_BOX(list_box_), selected_idx_);
    if (!row) return;
    GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_));
    if (!vadj) return;
    graphene_rect_t b{};
    if (!gtk_widget_compute_bounds(GTK_WIDGET(row), list_box_, &b)) return;
    double val = gtk_adjustment_get_value(vadj);
    double page = gtk_adjustment_get_page_size(vadj);
    if (page <= 1.0) return;
    if (b.origin.y < val) {
        gtk_adjustment_set_value(vadj, b.origin.y);
    } else if (b.origin.y + b.size.height > val + page) {
        gtk_adjustment_set_value(vadj, std::max(0.0, b.origin.y + b.size.height - page));
    }
}

void OverlayPanel::move_selection(int delta) {
    int max_show = static_cast<int>(std::min<size_t>(items_.size(), 180));
    if (max_show <= 0 || delta == 0) return;

    int first = first_selectable_idx();
    int last = last_selectable_idx();
    if (first < 0 || last < 0) return;

    int step = (delta > 0) ? 1 : -1;
    int pos = selected_idx_ < 0 ? first : selected_idx_;
    bool wrap = (std::abs(delta) == 1);

    int remaining = std::abs(delta);
    while (remaining > 0) {
        int probe = pos + step;
        while (probe >= 0 && probe < max_show && items_[static_cast<size_t>(probe)].group_header) {
            probe += step;
        }
        if (probe < 0 || probe >= max_show) {
            if (wrap && remaining == std::abs(delta)) {
                pos = (step > 0) ? first : last;
            }
            break;
        }
        pos = probe;
        --remaining;
    }

    selected_idx_ = pos;
    if (GtkListBoxRow *r = gtk_list_box_get_row_at_index(GTK_LIST_BOX(list_box_), selected_idx_)) {
        gtk_list_box_select_row(GTK_LIST_BOX(list_box_), r);
    }
    if (entry_ && !gtk_widget_has_focus(entry_)) {
        gtk_widget_grab_focus(entry_);
    }
    ensure_selected_visible();
    update_counter();
    fire_highlight();
}

void OverlayPanel::scroll_list_by(double dy) {
    if (!scroll_ || !gtk_widget_get_visible(scroll_)) return;
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_))) {
        double lower = gtk_adjustment_get_lower(vadj);
        double upper = gtk_adjustment_get_upper(vadj);
        double page = gtk_adjustment_get_page_size(vadj);
        double max_val = std::max(lower, upper - page);
        double next = std::clamp(gtk_adjustment_get_value(vadj) + dy, lower, max_val);
        gtk_adjustment_set_value(vadj, next);
    }
}

double OverlayPanel::list_scroll_value() const {
    if (!scroll_) return 0.0;
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_))) {
        return gtk_adjustment_get_value(vadj);
    }
    return 0.0;
}

bool OverlayPanel::accept_eval_completion() {
    if (mode_ != OverlayMode::Eval || !entry_ ||
        selected_idx_ < 0 || selected_idx_ >= static_cast<int>(items_.size())) {
        return false;
    }
    const auto &it = items_[static_cast<size_t>(selected_idx_)];
    if (it.group_header) return false;
    const std::string sym = !it.id.empty() ? it.id : it.title;
    if (sym.empty()) return false;

    std::string s = current_query();
    int start_b = 0, cur_b = 0;
    current_eval_token(&start_b, &cur_b);
    std::string next = s.substr(0, static_cast<size_t>(start_b)) + sym + s.substr(static_cast<size_t>(cur_b));
    int new_char_pos = detail::utf8_byte_to_char(next, static_cast<size_t>(start_b) + sym.size());

    updating_text_ = true;
    gtk_editable_set_text(GTK_EDITABLE(entry_), next.c_str());
    gtk_editable_set_position(GTK_EDITABLE(entry_), new_char_pos);
    gtk_editable_select_region(GTK_EDITABLE(entry_), new_char_pos, new_char_pos);
    updating_text_ = false;

    items_.clear();
    selected_idx_ = -1;
    rebuild_rows();
    return true;
}

void OverlayPanel::activate_selected() {
    if (mode_ == OverlayMode::None) return;
    Janet payload = janet_wrap_nil();
    if (mode_ == OverlayMode::Eval || mode_ == OverlayMode::Password || is_text_prompt_) {
        const char *txt = gtk_editable_get_text(GTK_EDITABLE(entry_));
        payload = jhelp::make_str(txt ? txt : "");
    } else if (selected_idx_ >= 0 && selected_idx_ < static_cast<int>(items_.size()) &&
               !items_[static_cast<size_t>(selected_idx_)].group_header) {
        payload = items_[static_cast<size_t>(selected_idx_)].raw.get();
    } else {
        const char *txt = gtk_editable_get_text(GTK_EDITABLE(entry_));
        payload = jhelp::make_str(txt ? txt : "");
    }
    JanetRoot payload_root(payload);
    JanetRoot cb = on_select_;
    bool close_after = (mode_ == OverlayMode::Picker || mode_ == OverlayMode::Password ||
                        mode_ == OverlayMode::Search || mode_ == OverlayMode::Eval);
    if (close_after) {
        close(false);
    }
    if (JanetFunction *fn = cb.as_function()) {
        Janet argv[1] = {payload_root.get()};
        JanetVm::instance().pcall(fn, 1, argv);
    }
}

void OverlayPanel::cycle_marginalia() {
    switch (marginalia_) {
    case MarginaliaMode::Full: marginalia_ = MarginaliaMode::Compact; break;
    case MarginaliaMode::Compact: marginalia_ = MarginaliaMode::Hidden; break;
    case MarginaliaMode::Hidden: marginalia_ = MarginaliaMode::Full; break;
    }
    rebuild_rows();
}

void OverlayPanel::set_marginalia_mode(MarginaliaMode mode) {
    if (marginalia_ != mode) {
        marginalia_ = mode;
        if (mode_ != OverlayMode::None) rebuild_rows();
    }
}

void OverlayPanel::set_default_width(int px) {
    default_width_ = std::clamp(px, 480, 1200);
}

std::string OverlayPanel::current_query() const {
    const char *txt = entry_ ? gtk_editable_get_text(GTK_EDITABLE(entry_)) : nullptr;
    return txt ? txt : "";
}

bool OverlayPanel::prompt_visible() const {
    return prompt_lbl_ && gtk_widget_get_visible(prompt_lbl_);
}

bool OverlayPanel::counter_visible() const {
    return counter_lbl_ && gtk_widget_get_visible(counter_lbl_);
}

bool OverlayPanel::handle_key(guint keyval, GdkModifierType state) {
    if (mode_ == OverlayMode::None || mode_ == OverlayMode::WhichKey) return false;

    bool ctrl_held = (state & GDK_CONTROL_MASK) != 0;
    bool alt_held = (state & GDK_ALT_MASK) != 0;
    bool shift_held = (state & GDK_SHIFT_MASK) != 0;
    if (keyval == GDK_KEY_Escape || (ctrl_held && (keyval == GDK_KEY_g || keyval == GDK_KEY_G))) {
        close(true);
        return true;
    }
    if (alt_held && (keyval == GDK_KEY_A || keyval == GDK_KEY_a)) {
        cycle_marginalia();
        return true;
    }
    if (ctrl_held && (shift_held || keyval == GDK_KEY_N) && (keyval == GDK_KEY_N || keyval == GDK_KEY_n)) {
        scroll_list_by(64.0);
        return true;
    }
    if (ctrl_held && (shift_held || keyval == GDK_KEY_P) && (keyval == GDK_KEY_P || keyval == GDK_KEY_p)) {
        scroll_list_by(-64.0);
        return true;
    }
    if (keyval == GDK_KEY_Return || keyval == GDK_KEY_KP_Enter) {
        activate_selected();
        return true;
    }
    if (mode_ == OverlayMode::Eval) {
        if (keyval == GDK_KEY_Tab) {
            if (!items_.empty()) {
                accept_eval_completion();
            } else {
                refresh_from_source(current_query());
            }
            return true;
        }
        bool hist_prev = (alt_held && !ctrl_held && (keyval == GDK_KEY_p || keyval == GDK_KEY_P)) ||
                         (keyval == GDK_KEY_Up && items_.empty());
        bool hist_next = (alt_held && !ctrl_held && (keyval == GDK_KEY_n || keyval == GDK_KEY_N)) ||
                         (keyval == GDK_KEY_Down && items_.empty());
        if (hist_prev && !history_.empty()) {
            int n = static_cast<int>(history_.size());
            if (history_cursor_ < 0 || history_cursor_ >= n) {
                history_draft_ = current_query();
                history_cursor_ = n;
            }
            if (history_cursor_ > 0) --history_cursor_;
            updating_text_ = true;
            gtk_editable_set_text(GTK_EDITABLE(entry_), history_[static_cast<size_t>(history_cursor_)].c_str());
            gtk_editable_set_position(GTK_EDITABLE(entry_), -1);
            updating_text_ = false;
            return true;
        }
        if (hist_next && !history_.empty()) {
            int n = static_cast<int>(history_.size());
            updating_text_ = true;
            if (history_cursor_ + 1 < n) {
                ++history_cursor_;
                gtk_editable_set_text(GTK_EDITABLE(entry_), history_[static_cast<size_t>(history_cursor_)].c_str());
            } else {
                history_cursor_ = n;
                gtk_editable_set_text(GTK_EDITABLE(entry_), history_draft_.c_str());
            }
            gtk_editable_set_position(GTK_EDITABLE(entry_), -1);
            updating_text_ = false;
            return true;
        }
    }
    if (entry_ && handle_readline_entry_key(GTK_ENTRY(entry_), keyval, state, kill_ring_, mode_ != OverlayMode::Password)) {
        return true;
    }
    if (keyval == GDK_KEY_Down || (mode_ != OverlayMode::Eval && keyval == GDK_KEY_Tab) ||
        (ctrl_held && !shift_held && (keyval == GDK_KEY_n || keyval == GDK_KEY_N))) {
        move_selection(1);
        return true;
    }
    if (keyval == GDK_KEY_Up || keyval == GDK_KEY_ISO_Left_Tab ||
        (ctrl_held && !shift_held && (keyval == GDK_KEY_p || keyval == GDK_KEY_P))) {
        move_selection(-1);
        return true;
    }
    if (keyval == GDK_KEY_Page_Down) {
        move_selection(8);
        return true;
    }
    if (keyval == GDK_KEY_Page_Up || (alt_held && (keyval == GDK_KEY_v || keyval == GDK_KEY_V))) {
        move_selection(-8);
        return true;
    }
    if (entry_ && !gtk_widget_has_focus(entry_)) {
        gtk_widget_grab_focus(entry_);
        gtk_editable_set_position(GTK_EDITABLE(entry_), -1);
        gtk_editable_select_region(GTK_EDITABLE(entry_), -1, -1);
    }
    return false;
}

void OverlayPanel::on_entry_changed(GtkEditable *editable, gpointer user_data) {
    auto *self = static_cast<OverlayPanel *>(user_data);
    if (self->updating_text_ || self->mode_ == OverlayMode::None) return;
    const char *txt = gtk_editable_get_text(editable);
    std::string q = txt ? txt : "";

    if (JanetFunction *fn = self->on_change_.as_function()) {
        Janet arg = jhelp::make_str(q);
        JanetVm::instance().pcall(fn, 1, &arg);
    }
    if (self->items_source_.is_function()) {
        self->refresh_from_source(q);
    }
}

void OverlayPanel::on_entry_activate(GtkEntry * /*entry*/, gpointer user_data) {
    static_cast<OverlayPanel *>(user_data)->activate_selected();
}

gboolean OverlayPanel::on_entry_key(GtkEventControllerKey * /*ctrl*/, guint keyval, guint /*keycode*/, GdkModifierType state, gpointer user_data) {
    return static_cast<OverlayPanel *>(user_data)->handle_key(keyval, state) ? TRUE : FALSE;
}

void OverlayPanel::on_row_selected(GtkListBox * /*box*/, GtkListBoxRow *row, gpointer user_data) {
    auto *self = static_cast<OverlayPanel *>(user_data);
    if (!row || self->mode_ == OverlayMode::None) return;
    int idx = gtk_list_box_row_get_index(row);
    if (idx < 0 || idx >= static_cast<int>(self->items_.size())) return;
    if (self->items_[static_cast<size_t>(idx)].group_header) return;
    if (self->selected_idx_ != idx) {
        self->selected_idx_ = idx;
        self->update_counter();
        self->fire_highlight();
    }
}

void OverlayPanel::on_row_activated(GtkListBox * /*box*/, GtkListBoxRow *row, gpointer user_data) {
    auto *self = static_cast<OverlayPanel *>(user_data);
    if (!row) return;
    int idx = gtk_list_box_row_get_index(row);
    if (idx >= 0 && idx < static_cast<int>(self->items_.size()) &&
        self->items_[static_cast<size_t>(idx)].group_header) {
        return;
    }
    self->selected_idx_ = idx;
    self->activate_selected();
}

} // namespace lr
