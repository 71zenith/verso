#include "ext/async_job.hpp"
#include "core/limits.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <gdk-pixbuf/gdk-pixbuf.h>

#include <cstring>
#include <string>

namespace lr {

namespace {

constexpr int kMaxImageDim = 16384;
constexpr size_t kMaxImageBytes = size_t{512} * 1024 * 1024;

struct ImgLoadResult {
    GBytes *bytes = nullptr;
    int w = 0;
    int h = 0;
    int stride = 0;
    bool has_alpha = false;
};

extern "C" Janet cfun_img_load_async(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    const char *path_c = janet_getcstring(argv, 0);
    Janet opts = janet_wrap_nil();
    Janet cb_val = janet_wrap_nil();
    if (argc == 2) { cb_val = janet_wrap_function(janet_getfunction(argv, 1)); }
    else { opts = argv[1]; cb_val = janet_wrap_function(janet_getfunction(argv, 2)); }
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
        asyncjob::Options<ImgLoadResult> job_opts;
        job_opts.emit = asyncjob::Emit::ValueAndExtra;
        job_opts.to_extra = [](const ImgLoadResult &res) {
            JanetTable *meta = janet_table(2);
            janet_table_put(meta, janet_ckeywordv("w"), janet_wrap_number(res.w));
            janet_table_put(meta, janet_ckeywordv("h"), janet_wrap_number(res.h));
            return janet_wrap_table(meta);
        };
        job_opts.on_cancel_cleanup = [](const ImgLoadResult &res) {
            if (res.bytes) g_bytes_unref(res.bytes);
        };
        JobId jid = asyncjob::async_job<ImgLoadResult>(
            "img: " + path, cb_val,
            [path, req_w, req_h](const asyncjob::Ctx &ctx, std::string &err) {
                ImgLoadResult res;
                if (ctx.cancelled()) { return res; }
                int header_w = 0;
                int header_h = 0;
                if (gdk_pixbuf_get_file_info(path.c_str(), &header_w, &header_h) &&
                    header_w > 0 && header_h > 0 && limits::image_pixels_exceeded(header_w, header_h)) {
                    limits::log_limit_exceeded_once("image-dimensions",
                                                    "image exceeds 100 MP limit: " + path);
                    err = "limit[image-dimensions]: image exceeds 100 MP limit: " + path;
                    return res;
                }
                GError *gerr = nullptr;
                GdkPixbuf *pb = nullptr;
                if (req_w > 0 && req_h > 0)
                    pb = gdk_pixbuf_new_from_file_at_scale(path.c_str(), req_w, req_h, TRUE, &gerr);
                else pb = gdk_pixbuf_new_from_file(path.c_str(), &gerr);
                if (!pb) {
                    err = (gerr && gerr->message && *gerr->message)
                              ? gerr->message
                              : ("failed loading image: " + path);
                    if (gerr) g_error_free(gerr);
                } else {
                    res.w = gdk_pixbuf_get_width(pb);
                    res.h = gdk_pixbuf_get_height(pb);
                    res.stride = gdk_pixbuf_get_rowstride(pb);
                    res.has_alpha = gdk_pixbuf_get_has_alpha(pb) != FALSE;
                    size_t total = (res.h > 0 && res.stride > 0)
                                       ? static_cast<size_t>(res.stride) * static_cast<size_t>(res.h)
                                       : 0;
                    if (res.w <= 0 || res.h <= 0 || limits::image_pixels_exceeded(res.w, res.h) ||
                        total == 0 || total > kMaxImageBytes) {
                        limits::log_limit_exceeded_once("image-dimensions",
                                                        "decoded image exceeds 100 MP limit: " + path);
                        err = "limit[image-dimensions]: image exceeds 100 MP or byte limit: " + path;
                        g_object_unref(pb);
                    } else {
                        auto *copy = static_cast<unsigned char *>(g_malloc(total));
                        if (!copy) { err = "out of memory loading image: " + path; }
                        else {
                            std::memcpy(copy, gdk_pixbuf_get_pixels(pb), total);
                            res.bytes = g_bytes_new_take(copy, total);
                            if (!res.bytes) { err = "out of memory loading image: " + path; }
                        }
                        g_object_unref(pb);
                    }
                }
                return res;
            },
            [](const ImgLoadResult &res, std::string &err) {
                GdkMemoryFormat fmt = res.has_alpha ? GDK_MEMORY_R8G8B8A8
                                                    : GDK_MEMORY_R8G8B8;
                GdkTexture *tex = gdk_memory_texture_new(
                    res.w, res.h, fmt, res.bytes, static_cast<gsize>(res.stride));
                g_bytes_unref(res.bytes);
                if (!tex) { err = "failed to allocate texture"; return janet_wrap_nil(); }
                return jhelp::make_id(App::instance().register_texture(tex));
            },
            job_opts);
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

extern "C" Janet cfun_img_info(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path_c = janet_getcstring(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        if (!path_c || !*path_c) return janet_wrap_nil();
        int w = 0;
        int h = 0;
        if (!gdk_pixbuf_get_file_info(path_c, &w, &h) || w <= 0 || h <= 0) {
            return janet_wrap_nil();
        }
        JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("w"), janet_wrap_integer(w));
        janet_table_put(t, janet_ckeywordv("h"), janet_wrap_integer(h));
        return janet_wrap_table(t);
    });
}

const JanetReg img_cfuns[] = {
    {"texture/load", cfun_img_load_async,
     "(img/texture/load path &opt opts callback)\nDecode image off-thread and pass (tex-id {:w W :h H}) to callback."},
    {"texture/free", cfun_img_free,
     "(img/texture/free tex-id)\nRelease a GPU texture allocated by img/texture/load."},
    {"info", cfun_img_info,
     "(img/info path)\nRead image dimensions {:w W :h H} from file header without full decode, or nil."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_img_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "img", img_cfuns);
}

} // namespace lr
