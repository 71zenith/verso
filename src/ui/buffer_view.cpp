#include "ui/buffer_view.hpp"
#include "doc/doc_view.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"
#include "ui/canvas_view.hpp"
#include "ui/frame.hpp"
#include "ui/node.hpp"

#include <algorithm>
#include <stdexcept>

namespace lr {

namespace {

void assert_view_main_thread() {
    if (JanetVm::instance().is_ready() && !JanetVm::instance().is_main_thread()) {
        throw std::runtime_error("ui buffer-view operation must run on main thread");
    }
}

void on_text_view_click(GtkGestureClick * /*g*/, int /*n*/, double /*x*/, double /*y*/, gpointer user_data) {
    ViewId vid = static_cast<ViewId>(reinterpret_cast<uintptr_t>(user_data));
    BufferView *v = BufferViewRegistry::instance().get(vid);
    if (v && v->alive && v->pane_id != 0) {
        App::instance().focus_pane_by_id(v->pane_id);
    }
}

void redraw_buffer_view_widget(GtkWidget *widget) {
    if (!widget) return;
    if (LR_IS_DOC_VIEW(widget)) lr_doc_view_invalidate(LR_DOC_VIEW(widget));
    else if (LR_IS_CANVAS_VIEW(widget)) lr_canvas_view_invalidate(LR_CANVAS_VIEW(widget));
    else gtk_widget_queue_draw(widget);
}

void propagate_pane_to_widget(BufferView &v, PaneId new_pid) {
    if (!v.widget) return;
    if (LR_IS_DOC_VIEW(v.widget)) {
        lr_doc_view_set_pane(LR_DOC_VIEW(v.widget), new_pid);
    } else if (LR_IS_CANVAS_VIEW(v.widget)) {
        lr_canvas_view_set_pane(LR_CANVAS_VIEW(v.widget), new_pid);
    }
}

bool is_component_buffer_type(BufType type) {
    return type == BufType::Repl || type == BufType::List || type == BufType::Grid;
}

const char *component_name_for_buffer_type(BufType type) {
    if (type == BufType::Repl) return "repl";
    if (type == BufType::List || type == BufType::Grid) return "list";
    return nullptr;
}

void call_mount_buffer_component(const BufferView &v) {
    const char *cname = component_name_for_buffer_type(v.view_type);
    if (!cname || v.container_node == 0) return;
    Frame *f = App::instance().get_frame(v.frame_id);
    if (!f || f->is_closing()) return;
    if (!JanetVm::instance().is_ready() || !JanetVm::instance().is_main_thread()) return;
    App::ScopedCallContext call_ctx("ui/pane/mount-component");
    Janet argv[5] = {
        jhelp::make_id(v.frame_id),
        v.pane_id != 0 ? jhelp::make_id(v.pane_id) : janet_wrap_nil(),
        jhelp::make_id(v.buf_id),
        janet_ckeywordv(cname),
        jhelp::make_id(v.container_node),
    };
    JanetVm::instance().call_global("ui/pane/mount-component", 5, argv, nullptr);
}

void call_unmount_buffer_component(const BufferView &v) {
    if (v.container_node == 0) return;
    if (!JanetVm::instance().is_ready() || !JanetVm::instance().is_main_thread()) return;
    Frame *f = App::instance().get_frame(v.frame_id);
    if (f && f->is_closing()) return;
    App::ScopedCallContext call_ctx("ui/pane/unmount-component");
    Janet argv[3] = {
        jhelp::make_id(v.frame_id),
        v.pane_id != 0 ? jhelp::make_id(v.pane_id) : janet_wrap_nil(),
        jhelp::make_id(v.container_node),
    };
    JanetVm::instance().call_global("ui/pane/unmount-component", 3, argv, nullptr);
}

void call_rebind_component_pane(const BufferView &v, PaneId old_pid, PaneId new_pid) {
    if (v.container_node == 0 || !is_component_buffer_type(v.view_type)) return;
    if (!JanetVm::instance().is_ready() || !JanetVm::instance().is_main_thread()) return;
    Frame *f = App::instance().get_frame(v.frame_id);
    if (f && f->is_closing()) return;
    App::ScopedCallContext call_ctx("ui/pane/rebind-component-pane");
    Janet argv[3] = {
        jhelp::make_id(v.container_node),
        old_pid != 0 ? jhelp::make_id(old_pid) : janet_wrap_nil(),
        new_pid != 0 ? jhelp::make_id(new_pid) : janet_wrap_nil(),
    };
    JanetVm::instance().call_global("ui/pane/rebind-component-pane", 3, argv, nullptr);
}

} // namespace

BufferViewRegistry &BufferViewRegistry::instance() {
    static BufferViewRegistry reg;
    return reg;
}

ViewId BufferViewRegistry::create(FrameId fid, BufId buf_id, PaneId pane_id) {
    assert_view_main_thread();
    if (fid == 0 || !App::instance().get_frame(fid)) {
        throw std::runtime_error("ui/view/new: invalid or closed frame");
    }

    ViewId vid = next_handle_id();
    BufferView bv;
    bv.id = vid;
    bv.frame_id = fid;
    bv.pane_id = pane_id;
    bv.alive = true;

    auto buf = (buf_id != 0) ? App::instance().get_buffer(buf_id) : nullptr;
    if (!buf) {
        bv.buf_id = 0;
        bv.view_type = BufType::Text;
        bv.is_empty = true;
        GtkWidget *empty = gtk_label_new("");
        gtk_widget_set_hexpand(empty, TRUE);
        gtk_widget_set_vexpand(empty, TRUE);
        bv.widget = empty;
    } else {
        bv.buf_id = buf_id;
        bv.view_type = buf->type;
        bv.is_empty = false;
        switch (buf->type) {
        case BufType::Document:
            bv.widget = lr_doc_view_new(buf_id, pane_id);
            break;
        case BufType::Canvas:
            bv.widget = lr_canvas_view_new(buf_id, pane_id);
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
            g_signal_connect(click, "pressed", G_CALLBACK(on_text_view_click),
                             reinterpret_cast<gpointer>(static_cast<uintptr_t>(vid)));
            gtk_widget_add_controller(tv, GTK_EVENT_CONTROLLER(click));
            gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scrolled), tv);
            bv.widget = scrolled;
            break;
        }
        case BufType::List:
        case BufType::Grid:
        case BufType::Repl: {
            GtkWidget *container = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
            gtk_widget_set_hexpand(container, TRUE);
            gtk_widget_set_vexpand(container, TRUE);
            bv.container_node = UiNodeRegistry::instance().register_native(fid, container, "", /*builtin=*/true);
            bv.widget = container;
            break;
        }
        }
    }

    if (!bv.widget) {
        throw std::runtime_error("ui/view/new: failed to create view widget");
    }

    g_object_ref_sink(bv.widget);
    widget_to_id_.emplace(bv.widget, vid);
    auto [ins_it, _] = views_.emplace(vid, std::move(bv));

    if (pane_id != 0 && ins_it->second.buf_id != 0) {
        App::instance().attach_pane_to_buffer(pane_id, ins_it->second.buf_id);
    }
    if (is_component_buffer_type(ins_it->second.view_type) && ins_it->second.container_node != 0) {
        call_mount_buffer_component(ins_it->second);
    }
    return vid;
}

bool BufferViewRegistry::destroy(ViewId id) {
    assert_view_main_thread();
    auto it = views_.find(id);
    if (it == views_.end() || !it->second.alive) return false;

    if (it->second.host_node != 0) {
        detach_from_node(it->second.host_node);
        it = views_.find(id);
        if (it == views_.end() || !it->second.alive) return false;
    }

    BufferView &bv = it->second;
    if (bv.pane_id != 0 && bv.buf_id != 0) {
        PaneId old_pid = bv.pane_id;
        bv.pane_id = 0;
        App::instance().detach_pane_from_buffer(old_pid, bv.buf_id);
        it = views_.find(id);
        if (it == views_.end()) return true;
    }

    if (bv.container_node != 0) {
        NodeId cid = bv.container_node;
        call_unmount_buffer_component(bv);
        it = views_.find(id);
        if (it == views_.end()) return true;
        it->second.container_node = 0;
        UiNodeRegistry::instance().destroy(cid, /*allow_builtin=*/true);
    }

    it = views_.find(id);
    if (it == views_.end()) return true;
    BufferView &fin = it->second;
    if (fin.widget) {
        detach_widget_from_gtk_parent(fin.widget);
        widget_to_id_.erase(fin.widget);
        g_object_unref(fin.widget);
        fin.widget = nullptr;
    }
    fin.alive = false;
    views_.erase(it);
    return true;
}

void BufferViewRegistry::destroy_frame_views(FrameId fid) {
    assert_view_main_thread();
    if (fid == 0) return;
    std::vector<ViewId> ids;
    for (const auto &[vid, bv] : views_) {
        if (bv.frame_id == fid && bv.alive) {
            ids.push_back(vid);
        }
    }
    for (ViewId vid : ids) {
        destroy(vid);
    }
}

void BufferViewRegistry::destroy_all() {
    assert_view_main_thread();
    std::vector<ViewId> ids;
    ids.reserve(views_.size());
    for (const auto &[vid, bv] : views_) {
        if (bv.alive) ids.push_back(vid);
    }
    for (ViewId vid : ids) {
        destroy(vid);
    }
}

bool BufferViewRegistry::alive(ViewId id) const {
    auto it = views_.find(id);
    return it != views_.end() && it->second.alive;
}

BufferView *BufferViewRegistry::get(ViewId id) {
    auto it = views_.find(id);
    return (it != views_.end() && it->second.alive) ? &it->second : nullptr;
}

const BufferView *BufferViewRegistry::get(ViewId id) const {
    auto it = views_.find(id);
    return (it != views_.end() && it->second.alive) ? &it->second : nullptr;
}

BufferView *BufferViewRegistry::find_for_pane(PaneId pid) {
    if (pid == 0) return nullptr;
    UiNode *pn = UiNodeRegistry::instance().find_by_pane(pid);
    if (!pn || pn->view_id == 0) return nullptr;
    return get(pn->view_id);
}

const BufferView *BufferViewRegistry::find_for_pane(PaneId pid) const {
    if (pid == 0) return nullptr;
    const UiNode *pn = UiNodeRegistry::instance().find_by_pane(pid);
    if (!pn || pn->view_id == 0) return nullptr;
    return get(pn->view_id);
}

std::vector<BufferView *> BufferViewRegistry::views_for_buffer(BufId bid) {
    std::vector<BufferView *> out;
    if (bid == 0) return out;
    for (auto &[vid, bv] : views_) {
        (void)vid;
        if (bv.alive && bv.buf_id == bid) {
            out.push_back(&bv);
        }
    }
    return out;
}

BufferView *BufferViewRegistry::active_view_for_buffer(BufId bid) {
    if (bid == 0) return nullptr;
    if (Frame *f = App::instance().current_frame()) {
        if (BufferView *fv = find_for_pane(f->focused_pane()); fv && fv->buf_id == bid) {
            return fv;
        }
    }
    if (auto buf = App::instance().get_buffer(bid)) {
        for (PaneId pid : buf->attached_panes) {
            if (BufferView *pv = find_for_pane(pid); pv && pv->buf_id == bid) {
                return pv;
            }
        }
    }
    for (auto &[vid, bv] : views_) {
        (void)vid;
        if (bv.alive && bv.buf_id == bid) return &bv;
    }
    return nullptr;
}

bool BufferViewRegistry::set_pane_context(ViewId id, PaneId new_pane_id) {
    assert_view_main_thread();
    BufferView *bv = get(id);
    if (!bv) return false;
    if (bv->pane_id == new_pane_id) return true;

    PaneId old_pid = bv->pane_id;
    BufId bid = bv->buf_id;
    if (old_pid != 0 && bid != 0) {
        App::instance().detach_pane_from_buffer(old_pid, bid);
        bv = get(id);
        if (!bv) return false;
    }

    bv->pane_id = new_pane_id;
    propagate_pane_to_widget(*bv, new_pane_id);
    call_rebind_component_pane(*bv, old_pid, new_pane_id);

    bv = get(id);
    if (!bv) return false;
    if (new_pane_id != 0 && bid != 0) {
        App::instance().attach_pane_to_buffer(new_pane_id, bid);
    }
    return true;
}

bool BufferViewRegistry::attach_to_node(ViewId vid, NodeId host_nid) {
    assert_view_main_thread();
    BufferView *bv = get(vid);
    UiNode *host = UiNodeRegistry::instance().get(host_nid);
    if (!bv || !host || !bv->widget || !host->widget) return false;
    if (bv->frame_id != host->frame_id) {
        throw std::runtime_error("ui/node/set!: cross-frame view attachment rejected");
    }
    if (!GTK_IS_BOX(host->widget)) {
        throw std::runtime_error("ui/node/set!: :view host must be a :native container node");
    }

    if (bv->host_node == host_nid) {
        set_pane_context(vid, host->pane_id);
        return true;
    }

    // Detach any existing view on host first so :on-buffer-detach fires before :on-buffer-attach.
    if (host->view_id != 0 && host->view_id != vid) {
        detach_from_node(host_nid);
        bv = get(vid);
        host = UiNodeRegistry::instance().get(host_nid);
        if (!bv || !host) return false;
    }
    if (bv->host_node != 0) {
        detach_from_node(bv->host_node);
        bv = get(vid);
        host = UiNodeRegistry::instance().get(host_nid);
        if (!bv || !host) return false;
    }

    detach_widget_from_gtk_parent(bv->widget);
    gtk_box_append(GTK_BOX(host->widget), bv->widget);
    host->view_id = vid;
    bv->host_node = host_nid;

    set_pane_context(vid, host->pane_id);
    bv = get(vid);
    if (bv && is_component_buffer_type(bv->view_type) && bv->container_node != 0) {
        mount_pending_component(*bv);
    }
    return true;
}

void BufferViewRegistry::detach_from_node(NodeId host_nid) {
    assert_view_main_thread();
    UiNode *host = UiNodeRegistry::instance().get(host_nid);
    if (!host || host->view_id == 0) return;

    ViewId vid = host->view_id;
    host->view_id = 0;
    host->props.erase("view");

    BufferView *bv = get(vid);
    if (!bv) return;
    if (bv->widget && host->widget && gtk_widget_get_parent(bv->widget) == host->widget) {
        gtk_box_remove(GTK_BOX(host->widget), bv->widget);
    } else if (bv->widget) {
        detach_widget_from_gtk_parent(bv->widget);
    }
    bv->host_node = 0;
    set_pane_context(vid, 0);
}

void BufferViewRegistry::redraw_view(ViewId vid) {
    if (BufferView *bv = get(vid)) {
        redraw_buffer_view_widget(bv->widget);
    }
}

void BufferViewRegistry::redraw_frame_views(FrameId fid) {
    for (auto &[vid, bv] : views_) {
        (void)vid;
        if (bv.alive && bv.frame_id == fid) {
            redraw_buffer_view_widget(bv.widget);
        }
    }
}

void BufferViewRegistry::mount_pending_component(BufferView &v) {
    if (!v.alive || !is_component_buffer_type(v.view_type) || v.container_node == 0) return;
    UiNode *cn = UiNodeRegistry::instance().get(v.container_node);
    if (cn && cn->children.empty()) {
        call_mount_buffer_component(v);
    }
}

} // namespace lr
