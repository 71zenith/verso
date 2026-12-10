#pragma once

#include <gdk/gdk.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace lr {
class WorkerPool;

// Shared, allocation-light helpers used by both document backends and the view.
// These live here so the rendering paths do not each carry their own copy.
inline double doc_finite_clamp(double v, double lo, double hi) {
    if (!std::isfinite(v)) return lo;
    return std::clamp(v, lo, hi);
}

inline int doc_bounded_dim(double size, double zoom) {
    if (!std::isfinite(size) || !std::isfinite(zoom) || size <= 0.0 || zoom <= 0.0) return 1;
    double v = std::ceil(size * zoom);
    constexpr double cap = 16777216.0; // keeps (dim + kTileSize) well inside int range
    if (v > cap) return static_cast<int>(cap);
    return std::max(1, static_cast<int>(v));
}

// std::clamp does not reject NaN, and casting a NaN/huge double to int is UB.
inline int doc_bounded_offset(double v, double cap = 16777216.0) {
    if (!std::isfinite(v)) return 0;
    if (v > cap) return static_cast<int>(cap);
    if (v < -cap) return -static_cast<int>(cap);
    return static_cast<int>(v);
}

inline std::string doc_ascii_lower(std::string_view sv) {
    std::string out(sv);
    for (char &c : out) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return out;
}

// The colour math shared by the GPU color-matrix path (doc_view.cpp) and the
// CPU pixel path (doc/region/render in bindings.cpp).  `offset_*` is the
// effective foreground (the additive term) and `scale_*` is the per-channel
// gain (background minus effective foreground), matching out = offset + scale*in.
struct DocRecolorParams {
    float offset_r = 0.0f, offset_g = 0.0f, offset_b = 0.0f;
    float scale_r = 1.0f, scale_g = 1.0f, scale_b = 1.0f;
};

inline DocRecolorParams compute_doc_recolor_params(float bg_r, float bg_g, float bg_b,
                                                   float fg_r, float fg_g, float fg_b,
                                                   float contrast) {
    const float c = std::clamp(contrast, 0.5f, 1.5f);
    DocRecolorParams p;
    p.offset_r = std::clamp(bg_r - (bg_r - fg_r) * c, 0.0f, 1.0f);
    p.offset_g = std::clamp(bg_g - (bg_g - fg_g) * c, 0.0f, 1.0f);
    p.offset_b = std::clamp(bg_b - (bg_b - fg_b) * c, 0.0f, 1.0f);
    p.scale_r = bg_r - p.offset_r;
    p.scale_g = bg_g - p.offset_g;
    p.scale_b = bg_b - p.offset_b;
    return p;
}

// Applies the same params to tightly packed RGBA bytes (doc/region/render path).
inline void apply_doc_recolor_rgba(unsigned char *pixels, size_t nbytes,
                                   const DocRecolorParams &p) {
    for (size_t i = 0; i + 3 < nbytes; i += 4) {
        float r = static_cast<float>(pixels[i + 0]) / 255.0f;
        float g = static_cast<float>(pixels[i + 1]) / 255.0f;
        float b = static_cast<float>(pixels[i + 2]) / 255.0f;
        pixels[i + 0] = static_cast<unsigned char>(std::clamp(p.offset_r + p.scale_r * r, 0.0f, 1.0f) * 255.0f);
        pixels[i + 1] = static_cast<unsigned char>(std::clamp(p.offset_g + p.scale_g * g, 0.0f, 1.0f) * 255.0f);
        pixels[i + 2] = static_cast<unsigned char>(std::clamp(p.offset_b + p.scale_b * b, 0.0f, 1.0f) * 255.0f);
    }
}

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

inline bool doc_rect_finite(const RectF &r) {
    return std::isfinite(r.x0) && std::isfinite(r.y0) &&
           std::isfinite(r.x1) && std::isfinite(r.y1);
}

enum class SearchCaseMode {
    SmartCase,
    Insensitive,
    Sensitive,
};

struct SearchOptions {
    SearchCaseMode case_mode = SearchCaseMode::SmartCase;
    bool regex = false;
    size_t max_results = 0;
    std::shared_ptr<std::atomic<bool>> cancel;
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
    static constexpr int kTileSize = 2048;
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

    // Monotonic async-reload request ticket. doc_reload_async() claims one at
    // dispatch time and re-checks it inside its main-thread callback, so a
    // reload that prepared off-thread but was superseded by a newer request
    // cannot install stale state last. Non-virtual: the vtable and every
    // existing override are unchanged.
    uint64_t claim_reload_seq() { return reload_seq_.fetch_add(1) + 1; }
    bool is_latest_reload_seq(uint64_t seq) const { return reload_seq_.load() == seq; }

    virtual bool reload(std::string &err_out) = 0;
    virtual void reload_async(WorkerPool &pool,
                              std::function<void(bool ok, std::string err)> cb) = 0;

    // Main-thread only: unowned cached texture or nullptr (schedules async render).
    virtual GdkTexture *get_or_request_tile(int page_1b,
                                            int scale_bucket,
                                            int tile_x,
                                            int tile_y,
                                            WorkerPool &pool,
                                            std::function<void()> on_ready) = 0;
    virtual void clear_tiles() = 0;

private:
    std::atomic<uint64_t> reload_seq_{0};
};

// Clips a tile key's physical pixel index to the zoomed page. Returns false
// when the tile lies outside the page; otherwise px1/py1 are exclusive bounds.
inline bool doc_tile_bounds(const TileKey &key, int full_w, int full_h,
                            int &px0, int &py0, int &px1, int &py1) {
    const int64_t x0 = static_cast<int64_t>(key.tile_x) * IDocBackend::kTileSize;
    const int64_t y0 = static_cast<int64_t>(key.tile_y) * IDocBackend::kTileSize;
    if (x0 < 0 || y0 < 0 || x0 >= full_w || y0 >= full_h) return false;
    px0 = static_cast<int>(x0);
    py0 = static_cast<int>(y0);
    px1 = std::min(full_w, px0 + IDocBackend::kTileSize);
    py1 = std::min(full_h, py0 + IDocBackend::kTileSize);
    return true;
}

// Publishes a prepared reload on the main thread. Tile invalidation (and its
// epoch bump) must precede the state swap so no redraw can observe a new
// layout generation with stale tiles. `install` swaps the backend state and
// bumps layout_gen under the backend's own lock.
template <class Install>
void commit_doc_reload(IDocBackend &backend, Install &&install) {
    backend.clear_tiles();
    std::forward<Install>(install)();
}

// Shared reload plumbing used by both backends. `prepare(err)` runs off-thread
// and returns true on success; `install()` then runs on the main thread only
// on success and only if no newer reload was dispatched meanwhile. The helper
// owns the tile-invalidation/generation ordering and the stale-request guard.
void doc_reload_async(std::shared_ptr<IDocBackend> self,
                      WorkerPool &pool,
                      std::function<bool(std::string &err)> prepare,
                      std::function<void()> install,
                      std::function<void(bool ok, std::string err)> cb);

// Shared cover wrapper: reuse an existing non-empty PNG, create the output
// directory, run `extract` on a worker, and deliver the result on the main
// thread. Each backend supplies only its own extraction step.
void doc_extract_cover_async(const std::string &out_png_path,
                             WorkerPool &pool,
                             std::function<bool()> extract,
                             std::function<void(bool ok, std::string out_path)> cb,
                             std::shared_ptr<std::atomic<bool>> cancel = nullptr);

std::shared_ptr<IDocBackend> open_document_backend(const std::string &path, std::string &err_out);

void extract_document_cover_async(const std::string &src_path,
                                  const std::string &out_png_path,
                                  int target_h,
                                  WorkerPool &pool,
                                  std::function<void(bool ok, std::string out_path)> cb,
                                  std::shared_ptr<std::atomic<bool>> cancel = nullptr);
} // namespace lr
