#include "ext/extensions.hpp"
#include "janet/helpers.hpp"

#include <xxhash.h>

#include <cstdio>

namespace lr {

namespace {

extern "C" Janet cfun_crypto_xxhash(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JanetByteView bv = janet_getbytes(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        XXH64_hash_t h = XXH3_64bits(bv.bytes, static_cast<size_t>(bv.len));
        char buf[17];
        std::snprintf(buf, sizeof(buf), "%016llx", static_cast<unsigned long long>(h));
        return jhelp::make_str(buf);
    });
}

const JanetReg crypto_cfuns[] = {
    {"hash/xxhash", cfun_crypto_xxhash, "(crypto/hash/xxhash bytes)\nCompute 64-bit XXH3 hash as 16-char lowercase hex string."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_crypto_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "crypto", crypto_cfuns);
}

} // namespace lr
