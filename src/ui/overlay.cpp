#include "ui/overlay.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"
#include "ui/input_codec.hpp"
#include "ui/widget_helpers.hpp"

#include <algorithm>
#include <cctype>

namespace lr {

namespace {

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
        if (auto m = jhelp::opt_string_field(v, "meta")) item.hint = *m;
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
    gtk_widget_set_halign(root_, GTK_ALIGN_FILL);
    gtk_widget_set_valign(root_, GTK_ALIGN_FILL);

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

    list_view_ = std::make_unique<VirtualView>();
    list_view_->set_list_css_class("lr-overlay-list");
    list_view_->set_max_content_height(360);
    list_view_->set_propagate_natural_height(true);
    list_view_->set_focusable(false);
    list_view_->set_single_click_activate(true);
    sync_meta_display();
    list_view_->set_callbacks(
        [this](int, const std::shared_ptr<UiListItemData> &) {
            if (mode_ == OverlayMode::None) return;
            update_counter();
            fire_highlight();
        },
        [this](int, const std::shared_ptr<UiListItemData> &) {
            if (mode_ == OverlayMode::None) return;
            activate_selected();
        });
    gtk_widget_set_visible(list_view_->widget(), FALSE);
    gtk_box_append(GTK_BOX(root_), list_view_->widget());

    which_grid_ = gtk_flow_box_new();
    gtk_flow_box_set_selection_mode(GTK_FLOW_BOX(which_grid_), GTK_SELECTION_NONE);
    gtk_flow_box_set_min_children_per_line(GTK_FLOW_BOX(which_grid_), 3);
    gtk_flow_box_set_max_children_per_line(GTK_FLOW_BOX(which_grid_), 5);
    gtk_flow_box_set_column_spacing(GTK_FLOW_BOX(which_grid_), 14);
    gtk_flow_box_set_row_spacing(GTK_FLOW_BOX(which_grid_), 4);
    gtk_widget_set_visible(which_grid_, FALSE);
    gtk_box_append(GTK_BOX(root_), which_grid_);

    editor_.attach_entry(GTK_ENTRY(entry_));

    g_signal_connect(entry_, "changed", G_CALLBACK(on_entry_changed), this);
    g_signal_connect(entry_, "activate", G_CALLBACK(on_entry_activate), this);
}

OverlayPanel::~OverlayPanel() {
    list_view_.reset();
    if (owned_source_id_ != 0 && JanetVm::instance().is_ready() && JanetVm::instance().is_main_thread()) {
        Janet arg = jhelp::make_id(owned_source_id_);
        JanetVm::instance().call_global("ui/source/destroy!", 1, &arg, nullptr);
    }
    owned_source_id_ = 0;
    active_source_id_ = 0;
}

const char *OverlayPanel::mode_keyword() const { return overlay_mode_name(mode_); }

uint64_t OverlayPanel::ensure_owned_source() {
    if (owned_source_id_ != 0 || !JanetVm::instance().is_ready()) return owned_source_id_;
    JanetTable *spec = janet_table(3);
    JanetRoot spec_root(janet_wrap_table(spec));
    janet_table_put(spec, janet_ckeywordv("kind"), janet_ckeywordv("static"));
    janet_table_put(spec, janet_ckeywordv("items"), janet_wrap_array(janet_array(0)));
    janet_table_put(spec, janet_ckeywordv("owner"), janet_ckeywordv("global"));
    Janet arg = spec_root.get();
    Janet out = janet_wrap_nil();
    if (JanetVm::instance().call_global("ui/source/new", 1, &arg, &out) &&
        janet_checktype(out, JANET_NUMBER)) {
        owned_source_id_ = static_cast<uint64_t>(janet_unwrap_number(out));
    }
    return owned_source_id_;
}

void OverlayPanel::sync_meta_display() {
    if (!list_view_) return;
    switch (meta_) {
    case MetaMode::Full: list_view_->set_meta_display(UiListMetaDisplay::Full); break;
    case MetaMode::Compact: list_view_->set_meta_display(UiListMetaDisplay::Compact); break;
    case MetaMode::Hidden: list_view_->set_meta_display(UiListMetaDisplay::Hidden); break;
    }
}

void OverlayPanel::update_list_visibility() {
    if (!list_view_) return;
    if (mode_ == OverlayMode::WhichKey) {
        gtk_widget_remove_css_class(header_box_, "lr-overlay-header-compact");
        gtk_widget_set_visible(list_view_->widget(), FALSE);
        update_counter();
        return;
    }
    if (mode_ == OverlayMode::Password || is_text_prompt_) {
        gtk_widget_add_css_class(header_box_, "lr-overlay-header-compact");
        gtk_widget_set_visible(list_view_->widget(), FALSE);
        update_counter();
        return;
    }
    const bool show_list = (list_view_->total_count() > 0);
    if (show_list) { gtk_widget_remove_css_class(header_box_, "lr-overlay-header-compact"); } else {
        gtk_widget_add_css_class(header_box_, "lr-overlay-header-compact");
    }
    gtk_widget_set_visible(list_view_->widget(), show_list);
    update_counter();
}

void OverlayPanel::open(FrameId owner_frame, Janet opts) {
    owner_frame_ = owner_frame;
    if (mode_ == OverlayMode::None) { prev_capture_mode_ = App::instance().is_capture_mode(); }

    std::string mode_str = "picker";
    if (auto m = jhelp::opt_string_field(opts, "mode")) mode_str = *m;
    mode_ = overlay_mode_from_name(mode_str);

    std::string prompt = jhelp::opt_string_field(opts, "prompt").value_or("");
    const bool show_side_prompt = ((mode_ == OverlayMode::WhichKey || mode_ == OverlayMode::Prompt) && !prompt.empty());
    gtk_label_set_text(GTK_LABEL(prompt_lbl_), show_side_prompt ? prompt.c_str() : "");
    gtk_widget_set_visible(prompt_lbl_, show_side_prompt);

    Janet ext_source = jhelp::opt_field(opts, "source");
    const bool has_ext_source = janet_checktype(ext_source, JANET_NUMBER) != 0;

    Janet raw_items = jhelp::opt_field(opts, "items");
    const Janet *arr_ptr = nullptr;
    int32_t arr_len = 0;
    const bool is_empty_or_nil_items = janet_checktype(raw_items, JANET_NIL) ||
        (janet_indexed_view(raw_items, &arr_ptr, &arr_len) && arr_len == 0);
    is_text_prompt_ = (mode_ == OverlayMode::Password) ||
                       (!has_ext_source && (mode_ == OverlayMode::Picker || mode_ == OverlayMode::Prompt) &&
                        !janet_checktype(raw_items, JANET_FUNCTION) && is_empty_or_nil_items);

    placeholder_ = jhelp::opt_string_field(opts, "placeholder").value_or("");
    if (mode_ == OverlayMode::Password && placeholder_.empty()) { placeholder_ = "Enter Password"; }
    gtk_entry_set_placeholder_text(GTK_ENTRY(entry_), placeholder_.empty() ? nullptr : placeholder_.c_str());

    const bool hide_counter = (mode_ == OverlayMode::WhichKey || mode_ == OverlayMode::Password || is_text_prompt_);
    if (hide_counter) {
        gtk_label_set_text(GTK_LABEL(counter_lbl_), "");
        gtk_widget_set_visible(counter_lbl_, FALSE);
        gtk_widget_add_css_class(entry_, "lr-overlay-entry-no-counter");
    } else {
        gtk_widget_set_visible(counter_lbl_, TRUE);
        gtk_widget_remove_css_class(entry_, "lr-overlay-entry-no-counter");
    }

    gtk_entry_set_visibility(GTK_ENTRY(entry_), mode_ == OverlayMode::Password ? FALSE : TRUE);
    if (mode_ == OverlayMode::Password) { gtk_entry_set_invisible_char(GTK_ENTRY(entry_), 0x2022); }

    counter_override_ = jhelp::opt_string_field(opts, "count-label").value_or("");
    items_source_.reset(raw_items);
    on_change_.reset(jhelp::opt_field(opts, "on-change"));
    on_highlight_.reset(jhelp::opt_field(opts, "on-highlight"));
    on_select_.reset(jhelp::opt_field(opts, "on-select"));
    on_close_.reset(jhelp::opt_field(opts, "on-close"));

    std::string init_query = jhelp::opt_string_field(opts, "query").value_or("");
    set_text_silent(mode_ == OverlayMode::Password ? "" : init_query);

    const bool is_which_key = (mode_ == OverlayMode::WhichKey);
    gtk_widget_set_visible(entry_, is_which_key ? FALSE : TRUE);
    if ((is_which_key || mode_ == OverlayMode::Password || is_text_prompt_) && list_view_) {
        gtk_widget_set_visible(list_view_->widget(), FALSE);
    }
    gtk_widget_set_visible(which_grid_, is_which_key ? TRUE : FALSE);
    App::instance().set_capture_mode(is_which_key);

    if (has_ext_source && !is_which_key && mode_ != OverlayMode::Password && list_view_) {
        active_source_id_ = static_cast<uint64_t>(janet_unwrap_number(ext_source));
        sync_meta_display();
        list_view_->set_source(active_source_id_);
        update_list_visibility();
    } else {
        active_source_id_ = 0;
        refresh_from_source(mode_ == OverlayMode::Password ? "" : init_query);
    }
    gtk_widget_set_visible(root_, TRUE);

    if (!is_which_key) {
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
        set_text_silent("");
        gtk_entry_set_visibility(GTK_ENTRY(entry_), TRUE);
    }
    if (entry_) { gtk_entry_set_placeholder_text(GTK_ENTRY(entry_), nullptr); }
    is_text_prompt_ = false;
    placeholder_.clear();

    if (old_mode != OverlayMode::WhichKey) { App::instance().set_capture_mode(prev_capture_mode_); }

    JanetRoot cb = std::move(on_close_);
    items_source_.reset();
    on_change_.reset();
    on_highlight_.reset();
    on_select_.reset();
    which_items_.clear();
    active_source_id_ = 0;
    if (list_view_) {
        list_view_->set_source(0);
        gtk_widget_set_visible(list_view_->widget(), FALSE);
    }

    if (invoke_callback) {
        if (JanetFunction *fn = cb.as_function()) { JanetVm::instance().pcall(fn, 0, nullptr); }
    }
}

void OverlayPanel::set_text_silent(const std::string &text, int cursor) {
    updating_text_ = true;
    editor_.set_text(text, cursor);
    updating_text_ = false;
}

void OverlayPanel::set_query_silent(const std::string &query) {
    if (!entry_) return;
    set_text_silent(query);
}

void OverlayPanel::set_query(const std::string &query) {
    set_query_silent(query);
    if (entry_) on_entry_changed(GTK_EDITABLE(entry_), this);
}

std::string OverlayPanel::selected_title() const {
    if (mode_ == OverlayMode::WhichKey || !list_view_) return {};
    if (auto it = const_cast<VirtualView *>(list_view_.get())->selected_item()) {
        return it->title;
    }
    return {};
}

int OverlayPanel::selected_index() const {
    if (mode_ == OverlayMode::WhichKey || !list_view_) return -1;
    return list_view_->selected_index();
}

int OverlayPanel::item_count() const {
    if (mode_ == OverlayMode::WhichKey) return static_cast<int>(which_items_.size());
    return list_view_ ? list_view_->total_count() : 0;
}

void OverlayPanel::rebuild_which_key() {
    gtk_widget_remove_css_class(header_box_, "lr-overlay-header-compact");
    if (list_view_) gtk_widget_set_visible(list_view_->widget(), FALSE);
    while (GtkWidget *child = gtk_widget_get_first_child(which_grid_)) {
        gtk_flow_box_remove(GTK_FLOW_BOX(which_grid_), child);
    }
    for (const auto &it : which_items_) {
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
}

void OverlayPanel::set_items(Janet items_val, const std::string &counter_override) {
    JanetRoot items_root(items_val);
    counter_override_ = counter_override;
    if (mode_ == OverlayMode::WhichKey) {
        which_items_.clear();
        const Janet *arr = nullptr;
        int32_t len = 0;
        if (janet_indexed_view(items_root.get(), &arr, &len)) {
            which_items_.reserve(static_cast<size_t>(len));
            for (int32_t i = 0; i < len; ++i) { which_items_.push_back(parse_overlay_item(arr[i])); }
        }
        rebuild_which_key();
        return;
    }

    uint64_t sid = ensure_owned_source();
    if (sid != 0 && JanetVm::instance().is_ready()) {
        JanetTable *patch = janet_table(1);
        JanetRoot patch_root(janet_wrap_table(patch));
        janet_table_put(patch, janet_ckeywordv("items"),
                        janet_checktype(items_root.get(), JANET_NIL) ? janet_wrap_array(janet_array(0))
                                                                     : items_root.get());
        Janet argv[2] = {jhelp::make_id(sid), patch_root.get()};
        Janet out = janet_wrap_nil();
        JanetVm::instance().call_global("ui/source/set!", 2, argv, &out);
    }

    if (list_view_) {
        sync_meta_display();
        active_source_id_ = sid;
        if (list_view_->source_id() != sid) {
            list_view_->set_source(sid);
        } else {
            list_view_->refresh();
        }
    }
    update_list_visibility();

    if (entry_ && gtk_widget_get_visible(entry_)) {
        if (!gtk_widget_has_focus(entry_)) { gtk_widget_grab_focus(entry_); }
        if (mode_ != OverlayMode::Eval) {
            gtk_editable_set_position(GTK_EDITABLE(entry_), -1);
            gtk_editable_select_region(GTK_EDITABLE(entry_), -1, -1);
        }
    }
}

std::string OverlayPanel::current_eval_token(int *out_start_byte, int *out_cursor_byte) const {
    std::string s = editor_.text();
    int char_pos = editor_.state().pos;
    const char *byte_at_cursor = g_utf8_offset_to_pointer(s.c_str(), char_pos);
    size_t pos = static_cast<size_t>(byte_at_cursor - s.c_str());
    size_t start = pos;
    while (start > 0 && is_eval_sym_char(s[start - 1])) { --start; }
    if (out_start_byte) *out_start_byte = static_cast<int>(start);
    if (out_cursor_byte) *out_cursor_byte = static_cast<int>(pos);
    return s.substr(start, pos - start);
}

void OverlayPanel::refresh_from_source(const std::string &query) {
    if (active_source_id_ != 0 && active_source_id_ != owned_source_id_ && list_view_) {
        list_view_->refresh();
        update_list_visibility();
        return;
    }
    Janet src = items_source_.get();
    if (janet_checktype(src, JANET_FUNCTION)) {
        std::string arg_str = query;
        if (mode_ == OverlayMode::Eval) {
            arg_str = current_eval_token();
            if (arg_str.empty()) {
                set_items(janet_wrap_nil(), counter_override_);
                return;
            }
        }
        Janet out = janet_wrap_nil();
        Janet arg = jhelp::make_str(arg_str);
        if (JanetVm::instance().pcall(janet_unwrap_function(src), 1, &arg, &out)) {
            JanetRoot out_root(out);
            set_items(out_root.get(), counter_override_);
        }
    } else if (!janet_checktype(src, JANET_NIL)) {
        set_items(src, counter_override_);
    } else {
        set_items(janet_wrap_nil(), counter_override_);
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
    int cur_sel = 0;
    int total_sel = 0;
    if (list_view_) list_view_->selectable_counts(&cur_sel, &total_sel);
    if (total_sel == 0) {
        gtk_label_set_text(GTK_LABEL(counter_lbl_), "[0/0]");
    } else {
        std::string s = "[" + std::to_string(std::max(1, cur_sel)) + "/" + std::to_string(total_sel) + "]";
        gtk_label_set_text(GTK_LABEL(counter_lbl_), s.c_str());
    }
}

void OverlayPanel::fire_highlight() {
    if (!list_view_) return;
    auto it = list_view_->selected_item();
    if (!it || it->group_header) return;
    if (JanetFunction *fn = on_highlight_.as_function()) {
        Janet arg = it->raw.get();
        JanetVm::instance().pcall(fn, 1, &arg);
    }
}

void OverlayPanel::move_selection(int delta) {
    if (!list_view_ || delta == 0 || list_view_->total_count() <= 0) return;
    list_view_->move_selection(delta);
    if (entry_ && !gtk_widget_has_focus(entry_)) { gtk_widget_grab_focus(entry_); }
}

void OverlayPanel::scroll_list_by(double dy) {
    if (list_view_) list_view_->scroll_by(dy);
}

double OverlayPanel::list_scroll_value() const {
    return list_view_ ? list_view_->scroll_value() : 0.0;
}

bool OverlayPanel::accept_eval_completion() {
    if (mode_ != OverlayMode::Eval || !entry_ || !list_view_) return false;
    auto it = list_view_->selected_item();
    if (!it || it->group_header) return false;
    const std::string sym = !it->id.empty() ? it->id : it->title;
    if (sym.empty()) return false;

    std::string s = editor_.text();
    int start_b = 0, cur_b = 0;
    current_eval_token(&start_b, &cur_b);
    std::string next = s.substr(0, static_cast<size_t>(start_b)) + sym + s.substr(static_cast<size_t>(cur_b));
    int start_char = static_cast<int>(g_utf8_pointer_to_offset(s.c_str(), s.c_str() + start_b));
    int new_char_pos = start_char + static_cast<int>(g_utf8_strlen(sym.c_str(), -1));
    set_text_silent(next, new_char_pos);

    set_items(janet_wrap_nil(), counter_override_);
    return true;
}

void OverlayPanel::activate_selected() {
    if (mode_ == OverlayMode::None) return;
    Janet payload = janet_wrap_nil();
    std::shared_ptr<UiListItemData> sel_item = list_view_ ? list_view_->selected_item() : nullptr;
    if (mode_ == OverlayMode::Eval || mode_ == OverlayMode::Password || is_text_prompt_) {
        const char *txt = gtk_editable_get_text(GTK_EDITABLE(entry_));
        payload = jhelp::make_str(txt ? txt : "");
    } else if (sel_item && !sel_item->group_header) {
        payload = sel_item->raw.get();
    } else {
        const char *txt = gtk_editable_get_text(GTK_EDITABLE(entry_));
        payload = jhelp::make_str(txt ? txt : "");
    }
    JanetRoot payload_root(payload);
    JanetRoot cb = on_select_;
    bool close_after = (mode_ == OverlayMode::Picker || mode_ == OverlayMode::Password ||
                        mode_ == OverlayMode::Search || mode_ == OverlayMode::Eval ||
                        mode_ == OverlayMode::Prompt);
    if (close_after) { close(false); }
    if (JanetFunction *fn = cb.as_function()) {
        Janet argv[1] = {payload_root.get()};
        JanetVm::instance().pcall(fn, 1, argv);
    }
}

void OverlayPanel::activate_raw() {
    if (mode_ == OverlayMode::None || !entry_) return;
    // Submit whatever is currently typed, regardless of the list selection.
    const char *txt = gtk_editable_get_text(GTK_EDITABLE(entry_));
    Janet payload = jhelp::make_str(txt ? txt : "");
    JanetRoot payload_root(payload);
    JanetRoot cb = on_select_;
    bool close_after = (mode_ == OverlayMode::Picker || mode_ == OverlayMode::Password ||
                        mode_ == OverlayMode::Search || mode_ == OverlayMode::Eval ||
                        mode_ == OverlayMode::Prompt);
    if (close_after) { close(false); }
    if (JanetFunction *fn = cb.as_function()) {
        Janet argv[1] = {payload_root.get()};
        JanetVm::instance().pcall(fn, 1, argv);
    }
}

void OverlayPanel::cycle_meta() {
    switch (meta_) {
    case MetaMode::Full: meta_ = MetaMode::Compact; break;
    case MetaMode::Compact: meta_ = MetaMode::Hidden; break;
    case MetaMode::Hidden: meta_ = MetaMode::Full; break;
    }
    sync_meta_display();
}

void OverlayPanel::set_meta_mode(MetaMode mode) {
    if (meta_ != mode) {
        meta_ = mode;
        if (mode_ != OverlayMode::None) sync_meta_display();
    }
}

void OverlayPanel::set_default_width(int px) { default_width_ = std::clamp(px, 480, 1200); }

void OverlayPanel::refresh_completions() { refresh_from_source(current_query()); }

void OverlayPanel::focus_entry() {
    if (!entry_ || mode_ == OverlayMode::None || mode_ == OverlayMode::WhichKey) return;
    if (gtk_widget_has_focus(entry_)) return;
    gtk_widget_grab_focus(entry_);
    gtk_editable_set_position(GTK_EDITABLE(entry_), -1);
    gtk_editable_select_region(GTK_EDITABLE(entry_), -1, -1);
}

std::string OverlayPanel::current_query() const {
    const char *txt = entry_ ? gtk_editable_get_text(GTK_EDITABLE(entry_)) : nullptr;
    return txt ? txt : "";
}

std::string OverlayPanel::entry_text() const {
    const char *txt = entry_ ? gtk_editable_get_text(GTK_EDITABLE(entry_)) : nullptr;
    return txt ? txt : "";
}

bool OverlayPanel::prompt_visible() const { return prompt_lbl_ && gtk_widget_get_visible(prompt_lbl_); }

bool OverlayPanel::counter_visible() const { return counter_lbl_ && gtk_widget_get_visible(counter_lbl_); }

void OverlayPanel::on_entry_changed(GtkEditable *editable, gpointer user_data) {
    auto *self = static_cast<OverlayPanel *>(user_data);
    if (self->updating_text_ || self->mode_ == OverlayMode::None) return;
    self->editor_.sync_from_entry(GTK_ENTRY(editable));
    const char *txt = gtk_editable_get_text(editable);
    std::string q = txt ? txt : "";

    if (JanetFunction *fn = self->on_change_.as_function()) {
        Janet arg = jhelp::make_str(q);
        JanetVm::instance().pcall(fn, 1, &arg);
    }
    if (self->items_source_.is_function() ||
        (self->active_source_id_ != 0 && self->active_source_id_ != self->owned_source_id_)) {
        self->refresh_from_source(q);
    }
}

void OverlayPanel::on_entry_activate(GtkEntry * /*entry*/, gpointer user_data) {
    static_cast<OverlayPanel *>(user_data)->activate_selected();
}

} // namespace lr
