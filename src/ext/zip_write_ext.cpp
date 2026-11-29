// zip/archive/create path entries &opt callback — entries are {:name :path|:data}; sync without callback, async otherwise.

#include "ext/extensions.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <zip.h>

#include <cstdint>
#include <filesystem>
#include <memory>
#include <stdexcept>
#include <string>
#include <system_error>
#include <utility>
#include <vector>

namespace lr {
namespace {

struct ZipWriteEntry {
    std::string name;
    std::string source_path;
    std::string data;
    bool from_file = false;
};

static std::vector<ZipWriteEntry> parse_entries(Janet entries) {
    const Janet *items = nullptr;
    int32_t count = 0;
    if (!janet_indexed_view(entries, &items, &count)) {
        throw std::runtime_error("zip/archive/create: entries must be an array or tuple");
    }

    std::vector<ZipWriteEntry> out;
    out.reserve((size_t)count);
    for (int32_t i = 0; i < count; ++i) {
        if (!janet_checktype(items[i], JANET_TABLE) && !janet_checktype(items[i], JANET_STRUCT)) {
            throw std::runtime_error("zip/archive/create: each entry must be a table or struct");
        }
        auto name = jhelp::opt_string_field(items[i], "name");
        if (!name || name->empty()) {
            throw std::runtime_error("zip/archive/create: entry :name is required");
        }
        // Reject zip-slip names, but allow ".." inside a filename segment.
        bool unsafe = name->front() == '/' || name->find('\\') != std::string::npos;
        size_t seg_start = 0;
        while (!unsafe && seg_start <= name->size()) {
            size_t slash = name->find('/', seg_start);
            size_t seg_end = (slash == std::string::npos) ? name->size() : slash;
            if (seg_end - seg_start == 2 && (*name)[seg_start] == '.' && (*name)[seg_start + 1] == '.') {
                unsafe = true;
            }
            if (slash == std::string::npos) break;
            seg_start = slash + 1;
        }
        if (unsafe) {
            throw std::runtime_error("zip/archive/create: unsafe entry name " + *name);
        }
        ZipWriteEntry e;
        e.name = *name;
        auto path = jhelp::opt_string_field(items[i], "path");
        auto data = jhelp::opt_field(items[i], "data");
        bool has_path = path && !path->empty();
        bool has_data = !janet_checktype(data, JANET_NIL);
        if (has_path == has_data) {
            throw std::runtime_error("zip/archive/create: each entry needs exactly one of :path or :data");
        }
        if (has_path) {
            e.from_file = true;
            e.source_path = *path;
        } else {
            // Validate type before janet_getbytes: its longjmp would skip C++ destructors.
            if (!janet_checktype(data, JANET_STRING) && !janet_checktype(data, JANET_BUFFER)) {
                throw std::runtime_error("zip/archive/create: entry :data must be bytes");
            }
            e.from_file = false;
            JanetByteView bv = janet_getbytes(&data, 0);
            e.data.assign((const char *)bv.bytes, (size_t)bv.len);
        }
        out.push_back(std::move(e));
    }
    return out;
}

static void write_zip(const std::string &path, const std::vector<ZipWriteEntry> &entries) {
    std::error_code ec;
    auto parent = std::filesystem::path(path).parent_path();
    if (!parent.empty()) std::filesystem::create_directories(parent, ec);

    int err = 0;
    zip_t *za = zip_open(path.c_str(), ZIP_CREATE | ZIP_TRUNCATE, &err);
    if (!za) throw std::runtime_error("zip/archive/create: cannot open " + path + " (libzip error " + std::to_string(err) + ")");

    // On any failure path discard the archive so no truncated file is left.
    auto closer = [](zip_t *z) { zip_discard(z); };
    std::unique_ptr<zip_t, decltype(closer)> owner(za, closer);

    for (const auto &e : entries) {
        zip_source_t *src = nullptr;
        if (e.from_file) {
            src = zip_source_file(za, e.source_path.c_str(), 0, 0);
            if (!src) {
                throw std::runtime_error("zip/archive/create: cannot read source file " + e.source_path);
            }
        } else {
            src = zip_source_buffer(za, e.data.data(), e.data.size(), 0);
            if (!src) {
                throw std::runtime_error("zip/archive/create: cannot create source for entry " + e.name);
            }
        }
        zip_int64_t idx = zip_file_add(za, e.name.c_str(), src, ZIP_FL_OVERWRITE);
        if (idx < 0) {
            zip_source_free(src);
            throw std::runtime_error("zip/archive/create: cannot add entry " + e.name);
        }
    }
    // zip_close writes the archive; release the unique_ptr first so it runs.
    zip_t *owned = owner.release();
    (void)owned;
    if (zip_close(za) != 0) {
        zip_discard(za);
        throw std::runtime_error("zip/archive/create: failed to finalize " + path);
    }
}

static void call_main(uint64_t cb_id, Janet result, Janet err) {
    if (cb_id == 0) return;
    JanetRoot root = MainCallbackStore::instance().take(cb_id);
    JanetFunction *fn = root.as_function();
    if (!fn) return;
    Janet args[2] = {result, err};
    JanetVm::instance().pcall(fn, 2, args);
}

extern "C" Janet cfun_zip_create(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    const char *path_c = janet_getcstring(argv, 0);
    Janet cb_val = (argc >= 3 && !janet_checktype(argv[2], JANET_NIL))
                       ? janet_wrap_function(janet_getfunction(argv, 2))
                       : janet_wrap_nil();

    return jhelp::safe_cfun([&]() -> Janet {
        std::string path = path_c ? path_c : "";
        if (path.empty()) throw std::runtime_error("zip/archive/create: :path is required");
        auto entries = parse_entries(argv[1]);

        if (janet_checktype(cb_val, JANET_NIL)) {
            write_zip(path, entries);
            return janet_wrap_true();
        }

        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        App::instance().worker_pool().post_background(
            [path, entries = std::move(entries), cb_id]() mutable {
                bool ok = false;
                std::string err;
                try {
                    write_zip(path, entries);
                    ok = true;
                } catch (const std::exception &e) {
                    err = e.what();
                }
                WorkerPool::post_main([cb_id, ok, err = std::move(err)]() {
                    Janet result = ok ? janet_wrap_true() : janet_wrap_nil();
                    Janet err_val = err.empty() ? janet_wrap_nil() : jhelp::make_str(err);
                    call_main(cb_id, result, err_val);
                });
            });
        return janet_wrap_true();
    });
}

const JanetReg zip_write_cfuns[] = {
    {"archive/create", cfun_zip_create,     "(zip/archive/create path entries &opt callback)\n"
     "Create a ZIP archive. ENTRIES is an array of {:name :path} or {:name :data} tables. "
     "Returns true synchronously, or true + (fn [result err]) callback asynchronously."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_zip_write_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "zip", zip_write_cfuns);
}

} // namespace lr
