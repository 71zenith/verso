#pragma once

#include "core/types.hpp"
#include "janet/vm.hpp"

#include <gtk/gtk.h>

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace lr {

inline constexpr int kVirtualListMaxWindow = 200;
inline constexpr int kVirtualListDefaultWindow = 64;
inline constexpr int kVirtualListOverscan = 24;

enum class UiListMetaDisplay {
    Full,
    Compact,
    Hidden,
};

struct UiListItemData {
    int index = -1;
    std::string id;
    std::string title;
    std::string subtitle;
    std::string hint;
    std::vector<std::string> badges;
    std::string image_path;
    TexId image_tex_id = 0;
    bool group_header = false;
    bool group = false;
    bool selected = false;
    bool disabled = false;
    JanetRoot raw;
};

struct UiListViewStats {
    int total_count = 0;
    int window_start = 0;
    int window_end = 0;
    int window_cap = kVirtualListMaxWindow;
    int window_requests = 0;
    int last_request_size = 0;
};

class VirtualListView {
public:
    VirtualListView();
    ~VirtualListView();

    VirtualListView(const VirtualListView &) = delete;
    VirtualListView &operator=(const VirtualListView &) = delete;

    GtkWidget *widget() const { return scroll_; }
    GtkWidget *list_widget() const { return list_view_; }

    void set_node_id(FrameId fid, NodeId nid);
    NodeId node_id() const { return node_id_; }
    FrameId frame_id() const { return frame_id_; }

    void set_source(uint64_t source_id);
    uint64_t source_id() const { return source_id_; }
    void refresh();

    void set_meta_display(UiListMetaDisplay mode);
    UiListMetaDisplay meta_display() const { return meta_display_; }
    void set_max_content_height(int px);
    void set_propagate_natural_height(bool prop);
    void set_single_click_activate(bool single_click);
    void set_focusable(bool focusable);
    void set_list_css_class(const std::string &cls);

    void set_callbacks(std::function<void(int, const std::shared_ptr<UiListItemData> &)> on_select,
                       std::function<void(int, const std::shared_ptr<UiListItemData> &)> on_activate);

    int total_count() const { return total_count_; }
    int selected_index() const { return selected_idx_; }
    std::shared_ptr<UiListItemData> selected_item();
    std::shared_ptr<UiListItemData> cached_item(int pos) const;

    bool select_index(int idx, bool emit_event = true);
    void move_selection(int delta);
    void activate_index(int idx);
    void activate_selected();
    void scroll_by(double dy);
    double scroll_value() const;
    void scroll_to_index(int idx);

    int first_selectable_idx();
    int last_selectable_idx();
    void selectable_counts(int *out_selected_ord, int *out_total_selectable) const;

    UiListViewStats stats() const { return stats_; }

    // Called from LrWindowListModel::get_item on unbound window misses.
    void note_cache_miss(int pos);

private:
    bool fetch_window(int start, int end, bool update_total);
    void ensure_window_covers(int idx);
    void schedule_window_fetch();
    void flush_scheduled_fetch();
    void emit_select_event(int idx, const std::shared_ptr<UiListItemData> &item);
    void emit_activate_event(int idx, const std::shared_ptr<UiListItemData> &item);
    bool is_item_selectable(int idx);

    static void on_factory_setup(GtkSignalListItemFactory *factory, GtkListItem *item, gpointer user_data);
    static void on_factory_bind(GtkSignalListItemFactory *factory, GtkListItem *item, gpointer user_data);
    static void on_factory_unbind(GtkSignalListItemFactory *factory, GtkListItem *item, gpointer user_data);
    static void on_selection_changed(GtkSingleSelection *sel, GParamSpec *pspec, gpointer user_data);
    static void on_list_activate(GtkListView *lv, guint position, gpointer user_data);
    static void on_vadj_changed(GtkAdjustment *adj, gpointer user_data);
    static gboolean on_fetch_idle(gpointer user_data);

    FrameId frame_id_ = 0;
    NodeId node_id_ = 0;
    uint64_t source_id_ = 0;

    GtkWidget *scroll_ = nullptr;
    GtkWidget *list_view_ = nullptr;
    GtkSingleSelection *selection_ = nullptr;
    GListModel *model_ = nullptr;
    GtkSignalListItemFactory *factory_ = nullptr;

    UiListMetaDisplay meta_display_ = UiListMetaDisplay::Full;
    std::string list_css_class_ = "lr-vlist";
    bool single_click_activate_ = false;
    bool destroyed_ = false;
    bool syncing_selection_ = false;
    bool in_fetch_ = false;

    int total_count_ = 0;
    int selected_idx_ = -1;
    int win_start_ = 0;
    int win_end_ = 0;
    std::vector<std::shared_ptr<UiListItemData>> win_items_;
    int prev_win_start_ = 0;
    int prev_win_end_ = 0;
    std::vector<std::shared_ptr<UiListItemData>> prev_win_items_;
    double last_vadj_value_ = 0.0;

    int miss_min_ = -1;
    int miss_max_ = -1;
    guint fetch_idle_id_ = 0;
    UiListViewStats stats_{};

    gulong vadj_sig_ = 0;
    gulong sel_sig_ = 0;
    gulong act_sig_ = 0;
    gulong setup_sig_ = 0;
    gulong bind_sig_ = 0;
    gulong unbind_sig_ = 0;

    std::function<void(int, const std::shared_ptr<UiListItemData> &)> on_select_cb_;
    std::function<void(int, const std::shared_ptr<UiListItemData> &)> on_activate_cb_;
};

class UiViewRegistry {
public:
    static UiViewRegistry &instance();

    NodeId create_list_view(FrameId fid, uint64_t source_id, const std::string &owner = "",
                            int max_height = -1, bool single_click = false,
                            const std::string &css_class = "lr-vlist");
    VirtualListView *get(NodeId id);
    bool destroy_for_node(NodeId id);

private:
    UiViewRegistry() = default;
    ~UiViewRegistry() = default;

    std::unordered_map<NodeId, std::unique_ptr<VirtualListView>> views_;
};

} // namespace lr
