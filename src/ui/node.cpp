#include "ui/node.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"
#include "ui/buffer_view.hpp"
#include "ui/editor.hpp"
#include "ui/frame.hpp"
#include "ui/virtual_view.hpp"

#include <algorithm>
#include <cmath>
#include <stdexcept>

namespace lr {

namespace {

void assert_main_thread() {
    if (JanetVm::instance().is_ready() && !JanetVm::instance().is_main_thread()) {
        throw std::runtime_error("ui node operation must run on main thread");
    }
}

std::optional<std::string_view> prop_as_string(const UiPropValue &v) {
    if (const auto *s = std::get_if<std::string>(&v)) return std::string_view(*s);
    if (const auto *kw = std::get_if<UiKeyword>(&v)) return std::string_view(kw->name);
    return std::nullopt;
}

GtkOrientation parse_orientation_prop(const UiPropValue &v) {
    if (auto sv = prop_as_string(v)) {
        if (*sv == "horizontal") return GTK_ORIENTATION_HORIZONTAL;
    }
    return GTK_ORIENTATION_VERTICAL;
}

int parse_int_prop(const UiPropValue &v, int fallback = 0) {
    if (const auto *num = std::get_if<double>(&v)) {
        if (std::isfinite(*num)) {
            return static_cast<int>(std::clamp(*num, -100000.0, 100000.0));
        }
    }
    return fallback;
}

bool parse_bool_prop(const UiPropValue &v) {
    if (const auto *b = std::get_if<bool>(&v)) return *b;
    if (std::holds_alternative<std::monostate>(v)) return false;
    return true;
}

GtkAlign parse_align_prop(const UiPropValue &v) {
    if (auto sv = prop_as_string(v)) {
        if (*sv == "start") return GTK_ALIGN_START;
        if (*sv == "center") return GTK_ALIGN_CENTER;
        if (*sv == "end") return GTK_ALIGN_END;
    }
    return GTK_ALIGN_FILL;
}

const char *align_prop_name(GtkAlign a) {
    switch (a) {
    case GTK_ALIGN_START: return "start";
    case GTK_ALIGN_CENTER: return "center";
    case GTK_ALIGN_END: return "end";
    case GTK_ALIGN_FILL:
    case GTK_ALIGN_BASELINE_FILL:
    case GTK_ALIGN_BASELINE_CENTER:
        break;
    }
    return "fill";
}

GtkPolicyType parse_policy_prop(const UiPropValue &v) {
    if (auto sv = prop_as_string(v)) {
        if (*sv == "never") return GTK_POLICY_NEVER;
        if (*sv == "always") return GTK_POLICY_ALWAYS;
        if (*sv == "external") return GTK_POLICY_EXTERNAL;
    }
    return GTK_POLICY_AUTOMATIC;
}

GtkSelectionMode parse_selection_prop(const UiPropValue &v) {
    if (auto sv = prop_as_string(v)) {
        if (*sv == "single") return GTK_SELECTION_SINGLE;
        if (*sv == "browse") return GTK_SELECTION_BROWSE;
        if (*sv == "multiple") return GTK_SELECTION_MULTIPLE;
    }
    return GTK_SELECTION_NONE;
}

GtkContentFit parse_content_fit_prop(const UiPropValue &v) {
    if (auto sv = prop_as_string(v)) {
        if (*sv == "cover") return GTK_CONTENT_FIT_COVER;
        if (*sv == "fill") return GTK_CONTENT_FIT_FILL;
        if (*sv == "scale-down") return GTK_CONTENT_FIT_SCALE_DOWN;
    }
    return GTK_CONTENT_FIT_CONTAIN;
}

PangoEllipsizeMode parse_ellipsize_prop(const UiPropValue &v, const char **out_name) {
    if (auto sv = prop_as_string(v)) {
        if (*sv == "start") { if (out_name) *out_name = "start"; return PANGO_ELLIPSIZE_START; }
        if (*sv == "middle") { if (out_name) *out_name = "middle"; return PANGO_ELLIPSIZE_MIDDLE; }
        if (*sv == "end") { if (out_name) *out_name = "end"; return PANGO_ELLIPSIZE_END; }
    }
    if (out_name) *out_name = "none";
    return PANGO_ELLIPSIZE_NONE;
}

GtkWrapMode parse_wrap_mode_prop(const UiPropValue &v, const char **out_name) {
    if (const auto *b = std::get_if<bool>(&v)) {
        if (out_name) *out_name = *b ? "word-char" : "none";
        return *b ? GTK_WRAP_WORD_CHAR : GTK_WRAP_NONE;
    }
    if (std::holds_alternative<std::monostate>(v)) {
        if (out_name) *out_name = "none";
        return GTK_WRAP_NONE;
    }
    if (auto sv = prop_as_string(v)) {
        if (*sv == "none") { if (out_name) *out_name = "none"; return GTK_WRAP_NONE; }
        if (*sv == "char") { if (out_name) *out_name = "char"; return GTK_WRAP_CHAR; }
        if (*sv == "word") { if (out_name) *out_name = "word"; return GTK_WRAP_WORD; }
    }
    if (out_name) *out_name = "word-char";
    return GTK_WRAP_WORD_CHAR;
}

uint64_t parse_id_prop(const UiPropValue &v) {
    if (const auto *num = std::get_if<double>(&v)) {
        if (std::isfinite(*num) && *num > 0.0) {
            return static_cast<uint64_t>(std::llround(*num));
        }
    }
    return 0;
}

void apply_label_text(UiNode &node) {
    if (!node.widget || !GTK_IS_LABEL(node.widget)) return;
    std::string txt;
    if (auto it = node.props.find("text"); it != node.props.end()) {
        if (auto sv = prop_as_string(it->second)) txt.assign(*sv);
    }
    bool markup = false;
    if (auto mit = node.props.find("markup"); mit != node.props.end()) {
        markup = parse_bool_prop(mit->second);
    }
    if (markup) gtk_label_set_markup(GTK_LABEL(node.widget), txt.c_str());
    else gtk_label_set_text(GTK_LABEL(node.widget), txt.c_str());
}

NodeId decode_node_id(gpointer user_data) {
    return static_cast<NodeId>(reinterpret_cast<uintptr_t>(user_data));
}

gpointer encode_node_id(NodeId id) {
    return reinterpret_cast<gpointer>(static_cast<uintptr_t>(id));
}

template <typename Fn>
void for_each_css_token(std::string_view sv, Fn &&fn) {
    size_t i = 0;
    while (i < sv.size()) {
        while (i < sv.size() && (sv[i] == ' ' || sv[i] == '\t' || sv[i] == '\n' || sv[i] == '\r')) ++i;
        if (i >= sv.size()) break;
        size_t j = i;
        while (j < sv.size() && sv[j] != ' ' && sv[j] != '\t' && sv[j] != '\n' && sv[j] != '\r') ++j;
        fn(std::string(sv.substr(i, j - i)));
        i = j;
    }
}

void on_native_pane_click(GtkGestureClick * /*g*/, int /*n*/, double /*x*/, double /*y*/, gpointer user_data) {
    NodeId nid = decode_node_id(user_data);
    UiNode *n = UiNodeRegistry::instance().get(nid);
    if (n && n->alive && n->pane_id != 0) {
        App::instance().focus_pane_by_id(n->pane_id);
    }
}

void draw_canvas_node(GtkDrawingArea * /*area*/, cairo_t *cr, int width, int height, gpointer user_data) {
    UiNode *n = UiNodeRegistry::instance().get(decode_node_id(user_data));
    if (!n || !n->alive || width <= 0 || height <= 0) return;
    for (const auto &op : n->canvas_ops) {
        cairo_set_source_rgba(cr, op.color.r, op.color.g, op.color.b, op.color.a);
        switch (op.kind) {
        case UiCanvasOp::Kind::Clear:
            cairo_rectangle(cr, 0.0, 0.0, static_cast<double>(width), static_cast<double>(height));
            cairo_fill(cr);
            break;
        case UiCanvasOp::Kind::Rect:
            cairo_rectangle(cr, op.x, op.y, op.w, op.h);
            cairo_fill(cr);
            break;
        case UiCanvasOp::Kind::RectRel:
            cairo_rectangle(cr, op.x * width, op.y * height, op.w * width, op.h * height);
            cairo_fill(cr);
            break;
        case UiCanvasOp::Kind::Line:
            cairo_set_line_width(cr, op.line_width);
            cairo_set_line_cap(cr, CAIRO_LINE_CAP_BUTT);
            cairo_move_to(cr, op.x, op.y);
            cairo_line_to(cr, op.w, op.h);
            cairo_stroke(cr);
            break;
        case UiCanvasOp::Kind::LineRel:
            cairo_set_line_width(cr, op.line_width);
            cairo_set_line_cap(cr, CAIRO_LINE_CAP_BUTT);
            cairo_move_to(cr, op.x * width, op.y * height);
            cairo_line_to(cr, op.w * width, op.h * height);
            cairo_stroke(cr);
            break;
        }
    }
}

} // namespace

std::optional<UiRegion> ui_region_from_name(std::string_view name) {
    if (name == "top") return UiRegion::Top;
    if (name == "bottom") return UiRegion::Bottom;
    if (name == "left") return UiRegion::Left;
    if (name == "right") return UiRegion::Right;
    if (name == "center") return UiRegion::Center;
    if (name == "float") return UiRegion::Float;
    return std::nullopt;
}

const char *ui_region_name(UiRegion r) {
    switch (r) {
    case UiRegion::None: return "none";
    case UiRegion::Top: return "top";
    case UiRegion::Bottom: return "bottom";
    case UiRegion::Left: return "left";
    case UiRegion::Right: return "right";
    case UiRegion::Center: return "center";
    case UiRegion::Float: return "float";
    }
    return "none";
}

std::optional<UiNodeKind> ui_node_kind_from_name(std::string_view name) {
    if (name == "native") return UiNodeKind::Native;
    if (name == "box") return UiNodeKind::Box;
    if (name == "label") return UiNodeKind::Label;
    if (name == "spacer") return UiNodeKind::Spacer;
    if (name == "entry") return UiNodeKind::Entry;
    if (name == "button") return UiNodeKind::Button;
    if (name == "scroll") return UiNodeKind::Scroll;
    if (name == "split") return UiNodeKind::Split;
    if (name == "flow") return UiNodeKind::Flow;
    if (name == "image") return UiNodeKind::Image;
    if (name == "canvas") return UiNodeKind::Canvas;
    if (name == "text") return UiNodeKind::Text;
    return std::nullopt;
}

const char *ui_node_kind_name(UiNodeKind k) {
    switch (k) {
    case UiNodeKind::Native: return "native";
    case UiNodeKind::Box: return "box";
    case UiNodeKind::Label: return "label";
    case UiNodeKind::Spacer: return "spacer";
    case UiNodeKind::Entry: return "entry";
    case UiNodeKind::Button: return "button";
    case UiNodeKind::Scroll: return "scroll";
    case UiNodeKind::Split: return "split";
    case UiNodeKind::Flow: return "flow";
    case UiNodeKind::Image: return "image";
    case UiNodeKind::Canvas: return "canvas";
    case UiNodeKind::Text: return "text";
    }
    return "native";
}

std::optional<UiEventBit> ui_event_bit_from_name(std::string_view name) {
    if (name == "click") return UI_EV_CLICK;
    if (name == "press") return UI_EV_PRESS;
    if (name == "release") return UI_EV_RELEASE;
    if (name == "double-click") return UI_EV_DOUBLE_CLICK;
    if (name == "hover") return UI_EV_HOVER;
    if (name == "leave") return UI_EV_LEAVE;
    if (name == "scroll") return UI_EV_SCROLL;
    if (name == "resize") return UI_EV_RESIZE;
    if (name == "change") return UI_EV_CHANGE;
    if (name == "activate") return UI_EV_ACTIVATE;
    if (name == "context-menu") return UI_EV_CONTEXT_MENU;
    if (name == "select") return UI_EV_SELECT;
    if (name == "drag") return UI_EV_DRAG;
    if (name == "focus-in") return UI_EV_FOCUS_IN;
    if (name == "focus-out") return UI_EV_FOCUS_OUT;
    return std::nullopt;
}

const char *ui_event_bit_name(UiEventBit bit) {
    switch (bit) {
    case UI_EV_CLICK: return "click";
    case UI_EV_PRESS: return "press";
    case UI_EV_RELEASE: return "release";
    case UI_EV_DOUBLE_CLICK: return "double-click";
    case UI_EV_HOVER: return "hover";
    case UI_EV_LEAVE: return "leave";
    case UI_EV_SCROLL: return "scroll";
    case UI_EV_RESIZE: return "resize";
    case UI_EV_CHANGE: return "change";
    case UI_EV_ACTIVATE: return "activate";
    case UI_EV_CONTEXT_MENU: return "context-menu";
    case UI_EV_SELECT: return "select";
    case UI_EV_DRAG: return "drag";
    case UI_EV_FOCUS_IN: return "focus-in";
    case UI_EV_FOCUS_OUT: return "focus-out";
    case UI_EV_NONE: break;
    }
    return "unknown";
}

void detach_widget_from_gtk_parent(GtkWidget *w) {
    if (!w) return;
    GtkWidget *parent = gtk_widget_get_parent(w);
    if (!parent) return;
    if (GTK_IS_BOX(parent)) {
        gtk_box_remove(GTK_BOX(parent), w);
    } else if (GTK_IS_OVERLAY(parent)) {
        if (gtk_overlay_get_child(GTK_OVERLAY(parent)) != w) {
            gtk_overlay_remove_overlay(GTK_OVERLAY(parent), w);
        }
    } else if (GTK_IS_VIEWPORT(parent)) {
        GtkWidget *gp = gtk_widget_get_parent(parent);
        gtk_viewport_set_child(GTK_VIEWPORT(parent), nullptr);
        if (gp && GTK_IS_SCROLLED_WINDOW(gp)) {
            gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(gp), nullptr);
        }
    } else if (GTK_IS_SCROLLED_WINDOW(parent)) {
        gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(parent), nullptr);
    } else if (GTK_IS_PANED(parent)) {
        if (gtk_paned_get_start_child(GTK_PANED(parent)) == w) {
            gtk_paned_set_start_child(GTK_PANED(parent), nullptr);
        } else if (gtk_paned_get_end_child(GTK_PANED(parent)) == w) {
            gtk_paned_set_end_child(GTK_PANED(parent), nullptr);
        }
    } else if (GTK_IS_FLOW_BOX_CHILD(parent)) {
        GtkWidget *fb = gtk_widget_get_parent(parent);
        gtk_flow_box_child_set_child(GTK_FLOW_BOX_CHILD(parent), nullptr);
        if (fb && GTK_IS_FLOW_BOX(fb)) {
            gtk_flow_box_remove(GTK_FLOW_BOX(fb), parent);
        }
    } else {
        gtk_widget_unparent(w);
    }
}

void apply_pointer_events(GtkWidget *w, bool allow) {
    if (!w) return;
    gtk_widget_set_can_target(w, allow ? TRUE : FALSE);
    for (GtkWidget *child = gtk_widget_get_first_child(w); child != nullptr;
         child = gtk_widget_get_next_sibling(child)) {
        apply_pointer_events(child, allow);
    }
}

UiNodeRegistry &UiNodeRegistry::instance() {
    static UiNodeRegistry reg;
    return reg;
}

NodeId UiNodeRegistry::register_native(FrameId fid, GtkWidget *widget, const std::string &name, bool builtin) {
    assert_main_thread();
    if (fid == 0 || !widget || !GTK_IS_WIDGET(widget)) {
        throw std::runtime_error("ui/node: invalid frame or widget");
    }
    if (auto existing = widget_to_id_.find(widget); existing != widget_to_id_.end()) {
        return existing->second;
    }

    g_object_ref_sink(widget);
    NodeId id = next_handle_id();
    UiNode node;
    node.id = id;
    node.frame_id = fid;
    node.kind = UiNodeKind::Native;
    node.widget = widget;
    node.alive = true;
    node.builtin = builtin;
    if (!name.empty()) {
        node.props["name"] = UiKeyword{name};
    }

    nodes_.emplace(id, std::move(node));
    widget_to_id_.emplace(widget, id);
    return id;
}

NodeId UiNodeRegistry::create(FrameId fid, UiNodeKind kind,
                              const std::unordered_map<std::string, UiPropValue> &initial_props,
                              const std::string &owner) {
    assert_main_thread();
    if (fid == 0 || !App::instance().get_frame(fid)) {
        throw std::runtime_error("ui/node/new: invalid or closed frame");
    }

    GtkWidget *widget = nullptr;
    switch (kind) {
    case UiNodeKind::Native:
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
        gtk_widget_set_hexpand(widget, TRUE);
        gtk_widget_set_vexpand(widget, TRUE);
        break;
    case UiNodeKind::Box: {
        GtkOrientation orient = GTK_ORIENTATION_VERTICAL;
        if (auto it = initial_props.find("orientation"); it != initial_props.end()) {
            orient = parse_orientation_prop(it->second);
        }
        int spacing = 0;
        if (auto it = initial_props.find("spacing"); it != initial_props.end()) {
            spacing = std::max(0, parse_int_prop(it->second, 0));
        } else if (auto it_gap = initial_props.find("gap"); it_gap != initial_props.end()) {
            spacing = std::max(0, parse_int_prop(it_gap->second, 0));
        }
        widget = gtk_box_new(orient, spacing);
        break;
    }
    case UiNodeKind::Label: {
        std::string txt;
        if (auto it = initial_props.find("text"); it != initial_props.end()) {
            if (auto sv = prop_as_string(it->second)) txt.assign(*sv);
        }
        widget = gtk_label_new(txt.c_str());
        break;
    }
    case UiNodeKind::Spacer:
        widget = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
        gtk_widget_set_hexpand(widget, TRUE);
        break;
    case UiNodeKind::Entry:
        widget = gtk_entry_new();
        break;
    case UiNodeKind::Button:
        widget = gtk_button_new();
        break;
    case UiNodeKind::Scroll: {
        widget = gtk_scrolled_window_new();
        GtkScrolledWindow *sw = GTK_SCROLLED_WINDOW(widget);
        gtk_scrolled_window_set_policy(sw, GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
        gtk_scrolled_window_set_propagate_natural_width(sw, TRUE);
        gtk_scrolled_window_set_propagate_natural_height(sw, TRUE);
        break;
    }
    case UiNodeKind::Split: {
        GtkOrientation orient = GTK_ORIENTATION_HORIZONTAL;
        if (auto it = initial_props.find("orientation"); it != initial_props.end()) {
            orient = parse_orientation_prop(it->second);
        }
        widget = gtk_paned_new(orient);
        gtk_paned_set_wide_handle(GTK_PANED(widget), FALSE);
        gtk_paned_set_resize_start_child(GTK_PANED(widget), TRUE);
        gtk_paned_set_resize_end_child(GTK_PANED(widget), TRUE);
        break;
    }
    case UiNodeKind::Flow: {
        widget = gtk_flow_box_new();
        GtkFlowBox *fb = GTK_FLOW_BOX(widget);
        gtk_flow_box_set_selection_mode(fb, GTK_SELECTION_NONE);
        gtk_flow_box_set_activate_on_single_click(fb, TRUE);
        break;
    }
    case UiNodeKind::Image:
        widget = gtk_picture_new();
        gtk_picture_set_can_shrink(GTK_PICTURE(widget), TRUE);
        gtk_picture_set_content_fit(GTK_PICTURE(widget), GTK_CONTENT_FIT_CONTAIN);
        break;
    case UiNodeKind::Canvas:
        widget = gtk_drawing_area_new();
        break;
    case UiNodeKind::Text:
        widget = gtk_text_view_new();
        gtk_text_view_set_editable(GTK_TEXT_VIEW(widget), FALSE);
        gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(widget), FALSE);
        gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(widget), GTK_WRAP_WORD_CHAR);
        break;
    }

    if (!widget) {
        throw std::runtime_error("ui/node/new: failed to create widget");
    }

    g_object_ref_sink(widget);
    NodeId id = next_handle_id();
    UiNode node;
    node.id = id;
    node.frame_id = fid;
    node.kind = kind;
    node.widget = widget;
    node.owner = owner;
    node.alive = true;
    node.builtin = false;
    if (kind == UiNodeKind::Spacer) {
        node.props["hexpand"] = true;
    }

    nodes_.emplace(id, std::move(node));
    widget_to_id_.emplace(widget, id);
    if (kind == UiNodeKind::Canvas) {
        gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(widget), draw_canvas_node, encode_node_id(id), nullptr);
    } else if (kind == UiNodeKind::Native) {
        GtkGesture *click = gtk_gesture_click_new();
        g_signal_connect(click, "pressed", G_CALLBACK(on_native_pane_click), encode_node_id(id));
        gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(click));
    }

    // Apply pane/pane-id before view so BufferView attachment sees the pane context immediately.
    if (auto pit = initial_props.find("pane"); pit != initial_props.end()) {
        set_prop(id, pit->first, pit->second);
    }
    if (auto pid_it = initial_props.find("pane-id"); pid_it != initial_props.end()) {
        set_prop(id, pid_it->first, pid_it->second);
    }
    for (const auto &[k, v] : initial_props) {
        if (k == "frame" || k == "owner" || k == "pane" || k == "pane-id" || k == "view") continue;
        set_prop(id, k, v);
    }
    if (auto vit = initial_props.find("view"); vit != initial_props.end()) {
        set_prop(id, vit->first, vit->second);
    }
    if (UiNode *created = get(id)) {
        connect_default_widget_signals(*created);
    }
    return id;
}

bool UiNodeRegistry::destroy(NodeId id, bool allow_builtin) {
    assert_main_thread();
    auto it = nodes_.find(id);
    if (it == nodes_.end() || !it->second.alive) return false;
    if (it->second.builtin && !allow_builtin) {
        throw std::runtime_error("ui/node/destroy!: cannot destroy built-in frame node");
    }

    std::vector<NodeId> kids = it->second.children;
    for (NodeId kid : kids) {
        destroy(kid, allow_builtin);
    }

    it = nodes_.find(id);
    if (it == nodes_.end() || !it->second.alive) return false;

    UiNode &node = it->second;
    if (!pending_coalesced_.empty()) {
        pending_coalesced_.erase(
            std::remove_if(pending_coalesced_.begin(), pending_coalesced_.end(),
                           [id](const auto &kv) { return kv.first.node == id; }),
            pending_coalesced_.end());
        if (pending_coalesced_.empty() && coalesce_idle_id_ != 0) {
            g_source_remove(coalesce_idle_id_);
            coalesce_idle_id_ = 0;
        }
    }
    detach_all_controllers(node);
    UiViewRegistry::instance().destroy_for_node(id);
    if (node.view_id != 0) {
        BufferViewRegistry::instance().detach_from_node(id);
        it = nodes_.find(id);
        if (it == nodes_.end() || !it->second.alive) return false;
    }

    UiNode &node_ref = it->second;
    if (node_ref.pane_id != 0) {
        if (auto pit = pane_to_node_.find(node_ref.pane_id);
            pit != pane_to_node_.end() && pit->second == id) {
            pane_to_node_.erase(pit);
        }
        node_ref.pane_id = 0;
    }

    if (node_ref.parent != 0) {
        if (auto pit = nodes_.find(node_ref.parent); pit != nodes_.end()) {
            auto &pc = pit->second.children;
            pc.erase(std::remove(pc.begin(), pc.end(), id), pc.end());
        }
        node_ref.parent = 0;
    }
    if (node_ref.region != UiRegion::None) {
        if (Frame *f = App::instance().get_frame(node_ref.frame_id)) {
            f->detach_from_region(id);
        }
        node_ref.region = UiRegion::None;
    }
    if (node_ref.widget) {
        detach_widget_from_gtk_parent(node_ref.widget);
        widget_to_id_.erase(node_ref.widget);
        g_object_unref(node_ref.widget);
        node_ref.widget = nullptr;
    }
    node_ref.alive = false;
    nodes_.erase(it);
    return true;
}

void UiNodeRegistry::destroy_frame_nodes(FrameId fid) {
    assert_main_thread();
    if (fid == 0) return;

    auto collect = [&](auto pred) {
        std::vector<NodeId> ids;
        for (const auto &[nid, node] : nodes_) {
            if (node.frame_id == fid && node.alive && pred(node)) {
                ids.push_back(nid);
            }
        }
        return ids;
    };

    for (NodeId id : collect([](const UiNode &n) { return n.region == UiRegion::Float && n.parent == 0; })) {
        destroy(id, true);
    }
    for (NodeId id : collect([](const UiNode &n) { return n.region != UiRegion::None && n.parent == 0; })) {
        destroy(id, true);
    }
    while (true) {
        NodeId next_id = 0;
        for (const auto &[nid, node] : nodes_) {
            if (node.frame_id == fid && node.alive) {
                next_id = nid;
                break;
            }
        }
        if (next_id == 0) break;
        destroy(next_id, true);
    }
}

bool UiNodeRegistry::alive(NodeId id) const {
    auto it = nodes_.find(id);
    return it != nodes_.end() && it->second.alive;
}

UiNode *UiNodeRegistry::get(NodeId id) {
    auto it = nodes_.find(id);
    return (it != nodes_.end() && it->second.alive) ? &it->second : nullptr;
}

const UiNode *UiNodeRegistry::get(NodeId id) const {
    auto it = nodes_.find(id);
    return (it != nodes_.end() && it->second.alive) ? &it->second : nullptr;
}

UiNode *UiNodeRegistry::find_by_widget(GtkWidget *w) {
    if (!w) return nullptr;
    auto it = widget_to_id_.find(w);
    if (it == widget_to_id_.end()) return nullptr;
    return get(it->second);
}

UiNode *UiNodeRegistry::find_by_pane(PaneId pid) {
    if (pid == 0) return nullptr;
    auto it = pane_to_node_.find(pid);
    if (it == pane_to_node_.end()) return nullptr;
    return get(it->second);
}

const UiNode *UiNodeRegistry::find_by_pane(PaneId pid) const {
    if (pid == 0) return nullptr;
    auto it = pane_to_node_.find(pid);
    if (it == pane_to_node_.end()) return nullptr;
    return get(it->second);
}

NodeId UiNodeRegistry::node_id_for_pane(PaneId pid) const {
    const UiNode *n = find_by_pane(pid);
    return n ? n->id : 0;
}

void UiNodeRegistry::collect_frame_panes(FrameId fid, std::vector<PaneId> &out) const {
    Frame *f = App::instance().get_frame(fid);
    if (!f) return;
    NodeId ws_id = f->named_node("workspace");
    if (ws_id == 0) return;
    auto dfs = [&](auto &self, NodeId nid) -> void {
        const UiNode *n = get(nid);
        if (!n) return;
        if (n->pane_id != 0) {
            out.push_back(n->pane_id);
        }
        for (NodeId cid : n->children) {
            self(self, cid);
        }
    };
    dfs(dfs, ws_id);
}

bool UiNodeRegistry::append(NodeId parent_id, NodeId child_id) {
    return insert(parent_id, child_id, -1);
}

bool UiNodeRegistry::insert(NodeId parent_id, NodeId child_id, int index) {
    assert_main_thread();
    UiNode *parent = get(parent_id);
    UiNode *child = get(child_id);
    if (!parent || !child) {
        throw std::runtime_error("ui/node/insert!: node is not alive");
    }
    if (parent->frame_id != child->frame_id) {
        throw std::runtime_error("ui/node/insert!: cross-frame reparenting is rejected");
    }
    if (parent_id == child_id) {
        throw std::runtime_error("ui/node/insert!: cannot parent node to itself");
    }
    for (NodeId cur = parent->parent; cur != 0;) {
        if (cur == child_id) {
            throw std::runtime_error("ui/node/insert!: cycle detected in node tree");
        }
        const UiNode *anc = get(cur);
        cur = anc ? anc->parent : 0;
    }
    bool is_container = parent->widget &&
                        (GTK_IS_BOX(parent->widget) || GTK_IS_SCROLLED_WINDOW(parent->widget) ||
                         GTK_IS_PANED(parent->widget) || GTK_IS_FLOW_BOX(parent->widget));
    if (!is_container) {
        throw std::runtime_error("ui/node/insert!: parent node is not a container widget");
    }
    if (!child->widget) {
        throw std::runtime_error("ui/node/insert!: child node has no widget");
    }

    if (child->parent != 0) {
        if (UiNode *old_parent = get(child->parent)) {
            auto &oc = old_parent->children;
            oc.erase(std::remove(oc.begin(), oc.end(), child_id), oc.end());
        }
        child->parent = 0;
    }
    if (child->region != UiRegion::None) {
        if (Frame *f = App::instance().get_frame(child->frame_id)) {
            f->detach_from_region(child_id);
        }
        child->region = UiRegion::None;
    }
    detach_widget_from_gtk_parent(child->widget);

    if (GTK_IS_BOX(parent->widget)) {
        int count = static_cast<int>(parent->children.size());
        int pos = (index < 0 || index >= count) ? count : index;

        if (pos >= count) {
            gtk_box_append(GTK_BOX(parent->widget), child->widget);
            parent->children.push_back(child_id);
        } else if (pos == 0) {
            gtk_box_prepend(GTK_BOX(parent->widget), child->widget);
            parent->children.insert(parent->children.begin(), child_id);
        } else {
            UiNode *sibling = get(parent->children[static_cast<size_t>(pos - 1)]);
            if (sibling && sibling->widget) {
                gtk_box_insert_child_after(GTK_BOX(parent->widget), child->widget, sibling->widget);
            } else {
                gtk_box_append(GTK_BOX(parent->widget), child->widget);
            }
            parent->children.insert(parent->children.begin() + pos, child_id);
        }
    } else if (GTK_IS_SCROLLED_WINDOW(parent->widget)) {
        std::vector<NodeId> prev_kids = parent->children;
        for (NodeId okid : prev_kids) {
            if (UiNode *old_n = get(okid)) {
                old_n->parent = 0;
                if (old_n->widget) detach_widget_from_gtk_parent(old_n->widget);
            }
        }
        parent->children.clear();
        gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(parent->widget), child->widget);
        parent->children.push_back(child_id);
    } else if (GTK_IS_PANED(parent->widget)) {
        GtkPaned *paned = GTK_PANED(parent->widget);
        bool use_start = (index == 0) || (index < 0 && gtk_paned_get_start_child(paned) == nullptr);
        GtkWidget *old_slot = use_start ? gtk_paned_get_start_child(paned) : gtk_paned_get_end_child(paned);
        if (old_slot) {
            if (UiNode *old_n = find_by_widget(old_slot)) {
                old_n->parent = 0;
                auto &pc = parent->children;
                pc.erase(std::remove(pc.begin(), pc.end(), old_n->id), pc.end());
            }
        }
        if (use_start) {
            gtk_paned_set_start_child(paned, child->widget);
        } else {
            gtk_paned_set_end_child(paned, child->widget);
        }
        parent->children.clear();
        if (UiNode *sn = find_by_widget(gtk_paned_get_start_child(paned))) {
            parent->children.push_back(sn->id);
        }
        if (UiNode *en = find_by_widget(gtk_paned_get_end_child(paned))) {
            parent->children.push_back(en->id);
        }
    } else if (GTK_IS_FLOW_BOX(parent->widget)) {
        int count = static_cast<int>(parent->children.size());
        int pos = (index < 0 || index >= count) ? count : index;
        gtk_flow_box_insert(GTK_FLOW_BOX(parent->widget), child->widget, pos >= count ? -1 : pos);
        if (!gtk_widget_get_focusable(parent->widget)) {
            if (GtkWidget *wrapper = gtk_widget_get_parent(child->widget); wrapper && GTK_IS_FLOW_BOX_CHILD(wrapper)) {
                gtk_widget_set_focusable(wrapper, FALSE);
            }
        }
        parent->children.insert(parent->children.begin() + pos, child_id);
    }

    child->parent = parent_id;
    child->region = UiRegion::None;
    return true;
}

bool UiNodeRegistry::remove(NodeId child_id) {
    assert_main_thread();
    UiNode *child = get(child_id);
    if (!child) return false;

    bool changed = false;
    if (child->parent != 0) {
        if (UiNode *old_parent = get(child->parent)) {
            auto &oc = old_parent->children;
            oc.erase(std::remove(oc.begin(), oc.end(), child_id), oc.end());
        }
        child->parent = 0;
        changed = true;
    }
    if (child->region != UiRegion::None) {
        if (Frame *f = App::instance().get_frame(child->frame_id)) {
            f->detach_from_region(child_id);
        }
        child->region = UiRegion::None;
        changed = true;
    }
    if (child->widget && gtk_widget_get_parent(child->widget) != nullptr) {
        detach_widget_from_gtk_parent(child->widget);
        changed = true;
    }
    return changed;
}

bool UiNodeRegistry::set_prop(NodeId id, const std::string &key, const UiPropValue &val) {
    assert_main_thread();
    UiNode *node = get(id);
    if (!node || !node->widget) return false;

    if (key == "pane" || key == "pane-id") {
        PaneId new_pid = static_cast<PaneId>(parse_id_prop(val));
        if (node->pane_id != 0 && node->pane_id != new_pid) {
            if (auto pit = pane_to_node_.find(node->pane_id);
                pit != pane_to_node_.end() && pit->second == id) {
                pane_to_node_.erase(pit);
            }
        }
        node->pane_id = new_pid;
        if (new_pid != 0) {
            pane_to_node_[new_pid] = id;
            node->props["pane"] = static_cast<double>(new_pid);
            node->props["pane-id"] = static_cast<double>(new_pid);
            if (!gtk_widget_has_css_class(node->widget, "lr-pane-focused") &&
                !gtk_widget_has_css_class(node->widget, "lr-pane-unfocused")) {
                gtk_widget_add_css_class(node->widget, "lr-pane-unfocused");
            }
        } else {
            node->props.erase("pane");
            node->props.erase("pane-id");
        }
        if (node->view_id != 0) {
            BufferViewRegistry::instance().set_pane_context(node->view_id, new_pid);
        }
        return true;
    }
    if (key == "view") {
        ViewId vid = static_cast<ViewId>(parse_id_prop(val));
        if (vid == 0) {
            BufferViewRegistry::instance().detach_from_node(id);
            return true;
        }
        if (!BufferViewRegistry::instance().attach_to_node(vid, id)) {
            return false;
        }
        if (UiNode *refreshed = get(id)) {
            refreshed->props["view"] = static_cast<double>(vid);
        }
        return true;
    }
    if (key == "visible") {
        bool vis = parse_bool_prop(val);
        gtk_widget_set_visible(node->widget, vis ? TRUE : FALSE);
        node->props[key] = vis;
        return true;
    }
    if (key == "enabled" || key == "sensitive") {
        bool en = parse_bool_prop(val);
        gtk_widget_set_sensitive(node->widget, en ? TRUE : FALSE);
        node->props[key] = en;
        return true;
    }
    if (key == "focusable") {
        bool foc = parse_bool_prop(val);
        gtk_widget_set_focusable(node->widget, foc ? TRUE : FALSE);
        node->props[key] = foc;
        return true;
    }
    if (key == "tooltip") {
        if (auto sv = prop_as_string(val); sv && !sv->empty()) {
            std::string tip(*sv);
            gtk_widget_set_tooltip_text(node->widget, tip.c_str());
            node->props[key] = tip;
        } else {
            gtk_widget_set_tooltip_text(node->widget, nullptr);
            node->props.erase(key);
        }
        return true;
    }
    if (key == "width" || key == "height") {
        int req_w = -1, req_h = -1;
        gtk_widget_get_size_request(node->widget, &req_w, &req_h);
        int v = parse_int_prop(val, -1);
        if (v < -1) v = -1;
        if (key == "width") req_w = v;
        else req_h = v;
        gtk_widget_set_size_request(node->widget, req_w, req_h);
        if (v >= 0) node->props[key] = static_cast<double>(v);
        else node->props.erase(key);
        return true;
    }
    if (key == "margin") {
        int m = std::max(0, parse_int_prop(val, 0));
        gtk_widget_set_margin_top(node->widget, m);
        gtk_widget_set_margin_bottom(node->widget, m);
        gtk_widget_set_margin_start(node->widget, m);
        gtk_widget_set_margin_end(node->widget, m);
        node->props[key] = static_cast<double>(m);
        return true;
    }
    if (key == "margin-top") {
        int m = std::max(0, parse_int_prop(val, 0));
        gtk_widget_set_margin_top(node->widget, m);
        node->props[key] = static_cast<double>(m);
        return true;
    }
    if (key == "margin-bottom") {
        int m = std::max(0, parse_int_prop(val, 0));
        gtk_widget_set_margin_bottom(node->widget, m);
        node->props[key] = static_cast<double>(m);
        return true;
    }
    if (key == "margin-left" || key == "margin-start") {
        int m = std::max(0, parse_int_prop(val, 0));
        gtk_widget_set_margin_start(node->widget, m);
        node->props[key] = static_cast<double>(m);
        return true;
    }
    if (key == "margin-right" || key == "margin-end") {
        int m = std::max(0, parse_int_prop(val, 0));
        gtk_widget_set_margin_end(node->widget, m);
        node->props[key] = static_cast<double>(m);
        return true;
    }
    if (key == "halign") {
        GtkAlign al = parse_align_prop(val);
        gtk_widget_set_halign(node->widget, al);
        node->props[key] = UiKeyword{align_prop_name(al)};
        return true;
    }
    if (key == "valign") {
        GtkAlign al = parse_align_prop(val);
        gtk_widget_set_valign(node->widget, al);
        node->props[key] = UiKeyword{align_prop_name(al)};
        return true;
    }
    if (key == "css-class") {
        if (auto old_it = node->props.find(key); old_it != node->props.end()) {
            if (auto old_cls = prop_as_string(old_it->second); old_cls && !old_cls->empty()) {
                for_each_css_token(*old_cls, [&](const std::string &tok) {
                    gtk_widget_remove_css_class(node->widget, tok.c_str());
                });
            }
        }
        if (auto cls = prop_as_string(val); cls && !cls->empty()) {
            std::string cls_str(*cls);
            for_each_css_token(cls_str, [&](const std::string &tok) {
                gtk_widget_add_css_class(node->widget, tok.c_str());
            });
            node->props[key] = cls_str;
        } else {
            node->props.erase(key);
        }
        return true;
    }
    if (key == "max-width-chars" && GTK_IS_LABEL(node->widget)) {
        int mc = parse_int_prop(val, -1);
        if (mc < -1) mc = -1;
        gtk_label_set_max_width_chars(GTK_LABEL(node->widget), mc);
        if (mc >= 0) node->props[key] = static_cast<double>(mc);
        else node->props.erase(key);
        return true;
    }
    if (key == "text" || key == "label") {
        std::string txt;
        if (auto sv = prop_as_string(val)) txt.assign(*sv);
        if (GTK_IS_LABEL(node->widget)) {
            node->props["text"] = txt;
            apply_label_text(*node);
            return true;
        }
        if (GTK_IS_BUTTON(node->widget)) {
            gtk_button_set_label(GTK_BUTTON(node->widget), txt.c_str());
            node->props[key] = txt;
            return true;
        }
        if (GTK_IS_EDITABLE(node->widget)) {
            gtk_editable_set_text(GTK_EDITABLE(node->widget), txt.c_str());
            node->props["text"] = txt;
            return true;
        }
        if (GTK_IS_TEXT_VIEW(node->widget)) {
            if (GtkTextBuffer *tb = gtk_text_view_get_buffer(GTK_TEXT_VIEW(node->widget))) {
                gtk_text_buffer_set_text(tb, txt.c_str(), static_cast<gint>(txt.size()));
            }
            node->props["text"] = txt;
            return true;
        }
        return false;
    }
    if (key == "markup" && GTK_IS_LABEL(node->widget)) {
        node->props["markup"] = parse_bool_prop(val);
        apply_label_text(*node);
        return true;
    }
    if (key == "xalign" && GTK_IS_LABEL(node->widget)) {
        double xa = 0.0;
        if (const auto *num = std::get_if<double>(&val)) {
            if (std::isfinite(*num)) xa = std::clamp(*num, 0.0, 1.0);
        }
        gtk_label_set_xalign(GTK_LABEL(node->widget), static_cast<float>(xa));
        node->props["xalign"] = xa;
        return true;
    }
    if (key == "ellipsize" && GTK_IS_LABEL(node->widget)) {
        const char *ename = "none";
        PangoEllipsizeMode em = parse_ellipsize_prop(val, &ename);
        gtk_label_set_ellipsize(GTK_LABEL(node->widget), em);
        node->props["ellipsize"] = UiKeyword{ename};
        return true;
    }
    if ((key == "icon" || key == "icon-name") && GTK_IS_BUTTON(node->widget)) {
        if (auto sv = prop_as_string(val); sv && !sv->empty()) {
            std::string ic(*sv);
            gtk_button_set_icon_name(GTK_BUTTON(node->widget), ic.c_str());
            node->props[key] = ic;
        } else {
            gtk_button_set_icon_name(GTK_BUTTON(node->widget), nullptr);
            node->props.erase(key);
        }
        return true;
    }
    if (key == "editable" && GTK_IS_EDITABLE(node->widget)) {
        bool ed = parse_bool_prop(val);
        gtk_editable_set_editable(GTK_EDITABLE(node->widget), ed ? TRUE : FALSE);
        node->props[key] = ed;
        return true;
    }
    if (key == "wrap" && GTK_IS_LABEL(node->widget)) {
        bool wr = parse_bool_prop(val);
        gtk_label_set_wrap(GTK_LABEL(node->widget), wr ? TRUE : FALSE);
        node->props[key] = wr;
        return true;
    }
    if (key == "placeholder" && GTK_IS_ENTRY(node->widget)) {
        std::string ph;
        if (auto sv = prop_as_string(val)) ph.assign(*sv);
        gtk_entry_set_placeholder_text(GTK_ENTRY(node->widget), ph.empty() ? nullptr : ph.c_str());
        node->props[key] = ph;
        return true;
    }
    if (key == "password" && GTK_IS_ENTRY(node->widget)) {
        bool pw = parse_bool_prop(val);
        gtk_entry_set_visibility(GTK_ENTRY(node->widget), pw ? FALSE : TRUE);
        if (pw) {
            gtk_entry_set_invisible_char(GTK_ENTRY(node->widget), 0x2022);
        }
        node->props[key] = pw;
        return true;
    }
    if ((key == "cursor" || key == "cursor-position") && GTK_IS_EDITABLE(node->widget)) {
        int pos = std::max(-1, parse_int_prop(val, -1));
        if (node->editor_buf_id != 0) {
            if (auto ebuf = App::instance().get_buffer(node->editor_buf_id)) {
                int target_pos = (pos < 0) ? ebuf->editor.state().len : pos;
                ebuf->editor.set_cursor(target_pos);
                int actual = ebuf->editor.state().pos;
                node->props["cursor"] = static_cast<double>(actual);
                return true;
            }
        }
        gtk_editable_set_position(GTK_EDITABLE(node->widget), pos);
        if (pos < 0) {
            gtk_editable_select_region(GTK_EDITABLE(node->widget), -1, -1);
        } else {
            gtk_editable_select_region(GTK_EDITABLE(node->widget), pos, pos);
        }
        node->props["cursor"] = static_cast<double>(pos);
        return true;
    }
    if (key == "editor-buffer" && GTK_IS_ENTRY(node->widget)) {
        if (node->editor_buf_id != 0) {
            if (auto prev_buf = App::instance().get_buffer(node->editor_buf_id)) {
                prev_buf->editor.detach_entry(GTK_ENTRY(node->widget));
            }
            node->editor_buf_id = 0;
        }
        BufId bid = parse_id_prop(val);
        if (bid != 0) {
            if (auto ebuf = App::instance().get_buffer(bid)) {
                node->editor_buf_id = bid;
                ebuf->editor.attach_entry(GTK_ENTRY(node->widget));
                ebuf->editor.sync_views();
                node->props[key] = static_cast<double>(bid);
                return true;
            }
        }
        node->props.erase(key);
        return true;
    }
    if (GTK_IS_TEXT_VIEW(node->widget)) {
        GtkTextView *tv = GTK_TEXT_VIEW(node->widget);
        if (key == "editable") {
            bool ed = parse_bool_prop(val);
            gtk_text_view_set_editable(tv, ed ? TRUE : FALSE);
            node->props[key] = ed;
            return true;
        }
        if (key == "cursor-visible") {
            bool cv = parse_bool_prop(val);
            gtk_text_view_set_cursor_visible(tv, cv ? TRUE : FALSE);
            node->props[key] = cv;
            return true;
        }
        if (key == "wrap") {
            const char *wname = "word-char";
            GtkWrapMode wm = parse_wrap_mode_prop(val, &wname);
            gtk_text_view_set_wrap_mode(tv, wm);
            node->props[key] = UiKeyword{wname};
            return true;
        }
        if (key == "buffer") {
            BufId bid = parse_id_prop(val);
            if (bid != 0) {
                if (auto tbuf = App::instance().get_buffer(bid)) {
                    GtkTextBuffer *tb = (tbuf->type == BufType::Repl)
                        ? repl_output_for_buffer(bid)
                        : tbuf->text_buffer;
                    if (tb) {
                        gtk_text_view_set_buffer(tv, tb);
                        node->props[key] = static_cast<double>(bid);
                        return true;
                    }
                }
            }
            node->props.erase(key);
            return true;
        }
        if (key == "scroll-end") {
            if (parse_bool_prop(val)) {
                if (GtkTextBuffer *tb = gtk_text_view_get_buffer(tv)) {
                    GtkTextIter end;
                    gtk_text_buffer_get_end_iter(tb, &end);
                    GtkTextMark *mark = gtk_text_buffer_get_mark(tb, "lr-repl-end");
                    if (!mark) {
                        mark = gtk_text_buffer_create_mark(tb, "lr-repl-end", &end, FALSE);
                    } else {
                        gtk_text_buffer_move_mark(tb, mark, &end);
                    }
                    gtk_text_view_scroll_to_mark(tv, mark, 0.0, TRUE, 0.0, 1.0);
                }
            }
            return true;
        }
    }
    if (key == "orientation") {
        if (GTK_IS_ORIENTABLE(node->widget)) {
            GtkOrientation orient = parse_orientation_prop(val);
            gtk_orientable_set_orientation(GTK_ORIENTABLE(node->widget), orient);
            node->props[key] = UiKeyword{orient == GTK_ORIENTATION_HORIZONTAL ? "horizontal" : "vertical"};
            return true;
        }
        return false;
    }
    if (key == "spacing" || key == "gap") {
        if (GTK_IS_BOX(node->widget)) {
            int sp = std::max(0, parse_int_prop(val, 0));
            gtk_box_set_spacing(GTK_BOX(node->widget), sp);
            node->props[key] = static_cast<double>(sp);
            return true;
        }
        if (GTK_IS_FLOW_BOX(node->widget)) {
            guint sp = static_cast<guint>(std::max(0, parse_int_prop(val, 0)));
            gtk_flow_box_set_row_spacing(GTK_FLOW_BOX(node->widget), sp);
            gtk_flow_box_set_column_spacing(GTK_FLOW_BOX(node->widget), sp);
            node->props[key] = static_cast<double>(sp);
            return true;
        }
        return false;
    }
    if (GTK_IS_FLOW_BOX(node->widget)) {
        GtkFlowBox *fb = GTK_FLOW_BOX(node->widget);
        if (key == "row-spacing") {
            guint sp = static_cast<guint>(std::max(0, parse_int_prop(val, 0)));
            gtk_flow_box_set_row_spacing(fb, sp);
            node->props[key] = static_cast<double>(sp);
            return true;
        }
        if (key == "column-spacing") {
            guint sp = static_cast<guint>(std::max(0, parse_int_prop(val, 0)));
            gtk_flow_box_set_column_spacing(fb, sp);
            node->props[key] = static_cast<double>(sp);
            return true;
        }
        if (key == "min-children-per-line") {
            guint mc = static_cast<guint>(std::max(0, parse_int_prop(val, 0)));
            gtk_flow_box_set_min_children_per_line(fb, mc);
            node->props[key] = static_cast<double>(mc);
            return true;
        }
        if (key == "max-children-per-line") {
            guint mc = static_cast<guint>(std::max(1, parse_int_prop(val, 7)));
            gtk_flow_box_set_max_children_per_line(fb, mc);
            node->props[key] = static_cast<double>(mc);
            return true;
        }
        if (key == "homogeneous") {
            bool hm = parse_bool_prop(val);
            gtk_flow_box_set_homogeneous(fb, hm ? TRUE : FALSE);
            node->props[key] = hm;
            return true;
        }
        if (key == "selection") {
            gtk_flow_box_set_selection_mode(fb, parse_selection_prop(val));
            node->props[key] = val;
            return true;
        }
    }
    if (GTK_IS_SCROLLED_WINDOW(node->widget)) {
        GtkScrolledWindow *sw = GTK_SCROLLED_WINDOW(node->widget);
        if (key == "scroll-y" || key == "offset") {
            double y = 0.0;
            if (const auto *num = std::get_if<double>(&val)) y = std::max(0.0, *num);
            if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(sw)) {
                double max_y = std::max(0.0, gtk_adjustment_get_upper(vadj) - gtk_adjustment_get_page_size(vadj));
                y = std::min(y, max_y);
                gtk_adjustment_set_value(vadj, y);
            }
            node->props["scroll-y"] = y;
            return true;
        }
        if (key == "scroll-end") {
            if (parse_bool_prop(val)) {
                if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(sw)) {
                    double upper = gtk_adjustment_get_upper(vadj);
                    double page = gtk_adjustment_get_page_size(vadj);
                    if (upper > page && page > 1.0) {
                        double max_y = std::max(0.0, upper - page);
                        gtk_adjustment_set_value(vadj, max_y);
                        node->props["scroll-y"] = max_y;
                    }
                }
            }
            return true;
        }
        if (key == "scroll-x") {
            double x = 0.0;
            if (const auto *num = std::get_if<double>(&val)) x = std::max(0.0, *num);
            if (GtkAdjustment *hadj = gtk_scrolled_window_get_hadjustment(sw)) {
                gtk_adjustment_set_value(hadj, x);
            }
            node->props["scroll-x"] = x;
            return true;
        }
        if (key == "hpolicy" || key == "vpolicy") {
            GtkPolicyType hp = GTK_POLICY_NEVER;
            GtkPolicyType vp = GTK_POLICY_AUTOMATIC;
            gtk_scrolled_window_get_policy(sw, &hp, &vp);
            if (key == "hpolicy") hp = parse_policy_prop(val);
            else vp = parse_policy_prop(val);
            gtk_scrolled_window_set_policy(sw, hp, vp);
            node->props[key] = val;
            return true;
        }
        if (key == "min-content-width") {
            int cw = parse_int_prop(val, -1);
            gtk_scrolled_window_set_min_content_width(sw, cw);
            node->props[key] = static_cast<double>(cw);
            return true;
        }
        if (key == "min-content-height") {
            int ch = parse_int_prop(val, -1);
            gtk_scrolled_window_set_min_content_height(sw, ch);
            node->props[key] = static_cast<double>(ch);
            return true;
        }
        if (key == "max-content-width") {
            int cw = parse_int_prop(val, -1);
            gtk_scrolled_window_set_max_content_width(sw, cw);
            node->props[key] = static_cast<double>(cw);
            return true;
        }
        if (key == "max-content-height") {
            int ch = parse_int_prop(val, -1);
            gtk_scrolled_window_set_max_content_height(sw, ch);
            node->props[key] = static_cast<double>(ch);
            return true;
        }
        if (key == "propagate-natural-width") {
            bool pr = parse_bool_prop(val);
            gtk_scrolled_window_set_propagate_natural_width(sw, pr ? TRUE : FALSE);
            node->props[key] = pr;
            return true;
        }
        if (key == "propagate-natural-height") {
            bool pr = parse_bool_prop(val);
            gtk_scrolled_window_set_propagate_natural_height(sw, pr ? TRUE : FALSE);
            node->props[key] = pr;
            return true;
        }
    }
    if (GTK_IS_PANED(node->widget)) {
        GtkPaned *pn = GTK_PANED(node->widget);
        if (key == "position") {
            int pos = std::max(0, parse_int_prop(val, 0));
            gtk_paned_set_position(pn, pos);
            node->props[key] = static_cast<double>(pos);
            return true;
        }
        if (key == "resize-start") {
            bool b = parse_bool_prop(val);
            gtk_paned_set_resize_start_child(pn, b ? TRUE : FALSE);
            node->props[key] = b;
            return true;
        }
        if (key == "resize-end") {
            bool b = parse_bool_prop(val);
            gtk_paned_set_resize_end_child(pn, b ? TRUE : FALSE);
            node->props[key] = b;
            return true;
        }
        if (key == "shrink-start") {
            bool b = parse_bool_prop(val);
            gtk_paned_set_shrink_start_child(pn, b ? TRUE : FALSE);
            node->props[key] = b;
            return true;
        }
        if (key == "shrink-end") {
            bool b = parse_bool_prop(val);
            gtk_paned_set_shrink_end_child(pn, b ? TRUE : FALSE);
            node->props[key] = b;
            return true;
        }
        if (key == "resizable") {
            bool b = parse_bool_prop(val);
            gtk_paned_set_resize_start_child(pn, b ? TRUE : FALSE);
            gtk_paned_set_resize_end_child(pn, b ? TRUE : FALSE);
            node->props[key] = b;
            return true;
        }
        if (key == "wide-handle") {
            bool b = parse_bool_prop(val);
            gtk_paned_set_wide_handle(pn, b ? TRUE : FALSE);
            node->props[key] = b;
            return true;
        }
        if (key == "ratio") {
            double ratio = 0.5;
            if (const auto *num = std::get_if<double>(&val)) {
                if (std::isfinite(*num)) ratio = std::clamp(*num, 0.0, 1.0);
            }
            node->props[key] = ratio;
            GtkOrientation orient = gtk_orientable_get_orientation(GTK_ORIENTABLE(pn));
            int dim = (orient == GTK_ORIENTATION_HORIZONTAL)
                          ? gtk_widget_get_width(node->widget)
                          : gtk_widget_get_height(node->widget);
            if (dim > 0) {
                gtk_paned_set_position(pn, static_cast<int>(std::lround(ratio * dim)));
            }
            return true;
        }
    }
    if (GTK_IS_PICTURE(node->widget)) {
        GtkPicture *pic = GTK_PICTURE(node->widget);
        if (key == "icon-name" || key == "icon") {
            if (auto sv = prop_as_string(val); sv && !sv->empty()) {
                std::string name(*sv);
                int px = 24;
                if (auto pit = node->props.find("pixel-size"); pit != node->props.end()) {
                    px = std::max(1, parse_int_prop(pit->second, 24));
                }
                GdkDisplay *disp = gtk_widget_get_display(node->widget);
                if (!disp) disp = gdk_display_get_default();
                GtkIconTheme *theme = disp ? gtk_icon_theme_get_for_display(disp) : nullptr;
                GtkIconPaintable *ip = theme
                    ? gtk_icon_theme_lookup_icon(theme, name.c_str(), nullptr, px, 1,
                                                 GTK_TEXT_DIR_NONE, static_cast<GtkIconLookupFlags>(0))
                    : nullptr;
                gtk_picture_set_paintable(pic, ip ? GDK_PAINTABLE(ip) : nullptr);
                if (ip) g_object_unref(ip);
                node->props["icon-name"] = name;
            } else {
                gtk_picture_set_paintable(pic, nullptr);
                node->props.erase("icon-name");
            }
            return true;
        }
        if (key == "path") {
            if (auto sv = prop_as_string(val); sv && !sv->empty()) {
                std::string path(*sv);
                gtk_picture_set_filename(pic, path.c_str());
                node->props[key] = path;
            } else {
                gtk_picture_set_paintable(pic, nullptr);
                node->props.erase(key);
            }
            return true;
        }
        if (key == "texture") {
            int tid_raw = parse_int_prop(val, 0);
            TexId tid = tid_raw > 0 ? static_cast<TexId>(tid_raw) : 0;
            if (GdkTexture *tex = (tid != 0 ? App::instance().get_texture(tid) : nullptr)) {
                gtk_picture_set_paintable(pic, GDK_PAINTABLE(tex));
                node->props[key] = static_cast<double>(tid);
            } else {
                gtk_picture_set_paintable(pic, nullptr);
                node->props.erase(key);
            }
            return true;
        }
        if (key == "fit") {
            gtk_picture_set_content_fit(pic, parse_content_fit_prop(val));
            node->props[key] = val;
            return true;
        }
        if (key == "can-shrink") {
            bool cs = parse_bool_prop(val);
            gtk_picture_set_can_shrink(pic, cs ? TRUE : FALSE);
            node->props[key] = cs;
            return true;
        }
        if (key == "pixel-size") {
            int px = std::max(1, parse_int_prop(val, 24));
            node->props[key] = static_cast<double>(px);
            return true;
        }
    }
    if (key == "expand") {
        bool ex = parse_bool_prop(val);
        gtk_widget_set_hexpand(node->widget, ex ? TRUE : FALSE);
        gtk_widget_set_vexpand(node->widget, ex ? TRUE : FALSE);
        node->props[key] = ex;
        return true;
    }
    if (key == "hexpand") {
        bool ex = parse_bool_prop(val);
        gtk_widget_set_hexpand(node->widget, ex ? TRUE : FALSE);
        node->props[key] = ex;
        return true;
    }
    if (key == "vexpand") {
        bool ex = parse_bool_prop(val);
        gtk_widget_set_vexpand(node->widget, ex ? TRUE : FALSE);
        node->props[key] = ex;
        return true;
    }
    if (key == "pointer-events") {
        bool allow = true;
        if (auto sv = prop_as_string(val); sv && *sv == "none") {
            allow = false;
        } else if (const auto *b = std::get_if<bool>(&val)) {
            allow = *b;
        }
        apply_pointer_events(node->widget, allow);
        node->props[key] = UiKeyword{allow ? "auto" : "none"};
        return true;
    }

    if (std::holds_alternative<std::monostate>(val)) {
        node->props.erase(key);
    } else {
        node->props[key] = val;
    }
    return true;
}

bool UiNodeRegistry::set_canvas_ops(NodeId id, std::vector<UiCanvasOp> ops) {
    assert_main_thread();
    UiNode *node = get(id);
    if (!node || node->kind != UiNodeKind::Canvas || !node->widget) return false;
    node->canvas_ops = std::move(ops);
    gtk_widget_queue_draw(node->widget);
    return true;
}

std::optional<UiPropValue> UiNodeRegistry::get_prop(NodeId id, const std::string &key) const {
    const UiNode *node = get(id);
    if (!node) return std::nullopt;

    if (key == "visible" && node->widget) {
        return UiPropValue{gtk_widget_get_visible(node->widget) != 0};
    }
    if (key == "enabled" || key == "sensitive") {
        if (node->widget) return UiPropValue{gtk_widget_get_sensitive(node->widget) != 0};
    }
    if ((key == "text" || key == "label") && node->widget) {
        if (GTK_IS_LABEL(node->widget)) {
            const char *t = gtk_label_get_text(GTK_LABEL(node->widget));
            return UiPropValue{std::string(t ? t : "")};
        }
        if (GTK_IS_BUTTON(node->widget)) {
            const char *t = gtk_button_get_label(GTK_BUTTON(node->widget));
            return UiPropValue{std::string(t ? t : "")};
        }
        if (GTK_IS_EDITABLE(node->widget)) {
            const char *t = gtk_editable_get_text(GTK_EDITABLE(node->widget));
            return UiPropValue{std::string(t ? t : "")};
        }
        if (GTK_IS_TEXT_VIEW(node->widget)) {
            GtkTextBuffer *tb = gtk_text_view_get_buffer(GTK_TEXT_VIEW(node->widget));
            if (!tb) return UiPropValue{std::string()};
            GtkTextIter start, end;
            gtk_text_buffer_get_start_iter(tb, &start);
            gtk_text_buffer_get_end_iter(tb, &end);
            char *t = gtk_text_buffer_get_text(tb, &start, &end, FALSE);
            std::string out(t ? t : "");
            if (t) g_free(t);
            return UiPropValue{std::move(out)};
        }
    }
    if (key == "editable" && node->widget && GTK_IS_EDITABLE(node->widget)) {
        return UiPropValue{gtk_editable_get_editable(GTK_EDITABLE(node->widget)) != 0};
    }
    if (node->widget && GTK_IS_TEXT_VIEW(node->widget)) {
        GtkTextView *tv = GTK_TEXT_VIEW(node->widget);
        if (key == "editable") {
            return UiPropValue{gtk_text_view_get_editable(tv) != 0};
        }
        if (key == "cursor-visible") {
            return UiPropValue{gtk_text_view_get_cursor_visible(tv) != 0};
        }
    }
    if (key == "editor-buffer" && node->editor_buf_id != 0) {
        return UiPropValue{static_cast<double>(node->editor_buf_id)};
    }
    if ((key == "cursor" || key == "cursor-position") && node->widget && GTK_IS_EDITABLE(node->widget)) {
        return UiPropValue{static_cast<double>(gtk_editable_get_position(GTK_EDITABLE(node->widget)))};
    }
    if (key == "position" && node->widget && GTK_IS_PANED(node->widget)) {
        return UiPropValue{static_cast<double>(gtk_paned_get_position(GTK_PANED(node->widget)))};
    }
    if (key == "ratio" && node->widget && GTK_IS_PANED(node->widget)) {
        GtkOrientable *ori = GTK_ORIENTABLE(node->widget);
        int dim = (gtk_orientable_get_orientation(ori) == GTK_ORIENTATION_HORIZONTAL)
                      ? gtk_widget_get_width(node->widget)
                      : gtk_widget_get_height(node->widget);
        if (dim > 0) {
            return UiPropValue{static_cast<double>(gtk_paned_get_position(GTK_PANED(node->widget))) / dim};
        }
    }
    if ((key == "scroll-y" || key == "offset") && node->widget && GTK_IS_SCROLLED_WINDOW(node->widget)) {
        GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(node->widget));
        return UiPropValue{vadj ? gtk_adjustment_get_value(vadj) : 0.0};
    }
    if (key == "scroll-max" && node->widget && GTK_IS_SCROLLED_WINDOW(node->widget)) {
        GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(node->widget));
        if (!vadj) return UiPropValue{0.0};
        return UiPropValue{std::max(0.0, gtk_adjustment_get_upper(vadj) - gtk_adjustment_get_page_size(vadj))};
    }
    if (key == "scroll-page" && node->widget && GTK_IS_SCROLLED_WINDOW(node->widget)) {
        GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(node->widget));
        return UiPropValue{vadj ? gtk_adjustment_get_page_size(vadj) : 0.0};
    }
    if (key == "scroll-x" && node->widget && GTK_IS_SCROLLED_WINDOW(node->widget)) {
        GtkAdjustment *hadj = gtk_scrolled_window_get_hadjustment(GTK_SCROLLED_WINDOW(node->widget));
        return UiPropValue{hadj ? gtk_adjustment_get_value(hadj) : 0.0};
    }
    if ((key == "pane" || key == "pane-id") && node->pane_id != 0) {
        return UiPropValue{static_cast<double>(node->pane_id)};
    }
    if (key == "view" && node->view_id != 0) {
        return UiPropValue{static_cast<double>(node->view_id)};
    }
    if (key == "orientation" && node->widget && GTK_IS_ORIENTABLE(node->widget)) {
        GtkOrientation ori = gtk_orientable_get_orientation(GTK_ORIENTABLE(node->widget));
        return UiPropValue{UiKeyword{ori == GTK_ORIENTATION_HORIZONTAL ? "horizontal" : "vertical"}};
    }
    if (key == "kind") {
        return UiPropValue{UiKeyword{ui_node_kind_name(node->kind)}};
    }
    if (key == "frame") {
        return UiPropValue{static_cast<double>(node->frame_id)};
    }
    if (auto it = node->props.find(key); it != node->props.end()) {
        return it->second;
    }
    return std::nullopt;
}

std::optional<UiRect> UiNodeRegistry::rect(NodeId id) {
    UiNode *node = get(id);
    if (!node) return std::nullopt;
    if (!node->placement_dirty && node->widget) {
        if (Frame *f = App::instance().get_frame(node->frame_id)) {
            if (GtkOverlay *ov = f->root_overlay()) {
                graphene_rect_t b{};
                if (gtk_widget_compute_bounds(node->widget, GTK_WIDGET(ov), &b) &&
                    (b.size.width > 0.0f || b.size.height > 0.0f)) {
                    node->last_rect = UiRect{
                        static_cast<int>(std::lround(b.origin.x)),
                        static_cast<int>(std::lround(b.origin.y)),
                        static_cast<int>(std::lround(b.size.width)),
                        static_cast<int>(std::lround(b.size.height)),
                    };
                }
            }
        }
    }
    return node->last_rect;
}

namespace {

UiNode *find_deepest_node_at(UiNodeRegistry &reg, UiNode *self_node, double sx, double sy) {
    if (!self_node || !self_node->widget) return self_node;
    GtkWidget *picked = gtk_widget_pick(self_node->widget, sx, sy, GTK_PICK_DEFAULT);
    for (GtkWidget *cur = picked; cur; cur = gtk_widget_get_parent(cur)) {
        if (UiNode *found = reg.find_by_widget(cur)) {
            return found;
        }
        if (cur == self_node->widget) break;
    }
    return self_node;
}

bool widget_handled_by_node_button(UiNodeRegistry &reg, GtkWidget *self_widget, double sx, double sy) {
    if (!self_widget) return false;
    GtkWidget *picked = gtk_widget_pick(self_widget, sx, sy, GTK_PICK_DEFAULT);
    for (GtkWidget *cur = picked ? picked : self_widget; cur; cur = gtk_widget_get_parent(cur)) {
        if (UiNode *n = reg.find_by_widget(cur)) {
            if (GTK_IS_BUTTON(cur) && n->clicked_sig != 0) return true;
        }
    }
    return false;
}

void resolve_event_coords(GtkWidget *self_widget, UiNode *target, double sx, double sy, UiEvent &ev) {
    ev.x = sx;
    ev.y = sy;
    ev.root_x = sx;
    ev.root_y = sy;
    if (!self_widget || !target || !target->widget) return;

    graphene_point_t src = GRAPHENE_POINT_INIT(static_cast<float>(sx), static_cast<float>(sy));
    graphene_point_t dst{};
    if (self_widget != target->widget &&
        gtk_widget_compute_point(self_widget, target->widget, &src, &dst)) {
        ev.x = static_cast<double>(dst.x);
        ev.y = static_cast<double>(dst.y);
    }
    if (Frame *f = App::instance().get_frame(target->frame_id)) {
        if (GtkOverlay *ov = f->root_overlay()) {
            graphene_point_t root_pt{};
            if (gtk_widget_compute_point(self_widget, GTK_WIDGET(ov), &src, &root_pt)) {
                ev.root_x = static_cast<double>(root_pt.x);
                ev.root_y = static_cast<double>(root_pt.y);
            }
        }
    }
}

uint32_t controller_modifiers(GtkEventController *ctrl) {
    if (!ctrl) return 0;
    return static_cast<uint32_t>(gtk_event_controller_get_current_event_state(ctrl));
}

const void *controller_gdk_event(GtkEventController *ctrl) {
    return ctrl ? static_cast<const void *>(gtk_event_controller_get_current_event(ctrl)) : nullptr;
}

void on_gesture_pressed(GtkGestureClick *gesture, int n_press, double x, double y, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    auto &reg = UiNodeRegistry::instance();
    UiNode *self_node = reg.get(nid);
    if (!self_node || !self_node->widget) return;

    auto *ctrl = GTK_EVENT_CONTROLLER(gesture);
    const void *gev = controller_gdk_event(ctrl);
    UiNode *target = find_deepest_node_at(reg, self_node, x, y);
    if (!target) return;

    int btn = static_cast<int>(gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(gesture)));
    uint32_t mods = controller_modifiers(ctrl);

    if (reg.has_ancestor_event(target->id, UI_EV_PRESS) && reg.check_and_record_gdk_event(gev, UI_EV_PRESS)) {
        UiEvent ev;
        ev.bit = UI_EV_PRESS;
        ev.target = target->id;
        ev.frame_id = target->frame_id;
        ev.button = btn;
        ev.n_press = n_press;
        ev.modifiers = mods;
        resolve_event_coords(self_node->widget, target, x, y, ev);
        reg.emit_event(ev);
    }

    if (btn == 3 && reg.has_ancestor_event(target->id, UI_EV_CONTEXT_MENU) &&
        reg.check_and_record_gdk_event(gev, UI_EV_CONTEXT_MENU)) {
        UiEvent ev;
        ev.bit = UI_EV_CONTEXT_MENU;
        ev.target = target->id;
        ev.frame_id = target->frame_id;
        ev.button = btn;
        ev.n_press = n_press;
        ev.modifiers = mods;
        resolve_event_coords(self_node->widget, target, x, y, ev);
        reg.emit_event(ev);
    }
}

void on_gesture_released(GtkGestureClick *gesture, int n_press, double x, double y, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    auto &reg = UiNodeRegistry::instance();
    UiNode *self_node = reg.get(nid);
    if (!self_node || !self_node->widget) return;

    auto *ctrl = GTK_EVENT_CONTROLLER(gesture);
    const void *gev = controller_gdk_event(ctrl);
    UiNode *target = find_deepest_node_at(reg, self_node, x, y);
    if (!target) return;

    int btn = static_cast<int>(gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(gesture)));
    uint32_t mods = controller_modifiers(ctrl);

    if (reg.has_ancestor_event(target->id, UI_EV_RELEASE) && reg.check_and_record_gdk_event(gev, UI_EV_RELEASE)) {
        UiEvent ev;
        ev.bit = UI_EV_RELEASE;
        ev.target = target->id;
        ev.frame_id = target->frame_id;
        ev.button = btn;
        ev.n_press = n_press;
        ev.modifiers = mods;
        resolve_event_coords(self_node->widget, target, x, y, ev);
        reg.emit_event(ev);
    }

    // Re-fetch self_node/target after release dispatch in case handlers modified the tree.
    self_node = reg.get(nid);
    if (!self_node || !self_node->widget) return;
    target = reg.get(target->id);
    if (!target) return;

    if (btn == 1 && !widget_handled_by_node_button(reg, self_node->widget, x, y)) {
        if (reg.has_ancestor_event(target->id, UI_EV_CLICK) && reg.check_and_record_gdk_event(gev, UI_EV_CLICK)) {
            UiEvent ev;
            ev.bit = UI_EV_CLICK;
            ev.target = target->id;
            ev.frame_id = target->frame_id;
            ev.button = btn;
            ev.n_press = n_press;
            ev.modifiers = mods;
            resolve_event_coords(self_node->widget, target, x, y, ev);
            reg.emit_event(ev);
        }
        self_node = reg.get(nid);
        target = reg.get(target->id);
        if (self_node && self_node->widget && target && n_press == 2 &&
            reg.has_ancestor_event(target->id, UI_EV_DOUBLE_CLICK) &&
            reg.check_and_record_gdk_event(gev, UI_EV_DOUBLE_CLICK)) {
            UiEvent ev;
            ev.bit = UI_EV_DOUBLE_CLICK;
            ev.target = target->id;
            ev.frame_id = target->frame_id;
            ev.button = btn;
            ev.n_press = n_press;
            ev.modifiers = mods;
            resolve_event_coords(self_node->widget, target, x, y, ev);
            reg.emit_event(ev);
        }
    }
}

void emit_motion_hover(NodeId nid, GtkEventController *ctrl, double x, double y) {
    auto &reg = UiNodeRegistry::instance();
    UiNode *self_node = reg.get(nid);
    if (!self_node || !self_node->widget) return;
    UiNode *target = find_deepest_node_at(reg, self_node, x, y);
    if (!target || !reg.has_ancestor_event(target->id, UI_EV_HOVER)) return;
    const void *gev = controller_gdk_event(ctrl);
    if (!reg.check_and_record_gdk_event(gev, UI_EV_HOVER)) return;

    UiEvent ev;
    ev.bit = UI_EV_HOVER;
    ev.target = target->id;
    ev.frame_id = target->frame_id;
    ev.modifiers = controller_modifiers(ctrl);
    resolve_event_coords(self_node->widget, target, x, y, ev);
    reg.emit_event(ev);
}

void on_motion_enter(GtkEventControllerMotion *ctrl, double x, double y, gpointer user_data) {
    emit_motion_hover(decode_node_id(user_data), GTK_EVENT_CONTROLLER(ctrl), x, y);
}

void on_motion_move(GtkEventControllerMotion *ctrl, double x, double y, gpointer user_data) {
    emit_motion_hover(decode_node_id(user_data), GTK_EVENT_CONTROLLER(ctrl), x, y);
}

void on_motion_leave(GtkEventControllerMotion *ctrl, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    auto &reg = UiNodeRegistry::instance();
    UiNode *self_node = reg.get(nid);
    if (!self_node || !self_node->widget) return;
    if ((self_node->event_mask & UI_EV_LEAVE) == 0) return;

    UiEvent ev;
    ev.bit = UI_EV_LEAVE;
    ev.target = self_node->id;
    ev.frame_id = self_node->frame_id;
    ev.modifiers = controller_modifiers(GTK_EVENT_CONTROLLER(ctrl));
    if (auto r = reg.rect(self_node->id)) {
        ev.root_x = static_cast<double>(r->x);
        ev.root_y = static_cast<double>(r->y);
    }
    reg.emit_event(ev);
}

gboolean on_scroll_event(GtkEventControllerScroll *ctrl, double dx, double dy, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    auto &reg = UiNodeRegistry::instance();
    UiNode *self_node = reg.get(nid);
    if (!self_node || !self_node->widget) return FALSE;
    if (!reg.has_ancestor_event(self_node->id, UI_EV_SCROLL)) return FALSE;

    auto *base_ctrl = GTK_EVENT_CONTROLLER(ctrl);
    const void *gev = controller_gdk_event(base_ctrl);
    if (!reg.check_and_record_gdk_event(gev, UI_EV_SCROLL)) return FALSE;

    UiEvent ev;
    ev.bit = UI_EV_SCROLL;
    ev.target = self_node->id;
    ev.frame_id = self_node->frame_id;
    ev.dx = dx;
    ev.dy = dy;
    ev.modifiers = controller_modifiers(base_ctrl);
    reg.emit_event(ev);
    return FALSE; // Allow GtkScrolledWindow native scrolling to continue.
}

void emit_drag_event(NodeId nid, GtkEventController *ctrl, const char *phase,
                     double x, double y, double dx, double dy) {
    auto &reg = UiNodeRegistry::instance();
    UiNode *n = reg.get(nid);
    if (!n || !n->widget || !reg.has_ancestor_event(nid, UI_EV_DRAG)) return;
    UiEvent ev;
    ev.bit = UI_EV_DRAG;
    ev.target = nid;
    ev.frame_id = n->frame_id;
    ev.phase = phase;
    ev.dx = dx;
    ev.dy = dy;
    ev.w = static_cast<double>(gtk_widget_get_width(n->widget));
    ev.h = static_cast<double>(gtk_widget_get_height(n->widget));
    ev.button = 1;
    ev.modifiers = controller_modifiers(ctrl);
    resolve_event_coords(n->widget, n, x, y, ev);
    reg.emit_event(ev);
}

void on_drag_begin(GtkGestureDrag *gesture, double start_x, double start_y, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    if (UiNode *n = UiNodeRegistry::instance().get(nid)) {
        n->drag_start_x = start_x;
        n->drag_start_y = start_y;
    }
    emit_drag_event(nid, GTK_EVENT_CONTROLLER(gesture), "begin", start_x, start_y, 0.0, 0.0);
}

void on_drag_update(GtkGestureDrag *gesture, double offset_x, double offset_y, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    UiNode *n = UiNodeRegistry::instance().get(nid);
    if (!n) return;
    emit_drag_event(nid, GTK_EVENT_CONTROLLER(gesture), "update",
                    n->drag_start_x + offset_x, n->drag_start_y + offset_y, offset_x, offset_y);
}

void on_drag_end(GtkGestureDrag *gesture, double offset_x, double offset_y, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    UiNode *n = UiNodeRegistry::instance().get(nid);
    if (!n) return;
    emit_drag_event(nid, GTK_EVENT_CONTROLLER(gesture), "end",
                    n->drag_start_x + offset_x, n->drag_start_y + offset_y, offset_x, offset_y);
}

void on_drag_cancel(GtkGesture *gesture, GdkEventSequence * /*sequence*/, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    UiNode *n = UiNodeRegistry::instance().get(nid);
    if (!n) return;
    emit_drag_event(nid, GTK_EVENT_CONTROLLER(gesture), "cancel",
                    n->drag_start_x, n->drag_start_y, 0.0, 0.0);
}

gboolean on_node_resize_tick(GtkWidget *widget, GdkFrameClock *, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    auto &reg = UiNodeRegistry::instance();
    UiNode *n = reg.get(nid);
    if (!n || !n->alive || (n->event_mask & UI_EV_RESIZE) == 0) {
        if (n) n->resize_tick_id = 0;
        return G_SOURCE_REMOVE;
    }
    int cw = gtk_widget_get_width(widget);
    int ch = gtk_widget_get_height(widget);
    if (cw != n->last_observed_w || ch != n->last_observed_h) {
        bool had_prev = (n->last_observed_w >= 0 && n->last_observed_h >= 0);
        n->last_observed_w = cw;
        n->last_observed_h = ch;
        if (had_prev || cw > 0 || ch > 0) {
            UiEvent ev;
            ev.bit = UI_EV_RESIZE;
            ev.target = nid;
            ev.frame_id = n->frame_id;
            ev.w = static_cast<double>(cw);
            ev.h = static_cast<double>(ch);
            if (auto r = reg.rect(nid)) {
                ev.x = static_cast<double>(r->x);
                ev.y = static_cast<double>(r->y);
                ev.root_x = ev.x;
                ev.root_y = ev.y;
            }
            reg.emit_event(ev);
        }
    }
    return G_SOURCE_CONTINUE;
}

void on_editable_changed(GtkEditable *editable, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    auto &reg = UiNodeRegistry::instance();
    UiNode *n = reg.get(nid);
    if (!n) return;
    if (n->editor_buf_id != 0 && GTK_IS_ENTRY(editable)) {
        if (auto ebuf = App::instance().get_buffer(n->editor_buf_id)) {
            ebuf->editor.sync_from_entry(GTK_ENTRY(editable));
        }
        n = reg.get(nid);
        if (!n) return;
    }
    if (!reg.has_ancestor_event(nid, UI_EV_CHANGE)) return;
    const char *txt = gtk_editable_get_text(editable);
    UiEvent ev;
    ev.bit = UI_EV_CHANGE;
    ev.target = nid;
    ev.frame_id = n->frame_id;
    ev.text = txt ? txt : "";
    reg.emit_event(ev);
}

void emit_focus_event(NodeId nid, UiEventBit bit) {
    auto &reg = UiNodeRegistry::instance();
    UiNode *n = reg.get(nid);
    if (!n || !reg.has_ancestor_event(nid, bit)) return;
    UiEvent ev;
    ev.bit = bit;
    ev.target = nid;
    ev.frame_id = n->frame_id;
    reg.emit_event(ev);
}

void on_focus_enter(GtkEventControllerFocus * /*ctrl*/, gpointer user_data) {
    emit_focus_event(decode_node_id(user_data), UI_EV_FOCUS_IN);
}

void on_focus_leave(GtkEventControllerFocus * /*ctrl*/, gpointer user_data) {
    emit_focus_event(decode_node_id(user_data), UI_EV_FOCUS_OUT);
}

void on_entry_activate(GtkEntry *entry, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    auto &reg = UiNodeRegistry::instance();
    UiNode *n = reg.get(nid);
    if (!n || !reg.has_ancestor_event(nid, UI_EV_ACTIVATE)) return;
    const char *txt = gtk_editable_get_text(GTK_EDITABLE(entry));
    UiEvent ev;
    ev.bit = UI_EV_ACTIVATE;
    ev.target = nid;
    ev.frame_id = n->frame_id;
    ev.text = txt ? txt : "";
    reg.emit_event(ev);
}

void on_button_clicked(GtkButton *btn, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    auto &reg = UiNodeRegistry::instance();
    UiNode *n = reg.get(nid);
    if (!n) return;
    FrameId fid = n->frame_id;
    const char *lbl = gtk_button_get_label(btn);
    std::string txt = lbl ? lbl : "";

    if (reg.has_ancestor_event(nid, UI_EV_CLICK)) {
        UiEvent ev;
        ev.bit = UI_EV_CLICK;
        ev.target = nid;
        ev.frame_id = fid;
        ev.button = 1;
        ev.n_press = 1;
        ev.text = txt;
        if (auto r = reg.rect(nid)) {
            ev.root_x = static_cast<double>(r->x) + static_cast<double>(r->w) * 0.5;
            ev.root_y = static_cast<double>(r->y) + static_cast<double>(r->h) * 0.5;
            ev.x = static_cast<double>(r->w) * 0.5;
            ev.y = static_cast<double>(r->h) * 0.5;
        }
        reg.emit_event(ev);
    }
    if (reg.get(nid) && reg.has_ancestor_event(nid, UI_EV_ACTIVATE)) {
        UiEvent ev;
        ev.bit = UI_EV_ACTIVATE;
        ev.target = nid;
        ev.frame_id = fid;
        ev.button = 1;
        ev.text = txt;
        reg.emit_event(ev);
    }
}

void on_flow_child_activated(GtkFlowBox *, GtkFlowBoxChild *child, gpointer user_data) {
    auto nid = decode_node_id(user_data);
    auto &reg = UiNodeRegistry::instance();
    UiNode *n = reg.get(nid);
    if (!n) return;
    NodeId target_id = nid;
    NodeId item_id = 0;
    if (child) {
        GtkWidget *inner = gtk_flow_box_child_get_child(child);
        if (UiNode *cn = inner ? reg.find_by_widget(inner) : nullptr) {
            target_id = cn->id;
            item_id = cn->id;
        }
    }
    if (!reg.has_ancestor_event(target_id, UI_EV_ACTIVATE)) return;
    UiEvent ev;
    ev.bit = UI_EV_ACTIVATE;
    ev.target = target_id;
    ev.frame_id = n->frame_id;
    ev.item_id = item_id;
    reg.emit_event(ev);
}

gboolean on_coalesce_idle(gpointer user_data) {
    auto *reg = static_cast<UiNodeRegistry *>(user_data);
    reg->flush_coalesced();
    return G_SOURCE_REMOVE;
}

Janet make_modifiers_table(uint32_t mods) {
    JanetTable *mt = janet_table(4);
    janet_table_put(mt, janet_ckeywordv("shift"), janet_wrap_boolean((mods & GDK_SHIFT_MASK) != 0));
    janet_table_put(mt, janet_ckeywordv("ctrl"), janet_wrap_boolean((mods & GDK_CONTROL_MASK) != 0));
    janet_table_put(mt, janet_ckeywordv("alt"), janet_wrap_boolean((mods & GDK_ALT_MASK) != 0));
    janet_table_put(mt, janet_ckeywordv("super"),
                    janet_wrap_boolean((mods & (GDK_SUPER_MASK | GDK_META_MASK)) != 0));
    return janet_wrap_table(mt);
}

} // namespace

NodeId UiNodeRegistry::parent_of(NodeId id) const {
    const UiNode *n = get(id);
    return n ? n->parent : 0;
}

void UiNodeRegistry::link_native_child(NodeId parent_id, NodeId child_id) {
    assert_main_thread();
    UiNode *p = get(parent_id);
    UiNode *c = get(child_id);
    if (!p || !c || p == c || p->frame_id != c->frame_id) return;
    c->parent = parent_id;
    if (std::find(p->children.begin(), p->children.end(), child_id) == p->children.end()) {
        p->children.push_back(child_id);
    }
}

bool UiNodeRegistry::has_ancestor_event(NodeId id, uint32_t bit_mask) const {
    for (NodeId cur = id; cur != 0;) {
        const UiNode *n = get(cur);
        if (!n) break;
        if ((n->event_mask & bit_mask) != 0) return true;
        cur = n->parent;
    }
    return false;
}

bool UiNodeRegistry::has_ancestor_event(GtkWidget *w, uint32_t bit_mask) {
    for (GtkWidget *cur = w; cur; cur = gtk_widget_get_parent(cur)) {
        if (UiNode *n = find_by_widget(cur)) {
            return has_ancestor_event(n->id, bit_mask);
        }
    }
    return false;
}

bool UiNodeRegistry::check_and_record_gdk_event(const void *gdk_ev, uint32_t bit) {
    if (!gdk_ev) return true;
    if (last_gdk_event_ != gdk_ev) {
        last_gdk_event_ = gdk_ev;
        last_gdk_event_mask_ = 0;
    }
    if ((last_gdk_event_mask_ & bit) != 0) return false;
    last_gdk_event_mask_ |= bit;
    return true;
}

void UiNodeRegistry::detach_all_controllers(UiNode &n) {
    if (!n.widget) return;
    if (n.editor_buf_id != 0) {
        if (GTK_IS_ENTRY(n.widget)) {
            if (auto ebuf = App::instance().get_buffer(n.editor_buf_id)) {
                ebuf->editor.detach_entry(GTK_ENTRY(n.widget));
            }
        }
        n.editor_buf_id = 0;
    }
    if (n.click_ctrl) {
        gtk_widget_remove_controller(n.widget, n.click_ctrl);
        n.click_ctrl = nullptr;
    }
    if (n.motion_ctrl) {
        gtk_widget_remove_controller(n.widget, n.motion_ctrl);
        n.motion_ctrl = nullptr;
    }
    if (n.scroll_ctrl) {
        gtk_widget_remove_controller(n.widget, n.scroll_ctrl);
        n.scroll_ctrl = nullptr;
    }
    if (n.drag_ctrl) {
        gtk_widget_remove_controller(n.widget, n.drag_ctrl);
        n.drag_ctrl = nullptr;
    }
    if (n.focus_ctrl) {
        gtk_widget_remove_controller(n.widget, n.focus_ctrl);
        n.focus_ctrl = nullptr;
    }
    if (n.kind == UiNodeKind::Canvas && GTK_IS_DRAWING_AREA(n.widget)) {
        gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(n.widget), nullptr, nullptr, nullptr);
    }
    if (n.resize_tick_id != 0) {
        gtk_widget_remove_tick_callback(n.widget, n.resize_tick_id);
        n.resize_tick_id = 0;
    }
    if (n.changed_sig != 0) {
        g_signal_handler_disconnect(n.widget, n.changed_sig);
        n.changed_sig = 0;
    }
    if (n.activate_sig != 0) {
        g_signal_handler_disconnect(n.widget, n.activate_sig);
        n.activate_sig = 0;
    }
    if (n.clicked_sig != 0) {
        g_signal_handler_disconnect(n.widget, n.clicked_sig);
        n.clicked_sig = 0;
    }
    if (n.child_activated_sig != 0) {
        g_signal_handler_disconnect(n.widget, n.child_activated_sig);
        n.child_activated_sig = 0;
    }
}

void UiNodeRegistry::sync_node_controllers(UiNode &n) {
    if (!n.widget) return;
    gpointer ud = encode_node_id(n.id);

    const uint32_t click_bits = UI_EV_CLICK | UI_EV_PRESS | UI_EV_RELEASE | UI_EV_DOUBLE_CLICK | UI_EV_CONTEXT_MENU;
    bool need_click = (n.event_mask & click_bits) != 0;
    if (need_click && !n.click_ctrl) {
        GtkGesture *g = gtk_gesture_click_new();
        gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(g), 0);
        gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(g), GTK_PHASE_BUBBLE);
        g_signal_connect(g, "pressed", G_CALLBACK(on_gesture_pressed), ud);
        g_signal_connect(g, "released", G_CALLBACK(on_gesture_released), ud);
        gtk_widget_add_controller(n.widget, GTK_EVENT_CONTROLLER(g));
        n.click_ctrl = GTK_EVENT_CONTROLLER(g);
    } else if (!need_click && n.click_ctrl) {
        gtk_widget_remove_controller(n.widget, n.click_ctrl);
        n.click_ctrl = nullptr;
    }

    bool need_motion = (n.event_mask & (UI_EV_HOVER | UI_EV_LEAVE)) != 0;
    if (need_motion && !n.motion_ctrl) {
        GtkEventController *m = gtk_event_controller_motion_new();
        gtk_event_controller_set_propagation_phase(m, GTK_PHASE_BUBBLE);
        g_signal_connect(m, "enter", G_CALLBACK(on_motion_enter), ud);
        g_signal_connect(m, "motion", G_CALLBACK(on_motion_move), ud);
        g_signal_connect(m, "leave", G_CALLBACK(on_motion_leave), ud);
        gtk_widget_add_controller(n.widget, m);
        n.motion_ctrl = m;
    } else if (!need_motion && n.motion_ctrl) {
        gtk_widget_remove_controller(n.widget, n.motion_ctrl);
        n.motion_ctrl = nullptr;
    }

    bool need_scroll = (n.event_mask & UI_EV_SCROLL) != 0;
    if (need_scroll && !n.scroll_ctrl) {
        GtkEventController *sc = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
        gtk_event_controller_set_propagation_phase(sc, GTK_PHASE_BUBBLE);
        g_signal_connect(sc, "scroll", G_CALLBACK(on_scroll_event), ud);
        gtk_widget_add_controller(n.widget, sc);
        n.scroll_ctrl = sc;
    } else if (!need_scroll && n.scroll_ctrl) {
        gtk_widget_remove_controller(n.widget, n.scroll_ctrl);
        n.scroll_ctrl = nullptr;
    }

    bool need_drag = (n.event_mask & UI_EV_DRAG) != 0;
    if (need_drag && !n.drag_ctrl) {
        GtkGesture *dg = gtk_gesture_drag_new();
        gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(dg), GDK_BUTTON_PRIMARY);
        gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(dg), GTK_PHASE_BUBBLE);
        g_signal_connect(dg, "drag-begin", G_CALLBACK(on_drag_begin), ud);
        g_signal_connect(dg, "drag-update", G_CALLBACK(on_drag_update), ud);
        g_signal_connect(dg, "drag-end", G_CALLBACK(on_drag_end), ud);
        g_signal_connect(dg, "cancel", G_CALLBACK(on_drag_cancel), ud);
        gtk_widget_add_controller(n.widget, GTK_EVENT_CONTROLLER(dg));
        n.drag_ctrl = GTK_EVENT_CONTROLLER(dg);
    } else if (!need_drag && n.drag_ctrl) {
        gtk_widget_remove_controller(n.widget, n.drag_ctrl);
        n.drag_ctrl = nullptr;
    }

    bool need_focus = (n.event_mask & (UI_EV_FOCUS_IN | UI_EV_FOCUS_OUT)) != 0;
    if (need_focus && !n.focus_ctrl) {
        GtkEventController *fc = gtk_event_controller_focus_new();
        gtk_event_controller_set_propagation_phase(fc, GTK_PHASE_BUBBLE);
        g_signal_connect(fc, "enter", G_CALLBACK(on_focus_enter), ud);
        g_signal_connect(fc, "leave", G_CALLBACK(on_focus_leave), ud);
        gtk_widget_add_controller(n.widget, fc);
        n.focus_ctrl = fc;
    } else if (!need_focus && n.focus_ctrl) {
        gtk_widget_remove_controller(n.widget, n.focus_ctrl);
        n.focus_ctrl = nullptr;
    }

    bool need_resize = (n.event_mask & UI_EV_RESIZE) != 0;
    if (need_resize && n.resize_tick_id == 0) {
        n.last_observed_w = gtk_widget_get_width(n.widget);
        n.last_observed_h = gtk_widget_get_height(n.widget);
        n.resize_tick_id = gtk_widget_add_tick_callback(n.widget, on_node_resize_tick, ud, nullptr);
    } else if (!need_resize && n.resize_tick_id != 0) {
        gtk_widget_remove_tick_callback(n.widget, n.resize_tick_id);
        n.resize_tick_id = 0;
    }

    if (GTK_IS_EDITABLE(n.widget) && n.changed_sig == 0 && (n.event_mask & UI_EV_CHANGE) != 0) {
        n.changed_sig = g_signal_connect(n.widget, "changed", G_CALLBACK(on_editable_changed), ud);
    }
    if (GTK_IS_ENTRY(n.widget) && n.activate_sig == 0 && (n.event_mask & UI_EV_ACTIVATE) != 0) {
        n.activate_sig = g_signal_connect(n.widget, "activate", G_CALLBACK(on_entry_activate), ud);
    }
    if (GTK_IS_BUTTON(n.widget) && n.clicked_sig == 0 &&
        (n.event_mask & (UI_EV_CLICK | UI_EV_ACTIVATE)) != 0) {
        n.clicked_sig = g_signal_connect(n.widget, "clicked", G_CALLBACK(on_button_clicked), ud);
    }
    if (GTK_IS_FLOW_BOX(n.widget) && n.child_activated_sig == 0 &&
        (n.event_mask & UI_EV_ACTIVATE) != 0) {
        n.child_activated_sig = g_signal_connect(n.widget, "child-activated",
                                                 G_CALLBACK(on_flow_child_activated), ud);
    }
}

void UiNodeRegistry::connect_default_widget_signals(UiNode &n) {
    if (!n.widget) return;
    gpointer ud = encode_node_id(n.id);
    if (n.kind == UiNodeKind::Button && GTK_IS_BUTTON(n.widget) && n.clicked_sig == 0) {
        n.clicked_sig = g_signal_connect(n.widget, "clicked", G_CALLBACK(on_button_clicked), ud);
    } else if (n.kind == UiNodeKind::Entry) {
        if (GTK_IS_EDITABLE(n.widget) && n.changed_sig == 0) {
            n.changed_sig = g_signal_connect(n.widget, "changed", G_CALLBACK(on_editable_changed), ud);
        }
        if (GTK_IS_ENTRY(n.widget) && n.activate_sig == 0) {
            n.activate_sig = g_signal_connect(n.widget, "activate", G_CALLBACK(on_entry_activate), ud);
        }
    } else if (n.kind == UiNodeKind::Flow && GTK_IS_FLOW_BOX(n.widget) && n.child_activated_sig == 0) {
        n.child_activated_sig = g_signal_connect(n.widget, "child-activated",
                                                 G_CALLBACK(on_flow_child_activated), ud);
    }
}

bool UiNodeRegistry::set_event_watch(NodeId id, uint32_t mask) {
    assert_main_thread();
    UiNode *n = get(id);
    if (!n) return false;
    n->event_mask = mask;
    sync_node_controllers(*n);
    return true;
}

void UiNodeRegistry::emit_event(const UiEvent &ev) {
    assert_main_thread();
    if (ev.bit == UI_EV_NONE) return;
    const bool coalesce_ev =
        (ev.bit == UI_EV_HOVER || ev.bit == UI_EV_SCROLL || ev.bit == UI_EV_RESIZE ||
         (ev.bit == UI_EV_DRAG && ev.phase == "update"));
    if (coalesce_ev) {
        CoalesceKey key{ev.target, static_cast<uint32_t>(ev.bit)};
        bool updated = false;
        for (auto &kv : pending_coalesced_) {
            if (kv.first == key) {
                kv.second = ev;
                updated = true;
                break;
            }
        }
        if (!updated) {
            pending_coalesced_.emplace_back(key, ev);
        }
        if (coalesce_idle_id_ == 0) {
            coalesce_idle_id_ = g_idle_add(on_coalesce_idle, this);
        }
        return;
    }
    if (ev.bit == UI_EV_DRAG &&
        (ev.phase == "begin" || ev.phase == "end" || ev.phase == "cancel") &&
        !pending_coalesced_.empty()) {
        CoalesceKey key{ev.target, static_cast<uint32_t>(UI_EV_DRAG)};
        for (auto it = pending_coalesced_.begin(); it != pending_coalesced_.end(); ++it) {
            if (it->first == key) {
                UiEvent pending = std::move(it->second);
                pending_coalesced_.erase(it);
                if (pending_coalesced_.empty() && coalesce_idle_id_ != 0) {
                    g_source_remove(coalesce_idle_id_);
                    coalesce_idle_id_ = 0;
                }
                if (ev.phase != "cancel" && (pending.target == 0 || alive(pending.target))) {
                    dispatch_event_to_janet(pending);
                }
                break;
            }
        }
        if (ev.target != 0 && !alive(ev.target)) return;
    }
    dispatch_event_to_janet(ev);
}

void UiNodeRegistry::flush_coalesced() {
    assert_main_thread();
    coalesce_idle_id_ = 0;
    if (pending_coalesced_.empty()) return;
    auto batch = std::move(pending_coalesced_);
    pending_coalesced_.clear();
    for (const auto &kv : batch) {
        const UiEvent &ev = kv.second;
        if (ev.target != 0 && !alive(ev.target)) continue;
        dispatch_event_to_janet(ev);
    }
}

void UiNodeRegistry::dispatch_event_to_janet(const UiEvent &ev) {
    if (!JanetVm::instance().is_ready()) return;
    if (ev.target != 0 && !alive(ev.target)) return;

    JanetTable *t = janet_table(20);
    janet_table_put(t, janet_ckeywordv("type"), janet_ckeywordv(ui_event_bit_name(ev.bit)));
    if (ev.target != 0) {
        Janet nid_v = jhelp::make_id(ev.target);
        janet_table_put(t, janet_ckeywordv("node"), nid_v);
        janet_table_put(t, janet_ckeywordv("target"), nid_v);
        janet_table_put(t, janet_ckeywordv("current"), nid_v);
        janet_table_put(t, janet_ckeywordv("current-target"), nid_v);
    }
    if (ev.frame_id != 0) {
        janet_table_put(t, janet_ckeywordv("frame"), jhelp::make_id(ev.frame_id));
    }
    janet_table_put(t, janet_ckeywordv("x"), janet_wrap_number(ev.x));
    janet_table_put(t, janet_ckeywordv("y"), janet_wrap_number(ev.y));
    janet_table_put(t, janet_ckeywordv("root-x"), janet_wrap_number(ev.root_x));
    janet_table_put(t, janet_ckeywordv("root-y"), janet_wrap_number(ev.root_y));
    if (ev.bit == UI_EV_SCROLL || ev.dx != 0.0 || ev.dy != 0.0) {
        janet_table_put(t, janet_ckeywordv("dx"), janet_wrap_number(ev.dx));
        janet_table_put(t, janet_ckeywordv("dy"), janet_wrap_number(ev.dy));
    }
    if (ev.bit == UI_EV_RESIZE || ev.w != 0.0 || ev.h != 0.0) {
        janet_table_put(t, janet_ckeywordv("w"), janet_wrap_number(ev.w));
        janet_table_put(t, janet_ckeywordv("h"), janet_wrap_number(ev.h));
    }
    if (ev.button != 0) {
        janet_table_put(t, janet_ckeywordv("button"), janet_wrap_integer(ev.button));
    }
    if (ev.n_press != 0) {
        janet_table_put(t, janet_ckeywordv("clicks"), janet_wrap_integer(ev.n_press));
        janet_table_put(t, janet_ckeywordv("n-press"), janet_wrap_integer(ev.n_press));
    }
    if (!ev.phase.empty()) {
        janet_table_put(t, janet_ckeywordv("phase"), janet_ckeywordv(ev.phase.c_str()));
    } else if (ev.bit == UI_EV_PRESS || ev.bit == UI_EV_CONTEXT_MENU) {
        janet_table_put(t, janet_ckeywordv("phase"), janet_ckeywordv("press"));
    } else if (ev.bit == UI_EV_RELEASE || ev.bit == UI_EV_CLICK || ev.bit == UI_EV_DOUBLE_CLICK) {
        janet_table_put(t, janet_ckeywordv("phase"), janet_ckeywordv("release"));
    }
    Janet mods_v = make_modifiers_table(ev.modifiers);
    janet_table_put(t, janet_ckeywordv("mods"), mods_v);
    janet_table_put(t, janet_ckeywordv("modifiers"), mods_v);
    if (!ev.text.empty() || ev.bit == UI_EV_CHANGE || ev.bit == UI_EV_ACTIVATE) {
        janet_table_put(t, janet_ckeywordv("text"), jhelp::make_str(ev.text));
    }
    if (ev.index >= 0) {
        janet_table_put(t, janet_ckeywordv("index"), janet_wrap_integer(ev.index));
    }
    if (ev.item_payload && !janet_checktype(ev.item_payload->get(), JANET_NIL)) {
        janet_table_put(t, janet_ckeywordv("item"), ev.item_payload->get());
    } else if (ev.item_id != 0) {
        janet_table_put(t, janet_ckeywordv("item"), jhelp::make_id(ev.item_id));
    }

    App::ScopedCallContext call_ctx("ui/event/dispatch");
    Janet arg = janet_wrap_table(t);
    Janet out = janet_wrap_nil();
    JanetVm::instance().call_global("ui/event/dispatch", 1, &arg, &out);
}

} // namespace lr
