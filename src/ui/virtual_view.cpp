#include "ui/virtual_view.hpp"
#include "core/limits.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"
#include "ui/node.hpp"
#include "ui/widget_helpers.hpp"

#include <gdk-pixbuf/gdk-pixbuf.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <stdexcept>

struct _LrWindowListSlot {
    GObject parent_instance;
    lr::VirtualView *owner;
    guint pos;
};

struct _LrWindowListSlotClass {
    GObjectClass parent_class;
};

G_DECLARE_FINAL_TYPE(LrWindowListSlot, lr_window_list_slot, LR, WINDOW_LIST_SLOT, GObject)
G_DEFINE_TYPE(LrWindowListSlot, lr_window_list_slot, G_TYPE_OBJECT)

static void lr_window_list_slot_init(LrWindowListSlot *self) {
    self->owner = nullptr;
    self->pos = 0;
}

static void lr_window_list_slot_class_init(LrWindowListSlotClass *) {}

struct _LrWindowListModel {
    GObject parent_instance;
    lr::VirtualView *owner;
    guint total;
};

struct _LrWindowListModelClass {
    GObjectClass parent_class;
};

static GType lr_window_list_model_get_item_type(GListModel *) {
    return lr_window_list_slot_get_type();
}

static guint lr_window_list_model_get_n_items(GListModel *list) {
    return reinterpret_cast<_LrWindowListModel *>(list)->total;
}

static gpointer lr_window_list_model_get_item(GListModel *list, guint position) {
    auto *self = reinterpret_cast<_LrWindowListModel *>(list);
    if (position >= self->total) return nullptr;
    if (self->owner && !self->owner->cached_item(static_cast<int>(position))) {
        self->owner->note_cache_miss(static_cast<int>(position));
    }
    auto *slot = static_cast<LrWindowListSlot *>(g_object_new(lr_window_list_slot_get_type(), nullptr));
    slot->owner = self->owner;
    slot->pos = position;
    return slot;
}

static void lr_window_list_model_iface_init(GListModelInterface *iface) {
    iface->get_item_type = lr_window_list_model_get_item_type;
    iface->get_n_items = lr_window_list_model_get_n_items;
    iface->get_item = lr_window_list_model_get_item;
}

static void lr_window_list_model_get_section(GtkSectionModel *sec_model,
                                             guint position,
                                             guint *out_start,
                                             guint *out_end) {
    auto *self = reinterpret_cast<_LrWindowListModel *>(sec_model);
    if (!self || position >= self->total) {
        *out_start = self ? self->total : 0;
        *out_end = G_MAXUINT;
        return;
    }
    if (!self->owner || self->owner->sections().empty()) {
        *out_start = 0;
        *out_end = self->total;
        return;
    }

    const auto &spans = self->owner->sections();
    const int n = static_cast<int>(self->total);
    const int p = static_cast<int>(position);

    auto it = std::upper_bound(spans.begin(), spans.end(), p,
                               [](int pos, const lr::UiSectionSpan &sp) { return pos < sp.end; });
    if (it == spans.end()) {
        int prev_end = std::clamp(spans.back().end, 0, n);
        *out_start = static_cast<guint>(std::min(prev_end, p));
        *out_end = self->total;
        return;
    }

    int sp_start = std::clamp(it->start, 0, n);
    int sp_end = std::clamp(it->end, 0, n);
    if (p >= sp_start && p < sp_end) {
        *out_start = static_cast<guint>(sp_start);
        *out_end = static_cast<guint>(sp_end);
        return;
    }

    int gap_start = (it == spans.begin()) ? 0 : std::clamp((it - 1)->end, 0, n);
    int gap_end = std::max(p + 1, std::min(n, sp_start));
    *out_start = static_cast<guint>(std::min(gap_start, p));
    *out_end = static_cast<guint>(std::min(gap_end, n));
}

static void lr_window_list_model_section_iface_init(GtkSectionModelInterface *iface) {
    iface->get_section = lr_window_list_model_get_section;
}

G_DECLARE_FINAL_TYPE(LrWindowListModel, lr_window_list_model, LR, WINDOW_LIST_MODEL, GObject)
G_DEFINE_TYPE_WITH_CODE(LrWindowListModel, lr_window_list_model, G_TYPE_OBJECT,
                        G_IMPLEMENT_INTERFACE(G_TYPE_LIST_MODEL, lr_window_list_model_iface_init)
                        G_IMPLEMENT_INTERFACE(GTK_TYPE_SECTION_MODEL, lr_window_list_model_section_iface_init))

static void lr_window_list_model_init(LrWindowListModel *self) {
    self->owner = nullptr;
    self->total = 0;
}

static void lr_window_list_model_class_init(LrWindowListModelClass *) {}

namespace lr {

namespace {

struct RowWidgets {
    GtkWidget *root = nullptr;
    GtkWidget *group_lbl = nullptr;
    GtkWidget *content_box = nullptr;
    GtkWidget *thumb_pic = nullptr;
    GtkWidget *title_lbl = nullptr;
    GtkWidget *sub_lbl = nullptr;
    GtkWidget *prog_area = nullptr;
    GtkWidget *badges_box = nullptr;
    GtkWidget *hint_lbl = nullptr;
    double progress = 0.0;
    size_t bind_gen = 0;
};

struct HeaderWidgets {
    GtkWidget *root = nullptr;
    GtkWidget *title_lbl = nullptr;
    GtkWidget *count_lbl = nullptr;
};

void free_row_widgets(gpointer data) {
    delete static_cast<RowWidgets *>(data);
}

void free_header_widgets(gpointer data) {
    delete static_cast<HeaderWidgets *>(data);
}

void draw_card_progress(GtkDrawingArea *, cairo_t *cr, int width, int height, gpointer user_data) {
    auto *rw = static_cast<RowWidgets *>(user_data);
    draw_progress_fraction(cr, width, height, rw->progress,
                           RgbaColor{0.2275f, 0.2275f, 0.2275f, 1.0f}, // base02 #3a3a3a
                           RgbaColor{0.3725f, 0.6863f, 1.0f, 1.0f});   // base0B #5fafff
}

std::shared_ptr<UiListItemData> parse_item_from_janet(Janet v, int index) {
    auto item = std::make_shared<UiListItemData>();
    item->index = index;
    if (janet_checktype(v, JANET_STRING) || janet_checktype(v, JANET_SYMBOL) || janet_checktype(v, JANET_KEYWORD)) {
        item->title = jhelp::to_std_string(v);
        item->id = item->title;
        item->raw.reset(v);
        return item;
    }
    if (!janet_checktype(v, JANET_TABLE) && !janet_checktype(v, JANET_STRUCT)) {
        item->raw.reset(v);
        return item;
    }

    Janet raw_v = jhelp::opt_field(v, "raw");
    item->raw.reset(janet_checktype(raw_v, JANET_NIL) ? v : raw_v);

    item->id = jhelp::opt_string_field(v, "id").value_or("");
    if (auto t = jhelp::opt_string_field(v, "title")) item->title = *t;
    else if (auto n = jhelp::opt_string_field(v, "name")) item->title = *n;
    else if (auto s = jhelp::opt_string_field(v, "snippet")) item->title = *s;
    else if (auto lbl = jhelp::opt_string_field(v, "label")) item->title = *lbl;
    if (item->id.empty()) item->id = !item->title.empty() ? item->title : std::to_string(index);

    if (auto s = jhelp::opt_string_field(v, "subtitle")) item->subtitle = *s;
    else if (auto s2 = jhelp::opt_string_field(v, "sub")) item->subtitle = *s2;
    else if (auto d = jhelp::opt_string_field(v, "desc")) item->subtitle = *d;

    if (auto h = jhelp::opt_string_field(v, "hint")) item->hint = *h;
    else if (auto m = jhelp::opt_string_field(v, "meta")) item->hint = *m;
    else if (auto k = jhelp::opt_string_field(v, "key")) item->hint = *k;

    if (auto gh = jhelp::opt_bool_field(v, "group-header")) item->group_header = *gh;
    if (auto gp = jhelp::opt_bool_field(v, "group")) item->group = *gp;
    if (auto sel = jhelp::opt_bool_field(v, "selected?")) item->selected = *sel;
    if (auto dis = jhelp::opt_bool_field(v, "disabled?")) item->disabled = *dis;
    if (auto ind = jhelp::opt_number_field(v, "indent")) {
        item->indent = static_cast<int>(std::llround(jhelp::bounded_number(*ind, 0.0, 256.0, 0.0)));
    }

    Janet badges_v = jhelp::opt_field(v, "badges");
    const Janet *b_items = nullptr;
    int32_t b_len = 0;
    if (janet_indexed_view(badges_v, &b_items, &b_len)) {
        int lim = std::min(b_len, 4);
        item->badges.reserve(static_cast<size_t>(lim));
        for (int i = 0; i < lim; ++i) {
            std::string b = jhelp::to_std_string(b_items[i]);
            if (!b.empty()) item->badges.push_back(std::move(b));
        }
    }

    if (auto p = jhelp::opt_number_field(v, "progress")) {
        item->progress = std::clamp(*p, 0.0, 1.0);
    }

    Janet img_v = jhelp::opt_field(v, "image");
    if (janet_checktype(img_v, JANET_NUMBER)) {
        double tid = janet_unwrap_number(img_v);
        if (tid > 0.0) item->image_tex_id = static_cast<TexId>(tid);
    } else if (janet_checktype(img_v, JANET_STRING)) {
        item->image_path = jhelp::to_std_string(img_v);
    }

    return item;
}

void clear_box_children(GtkWidget *box) {
    while (GtkWidget *ch = gtk_widget_get_first_child(box)) {
        gtk_box_remove(GTK_BOX(box), ch);
    }
}

} // namespace

VirtualView::VirtualView() {
    scroll_ = gtk_scrolled_window_new();
    g_object_ref_sink(scroll_);
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll_), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(scroll_), TRUE);

    model_ = G_LIST_MODEL(g_object_new(lr_window_list_model_get_type(), nullptr));
    reinterpret_cast<_LrWindowListModel *>(model_)->owner = this;

    selection_ = gtk_single_selection_new(G_LIST_MODEL(g_object_ref(model_)));
    gtk_single_selection_set_autoselect(selection_, FALSE);
    gtk_single_selection_set_can_unselect(selection_, TRUE);

    stats_.present = present_;
    stats_.columns = columns_;
    rebuild_item_view();

    sel_sig_ = g_signal_connect(selection_, "notify::selected", G_CALLBACK(on_selection_changed), this);
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_))) {
        vadj_sig_ = g_signal_connect(vadj, "value-changed", G_CALLBACK(on_vadj_changed), this);
    }
}

VirtualView::~VirtualView() {
    destroyed_ = true;
    *alive_ = false;
    ++thumb_cache_epoch_;
    clear_thumb_cache();
    if (fetch_idle_id_ != 0) {
        g_source_remove(fetch_idle_id_);
        fetch_idle_id_ = 0;
    }
    if (scroll_ && vadj_sig_ != 0) {
        if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_))) {
            g_signal_handler_disconnect(vadj, vadj_sig_);
        }
        vadj_sig_ = 0;
    }
    if (selection_ && sel_sig_ != 0) {
        g_signal_handler_disconnect(selection_, sel_sig_);
        sel_sig_ = 0;
    }
    if (item_view_ && act_sig_ != 0) {
        g_signal_handler_disconnect(item_view_, act_sig_);
        act_sig_ = 0;
    }
    if (factory_) {
        if (setup_sig_ != 0) g_signal_handler_disconnect(factory_, setup_sig_);
        if (bind_sig_ != 0) g_signal_handler_disconnect(factory_, bind_sig_);
        if (unbind_sig_ != 0) g_signal_handler_disconnect(factory_, unbind_sig_);
        setup_sig_ = bind_sig_ = unbind_sig_ = 0;
    }
    if (header_factory_) {
        if (hdr_setup_sig_ != 0) g_signal_handler_disconnect(header_factory_, hdr_setup_sig_);
        if (hdr_bind_sig_ != 0) g_signal_handler_disconnect(header_factory_, hdr_bind_sig_);
        hdr_setup_sig_ = hdr_bind_sig_ = 0;
    }
    if (model_) {
        reinterpret_cast<_LrWindowListModel *>(model_)->owner = nullptr;
        g_object_unref(model_);
        model_ = nullptr;
    }
    if (selection_) {
        g_object_unref(selection_);
        selection_ = nullptr;
    }
    if (factory_) {
        g_object_unref(factory_);
        factory_ = nullptr;
    }
    if (header_factory_) {
        g_object_unref(header_factory_);
        header_factory_ = nullptr;
    }
    if (scroll_) {
        g_object_unref(scroll_);
        scroll_ = nullptr;
        item_view_ = nullptr;
    }
}

std::string VirtualView::effective_css_class() const {
    if (!custom_css_class_.empty()) return custom_css_class_;
    return (present_ == UiViewPresent::Grid) ? "lr-vgrid" : "lr-vlist";
}

void VirtualView::clear_inflight_thumbs() {
    for (auto &[key, slots] : thumb_inflight_) {
        (void)key;
        for (auto &slot : slots) {
            if (slot.pic_weak) {
                g_weak_ref_clear(slot.pic_weak);
                delete slot.pic_weak;
            }
        }
    }
    thumb_inflight_.clear();
}

void VirtualView::clear_thumb_cache() {
    ++thumb_cache_epoch_;
    clear_inflight_thumbs();
    for (auto &kv : thumb_cache_) {
        if (kv.second) g_object_unref(kv.second);
    }
    thumb_cache_.clear();
    thumb_cache_order_.clear();
}

GdkTexture *VirtualView::cached_thumb_texture(const std::string &path, int target_h) const {
    if (path.empty()) return nullptr;
    const int h_key = std::clamp(target_h, 24, 480);
    const std::string cache_key = path + "#" + std::to_string(h_key);
    if (auto it = thumb_cache_.find(cache_key); it != thumb_cache_.end()) {
        return it->second;
    }
    return nullptr;
}

void VirtualView::store_thumb_texture(const std::string &cache_key, GdkTexture *tex) {
    if (!tex) return;
    if (auto existing = thumb_cache_.find(cache_key); existing != thumb_cache_.end()) {
        if (existing->second) g_object_unref(existing->second);
        existing->second = tex;
        return;
    }
    if (thumb_cache_.size() >= static_cast<size_t>(kVirtualListMaxWindow) && !thumb_cache_order_.empty()) {
        std::string evict = thumb_cache_order_.front();
        thumb_cache_order_.erase(thumb_cache_order_.begin());
        if (auto eit = thumb_cache_.find(evict); eit != thumb_cache_.end()) {
            if (eit->second) g_object_unref(eit->second);
            thumb_cache_.erase(eit);
        }
    }
    thumb_cache_.emplace(cache_key, tex);
    thumb_cache_order_.push_back(cache_key);
}

void VirtualView::start_async_thumb(const std::string &path, int target_h, GtkWidget *pic_widget,
                                    size_t expected_gen) {
    if (destroyed_ || path.empty() || !pic_widget) return;
    const int h_key = std::clamp(target_h, 24, 480);
    const std::string cache_key = path + "#" + std::to_string(h_key);
    if (GdkTexture *cached = cached_thumb_texture(path, h_key)) {
        gtk_picture_set_paintable(GTK_PICTURE(pic_widget), GDK_PAINTABLE(cached));
        gtk_widget_set_visible(pic_widget, TRUE);
        return;
    }

    auto *pic_weak = new GWeakRef();
    g_weak_ref_init(pic_weak, pic_widget);
    auto inflight_it = thumb_inflight_.find(cache_key);
    const bool already_inflight = (inflight_it != thumb_inflight_.end());
    thumb_inflight_[cache_key].push_back(PendingThumbSlot{pic_weak, expected_gen});
    if (already_inflight) return;

    auto alive = alive_;
    const uint64_t expected_epoch = thumb_cache_epoch_;
    App::instance().worker_pool().post_background(
        [this, alive, expected_epoch, cache_key, path, h_key]() {
            int hw = 0;
            int hh = 0;
            GdkPixbuf *pb = nullptr;
            GError *err = nullptr;
            if (gdk_pixbuf_get_file_info(path.c_str(), &hw, &hh) &&
                hw > 0 && hh > 0 && limits::image_pixels_exceeded(hw, hh)) {
                limits::log_limit_exceeded_once("image-dimensions",
                                                "virtual view thumbnail exceeds 100 MP limit: " + path);
            } else {
                pb = gdk_pixbuf_new_from_file_at_scale(path.c_str(), -1, h_key, TRUE, &err);
            }
            if (err) g_error_free(err);

            if (pb && !gdk_pixbuf_get_has_alpha(pb) && gdk_pixbuf_get_n_channels(pb) != 3) {
                GdkPixbuf *rgba = gdk_pixbuf_add_alpha(pb, FALSE, 0, 0, 0);
                g_object_unref(pb);
                pb = rgba;
            }

            GBytes *bytes = nullptr;
            int w = 0, h = 0, stride = 0;
            bool has_alpha = false;
            if (pb) {
                w = gdk_pixbuf_get_width(pb);
                h = gdk_pixbuf_get_height(pb);
                stride = gdk_pixbuf_get_rowstride(pb);
                has_alpha = gdk_pixbuf_get_has_alpha(pb) != FALSE;
                size_t total = (w > 0 && h > 0 && stride > 0)
                                   ? (static_cast<size_t>(stride) * static_cast<size_t>(h))
                                   : 0;
                if (total > 0) {
                    auto *copy = static_cast<unsigned char *>(g_malloc(total));
                    if (copy) {
                        std::memcpy(copy, gdk_pixbuf_get_pixels(pb), total);
                        bytes = g_bytes_new_take(copy, total);
                    }
                }
                g_object_unref(pb);
            }

            WorkerPool::post_main([this, alive, expected_epoch, cache_key, bytes, w, h, stride, has_alpha]() {
                if (!*alive || destroyed_ || expected_epoch != thumb_cache_epoch_) {
                    if (bytes) g_bytes_unref(bytes);
                    return;
                }
                std::vector<PendingThumbSlot> slots;
                if (auto it = thumb_inflight_.find(cache_key); it != thumb_inflight_.end()) {
                    slots = std::move(it->second);
                    thumb_inflight_.erase(it);
                }

                GdkTexture *tex = nullptr;
                if (bytes && w > 0 && h > 0) {
                    GdkMemoryFormat fmt = has_alpha ? GDK_MEMORY_R8G8B8A8 : GDK_MEMORY_R8G8B8;
                    tex = gdk_memory_texture_new(w, h, fmt, bytes, static_cast<gsize>(stride));
                    if (tex) store_thumb_texture(cache_key, tex);
                }
                if (bytes) g_bytes_unref(bytes);

                for (auto &slot : slots) {
                    if (slot.pic_weak) {
                        GtkWidget *pic = GTK_WIDGET(g_weak_ref_get(slot.pic_weak));
                        if (pic && GTK_IS_PICTURE(pic) &&
                            GPOINTER_TO_SIZE(g_object_get_data(G_OBJECT(pic), "lr-bind-gen")) == slot.expected_gen) {
                            if (tex) {
                                gtk_picture_set_paintable(GTK_PICTURE(pic), GDK_PAINTABLE(tex));
                                gtk_widget_set_visible(pic, TRUE);
                            } else {
                                gtk_picture_set_paintable(GTK_PICTURE(pic), nullptr);
                                gtk_widget_set_visible(pic, FALSE);
                            }
                        }
                        if (pic) g_object_unref(pic);
                        g_weak_ref_clear(slot.pic_weak);
                        delete slot.pic_weak;
                    }
                }
            });
        });
}

void VirtualView::rebuild_item_view() {
    in_fetch_ = true;
    syncing_selection_ = true;

    if (item_view_ && act_sig_ != 0) {
        g_signal_handler_disconnect(item_view_, act_sig_);
        act_sig_ = 0;
    }
    if (factory_) {
        if (setup_sig_ != 0) g_signal_handler_disconnect(factory_, setup_sig_);
        if (bind_sig_ != 0) g_signal_handler_disconnect(factory_, bind_sig_);
        if (unbind_sig_ != 0) g_signal_handler_disconnect(factory_, unbind_sig_);
        setup_sig_ = bind_sig_ = unbind_sig_ = 0;
        g_object_unref(factory_);
        factory_ = nullptr;
    }
    if (header_factory_) {
        if (hdr_setup_sig_ != 0) g_signal_handler_disconnect(header_factory_, hdr_setup_sig_);
        if (hdr_bind_sig_ != 0) g_signal_handler_disconnect(header_factory_, hdr_bind_sig_);
        hdr_setup_sig_ = hdr_bind_sig_ = 0;
        g_object_unref(header_factory_);
        header_factory_ = nullptr;
    }

    factory_ = GTK_SIGNAL_LIST_ITEM_FACTORY(gtk_signal_list_item_factory_new());
    setup_sig_ = g_signal_connect(factory_, "setup", G_CALLBACK(on_factory_setup), this);
    bind_sig_ = g_signal_connect(factory_, "bind", G_CALLBACK(on_factory_bind), this);
    unbind_sig_ = g_signal_connect(factory_, "unbind", G_CALLBACK(on_factory_unbind), this);

    if (present_ == UiViewPresent::Grid) {
        item_view_ = gtk_grid_view_new(GTK_SELECTION_MODEL(g_object_ref(selection_)),
                                       GTK_LIST_ITEM_FACTORY(g_object_ref(factory_)));
        gtk_grid_view_set_min_columns(GTK_GRID_VIEW(item_view_), 1);
        gtk_grid_view_set_max_columns(GTK_GRID_VIEW(item_view_), static_cast<guint>(std::clamp(columns_, 1, 16)));
        gtk_grid_view_set_single_click_activate(GTK_GRID_VIEW(item_view_), single_click_activate_ ? TRUE : FALSE);
    } else {
        item_view_ = gtk_list_view_new(GTK_SELECTION_MODEL(g_object_ref(selection_)),
                                       GTK_LIST_ITEM_FACTORY(g_object_ref(factory_)));
        gtk_list_view_set_single_click_activate(GTK_LIST_VIEW(item_view_), single_click_activate_ ? TRUE : FALSE);
    }

    gtk_widget_set_focusable(item_view_, focusable_ ? TRUE : FALSE);
    const std::string cls = effective_css_class();
    if (!cls.empty()) gtk_widget_add_css_class(item_view_, cls.c_str());

    act_sig_ = g_signal_connect(item_view_, "activate", G_CALLBACK(on_item_activate), this);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll_), item_view_);

    if (selected_idx_ >= 0 && selected_idx_ < total_count_) {
        gtk_single_selection_set_selected(selection_, static_cast<guint>(selected_idx_));
    }

    syncing_selection_ = false;
    in_fetch_ = false;

    if (node_id_ != 0) {
        if (UiNode *n = UiNodeRegistry::instance().get(node_id_)) {
            n->props["name"] = UiKeyword{(present_ == UiViewPresent::Grid) ? "view:grid" : "view:list"};
        }
    }
    sync_header_factory();
    if (item_view_) gtk_widget_queue_resize(item_view_);
    if (scroll_) gtk_widget_queue_resize(scroll_);
}

void VirtualView::sync_header_factory() {
    // GTK4 GtkListView supports header factories; GtkGridView (<=4.24) does not,
    // so sectioned grids rely on GtkSectionModel spans + Janet section badges.
    if (!item_view_ || !GTK_IS_LIST_VIEW(item_view_)) return;
    if (sections_.empty()) {
        gtk_list_view_set_header_factory(GTK_LIST_VIEW(item_view_), nullptr);
        if (header_factory_) {
            if (hdr_setup_sig_ != 0) g_signal_handler_disconnect(header_factory_, hdr_setup_sig_);
            if (hdr_bind_sig_ != 0) g_signal_handler_disconnect(header_factory_, hdr_bind_sig_);
            hdr_setup_sig_ = hdr_bind_sig_ = 0;
            g_object_unref(header_factory_);
            header_factory_ = nullptr;
        }
        return;
    }
    if (!header_factory_) {
        header_factory_ = GTK_SIGNAL_LIST_ITEM_FACTORY(gtk_signal_list_item_factory_new());
        hdr_setup_sig_ = g_signal_connect(header_factory_, "setup", G_CALLBACK(on_header_setup), this);
        hdr_bind_sig_ = g_signal_connect(header_factory_, "bind", G_CALLBACK(on_header_bind), this);
    }
    gtk_list_view_set_header_factory(GTK_LIST_VIEW(item_view_), GTK_LIST_ITEM_FACTORY(header_factory_));
}

void VirtualView::set_sections(std::vector<UiSectionSpan> sections) {
    std::vector<UiSectionSpan> clean;
    clean.reserve(sections.size());
    for (auto &sp : sections) {
        if (sp.end > sp.start && sp.end > 0) {
            sp.start = std::max(0, sp.start);
            clean.push_back(std::move(sp));
        }
    }
    std::sort(clean.begin(), clean.end(),
              [](const UiSectionSpan &a, const UiSectionSpan &b) {
                  return a.start != b.start ? a.start < b.start : a.end < b.end;
              });
    std::vector<UiSectionSpan> non_overlapping;
    non_overlapping.reserve(clean.size());
    int prev_end = 0;
    for (auto &sp : clean) {
        int s = std::max(sp.start, prev_end);
        if (sp.end > s) {
            sp.start = s;
            prev_end = sp.end;
            non_overlapping.push_back(std::move(sp));
        }
    }
    sections_ = std::move(non_overlapping);
    sync_header_factory();
    if (model_) {
        auto *m = reinterpret_cast<_LrWindowListModel *>(model_);
        if (m->total > 0) {
            in_fetch_ = true;
            syncing_selection_ = true;
            gtk_section_model_sections_changed(GTK_SECTION_MODEL(model_), 0, m->total);
            if (selected_idx_ >= 0 && selected_idx_ < total_count_) {
                gtk_single_selection_set_selected(selection_, static_cast<guint>(selected_idx_));
            }
            syncing_selection_ = false;
            in_fetch_ = false;
        }
    }
}

void VirtualView::set_node_id(FrameId fid, NodeId nid) {
    frame_id_ = fid;
    node_id_ = nid;
}

void VirtualView::set_present(UiViewPresent present) {
    if (present_ == present) return;
    present_ = present;
    stats_.present = present_;
    rebuild_item_view();
}

void VirtualView::set_columns(int cols) {
    int clamped = std::clamp(cols, 1, 16);
    if (columns_ == clamped) return;
    columns_ = clamped;
    stats_.columns = columns_;
    if (item_view_ && GTK_IS_GRID_VIEW(item_view_)) {
        gtk_grid_view_set_max_columns(GTK_GRID_VIEW(item_view_), static_cast<guint>(columns_));
    }
}

void VirtualView::set_thumb_height(int px) {
    int clamped = std::clamp(px, 24, 480);
    if (thumb_height_ == clamped) return;
    thumb_height_ = clamped;
    if (present_ == UiViewPresent::Grid) {
        rebuild_item_view();
    }
}

void VirtualView::set_source(uint64_t source_id) {
    source_id_ = source_id;
    refresh();
}

void VirtualView::set_meta_display(UiListMetaDisplay mode) {
    if (meta_display_ == mode) return;
    meta_display_ = mode;
    if (model_ && total_count_ > 0) {
        int s = std::clamp(win_start_, 0, total_count_);
        int e = std::clamp(win_end_, s, total_count_);
        if (e > s) {
            in_fetch_ = true;
            syncing_selection_ = true;
            g_list_model_items_changed(model_, static_cast<guint>(s),
                                       static_cast<guint>(e - s), static_cast<guint>(e - s));
            if (selected_idx_ >= 0 && selected_idx_ < total_count_) {
                gtk_single_selection_set_selected(selection_, static_cast<guint>(selected_idx_));
            }
            syncing_selection_ = false;
            in_fetch_ = false;
        }
    }
}

void VirtualView::set_max_content_height(int px) {
    if (scroll_) gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(scroll_), px);
}

void VirtualView::set_propagate_natural_height(bool prop) {
    if (scroll_) gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(scroll_), prop ? TRUE : FALSE);
}

void VirtualView::set_single_click_activate(bool single_click) {
    single_click_activate_ = single_click;
    if (!item_view_) return;
    if (GTK_IS_GRID_VIEW(item_view_)) {
        gtk_grid_view_set_single_click_activate(GTK_GRID_VIEW(item_view_), single_click ? TRUE : FALSE);
    } else if (GTK_IS_LIST_VIEW(item_view_)) {
        gtk_list_view_set_single_click_activate(GTK_LIST_VIEW(item_view_), single_click ? TRUE : FALSE);
    }
}

void VirtualView::set_focusable(bool focusable) {
    focusable_ = focusable;
    if (scroll_) gtk_widget_set_focusable(scroll_, focusable ? TRUE : FALSE);
    if (item_view_) gtk_widget_set_focusable(item_view_, focusable ? TRUE : FALSE);
}

void VirtualView::set_list_css_class(const std::string &cls) {
    if (cls == custom_css_class_) return;
    std::string prev = effective_css_class();
    custom_css_class_ = cls;
    std::string next = effective_css_class();
    if (item_view_ && prev != next) {
        if (!prev.empty()) gtk_widget_remove_css_class(item_view_, prev.c_str());
        if (!next.empty()) gtk_widget_add_css_class(item_view_, next.c_str());
    }
}

void VirtualView::set_callbacks(
    std::function<void(int, const std::shared_ptr<UiListItemData> &)> on_select,
    std::function<void(int, const std::shared_ptr<UiListItemData> &)> on_activate) {
    on_select_cb_ = std::move(on_select);
    on_activate_cb_ = std::move(on_activate);
}

std::shared_ptr<UiListItemData> VirtualView::cached_item(int pos) const {
    if (pos >= win_start_ && pos < win_end_) {
        size_t offset = static_cast<size_t>(pos - win_start_);
        if (offset < win_items_.size()) return win_items_[offset];
    }
    if (pos >= prev_win_start_ && pos < prev_win_end_) {
        size_t offset = static_cast<size_t>(pos - prev_win_start_);
        if (offset < prev_win_items_.size()) return prev_win_items_[offset];
    }
    return nullptr;
}

std::shared_ptr<UiListItemData> VirtualView::selected_item() {
    if (selected_idx_ < 0 || selected_idx_ >= total_count_) return nullptr;
    ensure_window_covers(selected_idx_);
    return cached_item(selected_idx_);
}

bool VirtualView::fetch_window(int start, int end, bool update_total) {
    if (destroyed_ || source_id_ == 0 || !JanetVm::instance().is_ready()) return false;
    auto *m = reinterpret_cast<_LrWindowListModel *>(model_);

    if (update_total) {
        Janet arg = jhelp::make_id(source_id_);
        Janet out = janet_wrap_nil();
        int new_total = 0;
        if (JanetVm::instance().call_global("ui/source/count", 1, &arg, &out) &&
            janet_checktype(out, JANET_NUMBER)) {
            new_total = std::max(0, static_cast<int>(std::floor(janet_unwrap_number(out))));
        }
        guint old_total = m->total;
        total_count_ = new_total;
        win_start_ = 0;
        win_end_ = 0;
        win_items_.clear();
        prev_win_start_ = 0;
        prev_win_end_ = 0;
        prev_win_items_.clear();
        stats_.total_count = total_count_;
        stats_.window_start = 0;
        stats_.window_end = 0;
        m->total = static_cast<guint>(total_count_);
        if (old_total != m->total || old_total > 0) {
            in_fetch_ = true;
            syncing_selection_ = true;
            g_list_model_items_changed(model_, 0, old_total, m->total);
            syncing_selection_ = false;
            in_fetch_ = false;
        }
    }

    if (total_count_ == 0) {
        win_start_ = 0;
        win_end_ = 0;
        win_items_.clear();
        prev_win_start_ = 0;
        prev_win_end_ = 0;
        prev_win_items_.clear();
        stats_.window_start = 0;
        stats_.window_end = 0;
        stats_.last_request_size = 0;
        return true;
    }

    int s = std::clamp(start, 0, total_count_);
    int e = std::clamp(end, s, std::min(total_count_, s + kVirtualListMaxWindow));
    if (e <= s) return true;

    Janet out = janet_wrap_nil();
    bool ok = false;
    if (node_id_ != 0) {
        Janet argv[4] = {
            jhelp::make_id(node_id_),
            jhelp::make_id(source_id_),
            janet_wrap_integer(s),
            janet_wrap_integer(e),
        };
        ok = JanetVm::instance().call_global("ui/view/window-items", 4, argv, &out);
    } else {
        Janet argv[3] = {
            jhelp::make_id(source_id_),
            janet_wrap_integer(s),
            janet_wrap_integer(e),
        };
        ok = JanetVm::instance().call_global("ui/source/window", 3, argv, &out);
    }
    if (!ok) return false;

    std::vector<std::shared_ptr<UiListItemData>> fetched;
    const Janet *arr = nullptr;
    int32_t len = 0;
    if (janet_indexed_view(out, &arr, &len)) {
        int capped = std::min(len, e - s);
        fetched.reserve(static_cast<size_t>(capped));
        for (int32_t i = 0; i < capped; ++i) {
            fetched.push_back(parse_item_from_janet(arr[i], s + i));
        }
    }

    const int new_end = s + static_cast<int>(fetched.size());
    if (!update_total && win_end_ > win_start_ && (win_end_ <= s || win_start_ >= new_end)) {
        prev_win_start_ = win_start_;
        prev_win_end_ = win_end_;
        prev_win_items_ = std::move(win_items_);
    }
    win_start_ = s;
    win_end_ = new_end;
    win_items_ = std::move(fetched);

    ++stats_.window_requests;
    stats_.total_count = total_count_;
    stats_.window_start = win_start_;
    stats_.window_end = win_end_;
    stats_.last_request_size = win_end_ - win_start_;

    in_fetch_ = true;
    syncing_selection_ = true;
    if (win_end_ > win_start_) {
        g_list_model_items_changed(model_, static_cast<guint>(win_start_),
                                   static_cast<guint>(win_end_ - win_start_),
                                   static_cast<guint>(win_end_ - win_start_));
    }
    if (selected_idx_ >= 0 && selected_idx_ < total_count_) {
        gtk_single_selection_set_selected(selection_, static_cast<guint>(selected_idx_));
    }
    syncing_selection_ = false;
    in_fetch_ = false;
    return true;
}

void VirtualView::refresh() {
    if (destroyed_) return;
    clear_thumb_cache();
    if (fetch_idle_id_ != 0) {
        g_source_remove(fetch_idle_id_);
        fetch_idle_id_ = 0;
    }
    miss_min_ = -1;
    miss_max_ = -1;
    last_vadj_value_ = 0.0;

    selected_idx_ = -1;
    if (source_id_ == 0) {
        auto *m = reinterpret_cast<_LrWindowListModel *>(model_);
        guint old = m->total;
        total_count_ = 0;
        win_start_ = win_end_ = 0;
        win_items_.clear();
        prev_win_start_ = prev_win_end_ = 0;
        prev_win_items_.clear();
        m->total = 0;
        stats_.total_count = 0;
        stats_.window_start = 0;
        stats_.window_end = 0;
        stats_.last_request_size = 0;
        if (old > 0) {
            in_fetch_ = true;
            syncing_selection_ = true;
            g_list_model_items_changed(model_, 0, old, 0);
            syncing_selection_ = false;
            in_fetch_ = false;
        }
        return;
    }

    fetch_window(0, kVirtualListDefaultWindow, true);
    int first = first_selectable_idx();
    if (first >= 0) {
        select_index(first, false);
    } else if (selection_) {
        syncing_selection_ = true;
        gtk_single_selection_set_selected(selection_, GTK_INVALID_LIST_POSITION);
        syncing_selection_ = false;
    }
}

void VirtualView::ensure_window_covers(int idx) {
    if (idx < 0 || idx >= total_count_) return;
    if (cached_item(idx)) return;
    int s = std::max(0, idx - kVirtualListOverscan);
    int e = std::min(total_count_, s + kVirtualListDefaultWindow);
    if (e <= idx) e = std::min(total_count_, idx + kVirtualListOverscan + 1);
    fetch_window(s, e, false);
}

void VirtualView::note_cache_miss(int pos) {
    if (destroyed_ || in_fetch_ || pos < 0 || pos >= total_count_) return;
    if (miss_min_ < 0 || pos < miss_min_) miss_min_ = pos;
    if (miss_max_ < 0 || pos > miss_max_) miss_max_ = pos;
    schedule_window_fetch();
}

void VirtualView::schedule_window_fetch() {
    if (destroyed_ || fetch_idle_id_ != 0) return;
    fetch_idle_id_ = g_idle_add(on_fetch_idle, this);
}

void VirtualView::flush_scheduled_fetch() {
    fetch_idle_id_ = 0;
    if (destroyed_ || source_id_ == 0 || total_count_ == 0) {
        miss_min_ = miss_max_ = -1;
        return;
    }
    if (miss_min_ >= 0 && miss_max_ >= miss_min_) {
        int s = 0;
        int e = 0;
        if (miss_max_ - miss_min_ + 1 > kVirtualListMaxWindow) {
            int anchor = (selected_idx_ >= miss_min_ && selected_idx_ <= miss_max_) ? selected_idx_ : miss_max_;
            s = std::max(0, anchor - kVirtualListOverscan);
            e = std::min(total_count_, s + kVirtualListDefaultWindow);
            if (e - s < kVirtualListDefaultWindow && s > 0) {
                s = std::max(0, e - kVirtualListDefaultWindow);
            }
        } else {
            int desired_s = std::max(0, miss_min_ - kVirtualListOverscan);
            int desired_e = std::min(total_count_, miss_max_ + 1 + kVirtualListOverscan);
            if (win_end_ > win_start_) {
                int uni_s = std::min(win_start_, desired_s);
                int uni_e = std::max(win_end_, desired_e);
                if (uni_e - uni_s <= kVirtualListMaxWindow) {
                    desired_s = uni_s;
                    desired_e = uni_e;
                }
            }
            s = desired_s;
            e = std::min(total_count_, std::max(desired_e, s + kVirtualListDefaultWindow));
            if (e - s < kVirtualListDefaultWindow && s > 0) {
                s = std::max(0, e - kVirtualListDefaultWindow);
            }
            e = std::min(e, s + kVirtualListMaxWindow);
        }
        miss_min_ = miss_max_ = -1;
        if (s >= win_start_ && e <= win_end_) return;
        fetch_window(s, e, false);
        return;
    }

    if (scroll_) {
        GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_));
        if (vadj) {
            double upper = gtk_adjustment_get_upper(vadj);
            double page = gtk_adjustment_get_page_size(vadj);
            double val = gtk_adjustment_get_value(vadj);
            if (upper > 0.0 && total_count_ > 0) {
                int est_first = static_cast<int>(std::floor((val / upper) * total_count_));
                int est_count = std::max(16, static_cast<int>(std::ceil((page / upper) * total_count_)) + 8);
                int vis_end = std::min(total_count_, est_first + est_count);
                if (est_first < win_start_ || vis_end > win_end_) {
                    int s = std::max(0, est_first - kVirtualListOverscan);
                    int e = std::min(total_count_, std::max(vis_end + kVirtualListOverscan, s + kVirtualListDefaultWindow));
                    fetch_window(s, std::min(e, s + kVirtualListMaxWindow), false);
                }
            }
        }
    }
}

bool VirtualView::is_item_selectable(int idx) {
    if (idx < 0 || idx >= total_count_) return false;
    ensure_window_covers(idx);
    auto it = cached_item(idx);
    if (!it) return true;
    return !it->group_header && !it->disabled;
}

int VirtualView::first_selectable_idx() {
    int probe_lim = std::min(total_count_, kVirtualListMaxWindow);
    for (int i = 0; i < probe_lim; ++i) {
        if (is_item_selectable(i)) return i;
    }
    return total_count_ > 0 ? 0 : -1;
}

int VirtualView::last_selectable_idx() {
    for (int i = total_count_ - 1; i >= std::max(0, total_count_ - kVirtualListMaxWindow); --i) {
        if (is_item_selectable(i)) return i;
    }
    return total_count_ > 0 ? total_count_ - 1 : -1;
}

void VirtualView::selectable_counts(int *out_selected_ord, int *out_total_selectable) const {
    int skipped = 0;
    int skipped_before_sel = 0;
    for (int i = win_start_; i < win_end_; ++i) {
        auto it = cached_item(i);
        if (it && it->group_header) {
            ++skipped;
            if (i < selected_idx_) ++skipped_before_sel;
        }
    }
    int total_sel = std::max(0, total_count_ - skipped);
    int cur_sel = (selected_idx_ >= 0 && selected_idx_ < total_count_)
                      ? std::max(1, (selected_idx_ + 1) - skipped_before_sel)
                      : 0;
    if (out_total_selectable) *out_total_selectable = total_sel;
    if (out_selected_ord) *out_selected_ord = cur_sel;
}

bool VirtualView::select_index(int idx, bool emit_event) {
    if (destroyed_) return false;
    if (idx < 0) {
        selected_idx_ = -1;
        if (selection_) {
            syncing_selection_ = true;
            gtk_single_selection_set_selected(selection_, GTK_INVALID_LIST_POSITION);
            syncing_selection_ = false;
        }
        return true;
    }
    if (total_count_ == 0 || idx >= total_count_) return false;
    auto self_guard = UiViewRegistry::instance().hold(node_id_);
    ensure_window_covers(idx);
    auto item = cached_item(idx);
    if (item && (item->group_header || item->disabled)) return false;

    selected_idx_ = idx;
    if (selection_) {
        syncing_selection_ = true;
        gtk_single_selection_set_selected(selection_, static_cast<guint>(idx));
        syncing_selection_ = false;
    }
    scroll_to_index(idx);
    if (emit_event) {
        if (on_select_cb_) on_select_cb_(idx, item);
        if (!destroyed_) emit_select_event(idx, item);
    }
    return true;
}

void VirtualView::move_selection(int delta) {
    if (destroyed_ || total_count_ <= 0 || delta == 0) return;
    int first = first_selectable_idx();
    int last = last_selectable_idx();
    if (first < 0 || last < 0) return;

    int step = (delta > 0) ? 1 : -1;
    int pos = (selected_idx_ < 0 || selected_idx_ >= total_count_) ? first : selected_idx_;
    const bool wrap = wrap_selection_ && (std::abs(delta) == 1);

    int remaining = std::abs(delta);
    while (remaining > 0) {
        int probe = pos + step;
        while (probe >= 0 && probe < total_count_ && !is_item_selectable(probe)) {
            probe += step;
        }
        if (probe < 0 || probe >= total_count_) {
            if (wrap && remaining == std::abs(delta)) {
                pos = (step > 0) ? first : last;
            }
            break;
        }
        pos = probe;
        --remaining;
    }
    select_index(pos, true);
}

int VirtualView::move_in_sectioned_grid(int start_pos, int dx, int dy) {
    const int cols = std::max(1, columns_);
    int pos = std::clamp(start_pos + dx, 0, total_count_ - 1);

    int sidx = -1;
    for (size_t i = 0; i < sections_.size(); ++i) {
        if (pos >= sections_[i].start && pos < std::min(total_count_, sections_[i].end)) {
            sidx = static_cast<int>(i);
            break;
        }
    }
    if (sidx < 0) {
        pos = std::clamp(pos + dy * cols, 0, total_count_ - 1);
    } else {
        const int sy = dy > 0 ? 1 : -1;
        const int steps = std::abs(dy);
        for (int r = 0; r < steps; ++r) {
            const auto &sec = sections_[static_cast<size_t>(sidx)];
            int count = std::max(1, std::min(total_count_, sec.end) - sec.start);
            int local = std::clamp(pos - sec.start, 0, count - 1);
            int col = local % cols;
            int row = local / cols;
            int last_row = (count - 1) / cols;
            if (sy > 0) {
                if (row < last_row) {
                    pos = sec.start + std::min(count - 1, local + cols);
                } else if (sidx + 1 < static_cast<int>(sections_.size())) {
                    ++sidx;
                    const auto &nxt = sections_[static_cast<size_t>(sidx)];
                    int ncnt = std::max(1, std::min(total_count_, nxt.end) - nxt.start);
                    pos = std::min(total_count_ - 1, nxt.start + std::min(ncnt - 1, col));
                } else {
                    pos = last_selectable_idx();
                    break;
                }
            } else {
                if (row > 0) {
                    pos = sec.start + local - cols;
                } else if (sidx > 0) {
                    --sidx;
                    const auto &prv = sections_[static_cast<size_t>(sidx)];
                    int pcnt = std::max(1, std::min(total_count_, prv.end) - prv.start);
                    int last_row_start = ((pcnt - 1) / cols) * cols;
                    pos = std::min(total_count_ - 1, prv.start + std::min(pcnt - 1, last_row_start + col));
                } else {
                    pos = first_selectable_idx();
                    break;
                }
            }
        }
    }

    const int dir = dy >= 0 ? 1 : -1;
    while (pos >= 0 && pos < total_count_ && !is_item_selectable(pos)) {
        pos += dir;
    }
    if (pos < 0) return first_selectable_idx();
    if (pos >= total_count_) return last_selectable_idx();
    return pos;
}

void VirtualView::move_selection_2d(int dx, int dy) {
    if (destroyed_ || total_count_ <= 0) return;
    if (present_ == UiViewPresent::Grid && !sections_.empty() && dy != 0) {
        int start = (selected_idx_ < 0 || selected_idx_ >= total_count_)
                        ? first_selectable_idx()
                        : selected_idx_;
        if (start < 0) return;
        int next = move_in_sectioned_grid(start, dx, dy);
        if (next >= 0) select_index(next, true);
        return;
    }
    int delta = (present_ == UiViewPresent::Grid)
                    ? (dx + dy * std::max(1, columns_))
                    : (dy != 0 ? dy : dx);
    if (delta != 0) move_selection(delta);
}

void VirtualView::activate_index(int idx) {
    if (destroyed_ || idx < 0 || idx >= total_count_) return;
    auto self_guard = UiViewRegistry::instance().hold(node_id_);
    ensure_window_covers(idx);
    auto item = cached_item(idx);
    if (item && (item->group_header || item->disabled)) return;
    selected_idx_ = idx;
    if (on_activate_cb_) on_activate_cb_(idx, item);
    if (!destroyed_) emit_activate_event(idx, item);
}

void VirtualView::activate_selected() {
    if (selected_idx_ >= 0 && selected_idx_ < total_count_) {
        activate_index(selected_idx_);
    }
}

void VirtualView::scroll_by(double dy) {
    if (!scroll_ || !gtk_widget_get_visible(scroll_)) return;
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_))) {
        scroll_adjustment_by(vadj, dy);
    }
}

double VirtualView::scroll_value() const {
    if (!scroll_) return 0.0;
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_))) {
        return gtk_adjustment_get_value(vadj);
    }
    return 0.0;
}

void VirtualView::scroll_to_index(int idx) {
    if (!item_view_ || idx < 0 || idx >= total_count_) return;
    if (gtk_widget_get_mapped(item_view_)) {
        if (GTK_IS_GRID_VIEW(item_view_)) {
            gtk_grid_view_scroll_to(GTK_GRID_VIEW(item_view_), static_cast<guint>(idx),
                                    GTK_LIST_SCROLL_NONE, nullptr);
        } else if (GTK_IS_LIST_VIEW(item_view_)) {
            gtk_list_view_scroll_to(GTK_LIST_VIEW(item_view_), static_cast<guint>(idx),
                                    GTK_LIST_SCROLL_NONE, nullptr);
        }
    }
}

void VirtualView::scroll_page(double pages) {
    if (destroyed_ || !scroll_ || total_count_ <= 0 || std::abs(pages) < 1e-9) return;
    const int cols = (present_ == UiViewPresent::Grid) ? std::max(1, columns_) : 1;
    double est_rows = 4.0;
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_))) {
        double page = gtk_adjustment_get_page_size(vadj);
        double upper = gtk_adjustment_get_upper(vadj);
        scroll_adjustment_by(vadj, std::max(80.0, page) * pages);
        if (upper > page && page > 1.0) {
            double total_rows = std::max(1.0, std::ceil(static_cast<double>(total_count_) / cols));
            est_rows = std::max(1.0, (page / upper) * total_rows);
        }
    }
    int approx_rows = std::max(1, static_cast<int>(std::llround(std::abs(pages) * est_rows)));
    int delta = (pages >= 0.0 ? 1 : -1) * approx_rows * cols;
    move_selection(delta);
}

void VirtualView::jump_section(int delta) {
    if (destroyed_ || total_count_ <= 0 || delta == 0) return;
    if (!sections_.empty()) {
        int cur_sec = 0;
        if (selected_idx_ >= 0) {
            for (size_t i = 0; i < sections_.size(); ++i) {
                if (selected_idx_ < sections_[i].end) {
                    cur_sec = static_cast<int>(i);
                    break;
                }
                cur_sec = static_cast<int>(i);
            }
        }
        int target_sec = std::clamp(cur_sec + delta, 0, static_cast<int>(sections_.size()) - 1);
        int target_idx = std::clamp(sections_[static_cast<size_t>(target_sec)].start, 0, total_count_ - 1);
        while (target_idx < total_count_ && !is_item_selectable(target_idx)) ++target_idx;
        if (target_idx < total_count_) select_index(target_idx, true);
        if (target_sec == 0 && scroll_) {
            scroll_adjustment_to_start(gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_)));
        }
        return;
    }

    // Fallback when sections use inline :group-header items.
    int cur = (selected_idx_ >= 0 && selected_idx_ < total_count_) ? selected_idx_ : first_selectable_idx();
    if (cur < 0) return;
    const int step = delta > 0 ? 1 : -1;
    int remaining = std::abs(delta);
    int probe = cur;
    int target = cur;
    while (remaining > 0) {
        probe += step;
        while (probe >= 0 && probe < total_count_) {
            ensure_window_covers(probe);
            auto it = cached_item(probe);
            if (it && it->group_header) break;
            probe += step;
        }
        if (probe < 0 || probe >= total_count_) {
            target = (step > 0) ? last_selectable_idx() : first_selectable_idx();
            break;
        }
        int land = probe + 1;
        while (land < total_count_ && !is_item_selectable(land)) ++land;
        if (land < total_count_) target = land;
        --remaining;
    }
    if (target >= 0 && target < total_count_) select_index(target, true);
}

void VirtualView::emit_select_event(int idx, const std::shared_ptr<UiListItemData> &item) {
    if (node_id_ == 0) return;
    auto &reg = UiNodeRegistry::instance();
    if (!reg.has_ancestor_event(node_id_, UI_EV_SELECT)) return;
    UiEvent ev;
    ev.bit = UI_EV_SELECT;
    ev.target = node_id_;
    ev.frame_id = frame_id_;
    ev.index = idx;
    if (item && !janet_checktype(item->raw.get(), JANET_NIL)) {
        ev.item_payload = std::make_shared<JanetRoot>(item->raw.get());
    }
    reg.emit_event(ev);
}

void VirtualView::emit_activate_event(int idx, const std::shared_ptr<UiListItemData> &item) {
    if (node_id_ == 0) return;
    auto &reg = UiNodeRegistry::instance();
    if (!reg.has_ancestor_event(node_id_, UI_EV_ACTIVATE)) return;
    UiEvent ev;
    ev.bit = UI_EV_ACTIVATE;
    ev.target = node_id_;
    ev.frame_id = frame_id_;
    ev.index = idx;
    if (item && !janet_checktype(item->raw.get(), JANET_NIL)) {
        ev.item_payload = std::make_shared<JanetRoot>(item->raw.get());
    }
    reg.emit_event(ev);
}

void VirtualView::on_factory_setup(GtkSignalListItemFactory *, GtkListItem *item, gpointer user_data) {
    auto *self = static_cast<VirtualView *>(user_data);
    auto *rw = new RowWidgets();
    rw->root = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_hexpand(rw->root, TRUE);

    rw->group_lbl = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(rw->group_lbl), 0.0f);
    gtk_widget_add_css_class(rw->group_lbl, "lr-overlay-group");
    gtk_widget_set_visible(rw->group_lbl, FALSE);
    gtk_box_append(GTK_BOX(rw->root), rw->group_lbl);

    rw->prog_area = gtk_drawing_area_new();
    gtk_widget_set_size_request(rw->prog_area, -1, 3);
    gtk_widget_set_hexpand(rw->prog_area, TRUE);
    gtk_widget_set_visible(rw->prog_area, FALSE);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(rw->prog_area), draw_card_progress, rw, nullptr);

    if (self && self->present_ == UiViewPresent::Grid) {
        rw->content_box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
        gtk_widget_add_css_class(rw->content_box, "lr-vgrid-card");
        gtk_widget_set_hexpand(rw->content_box, TRUE);

        rw->thumb_pic = gtk_picture_new();
        gtk_picture_set_can_shrink(GTK_PICTURE(rw->thumb_pic), TRUE);
        gtk_picture_set_content_fit(GTK_PICTURE(rw->thumb_pic), GTK_CONTENT_FIT_CONTAIN);
        gtk_widget_set_size_request(rw->thumb_pic, -1, self->thumb_height_);
        gtk_widget_set_hexpand(rw->thumb_pic, TRUE);
        gtk_widget_set_visible(rw->thumb_pic, FALSE);
        gtk_box_append(GTK_BOX(rw->content_box), rw->thumb_pic);

        rw->title_lbl = gtk_label_new("");
        gtk_label_set_xalign(GTK_LABEL(rw->title_lbl), 0.0f);
        gtk_label_set_ellipsize(GTK_LABEL(rw->title_lbl), PANGO_ELLIPSIZE_END);
        gtk_label_set_wrap(GTK_LABEL(rw->title_lbl), TRUE);
        gtk_label_set_wrap_mode(GTK_LABEL(rw->title_lbl), PANGO_WRAP_WORD_CHAR);
        gtk_label_set_lines(GTK_LABEL(rw->title_lbl), 2);
        gtk_widget_add_css_class(rw->title_lbl, "lr-vgrid-title");
        gtk_box_append(GTK_BOX(rw->content_box), rw->title_lbl);

        rw->sub_lbl = gtk_label_new("");
        gtk_label_set_xalign(GTK_LABEL(rw->sub_lbl), 0.0f);
        gtk_label_set_ellipsize(GTK_LABEL(rw->sub_lbl), PANGO_ELLIPSIZE_END);
        gtk_widget_add_css_class(rw->sub_lbl, "lr-vgrid-sub");
        gtk_widget_set_visible(rw->sub_lbl, FALSE);
        gtk_box_append(GTK_BOX(rw->content_box), rw->sub_lbl);
        gtk_box_append(GTK_BOX(rw->content_box), rw->prog_area);

        GtkWidget *footer = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
        gtk_widget_set_hexpand(footer, TRUE);
        rw->badges_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
        gtk_widget_set_hexpand(rw->badges_box, TRUE);
        gtk_widget_set_valign(rw->badges_box, GTK_ALIGN_CENTER);
        gtk_widget_set_visible(rw->badges_box, FALSE);
        gtk_box_append(GTK_BOX(footer), rw->badges_box);

        rw->hint_lbl = gtk_label_new("");
        gtk_widget_set_valign(rw->hint_lbl, GTK_ALIGN_CENTER);
        gtk_label_set_ellipsize(GTK_LABEL(rw->hint_lbl), PANGO_ELLIPSIZE_END);
        gtk_widget_add_css_class(rw->hint_lbl, "lr-overlay-item-hint");
        gtk_widget_set_visible(rw->hint_lbl, FALSE);
        gtk_box_append(GTK_BOX(footer), rw->hint_lbl);

        gtk_box_append(GTK_BOX(rw->content_box), footer);
        gtk_box_append(GTK_BOX(rw->root), rw->content_box);
        g_object_set_data_full(G_OBJECT(item), "lr-row-widgets", rw, free_row_widgets);
        gtk_list_item_set_child(item, rw->root);
        return;
    }

    rw->content_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_widget_set_hexpand(rw->content_box, TRUE);

    rw->thumb_pic = gtk_picture_new();
    gtk_picture_set_can_shrink(GTK_PICTURE(rw->thumb_pic), TRUE);
    gtk_picture_set_content_fit(GTK_PICTURE(rw->thumb_pic), GTK_CONTENT_FIT_COVER);
    gtk_widget_set_size_request(rw->thumb_pic, 28, 28);
    gtk_widget_set_valign(rw->thumb_pic, GTK_ALIGN_CENTER);
    gtk_widget_set_visible(rw->thumb_pic, FALSE);
    gtk_box_append(GTK_BOX(rw->content_box), rw->thumb_pic);

    GtkWidget *text_col = gtk_box_new(GTK_ORIENTATION_VERTICAL, 3);
    gtk_widget_set_hexpand(text_col, TRUE);
    gtk_widget_set_valign(text_col, GTK_ALIGN_CENTER);

    rw->title_lbl = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(rw->title_lbl), 0.0f);
    gtk_label_set_ellipsize(GTK_LABEL(rw->title_lbl), PANGO_ELLIPSIZE_END);
    gtk_widget_add_css_class(rw->title_lbl, "lr-overlay-item-title");
    gtk_box_append(GTK_BOX(text_col), rw->title_lbl);

    rw->sub_lbl = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(rw->sub_lbl), 0.0f);
    gtk_label_set_ellipsize(GTK_LABEL(rw->sub_lbl), PANGO_ELLIPSIZE_END);
    gtk_widget_add_css_class(rw->sub_lbl, "lr-overlay-item-sub");
    gtk_widget_set_visible(rw->sub_lbl, FALSE);
    gtk_box_append(GTK_BOX(text_col), rw->sub_lbl);
    gtk_box_append(GTK_BOX(text_col), rw->prog_area);

    gtk_box_append(GTK_BOX(rw->content_box), text_col);

    rw->badges_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_widget_set_valign(rw->badges_box, GTK_ALIGN_CENTER);
    gtk_widget_set_visible(rw->badges_box, FALSE);
    gtk_box_append(GTK_BOX(rw->content_box), rw->badges_box);

    rw->hint_lbl = gtk_label_new("");
    gtk_widget_set_valign(rw->hint_lbl, GTK_ALIGN_CENTER);
    gtk_label_set_ellipsize(GTK_LABEL(rw->hint_lbl), PANGO_ELLIPSIZE_END);
    gtk_widget_add_css_class(rw->hint_lbl, "lr-overlay-item-hint");
    gtk_widget_set_visible(rw->hint_lbl, FALSE);
    gtk_box_append(GTK_BOX(rw->content_box), rw->hint_lbl);

    gtk_box_append(GTK_BOX(rw->root), rw->content_box);
    g_object_set_data_full(G_OBJECT(item), "lr-row-widgets", rw, free_row_widgets);
    gtk_list_item_set_child(item, rw->root);
}

void VirtualView::on_factory_bind(GtkSignalListItemFactory *, GtkListItem *item, gpointer user_data) {
    auto *self = static_cast<VirtualView *>(user_data);
    auto *rw = static_cast<RowWidgets *>(g_object_get_data(G_OBJECT(item), "lr-row-widgets"));
    if (!self || !rw) return;

    ++rw->bind_gen;
    if (rw->thumb_pic) {
        g_object_set_data(G_OBJECT(rw->thumb_pic), "lr-bind-gen", GSIZE_TO_POINTER(rw->bind_gen));
    }

    auto *slot = static_cast<LrWindowListSlot *>(gtk_list_item_get_item(item));
    std::shared_ptr<UiListItemData> data = slot ? self->cached_item(static_cast<int>(slot->pos)) : nullptr;

    if (!data) {
        rw->progress = 0.0;
        gtk_widget_set_visible(rw->group_lbl, FALSE);
        gtk_widget_set_visible(rw->content_box, TRUE);
        gtk_widget_set_margin_start(rw->content_box, 0);
        gtk_picture_set_paintable(GTK_PICTURE(rw->thumb_pic), nullptr);
        gtk_widget_set_visible(rw->thumb_pic, FALSE);
        gtk_label_set_text(GTK_LABEL(rw->title_lbl), "");
        gtk_widget_set_visible(rw->sub_lbl, FALSE);
        gtk_widget_set_visible(rw->prog_area, FALSE);
        gtk_widget_set_visible(rw->badges_box, FALSE);
        clear_box_children(rw->badges_box);
        gtk_widget_set_visible(rw->hint_lbl, FALSE);
        gtk_list_item_set_selectable(item, TRUE);
        gtk_list_item_set_activatable(item, TRUE);
        return;
    }

    if (data->group_header) {
        rw->progress = 0.0;
        gtk_label_set_text(GTK_LABEL(rw->group_lbl), data->title.c_str());
        gtk_widget_set_visible(rw->group_lbl, TRUE);
        gtk_widget_set_visible(rw->content_box, FALSE);
        gtk_widget_set_visible(rw->prog_area, FALSE);
        gtk_widget_set_margin_start(rw->content_box, 0);
        gtk_list_item_set_selectable(item, FALSE);
        gtk_list_item_set_activatable(item, FALSE);
        return;
    }

    gtk_widget_set_visible(rw->group_lbl, FALSE);
    gtk_widget_set_visible(rw->content_box, TRUE);
    gtk_widget_set_margin_start(rw->content_box, data->indent);
    gtk_list_item_set_selectable(item, data->disabled ? FALSE : TRUE);
    gtk_list_item_set_activatable(item, data->disabled ? FALSE : TRUE);

    gtk_label_set_text(GTK_LABEL(rw->title_lbl), data->title.c_str());

    const bool show_sub = (self->meta_display_ == UiListMetaDisplay::Full && !data->subtitle.empty());
    gtk_label_set_text(GTK_LABEL(rw->sub_lbl), show_sub ? data->subtitle.c_str() : "");
    gtk_widget_set_visible(rw->sub_lbl, show_sub);

    rw->progress = data->progress;
    const bool show_prog = (data->progress > 0.0 && self->meta_display_ != UiListMetaDisplay::Hidden);
    gtk_widget_set_visible(rw->prog_area, show_prog);
    if (show_prog) gtk_widget_queue_draw(rw->prog_area);

    const bool show_hint = (self->meta_display_ != UiListMetaDisplay::Hidden && !data->hint.empty());
    gtk_label_set_text(GTK_LABEL(rw->hint_lbl), show_hint ? data->hint.c_str() : "");
    gtk_widget_set_visible(rw->hint_lbl, show_hint);

    clear_box_children(rw->badges_box);
    const bool show_badges = (self->meta_display_ != UiListMetaDisplay::Hidden && !data->badges.empty());
    if (show_badges) {
        for (const std::string &b : data->badges) {
            GtkWidget *bl = gtk_label_new(b.c_str());
            gtk_widget_add_css_class(bl, "lr-vlist-badge");
            gtk_box_append(GTK_BOX(rw->badges_box), bl);
        }
    }
    gtk_widget_set_visible(rw->badges_box, show_badges);

    if (data->image_tex_id != 0) {
        if (GdkTexture *tex = App::instance().get_texture(data->image_tex_id)) {
            gtk_picture_set_paintable(GTK_PICTURE(rw->thumb_pic), GDK_PAINTABLE(tex));
            gtk_widget_set_visible(rw->thumb_pic, TRUE);
        } else {
            gtk_picture_set_paintable(GTK_PICTURE(rw->thumb_pic), nullptr);
            gtk_widget_set_visible(rw->thumb_pic, FALSE);
        }
    } else if (!data->image_path.empty()) {
        int target_h = (self->present_ == UiViewPresent::Grid) ? self->thumb_height_ : 36;
        if (GdkTexture *tex = self->cached_thumb_texture(data->image_path, target_h)) {
            gtk_picture_set_paintable(GTK_PICTURE(rw->thumb_pic), GDK_PAINTABLE(tex));
            gtk_widget_set_visible(rw->thumb_pic, TRUE);
        } else {
            gtk_picture_set_paintable(GTK_PICTURE(rw->thumb_pic), nullptr);
            gtk_widget_set_visible(rw->thumb_pic, self->present_ == UiViewPresent::Grid ? TRUE : FALSE);
            self->start_async_thumb(data->image_path, target_h, rw->thumb_pic, rw->bind_gen);
        }
    } else {
        gtk_picture_set_paintable(GTK_PICTURE(rw->thumb_pic), nullptr);
        gtk_widget_set_visible(rw->thumb_pic, FALSE);
    }
}

void VirtualView::on_factory_unbind(GtkSignalListItemFactory *, GtkListItem *item, gpointer) {
    if (auto *rw = static_cast<RowWidgets *>(g_object_get_data(G_OBJECT(item), "lr-row-widgets"))) {
        ++rw->bind_gen;
        if (rw->thumb_pic) {
            g_object_set_data(G_OBJECT(rw->thumb_pic), "lr-bind-gen", GSIZE_TO_POINTER(rw->bind_gen));
            gtk_picture_set_paintable(GTK_PICTURE(rw->thumb_pic), nullptr);
        }
    }
}

void VirtualView::on_header_setup(GtkSignalListItemFactory *, GObject *header_obj, gpointer) {
    GtkListHeader *hdr = GTK_LIST_HEADER(header_obj);
    auto *hw = new HeaderWidgets();
    hw->root = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_widget_add_css_class(hw->root, "lr-series-header");

    hw->title_lbl = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(hw->title_lbl), 0.0f);
    gtk_label_set_ellipsize(GTK_LABEL(hw->title_lbl), PANGO_ELLIPSIZE_END);
    gtk_widget_set_hexpand(hw->title_lbl, TRUE);
    gtk_widget_add_css_class(hw->title_lbl, "lr-series-title");

    hw->count_lbl = gtk_label_new("");
    gtk_widget_add_css_class(hw->count_lbl, "lr-series-count");
    gtk_widget_set_visible(hw->count_lbl, FALSE);

    gtk_box_append(GTK_BOX(hw->root), hw->title_lbl);
    gtk_box_append(GTK_BOX(hw->root), hw->count_lbl);
    g_object_set_data_full(G_OBJECT(hdr), "lr-header-widgets", hw, free_header_widgets);
    gtk_list_header_set_child(hdr, hw->root);
}

void VirtualView::on_header_bind(GtkSignalListItemFactory *, GObject *header_obj, gpointer user_data) {
    auto *self = static_cast<VirtualView *>(user_data);
    GtkListHeader *hdr = GTK_LIST_HEADER(header_obj);
    auto *hw = static_cast<HeaderWidgets *>(g_object_get_data(G_OBJECT(hdr), "lr-header-widgets"));
    if (!self || !hw) return;

    const int start_pos = static_cast<int>(gtk_list_header_get_start(hdr));
    const UiSectionSpan *matched = nullptr;
    for (const auto &sp : self->sections_) {
        if (start_pos >= sp.start && start_pos < sp.end) {
            matched = &sp;
            break;
        }
    }
    if (matched) {
        gtk_label_set_text(GTK_LABEL(hw->title_lbl), matched->title.c_str());
        gtk_label_set_text(GTK_LABEL(hw->count_lbl), matched->subtitle.c_str());
        gtk_widget_set_visible(hw->count_lbl, !matched->subtitle.empty());
    } else {
        gtk_label_set_text(GTK_LABEL(hw->title_lbl), "");
        gtk_widget_set_visible(hw->count_lbl, FALSE);
    }
}

void VirtualView::on_selection_changed(GtkSingleSelection *sel, GParamSpec *, gpointer user_data) {
    auto *self = static_cast<VirtualView *>(user_data);
    if (!self || self->destroyed_ || self->syncing_selection_) return;
    guint pos = gtk_single_selection_get_selected(sel);
    if (pos == GTK_INVALID_LIST_POSITION || static_cast<int>(pos) >= self->total_count_) {
        self->selected_idx_ = -1;
        return;
    }
    int idx = static_cast<int>(pos);
    if (idx == self->selected_idx_) return;
    self->ensure_window_covers(idx);
    auto item = self->cached_item(idx);
    if (item && (item->group_header || item->disabled)) return;
    self->selected_idx_ = idx;
    if (self->on_select_cb_) self->on_select_cb_(idx, item);
    self->emit_select_event(idx, item);
}

void VirtualView::on_item_activate(GtkWidget *, guint position, gpointer user_data) {
    auto *self = static_cast<VirtualView *>(user_data);
    if (!self || self->destroyed_) return;
    self->activate_index(static_cast<int>(position));
}

void VirtualView::on_vadj_changed(GtkAdjustment *adj, gpointer user_data) {
    auto *self = static_cast<VirtualView *>(user_data);
    if (!self || self->destroyed_ || self->in_fetch_ || !adj) return;
    double val = gtk_adjustment_get_value(adj);
    if (std::abs(val - self->last_vadj_value_) > 1.0) {
        self->last_vadj_value_ = val;
        self->schedule_window_fetch();
    }
}

gboolean VirtualView::on_fetch_idle(gpointer user_data) {
    auto *self = static_cast<VirtualView *>(user_data);
    if (self) self->flush_scheduled_fetch();
    return G_SOURCE_REMOVE;
}

UiViewRegistry &UiViewRegistry::instance() {
    static UiViewRegistry reg;
    return reg;
}

NodeId UiViewRegistry::create_view(FrameId fid, UiViewPresent present, uint64_t source_id,
                                   const std::string &owner, int max_height, bool single_click,
                                   const std::string &css_class, int columns, int thumb_height) {
    auto view = std::make_shared<VirtualView>();
    if (columns > 0) view->set_columns(columns);
    if (thumb_height > 0) view->set_thumb_height(thumb_height);
    view->set_present(present);
    if (!css_class.empty()) view->set_list_css_class(css_class);
    if (max_height > 0) view->set_max_content_height(max_height);
    view->set_single_click_activate(single_click);

    const char *kind = (present == UiViewPresent::Grid) ? "view:grid" : "view:list";
    NodeId nid = UiNodeRegistry::instance().register_native(fid, view->widget(), kind, false);
    if (UiNode *n = UiNodeRegistry::instance().get(nid)) {
        if (!owner.empty()) n->owner = owner;
    }
    view->set_node_id(fid, nid);
    std::shared_ptr<VirtualView> kept = view;
    views_.emplace(nid, std::move(view));
    if (source_id != 0) kept->set_source(source_id);
    return nid;
}

NodeId UiViewRegistry::create_list_view(FrameId fid, uint64_t source_id, const std::string &owner,
                                        int max_height, bool single_click, const std::string &css_class) {
    return create_view(fid, UiViewPresent::List, source_id, owner, max_height, single_click, css_class);
}

VirtualView *UiViewRegistry::get(NodeId id) {
    auto it = views_.find(id);
    return it != views_.end() ? it->second.get() : nullptr;
}

std::shared_ptr<VirtualView> UiViewRegistry::hold(NodeId id) {
    if (id == 0) return nullptr;
    auto it = views_.find(id);
    return it != views_.end() ? it->second : nullptr;
}

bool UiViewRegistry::destroy_for_node(NodeId id) {
    auto it = views_.find(id);
    if (it == views_.end()) return false;
    auto doomed = std::move(it->second);
    views_.erase(it);
    return true;
}

} // namespace lr
