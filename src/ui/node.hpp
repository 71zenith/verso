#pragma once

#include "core/types.hpp"
#include "janet/vm.hpp"

#include <gtk/gtk.h>

#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>
#include <variant>
#include <vector>

namespace lr {

/// Named layout regions supported by each Frame (top/bottom chrome, sidebars, center panes, floating overlay).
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

/// Widget backing kind for retained UiNode handles (:native wraps an existing GtkWidget).
enum class UiNodeKind {
    Native,
    Box,
    Label,
    Spacer,
    Entry,
    Button,
    Scroll,
    Split,
    Flow,
    Image,
    Canvas,
    Text,
};

std::optional<UiNodeKind> ui_node_kind_from_name(std::string_view name);
const char *ui_node_kind_name(UiNodeKind k);

enum UiEventBit : uint32_t {
    UI_EV_NONE         = 0,
    UI_EV_CLICK        = 1u << 0,
    UI_EV_PRESS        = 1u << 1,
    UI_EV_RELEASE      = 1u << 2,
    UI_EV_DOUBLE_CLICK = 1u << 3,
    UI_EV_HOVER        = 1u << 4,
    UI_EV_LEAVE        = 1u << 5,
    UI_EV_SCROLL       = 1u << 6,
    UI_EV_RESIZE       = 1u << 7,
    UI_EV_CHANGE       = 1u << 8,
    UI_EV_ACTIVATE     = 1u << 9,
    UI_EV_CONTEXT_MENU = 1u << 10,
    UI_EV_SELECT       = 1u << 11,
    UI_EV_DRAG         = 1u << 12,
    UI_EV_FOCUS_IN     = 1u << 13,
    UI_EV_FOCUS_OUT    = 1u << 14,
};

std::optional<UiEventBit> ui_event_bit_from_name(std::string_view name);
const char *ui_event_bit_name(UiEventBit bit);

struct UiEvent {
    UiEventBit bit = UI_EV_NONE;
    NodeId target = 0;
    FrameId frame_id = 0;
    double x = 0.0;
    double y = 0.0;
    double root_x = 0.0;
    double root_y = 0.0;
    double dx = 0.0;
    double dy = 0.0;
    double w = 0.0;
    double h = 0.0;
    int button = 0;
    int n_press = 0;
    uint32_t modifiers = 0;
    std::string phase;
    std::string text;
    NodeId item_id = 0;
    int index = -1;
    std::shared_ptr<JanetRoot> item_payload;
};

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

struct UiCanvasOp {
    enum class Kind { Clear, Rect, RectRel, Line, LineRel };
    Kind kind = Kind::Rect;
    double x = 0.0;
    double y = 0.0;
    double w = 0.0;
    double h = 0.0;
    double line_width = 1.0;
    RgbaColor color{1.0f, 1.0f, 1.0f, 1.0f};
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

    // Event watch state & lazily attached GTK controllers/signals.
    uint32_t event_mask = 0;
    GtkEventController *click_ctrl = nullptr;
    GtkEventController *motion_ctrl = nullptr;
    GtkEventController *scroll_ctrl = nullptr;
    GtkEventController *drag_ctrl = nullptr;
    GtkEventController *focus_ctrl = nullptr;
    double drag_start_x = 0.0;
    double drag_start_y = 0.0;
    guint resize_tick_id = 0;
    int last_observed_w = -1;
    int last_observed_h = -1;
    gulong changed_sig = 0;
    gulong activate_sig = 0;
    gulong clicked_sig = 0;
    gulong child_activated_sig = 0;
    BufId editor_buf_id = 0;
    ViewId view_id = 0;
    PaneId pane_id = 0;
    std::vector<UiCanvasOp> canvas_ops;
};

void detach_widget_from_gtk_parent(GtkWidget *w);
void apply_pointer_events(GtkWidget *w, bool allow);

/// Main-thread singleton owning retained GtkWidget node handles, region attachment,
/// property bags, event watches, and layout coalescing across all Frames.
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
    UiNode *find_by_pane(PaneId pid);
    const UiNode *find_by_pane(PaneId pid) const;
    NodeId node_id_for_pane(PaneId pid) const;
    void collect_frame_panes(FrameId fid, std::vector<PaneId> &out) const;
    NodeId parent_of(NodeId id) const;
    void link_native_child(NodeId parent_id, NodeId child_id);
    bool has_ancestor_event(NodeId id, uint32_t bit_mask) const;
    bool has_ancestor_event(GtkWidget *w, uint32_t bit_mask);

    bool append(NodeId parent_id, NodeId child_id);
    bool insert(NodeId parent_id, NodeId child_id, int index);
    bool remove(NodeId child_id);

    bool set_prop(NodeId id, const std::string &key, const UiPropValue &val);
    bool set_canvas_ops(NodeId id, std::vector<UiCanvasOp> ops);
    std::optional<UiPropValue> get_prop(NodeId id, const std::string &key) const;
    std::optional<UiRect> rect(NodeId id);

    bool set_event_watch(NodeId id, uint32_t mask);
    void detach_all_controllers(UiNode &n);
    void emit_event(const UiEvent &ev);
    void flush_coalesced();
    bool check_and_record_gdk_event(const void *gdk_ev, uint32_t bit);

    uint64_t next_float_order() { return ++float_order_seq_; }

private:
    UiNodeRegistry() = default;
    ~UiNodeRegistry() = default;

    void sync_node_controllers(UiNode &n);
    void connect_default_widget_signals(UiNode &n);
    void dispatch_event_to_janet(const UiEvent &ev);

    struct CoalesceKey {
        NodeId node = 0;
        uint32_t bit = 0;
        bool operator==(const CoalesceKey &o) const { return node == o.node && bit == o.bit; }
    };

    std::unordered_map<NodeId, UiNode> nodes_;
    std::unordered_map<GtkWidget *, NodeId> widget_to_id_;
    std::unordered_map<PaneId, NodeId> pane_to_node_;
    uint64_t float_order_seq_ = 0;

    std::vector<std::pair<CoalesceKey, UiEvent>> pending_coalesced_;
    guint coalesce_idle_id_ = 0;
    const void *last_gdk_event_ = nullptr;
    uint32_t last_gdk_event_mask_ = 0;
};

} // namespace lr
