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
              int max_w = 440,
              bool is_markup = false);
    void hide();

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
    double anchor_x_ = 24.0;
    double anchor_y_ = 24.0;
    double anchor_w_ = 0.0;
    double anchor_h_ = 0.0;
    int max_w_ = 440;
};

} // namespace lr
