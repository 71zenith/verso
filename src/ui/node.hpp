#pragma once

#include "core/types.hpp"

#include <gtk/gtk.h>

#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>
#include <variant>
#include <vector>

namespace lr {

enum class UiRegion {
    None,
    Top,
    Bottom,
    Left,
    Right,
    Center,
    Float,
};

std::optional<UiRegion> ui_region_from_name(std::string_view name);
const char *ui_region_name(UiRegion r);

enum class UiNodeKind {
    Native,
    Box,
    Label,
    Spacer,
};

std::optional<UiNodeKind> ui_node_kind_from_name(std::string_view name);
const char *ui_node_kind_name(UiNodeKind k);

struct UiRect {
    int x = 0;
    int y = 0;
    int w = 0;
    int h = 0;
};

struct UiKeyword {
    std::string name;
};

using UiPropValue = std::variant<std::monostate, bool, double, std::string, UiKeyword>;

// RAII wrapper around GLib GWeakRef for safely anchoring floats to non-node widgets.
class WeakWidgetRef {
public:
    WeakWidgetRef() { g_weak_ref_init(&ref_, nullptr); }
    ~WeakWidgetRef() { g_weak_ref_clear(&ref_); }

    WeakWidgetRef(const WeakWidgetRef &other) {
        g_weak_ref_init(&ref_, nullptr);
        if (gpointer obj = g_weak_ref_get(const_cast<GWeakRef *>(&other.ref_))) {
            g_weak_ref_set(&ref_, obj);
            g_object_unref(obj);
        }
    }

    WeakWidgetRef &operator=(const WeakWidgetRef &other) {
        if (this != &other) {
            gpointer obj = g_weak_ref_get(const_cast<GWeakRef *>(&other.ref_));
            g_weak_ref_set(&ref_, obj);
            if (obj) g_object_unref(obj);
        }
        return *this;
    }

    WeakWidgetRef(WeakWidgetRef &&other) noexcept {
        g_weak_ref_init(&ref_, nullptr);
        if (gpointer obj = g_weak_ref_get(&other.ref_)) {
            g_weak_ref_set(&ref_, obj);
            g_object_unref(obj);
        }
        g_weak_ref_set(&other.ref_, nullptr);
    }

    WeakWidgetRef &operator=(WeakWidgetRef &&other) noexcept {
        if (this != &other) {
            gpointer obj = g_weak_ref_get(&other.ref_);
            g_weak_ref_set(&ref_, obj);
            if (obj) g_object_unref(obj);
            g_weak_ref_set(&other.ref_, nullptr);
        }
        return *this;
    }

    void set(GtkWidget *w) { g_weak_ref_set(&ref_, w); }
    void clear() { g_weak_ref_set(&ref_, nullptr); }

    GtkWidget *lock() const {
        gpointer obj = g_weak_ref_get(const_cast<GWeakRef *>(&ref_));
        return obj ? GTK_WIDGET(obj) : nullptr;
    }

    bool has_target() const {
        gpointer obj = g_weak_ref_get(const_cast<GWeakRef *>(&ref_));
        if (!obj) return false;
        g_object_unref(obj);
        return true;
    }

private:
    GWeakRef ref_{};
};

enum class UiAnchorKind {
    Top,
    Bottom,
    Left,
    Right,
    Center,
    TopLeft,
    TopRight,
    BottomLeft,
    BottomRight,
    Point,
    Cursor,
    Node,
};

enum class UiEdge {
    Top,
    Bottom,
    Left,
    Right,
    Center,
};

enum class UiAlign {
    Start,
    Center,
    End,
};

struct UiPlacement {
    UiAnchorKind anchor = UiAnchorKind::Top;
    NodeId anchor_node = 0;
    WeakWidgetRef anchor_widget;
    bool has_edge = false;
    UiEdge edge = UiEdge::Top;
    UiAlign align = UiAlign::Center;
    int offset_x = 0;
    int offset_y = 0;
    bool has_x = false;
    bool has_y = false;
    int x = 0;
    int y = 0;
    int width = -1;
    int height = -1;
    int min_width = -1;
    int max_width = -1;
    int min_height = -1;
    int max_height = -1;
    int extra_width = 0;
    int margin_top = 0;
    int margin_right = 0;
    int margin_bottom = 0;
    int margin_left = 0;
    bool has_fallback = false;
    int fallback_x = 0;
    int fallback_y_from_bottom = 0;
    bool flip = false;
    int z = 0;
    bool pointer_events = true;
    bool modal = false;
};

struct UiNode {
    NodeId id = 0;
    FrameId frame_id = 0;
    UiNodeKind kind = UiNodeKind::Native;
    GtkWidget *widget = nullptr;
    NodeId parent = 0;
    UiRegion region = UiRegion::None;
    std::vector<NodeId> children;
    std::unordered_map<std::string, UiPropValue> props;
    std::string owner;
    bool alive = false;
    bool builtin = false;
    UiRect last_rect{};
    bool has_placement = false;
    bool placement_dirty = false;
    UiPlacement placement{};
    uint64_t float_order = 0;
};

void detach_widget_from_gtk_parent(GtkWidget *w);
void apply_pointer_events(GtkWidget *w, bool allow);

class UiNodeRegistry {
public:
    static UiNodeRegistry &instance();

    NodeId register_native(FrameId fid, GtkWidget *widget, const std::string &name = {}, bool builtin = true);
    NodeId create(FrameId fid, UiNodeKind kind,
                  const std::unordered_map<std::string, UiPropValue> &initial_props = {},
                  const std::string &owner = {});
    bool destroy(NodeId id, bool allow_builtin = false);
    void destroy_frame_nodes(FrameId fid);

    bool alive(NodeId id) const;
    UiNode *get(NodeId id);
    const UiNode *get(NodeId id) const;
    UiNode *find_by_widget(GtkWidget *w);

    bool append(NodeId parent_id, NodeId child_id);
    bool insert(NodeId parent_id, NodeId child_id, int index);
    bool remove(NodeId child_id);

    bool set_prop(NodeId id, const std::string &key, const UiPropValue &val);
    std::optional<UiPropValue> get_prop(NodeId id, const std::string &key) const;
    std::optional<UiRect> rect(NodeId id);

    uint64_t next_float_order() { return ++float_order_seq_; }

private:
    UiNodeRegistry() = default;
    ~UiNodeRegistry() = default;

    std::unordered_map<NodeId, UiNode> nodes_;
    std::unordered_map<GtkWidget *, NodeId> widget_to_id_;
    uint64_t float_order_seq_ = 0;
};

} // namespace lr
