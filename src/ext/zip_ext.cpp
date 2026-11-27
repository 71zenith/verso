#include "ext/extensions.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <zip.h>

#include <cstdint>
#include <stdexcept>
#include <string>
#include <vector>

namespace lr {

namespace {

struct ZipEntryInfo {
    std::string name;
    uint64_t size = 0;
    uint64_t compressed_size = 0;
    uint64_t index = 0;
};

std::vector<ZipEntryInfo> list_zip_sync(const std::string &path) {
    int err = 0;
    zip_t *za = zip_open(path.c_str(), ZIP_RDONLY, &err);
    if (!za) {
        zip_error_t ze;
        zip_error_init_with_code(&ze, err);
        std::string msg = zip_error_strerror(&ze);
        zip_error_fini(&ze);
        throw std::runtime_error("zip/list failed: " + msg);
    }

    std::vector<ZipEntryInfo> out;
    zip_int64_t n = zip_get_num_entries(za, 0);
    out.reserve(static_cast<size_t>(n > 0 ? n : 0));
    for (zip_int64_t i = 0; i < n; ++i) {
        zip_stat_t st{};
        if (zip_stat_index(za, static_cast<zip_uint64_t>(i), 0, &st) == 0) {
            ZipEntryInfo e;
            e.name = st.name ? st.name : "";
            e.size = (st.valid & ZIP_STAT_SIZE) ? st.size : 0;
            e.compressed_size = (st.valid & ZIP_STAT_COMP_SIZE) ? st.comp_size : 0;
            e.index = static_cast<uint64_t>(i);
            out.push_back(std::move(e));
        }
    }
    zip_close(za);
    return out;
}

std::string read_zip_entry_sync(const std::string &path, const std::string &entry_name) {
    int err = 0;
    zip_t *za = zip_open(path.c_str(), ZIP_RDONLY, &err);
    if (!za) {
        zip_error_t ze;
        zip_error_init_with_code(&ze, err);
        std::string msg = zip_error_strerror(&ze);
        zip_error_fini(&ze);
        throw std::runtime_error("zip/read-entry open failed: " + msg);
    }

    zip_stat_t st{};
    if (zip_stat(za, entry_name.c_str(), 0, &st) != 0) {
        zip_close(za);
        throw std::runtime_error("zip/read-entry entry not found: " + entry_name);
    }

    zip_file_t *zf = zip_fopen(za, entry_name.c_str(), 0);
    if (!zf) {
        std::string msg = zip_strerror(za);
        zip_close(za);
        throw std::runtime_error("zip/read-entry fopen failed: " + msg);
    }

    std::string data;
    if (st.valid & ZIP_STAT_SIZE) {
        data.reserve(static_cast<size_t>(st.size));
    }
    char buf[8192];
    while (true) {
        zip_int64_t n = zip_fread(zf, buf, sizeof(buf));
        if (n > 0) {
            data.append(buf, static_cast<size_t>(n));
        } else if (n == 0) {
            break;
        } else {
            zip_fclose(zf);
            zip_close(za);
            throw std::runtime_error("zip/read-entry read error");
        }
    }
    zip_fclose(zf);
    zip_close(za);
    return data;
}

Janet zip_entries_to_janet(const std::vector<ZipEntryInfo> &entries) {
    JanetArray *arr = janet_array(static_cast<int32_t>(entries.size()));
    for (const auto &e : entries) {
        JanetTable *t = janet_table(4);
        janet_table_put(t, janet_ckeywordv("name"), jhelp::make_str(e.name));
        janet_table_put(t, janet_ckeywordv("size"), janet_wrap_number(static_cast<double>(e.size)));
        janet_table_put(t, janet_ckeywordv("compressed-size"), janet_wrap_number(static_cast<double>(e.compressed_size)));
        janet_table_put(t, janet_ckeywordv("index"), janet_wrap_number(static_cast<double>(e.index)));
        janet_array_push(arr, janet_wrap_table(t));
    }
    return janet_wrap_array(arr);
}

extern "C" Janet cfun_zip_list(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const char *path_c = janet_getcstring(argv, 0);
    Janet cb_val = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL))
                       ? janet_wrap_function(janet_getfunction(argv, 1))
                       : janet_wrap_nil();

    return jhelp::safe_cfun([&]() -> Janet {
        std::string path = path_c ? path_c : "";
        if (janet_checktype(cb_val, JANET_NIL)) {
            return zip_entries_to_janet(list_zip_sync(path));
        }
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        App::instance().worker_pool().post_background([path, cb_id]() {
            std::vector<ZipEntryInfo> entries;
            std::string err;
            try {
                entries = list_zip_sync(path);
            } catch (const std::exception &e) {
                err = e.what();
            }
            WorkerPool::post_main([cb_id, entries = std::move(entries), err = std::move(err)]() {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if (JanetFunction *fn = cb.as_function()) {
                    if (err.empty()) {
                        Janet args[2] = {zip_entries_to_janet(entries), janet_wrap_nil()};
                        JanetVm::instance().pcall(fn, 2, args);
                    } else {
                        Janet args[2] = {janet_wrap_nil(), jhelp::make_str(err)};
                        JanetVm::instance().pcall(fn, 2, args);
                    }
                }
            });
        });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_zip_read_entry(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    const char *path_c = janet_getcstring(argv, 0);
    const char *entry_c = janet_getcstring(argv, 1);
    Janet cb_val = (argc >= 3 && !janet_checktype(argv[2], JANET_NIL))
                       ? janet_wrap_function(janet_getfunction(argv, 2))
                       : janet_wrap_nil();

    return jhelp::safe_cfun([&]() -> Janet {
        std::string path = path_c ? path_c : "";
        std::string entry = entry_c ? entry_c : "";
        if (janet_checktype(cb_val, JANET_NIL)) {
            return jhelp::make_str(read_zip_entry_sync(path, entry));
        }
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        App::instance().worker_pool().post_background([path, entry, cb_id]() {
            std::string data;
            std::string err;
            try {
                data = read_zip_entry_sync(path, entry);
            } catch (const std::exception &e) {
                err = e.what();
            }
            WorkerPool::post_main([cb_id, data = std::move(data), err = std::move(err)]() {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if (JanetFunction *fn = cb.as_function()) {
                    if (err.empty()) {
                        Janet args[2] = {jhelp::make_str(data), janet_wrap_nil()};
                        JanetVm::instance().pcall(fn, 2, args);
                    } else {
                        Janet args[2] = {janet_wrap_nil(), jhelp::make_str(err)};
                        JanetVm::instance().pcall(fn, 2, args);
                    }
                }
            });
        });
        return janet_wrap_true();
    });
}

const JanetReg zip_cfuns[] = {
    {"list", cfun_zip_list, "(zip/list path &opt callback)\nList entries in a zip archive (sync, or async if callback given)."},
    {"read-entry", cfun_zip_read_entry, "(zip/read-entry path entry-name &opt callback)\nRead an entry from a zip archive into memory."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_zip_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "zip", zip_cfuns);
}

} // namespace lr
