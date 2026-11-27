#include "doc/doc_view.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"
#include "ui/buffer.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <vector>

namespace lr {

struct DocViewImpl {
    LispReadDocView *widget = nullptr;
    BufId buf_id = 0;
    PaneId pane_id = 0;

    int current_page = 1; // 1-based
    int last_reported_page = 0;
    double zoom = 1.0;
    double scroll_x = 0.0;
    double scroll_y = 0.0;
    double target_x = 0.0;
    double target_y = 0.0;
    bool animating = false;
    guint tick_id = 0;

    uint64_t cached_layout_gen = 0;
    double cached_zoom = -1.0;
    DocScrollMode cached_mode = DocScrollMode::Continuous;
    std::vector<double> page_y_offsets;
    double total_height = 0.0;
    double max_page_width = 0.0;

    // Left-button text selection drag
    bool dragging = false;
    int drag_page = 1;
    int drag_anchor_idx = -1;
    int drag_cur_idx = -1;

    // Middle-button pan drag
    bool panning = false;
    double pan_start_sx = 0.0;
    double pan_start_sy = 0.0;

    // Pinch zoom
    double pinch_start_zoom = 1.0;

    // Wheel page-flip debounce in :paged mode
    std::chrono::steady_clock::time_point last_paged_flip{};

    // Hover state
    double hover_x = 0.0;
    double hover_y = 0.0;
    guint hover_timer_id = 0;
    std::string last_hover_word;
};

} // namespace lr

struct _LispReadDocView {
    GtkWidget parent_instance;
    lr::DocViewImpl *impl;
};

G_DEFINE_FINAL_TYPE(LispReadDocView, lr_doc_view, GTK_TYPE_WIDGET)

namespace lr {

namespace {

constexpr double kPageGap = 14.0;
constexpr double kPadY = 18.0;

std::shared_ptr<BufferModel> get_buf(DocViewImpl *impl) {
    return impl ? App::instance().get_buffer(impl->buf_id) : nullptr;
}

double surface_scale(GtkWidget *w) {
    if (!w) return 1.0;
    if (GtkNative *nat = gtk_widget_get_native(w)) {
        if (GdkSurface *surf = gtk_native_get_surface(nat)) {
            double s = gdk_surface_get_scale(surf);
            if (s > 0.5 && std::isfinite(s)) return s;
        }
    }
    return 1.0;
}

double snap_phys(double v, double scale) {
    return std::round(v * scale) / scale;
}

void rebuild_layout_if_needed(DocViewImpl *impl, const BufferModel *buf) {
    if (!buf || !buf->doc) return;
    uint64_t gen = buf->doc->layout_gen();
    if (impl->cached_layout_gen == gen &&
        std::abs(impl->cached_zoom - impl->zoom) < 1e-6 &&
        impl->cached_mode == buf->doc_scroll_mode) {
        return;
    }

    impl->cached_layout_gen = gen;
    impl->cached_zoom = impl->zoom;
    impl->cached_mode = buf->doc_scroll_mode;
    impl->page_y_offsets.clear();
    impl->max_page_width = 0.0;

    int n = buf->doc->page_count();
    if (n <= 0) {
        impl->total_height = 0.0;
        return;
    }

    impl->page_y_offsets.reserve(static_cast<size_t>(n));
    double y = kPadY;
    for (int p = 1; p <= n; ++p) {
        RectF r = buf->doc->page_rect(p);
        double pw = std::max(1.0, static_cast<double>(r.x1 - r.x0) * impl->zoom);
        double ph = std::max(1.0, static_cast<double>(r.y1 - r.y0) * impl->zoom);
        impl->max_page_width = std::max(impl->max_page_width, pw);
        impl->page_y_offsets.push_back(y);
        if (buf->doc_scroll_mode == DocScrollMode::Continuous) {
            y += ph + kPageGap;
        }
    }

    if (buf->doc_scroll_mode == DocScrollMode::Continuous) {
        impl->total_height = y - kPageGap + kPadY;
    } else {
        RectF r = buf->doc->page_rect(impl->current_page);
        double pw = std::max(1.0, static_cast<double>(r.x1 - r.x0) * impl->zoom);
        double ph = std::max(1.0, static_cast<double>(r.y1 - r.y0) * impl->zoom);
        impl->max_page_width = pw;
        impl->total_height = ph + 2.0 * kPadY;
    }
}

void clamp_scroll(DocViewImpl *impl, const BufferModel *buf) {
    if (!impl || !impl->widget || !buf || !buf->doc) return;
    int vw = gtk_widget_get_width(GTK_WIDGET(impl->widget));
    int vh = gtk_widget_get_height(GTK_WIDGET(impl->widget));

    double page_w = impl->max_page_width;
    double total_h = impl->total_height;
    if (buf->doc_scroll_mode == DocScrollMode::Paged) {
        RectF r = buf->doc->page_rect(impl->current_page);
        page_w = std::max(1.0, static_cast<double>(r.x1 - r.x0) * impl->zoom);
        total_h = std::max(1.0, static_cast<double>(r.y1 - r.y0) * impl->zoom) + 2.0 * kPadY;
    }

    double max_y = std::max(0.0, total_h - static_cast<double>(vh));
    double max_x = std::max(0.0, page_w + 32.0 - static_cast<double>(vw));

    impl->scroll_y = std::clamp(impl->scroll_y, 0.0, max_y);
    impl->target_y = std::clamp(impl->target_y, 0.0, max_y);
    impl->scroll_x = std::clamp(impl->scroll_x, 0.0, max_x);
    impl->target_x = std::clamp(impl->target_x, 0.0, max_x);
}

void update_current_page_from_scroll(DocViewImpl *impl, const BufferModel *buf) {
    if (!buf || !buf->doc) return;
    int n = buf->doc->page_count();
    if (n <= 0) return;

    if (buf->doc_scroll_mode == DocScrollMode::Continuous && !impl->page_y_offsets.empty()) {
        int vh = gtk_widget_get_height(GTK_WIDGET(impl->widget));
        double mid_y = impl->scroll_y + static_cast<double>(vh) * 0.35;
        auto it = std::upper_bound(impl->page_y_offsets.begin(), impl->page_y_offsets.end(), mid_y);
        int idx = static_cast<int>(std::distance(impl->page_y_offsets.begin(), it)) - 1;
        impl->current_page = std::clamp(idx + 1, 1, n);
    } else {
        impl->current_page = std::clamp(impl->current_page, 1, n);
    }
    const_cast<BufferModel *>(buf)->default_page = impl->current_page;

    if (impl->current_page != impl->last_reported_page) {
        int p = impl->current_page;
        BufId bid = impl->buf_id;
        impl->last_reported_page = p;
        WorkerPool::post_main([bid, p]() {
            auto &vm = JanetVm::instance();
            if (!vm.env()) return;
            Janet binding = janet_wrap_nil();
            if (janet_resolve(vm.env(), janet_csymbol("hook/run"), &binding) != JANET_BINDING_NONE &&
                janet_checktype(binding, JANET_FUNCTION)) {
                Janet argv[3] = {
                    janet_ckeywordv("on-page-turn"),
                    jhelp::make_id(bid),
                    janet_wrap_number(static_cast<double>(p)),
                };
                vm.pcall(janet_unwrap_function(binding), 3, argv);
            }
        });
    }
}

void page_screen_origin(DocViewImpl *impl, const BufferModel *buf, int page_1b, double &out_x, double &out_y) {
    int vw = gtk_widget_get_width(GTK_WIDGET(impl->widget));
    int vh = gtk_widget_get_height(GTK_WIDGET(impl->widget));
    RectF r = buf->doc->page_rect(page_1b);
    double pw = std::max(1.0, static_cast<double>(r.x1 - r.x0) * impl->zoom);
    double ph = std::max(1.0, static_cast<double>(r.y1 - r.y0) * impl->zoom);

    if (pw + 32.0 <= vw) {
        out_x = (vw - pw) * 0.5;
    } else {
        out_x = 16.0 - impl->scroll_x;
    }

    if (buf->doc_scroll_mode == DocScrollMode::Continuous) {
        double py = impl->page_y_offsets[static_cast<size_t>(page_1b - 1)];
        out_y = py - impl->scroll_y;
    } else {
        if (ph + 2.0 * kPadY <= vh) {
            out_y = (vh - ph) * 0.5;
        } else {
            out_y = kPadY - impl->scroll_y;
        }
    }
    double sc = surface_scale(GTK_WIDGET(impl->widget));
    out_x = snap_phys(out_x, sc);
    out_y = snap_phys(out_y, sc);
}

bool widget_to_doc_point(DocViewImpl *impl, const BufferModel *buf, double wx, double wy, int &out_page, float &out_px, float &out_py) {
    if (!buf || !buf->doc) return false;
    int n = buf->doc->page_count();
    if (n <= 0) return false;
    rebuild_layout_if_needed(impl, buf);

    int start_p = 1;
    int end_p = n;
    if (buf->doc_scroll_mode == DocScrollMode::Paged) {
        start_p = end_p = std::clamp(impl->current_page, 1, n);
    }

    for (int p = start_p; p <= end_p; ++p) {
        double ox = 0, oy = 0;
        page_screen_origin(impl, buf, p, ox, oy);
        RectF r = buf->doc->page_rect(p);
        double pw = (r.x1 - r.x0) * impl->zoom;
        double ph = (r.y1 - r.y0) * impl->zoom;
        if (wx >= ox && wx <= ox + pw && wy >= oy && wy <= oy + ph) {
            out_page = p;
            out_px = static_cast<float>((wx - ox) / impl->zoom + r.x0);
            out_py = static_cast<float>((wy - oy) / impl->zoom + r.y0);
            return true;
        }
    }
    return false;
}

void apply_selection_range(DocViewImpl *impl, BufferModel *buf, int page, int s, int e, bool fire_hook) {
    if (!buf || !buf->doc) return;
    if (s > e) std::swap(s, e);
    auto range = buf->doc->stext_range(page, s, e);

    std::vector<PageLayerOp> ops;
    ops.reserve(range.quads.size());
    for (const auto &q : range.quads) {
        PageLayerOp op;
        op.kind = PageLayerOp::Kind::Rect;
        op.page = page;
        op.x = q.x0;
        op.y = q.y0;
        op.w = std::max(1.0f, q.x1 - q.x0);
        op.h = std::max(1.0f, q.y1 - q.y0);
        op.color = {0.88f, 0.88f, 0.88f, 0.30f};
        ops.push_back(op);
    }
    buf->page_layers["selection"] = std::move(ops);
    App::instance().redraw_buffer_panes(buf->id);

    if (fire_hook && !range.text.empty()) {
        auto &vm = JanetVm::instance();
        Janet binding = janet_wrap_nil();
        if (vm.env() && janet_resolve(vm.env(), janet_csymbol("hook/run"), &binding) != JANET_BINDING_NONE &&
            janet_checktype(binding, JANET_FUNCTION)) {
            JanetTable *r = janet_table(2);
            janet_table_put(r, janet_ckeywordv("start"), janet_wrap_number(s));
            janet_table_put(r, janet_ckeywordv("end"), janet_wrap_number(e));
            Janet argv[5] = {
                janet_ckeywordv("on-selection"),
                jhelp::make_id(impl->buf_id),
                jhelp::make_str(range.text),
                janet_wrap_number(page),
                janet_wrap_table(r),
            };
            vm.pcall(janet_unwrap_function(binding), 5, argv);
        }
    }
}

gboolean smooth_tick_cb(GtkWidget *widget, GdkFrameClock * /*clock*/, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    if (!impl || !impl->animating) {
        if (impl) impl->tick_id = 0;
        return G_SOURCE_REMOVE;
    }
    auto buf = get_buf(impl);
    if (!buf || !buf->doc) {
        impl->animating = false;
        impl->tick_id = 0;
        return G_SOURCE_REMOVE;
    }

    double dx = impl->target_x - impl->scroll_x;
    double dy = impl->target_y - impl->scroll_y;
    if (std::abs(dx) < 0.5 && std::abs(dy) < 0.5) {
        impl->scroll_x = impl->target_x;
        impl->scroll_y = impl->target_y;
        impl->animating = false;
        impl->tick_id = 0;
        update_current_page_from_scroll(impl, buf.get());
        gtk_widget_queue_draw(widget);
        return G_SOURCE_REMOVE;
    }
    impl->scroll_x += dx * 0.30;
    impl->scroll_y += dy * 0.30;
    update_current_page_from_scroll(impl, buf.get());
    gtk_widget_queue_draw(widget);
    return G_SOURCE_CONTINUE;
}

void start_smooth_animation(DocViewImpl *impl) {
    if (!impl->animating) {
        impl->animating = true;
        if (impl->tick_id == 0) {
            impl->tick_id = gtk_widget_add_tick_callback(GTK_WIDGET(impl->widget), smooth_tick_cb, impl, nullptr);
        }
    }
}

void draw_page_layers(DocViewImpl *impl, const BufferModel *buf, GtkSnapshot *snapshot, int page_1b, double ox, double oy) {
    RectF pr = buf->doc->page_rect(page_1b);
    for (const auto &[layer_name, ops] : buf->page_layers) {
        (void)layer_name;
        for (const auto &op : ops) {
            if (op.page != page_1b) continue;
            float sx = static_cast<float>(ox + (op.x - pr.x0) * impl->zoom);
            float sy = static_cast<float>(oy + (op.y - pr.y0) * impl->zoom);
            float sw = static_cast<float>(op.w * impl->zoom);
            float sh = static_cast<float>(op.h * impl->zoom);

            GdkRGBA rgba{op.color.r, op.color.g, op.color.b, op.color.a};
            if (op.kind == PageLayerOp::Kind::Rect) {
                graphene_rect_t rect = GRAPHENE_RECT_INIT(sx, sy, sw, sh);
                gtk_snapshot_append_color(snapshot, &rgba, &rect);
            } else if (op.kind == PageLayerOp::Kind::Border) {
                GskRoundedRect rr;
                graphene_rect_t rect = GRAPHENE_RECT_INIT(sx, sy, sw, sh);
                gsk_rounded_rect_init_from_rect(&rr, &rect, 0.0f);
                float widths[4] = {op.line_width, op.line_width, op.line_width, op.line_width};
                GdkRGBA cols[4] = {rgba, rgba, rgba, rgba};
                gtk_snapshot_append_border(snapshot, &rr, widths, cols);
            } else if (op.kind == PageLayerOp::Kind::Text) {
                PangoLayout *layout = gtk_widget_create_pango_layout(GTK_WIDGET(impl->widget), op.text.c_str());
                PangoFontDescription *fd = pango_font_description_new();
                pango_font_description_set_family(fd, "Helix Mono, monospace");
                pango_font_description_set_absolute_size(fd, op.font_size * PANGO_SCALE);
                pango_font_description_set_weight(fd, PANGO_WEIGHT_BOLD);
                pango_layout_set_font_description(layout, fd);
                pango_font_description_free(fd);

                int lw = 0, lh = 0;
                pango_layout_get_pixel_size(layout, &lw, &lh);
                graphene_rect_t bg_rect = GRAPHENE_RECT_INIT(sx - 3.0f, sy - 2.0f, static_cast<float>(lw + 6), static_cast<float>(lh + 4));
                GdkRGBA bg{0.117f, 0.117f, 0.117f, 0.96f};
                gtk_snapshot_append_color(snapshot, &bg, &bg_rect);
                GskRoundedRect rr;
                gsk_rounded_rect_init_from_rect(&rr, &bg_rect, 0.0f);
                float widths[4] = {1.0f, 1.0f, 1.0f, 1.0f};
                GdkRGBA bcol{0.55f, 0.55f, 0.55f, 1.0f};
                GdkRGBA bcols[4] = {bcol, bcol, bcol, bcol};
                gtk_snapshot_append_border(snapshot, &rr, widths, bcols);

                gtk_snapshot_save(snapshot);
                graphene_point_t pt = GRAPHENE_POINT_INIT(sx, sy);
                gtk_snapshot_translate(snapshot, &pt);
                gtk_snapshot_append_layout(snapshot, layout, &rgba);
                gtk_snapshot_restore(snapshot);
                g_object_unref(layout);
            }
        }
    }
}

void draw_single_page(DocViewImpl *impl, BufferModel *buf, GtkSnapshot *snapshot, int page_1b, double ox, double oy) {
    RectF r = buf->doc->page_rect(page_1b);
    double s_scale = surface_scale(GTK_WIDGET(impl->widget));
    double phys_zoom = impl->zoom * s_scale;
    int scale_bucket = std::clamp(static_cast<int>(std::round(phys_zoom * 100.0)), 10, 1600);
    float zoom_f = static_cast<float>(scale_bucket) / 100.0f;

    int full_phys_w = std::max(1, static_cast<int>(std::ceil((r.x1 - r.x0) * zoom_f)));
    int full_phys_h = std::max(1, static_cast<int>(std::ceil((r.y1 - r.y0) * zoom_f)));

    double disp_w = snap_phys(static_cast<double>(full_phys_w) / s_scale, s_scale);
    double disp_h = snap_phys(static_cast<double>(full_phys_h) / s_scale, s_scale);

    graphene_rect_t page_bounds = GRAPHENE_RECT_INIT(
        static_cast<float>(ox), static_cast<float>(oy),
        static_cast<float>(disp_w), static_cast<float>(disp_h));
    GdkRGBA page_bg{0.95f, 0.95f, 0.95f, 1.0f};
    if (buf->doc_recolor != DocRecolorMode::None) {
        page_bg = {buf->recolor_bg.r, buf->recolor_bg.g, buf->recolor_bg.b, 1.0f};
    }
    gtk_snapshot_append_color(snapshot, &page_bg, &page_bounds);

    bool use_recolor = (buf->doc_recolor != DocRecolorMode::None);
    if (use_recolor) {
        float c = std::clamp(buf->recolor_contrast, 0.5f, 1.5f);
        float eff_fg_r = std::clamp(buf->recolor_bg.r - (buf->recolor_bg.r - buf->recolor_fg.r) * c, 0.0f, 1.0f);
        float eff_fg_g = std::clamp(buf->recolor_bg.g - (buf->recolor_bg.g - buf->recolor_fg.g) * c, 0.0f, 1.0f);
        float eff_fg_b = std::clamp(buf->recolor_bg.b - (buf->recolor_bg.b - buf->recolor_fg.b) * c, 0.0f, 1.0f);
        float dr = buf->recolor_bg.r - eff_fg_r;
        float dg = buf->recolor_bg.g - eff_fg_g;
        float db = buf->recolor_bg.b - eff_fg_b;
        float m_floats[16] = {
            dr, 0.0f, 0.0f, 0.0f,
            0.0f, dg, 0.0f, 0.0f,
            0.0f, 0.0f, db, 0.0f,
            0.0f, 0.0f, 0.0f, 1.0f,
        };
        graphene_matrix_t matrix;
        graphene_matrix_init_from_float(&matrix, m_floats);
        graphene_vec4_t offset;
        graphene_vec4_init(&offset, eff_fg_r, eff_fg_g, eff_fg_b, 0.0f);
        gtk_snapshot_push_color_matrix(snapshot, &matrix, &offset);
    }

    int vw = gtk_widget_get_width(GTK_WIDGET(impl->widget));
    int vh = gtk_widget_get_height(GTK_WIDGET(impl->widget));

    int tiles_x = (full_phys_w + IDocBackend::kTileSize - 1) / IDocBackend::kTileSize;
    int tiles_y = (full_phys_h + IDocBackend::kTileSize - 1) / IDocBackend::kTileSize;

    auto redraw_cb = [bid = impl->buf_id]() {
        App::instance().redraw_buffer_panes(bid);
    };

    for (int ty = 0; ty < tiles_y; ++ty) {
        for (int tx = 0; tx < tiles_x; ++tx) {
            int px0 = tx * IDocBackend::kTileSize;
            int py0 = ty * IDocBackend::kTileSize;
            int px1 = std::min(full_phys_w, px0 + IDocBackend::kTileSize);
            int py1 = std::min(full_phys_h, py0 + IDocBackend::kTileSize);

            double sx0 = snap_phys(ox + static_cast<double>(px0) / s_scale, s_scale);
            double sy0 = snap_phys(oy + static_cast<double>(py0) / s_scale, s_scale);
            double sw = static_cast<double>(px1 - px0) / s_scale;
            double sh = static_cast<double>(py1 - py0) / s_scale;

            if (sx0 + sw < 0 || sx0 > vw || sy0 + sh < 0 || sy0 > vh) {
                continue;
            }

            GdkTexture *tex = buf->doc->get_or_request_tile(
                page_1b, scale_bucket, tx, ty, App::instance().worker_pool(), redraw_cb);
            if (tex) {
                graphene_rect_t trect = GRAPHENE_RECT_INIT(
                    static_cast<float>(sx0), static_cast<float>(sy0),
                    static_cast<float>(sw), static_cast<float>(sh));
                gtk_snapshot_append_texture(snapshot, tex, &trect);
            }
        }
    }

    if (use_recolor) {
        gtk_snapshot_pop(snapshot);
    }

    GskRoundedRect border_rr;
    gsk_rounded_rect_init_from_rect(&border_rr, &page_bounds, 0.0f);
    float bwidths[4] = {1.0f, 1.0f, 1.0f, 1.0f};
    GdkRGBA bcol{0.165f, 0.165f, 0.165f, 1.0f};
    GdkRGBA bcols[4] = {bcol, bcol, bcol, bcol};
    gtk_snapshot_append_border(snapshot, &border_rr, bwidths, bcols);

    draw_page_layers(impl, buf, snapshot, page_1b, ox, oy);
}

void clear_selection_layer(BufferModel *buf) {
    if (!buf) return;
    if (buf->page_layers.erase("selection") > 0) {
        App::instance().redraw_buffer_panes(buf->id);
        auto &vm = JanetVm::instance();
        Janet binding = janet_wrap_nil();
        if (vm.env() && janet_resolve(vm.env(), janet_csymbol("hook/run"), &binding) != JANET_BINDING_NONE &&
            janet_checktype(binding, JANET_FUNCTION)) {
            Janet argv[2] = {janet_ckeywordv("on-selection-clear"), jhelp::make_id(buf->id)};
            vm.pcall(janet_unwrap_function(binding), 2, argv);
        }
    }
}

void on_click_pressed(GtkGestureClick * /*gesture*/, int n_press, double x, double y, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    App::instance().focus_pane_by_id(impl->pane_id);
    gtk_widget_grab_focus(GTK_WIDGET(impl->widget));

    auto buf = get_buf(impl);
    if (!buf || !buf->doc) return;

    int page = 1;
    float px = 0, py = 0;
    if (!widget_to_doc_point(impl, buf.get(), x, y, page, px, py)) {
        if (n_press == 1) clear_selection_layer(buf.get());
        return;
    }

    if (n_press == 2) {
        auto hit = buf->doc->stext_hit_test(page, px, py);
        if (hit.valid && hit.word_end > hit.word_start) {
            impl->dragging = false;
            apply_selection_range(impl, buf.get(), page, hit.word_start, hit.word_end, true);
        }
        return;
    }
    if (n_press >= 3) {
        auto hit = buf->doc->stext_hit_test(page, px, py);
        if (hit.valid && hit.line_end > hit.line_start) {
            impl->dragging = false;
            apply_selection_range(impl, buf.get(), page, hit.line_start, hit.line_end, true);
        }
        return;
    }

    auto links = buf->doc->links(page);
    for (const auto &l : links) {
        if (px >= l.x0 && px <= l.x1 && py >= l.y0 && py <= l.y1) {
            JanetTable *tbl = janet_table(6);
            janet_table_put(tbl, janet_ckeywordv("uri"), jhelp::make_str(l.uri));
            janet_table_put(tbl, janet_ckeywordv("external"), janet_wrap_boolean(l.external ? 1 : 0));
            if (l.dest_page > 0) {
                janet_table_put(tbl, janet_ckeywordv("page"), janet_wrap_number(static_cast<double>(l.dest_page)));
                janet_table_put(tbl, janet_ckeywordv("dest-x"), janet_wrap_number(l.dest_x));
                janet_table_put(tbl, janet_ckeywordv("dest-y"), janet_wrap_number(l.dest_y));
            }
            Janet src_bbox[4] = {
                janet_wrap_number(l.x0),
                janet_wrap_number(l.y0),
                janet_wrap_number(l.x1),
                janet_wrap_number(l.y1),
            };
            janet_table_put(tbl, janet_ckeywordv("src-page"), janet_wrap_number(page));
            janet_table_put(tbl, janet_ckeywordv("bbox"), janet_wrap_tuple(janet_tuple_n(src_bbox, 4)));

            Janet binding = janet_wrap_nil();
            auto &vm = JanetVm::instance();
            if (vm.env() && janet_resolve(vm.env(), janet_csymbol("hook/run"), &binding) != JANET_BINDING_NONE &&
                janet_checktype(binding, JANET_FUNCTION)) {
                Janet argv[3] = {
                    janet_ckeywordv("on-link-click"),
                    jhelp::make_id(impl->buf_id),
                    janet_wrap_table(tbl),
                };
                vm.pcall(janet_unwrap_function(binding), 3, argv);
            }
            return;
        }
    }

    clear_selection_layer(buf.get());
}

void on_drag_begin(GtkGestureDrag * /*gesture*/, double start_x, double start_y, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    auto buf = get_buf(impl);
    if (!buf || !buf->doc) return;

    int page = 1;
    float px = 0, py = 0;
    if (!widget_to_doc_point(impl, buf.get(), start_x, start_y, page, px, py)) return;

    auto hit = buf->doc->stext_hit_test(page, px, py);
    if (hit.valid) {
        impl->dragging = true;
        impl->drag_page = page;
        impl->drag_anchor_idx = hit.char_idx;
        impl->drag_cur_idx = hit.char_idx;
    } else {
        buf->page_layers.erase("selection");
        App::instance().redraw_buffer_panes(buf->id);
    }
}

void on_drag_update(GtkGestureDrag *gesture, double offset_x, double offset_y, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    if (!impl->dragging) return;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc) return;

    double sx = 0, sy = 0;
    gtk_gesture_drag_get_start_point(gesture, &sx, &sy);
    int page = impl->drag_page;
    float px = 0, py = 0;
    if (!widget_to_doc_point(impl, buf.get(), sx + offset_x, sy + offset_y, page, px, py)) return;
    if (page != impl->drag_page) return;

    auto hit = buf->doc->stext_hit_test(page, px, py);
    if (!hit.valid) return;
    impl->drag_cur_idx = hit.char_idx;

    int s = std::min(impl->drag_anchor_idx, impl->drag_cur_idx);
    int e = std::max(impl->drag_anchor_idx, impl->drag_cur_idx) + 1;
    apply_selection_range(impl, buf.get(), page, s, e, false);
}

void on_drag_end(GtkGestureDrag * /*gesture*/, double /*offset_x*/, double /*offset_y*/, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    if (!impl->dragging) return;
    impl->dragging = false;

    auto buf = get_buf(impl);
    if (!buf || !buf->doc) return;

    int s = std::min(impl->drag_anchor_idx, impl->drag_cur_idx);
    int e = std::max(impl->drag_anchor_idx, impl->drag_cur_idx) + 1;
    if (e - s <= 1) {
        buf->page_layers.erase("selection");
        App::instance().redraw_buffer_panes(buf->id);
        return;
    }
    apply_selection_range(impl, buf.get(), impl->drag_page, s, e, true);
}

void on_pan_begin(GtkGestureDrag * /*gesture*/, double /*start_x*/, double /*start_y*/, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    impl->panning = true;
    impl->animating = false;
    impl->pan_start_sx = impl->scroll_x;
    impl->pan_start_sy = impl->scroll_y;
}

void on_pan_update(GtkGestureDrag * /*gesture*/, double offset_x, double offset_y, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    if (!impl->panning) return;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc) return;

    impl->scroll_x = impl->pan_start_sx - offset_x;
    impl->scroll_y = impl->pan_start_sy - offset_y;
    impl->target_x = impl->scroll_x;
    impl->target_y = impl->scroll_y;
    clamp_scroll(impl, buf.get());
    update_current_page_from_scroll(impl, buf.get());
    gtk_widget_queue_draw(GTK_WIDGET(impl->widget));
}

void on_pan_end(GtkGestureDrag * /*gesture*/, double /*offset_x*/, double /*offset_y*/, gpointer user_data) {
    static_cast<DocViewImpl *>(user_data)->panning = false;
}

void on_pinch_begin(GtkGesture * /*gesture*/, GdkEventSequence * /*seq*/, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    impl->pinch_start_zoom = impl->zoom;
}

void on_pinch_scale(GtkGestureZoom *gesture, double scale, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    double cx = gtk_widget_get_width(GTK_WIDGET(impl->widget)) * 0.5;
    double cy = gtk_widget_get_height(GTK_WIDGET(impl->widget)) * 0.5;
    gtk_gesture_get_bounding_box_center(GTK_GESTURE(gesture), &cx, &cy);
    lr_doc_view_set_zoom_anchored(impl->widget, impl->pinch_start_zoom * scale, cx, cy);
}

gboolean on_scroll_event(GtkEventControllerScroll *ctrl, double dx, double dy, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    GdkEvent *ev = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(ctrl));
    GdkModifierType mods = ev ? gdk_event_get_modifier_state(ev) : static_cast<GdkModifierType>(0);

    if (mods & GDK_CONTROL_MASK) {
        double factor = dy < 0 ? 1.1 : (1.0 / 1.1);
        double ax = gtk_widget_get_width(GTK_WIDGET(impl->widget)) * 0.5;
        double ay = gtk_widget_get_height(GTK_WIDGET(impl->widget)) * 0.5;
        if (App::instance().wheel_zoom_on_cursor()) {
            if (impl->hover_x > 0) ax = impl->hover_x;
            if (impl->hover_y > 0) ay = impl->hover_y;
        }
        lr_doc_view_set_zoom_anchored(impl->widget, impl->zoom * factor, ax, ay);
        return TRUE;
    }
    if (mods & GDK_SHIFT_MASK) {
        lr_doc_view_scroll(impl->widget, dy * 56.0, 0.0, false);
        return TRUE;
    }
    lr_doc_view_scroll(impl->widget, dx * 48.0, dy * 56.0, false);
    return TRUE;
}

gboolean hover_timeout_cb(gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    impl->hover_timer_id = 0;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc) return G_SOURCE_REMOVE;

    int page = 1;
    float px = 0, py = 0;
    if (!widget_to_doc_point(impl, buf.get(), impl->hover_x, impl->hover_y, page, px, py)) {
        return G_SOURCE_REMOVE;
    }
    auto hit = buf->doc->stext_hit_test(page, px, py);
    if (hit.valid && !hit.word.empty() && hit.word != impl->last_hover_word) {
        impl->last_hover_word = hit.word;
        auto &vm = JanetVm::instance();
        Janet binding = janet_wrap_nil();
        if (vm.env() && janet_resolve(vm.env(), janet_csymbol("hook/run"), &binding) != JANET_BINDING_NONE &&
            janet_checktype(binding, JANET_FUNCTION)) {
            Janet bbox[4] = {
                janet_wrap_number(hit.word_bbox.x0),
                janet_wrap_number(hit.word_bbox.y0),
                janet_wrap_number(hit.word_bbox.x1),
                janet_wrap_number(hit.word_bbox.y1),
            };
            Janet argv[4] = {
                janet_ckeywordv("on-word-hover"),
                jhelp::make_id(impl->buf_id),
                jhelp::make_str(hit.word),
                janet_wrap_tuple(janet_tuple_n(bbox, 4)),
            };
            vm.pcall(janet_unwrap_function(binding), 4, argv);
        }
    }
    return G_SOURCE_REMOVE;
}

void on_motion_event(GtkEventControllerMotion * /*ctrl*/, double x, double y, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    impl->hover_x = x;
    impl->hover_y = y;
    if (impl->hover_timer_id != 0) {
        g_source_remove(impl->hover_timer_id);
        impl->hover_timer_id = 0;
    }
    impl->hover_timer_id = g_timeout_add(250, hover_timeout_cb, impl);
}

void on_motion_leave(GtkEventControllerMotion * /*ctrl*/, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    if (impl->hover_timer_id != 0) {
        g_source_remove(impl->hover_timer_id);
        impl->hover_timer_id = 0;
    }
    impl->last_hover_word.clear();
}

} // namespace

} // namespace lr

static void lr_doc_view_snapshot(GtkWidget *widget, GtkSnapshot *snapshot) {
    auto *self = LR_DOC_VIEW(widget);
    auto *impl = self->impl;
    int vw = gtk_widget_get_width(widget);
    int vh = gtk_widget_get_height(widget);

    graphene_rect_t bg_rect = GRAPHENE_RECT_INIT(0.0f, 0.0f, static_cast<float>(vw), static_cast<float>(vh));
    GdkRGBA bg{0.0706f, 0.0706f, 0.0706f, 1.0f};
    gtk_snapshot_append_color(snapshot, &bg, &bg_rect);

    auto buf = lr::get_buf(impl);
    if (!buf || !buf->doc || buf->doc->page_count() <= 0) return;

    lr::rebuild_layout_if_needed(impl, buf.get());
    lr::clamp_scroll(impl, buf.get());

    int n = buf->doc->page_count();
    if (buf->doc_scroll_mode == lr::DocScrollMode::Paged) {
        int p = std::clamp(impl->current_page, 1, n);
        double ox = 0, oy = 0;
        lr::page_screen_origin(impl, buf.get(), p, ox, oy);
        lr::draw_single_page(impl, buf.get(), snapshot, p, ox, oy);
    } else {
        for (int p = 1; p <= n; ++p) {
            double ox = 0, oy = 0;
            lr::page_screen_origin(impl, buf.get(), p, ox, oy);
            lr::RectF r = buf->doc->page_rect(p);
            double ph = (r.y1 - r.y0) * impl->zoom;
            if (oy + ph < -100.0 || oy > vh + 100.0) continue;
            lr::draw_single_page(impl, buf.get(), snapshot, p, ox, oy);
        }
    }
}

static void lr_doc_view_size_allocate(GtkWidget *widget, int width, int height, int baseline) {
    GTK_WIDGET_CLASS(lr_doc_view_parent_class)->size_allocate(widget, width, height, baseline);
    auto *self = LR_DOC_VIEW(widget);
    if (auto buf = lr::get_buf(self->impl)) {
        lr::rebuild_layout_if_needed(self->impl, buf.get());
        lr::clamp_scroll(self->impl, buf.get());
    }
}

static void lr_doc_view_finalize(GObject *obj) {
    auto *self = LR_DOC_VIEW(obj);
    if (self->impl) {
        if (self->impl->tick_id != 0) {
            gtk_widget_remove_tick_callback(GTK_WIDGET(self), self->impl->tick_id);
            self->impl->tick_id = 0;
        }
        if (self->impl->hover_timer_id != 0) {
            g_source_remove(self->impl->hover_timer_id);
            self->impl->hover_timer_id = 0;
        }
        delete self->impl;
        self->impl = nullptr;
    }
    G_OBJECT_CLASS(lr_doc_view_parent_class)->finalize(obj);
}

static void lr_doc_view_class_init(LispReadDocViewClass *klass) {
    G_OBJECT_CLASS(klass)->finalize = lr_doc_view_finalize;
    GtkWidgetClass *wclass = GTK_WIDGET_CLASS(klass);
    wclass->snapshot = lr_doc_view_snapshot;
    wclass->size_allocate = lr_doc_view_size_allocate;
}

static void lr_doc_view_init(LispReadDocView *self) {
    self->impl = new lr::DocViewImpl();
    self->impl->widget = self;

    GtkWidget *w = GTK_WIDGET(self);
    gtk_widget_set_hexpand(w, TRUE);
    gtk_widget_set_vexpand(w, TRUE);
    gtk_widget_set_focusable(w, TRUE);
    gtk_widget_set_overflow(w, GTK_OVERFLOW_HIDDEN);

    GtkGesture *click = gtk_gesture_click_new();
    g_signal_connect(click, "pressed", G_CALLBACK(lr::on_click_pressed), self->impl);
    gtk_widget_add_controller(w, GTK_EVENT_CONTROLLER(click));

    GtkGesture *drag = gtk_gesture_drag_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(drag), GDK_BUTTON_PRIMARY);
    g_signal_connect(drag, "drag-begin", G_CALLBACK(lr::on_drag_begin), self->impl);
    g_signal_connect(drag, "drag-update", G_CALLBACK(lr::on_drag_update), self->impl);
    g_signal_connect(drag, "drag-end", G_CALLBACK(lr::on_drag_end), self->impl);
    gtk_widget_add_controller(w, GTK_EVENT_CONTROLLER(drag));

    GtkGesture *pan = gtk_gesture_drag_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(pan), GDK_BUTTON_MIDDLE);
    g_signal_connect(pan, "drag-begin", G_CALLBACK(lr::on_pan_begin), self->impl);
    g_signal_connect(pan, "drag-update", G_CALLBACK(lr::on_pan_update), self->impl);
    g_signal_connect(pan, "drag-end", G_CALLBACK(lr::on_pan_end), self->impl);
    gtk_widget_add_controller(w, GTK_EVENT_CONTROLLER(pan));

    GtkGesture *zoom = gtk_gesture_zoom_new();
    g_signal_connect(zoom, "begin", G_CALLBACK(lr::on_pinch_begin), self->impl);
    g_signal_connect(zoom, "scale-changed", G_CALLBACK(lr::on_pinch_scale), self->impl);
    gtk_widget_add_controller(w, GTK_EVENT_CONTROLLER(zoom));

    GtkEventController *scroll = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
    g_signal_connect(scroll, "scroll", G_CALLBACK(lr::on_scroll_event), self->impl);
    gtk_widget_add_controller(w, scroll);

    GtkEventController *motion = gtk_event_controller_motion_new();
    g_signal_connect(motion, "motion", G_CALLBACK(lr::on_motion_event), self->impl);
    g_signal_connect(motion, "leave", G_CALLBACK(lr::on_motion_leave), self->impl);
    gtk_widget_add_controller(w, motion);
}

namespace lr {

GtkWidget *lr_doc_view_new(BufId buf_id, PaneId pane_id) {
    auto *view = LR_DOC_VIEW(g_object_new(LR_TYPE_DOC_VIEW, nullptr));
    view->impl->buf_id = buf_id;
    view->impl->pane_id = pane_id;
    if (auto buf = App::instance().get_buffer(buf_id)) {
        view->impl->current_page = std::max(1, buf->default_page);
        view->impl->zoom = std::clamp(buf->default_zoom, 0.25, 5.0);
        rebuild_layout_if_needed(view->impl, buf.get());
        if (buf->doc && buf->doc_scroll_mode == DocScrollMode::Continuous &&
            !view->impl->page_y_offsets.empty()) {
            int idx = std::clamp(view->impl->current_page - 1, 0,
                                 static_cast<int>(view->impl->page_y_offsets.size()) - 1);
            view->impl->scroll_y = view->impl->target_y = view->impl->page_y_offsets[static_cast<size_t>(idx)];
        }
        view->impl->last_reported_page = view->impl->current_page;
    }
    return GTK_WIDGET(view);
}

void lr_doc_view_invalidate(LispReadDocView *view) {
    if (!view || !view->impl) return;
    gtk_widget_queue_draw(GTK_WIDGET(view));
}

void lr_doc_view_goto(LispReadDocView *view, int page_1b, double y_offset_ratio) {
    if (!view || !view->impl) return;
    auto *impl = view->impl;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc || buf->doc->page_count() <= 0) return;

    int n = buf->doc->page_count();
    int p = std::clamp(page_1b, 1, n);
    impl->current_page = p;
    buf->default_page = p;

    rebuild_layout_if_needed(impl, buf.get());
    impl->animating = false;

    if (buf->doc_scroll_mode == DocScrollMode::Continuous && !impl->page_y_offsets.empty()) {
        RectF r = buf->doc->page_rect(p);
        double ph = (r.y1 - r.y0) * impl->zoom;
        double py = impl->page_y_offsets[static_cast<size_t>(p - 1)] + std::clamp(y_offset_ratio, 0.0, 1.0) * ph;
        impl->scroll_y = impl->target_y = py;
    } else {
        RectF r = buf->doc->page_rect(p);
        double ph = (r.y1 - r.y0) * impl->zoom;
        impl->scroll_y = impl->target_y = std::clamp(y_offset_ratio, 0.0, 1.0) * ph;
    }

    clamp_scroll(impl, buf.get());
    update_current_page_from_scroll(impl, buf.get());
    gtk_widget_queue_draw(GTK_WIDGET(view));
}

void lr_doc_view_scroll(LispReadDocView *view, double dx, double dy, bool smooth) {
    if (!view || !view->impl) return;
    auto *impl = view->impl;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc) return;

    rebuild_layout_if_needed(impl, buf.get());

    if (buf->doc_scroll_mode == DocScrollMode::Paged && std::abs(dy) > std::abs(dx) && std::abs(dy) > 1.0) {
        int vh = gtk_widget_get_height(GTK_WIDGET(view));
        RectF r = buf->doc->page_rect(impl->current_page);
        double ph = (r.y1 - r.y0) * impl->zoom + 2.0 * kPadY;
        double max_y = std::max(0.0, ph - static_cast<double>(vh));
        bool at_bottom = (impl->scroll_y >= max_y - 1.5);
        bool at_top = (impl->scroll_y <= 1.5);
        int n = buf->doc->page_count();

        if ((dy > 0 && at_bottom) || (dy < 0 && at_top)) {
            auto now = std::chrono::steady_clock::now();
            if (smooth || std::chrono::duration_cast<std::chrono::milliseconds>(now - impl->last_paged_flip).count() >= 120) {
                impl->last_paged_flip = now;
                int next_p = std::clamp(impl->current_page + (dy > 0 ? 1 : -1), 1, n);
                if (next_p != impl->current_page) {
                    lr_doc_view_goto(view, next_p, 0.0);
                }
            }
            return;
        }
    }

    if (smooth) {
        impl->target_x += dx;
        impl->target_y += dy;
        clamp_scroll(impl, buf.get());
        start_smooth_animation(impl);
    } else {
        impl->animating = false;
        impl->scroll_x += dx;
        impl->scroll_y += dy;
        impl->target_x = impl->scroll_x;
        impl->target_y = impl->scroll_y;
        clamp_scroll(impl, buf.get());
        update_current_page_from_scroll(impl, buf.get());
        gtk_widget_queue_draw(GTK_WIDGET(view));
    }
}

void lr_doc_view_set_zoom(LispReadDocView *view, double zoom) {
    if (!view || !view->impl) return;
    double cx = gtk_widget_get_width(GTK_WIDGET(view)) * 0.5;
    double cy = gtk_widget_get_height(GTK_WIDGET(view)) * 0.5;
    lr_doc_view_set_zoom_anchored(view, zoom, cx, cy);
}

void lr_doc_view_set_zoom_anchored(LispReadDocView *view, double zoom, double anchor_x, double anchor_y) {
    if (!view || !view->impl) return;
    auto *impl = view->impl;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc) return;

    double new_zoom = std::clamp(zoom, App::instance().zoom_min(), App::instance().zoom_max());
    double old_zoom = impl->zoom;
    if (std::abs(new_zoom - old_zoom) < 1e-4) return;

    double ratio = new_zoom / old_zoom;
    double doc_px = impl->scroll_x + anchor_x;
    double doc_py = impl->scroll_y + anchor_y;

    impl->zoom = new_zoom;
    buf->default_zoom = new_zoom;
    impl->scroll_x = doc_px * ratio - anchor_x;
    impl->scroll_y = doc_py * ratio - anchor_y;
    impl->target_x = impl->scroll_x;
    impl->target_y = impl->scroll_y;
    impl->animating = false;

    rebuild_layout_if_needed(impl, buf.get());
    clamp_scroll(impl, buf.get());
    update_current_page_from_scroll(impl, buf.get());
    gtk_widget_queue_draw(GTK_WIDGET(view));
}

void lr_doc_view_fit(LispReadDocView *view, FitMode mode) {
    if (!view || !view->impl) return;
    auto *impl = view->impl;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc || buf->doc->page_count() <= 0) return;

    int vw = std::max(200, gtk_widget_get_width(GTK_WIDGET(view)));
    int vh = std::max(200, gtk_widget_get_height(GTK_WIDGET(view)));
    RectF pr = buf->doc->page_rect(impl->current_page);
    double pw = std::max(1.0, static_cast<double>(pr.x1 - pr.x0));
    double ph = std::max(1.0, static_cast<double>(pr.y1 - pr.y0));

    double target_zoom = 1.0;
    double target_scroll_x = 0.0;
    switch (mode) {
    case FitMode::Original:
        target_zoom = 1.0;
        break;
    case FitMode::FitWidth:
        target_zoom = std::max(0.25, (vw - 36.0) / pw);
        break;
    case FitMode::FitHeight:
        target_zoom = std::max(0.25, (vh - 36.0) / ph);
        break;
    case FitMode::BestFit:
        target_zoom = std::max(0.25, std::min((vw - 36.0) / pw, (vh - 36.0) / ph));
        break;
    case FitMode::FitContent: {
        RectF cb = buf->doc->page_content_bbox(impl->current_page);
        double cw = std::max(20.0, static_cast<double>(cb.x1 - cb.x0));
        target_zoom = std::clamp((vw - 36.0) / cw, 0.25, 5.0);
        double left_pad = std::max(0.0, static_cast<double>(cb.x0 - pr.x0) * target_zoom);
        target_scroll_x = std::max(0.0, left_pad + 16.0 - 18.0);
        break;
    }
    }

    impl->zoom = std::clamp(target_zoom, 0.25, 5.0);
    buf->default_zoom = impl->zoom;
    impl->animating = false;
    rebuild_layout_if_needed(impl, buf.get());
    if (buf->doc_scroll_mode == DocScrollMode::Continuous && !impl->page_y_offsets.empty()) {
        int idx = std::clamp(impl->current_page - 1, 0, static_cast<int>(impl->page_y_offsets.size()) - 1);
        impl->scroll_y = impl->target_y = impl->page_y_offsets[static_cast<size_t>(idx)];
    } else {
        impl->scroll_y = impl->target_y = 0.0;
    }
    impl->scroll_x = impl->target_x = target_scroll_x;
    clamp_scroll(impl, buf.get());
    update_current_page_from_scroll(impl, buf.get());
    gtk_widget_queue_draw(GTK_WIDGET(view));
}

void lr_doc_view_sync_mode(LispReadDocView *view) {
    if (!view || !view->impl) return;
    auto *impl = view->impl;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc) return;
    rebuild_layout_if_needed(impl, buf.get());
    clamp_scroll(impl, buf.get());
    gtk_widget_queue_draw(GTK_WIDGET(view));
}

void lr_doc_view_on_reloaded(LispReadDocView *view) {
    if (!view || !view->impl) return;
    auto *impl = view->impl;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc || buf->doc->page_count() <= 0) return;

    int prev_page = std::clamp(impl->current_page, 1, buf->doc->page_count());
    double prev_y = impl->scroll_y;
    double prev_x = impl->scroll_x;
    impl->cached_layout_gen = 0; // force offset recomputation
    rebuild_layout_if_needed(impl, buf.get());
    impl->current_page = prev_page;
    buf->default_page = prev_page;
    impl->scroll_x = impl->target_x = prev_x;
    impl->scroll_y = impl->target_y = prev_y;
    clamp_scroll(impl, buf.get());
    update_current_page_from_scroll(impl, buf.get());
    gtk_widget_queue_draw(GTK_WIDGET(view));
}

int lr_doc_view_current_page(LispReadDocView *view) {
    return (view && view->impl) ? view->impl->current_page : 1;
}

double lr_doc_view_zoom(LispReadDocView *view) {
    return (view && view->impl) ? view->impl->zoom : 1.0;
}

double lr_doc_view_scroll_y(LispReadDocView *view) {
    return (view && view->impl) ? view->impl->scroll_y : 0.0;
}

void lr_doc_view_viewport_size(LispReadDocView *view, int *out_w, int *out_h) {
    if (out_w) *out_w = view ? gtk_widget_get_width(GTK_WIDGET(view)) : 0;
    if (out_h) *out_h = view ? gtk_widget_get_height(GTK_WIDGET(view)) : 0;
}

bool lr_doc_view_page_rect_to_widget(LispReadDocView *view, int page_1b, const RectF &doc_bbox, graphene_rect_t *out_rect) {
    if (!view || !view->impl || !out_rect) return false;
    auto buf = get_buf(view->impl);
    if (!buf || !buf->doc || page_1b < 1 || page_1b > buf->doc->page_count()) return false;
    rebuild_layout_if_needed(view->impl, buf.get());

    double ox = 0, oy = 0;
    page_screen_origin(view->impl, buf.get(), page_1b, ox, oy);
    RectF pr = buf->doc->page_rect(page_1b);
    float sx = static_cast<float>(ox + (doc_bbox.x0 - pr.x0) * view->impl->zoom);
    float sy = static_cast<float>(oy + (doc_bbox.y0 - pr.y0) * view->impl->zoom);
    float sw = static_cast<float>(std::max(1.0f, doc_bbox.x1 - doc_bbox.x0) * view->impl->zoom);
    float sh = static_cast<float>(std::max(1.0f, doc_bbox.y1 - doc_bbox.y0) * view->impl->zoom);
    *out_rect = GRAPHENE_RECT_INIT(sx, sy, sw, sh);
    return true;
}

} // namespace lr
