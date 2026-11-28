#pragma once

#include "core/types.hpp"

#include <gtk/gtk.h>

#include <string>

namespace lr {

class AnchoredPopover {
public:
    explicit AnchoredPopover(GtkOverlay *parent_overlay);
    ~AnchoredPopover() = default;

    GtkWidget *widget() const { return card_; }
    bool is_visible() const { return visible_; }

    void show(double anchor_x,
              double anchor_y,
              double anchor_w,
              double anchor_h,
              const std::string &text,
              TexId tex_id = 0,
              int max_w = 640,
              bool is_markup = false,
              bool center = false);
    void hide();
    void scroll_by(double dy);
    double scroll_value() const;
    void current_rect(int &x, int &y, int &w, int &h) const;
    int max_width() const { return max_w_; }
    bool is_selectable() const;

    // Called from GtkOverlay::get-child-position
    bool compute_position(GtkOverlay *overlay, GdkRectangle *alloc);

private:
    GtkOverlay *parent_overlay_ = nullptr;
    GtkWidget *card_ = nullptr;
    GtkWidget *vbox_ = nullptr;
    GtkWidget *picture_ = nullptr;
    GtkWidget *scroll_ = nullptr;
    GtkWidget *label_ = nullptr;

    bool visible_ = false;
    bool center_ = false;
    double follow_start_x_ = -1.0;
    double follow_start_y_ = -1.0;
    double mouse_x_ = 0.0;
    double mouse_y_ = 0.0;
    double anchor_x_ = 24.0;
    double anchor_y_ = 24.0;
    double anchor_w_ = 0.0;
    double anchor_h_ = 0.0;
    int rect_x_ = 0;
    int rect_y_ = 0;
    int rect_w_ = 0;
    int rect_h_ = 0;
    int max_w_ = 640;
};

} // namespace lr
