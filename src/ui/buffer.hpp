#pragma once

#include "core/types.hpp"
#include "doc/doc_backend.hpp"
#include "janet/vm.hpp"
#include "ui/editor.hpp"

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
    enum class Kind {
        Clear, Rect, RoundedRect, Border, Line, Text, Image,
        ImageRegion, // sub-rectangle of a texture -> destination rectangle
        CircleClip,  // push a circular clip for subsequent ops
        Pop,         // pop the most recent circle clip (implicit pops at end)
    };
    Kind kind = Kind::Rect;
    float x = 0, y = 0, w = 0, h = 0;
    float x2 = 0, y2 = 0;
    float radius = 0.0f;
    // Source rectangle in texture coordinates for ImageRegion. Zero w/h means
    // "use the whole texture" (resolved against the texture at draw time).
    float sx = 0, sy = 0, sw = 0, sh = 0;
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

    std::shared_ptr<IDocBackend> doc;
    DocRecolorMode doc_recolor = DocRecolorMode::None;
    RgbaColor recolor_bg{0.0706f, 0.0706f, 0.0706f, 1.0f};
    RgbaColor recolor_fg{0.9333f, 0.9333f, 0.9333f, 1.0f};
    float recolor_contrast = 1.0f;
    double default_zoom = 1.0;
    int default_page = 1;
    std::unordered_map<std::string, std::vector<PageLayerOp>> page_layers;

    std::vector<CanvasDrawOp> canvas_ops;
    int canvas_w = 800;
    int canvas_h = 600;

    GListStore *list_store = nullptr;
    bool list_sectioned = false;
    int grid_cols = 4;
    int thumb_h = 200;
    JanetRoot list_on_activate;
    JanetRoot list_on_select;

    GtkTextBuffer *text_buffer = nullptr;

    // :repl buffers own their transcript and their input editor. Both are
    // created lazily; a buffer can exist before its pane is built.
    GtkTextBuffer *repl_output = nullptr;
    EditorModel editor;

    std::vector<PaneId> attached_panes;

    ~BufferModel();
};

std::vector<CanvasDrawOp> parse_canvas_ops(Janet arr_or_tuple);
std::vector<PageLayerOp> parse_page_layer_ops(Janet arr_or_tuple);

} // namespace lr
