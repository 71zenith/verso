#pragma once

// Shared implementation behind the two libcurl-based HTTP cfuns:
//   http/request/send  (single transfer) and http/request-batch (curl_multi).
//
// Both bindings only validate their Janet arguments and forward to
// launch_single()/launch_batch() below. Everything that does not need a live
// Janet value — request building, header parsing, URL screening, curl setup,
// write callbacks, response-table construction and the asyncjob plumbing —
// lives here so the two entry points cannot drift apart. The heavy work is
// still posted to WorkerPool::post_background by asyncjob; Janet is only
// touched on the main thread.

#include "core/limits.hpp"
#include "ext/async_job.hpp"
#include "janet/helpers.hpp"

#include <curl/curl.h>

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <fcntl.h>
#include <filesystem>
#include <functional>
#include <random>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <unistd.h>
#include <unordered_map>
#include <utility>
#include <vector>

namespace lr::http_common {

inline constexpr size_t kMaxBodyBytes = limits::kHttpMaxBodyBytes;
inline constexpr int64_t kMaxDownloadBytes = static_cast<int64_t>(limits::kHttpMaxBytes);
inline constexpr int kDefaultParallel = 4;
inline constexpr int kDefaultRetries = 3;
inline constexpr long kDefaultRetryDelayMs = 250;
inline constexpr long kDefaultTimeoutMs = limits::kHttpConnectTimeoutMs;
inline constexpr long kDownloadTimeoutMs = limits::kHttpTotalTimeoutMs;
inline constexpr double kMinTimeoutMs = 100.0;
inline constexpr double kMaxTimeoutMs = static_cast<double>(limits::kHttpTotalTimeoutMs);

// ---------------------------------------------------------------------------
// Plain config/result types: safe to move onto a worker (no Janet values).
// ---------------------------------------------------------------------------

struct HttpRequest {
    std::string url;
    std::string method = "GET";
    std::vector<std::string> headers;
    std::string body;
    std::string output_path;
    long timeout_ms = kDefaultTimeoutMs;
};

struct HttpResult {
    long status = 0;
    std::string body;
    std::unordered_map<std::string, std::string> headers;
    std::string path;        // final published path for :output-path downloads
    int64_t bytes = 0;
    bool is_download = false;
    bool ok = false;         // batch per-item success flag
    std::string error;       // batch per-item error string
};

// Worker-side state for a single easy handle. Both bindings use the same
// write callback; the batch form simply leaves on_chunk_id == 0.
struct WriteCtx {
    CURL *curl = nullptr;                                   // for redirect detection
    std::unordered_map<std::string, std::string> *headers = nullptr;
    std::string *body = nullptr;                            // non-null for in-memory responses
    FILE *file = nullptr;                                   // non-null for :output-path downloads
    int64_t bytes_written = 0;
    bool write_failed = false;
    bool size_limit_exceeded = false;
    uint64_t on_chunk_id = 0;
    const std::atomic<bool> *cancel = nullptr;
};

struct BatchItem {
    HttpRequest req;
    HttpResult result;
    int attempts = 0;
    CURL *easy = nullptr;
    curl_slist *header_list = nullptr;
    FILE *out_file = nullptr;
    WriteCtx wctx;
    std::string body_buf;
    std::string part_path;
};

// ---------------------------------------------------------------------------
// Low-level helpers (already shared by both bindings).
// ---------------------------------------------------------------------------

inline std::string random_hex() {
    std::random_device rd;
    unsigned long long bits = (static_cast<unsigned long long>(rd()) << 32) | static_cast<unsigned long long>(rd());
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
        if (!k.empty()) { std::string &h = out.emplace_back(k); h += ": "; h += v; }
    }
    return out;
}

inline curl_slist *make_header_list(const std::vector<std::string> &headers) {
    curl_slist *list = nullptr;
    for (const auto &h : headers) list = curl_slist_append(list, h.c_str());
    return list;
}

inline void apply_common(CURL *curl, const std::string &url, long timeout_ms) {
    const long clamped_total = std::clamp<long>(timeout_ms, static_cast<long>(kMinTimeoutMs),
                                                limits::kHttpTotalTimeoutMs);
    const long conn_ms = std::min<long>(limits::kHttpConnectTimeoutMs, clamped_total);
    curl_easy_setopt(curl, CURLOPT_URL, url.c_str());
    curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(curl, CURLOPT_MAXREDIRS, limits::kHttpMaxRedirects);
    // Never let a script or a redirect reach file://, ftp://, etc.
    curl_easy_setopt(curl, CURLOPT_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(curl, CURLOPT_REDIR_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT_MS, conn_ms);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, clamped_total);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
}

inline void apply_method_body(CURL *curl, const std::string &method, const std::string &body) {
    if (method == "GET" || method == "HEAD") return;
    if (method == "POST") curl_easy_setopt(curl, CURLOPT_POST, 1L);
    else curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, method.c_str());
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
    for (const char *blocked : kBlockedHosts) { if (host == blocked) return true; }
    return false;
}

// ---------------------------------------------------------------------------
// Shared request building / write path.
// ---------------------------------------------------------------------------

// `batch` selects the one intentional difference in timeout handling: the
// single binding rejects a non-finite :timeout-ms, while the batch binding
// falls back to the five-minute default via bounded_number(). The error strings
// are also binding-specific, so the API name is passed in verbatim.
inline HttpRequest parse_request(Janet spec, std::string_view api, bool batch) {
    HttpRequest req;
    auto url = jhelp::opt_string_field(spec, "url");
    if (!url || url->empty()) {
        throw std::runtime_error(std::string(api) + (batch ? ": request :url required" : ": :url required"));
    }
    if (is_blocked_fetch_url(*url)) {
        throw std::runtime_error(std::string(api) + ": URL scheme or host is not allowed");
    }
    req.url = *url;
    if (auto op = jhelp::opt_string_field(spec, "output-path")) req.output_path = *op;
    if (auto m = jhelp::opt_string_field(spec, "method")) {
        req.method = *m;
        std::transform(req.method.begin(), req.method.end(), req.method.begin(),
                       [](unsigned char c) { return static_cast<char>(std::toupper(c)); });
    }
    if (auto b = jhelp::opt_string_field(spec, "body")) req.body = *b;
    if (auto tm = jhelp::opt_number_field(spec, "timeout-ms")) {
        if (batch) {
            req.timeout_ms = static_cast<long>(jhelp::bounded_number(*tm, kMinTimeoutMs, kMaxTimeoutMs,
                                                                      kDownloadTimeoutMs));
        } else {
            if (!std::isfinite(*tm)) {
                throw std::runtime_error(std::string(api) + ": :timeout-ms must be finite");
            }
            // Clamp before double->long: overflow could yield a negative timeout
            // (= no timeout) and hang.
            req.timeout_ms = static_cast<long>(std::clamp(*tm, kMinTimeoutMs, kMaxTimeoutMs));
        }
    } else if (!req.output_path.empty()) {
        req.timeout_ms = kDownloadTimeoutMs;
    }
    req.headers = parse_headers(spec);
    return req;
}

// One write callback for both bindings. on_chunk_id == 0 (the batch case)
// simply skips the per-chunk progress post; the bounds and redirect handling
// are identical.
inline int xfer_cancel_cb(void *userdata, curl_off_t, curl_off_t, curl_off_t, curl_off_t) {
    auto *wc = static_cast<WriteCtx *>(userdata);
    if (wc && wc->cancel && wc->cancel->load(std::memory_order_acquire)) {
        return 1;
    }
    return 0;
}

inline size_t write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
    auto *wc = static_cast<WriteCtx *>(userdata);
    if (wc->cancel && wc->cancel->load(std::memory_order_acquire)) {
        return 0;
    }
    size_t n = size * nmemb;
    long resp_code = 0;
    if (wc->curl) curl_easy_getinfo(wc->curl, CURLINFO_RESPONSE_CODE, &resp_code);
    const bool redirect = resp_code >= 300 && resp_code < 400;
    const uint64_t opt_max = limits::http_max_bytes();
    if (wc->file) {
        // Never write redirect bodies into the download file.
        if (redirect) return n;
        const int64_t cap = static_cast<int64_t>(std::min<uint64_t>(static_cast<uint64_t>(kMaxDownloadBytes), opt_max));
        if (wc->bytes_written + static_cast<int64_t>(n) > cap) {
            wc->write_failed = true;
            wc->size_limit_exceeded = true;
            limits::log_limit_exceeded_once("http-size", "HTTP download exceeds size limit");
            return 0;
        }
        if (std::fwrite(ptr, 1, n, wc->file) != n) { wc->write_failed = true; return 0; }
        wc->bytes_written += static_cast<int64_t>(n);
    } else if (wc->body) {
        // Bound in-memory responses; downloads go straight to a file instead.
        const size_t body_cap = static_cast<size_t>(std::min<uint64_t>(kMaxBodyBytes, opt_max));
        if (wc->body->size() + n > body_cap) {
            wc->write_failed = true;
            wc->size_limit_exceeded = true;
            limits::log_limit_exceeded_once("http-size", "HTTP response body exceeds size limit");
            return 0;
        }
        wc->body->append(ptr, n);
        wc->bytes_written += static_cast<int64_t>(n);
    }
    // on-chunk fires per chunk for both modes, but never during a 3xx redirect.
    if (wc->on_chunk_id && n > 0 && !redirect) {
        std::string chunk(ptr, n);
        asyncjob::post_progress(wc->on_chunk_id, [chunk = std::move(chunk)](JanetFunction *fn) {
            Janet arg = jhelp::make_str(chunk); JanetVm::instance().pcall(fn, 1, &arg);
        });
    }
    return n;
}

// Apply all curl options that are common to both bindings. `accept_encoding`
// is deliberately a parameter: the single binding decodes compressed
// responses, while the batch binding does not inject Accept-Encoding (some
// CDNs reject browser-like values and callers supply their own headers).
inline curl_slist *setup_easy(CURL *curl, const HttpRequest &req, WriteCtx *wctx, bool accept_encoding) {
    if (accept_encoding) curl_easy_setopt(curl, CURLOPT_ACCEPT_ENCODING, "");
    apply_common(curl, req.url, req.timeout_ms);
    curl_slist *headers = make_header_list(req.headers);
    if (headers) curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, header_cb);
    curl_easy_setopt(curl, CURLOPT_HEADERDATA, wctx->headers);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, write_cb);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, wctx);
    curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, xfer_cancel_cb);
    curl_easy_setopt(curl, CURLOPT_XFERINFODATA, wctx);
    apply_method_body(curl, req.method, req.body);
    return headers;
}

// Unique O_EXCL|O_NOFOLLOW temp file: job ids are predictable and fopen
// follows symlinks. Returns the attempted part path even on failure so the
// caller can produce its binding-specific error string.
inline bool open_part_file(const std::string &output_path, uint64_t job, std::string &part_path, FILE *&file) {
    std::error_code ec;
    auto parent = std::filesystem::path(output_path).parent_path();
    if (!parent.empty()) std::filesystem::create_directories(parent, ec);
    part_path = output_path + ".part." + std::to_string(job) + "." + random_hex();
    int fd = ::open(part_path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return false;
    file = ::fdopen(fd, "wb");
    if (!file) {
        ::close(fd); std::filesystem::remove(part_path, ec); return false;
    }
    return true;
}

inline void close_file(FILE *&file) { if (file) { std::fclose(file); file = nullptr; } }

inline void cleanup_part(std::string &part_path) {
    if (part_path.empty()) return;
    std::error_code ec;
    std::filesystem::remove(part_path, ec);
    part_path.clear();
}

inline bool rename_part(const std::string &part_path, const std::string &final_path) {
    return std::rename(part_path.c_str(), final_path.c_str()) == 0;
}

inline Janet result_to_janet(const HttpResult &res) {
    JanetTable *t = janet_table(4);
    janet_table_put(t, janet_ckeywordv("status"), janet_wrap_number(res.status));
    JanetTable *hdr = janet_table(static_cast<int32_t>(res.headers.size()));
    for (const auto &[k, v] : res.headers) { janet_table_put(hdr, jhelp::make_str(k), jhelp::make_str(v)); }
    janet_table_put(t, janet_ckeywordv("headers"), janet_wrap_table(hdr));
    if (res.is_download) {
        janet_table_put(t, janet_ckeywordv("path"), jhelp::make_str(res.path));
        janet_table_put(t, janet_ckeywordv("bytes"), janet_wrap_number(static_cast<double>(res.bytes)));
    } else {
        janet_table_put(t, janet_ckeywordv("body"), jhelp::make_str(res.body));
    }
    return janet_wrap_table(t);
}

// Shared dual-callback plumbing. Both bindings bind on-done before completing
// the job; only the error ordering differs and is observable through job hooks.
template <typename Result>
inline JobId launch_http(const std::string &job_name, Janet done_cb, Janet error_cb, Janet progress_cb,
                         std::function<Result(const asyncjob::Ctx &, std::string &)> work,
                         std::function<Janet(const Result &, std::string &)> to_janet,
                         bool job_first_on_error) {
    asyncjob::Options<Result> opts;
    opts.job_first = false; // binding calls on-done before completing the job
    opts.job_first_on_error = job_first_on_error;
    return asyncjob::async_job<Result>(job_name, done_cb, error_cb, progress_cb,
                                       std::move(work), std::move(to_janet), opts);
}

// ---------------------------------------------------------------------------
// Single-transfer worker (http/request/send).
// ---------------------------------------------------------------------------

inline HttpResult perform_single(const HttpRequest &req, const asyncjob::Ctx &ctx, std::string &err) {
    HttpResult out;
    out.is_download = !req.output_path.empty();
    CURL *curl = curl_easy_init();
    if (!curl) { err = "curl_easy_init failed"; return out; }
    WriteCtx wctx;
    wctx.curl = curl;
    wctx.headers = &out.headers;
    wctx.on_chunk_id = ctx.progress_callback;
    wctx.cancel = ctx.cancel.get();
    std::string body;
    wctx.body = &body;
    curl_slist *headers = setup_easy(curl, req, &wctx, /*accept_encoding=*/true);
    FILE *out_file = nullptr;
    std::string part_path;
    if (out.is_download) {
        if (!open_part_file(req.output_path, ctx.job, part_path, out_file)) {
            if (headers) curl_slist_free_all(headers);
            curl_easy_cleanup(curl);
            err = "cannot open " + part_path;
            return out;
        }
        wctx.file = out_file;
        wctx.body = nullptr;
    }
    CURLcode rc = curl_easy_perform(curl);
    long status = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    if (wctx.size_limit_exceeded) { err = "limit[http-size]: HTTP response exceeded size limit"; }
    else if (rc != CURLE_OK) { err = curl_easy_strerror(rc); }
    else if (wctx.write_failed) { err = "Disk write failed for " + req.output_path; }
    else if (out.is_download && (status < 200 || status >= 300)) { err = "HTTP " + std::to_string(status); }
    if (out.is_download) {
        close_file(out_file);
        if (err.empty()) {
            // Keep the old file if the replacement cannot be published.
            if (!rename_part(part_path, req.output_path)) {
                err = "Failed to rename downloaded file to " + req.output_path; cleanup_part(part_path);
            } else { out.path = req.output_path; out.bytes = wctx.bytes_written; }
        } else { cleanup_part(part_path); }
    }
    if (headers) curl_slist_free_all(headers);
    curl_easy_cleanup(curl);
    out.status = status;
    out.body = std::move(body);
    return out;
}

inline JobId launch_single(Janet opts) {
    HttpRequest req = parse_request(opts, "http/request/send", /*batch=*/false);
    const std::string job_name = "http: " + req.url;
    Janet done_cb = jhelp::opt_field(opts, "on-done");
    Janet error_cb = jhelp::opt_field(opts, "on-error");
    Janet chunk_cb = jhelp::opt_field(opts, "on-chunk");
    return launch_http<HttpResult>(
        job_name, done_cb, error_cb, chunk_cb,
        [req = std::move(req)](const asyncjob::Ctx &ctx, std::string &err) {
            return perform_single(req, ctx, err);
        },
        [](const HttpResult &res, std::string &) { return result_to_janet(res); },
        /*job_first_on_error=*/true);
}

// ---------------------------------------------------------------------------
// curl_multi worker (http/request-batch).
// ---------------------------------------------------------------------------

inline void free_item_handles(BatchItem &it, CURLM *multi) {
    if (it.easy) {
        if (multi) curl_multi_remove_handle(multi, it.easy);
        curl_easy_cleanup(it.easy); it.easy = nullptr;
    }
    if (it.header_list) { curl_slist_free_all(it.header_list); it.header_list = nullptr; }
    close_file(it.out_file);
}

inline bool prepare_easy(BatchItem &it, CURLM *multi, uint64_t job_id, const std::atomic<bool> *cancel) {
    it.easy = curl_easy_init();
    if (!it.easy) return false;
    // Do not ask for compressed responses: some CDNs reject browser-like
    // Accept-Encoding. Callers supply only the headers they want via :headers.
    it.wctx = WriteCtx{};
    it.wctx.curl = it.easy;
    it.wctx.headers = &it.result.headers;
    it.wctx.body = &it.body_buf;
    it.wctx.cancel = cancel;
    it.header_list = setup_easy(it.easy, it.req, &it.wctx, /*accept_encoding=*/false);
    it.body_buf.clear();
    it.result.headers.clear();
    if (!it.req.output_path.empty()) {
        if (!open_part_file(it.req.output_path, job_id, it.part_path, it.out_file)) {
            curl_easy_cleanup(it.easy); it.easy = nullptr; return false;
        }
        it.wctx.file = it.out_file;
        it.wctx.body = nullptr;
    }
    CURLMcode mc = curl_multi_add_handle(multi, it.easy);
    if (mc != CURLM_OK) {
        free_item_handles(it, nullptr); cleanup_part(it.part_path); return false;
    }
    return true;
}

inline void finalize_attempt(BatchItem &it, CURLcode code) {
    long status = 0;
    if (it.easy) curl_easy_getinfo(it.easy, CURLINFO_RESPONSE_CODE, &status);
    it.result.status = status;
    it.result.is_download = !it.req.output_path.empty();
    close_file(it.out_file);
    if (it.wctx.size_limit_exceeded) { it.result.error = "limit[http-size]: HTTP response exceeded size limit"; }
    else if (code != CURLE_OK) { it.result.error = curl_easy_strerror(code); }
    else if (it.wctx.write_failed) { it.result.error = "download write failed"; }
    else if (it.result.is_download && (status < 200 || status >= 300)) {
        it.result.error = "HTTP " + std::to_string(status);
    }
    it.result.ok = it.result.error.empty();
    it.result.body = std::move(it.body_buf);
}

inline void publish_download(BatchItem &it) {
    if (!it.result.ok) { cleanup_part(it.part_path); return; }
    if (!rename_part(it.part_path, it.req.output_path)) {
        it.result.error = "failed to publish download"; it.result.ok = false; cleanup_part(it.part_path); return;
    }
    it.part_path.clear();
    it.result.path = it.req.output_path;
    std::error_code ec;
    it.result.bytes = static_cast<int64_t>(std::filesystem::file_size(it.req.output_path, ec));
    if (ec) it.result.bytes = 0;
}

inline std::vector<BatchItem> perform_batch(std::vector<BatchItem> &items, int parallel, int retries,
                                            long retry_delay, long start_delay,
                                            const asyncjob::Ctx &ctx, std::string &err) {
    CURLM *multi = curl_multi_init();
    if (!multi) { err = "curl_multi_init failed"; return {}; }
    const size_t n = items.size();
    using clock = std::chrono::steady_clock;
    // Absolute deadlines keep delays from stalling unrelated in-flight
    // transfers and keep them from compounding across retries.
    const auto start_deadline = clock::now() + std::chrono::milliseconds(start_delay);
    std::unordered_map<CURL *, size_t> by_easy;
    std::unordered_map<size_t, clock::time_point> retry_at;
    size_t next = 0;
    size_t completed = 0;
    int in_flight = 0;
    bool fatal = false;
    auto start_item = [&](size_t idx) {
        BatchItem &it = items[idx];
        it.result.headers.clear();
        if (!prepare_easy(it, multi, ctx.job, ctx.cancel.get())) {
            it.result.error = "failed to initialize request"; it.result.ok = false; ++completed; return;
        }
        by_easy[it.easy] = idx;
        ++in_flight;
    };
    while (completed < n && !fatal && !ctx.cancelled()) {
        const auto now = clock::now();
        while (in_flight < parallel) {
            bool started = false;
            for (auto r = retry_at.begin(); r != retry_at.end(); ++r) {
                if (now >= r->second) {
                    size_t idx = r->first; retry_at.erase(r); start_item(idx); started = true; break;
                }
            }
            if (started) continue;
            if (now >= start_deadline && next < n) { start_item(next++); continue; }
            break;
        }
        int still = 0;
        CURLMcode mc = curl_multi_perform(multi, &still);
        if (mc != CURLM_OK) { fatal = true; break; }
        int queued = 0;
        CURLMsg *msg = nullptr;
        std::vector<size_t> finished;
        while ((msg = curl_multi_info_read(multi, &queued)) != nullptr) {
            if (msg->msg != CURLMSG_DONE) continue;
            auto found = by_easy.find(msg->easy_handle);
            if (found == by_easy.end()) continue;
            size_t idx = found->second;
            by_easy.erase(found);
            BatchItem &it = items[idx];
            --in_flight;
            // Snapshot state while the easy handle is still alive.
            finalize_attempt(it, msg->data.result);
            finished.push_back(idx);
            if (!it.result.ok && it.attempts < retries) {
                ++it.attempts; cleanup_part(it.part_path); it.result.error.clear(); it.result.headers.clear();
                retry_at[idx] = clock::now() + std::chrono::milliseconds(retry_delay);
            } else {
                if (it.result.ok && it.result.is_download) publish_download(it);
                ++completed;
                asyncjob::post_progress(
                    ctx.progress_callback, [done = completed, total = n](JanetFunction *fn) {
                        Janet args[2] = {
                            janet_wrap_number(static_cast<double>(done)),
                            janet_wrap_number(static_cast<double>(total))
                        };
                        JanetVm::instance().pcall(fn, 2, args);
                    });
            }
        }
        // Never add/remove handles while walking libcurl's message queue.
        for (size_t idx : finished) free_item_handles(items[idx], multi);
        if (completed >= n) break;
        int poll_ms = still ? 50 : 10;
        if (next < n && now < start_deadline) {
            auto wait = std::chrono::duration_cast<std::chrono::milliseconds>(start_deadline - now).count();
            poll_ms = static_cast<int>(std::min<int64_t>(poll_ms, std::max<int64_t>(0, wait)));
        }
        for (const auto &entry : retry_at) {
            auto wait = std::chrono::duration_cast<std::chrono::milliseconds>(entry.second - now).count();
            poll_ms = static_cast<int>(std::min<int64_t>(poll_ms, std::max<int64_t>(0, wait)));
        }
        curl_multi_poll(multi, nullptr, 0, poll_ms, nullptr);
    }
    if (fatal) {
        for (auto &it : items) {
            if (!it.result.ok) continue;
            it.result.ok = false; it.result.error = "batch transfer aborted";
        }
    }
    for (auto &it : items) {
        free_item_handles(it, multi); if (!it.result.ok) cleanup_part(it.part_path);
    }
    curl_multi_cleanup(multi);
    if (fatal) err = "http batch aborted";
    return items;
}

inline JobId launch_batch(Janet requests, Janet opts) {
    const Janet *raw = nullptr;
    int32_t count = 0;
    janet_indexed_view(requests, &raw, &count);
    if (count <= 0) throw std::runtime_error("http/request-batch: no requests");
    int parallel = kDefaultParallel;
    int retries = kDefaultRetries;
    long retry_delay = kDefaultRetryDelayMs;
    long start_delay = 0;
    if (auto v = jhelp::opt_number_field(opts, "parallel")) parallel = static_cast<int>(jhelp::bounded_number(*v, 1, 64, kDefaultParallel));
    if (auto v = jhelp::opt_number_field(opts, "retries")) retries = static_cast<int>(jhelp::bounded_number(*v, 0, 20, kDefaultRetries));
    if (auto v = jhelp::opt_number_field(opts, "retry-delay-ms")) retry_delay = static_cast<long>(jhelp::bounded_number(*v, 0, 60000, kDefaultRetryDelayMs));
    if (auto v = jhelp::opt_number_field(opts, "start-delay-ms")) start_delay = static_cast<long>(jhelp::bounded_number(*v, 0, 60000, 0));
    std::vector<BatchItem> items(static_cast<size_t>(count));
    for (int32_t i = 0; i < count; ++i) {
        Janet spec = raw[i];
        if (!janet_checktype(spec, JANET_TABLE) && !janet_checktype(spec, JANET_STRUCT)) {
            throw std::runtime_error("http/request-batch: each request must be a table");
        }
        items[static_cast<size_t>(i)].req = parse_request(spec, "http/request-batch", /*batch=*/true);
    }
    Janet done_cb = jhelp::opt_field(opts, "on-done");
    Janet error_cb = jhelp::opt_field(opts, "on-error");
    Janet progress_cb = jhelp::opt_field(opts, "on-progress");
    return launch_http<std::vector<BatchItem>>(
        "http-batch", done_cb, error_cb, progress_cb,
        [items = std::move(items), parallel, retries, retry_delay, start_delay](
            const asyncjob::Ctx &ctx, std::string &err) mutable {
            return perform_batch(items, parallel, retries, retry_delay, start_delay, ctx, err);
        },
        [](const std::vector<BatchItem> &results, std::string &) {
            JanetArray *out = janet_array(static_cast<int32_t>(results.size()));
            for (const auto &it : results) {
                if (!it.result.ok) {
                    JanetTable *t = janet_table(1);
                    janet_table_put(t, janet_ckeywordv("error"), jhelp::make_str(it.result.error));
                    janet_array_push(out, janet_wrap_table(t));
                    continue;
                }
                janet_array_push(out, result_to_janet(it.result));
            }
            return janet_wrap_array(out);
        },
        /*job_first_on_error=*/false);
}

} // namespace lr::http_common
