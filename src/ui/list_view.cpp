#include "ui/list_view.hpp"
#include "core/worker_pool.hpp"
#include "ui/app.hpp"
#include "ui/buffer.hpp"

#include <gdk-pixbuf/gdk-pixbuf.h>

#include <algorithm>
#include <atomic>
#include <cstring>

namespace lr {

struct ListItemImpl {
    std::string id;
    std::string title;
    std::string sub;
    std::string meta;
    std::string thumb_path;
    double progress = 0.0;
    JanetRoot raw_item;
    GdkTexture *thumb = nullptr;
    bool loading_thumb = false;
};

struct ListViewImpl {
    LispReadListView *widget = nullptr;
    BufId buf_id = 0;
    PaneId pane_id = 0;

    GtkWidget *scrolled = nullptr;
    GtkSingleSelection *selection = nullptr;
    GtkWidget *active_view = nullptr; // GtkListView or GtkGridView
    BufType active_kind = BufType::List;
    int grid_cols = 4;
};

} // namespace lr

struct _LispReadListItem {
    GObject parent_instance;
    lr::ListItemImpl *impl;
};

G_DEFINE_FINAL_TYPE(LispReadListItem, lr_list_item, G_TYPE_OBJECT)

static void lr_list_item_finalize(GObject *obj) {
    auto *self = LR_LIST_ITEM(obj);
    if (self->impl) {
        if (self->impl->thumb) {
            g_object_unref(self->impl->thumb);
            self->impl->thumb = nullptr;
        }
        delete self->impl;
        self->impl = nullptr;
    }
    G_OBJECT_CLASS(lr_list_item_parent_class)->finalize(obj);
}

static void lr_list_item_class_init(LispReadListItemClass *klass) {
    G_OBJECT_CLASS(klass)->finalize = lr_list_item_finalize;
}

static void lr_list_item_init(LispReadListItem *self) {
    self->impl = new lr::ListItemImpl();
}

struct _LispReadListView {
    GtkBox parent_instance;
    lr::ListViewImpl *impl;
};

G_DEFINE_FINAL_TYPE(LispReadListView, lr_list_view, GTK_TYPE_BOX)

namespace lr {

namespace {

struct CardWidgets {
    GtkWidget *root = nullptr;
    GtkWidget *picture = nullptr;
    GtkWidget *title_lbl = nullptr;
    GtkWidget *sub_lbl = nullptr;
    GtkWidget *meta_lbl = nullptr;
    GtkWidget *prog_area = nullptr;
    double progress = 0.0;
    uint64_t bind_gen = 0;
    LispReadListItem *bound_item = nullptr;
};

void card_widgets_free(gpointer data) {
    delete static_cast<CardWidgets *>(data);
}

void draw_card_progress(GtkDrawingArea * /*area*/, cairo_t *cr, int width, int height, gpointer user_data) {
    auto *cw = static_cast<CardWidgets *>(user_data);
    cairo_set_source_rgba(cr, 0.2275, 0.2275, 0.2275, 1.0); // base02 #3a3a3a
    cairo_rectangle(cr, 0, 0, width, height);
    cairo_fill(cr);

    double frac = std::clamp(cw->progress, 0.0, 1.0);
    if (frac > 0.0) {
        cairo_set_source_rgba(cr, 0.3725, 0.6863, 1.0, 1.0); // base0B #5fafff
        cairo_rectangle(cr, 0, 0, std::max(1.0, width * frac), height);
        cairo_fill(cr);
    }
}

void start_async_thumb(LispReadListItem *item, GtkListItem *list_item, CardWidgets *cw, uint64_t expected_gen, int target_h) {
    if (!item || !item->impl || item->impl->thumb_path.empty() || item->impl->loading_thumb) return;
    item->impl->loading_thumb = true;

    std::string path = item->impl->thumb_path;
    auto *item_weak = new GWeakRef();
    g_weak_ref_init(item_weak, item);
    auto *li_weak = new GWeakRef();
    g_weak_ref_init(li_weak, list_item);

    App::instance().worker_pool().post_background([path, target_h, expected_gen, cw, item_weak, li_weak]() {
        GError *err = nullptr;
        GdkPixbuf *pb = gdk_pixbuf_new_from_file_at_scale(path.c_str(), -1, target_h, TRUE, &err);
        if (err) g_error_free(err);

        GBytes *bytes = nullptr;
        int w = 0, h = 0, stride = 0;
        bool has_alpha = false;
        if (pb) {
            w = gdk_pixbuf_get_width(pb);
            h = gdk_pixbuf_get_height(pb);
            stride = gdk_pixbuf_get_rowstride(pb);
            has_alpha = gdk_pixbuf_get_has_alpha(pb) != FALSE;
            size_t total = static_cast<size_t>(stride) * static_cast<size_t>(h);
            auto *copy = static_cast<unsigned char *>(g_malloc(total));
            std::memcpy(copy, gdk_pixbuf_get_pixels(pb), total);
            bytes = g_bytes_new_take(copy, total);
            g_object_unref(pb);
        }

        WorkerPool::post_main([bytes, w, h, stride, has_alpha, expected_gen, cw, item_weak, li_weak]() {
            auto *it = static_cast<LispReadListItem *>(g_weak_ref_get(item_weak));
            auto *li = static_cast<GtkListItem *>(g_weak_ref_get(li_weak));
            if (it && it->impl) {
                it->impl->loading_thumb = false;
                if (bytes && w > 0 && h > 0) {
                    GdkMemoryFormat fmt = has_alpha ? GDK_MEMORY_R8G8B8A8 : GDK_MEMORY_R8G8B8;
                    GdkTexture *tex = gdk_memory_texture_new(w, h, fmt, bytes, static_cast<gsize>(stride));
                    if (it->impl->thumb) g_object_unref(it->impl->thumb);
                    it->impl->thumb = tex;
                    // Generation guard prevents recycled cells showing stale covers
                    if (li && cw && cw->bind_gen == expected_gen && cw->bound_item == it && GTK_IS_PICTURE(cw->picture)) {
                        gtk_picture_set_paintable(GTK_PICTURE(cw->picture), GDK_PAINTABLE(tex));
                        gtk_widget_set_visible(cw->picture, TRUE);
                    }
                }
            }
            if (bytes) g_bytes_unref(bytes);
            if (it) g_object_unref(it);
            if (li) g_object_unref(li);
            g_weak_ref_clear(item_weak);
            g_weak_ref_clear(li_weak);
            delete item_weak;
            delete li_weak;
        });
    });
}

void on_factory_setup(GtkSignalListItemFactory * /*factory*/, GtkListItem *list_item, gpointer user_data) {
    auto *impl = static_cast<ListViewImpl *>(user_data);
    auto buf = App::instance().get_buffer(impl->buf_id);
    bool is_grid = (buf && buf->type == BufType::Grid);
    int thumb_h = buf ? buf->thumb_h : 200;

    auto *cw = new CardWidgets();
    GtkWidget *box = gtk_box_new(is_grid ? GTK_ORIENTATION_VERTICAL : GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_widget_add_css_class(box, "lr-list-card");

    GtkWidget *pic = gtk_picture_new();
    gtk_picture_set_content_fit(GTK_PICTURE(pic), GTK_CONTENT_FIT_CONTAIN);
    if (is_grid) {
        gtk_widget_set_size_request(pic, -1, thumb_h);
    } else {
        gtk_widget_set_size_request(pic, 48, 66);
    }
    gtk_widget_set_visible(pic, FALSE);
    gtk_box_append(GTK_BOX(box), pic);

    GtkWidget *txt_box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    gtk_widget_set_hexpand(txt_box, TRUE);
    gtk_widget_set_valign(txt_box, GTK_ALIGN_CENTER);

    GtkWidget *title = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(title), 0.0f);
    gtk_label_set_ellipsize(GTK_LABEL(title), PANGO_ELLIPSIZE_END);
    gtk_widget_add_css_class(title, "lr-list-title");

    GtkWidget *sub = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(sub), 0.0f);
    gtk_label_set_ellipsize(GTK_LABEL(sub), PANGO_ELLIPSIZE_END);
    gtk_widget_add_css_class(sub, "lr-list-sub");

    GtkWidget *meta = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(meta), 0.0f);
    gtk_label_set_ellipsize(GTK_LABEL(meta), PANGO_ELLIPSIZE_END);
    gtk_widget_add_css_class(meta, "lr-list-meta");

    GtkWidget *prog = gtk_drawing_area_new();
    gtk_widget_set_size_request(prog, -1, 3);
    gtk_widget_set_hexpand(prog, TRUE);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(prog), draw_card_progress, cw, nullptr);

    gtk_box_append(GTK_BOX(txt_box), title);
    gtk_box_append(GTK_BOX(txt_box), sub);
    gtk_box_append(GTK_BOX(txt_box), prog);
    gtk_box_append(GTK_BOX(txt_box), meta);
    gtk_box_append(GTK_BOX(box), txt_box);

    cw->root = box;
    cw->picture = pic;
    cw->title_lbl = title;
    cw->sub_lbl = sub;
    cw->meta_lbl = meta;
    cw->prog_area = prog;

    g_object_set_data_full(G_OBJECT(list_item), "lr-card", cw, card_widgets_free);
    gtk_list_item_set_child(list_item, box);
}

void on_factory_bind(GtkSignalListItemFactory * /*factory*/, GtkListItem *list_item, gpointer user_data) {
    auto *impl = static_cast<ListViewImpl *>(user_data);
    auto *cw = static_cast<CardWidgets *>(g_object_get_data(G_OBJECT(list_item), "lr-card"));
    auto *item = LR_LIST_ITEM(gtk_list_item_get_item(list_item));
    if (!cw || !item || !item->impl) return;

    ++cw->bind_gen;
    cw->bound_item = item;
    cw->progress = item->impl->progress;

    gtk_label_set_text(GTK_LABEL(cw->title_lbl), item->impl->title.c_str());
    gtk_label_set_text(GTK_LABEL(cw->sub_lbl), item->impl->sub.c_str());
    gtk_widget_set_visible(cw->sub_lbl, !item->impl->sub.empty());

    gtk_label_set_text(GTK_LABEL(cw->meta_lbl), item->impl->meta.c_str());
    gtk_widget_set_visible(cw->meta_lbl, !item->impl->meta.empty());

    gtk_widget_set_visible(cw->prog_area, item->impl->progress >= 0.0 && !item->impl->meta.empty());
    gtk_widget_queue_draw(cw->prog_area);

    if (item->impl->thumb) {
        gtk_picture_set_paintable(GTK_PICTURE(cw->picture), GDK_PAINTABLE(item->impl->thumb));
        gtk_widget_set_visible(cw->picture, TRUE);
    } else if (!item->impl->thumb_path.empty()) {
        gtk_picture_set_paintable(GTK_PICTURE(cw->picture), nullptr);
        gtk_widget_set_visible(cw->picture, FALSE);
        auto buf = App::instance().get_buffer(impl->buf_id);
        int th = buf ? buf->thumb_h : 200;
        start_async_thumb(item, list_item, cw, cw->bind_gen, th);
    } else {
        gtk_picture_set_paintable(GTK_PICTURE(cw->picture), nullptr);
        gtk_widget_set_visible(cw->picture, FALSE);
    }
}

void on_factory_unbind(GtkSignalListItemFactory * /*factory*/, GtkListItem *list_item, gpointer /*user_data*/) {
    auto *cw = static_cast<CardWidgets *>(g_object_get_data(G_OBJECT(list_item), "lr-card"));
    if (cw) {
        ++cw->bind_gen;
        cw->bound_item = nullptr;
        gtk_picture_set_paintable(GTK_PICTURE(cw->picture), nullptr);
    }
}

void on_item_activate(GtkWidget * /*view*/, guint pos, gpointer user_data) {
    auto *impl = static_cast<ListViewImpl *>(user_data);
    App::instance().focus_pane_by_id(impl->pane_id);
    auto buf = App::instance().get_buffer(impl->buf_id);
    if (!buf || !buf->list_store) return;

    auto *item = LR_LIST_ITEM(g_list_model_get_item(G_LIST_MODEL(buf->list_store), pos));
    if (!item) return;
    if (JanetFunction *fn = buf->list_on_activate.as_function()) {
        Janet argv[1] = {lr_list_item_raw(item)};
        JanetVm::instance().pcall(fn, 1, argv);
    }
    g_object_unref(item);
}

void on_selection_changed(GtkSingleSelection *sel, GParamSpec * /*pspec*/, gpointer user_data) {
    auto *impl = static_cast<ListViewImpl *>(user_data);
    auto buf = App::instance().get_buffer(impl->buf_id);
    if (!buf || !buf->list_store) return;

    guint pos = gtk_single_selection_get_selected(sel);
    if (pos == GTK_INVALID_LIST_POSITION) return;
    auto *item = LR_LIST_ITEM(g_list_model_get_item(G_LIST_MODEL(buf->list_store), pos));
    if (!item) return;
    if (JanetFunction *fn = buf->list_on_select.as_function()) {
        Janet argv[1] = {lr_list_item_raw(item)};
        JanetVm::instance().pcall(fn, 1, argv);
    }
    g_object_unref(item);
}

void on_list_click(GtkGestureClick * /*gesture*/, int /*n_press*/, double /*x*/, double /*y*/, gpointer user_data) {
    auto *impl = static_cast<ListViewImpl *>(user_data);
    App::instance().focus_pane_by_id(impl->pane_id);
}

void rebuild_inner_view(ListViewImpl *impl) {
    auto buf = App::instance().get_buffer(impl->buf_id);
    if (!buf || !buf->list_store) return;

    if (!impl->selection) {
        impl->selection = gtk_single_selection_new(G_LIST_MODEL(g_object_ref(buf->list_store)));
        gtk_single_selection_set_autoselect(impl->selection, TRUE);
        g_signal_connect(impl->selection, "notify::selected", G_CALLBACK(on_selection_changed), impl);
    }

    GtkListItemFactory *factory = gtk_signal_list_item_factory_new();
    g_signal_connect(factory, "setup", G_CALLBACK(on_factory_setup), impl);
    g_signal_connect(factory, "bind", G_CALLBACK(on_factory_bind), impl);
    g_signal_connect(factory, "unbind", G_CALLBACK(on_factory_unbind), impl);

    GtkWidget *view = nullptr;
    if (buf->type == BufType::Grid) {
        impl->grid_cols = std::clamp(buf->grid_cols, 1, 16);
        view = gtk_grid_view_new(GTK_SELECTION_MODEL(g_object_ref(impl->selection)), factory);
        gtk_grid_view_set_max_columns(GTK_GRID_VIEW(view), static_cast<guint>(impl->grid_cols));
        gtk_grid_view_set_min_columns(GTK_GRID_VIEW(view), 1);
        gtk_widget_add_css_class(view, "lr-grid-view");
        impl->active_kind = BufType::Grid;
    } else {
        view = gtk_list_view_new(GTK_SELECTION_MODEL(g_object_ref(impl->selection)), factory);
        gtk_widget_add_css_class(view, "lr-list-view");
        impl->active_kind = BufType::List;
    }

    g_signal_connect(view, "activate", G_CALLBACK(on_item_activate), impl);
    impl->active_view = view;
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(impl->scrolled), view);
}

} // namespace

} // namespace lr

static void lr_list_view_finalize(GObject *obj) {
    auto *self = LR_LIST_VIEW(obj);
    if (self->impl) {
        if (self->impl->selection) {
            g_object_unref(self->impl->selection);
            self->impl->selection = nullptr;
        }
        delete self->impl;
        self->impl = nullptr;
    }
    G_OBJECT_CLASS(lr_list_view_parent_class)->finalize(obj);
}

static void lr_list_view_class_init(LispReadListViewClass *klass) {
    G_OBJECT_CLASS(klass)->finalize = lr_list_view_finalize;
}

static void lr_list_view_init(LispReadListView *self) {
    self->impl = new lr::ListViewImpl();
    self->impl->widget = self;

    gtk_orientable_set_orientation(GTK_ORIENTABLE(self), GTK_ORIENTATION_VERTICAL);
    gtk_widget_set_hexpand(GTK_WIDGET(self), TRUE);
    gtk_widget_set_vexpand(GTK_WIDGET(self), TRUE);

    self->impl->scrolled = gtk_scrolled_window_new();
    gtk_widget_set_hexpand(self->impl->scrolled, TRUE);
    gtk_widget_set_vexpand(self->impl->scrolled, TRUE);
    gtk_box_append(GTK_BOX(self), self->impl->scrolled);

    GtkGesture *click = gtk_gesture_click_new();
    g_signal_connect(click, "pressed", G_CALLBACK(lr::on_list_click), self->impl);
    gtk_widget_add_controller(GTK_WIDGET(self), GTK_EVENT_CONTROLLER(click));
}

namespace lr {

LispReadListItem *lr_list_item_new(const std::string &id,
                                   const std::string &title,
                                   const std::string &sub,
                                   const std::string &meta,
                                   const std::string &thumb_path,
                                   double progress,
                                   Janet raw_item) {
    auto *item = LR_LIST_ITEM(g_object_new(LR_TYPE_LIST_ITEM, nullptr));
    item->impl->id = id;
    item->impl->title = title;
    item->impl->sub = sub;
    item->impl->meta = meta;
    item->impl->thumb_path = thumb_path;
    item->impl->progress = std::clamp(progress, 0.0, 1.0);
    item->impl->raw_item.reset(raw_item);
    return item;
}

Janet lr_list_item_raw(LispReadListItem *item) {
    return (item && item->impl) ? item->impl->raw_item.get() : janet_wrap_nil();
}

GtkWidget *lr_list_view_new(BufId buf_id, PaneId pane_id) {
    auto *view = LR_LIST_VIEW(g_object_new(LR_TYPE_LIST_VIEW, nullptr));
    view->impl->buf_id = buf_id;
    view->impl->pane_id = pane_id;
    rebuild_inner_view(view->impl);
    return GTK_WIDGET(view);
}

void lr_list_view_sync_layout(LispReadListView *view) {
    if (!view || !view->impl) return;
    rebuild_inner_view(view->impl);
}

void lr_list_view_move_selection(LispReadListView *view, int delta) {
    if (!view || !view->impl || !view->impl->selection) return;
    guint n = g_list_model_get_n_items(G_LIST_MODEL(view->impl->selection));
    if (n == 0) return;
    guint cur = gtk_single_selection_get_selected(view->impl->selection);
    if (cur == GTK_INVALID_LIST_POSITION) cur = 0;
    int next = std::clamp(static_cast<int>(cur) + delta, 0, static_cast<int>(n) - 1);
    gtk_single_selection_set_selected(view->impl->selection, static_cast<guint>(next));
    if (GTK_IS_LIST_VIEW(view->impl->active_view)) {
        gtk_list_view_scroll_to(GTK_LIST_VIEW(view->impl->active_view), static_cast<guint>(next), GTK_LIST_SCROLL_NONE, nullptr);
    } else if (GTK_IS_GRID_VIEW(view->impl->active_view)) {
        gtk_grid_view_scroll_to(GTK_GRID_VIEW(view->impl->active_view), static_cast<guint>(next), GTK_LIST_SCROLL_NONE, nullptr);
    }
}

void lr_list_view_move_selection_2d(LispReadListView *view, int dx, int dy) {
    if (!view || !view->impl) return;
    int cols = (view->impl->active_kind == BufType::Grid) ? std::max(1, view->impl->grid_cols) : 1;
    lr_list_view_move_selection(view, dx + dy * cols);
}

void lr_list_view_activate_selected(LispReadListView *view) {
    if (!view || !view->impl || !view->impl->selection) return;
    guint cur = gtk_single_selection_get_selected(view->impl->selection);
    if (cur == GTK_INVALID_LIST_POSITION) return;
    on_item_activate(view->impl->active_view, cur, view->impl);
}

} // namespace lr
