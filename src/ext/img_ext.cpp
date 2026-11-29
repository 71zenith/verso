#include "ext/extensions.hpp"
#include "core/jobs.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <gdk-pixbuf/gdk-pixbuf.h>

#include <cstring>
#include <string>

namespace lr {

namespace {

constexpr int kMaxImageDim = 16384;
constexpr size_t kMaxImageBytes = size_t{512} * 1024 * 1024;

extern "C" Janet cfun_img_load_async(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    const char *path_c = janet_getcstring(argv, 0);
    Janet opts = janet_wrap_nil();
    Janet cb_val = janet_wrap_nil();
    if (argc == 2) {
        cb_val = janet_wrap_function(janet_getfunction(argv, 1));
    } else {
        opts = argv[1];
        cb_val = janet_wrap_function(janet_getfunction(argv, 2));
    }

    return jhelp::safe_cfun([&]() -> Janet {
        std::string path = path_c ? path_c : "";
        int req_w = 0;
        int req_h = 0;
        if (janet_checktype(opts, JANET_TABLE) || janet_checktype(opts, JANET_STRUCT)) {
            if (auto w = jhelp::opt_number_field(opts, "width"))
                req_w = static_cast<int>(jhelp::bounded_number(*w, 1, kMaxImageDim, 0));
            if (auto h = jhelp::opt_number_field(opts, "height"))
                req_h = static_cast<int>(jhelp::bounded_number(*h, 1, kMaxImageDim, 0));
        }

        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        JobId jid = JobRegistry::instance().create_job("img: " + path);

        App::instance().worker_pool().post_background(
            [path, req_w, req_h, cb_id, jid]() {
                GError *err = nullptr;
                GdkPixbuf *pb = nullptr;
                if (req_w > 0 && req_h > 0)
                    pb = gdk_pixbuf_new_from_file_at_scale(path.c_str(), req_w, req_h, TRUE, &err);
                else
                    pb = gdk_pixbuf_new_from_file(path.c_str(), &err);

                std::string err_msg;
                GBytes *bytes = nullptr;
                int w = 0, h = 0, stride = 0;
                bool has_alpha = false;
                if (!pb) {
                    err_msg = err ? err->message : ("failed loading image: " + path);
                    if (err) g_error_free(err);
                } else {
                    w = gdk_pixbuf_get_width(pb);
                    h = gdk_pixbuf_get_height(pb);
                    stride = gdk_pixbuf_get_rowstride(pb);
                    has_alpha = gdk_pixbuf_get_has_alpha(pb) != FALSE;
                    size_t total = static_cast<size_t>(stride) * static_cast<size_t>(h);
                    if (w <= 0 || h <= 0 || w > kMaxImageDim || h > kMaxImageDim ||
                        total == 0 || total > kMaxImageBytes) {
                        err_msg = "image too large or invalid: " + path;
                        g_object_unref(pb);
                        pb = nullptr;
                    } else {
                        auto *copy = static_cast<unsigned char *>(g_malloc(total));
                        if (!copy) {
                            err_msg = "out of memory loading image: " + path;
                        } else {
                            std::memcpy(copy, gdk_pixbuf_get_pixels(pb), total);
                            bytes = g_bytes_new_take(copy, total);
                        }
                        g_object_unref(pb);
                    }
                }

                WorkerPool::post_main(
                    [cb_id, jid, bytes, w, h, stride, has_alpha,
                     err_msg = std::move(err_msg)]() mutable {
                        JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                        if (!bytes) {
                            JobRegistry::instance().fail(jid, err_msg);
                            if (JanetFunction *fn = cb.as_function()) {
                                Janet args[2] = {janet_wrap_nil(), jhelp::make_str(err_msg)};
                                JanetVm::instance().pcall(fn, 2, args);
                            }
                            return;
                        }

                        GdkMemoryFormat fmt = has_alpha ? GDK_MEMORY_R8G8B8A8
                                                        : GDK_MEMORY_R8G8B8;
                        GdkTexture *tex = gdk_memory_texture_new(
                            w, h, fmt, bytes, static_cast<gsize>(stride));
                        g_bytes_unref(bytes);
                        if (!tex) {
                            JobRegistry::instance().fail(jid, "failed to allocate texture");
                            if (JanetFunction *fn = cb.as_function()) {
                                Janet args[2] = {janet_wrap_nil(), jhelp::make_str("failed to allocate texture")};
                                JanetVm::instance().pcall(fn, 2, args);
                            }
                            return;
                        }

                        TexId tid = App::instance().register_texture(tex);
                        JanetTable *meta = janet_table(2);
                        janet_table_put(meta, janet_ckeywordv("w"), janet_wrap_number(w));
                        janet_table_put(meta, janet_ckeywordv("h"), janet_wrap_number(h));
                        Janet tid_v = jhelp::make_id(tid);
                        JobRegistry::instance().complete(jid, tid_v);
                        if (JanetFunction *fn = cb.as_function()) {
                            Janet args[2] = {tid_v, janet_wrap_table(meta)};
                            JanetVm::instance().pcall(fn, 2, args);
                        }
                    });
            });

        return jhelp::make_id(jid);
    });
}

extern "C" Janet cfun_img_free(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    TexId id = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().free_texture(id) ? 1 : 0);
    });
}

const JanetReg img_cfuns[] = {
    {"texture/load", cfun_img_load_async,
     "(img/texture/load path &opt opts callback)\nDecode image off-thread and pass (tex-id {:w W :h H}) to callback."},
    {"texture/free", cfun_img_free,
     "(img/texture/free tex-id)\nRelease a GPU texture allocated by img/texture/load."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_img_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "img", img_cfuns);
}

} // namespace lr
