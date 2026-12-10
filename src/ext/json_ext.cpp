#include "ext/extensions.hpp"
#include "core/limits.hpp"
#include "janet/helpers.hpp"

#include <yyjson.h>

#include <cmath>
#include <cstdlib>
#include <stdexcept>
#include <string>

namespace lr {

namespace {

Janet yyjson_to_janet(yyjson_val *val, uint64_t max_bytes, uint64_t &bytes_seen, int depth = 0) {
    if (!val) return janet_wrap_nil();
    if (depth > limits::kJsonMaxDepth) {
        limits::throw_limit_exceeded("json-depth", "json/value/decode: maximum nesting depth (64) exceeded");
    }
    switch (yyjson_get_type(val)) {
    case YYJSON_TYPE_NULL:
        return janet_wrap_nil();
    case YYJSON_TYPE_BOOL:
        return janet_wrap_boolean(yyjson_get_bool(val) ? 1 : 0);
    case YYJSON_TYPE_NUM: {
        if (yyjson_is_sint(val)) {
            return janet_wrap_number(static_cast<double>(yyjson_get_sint(val)));
        }
        if (yyjson_is_uint(val)) {
            return janet_wrap_number(static_cast<double>(yyjson_get_uint(val)));
        }
        return janet_wrap_number(yyjson_get_real(val));
    }
    case YYJSON_TYPE_STR: {
        const char *s = yyjson_get_str(val);
        size_t len = yyjson_get_len(val);
        if (len > max_bytes || bytes_seen + len > max_bytes) {
            limits::throw_limit_exceeded("json-size", "json/value/decode: string size exceeds limit");
        }
        bytes_seen += len;
        return janet_stringv(reinterpret_cast<const uint8_t *>(s ? s : ""), static_cast<int32_t>(len));
    }
    case YYJSON_TYPE_ARR: {
        size_t arr_sz = yyjson_arr_size(val);
        if (arr_sz > max_bytes || bytes_seen + arr_sz > max_bytes) {
            limits::throw_limit_exceeded("json-size", "json/value/decode: array size exceeds limit");
        }
        bytes_seen += arr_sz;
        JanetArray *arr = janet_array(static_cast<int32_t>(arr_sz));
        yyjson_arr_iter it = yyjson_arr_iter_with(val);
        yyjson_val *elem = nullptr;
        while ((elem = yyjson_arr_iter_next(&it)) != nullptr) {
            janet_array_push(arr, yyjson_to_janet(elem, max_bytes, bytes_seen, depth + 1));
        }
        return janet_wrap_array(arr);
    }
    case YYJSON_TYPE_OBJ: {
        size_t obj_sz = yyjson_obj_size(val);
        if (obj_sz > max_bytes || bytes_seen + obj_sz > max_bytes) {
            limits::throw_limit_exceeded("json-size", "json/value/decode: object size exceeds limit");
        }
        bytes_seen += obj_sz;
        JanetTable *tbl = janet_table(static_cast<int32_t>(obj_sz));
        yyjson_obj_iter it = yyjson_obj_iter_with(val);
        yyjson_val *k = nullptr;
        while ((k = yyjson_obj_iter_next(&it)) != nullptr) {
            yyjson_val *v = yyjson_obj_iter_get_val(k);
            const char *ks = yyjson_get_str(k);
            size_t kl = yyjson_get_len(k);
            if (kl > max_bytes || bytes_seen + kl > max_bytes) {
                limits::throw_limit_exceeded("json-size", "json/value/decode: key size exceeds limit");
            }
            bytes_seen += kl;
            Janet jk = janet_keywordv(reinterpret_cast<const uint8_t *>(ks ? ks : ""), static_cast<int32_t>(kl));
            janet_table_put(tbl, jk, yyjson_to_janet(v, max_bytes, bytes_seen, depth + 1));
        }
        return janet_wrap_table(tbl);
    }
    default:
        return janet_wrap_nil();
    }
}

yyjson_mut_val *janet_to_yyjson(yyjson_mut_doc *doc, Janet v, uint64_t max_bytes, uint64_t &bytes_seen, int depth = 0) {
    if (depth > limits::kJsonMaxDepth) {
        limits::throw_limit_exceeded("json-depth", "json/value/encode: maximum nesting depth (64) exceeded");
    }
    switch (janet_type(v)) {
    case JANET_NIL:
        return yyjson_mut_null(doc);
    case JANET_BOOLEAN:
        return yyjson_mut_bool(doc, janet_unwrap_boolean(v) != 0);
    case JANET_NUMBER: {
        double d = janet_unwrap_number(v);
        if (!std::isfinite(d)) return yyjson_mut_null(doc);
        if (janet_checkint64(v)) {
            return yyjson_mut_sint(doc, static_cast<int64_t>(d));
        }
        return yyjson_mut_real(doc, d);
    }
    case JANET_STRING:
    case JANET_SYMBOL:
    case JANET_KEYWORD: {
        const uint8_t *s = janet_unwrap_string(v);
        int32_t len = janet_string_length(s);
        size_t ulen = len > 0 ? static_cast<size_t>(len) : 0;
        if (ulen > max_bytes || bytes_seen + ulen > max_bytes) {
            limits::throw_limit_exceeded("json-size", "json/value/encode: string size exceeds limit");
        }
        bytes_seen += ulen;
        return yyjson_mut_strncpy(doc, reinterpret_cast<const char *>(s), ulen);
    }
    case JANET_BUFFER: {
        JanetBuffer *b = janet_unwrap_buffer(v);
        size_t ulen = b->count > 0 ? static_cast<size_t>(b->count) : 0;
        if (ulen > max_bytes || bytes_seen + ulen > max_bytes) {
            limits::throw_limit_exceeded("json-size", "json/value/encode: buffer size exceeds limit");
        }
        bytes_seen += ulen;
        return yyjson_mut_strncpy(doc, reinterpret_cast<const char *>(b->data), ulen);
    }
    case JANET_ARRAY:
    case JANET_TUPLE: {
        yyjson_mut_val *arr = yyjson_mut_arr(doc);
        const Janet *items = nullptr;
        int32_t len = 0;
        janet_indexed_view(v, &items, &len);
        size_t ulen = len > 0 ? static_cast<size_t>(len) : 0;
        if (ulen > max_bytes || bytes_seen + ulen > max_bytes) {
            limits::throw_limit_exceeded("json-size", "json/value/encode: array size exceeds limit");
        }
        bytes_seen += ulen;
        for (int32_t i = 0; i < len; ++i) {
            yyjson_mut_arr_append(arr, janet_to_yyjson(doc, items[i], max_bytes, bytes_seen, depth + 1));
        }
        return arr;
    }
    case JANET_TABLE:
    case JANET_STRUCT: {
        yyjson_mut_val *obj = yyjson_mut_obj(doc);
        const JanetKV *kvs = nullptr;
        int32_t len = 0, cap = 0;
        janet_dictionary_view(v, &kvs, &len, &cap);
        for (int32_t i = 0; i < cap; ++i) {
            if (janet_checktype(kvs[i].key, JANET_NIL)) continue;
            std::string ks = jhelp::to_std_string(kvs[i].key);
            if (ks.empty() && !janet_checktype(kvs[i].key, JANET_STRING)) {
                JanetString fmt = janet_formatc("%v", kvs[i].key);
                ks.assign(reinterpret_cast<const char *>(fmt), janet_string_length(fmt));
            }
            if (ks.size() > max_bytes || bytes_seen + ks.size() > max_bytes) {
                limits::throw_limit_exceeded("json-size", "json/value/encode: key size exceeds limit");
            }
            bytes_seen += ks.size();
            yyjson_mut_val *jk = yyjson_mut_strncpy(doc, ks.data(), ks.size());
            yyjson_mut_val *jv = janet_to_yyjson(doc, kvs[i].value, max_bytes, bytes_seen, depth + 1);
            yyjson_mut_obj_add(obj, jk, jv);
        }
        return obj;
    }
    default: {
        JanetString fmt = janet_formatc("%v", v);
        return yyjson_mut_strncpy(doc, reinterpret_cast<const char *>(fmt), janet_string_length(fmt));
    }
    }
}

extern "C" Janet cfun_json_decode(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JanetByteView bv = janet_getbytes(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        const uint64_t max_bytes = limits::json_max_bytes();
        if (bv.len < 0 || static_cast<uint64_t>(bv.len) > max_bytes) {
            limits::throw_limit_exceeded("json-size", "json/value/decode: input exceeds size limit");
        }
        yyjson_read_err err{};
        yyjson_doc *doc = yyjson_read_opts(
            const_cast<char *>(reinterpret_cast<const char *>(bv.bytes)),
            static_cast<size_t>(bv.len),
            0, nullptr, &err);
        if (!doc) {
            throw std::runtime_error(std::string("json/value/decode error: ") + (err.msg ? err.msg : "invalid JSON"));
        }
        try {
            uint64_t bytes_seen = 0;
            Janet out = yyjson_to_janet(yyjson_doc_get_root(doc), max_bytes, bytes_seen);
            yyjson_doc_free(doc);
            return out;
        } catch (...) {
            yyjson_doc_free(doc);
            throw;
        }
    });
}

extern "C" Janet cfun_json_encode(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    bool pretty = argc >= 2 && janet_truthy(argv[1]) != 0;
    return jhelp::safe_cfun([&]() -> Janet {
        const uint64_t max_bytes = limits::json_max_bytes();
        yyjson_mut_doc *doc = yyjson_mut_doc_new(nullptr);
        if (!doc) throw std::runtime_error("json/value/encode: failed allocating yyjson doc");
        try {
            uint64_t bytes_seen = 0;
            yyjson_mut_val *root = janet_to_yyjson(doc, argv[0], max_bytes, bytes_seen);
            yyjson_mut_doc_set_root(doc, root);
        } catch (...) {
            yyjson_mut_doc_free(doc);
            throw;
        }
        yyjson_write_flag flags = pretty ? YYJSON_WRITE_PRETTY : 0;
        size_t len = 0;
        char *json = yyjson_mut_write(doc, flags, &len);
        yyjson_mut_doc_free(doc);
        if (!json) throw std::runtime_error("json/value/encode: serialization failed");
        if (static_cast<uint64_t>(len) > max_bytes) {
            std::free(json);
            limits::throw_limit_exceeded("json-size", "json/value/encode: output exceeds size limit");
        }
        Janet out = janet_stringv(reinterpret_cast<const uint8_t *>(json), static_cast<int32_t>(len));
        std::free(json);
        return out;
    });
}

const JanetReg json_cfuns[] = {
    {"value/decode", cfun_json_decode, "(json/value/decode str)\nDecode JSON string into Janet values (object keys become keywords)."},
    {"value/encode", cfun_json_encode, "(json/value/encode val &opt pretty)\nEncode Janet value into a JSON string."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_json_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "json", json_cfuns);
}

} // namespace lr
