#pragma once

#include <atomic>
#include <cctype>
#include <cstdint>
#include <string>
#include <string_view>

namespace lr {

using FrameId = uint64_t;
using PaneId  = uint64_t;
using BufId   = uint64_t;
using NodeId  = uint64_t;
using ViewId  = uint64_t;
using JobId   = uint64_t;
using TexId   = uint64_t;
using TimerId = uint64_t;
using WatchId = uint64_t;

inline uint64_t next_handle_id() {
    static std::atomic<uint64_t> counter{1};
    return counter.fetch_add(1, std::memory_order_relaxed);
}

struct RgbaColor {
    float r = 0.0f;
    float g = 0.0f;
    float b = 0.0f;
    float a = 1.0f;
};

inline bool parse_hex_color(std::string_view hex, RgbaColor &out) {
    if (!hex.empty() && hex.front() == '#') {
        hex.remove_prefix(1);
    }
    auto hex_val = [](char c) -> int {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
        if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
        return -1;
    };
    auto byte_at = [&](size_t idx, int &val) -> bool {
        int hi = hex_val(hex[idx]);
        int lo = hex_val(hex[idx + 1]);
        if (hi < 0 || lo < 0) return false;
        val = (hi << 4) | lo;
        return true;
    };

    if (hex.size() == 6 || hex.size() == 8) {
        int r = 0, g = 0, b = 0, a = 255;
        if (!byte_at(0, r) || !byte_at(2, g) || !byte_at(4, b)) return false;
        if (hex.size() == 8 && !byte_at(6, a)) return false;
        out.r = static_cast<float>(r) / 255.0f;
        out.g = static_cast<float>(g) / 255.0f;
        out.b = static_cast<float>(b) / 255.0f;
        out.a = static_cast<float>(a) / 255.0f;
        return true;
    }
    if (hex.size() == 3) {
        int r = hex_val(hex[0]);
        int g = hex_val(hex[1]);
        int b = hex_val(hex[2]);
        if (r < 0 || g < 0 || b < 0) return false;
        out.r = static_cast<float>((r << 4) | r) / 255.0f;
        out.g = static_cast<float>((g << 4) | g) / 255.0f;
        out.b = static_cast<float>((b << 4) | b) / 255.0f;
        out.a = 1.0f;
        return true;
    }
    return false;
}

} // namespace lr
