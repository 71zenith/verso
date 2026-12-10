#pragma once

#include "core/types.hpp"

#include <gtk/gtk.h>

G_BEGIN_DECLS

#define LR_TYPE_CANVAS_VIEW (lr_canvas_view_get_type())
G_DECLARE_FINAL_TYPE(LispReadCanvasView, lr_canvas_view, LR, CANVAS_VIEW, GtkWidget)

G_END_DECLS

namespace lr {

// Pointer position in canvas-local coordinates, tracked by the view's motion
// controller. `inside` is false until the pointer enters (and after it leaves).
struct CanvasPointerState {
    double x = 0.0;
    double y = 0.0;
    bool inside = false;
};

GtkWidget *lr_canvas_view_new(BufId buf_id, PaneId pane_id = 0);
void lr_canvas_view_set_pane(LispReadCanvasView *view, PaneId pane_id);
void lr_canvas_view_invalidate(LispReadCanvasView *view);
void lr_canvas_view_invalidate_all();

// Main-thread only: reads the state recorded by the GTK motion controller.
CanvasPointerState lr_canvas_view_pointer(const LispReadCanvasView *view);

} // namespace lr
