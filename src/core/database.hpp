#pragma once

#include <janet.h>
#include <sqlite3.h>

#include <filesystem>
#include <string>

namespace lr {

class Database {
public:
    static Database &instance();

    bool open(const std::filesystem::path &path = {});
    void close();
    bool is_open() const { return db_ != nullptr; }

    bool exec(const std::string &sql, Janet params, int64_t *changes_out, int64_t *last_id_out, std::string &err_out);
    bool query(const std::string &sql, Janet params, Janet *rows_out, std::string &err_out);

    static std::filesystem::path default_db_path();
    std::filesystem::path db_path() const { return current_path(); }
    std::filesystem::path current_path() const {
        const char *fn = db_ ? sqlite3_db_filename(db_, "main") : nullptr;
        return (fn && *fn) ? std::filesystem::path(fn) : default_db_path();
    }

private:
    Database() = default;
    ~Database() { close(); }

    bool bind_params(sqlite3_stmt *stmt, Janet params, std::string &err_out);

    sqlite3 *db_ = nullptr;
};

} // namespace lr
