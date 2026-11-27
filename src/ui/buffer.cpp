#include "ui/buffer.hpp"
#include "janet/helpers.hpp"
#include "ui/list_view.hpp"

namespace lr {

BufferModel::~BufferModel() {
    if (list_store) {
        g_object_unref(list_store);
        list_store = nullptr;
    }
    if (text_buffer) {
        g_object_unref(text_buffer);
        text_buffer = nullptr;
    }
}

namespace {

RgbaColor parse_color_or(Janet v, RgbaColor fallback) {
    if (janet_checktype(v, JANET_STRING) || janet_checktype(v, JANET_KEYWORD)) {
        RgbaColor c;
        if (parse_hex_color(jhelp::to_std_string(v), c)) return c;
    }
    return fallback;
}

float num_at(const Janet *items, int32_t len, int32_t idx, float def = 0.0f) {
    if (idx < len && janet_checktype(items[idx], JANET_NUMBER)) {
        return static_cast<float>(janet_unwrap_number(items[idx]));
    }
    return def;
}

} // namespace

std::vector<CanvasDrawOp> parse_canvas_ops(Janet arr_or_tuple) {
    std::vector<CanvasDrawOp> ops;
    const Janet *list_items = nullptr;
    int32_t list_len = 0;
    if (!janet_indexed_view(arr_or_tuple, &list_items, &list_len)) return ops;

    ops.reserve(static_cast<size_t>(list_len));
    for (int32_t i = 0; i < list_len; ++i) {
        const Janet *op_items = nullptr;
        int32_t op_len = 0;
        if (!janet_indexed_view(list_items[i], &op_items, &op_len) || op_len < 1) continue;
        std::string kind = jhelp::to_std_string(op_items[0]);

        CanvasDrawOp op;
        if (kind == "clear") {
            op.kind = CanvasDrawOp::Kind::Clear;
            op.color = op_len >= 2 ? parse_color_or(op_items[1], {0.0706f, 0.0706f, 0.0706f, 1.0f})
                                   : RgbaColor{0.0706f, 0.0706f, 0.0706f, 1.0f};
        } else if (kind == "rect") {
            op.kind = CanvasDrawOp::Kind::Rect;
            op.x = num_at(op_items, op_len, 1);
            op.y = num_at(op_items, op_len, 2);
            op.w = num_at(op_items, op_len, 3);
            op.h = num_at(op_items, op_len, 4);
            op.color = op_len >= 6 ? parse_color_or(op_items[5], {0.18f, 0.18f, 0.18f, 1.0f})
                                   : RgbaColor{0.18f, 0.18f, 0.18f, 1.0f};
        } else if (kind == "rounded-rect") {
            op.kind = CanvasDrawOp::Kind::RoundedRect;
            op.x = num_at(op_items, op_len, 1);
            op.y = num_at(op_items, op_len, 2);
            op.w = num_at(op_items, op_len, 3);
            op.h = num_at(op_items, op_len, 4);
            op.radius = 0.0f; // strictly sharp 90deg corners everywhere
            op.color = op_len >= 7 ? parse_color_or(op_items[6], {0.18f, 0.18f, 0.18f, 1.0f})
                                   : RgbaColor{0.18f, 0.18f, 0.18f, 1.0f};
        } else if (kind == "border") {
            op.kind = CanvasDrawOp::Kind::Border;
            op.x = num_at(op_items, op_len, 1);
            op.y = num_at(op_items, op_len, 2);
            op.w = num_at(op_items, op_len, 3);
            op.h = num_at(op_items, op_len, 4);
            op.width = num_at(op_items, op_len, 5, 1.0f);
            op.color = op_len >= 7 ? parse_color_or(op_items[6], {0.165f, 0.165f, 0.165f, 1.0f})
                                   : RgbaColor{0.165f, 0.165f, 0.165f, 1.0f};
        } else if (kind == "line") {
            op.kind = CanvasDrawOp::Kind::Line;
            op.x = num_at(op_items, op_len, 1);
            op.y = num_at(op_items, op_len, 2);
            op.x2 = num_at(op_items, op_len, 3);
            op.y2 = num_at(op_items, op_len, 4);
            op.width = num_at(op_items, op_len, 5, 1.0f);
            op.color = op_len >= 7 ? parse_color_or(op_items[6], {0.53f, 0.53f, 0.53f, 1.0f})
                                   : RgbaColor{0.53f, 0.53f, 0.53f, 1.0f};
        } else if (kind == "text") {
            op.kind = CanvasDrawOp::Kind::Text;
            op.x = num_at(op_items, op_len, 1);
            op.y = num_at(op_items, op_len, 2);
            op.text = op_len >= 4 ? jhelp::to_std_string(op_items[3]) : "";
            op.color = {0.9176f, 0.9176f, 0.9176f, 1.0f};
            if (op_len >= 5) {
                if (janet_checktype(op_items[4], JANET_TABLE) || janet_checktype(op_items[4], JANET_STRUCT)) {
                    if (auto col = jhelp::opt_string_field(op_items[4], "color")) {
                        parse_hex_color(*col, op.color);
                    }
                    if (auto sz = jhelp::opt_number_field(op_items[4], "size")) {
                        op.font_size = static_cast<float>(*sz);
                    }
                    if (auto f = jhelp::opt_string_field(op_items[4], "font")) {
                        op.font = *f;
                    }
                    if (auto b = jhelp::opt_bool_field(op_items[4], "bold")) {
                        op.bold = *b;
                    }
                    if (auto mk = jhelp::opt_bool_field(op_items[4], "markup")) {
                        op.markup = *mk;
                    }
                    if (auto al = jhelp::opt_string_field(op_items[4], "align")) {
                        if (*al == "center") op.align = 1;
                        else if (*al == "right") op.align = 2;
                    }
                } else {
                    op.color = parse_color_or(op_items[4], op.color);
                }
            }
        } else if (kind == "image") {
            op.kind = CanvasDrawOp::Kind::Image;
            op.x = num_at(op_items, op_len, 1);
            op.y = num_at(op_items, op_len, 2);
            op.w = num_at(op_items, op_len, 3);
            op.h = num_at(op_items, op_len, 4);
            if (op_len >= 6 && janet_checktype(op_items[5], JANET_NUMBER)) {
                op.tex_id = static_cast<TexId>(janet_unwrap_number(op_items[5]));
            }
        } else {
            continue;
        }
        ops.push_back(std::move(op));
    }
    return ops;
}

std::vector<PageLayerOp> parse_page_layer_ops(Janet arr_or_tuple) {
    std::vector<PageLayerOp> ops;
    const Janet *list_items = nullptr;
    int32_t list_len = 0;
    if (!janet_indexed_view(arr_or_tuple, &list_items, &list_len)) return ops;

    ops.reserve(static_cast<size_t>(list_len));
    for (int32_t i = 0; i < list_len; ++i) {
        const Janet *op_items = nullptr;
        int32_t op_len = 0;
        if (!janet_indexed_view(list_items[i], &op_items, &op_len) || op_len < 2) continue;
        std::string kind = jhelp::to_std_string(op_items[0]);

        PageLayerOp op;
        op.page = static_cast<int>(num_at(op_items, op_len, 1, 1.0f));
        if (kind == "rect") {
            op.kind = PageLayerOp::Kind::Rect;
            op.x = num_at(op_items, op_len, 2);
            op.y = num_at(op_items, op_len, 3);
            op.w = num_at(op_items, op_len, 4);
            op.h = num_at(op_items, op_len, 5);
            op.color = op_len >= 7 ? parse_color_or(op_items[6], {0.9f, 0.85f, 0.3f, 0.32f})
                                   : RgbaColor{0.9f, 0.85f, 0.3f, 0.32f};
        } else if (kind == "border") {
            op.kind = PageLayerOp::Kind::Border;
            op.x = num_at(op_items, op_len, 2);
            op.y = num_at(op_items, op_len, 3);
            op.w = num_at(op_items, op_len, 4);
            op.h = num_at(op_items, op_len, 5);
            op.line_width = num_at(op_items, op_len, 6, 1.5f);
            op.color = op_len >= 8 ? parse_color_or(op_items[7], {0.92f, 0.92f, 0.92f, 0.85f})
                                   : RgbaColor{0.92f, 0.92f, 0.92f, 0.85f};
        } else if (kind == "text" || kind == "label") {
            op.kind = PageLayerOp::Kind::Text;
            op.x = num_at(op_items, op_len, 2);
            op.y = num_at(op_items, op_len, 3);
            op.text = op_len >= 5 ? jhelp::to_std_string(op_items[4]) : "";
            op.color = op_len >= 6 ? parse_color_or(op_items[5], {1.0f, 1.0f, 1.0f, 1.0f})
                                   : RgbaColor{1.0f, 1.0f, 1.0f, 1.0f};
            op.font_size = num_at(op_items, op_len, 6, 11.0f);
            op.bg_color = op_len >= 8 ? parse_color_or(op_items[7], {0.094f, 0.094f, 0.094f, 0.96f})
                                      : RgbaColor{0.094f, 0.094f, 0.094f, 0.96f};
            op.border_color = op_len >= 9 ? parse_color_or(op_items[8], {0.3725f, 0.6863f, 1.0f, 1.0f})
                                          : RgbaColor{0.3725f, 0.6863f, 1.0f, 1.0f};
            op.has_bg = true;
        } else {
            continue;
        }
        ops.push_back(std::move(op));
    }
    return ops;
}

} // namespace lr
