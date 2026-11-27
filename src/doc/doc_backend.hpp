#pragma once

#include <gdk/gdk.h>

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace lr {

class WorkerPool;

enum class DocKind {
    Pdf,
    Epub,
    Comic,
};

struct TocNode {
    std::string title;
    int page = 1; // 1-based
    std::vector<TocNode> children;
};

struct DocLink {
    float x0 = 0, y0 = 0, x1 = 0, y1 = 0;
    std::string uri;
    bool external = false;
    int dest_page = 0; // 1-based if internal, 0 otherwise
    float dest_x = 0.0f;
    float dest_y = 0.0f;
};

struct RectF {
    float x0 = 0, y0 = 0, x1 = 0, y1 = 0;
};

enum class SearchCaseMode {
    SmartCase,
    Insensitive,
    Sensitive,
};

struct SearchOptions {
    SearchCaseMode case_mode = SearchCaseMode::SmartCase;
    bool regex = false;
};

struct SearchHit {
    int page = 1; // 1-based
    RectF bbox{};
    std::string snippet;
};

struct StextRangeResult {
    std::string text;
    std::vector<RectF> quads;
    int total_chars = 0;
};

struct StextHit {
    bool valid = false;
    int char_idx = 0;
    std::string word;
    RectF word_bbox{};
    int word_start = 0;
    int word_end = 0;
    int line_start = 0;
    int line_end = 0;
    RectF char_bbox{};
};

struct StextWord {
    int idx = 0;
    int page = 1;
    int block = 0;
    int line = 0;
    std::string text;
    std::vector<RectF> bboxes;
};

struct TileKey {
    uint64_t gen = 0;
    int page = 0;           // 0-based
    int scale_bucket = 100; // round(zoom * surface_scale * 100)
    int tile_x = 0;         // physical pixel tile index
    int tile_y = 0;

    bool operator==(const TileKey &o) const = default;
};

struct TileKeyHash {
    size_t operator()(const TileKey &k) const noexcept {
        size_t h = std::hash<uint64_t>{}(k.gen);
        h ^= std::hash<int>{}(k.page) + 0x9e3779b9 + (h << 6) + (h >> 2);
        h ^= std::hash<int>{}(k.scale_bucket) + 0x9e3779b9 + (h << 6) + (h >> 2);
        h ^= std::hash<int>{}(k.tile_x) + 0x9e3779b9 + (h << 6) + (h >> 2);
        h ^= std::hash<int>{}(k.tile_y) + 0x9e3779b9 + (h << 6) + (h >> 2);
        return h;
    }
};

class IDocBackend {
public:
    static constexpr int kTileSize = 512;
    static constexpr size_t kMaxTileBytes = 160 * 1024 * 1024;

    virtual ~IDocBackend() = default;

    virtual DocKind kind() const = 0;
    virtual const std::string &path() const = 0;
    virtual std::string title() const = 0;
    virtual bool is_reflowable() const { return false; }
    virtual bool needs_password() const { return false; }
    virtual bool authenticate(const std::string & /*password*/) { return true; }

    virtual int page_count() const = 0;
    virtual uint64_t layout_gen() const = 0;
    virtual RectF page_rect(int page_1b) const = 0;
    virtual RectF page_content_bbox(int page_1b) const { return page_rect(page_1b); }
    virtual std::string page_label(int page_1b) const { return std::to_string(page_1b); }

    virtual std::vector<TocNode> toc() const { return {}; }
    virtual std::vector<DocLink> links(int /*page_1b*/) const { return {}; }
    virtual StextRangeResult stext_range(int /*page_1b*/, int /*start_idx*/, int /*end_idx*/) const { return {}; }
    virtual StextHit stext_hit_test(int /*page_1b*/, float /*pt_x*/, float /*pt_y*/) const { return {}; }
    virtual StextHit stext_char_info(int /*page_1b*/, int /*char_idx*/) const { return {}; }
    virtual std::vector<StextWord> stext_words(int /*page_1b*/) const { return {}; }

    virtual void search_async(const std::string & /*query*/,
                              const SearchOptions & /*opts*/,
                              WorkerPool &pool,
                              std::function<void(std::vector<SearchHit>)> cb);

    virtual void set_epub_css_async(const std::string & /*css*/,
                                    float /*layout_w*/,
                                    float /*layout_h*/,
                                    float /*layout_em*/,
                                    bool /*use_document_css*/,
                                    WorkerPool &pool,
                                    std::function<void(bool ok, std::string err)> cb);

    virtual void render_region_async(int page_1b,
                                     RectF bbox,
                                     float scale,
                                     WorkerPool &pool,
                                     std::function<void(GBytes *bytes, int w, int h, std::string err)> cb);

    virtual bool render_page_rgba_sync(int page_1b,
                                       float dpi,
                                       std::vector<uint8_t> &rgba_out,
                                       int &w_out,
                                       int &h_out,
                                       RectF &page_rect_out) const = 0;

    virtual bool reload(std::string &err_out) = 0;
    virtual void reload_async(WorkerPool &pool,
                              std::function<void(bool ok, std::string err)> cb) = 0;

    // Main-thread only: returns cached GdkTexture* (unowned) or nullptr and schedules async render
    virtual GdkTexture *get_or_request_tile(int page_1b,
                                            int scale_bucket,
                                            int tile_x,
                                            int tile_y,
                                            WorkerPool &pool,
                                            std::function<void()> on_ready) = 0;
    virtual void clear_tiles() = 0;
};

std::shared_ptr<IDocBackend> open_document_backend(const std::string &path, std::string &err_out);

void extract_document_cover_async(const std::string &src_path,
                                  const std::string &out_png_path,
                                  int target_h,
                                  WorkerPool &pool,
                                  std::function<void(bool ok, std::string out_path)> cb);

} // namespace lr
