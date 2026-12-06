#include "ui/pane.hpp"
#include "doc/doc_view.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"
#include "ui/canvas_view.hpp"
#include "ui/frame.hpp"
#include "ui/list_view.hpp"
#include "ui/node.hpp"

#include <algorithm>
#include <cmath>
#include <limits>

namespace lr {

namespace {

void on_pane_click(GtkGestureClick * /*g*/, int /*n*/, double /*x*/, double /*y*/, gpointer user_data) {
    PaneId pid = static_cast<PaneId>(reinterpret_cast<uintptr_t>(user_data));
    App::instance().focus_pane_by_id(pid);
}

void redraw_view_widget(GtkWidget *widget) {
    if (!widget) return;
    if (LR_IS_DOC_VIEW(widget)) lr_doc_view_invalidate(LR_DOC_VIEW(widget));
    else if (LR_IS_CANVAS_VIEW(widget)) lr_canvas_view_invalidate(LR_CANVAS_VIEW(widget));
    else if (LR_IS_LIST_VIEW(widget)) gtk_widget_queue_resize(widget);
    else gtk_widget_queue_draw(widget);
}

void replace_container_child(GtkWidget *parent_container, GtkWidget *old_child, GtkWidget *new_child, bool is_first_child) {
    if (GTK_IS_BOX(parent_container)) {
        if (old_child) gtk_box_remove(GTK_BOX(parent_container), old_child);
        if (new_child) gtk_box_append(GTK_BOX(parent_container), new_child);
    } else if (GTK_IS_PANED(parent_container)) {
        if (is_first_child) gtk_paned_set_start_child(GTK_PANED(parent_container), new_child);
        else gtk_paned_set_end_child(GTK_PANED(parent_container), new_child);
    }
}

void mount_pane_component(PaneNode *leaf, const char *comp_name) {
    if (!leaf || leaf->container_node == 0 || !comp_name) return;
    Frame *f = App::instance().get_frame(leaf->frame_id);
    if (!f || f->is_closing()) return;
    if (!JanetVm::instance().is_ready() || !JanetVm::instance().is_main_thread()) return;
    App::ScopedCallContext call_ctx("ui/pane/mount-component");
    Janet argv[5] = {
        jhelp::make_id(leaf->frame_id),
        jhelp::make_id(leaf->pane_id),
        jhelp::make_id(leaf->buf_id),
        janet_ckeywordv(comp_name),
        jhelp::make_id(leaf->container_node),
    };
    JanetVm::instance().call_global("ui/pane/mount-component", 5, argv, nullptr);
}

} // namespace

void PaneTree::teardown_leaf_container(PaneNode *leaf) {
    if (!leaf || leaf->container_node == 0) return;
    NodeId cid = leaf->container_node;
    FrameId fid = leaf->frame_id;
    PaneId pid = leaf->pane_id;
    leaf->container_node = 0;
    if (JanetVm::instance().is_ready() && JanetVm::instance().is_main_thread()) {
        Frame *f = App::instance().get_frame(fid);
        if (!f || !f->is_closing()) {
            App::ScopedCallContext call_ctx("ui/pane/unmount-component");
            Janet argv[2] = {jhelp::make_id(fid), jhelp::make_id(pid)};
            JanetVm::instance().call_global("ui/pane/unmount-component", 2, argv, nullptr);
        }
    }
    UiNodeRegistry::instance().destroy(cid, /*allow_builtin=*/true);
}

std::unique_ptr<PaneNode> PaneTree::create_leaf(FrameId frame_id, PaneId pane_id, BufId buf_id) {
    auto leaf = std::make_unique<PaneNode>();
    leaf->frame_id = frame_id;
    leaf->pane_id = pane_id;

    leaf->leaf_box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_hexpand(leaf->leaf_box, TRUE);
    gtk_widget_set_vexpand(leaf->leaf_box, TRUE);
    gtk_widget_add_css_class(leaf->leaf_box, "lr-pane-unfocused");

    GtkGesture *click = gtk_gesture_click_new();
    g_signal_connect(click, "pressed", G_CALLBACK(on_pane_click), reinterpret_cast<gpointer>(static_cast<uintptr_t>(pane_id)));
    gtk_widget_add_controller(leaf->leaf_box, GTK_EVENT_CONTROLLER(click));

    attach_view_to_leaf(leaf.get(), buf_id);
    return leaf;
}

void PaneTree::attach_view_to_leaf(PaneNode *leaf, BufId buf_id) {
    if (!leaf || !leaf->leaf_box) return;
    teardown_leaf_container(leaf);
    if (leaf->buf_id != 0) App::instance().detach_pane_from_buffer(leaf->pane_id, leaf->buf_id);
    while (GtkWidget *child = gtk_widget_get_first_child(leaf->leaf_box))
        gtk_box_remove(GTK_BOX(leaf->leaf_box), child);
    leaf->view_widget = nullptr;
    leaf->buf_id = buf_id;

    auto buf = App::instance().get_buffer(buf_id);
    if (!buf) {
        leaf->view_type = BufType::Text;
        GtkWidget *empty = gtk_label_new("");
        gtk_widget_set_hexpand(empty, TRUE);
        gtk_widget_set_vexpand(empty, TRUE);
        leaf->view_widget = empty;
        gtk_box_append(GTK_BOX(leaf->leaf_box), empty);
        return;
    }

    leaf->view_type = buf->type;
    App::instance().attach_pane_to_buffer(leaf->pane_id, buf_id);

    switch (buf->type) {
    case BufType::Document:
        leaf->view_widget = lr_doc_view_new(buf_id, leaf->pane_id);
        break;
    case BufType::Canvas:
        leaf->view_widget = lr_canvas_view_new(buf_id, leaf->pane_id);
        break;
    case BufType::List:
    case BufType::Grid:
        leaf->view_widget = lr_list_view_new(buf_id, leaf->pane_id);
        break;
    case BufType::Text: {
        GtkWidget *scrolled = gtk_scrolled_window_new();
        gtk_widget_add_css_class(scrolled, "lr-text-scroll");
        gtk_widget_set_hexpand(scrolled, TRUE);
        gtk_widget_set_vexpand(scrolled, TRUE);
        GtkWidget *tv = gtk_text_view_new_with_buffer(buf->text_buffer);
        gtk_text_view_set_editable(GTK_TEXT_VIEW(tv), FALSE);
        gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(tv), FALSE);
        gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(tv), GTK_WRAP_WORD_CHAR);
        gtk_widget_add_css_class(tv, "lr-text-view");
        GtkGesture *click = gtk_gesture_click_new();
        g_signal_connect(click, "pressed", G_CALLBACK(on_pane_click), reinterpret_cast<gpointer>(static_cast<uintptr_t>(leaf->pane_id)));
        gtk_widget_add_controller(tv, GTK_EVENT_CONTROLLER(click));
        gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scrolled), tv);
        leaf->view_widget = scrolled;
        break;
    }
    case BufType::Repl: {
        GtkWidget *container = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
        gtk_widget_set_hexpand(container, TRUE);
        gtk_widget_set_vexpand(container, TRUE);
        leaf->container_node = UiNodeRegistry::instance().register_native(leaf->frame_id, container, "", /*builtin=*/true);
        leaf->view_widget = container;
        break;
    }
    }

    if (leaf->view_widget) gtk_box_append(GTK_BOX(leaf->leaf_box), leaf->view_widget);
    if (buf->type == BufType::Repl && leaf->container_node != 0 && App::instance().get_frame(leaf->frame_id)) {
        mount_pane_component(leaf, "repl");
    }
}

void PaneTree::init_root(GtkWidget *workspace_box, FrameId frame_id, PaneId pane_id, BufId buf_id) {
    frame_id_ = frame_id;
    workspace_box_ = workspace_box;
    root_ = create_leaf(frame_id, pane_id, buf_id);
    gtk_box_append(GTK_BOX(workspace_box_), root_->root_widget());
}

PaneNode *PaneTree::find_pane_recursive(PaneNode *node, PaneId pane_id) {
    if (!node) return nullptr;
    if (node->is_leaf) return node->pane_id == pane_id ? node : nullptr;
    if (auto *p = find_pane_recursive(node->first.get(), pane_id)) return p;
    return find_pane_recursive(node->second.get(), pane_id);
}

PaneNode *PaneTree::find_pane(PaneId pane_id) {
    return find_pane_recursive(root_.get(), pane_id);
}

const PaneNode *PaneTree::find_pane_recursive(const PaneNode *node, PaneId pane_id) const {
    if (!node) return nullptr;
    if (node->is_leaf) return node->pane_id == pane_id ? node : nullptr;
    if (auto *p = find_pane_recursive(node->first.get(), pane_id)) return p;
    return find_pane_recursive(node->second.get(), pane_id);
}

const PaneNode *PaneTree::find_pane(PaneId pane_id) const {
    return find_pane_recursive(root_.get(), pane_id);
}

PaneId PaneTree::first_pane_id() const {
    const PaneNode *cur = root_.get();
    while (cur && !cur->is_leaf) cur = cur->first.get();
    return cur ? cur->pane_id : 0;
}

void PaneTree::collect_panes(std::vector<PaneId> &out) const {
    auto dfs = [&](auto &self, const PaneNode *n) -> void {
        if (!n) return;
        if (n->is_leaf) out.push_back(n->pane_id);
        else {
            self(self, n->first.get());
            self(self, n->second.get());
        }
    };
    dfs(dfs, root_.get());
}

std::unique_ptr<LayoutSnap> PaneTree::capture_snap(const PaneNode *node) const {
    if (!node) return nullptr;
    auto s = std::make_unique<LayoutSnap>();
    s->is_leaf = node->is_leaf;
    if (node->is_leaf) {
        s->pane_id = node->pane_id;
        s->buf_id = node->buf_id;
    } else {
        s->orientation = node->orientation;
        s->split_pos = node->paned ? gtk_paned_get_position(GTK_PANED(node->paned)) : 300;
        s->first = capture_snap(node->first.get());
        s->second = capture_snap(node->second.get());
    }
    return s;
}

void PaneTree::push_undo() {
    if (!root_) return;
    undo_stack_.push_back(capture_snap(root_.get()));
    if (undo_stack_.size() > 32) undo_stack_.erase(undo_stack_.begin());
    redo_stack_.clear();
}

std::unique_ptr<PaneNode> PaneTree::rebuild_from_snap(const LayoutSnap *snap, FrameId fid) {
    if (!snap) return nullptr;
    if (snap->is_leaf) {
        BufId bid = snap->buf_id;
        if (!App::instance().get_buffer(bid)) {
            auto all = App::instance().list_buffers();
            bid = all.empty() ? App::instance().create_buffer(BufType::Text, "scratch") : all.front();
        }
        return create_leaf(fid, snap->pane_id, bid);
    }
    auto split = std::make_unique<PaneNode>();
    split->is_leaf = false;
    split->frame_id = fid;
    split->orientation = snap->orientation;
    split->paned = gtk_paned_new(snap->orientation);
    gtk_widget_set_hexpand(split->paned, TRUE);
    gtk_widget_set_vexpand(split->paned, TRUE);
    gtk_paned_set_wide_handle(GTK_PANED(split->paned), FALSE);
    gtk_paned_set_resize_start_child(GTK_PANED(split->paned), TRUE);
    gtk_paned_set_resize_end_child(GTK_PANED(split->paned), TRUE);

    split->first = rebuild_from_snap(snap->first.get(), fid);
    split->second = rebuild_from_snap(snap->second.get(), fid);
    gtk_paned_set_start_child(GTK_PANED(split->paned), split->first->root_widget());
    gtk_paned_set_end_child(GTK_PANED(split->paned), split->second->root_widget());
    gtk_paned_set_position(GTK_PANED(split->paned), snap->split_pos);
    return split;
}

void PaneTree::apply_snap(const LayoutSnap *snap, PaneId &out_focus) {
    if (!snap || !workspace_box_) return;
    std::vector<PaneId> old_panes;
    collect_panes(old_panes);
    for (PaneId pid : old_panes) {
        if (PaneNode *pn = find_pane(pid)) {
            teardown_leaf_container(pn);
            App::instance().detach_pane_from_buffer(pid, pn->buf_id);
        }
    }
    while (GtkWidget *child = gtk_widget_get_first_child(workspace_box_))
        gtk_box_remove(GTK_BOX(workspace_box_), child);
    root_ = rebuild_from_snap(snap, frame_id_);
    if (root_) gtk_box_append(GTK_BOX(workspace_box_), root_->root_widget());
    out_focus = first_pane_id();
}

bool PaneTree::undo(PaneId &out_focus) {
    if (undo_stack_.empty()) return false;
    redo_stack_.push_back(capture_snap(root_.get()));
    auto snap = std::move(undo_stack_.back());
    undo_stack_.pop_back();
    apply_snap(snap.get(), out_focus);
    return true;
}

bool PaneTree::redo(PaneId &out_focus) {
    if (redo_stack_.empty()) return false;
    undo_stack_.push_back(capture_snap(root_.get()));
    auto snap = std::move(redo_stack_.back());
    redo_stack_.pop_back();
    apply_snap(snap.get(), out_focus);
    return true;
}

bool PaneTree::split_pane(PaneId target_pane_id, bool horizontal_split, PaneId new_pane_id, BufId new_buf_id,
                          double first_ratio) {
    push_undo();
    auto find_parent_and_split = [&](auto &self,
                                     std::unique_ptr<PaneNode> &slot,
                                     GtkWidget *parent_container,
                                     bool is_first_child) -> bool {
        if (!slot) return false;
        if (!slot->is_leaf) {
            if (self(self, slot->first, slot->paned, true)) return true;
            return self(self, slot->second, slot->paned, false);
        }
        if (slot->pane_id != target_pane_id) return false;

        FrameId fid = slot->frame_id;
        GtkOrientation orient = horizontal_split ? GTK_ORIENTATION_VERTICAL : GTK_ORIENTATION_HORIZONTAL;

        GtkWidget *existing_widget = slot->root_widget();
        int cur_w = gtk_widget_get_width(existing_widget);
        int cur_h = gtk_widget_get_height(existing_widget);

        g_object_ref(existing_widget);
        replace_container_child(parent_container, existing_widget, nullptr, is_first_child);

        auto split = std::make_unique<PaneNode>();
        split->is_leaf = false;
        split->frame_id = fid;
        split->orientation = orient;
        split->paned = gtk_paned_new(orient);
        gtk_widget_set_hexpand(split->paned, TRUE);
        gtk_widget_set_vexpand(split->paned, TRUE);
        gtk_paned_set_wide_handle(GTK_PANED(split->paned), FALSE);
        gtk_paned_set_resize_start_child(GTK_PANED(split->paned), TRUE);
        gtk_paned_set_resize_end_child(GTK_PANED(split->paned), TRUE);

        split->first = std::move(slot);
        split->second = create_leaf(fid, new_pane_id, new_buf_id);

        gtk_paned_set_start_child(GTK_PANED(split->paned), split->first->root_widget());
        gtk_paned_set_end_child(GTK_PANED(split->paned), split->second->root_widget());
        g_object_unref(existing_widget);

        int extent = horizontal_split ? cur_h : cur_w;
        if (extent <= 40) {
            if (GtkWidget *win = gtk_widget_get_ancestor(workspace_box_, GTK_TYPE_WINDOW)) {
                int dw = 0, dh = 0;
                gtk_window_get_default_size(GTK_WINDOW(win), &dw, &dh);
                extent = horizontal_split ? dh : dw;
            }
        }
        if (extent > 40) {
            double r = std::clamp(first_ratio, 0.1, 0.9);
            gtk_paned_set_position(GTK_PANED(split->paned), std::clamp(static_cast<int>(extent * r), 80, std::max(80, extent - 80)));
        }

        slot = std::move(split);
        replace_container_child(parent_container, nullptr, slot->paned, is_first_child);
        return true;
    };

    bool ok = find_parent_and_split(find_parent_and_split, root_, workspace_box_, true);
    if (!ok && !undo_stack_.empty()) undo_stack_.pop_back();
    return ok;
}

bool PaneTree::close_recursive(std::unique_ptr<PaneNode> &node_ref,
                               GtkWidget *parent_container,
                               bool is_first_child,
                               PaneId target_id,
                               PaneId &fallback_focus) {
    if (!node_ref || node_ref->is_leaf) return false;

    auto *first = node_ref->first.get();
    auto *second = node_ref->second.get();

    std::unique_ptr<PaneNode> survivor;
    PaneNode *doomed = nullptr;
    if (first && first->is_leaf && first->pane_id == target_id) {
        doomed = first;
        survivor = std::move(node_ref->second);
    } else if (second && second->is_leaf && second->pane_id == target_id) {
        doomed = second;
        survivor = std::move(node_ref->first);
    }

    if (doomed && survivor) {
        teardown_leaf_container(doomed);
        App::instance().detach_pane_from_buffer(doomed->pane_id, doomed->buf_id);

        GtkWidget *paned = node_ref->paned;
        GtkWidget *surv_w = survivor->root_widget();
        g_object_ref(surv_w);
        gtk_paned_set_start_child(GTK_PANED(paned), nullptr);
        gtk_paned_set_end_child(GTK_PANED(paned), nullptr);

        replace_container_child(parent_container, paned, surv_w, is_first_child);
        g_object_unref(surv_w);

        node_ref = std::move(survivor);
        PaneNode *f = node_ref.get();
        while (f && !f->is_leaf) f = f->first.get();
        fallback_focus = f ? f->pane_id : 0;
        return true;
    }

    if (close_recursive(node_ref->first, node_ref->paned, true, target_id, fallback_focus)) return true;
    return close_recursive(node_ref->second, node_ref->paned, false, target_id, fallback_focus);
}

bool PaneTree::close_pane(PaneId target_pane_id, PaneId &fallback_focus) {
    if (!root_ || root_->is_leaf) return false;
    push_undo();
    bool ok = close_recursive(root_, workspace_box_, true, target_pane_id, fallback_focus);
    if (!ok && !undo_stack_.empty()) undo_stack_.pop_back();
    return ok;
}

bool PaneTree::close_others(PaneId keep_pane_id) {
    if (!root_ || root_->is_leaf) return false;
    PaneNode *keep = find_pane(keep_pane_id);
    if (!keep) return false;

    push_undo();
    BufId keep_buf = keep->buf_id;

    std::vector<PaneId> all;
    collect_panes(all);
    for (PaneId pid : all) {
        if (PaneNode *pn = find_pane(pid)) {
            teardown_leaf_container(pn);
            App::instance().detach_pane_from_buffer(pid, pn->buf_id);
        }
    }
    while (GtkWidget *child = gtk_widget_get_first_child(workspace_box_))
        gtk_box_remove(GTK_BOX(workspace_box_), child);
    root_ = create_leaf(frame_id_, keep_pane_id, keep_buf);
    gtk_box_append(GTK_BOX(workspace_box_), root_->root_widget());
    return true;
}

void PaneTree::balance() {
    auto rec = [&](auto &self, PaneNode *n) -> void {
        if (!n || n->is_leaf) return;
        if (n->paned) {
            int w = gtk_widget_get_width(n->paned);
            int h = gtk_widget_get_height(n->paned);
            int pos = (n->orientation == GTK_ORIENTATION_HORIZONTAL) ? (w / 2) : (h / 2);
            if (pos > 20) {
                gtk_paned_set_position(GTK_PANED(n->paned), pos);
                gtk_widget_queue_resize(n->paned);
            }
        }
        self(self, n->first.get());
        self(self, n->second.get());
    };
    rec(rec, root_.get());
    redraw_all();
}

namespace {

struct SplitAncestor {
    PaneNode *split = nullptr;
    bool in_first = true;
};

bool collect_ancestors(PaneNode *node, PaneId target, std::vector<SplitAncestor> &out) {
    if (!node) return false;
    if (node->is_leaf) return node->pane_id == target;
    if (collect_ancestors(node->first.get(), target, out)) {
        out.push_back({node, true});
        return true;
    }
    if (collect_ancestors(node->second.get(), target, out)) {
        out.push_back({node, false});
        return true;
    }
    return false;
}

} // namespace

bool PaneTree::resize_pane(PaneId pane_id, const std::string &dir, int delta_px) {
    std::vector<SplitAncestor> chain;
    if (!collect_ancestors(root_.get(), pane_id, chain) || chain.empty()) return false;
    bool horiz = (dir == "wider" || dir == "narrower" || dir == "left" || dir == "right");
    bool vert = (dir == "taller" || dir == "shorter" || dir == "up" || dir == "down");
    if (!horiz && !vert) return false;
    GtkOrientation want = horiz ? GTK_ORIENTATION_HORIZONTAL : GTK_ORIENTATION_VERTICAL;

    for (const auto &anc : chain) {
        PaneNode *sp = anc.split;
        if (!sp || !sp->paned || sp->orientation != want) continue;

        int total = horiz ? gtk_widget_get_width(sp->paned) : gtk_widget_get_height(sp->paned);
        if (total <= 160) total = 800;
        int cur_pos = gtk_paned_get_position(GTK_PANED(sp->paned));
        int step = std::max(16, delta_px);
        int signed_delta = 0;
        if (dir == "left" || dir == "up") signed_delta = -step;
        else if (dir == "right" || dir == "down") signed_delta = step;
        else if (dir == "wider" || dir == "taller") signed_delta = anc.in_first ? step : -step;
        else signed_delta = anc.in_first ? -step : step;

        int max_pos = std::max(80, total - 80);
        int next_pos = std::clamp(cur_pos + signed_delta, 80, max_pos);
        if (next_pos == cur_pos) return false;
        push_undo();
        gtk_paned_set_position(GTK_PANED(sp->paned), next_pos);
        gtk_widget_queue_resize(sp->paned);
        return true;
    }
    return false;
}

void PaneTree::redraw_all() {
    auto rec = [&](auto &self, PaneNode *n) -> void {
        if (!n) return;
        if (n->is_leaf) {
            redraw_view_widget(n->view_widget);
            return;
        }
        self(self, n->first.get());
        self(self, n->second.get());
    };
    rec(rec, root_.get());
}

PaneId PaneTree::find_neighbor(PaneId current_pane_id, const std::string &dir) {
    if (!root_ || root_->is_leaf || !workspace_box_) return 0;

    struct PaneRect { PaneId id; double cx; double cy; };
    std::vector<PaneRect> rects;

    std::vector<PaneId> all;
    collect_panes(all);
    bool all_allocated = !all.empty();
    for (PaneId pid : all) {
        PaneNode *pn = find_pane(pid);
        graphene_rect_t b{};
        if (!pn || !pn->leaf_box || !gtk_widget_compute_bounds(pn->leaf_box, workspace_box_, &b) ||
            b.size.width <= 2.0f || b.size.height <= 2.0f) {
            all_allocated = false;
            break;
        }
        rects.push_back({pid, b.origin.x + b.size.width * 0.5, b.origin.y + b.size.height * 0.5});
    }

    if (!all_allocated) {
        rects.clear();
        auto walk = [&](auto &self, const PaneNode *n, double x, double y, double w, double h) -> void {
            if (!n) return;
            if (n->is_leaf) {
                rects.push_back({n->pane_id, x + w * 0.5, y + h * 0.5});
                return;
            }
            if (n->orientation == GTK_ORIENTATION_HORIZONTAL) {
                self(self, n->first.get(), x, y, w * 0.5, h);
                self(self, n->second.get(), x + w * 0.5, y, w * 0.5, h);
            } else {
                self(self, n->first.get(), x, y, w, h * 0.5);
                self(self, n->second.get(), x, y + h * 0.5, w, h * 0.5);
            }
        };
        walk(walk, root_.get(), 0.0, 0.0, 1000.0, 1000.0);
    }

    double cx = 0.0, cy = 0.0;
    bool found_cur = false;
    for (const auto &r : rects) {
        if (r.id == current_pane_id) {
            cx = r.cx;
            cy = r.cy;
            found_cur = true;
            break;
        }
    }
    if (!found_cur) return 0;

    PaneId best = 0;
    double best_score = std::numeric_limits<double>::max();
    for (const auto &r : rects) {
        if (r.id == current_pane_id) continue;
        double dx = r.cx - cx;
        double dy = r.cy - cy;
        bool match = false;
        double score = 0.0;
        if (dir == "left" && dx < -4.0) {
            match = true;
            score = (-dx) + std::abs(dy) * 2.0;
        } else if (dir == "right" && dx > 4.0) {
            match = true;
            score = dx + std::abs(dy) * 2.0;
        } else if (dir == "up" && dy < -4.0) {
            match = true;
            score = (-dy) + std::abs(dx) * 2.0;
        } else if (dir == "down" && dy > 4.0) {
            match = true;
            score = dy + std::abs(dx) * 2.0;
        }
        if (match && score < best_score) {
            best_score = score;
            best = r.id;
        }
    }
    return best;
}

bool PaneTree::swap_panes(PaneId a, PaneId b) {
    if (a == 0 || b == 0 || a == b) return false;
    PaneNode *pa = find_pane(a);
    PaneNode *pb = find_pane(b);
    if (!pa || !pb) return false;
    push_undo();
    BufId ba = pa->buf_id;
    BufId bb = pb->buf_id;
    attach_view_to_leaf(pa, bb);
    if (PaneNode *pb2 = find_pane(b)) attach_view_to_leaf(pb2, ba);
    return true;
}

void PaneTree::set_pane_buffer(PaneId target_pane_id, BufId new_buf_id) {
    if (PaneNode *leaf = find_pane(target_pane_id)) attach_view_to_leaf(leaf, new_buf_id);
}

void PaneTree::mount_pending_components() {
    auto rec = [&](auto &self, PaneNode *n) -> void {
        if (!n) return;
        if (n->is_leaf) {
            if (n->view_type == BufType::Repl && n->container_node != 0) {
                UiNode *cn = UiNodeRegistry::instance().get(n->container_node);
                if (cn && cn->children.empty()) {
                    mount_pane_component(n, "repl");
                }
            }
            return;
        }
        self(self, n->first.get());
        self(self, n->second.get());
    };
    rec(rec, root_.get());
}

void PaneTree::update_focus_recursive(PaneNode *node, PaneId focused_pane_id) {
    if (!node) return;
    if (node->is_leaf && node->leaf_box) {
        if (node->pane_id == focused_pane_id) {
            gtk_widget_remove_css_class(node->leaf_box, "lr-pane-unfocused");
            gtk_widget_add_css_class(node->leaf_box, "lr-pane-focused");
        } else {
            gtk_widget_remove_css_class(node->leaf_box, "lr-pane-focused");
            gtk_widget_add_css_class(node->leaf_box, "lr-pane-unfocused");
        }
        return;
    }
    update_focus_recursive(node->first.get(), focused_pane_id);
    update_focus_recursive(node->second.get(), focused_pane_id);
}

void PaneTree::update_focus_styles(PaneId focused_pane_id) {
    update_focus_recursive(root_.get(), focused_pane_id);
}

} // namespace lr
