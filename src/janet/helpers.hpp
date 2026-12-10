#pragma once

#include "core/limits.hpp"

#include <janet.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstddef>
#include <cstdio>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>

namespace lr {
class Frame;
}

namespace lr::jhelp {

// Reject control bytes that would let a caller inject extra HTTP headers.
inline std::string sanitize_header_part(std::string s) {
    s.erase(std::remove_if(s.begin(), s.end(), [](unsigned char c) {
        return c == '\r' || c == '\n' || c == '\0';
    }), s.end());
    return s;
}

// Clamp untrusted doubles before casting to integral types (casting NaN/1e300 is UB).
inline double bounded_number(double v, double lo, double hi, double fallback) {
    if (!std::isfinite(v)) return fallback;
    return std::clamp(v, lo, hi);
}

// Escape a string for embedding in a Janet string literal. Shared by every
// C++ -> Janet code path that builds source text (IPC payloads, runtime paths).
inline std::string escape_janet_string(std::string_view s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
        case '\\': out += "\\\\"; break;
        case '"': out += "\\\""; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        default: out.push_back(static_cast<char>(c)); break;
        }
    }
    return out;
}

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

inline Janet to_janet(Janet v) { return v; }
inline Janet to_janet(bool v) { return janet_wrap_boolean(v ? 1 : 0); }
inline Janet to_janet(int32_t v) { return janet_wrap_number(static_cast<double>(v)); }
inline Janet to_janet(uint32_t v) { return janet_wrap_number(static_cast<double>(v)); }
inline Janet to_janet(int64_t v) { return janet_wrap_number(static_cast<double>(v)); }
inline Janet to_janet(uint64_t v) { return janet_wrap_number(static_cast<double>(v)); }
inline Janet to_janet(double v) { return janet_wrap_number(v); }
inline Janet to_janet(float v) { return janet_wrap_number(static_cast<double>(v)); }
inline Janet to_janet(std::string_view sv) { return make_str(sv); }
inline Janet to_janet(const std::string &s) { return make_str(s); }
inline Janet to_janet(const char *s) { return s ? make_str(s) : janet_wrap_nil(); }

// Resolve the optional frame id of a `(cmd &opt frame-id)` cfun. The id lives at
// `idx` and is the last argument; an absent or nil id means the current frame.
// Declared here (defined in janet/bindings.cpp) so this header stays free of the
// GTK/App dependency.
Frame *frame_arg(int32_t argc, Janet *argv, int32_t idx);

// Same for the `(cmd frame-id payload)` / `(cmd payload)` convention used by the
// simulation and REPL output cfuns: the id is leading, so a single argument is
// the payload and means "current frame".
Frame *frame_arg_leading(int32_t argc, Janet *argv, int32_t idx);

// Optional callback argument: nil when absent/nil, otherwise a wrapped function.
// A non-function value still fails through janet_getfunction, as at the call sites.
inline Janet opt_callback(int32_t argc, Janet *argv, int32_t idx) {
    return (argc > idx && !janet_checktype(argv[idx], JANET_NIL))
               ? janet_wrap_function(janet_getfunction(argv, idx)) : janet_wrap_nil();
}

template <typename Range>
Janet make_id_array(const Range &ids) {
    JanetArray *arr = janet_array(static_cast<int32_t>(ids.size()));
    for (auto id : ids) janet_array_push(arr, make_id(id));
    return janet_wrap_array(arr);
}

// janet_unwrap_number() is only valid for JANET_NUMBER values; an indexed view
// may contain arbitrary Janet values, so validate each element before unwrapping.
inline double checked_bbox_coord(const Janet *coords, int32_t i, const char *fn_name) {
    if (!janet_checktype(coords[i], JANET_NUMBER)) {
        throw std::runtime_error(std::string(fn_name) + ": bbox coordinates must be numbers");
    }
    return janet_unwrap_number(coords[i]);
}

inline std::string trim_ws(std::string s) {
    auto not_space = [](unsigned char c) { return !std::isspace(c); };
    s.erase(s.begin(), std::find_if(s.begin(), s.end(), not_space));
    s.erase(std::find_if(s.rbegin(), s.rend(), not_space).base(), s.end());
    return s;
}

inline std::string trim_ws(const char *s, size_t len) {
    return (!s || len == 0) ? std::string{} : trim_ws(std::string(s, len));
}

// Safely invoke a C++ lambda inside an extern "C" janet cfun without leaving live C++ objects on the stack if janet_panic is needed.
template <typename Fn>
inline Janet safe_cfun(Fn &&fn) {
    char err_buf[512];
    err_buf[0] = '\0';
    bool failed = false;
    bool is_limit_err = false;
    std::string limit_kind;
    Janet result = janet_wrap_nil();
    {
        try {
            result = fn();
        } catch (const lr::limits::LimitExceededError &e) {
            failed = true;
            is_limit_err = true;
            limit_kind = e.kind;
            std::snprintf(err_buf, sizeof(err_buf), "%s", e.what());
        } catch (const std::exception &e) {
            failed = true;
            std::snprintf(err_buf, sizeof(err_buf), "%s", e.what());
        } catch (...) {
            failed = true;
            std::snprintf(err_buf, sizeof(err_buf), "unknown C++ exception");
        }
    }
    if (failed) {
        if (is_limit_err) {
            JanetTable *t = janet_table(4);
            janet_table_put(t, janet_ckeywordv("verso/error"), janet_wrap_true());
            janet_table_put(t, janet_ckeywordv("category"), janet_ckeywordv("limit"));
            janet_table_put(t, janet_ckeywordv("kind"),
                            janet_ckeywordv(limit_kind.empty() ? "limit" : limit_kind.c_str()));
            janet_table_put(t, janet_ckeywordv("message"), janet_cstringv(err_buf));
            janet_panicv(janet_wrap_table(t));
        }
        janet_panic(err_buf);
    }
    return result;
}

} // namespace lr::jhelp
