#pragma once

#include "doc/doc_backend.hpp"

#include <mupdf/fitz.h>

#include <array>
#include <cstdint>
#include <list>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace lr {

class MuPdfGlobal {
public:
    static MuPdfGlobal &instance();

    fz_context *base_ctx();
    fz_context *thread_ctx();

private:
    MuPdfGlobal();
    ~MuPdfGlobal();

    static void lock_fn(void *user, int lock);
    static void unlock_fn(void *user, int lock);

    std::array<std::mutex, FZ_LOCK_MAX> locks_{};
    fz_locks_context locks_ctx_{};
    fz_context *base_ctx_ = nullptr;
};

class MuPdfDocState : public IDocBackend, public std::enable_shared_from_this<MuPdfDocState> {
public:
    static constexpr size_t kMaxDisplayLists = 16;
    static constexpr size_t kMaxStextPages = 16;

    static std::shared_ptr<MuPdfDocState> open(const std::string &path, std::string &err_out);
    ~MuPdfDocState() override;

    MuPdfDocState(const MuPdfDocState &) = delete;
    MuPdfDocState &operator=(const MuPdfDocState &) = delete;

    bool reload(std::string &err_out) override;
    void reload_async(WorkerPool &pool, std::function<void(bool ok, std::string err)> cb) override;

    DocKind kind() const override { return reflowable_ ? DocKind::Epub : DocKind::Pdf; }
    const std::string &path() const override { return path_; }
    std::string title() const override;
    bool is_reflowable() const override { return reflowable_; }
    bool needs_password() const override;
    bool authenticate(const std::string &password) override;
    int page_count() const override;
    uint64_t layout_gen() const override;
    RectF page_rect(int page_1b) const override;
    RectF page_content_bbox(int page_1b) const override;
    std::string page_label(int page_1b) const override;

    std::vector<TocNode> toc() const override;
    std::vector<DocLink> links(int page_1b) const override;
    StextRangeResult stext_range(int page_1b, int start_idx, int end_idx) const override;
    StextHit stext_hit_test(int page_1b, float pt_x, float pt_y) const override;
    StextHit stext_char_info(int page_1b, int char_idx) const override;
    std::vector<StextWord> stext_words(int page_1b) const override;

    void search_async(const std::string &query,
                      const SearchOptions &opts,
                      WorkerPool &pool,
                      std::function<void(std::vector<SearchHit>)> cb) override;

    void set_epub_css_async(const std::string &css,
                            float layout_w,
                            float layout_h,
                            float layout_em,
                            bool use_document_css,
                            WorkerPool &pool,
                            std::function<void(bool ok, std::string err)> cb) override;

    void render_region_async(int page_1b,
                             RectF bbox,
                             float scale,
                             WorkerPool &pool,
                             std::function<void(GBytes *bytes, int w, int h, std::string err)> cb) override;

    bool render_page_rgba_sync(int page_1b,
                               float dpi,
                               std::vector<uint8_t> &rgba_out,
                               int &w_out,
                               int &h_out,
                               RectF &page_rect_out) const override;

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

    struct CachedChar {
        int cp = 0;
        std::string utf8;
        RectF bbox{};
        int line_id = 0;
        int block_id = 0;
    };

private:
    MuPdfDocState() = default;

    struct CachedStext {
        int page_0b = -1;
        fz_stext_page *raw = nullptr;
        std::vector<CachedChar> chars;
    };

    struct CachedDisplayList {
        int page_0b = -1;
        fz_display_list *list = nullptr;
        RectF mediabox{};
    };

    struct TileEntry {
        TileKey key;
        GdkTexture *texture = nullptr;
        size_t bytes = 0;
    };

    bool load_metadata_and_pages_locked(std::string &err_out);
    void clear_doc_caches_locked();
    fz_display_list *get_display_list_locked(int page_0b);
    const CachedStext *get_stext_locked(fz_context *ctx, int page_0b);
    void evict_tiles_if_needed();

    std::string path_;
    std::string title_;
    std::string password_;
    bool needs_password_ = false;
    std::string user_css_;
    bool use_doc_css_ = true;
    float epub_w_ = 595.0f;
    float epub_h_ = 842.0f;
    float epub_em_ = 14.0f;
    bool reflowable_ = false;
    int page_count_ = 0;
    uint64_t layout_gen_ = 1;
    std::vector<RectF> page_rects_;
    mutable std::unordered_map<int, RectF> content_bbox_cache_;
    mutable std::unordered_map<int, std::string> page_label_cache_;

    mutable std::mutex doc_mu_;
    fz_context *doc_ctx_ = nullptr;
    fz_document *doc_ = nullptr;
    mutable std::list<CachedDisplayList> dl_lru_;
    mutable std::list<CachedStext> stext_lru_;

    std::list<TileEntry> tile_lru_;
    std::unordered_map<TileKey, std::list<TileEntry>::iterator, TileKeyHash> tile_map_;
    std::unordered_set<TileKey, TileKeyHash> in_flight_;
    // Failed tiles stay failed per generation to avoid a redraw/re-request loop.
    std::unordered_set<TileKey, TileKeyHash> failed_tiles_;
    // Invalidated by clear_tiles() to make jobs from an older cache no-ops.
    uint64_t tile_epoch_ = 0;
    size_t tile_bytes_used_ = 0;
};

} // namespace lr
