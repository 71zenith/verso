#include "ext/extensions.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

namespace lr {

namespace {

extern "C" Janet cfun_fs_watch(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    const char *path = janet_getcstring(argv, 0);
    JanetFunction *fn = janet_getfunction(argv, 1);
    Janet cb = janet_wrap_function(fn);
    return jhelp::safe_cfun([&]() -> Janet {
        std::string err;
        WatchId id = App::instance().add_watch(path, cb, err);
        if (id == 0) {
            throw std::runtime_error("fs/watch/set: " + err);
        }
        return jhelp::make_id(id);
    });
}

extern "C" Janet cfun_fs_unwatch(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    WatchId id = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().remove_watch(id) ? 1 : 0);
    });
}

const JanetReg fs_cfuns[] = {
    {"watch/set", cfun_fs_watch, "(fs/watch/set path callback)\nWatch a file for changes via GLib/inotify; callback receives (path event-kw)."},
    {"watch/cancel", cfun_fs_unwatch, "(fs/watch/cancel watch-id)\nStop watching a file."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_fs_watch_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "fs", fs_cfuns);
}

} // namespace lr
