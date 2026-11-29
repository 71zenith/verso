#pragma once

#include "core/types.hpp"

#include <gtk/gtk.h>

G_BEGIN_DECLS

#define LR_TYPE_CANVAS_VIEW (lr_canvas_view_get_type())
G_DECLARE_FINAL_TYPE(LispReadCanvasView, lr_canvas_view, LR, CANVAS_VIEW, GtkWidget)

G_END_DECLS

namespace lr {

GtkWidget *lr_canvas_view_new(BufId buf_id, PaneId pane_id);
void lr_canvas_view_invalidate(LispReadCanvasView *view);
void lr_canvas_view_invalidate_all();

} // namespace lr
