#include "ui/canvas_view.hpp"

#include <unordered_set>
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"
#include "ui/buffer.hpp"

#include <algorithm>
#include <cmath>

namespace lr {

struct CanvasViewImpl {
    LispReadCanvasView *widget = nullptr;
    BufId buf_id = 0;
    PaneId pane_id = 0;
};

} // namespace lr

struct _LispReadCanvasView {
    GtkWidget parent_instance;
    lr::CanvasViewImpl *impl;
};

G_DEFINE_FINAL_TYPE(LispReadCanvasView, lr_canvas_view, GTK_TYPE_WIDGET)

namespace lr {

namespace {

void on_canvas_click(GtkGestureClick * /*gesture*/, int /*n_press*/, double x, double y, gpointer user_data) {
    auto *impl = static_cast<CanvasViewImpl *>(user_data);
    App::instance().focus_pane_by_id(impl->pane_id);
    gtk_widget_grab_focus(GTK_WIDGET(impl->widget));

    auto buf = App::instance().get_buffer(impl->buf_id);
    if (!buf) return;
    if (JanetFunction *fn = buf->canvas_on_click.as_function()) {
        Janet argv[3] = {
            janet_wrap_number(x),
            janet_wrap_number(y),
            janet_wrap_number(1),
        };
        JanetVm::instance().pcall(fn, 3, argv);
    }
}

void on_canvas_hover(GtkEventControllerMotion * /*ctrl*/, double x, double y, gpointer user_data) {
    auto *impl = static_cast<CanvasViewImpl *>(user_data);
    auto buf = App::instance().get_buffer(impl->buf_id);
    if (!buf) return;
    if (JanetFunction *fn = buf->canvas_on_hover.as_function()) {
        Janet argv[2] = {
            janet_wrap_number(x),
            janet_wrap_number(y),
        };
        JanetVm::instance().pcall(fn, 2, argv);
    }
}

} // namespace

} // namespace lr

static void lr_canvas_view_snapshot(GtkWidget *widget, GtkSnapshot *snapshot) {
    auto *self = LR_CANVAS_VIEW(widget);
    auto *impl = self->impl;
    int vw = gtk_widget_get_width(widget);
    int vh = gtk_widget_get_height(widget);

    graphene_rect_t full = GRAPHENE_RECT_INIT(0.0f, 0.0f, static_cast<float>(vw), static_cast<float>(vh));
    GdkRGBA bg{0.0706f, 0.0706f, 0.0706f, 1.0f};
    gtk_snapshot_append_color(snapshot, &bg, &full);

    auto buf = lr::App::instance().get_buffer(impl->buf_id);
    if (!buf) return;

    for (const auto &op : buf->canvas_ops) {
        GdkRGBA rgba{op.color.r, op.color.g, op.color.b, op.color.a};
        switch (op.kind) {
        case lr::CanvasDrawOp::Kind::Clear:
            gtk_snapshot_append_color(snapshot, &rgba, &full);
            break;
        case lr::CanvasDrawOp::Kind::Rect: {
            graphene_rect_t r = GRAPHENE_RECT_INIT(op.x, op.y, op.w, op.h);
            gtk_snapshot_append_color(snapshot, &rgba, &r);
            break;
        }
        case lr::CanvasDrawOp::Kind::RoundedRect: {
            GskRoundedRect rr;
            graphene_rect_t r = GRAPHENE_RECT_INIT(op.x, op.y, op.w, op.h);
            gsk_rounded_rect_init_from_rect(&rr, &r, op.radius);
            gtk_snapshot_push_rounded_clip(snapshot, &rr);
            gtk_snapshot_append_color(snapshot, &rgba, &r);
            gtk_snapshot_pop(snapshot);
            break;
        }
        case lr::CanvasDrawOp::Kind::Border: {
            GskRoundedRect rr;
            graphene_rect_t r = GRAPHENE_RECT_INIT(op.x, op.y, op.w, op.h);
            gsk_rounded_rect_init_from_rect(&rr, &r, 0.0f);
            float widths[4] = {op.width, op.width, op.width, op.width};
            GdkRGBA cols[4] = {rgba, rgba, rgba, rgba};
            gtk_snapshot_append_border(snapshot, &rr, widths, cols);
            break;
        }
        case lr::CanvasDrawOp::Kind::Line: {
            float minx = std::min(op.x, op.x2) - op.width;
            float miny = std::min(op.y, op.y2) - op.width;
            float maxx = std::max(op.x, op.x2) + op.width;
            float maxy = std::max(op.y, op.y2) + op.width;
            graphene_rect_t bounds = GRAPHENE_RECT_INIT(minx, miny, std::max(1.0f, maxx - minx), std::max(1.0f, maxy - miny));
            cairo_t *cr = gtk_snapshot_append_cairo(snapshot, &bounds);
            cairo_set_source_rgba(cr, rgba.red, rgba.green, rgba.blue, rgba.alpha);
            cairo_set_line_width(cr, op.width);
            cairo_move_to(cr, op.x, op.y);
            cairo_line_to(cr, op.x2, op.y2);
            cairo_stroke(cr);
            cairo_destroy(cr);
            break;
        }
        case lr::CanvasDrawOp::Kind::Text: {
            PangoLayout *layout = gtk_widget_create_pango_layout(widget, "");
            PangoFontDescription *fd = pango_font_description_new();
            pango_font_description_set_family(fd, op.font.empty() ? "Google Sans, IBM Plex Sans, sans-serif" : op.font.c_str());
            pango_font_description_set_absolute_size(fd, op.font_size * PANGO_SCALE);
            if (op.bold) pango_font_description_set_weight(fd, PANGO_WEIGHT_MEDIUM);
            pango_layout_set_font_description(layout, fd);
            pango_font_description_free(fd);

            if (op.markup) {
                pango_layout_set_markup(layout, op.text.c_str(), -1);
            } else {
                pango_layout_set_text(layout, op.text.c_str(), -1);
            }

            float draw_x = op.x;
            if (op.align != 0) {
                int lw = 0, lh = 0;
                pango_layout_get_pixel_size(layout, &lw, &lh);
                if (op.align == 1) draw_x = op.x - lw * 0.5f;
                else if (op.align == 2) draw_x = op.x - static_cast<float>(lw);
            }

            gtk_snapshot_save(snapshot);
            graphene_point_t pt = GRAPHENE_POINT_INIT(draw_x, op.y);
            gtk_snapshot_translate(snapshot, &pt);
            gtk_snapshot_append_layout(snapshot, layout, &rgba);
            gtk_snapshot_restore(snapshot);
            g_object_unref(layout);
            break;
        }
        case lr::CanvasDrawOp::Kind::Image: {
            if (GdkTexture *tex = lr::App::instance().get_texture(op.tex_id)) {
                graphene_rect_t r = GRAPHENE_RECT_INIT(op.x, op.y, op.w, op.h);
                gtk_snapshot_append_texture(snapshot, tex, &r);
            }
            break;
        }
        }
    }
}

static void lr_canvas_view_size_allocate(GtkWidget *widget, int width, int height, int baseline) {
    GTK_WIDGET_CLASS(lr_canvas_view_parent_class)->size_allocate(widget, width, height, baseline);
    auto *self = LR_CANVAS_VIEW(widget);
    if (auto buf = lr::App::instance().get_buffer(self->impl->buf_id)) {
        bool changed = (buf->canvas_w != width || buf->canvas_h != height);
        buf->canvas_w = width;
        buf->canvas_h = height;
        if (changed && width > 10 && height > 10) {
            lr::BufId bid = buf->id;
            lr::WorkerPool::post_main([bid, width, height]() {
                auto &vm = lr::JanetVm::instance();
                if (!vm.env()) return;
                Janet fn = janet_wrap_nil();
                if (janet_resolve(vm.env(), janet_csymbol("hook/run"), &fn) != JANET_BINDING_NONE &&
                    janet_checktype(fn, JANET_FUNCTION)) {
                    Janet argv[4] = {
                        janet_ckeywordv("on-canvas-resize"),
                        lr::jhelp::make_id(bid),
                        janet_wrap_number(width),
                        janet_wrap_number(height),
                    };
                    vm.pcall(janet_unwrap_function(fn), 4, argv);
                }
            });
        }
    }
}

static std::unordered_set<LispReadCanvasView *> g_live_canvas_views;

static void lr_canvas_view_finalize(GObject *obj) {
    g_live_canvas_views.erase(LR_CANVAS_VIEW(obj));
    auto *self = LR_CANVAS_VIEW(obj);
    delete self->impl;
    self->impl = nullptr;
    G_OBJECT_CLASS(lr_canvas_view_parent_class)->finalize(obj);
}

static void lr_canvas_view_class_init(LispReadCanvasViewClass *klass) {
    G_OBJECT_CLASS(klass)->finalize = lr_canvas_view_finalize;
    GtkWidgetClass *wclass = GTK_WIDGET_CLASS(klass);
    wclass->snapshot = lr_canvas_view_snapshot;
    wclass->size_allocate = lr_canvas_view_size_allocate;
}

static void lr_canvas_view_init(LispReadCanvasView *self) {
    self->impl = new lr::CanvasViewImpl();
    self->impl->widget = self;

    GtkWidget *w = GTK_WIDGET(self);
    gtk_widget_set_hexpand(w, TRUE);
    gtk_widget_set_vexpand(w, TRUE);
    gtk_widget_set_focusable(w, TRUE);
    gtk_widget_set_overflow(w, GTK_OVERFLOW_HIDDEN);

    GtkGesture *click = gtk_gesture_click_new();
    g_signal_connect(click, "pressed", G_CALLBACK(lr::on_canvas_click), self->impl);
    gtk_widget_add_controller(w, GTK_EVENT_CONTROLLER(click));

    GtkEventController *motion = gtk_event_controller_motion_new();
    g_signal_connect(motion, "motion", G_CALLBACK(lr::on_canvas_hover), self->impl);
    gtk_widget_add_controller(w, motion);
}

namespace lr {

GtkWidget *lr_canvas_view_new(BufId buf_id, PaneId pane_id) {
    auto *view = LR_CANVAS_VIEW(g_object_new(LR_TYPE_CANVAS_VIEW, nullptr));
    view->impl->buf_id = buf_id;
    view->impl->pane_id = pane_id;
    g_live_canvas_views.insert(view);
    return GTK_WIDGET(view);
}

void lr_canvas_view_invalidate(LispReadCanvasView *view) {
    if (view && GTK_IS_WIDGET(view)) {
        gtk_widget_queue_draw(GTK_WIDGET(view));
    }
}

void lr_canvas_view_invalidate_all() {
    for (auto *view : g_live_canvas_views) {
        if (GTK_IS_WIDGET(view)) gtk_widget_queue_draw(GTK_WIDGET(view));
    }
}

} // namespace lr
