#include "ext/async_job.hpp"
#include "core/database.hpp"
#include "core/limits.hpp"
#include "janet/helpers.hpp"

#include <sqlite3.h>
#include <yyjson.h>
#include <zip.h>

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <ctime>
#include <stdexcept>
#include <string>
#include <vector>

namespace lr {

namespace {

// Zip-bomb limits: 256 MiB per entry, 4 GiB total archive ceiling, 100x ratio, 100k entries.
constexpr uint64_t kMaxEntryUncompressed = 256ULL * 1024 * 1024;
constexpr uint64_t kMaxTotalUncompressed = limits::kZipMaxUncompressedBytes;

struct ZipFileGuard {
    zip_file_t *zf = nullptr;
    ~ZipFileGuard() { if (zf) zip_fclose(zf); }
};

// Read an entry under size and compression-ratio zip-bomb limits; `total` accumulates across entries.
std::string read_zip_entry_limited(zip_file_t *zf,
                                   bool has_size,
                                   uint64_t declared_size,
                                   bool has_comp_size,
                                   uint64_t comp_size,
                                   uint64_t *total,
                                   const char *read_error) {
    if (has_size && declared_size > kMaxEntryUncompressed) {
        limits::throw_limit_exceeded("zip-size",
                                     "zip bomb: entry declares " + std::to_string(declared_size) +
                                         " uncompressed bytes (limit 256 MB)");
    }
    if (has_size && has_comp_size && limits::zip_ratio_exceeded(declared_size, comp_size)) {
        limits::throw_limit_exceeded("zip-ratio",
                                     "zip bomb: entry declared compression ratio exceeds 100x limit");
    }
    std::string data;
    if (has_size) data.reserve(static_cast<size_t>(declared_size));
    char buf[16384];
    while (true) {
        zip_int64_t n = zip_fread(zf, buf, sizeof(buf));
        if (n == 0) break;
        if (n < 0) throw std::runtime_error(read_error);
        uint64_t added = static_cast<uint64_t>(n);
        if (data.size() + added > kMaxEntryUncompressed) {
            limits::throw_limit_exceeded("zip-size", "zip bomb: entry exceeds 256 MB uncompressed limit");
        }
        if (has_comp_size && limits::zip_ratio_exceeded(data.size() + added, comp_size)) {
            limits::throw_limit_exceeded("zip-ratio", "zip bomb: entry compression ratio exceeds 100x limit");
        }
        if (total && *total + added > kMaxTotalUncompressed) {
            limits::throw_limit_exceeded("zip-size", "zip bomb: archive exceeds 4 GiB total uncompressed limit");
        }
        data.append(buf, static_cast<size_t>(n));
        if (total) *total += added;
    }
    return data;
}

struct YomitanImportStats {
    std::string title;
    int64_t terms = 0;
    int64_t meta = 0;
};

std::string read_opened_zip_index(zip_t *za, zip_uint64_t index, uint64_t *total = nullptr) {
    zip_stat_t st{};
    if (zip_stat_index(za, index, 0, &st) != 0) { throw std::runtime_error("zip_stat_index failed"); }
    zip_file_t *zf = zip_fopen_index(za, index, 0);
    if (!zf) { throw std::runtime_error(std::string("zip_fopen_index failed: ") + zip_strerror(za)); }
    ZipFileGuard zfg{zf};
    return read_zip_entry_limited(zf,
                                  (st.valid & ZIP_STAT_SIZE) != 0, st.size,
                                  (st.valid & ZIP_STAT_COMP_SIZE) != 0, st.comp_size,
                                  total, "zip_fread failed");
}

void flatten_glossary_val(yyjson_val *v, std::vector<std::string> &out, int depth = 0) {
    if (!v || depth > 64 || out.size() > 64) return;
    if (yyjson_is_str(v)) {
        std::string s = jhelp::trim_ws(yyjson_get_str(v), yyjson_get_len(v));
        if (!s.empty()) out.push_back(std::move(s));
        return;
    }
    if (yyjson_is_arr(v)) {
        size_t idx = 0, max = 0;
        yyjson_val *item = nullptr;
        yyjson_arr_foreach(v, idx, max, item) { flatten_glossary_val(item, out, depth + 1); }
        return;
    }
    if (yyjson_is_obj(v)) {
        if (yyjson_val *c = yyjson_obj_get(v, "content")) { flatten_glossary_val(c, out, depth + 1); }
        else if (yyjson_val *t = yyjson_obj_get(v, "text")) { flatten_glossary_val(t, out, depth + 1); }
    }
}

std::string extract_glossary_str(yyjson_val *v) {
    std::vector<std::string> parts;
    flatten_glossary_val(v, parts);
    constexpr size_t kCap = 4096;
    constexpr size_t kEllipsisLen = 3;
    std::string joined;
    joined.reserve(kCap);
    // Always compute the remaining budget from a value known to be <= kCap,
    // so a 4096-byte field can never underflow and let an arbitrarily large
    // part be appended. The ellipsis is included in the 4 KiB budget too.
    auto append_capped = [&](const char *s, size_t n) {
        const size_t room = joined.size() < kCap ? kCap - joined.size() : 0;
        joined.append(s, std::min(n, room));
    };
    for (size_t i = 0; i < parts.size(); ++i) {
        const bool add_sep = (i > 0 && !joined.empty());
        const size_t sep_len = add_sep ? 2 : 0;
        const size_t used = joined.size() + sep_len;
        if (used > kCap || kCap - used <= kEllipsisLen) { append_capped("...", kEllipsisLen); break; }
        const size_t budget = kCap - used - kEllipsisLen;
        if (parts[i].size() > budget) {
            if (add_sep) joined += "; ";
            append_capped(parts[i].data(), budget); append_capped("...", kEllipsisLen); break;
        }
        if (add_sep) joined += "; ";
        joined += parts[i];
    }
    return joined;
}

std::string yyjson_str_or_empty(yyjson_val *v) {
    if (!v || yyjson_is_null(v)) return {};
    if (yyjson_is_str(v)) {
        const char *s = yyjson_get_str(v);
        return s ? std::string(s, yyjson_get_len(v)) : std::string{};
    }
    if (yyjson_is_int(v)) return std::to_string(yyjson_get_sint(v));
    if (yyjson_is_real(v)) return std::to_string(yyjson_get_real(v));
    return {};
}

YomitanImportStats import_yomitan_zip_sync(const std::string &zip_path,
                                           const std::string &db_path,
                                           const std::atomic<bool> *cancel = nullptr) {
    int zerr = 0;
    zip_t *za = zip_open(zip_path.c_str(), ZIP_RDONLY, &zerr);
    if (!za) {
        zip_error_t ze; zip_error_init_with_code(&ze, zerr);
        std::string msg = zip_error_strerror(&ze); zip_error_fini(&ze);
        throw std::runtime_error("Cannot open Yomitan zip '" + zip_path + "': " + msg);
    }
    struct ZipGuard {
        zip_t *z;
        ~ZipGuard() { if (z) zip_close(z); }
    } zguard{za};
    uint64_t total_decompressed = 0; // shared zip-bomb budget for all entries in this archive
    zip_int64_t n_entries = zip_get_num_entries(za, 0);
    if (n_entries < 0 || n_entries > limits::kZipMaxEntries) {
        limits::throw_limit_exceeded("zip-entries",
                                     "ZIP archive entry count exceeds 100k limit: " + zip_path);
    }
    zip_int64_t idx_entry = -1;
    std::vector<std::pair<zip_uint64_t, std::string>> banks;
    for (zip_int64_t i = 0; i < n_entries; ++i) {
        const char *cname = zip_get_name(za, static_cast<zip_uint64_t>(i), 0);
        if (!cname) continue;
        std::string full = cname;
        if (!limits::is_safe_zip_path(full)) {
            limits::throw_limit_exceeded("zip-path-traversal",
                                         "ZIP archive contains unsafe entry path: " + full);
        }
        auto slash = full.find_last_of('/');
        std::string base = (slash == std::string::npos) ? full : full.substr(slash + 1);
        if (base == "index.json") { idx_entry = i; }
        else if (base.rfind("term_bank_", 0) == 0 || base.rfind("term_meta_bank_", 0) == 0) {
            banks.emplace_back(static_cast<zip_uint64_t>(i), std::move(base));
        }
    }
    if (idx_entry < 0) { throw std::runtime_error("Invalid Yomitan archive (missing index.json): " + zip_path); }
    std::string idx_json = read_opened_zip_index(za, static_cast<zip_uint64_t>(idx_entry), &total_decompressed);
    yyjson_doc *idx_doc = yyjson_read(idx_json.data(), idx_json.size(), 0);
    if (!idx_doc) { throw std::runtime_error("Failed to parse Yomitan index.json in: " + zip_path); }
    std::string title = zip_path;
    std::string rev;
    int fmt = 3;
    if (yyjson_val *root = yyjson_doc_get_root(idx_doc); root && yyjson_is_obj(root)) {
        if (auto t = yyjson_str_or_empty(yyjson_obj_get(root, "title")); !t.empty()) title = std::move(t);
        rev = yyjson_str_or_empty(yyjson_obj_get(root, "revision"));
        if (yyjson_val *fv = yyjson_obj_get(root, "format"); fv && yyjson_is_num(fv)) {
            fmt = static_cast<int>(yyjson_get_int(fv));
        }
    }
    yyjson_doc_free(idx_doc);
    sqlite3 *db = nullptr;
    if (sqlite3_open_v2(db_path.c_str(), &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nullptr) != SQLITE_OK) {
        std::string msg = db ? sqlite3_errmsg(db) : "sqlite3_open_v2 failed";
        if (db) sqlite3_close(db);
        throw std::runtime_error("Yomitan SQLite open failed: " + msg);
    }
    struct DbGuard {
        sqlite3 *d = nullptr;
        sqlite3_stmt *s_term = nullptr;
        sqlite3_stmt *s_meta = nullptr;
        bool in_tx = false;
        ~DbGuard() {
            if (s_term) sqlite3_finalize(s_term);
            if (s_meta) sqlite3_finalize(s_meta);
            if (in_tx && d) sqlite3_exec(d, "ROLLBACK;", nullptr, nullptr, nullptr);
            if (d) sqlite3_close(d);
        }
    } dbguard{db};
    auto exec_sql = [&](const char *sql) {
        char *em = nullptr;
        int rc = sqlite3_exec(db, sql, nullptr, nullptr, &em);
        if (rc != SQLITE_OK) {
            std::string err = em ? em : sqlite3_errmsg(db);
            if (em) sqlite3_free(em);
            throw std::runtime_error("Yomitan SQLite error: " + err);
        }
    };
    exec_sql("PRAGMA busy_timeout=15000;");
    exec_sql("PRAGMA journal_mode=WAL;");
    exec_sql("PRAGMA synchronous=NORMAL;");
    exec_sql(
        "CREATE TABLE IF NOT EXISTS yomitan_dicts ("
        "id INTEGER PRIMARY KEY AUTOINCREMENT, "
        "title TEXT UNIQUE NOT NULL, "
        "revision TEXT DEFAULT '', "
        "format INTEGER DEFAULT 3, "
        "imported_at INTEGER NOT NULL);");
    exec_sql(
        "CREATE TABLE IF NOT EXISTS yomitan_terms ("
        "id INTEGER PRIMARY KEY AUTOINCREMENT, "
        "dict_id INTEGER NOT NULL, "
        "expression TEXT NOT NULL, "
        "reading TEXT DEFAULT '', "
        "tags TEXT DEFAULT '', "
        "rules TEXT DEFAULT '', "
        "score INTEGER DEFAULT 0, "
        "glossary TEXT NOT NULL);");
    exec_sql("CREATE INDEX IF NOT EXISTS idx_yt_expr ON yomitan_terms(expression);");
    exec_sql("CREATE INDEX IF NOT EXISTS idx_yt_expr_lo ON yomitan_terms(LOWER(expression));");
    exec_sql("CREATE INDEX IF NOT EXISTS idx_yt_read ON yomitan_terms(reading);");
    // Keep DDL in sync with runtime/plugins/yomitan.janet (the schema's source of
    // truth), including the index yomitan/preload-async checks for.
    exec_sql("CREATE INDEX IF NOT EXISTS idx_yt_read_lo ON yomitan_terms(LOWER(reading));");
    exec_sql(
        "CREATE TABLE IF NOT EXISTS yomitan_meta ("
        "id INTEGER PRIMARY KEY AUTOINCREMENT, "
        "dict_id INTEGER NOT NULL, "
        "expression TEXT NOT NULL, "
        "mode TEXT NOT NULL, "
        "data TEXT NOT NULL);");
    exec_sql("CREATE INDEX IF NOT EXISTS idx_ym_expr ON yomitan_meta(expression);");
    exec_sql("BEGIN IMMEDIATE TRANSACTION;");
    dbguard.in_tx = true;
    sqlite3_stmt *s_dict = nullptr;
    if (sqlite3_prepare_v2(
            db,
            "INSERT INTO yomitan_dicts(title, revision, format, imported_at) "
            "VALUES(?1, ?2, ?3, ?4) "
            "ON CONFLICT(title) DO UPDATE SET revision=excluded.revision, format=excluded.format, imported_at=excluded.imported_at;",
            -1, &s_dict, nullptr) != SQLITE_OK) {
        throw std::runtime_error(sqlite3_errmsg(db));
    }
    sqlite3_bind_text(s_dict, 1, title.c_str(), static_cast<int>(title.size()), SQLITE_TRANSIENT);
    sqlite3_bind_text(s_dict, 2, rev.c_str(), static_cast<int>(rev.size()), SQLITE_TRANSIENT);
    sqlite3_bind_int(s_dict, 3, fmt);
    sqlite3_bind_int64(s_dict, 4, static_cast<sqlite3_int64>(std::time(nullptr)));
    if (sqlite3_step(s_dict) != SQLITE_DONE) {
        std::string err = sqlite3_errmsg(db); sqlite3_finalize(s_dict); throw std::runtime_error(err);
    }
    sqlite3_finalize(s_dict);
    int64_t dict_id = 0;
    sqlite3_stmt *s_sel = nullptr;
    if (sqlite3_prepare_v2(db, "SELECT id FROM yomitan_dicts WHERE title = ?1;", -1, &s_sel, nullptr) != SQLITE_OK) {
        throw std::runtime_error(sqlite3_errmsg(db));
    }
    sqlite3_bind_text(s_sel, 1, title.c_str(), static_cast<int>(title.size()), SQLITE_TRANSIENT);
    if (sqlite3_step(s_sel) == SQLITE_ROW) { dict_id = sqlite3_column_int64(s_sel, 0); }
    sqlite3_finalize(s_sel);
    if (dict_id <= 0) { throw std::runtime_error("Failed to resolve yomitan_dicts row id"); }
    for (const char *del_sql : {"DELETE FROM yomitan_terms WHERE dict_id = ?1;", "DELETE FROM yomitan_meta WHERE dict_id = ?1;"}) {
        sqlite3_stmt *s_del = nullptr;
        if (sqlite3_prepare_v2(db, del_sql, -1, &s_del, nullptr) != SQLITE_OK) {
            throw std::runtime_error(sqlite3_errmsg(db));
        }
        sqlite3_bind_int64(s_del, 1, dict_id);
        sqlite3_step(s_del); sqlite3_finalize(s_del);
    }
    if (sqlite3_prepare_v2(
            db,
            "INSERT INTO yomitan_terms(dict_id, expression, reading, tags, rules, score, glossary) "
            "VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7);",
            -1, &dbguard.s_term, nullptr) != SQLITE_OK) {
        throw std::runtime_error(sqlite3_errmsg(db));
    }
    if (sqlite3_prepare_v2(
            db,
            "INSERT INTO yomitan_meta(dict_id, expression, mode, data) VALUES(?1, ?2, ?3, ?4);",
            -1, &dbguard.s_meta, nullptr) != SQLITE_OK) {
        throw std::runtime_error(sqlite3_errmsg(db));
    }
    YomitanImportStats stats;
    stats.title = title;
    for (const auto &[zidx, base] : banks) {
        if (cancel && cancel->load(std::memory_order_acquire)) {
            throw std::runtime_error("yomitan/dict/import cancelled");
        }
        std::string json_raw = read_opened_zip_index(za, zidx, &total_decompressed);
        yyjson_doc *doc = yyjson_read(json_raw.data(), json_raw.size(), 0);
        if (!doc) continue;
        yyjson_val *root = yyjson_doc_get_root(doc);
        if (!root || !yyjson_is_arr(root)) { yyjson_doc_free(doc); continue; }
        if (base.rfind("term_bank_", 0) == 0) {
            size_t r_idx = 0, r_max = 0;
            yyjson_val *row = nullptr;
            yyjson_arr_foreach(root, r_idx, r_max, row) {
                if (!yyjson_is_arr(row) || yyjson_arr_size(row) < 6) continue;
                std::string expr = yyjson_str_or_empty(yyjson_arr_get(row, 0));
                if (expr.empty()) continue;
                std::string reading = yyjson_str_or_empty(yyjson_arr_get(row, 1));
                std::string tags = yyjson_str_or_empty(yyjson_arr_get(row, 2));
                std::string rules = yyjson_str_or_empty(yyjson_arr_get(row, 3));
                yyjson_val *sv = yyjson_arr_get(row, 4);
                int64_t score = (sv && yyjson_is_num(sv)) ? static_cast<int64_t>(yyjson_get_sint(sv)) : 0;
                std::string glossary = extract_glossary_str(yyjson_arr_get(row, 5));
                sqlite3_reset(dbguard.s_term);
                sqlite3_clear_bindings(dbguard.s_term);
                sqlite3_bind_int64(dbguard.s_term, 1, dict_id);
                sqlite3_bind_text(dbguard.s_term, 2, expr.c_str(), static_cast<int>(expr.size()), SQLITE_TRANSIENT);
                sqlite3_bind_text(dbguard.s_term, 3, reading.c_str(), static_cast<int>(reading.size()), SQLITE_TRANSIENT);
                sqlite3_bind_text(dbguard.s_term, 4, tags.c_str(), static_cast<int>(tags.size()), SQLITE_TRANSIENT);
                sqlite3_bind_text(dbguard.s_term, 5, rules.c_str(), static_cast<int>(rules.size()), SQLITE_TRANSIENT);
                sqlite3_bind_int64(dbguard.s_term, 6, score);
                sqlite3_bind_text(dbguard.s_term, 7, glossary.c_str(), static_cast<int>(glossary.size()), SQLITE_TRANSIENT);
                if (sqlite3_step(dbguard.s_term) != SQLITE_DONE) {
                    yyjson_doc_free(doc); throw std::runtime_error(sqlite3_errmsg(db));
                }
                ++stats.terms;
            }
        } else if (base.rfind("term_meta_bank_", 0) == 0) {
            size_t r_idx = 0, r_max = 0;
            yyjson_val *row = nullptr;
            yyjson_arr_foreach(root, r_idx, r_max, row) {
                if (!yyjson_is_arr(row) || yyjson_arr_size(row) < 3) continue;
                std::string expr = yyjson_str_or_empty(yyjson_arr_get(row, 0));
                std::string mode = yyjson_str_or_empty(yyjson_arr_get(row, 1));
                if (expr.empty() || mode.empty()) continue;
                yyjson_val *payload_v = yyjson_arr_get(row, 2);
                size_t json_len = 0;
                char *json_c = payload_v ? yyjson_val_write(payload_v, 0, &json_len) : nullptr;
                std::string payload = json_c ? std::string(json_c, json_len) : "null";
                if (json_c) std::free(json_c);
                sqlite3_reset(dbguard.s_meta);
                sqlite3_clear_bindings(dbguard.s_meta);
                sqlite3_bind_int64(dbguard.s_meta, 1, dict_id);
                sqlite3_bind_text(dbguard.s_meta, 2, expr.c_str(), static_cast<int>(expr.size()), SQLITE_TRANSIENT);
                sqlite3_bind_text(dbguard.s_meta, 3, mode.c_str(), static_cast<int>(mode.size()), SQLITE_TRANSIENT);
                sqlite3_bind_text(dbguard.s_meta, 4, payload.c_str(), static_cast<int>(payload.size()), SQLITE_TRANSIENT);
                if (sqlite3_step(dbguard.s_meta) != SQLITE_DONE) {
                    yyjson_doc_free(doc); throw std::runtime_error(sqlite3_errmsg(db));
                }
                ++stats.meta;
            }
        }
        yyjson_doc_free(doc);
    }
    exec_sql("COMMIT;");
    dbguard.in_tx = false;
    return stats;
}

extern "C" Janet cfun_yomitan_import_zip_async(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const char *path_c = janet_getcstring(argv, 0);
    Janet cb_val = jhelp::opt_callback(argc, argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        std::string zip_path = path_c ? path_c : "";
        std::string db_path = Database::instance().current_path().string();
        JobId jid = asyncjob::async_job<YomitanImportStats>(
            "yomitan-import: " + zip_path, cb_val,
            [zip_path, db_path](const asyncjob::Ctx &ctx, std::string &) {
                return import_yomitan_zip_sync(zip_path, db_path, ctx.cancel.get());
            },
            [](const YomitanImportStats &stats, std::string &) {
                JanetTable *res = janet_table(3);
                janet_table_put(res, janet_ckeywordv("title"), jhelp::make_str(stats.title));
                janet_table_put(res, janet_ckeywordv("terms"), janet_wrap_number(static_cast<double>(stats.terms)));
                janet_table_put(res, janet_ckeywordv("meta"), janet_wrap_number(static_cast<double>(stats.meta)));
                return janet_wrap_table(res);
            });
        return jhelp::make_id(jid);
    });
}

const JanetReg yomitan_cfuns[] = {
    {"dict/import", cfun_yomitan_import_zip_async, "(yomitan/dict/import zip-path &opt callback)\nImport a Yomitan .zip dictionary archive off-thread via libzip + yyjson + SQLite."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_zip_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "yomitan", yomitan_cfuns);
}

} // namespace lr
