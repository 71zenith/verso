#include "core/database.hpp"
#include "janet/helpers.hpp"

#include <cstdlib>

namespace lr {

Database &Database::instance() {
    static Database inst;
    return inst;
}

std::filesystem::path Database::default_db_path() {
    if (const char *override_path = std::getenv("VERSO_DB_PATH"); override_path && *override_path) {
        return std::filesystem::path(override_path);
    }
    if (const char *xdg = std::getenv("XDG_DATA_HOME"); xdg && *xdg) {
        return std::filesystem::path(xdg) / "verso" / "verso.db";
    }
    const char *home = std::getenv("HOME");
    return std::filesystem::path(home ? home : "/tmp") / ".local" / "share" / "verso" / "verso.db";
}

bool Database::open(const std::filesystem::path &path) {
    close();
    std::filesystem::path target = path.empty() ? default_db_path() : path;
    if (target != ":memory:" && target.has_parent_path()) {
        std::error_code ec;
        std::filesystem::create_directories(target.parent_path(), ec);
    }
    if (sqlite3_open_v2(target.c_str(), &db_, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nullptr) != SQLITE_OK) {
        // sqlite3_open_v2() may allocate a handle even on failure; never drop it.
        if (db_) {
            sqlite3_close_v2(db_);
            db_ = nullptr;
        }
        return false;
    }
    char *errmsg = nullptr;
    const char *pragmas =
        "PRAGMA journal_mode=WAL;"
        "PRAGMA synchronous=NORMAL;"
        "PRAGMA foreign_keys=ON;"
        "PRAGMA busy_timeout=5000;"
        "PRAGMA cache_size=-32768;"
        "PRAGMA mmap_size=268435456;"
        "PRAGMA temp_store=MEMORY;";
    if (sqlite3_exec(db_, pragmas, nullptr, nullptr, &errmsg) != SQLITE_OK) {
        if (errmsg) sqlite3_free(errmsg);
    }
    return true;
}

void Database::close() {
    if (db_) {
        sqlite3_close_v2(db_);
        db_ = nullptr;
    }
}

bool Database::bind_params(sqlite3_stmt *stmt, Janet params, std::string &err_out) {
    if (janet_checktype(params, JANET_NIL)) {
        return true;
    }
    const Janet *items = nullptr;
    int32_t len = 0;
    if (!janet_indexed_view(params, &items, &len)) {
        err_out = "SQL params must be an array, tuple, or nil";
        return false;
    }
    int param_count = sqlite3_bind_parameter_count(stmt);
    if (len != param_count) {
        err_out = "SQL parameter count mismatch: expected " + std::to_string(param_count) +
                  ", got " + std::to_string(len);
        return false;
    }

    for (int32_t i = 0; i < len; ++i) {
        int col = i + 1;
        Janet v = items[i];
        int rc = SQLITE_OK;
        switch (janet_type(v)) {
        case JANET_NIL:
            rc = sqlite3_bind_null(stmt, col);
            break;
        case JANET_BOOLEAN:
            rc = sqlite3_bind_int64(stmt, col, janet_unwrap_boolean(v) ? 1 : 0);
            break;
        case JANET_NUMBER: {
            double d = janet_unwrap_number(v);
            if (janet_checkint64(v)) {
                rc = sqlite3_bind_int64(stmt, col, static_cast<sqlite3_int64>(d));
            } else {
                rc = sqlite3_bind_double(stmt, col, d);
            }
            break;
        }
        case JANET_STRING:
        case JANET_SYMBOL:
        case JANET_KEYWORD: {
            const uint8_t *s = janet_unwrap_string(v);
            int32_t slen = janet_string_length(s);
            rc = sqlite3_bind_text(stmt, col, reinterpret_cast<const char *>(s), slen, SQLITE_TRANSIENT);
            break;
        }
        case JANET_BUFFER: {
            JanetBuffer *b = janet_unwrap_buffer(v);
            rc = sqlite3_bind_blob(stmt, col, b->data, b->count, SQLITE_TRANSIENT);
            break;
        }
        default: {
            JanetString s = janet_formatc("%v", v);
            rc = sqlite3_bind_text(stmt, col, reinterpret_cast<const char *>(s), janet_string_length(s), SQLITE_TRANSIENT);
            break;
        }
        }
        if (rc != SQLITE_OK) {
            err_out = sqlite3_errmsg(db_);
            return false;
        }
    }
    return true;
}

bool Database::exec(const std::string &sql, Janet params, int64_t *changes_out, int64_t *last_id_out, std::string &err_out) {
    if (!db_ && !open()) {
        err_out = "failed to open SQLite database";
        return false;
    }
    if (janet_checktype(params, JANET_NIL)) {
        char *errmsg = nullptr;
        if (sqlite3_exec(db_, sql.c_str(), nullptr, nullptr, &errmsg) != SQLITE_OK) {
            err_out = errmsg ? errmsg : sqlite3_errmsg(db_);
            if (errmsg) sqlite3_free(errmsg);
            return false;
        }
        if (changes_out) *changes_out = sqlite3_changes64(db_);
        if (last_id_out) *last_id_out = sqlite3_last_insert_rowid(db_);
        return true;
    }

    sqlite3_stmt *stmt = nullptr;
    if (sqlite3_prepare_v2(db_, sql.c_str(), static_cast<int>(sql.size()), &stmt, nullptr) != SQLITE_OK) {
        err_out = sqlite3_errmsg(db_);
        return false;
    }
    if (!bind_params(stmt, params, err_out)) {
        sqlite3_finalize(stmt);
        return false;
    }
    int rc = SQLITE_DONE;
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
    }
    if (rc != SQLITE_DONE) {
        err_out = sqlite3_errmsg(db_);
        sqlite3_finalize(stmt);
        return false;
    }
    sqlite3_finalize(stmt);
    if (changes_out) *changes_out = sqlite3_changes64(db_);
    if (last_id_out) *last_id_out = sqlite3_last_insert_rowid(db_);
    return true;
}

bool Database::query(const std::string &sql, Janet params, Janet *rows_out, std::string &err_out) {
    if (!db_ && !open()) {
        err_out = "failed to open SQLite database";
        return false;
    }
    sqlite3_stmt *stmt = nullptr;
    if (sqlite3_prepare_v2(db_, sql.c_str(), static_cast<int>(sql.size()), &stmt, nullptr) != SQLITE_OK) {
        err_out = sqlite3_errmsg(db_);
        return false;
    }
    if (!bind_params(stmt, params, err_out)) {
        sqlite3_finalize(stmt);
        return false;
    }

    int col_count = sqlite3_column_count(stmt);
    JanetArray *rows = janet_array(8);

    int rc = SQLITE_OK;
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        JanetTable *row = janet_table(col_count);
        for (int c = 0; c < col_count; ++c) {
            const char *name = sqlite3_column_name(stmt, c);
            Janet key = janet_ckeywordv(name ? name : "");
            Janet val = janet_wrap_nil();
            switch (sqlite3_column_type(stmt, c)) {
            case SQLITE_NULL:
                val = janet_wrap_nil();
                break;
            case SQLITE_INTEGER:
                val = janet_wrap_number(static_cast<double>(sqlite3_column_int64(stmt, c)));
                break;
            case SQLITE_FLOAT:
                val = janet_wrap_number(sqlite3_column_double(stmt, c));
                break;
            case SQLITE_TEXT: {
                const unsigned char *txt = sqlite3_column_text(stmt, c);
                int bytes = sqlite3_column_bytes(stmt, c);
                val = janet_stringv(txt ? txt : reinterpret_cast<const unsigned char *>(""), bytes);
                break;
            }
            case SQLITE_BLOB: {
                const void *blob = sqlite3_column_blob(stmt, c);
                int bytes = sqlite3_column_bytes(stmt, c);
                JanetBuffer *b = janet_buffer(bytes);
                if (blob && bytes > 0) {
                    janet_buffer_push_bytes(b, static_cast<const uint8_t *>(blob), bytes);
                }
                val = janet_wrap_buffer(b);
                break;
            }
            }
            janet_table_put(row, key, val);
        }
        janet_array_push(rows, janet_wrap_table(row));
    }

    if (rc != SQLITE_DONE) {
        err_out = sqlite3_errmsg(db_);
        sqlite3_finalize(stmt);
        return false;
    }
    sqlite3_finalize(stmt);
    if (rows_out) *rows_out = janet_wrap_array(rows);
    return true;
}

} // namespace lr
