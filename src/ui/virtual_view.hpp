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

enum class UiViewPresent {
    List,
    Grid,
};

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
    double progress = 0.0;
    bool group_header = false;
    bool group = false;
    bool selected = false;
    bool disabled = false;
    int indent = 0;
    JanetRoot raw;
};

struct UiSectionSpan {
    int start = 0;
    int end = 0;
    std::string title;
    std::string subtitle;
};

struct UiListViewStats {
    UiViewPresent present = UiViewPresent::List;
    int columns = 4;
    int total_count = 0;
    int window_start = 0;
    int window_end = 0;
    int window_cap = kVirtualListMaxWindow;
    int window_requests = 0;
    int last_request_size = 0;
};

class VirtualView {
public:
    VirtualView();
    ~VirtualView();

    VirtualView(const VirtualView &) = delete;
    VirtualView &operator=(const VirtualView &) = delete;

    GtkWidget *widget() const { return scroll_; }
    GtkWidget *list_widget() const { return item_view_; }

    void set_node_id(FrameId fid, NodeId nid);
    NodeId node_id() const { return node_id_; }
    FrameId frame_id() const { return frame_id_; }

    void set_present(UiViewPresent present);
    UiViewPresent present() const { return present_; }
    void set_columns(int cols);
    int columns() const { return columns_; }
    void set_thumb_height(int px);
    int thumb_height() const { return thumb_height_; }

    void set_source(uint64_t source_id);
    uint64_t source_id() const { return source_id_; }
    void refresh();

    void set_meta_display(UiListMetaDisplay mode);
    UiListMetaDisplay meta_display() const { return meta_display_; }
    void set_sections(std::vector<UiSectionSpan> sections);
    const std::vector<UiSectionSpan> &sections() const { return sections_; }
    void set_wrap_selection(bool wrap) { wrap_selection_ = wrap; }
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
    void move_selection_2d(int dx, int dy);
    void activate_index(int idx);
    void activate_selected();
    void scroll_by(double dy);
    double scroll_value() const;
    void scroll_to_index(int idx);
    void scroll_page(double pages);
    void jump_section(int delta);

    int first_selectable_idx();
    int last_selectable_idx();
    void selectable_counts(int *out_selected_ord, int *out_total_selectable) const;

    UiListViewStats stats() const { return stats_; }

    // Called from LrWindowListModel::get_item on unbound window misses.
    void note_cache_miss(int pos);

private:
    struct PendingThumbSlot {
        GWeakRef *pic_weak = nullptr;
        size_t expected_gen = 0;
    };

    void rebuild_item_view();
    void sync_header_factory();
    std::string effective_css_class() const;
    GdkTexture *cached_thumb_texture(const std::string &path, int target_h) const;
    void store_thumb_texture(const std::string &cache_key, GdkTexture *tex);
    void start_async_thumb(const std::string &path, int target_h, GtkWidget *pic_widget, size_t expected_gen);
    void clear_inflight_thumbs();
    void clear_thumb_cache();
    bool fetch_window(int start, int end, bool update_total);
    void ensure_window_covers(int idx);
    void schedule_window_fetch();
    void flush_scheduled_fetch();
    void emit_select_event(int idx, const std::shared_ptr<UiListItemData> &item);
    void emit_activate_event(int idx, const std::shared_ptr<UiListItemData> &item);
    bool is_item_selectable(int idx);
    int move_in_sectioned_grid(int start_pos, int dx, int dy);

    static void on_factory_setup(GtkSignalListItemFactory *factory, GtkListItem *item, gpointer user_data);
    static void on_factory_bind(GtkSignalListItemFactory *factory, GtkListItem *item, gpointer user_data);
    static void on_factory_unbind(GtkSignalListItemFactory *factory, GtkListItem *item, gpointer user_data);
    static void on_header_setup(GtkSignalListItemFactory *factory, GObject *header, gpointer user_data);
    static void on_header_bind(GtkSignalListItemFactory *factory, GObject *header, gpointer user_data);
    static void on_selection_changed(GtkSingleSelection *sel, GParamSpec *pspec, gpointer user_data);
    static void on_item_activate(GtkWidget *view, guint position, gpointer user_data);
    static void on_vadj_changed(GtkAdjustment *adj, gpointer user_data);
    static gboolean on_fetch_idle(gpointer user_data);

    FrameId frame_id_ = 0;
    NodeId node_id_ = 0;
    uint64_t source_id_ = 0;

    GtkWidget *scroll_ = nullptr;
    GtkWidget *item_view_ = nullptr;
    GtkSingleSelection *selection_ = nullptr;
    GListModel *model_ = nullptr;
    GtkSignalListItemFactory *factory_ = nullptr;
    GtkSignalListItemFactory *header_factory_ = nullptr;

    UiViewPresent present_ = UiViewPresent::List;
    int columns_ = 4;
    int thumb_height_ = 140;
    UiListMetaDisplay meta_display_ = UiListMetaDisplay::Full;
    std::string custom_css_class_;
    std::vector<UiSectionSpan> sections_;
    bool single_click_activate_ = false;
    bool focusable_ = true;
    bool wrap_selection_ = true;
    bool destroyed_ = false;
    bool syncing_selection_ = false;
    bool in_fetch_ = false;

    std::shared_ptr<bool> alive_ = std::make_shared<bool>(true);
    uint64_t thumb_cache_epoch_ = 0;
    std::unordered_map<std::string, GdkTexture *> thumb_cache_;
    std::vector<std::string> thumb_cache_order_;
    std::unordered_map<std::string, std::vector<PendingThumbSlot>> thumb_inflight_;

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
    gulong hdr_setup_sig_ = 0;
    gulong hdr_bind_sig_ = 0;

    std::function<void(int, const std::shared_ptr<UiListItemData> &)> on_select_cb_;
    std::function<void(int, const std::shared_ptr<UiListItemData> &)> on_activate_cb_;
};

class UiViewRegistry {
public:
    static UiViewRegistry &instance();

    NodeId create_view(FrameId fid, UiViewPresent present, uint64_t source_id,
                       const std::string &owner = "", int max_height = -1,
                       bool single_click = false, const std::string &css_class = "",
                       int columns = 4, int thumb_height = 140);
    NodeId create_list_view(FrameId fid, uint64_t source_id, const std::string &owner = "",
                            int max_height = -1, bool single_click = false,
                            const std::string &css_class = "");
    VirtualView *get(NodeId id);
    std::shared_ptr<VirtualView> hold(NodeId id);
    bool destroy_for_node(NodeId id);

private:
    UiViewRegistry() = default;
    ~UiViewRegistry() = default;

    std::unordered_map<NodeId, std::shared_ptr<VirtualView>> views_;
};

} // namespace lr
