#include "ext/extensions.hpp"
#include "janet/helpers.hpp"

#include <openssl/evp.h>
#include <xxhash.h>

#include <array>
#include <cstdio>
#include <fstream>
#include <stdexcept>
#include <string>

namespace lr {

namespace {

std::string to_hex(const uint8_t *bytes, size_t len) {
    static constexpr char kHex[] = "0123456789abcdef";
    std::string out;
    out.resize(len * 2);
    for (size_t i = 0; i < len; ++i) {
        out[i * 2] = kHex[(bytes[i] >> 4) & 0xF];
        out[i * 2 + 1] = kHex[bytes[i] & 0xF];
    }
    return out;
}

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

extern "C" Janet cfun_crypto_sha256(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JanetByteView bv = janet_getbytes(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        std::array<uint8_t, EVP_MAX_MD_SIZE> digest{};
        unsigned int dlen = 0;
        if (EVP_Digest(bv.bytes, static_cast<size_t>(bv.len), digest.data(), &dlen, EVP_sha256(), nullptr) != 1) {
            throw std::runtime_error("crypto/sha256: EVP_Digest failed");
        }
        return jhelp::make_str(to_hex(digest.data(), dlen));
    });
}

extern "C" Janet cfun_crypto_sha256_file(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path_c = janet_getcstring(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        std::string path = path_c ? path_c : "";
        std::ifstream ifs(path, std::ios::binary);
        if (!ifs) {
            throw std::runtime_error("crypto/sha256-file: cannot open " + path);
        }
        EVP_MD_CTX *ctx = EVP_MD_CTX_new();
        if (!ctx) throw std::runtime_error("crypto/sha256-file: EVP_MD_CTX_new failed");
        if (EVP_DigestInit_ex(ctx, EVP_sha256(), nullptr) != 1) {
            EVP_MD_CTX_free(ctx);
            throw std::runtime_error("crypto/sha256-file: EVP_DigestInit_ex failed");
        }
        char buf[16384];
        while (ifs.read(buf, sizeof(buf)) || ifs.gcount() > 0) {
            if (EVP_DigestUpdate(ctx, buf, static_cast<size_t>(ifs.gcount())) != 1) {
                EVP_MD_CTX_free(ctx);
                throw std::runtime_error("crypto/sha256-file: EVP_DigestUpdate failed");
            }
            if (!ifs) break;
        }
        std::array<uint8_t, EVP_MAX_MD_SIZE> digest{};
        unsigned int dlen = 0;
        if (EVP_DigestFinal_ex(ctx, digest.data(), &dlen) != 1) {
            EVP_MD_CTX_free(ctx);
            throw std::runtime_error("crypto/sha256-file: EVP_DigestFinal_ex failed");
        }
        EVP_MD_CTX_free(ctx);
        return jhelp::make_str(to_hex(digest.data(), dlen));
    });
}

const JanetReg crypto_cfuns[] = {
    {"xxhash", cfun_crypto_xxhash, "(crypto/xxhash bytes)\nCompute 64-bit XXH3 hash as 16-char lowercase hex string."},
    {"sha256", cfun_crypto_sha256, "(crypto/sha256 bytes)\nCompute SHA-256 digest as 64-char lowercase hex string."},
    {"sha256-file", cfun_crypto_sha256_file, "(crypto/sha256-file path)\nCompute SHA-256 digest of file contents."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_crypto_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "crypto", crypto_cfuns);
}

} // namespace lr
