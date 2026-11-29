#include "core/dir_scan.hpp"
#include "janet/helpers.hpp"

#include <algorithm>
#include <cctype>
#include <filesystem>
#include <system_error>
#include <utility>

namespace lr {

namespace fs = std::filesystem;

namespace {

constexpr size_t kMaxEntries = 20000;

std::string lower_ext(const fs::path &p) {
    std::string ext = p.extension().string();
    if (!ext.empty() && ext.front() == '.') ext.erase(ext.begin());
    std::transform(ext.begin(), ext.end(), ext.begin(), [](unsigned char c) {
        return static_cast<char>(std::tolower(c));
    });
    return ext;
}

} // namespace

std::vector<DirEntryMeta> scan_directory(const std::string &path, std::string &err_out) {
    std::vector<DirEntryMeta> out;
    std::error_code iter_ec;
    fs::directory_iterator it(fs::path(path), iter_ec);
    if (iter_ec) {
        err_out = "sys/dir/scan: cannot open directory: " + path;
        return out;
    }

    const fs::directory_iterator end;
    while (it != end) {
        if (out.size() >= kMaxEntries) break;

        DirEntryMeta m;
        m.path = it->path().string();
        m.name = it->path().filename().string();
        m.ext = lower_ext(it->path());

        // Per-entry operations use their own error_code so a broken symlink or
        // permission failure never escapes as an exception and never disturbs
        // the iterator's own error state.
        std::error_code entry_ec;
        m.is_dir = it->is_directory(entry_ec);
        if (entry_ec) {
            entry_ec.clear();
            m.is_dir = false;
        }
        if (!m.is_dir) {
            const uintmax_t sz = it->file_size(entry_ec);
            m.size = entry_ec ? 0 : static_cast<uint64_t>(sz);
            entry_ec.clear();
        }

        out.push_back(std::move(m));

        it.increment(iter_ec);
        if (iter_ec) break; // stop gracefully on an iteration error
    }
    return out;
}

Janet dir_entries_to_janet(const std::vector<DirEntryMeta> &entries) {
    JanetArray *arr = janet_array(static_cast<int32_t>(entries.size()));
    for (const auto &m : entries) {
        JanetTable *t = janet_table(5);
        janet_table_put(t, janet_ckeywordv("path"), jhelp::make_str(m.path));
        janet_table_put(t, janet_ckeywordv("name"), jhelp::make_str(m.name));
        janet_table_put(t, janet_ckeywordv("size"), janet_wrap_number(static_cast<double>(m.size)));
        janet_table_put(t, janet_ckeywordv("is-dir"), janet_wrap_boolean(m.is_dir ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("ext"), jhelp::make_str(m.ext));
        janet_array_push(arr, janet_wrap_table(t));
    }
    return janet_wrap_array(arr);
}

} // namespace lr
