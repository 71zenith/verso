#pragma once

#include <janet.h>

#include <cstdio>
#include <cstring>
#include <optional>
#include <string>
#include <string_view>

namespace lr::jhelp {

inline std::string to_std_string(Janet v) {
    if (janet_checktype(v, JANET_STRING) || janet_checktype(v, JANET_SYMBOL) ||
        janet_checktype(v, JANET_KEYWORD)) {
        const uint8_t *bytes = janet_unwrap_string(v);
        return std::string(reinterpret_cast<const char *>(bytes), janet_string_length(bytes));
    }
    if (janet_checktype(v, JANET_BUFFER)) {
        JanetBuffer *b = janet_unwrap_buffer(v);
        return std::string(reinterpret_cast<const char *>(b->data), b->count);
    }
    return {};
}

inline std::optional<std::string> opt_string_field(Janet tbl_or_struct, const char *key_kw) {
    if (!janet_checktype(tbl_or_struct, JANET_TABLE) && !janet_checktype(tbl_or_struct, JANET_STRUCT)) {
        return std::nullopt;
    }
    Janet v = janet_get(tbl_or_struct, janet_ckeywordv(key_kw));
    if (janet_checktype(v, JANET_NIL)) return std::nullopt;
    if (janet_checktype(v, JANET_STRING) || janet_checktype(v, JANET_KEYWORD) ||
        janet_checktype(v, JANET_SYMBOL) || janet_checktype(v, JANET_BUFFER)) {
        return to_std_string(v);
    }
    return std::nullopt;
}

inline std::optional<double> opt_number_field(Janet tbl_or_struct, const char *key_kw) {
    if (!janet_checktype(tbl_or_struct, JANET_TABLE) && !janet_checktype(tbl_or_struct, JANET_STRUCT)) {
        return std::nullopt;
    }
    Janet v = janet_get(tbl_or_struct, janet_ckeywordv(key_kw));
    if (janet_checktype(v, JANET_NUMBER)) {
        return janet_unwrap_number(v);
    }
    return std::nullopt;
}

inline std::optional<bool> opt_bool_field(Janet tbl_or_struct, const char *key_kw) {
    if (!janet_checktype(tbl_or_struct, JANET_TABLE) && !janet_checktype(tbl_or_struct, JANET_STRUCT)) {
        return std::nullopt;
    }
    Janet v = janet_get(tbl_or_struct, janet_ckeywordv(key_kw));
    if (janet_checktype(v, JANET_NIL)) return std::nullopt;
    return janet_truthy(v) != 0;
}

inline Janet opt_field(Janet tbl_or_struct, const char *key_kw) {
    if (!janet_checktype(tbl_or_struct, JANET_TABLE) && !janet_checktype(tbl_or_struct, JANET_STRUCT)) {
        return janet_wrap_nil();
    }
    return janet_get(tbl_or_struct, janet_ckeywordv(key_kw));
}

inline Janet make_str(std::string_view sv) {
    return janet_stringv(reinterpret_cast<const uint8_t *>(sv.data()), static_cast<int32_t>(sv.size()));
}

inline Janet make_id(uint64_t id) {
    return id == 0 ? janet_wrap_nil() : janet_wrap_number(static_cast<double>(id));
}

// Safely invoke a C++ lambda inside an extern "C" janet cfun without leaving live C++ objects on the stack if janet_panic is needed.
template <typename Fn>
inline Janet safe_cfun(Fn &&fn) {
    char err_buf[512];
    err_buf[0] = '\0';
    bool failed = false;
    Janet result = janet_wrap_nil();
    {
        try {
            result = fn();
        } catch (const std::exception &e) {
            failed = true;
            std::snprintf(err_buf, sizeof(err_buf), "%s", e.what());
        } catch (...) {
            failed = true;
            std::snprintf(err_buf, sizeof(err_buf), "unknown C++ exception");
        }
    }
    if (failed) {
        janet_panic(err_buf);
    }
    return result;
}

} // namespace lr::jhelp
