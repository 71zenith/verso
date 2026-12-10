#pragma once

#include "core/types.hpp"
#include "janet/vm.hpp"

#include <gtk/gtk.h>

#include <string>

G_BEGIN_DECLS

#define LR_TYPE_LIST_ITEM (lr_list_item_get_type())
G_DECLARE_FINAL_TYPE(LispReadListItem, lr_list_item, LR, LIST_ITEM, GObject)

#define LR_TYPE_LIST_VIEW (lr_list_view_get_type())
G_DECLARE_FINAL_TYPE(LispReadListView, lr_list_view, LR, LIST_VIEW, GtkBox)

G_END_DECLS

namespace lr {

LispReadListItem *lr_list_item_new(const std::string &id,
                                   const std::string &title,
                                   const std::string &sub,
                                   const std::string &meta,
                                   const std::string &thumb_path,
                                   double progress,
                                   Janet raw_item,
                                   const std::string &section = "");
Janet lr_list_item_raw(LispReadListItem *item);

GtkWidget *lr_list_view_new(BufId buf_id, PaneId pane_id = 0);
void lr_list_view_set_pane(LispReadListView *view, PaneId pane_id);
void lr_list_view_move_selection(LispReadListView *view, int delta);
void lr_list_view_move_selection_2d(LispReadListView *view, int dx, int dy);
void lr_list_view_select_index(LispReadListView *view, int index);
// Synchronous selected flat index, or -1 when nothing is selected. Works for
// GtkListView, GtkGridView and the sectioned FlowBox layout.
int lr_list_view_current_selection(const LispReadListView *view);
void lr_list_view_scroll_page(LispReadListView *view, double pages);
void lr_list_view_jump_section(LispReadListView *view, int delta);
void lr_list_view_activate_selected(LispReadListView *view);

} // namespace lr
