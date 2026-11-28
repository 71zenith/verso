#include "doc/doc_view.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"
#include "ui/buffer.hpp"

#include <algorithm>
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
    double vel_x = 0.0;
    double vel_y = 0.0;
    bool animating = false;
    bool coasting = false;
    guint tick_id = 0;
    gint64 last_frame_time = 0;

    uint64_t cached_layout_gen = 0;
    double cached_zoom = -1.0;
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

    // Hover & circular magnifier state
    double hover_x = 0.0;
    double hover_y = 0.0;
    guint hover_timer_id = 0;
    std::string last_hover_word;
    bool magnifier_active = false;
    bool has_pointer = false;
    double pointer_x = 0.0;
    double pointer_y = 0.0;

    // Responsive fit / window-resize state
    int last_alloc_w = 0;
    int last_alloc_h = 0;
    guint epub_resize_timer_id = 0;

    // Interactive rubber-band region selection (e.g. OCR region)
    bool region_select_active = false;
    bool region_dragging = false;
    double region_start_x = 0.0;
    double region_start_y = 0.0;
    double region_cur_x = 0.0;
    double region_cur_y = 0.0;
    JanetRoot region_cb;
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

void call_janet_cmd(const char *cmd_name) {
    auto &vm = JanetVm::instance();
    if (!vm.env()) return;
    Janet binding = janet_wrap_nil();
    if (janet_resolve(vm.env(), janet_csymbol("commands/run"), &binding) != JANET_BINDING_NONE &&
        janet_checktype(binding, JANET_FUNCTION)) {
        Janet arg = jhelp::make_str(cmd_name);
        vm.pcall(janet_unwrap_function(binding), 1, &arg);
    }
}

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
        std::abs(impl->cached_zoom - impl->zoom) < 1e-6) {
        return;
    }

    impl->cached_layout_gen = gen;
    impl->cached_zoom = impl->zoom;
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
        y += ph + kPageGap;
    }
    impl->total_height = y - kPageGap + kPadY;
}

void clamp_scroll(DocViewImpl *impl, const BufferModel *buf) {
    if (!impl || !impl->widget || !buf || !buf->doc) return;
    int vw = gtk_widget_get_width(GTK_WIDGET(impl->widget));
    int vh = gtk_widget_get_height(GTK_WIDGET(impl->widget));

    double max_y = std::max(0.0, impl->total_height - static_cast<double>(vh));
    double max_x = std::max(0.0, impl->max_page_width + 32.0 - static_cast<double>(vw));

    impl->scroll_y = std::clamp(impl->scroll_y, 0.0, max_y);
    impl->target_y = std::clamp(impl->target_y, 0.0, max_y);
    impl->scroll_x = std::clamp(impl->scroll_x, 0.0, max_x);
    impl->target_x = std::clamp(impl->target_x, 0.0, max_x);
}

void update_current_page_from_scroll(DocViewImpl *impl, const BufferModel *buf) {
    if (!buf || !buf->doc) return;
    int n = buf->doc->page_count();
    if (n <= 0) return;

    if (!impl->page_y_offsets.empty()) {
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
    RectF r = buf->doc->page_rect(page_1b);
    double pw = std::max(1.0, static_cast<double>(r.x1 - r.x0) * impl->zoom);

    if (pw + 32.0 <= vw) {
        out_x = (vw - pw) * 0.5;
    } else {
        out_x = 16.0 - impl->scroll_x;
    }

    double py = impl->page_y_offsets[static_cast<size_t>(page_1b - 1)];
    out_y = py - impl->scroll_y;
    if (!impl->animating && !impl->coasting) {
        double sc = surface_scale(GTK_WIDGET(impl->widget));
        out_x = snap_phys(out_x, sc);
        out_y = snap_phys(out_y, sc);
    }
}

bool widget_to_doc_point(DocViewImpl *impl, const BufferModel *buf, double wx, double wy, int &out_page, float &out_px, float &out_py) {
    if (!buf || !buf->doc) return false;
    int n = buf->doc->page_count();
    if (n <= 0) return false;
    rebuild_layout_if_needed(impl, buf);

    for (int p = 1; p <= n; ++p) {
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
        op.color = {0.88f, 0.72f, 0.36f, 0.28f};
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

double default_frame_dt(GdkFrameClock *clock) {
    if (clock) {
        gint64 refresh = 0;
        gdk_frame_clock_get_refresh_info(clock, gdk_frame_clock_get_frame_time(clock), &refresh, nullptr);
        if (refresh >= 2000 && refresh <= 50000) {
            return static_cast<double>(refresh) / 1000000.0;
        }
    }
    return 1.0 / 60.0;
}

void stop_scroll_motion(DocViewImpl *impl) {
    if (!impl) return;
    impl->animating = false;
    impl->coasting = false;
    impl->vel_x = 0.0;
    impl->vel_y = 0.0;
    impl->last_frame_time = 0;
    impl->target_x = impl->scroll_x;
    impl->target_y = impl->scroll_y;
    if (impl->tick_id != 0 && impl->widget && GTK_IS_WIDGET(impl->widget)) {
        gtk_widget_remove_tick_callback(GTK_WIDGET(impl->widget), impl->tick_id);
        impl->tick_id = 0;
    }
}

gboolean scroll_tick_cb(GtkWidget *widget, GdkFrameClock *clock, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    if (!impl || (!impl->animating && !impl->coasting)) {
        if (impl) {
            impl->animating = false;
            impl->coasting = false;
            impl->vel_x = 0.0;
            impl->vel_y = 0.0;
            impl->tick_id = 0;
            impl->last_frame_time = 0;
        }
        return G_SOURCE_REMOVE;
    }
    auto buf = get_buf(impl);
    if (!buf || !buf->doc) {
        impl->animating = false;
        impl->coasting = false;
        impl->vel_x = 0.0;
        impl->vel_y = 0.0;
        impl->tick_id = 0;
        impl->last_frame_time = 0;
        return G_SOURCE_REMOVE;
    }

    rebuild_layout_if_needed(impl, buf.get());

    gint64 now = clock ? gdk_frame_clock_get_frame_time(clock) : 0;
    double dt = default_frame_dt(clock);
    if (impl->last_frame_time > 0 && now > impl->last_frame_time &&
        (now - impl->last_frame_time) <= 45000) {
        dt = static_cast<double>(now - impl->last_frame_time) / 1000000.0;
    }
    dt = std::clamp(dt, 0.001, 0.033);
    impl->last_frame_time = now;

    if (impl->animating) {
        double dx = impl->target_x - impl->scroll_x;
        double dy = impl->target_y - impl->scroll_y;
        double ease = 1.0 - std::exp(-dt / 0.045);
        impl->scroll_x += dx * ease;
        impl->scroll_y += dy * ease;

        double rx = impl->target_x - impl->scroll_x;
        double ry = impl->target_y - impl->scroll_y;
        if (std::abs(rx) < 0.5 && std::abs(ry) < 0.5) {
            impl->scroll_x = impl->target_x;
            impl->scroll_y = impl->target_y;
            impl->animating = false;
        }
    } else if (impl->coasting) {
        constexpr double kCoastTau = 0.24;
        double decay = std::exp(-dt / kCoastTau);
        double disp = kCoastTau * (1.0 - decay);
        double prev_x = impl->scroll_x;
        double prev_y = impl->scroll_y;

        impl->scroll_x += impl->vel_x * disp;
        impl->scroll_y += impl->vel_y * disp;
        impl->vel_x *= decay;
        impl->vel_y *= decay;
        impl->target_x = impl->scroll_x;
        impl->target_y = impl->scroll_y;

        clamp_scroll(impl, buf.get());
        if (std::abs(impl->scroll_x - prev_x) < 1e-4) impl->vel_x = 0.0;
        if (std::abs(impl->scroll_y - prev_y) < 1e-4) impl->vel_y = 0.0;
        if (std::hypot(impl->vel_x, impl->vel_y) < 12.0) {
            impl->vel_x = 0.0;
            impl->vel_y = 0.0;
            impl->coasting = false;
        }
    }

    clamp_scroll(impl, buf.get());
    update_current_page_from_scroll(impl, buf.get());
    gtk_widget_queue_draw(widget);

    if (!impl->animating && !impl->coasting) {
        impl->tick_id = 0;
        impl->last_frame_time = 0;
        return G_SOURCE_REMOVE;
    }
    return G_SOURCE_CONTINUE;
}

void ensure_scroll_tick(DocViewImpl *impl) {
    if (!impl || !impl->widget || !GTK_IS_WIDGET(impl->widget)) return;
    if (impl->tick_id == 0) {
        GdkFrameClock *clock = gtk_widget_get_frame_clock(GTK_WIDGET(impl->widget));
        impl->last_frame_time = clock ? gdk_frame_clock_get_frame_time(clock) : 0;
        impl->tick_id = gtk_widget_add_tick_callback(GTK_WIDGET(impl->widget), scroll_tick_cb, impl, nullptr);
    }
}

void draw_page_layers(DocViewImpl *impl, const BufferModel *buf, GtkSnapshot *snapshot, int page_1b, double ox, double oy) {
    RectF pr = buf->doc->page_rect(page_1b);
    float pw = static_cast<float>((pr.x1 - pr.x0) * impl->zoom);
    float ph = static_cast<float>((pr.y1 - pr.y0) * impl->zoom);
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
                pango_font_description_set_family(fd, "Helix Mono, IBM Plex Mono, monospace");
                pango_font_description_set_absolute_size(fd, op.font_size * PANGO_SCALE);
                pango_font_description_set_weight(fd, PANGO_WEIGHT_BOLD);
                pango_layout_set_font_description(layout, fd);
                pango_font_description_free(fd);

                int lw = 0, lh = 0;
                pango_layout_get_pixel_size(layout, &lw, &lh);
                float box_w = static_cast<float>(lw + 8);
                float box_h = static_cast<float>(lh + 4);
                float bx = sx - 4.0f;
                float by = sy - 2.0f;
                if (pw > box_w) bx = std::clamp(bx, static_cast<float>(ox), static_cast<float>(ox) + pw - box_w);
                if (ph > box_h) by = std::clamp(by, static_cast<float>(oy), static_cast<float>(oy) + ph - box_h);

                if (op.has_bg) {
                    graphene_rect_t bg_rect = GRAPHENE_RECT_INIT(bx, by, box_w, box_h);
                    GdkRGBA bg{op.bg_color.r, op.bg_color.g, op.bg_color.b, op.bg_color.a};
                    gtk_snapshot_append_color(snapshot, &bg, &bg_rect);
                    GskRoundedRect rr;
                    gsk_rounded_rect_init_from_rect(&rr, &bg_rect, 0.0f);
                    float widths[4] = {1.0f, 1.0f, 1.0f, 1.0f};
                    GdkRGBA bcol{op.border_color.r, op.border_color.g, op.border_color.b, op.border_color.a};
                    GdkRGBA bcols[4] = {bcol, bcol, bcol, bcol};
                    gtk_snapshot_append_border(snapshot, &rr, widths, bcols);
                }

                gtk_snapshot_save(snapshot);
                graphene_point_t pt = GRAPHENE_POINT_INIT(bx + 4.0f, by + 2.0f);
                gtk_snapshot_translate(snapshot, &pt);
                gtk_snapshot_append_layout(snapshot, layout, &rgba);
                gtk_snapshot_restore(snapshot);
                g_object_unref(layout);
            }
        }
    }
}

bool push_doc_recolor(GtkSnapshot *snapshot, const BufferModel *buf) {
    if (!buf || buf->doc_recolor == DocRecolorMode::None) return false;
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
    return true;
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

    bool use_recolor = push_doc_recolor(snapshot, buf);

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

            double sx0 = ox + static_cast<double>(px0) / s_scale;
            double sy0 = oy + static_cast<double>(py0) / s_scale;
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

void draw_magnified_tiles_pass(BufferModel *buf,
                               GtkSnapshot *snapshot,
                               int page_1b,
                               int scale_bucket,
                               int full_w,
                               int full_h,
                               double mag_ox,
                               double mag_oy,
                               double mag_disp_w,
                               double mag_disp_h,
                               double clip_x0,
                               double clip_y0,
                               double clip_x1,
                               double clip_y1,
                               const std::function<void()> &redraw_cb) {
    int tiles_x = (full_w + IDocBackend::kTileSize - 1) / IDocBackend::kTileSize;
    int tiles_y = (full_h + IDocBackend::kTileSize - 1) / IDocBackend::kTileSize;
    for (int ty = 0; ty < tiles_y; ++ty) {
        for (int tx = 0; tx < tiles_x; ++tx) {
            int px0 = tx * IDocBackend::kTileSize;
            int py0 = ty * IDocBackend::kTileSize;
            int px1 = std::min(full_w, px0 + IDocBackend::kTileSize);
            int py1 = std::min(full_h, py0 + IDocBackend::kTileSize);

            double mx0 = mag_ox + (static_cast<double>(px0) / full_w) * mag_disp_w;
            double my0 = mag_oy + (static_cast<double>(py0) / full_h) * mag_disp_h;
            double mw = (static_cast<double>(px1 - px0) / full_w) * mag_disp_w;
            double mh = (static_cast<double>(py1 - py0) / full_h) * mag_disp_h;

            if (mx0 + mw < clip_x0 || mx0 > clip_x1 || my0 + mh < clip_y0 || my0 > clip_y1) {
                continue;
            }
            GdkTexture *tex = buf->doc->get_or_request_tile(
                page_1b, scale_bucket, tx, ty, App::instance().worker_pool(), redraw_cb);
            if (tex) {
                graphene_rect_t trect = GRAPHENE_RECT_INIT(
                    static_cast<float>(mx0), static_cast<float>(my0),
                    static_cast<float>(mw), static_cast<float>(mh));
                gtk_snapshot_append_texture(snapshot, tex, &trect);
            }
        }
    }
}

void draw_magnifier(DocViewImpl *impl, BufferModel *buf, GtkSnapshot *snapshot, int vw, int vh) {
    if (!impl || !buf || !buf->doc) return;
    double cx = impl->has_pointer ? impl->pointer_x : (static_cast<double>(vw) * 0.5);
    double cy = impl->has_pointer ? impl->pointer_y : (static_cast<double>(vh) * 0.5);
    cx = std::clamp(cx, 0.0, static_cast<double>(std::max(1, vw)));
    cy = std::clamp(cy, 0.0, static_cast<double>(std::max(1, vh)));

    float R = static_cast<float>(App::instance().mag_radius());
    double M = App::instance().mag_zoom();

    graphene_rect_t lens_bounds = GRAPHENE_RECT_INIT(
        static_cast<float>(cx) - R,
        static_cast<float>(cy) - R,
        2.0f * R,
        2.0f * R);
    GskRoundedRect lens_rr;
    gsk_rounded_rect_init_from_rect(&lens_rr, &lens_bounds, R);

    GdkRGBA shadow_col{0.0f, 0.0f, 0.0f, 0.55f};
    gtk_snapshot_append_outset_shadow(snapshot, &lens_rr, &shadow_col, 0.0f, 4.0f, 1.0f, 14.0f);

    gtk_snapshot_push_rounded_clip(snapshot, &lens_rr);

    GdkRGBA lens_bg{0.0706f, 0.0706f, 0.0706f, 1.0f};
    gtk_snapshot_append_color(snapshot, &lens_bg, &lens_bounds);

    double s_scale = surface_scale(GTK_WIDGET(impl->widget));
    int base_bucket = std::clamp(static_cast<int>(std::round(impl->zoom * s_scale * 100.0)), 10, 1600);
    float base_zoom_f = static_cast<float>(base_bucket) / 100.0f;

    int mag_bucket = std::clamp(static_cast<int>(std::round(impl->zoom * M * s_scale * 100.0)), 10, 1600);
    float mag_zoom_f = static_cast<float>(mag_bucket) / 100.0f;

    double clip_x0 = cx - R - 2.0;
    double clip_y0 = cy - R - 2.0;
    double clip_x1 = cx + R + 2.0;
    double clip_y1 = cy + R + 2.0;

    auto redraw_cb = [bid = impl->buf_id]() {
        App::instance().redraw_buffer_panes(bid);
    };

    int n = buf->doc->page_count();
    for (int p = 1; p <= n; ++p) {
        double ox = 0.0, oy = 0.0;
        page_screen_origin(impl, buf, p, ox, oy);
        RectF r = buf->doc->page_rect(p);

        int base_phys_w = std::max(1, static_cast<int>(std::ceil((r.x1 - r.x0) * base_zoom_f)));
        int base_phys_h = std::max(1, static_cast<int>(std::ceil((r.y1 - r.y0) * base_zoom_f)));
        double disp_w = snap_phys(static_cast<double>(base_phys_w) / s_scale, s_scale);
        double disp_h = snap_phys(static_cast<double>(base_phys_h) / s_scale, s_scale);

        double mag_ox = cx + (ox - cx) * M;
        double mag_oy = cy + (oy - cy) * M;
        double mag_disp_w = disp_w * M;
        double mag_disp_h = disp_h * M;

        if (mag_ox + mag_disp_w < clip_x0 || mag_ox > clip_x1 ||
            mag_oy + mag_disp_h < clip_y0 || mag_oy > clip_y1) {
            continue;
        }

        graphene_rect_t page_bounds = GRAPHENE_RECT_INIT(
            static_cast<float>(mag_ox), static_cast<float>(mag_oy),
            static_cast<float>(mag_disp_w), static_cast<float>(mag_disp_h));
        GdkRGBA page_bg{0.95f, 0.95f, 0.95f, 1.0f};
        if (buf->doc_recolor != DocRecolorMode::None) {
            page_bg = {buf->recolor_bg.r, buf->recolor_bg.g, buf->recolor_bg.b, 1.0f};
        }
        gtk_snapshot_append_color(snapshot, &page_bg, &page_bounds);

        bool use_recolor = push_doc_recolor(snapshot, buf);

        // Pass 1: instant base-resolution tiles scaled into the lens while high-DPI tiles render
        draw_magnified_tiles_pass(
            buf, snapshot, p, base_bucket, base_phys_w, base_phys_h,
            mag_ox, mag_oy, mag_disp_w, mag_disp_h,
            clip_x0, clip_y0, clip_x1, clip_y1, redraw_cb);

        // Pass 2: crisp high-DPI magnified tiles
        if (mag_bucket != base_bucket) {
            int mag_phys_w = std::max(1, static_cast<int>(std::ceil((r.x1 - r.x0) * mag_zoom_f)));
            int mag_phys_h = std::max(1, static_cast<int>(std::ceil((r.y1 - r.y0) * mag_zoom_f)));
            draw_magnified_tiles_pass(
                buf, snapshot, p, mag_bucket, mag_phys_w, mag_phys_h,
                mag_ox, mag_oy, mag_disp_w, mag_disp_h,
                clip_x0, clip_y0, clip_x1, clip_y1, redraw_cb);
        }

        if (use_recolor) {
            gtk_snapshot_pop(snapshot);
        }

        // Magnified page outline and annotation/highlight layers
        GskRoundedRect border_rr;
        gsk_rounded_rect_init_from_rect(&border_rr, &page_bounds, 0.0f);
        float pbwidths[4] = {1.0f, 1.0f, 1.0f, 1.0f};
        GdkRGBA pbcol{0.165f, 0.165f, 0.165f, 1.0f};
        GdkRGBA pbcols[4] = {pbcol, pbcol, pbcol, pbcol};
        gtk_snapshot_append_border(snapshot, &border_rr, pbwidths, pbcols);

        gtk_snapshot_save(snapshot);
        graphene_point_t pivot = GRAPHENE_POINT_INIT(static_cast<float>(cx), static_cast<float>(cy));
        graphene_point_t inv_pivot = GRAPHENE_POINT_INIT(static_cast<float>(-cx), static_cast<float>(-cy));
        gtk_snapshot_translate(snapshot, &pivot);
        gtk_snapshot_scale(snapshot, static_cast<float>(M), static_cast<float>(M));
        gtk_snapshot_translate(snapshot, &inv_pivot);
        draw_page_layers(impl, buf, snapshot, p, ox, oy);
        gtk_snapshot_restore(snapshot);
    }

    gtk_snapshot_pop(snapshot);

    RgbaColor bc = App::instance().mag_border_color();
    float bw = App::instance().mag_border_width();
    float bwidths[4] = {bw, bw, bw, bw};
    GdkRGBA ring_col{bc.r, bc.g, bc.b, bc.a};
    GdkRGBA ring_cols[4] = {ring_col, ring_col, ring_col, ring_col};
    gtk_snapshot_append_border(snapshot, &lens_rr, bwidths, ring_cols);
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

bool find_link_at_doc_pt(const BufferModel *buf, int page, float px, float py, DocLink &out_link) {
    if (!buf || !buf->doc) return false;
    auto links = buf->doc->links(page);
    for (const auto &l : links) {
        if (px >= l.x0 - 2.0f && px <= l.x1 + 2.0f && py >= l.y0 - 2.0f && py <= l.y1 + 2.0f) {
            out_link = l;
            return true;
        }
    }
    return false;
}

Janet make_link_table(const DocLink &l, int page) {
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
    return janet_wrap_table(tbl);
}

void fire_link_hook(const char *hook_name, BufId bid, const DocLink &l, int src_page) {
    Janet binding = janet_wrap_nil();
    auto &vm = JanetVm::instance();
    if (vm.env() && janet_resolve(vm.env(), janet_csymbol("hook/run"), &binding) != JANET_BINDING_NONE &&
        janet_checktype(binding, JANET_FUNCTION)) {
        Janet argv[3] = {
            janet_ckeywordv(hook_name),
            jhelp::make_id(bid),
            make_link_table(l, src_page),
        };
        vm.pcall(janet_unwrap_function(binding), 3, argv);
    }
}

void handle_click_internal(DocViewImpl *impl, int button, int n_press, double x, double y) {
    if (!impl) return;
    if (impl->coasting) stop_scroll_motion(impl);
    App::instance().focus_pane_by_id(impl->pane_id);
    gtk_widget_grab_focus(GTK_WIDGET(impl->widget));

    Frame *owner_frame = nullptr;
    App::instance().find_pane(impl->pane_id, &owner_frame);
    auto buf = get_buf(impl);

    if (button == 3) {
        impl->dragging = false;
        if (impl->region_select_active) {
            lr_doc_view_cancel_region_select(impl->widget);
        }
        if (owner_frame) {
            owner_frame->handle_cancel_action();
        } else {
            if (buf) clear_selection_layer(buf.get());
            call_janet_cmd("vim/exit-modes");
        }
        return;
    }
    if (button == 8) {
        call_janet_cmd("jump/back");
        return;
    }
    if (button == 9) {
        call_janet_cmd("jump/forward");
        return;
    }
    if (button != 1 || !buf || !buf->doc) return;
    // While an OCR region drag is armed, button 1 belongs to the gesture: never run
    // link hit-testing or text-selection clicks that could navigate away mid-drag.
    if (impl->region_select_active) return;

    int page = 1;
    float px = 0, py = 0;
    if (!widget_to_doc_point(impl, buf.get(), x, y, page, px, py)) {
        if (n_press == 1) {
            if (owner_frame) owner_frame->popover().hide();
            clear_selection_layer(buf.get());
        }
        return;
    }

    DocLink hit_link;
    if (find_link_at_doc_pt(buf.get(), page, px, py, hit_link)) {
        impl->dragging = false;
        fire_link_hook(n_press >= 2 ? "on-link-activate" : "on-link-click", impl->buf_id, hit_link, page);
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

    if (owner_frame) owner_frame->popover().hide();
    clear_selection_layer(buf.get());
}

void on_click_pressed(GtkGestureClick *gesture, int n_press, double x, double y, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    int button = static_cast<int>(gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(gesture)));
    handle_click_internal(impl, button, n_press, x, y);
}

bool finish_region_selection(DocViewImpl *impl, double x0, double y0, double x1, double y1) {
    if (!impl || !impl->widget) return false;
    auto buf = get_buf(impl);

    double rx0 = std::min(x0, x1);
    double ry0 = std::min(y0, y1);
    double rx1 = std::max(x0, x1);
    double ry1 = std::max(y0, y1);
    // A click / micro-drag is not a region. Keep the selection mode armed and the
    // callback intact so the user can simply drag again instead of re-running the command.
    if (!buf || !buf->doc || (rx1 - rx0) < 6.0 || (ry1 - ry0) < 6.0) {
        impl->region_dragging = false;
        impl->region_start_x = impl->region_start_y = impl->region_cur_x = impl->region_cur_y = 0.0;
        gtk_widget_queue_draw(GTK_WIDGET(impl->widget));
        return false;
    }

    JanetRoot cb = std::move(impl->region_cb);
    impl->region_select_active = false;
    impl->region_dragging = false;
    impl->region_start_x = impl->region_start_y = impl->region_cur_x = impl->region_cur_y = 0.0;
    gtk_widget_set_cursor(GTK_WIDGET(impl->widget), nullptr);
    gtk_widget_queue_draw(GTK_WIDGET(impl->widget));

    int page = 1;
    float dummy_x = 0.0f, dummy_y = 0.0f;
    double cx = 0.5 * (rx0 + rx1);
    double cy = 0.5 * (ry0 + ry1);
    if (!widget_to_doc_point(impl, buf.get(), cx, cy, page, dummy_x, dummy_y)) {
        if (!widget_to_doc_point(impl, buf.get(), rx0 + 2.0, ry0 + 2.0, page, dummy_x, dummy_y)) {
            page = std::max(1, impl->current_page);
        }
    }

    double ox = 0.0, oy = 0.0;
    page_screen_origin(impl, buf.get(), page, ox, oy);
    double z = std::max(0.05, impl->zoom);
    RectF pr = buf->doc->page_rect(page);
    float dx0 = std::clamp(static_cast<float>((rx0 - ox) / z), pr.x0, pr.x1);
    float dy0 = std::clamp(static_cast<float>((ry0 - oy) / z), pr.y0, pr.y1);
    float dx1 = std::clamp(static_cast<float>((rx1 - ox) / z), pr.x0, pr.x1);
    float dy1 = std::clamp(static_cast<float>((ry1 - oy) / z), pr.y0, pr.y1);
    if (dx1 <= dx0 || dy1 <= dy0) return false;

    if (JanetFunction *fn = cb.as_function()) {
        Janet bbox_arr[4] = {
            janet_wrap_number(dx0),
            janet_wrap_number(dy0),
            janet_wrap_number(dx1),
            janet_wrap_number(dy1),
        };
        Janet argv[3] = {
            jhelp::make_id(impl->buf_id),
            janet_wrap_integer(page),
            janet_wrap_tuple(janet_tuple_n(bbox_arr, 4)),
        };
        JanetVm::instance().pcall(fn, 3, argv);
    }
    return true;
}

void on_drag_begin(GtkGestureDrag * /*gesture*/, double start_x, double start_y, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    stop_scroll_motion(impl);
    if (impl->region_select_active) {
        impl->region_dragging = true;
        impl->region_start_x = impl->region_cur_x = start_x;
        impl->region_start_y = impl->region_cur_y = start_y;
        gtk_widget_queue_draw(GTK_WIDGET(impl->widget));
        return;
    }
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
    if (impl->region_select_active && impl->region_dragging) {
        double sx = 0, sy = 0;
        gtk_gesture_drag_get_start_point(gesture, &sx, &sy);
        impl->region_cur_x = sx + offset_x;
        impl->region_cur_y = sy + offset_y;
        gtk_widget_queue_draw(GTK_WIDGET(impl->widget));
        return;
    }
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

void on_drag_end(GtkGestureDrag *gesture, double offset_x, double offset_y, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    if (impl->region_select_active && impl->region_dragging) {
        double sx = 0, sy = 0;
        gtk_gesture_drag_get_start_point(gesture, &sx, &sy);
        finish_region_selection(impl, sx, sy, sx + offset_x, sy + offset_y);
        return;
    }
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
    stop_scroll_motion(impl);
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
    stop_scroll_motion(impl);
    impl->pinch_start_zoom = impl->zoom;
}

void on_pinch_scale(GtkGestureZoom *gesture, double scale, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    double cx = gtk_widget_get_width(GTK_WIDGET(impl->widget)) * 0.5;
    double cy = gtk_widget_get_height(GTK_WIDGET(impl->widget)) * 0.5;
    gtk_gesture_get_bounding_box_center(GTK_GESTURE(gesture), &cx, &cy);
    lr_doc_view_set_zoom_anchored(impl->widget, impl->pinch_start_zoom * scale, cx, cy);
}

void on_scroll_begin(GtkEventControllerScroll * /*ctrl*/, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    stop_scroll_motion(impl);
}

gboolean on_scroll_event(GtkEventControllerScroll *ctrl, double dx, double dy, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    GdkEvent *ev = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(ctrl));
    GdkModifierType mods = ev ? gdk_event_get_modifier_state(ev) : static_cast<GdkModifierType>(0);
    GdkScrollUnit unit = gtk_event_controller_scroll_get_unit(ctrl);
    bool is_surface = (unit == GDK_SCROLL_UNIT_SURFACE);

    if (mods & GDK_CONTROL_MASK) {
        if (std::abs(dy) < 1e-6) return TRUE;
        double zoom_units = std::clamp(is_surface ? (dy / 120.0) : dy, -2.5, 2.5);
        double factor = std::pow(1.12, -zoom_units);
        double vw = static_cast<double>(gtk_widget_get_width(GTK_WIDGET(impl->widget)));
        double vh = static_cast<double>(gtk_widget_get_height(GTK_WIDGET(impl->widget)));
        double ax = vw * 0.5;
        double ay = vh * 0.5;
        if (App::instance().wheel_zoom_on_cursor() && impl->has_pointer) {
            ax = impl->pointer_x;
            ay = impl->pointer_y;
        }
        lr_doc_view_set_zoom_anchored(impl->widget, impl->zoom * factor, ax, ay);
        return TRUE;
    }

    double step_x = is_surface ? dx : (dx * 64.0);
    double step_y = is_surface ? dy : (dy * 110.0);
    bool use_smooth = !is_surface && App::instance().smooth_scroll();

    if ((mods & GDK_SHIFT_MASK) && std::abs(step_y) > 1e-6 && std::abs(step_x) < 1e-6) {
        lr_doc_view_scroll(impl->widget, step_y, 0.0, use_smooth);
        return TRUE;
    }
    lr_doc_view_scroll(impl->widget, step_x, step_y, use_smooth);
    return TRUE;
}

void on_scroll_decelerate(GtkEventControllerScroll *ctrl, double vel_x, double vel_y, gpointer user_data) {
    auto *impl = static_cast<DocViewImpl *>(user_data);
    if (!impl || !App::instance().smooth_scroll()) return;

    GdkEvent *ev = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(ctrl));
    GdkModifierType mods = ev ? gdk_event_get_modifier_state(ev) : static_cast<GdkModifierType>(0);
    if (mods & GDK_CONTROL_MASK) return;

    if ((mods & GDK_SHIFT_MASK) && std::abs(vel_y) > 1e-6 && std::abs(vel_x) < 1e-6) {
        vel_x = vel_y;
        vel_y = 0.0;
    }

    vel_x = std::clamp(vel_x, -6000.0, 6000.0);
    vel_y = std::clamp(vel_y, -6000.0, 6000.0);
    if (std::hypot(vel_x, vel_y) < 15.0) return;

    impl->animating = false;
    impl->coasting = true;
    impl->vel_x = vel_x;
    impl->vel_y = vel_y;
    impl->target_x = impl->scroll_x;
    impl->target_y = impl->scroll_y;
    ensure_scroll_tick(impl);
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
    impl->has_pointer = true;
    impl->pointer_x = x;
    impl->pointer_y = y;
    if (impl->magnifier_active && impl->widget) {
        gtk_widget_queue_draw(GTK_WIDGET(impl->widget));
    }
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
    for (int p = 1; p <= n; ++p) {
        double ox = 0, oy = 0;
        lr::page_screen_origin(impl, buf.get(), p, ox, oy);
        lr::RectF r = buf->doc->page_rect(p);
        double ph = (r.y1 - r.y0) * impl->zoom;
        if (oy + ph < -260.0 || oy > vh + 260.0) continue;
        lr::draw_single_page(impl, buf.get(), snapshot, p, ox, oy);
    }

    if (impl->region_select_active && impl->region_dragging) {
        double rx0 = std::min(impl->region_start_x, impl->region_cur_x);
        double ry0 = std::min(impl->region_start_y, impl->region_cur_y);
        double rw = std::abs(impl->region_cur_x - impl->region_start_x);
        double rh = std::abs(impl->region_cur_y - impl->region_start_y);
        if (rw >= 2.0 && rh >= 2.0) {
            graphene_rect_t rbox = GRAPHENE_RECT_INIT(
                static_cast<float>(rx0), static_cast<float>(ry0),
                static_cast<float>(rw), static_cast<float>(rh));
            GdkRGBA rfill{1.0f, 0.6863f, 0.0f, 0.14f};
            gtk_snapshot_append_color(snapshot, &rfill, &rbox);
            GskRoundedRect rr;
            gsk_rounded_rect_init_from_rect(&rr, &rbox, 0.0f);
            float bw[4] = {2.0f, 2.0f, 2.0f, 2.0f};
            GdkRGBA bcol{1.0f, 0.6863f, 0.0f, 0.95f};
            GdkRGBA bcols[4] = {bcol, bcol, bcol, bcol};
            gtk_snapshot_append_border(snapshot, &rr, bw, bcols);
        }
    }

    if (impl->magnifier_active) {
        lr::draw_magnifier(impl, buf.get(), snapshot, vw, vh);
    }
}

static gboolean epub_resize_timeout_cb(gpointer user_data) {
    auto *impl = static_cast<lr::DocViewImpl *>(user_data);
    impl->epub_resize_timer_id = 0;
    if (!impl->widget || !GTK_IS_WIDGET(impl->widget)) return G_SOURCE_REMOVE;
    int w = gtk_widget_get_width(GTK_WIDGET(impl->widget));
    int h = gtk_widget_get_height(GTK_WIDGET(impl->widget));
    auto &vm = lr::JanetVm::instance();
    Janet fn = janet_wrap_nil();
    if (vm.env() && janet_resolve(vm.env(), janet_csymbol("hook/run"), &fn) != JANET_BINDING_NONE &&
        janet_checktype(fn, JANET_FUNCTION)) {
        Janet argv[4] = {
            janet_ckeywordv("on-doc-resize"),
            lr::jhelp::make_id(impl->buf_id),
            janet_wrap_number(w),
            janet_wrap_number(h),
        };
        vm.pcall(janet_unwrap_function(fn), 4, argv);
    }
    return G_SOURCE_REMOVE;
}

static gboolean idle_refresh_chrome_cb(gpointer /*user_data*/) {
    auto &vm = lr::JanetVm::instance();
    Janet fn = janet_wrap_nil();
    if (vm.env() && janet_resolve(vm.env(), janet_csymbol("hook/run"), &fn) != JANET_BINDING_NONE &&
        janet_checktype(fn, JANET_FUNCTION)) {
        Janet argv[1] = {janet_ckeywordv("on-header-refresh")};
        vm.pcall(janet_unwrap_function(fn), 1, argv);
    }
    return G_SOURCE_REMOVE;
}

namespace lr {
static void apply_fit_for_size(DocViewImpl *impl, BufferModel *buf, FitMode mode, int vw, int vh);
} // namespace lr

static void lr_doc_view_size_allocate(GtkWidget *widget, int width, int height, int baseline) {
    GTK_WIDGET_CLASS(lr_doc_view_parent_class)->size_allocate(widget, width, height, baseline);
    auto *self = LR_DOC_VIEW(widget);
    auto *impl = self->impl;
    if (!impl) return;
    if (auto buf = lr::get_buf(impl); buf && buf->doc) {
        if (width >= 32 && height >= 32 && (width != impl->last_alloc_w || height != impl->last_alloc_h)) {
            int old_w = impl->last_alloc_w;
            int old_h = impl->last_alloc_h;
            impl->last_alloc_w = width;
            impl->last_alloc_h = height;

            // Refit policy lives in Janet; the view only reports the allocation and
            // keeps its own layout consistent.
            lr::rebuild_layout_if_needed(impl, buf.get());
            lr::clamp_scroll(impl, buf.get());
            if (lr::App::instance().auto_resize()) {
                if (buf->doc->is_reflowable() && old_w >= 32 && std::abs(width - old_w) >= 24) {
                    if (impl->epub_resize_timer_id != 0) {
                        g_source_remove(impl->epub_resize_timer_id);
                    }
                    impl->epub_resize_timer_id = g_timeout_add(220, epub_resize_timeout_cb, impl);
                }
                auto &vm = lr::JanetVm::instance();
                Janet hook_fn = janet_wrap_nil();
                if (vm.env() && janet_resolve(vm.env(), janet_csymbol("hook/run"), &hook_fn) != JANET_BINDING_NONE &&
                    janet_checktype(hook_fn, JANET_FUNCTION)) {
                    Janet hook_args[5] = {
                        janet_ckeywordv("on-doc-resize"),
                        lr::jhelp::make_id(impl->buf_id),
                        janet_wrap_number(static_cast<double>(width)),
                        janet_wrap_number(static_cast<double>(height)),
                        janet_wrap_number(static_cast<double>(old_w)),
                    };
                    vm.pcall(janet_unwrap_function(hook_fn), 5, hook_args);
                }
                (void)old_h;
            }
            gtk_widget_queue_draw(widget);
            g_idle_add(idle_refresh_chrome_cb, nullptr);
        } else {
            lr::rebuild_layout_if_needed(impl, buf.get());
            lr::clamp_scroll(impl, buf.get());
        }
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
        if (self->impl->epub_resize_timer_id != 0) {
            g_source_remove(self->impl->epub_resize_timer_id);
            self->impl->epub_resize_timer_id = 0;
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
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(click), 0);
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

    GtkEventController *scroll = gtk_event_controller_scroll_new(static_cast<GtkEventControllerScrollFlags>(
        GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES | GTK_EVENT_CONTROLLER_SCROLL_KINETIC));
    g_signal_connect(scroll, "scroll-begin", G_CALLBACK(lr::on_scroll_begin), self->impl);
    g_signal_connect(scroll, "scroll", G_CALLBACK(lr::on_scroll_event), self->impl);
    g_signal_connect(scroll, "decelerate", G_CALLBACK(lr::on_scroll_decelerate), self->impl);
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
        if (buf->doc && !view->impl->page_y_offsets.empty()) {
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
    stop_scroll_motion(impl);
    rebuild_layout_if_needed(impl, buf.get());

    if (!impl->page_y_offsets.empty()) {
        RectF r = buf->doc->page_rect(p);
        double ph = (r.y1 - r.y0) * impl->zoom;
        double py = impl->page_y_offsets[static_cast<size_t>(p - 1)] + std::clamp(y_offset_ratio, 0.0, 1.0) * ph;
        impl->scroll_y = impl->target_y = py;
    }

    clamp_scroll(impl, buf.get());
    update_current_page_from_scroll(impl, buf.get());
    gtk_widget_queue_draw(GTK_WIDGET(view));
}

void lr_doc_view_scroll(LispReadDocView *view, double dx, double dy, bool smooth) {
    if (!view || !view->impl) return;
    if (std::abs(dx) < 1e-6 && std::abs(dy) < 1e-6) return;
    auto *impl = view->impl;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc) return;

    rebuild_layout_if_needed(impl, buf.get());

    if (smooth) {
        impl->coasting = false;
        impl->vel_x = 0.0;
        impl->vel_y = 0.0;
        if (!impl->animating) {
            impl->target_x = impl->scroll_x + dx;
            impl->target_y = impl->scroll_y + dy;
        } else {
            double rem_x = impl->target_x - impl->scroll_x;
            double rem_y = impl->target_y - impl->scroll_y;
            if ((dx > 0.0 && rem_x < 0.0) || (dx < 0.0 && rem_x > 0.0)) {
                impl->target_x = impl->scroll_x + dx;
            } else {
                impl->target_x += dx;
            }
            if ((dy > 0.0 && rem_y < 0.0) || (dy < 0.0 && rem_y > 0.0)) {
                impl->target_y = impl->scroll_y + dy;
            } else {
                impl->target_y += dy;
            }
        }
        clamp_scroll(impl, buf.get());
        if (std::abs(impl->target_x - impl->scroll_x) < 0.5 &&
            std::abs(impl->target_y - impl->scroll_y) < 0.5) {
            impl->scroll_x = impl->target_x;
            impl->scroll_y = impl->target_y;
            stop_scroll_motion(impl);
            update_current_page_from_scroll(impl, buf.get());
            gtk_widget_queue_draw(GTK_WIDGET(view));
        } else {
            impl->animating = true;
            ensure_scroll_tick(impl);
        }
    } else {
        stop_scroll_motion(impl);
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
    if (!buf || !buf->doc || buf->doc->page_count() <= 0) return;

    double new_zoom = std::clamp(zoom, App::instance().zoom_min(), App::instance().zoom_max());
    double old_zoom = impl->zoom;
    if (std::abs(new_zoom - old_zoom) < 1e-4) return;

    rebuild_layout_if_needed(impl, buf.get());

    int anchor_page = impl->current_page;
    double pt_x = 0.0;
    double pt_y = 0.0;
    float fpx = 0.0f, fpy = 0.0f;
    if (widget_to_doc_point(impl, buf.get(), anchor_x, anchor_y, anchor_page, fpx, fpy)) {
        RectF r = buf->doc->page_rect(anchor_page);
        pt_x = static_cast<double>(fpx) - r.x0;
        pt_y = static_cast<double>(fpy) - r.y0;
    } else {
        double ox = 0.0, oy = 0.0;
        page_screen_origin(impl, buf.get(), anchor_page, ox, oy);
        pt_x = (anchor_x - ox) / old_zoom;
        pt_y = (anchor_y - oy) / old_zoom;
    }

    impl->zoom = new_zoom;
    buf->default_zoom = new_zoom;
    stop_scroll_motion(impl);
    rebuild_layout_if_needed(impl, buf.get());

    int vw = gtk_widget_get_width(GTK_WIDGET(view));
    RectF nr = buf->doc->page_rect(anchor_page);
    double new_pw = std::max(1.0, static_cast<double>(nr.x1 - nr.x0) * new_zoom);

    if (new_pw + 32.0 > vw) {
        impl->scroll_x = 16.0 + pt_x * new_zoom - anchor_x;
    } else {
        impl->scroll_x = 0.0;
    }

    if (!impl->page_y_offsets.empty()) {
        impl->scroll_y = impl->page_y_offsets[static_cast<size_t>(anchor_page - 1)] + pt_y * new_zoom - anchor_y;
    }
    impl->target_x = impl->scroll_x;
    impl->target_y = impl->scroll_y;

    clamp_scroll(impl, buf.get());
    update_current_page_from_scroll(impl, buf.get());
    gtk_widget_queue_draw(GTK_WIDGET(view));
}

static void apply_fit_for_size(DocViewImpl *impl, BufferModel *buf, FitMode mode, int vw, int vh) {
    if (!impl || !buf || !buf->doc || buf->doc->page_count() <= 0) return;
    rebuild_layout_if_needed(impl, buf);
    RectF pr = buf->doc->page_rect(impl->current_page);
    double pw = std::max(1.0, static_cast<double>(pr.x1 - pr.x0));
    double ph = std::max(1.0, static_cast<double>(pr.y1 - pr.y0));
    double page_frac = 0.0;
    if (!impl->page_y_offsets.empty()) {
        int cur_idx = std::clamp(impl->current_page - 1, 0, static_cast<int>(impl->page_y_offsets.size()) - 1);
        double old_page_top = impl->page_y_offsets[static_cast<size_t>(cur_idx)];
        double old_page_h = std::max(1.0, ph * impl->zoom);
        page_frac = std::clamp((impl->scroll_y - old_page_top) / old_page_h, 0.0, 0.99);
    }

    double zmin = App::instance().zoom_min();
    double zmax = App::instance().zoom_max();

    double target_zoom = 1.0;
    double target_scroll_x = 0.0;
    switch (mode) {
    case FitMode::Original:
        target_zoom = 1.0;
        break;
    case FitMode::FitWidth:
        target_zoom = std::clamp((vw - 24.0) / pw, zmin, zmax);
        break;
    case FitMode::FitHeight:
        target_zoom = std::clamp((vh - 24.0) / ph, zmin, zmax);
        break;
    case FitMode::BestFit:
        target_zoom = std::clamp(std::min((vw - 24.0) / pw, (vh - 24.0) / ph), zmin, zmax);
        break;
    case FitMode::FitContent: {
        RectF cb = buf->doc->page_content_bbox(impl->current_page);
        double cw = std::max(20.0, static_cast<double>(cb.x1 - cb.x0));
        target_zoom = std::clamp((vw - 24.0) / cw, zmin, zmax);
        double left_pad = std::max(0.0, static_cast<double>(cb.x0 - pr.x0) * target_zoom);
        target_scroll_x = std::max(0.0, left_pad + 16.0 - 12.0);
        break;
    }
    }

    impl->zoom = std::clamp(target_zoom, zmin, zmax);
    buf->default_zoom = impl->zoom;
    stop_scroll_motion(impl);
    rebuild_layout_if_needed(impl, buf);
    if (!impl->page_y_offsets.empty()) {
        int idx = std::clamp(impl->current_page - 1, 0, static_cast<int>(impl->page_y_offsets.size()) - 1);
        double new_page_h = std::max(1.0, ph * impl->zoom);
        impl->scroll_y = impl->target_y = impl->page_y_offsets[static_cast<size_t>(idx)] + page_frac * new_page_h;
    } else {
        impl->scroll_y = impl->target_y = 0.0;
    }
    impl->scroll_x = impl->target_x = target_scroll_x;
    clamp_scroll(impl, buf);
    update_current_page_from_scroll(impl, buf);
}

void lr_doc_view_fit(LispReadDocView *view, FitMode mode) {
    if (!view || !view->impl) return;
    auto *impl = view->impl;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc || buf->doc->page_count() <= 0) return;

    int raw_vw = gtk_widget_get_width(GTK_WIDGET(view));
    int raw_vh = gtk_widget_get_height(GTK_WIDGET(view));
    if (raw_vw < 32 || raw_vh < 32) {
        if (GtkRoot *root = gtk_widget_get_root(GTK_WIDGET(view))) {
            int rw = gtk_widget_get_width(GTK_WIDGET(root));
            int rh = gtk_widget_get_height(GTK_WIDGET(root));
            if (raw_vw < 32 && rw >= 32) raw_vw = rw;
            if (raw_vh < 32 && rh >= 32) raw_vh = std::max(200, rh - 72);
        }
    }
    int vw = raw_vw >= 32 ? raw_vw : 1280;
    int vh = raw_vh >= 32 ? raw_vh : 760;

    apply_fit_for_size(impl, buf.get(), mode, vw, vh);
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
    stop_scroll_motion(impl);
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

void lr_doc_view_simulate_click(LispReadDocView *view, double x, double y, int button, int n_press) {
    if (!view || !view->impl) return;
    handle_click_internal(view->impl, button, n_press, x, y);
}

std::vector<int> lr_doc_view_visible_pages(LispReadDocView *view) {
    std::vector<int> out;
    if (!view || !view->impl) return out;
    auto *impl = view->impl;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc || buf->doc->page_count() <= 0) return out;
    rebuild_layout_if_needed(impl, buf.get());
    int n = buf->doc->page_count();
    int vh = std::max(200, gtk_widget_get_height(GTK_WIDGET(view)));
    for (int p = 1; p <= n; ++p) {
        double ox = 0.0, oy = 0.0;
        page_screen_origin(impl, buf.get(), p, ox, oy);
        RectF r = buf->doc->page_rect(p);
        double ph = (r.y1 - r.y0) * impl->zoom;
        if (oy + ph >= 0.0 && oy <= vh) {
            out.push_back(p);
        }
    }
    if (out.empty()) out.push_back(std::clamp(impl->current_page, 1, n));
    return out;
}

bool lr_doc_view_caret_anchor(LispReadDocView *view, int *out_page, int *out_char_idx) {
    if (!view || !view->impl) return false;
    auto *impl = view->impl;
    auto buf = get_buf(impl);
    if (!buf || !buf->doc || buf->doc->page_count() <= 0) return false;

    rebuild_layout_if_needed(impl, buf.get());
    int raw_vw = gtk_widget_get_width(GTK_WIDGET(view));
    int raw_vh = gtk_widget_get_height(GTK_WIDGET(view));
    if (raw_vw < 32 || raw_vh < 32) {
        if (GtkRoot *root = gtk_widget_get_root(GTK_WIDGET(view))) {
            int rw = gtk_widget_get_width(GTK_WIDGET(root));
            int rh = gtk_widget_get_height(GTK_WIDGET(root));
            if (raw_vw < 32 && rw >= 32) raw_vw = rw;
            if (raw_vh < 32 && rh >= 32) raw_vh = std::max(200, rh - 72);
        }
    }
    int vw = raw_vw >= 32 ? raw_vw : 1280;
    int vh = raw_vh >= 32 ? raw_vh : 760;

    int target_page = impl->current_page;
    float fpx = 0.0f, fpy = 0.0f;
    if (!widget_to_doc_point(impl, buf.get(), vw * 0.5, vh * 0.25, target_page, fpx, fpy)) {
        widget_to_doc_point(impl, buf.get(), vw * 0.5, vh * 0.5, target_page, fpx, fpy);
    }
    target_page = std::clamp(target_page, 1, buf->doc->page_count());

    double ox = 0.0, oy = 0.0;
    page_screen_origin(impl, buf.get(), target_page, ox, oy);
    RectF pr = buf->doc->page_rect(target_page);
    float vis_y0 = pr.y0 + static_cast<float>(std::max(0.0, (12.0 - oy) / impl->zoom));
    float vis_y1 = pr.y0 + static_cast<float>(std::max(0.0, (static_cast<double>(vh) - 12.0 - oy) / impl->zoom));
    if (vis_y1 < vis_y0) std::swap(vis_y0, vis_y1);

    auto head = buf->doc->stext_range(target_page, 0, 1);
    int total = head.total_chars;
    if (total <= 0) return false;

    int step = std::max(1, total / 256);
    int best = -1;
    for (int idx = 0; idx < total; idx += step) {
        auto ch = buf->doc->stext_char_info(target_page, idx);
        if (!ch.valid) continue;
        if (ch.char_bbox.y1 >= vis_y0 && ch.char_bbox.y0 <= vis_y1) {
            int refine_start = std::max(0, idx - step);
            best = idx;
            for (int k = refine_start; k <= idx; ++k) {
                auto rch = buf->doc->stext_char_info(target_page, k);
                if (rch.valid && rch.char_bbox.y1 >= vis_y0) {
                    best = k;
                    break;
                }
            }
            break;
        }
    }

    if (best < 0) {
        const double probe_xs[4] = {vw * 0.25, vw * 0.50, vw * 0.35, vw * 0.65};
        const double probe_ys[3] = {vh * 0.25, vh * 0.42, vh * 0.60};
        for (double py_w : probe_ys) {
            for (double px_w : probe_xs) {
                int pg = target_page;
                float dx = 0.0f, dy = 0.0f;
                if (widget_to_doc_point(impl, buf.get(), px_w, py_w, pg, dx, dy) && pg == target_page) {
                    auto hit = buf->doc->stext_hit_test(pg, dx, dy);
                    if (hit.valid && hit.char_idx >= 0) {
                        best = hit.char_idx;
                        break;
                    }
                }
            }
            if (best >= 0) break;
        }
    }

    if (out_page) *out_page = target_page;
    if (out_char_idx) *out_char_idx = std::max(0, best);
    return true;
}

void lr_doc_view_set_magnifier(LispReadDocView *view, bool active) {
    if (!view || !view->impl) return;
    if (view->impl->magnifier_active != active) {
        view->impl->magnifier_active = active;
        gtk_widget_queue_draw(GTK_WIDGET(view));
    }
}

bool lr_doc_view_magnifier_active(LispReadDocView *view) {
    return view && view->impl && view->impl->magnifier_active;
}

void lr_doc_view_set_pointer(LispReadDocView *view, double x, double y) {
    if (!view || !view->impl) return;
    view->impl->has_pointer = true;
    view->impl->pointer_x = x;
    view->impl->pointer_y = y;
    view->impl->hover_x = x;
    view->impl->hover_y = y;
    if (view->impl->magnifier_active) {
        gtk_widget_queue_draw(GTK_WIDGET(view));
    }
}

void lr_doc_view_start_region_select(LispReadDocView *view, Janet callback) {
    if (!view || !view->impl) return;
    view->impl->region_cb.reset(callback);
    view->impl->region_select_active = true;
    view->impl->region_dragging = false;
    view->impl->dragging = false;
    gtk_widget_set_cursor_from_name(GTK_WIDGET(view), "crosshair");
    gtk_widget_queue_draw(GTK_WIDGET(view));
}

void lr_doc_view_cancel_region_select(LispReadDocView *view) {
    if (!view || !view->impl) return;
    bool was_active = view->impl->region_select_active || view->impl->region_dragging;
    view->impl->region_select_active = false;
    view->impl->region_dragging = false;
    view->impl->region_cb.reset();
    gtk_widget_set_cursor(GTK_WIDGET(view), nullptr);
    if (was_active) {
        gtk_widget_queue_draw(GTK_WIDGET(view));
    }
}

bool lr_doc_view_region_select_active(LispReadDocView *view) {
    return view && view->impl && view->impl->region_select_active;
}

bool lr_doc_view_simulate_region_drag(LispReadDocView *view, double x0, double y0, double x1, double y1) {
    if (!view || !view->impl || !view->impl->region_select_active) return false;
    return finish_region_selection(view->impl, x0, y0, x1, y1);
}

} // namespace lr
