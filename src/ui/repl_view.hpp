#pragma once

#include "core/types.hpp"

#include <gtk/gtk.h>

G_BEGIN_DECLS

#define LR_TYPE_REPL_VIEW (lr_repl_view_get_type())
G_DECLARE_FINAL_TYPE(LispReadReplView, lr_repl_view, LR, REPL_VIEW, GtkWidget)

G_END_DECLS

namespace lr {

GtkWidget *lr_repl_view_new(BufId buf_id, PaneId pane_id);

GtkWidget *lr_repl_view_entry(GtkWidget *view);
GtkWidget *lr_repl_view_scroll(GtkWidget *view);
GtkWidget *lr_repl_view_text_view(GtkWidget *view);

} // namespace lr
