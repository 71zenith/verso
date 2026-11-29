#pragma once

#include "core/types.hpp"
#include "janet/helpers.hpp"

namespace lr {

// Single C++ counterpart of Janet's util/valid-css-color. Accepts any Janet
// string-like value (string, keyword, symbol or buffer) holding a hex color,
// with or without a leading '#', in #RGB / #RRGGBB / #RRGGBBAA form. Anything
// else (including nil, numbers and malformed strings) yields `fallback`.
inline RgbaColor parse_color(Janet v, RgbaColor fallback) {
    RgbaColor parsed;
    if (parse_hex_color(jhelp::to_std_string(v), parsed)) return parsed;
    return fallback;
}

inline bool is_color(Janet v) {
    RgbaColor parsed;
    return parse_hex_color(jhelp::to_std_string(v), parsed);
}

} // namespace lr
