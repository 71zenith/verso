#include "ext/extensions.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <sqlite3.h>

#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <filesystem>
#include <string>
#include <unordered_map>
#include <vector>

namespace lr {

namespace {

struct CalibreBook {
    int64_t id = 0;
    std::string title;
    std::string author;
    std::string series;
    bool has_series = false;
    double series_index = 0.0;
    std::string format;
    std::string tags;
    std::string path;
    std::string thumb_path;
};

std::string ascii_lower(std::string s) {
    for (char &c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return s;
}

std::filesystem::path resolve_calibre_dir(const std::string &raw) {
    if (raw.empty()) return {};
    std::string expanded = raw;
    if (!expanded.empty() && expanded[0] == '~' && (expanded.size() == 1 || expanded[1] == '/')) {
        if (const char *home = std::getenv("HOME"); home && *home) {
            expanded = std::string(home) + expanded.substr(1);
        }
    }
    std::filesystem::path p(expanded);
    std::error_code ec;
    if (std::filesystem::exists(p, ec)) {
        return p;
    }

    // Resolve each segment case-insensitively on disk (e.g. ~/docs/books/kindle -> ~/docs/books/Kindle)
    std::filesystem::path cur = p.is_absolute() ? p.root_path() : std::filesystem::current_path(ec);
    for (const auto &part : p) {
        std::string seg = part.string();
        if (seg.empty() || seg == "/" || seg == ".") continue;
        std::filesystem::path exact = cur / part;
        if (std::filesystem::exists(exact, ec)) {
            cur = exact;
            continue;
        }
        std::string target = ascii_lower(seg);
        bool matched = false;
        for (const auto &ent : std::filesystem::directory_iterator(cur, ec)) {
            if (ascii_lower(ent.path().filename().string()) == target) {
                cur = ent.path();
                matched = true;
                break;
            }
        }
        if (!matched) {
            return p;
        }
    }
    return cur;
}

int format_priority(const std::string &fmt) {
    if (fmt == "epub") return 3;
    if (fmt == "pdf") return 2;
    if (fmt == "cbz") return 1;
    return 0;
}

extern "C" Janet cfun_calibre_load_library(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    const char *dir_c = janet_getcstring(argv, 0);
    JanetFunction *fn = janet_getfunction(argv, 1);
    Janet cb_val = janet_wrap_function(fn);

    return jhelp::safe_cfun([&]() -> Janet {
        std::string raw_dir = dir_c ? dir_c : "";
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);

        App::instance().worker_pool().post_background([raw_dir, cb_id]() {
            std::vector<CalibreBook> books;
            std::string err;

            std::filesystem::path lib_dir = resolve_calibre_dir(raw_dir);
            std::filesystem::path db_path = lib_dir / "metadata.db";
            std::error_code ec;
            if (!std::filesystem::exists(db_path, ec)) {
                err = "Calibre metadata.db not found at " + db_path.string();
            } else {
                sqlite3 *cdb = nullptr;
                if (sqlite3_open_v2(db_path.c_str(), &cdb, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nullptr) != SQLITE_OK) {
                    err = cdb ? sqlite3_errmsg(cdb) : "failed opening Calibre metadata.db";
                    if (cdb) sqlite3_close_v2(cdb);
                } else {
                    bool has_series_index_col = false;
                    {
                        sqlite3_stmt *pstmt = nullptr;
                        if (sqlite3_prepare_v2(cdb, "PRAGMA table_info(books);", -1, &pstmt, nullptr) == SQLITE_OK) {
                            while (sqlite3_step(pstmt) == SQLITE_ROW) {
                                const unsigned char *nm = sqlite3_column_text(pstmt, 1);
                                if (nm && std::string_view(reinterpret_cast<const char *>(nm)) == "series_index") {
                                    has_series_index_col = true;
                                    break;
                                }
                            }
                            sqlite3_finalize(pstmt);
                        }
                    }

                    std::string sql =
                        std::string("SELECT b.id, b.title, b.path, b.has_cover, ") +
                        (has_series_index_col ? "b.series_index" : "1.0") + ", "
                        "  COALESCE((SELECT GROUP_CONCAT(a.name, ', ') FROM books_authors_link bal JOIN authors a ON a.id = bal.author WHERE bal.book = b.id), ''), "
                        "  COALESCE((SELECT s.name FROM books_series_link bsl JOIN series s ON s.id = bsl.series WHERE bsl.book = b.id LIMIT 1), ''), "
                        "  (SELECT bsl.series FROM books_series_link bsl WHERE bsl.book = b.id LIMIT 1), "
                        "  COALESCE((SELECT GROUP_CONCAT(t.name, ', ') FROM books_tags_link btl JOIN tags t ON t.id = btl.tag WHERE btl.book = b.id), ''), "
                        "  d.format, d.name "
                        "FROM books b "
                        "JOIN data d ON d.book = b.id "
                        "WHERE UPPER(d.format) IN ('EPUB', 'PDF', 'CBZ') "
                        "ORDER BY b.last_modified DESC, b.id DESC;";

                    sqlite3_stmt *stmt = nullptr;
                    if (sqlite3_prepare_v2(cdb, sql.c_str(), -1, &stmt, nullptr) != SQLITE_OK) {
                        err = sqlite3_errmsg(cdb);
                    } else {
                        std::unordered_map<int64_t, std::pair<size_t, int>> seen_book;
                        while (sqlite3_step(stmt) == SQLITE_ROW) {
                            int64_t bid = sqlite3_column_int64(stmt, 0);
                            auto col_str = [&](int c) -> std::string {
                                const unsigned char *t = sqlite3_column_text(stmt, c);
                                return t ? reinterpret_cast<const char *>(t) : "";
                            };
                            std::string raw_fmt = col_str(9);
                            std::string fmt = ascii_lower(raw_fmt);
                            int prio = format_priority(fmt);
                            std::string dname = col_str(10);
                            std::string rel_dir = col_str(2);
                            std::filesystem::path book_file = lib_dir / rel_dir / (dname + "." + fmt);
                            if (!std::filesystem::exists(book_file, ec)) {
                                std::filesystem::path upper_file = lib_dir / rel_dir / (dname + "." + raw_fmt);
                                if (std::filesystem::exists(upper_file, ec)) book_file = upper_file;
                            }

                            if (auto sit = seen_book.find(bid); sit != seen_book.end()) {
                                if (prio > sit->second.second) {
                                    books[sit->second.first].path = book_file.string();
                                    books[sit->second.first].format = fmt;
                                    sit->second.second = prio;
                                }
                                continue;
                            }

                            CalibreBook cbk;
                            cbk.id = bid;
                            cbk.title = col_str(1);
                            cbk.author = col_str(5);
                            cbk.series = col_str(6);
                            cbk.has_series = (sqlite3_column_type(stmt, 7) != SQLITE_NULL) && !cbk.series.empty();
                            cbk.series_index = cbk.has_series ? sqlite3_column_double(stmt, 4) : 0.0;
                            cbk.format = fmt;
                            cbk.tags = col_str(8);
                            cbk.path = book_file.string();
                            int has_cover = sqlite3_column_int(stmt, 3);
                            if (has_cover) {
                                std::filesystem::path cov = lib_dir / rel_dir / "cover.jpg";
                                if (std::filesystem::exists(cov, ec)) {
                                    cbk.thumb_path = cov.string();
                                }
                            }
                            seen_book[bid] = {books.size(), prio};
                            books.push_back(std::move(cbk));
                        }
                        sqlite3_finalize(stmt);
                    }
                    sqlite3_close_v2(cdb);
                }
            }

            WorkerPool::post_main([cb_id, books = std::move(books), err = std::move(err)]() {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                JanetArray *arr = janet_array(static_cast<int32_t>(books.size()));
                for (const auto &b : books) {
                    JanetTable *t = janet_table(10);
                    janet_table_put(t, janet_ckeywordv("id"), jhelp::make_str(b.path));
                    janet_table_put(t, janet_ckeywordv("calibre-id"), janet_wrap_number(static_cast<double>(b.id)));
                    janet_table_put(t, janet_ckeywordv("title"), jhelp::make_str(b.title));
                    janet_table_put(t, janet_ckeywordv("author"), jhelp::make_str(b.author));
                    janet_table_put(t, janet_ckeywordv("series"), jhelp::make_str(b.series));
                    janet_table_put(t, janet_ckeywordv("series-index"),
                                    b.has_series ? janet_wrap_number(b.series_index) : janet_wrap_nil());
                    janet_table_put(t, janet_ckeywordv("format"), jhelp::make_str(b.format));
                    janet_table_put(t, janet_ckeywordv("tags"), jhelp::make_str(b.tags));
                    janet_table_put(t, janet_ckeywordv("path"), jhelp::make_str(b.path));
                    janet_table_put(t, janet_ckeywordv("thumb-path"), jhelp::make_str(b.thumb_path));
                    janet_array_push(arr, janet_wrap_table(t));
                }
                if (JanetFunction *fn = cb.as_function()) {
                    Janet args[2] = {
                        janet_wrap_array(arr),
                        err.empty() ? janet_wrap_nil() : jhelp::make_str(err),
                    };
                    JanetVm::instance().pcall(fn, 2, args);
                }
            });
        });

        return janet_wrap_true();
    });
}

const JanetReg calibre_cfuns[] = {
    {"load-library", cfun_calibre_load_library, "(calibre/load-library calibre-dir callback)\nRead Calibre metadata.db read-only on worker pool and pass book records to callback."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_calibre_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "calibre", calibre_cfuns);
}

} // namespace lr
