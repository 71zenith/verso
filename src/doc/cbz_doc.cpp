#include "doc/cbz_doc.hpp"
#include "doc/mupdf_doc.hpp"
#include "core/worker_pool.hpp"

#include <gdk-pixbuf/gdk-pixbuf.h>
#include <zip.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstring>
#include <filesystem>

namespace lr {

void IDocBackend::search_async(const std::string & /*query*/,
                               const SearchOptions & /*opts*/,
                               WorkerPool &pool,
                               std::function<void(std::vector<SearchHit>)> cb) {
    pool.post_background([cb = std::move(cb)]() mutable {
        WorkerPool::post_main([cb = std::move(cb)]() {
            if (cb) cb({});
        });
    });
}

void IDocBackend::set_epub_css_async(const std::string & /*css*/,
                                     float /*layout_w*/,
                                     float /*layout_h*/,
                                     float /*layout_em*/,
                                     bool /*use_document_css*/,
                                     WorkerPool &pool,
                                     std::function<void(bool ok, std::string err)> cb) {
    pool.post_background([cb = std::move(cb)]() mutable {
        WorkerPool::post_main([cb = std::move(cb)]() {
            if (cb) cb(true, "");
        });
    });
}

void IDocBackend::render_region_async(int /*page_1b*/,
                                      RectF /*bbox*/,
                                      float /*scale*/,
                                      WorkerPool &pool,
                                      std::function<void(GBytes *bytes, int w, int h, std::string err)> cb) {
    pool.post_background([cb = std::move(cb)]() mutable {
        WorkerPool::post_main([cb = std::move(cb)]() {
            if (cb) cb(nullptr, 0, 0, "region render unavailable");
        });
    });
}

namespace {

bool is_cbz_path(const std::string &path) {
    return doc_ascii_lower(std::filesystem::path(path).extension().string()) == ".cbz";
}

// Natural (numeric-aware) sort for archive member names. Kept file-local;
// no caller outside this translation unit needs it.
int natural_compare(const std::string &a, const std::string &b) {
    size_t i = 0, j = 0;
    while (i < a.size() && j < b.size()) {
        unsigned char ca = static_cast<unsigned char>(a[i]);
        unsigned char cb = static_cast<unsigned char>(b[j]);
        if (std::isdigit(ca) && std::isdigit(cb)) {
            size_t za = i, zb = j;
            while (za < a.size() && a[za] == '0') ++za;
            while (zb < b.size() && b[zb] == '0') ++zb;
            size_t ea = za, eb = zb;
            while (ea < a.size() && std::isdigit(static_cast<unsigned char>(a[ea]))) ++ea;
            while (eb < b.size() && std::isdigit(static_cast<unsigned char>(b[eb]))) ++eb;
            size_t la = ea - za;
            size_t lb = eb - zb;
            if (la != lb) return la < lb ? -1 : 1;
            int cmp = a.compare(za, la, b, zb, lb);
            if (cmp != 0) return cmp < 0 ? -1 : 1;
            if ((ea - i) != (eb - j)) return (ea - i) < (eb - j) ? -1 : 1;
            i = ea;
            j = eb;
        } else {
            unsigned char la = static_cast<unsigned char>(std::tolower(ca));
            unsigned char lb = static_cast<unsigned char>(std::tolower(cb));
            if (la != lb) return la < lb ? -1 : 1;
            ++i;
            ++j;
        }
    }
    if (i == a.size() && j == b.size()) return 0;
    return i == a.size() ? -1 : 1;
}

bool is_supported_comic_image(const std::string &name) {
    if (name.empty() || name.back() == '/') return false;
    // find() already covers both mid-path and leading "__MACOSX/" occurrences.
    if (name.find("__MACOSX/") != std::string::npos) return false;
    std::string base = std::filesystem::path(name).filename().string();
    if (base.rfind("._", 0) == 0 || base.rfind(".", 0) == 0) return false;
    std::string ext = doc_ascii_lower(std::filesystem::path(name).extension().string());
    return ext == ".jpg" || ext == ".jpeg" || ext == ".png" || ext == ".webp";
}

struct ProbeState {
    int width = 0;
    int height = 0;
    bool got_size = false;
};

void on_probe_size_prepared(GdkPixbufLoader * /*loader*/, gint width, gint height, gpointer user_data) {
    auto *ps = static_cast<ProbeState *>(user_data);
    ps->width = width;
    ps->height = height;
    ps->got_size = true;
}

bool read_zip_entry_bytes(zip_t *za, uint64_t index, std::vector<uint8_t> &out, std::string *err_out = nullptr) {
    zip_file_t *zf = zip_fopen_index(za, index, 0);
    if (!zf) {
        if (err_out) *err_out = "cannot open CBZ image entry";
        return false;
    }
    out.clear();
    uint8_t buf[65536];
    zip_int64_t n = 0;
    bool read_error = false;
    while ((n = zip_fread(zf, buf, sizeof(buf))) > 0) {
        out.insert(out.end(), buf, buf + n);
        if (out.size() > 64 * 1024 * 1024) {
            read_error = true;
            if (err_out) *err_out = "CBZ image entry exceeds size limit";
            break;
        }
    }
    // libzip signals read/CRC errors via negative returns and zip_error, not ferror.
    const char *detail = zip_file_strerror(zf);
    zip_error_t *ferr = zip_file_get_error(zf);
    if (n < 0 || zip_error_code_zip(ferr) != ZIP_ER_OK ||
        zip_error_code_system(ferr) != 0) {
        read_error = true;
    }
    std::string failure = (detail && *detail) ? detail : "CBZ image read failed";
    if (zip_fclose(zf) != 0) {
        read_error = true;
        failure = "failed closing CBZ image entry";
    }
    if (read_error && err_out && err_out->empty()) *err_out = failure;
    return !read_error && !out.empty();
}

bool probe_image_dimensions(zip_t *za, uint64_t index, int &out_w, int &out_h) {
    zip_file_t *zf = zip_fopen_index(za, index, 0);
    if (!zf) return false;

    GdkPixbufLoader *loader = gdk_pixbuf_loader_new();
    ProbeState ps;
    g_signal_connect(loader, "size-prepared", G_CALLBACK(on_probe_size_prepared), &ps);

    uint8_t buf[8192];
    zip_int64_t n = 0;
    size_t read_total = 0;
    while (!ps.got_size && read_total < 512 * 1024 && (n = zip_fread(zf, buf, sizeof(buf))) > 0) {
        read_total += static_cast<size_t>(n);
        GError *err = nullptr;
        if (!gdk_pixbuf_loader_write(loader, buf, static_cast<gsize>(n), &err)) {
            if (err) g_error_free(err);
            break;
        }
    }
    GError *cerr = nullptr;
    gdk_pixbuf_loader_close(loader, &cerr);
    if (cerr) g_error_free(cerr);
    g_object_unref(loader);
    zip_fclose(zf);

    if (ps.got_size && ps.width > 0 && ps.height > 0) {
        out_w = ps.width;
        out_h = ps.height;
        return true;
    }
    return false;
}

GdkPixbuf *decode_pixbuf_rgba(const std::vector<uint8_t> &raw) {
    if (raw.empty()) return nullptr;
    GdkPixbufLoader *loader = gdk_pixbuf_loader_new();
    GError *err = nullptr;
    if (!gdk_pixbuf_loader_write(loader, raw.data(), raw.size(), &err)) {
        if (err) g_error_free(err);
        GError *cerr = nullptr;
        gdk_pixbuf_loader_close(loader, &cerr);
        if (cerr) g_error_free(cerr);
        g_object_unref(loader);
        return nullptr;
    }
    GError *cerr = nullptr;
    gdk_pixbuf_loader_close(loader, &cerr);
    if (cerr) g_error_free(cerr);

    GdkPixbuf *pb = gdk_pixbuf_loader_get_pixbuf(loader);
    GdkPixbuf *rgba = nullptr;
    if (pb) {
        rgba = gdk_pixbuf_add_alpha(pb, FALSE, 0, 0, 0);
    }
    g_object_unref(loader);
    return rgba;
}

// Scale only the source rectangle that maps to this tile; scaling the whole
// page for every tile would allocate a full-page pixbuf per tile.
GdkPixbuf *scale_tile_subrect(GdkPixbuf *pb, int full_w, int full_h,
                              int px0, int py0, int out_w, int out_h) {
    if (!pb || full_w <= 0 || full_h <= 0 || out_w <= 0 || out_h <= 0) return nullptr;
    const int bw = gdk_pixbuf_get_width(pb);
    const int bh = gdk_pixbuf_get_height(pb);
    if (bw <= 0 || bh <= 0) return nullptr;

    auto map_coord = [](int p, int full, int base) -> int {
        int64_t v = (static_cast<int64_t>(p) * base) / full;
        if (v < 0) v = 0;
        if (v > base) v = base;
        return static_cast<int>(v);
    };
    int sx0 = map_coord(px0, full_w, bw);
    int sy0 = map_coord(py0, full_h, bh);
    int sx1 = std::min(bw, std::max(sx0 + 1, map_coord(px0 + out_w, full_w, bw)));
    int sy1 = std::min(bh, std::max(sy0 + 1, map_coord(py0 + out_h, full_h, bh)));

    GdkPixbuf *sub = gdk_pixbuf_new_subpixbuf(pb, sx0, sy0, sx1 - sx0, sy1 - sy0);
    if (!sub) return nullptr;
    GdkPixbuf *scaled = gdk_pixbuf_scale_simple(sub, out_w, out_h, GDK_INTERP_BILINEAR);
    g_object_unref(sub);
    return scaled;
}

bool load_cbz_pages(const std::string &path, std::vector<CbzPageEntry> &pages_out, std::string &err_out) {
    int zerr = 0;
    zip_t *za = zip_open(path.c_str(), ZIP_RDONLY, &zerr);
    if (!za) {
        zip_error_t ze;
        zip_error_init_with_code(&ze, zerr);
        err_out = std::string("failed opening CBZ: ") + zip_error_strerror(&ze);
        zip_error_fini(&ze);
        return false;
    }

    std::vector<CbzPageEntry> collected;
    zip_int64_t n = zip_get_num_entries(za, 0);
    for (zip_int64_t i = 0; i < n; ++i) {
        const char *name = zip_get_name(za, static_cast<zip_uint64_t>(i), 0);
        if (!name) continue;
        std::string nm(name);
        if (!is_supported_comic_image(nm)) continue;

        CbzPageEntry pe;
        pe.archive_name = std::move(nm);
        pe.zip_index = static_cast<uint64_t>(i);
        collected.push_back(std::move(pe));
    }

    std::sort(collected.begin(), collected.end(), [](const CbzPageEntry &a, const CbzPageEntry &b) {
        return natural_compare(a.archive_name, b.archive_name) < 0;
    });

    for (auto &pe : collected) {
        int pw = 800, ph = 1200;
        if (probe_image_dimensions(za, pe.zip_index, pw, ph)) {
            pe.width = pw;
            pe.height = ph;
        }
    }

    zip_close(za);
    if (collected.empty()) {
        err_out = "CBZ archive contains no supported images (.jpg/.png/.webp)";
        return false;
    }
    pages_out = std::move(collected);
    return true;
}

} // namespace

std::shared_ptr<CbzBackend> CbzBackend::open(const std::string &path, std::string &err_out) {
    std::vector<CbzPageEntry> pages;
    if (!load_cbz_pages(path, pages, err_out)) {
        return nullptr;
    }
    auto cbz = std::shared_ptr<CbzBackend>(new CbzBackend());
    cbz->path_ = path;
    cbz->title_ = std::filesystem::path(path).stem().string();
    cbz->pages_ = std::move(pages);
    return cbz;
}

CbzBackend::~CbzBackend() {
    clear_tiles();
}

std::string CbzBackend::title() const {
    // title_ is set once in open() before the backend is shared.
    return title_;
}

int CbzBackend::page_count() const {
    std::lock_guard lk(mu_);
    return static_cast<int>(pages_.size());
}

uint64_t CbzBackend::layout_gen() const {
    std::lock_guard lk(mu_);
    return layout_gen_;
}

RectF CbzBackend::page_rect(int page_1b) const {
    std::lock_guard lk(mu_);
    if (pages_.empty()) return {0.0f, 0.0f, 800.0f, 1200.0f};
    int idx = std::clamp(page_1b - 1, 0, static_cast<int>(pages_.size()) - 1);
    const auto &p = pages_[static_cast<size_t>(idx)];
    return {0.0f, 0.0f, static_cast<float>(p.width), static_cast<float>(p.height)};
}

bool CbzBackend::render_page_rgba_sync(int page_1b,
                                       float dpi,
                                       std::vector<uint8_t> &rgba_out,
                                       int &w_out,
                                       int &h_out,
                                       RectF &page_rect_out) const {
    CbzPageEntry pe;
    std::string src_path;
    {
        std::lock_guard lk(mu_);
        if (page_1b < 1 || page_1b > static_cast<int>(pages_.size())) return false;
        pe = pages_[static_cast<size_t>(page_1b - 1)];
        src_path = path_;
    }

    int zerr = 0;
    zip_t *za = zip_open(src_path.c_str(), ZIP_RDONLY, &zerr);
    if (!za) return false;
    std::vector<uint8_t> raw;
    std::string read_err;
    bool got = read_zip_entry_bytes(za, pe.zip_index, raw, &read_err);
    zip_close(za);
    if (!got) {
        if (!read_err.empty()) g_warning("CBZ page read failed: %s", read_err.c_str());
        return false;
    }

    GdkPixbuf *rgba = decode_pixbuf_rgba(raw);
    if (!rgba) return false;

    float scale = std::clamp(dpi / 72.0f, 0.5f, 3.0f);
    int base_w = gdk_pixbuf_get_width(rgba);
    int base_h = gdk_pixbuf_get_height(rgba);
    int target_w = std::max(1, static_cast<int>(std::round(base_w * scale)));
    int target_h = std::max(1, static_cast<int>(std::round(base_h * scale)));
    GdkPixbuf *scaled = rgba;
    if (target_w != base_w || target_h != base_h) {
        scaled = gdk_pixbuf_scale_simple(rgba, target_w, target_h, GDK_INTERP_BILINEAR);
        g_object_unref(rgba);
        if (!scaled) return false;
    }

    w_out = gdk_pixbuf_get_width(scaled);
    h_out = gdk_pixbuf_get_height(scaled);
    page_rect_out = {0.0f, 0.0f, static_cast<float>(pe.width), static_cast<float>(pe.height)};
    int stride = gdk_pixbuf_get_rowstride(scaled);
    const guint8 *pix = gdk_pixbuf_get_pixels(scaled);
    rgba_out.resize(static_cast<size_t>(w_out) * static_cast<size_t>(h_out) * 4);
    for (int r = 0; r < h_out; ++r) {
        std::memcpy(rgba_out.data() + static_cast<size_t>(r) * w_out * 4,
                    pix + static_cast<size_t>(r) * stride,
                    static_cast<size_t>(w_out) * 4);
    }
    g_object_unref(scaled);
    return true;
}

bool CbzBackend::reload(std::string &err_out) {
    std::vector<CbzPageEntry> next_pages;
    if (!load_cbz_pages(path_, next_pages, err_out)) {
        return false;
    }
    clear_tiles();
    std::lock_guard lk(mu_);
    pages_ = std::move(next_pages);
    ++layout_gen_;
    return true;
}

void CbzBackend::reload_async(WorkerPool &pool, std::function<void(bool ok, std::string err)> cb) {
    auto self = shared_from_this();
    std::string p = path_;
    pool.post_background([self, p, cb = std::move(cb)]() mutable {
        std::vector<CbzPageEntry> next_pages;
        std::string err;
        const bool ok = load_cbz_pages(p, next_pages, err);

        // page list, generation and tile cache change together on the main
        // thread: no redraw can observe a new generation with stale tiles.
        WorkerPool::post_main([self, next_pages = std::move(next_pages), ok,
                               err = std::move(err), cb = std::move(cb)]() mutable {
            if (ok) {
                self->clear_tiles();
                std::lock_guard lk(self->mu_);
                self->pages_ = std::move(next_pages);
                ++self->layout_gen_;
            }
            if (cb) cb(ok, err);
        });
    });
}

void CbzBackend::extract_cover_async(const std::string &src_path,
                                     const std::string &out_png_path,
                                     int target_h,
                                     WorkerPool &pool,
                                     std::function<void(bool ok, std::string out_path)> cb) {
    pool.post_background([src_path, out_png_path, target_h, cb = std::move(cb)]() mutable {
        bool ok = false;
        std::error_code ec;
        // Same cover-cache policy as the MuPDF backend: reuse an existing PNG.
        if (std::filesystem::exists(out_png_path, ec) && std::filesystem::file_size(out_png_path, ec) > 0) {
            ok = true;
        } else {
            auto parent = std::filesystem::path(out_png_path).parent_path();
            if (!parent.empty()) std::filesystem::create_directories(parent, ec);

            int zerr = 0;
            if (zip_t *za = zip_open(src_path.c_str(), ZIP_RDONLY, &zerr)) {
                std::vector<std::pair<std::string, uint64_t>> imgs;
                zip_int64_t n = zip_get_num_entries(za, 0);
                for (zip_int64_t i = 0; i < n; ++i) {
                    const char *nm = zip_get_name(za, static_cast<zip_uint64_t>(i), 0);
                    if (nm && is_supported_comic_image(nm)) {
                        imgs.emplace_back(nm, static_cast<uint64_t>(i));
                    }
                }
                std::sort(imgs.begin(), imgs.end(), [](const auto &a, const auto &b) {
                    return natural_compare(a.first, b.first) < 0;
                });
                if (!imgs.empty()) {
                    std::vector<uint8_t> raw;
                    std::string read_err;
                    if (read_zip_entry_bytes(za, imgs[0].second, raw, &read_err)) {
                        if (GdkPixbuf *pb = decode_pixbuf_rgba(raw)) {
                            int bw = std::max(1, gdk_pixbuf_get_width(pb));
                            int bh = std::max(1, gdk_pixbuf_get_height(pb));
                            int th = std::clamp(target_h, 64, 600);
                            int tw = std::max(1, static_cast<int>(std::round(static_cast<double>(bw) * th / bh)));
                            if (GdkPixbuf *scaled = gdk_pixbuf_scale_simple(pb, tw, th, GDK_INTERP_BILINEAR)) {
                                GError *serr = nullptr;
                                ok = gdk_pixbuf_save(scaled, out_png_path.c_str(), "png", &serr, nullptr) != FALSE;
                                if (serr) g_error_free(serr);
                                g_object_unref(scaled);
                            }
                            g_object_unref(pb);
                        }
                    }
                    if (!ok && !read_err.empty()) {
                        g_warning("CBZ cover read failed: %s", read_err.c_str());
                    }
                }
                zip_close(za);
            }
        } // existing-cover check

        WorkerPool::post_main([ok, out_png_path, cb = std::move(cb)]() mutable {
            if (cb) cb(ok, out_png_path);
        });
    });
}

void CbzBackend::clear_tiles() {
    // clear() bumps the epoch so in-flight jobs discard stale results.
    tiles_.clear();
}

GdkTexture *CbzBackend::get_or_request_tile(int page_1b,
                                            int scale_bucket,
                                            int tile_x,
                                            int tile_y,
                                            WorkerPool &pool,
                                            std::function<void()> on_ready) {
    uint64_t gen = 0;
    CbzPageEntry pe{};
    std::string src_path;
    {
        std::lock_guard lk(mu_);
        if (page_1b < 1 || page_1b > static_cast<int>(pages_.size())) return nullptr;
        gen = layout_gen_;
        pe = pages_[static_cast<size_t>(page_1b - 1)];
        src_path = path_;
    }

    TileKey key{gen, page_1b - 1, scale_bucket, tile_x, tile_y};
    // Cache failures per key to avoid a redraw/re-request loop.
    if (tiles_.is_failed(key)) return nullptr;
    if (GdkTexture *cached = tiles_.lookup(key)) return cached;
    if (tiles_.is_in_flight(key)) return nullptr;
    const uint64_t epoch = tiles_.begin_request(key);

    auto self = shared_from_this();
    pool.post_background([self, key, pe, src_path, epoch, on_ready = std::move(on_ready)]() mutable {
        GBytes *gbytes = nullptr;
        int out_w = 0;
        int out_h = 0;

        int zerr = 0;
        if (zip_t *za = zip_open(src_path.c_str(), ZIP_RDONLY, &zerr)) {
            std::vector<uint8_t> raw;
            std::string read_err;
            if (read_zip_entry_bytes(za, pe.zip_index, raw, &read_err)) {
                if (GdkPixbuf *pb = decode_pixbuf_rgba(raw)) {
                    double zoom = static_cast<double>(key.scale_bucket) / 100.0;
                    int full_w = doc_bounded_dim(pe.width, zoom);
                    int full_h = doc_bounded_dim(pe.height, zoom);
                    int64_t px0_64 = static_cast<int64_t>(key.tile_x) * kTileSize;
                    int64_t py0_64 = static_cast<int64_t>(key.tile_y) * kTileSize;
                    if (px0_64 >= 0 && py0_64 >= 0 && px0_64 < full_w && py0_64 < full_h) {
                        int px0 = static_cast<int>(px0_64);
                        int py0 = static_cast<int>(py0_64);
                        int px1 = std::min(full_w, px0 + kTileSize);
                        int py1 = std::min(full_h, py0 + kTileSize);
                        out_w = px1 - px0;
                        out_h = py1 - py0;

                        GdkPixbuf *scaled = scale_tile_subrect(pb, full_w, full_h, px0, py0, out_w, out_h);
                        if (scaled) {
                            int stride = gdk_pixbuf_get_rowstride(scaled);
                            const guint8 *src_pix = gdk_pixbuf_get_pixels(scaled);
                            size_t row_bytes = static_cast<size_t>(out_w) * 4;
                            size_t total = row_bytes * static_cast<size_t>(out_h);
                            auto *buf = static_cast<unsigned char *>(g_malloc(total));
                            for (int row = 0; row < out_h; ++row) {
                                std::memcpy(buf + static_cast<size_t>(row) * row_bytes,
                                            src_pix + static_cast<size_t>(row) * stride,
                                            row_bytes);
                            }
                            gbytes = g_bytes_new_take(buf, total);
                            g_object_unref(scaled);
                        }
                    }
                    g_object_unref(pb);
                }
            }
            if (!read_err.empty()) {
                g_warning("CBZ tile read failed: %s", read_err.c_str());
            }
            zip_close(za);
        }

        WorkerPool::post_main([self, key, gbytes, out_w, out_h, epoch,
                               on_ready = std::move(on_ready)]() mutable {
            // Epoch mismatch: clear_tiles() ran mid-job; discard the stale result.
            if (epoch != self->tiles_.epoch()) {
                if (gbytes) g_bytes_unref(gbytes);
                return;
            }
            self->tiles_.finish_request(key);

            bool ok = gbytes && out_w > 0 && out_h > 0 && key.gen == self->layout_gen();
            if (ok) {
                GdkTexture *tex = gdk_memory_texture_new(
                    out_w, out_h, GDK_MEMORY_R8G8B8A8, gbytes, static_cast<gsize>(out_w) * 4);
                if (!tex) {
                    ok = false;
                } else {
                    size_t nbytes = static_cast<size_t>(out_w) * static_cast<size_t>(out_h) * 4;
                    self->tiles_.insert(key, tex, nbytes);
                }
            }
            if (gbytes) g_bytes_unref(gbytes);

            if (!ok) {
                // No on_ready on failure: a redraw would re-request this tile immediately.
                self->tiles_.mark_failed(key);
                return;
            }
            if (on_ready) on_ready();
        });
    });

    return nullptr;
}

std::shared_ptr<IDocBackend> open_document_backend(const std::string &path, std::string &err_out) {
    if (is_cbz_path(path)) {
        return CbzBackend::open(path, err_out);
    }
    return MuPdfDocState::open(path, err_out);
}

void extract_document_cover_async(const std::string &src_path,
                                  const std::string &out_png_path,
                                  int target_h,
                                  WorkerPool &pool,
                                  std::function<void(bool ok, std::string out_path)> cb) {
    if (is_cbz_path(src_path)) {
        CbzBackend::extract_cover_async(src_path, out_png_path, target_h, pool, std::move(cb));
        return;
    }
    MuPdfDocState::extract_cover_async(src_path, out_png_path, target_h, pool, std::move(cb));
}

} // namespace lr
