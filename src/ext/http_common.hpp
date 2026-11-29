#pragma once

// Small helpers shared by the two libcurl-based HTTP extensions. Keeping them
// in one header avoids drifting copies of header parsing, curl setup and URL
// screening between http/request/send and http/request-batch.

#include "janet/helpers.hpp"

#include <curl/curl.h>

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <random>
#include <string>
#include <unordered_map>
#include <vector>

namespace lr::http_common {

inline std::string random_hex() {
    std::random_device rd;
    unsigned long long bits = (static_cast<unsigned long long>(rd()) << 32) |
                              static_cast<unsigned long long>(rd());
    char buf[17];
    std::snprintf(buf, sizeof(buf), "%016llx", bits);
    return buf;
}

inline size_t header_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
    auto *headers = static_cast<std::unordered_map<std::string, std::string> *>(userdata);
    size_t n = size * nmemb;
    std::string line(ptr, n);
    auto colon = line.find(':');
    if (colon != std::string::npos) {
        std::string name = line.substr(0, colon);
        std::string value = line.substr(colon + 1);
        while (!value.empty() && (value.front() == ' ' || value.front() == '\t')) value.erase(value.begin());
        while (!value.empty() && (value.back() == '\r' || value.back() == '\n')) value.pop_back();
        std::transform(name.begin(), name.end(), name.begin(),
                       [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
        (*headers)[name] = value;
    }
    return n;
}

inline std::vector<std::string> parse_headers(Janet opts) {
    std::vector<std::string> out;
    Janet hv = jhelp::opt_field(opts, "headers");
    if (!janet_checktype(hv, JANET_TABLE) && !janet_checktype(hv, JANET_STRUCT)) return out;
    const JanetKV *kvs = nullptr;
    int32_t cap = 0, len = 0;
    janet_dictionary_view(hv, &kvs, &len, &cap);
    for (int32_t i = 0; i < cap; ++i) {
        if (janet_checktype(kvs[i].key, JANET_NIL)) continue;
        std::string k = jhelp::sanitize_header_part(jhelp::to_std_string(kvs[i].key));
        std::string v = jhelp::sanitize_header_part(jhelp::to_std_string(kvs[i].value));
        if (!k.empty()) {
            std::string &h = out.emplace_back(k);
            h += ": ";
            h += v;
        }
    }
    return out;
}

inline curl_slist *make_header_list(const std::vector<std::string> &headers) {
    curl_slist *list = nullptr;
    for (const auto &h : headers) list = curl_slist_append(list, h.c_str());
    return list;
}

inline void apply_common(CURL *curl, const std::string &url, long timeout_ms) {
    curl_easy_setopt(curl, CURLOPT_URL, url.c_str());
    curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 1L);
    // Never let a script or a redirect reach file://, ftp://, etc.
    curl_easy_setopt(curl, CURLOPT_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(curl, CURLOPT_REDIR_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, timeout_ms);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
}

inline void apply_method_body(CURL *curl, const std::string &method, const std::string &body) {
    if (method == "GET" || method == "HEAD") return;
    if (method == "POST") {
        curl_easy_setopt(curl, CURLOPT_POST, 1L);
    } else {
        curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, method.c_str());
    }
    if (!body.empty()) {
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body.c_str());
        curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE_LARGE, static_cast<curl_off_t>(body.size()));
    }
}

// Conservative guard for script-driven fetches. Scheme restriction mirrors
// CURLOPT_PROTOCOLS; the host denylist covers well-known cloud metadata
// endpoints. Loopback is deliberately allowed: local mocks and dev servers use
// it, and blocking it would break normal operation.
inline bool is_blocked_fetch_url(const std::string &url) {
    std::string lower;
    lower.reserve(url.size());
    for (unsigned char c : url) lower.push_back(static_cast<char>(std::tolower(c)));
    const bool http = lower.rfind("http://", 0) == 0;
    const bool https = lower.rfind("https://", 0) == 0;
    if (!http && !https) return true;
    size_t host_start = lower.find("://") + 3;
    size_t end = lower.find_first_of("/?#", host_start);
    std::string host = lower.substr(host_start, end == std::string::npos ? std::string::npos : end - host_start);
    auto at = host.rfind('@');
    if (at != std::string::npos) host.erase(0, at + 1);
    auto colon = host.find(':');
    if (colon != std::string::npos) host.erase(colon);
    if (host.empty()) return true;
    static const char *const kBlockedHosts[] = {
        "169.254.169.254", "169.254.170.2", "metadata.google.internal",
        "metadata.goog", "100.100.100.200", "instance-data.ec2.internal",
    };
    for (const char *blocked : kBlockedHosts) {
        if (host == blocked) return true;
    }
    return false;
}

} // namespace lr::http_common
