#include "ui/list_view.hpp"
#include "core/worker_pool.hpp"
#include "ui/app.hpp"
#include "ui/buffer.hpp"

#include <gdk-pixbuf/gdk-pixbuf.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <vector>

namespace lr {

struct ListItemImpl {
    std::string id;
    std::string section;
    std::string title;
    std::string sub;
    std::string meta;
    std::string thumb_path;
    double progress = 0.0;
    JanetRoot raw_item;
    GdkTexture *thumb = nullptr;
};

struct SectionBlock {
    std::string name;
    GtkWidget *flow = nullptr;
    int start_flat = 0;
    int count = 0;
};

struct SectionCardRef {
    GtkWidget *flow = nullptr;
    GtkWidget *child = nullptr;
    int section_idx = 0;
    int local_idx = 0;
    guint flat_idx = 0;
};

struct ListViewImpl {
    LispReadListView *widget = nullptr;
    BufId buf_id = 0;
    PaneId pane_id = 0;

    GtkWidget *scrolled = nullptr;
    GtkSingleSelection *selection = nullptr;
    GtkWidget *active_view = nullptr; // GtkListView, GtkGridView, or sectioned GtkBox
    GtkWidget *sectioned_root = nullptr;
    BufType active_kind = BufType::List;
    bool active_sectioned = false;
    bool syncing_selection = false;
    int grid_cols = 4;

    std::vector<SectionBlock> sections;
    std::vector<SectionCardRef> section_cards;
    guint selected_flat_idx = 0;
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
    bool is_grid = false;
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

void start_async_thumb(LispReadListItem *item, GtkWidget *pic_widget, CardWidgets *cw, uint64_t expected_gen, int target_h) {
    if (!item || !item->impl || item->impl->thumb_path.empty() || !pic_widget) return;
    if (item->impl->thumb) {
        gtk_picture_set_paintable(GTK_PICTURE(pic_widget), GDK_PAINTABLE(item->impl->thumb));
        gtk_widget_set_visible(pic_widget, TRUE);
        return;
    }

    std::string path = item->impl->thumb_path;
    auto *item_weak = new GWeakRef();
    g_weak_ref_init(item_weak, item);
    auto *pic_weak = new GWeakRef();
    g_weak_ref_init(pic_weak, pic_widget);

    App::instance().worker_pool().post_background([path, target_h, expected_gen, cw, item_weak, pic_weak]() {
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

        WorkerPool::post_main([bytes, w, h, stride, has_alpha, expected_gen, cw, item_weak, pic_weak]() {
            auto *it = static_cast<LispReadListItem *>(g_weak_ref_get(item_weak));
            auto *pic = static_cast<GtkWidget *>(g_weak_ref_get(pic_weak));
            if (it && it->impl) {
                if (bytes && w > 0 && h > 0) {
                    GdkMemoryFormat fmt = has_alpha ? GDK_MEMORY_R8G8B8A8 : GDK_MEMORY_R8G8B8;
                    GdkTexture *tex = gdk_memory_texture_new(w, h, fmt, bytes, static_cast<gsize>(stride));
                    if (it->impl->thumb) g_object_unref(it->impl->thumb);
                    it->impl->thumb = tex;
                    if (pic && GTK_IS_PICTURE(pic) &&
                        (!cw || (cw->bind_gen == expected_gen && cw->bound_item == it))) {
                        gtk_picture_set_paintable(GTK_PICTURE(pic), GDK_PAINTABLE(tex));
                        gtk_widget_set_visible(pic, TRUE);
                    }
                }
            }
            if (bytes) g_bytes_unref(bytes);
            if (it) g_object_unref(it);
            if (pic) g_object_unref(pic);
            g_weak_ref_clear(item_weak);
            g_weak_ref_clear(pic_weak);
            delete item_weak;
            delete pic_weak;
        });
    });
}

CardWidgets *create_card_widgets(bool is_grid, int thumb_h, bool multi_line_title) {
    auto *cw = new CardWidgets();
    GtkWidget *box = gtk_box_new(is_grid ? GTK_ORIENTATION_VERTICAL : GTK_ORIENTATION_HORIZONTAL, 10);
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

    GtkWidget *txt_box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    gtk_widget_set_hexpand(txt_box, TRUE);
    gtk_widget_set_valign(txt_box, is_grid ? GTK_ALIGN_START : GTK_ALIGN_CENTER);

    GtkWidget *title = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(title), 0.0f);
    gtk_label_set_ellipsize(GTK_LABEL(title), PANGO_ELLIPSIZE_END);
    if (multi_line_title) {
        gtk_label_set_wrap(GTK_LABEL(title), TRUE);
        gtk_label_set_wrap_mode(GTK_LABEL(title), PANGO_WRAP_WORD_CHAR);
        gtk_label_set_lines(GTK_LABEL(title), 3);
    }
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
    cw->is_grid = is_grid;
    return cw;
}

void bind_card_widgets(CardWidgets *cw, LispReadListItem *item, int thumb_h) {
    if (!cw || !item || !item->impl) return;
    ++cw->bind_gen;
    cw->bound_item = item;
    cw->progress = item->impl->progress;

    gtk_label_set_text(GTK_LABEL(cw->title_lbl), item->impl->title.c_str());
    gtk_label_set_text(GTK_LABEL(cw->sub_lbl), item->impl->sub.c_str());
    gtk_widget_set_visible(cw->sub_lbl, !item->impl->sub.empty());

    gtk_label_set_text(GTK_LABEL(cw->meta_lbl), item->impl->meta.c_str());
    gtk_widget_set_visible(cw->meta_lbl, !item->impl->meta.empty());

    gtk_widget_set_visible(cw->prog_area, item->impl->progress > 0.0 && !item->impl->meta.empty());
    gtk_widget_queue_draw(cw->prog_area);

    if (item->impl->thumb) {
        gtk_picture_set_paintable(GTK_PICTURE(cw->picture), GDK_PAINTABLE(item->impl->thumb));
        gtk_widget_set_visible(cw->picture, TRUE);
    } else if (!item->impl->thumb_path.empty()) {
        gtk_picture_set_paintable(GTK_PICTURE(cw->picture), nullptr);
        gtk_widget_set_visible(cw->picture, cw->is_grid ? TRUE : FALSE);
        start_async_thumb(item, cw->picture, cw, cw->bind_gen, thumb_h);
    } else {
        gtk_picture_set_paintable(GTK_PICTURE(cw->picture), nullptr);
        gtk_widget_set_visible(cw->picture, FALSE);
    }
}

void on_factory_setup(GtkSignalListItemFactory * /*factory*/, GtkListItem *list_item, gpointer user_data) {
    auto *impl = static_cast<ListViewImpl *>(user_data);
    auto buf = App::instance().get_buffer(impl->buf_id);
    bool is_grid = (buf && buf->type == BufType::Grid);
    int thumb_h = buf ? buf->thumb_h : 200;

    CardWidgets *cw = create_card_widgets(is_grid, thumb_h, false);
    g_object_set_data_full(G_OBJECT(list_item), "lr-card", cw, card_widgets_free);
    gtk_list_item_set_child(list_item, cw->root);
}

void on_factory_bind(GtkSignalListItemFactory * /*factory*/, GtkListItem *list_item, gpointer user_data) {
    auto *impl = static_cast<ListViewImpl *>(user_data);
    auto *cw = static_cast<CardWidgets *>(g_object_get_data(G_OBJECT(list_item), "lr-card"));
    auto *item = LR_LIST_ITEM(gtk_list_item_get_item(list_item));
    auto buf = App::instance().get_buffer(impl->buf_id);
    int th = buf ? buf->thumb_h : 200;
    bind_card_widgets(cw, item, th);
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

void emit_select_pos(ListViewImpl *impl, guint pos) {
    auto buf = App::instance().get_buffer(impl->buf_id);
    if (!buf || !buf->list_store) return;
    if (pos >= g_list_model_get_n_items(G_LIST_MODEL(buf->list_store))) return;
    auto *item = LR_LIST_ITEM(g_list_model_get_item(G_LIST_MODEL(buf->list_store), pos));
    if (!item) return;
    if (JanetFunction *fn = buf->list_on_select.as_function()) {
        Janet argv[1] = {lr_list_item_raw(item)};
        JanetVm::instance().pcall(fn, 1, argv);
    }
    g_object_unref(item);
}

void on_selection_changed(GtkSingleSelection *sel, GParamSpec * /*pspec*/, gpointer user_data) {
    auto *impl = static_cast<ListViewImpl *>(user_data);
    guint pos = gtk_single_selection_get_selected(sel);
    if (pos == GTK_INVALID_LIST_POSITION) return;
    emit_select_pos(impl, pos);
}

void select_section_flat_index(ListViewImpl *impl, guint flat_idx, bool scroll_into_view) {
    if (!impl || impl->section_cards.empty()) return;
    guint clamped = std::min(flat_idx, static_cast<guint>(impl->section_cards.size() - 1));
    const auto &ref = impl->section_cards[clamped];

    impl->syncing_selection = true;
    for (const auto &sec : impl->sections) {
        if (sec.flow && sec.flow != ref.flow) {
            gtk_flow_box_unselect_all(GTK_FLOW_BOX(sec.flow));
        }
    }
    if (ref.flow && ref.child) {
        gtk_flow_box_select_child(GTK_FLOW_BOX(ref.flow), GTK_FLOW_BOX_CHILD(ref.child));
    }
    impl->syncing_selection = false;
    impl->selected_flat_idx = clamped;

    if (scroll_into_view && impl->scrolled && impl->sectioned_root && ref.child) {
        GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(impl->scrolled));
        graphene_rect_t b{};
        if (vadj && gtk_widget_compute_bounds(ref.child, impl->sectioned_root, &b)) {
            double val = gtk_adjustment_get_value(vadj);
            double page = gtk_adjustment_get_page_size(vadj);
            if (page > 1.0) {
                if (b.origin.y < val) {
                    gtk_adjustment_set_value(vadj, std::max(0.0, static_cast<double>(b.origin.y) - 24.0));
                } else if (b.origin.y + b.size.height > val + page) {
                    gtk_adjustment_set_value(vadj, std::max(0.0, static_cast<double>(b.origin.y + b.size.height) - page + 16.0));
                }
            }
        }
    }
    emit_select_pos(impl, clamped);
}

void on_section_selected_changed(GtkFlowBox *flow, gpointer user_data) {
    auto *impl = static_cast<ListViewImpl *>(user_data);
    if (!impl || impl->syncing_selection) return;
    GList *sel = gtk_flow_box_get_selected_children(flow);
    if (!sel) return;
    GtkWidget *child = GTK_WIDGET(sel->data);
    g_list_free(sel);

    guint flat_idx = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(child), "lr-flat-idx"));
    impl->syncing_selection = true;
    for (const auto &sec : impl->sections) {
        if (sec.flow && GTK_FLOW_BOX(sec.flow) != flow) {
            gtk_flow_box_unselect_all(GTK_FLOW_BOX(sec.flow));
        }
    }
    impl->syncing_selection = false;
    impl->selected_flat_idx = flat_idx;
    emit_select_pos(impl, flat_idx);
}

void on_section_child_activated(GtkFlowBox *flow, GtkFlowBoxChild *child, gpointer user_data) {
    auto *impl = static_cast<ListViewImpl *>(user_data);
    if (!impl || !child) return;
    guint flat_idx = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(child), "lr-flat-idx"));
    impl->selected_flat_idx = flat_idx;
    on_item_activate(GTK_WIDGET(flow), flat_idx, impl);
}

void on_list_click(GtkGestureClick * /*gesture*/, int /*n_press*/, double /*x*/, double /*y*/, gpointer user_data) {
    auto *impl = static_cast<ListViewImpl *>(user_data);
    App::instance().focus_pane_by_id(impl->pane_id);
}

void build_sectioned_view(ListViewImpl *impl, const BufferModel *buf, bool is_grid) {
    impl->sections.clear();
    impl->section_cards.clear();
    impl->selected_flat_idx = 0;

    impl->grid_cols = is_grid ? 5 : 1; // Calibre series grid is always five cards per line
    int thumb_h = std::max(80, buf->thumb_h);
    impl->active_kind = is_grid ? BufType::Grid : BufType::List;
    impl->active_sectioned = true;

    GtkWidget *root = gtk_box_new(GTK_ORIENTATION_VERTICAL, 18);
    gtk_widget_add_css_class(root, is_grid ? "lr-sectioned-grid" : "lr-sectioned-list");

    guint n = g_list_model_get_n_items(G_LIST_MODEL(buf->list_store));
    guint i = 0;
    while (i < n) {
        auto *first = LR_LIST_ITEM(g_list_model_get_item(G_LIST_MODEL(buf->list_store), i));
        std::string sec_name = (first && first->impl && !first->impl->section.empty())
                                   ? first->impl->section
                                   : "Standalone";
        if (first) g_object_unref(first);

        guint sec_start = i;
        std::vector<LispReadListItem *> sec_items;
        while (i < n) {
            auto *it = LR_LIST_ITEM(g_list_model_get_item(G_LIST_MODEL(buf->list_store), i));
            std::string nm = (it && it->impl && !it->impl->section.empty()) ? it->impl->section : "Standalone";
            if (nm != sec_name) {
                if (it) g_object_unref(it);
                break;
            }
            if (it) sec_items.push_back(it);
            ++i;
        }

        GtkWidget *sec_box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
        GtkWidget *hdr = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
        gtk_widget_add_css_class(hdr, "lr-series-header");

        GtkWidget *hdr_title = gtk_label_new(sec_name.c_str());
        gtk_label_set_xalign(GTK_LABEL(hdr_title), 0.0f);
        gtk_label_set_ellipsize(GTK_LABEL(hdr_title), PANGO_ELLIPSIZE_END);
        gtk_widget_set_hexpand(hdr_title, TRUE);
        gtk_widget_add_css_class(hdr_title, "lr-series-title");

        std::string cnt_str = std::to_string(sec_items.size()) +
                              (sec_items.size() == 1 ? " book" : " books");
        GtkWidget *hdr_count = gtk_label_new(cnt_str.c_str());
        gtk_widget_add_css_class(hdr_count, "lr-series-count");

        gtk_box_append(GTK_BOX(hdr), hdr_title);
        gtk_box_append(GTK_BOX(hdr), hdr_count);
        gtk_box_append(GTK_BOX(sec_box), hdr);

        GtkWidget *flow = gtk_flow_box_new();
        gtk_widget_add_css_class(flow, "lr-series-flow");
        gtk_flow_box_set_homogeneous(GTK_FLOW_BOX(flow), TRUE);
        gtk_flow_box_set_min_children_per_line(GTK_FLOW_BOX(flow), static_cast<guint>(impl->grid_cols));
        gtk_flow_box_set_max_children_per_line(GTK_FLOW_BOX(flow), static_cast<guint>(impl->grid_cols));
        gtk_flow_box_set_column_spacing(GTK_FLOW_BOX(flow), 12);
        gtk_flow_box_set_row_spacing(GTK_FLOW_BOX(flow), 12);
        gtk_flow_box_set_selection_mode(GTK_FLOW_BOX(flow), GTK_SELECTION_SINGLE);
        gtk_flow_box_set_activate_on_single_click(GTK_FLOW_BOX(flow), FALSE);

        int sec_idx = static_cast<int>(impl->sections.size());
        SectionBlock blk;
        blk.name = sec_name;
        blk.flow = flow;
        blk.start_flat = static_cast<int>(sec_start);
        blk.count = static_cast<int>(sec_items.size());
        impl->sections.push_back(blk);

        for (int local = 0; local < static_cast<int>(sec_items.size()); ++local) {
            guint flat = sec_start + static_cast<guint>(local);
            LispReadListItem *item = sec_items[static_cast<size_t>(local)];

            CardWidgets *cw = create_card_widgets(is_grid, thumb_h, is_grid);
            bind_card_widgets(cw, item, thumb_h);
            g_object_set_data_full(G_OBJECT(cw->root), "lr-card", cw, card_widgets_free);

            gtk_flow_box_insert(GTK_FLOW_BOX(flow), cw->root, -1);
            GtkFlowBoxChild *fbc = gtk_flow_box_get_child_at_index(GTK_FLOW_BOX(flow), local);
            if (fbc) {
                g_object_set_data(G_OBJECT(fbc), "lr-flat-idx", GUINT_TO_POINTER(flat));
            }
            SectionCardRef cref;
            cref.flow = flow;
            cref.child = fbc ? GTK_WIDGET(fbc) : nullptr;
            cref.section_idx = sec_idx;
            cref.local_idx = local;
            cref.flat_idx = flat;
            impl->section_cards.push_back(cref);

            g_object_unref(item);
        }

        g_signal_connect(flow, "selected-children-changed", G_CALLBACK(on_section_selected_changed), impl);
        g_signal_connect(flow, "child-activated", G_CALLBACK(on_section_child_activated), impl);
        gtk_box_append(GTK_BOX(sec_box), flow);
        gtk_box_append(GTK_BOX(root), sec_box);
    }

    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(impl->scrolled), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    impl->active_view = root;
    impl->sectioned_root = root;
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(impl->scrolled), root);
    if (!impl->section_cards.empty()) {
        select_section_flat_index(impl, 0, false);
    }
}

void rebuild_inner_view(ListViewImpl *impl) {
    auto buf = App::instance().get_buffer(impl->buf_id);
    if (!buf || !buf->list_store) return;

    if (buf->list_sectioned) {
        build_sectioned_view(impl, buf.get(), buf->type == BufType::Grid);
        return;
    }

    impl->active_sectioned = false;
    impl->sectioned_root = nullptr;
    impl->sections.clear();
    impl->section_cards.clear();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(impl->scrolled), GTK_POLICY_AUTOMATIC, GTK_POLICY_AUTOMATIC);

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

static void lr_list_view_size_allocate(GtkWidget *widget, int width, int height, int baseline) {
    GTK_WIDGET_CLASS(lr_list_view_parent_class)->size_allocate(widget, width, height, baseline);
    auto *self = LR_LIST_VIEW(widget);
    if (!self->impl || width < 120) return;

    if (self->impl->active_sectioned && self->impl->active_kind == lr::BufType::Grid) {
        int want_cols = std::clamp((width - 32) / 230, 2, 6);
        if (want_cols != self->impl->grid_cols) {
            self->impl->grid_cols = want_cols;
            auto *weak = new GWeakRef();
            g_weak_ref_init(weak, self);
            g_idle_add(
                [](gpointer ud) -> gboolean {
                    auto *wr = static_cast<GWeakRef *>(ud);
                    if (auto *v = static_cast<LispReadListView *>(g_weak_ref_get(wr))) {
                        if (v->impl && v->impl->active_sectioned &&
                            v->impl->active_kind == lr::BufType::Grid) {
                            guint cols = static_cast<guint>(std::clamp(v->impl->grid_cols, 2, 6));
                            for (const auto &sec : v->impl->sections) {
                                if (sec.flow && GTK_IS_FLOW_BOX(sec.flow)) {
                                    gtk_flow_box_set_min_children_per_line(GTK_FLOW_BOX(sec.flow), cols);
                                    gtk_flow_box_set_max_children_per_line(GTK_FLOW_BOX(sec.flow), cols);
                                }
                            }
                        }
                        g_object_unref(v);
                    }
                    g_weak_ref_clear(wr);
                    delete wr;
                    return G_SOURCE_REMOVE;
                },
                weak);
        }
    } else if (!self->impl->active_sectioned &&
               self->impl->active_kind == lr::BufType::Grid &&
               self->impl->active_view && GTK_IS_GRID_VIEW(self->impl->active_view)) {
        int want_cols = std::clamp((width - 32) / 230, 1, 8);
        if (want_cols != self->impl->grid_cols) {
            self->impl->grid_cols = want_cols;
            auto *weak = new GWeakRef();
            g_weak_ref_init(weak, self);
            g_idle_add(
                [](gpointer ud) -> gboolean {
                    auto *wr = static_cast<GWeakRef *>(ud);
                    if (auto *v = static_cast<LispReadListView *>(g_weak_ref_get(wr))) {
                        if (v->impl && v->impl->active_view && GTK_IS_GRID_VIEW(v->impl->active_view)) {
                            gtk_grid_view_set_max_columns(GTK_GRID_VIEW(v->impl->active_view),
                                                          static_cast<guint>(std::clamp(v->impl->grid_cols, 1, 8)));
                        }
                        g_object_unref(v);
                    }
                    g_weak_ref_clear(wr);
                    delete wr;
                    return G_SOURCE_REMOVE;
                },
                weak);
        }
    }
}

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
    GtkWidgetClass *wclass = GTK_WIDGET_CLASS(klass);
    wclass->size_allocate = lr_list_view_size_allocate;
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
                                   Janet raw_item,
                                   const std::string &section) {
    auto *item = LR_LIST_ITEM(g_object_new(LR_TYPE_LIST_ITEM, nullptr));
    item->impl->id = id;
    item->impl->section = section;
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
    if (!view || !view->impl) return;
    if (view->impl->active_sectioned) {
        if (view->impl->section_cards.empty()) return;
        int n = static_cast<int>(view->impl->section_cards.size());
        int cur = static_cast<int>(view->impl->selected_flat_idx);
        int next = std::clamp(cur + delta, 0, n - 1);
        select_section_flat_index(view->impl, static_cast<guint>(next), true);
        return;
    }
    if (!view->impl->selection) return;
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
    if (view->impl->active_sectioned) {
        auto &cards = view->impl->section_cards;
        auto &secs = view->impl->sections;
        if (cards.empty() || secs.empty()) return;

        int cur_flat = std::clamp(static_cast<int>(view->impl->selected_flat_idx),
                                  0, static_cast<int>(cards.size()) - 1);
        if (dx != 0) {
            cur_flat = std::clamp(cur_flat + dx, 0, static_cast<int>(cards.size()) - 1);
        }
        if (dy != 0) {
            const auto &ref = cards[static_cast<size_t>(cur_flat)];
            int sidx = ref.section_idx;
            int local = ref.local_idx;
            int cols = std::max(view->impl->active_kind == BufType::Grid ? 2 : 1, view->impl->grid_cols);
            int col = local % cols;
            if (dy > 0) {
                if (local + cols < secs[static_cast<size_t>(sidx)].count) {
                    cur_flat = secs[static_cast<size_t>(sidx)].start_flat + local + cols;
                } else if (sidx + 1 < static_cast<int>(secs.size())) {
                    const auto &nxt = secs[static_cast<size_t>(sidx + 1)];
                    cur_flat = nxt.start_flat + std::min(std::max(0, nxt.count - 1), col);
                } else {
                    cur_flat = static_cast<int>(cards.size()) - 1;
                }
            } else {
                if (local - cols >= 0) {
                    cur_flat = secs[static_cast<size_t>(sidx)].start_flat + local - cols;
                } else if (sidx > 0) {
                    const auto &prv = secs[static_cast<size_t>(sidx - 1)];
                    int last_row_start = ((prv.count - 1) / cols) * cols;
                    cur_flat = prv.start_flat + std::min(std::max(0, prv.count - 1), last_row_start + col);
                } else {
                    cur_flat = 0;
                }
            }
        }
        select_section_flat_index(view->impl, static_cast<guint>(cur_flat), true);
        return;
    }
    int cols = (view->impl->active_kind == BufType::Grid) ? std::max(1, view->impl->grid_cols) : 1;
    lr_list_view_move_selection(view, dx + dy * cols);
}

void lr_list_view_select_index(LispReadListView *view, int index) {
    if (!view || !view->impl) return;
    if (view->impl->active_sectioned) {
        if (view->impl->section_cards.empty()) return;
        int n = static_cast<int>(view->impl->section_cards.size());
        int resolved = (index < 0) ? (n + index) : index;
        int clamped = std::clamp(resolved, 0, n - 1);
        select_section_flat_index(view->impl, static_cast<guint>(clamped), true);
        if (clamped == 0 && view->impl->scrolled) {
            if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(view->impl->scrolled))) {
                gtk_adjustment_set_value(vadj, gtk_adjustment_get_lower(vadj));
            }
        }
        return;
    }
    if (!view->impl->selection) return;
    guint n = g_list_model_get_n_items(G_LIST_MODEL(view->impl->selection));
    if (n == 0) return;
    int resolved = (index < 0) ? (static_cast<int>(n) + index) : index;
    int clamped = std::clamp(resolved, 0, static_cast<int>(n) - 1);
    gtk_single_selection_set_selected(view->impl->selection, static_cast<guint>(clamped));
    if (GTK_IS_LIST_VIEW(view->impl->active_view)) {
        gtk_list_view_scroll_to(GTK_LIST_VIEW(view->impl->active_view), static_cast<guint>(clamped), GTK_LIST_SCROLL_NONE, nullptr);
    } else if (GTK_IS_GRID_VIEW(view->impl->active_view)) {
        gtk_grid_view_scroll_to(GTK_GRID_VIEW(view->impl->active_view), static_cast<guint>(clamped), GTK_LIST_SCROLL_NONE, nullptr);
    }
}

void lr_list_view_scroll_page(LispReadListView *view, double pages) {
    if (!view || !view->impl || !view->impl->scrolled) return;
    GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(view->impl->scrolled));
    if (!vadj) return;
    double lower = gtk_adjustment_get_lower(vadj);
    double upper = gtk_adjustment_get_upper(vadj);
    double page = gtk_adjustment_get_page_size(vadj);
    double max_val = std::max(lower, upper - page);
    double step = std::max(80.0, page) * pages;
    double cur = gtk_adjustment_get_value(vadj);
    gtk_adjustment_set_value(vadj, std::clamp(cur + step, lower, max_val));

    // Also advance selection proportionally so Vim navigation stays synchronized with viewport.
    if (view->impl->active_sectioned && !view->impl->section_cards.empty()) {
        int cols = (view->impl->active_kind == BufType::Grid) ? std::max(2, view->impl->grid_cols) : 1;
        int approx_rows = std::max(1, static_cast<int>(std::llround(std::abs(pages) * 3.0)));
        int delta = (pages >= 0.0 ? 1 : -1) * approx_rows * cols;
        lr_list_view_move_selection(view, delta);
    } else if (!view->impl->active_sectioned) {
        int cols = (view->impl->active_kind == BufType::Grid) ? std::max(1, view->impl->grid_cols) : 1;
        int approx_rows = std::max(1, static_cast<int>(std::llround(std::abs(pages) * 4.0)));
        lr_list_view_move_selection(view, (pages >= 0.0 ? 1 : -1) * approx_rows * cols);
    }
}

void lr_list_view_jump_section(LispReadListView *view, int delta) {
    if (!view || !view->impl || !view->impl->active_sectioned) return;
    const auto &secs = view->impl->sections;
    const auto &cards = view->impl->section_cards;
    if (secs.empty() || cards.empty()) return;

    int cur_flat = std::clamp(static_cast<int>(view->impl->selected_flat_idx), 0, static_cast<int>(cards.size()) - 1);
    int cur_sec = cards[static_cast<size_t>(cur_flat)].section_idx;
    int target_sec = std::clamp(cur_sec + delta, 0, static_cast<int>(secs.size()) - 1);
    int target_flat = secs[static_cast<size_t>(target_sec)].start_flat;
    select_section_flat_index(view->impl, static_cast<guint>(target_flat), true);
    if (target_sec == 0 && view->impl->scrolled) {
        if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(view->impl->scrolled))) {
            gtk_adjustment_set_value(vadj, gtk_adjustment_get_lower(vadj));
        }
    }
}

void lr_list_view_activate_selected(LispReadListView *view) {
    if (!view || !view->impl) return;
    if (view->impl->active_sectioned) {
        if (view->impl->section_cards.empty()) return;
        guint cur = std::min(view->impl->selected_flat_idx,
                             static_cast<guint>(view->impl->section_cards.size() - 1));
        on_item_activate(view->impl->active_view, cur, view->impl);
        return;
    }
    if (!view->impl->selection) return;
    guint cur = gtk_single_selection_get_selected(view->impl->selection);
    if (cur == GTK_INVALID_LIST_POSITION) return;
    on_item_activate(view->impl->active_view, cur, view->impl);
}

} // namespace lr
