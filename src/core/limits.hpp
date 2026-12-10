#pragma once

#include <glib.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstdint>
#include <limits>
#include <mutex>
#include <stdexcept>
#include <string>
#include <string_view>
#include <unordered_set>

namespace lr::limits {

// Hard ceilings mandated by M8-T2 / U2d-lite. Policy options may lower limits
// below these values but can never raise them above these ceilings.
inline constexpr int kJsonMaxDepth = 64;
inline constexpr uint64_t kJsonMaxBytes = 32ULL * 1024 * 1024;          // 32 MiB
inline constexpr uint64_t kHttpMaxBytes = 512ULL * 1024 * 1024;         // 512 MiB
inline constexpr uint64_t kHttpMaxBodyBytes = 64ULL * 1024 * 1024;      // 64 MiB in-memory
inline constexpr long kHttpMaxRedirects = 10L;
inline constexpr long kHttpConnectTimeoutMs = 30000L;                   // 30 s
inline constexpr long kHttpTotalTimeoutMs = 120000L;                    // 120 s
inline constexpr uint64_t kZipMaxUncompressedBytes = 4ULL * 1024 * 1024 * 1024; // 4 GiB
inline constexpr uint64_t kZipMaxRatio = 100ULL;                        // 100x
inline constexpr int64_t kZipMaxEntries = 100000;                       // 100k
inline constexpr int64_t kImageMaxPixels = 100000000LL;                 // 100 MP
inline constexpr int kDocMaxPages = 100000;                             // 100k
inline constexpr size_t kSearchMaxResults = 5000;                       // 5k
inline constexpr int kClipboardRingMax = 1000;                          // 1k entries

struct LimitExceededError : std::runtime_error {
    std::string kind;
    LimitExceededError(std::string limit_kind, const std::string &msg)
        : std::runtime_error(msg), kind(std::move(limit_kind)) {}
};

inline void log_limit_exceeded_once(const char *kind, const std::string &msg) {
    static std::mutex mu;
    static std::unordered_set<std::string> seen;
    const std::string k = (kind && *kind) ? std::string(kind) : std::string("limit");
    {
        std::lock_guard lk(mu);
        if (!seen.insert(k).second) return;
    }
    g_warning("limit[%s]: %s", k.c_str(), msg.c_str());
}

[[noreturn]] inline void throw_limit_exceeded(const char *kind, const std::string &msg) {
    log_limit_exceeded_once(kind, msg);
    throw LimitExceededError((kind && *kind) ? std::string(kind) : std::string("limit"), msg);
}

namespace detail {
inline std::atomic<uint64_t> g_json_max_bytes{kJsonMaxBytes};
inline std::atomic<uint64_t> g_http_max_bytes{kHttpMaxBytes};
inline std::atomic<size_t> g_search_max_results{kSearchMaxResults};
} // namespace detail

inline uint64_t json_max_bytes() noexcept {
    return detail::g_json_max_bytes.load(std::memory_order_acquire);
}

inline uint64_t set_json_max_bytes(uint64_t v) noexcept {
    uint64_t clamped = std::clamp<uint64_t>(v, 64ULL, kJsonMaxBytes);
    detail::g_json_max_bytes.store(clamped, std::memory_order_release);
    return clamped;
}

inline uint64_t http_max_bytes() noexcept {
    return detail::g_http_max_bytes.load(std::memory_order_acquire);
}

inline uint64_t set_http_max_bytes(uint64_t v) noexcept {
    uint64_t clamped = std::clamp<uint64_t>(v, 64ULL, kHttpMaxBytes);
    detail::g_http_max_bytes.store(clamped, std::memory_order_release);
    return clamped;
}

inline size_t search_max_results() noexcept {
    return detail::g_search_max_results.load(std::memory_order_acquire);
}

inline size_t set_search_max_results(size_t v) noexcept {
    size_t clamped = std::clamp<size_t>(v, 1, kSearchMaxResults);
    detail::g_search_max_results.store(clamped, std::memory_order_release);
    return clamped;
}

inline bool is_safe_zip_path(std::string_view name) noexcept {
    if (name.empty()) return false;
    if (name.find('\0') != std::string_view::npos) return false;
    if (name.front() == '/' || name.front() == '\\') return false;
    if (name.size() >= 2 && std::isalpha(static_cast<unsigned char>(name[0])) && name[1] == ':') {
        return false;
    }
    size_t start = 0;
    while (start < name.size()) {
        size_t sep = name.find_first_of("/\\", start);
        size_t end = (sep == std::string_view::npos) ? name.size() : sep;
        std::string_view part = name.substr(start, end - start);
        if (part == "..") return false;
        if (sep == std::string_view::npos) break;
        start = sep + 1;
    }
    return true;
}

inline bool zip_ratio_exceeded(uint64_t uncompressed, uint64_t compressed) noexcept {
    if (uncompressed <= 65536ULL) return false;
    const uint64_t eff_comp = std::max<uint64_t>(compressed, 1ULL);
    if (eff_comp > (std::numeric_limits<uint64_t>::max)() / kZipMaxRatio) return false;
    return uncompressed > eff_comp * kZipMaxRatio;
}

inline bool image_pixels_exceeded(int w, int h) noexcept {
    if (w <= 0 || h <= 0) return true;
    return static_cast<int64_t>(w) * static_cast<int64_t>(h) > kImageMaxPixels;
}

} // namespace lr::limits
