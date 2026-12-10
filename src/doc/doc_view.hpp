#pragma once

#include "core/types.hpp"
#include "doc/doc_backend.hpp"

#include <gtk/gtk.h>
#include <janet.h>

G_BEGIN_DECLS

#define LR_TYPE_DOC_VIEW (lr_doc_view_get_type())
G_DECLARE_FINAL_TYPE(LispReadDocView, lr_doc_view, LR, DOC_VIEW, GtkWidget)

G_END_DECLS

namespace lr {

enum class FitMode {
    Original,
    FitWidth,
    FitHeight,
    BestFit,
    FitContent,
};

GtkWidget *lr_doc_view_new(BufId buf_id, PaneId pane_id = 0);
void lr_doc_view_set_pane(LispReadDocView *view, PaneId pane_id);
PaneId lr_doc_view_pane(const LispReadDocView *view);
void lr_doc_view_invalidate(LispReadDocView *view);
void lr_doc_view_invalidate_all();
void lr_doc_view_on_reloaded(LispReadDocView *view);
void lr_doc_view_goto(LispReadDocView *view, int page_1b, double y_offset_ratio);
void lr_doc_view_scroll(LispReadDocView *view, double dx, double dy, bool smooth);
void lr_doc_view_set_zoom(LispReadDocView *view, double zoom);
void lr_doc_view_set_zoom_anchored(LispReadDocView *view, double zoom, double anchor_x, double anchor_y);
void lr_doc_view_fit(LispReadDocView *view, FitMode mode);
int lr_doc_view_current_page(LispReadDocView *view);
double lr_doc_view_zoom(LispReadDocView *view);
double lr_doc_view_scroll_y(LispReadDocView *view);
void lr_doc_view_viewport_size(LispReadDocView *view, int *out_w, int *out_h);
bool lr_doc_view_page_rect_to_widget(LispReadDocView *view, int page_1b, const RectF &doc_bbox, graphene_rect_t *out_rect);
void lr_doc_view_simulate_click(LispReadDocView *view, double x, double y, int button = 1, int n_press = 1);
std::vector<int> lr_doc_view_visible_pages(LispReadDocView *view);
bool lr_doc_view_caret_anchor(LispReadDocView *view, int *out_page, int *out_char_idx);
void lr_doc_view_set_magnifier(LispReadDocView *view, bool active);
bool lr_doc_view_magnifier_active(LispReadDocView *view);
void lr_doc_view_set_pointer(LispReadDocView *view, double x, double y);
void lr_doc_view_start_region_select(LispReadDocView *view, Janet callback);
void lr_doc_view_cancel_region_select(LispReadDocView *view);
bool lr_doc_view_region_select_active(LispReadDocView *view);
bool lr_doc_view_simulate_region_drag(LispReadDocView *view, double x0, double y0, double x1, double y1);

} // namespace lr
