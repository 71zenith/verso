#pragma once

#include "core/types.hpp"
#include "doc/doc_backend.hpp"
#include "janet/vm.hpp"

#include <gtk/gtk.h>

#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace lr {

enum class BufType {
    Document,
    Canvas,
    List,
    Grid,
    Text,
    Repl,
};

enum class DocRecolorMode {
    None,
    Dark,
    Sepia,
};

struct PageLayerOp {
    enum class Kind { Rect, Text, Border };
    Kind kind = Kind::Rect;
    int page = 1; // 1-based
    float x = 0, y = 0, w = 0, h = 0;
    float line_width = 1.0f;
    RgbaColor color{};
    RgbaColor bg_color{0.094f, 0.094f, 0.094f, 0.96f};
    RgbaColor border_color{1.0f, 0.6863f, 0.0f, 1.0f};
    bool has_bg = true;
    std::string text;
    float font_size = 11.0f;
};

struct CanvasDrawOp {
    enum class Kind { Clear, Rect, RoundedRect, Border, Line, Text, Image };
    Kind kind = Kind::Rect;
    float x = 0, y = 0, w = 0, h = 0;
    float x2 = 0, y2 = 0;
    float radius = 0.0f;
    float width = 1.0f;
    RgbaColor color{};
    std::string text;
    std::string font;
    float font_size = 13.0f;
    bool bold = false;
    bool markup = false;
    int align = 0; // 0 = left, 1 = center, 2 = right
    TexId tex_id = 0;
};

struct BufferModel {
    BufId id = 0;
    BufType type = BufType::Text;
    std::string title;
    std::string canonical_path;
    bool internal = false;
    JanetRoot keymap;

    // :document state
    std::shared_ptr<IDocBackend> doc;
    DocRecolorMode doc_recolor = DocRecolorMode::None;
    RgbaColor recolor_bg{0.0706f, 0.0706f, 0.0706f, 1.0f};
    RgbaColor recolor_fg{0.9333f, 0.9333f, 0.9333f, 1.0f};
    float recolor_contrast = 1.0f;
    double default_zoom = 1.0;
    int default_page = 1;
    std::unordered_map<std::string, std::vector<PageLayerOp>> page_layers;

    // :canvas state
    std::vector<CanvasDrawOp> canvas_ops;
    JanetRoot canvas_on_click;
    JanetRoot canvas_on_hover;
    int canvas_w = 800;
    int canvas_h = 600;

    // :list / :grid state
    GListStore *list_store = nullptr;
    bool list_sectioned = false;
    int grid_cols = 4;
    int thumb_h = 200;
    JanetRoot list_on_activate;
    JanetRoot list_on_select;

    // :text state
    GtkTextBuffer *text_buffer = nullptr;

    std::vector<PaneId> attached_panes;

    ~BufferModel();
};

std::vector<CanvasDrawOp> parse_canvas_ops(Janet arr_or_tuple);
std::vector<PageLayerOp> parse_page_layer_ops(Janet arr_or_tuple);

} // namespace lr
