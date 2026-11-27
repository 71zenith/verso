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
    gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(scroll_), 340);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(scroll_), TRUE);

    label_ = gtk_label_new("");
    gtk_label_set_wrap(GTK_LABEL(label_), TRUE);
    gtk_label_set_wrap_mode(GTK_LABEL(label_), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_xalign(GTK_LABEL(label_), 0.0f);
    gtk_label_set_selectable(GTK_LABEL(label_), TRUE);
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
                           bool is_markup) {
    anchor_x_ = anchor_x;
    anchor_y_ = anchor_y;
    anchor_w_ = anchor_w;
    anchor_h_ = anchor_h;
    max_w_ = std::clamp(max_w, 220, 760);

    gtk_widget_set_size_request(card_, std::min(max_w_, 260), -1);
    gtk_label_set_max_width_chars(GTK_LABEL(label_), std::max(24, (max_w_ - 44) / 8));

    if (tex_id != 0) {
        if (GdkTexture *tex = App::instance().get_texture(tex_id)) {
            int tw = gdk_texture_get_width(tex);
            int th = gdk_texture_get_height(tex);
            int disp_w = std::min(tw, std::max(120, max_w_ - 44));
            int disp_h = tw > 0 ? std::min(280, static_cast<int>(std::round(static_cast<double>(th) * disp_w / tw))) : 120;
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
    gtk_widget_set_visible(card_, FALSE);
    gtk_picture_set_paintable(GTK_PICTURE(picture_), nullptr);
}

bool AnchoredPopover::compute_position(GtkOverlay *overlay, GdkRectangle *alloc) {
    if (!visible_ || !alloc) return false;
    int ow = gtk_widget_get_width(GTK_WIDGET(overlay));
    int oh = gtk_widget_get_height(GTK_WIDGET(overlay));

    GtkRequisition min_req{}, nat_req{};
    gtk_widget_get_preferred_size(card_, &min_req, &nat_req);
    int cw = std::clamp(nat_req.width > 0 ? nat_req.width : max_w_, 220, std::max(220, std::min(max_w_, ow - 24)));
    int ch = std::clamp(nat_req.height > 0 ? nat_req.height : 120, 48, std::max(80, oh - 48));

    int px = static_cast<int>(std::round(anchor_x_));
    if (px + cw > ow - 12) {
        px = std::max(12, ow - cw - 12);
    }
    if (px < 12) px = 12;

    // Prefer placing below anchor; flip above if insufficient room below
    int below_y = static_cast<int>(std::round(anchor_y_ + anchor_h_ + 8.0));
    int above_y = static_cast<int>(std::round(anchor_y_ - ch - 8.0));
    int py = below_y;
    if (below_y + ch > oh - 28 && above_y >= 28) {
        py = above_y;
    } else if (below_y + ch > oh - 28) {
        py = std::max(28, oh - ch - 28);
    }

    alloc->x = px;
    alloc->y = py;
    alloc->width = cw;
    alloc->height = ch;
    return true;
}

} // namespace lr
