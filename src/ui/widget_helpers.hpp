#pragma once

#include "core/types.hpp"

#include <gtk/gtk.h>

#include <algorithm>

namespace lr {

// GtkAdjustment range helpers. All scrolling/clamping in the UI goes through
// these instead of repeating lower/upper/page-size arithmetic at each call site.
inline double adjustment_max_value(GtkAdjustment *adj) {
    return std::max(gtk_adjustment_get_lower(adj),
                    gtk_adjustment_get_upper(adj) - gtk_adjustment_get_page_size(adj));
}

inline void set_adjustment_value_clamped(GtkAdjustment *adj, double value) {
    if (!adj) return;
    gtk_adjustment_set_value(adj, std::clamp(value, gtk_adjustment_get_lower(adj),
                                             adjustment_max_value(adj)));
}

inline void scroll_adjustment_by(GtkAdjustment *adj, double delta) {
    if (adj) set_adjustment_value_clamped(adj, gtk_adjustment_get_value(adj) + delta);
}

inline void scroll_adjustment_to_start(GtkAdjustment *adj) {
    if (adj) gtk_adjustment_set_value(adj, gtk_adjustment_get_lower(adj));
}

// Keep [start, start + extent] (optionally padded) inside the visible page.
inline void ensure_adjustment_visible(GtkAdjustment *adj, double start, double extent,
                                      double margin_before = 0.0, double margin_after = 0.0) {
    if (!adj || gtk_adjustment_get_page_size(adj) <= 1.0) return;
    double value = gtk_adjustment_get_value(adj);
    double page = gtk_adjustment_get_page_size(adj);
    if (start - margin_before < value) {
        set_adjustment_value_clamped(adj, start - margin_before);
    } else if (start + extent + margin_after > value + page) {
        set_adjustment_value_clamped(adj, start + extent + margin_after - page);
    }
}

// Shared progress-bar track/fill drawing (used by list cards; frame.cpp's
// header bar adds its own tick marks on top of the same primitive).
inline void draw_progress_fraction(cairo_t *cr, int width, int height, double fraction,
                                   const RgbaColor &track, const RgbaColor &fill,
                                   double min_fill_width = 1.0) {
    cairo_set_source_rgba(cr, track.r, track.g, track.b, track.a);
    cairo_rectangle(cr, 0, 0, width, height);
    cairo_fill(cr);
    double frac = std::clamp(fraction, 0.0, 1.0);
    if (frac > 0.0) {
        cairo_set_source_rgba(cr, fill.r, fill.g, fill.b, fill.a);
        cairo_rectangle(cr, 0, 0, std::max(min_fill_width, width * frac), height);
        cairo_fill(cr);
    }
}

} // namespace lr
