#include "ui/popover.hpp"
#include "ui/app.hpp"

#include <algorithm>
#include <cmath>

namespace lr {

AnchoredPopover::AnchoredPopover(GtkOverlay *parent_overlay) : parent_overlay_(parent_overlay) {
    card_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
    gtk_widget_add_css_class(card_, "lr-popover-card");
    gtk_widget_set_visible(card_, FALSE);
    gtk_widget_set_halign(card_, GTK_ALIGN_START);
    gtk_widget_set_valign(card_, GTK_ALIGN_START);

    vbox_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_box_append(GTK_BOX(card_), vbox_);

    picture_ = gtk_picture_new();
    gtk_picture_set_content_fit(GTK_PICTURE(picture_), GTK_CONTENT_FIT_CONTAIN);
    gtk_picture_set_can_shrink(GTK_PICTURE(picture_), TRUE);
    gtk_widget_set_visible(picture_, FALSE);
    gtk_box_append(GTK_BOX(vbox_), picture_);

    scroll_ = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll_), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(scroll_), 380);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(scroll_), TRUE);

    label_ = gtk_label_new("");
    gtk_label_set_wrap(GTK_LABEL(label_), TRUE);
    gtk_label_set_wrap_mode(GTK_LABEL(label_), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_xalign(GTK_LABEL(label_), 0.0f);
    gtk_label_set_yalign(GTK_LABEL(label_), 0.0f);
    gtk_label_set_selectable(GTK_LABEL(label_), FALSE);
    gtk_widget_set_can_focus(label_, FALSE);
    gtk_widget_add_css_class(label_, "lr-popover-text");
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll_), label_);
    gtk_box_append(GTK_BOX(vbox_), scroll_);

    gtk_overlay_add_overlay(parent_overlay_, card_);
}

void AnchoredPopover::show(double anchor_x,
                           double anchor_y,
                           double anchor_w,
                           double anchor_h,
                           const std::string &text,
                           TexId tex_id,
                           int max_w,
                           bool is_markup,
                           bool center,
                           const PopoverLayoutOpts &layout) {
    anchor_x_ = anchor_x;
    anchor_y_ = anchor_y;
    anchor_w_ = anchor_w;
    anchor_h_ = anchor_h;
    layout_ = layout;
    // Bounds come from Janet; only keep them positive and ordered so the clamp is well-defined.
    int lim_lo = std::max(1, layout_.width_limit_min);
    int lim_hi = std::max(lim_lo, layout_.width_limit_max);
    max_w_ = std::clamp(max_w, lim_lo, lim_hi);
    center_ = center;

    gtk_widget_set_size_request(card_, std::min(max_w_, 460), -1);
    gtk_label_set_max_width_chars(GTK_LABEL(label_), std::clamp((max_w_ - 36) / 7, 48, 120));

    if (tex_id != 0) {
        if (GdkTexture *tex = App::instance().get_texture(tex_id)) {
            int tw = gdk_texture_get_width(tex);
            int th = gdk_texture_get_height(tex);
            int disp_w = std::min(tw, std::max(180, max_w_ - 44));
            int disp_h = tw > 0 ? std::min(320, static_cast<int>(std::round(static_cast<double>(th) * disp_w / tw))) : 140;
            gtk_widget_set_size_request(picture_, disp_w, std::max(40, disp_h));
            gtk_picture_set_paintable(GTK_PICTURE(picture_), GDK_PAINTABLE(tex));
            gtk_widget_set_visible(picture_, TRUE);
        } else {
            gtk_picture_set_paintable(GTK_PICTURE(picture_), nullptr);
            gtk_widget_set_visible(picture_, FALSE);
        }
    } else {
        gtk_picture_set_paintable(GTK_PICTURE(picture_), nullptr);
        gtk_widget_set_visible(picture_, FALSE);
    }

    if (!text.empty()) {
        if (is_markup) {
            gtk_label_set_markup(GTK_LABEL(label_), text.c_str());
        } else {
            gtk_label_set_text(GTK_LABEL(label_), text.c_str());
        }
        gtk_widget_set_visible(scroll_, TRUE);
        if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_))) {
            gtk_adjustment_set_value(vadj, 0.0);
        }
    } else {
        gtk_label_set_text(GTK_LABEL(label_), "");
        gtk_widget_set_visible(scroll_, FALSE);
    }

    visible_ = true;
    gtk_widget_set_visible(card_, TRUE);
    gtk_widget_queue_allocate(GTK_WIDGET(parent_overlay_));
}

void AnchoredPopover::hide() {
    if (!visible_) return;
    visible_ = false;
    rect_x_ = rect_y_ = rect_w_ = rect_h_ = 0;
    gtk_widget_set_visible(card_, FALSE);
    gtk_picture_set_paintable(GTK_PICTURE(picture_), nullptr);
}

void AnchoredPopover::scroll_by(double dy) {
    if (!visible_ || !scroll_ || !gtk_widget_get_visible(scroll_)) return;
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_))) {
        double lower = gtk_adjustment_get_lower(vadj);
        double upper = gtk_adjustment_get_upper(vadj);
        double page = gtk_adjustment_get_page_size(vadj);
        double max_val = std::max(lower, upper - page);
        double next = std::clamp(gtk_adjustment_get_value(vadj) + dy, lower, max_val);
        gtk_adjustment_set_value(vadj, next);
    }
}

double AnchoredPopover::scroll_value() const {
    if (!scroll_) return 0.0;
    if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll_))) {
        return gtk_adjustment_get_value(vadj);
    }
    return 0.0;
}

void AnchoredPopover::current_rect(int &x, int &y, int &w, int &h) const {
    x = rect_x_;
    y = rect_y_;
    w = rect_w_;
    h = rect_h_;
}

bool AnchoredPopover::is_selectable() const {
    return label_ && gtk_label_get_selectable(GTK_LABEL(label_)) == TRUE;
}

bool AnchoredPopover::compute_position(GtkOverlay *overlay, GdkRectangle *alloc) {
    if (!visible_ || !alloc) return false;
    int ow = gtk_widget_get_width(GTK_WIDGET(overlay));
    int oh = gtk_widget_get_height(GTK_WIDGET(overlay));

    GtkRequisition min_req{}, nat_req{};
    gtk_widget_get_preferred_size(card_, &min_req, &nat_req);
    // Min card dims come from Janet; only the 24px edge margin is engine-side.
    int min_cw = std::max(1, layout_.min_card_w);
    int min_ch = std::max(1, layout_.min_card_h);
    int avail_w = std::max(min_cw, std::min(max_w_, ow - 24));
    int avail_h = std::max(min_ch, oh - 48);
    int cw = std::clamp(nat_req.width > 0 ? nat_req.width : max_w_, min_cw, std::max(min_cw, avail_w));
    int ch = std::clamp(nat_req.height > 0 ? nat_req.height : 120, min_ch, avail_h);

    int px = 12;
    int py = 28;
    if (center_) {
        // Normal lookups (no word at point) are centered and never touch the pointer.
        px = (ow - cw) / 2;
        py = (oh - ch) / 2;
    } else {
        double center_ax = anchor_x_ + (anchor_w_ * 0.5);
        px = static_cast<int>(std::round(center_ax - std::min(cw * 0.25, 140.0)));
        if (px + cw > ow - 12) px = std::max(12, ow - cw - 12);
        if (px < 12) px = 12;

        // Point lookups follow the word, not the mouse: below it when space allows.
        int below_y = static_cast<int>(std::round(anchor_y_ + anchor_h_ + 8.0));
        int above_y = static_cast<int>(std::round(anchor_y_ - ch - 8.0));
        if (below_y + ch <= oh - 28) {
            py = below_y;
        } else if (above_y >= 28) {
            py = above_y;
        } else {
            py = std::clamp(below_y, 28, std::max(28, oh - ch - 28));
        }
    }

    px = std::clamp(px, 12, std::max(12, ow - cw - 12));
    py = std::clamp(py, 16, std::max(16, oh - ch - 24));

    rect_x_ = px;
    rect_y_ = py;
    rect_w_ = cw;
    rect_h_ = ch;
    alloc->x = px;
    alloc->y = py;
    alloc->width = cw;
    alloc->height = ch;
    return true;
}

} // namespace lr
