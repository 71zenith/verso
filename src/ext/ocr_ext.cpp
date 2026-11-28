#include "ext/extensions.hpp"
#include "core/database.hpp"
#include "core/jobs.hpp"
#include "core/worker_pool.hpp"
#include "doc/doc_backend.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <allheaders.h>
#include <tesseract/baseapi.h>

#include <algorithm>
#include <cmath>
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

const char *resolve_tessdata_prefix() {
    if (const char *p = std::getenv("TESSDATA_PREFIX"); p && *p) {
        return p;
    }
    return nullptr;
}

// janet_indexed_view() only guarantees an indexed container, not numeric elements.
double checked_bbox_coord(const Janet *coords, int32_t i) {
    if (!janet_checktype(coords[i], JANET_NUMBER)) {
        throw std::runtime_error("ocr/region/run: bbox coordinates must be numbers");
    }
    return janet_unwrap_number(coords[i]);
}

OcrResult run_tesseract_rgba(const uint8_t *rgba,
                               int w,
                               int h,
                               const RectF &coord_rect,
                               int page_1b,
                               const std::string &lang) {
    OcrResult res;
    res.page = page_1b;

    tesseract::TessBaseAPI api;
    if (api.Init(resolve_tessdata_prefix(), lang.empty() ? "eng" : lang.c_str()) != 0) {
        res.err = "tesseract Init failed for language: " + lang;
        return res;
    }

    api.SetImage(rgba, w, h, 4, w * 4);
    if (api.Recognize(nullptr) != 0) {
        api.End();
        res.err = "tesseract Recognize failed";
        return res;
    }

    if (char *utf8 = api.GetUTF8Text()) {
        res.text = utf8;
        delete[] utf8;
    }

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
            janet_wrap_number(w.bbox.x0),
            janet_wrap_number(w.bbox.y0),
            janet_wrap_number(w.bbox.x1),
            janet_wrap_number(w.bbox.y1),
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
    if (argc == 3) {
        lang_c = "eng";
        cb_val = janet_wrap_function(janet_getfunction(argv, 2));
    } else {
        lang_c = janet_getcstring(argv, 2);
        cb_val = janet_wrap_function(janet_getfunction(argv, 3));
    }

    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) throw std::runtime_error("ocr/page/run: invalid document buffer");
        std::string lang = lang_c ? lang_c : "eng";
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        JobId jid = JobRegistry::instance().create_job("ocr page " + std::to_string(page));
        auto doc = buf->doc;

        App::instance().worker_pool().post_background([doc, page, lang, cb_id, jid]() {
            std::vector<uint8_t> rgba;
            int w = 0, h = 0;
            RectF pr{};
            OcrResult res;
            if (!doc->render_page_rgba_sync(page, 250.0f, rgba, w, h, pr)) {
                res.err = "failed rendering page for OCR";
            } else {
                res = run_tesseract_rgba(rgba.data(), w, h, pr, page, lang);
            }

            WorkerPool::post_main([cb_id, jid, res = std::move(res)]() {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if (!res.ok) {
                    JobRegistry::instance().fail(jid, res.err);
                } else {
                    JobRegistry::instance().complete(jid, jhelp::make_str(res.text));
                }
                if (JanetFunction *fn = cb.as_function()) {
                    Janet arg = ocr_result_to_janet(res);
                    JanetVm::instance().pcall(fn, 1, &arg);
                }
            });
        });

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
            static_cast<float>(checked_bbox_coord(coords, 0)),
            static_cast<float>(checked_bbox_coord(coords, 1)),
            static_cast<float>(checked_bbox_coord(coords, 2)),
            static_cast<float>(checked_bbox_coord(coords, 3)),
        };
        std::string lang = lang_c ? lang_c : "eng";
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);

        buf->doc->render_region_async(
            page, bbox, 4.0f, App::instance().worker_pool(),
            [page, bbox, lang, cb_id](GBytes *bytes, int w, int h, std::string err) {
                if (!bytes) {
                    JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                    if (JanetFunction *fn = cb.as_function()) {
                        OcrResult r;
                        r.err = err;
                        Janet arg = ocr_result_to_janet(r);
                        JanetVm::instance().pcall(fn, 1, &arg);
                    }
                    return;
                }
                gsize sz = 0;
                const auto *raw = static_cast<const uint8_t *>(g_bytes_get_data(bytes, &sz));
                std::vector<uint8_t> rgba(raw, raw + sz);
                g_bytes_unref(bytes);

                App::instance().worker_pool().post_background([rgba = std::move(rgba), w, h, bbox, page, lang, cb_id]() {
                    OcrResult res = run_tesseract_rgba(rgba.data(), w, h, bbox, page, lang);
                    WorkerPool::post_main([cb_id, res = std::move(res)]() {
                        JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                        if (JanetFunction *fn = cb.as_function()) {
                            Janet arg = ocr_result_to_janet(res);
                            JanetVm::instance().pcall(fn, 1, &arg);
                        }
                    });
                });
            });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_ocr_image_file(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    const char *path_c = janet_getcstring(argv, 0);
    const char *lang_c = (argc == 3) ? janet_getcstring(argv, 1) : "eng";
    Janet cb_val = janet_wrap_function(janet_getfunction(argv, argc == 3 ? 2 : 1));

    return jhelp::safe_cfun([&]() -> Janet {
        std::string path = path_c ? path_c : "";
        std::string lang = lang_c ? lang_c : "eng";
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);

        App::instance().worker_pool().post_background([path, lang, cb_id]() {
            OcrResult res;
            Pix *pix = pixRead(path.c_str());
            if (!pix) {
                res.err = "pixRead failed: " + path;
            } else {
                tesseract::TessBaseAPI api;
                if (api.Init(resolve_tessdata_prefix(), lang.c_str()) != 0) {
                    res.err = "tesseract Init failed for language: " + lang;
                } else {
                    api.SetImage(pix);
                    if (api.Recognize(nullptr) != 0) {
                        res.err = "tesseract Recognize failed";
                    } else {
                        if (char *utf8 = api.GetUTF8Text()) {
                            res.text = utf8;
                            delete[] utf8;
                        }
                        if (tesseract::ResultIterator *ri = api.GetIterator()) {
                            do {
                                char *wtxt = ri->GetUTF8Text(tesseract::RIL_WORD);
                                int x1 = 0, y1 = 0, x2 = 0, y2 = 0;
                                if (wtxt && ri->BoundingBox(tesseract::RIL_WORD, &x1, &y1, &x2, &y2)) {
                                    res.words.push_back(OcrWord{wtxt, {float(x1), float(y1), float(x2), float(y2)}});
                                }
                                delete[] wtxt;
                            } while (ri->Next(tesseract::RIL_WORD));
                            delete ri;
                        }
                        res.ok = true;
                    }
                    api.End();
                }
                pixDestroy(&pix);
            }

            WorkerPool::post_main([cb_id, res = std::move(res)]() {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if (JanetFunction *fn = cb.as_function()) {
                    Janet arg = ocr_result_to_janet(res);
                    JanetVm::instance().pcall(fn, 1, &arg);
                }
            });
        });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_ocr_document(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *lang_c = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? janet_getcstring(argv, 1) : "eng";
    Janet cb_val = (argc >= 3 && !janet_checktype(argv[2], JANET_NIL))
                       ? janet_wrap_function(janet_getfunction(argv, 2))
                       : janet_wrap_nil();

    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) throw std::runtime_error("ocr/document/run: invalid document buffer");
        std::string lang = lang_c ? lang_c : "eng";
        auto doc = buf->doc;
        int total = doc->page_count();
        std::string path = doc->path();
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        JobId jid = JobRegistry::instance().create_job("ocr: " + doc->title());

        App::instance().worker_pool().post_background([doc, path, total, lang, cb_id, jid]() {
            struct PageText {
                int page = 1;
                std::string text;
            };
            std::vector<PageText> pages_out;
            for (int p = 1; p <= total; ++p) {
                std::vector<uint8_t> rgba;
                int w = 0, h = 0;
                RectF pr{};
                if (doc->render_page_rgba_sync(p, 200.0f, rgba, w, h, pr)) {
                    OcrResult r = run_tesseract_rgba(rgba.data(), w, h, pr, p, lang);
                    if (r.ok) {
                        pages_out.push_back(PageText{p, std::move(r.text)});
                    }
                }
                double frac = total > 0 ? static_cast<double>(p) / total : 1.0;
                WorkerPool::post_main([jid, frac]() {
                    JobRegistry::instance().update_progress(jid, frac);
                    if (Frame *f = App::instance().current_frame()) {
                        f->set_progress(frac);
                    }
                });
            }

            WorkerPool::post_main([path, pages_out = std::move(pages_out), cb_id, jid]() {
                std::string err;
                Database::instance().exec(
                    "CREATE VIRTUAL TABLE IF NOT EXISTS ocr_pages_fts USING fts5(doc_path, page UNINDEXED, text);",
                    janet_wrap_nil(), nullptr, nullptr, err);
                for (const auto &pt : pages_out) {
                    JanetArray *params = janet_array(3);
                    janet_array_push(params, jhelp::make_str(path));
                    janet_array_push(params, janet_wrap_number(pt.page));
                    janet_array_push(params, jhelp::make_str(pt.text));
                    Database::instance().exec(
                        "INSERT INTO ocr_pages_fts(doc_path, page, text) VALUES(?1, ?2, ?3);",
                        janet_wrap_array(params), nullptr, nullptr, err);
                }

                Janet count_v = janet_wrap_number(static_cast<double>(pages_out.size()));
                JobRegistry::instance().complete(jid, count_v);
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if (JanetFunction *fn = cb.as_function()) {
                    JanetVm::instance().pcall(fn, 1, &count_v);
                }
            });
        });

        return jhelp::make_id(jid);
    });
}

const JanetReg ocr_cfuns[] = {
    {"page/run", cfun_ocr_page, "(ocr/page/run buf-id page &opt lang callback)\nOCR a single document page using Tesseract."},
    {"region/run", cfun_ocr_region, "(ocr/region/run buf-id page bbox &opt lang callback)\nOCR a cropped region of a document page."},
    {"image/run", cfun_ocr_image_file, "(ocr/image/run path &opt lang callback)\nOCR an image file directly via Leptonica + Tesseract."},
    {"document/run", cfun_ocr_document, "(ocr/document/run buf-id &opt lang callback)\nOCR an entire document into SQLite FTS5 as a background job."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_ocr_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "ocr", ocr_cfuns);
}

} // namespace lr
