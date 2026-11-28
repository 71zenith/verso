#pragma once

#include "doc/doc_backend.hpp"

#include <list>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace lr {

struct CbzPageEntry {
    std::string archive_name;
    uint64_t zip_index = 0;
    int width = 800;
    int height = 1200;
};

class CbzBackend : public IDocBackend, public std::enable_shared_from_this<CbzBackend> {
public:
    static std::shared_ptr<CbzBackend> open(const std::string &path, std::string &err_out);
    ~CbzBackend() override;

    CbzBackend(const CbzBackend &) = delete;
    CbzBackend &operator=(const CbzBackend &) = delete;

    static int natural_compare(const std::string &a, const std::string &b);

    DocKind kind() const override { return DocKind::Comic; }
    const std::string &path() const override { return path_; }
    std::string title() const override;
    int page_count() const override;
    uint64_t layout_gen() const override;
    RectF page_rect(int page_1b) const override;

    bool render_page_rgba_sync(int page_1b,
                               float dpi,
                               std::vector<uint8_t> &rgba_out,
                               int &w_out,
                               int &h_out,
                               RectF &page_rect_out) const override;

    bool reload(std::string &err_out) override;
    void reload_async(WorkerPool &pool, std::function<void(bool ok, std::string err)> cb) override;

    static void extract_cover_async(const std::string &src_path,
                                    const std::string &out_png_path,
                                    int target_h,
                                    WorkerPool &pool,
                                    std::function<void(bool ok, std::string out_path)> cb);

    GdkTexture *get_or_request_tile(int page_1b,
                                    int scale_bucket,
                                    int tile_x,
                                    int tile_y,
                                    WorkerPool &pool,
                                    std::function<void()> on_ready) override;
    void clear_tiles() override;

private:
    CbzBackend() = default;

    struct TileEntry {
        TileKey key;
        GdkTexture *texture = nullptr;
        size_t bytes = 0;
    };

    void evict_tiles_if_needed();

    std::string path_;
    std::string title_;
    mutable std::mutex mu_;
    std::vector<CbzPageEntry> pages_;
    uint64_t layout_gen_ = 1;

    // Main-thread only tile cache
    std::list<TileEntry> tile_lru_;
    std::unordered_map<TileKey, std::list<TileEntry>::iterator, TileKeyHash> tile_map_;
    std::unordered_set<TileKey, TileKeyHash> in_flight_;
    // Failed tiles stay failed per generation to avoid a redraw/re-request loop.
    std::unordered_set<TileKey, TileKeyHash> failed_tiles_;
    // clear_tiles() bumps this so stale jobs cannot mutate the new cache.
    uint64_t tile_epoch_ = 0;
    size_t tile_bytes_used_ = 0;
};

} // namespace lr
