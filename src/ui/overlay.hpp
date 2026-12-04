#pragma once

#include "core/types.hpp"
#include "janet/vm.hpp"
#include "ui/editor.hpp"

#include <gtk/gtk.h>

#include <string>
#include <vector>

namespace lr {

enum class OverlayMode {
    None,
    Picker,
    Search,
    WhichKey,
    Password,
    Eval,
    Prompt,
};

enum class MetaMode {
    Full,
    Compact,
    Hidden,
};

struct OverlayItem {
    std::string id;
    std::string title;
    std::string sub;
    std::string hint;
    bool group_header = false;
    bool group = false;
    JanetRoot raw;
};

class OverlayPanel {
public:
    OverlayPanel();
    ~OverlayPanel() = default;

    GtkWidget *widget() const { return root_; }
    // The overlay prompt is an input surface backed by a generic EditorModel,
    // so the editor/* cfuns work here as well as in a REPL pane.
    EditorModel &editor() { return editor_; }
    bool is_open() const { return mode_ != OverlayMode::None; }
    OverlayMode mode() const { return mode_; }
    // Stable keyword form of the mode, passed verbatim to Janet hooks.
    const char *mode_keyword() const;

    void open(FrameId owner_frame, Janet opts);
    void close(bool invoke_callback = true);
    void set_items(Janet items_val, const std::string &counter_override = {});
    void set_query(const std::string &query);
    // Replace the prompt text without firing "changed"; history navigation in
    // Janet owns the refresh policy for its own steps.
    void set_query_silent(const std::string &query);
    void move_selection(int delta);
    void scroll_list_by(double dy);
    double list_scroll_value() const;
    bool accept_eval_completion();
    void activate_selected();
    // Submit the raw entry text as the on-select payload (ignores list selection).
    void activate_raw();
    // Narrow primitives invoked by Janet cfuns; they contain no key policy.
    void refresh_completions();
    void focus_entry();
    void cycle_meta();
    void set_meta_mode(MetaMode mode);
    void set_default_width(int px);
    int default_width() const { return default_width_; }
    std::string current_query() const;
    // Read-only getter for the GTK editable text in the overlay entry.
    std::string entry_text() const;
    const std::string &placeholder() const { return placeholder_; }
    bool prompt_visible() const;
    bool counter_visible() const;
    int selected_index() const { return selected_idx_; }
    std::string selected_title() const;
    int item_count() const { return static_cast<int>(items_.size()); }

private:
    std::string current_eval_token(int *out_start_byte = nullptr, int *out_cursor_byte = nullptr) const;
    void set_text_silent(const std::string &text, int cursor = -1);
    void rebuild_rows();
    void refresh_from_source(const std::string &query);
    void update_counter();
    void fire_highlight();
    void ensure_selected_visible();
    int first_selectable_idx() const;
    int last_selectable_idx() const;

    static void on_entry_changed(GtkEditable *editable, gpointer user_data);
    static void on_entry_activate(GtkEntry *entry, gpointer user_data);
    static void on_row_selected(GtkListBox *box, GtkListBoxRow *row, gpointer user_data);
    static void on_row_activated(GtkListBox *box, GtkListBoxRow *row, gpointer user_data);

    FrameId owner_frame_ = 0;
    OverlayMode mode_ = OverlayMode::None;
    MetaMode meta_ = MetaMode::Compact;
    int default_width_ = 640;
    bool prev_capture_mode_ = true;
    // Suppresses the entry's "changed" callback for purely internal resets
    // (open/close), not for editor/* edits driven by Janet.
    bool updating_text_ = false;
    bool is_text_prompt_ = false;
    std::string placeholder_;

    GtkWidget *root_ = nullptr;
    GtkWidget *header_box_ = nullptr;
    GtkWidget *prompt_lbl_ = nullptr;
    GtkWidget *entry_ = nullptr;
    GtkWidget *counter_lbl_ = nullptr;
    GtkWidget *scroll_ = nullptr;
    GtkWidget *list_box_ = nullptr;
    GtkWidget *which_grid_ = nullptr;

    JanetRoot items_source_;
    JanetRoot on_change_;
    JanetRoot on_highlight_;
    JanetRoot on_select_;
    JanetRoot on_close_;

    EditorModel editor_;
    std::vector<OverlayItem> items_;
    int selected_idx_ = -1;
    std::string counter_override_;
};

} // namespace lr
