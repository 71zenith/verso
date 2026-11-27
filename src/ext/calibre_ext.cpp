#include "ext/extensions.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <sqlite3.h>

#include <algorithm>
#include <cctype>
#include <filesystem>
#include <string>
#include <vector>

namespace lr {

namespace {

struct CalibreBook {
    int64_t id = 0;
    std::string title;
    std::string author;
    std::string series;
    std::string tags;
    std::string path;
    std::string thumb_path;
};

std::string ascii_lower(std::string s) {
    for (char &c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return s;
}

extern "C" Janet cfun_calibre_load_library(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    const char *dir_c = janet_getcstring(argv, 0);
    JanetFunction *fn = janet_getfunction(argv, 1);
    Janet cb_val = janet_wrap_function(fn);

    return jhelp::safe_cfun([&]() -> Janet {
        std::string lib_dir = dir_c ? dir_c : "";
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);

        App::instance().worker_pool().post_background([lib_dir, cb_id]() {
            std::vector<CalibreBook> books;
            std::string err;

            std::filesystem::path db_path = std::filesystem::path(lib_dir) / "metadata.db";
            std::error_code ec;
            if (!std::filesystem::exists(db_path, ec)) {
                err = "Calibre metadata.db not found at " + db_path.string();
            } else {
                sqlite3 *cdb = nullptr;
                if (sqlite3_open_v2(db_path.c_str(), &cdb, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nullptr) != SQLITE_OK) {
                    err = cdb ? sqlite3_errmsg(cdb) : "failed opening Calibre metadata.db";
                    if (cdb) sqlite3_close_v2(cdb);
                } else {
                    const char *sql =
                        "SELECT b.id, b.title, b.path, b.has_cover, "
                        "  COALESCE((SELECT GROUP_CONCAT(a.name, ', ') FROM books_authors_link bal JOIN authors a ON a.id = bal.author WHERE bal.book = b.id), ''), "
                        "  COALESCE((SELECT s.name FROM books_series_link bsl JOIN series s ON s.id = bsl.series WHERE bsl.book = b.id LIMIT 1), ''), "
                        "  COALESCE((SELECT GROUP_CONCAT(t.name, ', ') FROM books_tags_link btl JOIN tags t ON t.id = btl.tag WHERE btl.book = b.id), ''), "
                        "  d.format, d.name "
                        "FROM books b "
                        "JOIN data d ON d.book = b.id "
                        "WHERE UPPER(d.format) IN ('EPUB', 'PDF') "
                        "ORDER BY b.last_modified DESC, b.id DESC;";

                    sqlite3_stmt *stmt = nullptr;
                    if (sqlite3_prepare_v2(cdb, sql, -1, &stmt, nullptr) != SQLITE_OK) {
                        err = sqlite3_errmsg(cdb);
                    } else {
                        std::unordered_map<int64_t, size_t> seen_book;
                        while (sqlite3_step(stmt) == SQLITE_ROW) {
                            int64_t bid = sqlite3_column_int64(stmt, 0);
                            auto col_str = [&](int c) -> std::string {
                                const unsigned char *t = sqlite3_column_text(stmt, c);
                                return t ? reinterpret_cast<const char *>(t) : "";
                            };
                            std::string fmt = ascii_lower(col_str(7));
                            std::string dname = col_str(8);
                            std::string rel_dir = col_str(2);
                            std::filesystem::path book_file =
                                std::filesystem::path(lib_dir) / rel_dir / (dname + "." + fmt);
                            if (!std::filesystem::exists(book_file, ec)) {
                                // Case-insensitive / uppercase extension fallback
                                std::filesystem::path upper_file =
                                    std::filesystem::path(lib_dir) / rel_dir / (dname + "." + col_str(7));
                                if (std::filesystem::exists(upper_file, ec)) book_file = upper_file;
                            }

                            // Prefer EPUB over PDF if both formats exist
                            if (auto sit = seen_book.find(bid); sit != seen_book.end()) {
                                if (fmt == "epub") {
                                    books[sit->second].path = book_file.string();
                                }
                                continue;
                            }

                            CalibreBook cbk;
                            cbk.id = bid;
                            cbk.title = col_str(1);
                            cbk.author = col_str(4);
                            cbk.series = col_str(5);
                            cbk.tags = col_str(6);
                            cbk.path = book_file.string();
                            int has_cover = sqlite3_column_int(stmt, 3);
                            if (has_cover) {
                                std::filesystem::path cov = std::filesystem::path(lib_dir) / rel_dir / "cover.jpg";
                                if (std::filesystem::exists(cov, ec)) {
                                    cbk.thumb_path = cov.string();
                                }
                            }
                            seen_book[bid] = books.size();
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
                    JanetTable *t = janet_table(7);
                    janet_table_put(t, janet_ckeywordv("id"), jhelp::make_str(b.path));
                    janet_table_put(t, janet_ckeywordv("calibre-id"), janet_wrap_number(static_cast<double>(b.id)));
                    janet_table_put(t, janet_ckeywordv("title"), jhelp::make_str(b.title));
                    janet_table_put(t, janet_ckeywordv("author"), jhelp::make_str(b.author));
                    janet_table_put(t, janet_ckeywordv("series"), jhelp::make_str(b.series));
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
