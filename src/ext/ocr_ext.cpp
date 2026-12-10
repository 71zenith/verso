#include "ext/async_job.hpp"
#include "ext/extensions.hpp"
#include "core/database.hpp"
#include "core/limits.hpp"
#include "core/worker_pool.hpp"
#include "doc/doc_backend.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <allheaders.h>
#include <tesseract/baseapi.h>

#include <algorithm>
#include <cstdlib>
#include <stdexcept>
#include <string>
#include <vector>

namespace lr {

namespace {

struct OcrWord {
    std::string text;
    RectF bbox{};
};

struct OcrResult {
    bool ok = false;
    std::string err;
    int page = 1;
    std::string text;
    std::vector<OcrWord> words;
};

struct OcrPageText {
    int page = 1;
    std::string text;
};

const char *resolve_tessdata_prefix() {
    if (const char *p = std::getenv("TESSDATA_PREFIX"); p && *p) { return p; }
    return nullptr;
}

OcrResult run_tesseract_rgba(const uint8_t *rgba, int w, int h,
                             const RectF &coord_rect, int page_1b,
                             const std::string &lang) {
    OcrResult res;
    res.page = page_1b;
    tesseract::TessBaseAPI api;
    if (api.Init(resolve_tessdata_prefix(), lang.empty() ? "eng" : lang.c_str()) != 0) {
        res.err = "tesseract Init failed for language: " + lang; return res;
    }
    api.SetImage(rgba, w, h, 4, w * 4);
    if (api.Recognize(nullptr) != 0) { api.End(); res.err = "tesseract Recognize failed"; return res; }
    if (char *utf8 = api.GetUTF8Text()) { res.text = utf8; delete[] utf8; }
    double sx = static_cast<double>(coord_rect.x1 - coord_rect.x0) / std::max(1, w);
    double sy = static_cast<double>(coord_rect.y1 - coord_rect.y0) / std::max(1, h);
    if (tesseract::ResultIterator *ri = api.GetIterator()) {
        do {
            char *wtxt = ri->GetUTF8Text(tesseract::RIL_WORD);
            int x1 = 0, y1 = 0, x2 = 0, y2 = 0;
            if (wtxt && ri->BoundingBox(tesseract::RIL_WORD, &x1, &y1, &x2, &y2)) {
                OcrWord ow;
                ow.text = wtxt;
                ow.bbox.x0 = static_cast<float>(coord_rect.x0 + x1 * sx);
                ow.bbox.y0 = static_cast<float>(coord_rect.y0 + y1 * sy);
                ow.bbox.x1 = static_cast<float>(coord_rect.x0 + x2 * sx);
                ow.bbox.y1 = static_cast<float>(coord_rect.y0 + y2 * sy);
                res.words.push_back(std::move(ow));
            }
            delete[] wtxt;
        } while (ri->Next(tesseract::RIL_WORD));
        delete ri;
    }
    api.End();
    res.ok = true;
    return res;
}

Janet ocr_result_to_janet(const OcrResult &res) {
    if (!res.ok) {
        JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("error"), jhelp::make_str(res.err));
        return janet_wrap_table(t);
    }
    JanetArray *warr = janet_array(static_cast<int32_t>(res.words.size()));
    for (const auto &w : res.words) {
        Janet bb[4] = {
            janet_wrap_number(w.bbox.x0), janet_wrap_number(w.bbox.y0),
            janet_wrap_number(w.bbox.x1), janet_wrap_number(w.bbox.y1),
        };
        JanetTable *wt = janet_table(2);
        janet_table_put(wt, janet_ckeywordv("text"), jhelp::make_str(w.text));
        janet_table_put(wt, janet_ckeywordv("bbox"), janet_wrap_tuple(janet_tuple_n(bb, 4)));
        janet_array_push(warr, janet_wrap_table(wt));
    }
    JanetTable *t = janet_table(3);
    janet_table_put(t, janet_ckeywordv("page"), janet_wrap_number(res.page));
    janet_table_put(t, janet_ckeywordv("text"), jhelp::make_str(res.text));
    janet_table_put(t, janet_ckeywordv("words"), janet_wrap_array(warr));
    return janet_wrap_table(t);
}

extern "C" Janet cfun_ocr_page(int32_t argc, Janet *argv) {
    janet_arity(argc, 3, 4);
    BufId bid = janet_getuinteger64(argv, 0);
    int page = janet_getinteger(argv, 1);
    const char *lang_c = nullptr;
    Janet cb_val = janet_wrap_nil();
    if (argc == 3) { lang_c = "eng"; cb_val = janet_wrap_function(janet_getfunction(argv, 2)); }
    else { lang_c = janet_getcstring(argv, 2); cb_val = janet_wrap_function(janet_getfunction(argv, 3)); }
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) throw std::runtime_error("ocr/page/run: invalid document buffer");
        std::string lang = lang_c ? lang_c : "eng";
        auto doc = buf->doc;
        asyncjob::Options<OcrResult> opts;
        opts.emit = asyncjob::Emit::Single;
        opts.job_value = [](const OcrResult &res) { return jhelp::make_str(res.text); };
        JobId jid = asyncjob::async_job<OcrResult>(
            "ocr page " + std::to_string(page), cb_val,
            [doc, page, lang](const asyncjob::Ctx &ctx, std::string &err) {
                std::vector<uint8_t> rgba;
                int w = 0, h = 0;
                RectF pr{};
                OcrResult res;
                if (ctx.cancelled()) return res;
                if (!doc->render_page_rgba_sync(page, 250.0f, rgba, w, h, pr)) {
                    res.err = "failed rendering page for OCR";
                } else if (!ctx.cancelled()) {
                    res = run_tesseract_rgba(rgba.data(), w, h, pr, page, lang);
                }
                if (!res.ok && !ctx.cancelled()) err = res.err;
                return res;
            },
            [](const OcrResult &res, std::string &) { return ocr_result_to_janet(res); },
            opts);
        return jhelp::make_id(jid);
    });
}

extern "C" Janet cfun_ocr_region(int32_t argc, Janet *argv) {
    janet_arity(argc, 4, 5);
    BufId bid = janet_getuinteger64(argv, 0);
    int page = janet_getinteger(argv, 1);
    Janet bbox_val = argv[2];
    const char *lang_c = (argc == 5) ? janet_getcstring(argv, 3) : "eng";
    Janet cb_val = janet_wrap_function(janet_getfunction(argv, argc == 5 ? 4 : 3));
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) throw std::runtime_error("ocr/region/run: invalid document buffer");
        const Janet *coords = nullptr;
        int32_t clen = 0;
        if (!janet_indexed_view(bbox_val, &coords, &clen) || clen < 4) {
            throw std::runtime_error("ocr/region/run expects [x0 y0 x1 y1] bbox");
        }
        RectF bbox{
            static_cast<float>(jhelp::checked_bbox_coord(coords, 0, "ocr/region/run")), static_cast<float>(jhelp::checked_bbox_coord(coords, 1, "ocr/region/run")),
            static_cast<float>(jhelp::checked_bbox_coord(coords, 2, "ocr/region/run")), static_cast<float>(jhelp::checked_bbox_coord(coords, 3, "ocr/region/run")),
        };
        std::string lang = lang_c ? lang_c : "eng";
        JobId jid = JobRegistry::instance().create_job("ocr region " + std::to_string(page));
        auto cancel = JobRegistry::instance().cancel_token(jid);
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        buf->doc->render_region_async(
            page, bbox, 4.0f, App::instance().worker_pool(),
            [jid, cancel, page, bbox, lang, cb_id](GBytes *bytes, int w, int h, std::string err) {
                if ((cancel && cancel->load(std::memory_order_acquire)) ||
                    JobRegistry::instance().is_cancelled(jid)) {
                    MainCallbackStore::instance().take(cb_id);
                    if (bytes) g_bytes_unref(bytes);
                    return;
                }
                if (!bytes) {
                    JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                    JobRegistry::instance().fail(jid, err);
                    if (JanetFunction *fn = cb.as_function()) {
                        OcrResult r; r.err = err;
                        Janet arg = ocr_result_to_janet(r); JanetVm::instance().pcall(fn, 1, &arg);
                    }
                    return;
                }
                gsize sz = 0;
                const auto *raw = static_cast<const uint8_t *>(g_bytes_get_data(bytes, &sz));
                std::vector<uint8_t> rgba(raw, raw + sz);
                g_bytes_unref(bytes);
                App::instance().worker_pool().post_background([jid, cancel, rgba = std::move(rgba), w, h, bbox, page, lang, cb_id]() {
                    OcrResult res;
                    if (!cancel || !cancel->load(std::memory_order_acquire)) {
                        res = run_tesseract_rgba(rgba.data(), w, h, bbox, page, lang);
                    }
                    WorkerPool::post_main([jid, cancel, cb_id, res = std::move(res)]() {
                        JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                        if ((cancel && cancel->load(std::memory_order_acquire)) ||
                            JobRegistry::instance().is_cancelled(jid)) {
                            return;
                        }
                        if (res.ok) {
                            JobRegistry::instance().complete(jid, jhelp::make_str(res.text));
                        } else {
                            JobRegistry::instance().fail(jid, res.err);
                        }
                        if (JanetFunction *fn = cb.as_function()) {
                            Janet arg = ocr_result_to_janet(res); JanetVm::instance().pcall(fn, 1, &arg);
                        }
                    });
                });
            });
        return jhelp::make_id(jid);
    });
}

extern "C" Janet cfun_ocr_document(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *lang_c = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? janet_getcstring(argv, 1) : "eng";
    Janet cb_val = jhelp::opt_callback(argc, argv, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) throw std::runtime_error("ocr/document/run: invalid document buffer");
        std::string lang = lang_c ? lang_c : "eng";
        auto doc = buf->doc;
        int total = doc->page_count();
        std::string path = doc->path();
        asyncjob::Options<std::vector<OcrPageText>> opts;
        opts.emit = asyncjob::Emit::Single;
        JobId jid = asyncjob::async_job<std::vector<OcrPageText>>(
            "ocr: " + doc->title(), cb_val,
            [doc, total, lang](const asyncjob::Ctx &ctx, std::string &) {
                std::vector<OcrPageText> pages_out;
                for (int p = 1; p <= total && !ctx.cancelled(); ++p) {
                    std::vector<uint8_t> rgba;
                    int w = 0, h = 0;
                    RectF pr{};
                    if (doc->render_page_rgba_sync(p, 200.0f, rgba, w, h, pr)) {
                        if (ctx.cancelled()) break;
                        OcrResult r = run_tesseract_rgba(rgba.data(), w, h, pr, p, lang);
                        if (r.ok) { pages_out.push_back(OcrPageText{p, std::move(r.text)}); }
                    }
                    if (ctx.cancelled()) break;
                    double frac = total > 0 ? static_cast<double>(p) / total : 1.0;
                    WorkerPool::post_main([jid = ctx.job, cancel = ctx.cancel, frac]() {
                        if (cancel && cancel->load(std::memory_order_acquire)) return;
                        JobRegistry::instance().update_progress(jid, frac);
                        if (Frame *f = App::instance().current_frame()) { f->set_progress(frac); }
                    });
                }
                return pages_out;
            },
            [path](const std::vector<OcrPageText> &pages_out, std::string &err) {
                std::string db_err;
                bool stored = Database::instance().exec(
                    "CREATE VIRTUAL TABLE IF NOT EXISTS ocr_pages_fts USING fts5(doc_path, page UNINDEXED, text);",
                    janet_wrap_nil(), nullptr, nullptr, db_err);
                if (stored) {
                    for (const auto &pt : pages_out) {
                        JanetArray *params = janet_array(3);
                        janet_array_push(params, jhelp::make_str(path));
                        janet_array_push(params, janet_wrap_number(pt.page));
                        janet_array_push(params, jhelp::make_str(pt.text));
                        if (!Database::instance().exec(
                                "INSERT INTO ocr_pages_fts(doc_path, page, text) VALUES(?1, ?2, ?3);",
                                janet_wrap_array(params), nullptr, nullptr, db_err)) { stored = false; break; }
                    }
                }
                if (!stored) {
                    err = db_err.empty() ? "failed to store OCR pages in database" : db_err; return janet_wrap_nil();
                }
                return janet_wrap_number(static_cast<double>(pages_out.size()));
            },
            opts);
        return jhelp::make_id(jid);
    });
}

extern "C" Janet cfun_ocr_file(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    const char *path_c = janet_getcstring(argv, 0);
    const char *lang_c = "eng";
    Janet cb_val = janet_wrap_nil();
    if (argc == 2) { cb_val = janet_wrap_function(janet_getfunction(argv, 1)); }
    else { lang_c = janet_getcstring(argv, 1); cb_val = janet_wrap_function(janet_getfunction(argv, 2)); }
    return jhelp::safe_cfun([&]() -> Janet {
        std::string path = path_c ? path_c : "";
        std::string lang = lang_c ? lang_c : "eng";
        asyncjob::Options<OcrResult> opts;
        opts.emit = asyncjob::Emit::Single;
        opts.job_value = [](const OcrResult &res) { return jhelp::make_str(res.text); };
        opts.before_complete = [](JobId jid, const OcrResult &, const std::string &err) {
            if (err.empty()) JobRegistry::instance().update_progress(jid, 1.0);
        };
        JobId jid = asyncjob::async_job<OcrResult>(
            "ocr file: " + path, cb_val,
            [path, lang](const asyncjob::Ctx &ctx, std::string &err) {
                OcrResult res;
                res.page = 0; // file mode has no document page
                if (ctx.cancelled()) return res;
                PIX *pix = pixRead(path.c_str());
                if (!pix) {
                    res.err = "ocr/file/run: failed to decode image: " + path;
                } else {
                    const int w = pixGetWidth(pix);
                    const int h = pixGetHeight(pix);
                    constexpr size_t kMaxBytes = 512ULL * 1024 * 1024;
                    if (w <= 0 || h <= 0) { res.err = "ocr/file/run: invalid image dimensions"; }
                    else if (limits::image_pixels_exceeded(w, h) ||
                             static_cast<size_t>(w) * static_cast<size_t>(h) > kMaxBytes / 4) {
                        limits::log_limit_exceeded_once("image-dimensions", "ocr/file/run image exceeds 100 MP limit");
                        res.err = "limit[image-dimensions]: ocr/file/run image too large";
                    } else if (!ctx.cancelled()) {
                        // Normalize any depth (gray, palette, 1bpp) to 32bpp so the
                        // pixel word is 0xRRGGBB before extracting RGBA bytes.
                        PIX *pix32 = pixConvertTo32(pix);
                        if (!pix32) { res.err = "ocr/file/run: failed to convert image to RGBA"; }
                        else {
                            std::vector<uint8_t> rgba(static_cast<size_t>(w) * static_cast<size_t>(h) * 4);
                            for (int y = 0; y < h; ++y) {
                                for (int x = 0; x < w; ++x) {
                                    l_uint32 pixel = 0;
                                    pixGetPixel(pix32, x, y, &pixel);
                                    const size_t o = (static_cast<size_t>(y) * static_cast<size_t>(w) + static_cast<size_t>(x)) * 4;
                                    rgba[o + 0] = static_cast<uint8_t>((pixel >> 24) & 0xff);
                                    rgba[o + 1] = static_cast<uint8_t>((pixel >> 16) & 0xff);
                                    rgba[o + 2] = static_cast<uint8_t>((pixel >> 8) & 0xff);
                                    rgba[o + 3] = 255;
                                }
                            }
                            pixDestroy(&pix32);
                            // coord_rect in image pixels -> word bboxes are pixel coords.
                            RectF pr{0.0f, 0.0f, static_cast<float>(w), static_cast<float>(h)};
                            res = run_tesseract_rgba(rgba.data(), w, h, pr, 0, lang);
                        }
                    }
                    pixDestroy(&pix);
                }
                if (!res.ok) err = res.err;
                return res;
            },
            [](const OcrResult &res, std::string &) { return ocr_result_to_janet(res); },
            opts);
        return jhelp::make_id(jid);
    });
}

const JanetReg ocr_cfuns[] = {
    {"page/run", cfun_ocr_page, "(ocr/page/run buf-id page &opt lang callback)\nOCR a single document page using Tesseract."},
    {"region/run", cfun_ocr_region, "(ocr/region/run buf-id page bbox &opt lang callback)\nOCR a cropped region of a document page."},
    {"document/run", cfun_ocr_document, "(ocr/document/run buf-id &opt lang callback)\nOCR an entire document into SQLite FTS5 as a background job."},
    {"file/run", cfun_ocr_file, "(ocr/file/run path &opt lang callback)\nOCR an arbitrary image file via Leptonica + Tesseract."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_ocr_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "ocr", ocr_cfuns);
}

} // namespace lr
