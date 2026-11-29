#include "doc/mupdf_doc.hpp"
#include "core/worker_pool.hpp"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <limits>
#include <regex>

namespace lr {

namespace {

[[gnu::noinline]] void fz_register_handlers_safe(fz_context *ctx) {
    fz_try(ctx) {
        fz_register_document_handlers(ctx);
    } fz_catch(ctx) {
    }
}

[[gnu::noinline]] fz_document *fz_open_doc_safe(fz_context *ctx, const char *path, char *err_buf, size_t err_cap) {
    fz_document *volatile doc = nullptr;
    fz_try(ctx) {
        doc = fz_open_document(ctx, path);
    } fz_catch(ctx) {
        doc = nullptr;
        std::snprintf(err_buf, err_cap, "%s", fz_caught_message(ctx));
    }
    return doc;
}

[[gnu::noinline]] int fz_needs_password_safe(fz_context *ctx, fz_document *doc) {
    volatile int needs = 0;
    fz_try(ctx) {
        needs = fz_needs_password(ctx, doc);
    } fz_catch(ctx) {
        needs = 0;
    }
    return needs;
}

[[gnu::noinline]] int fz_authenticate_password_safe(fz_context *ctx, fz_document *doc, const char *pw) {
    volatile int ok = 0;
    fz_try(ctx) {
        ok = fz_authenticate_password(ctx, doc, pw);
    } fz_catch(ctx) {
        ok = 0;
    }
    return ok;
}

[[gnu::noinline]] bool fz_load_meta_safe(fz_context *ctx,
                                         fz_document *doc,
                                         float lw,
                                         float lh,
                                         float lem,
                                         int *out_pages,
                                         int *out_reflow,
                                         char *title_buf,
                                         size_t title_cap,
                                         char *err_buf,
                                         size_t err_cap) {
    volatile bool ok = true;
    volatile int n_pages = 0;
    volatile int is_reflow = 0;
    fz_try(ctx) {
        is_reflow = fz_is_document_reflowable(ctx, doc);
        if (is_reflow) {
            fz_layout_document(ctx, doc, lw, lh, lem);
        }
        n_pages = fz_count_pages(ctx, doc);
        if (fz_lookup_metadata(ctx, doc, FZ_META_INFO_TITLE, title_buf, title_cap) < 0) {
            title_buf[0] = '\0';
        }
    } fz_catch(ctx) {
        ok = false;
        std::snprintf(err_buf, err_cap, "%s", fz_caught_message(ctx));
    }
    *out_pages = n_pages;
    *out_reflow = is_reflow;
    return ok;
}

[[gnu::noinline]] RectF fz_bound_page_safe(fz_context *ctx, fz_document *doc, int page_0b) {
    volatile float x0 = 0.0f, y0 = 0.0f, x1 = 595.0f, y1 = 842.0f;
    fz_page *volatile p = nullptr;
    fz_try(ctx) {
        p = fz_load_page(ctx, doc, page_0b);
        fz_rect r = fz_bound_page(ctx, p);
        x0 = r.x0;
        y0 = r.y0;
        x1 = r.x1;
        y1 = r.y1;
    } fz_catch(ctx) {
        x0 = 0.0f;
        y0 = 0.0f;
        x1 = 595.0f;
        y1 = 842.0f;
    }
    if (p) fz_drop_page(ctx, p);
    if ((x1 - x0) <= 1.0f || (y1 - y0) <= 1.0f) {
        return {0.0f, 0.0f, 595.0f, 842.0f};
    }
    return {x0, y0, x1, y1};
}

[[gnu::noinline]] void fz_page_label_safe(fz_context *ctx, fz_document *doc, int page_0b, char *buf, int cap) {
    buf[0] = '\0';
    fz_page *volatile p = nullptr;
    fz_try(ctx) {
        p = fz_load_page(ctx, doc, page_0b);
        const char *res = fz_page_label(ctx, p, buf, cap);
        if (!res) buf[0] = '\0';
    } fz_catch(ctx) {
        buf[0] = '\0';
    }
    if (p) fz_drop_page(ctx, p);
}

[[gnu::noinline]] bool fz_compute_dl_bbox_safe(fz_context *ctx, fz_display_list *dl, RectF *out_bbox) {
    volatile bool ok = true;
    volatile float x0 = 0.0f, y0 = 0.0f, x1 = 0.0f, y1 = 0.0f;
    fz_device *volatile dev = nullptr;
    fz_try(ctx) {
        fz_rect r = fz_empty_rect;
        dev = fz_new_bbox_device(ctx, &r);
        fz_run_display_list(ctx, dl, dev, fz_identity, fz_infinite_rect, nullptr);
        fz_close_device(ctx, dev);
        x0 = r.x0;
        y0 = r.y0;
        x1 = r.x1;
        y1 = r.y1;
    } fz_catch(ctx) {
        ok = false;
    }
    if (dev) fz_drop_device(ctx, dev);
    if (ok && (x1 - x0) > 4.0f && (y1 - y0) > 4.0f) {
        *out_bbox = {x0, y0, x1, y1};
        return true;
    }
    return false;
}

[[gnu::noinline]] fz_outline *fz_load_outline_safe(fz_context *ctx, fz_document *doc) {
    fz_outline *volatile outline = nullptr;
    fz_try(ctx) {
        outline = fz_load_outline(ctx, doc);
    } fz_catch(ctx) {
        outline = nullptr;
    }
    return outline;
}

[[gnu::noinline]] int fz_outline_page_safe(fz_context *ctx, fz_document *doc, fz_location loc) {
    volatile int p0 = -1;
    fz_try(ctx) {
        p0 = fz_page_number_from_location(ctx, doc, loc);
    } fz_catch(ctx) {
        p0 = -1;
    }
    return p0;
}

[[gnu::noinline]] fz_link *fz_load_links_safe(fz_context *ctx, fz_document *doc, int page_0b) {
    fz_link *volatile head = nullptr;
    fz_page *volatile page = nullptr;
    fz_try(ctx) {
        page = fz_load_page(ctx, doc, page_0b);
        head = fz_load_links(ctx, page);
    } fz_catch(ctx) {
        head = nullptr;
    }
    if (page) fz_drop_page(ctx, page);
    return head;
}

[[gnu::noinline]] int fz_resolve_link_dest_safe(fz_context *ctx,
                                                 fz_document *doc,
                                                 const char *uri,
                                                 float *out_x,
                                                 float *out_y) {
    volatile int p0 = -1;
    volatile float rx = 0.0f, ry = 0.0f;
    fz_try(ctx) {
        float x = 0.0f, y = 0.0f;
        fz_location loc = fz_resolve_link(ctx, doc, uri, &x, &y);
        p0 = fz_page_number_from_location(ctx, doc, loc);
        rx = x;
        ry = y;
    } fz_catch(ctx) {
        p0 = -1;
    }
    if (out_x) *out_x = rx;
    if (out_y) *out_y = ry;
    return p0;
}

[[gnu::noinline]] fz_display_list *fz_build_display_list_safe(fz_context *ctx, fz_document *doc, int page_0b, RectF *out_mb) {
    fz_display_list *volatile dl = nullptr;
    fz_page *volatile page = nullptr;
    fz_device *volatile dev = nullptr;
    volatile float x0 = 0.0f, y0 = 0.0f, x1 = 595.0f, y1 = 842.0f;
    fz_try(ctx) {
        page = fz_load_page(ctx, doc, page_0b);
        fz_rect mb = fz_bound_page(ctx, page);
        x0 = mb.x0;
        y0 = mb.y0;
        x1 = mb.x1;
        y1 = mb.y1;
        dl = fz_new_display_list(ctx, mb);
        dev = fz_new_list_device(ctx, dl);
        fz_run_page(ctx, page, dev, fz_identity, nullptr);
        fz_close_device(ctx, dev);
    } fz_catch(ctx) {
        if (dl) {
            fz_drop_display_list(ctx, dl);
            dl = nullptr;
        }
    }
    if (dev) fz_drop_device(ctx, dev);
    if (page) fz_drop_page(ctx, page);
    if (out_mb) *out_mb = {x0, y0, x1, y1};
    return dl;
}

[[gnu::noinline]] fz_stext_page *fz_build_stext_safe(fz_context *ctx, fz_document *doc, int page_0b) {
    fz_stext_page *volatile st = nullptr;
    fz_try(ctx) {
        fz_stext_options opts{};
        st = fz_new_stext_page_from_page_number(ctx, doc, page_0b, &opts);
    } fz_catch(ctx) {
        st = nullptr;
    }
    return st;
}

[[gnu::noinline]] bool fz_apply_epub_css_safe(fz_context *ctx,
                                              fz_document *doc,
                                              const char *css,
                                              float lw,
                                              float lh,
                                              float lem,
                                              int use_doc_css,
                                              char *err_buf,
                                              size_t err_cap) {
    volatile bool ok = true;
    fz_try(ctx) {
        fz_set_user_css(ctx, css);
        fz_set_use_document_css(ctx, use_doc_css);
        if (fz_is_document_reflowable(ctx, doc)) {
            fz_layout_document(ctx, doc, lw, lh, lem);
        }
    } fz_catch(ctx) {
        ok = false;
        std::snprintf(err_buf, err_cap, "%s", fz_caught_message(ctx));
    }
    return ok;
}

[[gnu::noinline]] fz_document *fz_reload_doc_safe(fz_context *ctx,
                                                  const char *path,
                                                  const char *user_css,
                                                  int use_doc_css,
                                                  char *err_buf,
                                                  size_t err_cap) {
    fz_document *volatile doc = nullptr;
    fz_try(ctx) {
        if (user_css && *user_css) {
            fz_set_user_css(ctx, user_css);
            fz_set_use_document_css(ctx, use_doc_css);
        }
        doc = fz_open_document(ctx, path);
    } fz_catch(ctx) {
        doc = nullptr;
        std::snprintf(err_buf, err_cap, "%s", fz_caught_message(ctx));
    }
    return doc;
}

[[gnu::noinline]] GBytes *fz_render_tile_safe(fz_context *ctx,
                                              fz_display_list *dl,
                                              const RectF &pr,
                                              float zoom,
                                              int px0,
                                              int py0,
                                              int px1,
                                              int py1) {
    int out_w = px1 - px0;
    int out_h = py1 - py0;
    if (out_w <= 0 || out_h <= 0) return nullptr;

    fz_pixmap *volatile pix = nullptr;
    fz_device *volatile dev = nullptr;
    GBytes *volatile gbytes = nullptr;
    float ox = pr.x0;
    float oy = pr.y0;

    fz_try(ctx) {
        fz_irect bbox = fz_make_irect(px0, py0, px1, py1);
        fz_matrix ctm = fz_pre_scale(fz_translate(-ox * zoom, -oy * zoom), zoom, zoom);
        // Opaque RGB avoids MuPDF's premultiplied-alpha edges, which GTK would
        // reinterpret as straight RGBA and render as dark seams between tiles.
        pix = fz_new_pixmap_with_bbox(ctx, fz_device_rgb(ctx), bbox, nullptr, 0);
        fz_clear_pixmap_with_value(ctx, pix, 0xff);
        dev = fz_new_draw_device(ctx, ctm, pix);
        fz_rect scissor = fz_transform_rect(fz_make_rect(px0, py0, px1, py1), fz_invert_matrix(ctm));
        fz_run_display_list(ctx, dl, dev, fz_identity, scissor, nullptr);
        fz_close_device(ctx, dev);
        fz_drop_device(ctx, dev);
        dev = nullptr;

        size_t stride = static_cast<size_t>(pix->stride);
        size_t row_bytes = static_cast<size_t>(out_w) * 4;
        size_t total_bytes = row_bytes * static_cast<size_t>(out_h);
        auto *buf = static_cast<unsigned char *>(g_malloc(total_bytes));
        for (int row = 0; row < out_h; ++row) {
            const auto *src = pix->samples + static_cast<size_t>(row) * stride;
            auto *dst = buf + static_cast<size_t>(row) * row_bytes;
            for (int x = 0; x < out_w; ++x) {
                dst[x * 4 + 0] = src[x * 3 + 0];
                dst[x * 4 + 1] = src[x * 3 + 1];
                dst[x * 4 + 2] = src[x * 3 + 2];
                dst[x * 4 + 3] = 255;
            }
        }
        gbytes = g_bytes_new_take(buf, total_bytes);
    } fz_catch(ctx) {
        if (gbytes) {
            g_bytes_unref(gbytes);
            gbytes = nullptr;
        }
    }
    if (dev) fz_drop_device(ctx, dev);
    if (pix) fz_drop_pixmap(ctx, pix);
    return gbytes;
}

[[gnu::noinline]] bool fz_extract_cover_safe(fz_context *ctx,
                                             const char *src_path,
                                             const char *out_png,
                                             int target_h) {
    fz_document *volatile doc = nullptr;
    fz_page *volatile page = nullptr;
    fz_pixmap *volatile pix = nullptr;
    volatile bool ok = false;

    fz_try(ctx) {
        doc = fz_open_document(ctx, src_path);
        if (fz_is_document_reflowable(ctx, doc)) {
            fz_layout_document(ctx, doc, 480.0f, 680.0f, 14.0f);
        }
        if (fz_count_pages(ctx, doc) > 0) {
            page = fz_load_page(ctx, doc, 0);
            fz_rect b = fz_bound_page(ctx, page);
            float ph = std::max(1.0f, b.y1 - b.y0);
            float scale = static_cast<float>(target_h) / ph;
            fz_matrix ctm = fz_scale(scale, scale);
            pix = fz_new_pixmap_from_page(ctx, page, ctm, fz_device_rgb(ctx), 0);
            fz_save_pixmap_as_png(ctx, pix, out_png);
            ok = true;
        }
    } fz_catch(ctx) {
        ok = false;
    }
    if (pix) fz_drop_pixmap(ctx, pix);
    if (page) fz_drop_page(ctx, page);
    if (doc) fz_drop_document(ctx, doc);
    return ok;
}

void append_utf8(int cp, std::string &out) {
    if (cp < 0x80) {
        out.push_back(static_cast<char>(cp));
    } else if (cp < 0x800) {
        out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
        out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else {
        out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
}

RectF rect_from_quad(const fz_quad &q) {
    float x0 = std::min({q.ul.x, q.ur.x, q.ll.x, q.lr.x});
    float x1 = std::max({q.ul.x, q.ur.x, q.ll.x, q.lr.x});
    float y0 = std::min({q.ul.y, q.ur.y, q.ll.y, q.lr.y});
    float y1 = std::max({q.ul.y, q.ur.y, q.ll.y, q.lr.y});
    return {x0, y0, x1, y1};
}

bool is_word_cp(int cp) {
    if (cp >= '0' && cp <= '9') return true;
    if (cp >= 'A' && cp <= 'Z') return true;
    if (cp >= 'a' && cp <= 'z') return true;
    if (cp == '_' || cp == '-' || cp >= 0x80) return true;
    return false;
}

void build_toc_recursive(fz_context *ctx, fz_document *doc, fz_outline *node, std::vector<TocNode> &out) {
    for (fz_outline *cur = node; cur != nullptr; cur = cur->next) {
        TocNode item;
        item.title = cur->title ? cur->title : "";
        int p0 = fz_outline_page_safe(ctx, doc, cur->page);
        item.page = p0 >= 0 ? (p0 + 1) : 1;
        if (cur->down) {
            build_toc_recursive(ctx, doc, cur->down, item.children);
        }
        out.push_back(std::move(item));
    }
}

std::string ascii_lower(std::string_view sv) {
    std::string out(sv);
    for (char &c : out) {
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    return out;
}

// std::clamp does not reject NaN, and casting a NaN/huge double to int is UB.
double finite_clamp(double v, double lo, double hi) {
    if (!std::isfinite(v)) return lo;
    return std::clamp(v, lo, hi);
}

int bounded_dim(double size, double zoom) {
    if (!std::isfinite(size) || !std::isfinite(zoom) || size <= 0.0 || zoom <= 0.0) return 1;
    double v = std::ceil(size * zoom);
    double cap = 16777216.0;
    if (v > cap) return static_cast<int>(cap);
    return std::max(1, static_cast<int>(v));
}

int bounded_offset(double v) {
    if (!std::isfinite(v)) return 0;
    double cap = 16777216.0;
    if (v > cap) return static_cast<int>(cap);
    if (v < -cap) return -static_cast<int>(cap);
    return static_cast<int>(v);
}

} // namespace

MuPdfGlobal &MuPdfGlobal::instance() {
    static MuPdfGlobal inst;
    return inst;
}

MuPdfGlobal::MuPdfGlobal() {
    locks_ctx_.user = this;
    locks_ctx_.lock = lock_fn;
    locks_ctx_.unlock = unlock_fn;
    base_ctx_ = fz_new_context(nullptr, &locks_ctx_, FZ_STORE_DEFAULT);
    if (base_ctx_) {
        fz_register_handlers_safe(base_ctx_);
    }
}

MuPdfGlobal::~MuPdfGlobal() {
    if (base_ctx_) {
        fz_drop_context(base_ctx_);
        base_ctx_ = nullptr;
    }
}

void MuPdfGlobal::lock_fn(void *user, int lock) {
    auto *self = static_cast<MuPdfGlobal *>(user);
    if (lock >= 0 && lock < FZ_LOCK_MAX) {
        self->locks_[lock].lock();
    }
}

void MuPdfGlobal::unlock_fn(void *user, int lock) {
    auto *self = static_cast<MuPdfGlobal *>(user);
    if (lock >= 0 && lock < FZ_LOCK_MAX) {
        self->locks_[lock].unlock();
    }
}

fz_context *MuPdfGlobal::base_ctx() {
    return base_ctx_;
}

fz_context *MuPdfGlobal::thread_ctx() {
    struct ThreadCtxHolder {
        fz_context *ctx = nullptr;
        ~ThreadCtxHolder() {
            if (ctx) {
                fz_drop_context(ctx);
                ctx = nullptr;
            }
        }
    };
    thread_local ThreadCtxHolder holder;
    if (!holder.ctx && base_ctx_) {
        holder.ctx = fz_clone_context(base_ctx_);
    }
    return holder.ctx;
}

MuPdfDocState::~MuPdfDocState() {
    clear_tiles();
    std::lock_guard lk(doc_mu_);
    clear_doc_caches_locked();
    if (doc_ && doc_ctx_) {
        fz_drop_document(doc_ctx_, doc_);
        doc_ = nullptr;
    }
    if (doc_ctx_) {
        fz_drop_context(doc_ctx_);
        doc_ctx_ = nullptr;
    }
}

void MuPdfDocState::clear_doc_caches_locked() {
    // Display lists use the base context (survives reload); stext pages use doc_ctx_.
    fz_context *dl_ctx = MuPdfGlobal::instance().base_ctx();
    if (dl_ctx) {
        for (auto &dl : dl_lru_) {
            if (dl.list) fz_drop_display_list(dl_ctx, dl.list);
        }
    }
    if (doc_ctx_) {
        for (auto &st : stext_lru_) {
            if (st.raw) fz_drop_stext_page(doc_ctx_, st.raw);
        }
    }
    dl_lru_.clear();
    stext_lru_.clear();
    content_bbox_cache_.clear();
    page_label_cache_.clear();
}

void MuPdfDocState::clear_tiles() {
    for (auto &entry : tile_lru_) {
        if (entry.texture) {
            g_object_unref(entry.texture);
            entry.texture = nullptr;
        }
    }
    tile_lru_.clear();
    tile_map_.clear();
    // Epoch bump makes in-flight jobs discard results instead of writing stale caches.
    ++tile_epoch_;
    in_flight_.clear();
    failed_tiles_.clear();
    tile_bytes_used_ = 0;
}

std::shared_ptr<MuPdfDocState> MuPdfDocState::open(const std::string &path, std::string &err_out) {
    fz_context *base = MuPdfGlobal::instance().base_ctx();
    if (!base) {
        err_out = "MuPDF global context unavailable";
        return nullptr;
    }
    auto state = std::shared_ptr<MuPdfDocState>(new MuPdfDocState());
    state->path_ = path;
    state->doc_ctx_ = fz_clone_context(base);
    if (!state->doc_ctx_) {
        err_out = "failed to clone MuPDF context";
        return nullptr;
    }

    char mupdf_err[512] = {0};
    state->doc_ = fz_open_doc_safe(state->doc_ctx_, state->path_.c_str(), mupdf_err, sizeof(mupdf_err));
    if (!state->doc_) {
        err_out = mupdf_err[0] ? mupdf_err : ("failed to open document: " + path);
        return nullptr;
    }

    if (fz_needs_password_safe(state->doc_ctx_, state->doc_) != 0) {
        std::lock_guard lk(state->doc_mu_);
        state->needs_password_ = true;
        state->title_ = std::filesystem::path(path).filename().string();
        state->page_count_ = 0;
        return state;
    }

    std::lock_guard lk(state->doc_mu_);
    if (!state->load_metadata_and_pages_locked(err_out)) {
        return nullptr;
    }
    return state;
}

bool MuPdfDocState::needs_password() const {
    std::lock_guard lk(doc_mu_);
    return needs_password_;
}

bool MuPdfDocState::authenticate(const std::string &password) {
    bool cleared = false;
    {
        std::lock_guard lk(doc_mu_);
        if (!doc_ || !doc_ctx_) return false;
        if (!needs_password_) return true;
        if (fz_authenticate_password_safe(doc_ctx_, doc_, password.c_str()) <= 0) {
            return false;
        }
        password_ = password;
        needs_password_ = false;
        std::string err;
        if (!load_metadata_and_pages_locked(err)) {
            return false;
        }
        ++layout_gen_;
        cleared = true;
    }
    if (cleared) clear_tiles();
    return true;
}

bool MuPdfDocState::load_metadata_and_pages_locked(std::string &err_out) {
    char title_buf[512] = {0};
    char err_buf[512] = {0};
    int n_pages = 0;
    int is_reflow = 0;

    if (!fz_load_meta_safe(doc_ctx_, doc_, epub_w_, epub_h_, epub_em_,
                           &n_pages, &is_reflow, title_buf, sizeof(title_buf), err_buf, sizeof(err_buf))) {
        err_out = err_buf[0] ? err_buf : "failed reading document metadata";
        return false;
    }

    reflowable_ = (is_reflow != 0);
    page_count_ = std::max(0, n_pages);
    if (title_buf[0] != '\0') {
        title_ = title_buf;
    } else {
        title_ = std::filesystem::path(path_).filename().string();
    }

    page_rects_.clear();
    page_rects_.resize(static_cast<size_t>(page_count_), RectF{0, 0, 595.0f, 842.0f});
    for (int i = 0; i < page_count_; ++i) {
        page_rects_[static_cast<size_t>(i)] = fz_bound_page_safe(doc_ctx_, doc_, i);
    }
    return true;
}

bool MuPdfDocState::reload(std::string &err_out) {
    std::string css_copy, pw_copy, path_copy;
    bool use_doc = true;
    float ew = 595.0f, eh = 842.0f, eem = 14.0f;
    {
        std::lock_guard lk(doc_mu_);
        path_copy = path_;
        css_copy = user_css_;
        pw_copy = password_;
        use_doc = use_doc_css_;
        ew = epub_w_;
        eh = epub_h_;
        eem = epub_em_;
    }

    fz_context *base = MuPdfGlobal::instance().base_ctx();
    fz_context *tmp_ctx = base ? fz_clone_context(base) : nullptr;
    if (!tmp_ctx) {
        err_out = "failed cloning MuPDF context";
        return false;
    }
    char err_buf[512] = {0};
    fz_document *tmp_doc = fz_reload_doc_safe(tmp_ctx, path_copy.c_str(), css_copy.c_str(), use_doc ? 1 : 0, err_buf, sizeof(err_buf));
    if (!tmp_doc) {
        err_out = err_buf[0] ? err_buf : "reload failed";
        fz_drop_context(tmp_ctx);
        return false;
    }
    if (fz_needs_password_safe(tmp_ctx, tmp_doc) != 0) {
        if (pw_copy.empty() || fz_authenticate_password_safe(tmp_ctx, tmp_doc, pw_copy.c_str()) <= 0) {
            err_out = "reloaded document requires password";
            fz_drop_document(tmp_ctx, tmp_doc);
            fz_drop_context(tmp_ctx);
            return false;
        }
    }

    char title_buf[512] = {0};
    int n_pages = 0, is_reflow = 0;
    if (!fz_load_meta_safe(tmp_ctx, tmp_doc, ew, eh, eem, &n_pages, &is_reflow,
                           title_buf, sizeof(title_buf), err_buf, sizeof(err_buf)) ||
        n_pages <= 0) {
        err_out = err_buf[0] ? err_buf : "reloaded document is invalid or empty";
        fz_drop_document(tmp_ctx, tmp_doc);
        fz_drop_context(tmp_ctx);
        return false;
    }

    std::vector<RectF> next_rects(static_cast<size_t>(n_pages), RectF{0, 0, 595.0f, 842.0f});
    for (int i = 0; i < n_pages; ++i) {
        next_rects[static_cast<size_t>(i)] = fz_bound_page_safe(tmp_ctx, tmp_doc, i);
    }

    clear_tiles();
    {
        std::lock_guard lk(doc_mu_);
        clear_doc_caches_locked();
        if (doc_ && doc_ctx_) {
            fz_drop_document(doc_ctx_, doc_);
            doc_ = nullptr;
        }
        if (doc_ctx_) {
            fz_drop_context(doc_ctx_);
            doc_ctx_ = nullptr;
        }
        doc_ctx_ = tmp_ctx;
        doc_ = tmp_doc;
        needs_password_ = false;
        reflowable_ = (is_reflow != 0);
        page_count_ = n_pages;
        if (title_buf[0] != '\0') title_ = title_buf;
        page_rects_ = std::move(next_rects);
        ++layout_gen_;
    }
    return true;
}

void MuPdfDocState::reload_async(WorkerPool &pool, std::function<void(bool ok, std::string err)> cb) {
    auto self = shared_from_this();
    std::string css_copy, pw_copy, path_copy;
    bool use_doc = true;
    float ew = 595.0f, eh = 842.0f, eem = 14.0f;
    {
        std::lock_guard lk(doc_mu_);
        path_copy = path_;
        css_copy = user_css_;
        pw_copy = password_;
        use_doc = use_doc_css_;
        ew = epub_w_;
        eh = epub_h_;
        eem = epub_em_;
    }

    pool.post_background([self, path_copy, css_copy, pw_copy, use_doc, ew, eh, eem, cb = std::move(cb)]() mutable {
        std::string err_out;
        bool ok = false;
        fz_context *base = MuPdfGlobal::instance().base_ctx();
        fz_context *tmp_ctx = base ? fz_clone_context(base) : nullptr;
        if (!tmp_ctx) {
            err_out = "failed cloning MuPDF context";
        } else {
            char err_buf[512] = {0};
            fz_document *tmp_doc = fz_reload_doc_safe(tmp_ctx, path_copy.c_str(), css_copy.c_str(), use_doc ? 1 : 0, err_buf, sizeof(err_buf));
            if (!tmp_doc) {
                err_out = err_buf[0] ? err_buf : "reload failed";
                fz_drop_context(tmp_ctx);
            } else {
                bool auth_ok = true;
                if (fz_needs_password_safe(tmp_ctx, tmp_doc) != 0) {
                    if (pw_copy.empty() || fz_authenticate_password_safe(tmp_ctx, tmp_doc, pw_copy.c_str()) <= 0) {
                        auth_ok = false;
                        err_out = "reloaded document requires password";
                    }
                }
                char title_buf[512] = {0};
                int n_pages = 0, is_reflow = 0;
                if (auth_ok &&
                    fz_load_meta_safe(tmp_ctx, tmp_doc, ew, eh, eem, &n_pages, &is_reflow,
                                      title_buf, sizeof(title_buf), err_buf, sizeof(err_buf)) &&
                    n_pages > 0) {
                    std::vector<RectF> next_rects(static_cast<size_t>(n_pages), RectF{0, 0, 595.0f, 842.0f});
                    for (int i = 0; i < n_pages; ++i) {
                        next_rects[static_cast<size_t>(i)] = fz_bound_page_safe(tmp_ctx, tmp_doc, i);
                    }
                    std::lock_guard lk(self->doc_mu_);
                    self->clear_doc_caches_locked();
                    if (self->doc_ && self->doc_ctx_) {
                        fz_drop_document(self->doc_ctx_, self->doc_);
                    }
                    if (self->doc_ctx_) {
                        fz_drop_context(self->doc_ctx_);
                    }
                    self->doc_ctx_ = tmp_ctx;
                    self->doc_ = tmp_doc;
                    self->needs_password_ = false;
                    self->reflowable_ = (is_reflow != 0);
                    self->page_count_ = n_pages;
                    if (title_buf[0] != '\0') self->title_ = title_buf;
                    self->page_rects_ = std::move(next_rects);
                    ++self->layout_gen_;
                    ok = true;
                } else {
                    if (err_out.empty()) err_out = err_buf[0] ? err_buf : "reloaded document is invalid";
                    fz_drop_document(tmp_ctx, tmp_doc);
                    fz_drop_context(tmp_ctx);
                }
            }
        }

        WorkerPool::post_main([self, ok, err_out = std::move(err_out), cb = std::move(cb)]() mutable {
            if (ok) self->clear_tiles();
            if (cb) cb(ok, err_out);
        });
    });
}

std::string MuPdfDocState::title() const {
    std::lock_guard lk(doc_mu_);
    return title_;
}

int MuPdfDocState::page_count() const {
    std::lock_guard lk(doc_mu_);
    return page_count_;
}

uint64_t MuPdfDocState::layout_gen() const {
    std::lock_guard lk(doc_mu_);
    return layout_gen_;
}

RectF MuPdfDocState::page_rect(int page_1b) const {
    std::lock_guard lk(doc_mu_);
    if (page_count_ <= 0) return {0, 0, 595.0f, 842.0f};
    int idx = std::clamp(page_1b - 1, 0, page_count_ - 1);
    return page_rects_[static_cast<size_t>(idx)];
}

RectF MuPdfDocState::page_content_bbox(int page_1b) const {
    std::lock_guard lk(doc_mu_);
    if (page_count_ <= 0) return {0, 0, 595.0f, 842.0f};
    int idx = std::clamp(page_1b - 1, 0, page_count_ - 1);
    if (auto it = content_bbox_cache_.find(idx); it != content_bbox_cache_.end()) {
        return it->second;
    }
    RectF fallback = page_rects_[static_cast<size_t>(idx)];
    fz_display_list *dl = const_cast<MuPdfDocState *>(this)->get_display_list_locked(idx);
    RectF bbox = fallback;
    if (dl && fz_compute_dl_bbox_safe(MuPdfGlobal::instance().base_ctx(), dl, &bbox)) {
        bbox.x0 = std::max(fallback.x0, bbox.x0 - 8.0f);
        bbox.y0 = std::max(fallback.y0, bbox.y0 - 8.0f);
        bbox.x1 = std::min(fallback.x1, bbox.x1 + 8.0f);
        bbox.y1 = std::min(fallback.y1, bbox.y1 + 8.0f);
    } else {
        bbox = fallback;
    }
    content_bbox_cache_[idx] = bbox;
    return bbox;
}

std::string MuPdfDocState::page_label(int page_1b) const {
    std::lock_guard lk(doc_mu_);
    if (!doc_ || !doc_ctx_ || page_1b < 1 || page_1b > page_count_) return {};
    int idx = page_1b - 1;
    if (auto it = page_label_cache_.find(idx); it != page_label_cache_.end()) {
        return it->second;
    }
    char buf[128] = {0};
    fz_page_label_safe(doc_ctx_, doc_, idx, buf, sizeof(buf));
    std::string lbl(buf);
    page_label_cache_[idx] = lbl;
    return lbl;
}

std::vector<TocNode> MuPdfDocState::toc() const {
    std::lock_guard lk(doc_mu_);
    std::vector<TocNode> result;
    if (!doc_ || !doc_ctx_) return result;

    if (fz_outline *outline = fz_load_outline_safe(doc_ctx_, doc_)) {
        build_toc_recursive(doc_ctx_, doc_, outline, result);
        fz_drop_outline(doc_ctx_, outline);
    }
    return result;
}

std::vector<DocLink> MuPdfDocState::links(int page_1b) const {
    std::lock_guard lk(doc_mu_);
    std::vector<DocLink> out;
    if (!doc_ || !doc_ctx_ || page_1b < 1 || page_1b > page_count_) return out;

    fz_link *head = fz_load_links_safe(doc_ctx_, doc_, page_1b - 1);
    for (fz_link *l = head; l != nullptr; l = l->next) {
        DocLink item;
        item.x0 = l->rect.x0;
        item.y0 = l->rect.y0;
        item.x1 = l->rect.x1;
        item.y1 = l->rect.y1;
        item.uri = l->uri ? l->uri : "";
        item.external = fz_is_external_link(doc_ctx_, item.uri.c_str()) != 0;
        if (!item.external && !item.uri.empty()) {
            float dx = 0.0f, dy = 0.0f;
            int p0 = fz_resolve_link_dest_safe(doc_ctx_, doc_, item.uri.c_str(), &dx, &dy);
            if (p0 >= 0) {
                item.dest_page = p0 + 1;
                item.dest_x = dx;
                item.dest_y = dy;
            }
        }
        out.push_back(std::move(item));
    }
    if (head) {
        fz_drop_link(doc_ctx_, head);
    }
    return out;
}

fz_display_list *MuPdfDocState::get_display_list_locked(int page_0b) {
    for (auto it = dl_lru_.begin(); it != dl_lru_.end(); ++it) {
        if (it->page_0b == page_0b) {
            dl_lru_.splice(dl_lru_.begin(), dl_lru_, it);
            return it->list;
        }
    }

    // Always use the base context for display lists so reload cannot free a live list.
    fz_context *dl_ctx = MuPdfGlobal::instance().base_ctx();
    if (!dl_ctx || !doc_ctx_ || !doc_) return nullptr;
    RectF mb{};
    fz_display_list *dl = fz_build_display_list_safe(dl_ctx, doc_, page_0b, &mb);
    if (!dl) return nullptr;

    dl_lru_.push_front(CachedDisplayList{page_0b, dl, mb});
    while (dl_lru_.size() > kMaxDisplayLists) {
        auto &back = dl_lru_.back();
        if (back.list) fz_drop_display_list(dl_ctx, back.list);
        dl_lru_.pop_back();
    }
    return dl;
}

const MuPdfDocState::CachedStext *MuPdfDocState::get_stext_locked(fz_context *ctx, int page_0b) {
    for (auto it = stext_lru_.begin(); it != stext_lru_.end(); ++it) {
        if (it->page_0b == page_0b) {
            stext_lru_.splice(stext_lru_.begin(), stext_lru_, it);
            return &(*it);
        }
    }

    fz_stext_page *st = fz_build_stext_safe(ctx, doc_, page_0b);
    if (!st) return nullptr;

    CachedStext entry;
    entry.page_0b = page_0b;
    entry.raw = st;

    int block_id = 0;
    int line_id = 0;
    for (fz_stext_block *b = st->first_block; b != nullptr; b = b->next, ++block_id) {
        if (b->type != FZ_STEXT_BLOCK_TEXT) continue;
        for (fz_stext_line *l = b->u.t.first_line; l != nullptr; l = l->next, ++line_id) {
            for (fz_stext_char *c = l->first_char; c != nullptr; c = c->next) {
                CachedChar ch;
                ch.cp = c->c;
                append_utf8(c->c, ch.utf8);
                ch.bbox = rect_from_quad(c->quad);
                ch.line_id = line_id;
                ch.block_id = block_id;
                entry.chars.push_back(std::move(ch));
            }
        }
    }

    stext_lru_.push_front(std::move(entry));
    while (stext_lru_.size() > kMaxStextPages) {
        auto &back = stext_lru_.back();
        if (back.raw) fz_drop_stext_page(doc_ctx_, back.raw);
        stext_lru_.pop_back();
    }
    return &stext_lru_.front();
}

StextRangeResult MuPdfDocState::stext_range(int page_1b, int start_idx, int end_idx) const {
    std::lock_guard lk(doc_mu_);
    StextRangeResult res;
    if (!doc_ || !doc_ctx_ || page_1b < 1 || page_1b > page_count_) return res;

    const CachedStext *st = const_cast<MuPdfDocState *>(this)->get_stext_locked(doc_ctx_, page_1b - 1);
    if (!st) return res;

    int n = static_cast<int>(st->chars.size());
    res.total_chars = n;
    if (n == 0) return res;

    int s = std::clamp(start_idx, 0, n);
    int e = (end_idx < 0) ? n : std::clamp(end_idx, 0, n);
    if (s > e) std::swap(s, e);

    int prev_line = -1;
    int prev_block = -1;
    RectF cur_quad{};
    bool has_cur_quad = false;

    for (int i = s; i < e; ++i) {
        const auto &ch = st->chars[static_cast<size_t>(i)];
        if (prev_line >= 0) {
            if (ch.block_id != prev_block || ch.line_id != prev_line) {
                res.text.push_back('\n');
            }
        }
        res.text += ch.utf8;

        if (!has_cur_quad) {
            cur_quad = ch.bbox;
            has_cur_quad = true;
        } else if (ch.line_id == prev_line && ch.block_id == prev_block) {
            cur_quad.x0 = std::min(cur_quad.x0, ch.bbox.x0);
            cur_quad.y0 = std::min(cur_quad.y0, ch.bbox.y0);
            cur_quad.x1 = std::max(cur_quad.x1, ch.bbox.x1);
            cur_quad.y1 = std::max(cur_quad.y1, ch.bbox.y1);
        } else {
            res.quads.push_back(cur_quad);
            cur_quad = ch.bbox;
        }

        prev_line = ch.line_id;
        prev_block = ch.block_id;
    }
    if (has_cur_quad) {
        res.quads.push_back(cur_quad);
    }
    return res;
}

namespace {
StextHit fill_hit_from_idx(const std::vector<MuPdfDocState::CachedChar> &chars, int idx, bool extract_word) {
    StextHit hit;
    if (idx < 0 || idx >= static_cast<int>(chars.size())) return hit;
    hit.valid = true;
    hit.char_idx = idx;
    hit.char_bbox = chars[static_cast<size_t>(idx)].bbox;

    const auto &anchor = chars[static_cast<size_t>(idx)];
    // Line bounds (inclusive start, exclusive end)
    int ls = idx;
    int le = idx + 1;
    while (ls > 0 && chars[static_cast<size_t>(ls - 1)].line_id == anchor.line_id) --ls;
    while (le < static_cast<int>(chars.size()) && chars[static_cast<size_t>(le)].line_id == anchor.line_id) ++le;
    hit.line_start = ls;
    hit.line_end = le;

    if (extract_word && is_word_cp(anchor.cp)) {
        int lo = idx;
        int hi = idx;
        while (lo > 0) {
            const auto &prev = chars[static_cast<size_t>(lo - 1)];
            if (prev.line_id != anchor.line_id || !is_word_cp(prev.cp)) break;
            --lo;
        }
        while (hi + 1 < static_cast<int>(chars.size())) {
            const auto &nxt = chars[static_cast<size_t>(hi + 1)];
            if (nxt.line_id != anchor.line_id || !is_word_cp(nxt.cp)) break;
            ++hi;
        }
        RectF wb = chars[static_cast<size_t>(lo)].bbox;
        for (int k = lo; k <= hi; ++k) {
            const auto &c = chars[static_cast<size_t>(k)];
            hit.word += c.utf8;
            wb.x0 = std::min(wb.x0, c.bbox.x0);
            wb.y0 = std::min(wb.y0, c.bbox.y0);
            wb.x1 = std::max(wb.x1, c.bbox.x1);
            wb.y1 = std::max(wb.y1, c.bbox.y1);
        }
        hit.word_bbox = wb;
        hit.word_start = lo;
        hit.word_end = hi + 1;
    } else {
        hit.word_start = idx;
        hit.word_end = idx + 1;
        hit.word_bbox = hit.char_bbox;
    }
    return hit;
}
} // namespace

StextHit MuPdfDocState::stext_hit_test(int page_1b, float pt_x, float pt_y) const {
    std::lock_guard lk(doc_mu_);
    if (!doc_ || !doc_ctx_ || page_1b < 1 || page_1b > page_count_) return {};

    const CachedStext *st = const_cast<MuPdfDocState *>(this)->get_stext_locked(doc_ctx_, page_1b - 1);
    if (!st || st->chars.empty()) return {};

    int best_idx = -1;
    float best_dist2 = std::numeric_limits<float>::max();

    for (int i = 0; i < static_cast<int>(st->chars.size()); ++i) {
        const auto &r = st->chars[static_cast<size_t>(i)].bbox;
        float dx = 0.0f;
        if (pt_x < r.x0) dx = r.x0 - pt_x;
        else if (pt_x > r.x1) dx = pt_x - r.x1;
        float dy = 0.0f;
        if (pt_y < r.y0) dy = r.y0 - pt_y;
        else if (pt_y > r.y1) dy = pt_y - r.y1;
        float d2 = dx * dx + dy * dy;
        if (d2 < best_dist2) {
            best_dist2 = d2;
            best_idx = i;
            if (d2 == 0.0f) break;
        }
    }
    if (best_idx < 0) return {};

    return fill_hit_from_idx(st->chars, best_idx, best_dist2 <= 25.0f);
}

StextHit MuPdfDocState::stext_char_info(int page_1b, int char_idx) const {
    std::lock_guard lk(doc_mu_);
    if (!doc_ || !doc_ctx_ || page_1b < 1 || page_1b > page_count_) return {};
    const CachedStext *st = const_cast<MuPdfDocState *>(this)->get_stext_locked(doc_ctx_, page_1b - 1);
    if (!st || st->chars.empty()) return {};
    int idx = std::clamp(char_idx, 0, static_cast<int>(st->chars.size()) - 1);
    return fill_hit_from_idx(st->chars, idx, true);
}

namespace {
bool is_stext_ws(int cp) {
    return cp == ' ' || cp == '\t' || cp == '\n' || cp == '\r' || cp == '\v' || cp == '\f' ||
           cp == 0x00A0 || (cp >= 0x2000 && cp <= 0x200A) || cp == 0x202F || cp == 0x205F || cp == 0x3000;
}
} // namespace

std::vector<StextWord> MuPdfDocState::stext_words(int page_1b) const {
    std::lock_guard lk(doc_mu_);
    std::vector<StextWord> words;
    if (!doc_ || !doc_ctx_ || page_1b < 1 || page_1b > page_count_) return words;

    const CachedStext *st = const_cast<MuPdfDocState *>(this)->get_stext_locked(doc_ctx_, page_1b - 1);
    if (!st || !st->raw) return words;

    int next_idx = 0;
    int block_no = 0;
    for (fz_stext_block *b = st->raw->first_block; b != nullptr; b = b->next, ++block_no) {
        if (b->type != FZ_STEXT_BLOCK_TEXT) continue;
        int line_no = 0;
        for (fz_stext_line *l = b->u.t.first_line; l != nullptr; l = l->next, ++line_no) {
            std::string cur_text;
            RectF cur_rect{};
            bool has_char = false;

            auto flush_word = [&]() {
                if (!has_char || cur_text.empty()) {
                    cur_text.clear();
                    has_char = false;
                    return;
                }
                bool merged = false;
                if (!words.empty() &&
                    (words.back().block != block_no || words.back().line != line_no) &&
                    g_unichar_islower(g_utf8_get_char(cur_text.c_str()))) {
                    auto &prev_t = words.back().text;
                    if (prev_t.size() > 1 && prev_t.back() == '-') {
                        prev_t.pop_back();
                        prev_t += cur_text;
                        words.back().bboxes.push_back(cur_rect);
                        merged = true;
                    } else if (prev_t.size() > 2 && prev_t.ends_with("\xC2\xAD")) {
                        prev_t.resize(prev_t.size() - 2);
                        prev_t += cur_text;
                        words.back().bboxes.push_back(cur_rect);
                        merged = true;
                    }
                }
                if (!merged) {
                    StextWord w;
                    w.idx = next_idx++;
                    w.page = page_1b;
                    w.block = block_no;
                    w.line = line_no;
                    w.text = std::move(cur_text);
                    w.bboxes.push_back(cur_rect);
                    words.push_back(std::move(w));
                }
                cur_text.clear();
                has_char = false;
            };

            for (fz_stext_char *c = l->first_char; c != nullptr; c = c->next) {
                if (is_stext_ws(c->c)) {
                    flush_word();
                    continue;
                }
                RectF cb = rect_from_quad(c->quad);
                if (!has_char) {
                    cur_rect = cb;
                    has_char = true;
                } else {
                    cur_rect.x0 = std::min(cur_rect.x0, cb.x0);
                    cur_rect.y0 = std::min(cur_rect.y0, cb.y0);
                    cur_rect.x1 = std::max(cur_rect.x1, cb.x1);
                    cur_rect.y1 = std::max(cur_rect.y1, cb.y1);
                }
                append_utf8(c->c, cur_text);
            }
            flush_word();
        }
    }
    return words;
}

void MuPdfDocState::search_async(const std::string &query,
                                 const SearchOptions &opts,
                                 WorkerPool &pool,
                                 std::function<void(std::vector<SearchHit>)> cb) {
    auto self = shared_from_this();
    pool.post_background([self, query, opts, cb = std::move(cb)]() mutable {
        std::vector<SearchHit> results;
        if (!query.empty()) {
            bool case_sensitive = false;
            if (opts.case_mode == SearchCaseMode::Sensitive) {
                case_sensitive = true;
            } else if (opts.case_mode == SearchCaseMode::SmartCase) {
                case_sensitive = std::any_of(query.begin(), query.end(), [](unsigned char c) {
                    return std::isupper(c) != 0;
                });
            }

            std::regex rx;
            bool rx_valid = false;
            if (opts.regex) {
                try {
                    auto flags = std::regex::ECMAScript | std::regex::optimize;
                    if (!case_sensitive) flags |= std::regex::icase;
                    rx = std::regex(query, flags);
                    rx_valid = true;
                } catch (const std::regex_error &) {
                    rx_valid = false;
                }
            }

            std::string needle = case_sensitive ? query : ascii_lower(query);

            // Snapshot each page under doc_mu_ briefly; match outside the lock to keep UI responsive.
            int page_count = 0;
            {
                std::lock_guard lk(self->doc_mu_);
                page_count = self->page_count_;
            }

            if (!opts.regex || rx_valid) {
                for (int p = 0; p < page_count && results.size() < 1500; ++p) {
                    std::vector<CachedChar> chars;
                    {
                        std::lock_guard lk(self->doc_mu_);
                        if (!self->doc_ctx_ || !self->doc_ || p >= self->page_count_) continue;
                        const CachedStext *st = self->get_stext_locked(self->doc_ctx_, p);
                        if (!st) continue;
                        chars = st->chars;
                    }
                    if (chars.empty()) continue;

                    std::string page_str;
                    std::vector<int> byte_to_char;
                    page_str.reserve(chars.size() * 2);
                    int prev_line = -1;
                    int prev_block = -1;

                    for (int ci = 0; ci < static_cast<int>(chars.size()); ++ci) {
                        const auto &ch = chars[static_cast<size_t>(ci)];
                        if (prev_line >= 0 && (ch.line_id != prev_line || ch.block_id != prev_block)) {
                            page_str.push_back(' ');
                            byte_to_char.push_back(ci);
                        }
                        for (char b : ch.utf8) {
                            page_str.push_back(b);
                            byte_to_char.push_back(ci);
                        }
                        prev_line = ch.line_id;
                        prev_block = ch.block_id;
                    }

                    auto add_match = [&](size_t b_start, size_t b_end) {
                        if (b_start >= b_end || b_start >= byte_to_char.size()) return;
                        int c_start = byte_to_char[b_start];
                        int c_end = byte_to_char[std::min(b_end - 1, byte_to_char.size() - 1)];
                        if (c_start > c_end) std::swap(c_start, c_end);

                        RectF box = chars[static_cast<size_t>(c_start)].bbox;
                        for (int ci = c_start + 1; ci <= c_end; ++ci) {
                            const auto &chbox = chars[static_cast<size_t>(ci)].bbox;
                            box.x0 = std::min(box.x0, chbox.x0);
                            box.y0 = std::min(box.y0, chbox.y0);
                            box.x1 = std::max(box.x1, chbox.x1);
                            box.y1 = std::max(box.y1, chbox.y1);
                        }

                        SearchHit h;
                        h.page = p + 1;
                        h.bbox = box;
                        int slo = std::max(0, c_start - 24);
                        int shi = std::min(static_cast<int>(chars.size()), c_end + 36);
                        for (int ci = slo; ci < shi; ++ci) {
                            const auto &ch = chars[static_cast<size_t>(ci)];
                            h.snippet += (ch.cp == '\n' || ch.cp == '\r') ? " " : ch.utf8;
                        }
                        results.push_back(std::move(h));
                    };

                    if (opts.regex) {
                        auto it = std::sregex_iterator(page_str.begin(), page_str.end(), rx);
                        auto end_it = std::sregex_iterator();
                        for (; it != end_it; ++it) {
                            if (it->length() > 0) {
                                add_match(static_cast<size_t>(it->position()),
                                          static_cast<size_t>(it->position() + it->length()));
                            }
                            if (results.size() >= 1500) break;
                        }
                    } else {
                        std::string hay = case_sensitive ? page_str : ascii_lower(page_str);
                        size_t pos = 0;
                        while ((pos = hay.find(needle, pos)) != std::string::npos) {
                            add_match(pos, pos + needle.size());
                            pos += std::max<size_t>(1, needle.size());
                            if (results.size() >= 1500) break;
                        }
                    }
                }
            }
        }
        WorkerPool::post_main([cb = std::move(cb), results = std::move(results)]() mutable {
            if (cb) cb(std::move(results));
        });
    });
}

void MuPdfDocState::set_epub_css_async(const std::string &css,
                                       float layout_w,
                                       float layout_h,
                                       float layout_em,
                                       bool use_document_css,
                                       WorkerPool &pool,
                                       std::function<void(bool ok, std::string err)> cb) {
    auto self = shared_from_this();
    pool.post_background([self, css, layout_w, layout_h, layout_em, use_document_css, cb = std::move(cb)]() mutable {
        std::string err;
        bool ok = false;
        {
            std::lock_guard lk(self->doc_mu_);
            if (!self->doc_ctx_ || !self->doc_) {
                err = "document unavailable";
            } else {
                const std::string prev_css = self->user_css_;
                const float prev_w = self->epub_w_;
                const float prev_h = self->epub_h_;
                const float prev_em = self->epub_em_;
                const bool prev_use_doc = self->use_doc_css_;

                char err_buf[512] = {0};
                if (!fz_apply_epub_css_safe(self->doc_ctx_, self->doc_, css.c_str(),
                                            layout_w, layout_h, layout_em,
                                            use_document_css ? 1 : 0,
                                            err_buf, sizeof(err_buf))) {
                    err = err_buf[0] ? err_buf : "EPUB CSS layout failed";
                } else {
                    // Commit layout state only after MuPDF accepts the new CSS.
                    self->user_css_ = css;
                    self->epub_w_ = layout_w;
                    self->epub_h_ = layout_h;
                    self->epub_em_ = layout_em;
                    self->use_doc_css_ = use_document_css;
                    self->clear_doc_caches_locked();
                    if (self->load_metadata_and_pages_locked(err)) {
                        ++self->layout_gen_;
                        ok = true;
                    } else {
                        char rollback_err[512] = {0};
                        fz_apply_epub_css_safe(self->doc_ctx_, self->doc_, prev_css.c_str(),
                                               prev_w, prev_h, prev_em, prev_use_doc ? 1 : 0,
                                               rollback_err, sizeof(rollback_err));
                        self->user_css_ = prev_css;
                        self->epub_w_ = prev_w;
                        self->epub_h_ = prev_h;
                        self->epub_em_ = prev_em;
                        self->use_doc_css_ = prev_use_doc;
                        self->clear_doc_caches_locked();
                        if (err.empty()) err = "EPUB CSS layout failed";
                    }
                }
            }
        }
        WorkerPool::post_main([self, ok, err = std::move(err), cb = std::move(cb)]() mutable {
            if (ok) self->clear_tiles();
            if (cb) cb(ok, err);
        });
    });
}

void MuPdfDocState::render_region_async(int page_1b,
                                        RectF bbox,
                                        float scale,
                                        WorkerPool &pool,
                                        std::function<void(GBytes *bytes, int w, int h, std::string err)> cb) {
    auto self = shared_from_this();
    pool.post_background([self, page_1b, bbox, scale, cb = std::move(cb)]() mutable {
        GBytes *bytes = nullptr;
        int w = 0, h = 0;
        std::string err;

        fz_context *ctx = MuPdfGlobal::instance().thread_ctx();
        fz_context *dl_ctx = MuPdfGlobal::instance().base_ctx();
        fz_display_list *dl = nullptr;
        RectF pr{};

        {
            std::lock_guard lk(self->doc_mu_);
            if (dl_ctx && self->doc_ && page_1b >= 1 && page_1b <= self->page_count_) {
                dl = self->get_display_list_locked(page_1b - 1);
                if (dl) {
                    fz_keep_display_list(dl_ctx, dl);
                    pr = self->page_rects_[static_cast<size_t>(page_1b - 1)];
                }
            }
        }

        if (!dl || !ctx || !dl_ctx) {
            err = "render-region: invalid page or display list";
        } else {
            float zoom = static_cast<float>(finite_clamp(scale, 0.5, 4.0));
            bool finite_rect = std::isfinite(pr.x0) && std::isfinite(pr.y0) &&
                               std::isfinite(pr.x1) && std::isfinite(pr.y1) &&
                               std::isfinite(bbox.x0) && std::isfinite(bbox.y0) &&
                               std::isfinite(bbox.x1) && std::isfinite(bbox.y1);
            if (!finite_rect) {
                err = "render-region: invalid rectangle";
            } else {
                float rx0 = std::max(pr.x0, bbox.x0);
                float ry0 = std::max(pr.y0, bbox.y0);
                float rx1 = std::min(pr.x1, bbox.x1);
                float ry1 = std::min(pr.y1, bbox.y1);
                if (rx1 <= rx0 + 1.0f || ry1 <= ry0 + 1.0f) {
                    rx0 = pr.x0;
                    ry0 = pr.y0;
                    rx1 = pr.x1;
                    ry1 = std::min(pr.y1, pr.y0 + 180.0f);
                }
                int px0 = bounded_offset((rx0 - pr.x0) * zoom);
                int py0 = bounded_offset((ry0 - pr.y0) * zoom);
                int px1 = bounded_offset((rx1 - pr.x0) * zoom);
                int py1 = bounded_offset((ry1 - pr.y0) * zoom);
                constexpr int64_t kDimCap = std::numeric_limits<int>::max() - 8;
                w = static_cast<int>(std::clamp<int64_t>(static_cast<int64_t>(px1) - px0, 1, kDimCap));
                h = static_cast<int>(std::clamp<int64_t>(static_cast<int64_t>(py1) - py0, 1, kDimCap));
                // Base-context display lists are safe to render from a worker context.
                bytes = fz_render_tile_safe(ctx, dl, pr, zoom, px0, py0, px0 + w, py0 + h);
                if (!bytes) err = "render-region rasterization failed";
            }
        }

        if (dl && dl_ctx) {
            std::lock_guard lk(self->doc_mu_);
            fz_drop_display_list(dl_ctx, dl);
        }

        WorkerPool::post_main([bytes, w, h, err = std::move(err), cb = std::move(cb)]() mutable {
            if (cb) cb(bytes, w, h, err);
            else if (bytes) g_bytes_unref(bytes);
        });
    });
}

bool MuPdfDocState::render_page_rgba_sync(int page_1b,
                                          float dpi,
                                          std::vector<uint8_t> &rgba_out,
                                          int &w_out,
                                          int &h_out,
                                          RectF &page_rect_out) const {
    fz_context *ctx = MuPdfGlobal::instance().thread_ctx();
    fz_context *dl_ctx = MuPdfGlobal::instance().base_ctx();
    fz_display_list *dl = nullptr;
    RectF pr{};

    {
        std::lock_guard lk(doc_mu_);
        if (!ctx || !dl_ctx || !doc_ || page_1b < 1 || page_1b > page_count_) return false;
        dl = const_cast<MuPdfDocState *>(this)->get_display_list_locked(page_1b - 1);
        if (!dl) return false;
        fz_keep_display_list(dl_ctx, dl);
        pr = page_rects_[static_cast<size_t>(page_1b - 1)];
    }

    float zoom = static_cast<float>(finite_clamp(static_cast<double>(dpi) / 72.0, 1.0, 5.0));
    int pw = bounded_dim(pr.x1 - pr.x0, zoom);
    int ph = bounded_dim(pr.y1 - pr.y0, zoom);
    GBytes *gb = fz_render_tile_safe(ctx, dl, pr, zoom, 0, 0, pw, ph);

    {
        std::lock_guard lk(doc_mu_);
        fz_drop_display_list(dl_ctx, dl);
    }

    if (!gb) return false;
    gsize sz = 0;
    const void *raw = g_bytes_get_data(gb, &sz);
    rgba_out.assign(static_cast<const uint8_t *>(raw), static_cast<const uint8_t *>(raw) + sz);
    g_bytes_unref(gb);
    w_out = pw;
    h_out = ph;
    page_rect_out = pr;
    return true;
}

void MuPdfDocState::extract_cover_async(const std::string &src_path,
                                        const std::string &out_png_path,
                                        int target_h,
                                        WorkerPool &pool,
                                        std::function<void(bool ok, std::string out_path)> cb) {
    pool.post_background([src_path, out_png_path, target_h, cb = std::move(cb)]() mutable {
        bool ok = false;
        std::error_code ec;
        if (std::filesystem::exists(out_png_path, ec) && std::filesystem::file_size(out_png_path, ec) > 0) {
            ok = true;
        } else {
            auto parent = std::filesystem::path(out_png_path).parent_path();
            if (!parent.empty()) std::filesystem::create_directories(parent, ec);
            if (fz_context *ctx = MuPdfGlobal::instance().thread_ctx()) {
                ok = fz_extract_cover_safe(ctx, src_path.c_str(), out_png_path.c_str(), std::clamp(target_h, 64, 600));
            }
        }
        WorkerPool::post_main([ok, out_png_path, cb = std::move(cb)]() mutable {
            if (cb) cb(ok, out_png_path);
        });
    });
}

void MuPdfDocState::evict_tiles_if_needed() {
    while (tile_bytes_used_ > kMaxTileBytes && !tile_lru_.empty()) {
        auto &back = tile_lru_.back();
        tile_map_.erase(back.key);
        tile_bytes_used_ -= back.bytes;
        if (back.texture) {
            g_object_unref(back.texture);
            back.texture = nullptr;
        }
        tile_lru_.pop_back();
    }
}

GdkTexture *MuPdfDocState::get_or_request_tile(int page_1b,
                                                int scale_bucket,
                                                int tile_x,
                                                int tile_y,
                                                WorkerPool &pool,
                                                std::function<void()> on_ready) {
    uint64_t gen = 0;
    int page_count = 0;
    {
        // doc_mu_ guards these; the tile cache itself is main-thread-only.
        std::lock_guard lk(doc_mu_);
        gen = layout_gen_;
        page_count = page_count_;
    }
    if (page_1b < 1 || page_1b > page_count) return nullptr;
    TileKey key{gen, page_1b - 1, scale_bucket, tile_x, tile_y};

    // Cache terminal failures per key to avoid a 100% CPU re-request loop.
    if (failed_tiles_.contains(key)) return nullptr;
    if (auto it = tile_map_.find(key); it != tile_map_.end()) {
        tile_lru_.splice(tile_lru_.begin(), tile_lru_, it->second);
        return it->second->texture;
    }

    if (in_flight_.contains(key)) {
        return nullptr;
    }
    in_flight_.insert(key);
    const uint64_t epoch = tile_epoch_;

    auto self = shared_from_this();
    pool.post_background([self, key, epoch, on_ready = std::move(on_ready)]() mutable {
        GBytes *gbytes = nullptr;
        int out_w = 0;
        int out_h = 0;

        fz_context *ctx = MuPdfGlobal::instance().thread_ctx();
        fz_context *dl_ctx = MuPdfGlobal::instance().base_ctx();
        fz_display_list *dl = nullptr;
        RectF pr{};
        bool active = false;

        {
            std::lock_guard lk(self->doc_mu_);
            if (ctx && dl_ctx && self->doc_ && self->layout_gen_ == key.gen &&
                key.page >= 0 && key.page < self->page_count_) {
                dl = self->get_display_list_locked(key.page);
                if (dl) {
                    fz_keep_display_list(dl_ctx, dl);
                    pr = self->page_rects_[static_cast<size_t>(key.page)];
                    active = std::isfinite(pr.x0) && std::isfinite(pr.y0) &&
                             std::isfinite(pr.x1) && std::isfinite(pr.y1);
                }
            }
        }

        if (active && dl && ctx) {
            float zoom = static_cast<float>(key.scale_bucket) / 100.0f;
            int full_w = bounded_dim(pr.x1 - pr.x0, zoom);
            int full_h = bounded_dim(pr.y1 - pr.y0, zoom);
            int64_t px0_64 = static_cast<int64_t>(key.tile_x) * kTileSize;
            int64_t py0_64 = static_cast<int64_t>(key.tile_y) * kTileSize;
            if (px0_64 >= 0 && py0_64 >= 0 && px0_64 < full_w && py0_64 < full_h) {
                int px0 = static_cast<int>(px0_64);
                int py0 = static_cast<int>(py0_64);
                int px1 = std::min(full_w, px0 + kTileSize);
                int py1 = std::min(full_h, py0 + kTileSize);
                out_w = px1 - px0;
                out_h = py1 - py0;
                gbytes = fz_render_tile_safe(ctx, dl, pr, zoom, px0, py0, px1, py1);
            }
        }

        if (dl && dl_ctx) {
            std::lock_guard lk(self->doc_mu_);
            fz_drop_display_list(dl_ctx, dl);
        }

        WorkerPool::post_main([self, key, gbytes, out_w, out_h, epoch,
                               on_ready = std::move(on_ready)]() mutable {
            // Epoch mismatch: clear_tiles() ran mid-job, so discard the result.
            if (epoch != self->tile_epoch_) {
                if (gbytes) g_bytes_unref(gbytes);
                return;
            }
            self->in_flight_.erase(key);

            bool ok = gbytes && out_w > 0 && out_h > 0 && key.gen == self->layout_gen();
            if (ok) {
                GdkTexture *tex = gdk_memory_texture_new(
                    out_w, out_h, GDK_MEMORY_R8G8B8A8, gbytes, static_cast<gsize>(out_w) * 4);
                if (!tex) {
                    ok = false;
                } else {
                    size_t nbytes = static_cast<size_t>(out_w) * static_cast<size_t>(out_h) * 4;
                    if (auto old = self->tile_map_.find(key); old != self->tile_map_.end()) {
                        self->tile_bytes_used_ -= old->second->bytes;
                        if (old->second->texture) g_object_unref(old->second->texture);
                        self->tile_lru_.erase(old->second);
                        self->tile_map_.erase(old);
                    }
                    self->tile_lru_.push_front(TileEntry{key, tex, nbytes});
                    self->tile_map_[key] = self->tile_lru_.begin();
                    self->tile_bytes_used_ += nbytes;
                    self->evict_tiles_if_needed();
                }
            }
            if (gbytes) g_bytes_unref(gbytes);

            if (!ok) {
                // No on_ready on failure: a redraw would re-request this tile immediately.
                self->failed_tiles_.insert(key);
                return;
            }
            if (on_ready) on_ready();
        });
    });

    return nullptr;
}

} // namespace lr
