#include "ui/node.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"
#include "ui/frame.hpp"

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
    return std::nullopt;
}

const char *ui_node_kind_name(UiNodeKind k) {
    switch (k) {
    case UiNodeKind::Native: return "native";
    case UiNodeKind::Box: return "box";
    case UiNodeKind::Label: return "label";
    case UiNodeKind::Spacer: return "spacer";
    }
    return "native";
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
    if (kind == UiNodeKind::Native) {
        throw std::runtime_error("ui/node/new: :native requires an existing widget");
    }

    GtkWidget *widget = nullptr;
    switch (kind) {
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
    case UiNodeKind::Native:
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

    for (const auto &[k, v] : initial_props) {
        if (k == "frame" || k == "owner") continue;
        set_prop(id, k, v);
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
    if (node.parent != 0) {
        if (auto pit = nodes_.find(node.parent); pit != nodes_.end()) {
            auto &pc = pit->second.children;
            pc.erase(std::remove(pc.begin(), pc.end(), id), pc.end());
        }
        node.parent = 0;
    }
    if (node.region != UiRegion::None) {
        if (Frame *f = App::instance().get_frame(node.frame_id)) {
            f->detach_from_region(id);
        }
        node.region = UiRegion::None;
    }
    if (node.widget) {
        detach_widget_from_gtk_parent(node.widget);
        widget_to_id_.erase(node.widget);
        g_object_unref(node.widget);
        node.widget = nullptr;
    }
    node.alive = false;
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
    if (!parent->widget || !GTK_IS_BOX(parent->widget)) {
        throw std::runtime_error("ui/node/insert!: parent node is not a container box");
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

    if (key == "visible") {
        bool vis = parse_bool_prop(val);
        gtk_widget_set_visible(node->widget, vis ? TRUE : FALSE);
        node->props[key] = vis;
        return true;
    }
    if (key == "css-class") {
        if (auto old_it = node->props.find(key); old_it != node->props.end()) {
            if (auto old_cls = prop_as_string(old_it->second); old_cls && !old_cls->empty()) {
                std::string old_str(*old_cls);
                gtk_widget_remove_css_class(node->widget, old_str.c_str());
            }
        }
        if (auto cls = prop_as_string(val); cls && !cls->empty()) {
            std::string cls_str(*cls);
            gtk_widget_add_css_class(node->widget, cls_str.c_str());
            node->props[key] = cls_str;
        } else {
            node->props.erase(key);
        }
        return true;
    }
    if (key == "text") {
        if (GTK_IS_LABEL(node->widget)) {
            std::string txt;
            if (auto sv = prop_as_string(val)) txt.assign(*sv);
            gtk_label_set_text(GTK_LABEL(node->widget), txt.c_str());
            node->props[key] = txt;
            return true;
        }
        return false;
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
        return false;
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

std::optional<UiPropValue> UiNodeRegistry::get_prop(NodeId id, const std::string &key) const {
    const UiNode *node = get(id);
    if (!node) return std::nullopt;

    if (key == "visible" && node->widget) {
        return UiPropValue{gtk_widget_get_visible(node->widget) != 0};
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

} // namespace lr
