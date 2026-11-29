// Generic SHA-256 (optional state/length bias) and base64/hex helpers for Janet.

#include "ext/extensions.hpp"
#include "janet/helpers.hpp"

#include <array>
#include <cctype>
#include <cstdint>
#include <cstring>
#include <limits>
#include <stdexcept>
#include <string>
#include <vector>

namespace lr {
namespace {

static constexpr uint32_t kK[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u,
    0x923f82a4u, 0xab1c5ed5u, 0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
    0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u, 0xe49b69c1u, 0xefbe4786u,
    0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u,
    0x06ca6351u, 0x14292967u, 0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
    0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u, 0xa2bfe8a1u, 0xa81a664bu,
    0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au,
    0x5b9cca4fu, 0x682e6ff3u, 0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
    0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u,
};

static inline uint32_t rotr(uint32_t x, int n) {
    return (x >> n) | (x << (32 - n));
}

// Optional custom IV (state) and length bias; null state uses the standard IV.
static std::array<uint8_t, 32> sha256(const uint8_t *msg, size_t len,
                                      const uint8_t *state, uint64_t bias) {
    static constexpr uint32_t kIV[8] = {
        0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
        0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u,
    };
    uint32_t h[8];
    for (int i = 0; i < 8; ++i) {
        if (!state) {
            h[i] = kIV[i];
        } else {
            const uint8_t *s = state + size_t{4} * i;
            h[i] = (uint32_t(s[0]) << 24) | (uint32_t(s[1]) << 16) |
                   (uint32_t(s[2]) << 8) | uint32_t(s[3]);
        }
    }
    size_t pad = len + 1;
    while (pad % 64 != 56) ++pad;
    std::vector<uint8_t> buf(pad + 8, 0);
    if (len) std::memcpy(buf.data(), msg, len);
    buf[len] = 0x80;
    uint64_t bits = (len + bias) * 8;
    for (int i = 7; i >= 0; --i) buf[pad + (7 - i)] = uint8_t(bits >> (8 * i));

    for (size_t off = 0; off < buf.size(); off += 64) {
        uint32_t w[64];
        for (int i = 0; i < 16; ++i) {
            const size_t base = off + size_t{4} * i;
            w[i] = (uint32_t(buf[base]) << 24) |
                   (uint32_t(buf[base + 1]) << 16) |
                   (uint32_t(buf[base + 2]) << 8) | uint32_t(buf[base + 3]);
        }
        for (int i = 16; i < 64; ++i) {
            uint32_t s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
            uint32_t s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16] + s0 + w[i - 7] + s1;
        }
        uint32_t a = h[0], b = h[1], c = h[2], d = h[3];
        uint32_t e = h[4], f = h[5], g = h[6], hh = h[7];
        for (int i = 0; i < 64; ++i) {
            uint32_t s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
            uint32_t ch = (e & f) ^ (~e & g);
            uint32_t t1 = hh + s1 + ch + kK[i] + w[i];
            uint32_t s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
            uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
            uint32_t t2 = s0 + maj;
            hh = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;
        }
        h[0] += a; h[1] += b; h[2] += c; h[3] += d;
        h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
    }
    std::array<uint8_t, 32> out{};
    for (int i = 0; i < 8; ++i) {
        const size_t base = size_t{4} * i;
        out[base] = uint8_t(h[i] >> 24);
        out[base + 1] = uint8_t(h[i] >> 16);
        out[base + 2] = uint8_t(h[i] >> 8);
        out[base + 3] = uint8_t(h[i]);
    }
    return out;
}

static std::string to_hex(const uint8_t *bytes, size_t len) {
    static constexpr char hex[] = "0123456789abcdef";
    std::string out;
    out.resize(len * 2);
    for (size_t i = 0; i < len; ++i) {
        out[2 * i] = hex[(bytes[i] >> 4) & 0xF];
        out[2 * i + 1] = hex[bytes[i] & 0xF];
    }
    return out;
}

static int hex_nibble(unsigned char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static JanetBuffer *decode_hex(const uint8_t *s, int32_t len) {
    JanetBuffer *out = janet_buffer(len / 2 + 1);
    int hi = -1;
    for (int32_t i = 0; i < len; ++i) {
        int v = hex_nibble(s[i]);
        if (v < 0) continue;
        if (hi < 0) hi = v;
        else {
            janet_buffer_push_u8(out, uint8_t((hi << 4) | v));
            hi = -1;
        }
    }
    return out;
}


enum class Alphabet : uint8_t { Standard, Url };

static const char *alphabet_str(Alphabet a) {
    return a == Alphabet::Standard
        ? "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        : "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
}

static Alphabet parse_alphabet(Janet opts) {
    Janet v = jhelp::opt_field(opts, "alphabet");
    if (janet_checktype(v, JANET_KEYWORD) || janet_checktype(v, JANET_STRING)) {
        std::string s = jhelp::to_std_string(v);
        if (s == "url" || s == "urlsafe" || s == ":url") return Alphabet::Url;
    }
    return Alphabet::Standard;
}

static bool parse_padding(Janet opts, bool def) {
    Janet v = jhelp::opt_field(opts, "padding");
    if (janet_checktype(v, JANET_BOOLEAN)) return janet_truthy(v) != 0;
    return def;
}

static JanetBuffer *b64_encode(const uint8_t *data, int32_t len, Alphabet alphabet, bool padding) {
    const char *ab = alphabet_str(alphabet);
    // Compute capacity in size_t: int32_t JanetBuffer capacity would overflow.
    size_t cap = (static_cast<size_t>(len) + 2) / 3 * 4;
    if (cap > static_cast<size_t>(std::numeric_limits<int32_t>::max())) {
        throw std::runtime_error("encoding/base64/encode: input too large");
    }
    JanetBuffer *out = janet_buffer(static_cast<int32_t>(cap));
    uint32_t acc = 0;
    int bits = 0;
    for (int32_t i = 0; i < len; ++i) {
        acc = (acc << 8) | data[i];
        bits += 8;
        while (bits >= 6) {
            bits -= 6;
            janet_buffer_push_u8(out, uint8_t(ab[(acc >> bits) & 63]));
        }
    }
    if (bits > 0) janet_buffer_push_u8(out, uint8_t(ab[(acc << (6 - bits)) & 63]));
    if (padding) while (out->count % 4 != 0) janet_buffer_push_u8(out, '=');
    return out;
}

static JanetBuffer *b64_decode(const uint8_t *s, int32_t len) {
    int table[256];
    for (int i = 0; i < 256; ++i) table[i] = -1;
    const char *std_ab = alphabet_str(Alphabet::Standard);
    const char *url_ab = alphabet_str(Alphabet::Url);
    for (int i = 0; i < 64; ++i) {
        table[(unsigned char)std_ab[i]] = i;
        table[(unsigned char)url_ab[i]] = i;
    }
    // len * 3 overflows int32_t for inputs over ~715 MB; use size_t and check.
    size_t cap = static_cast<size_t>(len) * 3 / 4 + 2;
    if (cap > static_cast<size_t>(std::numeric_limits<int32_t>::max())) {
        throw std::runtime_error("encoding/base64/decode: input too large");
    }
    JanetBuffer *out = janet_buffer(static_cast<int32_t>(cap));
    uint32_t acc = 0;
    int bits = 0;
    for (int32_t i = 0; i < len; ++i) {
        unsigned char c = s[i];
        if (c == '=') break;
        int v = table[c];
        if (v < 0) continue; // ignore whitespace / junk like the site codec does
        acc = (acc << 6) | uint32_t(v);
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            janet_buffer_push_u8(out, uint8_t((acc >> bits) & 0xFF));
        }
    }
    return out;
}


extern "C" Janet cfun_crypto_sha256_ex(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 3);
    JanetByteView msg = janet_getbytes(argv, 0);
    const uint8_t *state = nullptr;
    uint8_t state_buf[32];
    uint64_t bias = 0;
    if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
        JanetByteView sv = janet_getbytes(argv, 1);
        if (sv.len != 32) janet_panic("crypto/hash/sha256: :state must be 32 bytes");
        std::memcpy(state_buf, sv.bytes, 32);
        state = state_buf;
    }
    if (argc == 3) {
        int64_t raw = janet_getinteger(argv, 2);
        if (raw < 0) janet_panic("crypto/hash/sha256: length-bias must be non-negative");
        bias = (uint64_t)raw;
    }
    if (bias > (UINT64_MAX / 8) - msg.len) {
        janet_panic("crypto/hash/sha256: length-bias overflows the length field");
    }
    return jhelp::safe_cfun([&]() -> Janet {
        auto digest = sha256((const uint8_t *)msg.bytes, (size_t)msg.len, state, bias);
        return jhelp::make_str(to_hex(digest.data(), digest.size()));
    });
}

// Reuse crypto_ext's unregistered cfun via extern "C" instead of duplicating it.
extern "C" Janet cfun_crypto_sha256_file(int32_t argc, Janet *argv);

extern "C" Janet cfun_base64_encode(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    JanetByteView bv = janet_getbytes(argv, 0);
    Janet opts = argc == 2 ? argv[1] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        Alphabet a = parse_alphabet(opts);
        bool pad = parse_padding(opts, a == Alphabet::Standard);
        JanetBuffer *out = b64_encode((const uint8_t *)bv.bytes, bv.len, a, pad);
        return janet_wrap_buffer(out);
    });
}

extern "C" Janet cfun_base64_decode(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    JanetByteView bv = janet_getbytes(argv, 0);
    Janet opts = argc == 2 ? argv[1] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        Janet v = jhelp::opt_field(opts, "alphabet");
        std::string name = janet_checktype(v, JANET_NIL) ? "" : jhelp::to_std_string(v);
        if (name == "hex" || name == ":hex") {
            return janet_wrap_buffer(decode_hex((const uint8_t *)bv.bytes, bv.len));
        }
        return janet_wrap_buffer(b64_decode((const uint8_t *)bv.bytes, bv.len));
    });
}

const JanetReg crypto_cfuns[] = {
    {"hash/sha256", cfun_crypto_sha256_ex,     "(crypto/hash/sha256 bytes &opt state length-bias)\n"
     "SHA-256 as lowercase hex. With STATE (32 raw bytes) uses a custom initial state; "
     "LENGTH-BIAS is added to the message length in the padding field. "
     "Standard SHA-256 when called with just BYTES."},
    {"hash/sha256-file", cfun_crypto_sha256_file,
     "(crypto/hash/sha256-file path)\n"
     "Compute the SHA-256 of a file streamed from disk; returns lowercase hex."},
    {nullptr, nullptr, nullptr},
};

const JanetReg base64_cfuns[] = {
    {"base64/encode", cfun_base64_encode,     "(encoding/base64/encode bytes &opt {:alphabet :standard|:url :padding bool})\n"
     "Base64 encode; returns a buffer (use `string` for a string)."},
    {"base64/decode", cfun_base64_decode,     "(encoding/base64/decode str &opt {:alphabet :standard|:url|:hex})\n"
     "Base64/hex decode; returns a raw byte buffer. Ignores non-alphabet characters."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_hash_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "crypto", crypto_cfuns);
    janet_cfuns_prefix(env, "encoding", base64_cfuns);
}

} // namespace lr
