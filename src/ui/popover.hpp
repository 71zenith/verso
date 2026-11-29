#pragma once

#include "core/types.hpp"

#include <gtk/gtk.h>

#include <string>

namespace lr {

// Layout values from Janet (ui/popover/show); C++ only applies them.
struct PopoverLayoutOpts {
    int min_card_w = 320;
    int min_card_h = 48;
    int width_limit_min = 420;
    int width_limit_max = 960;
};

// AnchoredPopover is a transient, non-interactive readout: its text label is
// intentionally always non-selectable, and scrolling/keyboard handling is owned
// by the engine (see scroll_by()). The ui/popover/show binding exposes no
// ":selectable" option, and this class has no is_selectable() accessor — callers
// must not assume the text can be selected or copied.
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
              bool center = false,
              const PopoverLayoutOpts &layout = {});
    void hide();
    void scroll_by(double dy);
    double scroll_value() const;
    void current_rect(int &x, int &y, int &w, int &h) const;
    int max_width() const { return max_w_; }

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
    double anchor_x_ = 24.0;
    double anchor_y_ = 24.0;
    double anchor_w_ = 0.0;
    double anchor_h_ = 0.0;
    int rect_x_ = 0;
    int rect_y_ = 0;
    int rect_w_ = 0;
    int rect_h_ = 0;
    int max_w_ = 640;
    PopoverLayoutOpts layout_;
};

} // namespace lr
